//! Offscreen G-buffer and post-processing passes (docs/SPEC.md §7 M3):
//! geometry renders into color + view-space normal + depth textures of the
//! view's size; then SSAO, blur, composite (AO, outline, depth cue) and a
//! present pass (FXAA) write the result into the window or a capture target.
const std = @import("std");
const c = @import("c");
const gpu_mod = @import("gpu.zig");
const Gpu = gpu_mod.Gpu;
const math = @import("math.zig");
const log = @import("../log.zig");

const shader_src = @embedFile("shaders/post.wgsl");

/// The G-buffer color and `final` are sRGB-encoded: shaders write and read linear
/// light, the hardware converts on store/load (docs/ROADMAP.md R2).
pub const color_format: c.WGPUTextureFormat = c.WGPUTextureFormat_RGBA8UnormSrgb;
pub const normal_format: c.WGPUTextureFormat = c.WGPUTextureFormat_RGBA8Unorm;
pub const ao_format: c.WGPUTextureFormat = c.WGPUTextureFormat_R8Unorm;
/// Half-resolution glow (premultiplied color + coverage), float so faint halos do not band.
pub const bloom_format: c.WGPUTextureFormat = c.WGPUTextureFormat_RGBA16Float;

pub const Rect = struct { x: u32, y: u32, w: u32, h: u32 };

/// Per-frame parameters of the post passes.
pub const Params = struct {
    proj: math.Mat4,
    near: f32,
    far: f32,
    ortho: bool,
    bg: [4]f32,
    /// Background in sRGB (as the user wrote it); converted to linear for the shaders.
    ao: bool = true,
    ao_samples: u32 = 16,
    ao_radius: f32 = 5.0,
    ao_strength: f32 = 1.0,
    outline: bool = true,
    outline_width: f32 = 1.0,
    /// Line color in sRGB bytes (converted to linear like the background).
    outline_color: [3]u8 = .{ 10, 11, 13 },
    outline_depth_threshold: f32 = 1.2,
    depth_cue: f32 = 0.0,
    fxaa: bool = true,
    /// View-space direction toward the light and the ambient fraction (for the shadow term).
    light_dir: [3]f32 = .{ 0.35, 0.45, 0.82 },
    ambient: f32 = 0.12,
    /// Camera view space -> light clip space (MolRenderer.drawShadow); null = no shadows.
    shadow: ?math.Mat4 = null,
    /// How much of the blocked light is removed (1 = fully, toward the ambient term).
    shadow_strength: f32 = 1.0,
    /// Halo strength for atoms marked by `glow` (G-buffer normal alpha); 0 = skip the blur passes.
    glow: f32 = 0,
};

/// std140 mirror of PostUniforms.
const Uniforms = extern struct {
    proj: [16]f32,
    inv_proj: [16]f32,
    size: [4]f32,
    params: [4]f32,
    bg: [4]f32,
    flags: [4]f32,
    cam: [4]f32,
    shadow_mat: [16]f32,
    light: [4]f32,
    shadow: [4]f32,
    glow: [4]f32,
    line: [4]f32,
};

const Target = struct {
    tex: c.WGPUTexture = null,
    view: c.WGPUTextureView = null,

    fn release(t: *Target) void {
        if (t.view != null) c.wgpuTextureViewRelease(t.view);
        if (t.tex != null) c.wgpuTextureRelease(t.tex);
        t.* = .{};
    }
};

pub const Post = struct {
    gpa: std.mem.Allocator,
    gpu: *Gpu,
    width: u32 = 0,
    height: u32 = 0,
    shader: c.WGPUShaderModule,
    layout: c.WGPUBindGroupLayout,
    pipeline_layout: c.WGPUPipelineLayout,
    sampler: c.WGPUSampler,
    /// Comparison sampler for the shadow map (linear = hardware 2x2 PCF per tap).
    sampler_cmp: c.WGPUSampler,
    uniform_buf: c.WGPUBuffer,
    pipe_ao: c.WGPURenderPipeline,
    pipe_blur: c.WGPURenderPipeline,
    pipe_composite: c.WGPURenderPipeline,
    pipe_glow_extract: c.WGPURenderPipeline,
    pipe_glow_h: c.WGPURenderPipeline,
    pipe_glow_v: c.WGPURenderPipeline,
    /// Present into the swapchain format and into RGBA8 capture targets.
    pipe_present_swap: c.WGPURenderPipeline,
    pipe_present_rgba: c.WGPURenderPipeline,
    color: Target = .{},
    normal: Target = .{},
    depth: Target = .{},
    ao: Target = .{},
    ao_blur: Target = .{},
    final: Target = .{},
    /// Glow ping-pong at half resolution (extract -> a, blur a -> b -> a, twice).
    bloom_a: Target = .{},
    bloom_b: Target = .{},
    /// The first (tight) blur, kept so the halo has a bright core and a wide skirt.
    bloom_t: Target = .{},
    bg_glow_extract: c.WGPUBindGroup = null,
    bg_glow_h: c.WGPUBindGroup = null,
    bg_glow_v: c.WGPUBindGroup = null,
    bg_glow_h2: c.WGPUBindGroup = null,
    /// Shadow map (Depth32Float, `shadow_size` square); a 1x1 placeholder until shadows are used.
    shadow: Target = .{},
    shadow_size: u32 = 0,
    bg_ao: c.WGPUBindGroup = null,
    bg_blur: c.WGPUBindGroup = null,
    bg_composite: c.WGPUBindGroup = null,
    bg_present: c.WGPUBindGroup = null,

    pub const depth_format: c.WGPUTextureFormat = c.WGPUTextureFormat_Depth32Float;

    pub fn init(gpa: std.mem.Allocator, gpu: *Gpu) !Post {
        const dev = gpu.device;
        var wgsl: c.WGPUShaderSourceWGSL = .{ .chain = .{ .sType = c.WGPUSType_ShaderSourceWGSL }, .code = gpu_mod.str(shader_src) };
        const shader = c.wgpuDeviceCreateShaderModule(dev, &.{ .nextInChain = &wgsl.chain, .label = gpu_mod.str("post") }) orelse return error.Shader;
        errdefer c.wgpuShaderModuleRelease(shader);

        const entries = [_]c.WGPUBindGroupLayoutEntry{
            .{ .binding = 0, .visibility = c.WGPUShaderStage_Fragment, .buffer = .{ .type = c.WGPUBufferBindingType_Uniform, .minBindingSize = @sizeOf(Uniforms) } },
            .{ .binding = 1, .visibility = c.WGPUShaderStage_Fragment, .sampler = .{ .type = c.WGPUSamplerBindingType_Filtering } },
            .{ .binding = 2, .visibility = c.WGPUShaderStage_Fragment, .texture = .{ .sampleType = c.WGPUTextureSampleType_Float, .viewDimension = c.WGPUTextureViewDimension_2D } },
            .{ .binding = 3, .visibility = c.WGPUShaderStage_Fragment, .texture = .{ .sampleType = c.WGPUTextureSampleType_Float, .viewDimension = c.WGPUTextureViewDimension_2D } },
            .{ .binding = 4, .visibility = c.WGPUShaderStage_Fragment, .texture = .{ .sampleType = c.WGPUTextureSampleType_Depth, .viewDimension = c.WGPUTextureViewDimension_2D } },
            .{ .binding = 5, .visibility = c.WGPUShaderStage_Fragment, .texture = .{ .sampleType = c.WGPUTextureSampleType_Float, .viewDimension = c.WGPUTextureViewDimension_2D } },
            .{ .binding = 6, .visibility = c.WGPUShaderStage_Fragment, .texture = .{ .sampleType = c.WGPUTextureSampleType_Depth, .viewDimension = c.WGPUTextureViewDimension_2D } },
            .{ .binding = 7, .visibility = c.WGPUShaderStage_Fragment, .sampler = .{ .type = c.WGPUSamplerBindingType_Comparison } },
            .{ .binding = 8, .visibility = c.WGPUShaderStage_Fragment, .texture = .{ .sampleType = c.WGPUTextureSampleType_Float, .viewDimension = c.WGPUTextureViewDimension_2D } },
            .{ .binding = 9, .visibility = c.WGPUShaderStage_Fragment, .texture = .{ .sampleType = c.WGPUTextureSampleType_Float, .viewDimension = c.WGPUTextureViewDimension_2D } },
        };
        const layout = c.wgpuDeviceCreateBindGroupLayout(dev, &.{ .label = gpu_mod.str("post"), .entryCount = entries.len, .entries = &entries }) orelse return error.Layout;
        errdefer c.wgpuBindGroupLayoutRelease(layout);
        const layouts = [_]c.WGPUBindGroupLayout{layout};
        const pipeline_layout = c.wgpuDeviceCreatePipelineLayout(dev, &.{ .label = gpu_mod.str("post"), .bindGroupLayoutCount = 1, .bindGroupLayouts = &layouts }) orelse return error.Layout;
        errdefer c.wgpuPipelineLayoutRelease(pipeline_layout);

        const sampler = c.wgpuDeviceCreateSampler(dev, &.{
            .label = gpu_mod.str("post linear"),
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
        const sampler_cmp = c.wgpuDeviceCreateSampler(dev, &.{
            .label = gpu_mod.str("shadow compare"),
            .addressModeU = c.WGPUAddressMode_ClampToEdge,
            .addressModeV = c.WGPUAddressMode_ClampToEdge,
            .addressModeW = c.WGPUAddressMode_ClampToEdge,
            .magFilter = c.WGPUFilterMode_Linear,
            .minFilter = c.WGPUFilterMode_Linear,
            .mipmapFilter = c.WGPUMipmapFilterMode_Nearest,
            .lodMinClamp = 0,
            .lodMaxClamp = 1,
            .compare = c.WGPUCompareFunction_LessEqual,
            .maxAnisotropy = 1,
        }) orelse return error.Layout;
        errdefer c.wgpuSamplerRelease(sampler_cmp);

        const uniform_buf = c.wgpuDeviceCreateBuffer(dev, &.{ .label = gpu_mod.str("post uniforms"), .usage = c.WGPUBufferUsage_Uniform | c.WGPUBufferUsage_CopyDst, .size = @sizeOf(Uniforms) }) orelse return error.Buffer;
        errdefer c.wgpuBufferRelease(uniform_buf);

        var self: Post = .{
            .gpa = gpa,
            .gpu = gpu,
            .shader = shader,
            .layout = layout,
            .pipeline_layout = pipeline_layout,
            .sampler = sampler,
            .sampler_cmp = sampler_cmp,
            .uniform_buf = uniform_buf,
            .pipe_ao = null,
            .pipe_blur = null,
            .pipe_composite = null,
            .pipe_glow_extract = null,
            .pipe_glow_h = null,
            .pipe_glow_v = null,
            .pipe_present_swap = null,
            .pipe_present_rgba = null,
        };
        self.pipe_ao = try self.makePipeline("fs_ao", ao_format);
        self.pipe_blur = try self.makePipeline("fs_blur", ao_format);
        self.pipe_composite = try self.makePipeline("fs_composite", color_format);
        self.pipe_glow_extract = try self.makePipeline("fs_glow_extract", bloom_format);
        self.pipe_glow_h = try self.makePipeline("fs_glow_blur_h", bloom_format);
        self.pipe_glow_v = try self.makePipeline("fs_glow_blur_v", bloom_format);
        self.pipe_present_swap = try self.makePipeline(if (isSrgb(gpu.format)) "fs_present" else "fs_present_encode", gpu.format);
        self.pipe_present_rgba = try self.makePipeline("fs_present", color_format);
        return self;
    }

    pub fn deinit(self: *Post) void {
        self.releaseTargets();
        self.shadow.release();
        c.wgpuSamplerRelease(self.sampler_cmp);
        inline for (.{ "pipe_ao", "pipe_blur", "pipe_composite", "pipe_glow_extract", "pipe_glow_h", "pipe_glow_v", "pipe_present_swap", "pipe_present_rgba" }) |f| c.wgpuRenderPipelineRelease(@field(self, f));
        c.wgpuBufferRelease(self.uniform_buf);
        c.wgpuSamplerRelease(self.sampler);
        c.wgpuPipelineLayoutRelease(self.pipeline_layout);
        c.wgpuBindGroupLayoutRelease(self.layout);
        c.wgpuShaderModuleRelease(self.shader);
        self.* = undefined;
    }

    fn isSrgb(format: c.WGPUTextureFormat) bool {
        return format == c.WGPUTextureFormat_RGBA8UnormSrgb or format == c.WGPUTextureFormat_BGRA8UnormSrgb;
    }

    /// sRGB component (0..1) to linear light.
    pub fn srgbToLinear(v: f32) f32 {
        return if (v <= 0.04045) v / 12.92 else std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
    }

    fn linearBg(bg: [4]f32) [4]f32 {
        return .{ srgbToLinear(bg[0]), srgbToLinear(bg[1]), srgbToLinear(bg[2]), bg[3] };
    }

    fn makePipeline(self: *Post, fs: [:0]const u8, format: c.WGPUTextureFormat) !c.WGPURenderPipeline {
        const target: c.WGPUColorTargetState = .{ .format = format, .blend = null, .writeMask = c.WGPUColorWriteMask_All };
        const fragment: c.WGPUFragmentState = .{ .module = self.shader, .entryPoint = gpu_mod.str(fs), .targetCount = 1, .targets = &target };
        const desc: c.WGPURenderPipelineDescriptor = .{
            .label = gpu_mod.str(fs),
            .layout = self.pipeline_layout,
            .vertex = .{ .module = self.shader, .entryPoint = gpu_mod.str("vs_fullscreen") },
            .primitive = .{ .topology = c.WGPUPrimitiveTopology_TriangleList, .stripIndexFormat = c.WGPUIndexFormat_Undefined, .frontFace = c.WGPUFrontFace_CCW, .cullMode = c.WGPUCullMode_None },
            .depthStencil = null,
            .multisample = .{ .count = 1, .mask = 0xFFFF_FFFF, .alphaToCoverageEnabled = 0 },
            .fragment = &fragment,
        };
        return c.wgpuDeviceCreateRenderPipeline(self.gpu.device, &desc) orelse error.Pipeline;
    }

    fn releaseTargets(self: *Post) void {
        inline for (.{ "bg_ao", "bg_blur", "bg_composite", "bg_present", "bg_glow_extract", "bg_glow_h", "bg_glow_v", "bg_glow_h2" }) |f| {
            if (@field(self, f) != null) c.wgpuBindGroupRelease(@field(self, f));
            @field(self, f) = null;
        }
        inline for (.{ "color", "normal", "depth", "ao", "ao_blur", "final", "bloom_a", "bloom_b", "bloom_t" }) |f| @field(self, f).release();
        self.width = 0;
        self.height = 0;
    }

    fn makeTarget(self: *Post, label: [:0]const u8, format: c.WGPUTextureFormat, extra_usage: c.WGPUTextureUsage) !Target {
        return self.makeTargetSized(label, format, extra_usage, self.width, self.height);
    }

    fn makeTargetSized(self: *Post, label: [:0]const u8, format: c.WGPUTextureFormat, extra_usage: c.WGPUTextureUsage, w: u32, h: u32) !Target {
        const tex = c.wgpuDeviceCreateTexture(self.gpu.device, &.{
            .label = gpu_mod.str(label),
            .usage = c.WGPUTextureUsage_RenderAttachment | c.WGPUTextureUsage_TextureBinding | extra_usage,
            .dimension = c.WGPUTextureDimension_2D,
            .size = .{ .width = w, .height = h, .depthOrArrayLayers = 1 },
            .format = format,
            .mipLevelCount = 1,
            .sampleCount = 1,
        }) orelse return error.Texture;
        return .{ .tex = tex, .view = c.wgpuTextureCreateView(tex, null) };
    }

    fn makeBindGroup(self: *Post, label: [:0]const u8, color: c.WGPUTextureView, normal: c.WGPUTextureView, depth: c.WGPUTextureView, ao: c.WGPUTextureView) !c.WGPUBindGroup {
        return self.makeBindGroupBloom(label, color, normal, depth, ao, self.bloom_a.view, self.bloom_t.view);
    }

    /// `bloom` / `tight` must not be the pass's own target (a texture cannot be read and written in one pass).
    fn makeBindGroupBloom(self: *Post, label: [:0]const u8, color: c.WGPUTextureView, normal: c.WGPUTextureView, depth: c.WGPUTextureView, ao: c.WGPUTextureView, bloom: c.WGPUTextureView, tight: c.WGPUTextureView) !c.WGPUBindGroup {
        const entries = [_]c.WGPUBindGroupEntry{
            .{ .binding = 0, .buffer = self.uniform_buf, .offset = 0, .size = @sizeOf(Uniforms) },
            .{ .binding = 1, .sampler = self.sampler },
            .{ .binding = 2, .textureView = color },
            .{ .binding = 3, .textureView = normal },
            .{ .binding = 4, .textureView = depth },
            .{ .binding = 5, .textureView = ao },
            .{ .binding = 6, .textureView = self.shadow.view },
            .{ .binding = 7, .sampler = self.sampler_cmp },
            .{ .binding = 8, .textureView = bloom },
            .{ .binding = 9, .textureView = tight },
        };
        return c.wgpuDeviceCreateBindGroup(self.gpu.device, &.{ .label = gpu_mod.str(label), .layout = self.layout, .entryCount = entries.len, .entries = &entries }) orelse error.Layout;
    }

    fn makeBindGroups(self: *Post) !void {
        inline for (.{ "bg_ao", "bg_blur", "bg_composite", "bg_present", "bg_glow_extract", "bg_glow_h", "bg_glow_v", "bg_glow_h2" }) |f| {
            if (@field(self, f) != null) c.wgpuBindGroupRelease(@field(self, f));
            @field(self, f) = null;
        }
        self.bg_ao = try self.makeBindGroup("post ao", self.color.view, self.normal.view, self.depth.view, self.ao_blur.view);
        self.bg_blur = try self.makeBindGroup("post blur", self.color.view, self.normal.view, self.depth.view, self.ao.view);
        self.bg_composite = try self.makeBindGroup("post composite", self.color.view, self.normal.view, self.depth.view, self.ao_blur.view);
        self.bg_present = try self.makeBindGroup("post present", self.final.view, self.normal.view, self.depth.view, self.ao_blur.view);
        // targets: extract -> a, h -> b, v -> t, h2 -> b, v2 -> a
        self.bg_glow_extract = try self.makeBindGroupBloom("glow extract", self.color.view, self.normal.view, self.depth.view, self.ao_blur.view, self.bloom_b.view, self.bloom_b.view);
        self.bg_glow_h = try self.makeBindGroupBloom("glow h", self.color.view, self.normal.view, self.depth.view, self.ao_blur.view, self.bloom_a.view, self.bloom_a.view);
        self.bg_glow_v = try self.makeBindGroupBloom("glow v", self.color.view, self.normal.view, self.depth.view, self.ao_blur.view, self.bloom_b.view, self.bloom_b.view);
        self.bg_glow_h2 = try self.makeBindGroupBloom("glow h2", self.color.view, self.normal.view, self.depth.view, self.ao_blur.view, self.bloom_t.view, self.bloom_a.view);
    }

    /// The shadow map view at `size`×`size`, (re)creating it when the size changes.
    pub fn ensureShadow(self: *Post, size: u32) !c.WGPUTextureView {
        if (self.shadow.tex != null and self.shadow_size == size) return self.shadow.view;
        self.shadow.release();
        self.shadow = try self.makeTargetSized("shadow map", depth_format, 0, size, size);
        self.shadow_size = size;
        if (self.width != 0) try self.makeBindGroups();
        return self.shadow.view;
    }

    /// (Re)create the offscreen targets for a view of `w`×`h` pixels.
    pub fn ensure(self: *Post, w: u32, h: u32) !void {
        if (w == 0 or h == 0) return;
        if (self.width == w and self.height == h) return;
        self.releaseTargets();
        self.width = w;
        self.height = h;
        self.color = try self.makeTarget("gbuffer color", color_format, 0);
        self.normal = try self.makeTarget("gbuffer normal", normal_format, 0);
        self.depth = try self.makeTarget("gbuffer depth", depth_format, 0);
        self.ao = try self.makeTarget("ao", ao_format, 0);
        self.ao_blur = try self.makeTarget("ao blur", ao_format, 0);
        self.final = try self.makeTarget("final", color_format, c.WGPUTextureUsage_CopySrc);
        self.bloom_a = try self.makeTargetSized("bloom a", bloom_format, 0, @max(w / 2, 1), @max(h / 2, 1));
        self.bloom_b = try self.makeTargetSized("bloom b", bloom_format, 0, @max(w / 2, 1), @max(h / 2, 1));
        self.bloom_t = try self.makeTargetSized("bloom tight", bloom_format, 0, @max(w / 2, 1), @max(h / 2, 1));
        if (self.shadow.tex == null) _ = try self.ensureShadow(1);
        try self.makeBindGroups();
    }

    /// Open the geometry pass: color (cleared to bg, alpha 0), normal and depth cleared.
    pub fn beginGeometryPass(self: *Post, encoder: c.WGPUCommandEncoder, bg_srgb: [4]f32) c.WGPURenderPassEncoder {
        const bg = linearBg(bg_srgb);
        const attachments = [_]c.WGPURenderPassColorAttachment{
            .{ .view = self.color.view, .depthSlice = c.WGPU_DEPTH_SLICE_UNDEFINED, .loadOp = c.WGPULoadOp_Clear, .storeOp = c.WGPUStoreOp_Store, .clearValue = .{ .r = bg[0], .g = bg[1], .b = bg[2], .a = 0 } },
            .{ .view = self.normal.view, .depthSlice = c.WGPU_DEPTH_SLICE_UNDEFINED, .loadOp = c.WGPULoadOp_Clear, .storeOp = c.WGPUStoreOp_Store, .clearValue = .{ .r = 0.5, .g = 0.5, .b = 1, .a = 0 } },
        };
        const depth: c.WGPURenderPassDepthStencilAttachment = .{
            .view = self.depth.view,
            .depthLoadOp = c.WGPULoadOp_Clear,
            .depthStoreOp = c.WGPUStoreOp_Store,
            .depthClearValue = 1.0,
            .stencilLoadOp = c.WGPULoadOp_Undefined,
            .stencilStoreOp = c.WGPUStoreOp_Undefined,
        };
        const desc: c.WGPURenderPassDescriptor = .{ .label = gpu_mod.str("geometry"), .colorAttachmentCount = attachments.len, .colorAttachments = &attachments, .depthStencilAttachment = &depth };
        return c.wgpuCommandEncoderBeginRenderPass(encoder, &desc);
    }

    /// A pass that draws on top of the final image with the scene depth (labels).
    pub fn beginOverlayPass(self: *Post, encoder: c.WGPUCommandEncoder) c.WGPURenderPassEncoder {
        const attachment: c.WGPURenderPassColorAttachment = .{ .view = self.final.view, .depthSlice = c.WGPU_DEPTH_SLICE_UNDEFINED, .loadOp = c.WGPULoadOp_Load, .storeOp = c.WGPUStoreOp_Store };
        const depth: c.WGPURenderPassDepthStencilAttachment = .{
            .view = self.depth.view,
            .depthLoadOp = c.WGPULoadOp_Load,
            .depthStoreOp = c.WGPUStoreOp_Store,
            .stencilLoadOp = c.WGPULoadOp_Undefined,
            .stencilStoreOp = c.WGPUStoreOp_Undefined,
        };
        const desc: c.WGPURenderPassDescriptor = .{ .label = gpu_mod.str("overlay"), .colorAttachmentCount = 1, .colorAttachments = &attachment, .depthStencilAttachment = &depth };
        return c.wgpuCommandEncoderBeginRenderPass(encoder, &desc);
    }

    fn writeUniforms(self: *Post, p: Params) void {
        const u: Uniforms = .{
            .proj = p.proj,
            .inv_proj = math.inverse(p.proj),
            .size = .{ @floatFromInt(self.width), @floatFromInt(self.height), 1.0 / @as(f32, @floatFromInt(self.width)), 1.0 / @as(f32, @floatFromInt(self.height)) },
            .params = .{ p.ao_radius, p.ao_strength, p.outline_width, p.depth_cue },
            .bg = linearBg(p.bg),
            .flags = .{ if (p.ao) 1 else 0, if (p.outline) 1 else 0, if (p.fxaa) 1 else 0, if (p.ortho) 1 else 0 },
            .cam = .{ p.near, p.far, @floatFromInt(@max(p.ao_samples, 1)), p.outline_depth_threshold },
            .shadow_mat = p.shadow orelse math.identity,
            .light = .{ p.light_dir[0], p.light_dir[1], p.light_dir[2], p.ambient },
            // x = on, y = map size, z = normal offset (Å), w = depth bias (0..1 units)
            .shadow = .{ if (p.shadow != null) 1 else 0, @floatFromInt(@max(self.shadow_size, 1)), 0.35, 0.0015 },
            // x = on, y = strength, zw = texel of the half-resolution glow textures
            .glow = .{ if (p.glow > 0) 1 else 0, p.glow, 2.0 / @as(f32, @floatFromInt(self.width)), 2.0 / @as(f32, @floatFromInt(self.height)) },
            // rgb = outline color (linear), w = shadow strength
            .line = blk: {
                const lc = linearBg(.{ @as(f32, @floatFromInt(p.outline_color[0])) / 255.0, @as(f32, @floatFromInt(p.outline_color[1])) / 255.0, @as(f32, @floatFromInt(p.outline_color[2])) / 255.0, 1 });
                break :blk .{ lc[0], lc[1], lc[2], p.shadow_strength };
            },
        };
        c.wgpuQueueWriteBuffer(self.gpu.queue, self.uniform_buf, 0, &u, @sizeOf(Uniforms));
    }

    fn fullscreen(encoder: c.WGPUCommandEncoder, label: [:0]const u8, target: c.WGPUTextureView, pipeline: c.WGPURenderPipeline, group: c.WGPUBindGroup, clear: ?[4]f64, viewport: ?Rect) void {
        const attachment: c.WGPURenderPassColorAttachment = .{
            .view = target,
            .depthSlice = c.WGPU_DEPTH_SLICE_UNDEFINED,
            .loadOp = if (clear != null) c.WGPULoadOp_Clear else c.WGPULoadOp_Load,
            .storeOp = c.WGPUStoreOp_Store,
            .clearValue = if (clear) |cl| .{ .r = cl[0], .g = cl[1], .b = cl[2], .a = cl[3] } else .{},
        };
        const desc: c.WGPURenderPassDescriptor = .{ .label = gpu_mod.str(label), .colorAttachmentCount = 1, .colorAttachments = &attachment };
        const pass = c.wgpuCommandEncoderBeginRenderPass(encoder, &desc);
        if (viewport) |r| {
            c.wgpuRenderPassEncoderSetViewport(pass, @floatFromInt(r.x), @floatFromInt(r.y), @floatFromInt(r.w), @floatFromInt(r.h), 0, 1);
            c.wgpuRenderPassEncoderSetScissorRect(pass, r.x, r.y, r.w, r.h);
        }
        c.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
        c.wgpuRenderPassEncoderSetBindGroup(pass, 0, group, 0, null);
        c.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
        c.wgpuRenderPassEncoderEnd(pass);
        c.wgpuRenderPassEncoderRelease(pass);
    }

    /// AO → blur → composite into `final`.
    pub fn process(self: *Post, encoder: c.WGPUCommandEncoder, p: Params) void {
        if (self.width == 0) return;
        self.writeUniforms(p);
        if (p.ao) {
            fullscreen(encoder, "ao", self.ao.view, self.pipe_ao, self.bg_ao, null, null);
            fullscreen(encoder, "ao blur", self.ao_blur.view, self.pipe_blur, self.bg_blur, null, null);
        }
        if (p.glow > 0) {
            // extract -> a; tight blur a -> b -> t; wide blur t -> b -> a (composite reads t and a)
            fullscreen(encoder, "glow extract", self.bloom_a.view, self.pipe_glow_extract, self.bg_glow_extract, null, null);
            fullscreen(encoder, "glow h", self.bloom_b.view, self.pipe_glow_h, self.bg_glow_h, null, null);
            fullscreen(encoder, "glow v", self.bloom_t.view, self.pipe_glow_v, self.bg_glow_v, null, null);
            fullscreen(encoder, "glow h2", self.bloom_b.view, self.pipe_glow_h, self.bg_glow_h2, null, null);
            fullscreen(encoder, "glow v2", self.bloom_a.view, self.pipe_glow_v, self.bg_glow_v, null, null);
        }
        fullscreen(encoder, "composite", self.final.view, self.pipe_composite, self.bg_composite, null, null);
    }

    /// FXAA/copy `final` into `target` at `rect`. `clear` clears the whole target first.
    pub fn present(self: *Post, encoder: c.WGPUCommandEncoder, target: c.WGPUTextureView, swapchain_format: bool, rect: Rect, clear: ?[4]f64) void {
        if (self.width == 0) return;
        fullscreen(encoder, "present", target, if (swapchain_format) self.pipe_present_swap else self.pipe_present_rgba, self.bg_present, clear, rect);
    }
};
