//! Thin GPU layer over wgpu-native (WebGPU C API). All wgpu calls live in
//! src/render; other modules never touch the `wgpu*` functions directly.
const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");
const log = @import("../log.zig");
const Window = @import("../platform/window.zig").Window;

pub const Error = error{
    InstanceCreate,
    SurfaceCreate,
    AdapterRequest,
    DeviceRequest,
    SurfaceCapabilities,
    SurfaceTexture,
};

pub const Color = struct { r: f64, g: f64, b: f64, a: f64 = 1 };

/// A frame in flight: acquired swapchain texture plus the single render pass
/// into which everything (scene + UI) is drawn.
pub const Frame = struct {
    texture: c.WGPUTexture,
    view: c.WGPUTextureView,
    encoder: c.WGPUCommandEncoder,
    /// Non-null when this frame renders into an offscreen capture target instead of the swapchain.
    capture: ?Capture = null,
};

pub const Capture = struct {
    texture: c.WGPUTexture,
    buffer: c.WGPUBuffer,
    width: u32,
    height: u32,
    bytes_per_row: u32,
    format: c.WGPUTextureFormat,
};

/// 8-bit RGBA image, rows top to bottom. Owned by the caller.
pub const Image = struct {
    width: u32,
    height: u32,
    rgba: []u8,

    pub fn deinit(self: *Image, gpa: std.mem.Allocator) void {
        gpa.free(self.rgba);
        self.* = undefined;
    }
};

pub const Gpu = struct {
    instance: c.WGPUInstance,
    surface: c.WGPUSurface,
    adapter: c.WGPUAdapter,
    device: c.WGPUDevice,
    queue: c.WGPUQueue,
    format: c.WGPUTextureFormat,
    width: u32 = 0,
    height: u32 = 0,
    vsync: bool = true,
    /// Present mode used when vsync is off (Immediate if the surface supports it, else Mailbox/Fifo).
    fast_present_mode: c.WGPUPresentMode = c.WGPUPresentMode_Fifo,
    backend: c.WGPUBackendType = c.WGPUBackendType_Undefined,
    adapter_name: [128]u8 = @splat(0),
    adapter_name_len: usize = 0,
    /// Set by the uncaptured-error callback; read and cleared by the app.
    error_count: u32 = 0,
    /// When set, the next beginFrame renders offscreen and endFrame returns the pixels.
    capture_next: bool = false,
    depth_tex: c.WGPUTexture = null,
    depth_view: c.WGPUTextureView = null,

    pub const depth_format: c.WGPUTextureFormat = c.WGPUTextureFormat_Depth32Float;

    pub const Options = struct { vsync: bool = true };

    pub fn init(window: *const Window, opts: Options) Error!Gpu {
        return initImpl(window, opts);
    }

    /// GPU without a window: for `save image`, `--render` and golden tests.
    /// The swapchain format is RGBA8; there is no surface to present to.
    pub fn initHeadless() Error!Gpu {
        return initImpl(null, .{});
    }

    fn initImpl(window: ?*const Window, opts: Options) Error!Gpu {
        c.wgpuSetLogCallback(onLog, null);

        // Only the primary backends (Vulkan on Linux, D3D12/Vulkan on Windows): letting wgpu
        // probe GL as well loads the whole Mesa/EGL stack (+40 MB RSS, +10 ms) for nothing.
        var extras: c.WGPUInstanceExtras = .{
            .chain = .{ .sType = c.WGPUSType_InstanceExtras },
            .backends = c.WGPUInstanceBackend_Vulkan | c.WGPUInstanceBackend_DX12,
        };
        const inst_desc: c.WGPUInstanceDescriptor = .{ .nextInChain = &extras.chain };
        const instance = c.wgpuCreateInstance(&inst_desc) orelse return error.InstanceCreate;
        errdefer c.wgpuInstanceRelease(instance);

        const surface: c.WGPUSurface = if (window) |w| try createSurface(instance, w) else null;
        errdefer if (surface != null) c.wgpuSurfaceRelease(surface);

        // --- adapter
        var adapter_result: struct { adapter: c.WGPUAdapter = null, done: bool = false } = .{};
        const adapter_opts: c.WGPURequestAdapterOptions = .{
            .compatibleSurface = surface,
            .powerPreference = c.WGPUPowerPreference_HighPerformance,
        };
        _ = c.wgpuInstanceRequestAdapter(instance, &adapter_opts, .{
            .mode = c.WGPUCallbackMode_AllowProcessEvents,
            .callback = struct {
                fn cb(status: c.WGPURequestAdapterStatus, adapter: c.WGPUAdapter, message: c.WGPUStringView, ud1: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                    const r: *@TypeOf(adapter_result) = @ptrCast(@alignCast(ud1));
                    if (status == c.WGPURequestAdapterStatus_Success) r.adapter = adapter else log.err("wgpu: request adapter failed: {s}", .{stringView(message)});
                    r.done = true;
                }
            }.cb,
            .userdata1 = &adapter_result,
        });
        var spins: u32 = 0;
        while (!adapter_result.done and spins < 1_000_000) : (spins += 1) c.wgpuInstanceProcessEvents(instance);
        const adapter = adapter_result.adapter orelse return error.AdapterRequest;
        errdefer c.wgpuAdapterRelease(adapter);

        var self: Gpu = .{
            .instance = instance,
            .surface = surface,
            .adapter = adapter,
            .device = null,
            .queue = null,
            .format = c.WGPUTextureFormat_Undefined,
            .vsync = opts.vsync,
        };
        self.readAdapterInfo();

        // --- device
        var device_result: struct { device: c.WGPUDevice = null, done: bool = false } = .{};
        var device_desc: c.WGPUDeviceDescriptor = .{
            .label = str("zigmol device"),
        };
        device_desc.deviceLostCallbackInfo = .{
            .mode = c.WGPUCallbackMode_AllowSpontaneous,
            .callback = onDeviceLost,
        };
        device_desc.uncapturedErrorCallbackInfo = .{
            .callback = onUncapturedError,
            .userdata1 = null, // patched below once `self` has its final address
        };
        _ = c.wgpuAdapterRequestDevice(adapter, &device_desc, .{
            .mode = c.WGPUCallbackMode_AllowProcessEvents,
            .callback = struct {
                fn cb(status: c.WGPURequestDeviceStatus, device: c.WGPUDevice, message: c.WGPUStringView, ud1: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                    const r: *@TypeOf(device_result) = @ptrCast(@alignCast(ud1));
                    if (status == c.WGPURequestDeviceStatus_Success) r.device = device else log.err("wgpu: request device failed: {s}", .{stringView(message)});
                    r.done = true;
                }
            }.cb,
            .userdata1 = &device_result,
        });
        spins = 0;
        while (!device_result.done and spins < 1_000_000) : (spins += 1) c.wgpuInstanceProcessEvents(instance);
        self.device = device_result.device orelse return error.DeviceRequest;
        errdefer c.wgpuDeviceRelease(self.device);
        self.queue = c.wgpuDeviceGetQueue(self.device);

        if (surface == null) {
            self.format = c.WGPUTextureFormat_RGBA8Unorm;
            log.info("gpu: wgpu-native {d}, backend {s}, adapter {s} (headless)", .{ c.wgpuGetVersion(), self.backendName(), self.adapterName() });
            return self;
        }
        // --- surface format
        var caps: c.WGPUSurfaceCapabilities = .{};
        if (c.wgpuSurfaceGetCapabilities(surface, adapter, &caps) != c.WGPUStatus_Success) return error.SurfaceCapabilities;
        defer c.wgpuSurfaceCapabilitiesFreeMembers(caps);
        if (caps.formatCount == 0) return error.SurfaceCapabilities;
        // Prefer a non-sRGB 8-bit format: Dear ImGui outputs display-referred colors.
        self.format = caps.formats[0];
        for (caps.formats[0..caps.formatCount]) |f| {
            if (f == c.WGPUTextureFormat_BGRA8Unorm or f == c.WGPUTextureFormat_RGBA8Unorm) {
                self.format = f;
                break;
            }
        }
        // wgpu panics on an unsupported present mode, so pick from the capabilities.
        for (caps.presentModes[0..caps.presentModeCount]) |pm| {
            if (pm == c.WGPUPresentMode_Immediate) self.fast_present_mode = pm;
            if (pm == c.WGPUPresentMode_Mailbox and self.fast_present_mode != c.WGPUPresentMode_Immediate) self.fast_present_mode = pm;
        }

        const size = window.?.framebufferSize();
        self.configure(size[0], size[1]);
        log.info("gpu: wgpu-native {d}, backend {s}, adapter {s}", .{ c.wgpuGetVersion(), self.backendName(), self.adapterName() });
        return self;
    }

    pub fn deinit(self: *Gpu) void {
        self.releaseDepth();
        if (self.surface != null) c.wgpuSurfaceUnconfigure(self.surface);
        c.wgpuQueueRelease(self.queue);
        c.wgpuDeviceRelease(self.device);
        c.wgpuAdapterRelease(self.adapter);
        if (self.surface != null) c.wgpuSurfaceRelease(self.surface);
        c.wgpuInstanceRelease(self.instance);
        self.* = undefined;
    }

    /// (Re)configure the swapchain. Safe to call every time the framebuffer size changes.
    pub fn configure(self: *Gpu, width: u32, height: u32) void {
        if (width == 0 or height == 0) return;
        self.width = width;
        self.height = height;
        const config: c.WGPUSurfaceConfiguration = .{
            .device = self.device,
            .format = self.format,
            .usage = c.WGPUTextureUsage_RenderAttachment,
            .width = width,
            .height = height,
            .alphaMode = c.WGPUCompositeAlphaMode_Auto,
            .presentMode = if (self.vsync) c.WGPUPresentMode_Fifo else self.fast_present_mode,
        };
        c.wgpuSurfaceConfigure(self.surface, &config);
        self.createDepth();
    }

    fn releaseDepth(self: *Gpu) void {
        if (self.depth_view != null) c.wgpuTextureViewRelease(self.depth_view);
        if (self.depth_tex != null) c.wgpuTextureRelease(self.depth_tex);
        self.depth_view = null;
        self.depth_tex = null;
    }

    fn createDepth(self: *Gpu) void {
        self.releaseDepth();
        self.depth_tex = c.wgpuDeviceCreateTexture(self.device, &.{
            .label = str("depth"),
            .usage = c.WGPUTextureUsage_RenderAttachment,
            .dimension = c.WGPUTextureDimension_2D,
            .size = .{ .width = self.width, .height = self.height, .depthOrArrayLayers = 1 },
            .format = depth_format,
            .mipLevelCount = 1,
            .sampleCount = 1,
        });
        if (self.depth_tex != null) self.depth_view = c.wgpuTextureCreateView(self.depth_tex, null);
    }

    /// Acquire the next swapchain image and a command encoder. Returns null when
    /// the surface is outdated (resized/minimized); the caller skips this frame.
    pub fn beginFrame(self: *Gpu) Error!?Frame {
        if (self.capture_next) {
            self.capture_next = false;
            return try self.beginCaptureFrame();
        }
        var st: c.WGPUSurfaceTexture = .{};
        c.wgpuSurfaceGetCurrentTexture(self.surface, &st);
        switch (st.status) {
            c.WGPUSurfaceGetCurrentTextureStatus_SuccessOptimal,
            c.WGPUSurfaceGetCurrentTextureStatus_SuccessSuboptimal,
            => {},
            c.WGPUSurfaceGetCurrentTextureStatus_Timeout,
            c.WGPUSurfaceGetCurrentTextureStatus_Outdated,
            c.WGPUSurfaceGetCurrentTextureStatus_Lost,
            => {
                if (st.texture != null) c.wgpuTextureRelease(st.texture);
                self.configure(self.width, self.height);
                return null;
            },
            else => return error.SurfaceTexture,
        }
        const view = c.wgpuTextureCreateView(st.texture, null);
        const encoder = c.wgpuDeviceCreateCommandEncoder(self.device, &.{ .label = str("frame") });
        return .{ .texture = st.texture, .view = view, .encoder = encoder };
    }

    /// Open the scene pass: color cleared to `clear`, depth cleared to 1.
    pub fn beginScenePass(self: *Gpu, frame: Frame, clear: Color) c.WGPURenderPassEncoder {
        const attachment: c.WGPURenderPassColorAttachment = .{
            .view = frame.view,
            .depthSlice = c.WGPU_DEPTH_SLICE_UNDEFINED,
            .loadOp = c.WGPULoadOp_Clear,
            .storeOp = c.WGPUStoreOp_Store,
            .clearValue = .{ .r = clear.r, .g = clear.g, .b = clear.b, .a = clear.a },
        };
        const depth: c.WGPURenderPassDepthStencilAttachment = .{
            .view = self.depth_view,
            .depthLoadOp = c.WGPULoadOp_Clear,
            .depthStoreOp = c.WGPUStoreOp_Store,
            .depthClearValue = 1.0,
            .stencilLoadOp = c.WGPULoadOp_Undefined,
            .stencilStoreOp = c.WGPUStoreOp_Undefined,
        };
        const pass_desc: c.WGPURenderPassDescriptor = .{
            .label = str("scene"),
            .colorAttachmentCount = 1,
            .colorAttachments = &attachment,
            .depthStencilAttachment = &depth,
        };
        return c.wgpuCommandEncoderBeginRenderPass(frame.encoder, &pass_desc);
    }

    /// Open the UI pass on top of the scene (color preserved, no depth).
    pub fn beginUiPass(_: *Gpu, frame: Frame) c.WGPURenderPassEncoder {
        const attachment: c.WGPURenderPassColorAttachment = .{
            .view = frame.view,
            .depthSlice = c.WGPU_DEPTH_SLICE_UNDEFINED,
            .loadOp = c.WGPULoadOp_Load,
            .storeOp = c.WGPUStoreOp_Store,
        };
        const pass_desc: c.WGPURenderPassDescriptor = .{
            .label = str("ui"),
            .colorAttachmentCount = 1,
            .colorAttachments = &attachment,
        };
        return c.wgpuCommandEncoderBeginRenderPass(frame.encoder, &pass_desc);
    }

    pub fn endPass(_: *Gpu, pass: c.WGPURenderPassEncoder) void {
        c.wgpuRenderPassEncoderEnd(pass);
        c.wgpuRenderPassEncoderRelease(pass);
    }

    /// Render into an offscreen texture of the swapchain's size/format with a
    /// readback buffer attached (used by `--screenshot` and, from M3, `save image`).
    fn beginCaptureFrame(self: *Gpu) Error!?Frame {
        return self.beginCaptureFrameSized(self.width, self.height, self.format);
    }

    /// Offscreen frame of an arbitrary size (`save image`, headless rendering).
    pub fn beginCaptureFrameSized(self: *Gpu, width: u32, height: u32, format: c.WGPUTextureFormat) Error!?Frame {
        const bytes_per_row = alignUp(width * 4, 256);
        const tex_desc: c.WGPUTextureDescriptor = .{
            .label = str("capture"),
            .usage = c.WGPUTextureUsage_RenderAttachment | c.WGPUTextureUsage_CopySrc,
            .dimension = c.WGPUTextureDimension_2D,
            .size = .{ .width = width, .height = height, .depthOrArrayLayers = 1 },
            .format = format,
            .mipLevelCount = 1,
            .sampleCount = 1,
        };
        const texture = c.wgpuDeviceCreateTexture(self.device, &tex_desc) orelse return error.SurfaceTexture;
        const buf_desc: c.WGPUBufferDescriptor = .{
            .label = str("capture readback"),
            .usage = c.WGPUBufferUsage_MapRead | c.WGPUBufferUsage_CopyDst,
            .size = @as(u64, bytes_per_row) * height,
        };
        const buffer = c.wgpuDeviceCreateBuffer(self.device, &buf_desc) orelse {
            c.wgpuTextureRelease(texture);
            return error.SurfaceTexture;
        };
        const view = c.wgpuTextureCreateView(texture, null);
        const encoder = c.wgpuDeviceCreateCommandEncoder(self.device, &.{ .label = str("frame") });
        return .{ .texture = texture, .view = view, .encoder = encoder, .capture = .{
            .texture = texture,
            .buffer = buffer,
            .width = width,
            .height = height,
            .bytes_per_row = bytes_per_row,
            .format = format,
        } };
    }

    pub fn endFrame(self: *Gpu, frame: Frame) void {
        if (frame.capture) |cap| {
            const src: c.WGPUTexelCopyTextureInfo = .{ .texture = cap.texture, .mipLevel = 0, .origin = .{}, .aspect = c.WGPUTextureAspect_All };
            const dst: c.WGPUTexelCopyBufferInfo = .{
                .layout = .{ .offset = 0, .bytesPerRow = cap.bytes_per_row, .rowsPerImage = cap.height },
                .buffer = cap.buffer,
            };
            const extent: c.WGPUExtent3D = .{ .width = cap.width, .height = cap.height, .depthOrArrayLayers = 1 };
            c.wgpuCommandEncoderCopyTextureToBuffer(frame.encoder, &src, &dst, &extent);
        }
        const cmd = c.wgpuCommandEncoderFinish(frame.encoder, &.{ .label = str("frame") });
        c.wgpuCommandEncoderRelease(frame.encoder);
        c.wgpuQueueSubmit(self.queue, 1, &cmd);
        c.wgpuCommandBufferRelease(cmd);
        if (frame.capture == null) _ = c.wgpuSurfacePresent(self.surface);
        c.wgpuTextureViewRelease(frame.view);
        if (frame.capture == null) c.wgpuTextureRelease(frame.texture);
    }

    /// Map the capture buffer of a frame opened after `capture_next = true` and
    /// return the pixels as RGBA. Releases the capture resources.
    pub fn readCapture(self: *Gpu, gpa: std.mem.Allocator, frame: Frame) !Image {
        const cap = frame.capture orelse return error.NoCapture;
        defer {
            c.wgpuBufferRelease(cap.buffer);
            c.wgpuTextureRelease(cap.texture);
        }
        const size: usize = @as(usize, cap.bytes_per_row) * cap.height;
        var mapped: struct { done: bool = false, ok: bool = false } = .{};
        _ = c.wgpuBufferMapAsync(cap.buffer, c.WGPUMapMode_Read, 0, size, .{
            .mode = c.WGPUCallbackMode_AllowProcessEvents,
            .callback = struct {
                fn cb(status: c.WGPUMapAsyncStatus, message: c.WGPUStringView, ud1: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                    const m: *@TypeOf(mapped) = @ptrCast(@alignCast(ud1));
                    m.ok = status == c.WGPUMapAsyncStatus_Success;
                    if (!m.ok) log.err("wgpu: map failed: {s}", .{stringView(message)});
                    m.done = true;
                }
            }.cb,
            .userdata1 = &mapped,
        });
        var spins: u32 = 0;
        while (!mapped.done and spins < 1000) : (spins += 1) _ = c.wgpuDevicePoll(self.device, 1, null);
        if (!mapped.ok) return error.MapFailed;
        const ptr: [*]const u8 = @ptrCast(c.wgpuBufferGetConstMappedRange(cap.buffer, 0, size) orelse return error.MapFailed);
        defer c.wgpuBufferUnmap(cap.buffer);

        const rgba = try gpa.alloc(u8, @as(usize, cap.width) * cap.height * 4);
        errdefer gpa.free(rgba);
        const swap_rb = cap.format == c.WGPUTextureFormat_BGRA8Unorm or cap.format == c.WGPUTextureFormat_BGRA8UnormSrgb;
        var y: usize = 0;
        while (y < cap.height) : (y += 1) {
            const row = ptr[y * cap.bytes_per_row ..][0 .. @as(usize, cap.width) * 4];
            const out = rgba[y * cap.width * 4 ..][0 .. @as(usize, cap.width) * 4];
            @memcpy(out, row);
            if (swap_rb) {
                var i: usize = 0;
                while (i < out.len) : (i += 4) std.mem.swap(u8, &out[i], &out[i + 2]);
            }
        }
        return .{ .width = cap.width, .height = cap.height, .rgba = rgba };
    }

    pub fn backendName(self: *const Gpu) []const u8 {
        return switch (self.backend) {
            c.WGPUBackendType_Vulkan => "Vulkan",
            c.WGPUBackendType_D3D12 => "D3D12",
            c.WGPUBackendType_D3D11 => "D3D11",
            c.WGPUBackendType_Metal => "Metal",
            c.WGPUBackendType_OpenGL => "OpenGL",
            c.WGPUBackendType_OpenGLES => "OpenGL ES",
            else => "unknown",
        };
    }

    pub fn adapterName(self: *const Gpu) []const u8 {
        return self.adapter_name[0..self.adapter_name_len];
    }

    fn readAdapterInfo(self: *Gpu) void {
        var info: c.WGPUAdapterInfo = .{};
        if (c.wgpuAdapterGetInfo(self.adapter, &info) != c.WGPUStatus_Success) return;
        defer c.wgpuAdapterInfoFreeMembers(info);
        self.backend = info.backendType;
        const name = stringView(info.device);
        const n = @min(name.len, self.adapter_name.len);
        @memcpy(self.adapter_name[0..n], name[0..n]);
        self.adapter_name_len = n;
    }
};

fn createSurface(instance: c.WGPUInstance, window: *const Window) Error!c.WGPUSurface {
    const native = window.native() catch return error.SurfaceCreate;
    var xlib: c.WGPUSurfaceSourceXlibWindow = .{};
    var wl: c.WGPUSurfaceSourceWaylandSurface = .{};
    var win: c.WGPUSurfaceSourceWindowsHWND = .{};
    const chain: [*c]c.WGPUChainedStruct = switch (native) {
        .x11 => |h| blk: {
            xlib = .{ .chain = .{ .sType = c.WGPUSType_SurfaceSourceXlibWindow }, .display = h.display, .window = h.window };
            break :blk &xlib.chain;
        },
        .wayland => |h| blk: {
            wl = .{ .chain = .{ .sType = c.WGPUSType_SurfaceSourceWaylandSurface }, .display = h.display, .surface = h.surface };
            break :blk &wl.chain;
        },
        .win32 => |h| blk: {
            win = .{ .chain = .{ .sType = c.WGPUSType_SurfaceSourceWindowsHWND }, .hinstance = h.hinstance, .hwnd = h.hwnd };
            break :blk &win.chain;
        },
    };
    const desc: c.WGPUSurfaceDescriptor = .{ .nextInChain = chain, .label = str("zigmol surface") };
    return c.wgpuInstanceCreateSurface(instance, &desc) orelse error.SurfaceCreate;
}

fn alignUp(v: u32, a: u32) u32 {
    return (v + a - 1) / a * a;
}

pub fn str(s: [:0]const u8) c.WGPUStringView {
    return .{ .data = s.ptr, .length = s.len };
}

pub fn stringView(sv: c.WGPUStringView) []const u8 {
    if (sv.data == null) return "";
    if (sv.length == c.WGPU_STRLEN) return std.mem.span(sv.data);
    return sv.data[0..sv.length];
}

fn onLog(level: c.WGPULogLevel, message: c.WGPUStringView, _: ?*anyopaque) callconv(.c) void {
    const msg = stringView(message);
    switch (level) {
        c.WGPULogLevel_Error => log.err("wgpu: {s}", .{msg}),
        c.WGPULogLevel_Warn => log.warn("wgpu: {s}", .{msg}),
        else => std.log.debug("wgpu: {s}", .{msg}),
    }
}

fn onDeviceLost(_: [*c]const c.WGPUDevice, reason: c.WGPUDeviceLostReason, message: c.WGPUStringView, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    log.err("wgpu: device lost ({d}): {s}", .{ reason, stringView(message) });
}

fn onUncapturedError(_: [*c]const c.WGPUDevice, kind: c.WGPUErrorType, message: c.WGPUStringView, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    log.err("wgpu: uncaptured error ({d}): {s}", .{ kind, stringView(message) });
}

test "alignUp" {
    try std.testing.expectEqual(@as(u32, 256), alignUp(1, 256));
    try std.testing.expectEqual(@as(u32, 512), alignUp(512, 256));
    try std.testing.expectEqual(@as(u32, 5120), alignUp(1280 * 4, 256));
}

test "stringView handles null and nul-terminated views" {
    try std.testing.expectEqualStrings("", stringView(.{ .data = null, .length = 0 }));
    try std.testing.expectEqualStrings("abc", stringView(str("abc")));
    try std.testing.expectEqualStrings("abc", stringView(.{ .data = "abc", .length = c.WGPU_STRLEN }));
}
