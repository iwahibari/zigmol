//! GPU label renderer: residue/atom labels as SDF text quads anchored to atoms,
//! drawn on top of the composited image with the scene depth (so labels of
//! hidden atoms stay hidden). Quads are rebuilt only when label flags change.
const std = @import("std");
const c = @import("c");
const gpu_mod = @import("gpu.zig");
const Gpu = gpu_mod.Gpu;
const math = @import("math.zig");
const Camera = @import("camera.zig").Camera;
const structure = @import("../core/structure.zig");
const Structure = structure.Structure;
const sdf_font = @import("sdf_font.zig");
const post = @import("post.zig");

const shader_src = @embedFile("shaders/labels.wgsl");

/// Atlas is rasterized at this size; labels are scaled to `Style.px_height` on screen.
const atlas_px: f32 = 48;

pub const Style = struct {
    /// Label height in logical pixels (times the UI scale).
    px_height: f32 = 18,
    /// Offset of the text from the atom, pixels.
    offset: [2]f32 = .{ 5, 4 },
    /// Maximum labels drawn per model (keeps huge `label all atoms` requests bounded).
    max_labels: usize = 20000,
};

const Vertex = extern struct {
    anchor: [3]f32,
    offset: [2]f32,
    uv: [2]f32,
    _pad: f32 = 0,
};

const Uniforms = extern struct {
    view: [16]f32,
    proj: [16]f32,
    viewport: [4]f32,
    color: [4]f32,
    halo: [4]f32,
    params: [4]f32,
};

pub const ModelLabels = struct {
    vb: c.WGPUBuffer = null,
    ib: c.WGPUBuffer = null,
    index_count: u32 = 0,
    /// Labels present in the structure (may exceed what is drawn).
    total: usize = 0,

    pub fn release(m: *ModelLabels) void {
        if (m.vb != null) c.wgpuBufferRelease(m.vb);
        if (m.ib != null) c.wgpuBufferRelease(m.ib);
        m.* = .{};
    }
};

pub const Labels = struct {
    gpa: std.mem.Allocator,
    gpu: *Gpu,
    /// The SDF atlas takes ~150 ms to build, most of the start-up: a thread builds it while the
    /// window comes up and `ensureAtlas` (first label or draw) joins it and uploads the texture.
    atlas: sdf_font.Atlas = undefined,
    atlas_thread: ?std.Thread = null,
    /// Heap slot the builder thread writes into (Labels itself is returned by value from init).
    atlas_slot: ?*AtlasSlot = null,
    atlas_ready: bool = false,
    texture: c.WGPUTexture = null,
    texture_view: c.WGPUTextureView = null,
    sampler: c.WGPUSampler,
    uniform_buf: c.WGPUBuffer,
    bind_group: c.WGPUBindGroup = null,
    pipeline: c.WGPURenderPipeline,
    shader: c.WGPUShaderModule,
    layout: c.WGPUBindGroupLayout,
    pipeline_layout: c.WGPUPipelineLayout,
    models: std.ArrayList(ModelLabels) = .empty,
    /// Measurement texts (not tied to a model).
    free: ModelLabels = .{},
    style: Style = .{},

    pub fn init(gpa: std.mem.Allocator, gpu: *Gpu) !Labels {
        const dev = gpu.device;
        const sampler = c.wgpuDeviceCreateSampler(dev, &.{
            .label = gpu_mod.str("sdf sampler"),
            .addressModeU = c.WGPUAddressMode_ClampToEdge,
            .addressModeV = c.WGPUAddressMode_ClampToEdge,
            .addressModeW = c.WGPUAddressMode_ClampToEdge,
            .magFilter = c.WGPUFilterMode_Linear,
            .minFilter = c.WGPUFilterMode_Linear,
            .mipmapFilter = c.WGPUMipmapFilterMode_Nearest,
            .lodMinClamp = 0,
            .lodMaxClamp = 1,
            .maxAnisotropy = 1,
        }) orelse return error.Layout;
        errdefer c.wgpuSamplerRelease(sampler);

        var wgsl: c.WGPUShaderSourceWGSL = .{ .chain = .{ .sType = c.WGPUSType_ShaderSourceWGSL }, .code = gpu_mod.str(shader_src) };
        const shader = c.wgpuDeviceCreateShaderModule(dev, &.{ .nextInChain = &wgsl.chain, .label = gpu_mod.str("labels") }) orelse return error.Shader;
        errdefer c.wgpuShaderModuleRelease(shader);

        const entries = [_]c.WGPUBindGroupLayoutEntry{
            .{ .binding = 0, .visibility = c.WGPUShaderStage_Vertex | c.WGPUShaderStage_Fragment, .buffer = .{ .type = c.WGPUBufferBindingType_Uniform, .minBindingSize = @sizeOf(Uniforms) } },
            .{ .binding = 1, .visibility = c.WGPUShaderStage_Fragment, .texture = .{ .sampleType = c.WGPUTextureSampleType_Float, .viewDimension = c.WGPUTextureViewDimension_2D } },
            .{ .binding = 2, .visibility = c.WGPUShaderStage_Fragment, .sampler = .{ .type = c.WGPUSamplerBindingType_Filtering } },
        };
        const layout = c.wgpuDeviceCreateBindGroupLayout(dev, &.{ .label = gpu_mod.str("labels"), .entryCount = entries.len, .entries = &entries }) orelse return error.Layout;
        errdefer c.wgpuBindGroupLayoutRelease(layout);
        const layouts = [_]c.WGPUBindGroupLayout{layout};
        const pipeline_layout = c.wgpuDeviceCreatePipelineLayout(dev, &.{ .label = gpu_mod.str("labels"), .bindGroupLayoutCount = 1, .bindGroupLayouts = &layouts }) orelse return error.Layout;
        errdefer c.wgpuPipelineLayoutRelease(pipeline_layout);
        const uniform_buf = c.wgpuDeviceCreateBuffer(dev, &.{ .label = gpu_mod.str("label uniforms"), .usage = c.WGPUBufferUsage_Uniform | c.WGPUBufferUsage_CopyDst, .size = @sizeOf(Uniforms) }) orelse return error.Buffer;
        errdefer c.wgpuBufferRelease(uniform_buf);

        const attrs = [_]c.WGPUVertexAttribute{
            .{ .format = c.WGPUVertexFormat_Float32x3, .offset = 0, .shaderLocation = 0 },
            .{ .format = c.WGPUVertexFormat_Float32x2, .offset = 12, .shaderLocation = 1 },
            .{ .format = c.WGPUVertexFormat_Float32x2, .offset = 20, .shaderLocation = 2 },
        };
        const vb_layout: c.WGPUVertexBufferLayout = .{ .arrayStride = @sizeOf(Vertex), .stepMode = c.WGPUVertexStepMode_Vertex, .attributeCount = attrs.len, .attributes = &attrs };
        const blend: c.WGPUBlendState = .{
            .color = .{ .operation = c.WGPUBlendOperation_Add, .srcFactor = c.WGPUBlendFactor_SrcAlpha, .dstFactor = c.WGPUBlendFactor_OneMinusSrcAlpha },
            .alpha = .{ .operation = c.WGPUBlendOperation_Add, .srcFactor = c.WGPUBlendFactor_One, .dstFactor = c.WGPUBlendFactor_OneMinusSrcAlpha },
        };
        const target: c.WGPUColorTargetState = .{ .format = post.color_format, .blend = &blend, .writeMask = c.WGPUColorWriteMask_All };
        const fragment: c.WGPUFragmentState = .{ .module = shader, .entryPoint = gpu_mod.str("fs_label"), .targetCount = 1, .targets = &target };
        const stencil: c.WGPUStencilFaceState = .{ .compare = c.WGPUCompareFunction_Always, .failOp = c.WGPUStencilOperation_Keep, .depthFailOp = c.WGPUStencilOperation_Keep, .passOp = c.WGPUStencilOperation_Keep };
        const depth: c.WGPUDepthStencilState = .{
            .format = post.Post.depth_format,
            .depthWriteEnabled = c.WGPUOptionalBool_False,
            .depthCompare = c.WGPUCompareFunction_LessEqual,
            .stencilFront = stencil,
            .stencilBack = stencil,
            .stencilReadMask = 0,
            .stencilWriteMask = 0,
        };
        const desc: c.WGPURenderPipelineDescriptor = .{
            .label = gpu_mod.str("labels"),
            .layout = pipeline_layout,
            .vertex = .{ .module = shader, .entryPoint = gpu_mod.str("vs_label"), .bufferCount = 1, .buffers = &vb_layout },
            .primitive = .{ .topology = c.WGPUPrimitiveTopology_TriangleList, .stripIndexFormat = c.WGPUIndexFormat_Undefined, .frontFace = c.WGPUFrontFace_CCW, .cullMode = c.WGPUCullMode_None },
            .depthStencil = &depth,
            .multisample = .{ .count = 1, .mask = 0xFFFF_FFFF, .alphaToCoverageEnabled = 0 },
            .fragment = &fragment,
        };
        const pipeline = c.wgpuDeviceCreateRenderPipeline(dev, &desc) orelse return error.Pipeline;

        var self: Labels = .{
            .gpa = gpa,
            .gpu = gpu,
            .sampler = sampler,
            .uniform_buf = uniform_buf,
            .pipeline = pipeline,
            .shader = shader,
            .layout = layout,
            .pipeline_layout = pipeline_layout,
        };
        const slot = try gpa.create(AtlasSlot);
        slot.* = .{};
        self.atlas_slot = slot;
        self.atlas_thread = std.Thread.spawn(.{}, buildAtlasThread, .{ gpa, slot }) catch null;
        if (self.atlas_thread == null) slot.result = sdf_font.build(gpa, atlas_px);
        return self;
    }

    const AtlasSlot = struct { result: ?anyerror!sdf_font.Atlas = null };

    fn buildAtlasThread(gpa: std.mem.Allocator, slot: *AtlasSlot) void {
        slot.result = sdf_font.build(gpa, atlas_px);
    }

    /// Wait for the atlas and create its texture and bind group (first use).
    fn ensureAtlas(self: *Labels) !void {
        if (self.atlas_ready) return;
        if (self.atlas_thread) |t| {
            t.join();
            self.atlas_thread = null;
        }
        const slot = self.atlas_slot orelse return error.NoAtlas;
        const result = slot.result orelse return error.NoAtlas;
        slot.result = null;
        self.gpa.destroy(slot);
        self.atlas_slot = null;
        self.atlas = try result;
        errdefer self.atlas.deinit(self.gpa);
        const atlas = &self.atlas;
        const dev = self.gpu.device;
        const texture = c.wgpuDeviceCreateTexture(dev, &.{
            .label = gpu_mod.str("sdf atlas"),
            .usage = c.WGPUTextureUsage_TextureBinding | c.WGPUTextureUsage_CopyDst,
            .dimension = c.WGPUTextureDimension_2D,
            .size = .{ .width = atlas.width, .height = atlas.height, .depthOrArrayLayers = 1 },
            .format = c.WGPUTextureFormat_R8Unorm,
            .mipLevelCount = 1,
            .sampleCount = 1,
        }) orelse return error.Texture;
        errdefer c.wgpuTextureRelease(texture);
        const dst: c.WGPUTexelCopyTextureInfo = .{ .texture = texture, .mipLevel = 0, .origin = .{}, .aspect = c.WGPUTextureAspect_All };
        const layout_info: c.WGPUTexelCopyBufferLayout = .{ .offset = 0, .bytesPerRow = atlas.width, .rowsPerImage = atlas.height };
        c.wgpuQueueWriteTexture(self.gpu.queue, &dst, atlas.pixels.ptr, atlas.pixels.len, &layout_info, &.{ .width = atlas.width, .height = atlas.height, .depthOrArrayLayers = 1 });
        const texture_view = c.wgpuTextureCreateView(texture, null);
        errdefer c.wgpuTextureViewRelease(texture_view);
        const bg_entries = [_]c.WGPUBindGroupEntry{
            .{ .binding = 0, .buffer = self.uniform_buf, .offset = 0, .size = @sizeOf(Uniforms) },
            .{ .binding = 1, .textureView = texture_view },
            .{ .binding = 2, .sampler = self.sampler },
        };
        const bind_group = c.wgpuDeviceCreateBindGroup(dev, &.{ .label = gpu_mod.str("labels"), .layout = self.layout, .entryCount = bg_entries.len, .entries = &bg_entries }) orelse return error.Layout;
        self.texture = texture;
        self.texture_view = texture_view;
        self.bind_group = bind_group;
        self.atlas_ready = true;
    }

    pub fn deinit(self: *Labels) void {
        self.free.release();
        for (self.models.items) |*m| m.release();
        self.models.deinit(self.gpa);
        c.wgpuRenderPipelineRelease(self.pipeline);
        if (self.bind_group != null) c.wgpuBindGroupRelease(self.bind_group);
        c.wgpuBufferRelease(self.uniform_buf);
        c.wgpuPipelineLayoutRelease(self.pipeline_layout);
        c.wgpuBindGroupLayoutRelease(self.layout);
        c.wgpuShaderModuleRelease(self.shader);
        c.wgpuSamplerRelease(self.sampler);
        if (self.texture_view != null) c.wgpuTextureViewRelease(self.texture_view);
        if (self.texture != null) c.wgpuTextureRelease(self.texture);
        if (self.atlas_thread) |t| t.join();
        if (self.atlas_slot) |slot| {
            if (slot.result) |r| {
                if (r) |a| {
                    var atlas = a;
                    atlas.deinit(self.gpa);
                } else |_| {}
            }
            self.gpa.destroy(slot);
        }
        if (self.atlas_ready) self.atlas.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn removeModel(self: *Labels, index: usize) void {
        if (index >= self.models.items.len) return;
        self.models.items[index].release();
        _ = self.models.orderedRemove(index);
    }

    /// Text of one label.
    pub fn labelText(buf: []u8, s: *const Structure, atom: usize, mode: structure.Label) []const u8 {
        return switch (mode) {
            .atom => std.fmt.bufPrint(buf, "{s}", .{s.atomName(atom)}) catch "",
            .residue => blk: {
                const r = s.residueOfAtom(atom);
                break :blk std.fmt.bufPrint(buf, "{s} {d}", .{ r.compId(), r.seq }) catch "";
            },
            .none => "",
        };
    }

    /// Append the quads of one text anchored at `p` (offset in logical px, scaled).
    fn appendText(self: *Labels, verts: *std.ArrayList(Vertex), idx: *std.ArrayList(u32), p: [3]f32, text: []const u8, scale: f32, centered: bool) !void {
        try self.ensureAtlas();
        const k = self.style.px_height * scale / atlas_px;
        const Pen = struct {
            labels: *Labels,
            verts: *std.ArrayList(Vertex),
            idx: *std.ArrayList(u32),
            p: [3]f32,
            k: f32,
            x: f32,
            y: f32,
            width: f32 = 0,
            fn measure(pen: *@This(), g: *const sdf_font.Glyph) anyerror!void {
                pen.width += g.advance * pen.k;
            }
            fn emit(pen: *@This(), g: *const sdf_font.Glyph) anyerror!void {
                const self2 = pen.labels;
                const aw: f32 = @floatFromInt(self2.atlas.width);
                const ah: f32 = @floatFromInt(self2.atlas.height);
                if (g.x1 > g.x0 and g.y1 > g.y0) {
                    const gw = @as(f32, @floatFromInt(g.x1 - g.x0));
                    const gh = @as(f32, @floatFromInt(g.y1 - g.y0));
                    const x0 = pen.x + g.xoff * pen.k;
                    const x1 = x0 + gw * pen.k;
                    const y_top = pen.y - g.yoff * pen.k;
                    const y_bot = y_top - gh * pen.k;
                    const ua = @as(f32, @floatFromInt(g.x0)) / aw;
                    const ub = @as(f32, @floatFromInt(g.x1)) / aw;
                    const va = @as(f32, @floatFromInt(g.y0)) / ah;
                    const vb = @as(f32, @floatFromInt(g.y1)) / ah;
                    const base: u32 = @intCast(pen.verts.items.len);
                    try pen.verts.appendSlice(self2.gpa, &.{
                        .{ .anchor = pen.p, .offset = .{ x0, y_top }, .uv = .{ ua, va } },
                        .{ .anchor = pen.p, .offset = .{ x1, y_top }, .uv = .{ ub, va } },
                        .{ .anchor = pen.p, .offset = .{ x1, y_bot }, .uv = .{ ub, vb } },
                        .{ .anchor = pen.p, .offset = .{ x0, y_bot }, .uv = .{ ua, vb } },
                    });
                    try pen.idx.appendSlice(self2.gpa, &.{ base, base + 2, base + 1, base, base + 3, base + 2 });
                }
                pen.x += g.advance * pen.k;
            }
        };
        var pen: Pen = .{ .labels = self, .verts = verts, .idx = idx, .p = p, .k = k, .x = self.style.offset[0] * scale, .y = self.style.offset[1] * scale };
        if (centered) {
            try self.atlas.eachGlyph(text, &pen, Pen.measure);
            pen.x = -pen.width / 2;
            pen.y = self.style.px_height * scale * 0.6;
        }
        try self.atlas.eachGlyph(text, &pen, Pen.emit);
    }

    fn uploadQuads(self: *Labels, m: *ModelLabels, verts: []const Vertex, idx: []const u32) !void {
        if (idx.len == 0) return;
        const vbytes = std.mem.sliceAsBytes(verts);
        m.vb = c.wgpuDeviceCreateBuffer(self.gpu.device, &.{ .label = gpu_mod.str("label vb"), .usage = c.WGPUBufferUsage_Vertex | c.WGPUBufferUsage_CopyDst, .size = vbytes.len }) orelse return error.Buffer;
        c.wgpuQueueWriteBuffer(self.gpu.queue, m.vb, 0, vbytes.ptr, vbytes.len);
        const ibytes = std.mem.sliceAsBytes(idx);
        m.ib = c.wgpuDeviceCreateBuffer(self.gpu.device, &.{ .label = gpu_mod.str("label ib"), .usage = c.WGPUBufferUsage_Index | c.WGPUBufferUsage_CopyDst, .size = ibytes.len }) orelse return error.Buffer;
        c.wgpuQueueWriteBuffer(self.gpu.queue, m.ib, 0, ibytes.ptr, ibytes.len);
        m.index_count = @intCast(idx.len);
    }

    /// Rebuild the quads of model `index` from its label flags. `scale` = UI scale (px per logical px).
    pub fn rebuild(self: *Labels, index: usize, s: *const Structure, scale: f32) !void {
        while (self.models.items.len <= index) try self.models.append(self.gpa, .{});
        const m = &self.models.items[index];
        m.release();
        var verts: std.ArrayList(Vertex) = .empty;
        defer verts.deinit(self.gpa);
        var idx: std.ArrayList(u32) = .empty;
        defer idx.deinit(self.gpa);
        var tb: [48]u8 = undefined;
        for (s.atom_label, 0..) |lab, i| {
            if (lab == .none) continue;
            m.total += 1;
            if (m.total > self.style.max_labels) continue;
            try self.appendText(&verts, &idx, s.atomPos(i), labelText(&tb, s, i, lab), scale, false);
        }
        try self.uploadQuads(m, verts.items, idx.items);
    }

    /// Free-floating texts (measurement values), centered on their anchors.
    pub const FreeLabel = @import("overlay.zig").Text;

    pub fn setFree(self: *Labels, items: []const FreeLabel, scale: f32) !void {
        self.free.release();
        var verts: std.ArrayList(Vertex) = .empty;
        defer verts.deinit(self.gpa);
        var idx: std.ArrayList(u32) = .empty;
        defer idx.deinit(self.gpa);
        for (items) |it| try self.appendText(&verts, &idx, it.pos, it.text, scale, true);
        self.free.total = items.len;
        try self.uploadQuads(&self.free, verts.items, idx.items);
    }

    pub fn anyLabels(self: *const Labels) bool {
        if (self.free.index_count > 0) return true;
        for (self.models.items) |m| if (m.index_count > 0) return true;
        return false;
    }

    /// Draw into an overlay pass (final color + scene depth). `light_bg` picks dark text.
    pub fn draw(self: *Labels, pass: c.WGPURenderPassEncoder, camera: *const Camera, proj: math.Mat4, width: u32, height: u32, bg: [3]f32) void {
        if (!self.anyLabels()) return;
        self.ensureAtlas() catch return;
        const lum = 0.2126 * bg[0] + 0.7152 * bg[1] + 0.0722 * bg[2];
        const light = lum > 0.5;
        const u: Uniforms = .{
            .view = camera.viewMatrix(),
            .proj = proj,
            .viewport = .{ @floatFromInt(width), @floatFromInt(height), 1.0 / @as(f32, @floatFromInt(width)), 1.0 / @as(f32, @floatFromInt(height)) },
            .color = if (light) .{ 0.08, 0.09, 0.1, 1 } else .{ 1, 1, 1, 1 },
            .halo = .{ bg[0], bg[1], bg[2], 0.85 },
            .params = .{ 2.0, 0.02, 0, 0 },
        };
        c.wgpuQueueWriteBuffer(self.gpu.queue, self.uniform_buf, 0, &u, @sizeOf(Uniforms));
        c.wgpuRenderPassEncoderSetViewport(pass, 0, 0, @floatFromInt(width), @floatFromInt(height), 0, 1);
        c.wgpuRenderPassEncoderSetPipeline(pass, self.pipeline);
        c.wgpuRenderPassEncoderSetBindGroup(pass, 0, self.bind_group, 0, null);
        for (self.models.items) |m| self.drawSet(pass, m);
        self.drawSet(pass, self.free);
    }

    fn drawSet(_: *Labels, pass: c.WGPURenderPassEncoder, m: ModelLabels) void {
        if (m.index_count == 0) return;
        c.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, m.vb, 0, c.wgpuBufferGetSize(m.vb));
        c.wgpuRenderPassEncoderSetIndexBuffer(pass, m.ib, c.WGPUIndexFormat_Uint32, 0, c.wgpuBufferGetSize(m.ib));
        c.wgpuRenderPassEncoderDrawIndexed(pass, m.index_count, 1, 0, 0, 0);
    }
};
