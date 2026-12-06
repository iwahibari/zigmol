//! Molecule renderer: impostor spheres/cylinders and screen-space lines drawn
//! from storage buffers (positions, colors, radii, instance index lists).
//! Also renders atom ids into an R32Uint target for picking.
const std = @import("std");
const c = @import("c");
const gpu_mod = @import("gpu.zig");
const Gpu = gpu_mod.Gpu;
const post = @import("post.zig");
const math = @import("math.zig");
const Camera = @import("camera.zig").Camera;
const structure = @import("../core/structure.zig");
const Structure = structure.Structure;
const elements = @import("../core/elements.zig");
const log = @import("../log.zig");
const cartoon = @import("cartoon.zig");
const overlay = @import("overlay.zig");
const geometry = @import("geometry.zig");

const shader_src = @embedFile("shaders/mol.wgsl");

pub const Rect = struct { x: u32, y: u32, w: u32, h: u32 };

pub const Style = geometry.Style;

/// std140 layout of the WGSL `Uniforms` struct.
const Uniforms = extern struct {
    view: [16]f32,
    proj: [16]f32,
    viewport: [4]f32,
    light_dir: [4]f32,
    params: [4]f32,
    camera: [4]f32,
};

const bind_count = 8;

/// GPU resources for one structure.
pub const ExtraMesh = struct {
    vb: c.WGPUBuffer = null,
    ib: c.WGPUBuffer = null,
    index_count: u32 = 0,

    fn release(m: *ExtraMesh) void {
        if (m.vb != null) c.wgpuBufferRelease(m.vb);
        if (m.ib != null) c.wgpuBufferRelease(m.ib);
        m.* = .{};
    }
};

pub const Model = struct {
    atom_count: u32 = 0,
    positions: c.WGPUBuffer = null,
    colors: c.WGPUBuffer = null,
    radii: c.WGPUBuffer = null,
    sphere_atoms: c.WGPUBuffer = null,
    bond_atoms: c.WGPUBuffer = null,
    line_atoms: c.WGPUBuffer = null,
    /// One u32 per atom: halo strength 0..255 (`glow`) | outline strength << 8 (`outline`), and
    /// the cartoon / surface layers when either differs from it (null: the meshes read `glow`).
    glow: c.WGPUBuffer = null,
    cartoon_glow: c.WGPUBuffer = null,
    surf_glow: c.WGPUBuffer = null,
    any_glow: bool = false,
    info: c.WGPUBuffer = null,
    mesh_vb: c.WGPUBuffer = null,
    mesh_ib: c.WGPUBuffer = null,
    /// Molecular surface mesh (built on a worker, set by `setSurface`); survives re-uploads.
    surf_vb: c.WGPUBuffer = null,
    surf_ib: c.WGPUBuffer = null,
    bind_group: c.WGPUBindGroup = null,
    /// Colors of the cartoon / surface meshes when they differ from the atom colors (a layer of
    /// Structure colored on its own): bind groups like `bind_group` with that buffer at binding 1.
    /// Null: the meshes read `colors`.
    cartoon_colors: c.WGPUBuffer = null,
    cartoon_bind_group: c.WGPUBindGroup = null,
    surf_colors: c.WGPUBuffer = null,
    surf_bind_group: c.WGPUBindGroup = null,
    /// Selected atoms that have no atom geometry are drawn as lines (same pipeline, a bind
    /// group whose line list is the selection's bonds); rebuilt whenever the selection changes.
    sel_line_atoms: c.WGPUBuffer = null,
    sel_bind_group: c.WGPUBindGroup = null,
    sel_line_count: u32 = 0,
    sphere_count: u32 = 0,
    bond_count: u32 = 0,
    line_count: u32 = 0,
    mesh_index_count: u32 = 0,
    surf_index_count: u32 = 0,
    /// Structure the surface mesh belongs to (pointer), so a model swap drops it.
    surf_key: usize = 0,
    /// Some atom has alpha < 255 in the surface layer: the surface is drawn blended after the
    /// composite instead. `atom_alpha` / `cartoon_alpha`: the atom and cartoon layers have
    /// see-through parts, blended there too (the shaders split the parts by alpha).
    surf_alpha: bool = false,
    atom_alpha: bool = false,
    cartoon_alpha: bool = false,
    /// `uploadModel` skipped the cartoon (large structure): the app builds it on a worker.
    cartoon_deferred: bool = false,
    /// Structure the buffers were built from (pointer): a re-upload of the same structure may
    /// keep its cartoon mesh while the worker rebuilds it.
    key: usize = 0,

    pub fn release(m: *Model) void {
        inline for (.{ "positions", "colors", "cartoon_colors", "surf_colors", "radii", "sphere_atoms", "bond_atoms", "line_atoms", "sel_line_atoms", "glow", "cartoon_glow", "surf_glow", "info", "mesh_vb", "mesh_ib" }) |f| {
            if (@field(m, f) != null) c.wgpuBufferRelease(@field(m, f));
        }
        inline for (.{ "bind_group", "cartoon_bind_group", "surf_bind_group", "sel_bind_group" }) |f| {
            if (@field(m, f) != null) c.wgpuBindGroupRelease(@field(m, f));
        }
        const keep_vb = m.surf_vb;
        const keep_ib = m.surf_ib;
        const keep_n = m.surf_index_count;
        const keep_key = m.surf_key;
        const key = m.key;
        m.* = .{ .surf_vb = keep_vb, .surf_ib = keep_ib, .surf_index_count = keep_n, .surf_key = keep_key, .key = key };
    }

    pub fn releaseSurface(m: *Model) void {
        if (m.surf_vb != null) c.wgpuBufferRelease(m.surf_vb);
        if (m.surf_ib != null) c.wgpuBufferRelease(m.surf_ib);
        m.surf_vb = null;
        m.surf_ib = null;
        m.surf_index_count = 0;
        m.surf_key = 0;
    }
};

pub const MolRenderer = struct {
    gpa: std.mem.Allocator,
    gpu: *Gpu,
    shader: c.WGPUShaderModule,
    uniform_layout: c.WGPUBindGroupLayout,
    model_layout: c.WGPUBindGroupLayout,
    pipeline_layout: c.WGPUPipelineLayout,
    uniform_buf: c.WGPUBuffer,
    uniform_group: c.WGPUBindGroup,
    pipe_sphere: c.WGPURenderPipeline,
    pipe_cyl: c.WGPURenderPipeline,
    pipe_line: c.WGPURenderPipeline,
    pick_sphere: c.WGPURenderPipeline,
    pick_cyl: c.WGPURenderPipeline,
    pick_line: c.WGPURenderPipeline,
    pipe_mesh: c.WGPURenderPipeline,
    pick_mesh: c.WGPURenderPipeline,
    pipe_overlay: c.WGPURenderPipeline,
    /// Depth-only pipelines for the shadow map (lines and overlays cast no shadow).
    shadow_sphere: c.WGPURenderPipeline,
    shadow_cyl: c.WGPURenderPipeline,
    shadow_mesh: c.WGPURenderPipeline,
    /// Transparent surfaces: blended into the final image, back faces then front faces.
    alpha_mesh_back: c.WGPURenderPipeline,
    alpha_mesh_front: c.WGPURenderPipeline,
    /// See-through atoms (color alpha < 1) and cartoon residues, blended the same way.
    alpha_sphere: c.WGPURenderPipeline,
    alpha_cyl: c.WGPURenderPipeline,
    alpha_cartoon_back: c.WGPURenderPipeline,
    alpha_cartoon_front: c.WGPURenderPipeline,
    /// Uniforms of the light's view (bind group 0 during drawShadow).
    shadow_uniform_buf: c.WGPUBuffer,
    shadow_uniform_group: c.WGPUBindGroup,
    /// Colored triangle meshes drawn after the models: 0 = plugin geometry, 1 = measurements.
    /// Overlay meshes: 0 plugin geometry, 1 measurements, 2 chain-break dashes.
    extras: [3]ExtraMesh = .{ .{}, .{}, .{} },
    pick_tex: c.WGPUTexture = null,
    pick_view: c.WGPUTextureView = null,
    /// Own depth target for the pick passes (headless runs have no swapchain depth).
    pick_depth_tex: c.WGPUTexture = null,
    pick_depth_view: c.WGPUTextureView = null,
    pick_w: u32 = 0,
    pick_h: u32 = 0,
    pick_buf: c.WGPUBuffer = null,
    /// pickAll: leave see-through surfaces out of the id buffer (they do not hide anything).
    pick_through_alpha: bool = false,
    style: Style = .{},
    /// Cartoon generation options (set by the app from the view settings before uploads).
    cartoon_opts: cartoon.Options = .{},
    /// Structures with at least this many residues get their cartoon from a worker (the app
    /// submits a cartoon job after `uploadModel`; see `cartoon_deferred`). maxInt = always inline.
    defer_cartoon_from: usize = 5_000,
    models: std.ArrayList(Model) = .empty,

    pub fn init(gpa: std.mem.Allocator, gpu: *Gpu) !MolRenderer {
        const dev = gpu.device;
        var wgsl: c.WGPUShaderSourceWGSL = .{
            .chain = .{ .sType = c.WGPUSType_ShaderSourceWGSL },
            .code = gpu_mod.str(shader_src),
        };
        const shader = c.wgpuDeviceCreateShaderModule(dev, &.{ .nextInChain = &wgsl.chain, .label = gpu_mod.str("mol") }) orelse return error.Shader;
        errdefer c.wgpuShaderModuleRelease(shader);

        // bind group layouts
        const uniform_entries = [_]c.WGPUBindGroupLayoutEntry{.{
            .binding = 0,
            .visibility = c.WGPUShaderStage_Vertex | c.WGPUShaderStage_Fragment,
            .buffer = .{ .type = c.WGPUBufferBindingType_Uniform, .minBindingSize = @sizeOf(Uniforms) },
        }};
        const uniform_layout = c.wgpuDeviceCreateBindGroupLayout(dev, &.{ .label = gpu_mod.str("uniforms"), .entryCount = 1, .entries = &uniform_entries }) orelse return error.Layout;
        errdefer c.wgpuBindGroupLayoutRelease(uniform_layout);
        var model_entries: [bind_count]c.WGPUBindGroupLayoutEntry = undefined;
        for (&model_entries, 0..) |*e, i| e.* = .{
            .binding = @intCast(i),
            .visibility = c.WGPUShaderStage_Vertex | c.WGPUShaderStage_Fragment,
            .buffer = .{ .type = if (i == 6) c.WGPUBufferBindingType_Uniform else c.WGPUBufferBindingType_ReadOnlyStorage },
        };
        const model_layout = c.wgpuDeviceCreateBindGroupLayout(dev, &.{ .label = gpu_mod.str("model"), .entryCount = bind_count, .entries = &model_entries }) orelse return error.Layout;
        errdefer c.wgpuBindGroupLayoutRelease(model_layout);
        const layouts = [_]c.WGPUBindGroupLayout{ uniform_layout, model_layout };
        const pipeline_layout = c.wgpuDeviceCreatePipelineLayout(dev, &.{ .label = gpu_mod.str("mol"), .bindGroupLayoutCount = 2, .bindGroupLayouts = &layouts }) orelse return error.Layout;
        errdefer c.wgpuPipelineLayoutRelease(pipeline_layout);

        const uniform_buf = c.wgpuDeviceCreateBuffer(dev, &.{ .label = gpu_mod.str("uniforms"), .usage = c.WGPUBufferUsage_Uniform | c.WGPUBufferUsage_CopyDst, .size = @sizeOf(Uniforms) }) orelse return error.Buffer;
        errdefer c.wgpuBufferRelease(uniform_buf);
        const ug_entries = [_]c.WGPUBindGroupEntry{.{ .binding = 0, .buffer = uniform_buf, .offset = 0, .size = @sizeOf(Uniforms) }};
        const uniform_group = c.wgpuDeviceCreateBindGroup(dev, &.{ .label = gpu_mod.str("uniforms"), .layout = uniform_layout, .entryCount = 1, .entries = &ug_entries }) orelse return error.Layout;
        errdefer c.wgpuBindGroupRelease(uniform_group);
        const shadow_uniform_buf = c.wgpuDeviceCreateBuffer(dev, &.{ .label = gpu_mod.str("shadow uniforms"), .usage = c.WGPUBufferUsage_Uniform | c.WGPUBufferUsage_CopyDst, .size = @sizeOf(Uniforms) }) orelse return error.Buffer;
        errdefer c.wgpuBufferRelease(shadow_uniform_buf);
        const sg_entries = [_]c.WGPUBindGroupEntry{.{ .binding = 0, .buffer = shadow_uniform_buf, .offset = 0, .size = @sizeOf(Uniforms) }};
        const shadow_uniform_group = c.wgpuDeviceCreateBindGroup(dev, &.{ .label = gpu_mod.str("shadow uniforms"), .layout = uniform_layout, .entryCount = 1, .entries = &sg_entries }) orelse return error.Layout;
        errdefer c.wgpuBindGroupRelease(shadow_uniform_group);

        var self: MolRenderer = .{
            .gpa = gpa,
            .gpu = gpu,
            .shader = shader,
            .uniform_layout = uniform_layout,
            .model_layout = model_layout,
            .pipeline_layout = pipeline_layout,
            .uniform_buf = uniform_buf,
            .uniform_group = uniform_group,
            .pipe_sphere = null,
            .pipe_cyl = null,
            .pipe_line = null,
            .pick_sphere = null,
            .pick_cyl = null,
            .pick_line = null,
            .pipe_mesh = null,
            .pick_mesh = null,
            .pipe_overlay = null,
            .shadow_sphere = null,
            .shadow_cyl = null,
            .shadow_mesh = null,
            .alpha_mesh_back = null,
            .alpha_mesh_front = null,
            .alpha_sphere = null,
            .alpha_cyl = null,
            .alpha_cartoon_back = null,
            .alpha_cartoon_front = null,
            .shadow_uniform_buf = shadow_uniform_buf,
            .shadow_uniform_group = shadow_uniform_group,
        };
        self.pipe_sphere = try self.makePipeline("vs_sphere", "fs_sphere", c.WGPUPrimitiveTopology_TriangleStrip, .color, false);
        self.pipe_cyl = try self.makePipeline("vs_cylinder", "fs_cylinder", c.WGPUPrimitiveTopology_TriangleList, .color, false);
        self.pipe_line = try self.makePipeline("vs_line", "fs_line", c.WGPUPrimitiveTopology_TriangleList, .color, false);
        self.pick_sphere = try self.makePipeline("vs_sphere", "fs_sphere_pick", c.WGPUPrimitiveTopology_TriangleStrip, .pick, false);
        self.pick_cyl = try self.makePipeline("vs_cylinder", "fs_cylinder_pick", c.WGPUPrimitiveTopology_TriangleList, .pick, false);
        self.pick_line = try self.makePipeline("vs_line", "fs_line_pick", c.WGPUPrimitiveTopology_TriangleList, .pick, false);
        self.pipe_mesh = try self.makePipeline("vs_mesh", "fs_mesh", c.WGPUPrimitiveTopology_TriangleList, .color, true);
        self.pick_mesh = try self.makePipeline("vs_mesh", "fs_mesh_pick", c.WGPUPrimitiveTopology_TriangleList, .pick, true);
        self.pipe_overlay = try self.makePipeline("vs_overlay", "fs_overlay", c.WGPUPrimitiveTopology_TriangleList, .color, true);
        self.shadow_sphere = try self.makePipeline("vs_sphere", "fs_sphere_shadow", c.WGPUPrimitiveTopology_TriangleStrip, .shadow, false);
        self.shadow_cyl = try self.makePipeline("vs_cylinder", "fs_cylinder_shadow", c.WGPUPrimitiveTopology_TriangleList, .shadow, false);
        self.shadow_mesh = try self.makePipeline("vs_mesh", "fs_mesh_shadow", c.WGPUPrimitiveTopology_TriangleList, .shadow, true);
        self.alpha_mesh_back = try self.makePipeline("vs_mesh", "fs_mesh_alpha", c.WGPUPrimitiveTopology_TriangleList, .alpha_back, true);
        self.alpha_mesh_front = try self.makePipeline("vs_mesh", "fs_mesh_alpha", c.WGPUPrimitiveTopology_TriangleList, .alpha_front, true);
        self.alpha_sphere = try self.makePipeline("vs_sphere", "fs_sphere_alpha", c.WGPUPrimitiveTopology_TriangleStrip, .alpha, false);
        self.alpha_cyl = try self.makePipeline("vs_cylinder", "fs_cylinder_alpha", c.WGPUPrimitiveTopology_TriangleList, .alpha, false);
        self.alpha_cartoon_back = try self.makePipeline("vs_mesh", "fs_mesh_alpha_part", c.WGPUPrimitiveTopology_TriangleList, .alpha_back, true);
        self.alpha_cartoon_front = try self.makePipeline("vs_mesh", "fs_mesh_alpha_part", c.WGPUPrimitiveTopology_TriangleList, .alpha_front, true);
        return self;
    }

    pub fn deinit(self: *MolRenderer) void {
        for (self.models.items) |*m| m.release();
        self.models.deinit(self.gpa);
        self.releasePickTargets();
        for (&self.extras) |*e| e.release();
        inline for (.{ "pipe_sphere", "pipe_cyl", "pipe_line", "pick_sphere", "pick_cyl", "pick_line", "pipe_mesh", "pick_mesh", "pipe_overlay", "shadow_sphere", "shadow_cyl", "shadow_mesh", "alpha_mesh_back", "alpha_mesh_front", "alpha_sphere", "alpha_cyl", "alpha_cartoon_back", "alpha_cartoon_front" }) |f| c.wgpuRenderPipelineRelease(@field(self, f));
        c.wgpuBindGroupRelease(self.shadow_uniform_group);
        c.wgpuBufferRelease(self.shadow_uniform_buf);
        c.wgpuBindGroupRelease(self.uniform_group);
        c.wgpuBufferRelease(self.uniform_buf);
        c.wgpuPipelineLayoutRelease(self.pipeline_layout);
        c.wgpuBindGroupLayoutRelease(self.model_layout);
        c.wgpuBindGroupLayoutRelease(self.uniform_layout);
        c.wgpuShaderModuleRelease(self.shader);
        self.* = undefined;
    }

    /// What a pipeline writes: the G-buffer, atom ids, depth only (shadow map), or a blended
    /// color over the final image (transparent surfaces; back and front faces separately).
    /// `alpha` = blended impostors (no culling), `alpha_back` / `alpha_front` = blended mesh faces.
    const PassMode = enum { color, pick, shadow, alpha, alpha_back, alpha_front };

    fn makePipeline(self: *MolRenderer, vs: [:0]const u8, fs: ?[:0]const u8, topology: c.WGPUPrimitiveTopology, mode: PassMode, mesh: bool) !c.WGPURenderPipeline {
        const for_pick = mode == .pick;
        const attrs = [_]c.WGPUVertexAttribute{
            .{ .format = c.WGPUVertexFormat_Float32x3, .offset = 0, .shaderLocation = 0 },
            .{ .format = c.WGPUVertexFormat_Float32x3, .offset = 12, .shaderLocation = 1 },
            .{ .format = c.WGPUVertexFormat_Uint32, .offset = 24, .shaderLocation = 2 },
        };
        const vb_layout: c.WGPUVertexBufferLayout = .{ .arrayStride = @sizeOf(cartoon.Vertex), .stepMode = c.WGPUVertexStepMode_Vertex, .attributeCount = attrs.len, .attributes = &attrs };
        const alpha = mode == .alpha or mode == .alpha_back or mode == .alpha_front;
        const blend: c.WGPUBlendState = if (alpha) .{
            .color = .{ .operation = c.WGPUBlendOperation_Add, .srcFactor = c.WGPUBlendFactor_SrcAlpha, .dstFactor = c.WGPUBlendFactor_OneMinusSrcAlpha },
            .alpha = .{ .operation = c.WGPUBlendOperation_Add, .srcFactor = c.WGPUBlendFactor_One, .dstFactor = c.WGPUBlendFactor_OneMinusSrcAlpha },
        } else .{
            .color = .{ .operation = c.WGPUBlendOperation_Add, .srcFactor = c.WGPUBlendFactor_One, .dstFactor = c.WGPUBlendFactor_Zero },
            .alpha = .{ .operation = c.WGPUBlendOperation_Add, .srcFactor = c.WGPUBlendFactor_One, .dstFactor = c.WGPUBlendFactor_Zero },
        };
        // Geometry renders into the G-buffer (color + normal); picking into R32Uint.
        const targets = [_]c.WGPUColorTargetState{
            .{ .format = if (for_pick) c.WGPUTextureFormat_R32Uint else post.color_format, .blend = if (for_pick) null else &blend, .writeMask = c.WGPUColorWriteMask_All },
            .{ .format = post.normal_format, .blend = null, .writeMask = c.WGPUColorWriteMask_All },
        };
        const fragment: c.WGPUFragmentState = .{
            .module = self.shader,
            .entryPoint = gpu_mod.str(fs orelse ""),
            .targetCount = switch (mode) { .color => 2, .pick, .alpha, .alpha_back, .alpha_front => 1, .shadow => 0 },
            .targets = if (mode == .shadow) null else &targets,
        };
        const stencil: c.WGPUStencilFaceState = .{ .compare = c.WGPUCompareFunction_Always, .failOp = c.WGPUStencilOperation_Keep, .depthFailOp = c.WGPUStencilOperation_Keep, .passOp = c.WGPUStencilOperation_Keep };
        const depth: c.WGPUDepthStencilState = .{
            .format = Gpu.depth_format,
            .depthWriteEnabled = if (alpha) c.WGPUOptionalBool_False else c.WGPUOptionalBool_True,
            .depthCompare = c.WGPUCompareFunction_Less,
            .stencilFront = stencil,
            .stencilBack = stencil,
            .stencilReadMask = 0,
            .stencilWriteMask = 0,
        };
        const desc: c.WGPURenderPipelineDescriptor = .{
            .label = gpu_mod.str(vs),
            .layout = self.pipeline_layout,
            .vertex = .{ .module = self.shader, .entryPoint = gpu_mod.str(vs), .bufferCount = if (mesh) 1 else 0, .buffers = if (mesh) &vb_layout else null },
            .primitive = .{ .topology = topology, .stripIndexFormat = c.WGPUIndexFormat_Undefined, .frontFace = c.WGPUFrontFace_CCW, .cullMode = switch (mode) {
                .alpha_back => c.WGPUCullMode_Front,
                .alpha_front => c.WGPUCullMode_Back,
                else => c.WGPUCullMode_None,
            } },
            .depthStencil = &depth,
            .multisample = .{ .count = 1, .mask = 0xFFFF_FFFF, .alphaToCoverageEnabled = 0 },
            .fragment = if (fs == null) null else &fragment,
        };
        return c.wgpuDeviceCreateRenderPipeline(self.gpu.device, &desc) orelse error.Pipeline;
    }

    // ------------------------------------------------------------ model upload

    fn makeStorage(self: *MolRenderer, label: [:0]const u8, bytes: []const u8) !c.WGPUBuffer {
        const size: u64 = @max(bytes.len, 4);
        const buf = c.wgpuDeviceCreateBuffer(self.gpu.device, &.{
            .label = gpu_mod.str(label),
            .usage = c.WGPUBufferUsage_Storage | c.WGPUBufferUsage_CopyDst,
            .size = (size + 3) / 4 * 4,
        }) orelse return error.Buffer;
        if (bytes.len > 0) c.wgpuQueueWriteBuffer(self.gpu.queue, buf, 0, bytes.ptr, bytes.len);
        return buf;
    }

    /// (Re)build all GPU data for structure `index` (positions, colors, radii, instance lists).
    /// Pick ids are numbered across models in order, so models must be uploaded in order.
    pub fn uploadModel(self: *MolRenderer, index: usize, s: *const Structure) !void {
        while (self.models.items.len <= index) try self.models.append(self.gpa, .{});
        var id_base: u32 = 0;
        for (self.models.items[0..index]) |pm| id_base += pm.atom_count;
        const m = &self.models.items[index];
        // the surface survives style changes of the same structure, not a model swap
        if (m.surf_key != @intFromPtr(s)) m.releaseSurface();
        // a large structure's cartoon is rebuilt on a worker: keep the previous mesh of the same
        // structure on screen meanwhile (a show/hide of another representation would otherwise
        // blank the cartoon for the job's duration)
        const defer_cartoon = s.residues.len >= self.defer_cartoon_from and anyCartoon(s);
        var keep_vb: c.WGPUBuffer = null;
        var keep_ib: c.WGPUBuffer = null;
        var keep_n: u32 = 0;
        if (defer_cartoon and m.key == @intFromPtr(s)) {
            keep_vb = m.mesh_vb;
            keep_ib = m.mesh_ib;
            keep_n = m.mesh_index_count;
            m.mesh_vb = null;
            m.mesh_ib = null;
        }
        m.release();
        m.key = @intFromPtr(s);
        const n = s.atomCount();
        m.atom_count = @intCast(n);

        // instance lists and radii from the per-atom representation mask
        var geo = try geometry.build(self.gpa, s, self.style);
        defer geo.deinit(self.gpa);
        const radii = geo.radii;
        const sphere_atoms = geo.sphere_atoms;
        const bond_atoms = geo.bond_atoms;
        const line_atoms = geo.line_atoms;

        m.positions = try self.makeStorage("positions", std.mem.sliceAsBytes(s.coords()));
        m.colors = try self.makeStorage("colors", std.mem.sliceAsBytes(s.atom_color));
        m.radii = try self.makeStorage("radii", std.mem.sliceAsBytes(radii));
        m.sphere_atoms = try self.makeStorage("sphere_atoms", std.mem.sliceAsBytes(sphere_atoms.items));
        m.bond_atoms = try self.makeStorage("bond_atoms", std.mem.sliceAsBytes(bond_atoms.items));
        m.line_atoms = try self.makeStorage("line_atoms", std.mem.sliceAsBytes(line_atoms.items));
        m.glow = c.wgpuDeviceCreateBuffer(self.gpu.device, &.{ .label = gpu_mod.str("glow"), .usage = c.WGPUBufferUsage_Storage | c.WGPUBufferUsage_CopyDst, .size = @max(n, 1) * 4 }) orelse return error.Buffer;
        m.cartoon_deferred = false;
        if (defer_cartoon) {
            m.mesh_vb = keep_vb;
            m.mesh_ib = keep_ib;
            m.mesh_index_count = keep_n;
            m.cartoon_deferred = true;
        } else try self.buildCartoon(m, s, false);
        const info = [4]u32{ id_base, 0, 0, 0 };
        m.info = c.wgpuDeviceCreateBuffer(self.gpu.device, &.{ .label = gpu_mod.str("model_info"), .usage = c.WGPUBufferUsage_Uniform | c.WGPUBufferUsage_CopyDst, .size = 16 }) orelse return error.Buffer;
        c.wgpuQueueWriteBuffer(self.gpu.queue, m.info, 0, &info, 16);
        m.sphere_count = @intCast(sphere_atoms.items.len);
        m.bond_count = @intCast(bond_atoms.items.len / 2);
        m.line_count = @intCast(line_atoms.items.len / 2);

        m.bind_group = try self.modelBindGroup(m, m.colors, m.line_atoms, m.glow, "model");
        try self.setLayerColors(m, .cartoon, s.cartoon_color);
        try self.setLayerColors(m, .surface, s.surface_color);
        try self.updateSelectionLines(index, s);
        try self.updateEffects(index, s);
    }

    /// A bind group over the model's buffers with `colors` at binding 1, `lines` at 5 and `glow` at 7.
    fn modelBindGroup(self: *MolRenderer, m: *const Model, colors: c.WGPUBuffer, lines: c.WGPUBuffer, glow: c.WGPUBuffer, label: [:0]const u8) !c.WGPUBindGroup {
        const entries = [bind_count]c.WGPUBindGroupEntry{
            .{ .binding = 0, .buffer = m.positions, .offset = 0, .size = c.wgpuBufferGetSize(m.positions) },
            .{ .binding = 1, .buffer = colors, .offset = 0, .size = c.wgpuBufferGetSize(colors) },
            .{ .binding = 2, .buffer = m.radii, .offset = 0, .size = c.wgpuBufferGetSize(m.radii) },
            .{ .binding = 3, .buffer = m.sphere_atoms, .offset = 0, .size = c.wgpuBufferGetSize(m.sphere_atoms) },
            .{ .binding = 4, .buffer = m.bond_atoms, .offset = 0, .size = c.wgpuBufferGetSize(m.bond_atoms) },
            .{ .binding = 5, .buffer = lines, .offset = 0, .size = c.wgpuBufferGetSize(lines) },
            .{ .binding = 6, .buffer = m.info, .offset = 0, .size = 16 },
            .{ .binding = 7, .buffer = glow, .offset = 0, .size = c.wgpuBufferGetSize(glow) },
        };
        return c.wgpuDeviceCreateBindGroup(self.gpu.device, &.{ .label = gpu_mod.str(label), .layout = self.model_layout, .entryCount = bind_count, .entries = &entries }) orelse return error.Layout;
    }

    const MeshLayer = enum { cartoon, surface };

    /// Give the cartoon or surface mesh its own colors (null: back to the atom colors).
    fn setLayerColors(self: *MolRenderer, m: *Model, layer: MeshLayer, colors: ?[]const [4]u8) !void {
        const buf = switch (layer) {
            .cartoon => &m.cartoon_colors,
            .surface => &m.surf_colors,
        };
        const cols = colors orelse {
            if (buf.* != null) {
                c.wgpuBufferRelease(buf.*);
                buf.* = null;
                try self.refreshLayerGroup(m, layer);
            }
            return;
        };
        if (cols.len != m.atom_count or m.bind_group == null) return;
        if (buf.* != null) {
            c.wgpuQueueWriteBuffer(self.gpu.queue, buf.*, 0, cols.ptr, cols.len * 4);
            return;
        }
        buf.* = try self.makeStorage(if (layer == .cartoon) "cartoon colors" else "surface colors", std.mem.sliceAsBytes(cols));
        try self.refreshLayerGroup(m, layer);
    }

    /// Give the cartoon or surface mesh its own glow / outline words (null: back to the atoms').
    fn setLayerGlow(self: *MolRenderer, m: *Model, layer: MeshLayer, glow: ?[]const u8, outline: ?[]const u8) !void {
        const buf = switch (layer) {
            .cartoon => &m.cartoon_glow,
            .surface => &m.surf_glow,
        };
        if (glow == null and outline == null) {
            if (buf.* != null) {
                c.wgpuBufferRelease(buf.*);
                buf.* = null;
                try self.refreshLayerGroup(m, layer);
            }
            return;
        }
        if (m.bind_group == null) return;
        const fresh = buf.* == null;
        if (fresh) buf.* = c.wgpuDeviceCreateBuffer(self.gpu.device, &.{ .label = gpu_mod.str(if (layer == .cartoon) "cartoon glow" else "surface glow"), .usage = c.WGPUBufferUsage_Storage | c.WGPUBufferUsage_CopyDst, .size = @max(m.atom_count, 1) * 4 }) orelse return error.Buffer;
        try self.writeGlow(buf.*, glow, outline, m.atom_count);
        if (fresh) try self.refreshLayerGroup(m, layer);
    }

    /// Rebuild the layer's bind group from whichever of its own buffers exist (none: the mesh
    /// reads the atom buffers through `bind_group`).
    fn refreshLayerGroup(self: *MolRenderer, m: *Model, layer: MeshLayer) !void {
        const group = switch (layer) {
            .cartoon => &m.cartoon_bind_group,
            .surface => &m.surf_bind_group,
        };
        if (group.* != null) c.wgpuBindGroupRelease(group.*);
        group.* = null;
        const colors = switch (layer) {
            .cartoon => m.cartoon_colors,
            .surface => m.surf_colors,
        };
        const glow = switch (layer) {
            .cartoon => m.cartoon_glow,
            .surface => m.surf_glow,
        };
        if (colors == null and glow == null) return;
        group.* = try self.modelBindGroup(m, colors orelse m.colors, m.line_atoms, glow orelse m.glow, if (layer == .cartoon) "model cartoon" else "model surface");
    }

    /// Upload per-atom glow and outline strengths packed as one u32 each (glow | outline << 8;
    /// a missing array is zero).
    fn writeGlow(self: *MolRenderer, buf: c.WGPUBuffer, glow: ?[]const u8, outline: ?[]const u8, n: u32) !void {
        const words = try self.gpa.alloc(u32, @max(n, 1));
        defer self.gpa.free(words);
        @memset(words, 0);
        if (glow) |g| if (g.len == n) {
            for (g, 0..) |v, i| words[i] = v;
        };
        if (outline) |o| if (o.len == n) {
            for (o, 0..) |v, i| words[i] |= @as(u32, v) << 8;
        };
        c.wgpuQueueWriteBuffer(self.gpu.queue, buf, 0, words.ptr, words.len * 4);
    }

    fn anyGlowIn(glow: []const u8) bool {
        for (glow) |g| if (g != 0) return true;
        return false;
    }

    fn anyCartoon(s: *const Structure) bool {
        for (s.atom_repr) |r| if (r.cartoon) return true;
        return false;
    }

    /// Models whose cartoon is still to come from a worker (cleared by setCartoonMesh).
    pub fn cartoonDeferred(self: *const MolRenderer, index: usize) bool {
        return index < self.models.items.len and self.models.items[index].cartoon_deferred;
    }

    /// (Re)build the cartoon mesh buffers of `m` from the structure's current frame.
    fn buildCartoon(self: *MolRenderer, m: *Model, s: *const Structure, _: bool) !void {
        if (!anyCartoon(s)) return try self.uploadCartoon(m, &.{}, &.{});
        var copts = cartoon.Options.forResidueCount(s.residues.len);
        copts.xsection = self.cartoon_opts.xsection;
        copts.helix_width = self.cartoon_opts.helix_width;
        copts.strand_width = self.cartoon_opts.strand_width;
        copts.arrow_width = self.cartoon_opts.arrow_width;
        copts.thickness = self.cartoon_opts.thickness;
        copts.pipe_radius = self.cartoon_opts.pipe_radius;
        copts.trace = self.cartoon_opts.trace;
        var mesh = try cartoon.build(self.gpa, s, copts);
        defer mesh.deinit(self.gpa);
        try self.uploadCartoon(m, mesh.vertices.items, mesh.indices.items);
    }

    fn uploadCartoon(self: *MolRenderer, m: *Model, vertices: []const cartoon.Vertex, indices: []const u32) !void {
        if (m.mesh_vb != null) c.wgpuBufferRelease(m.mesh_vb);
        if (m.mesh_ib != null) c.wgpuBufferRelease(m.mesh_ib);
        m.mesh_vb = null;
        m.mesh_ib = null;
        m.mesh_index_count = 0;
        if (indices.len == 0) return;
        const vbytes = std.mem.sliceAsBytes(vertices);
        m.mesh_vb = c.wgpuDeviceCreateBuffer(self.gpu.device, &.{ .label = gpu_mod.str("cartoon vb"), .usage = c.WGPUBufferUsage_Vertex | c.WGPUBufferUsage_CopyDst, .size = vbytes.len }) orelse return error.Buffer;
        c.wgpuQueueWriteBuffer(self.gpu.queue, m.mesh_vb, 0, vbytes.ptr, vbytes.len);
        const ibytes = std.mem.sliceAsBytes(indices);
        m.mesh_ib = c.wgpuDeviceCreateBuffer(self.gpu.device, &.{ .label = gpu_mod.str("cartoon ib"), .usage = c.WGPUBufferUsage_Index | c.WGPUBufferUsage_CopyDst, .size = ibytes.len }) orelse return error.Buffer;
        c.wgpuQueueWriteBuffer(self.gpu.queue, m.mesh_ib, 0, ibytes.ptr, ibytes.len);
        m.mesh_index_count = @intCast(indices.len);
    }

    /// Replace the cartoon mesh of model `index` with one built elsewhere (cartoon_jobs).
    pub fn setCartoonMesh(self: *MolRenderer, index: usize, vertices: []const cartoon.Vertex, indices: []const u32) !void {
        if (index < self.models.items.len) self.models.items[index].cartoon_deferred = false;
        if (index >= self.models.items.len) return;
        try self.uploadCartoon(&self.models.items[index], vertices, indices);
    }

    /// New coordinates for model `index` (trajectory frame): positions, plus the cartoon mesh
    /// when `rebuild_cartoon` (playback leaves that to cartoon_jobs).
    pub fn updateCoords(self: *MolRenderer, index: usize, s: *const Structure, coords: []const f32, rebuild_cartoon: bool) !void {
        self.updatePositions(index, coords);
        if (index >= self.models.items.len or !rebuild_cartoon) return;
        try self.buildCartoon(&self.models.items[index], s, false);
    }

    /// Lines for the selected atoms that are not drawn as atoms (hidden or cartoon-only): the
    /// bonds touching a selected atom that no stick or line already shows.
    pub fn updateSelectionLines(self: *MolRenderer, index: usize, s: *const Structure) !void {
        if (index >= self.models.items.len) return;
        const m = &self.models.items[index];
        if (m.bind_group == null) return;
        var list = try geometry.selectionLines(self.gpa, s);
        defer list.deinit(self.gpa);
        if (m.sel_line_atoms != null) c.wgpuBufferRelease(m.sel_line_atoms);
        if (m.sel_bind_group != null) c.wgpuBindGroupRelease(m.sel_bind_group);
        m.sel_line_atoms = null;
        m.sel_bind_group = null;
        m.sel_line_count = @intCast(list.items.len / 2);
        if (m.sel_line_count == 0) return;
        m.sel_line_atoms = try self.makeStorage("sel_line_atoms", std.mem.sliceAsBytes(list.items));
        m.sel_bind_group = try self.modelBindGroup(m, m.colors, m.sel_line_atoms, m.glow, "model selection");
    }

    /// Replace the surface mesh of model `index` (empty = none). Same vertex layout as the cartoon.
    pub fn setSurface(self: *MolRenderer, index: usize, key: usize, vertices: []const cartoon.Vertex, indices: []const u32) !void {
        while (self.models.items.len <= index) try self.models.append(self.gpa, .{});
        const m = &self.models.items[index];
        m.releaseSurface();
        if (indices.len == 0) return;
        m.surf_key = key;
        const vbytes = std.mem.sliceAsBytes(vertices);
        m.surf_vb = c.wgpuDeviceCreateBuffer(self.gpu.device, &.{ .label = gpu_mod.str("surface vb"), .usage = c.WGPUBufferUsage_Vertex | c.WGPUBufferUsage_CopyDst, .size = vbytes.len }) orelse return error.Buffer;
        c.wgpuQueueWriteBuffer(self.gpu.queue, m.surf_vb, 0, vbytes.ptr, vbytes.len);
        const ibytes = std.mem.sliceAsBytes(indices);
        m.surf_ib = c.wgpuDeviceCreateBuffer(self.gpu.device, &.{ .label = gpu_mod.str("surface ib"), .usage = c.WGPUBufferUsage_Index | c.WGPUBufferUsage_CopyDst, .size = ibytes.len }) orelse return error.Buffer;
        c.wgpuQueueWriteBuffer(self.gpu.queue, m.surf_ib, 0, ibytes.ptr, ibytes.len);
        m.surf_index_count = @intCast(indices.len);
    }

    pub fn hasSurface(self: *const MolRenderer, index: usize) bool {
        return index < self.models.items.len and self.models.items[index].surf_index_count > 0;
    }

    /// Re-upload only the colors (selection highlight, color commands): the atom colors, and
    /// the cartoon / surface layers when they have their own (null: the meshes use the atom colors).
    pub fn updateColors(self: *MolRenderer, index: usize, colors: []const [4]u8, cartoon_colors: ?[]const [4]u8, surface_colors: ?[]const [4]u8) void {
        if (index >= self.models.items.len) return;
        const m = &self.models.items[index];
        if (m.colors == null or colors.len != m.atom_count) return;
        c.wgpuQueueWriteBuffer(self.gpu.queue, m.colors, 0, colors.ptr, colors.len * 4);
        self.setLayerColors(m, .cartoon, cartoon_colors) catch {};
        self.setLayerColors(m, .surface, surface_colors) catch {};
        m.surf_alpha = anyAlpha(surface_colors orelse colors);
        m.cartoon_alpha = anyAlpha(cartoon_colors orelse colors);
        m.atom_alpha = anyAlpha(colors);
    }

    fn anyAlpha(colors: []const [4]u8) bool {
        for (colors) |col| if (col[3] < 255) return true;
        return false;
    }

    /// Upload the per-atom glow and outline strengths: the atoms', and the cartoon / surface
    /// layers when either has its own (a layer with only one of them borrows the atoms' other).
    pub fn updateEffects(self: *MolRenderer, index: usize, s: *const Structure) !void {
        if (index >= self.models.items.len) return;
        const m = &self.models.items[index];
        if (m.glow == null or s.atom_glow.len != m.atom_count) return;
        try self.writeGlow(m.glow, s.atom_glow, s.atom_outline, m.atom_count);
        inline for (.{ MeshLayer.cartoon, MeshLayer.surface }) |ml| {
            const layer: structure.Layer = if (ml == .cartoon) .cartoon else .surface;
            const own_glow = s.layerAttrOwn(.glow, layer);
            const own_outline = s.layerAttrOwn(.outline, layer);
            if (own_glow == null and own_outline == null) {
                try self.setLayerGlow(m, ml, null, null);
            } else {
                try self.setLayerGlow(m, ml, own_glow orelse s.atom_glow, own_outline orelse s.atom_outline);
            }
        }
        m.any_glow = anyGlowIn(s.atom_glow) or anyGlowIn(s.layerAttr(.glow, .cartoon)) or anyGlowIn(s.layerAttr(.glow, .surface));
    }

    /// Some atom glows: the post pass runs the halo blur.
    pub fn anyGlow(self: *const MolRenderer) bool {
        for (self.models.items) |m| if (m.any_glow) return true;
        return false;
    }

    /// Any model with something to draw blended (see drawTransparent).
    pub fn anyTransparent(self: *const MolRenderer) bool {
        for (self.models.items) |m| {
            if (m.surf_alpha and m.surf_index_count > 0) return true;
            if (m.cartoon_alpha and m.mesh_index_count > 0) return true;
            if (m.atom_alpha and (m.sphere_count > 0 or m.bond_count > 0)) return true;
        }
        return false;
    }

    /// Draw the transparent surfaces into the overlay pass (final image + scene depth, no
    /// depth writes): back faces first, then front faces, so a closed surface reads correctly
    /// without sorting. Uses the uniforms written by the last `draw`.
    pub fn drawTransparent(self: *MolRenderer, pass: c.WGPURenderPassEncoder, rect: Rect) void {
        c.wgpuRenderPassEncoderSetViewport(pass, @floatFromInt(rect.x), @floatFromInt(rect.y), @floatFromInt(rect.w), @floatFromInt(rect.h), 0, 1);
        c.wgpuRenderPassEncoderSetScissorRect(pass, rect.x, rect.y, rect.w, rect.h);
        c.wgpuRenderPassEncoderSetBindGroup(pass, 0, self.uniform_group, 0, null);
        for (self.models.items) |*m| {
            if (m.bind_group == null) continue;
            // see-through atoms (the shaders keep the opaque ones out of this pass)
            if (m.atom_alpha) {
                c.wgpuRenderPassEncoderSetBindGroup(pass, 1, m.bind_group, 0, null);
                if (m.sphere_count > 0) {
                    c.wgpuRenderPassEncoderSetPipeline(pass, self.alpha_sphere);
                    c.wgpuRenderPassEncoderDraw(pass, 4, m.sphere_count, 0, 0);
                }
                if (m.bond_count > 0) {
                    c.wgpuRenderPassEncoderSetPipeline(pass, self.alpha_cyl);
                    c.wgpuRenderPassEncoderDraw(pass, 36, m.bond_count, 0, 0);
                }
            }
            if (m.cartoon_alpha and m.mesh_index_count > 0) {
                c.wgpuRenderPassEncoderSetBindGroup(pass, 1, if (m.cartoon_bind_group != null) m.cartoon_bind_group else m.bind_group, 0, null);
                c.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, m.mesh_vb, 0, c.wgpuBufferGetSize(m.mesh_vb));
                c.wgpuRenderPassEncoderSetIndexBuffer(pass, m.mesh_ib, c.WGPUIndexFormat_Uint32, 0, c.wgpuBufferGetSize(m.mesh_ib));
                c.wgpuRenderPassEncoderSetPipeline(pass, self.alpha_cartoon_back);
                c.wgpuRenderPassEncoderDrawIndexed(pass, m.mesh_index_count, 1, 0, 0, 0);
                c.wgpuRenderPassEncoderSetPipeline(pass, self.alpha_cartoon_front);
                c.wgpuRenderPassEncoderDrawIndexed(pass, m.mesh_index_count, 1, 0, 0, 0);
            }
            if (!m.surf_alpha or m.surf_index_count == 0) continue;
            c.wgpuRenderPassEncoderSetBindGroup(pass, 1, if (m.surf_bind_group != null) m.surf_bind_group else m.bind_group, 0, null);
            c.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, m.surf_vb, 0, c.wgpuBufferGetSize(m.surf_vb));
            c.wgpuRenderPassEncoderSetIndexBuffer(pass, m.surf_ib, c.WGPUIndexFormat_Uint32, 0, c.wgpuBufferGetSize(m.surf_ib));
            c.wgpuRenderPassEncoderSetPipeline(pass, self.alpha_mesh_back);
            c.wgpuRenderPassEncoderDrawIndexed(pass, m.surf_index_count, 1, 0, 0, 0);
            c.wgpuRenderPassEncoderSetPipeline(pass, self.alpha_mesh_front);
            c.wgpuRenderPassEncoderDrawIndexed(pass, m.surf_index_count, 1, 0, 0, 0);
        }
    }

    /// Re-upload only the coordinates (frame change).
    pub fn updatePositions(self: *MolRenderer, index: usize, coords: []const f32) void {
        if (index >= self.models.items.len) return;
        const m = &self.models.items[index];
        if (m.positions == null or coords.len != m.atom_count * 3) return;
        c.wgpuQueueWriteBuffer(self.gpu.queue, m.positions, 0, coords.ptr, coords.len * 4);
    }

    pub fn removeModel(self: *MolRenderer, index: usize) void {
        if (index >= self.models.items.len) return;
        self.models.items[index].releaseSurface();
        self.models.items[index].release();
        _ = self.models.orderedRemove(index);
    }

    // ------------------------------------------------------------ drawing

    fn writeUniforms(self: *MolRenderer, camera: *const Camera, rect: Rect, proj: ?math.Mat4) void {
        const aspect = @as(f32, @floatFromInt(@max(rect.w, 1))) / @as(f32, @floatFromInt(@max(rect.h, 1)));
        const u: Uniforms = .{
            .view = camera.viewMatrix(),
            .proj = proj orelse camera.projMatrix(aspect),
            .viewport = .{ @floatFromInt(rect.x), @floatFromInt(rect.y), @floatFromInt(rect.w), @floatFromInt(rect.h) },
            .light_dir = .{ Style.light_dir[0], Style.light_dir[1], Style.light_dir[2], self.style.ambient },
            .params = .{ self.style.stick_radius, self.style.line_width_px, self.style.specular, 0 },
            .camera = .{ camera.near(), camera.far(), if (camera.ortho) 1 else 0, 0 },
        };
        c.wgpuQueueWriteBuffer(self.gpu.queue, self.uniform_buf, 0, &u, @sizeOf(Uniforms));
    }

    fn drawModels(self: *MolRenderer, pass: c.WGPURenderPassEncoder, rect: Rect, mode: PassMode) void {
        const for_pick = mode == .pick;
        const shadow = mode == .shadow;
        c.wgpuRenderPassEncoderSetViewport(pass, @floatFromInt(rect.x), @floatFromInt(rect.y), @floatFromInt(rect.w), @floatFromInt(rect.h), 0, 1);
        c.wgpuRenderPassEncoderSetScissorRect(pass, rect.x, rect.y, rect.w, rect.h);
        c.wgpuRenderPassEncoderSetBindGroup(pass, 0, if (shadow) self.shadow_uniform_group else self.uniform_group, 0, null);
        const pipe_mesh = switch (mode) { .color => self.pipe_mesh, .pick => self.pick_mesh, .shadow => self.shadow_mesh, .alpha, .alpha_back, .alpha_front => unreachable };
        for (self.models.items) |*m| {
            if (m.bind_group == null) continue;
            c.wgpuRenderPassEncoderSetBindGroup(pass, 1, m.bind_group, 0, null);
            if (m.sphere_count > 0) {
                c.wgpuRenderPassEncoderSetPipeline(pass, switch (mode) { .color => self.pipe_sphere, .pick => self.pick_sphere, .shadow => self.shadow_sphere, .alpha, .alpha_back, .alpha_front => unreachable });
                c.wgpuRenderPassEncoderDraw(pass, 4, m.sphere_count, 0, 0);
            }
            if (m.bond_count > 0) {
                c.wgpuRenderPassEncoderSetPipeline(pass, switch (mode) { .color => self.pipe_cyl, .pick => self.pick_cyl, .shadow => self.shadow_cyl, .alpha, .alpha_back, .alpha_front => unreachable });
                c.wgpuRenderPassEncoderDraw(pass, 36, m.bond_count, 0, 0);
            }
            if (m.line_count > 0 and !shadow) {
                c.wgpuRenderPassEncoderSetPipeline(pass, if (for_pick) self.pick_line else self.pipe_line);
                c.wgpuRenderPassEncoderDraw(pass, 6, m.line_count * 2, 0, 0);
            }
            if (m.sel_line_count > 0 and m.sel_bind_group != null and !shadow) {
                c.wgpuRenderPassEncoderSetBindGroup(pass, 1, m.sel_bind_group, 0, null);
                c.wgpuRenderPassEncoderSetPipeline(pass, if (for_pick) self.pick_line else self.pipe_line);
                c.wgpuRenderPassEncoderDraw(pass, 6, m.sel_line_count * 2, 0, 0);
                c.wgpuRenderPassEncoderSetBindGroup(pass, 1, m.bind_group, 0, null);
            }
            if (m.mesh_index_count > 0) {
                // the meshes read their own color layer when the structure has one
                if (m.cartoon_bind_group != null) c.wgpuRenderPassEncoderSetBindGroup(pass, 1, m.cartoon_bind_group, 0, null);
                c.wgpuRenderPassEncoderSetPipeline(pass, pipe_mesh);
                c.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, m.mesh_vb, 0, c.wgpuBufferGetSize(m.mesh_vb));
                c.wgpuRenderPassEncoderSetIndexBuffer(pass, m.mesh_ib, c.WGPUIndexFormat_Uint32, 0, c.wgpuBufferGetSize(m.mesh_ib));
                c.wgpuRenderPassEncoderDrawIndexed(pass, m.mesh_index_count, 1, 0, 0, 0);
            }
            if (m.surf_index_count > 0 and !(m.surf_alpha and (mode != .pick or self.pick_through_alpha))) {
                c.wgpuRenderPassEncoderSetBindGroup(pass, 1, if (m.surf_bind_group != null) m.surf_bind_group else m.bind_group, 0, null);
                c.wgpuRenderPassEncoderSetPipeline(pass, pipe_mesh);
                c.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, m.surf_vb, 0, c.wgpuBufferGetSize(m.surf_vb));
                c.wgpuRenderPassEncoderSetIndexBuffer(pass, m.surf_ib, c.WGPUIndexFormat_Uint32, 0, c.wgpuBufferGetSize(m.surf_ib));
                c.wgpuRenderPassEncoderDrawIndexed(pass, m.surf_index_count, 1, 0, 0, 0);
            }
        }
    }

    /// Upload an extra mesh (plugin geometry, measurement dashes); empty slices clear it.
    pub fn setExtra(self: *MolRenderer, slot: usize, vertices: []const overlay.Vertex, indices: []const u32) void {
        const e = &self.extras[slot];
        e.release();
        if (indices.len == 0) return;
        const vbytes = std.mem.sliceAsBytes(vertices);
        e.vb = c.wgpuDeviceCreateBuffer(self.gpu.device, &.{ .label = gpu_mod.str("extra vb"), .usage = c.WGPUBufferUsage_Vertex | c.WGPUBufferUsage_CopyDst, .size = vbytes.len }) orelse return;
        c.wgpuQueueWriteBuffer(self.gpu.queue, e.vb, 0, vbytes.ptr, vbytes.len);
        const ibytes = std.mem.sliceAsBytes(indices);
        e.ib = c.wgpuDeviceCreateBuffer(self.gpu.device, &.{ .label = gpu_mod.str("extra ib"), .usage = c.WGPUBufferUsage_Index | c.WGPUBufferUsage_CopyDst, .size = ibytes.len }) orelse return;
        c.wgpuQueueWriteBuffer(self.gpu.queue, e.ib, 0, ibytes.ptr, ibytes.len);
        e.index_count = @intCast(indices.len);
    }

    /// Record the scene into `pass` (a pass with the main depth attachment), viewport `rect` in pixels.
    pub fn draw(self: *MolRenderer, pass: c.WGPURenderPassEncoder, camera: *const Camera, rect: Rect) void {
        self.drawProj(pass, camera, rect, null);
    }

    /// `draw` with an explicit projection (tiled image export).
    pub fn drawProj(self: *MolRenderer, pass: c.WGPURenderPassEncoder, camera: *const Camera, rect: Rect, proj: ?math.Mat4) void {
        if (rect.w == 0 or rect.h == 0) return;
        self.writeUniforms(camera, rect, proj);
        self.drawModels(pass, rect, .color);
        if (self.models.items.len == 0) return;
        for (self.extras) |e| {
            if (e.index_count == 0) continue;
            // the overlay pipeline shares the model bind group layout; any model's group satisfies it
            c.wgpuRenderPassEncoderSetBindGroup(pass, 1, self.models.items[0].bind_group, 0, null);
            c.wgpuRenderPassEncoderSetPipeline(pass, self.pipe_overlay);
            c.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, e.vb, 0, c.wgpuBufferGetSize(e.vb));
            c.wgpuRenderPassEncoderSetIndexBuffer(pass, e.ib, c.WGPUIndexFormat_Uint32, 0, c.wgpuBufferGetSize(e.ib));
            c.wgpuRenderPassEncoderDrawIndexed(pass, e.index_count, 1, 0, 0, 0);
        }
    }

    // ------------------------------------------------------------ shadow map

    /// Render the scene's depth from the light into `target` (a `size`×`size` Depth32Float
    /// view) with an orthographic frustum around the bounding sphere (`center` in world
    /// space, `radius`). Returns the matrix that takes camera view-space points to the
    /// light's clip space, which post.wgsl uses to look the shadow up. The light direction
    /// is fixed in view space (Style.light_dir), so the frustum turns with the camera.
    pub fn drawShadow(self: *MolRenderer, encoder: c.WGPUCommandEncoder, camera: *const Camera, center: math.Vec3, radius: f32, target: c.WGPUTextureView, size: u32) math.Mat4 {
        const ld = math.normalize(.{ Style.light_dir[0], Style.light_dir[1], Style.light_dir[2] });
        var up = math.vec3(0, 1, 0);
        if (@abs(math.dot(up, ld)) > 0.99) up = math.vec3(1, 0, 0);
        const x = math.normalize(math.cross(up, ld));
        const y = math.cross(ld, x);
        // rows x, y, ld: view space -> light space (the light looks down -z, i.e. along -ld)
        var rot = math.identity;
        rot[0] = x[0];
        rot[4] = x[1];
        rot[8] = x[2];
        rot[1] = y[0];
        rot[5] = y[1];
        rot[9] = y[2];
        rot[2] = ld[0];
        rot[6] = ld[1];
        rot[10] = ld[2];
        const view = camera.viewMatrix();
        const c_l = math.transformPoint(rot, math.transformPoint(view, center));
        const light_from_view = math.mul(math.translation(-c_l), rot);
        const r = radius * 1.05 + 1.0;
        const proj = math.orthographic(r, 1, -r, r);
        const u: Uniforms = .{
            .view = math.mul(light_from_view, view),
            .proj = proj,
            .viewport = .{ 0, 0, @floatFromInt(size), @floatFromInt(size) },
            .light_dir = .{ Style.light_dir[0], Style.light_dir[1], Style.light_dir[2], self.style.ambient },
            .params = .{ self.style.stick_radius, self.style.line_width_px, self.style.specular, 0 },
            .camera = .{ -r, r, 1, 0 },
        };
        c.wgpuQueueWriteBuffer(self.gpu.queue, self.shadow_uniform_buf, 0, &u, @sizeOf(Uniforms));
        const depth: c.WGPURenderPassDepthStencilAttachment = .{
            .view = target,
            .depthLoadOp = c.WGPULoadOp_Clear,
            .depthStoreOp = c.WGPUStoreOp_Store,
            .depthClearValue = 1.0,
            .stencilLoadOp = c.WGPULoadOp_Undefined,
            .stencilStoreOp = c.WGPUStoreOp_Undefined,
        };
        const pass = c.wgpuCommandEncoderBeginRenderPass(encoder, &.{ .label = gpu_mod.str("shadow"), .colorAttachmentCount = 0, .colorAttachments = null, .depthStencilAttachment = &depth });
        self.drawModels(pass, .{ .x = 0, .y = 0, .w = size, .h = size }, .shadow);
        c.wgpuRenderPassEncoderEnd(pass);
        c.wgpuRenderPassEncoderRelease(pass);
        return math.mul(proj, light_from_view);
    }

    // ------------------------------------------------------------ picking

    fn releasePickTargets(self: *MolRenderer) void {
        if (self.pick_view != null) c.wgpuTextureViewRelease(self.pick_view);
        if (self.pick_tex != null) c.wgpuTextureRelease(self.pick_tex);
        if (self.pick_depth_view != null) c.wgpuTextureViewRelease(self.pick_depth_view);
        if (self.pick_depth_tex != null) c.wgpuTextureRelease(self.pick_depth_tex);
        if (self.pick_buf != null) c.wgpuBufferRelease(self.pick_buf);
        self.pick_view = null;
        self.pick_tex = null;
        self.pick_depth_view = null;
        self.pick_depth_tex = null;
        self.pick_buf = null;
    }

    fn ensurePickTargets(self: *MolRenderer, w: u32, h: u32) !void {
        if (w == 0 or h == 0) return error.EmptyViewport;
        if (self.pick_tex != null and self.pick_w == w and self.pick_h == h) return;
        self.releasePickTargets();
        self.pick_depth_tex = c.wgpuDeviceCreateTexture(self.gpu.device, &.{
            .label = gpu_mod.str("pick depth"),
            .usage = c.WGPUTextureUsage_RenderAttachment,
            .dimension = c.WGPUTextureDimension_2D,
            .size = .{ .width = w, .height = h, .depthOrArrayLayers = 1 },
            .format = gpu_mod.Gpu.depth_format,
            .mipLevelCount = 1,
            .sampleCount = 1,
        }) orelse return error.Texture;
        self.pick_depth_view = c.wgpuTextureCreateView(self.pick_depth_tex, null);
        self.pick_tex = c.wgpuDeviceCreateTexture(self.gpu.device, &.{
            .label = gpu_mod.str("pick"),
            .usage = c.WGPUTextureUsage_RenderAttachment | c.WGPUTextureUsage_CopySrc,
            .dimension = c.WGPUTextureDimension_2D,
            .size = .{ .width = w, .height = h, .depthOrArrayLayers = 1 },
            .format = c.WGPUTextureFormat_R32Uint,
            .mipLevelCount = 1,
            .sampleCount = 1,
        }) orelse return error.Texture;
        self.pick_view = c.wgpuTextureCreateView(self.pick_tex, null);
        self.pick_buf = c.wgpuDeviceCreateBuffer(self.gpu.device, &.{
            .label = gpu_mod.str("pick readback"),
            .usage = c.WGPUBufferUsage_MapRead | c.WGPUBufferUsage_CopyDst,
            .size = 256,
        }) orelse return error.Buffer;
        self.pick_w = w;
        self.pick_h = h;
    }

    /// Debug aid: read back the whole id buffer after the next pick and write it as a PGM.
    pub var debug_dump_path: ?[]const u8 = null;

    /// Render atom ids and read back the atom under pixel (px, py) (framebuffer
    /// coordinates). Returns the global atom id (atoms numbered across models in
    /// order; see Scene.locateAtom) or null. Synchronous (used on click).
    pub fn pick(self: *MolRenderer, camera: *const Camera, rect: Rect, px: u32, py: u32) !?u32 {
        if (px >= self.gpu.width or py >= self.gpu.height) return null;
        try self.ensurePickTargets(self.gpu.width, self.gpu.height);
        self.writeUniforms(camera, rect, null);
        const encoder = c.wgpuDeviceCreateCommandEncoder(self.gpu.device, &.{ .label = gpu_mod.str("pick") });
        const color: c.WGPURenderPassColorAttachment = .{
            .view = self.pick_view,
            .depthSlice = c.WGPU_DEPTH_SLICE_UNDEFINED,
            .loadOp = c.WGPULoadOp_Clear,
            .storeOp = c.WGPUStoreOp_Store,
            .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        };
        const depth: c.WGPURenderPassDepthStencilAttachment = .{
            .view = self.pick_depth_view,
            .depthLoadOp = c.WGPULoadOp_Clear,
            .depthStoreOp = c.WGPUStoreOp_Discard,
            .depthClearValue = 1.0,
            .stencilLoadOp = c.WGPULoadOp_Undefined,
            .stencilStoreOp = c.WGPUStoreOp_Undefined,
        };
        const pass = c.wgpuCommandEncoderBeginRenderPass(encoder, &.{ .label = gpu_mod.str("pick"), .colorAttachmentCount = 1, .colorAttachments = &color, .depthStencilAttachment = &depth });
        self.drawModels(pass, rect, .pick);
        c.wgpuRenderPassEncoderEnd(pass);
        c.wgpuRenderPassEncoderRelease(pass);
        const src: c.WGPUTexelCopyTextureInfo = .{ .texture = self.pick_tex, .mipLevel = 0, .origin = .{ .x = px, .y = py, .z = 0 }, .aspect = c.WGPUTextureAspect_All };
        const dst: c.WGPUTexelCopyBufferInfo = .{ .layout = .{ .offset = 0, .bytesPerRow = 256, .rowsPerImage = 1 }, .buffer = self.pick_buf };
        c.wgpuCommandEncoderCopyTextureToBuffer(encoder, &src, &dst, &.{ .width = 1, .height = 1, .depthOrArrayLayers = 1 });
        var dump_buf: c.WGPUBuffer = null;
        const dump_bpr: u32 = (self.pick_w * 4 + 255) / 256 * 256;
        if (debug_dump_path != null) {
            dump_buf = c.wgpuDeviceCreateBuffer(self.gpu.device, &.{ .label = gpu_mod.str("pick dump"), .usage = c.WGPUBufferUsage_MapRead | c.WGPUBufferUsage_CopyDst, .size = @as(u64, dump_bpr) * self.pick_h });
            const src_all: c.WGPUTexelCopyTextureInfo = .{ .texture = self.pick_tex, .mipLevel = 0, .origin = .{}, .aspect = c.WGPUTextureAspect_All };
            const dst_all: c.WGPUTexelCopyBufferInfo = .{ .layout = .{ .offset = 0, .bytesPerRow = dump_bpr, .rowsPerImage = self.pick_h }, .buffer = dump_buf };
            c.wgpuCommandEncoderCopyTextureToBuffer(encoder, &src_all, &dst_all, &.{ .width = self.pick_w, .height = self.pick_h, .depthOrArrayLayers = 1 });
        }
        defer if (dump_buf != null) c.wgpuBufferRelease(dump_buf);
        const cmd = c.wgpuCommandEncoderFinish(encoder, null);
        c.wgpuCommandEncoderRelease(encoder);
        c.wgpuQueueSubmit(self.gpu.queue, 1, &cmd);
        c.wgpuCommandBufferRelease(cmd);

        var mapped: struct { done: bool = false, ok: bool = false } = .{};
        _ = c.wgpuBufferMapAsync(self.pick_buf, c.WGPUMapMode_Read, 0, 256, .{
            .mode = c.WGPUCallbackMode_AllowProcessEvents,
            .callback = struct {
                fn cb(status: c.WGPUMapAsyncStatus, _: c.WGPUStringView, ud1: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                    const mm: *@TypeOf(mapped) = @ptrCast(@alignCast(ud1));
                    mm.ok = status == c.WGPUMapAsyncStatus_Success;
                    mm.done = true;
                }
            }.cb,
            .userdata1 = &mapped,
        });
        var spins: u32 = 0;
        while (!mapped.done and spins < 1000) : (spins += 1) _ = c.wgpuDevicePoll(self.gpu.device, 1, null);
        if (!mapped.ok) return error.MapFailed;
        defer c.wgpuBufferUnmap(self.pick_buf);
        const ptr: *const u32 = @ptrCast(@alignCast(c.wgpuBufferGetConstMappedRange(self.pick_buf, 0, 256) orelse return error.MapFailed));
        const id = ptr.*;
        if (dump_buf != null) self.dumpPick(dump_buf, dump_bpr) catch |e| log.err("pick dump failed: {s}", .{@errorName(e)});
        if (id == 0) return null;
        return id - 1;
    }

    /// Render atom ids for the whole framebuffer and read them back: one u32 per pixel
    /// (row-major, `pick_w` × `pick_h`), 0 = nothing, else global atom id + 1. gpa-owned.
    /// Used by the check_framing tool to tell which atoms of a selection are actually visible.
    pub fn pickAll(self: *MolRenderer, gpa: std.mem.Allocator, camera: *const Camera, rect: Rect, width: u32, height: u32) !struct { ids: []u32, width: u32, height: u32 } {
        try self.ensurePickTargets(width, height);
        self.writeUniforms(camera, rect, null);
        self.pick_through_alpha = true;
        defer self.pick_through_alpha = false;
        const encoder = c.wgpuDeviceCreateCommandEncoder(self.gpu.device, &.{ .label = gpu_mod.str("pick all") });
        const color: c.WGPURenderPassColorAttachment = .{
            .view = self.pick_view,
            .depthSlice = c.WGPU_DEPTH_SLICE_UNDEFINED,
            .loadOp = c.WGPULoadOp_Clear,
            .storeOp = c.WGPUStoreOp_Store,
            .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        };
        const depth: c.WGPURenderPassDepthStencilAttachment = .{
            .view = self.pick_depth_view,
            .depthLoadOp = c.WGPULoadOp_Clear,
            .depthStoreOp = c.WGPUStoreOp_Discard,
            .depthClearValue = 1.0,
            .stencilLoadOp = c.WGPULoadOp_Undefined,
            .stencilStoreOp = c.WGPUStoreOp_Undefined,
        };
        const pass = c.wgpuCommandEncoderBeginRenderPass(encoder, &.{ .label = gpu_mod.str("pick all"), .colorAttachmentCount = 1, .colorAttachments = &color, .depthStencilAttachment = &depth });
        self.drawModels(pass, rect, .pick);
        c.wgpuRenderPassEncoderEnd(pass);
        c.wgpuRenderPassEncoderRelease(pass);
        const bpr: u32 = (self.pick_w * 4 + 255) / 256 * 256;
        const size: usize = @as(usize, bpr) * self.pick_h;
        const buf = c.wgpuDeviceCreateBuffer(self.gpu.device, &.{ .label = gpu_mod.str("pick all readback"), .usage = c.WGPUBufferUsage_MapRead | c.WGPUBufferUsage_CopyDst, .size = size }) orelse return error.Buffer;
        defer c.wgpuBufferRelease(buf);
        const src: c.WGPUTexelCopyTextureInfo = .{ .texture = self.pick_tex, .mipLevel = 0, .origin = .{}, .aspect = c.WGPUTextureAspect_All };
        const dst: c.WGPUTexelCopyBufferInfo = .{ .layout = .{ .offset = 0, .bytesPerRow = bpr, .rowsPerImage = self.pick_h }, .buffer = buf };
        c.wgpuCommandEncoderCopyTextureToBuffer(encoder, &src, &dst, &.{ .width = self.pick_w, .height = self.pick_h, .depthOrArrayLayers = 1 });
        const cmd = c.wgpuCommandEncoderFinish(encoder, null);
        c.wgpuCommandEncoderRelease(encoder);
        c.wgpuQueueSubmit(self.gpu.queue, 1, &cmd);
        c.wgpuCommandBufferRelease(cmd);

        var mapped: struct { done: bool = false, ok: bool = false } = .{};
        _ = c.wgpuBufferMapAsync(buf, c.WGPUMapMode_Read, 0, size, .{
            .mode = c.WGPUCallbackMode_AllowProcessEvents,
            .callback = struct {
                fn cb(status: c.WGPUMapAsyncStatus, _: c.WGPUStringView, ud1: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                    const mm: *@TypeOf(mapped) = @ptrCast(@alignCast(ud1));
                    mm.ok = status == c.WGPUMapAsyncStatus_Success;
                    mm.done = true;
                }
            }.cb,
            .userdata1 = &mapped,
        });
        var spins: u32 = 0;
        while (!mapped.done and spins < 1000) : (spins += 1) _ = c.wgpuDevicePoll(self.gpu.device, 1, null);
        if (!mapped.ok) return error.MapFailed;
        defer c.wgpuBufferUnmap(buf);
        const ptr: [*]const u8 = @ptrCast(c.wgpuBufferGetConstMappedRange(buf, 0, size) orelse return error.MapFailed);
        const ids = try gpa.alloc(u32, @as(usize, self.pick_w) * self.pick_h);
        for (0..self.pick_h) |y| {
            const row: [*]const u32 = @ptrCast(@alignCast(ptr + y * bpr));
            @memcpy(ids[y * self.pick_w .. (y + 1) * self.pick_w], row[0..self.pick_w]);
        }
        return .{ .ids = ids, .width = self.pick_w, .height = self.pick_h };
    }

    fn dumpPick(self: *MolRenderer, buf: c.WGPUBuffer, bpr: u32) !void {
        const size: usize = @as(usize, bpr) * self.pick_h;
        var mapped: struct { done: bool = false, ok: bool = false } = .{};
        _ = c.wgpuBufferMapAsync(buf, c.WGPUMapMode_Read, 0, size, .{
            .mode = c.WGPUCallbackMode_AllowProcessEvents,
            .callback = struct {
                fn cb(status: c.WGPUMapAsyncStatus, _: c.WGPUStringView, ud1: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                    const mm: *@TypeOf(mapped) = @ptrCast(@alignCast(ud1));
                    mm.ok = status == c.WGPUMapAsyncStatus_Success;
                    mm.done = true;
                }
            }.cb,
            .userdata1 = &mapped,
        });
        var spins: u32 = 0;
        while (!mapped.done and spins < 1000) : (spins += 1) _ = c.wgpuDevicePoll(self.gpu.device, 1, null);
        if (!mapped.ok) return error.MapFailed;
        defer c.wgpuBufferUnmap(buf);
        const ptr: [*]const u8 = @ptrCast(c.wgpuBufferGetConstMappedRange(buf, 0, size) orelse return error.MapFailed);
        const pgm = try self.gpa.alloc(u8, @as(usize, self.pick_w) * self.pick_h);
        defer self.gpa.free(pgm);
        var nonzero: usize = 0;
        for (0..self.pick_h) |y| {
            const row: [*]const u32 = @ptrCast(@alignCast(ptr + y * bpr));
            for (0..self.pick_w) |x| {
                const v = row[x];
                if (v != 0) nonzero += 1;
                pgm[y * self.pick_w + x] = if (v == 0) 0 else @intCast(64 + (v % 191));
            }
        }
        log.info("pick dump: {d} nonzero of {d} px", .{ nonzero, pgm.len });
        const io = std.Options.debug_io;
        var file = try std.Io.Dir.cwd().createFile(io, debug_dump_path.?, .{});
        defer file.close(io);
        var wbuf: [4096]u8 = undefined;
        var writer = file.writer(io, &wbuf);
        try writer.interface.print("P5\n{d} {d}\n255\n", .{ self.pick_w, self.pick_h });
        try writer.interface.writeAll(pgm);
        try writer.interface.flush();
    }
};
