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
const schemes = @import("../core/schemes.zig");
const post = @import("post.zig");

const shader_src = @embedFile("shaders/labels.wgsl");

/// The atlas is rasterized at the size labels are shown at (`Style.px_height` × UI scale,
/// whole pixels) and rebuilt when that size changes (display scale, supersampled saves): one
/// texel per screen pixel, so a pixel-snapped label samples the field exactly at texel centers
/// and comes out as crisp as UI text. A field sampled far below its own resolution misses
/// strokes thinner than a pixel; one sampled above it is blurry.
fn atlasSizeFor(px_height: f32, scale: f32) f32 {
    return @max(8, @round(px_height * scale));
}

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
    /// Text color as 0xAABBGGRR (bytes r, g, b, a in memory); 0 = the automatic color
    /// (uniform, from the background).
    color: u32 = 0,
};

/// Pack an explicit label color for the vertex (alpha forced on so it is never 0).
fn packColor(rgba: [4]u8) u32 {
    return @bitCast([4]u8{ rgba[0], rgba[1], rgba[2], 255 });
}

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
    /// Pixel size the atlas was (or is being) built at.
    atlas_px: f32 = 18,
    texture: c.WGPUTexture = null,
    texture_view: c.WGPUTextureView = null,
    sampler: c.WGPUSampler,
    uniform_buf: c.WGPUBuffer,
    bind_group: c.WGPUBindGroup = null,
    /// Screen-space uniforms and quads for the legend / scale bar (rebuilt each frame they show).
    hud_uniform_buf: c.WGPUBuffer,
    hud_bind_group: c.WGPUBindGroup = null,
    hud: ModelLabels = .{},
    hud_verts: std.ArrayList(Vertex) = .empty,
    hud_idx: std.ArrayList(u32) = .empty,
    pipeline: c.WGPURenderPipeline,
    shader: c.WGPUShaderModule,
    layout: c.WGPUBindGroupLayout,
    pipeline_layout: c.WGPUPipelineLayout,
    models: std.ArrayList(ModelLabels) = .empty,
    /// Measurement texts (not tied to a model).
    free: ModelLabels = .{},
    style: Style = .{},

    /// `scale` = UI scale (px per logical px) of the window, so the atlas thread builds the size
    /// the first labels will use.
    pub fn init(gpa: std.mem.Allocator, gpu: *Gpu, scale: f32) !Labels {
        const dev = gpu.device;
        const sampler = c.wgpuDeviceCreateSampler(dev, &.{
            .label = gpu_mod.str("sdf sampler"),
            .addressModeU = c.WGPUAddressMode_ClampToEdge,
            .addressModeV = c.WGPUAddressMode_ClampToEdge,
            .addressModeW = c.WGPUAddressMode_ClampToEdge,
            .magFilter = c.WGPUFilterMode_Linear,
            .minFilter = c.WGPUFilterMode_Linear,
            // no mips: a distance field is smooth, so bilinear minification samples it exactly
            // along the ramps; box-filtered mips would only lower the thin strokes' peaks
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
        const hud_uniform_buf = c.wgpuDeviceCreateBuffer(dev, &.{ .label = gpu_mod.str("hud uniforms"), .usage = c.WGPUBufferUsage_Uniform | c.WGPUBufferUsage_CopyDst, .size = @sizeOf(Uniforms) }) orelse return error.Buffer;
        errdefer c.wgpuBufferRelease(hud_uniform_buf);

        const attrs = [_]c.WGPUVertexAttribute{
            .{ .format = c.WGPUVertexFormat_Float32x3, .offset = 0, .shaderLocation = 0 },
            .{ .format = c.WGPUVertexFormat_Float32x2, .offset = 12, .shaderLocation = 1 },
            .{ .format = c.WGPUVertexFormat_Float32x2, .offset = 20, .shaderLocation = 2 },
            .{ .format = c.WGPUVertexFormat_Uint32, .offset = 28, .shaderLocation = 3 },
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
            .hud_uniform_buf = hud_uniform_buf,
            .pipeline = pipeline,
            .shader = shader,
            .layout = layout,
            .pipeline_layout = pipeline_layout,
        };
        self.atlas_px = atlasSizeFor(self.style.px_height, scale);
        const slot = try gpa.create(AtlasSlot);
        slot.* = .{ .px = self.atlas_px };
        self.atlas_slot = slot;
        self.atlas_thread = std.Thread.spawn(.{}, buildAtlasThread, .{ gpa, slot }) catch null;
        if (self.atlas_thread == null) slot.result = sdf_font.build(gpa, slot.px);
        return self;
    }

    const AtlasSlot = struct { px: f32, result: ?anyerror!sdf_font.Atlas = null };

    fn buildAtlasThread(gpa: std.mem.Allocator, slot: *AtlasSlot) void {
        slot.result = sdf_font.build(gpa, slot.px);
    }

    fn releaseAtlasGpu(self: *Labels) void {
        if (self.hud_bind_group != null) c.wgpuBindGroupRelease(self.hud_bind_group);
        if (self.bind_group != null) c.wgpuBindGroupRelease(self.bind_group);
        if (self.texture_view != null) c.wgpuTextureViewRelease(self.texture_view);
        if (self.texture != null) c.wgpuTextureRelease(self.texture);
        self.hud_bind_group = null;
        self.bind_group = null;
        self.texture_view = null;
        self.texture = null;
    }

    /// Make sure an atlas of `px` pixels is on the GPU: joins the start-up thread, or rebuilds
    /// when the size changed (another display scale, a supersampled save).
    fn ensureAtlas(self: *Labels, px: f32) !void {
        if (self.atlas_ready and self.atlas_px == px) return;
        if (self.atlas_thread) |t| {
            t.join();
            self.atlas_thread = null;
        }
        if (self.atlas_slot) |slot| {
            const result = slot.result orelse return error.NoAtlas;
            slot.result = null;
            self.gpa.destroy(slot);
            self.atlas_slot = null;
            var built = try result;
            if (built.px_height != px) {
                built.deinit(self.gpa);
                built = try sdf_font.build(self.gpa, px);
            }
            self.atlas = built;
        } else {
            if (self.atlas_ready) self.atlas.deinit(self.gpa);
            self.atlas_ready = false;
            self.atlas = try sdf_font.build(self.gpa, px);
        }
        self.releaseAtlasGpu();
        self.atlas_px = px;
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
        errdefer c.wgpuBindGroupRelease(bind_group);
        const hud_entries = [_]c.WGPUBindGroupEntry{
            .{ .binding = 0, .buffer = self.hud_uniform_buf, .offset = 0, .size = @sizeOf(Uniforms) },
            .{ .binding = 1, .textureView = texture_view },
            .{ .binding = 2, .sampler = self.sampler },
        };
        const hud_bind_group = c.wgpuDeviceCreateBindGroup(dev, &.{ .label = gpu_mod.str("hud"), .layout = self.layout, .entryCount = hud_entries.len, .entries = &hud_entries }) orelse return error.Layout;
        self.texture = texture;
        self.texture_view = texture_view;
        self.bind_group = bind_group;
        self.hud_bind_group = hud_bind_group;
        self.atlas_ready = true;
    }

    pub fn deinit(self: *Labels) void {
        self.free.release();
        self.hud.release();
        self.hud_verts.deinit(self.gpa);
        self.hud_idx.deinit(self.gpa);
        for (self.models.items) |*m| m.release();
        self.models.deinit(self.gpa);
        c.wgpuRenderPipelineRelease(self.pipeline);
        if (self.bind_group != null) c.wgpuBindGroupRelease(self.bind_group);
        if (self.hud_bind_group != null) c.wgpuBindGroupRelease(self.hud_bind_group);
        c.wgpuBufferRelease(self.hud_uniform_buf);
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
    fn appendText(self: *Labels, verts: *std.ArrayList(Vertex), idx: *std.ArrayList(u32), p: [3]f32, text: []const u8, scale: f32, centered: bool, color: u32) !void {
        try self.ensureAtlas(atlasSizeFor(self.style.px_height, scale));
        const k: f32 = 1; // the atlas is built at the display size
        const Pen = struct {
            labels: *Labels,
            verts: *std.ArrayList(Vertex),
            idx: *std.ArrayList(u32),
            p: [3]f32,
            k: f32,
            color: u32,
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
                        .{ .anchor = pen.p, .offset = .{ x0, y_top }, .uv = .{ ua, va }, .color = pen.color },
                        .{ .anchor = pen.p, .offset = .{ x1, y_top }, .uv = .{ ub, va }, .color = pen.color },
                        .{ .anchor = pen.p, .offset = .{ x1, y_bot }, .uv = .{ ub, vb }, .color = pen.color },
                        .{ .anchor = pen.p, .offset = .{ x0, y_bot }, .uv = .{ ua, vb }, .color = pen.color },
                    });
                    try pen.idx.appendSlice(self2.gpa, &.{ base, base + 2, base + 1, base, base + 3, base + 2 });
                }
                pen.x = @round(pen.x + g.advance * pen.k); // glyph boxes stay texel-aligned
            }
        };
        var pen: Pen = .{ .labels = self, .verts = verts, .idx = idx, .p = p, .k = k, .color = color, .x = @round(self.style.offset[0] * scale), .y = @round(self.style.offset[1] * scale) };
        if (centered) {
            try self.atlas.eachGlyph(text, &pen, Pen.measure);
            pen.x = @round(-pen.width / 2);
            pen.y = @round(self.style.px_height * scale * 0.6);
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
            // the label layer's explicit colors; automatic entries keep the uniform text color
            const color: u32 = if (s.label_color) |lc| (if (lc[i][3] != structure.label_auto_alpha) packColor(lc[i]) else 0) else 0;
            try self.appendText(&verts, &idx, s.atomPos(i), labelText(&tb, s, i, lab), scale, false, color);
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
        for (items) |it| try self.appendText(&verts, &idx, it.pos, it.text, scale, true, 0);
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
        self.ensureAtlas(self.atlas_px) catch return;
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

    // ---------------------------------------------------------------- HUD (legend, scale bar)

    pub const Hud = struct {
        legend: ?schemes.LegendInfo = null,
        /// Pixels per Å at the camera target (scale bar); 0 = no scale bar.
        px_per_angstrom: f32 = 0,
    };

    /// Solid quad in pixels (origin bottom-left, y up), color as sRGB bytes.
    fn appendQuad(self: *Labels, x: f32, y: f32, w: f32, h: f32, rgb: [3]u8, width: f32, height: f32) !void {
        const rgb_packed: f32 = @floatFromInt(@as(u32, rgb[0]) * 65536 + @as(u32, rgb[1]) * 256 + rgb[2]);
        const base: u32 = @intCast(self.hud_verts.items.len);
        // anchor = NDC of the quad's origin, offsets in px
        const ax = x / width * 2 - 1;
        const ay = y / height * 2 - 1;
        const corners = [4][2]f32{ .{ 0, 0 }, .{ w, 0 }, .{ w, h }, .{ 0, h } };
        for (corners) |cn| try self.hud_verts.append(self.gpa, .{ .anchor = .{ ax, ay, 0 }, .offset = cn, .uv = .{ rgb_packed, -1 } });
        try self.hud_idx.appendSlice(self.gpa, &.{ base, base + 1, base + 2, base, base + 2, base + 3 });
    }

    /// Text in pixels (origin bottom-left of the text, y up).
    fn appendScreenText(self: *Labels, x_in: f32, y_in: f32, text: []const u8, k: f32, width: f32, height: f32) !void {
        try self.ensureAtlas(self.atlas_px);
        // whole-pixel baseline: small text is crisper when its stems land on pixel columns
        const x = @round(x_in);
        const y = @round(y_in);
        const ax = x / width * 2 - 1;
        const ay = y / height * 2 - 1;
        const Pen = struct {
            labels: *Labels,
            anchor: [3]f32,
            k: f32,
            x: f32 = 0,
            fn emit(pen: *@This(), g: *const sdf_font.Glyph) anyerror!void {
                const self2 = pen.labels;
                const aw: f32 = @floatFromInt(self2.atlas.width);
                const ah: f32 = @floatFromInt(self2.atlas.height);
                if (g.x1 > g.x0 and g.y1 > g.y0) {
                    const gw = @as(f32, @floatFromInt(g.x1 - g.x0));
                    const gh = @as(f32, @floatFromInt(g.y1 - g.y0));
                    // baseline at the anchor: yoff is the glyph's top relative to the baseline (negative up)
                    const x0 = pen.x + g.xoff * pen.k;
                    const x1 = x0 + gw * pen.k;
                    const y_top = -g.yoff * pen.k;
                    const y_bot = y_top - gh * pen.k;
                    const ua = @as(f32, @floatFromInt(g.x0)) / aw;
                    const ub = @as(f32, @floatFromInt(g.x1)) / aw;
                    const va = @as(f32, @floatFromInt(g.y0)) / ah;
                    const vb = @as(f32, @floatFromInt(g.y1)) / ah;
                    const base: u32 = @intCast(self2.hud_verts.items.len);
                    try self2.hud_verts.appendSlice(self2.gpa, &.{
                        .{ .anchor = pen.anchor, .offset = .{ x0, y_top }, .uv = .{ ua, va } },
                        .{ .anchor = pen.anchor, .offset = .{ x1, y_top }, .uv = .{ ub, va } },
                        .{ .anchor = pen.anchor, .offset = .{ x1, y_bot }, .uv = .{ ub, vb } },
                        .{ .anchor = pen.anchor, .offset = .{ x0, y_bot }, .uv = .{ ua, vb } },
                    });
                    try self2.hud_idx.appendSlice(self2.gpa, &.{ base, base + 2, base + 1, base, base + 3, base + 2 });
                }
                pen.x = @round(pen.x + g.advance * pen.k); // glyph boxes stay texel-aligned
            }
        };
        var pen: Pen = .{ .labels = self, .anchor = .{ ax, ay, 0 }, .k = k };
        try self.atlas.eachGlyph(text, &pen, Pen.emit);
    }

    fn textWidth(self: *Labels, text: []const u8, k: f32) f32 {
        const Pen = struct {
            w: f32 = 0,
            k: f32,
            fn measure(pen: *@This(), g: *const sdf_font.Glyph) anyerror!void {
                pen.w += g.advance * pen.k;
            }
        };
        var pen: Pen = .{ .k = k };
        self.atlas.eachGlyph(text, &pen, Pen.measure) catch {};
        return pen.w;
    }

    /// Draw the legend / scale bar over the image. `scale` = px per logical px.
    pub fn drawHud(self: *Labels, pass: c.WGPURenderPassEncoder, width: u32, height: u32, bg: [3]f32, scale: f32, hud: Hud) void {
        if (hud.legend == null and hud.px_per_angstrom <= 0) return;
        self.ensureAtlas(atlasSizeFor(self.style.px_height, scale)) catch return;
        self.hud_verts.clearRetainingCapacity();
        self.hud_idx.clearRetainingCapacity();
        const w: f32 = @floatFromInt(width);
        const h: f32 = @floatFromInt(height);
        const s = scale;
        const k: f32 = 1; // HUD text at the label size (the atlas is built for it)
        const lum = 0.2126 * bg[0] + 0.7152 * bg[1] + 0.0722 * bg[2];
        const ink: [3]u8 = if (lum > 0.5) .{ 0x20, 0x24, 0x28 } else .{ 0xf0, 0xf0, 0xf0 };
        var buf: [32]u8 = undefined;
        if (hud.legend) |lg| {
            const bar_w = 12 * s;
            const bar_h = @min(160 * s, h * 0.5);
            const x = w - 22 * s - bar_w;
            const y = h - 30 * s - bar_h;
            const segs: usize = 32;
            for (0..segs) |i| {
                const t0: f32 = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(segs));
                const col = schemes.legendColor(lg.scheme, (t0 + 0.5 / @as(f32, @floatFromInt(segs)))) orelse continue;
                self.appendQuad(x, y + bar_h * t0, bar_w, bar_h / @as(f32, @floatFromInt(segs)) + 0.5, col, w, h) catch return;
            }
            // frame
            self.appendQuad(x - s, y - s, bar_w + 2 * s, s, ink, w, h) catch return;
            self.appendQuad(x - s, y + bar_h, bar_w + 2 * s, s, ink, w, h) catch return;
            self.appendQuad(x - s, y - s, s, bar_h + 2 * s, ink, w, h) catch return;
            self.appendQuad(x + bar_w, y - s, s, bar_h + 2 * s, ink, w, h) catch return;
            const hi_text = if (lg.scheme == .rainbow) "C" else std.fmt.bufPrint(&buf, "{d:.0}", .{lg.hi}) catch "";
            var lo_buf: [32]u8 = undefined;
            const lo_text = if (lg.scheme == .rainbow) "N" else std.fmt.bufPrint(&lo_buf, "{d:.0}", .{lg.lo}) catch "";
            self.appendScreenText(x - 6 * s - self.textWidth(hi_text, k), y + bar_h - 5 * s, hi_text, k, w, h) catch return;
            self.appendScreenText(x - 6 * s - self.textWidth(lo_text, k), y - 5 * s, lo_text, k, w, h) catch return;
            const title = lg.title();
            self.appendScreenText(x + bar_w - self.textWidth(title, k), y + bar_h + 8 * s, title, k, w, h) catch return;
        }
        if (hud.px_per_angstrom > 0) {
            // a round length that spans 60-140 logical px
            const candidates = [_]f32{ 1, 2, 5, 10, 20, 50, 100, 200, 500 };
            var len_a: f32 = 10;
            for (candidates) |cnd| {
                len_a = cnd;
                if (cnd * hud.px_per_angstrom >= 60 * s) break;
            }
            const len_px = len_a * hud.px_per_angstrom;
            const x = 24 * s;
            const y = 24 * s;
            self.appendQuad(x, y, len_px, 3 * s, ink, w, h) catch return;
            self.appendQuad(x, y, s, 8 * s, ink, w, h) catch return;
            self.appendQuad(x + len_px - s, y, s, 8 * s, ink, w, h) catch return;
            const text = std.fmt.bufPrint(&buf, "{d:.0} Å", .{len_a}) catch "";
            self.appendScreenText(x + (len_px - self.textWidth(text, k)) / 2, y + 12 * s, text, k, w, h) catch return;
        }
        if (self.hud_idx.items.len == 0) return;
        self.hud.release();
        self.uploadQuads(&self.hud, self.hud_verts.items, self.hud_idx.items) catch return;
        const u: Uniforms = .{
            .view = math.identity,
            .proj = math.identity,
            .viewport = .{ w, h, 1.0 / w, 1.0 / h },
            .color = .{ @as(f32, @floatFromInt(ink[0])) / 255.0, @as(f32, @floatFromInt(ink[1])) / 255.0, @as(f32, @floatFromInt(ink[2])) / 255.0, 1 },
            .halo = .{ bg[0], bg[1], bg[2], 0.0 },
            .params = .{ 0, 0.02, 1, 0 },
        };
        c.wgpuQueueWriteBuffer(self.gpu.queue, self.hud_uniform_buf, 0, &u, @sizeOf(Uniforms));
        c.wgpuRenderPassEncoderSetViewport(pass, 0, 0, w, h, 0, 1);
        c.wgpuRenderPassEncoderSetPipeline(pass, self.pipeline);
        c.wgpuRenderPassEncoderSetBindGroup(pass, 0, self.hud_bind_group, 0, null);
        self.drawSet(pass, self.hud);
    }

    fn drawSet(_: *Labels, pass: c.WGPURenderPassEncoder, m: ModelLabels) void {
        if (m.index_count == 0) return;
        c.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, m.vb, 0, c.wgpuBufferGetSize(m.vb));
        c.wgpuRenderPassEncoderSetIndexBuffer(pass, m.ib, c.WGPUIndexFormat_Uint32, 0, c.wgpuBufferGetSize(m.ib));
        c.wgpuRenderPassEncoderDrawIndexed(pass, m.index_count, 1, 0, 0, 0);
    }
};
