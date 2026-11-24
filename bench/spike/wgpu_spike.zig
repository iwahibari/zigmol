//! M0 spike: GLFW window + wgpu-native, clear + present only.
//! Prints one JSON line with startup time, memory and frame time, then exits.
const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");
const metrics = @import("metrics.zig");

extern fn glfwGetX11Display() ?*anyopaque;
extern fn glfwGetX11Window(window: ?*c.GLFWwindow) c_ulong;
extern fn glfwGetWaylandDisplay() ?*anyopaque;
extern fn glfwGetWaylandWindow(window: ?*c.GLFWwindow) ?*anyopaque;
extern fn glfwGetWin32Window(window: ?*c.GLFWwindow) ?*anyopaque;

fn sv(s: [:0]const u8) c.WGPUStringView {
    return .{ .data = s.ptr, .length = s.len };
}

pub fn main(init: std.process.Init) !void {
    const t_main = metrics.nowMs();
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const frames = metrics.parseFrames(args, 120);

    for (args) |a| if (std.mem.eql(u8, a, "--no-libdecor")) c.glfwInitHint(c.GLFW_WAYLAND_LIBDECOR, c.GLFW_WAYLAND_DISABLE_LIBDECOR);
    if (c.glfwInit() != c.GLFW_TRUE) return error.GlfwInit;
    defer c.glfwTerminate();
    c.glfwWindowHint(c.GLFW_CLIENT_API, c.GLFW_NO_API);
    const win = c.glfwCreateWindow(1280, 800, "spike-wgpu", null, null) orelse return error.Window;
    defer c.glfwDestroyWindow(win);

    // Restricting backends keeps wgpu from initializing the GL (EGL/Mesa) stack.
    var extras: c.WGPUInstanceExtras = .{ .chain = .{ .sType = c.WGPUSType_InstanceExtras }, .backends = c.WGPUInstanceBackend_Vulkan | c.WGPUInstanceBackend_DX12 };
    var inst_desc: c.WGPUInstanceDescriptor = .{};
    for (args) |a| if (std.mem.eql(u8, a, "--primary-backends")) {
        inst_desc.nextInChain = &extras.chain;
    };
    const instance = c.wgpuCreateInstance(&inst_desc) orelse return error.Instance;
    defer c.wgpuInstanceRelease(instance);

    var xlib: c.WGPUSurfaceSourceXlibWindow = .{};
    var wl: c.WGPUSurfaceSourceWaylandSurface = .{};
    var hwnd: c.WGPUSurfaceSourceWindowsHWND = .{};
    const chain: [*c]c.WGPUChainedStruct = switch (builtin.os.tag) {
        .linux => if (c.glfwGetPlatform() == c.GLFW_PLATFORM_WAYLAND) blk: {
            wl = .{ .chain = .{ .sType = c.WGPUSType_SurfaceSourceWaylandSurface }, .display = glfwGetWaylandDisplay(), .surface = glfwGetWaylandWindow(win) };
            break :blk &wl.chain;
        } else blk: {
            xlib = .{ .chain = .{ .sType = c.WGPUSType_SurfaceSourceXlibWindow }, .display = glfwGetX11Display(), .window = @intCast(glfwGetX11Window(win)) };
            break :blk &xlib.chain;
        },
        .windows => blk: {
            hwnd = .{ .chain = .{ .sType = c.WGPUSType_SurfaceSourceWindowsHWND }, .hinstance = null, .hwnd = glfwGetWin32Window(win) };
            break :blk &hwnd.chain;
        },
        else => @compileError("unsupported"),
    };
    const surface = c.wgpuInstanceCreateSurface(instance, &.{ .nextInChain = chain }) orelse return error.Surface;
    defer c.wgpuSurfaceRelease(surface);

    const Res = struct {
        adapter: c.WGPUAdapter = null,
        device: c.WGPUDevice = null,
        fn onAdapter(status: c.WGPURequestAdapterStatus, adapter: c.WGPUAdapter, _: c.WGPUStringView, ud: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
            const r: *@This() = @ptrCast(@alignCast(ud));
            if (status == c.WGPURequestAdapterStatus_Success) r.adapter = adapter;
        }
        fn onDevice(status: c.WGPURequestDeviceStatus, device: c.WGPUDevice, _: c.WGPUStringView, ud: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
            const r: *@This() = @ptrCast(@alignCast(ud));
            if (status == c.WGPURequestDeviceStatus_Success) r.device = device;
        }
    };
    var res: Res = .{};
    _ = c.wgpuInstanceRequestAdapter(instance, &.{ .compatibleSurface = surface }, .{ .mode = c.WGPUCallbackMode_AllowProcessEvents, .callback = Res.onAdapter, .userdata1 = &res });
    var spins: usize = 0;
    while (res.adapter == null and spins < 1_000_000) : (spins += 1) c.wgpuInstanceProcessEvents(instance);
    const adapter = res.adapter orelse return error.Adapter;
    defer c.wgpuAdapterRelease(adapter);

    var info: c.WGPUAdapterInfo = .{};
    _ = c.wgpuAdapterGetInfo(adapter, &info);
    const backend: []const u8 = switch (info.backendType) {
        c.WGPUBackendType_Vulkan => "Vulkan",
        c.WGPUBackendType_D3D12 => "D3D12",
        c.WGPUBackendType_OpenGL => "OpenGL",
        else => "other",
    };
    c.wgpuAdapterInfoFreeMembers(info);

    _ = c.wgpuAdapterRequestDevice(adapter, &.{ .label = sv("spike") }, .{ .mode = c.WGPUCallbackMode_AllowProcessEvents, .callback = Res.onDevice, .userdata1 = &res });
    spins = 0;
    while (res.device == null and spins < 1_000_000) : (spins += 1) c.wgpuInstanceProcessEvents(instance);
    const device = res.device orelse return error.Device;
    defer c.wgpuDeviceRelease(device);
    const queue = c.wgpuDeviceGetQueue(device);
    defer c.wgpuQueueRelease(queue);

    var caps: c.WGPUSurfaceCapabilities = .{};
    _ = c.wgpuSurfaceGetCapabilities(surface, adapter, &caps);
    defer c.wgpuSurfaceCapabilitiesFreeMembers(caps);
    var fw: c_int = 0;
    var fh: c_int = 0;
    c.glfwGetFramebufferSize(win, &fw, &fh);
    c.wgpuSurfaceConfigure(surface, &.{
        .device = device,
        .format = caps.formats[0],
        .usage = c.WGPUTextureUsage_RenderAttachment,
        .width = @intCast(fw),
        .height = @intCast(fh),
        .alphaMode = c.WGPUCompositeAlphaMode_Auto,
        .presentMode = c.WGPUPresentMode_Fifo,
    });
    defer c.wgpuSurfaceUnconfigure(surface);

    var first_frame_ms: f64 = 0;
    var startup_ms: ?f64 = null;
    var rss: ?u64 = null;
    var t_loop_start: f64 = 0;
    var n: u32 = 0;
    while (n < frames and c.glfwWindowShouldClose(win) == 0) {
        c.glfwPollEvents();
        var st: c.WGPUSurfaceTexture = .{};
        c.wgpuSurfaceGetCurrentTexture(surface, &st);
        if (st.status != c.WGPUSurfaceGetCurrentTextureStatus_SuccessOptimal and st.status != c.WGPUSurfaceGetCurrentTextureStatus_SuccessSuboptimal) {
            if (st.texture != null) c.wgpuTextureRelease(st.texture);
            continue;
        }
        const view = c.wgpuTextureCreateView(st.texture, null);
        const enc = c.wgpuDeviceCreateCommandEncoder(device, null);
        const att: c.WGPURenderPassColorAttachment = .{
            .view = view,
            .depthSlice = c.WGPU_DEPTH_SLICE_UNDEFINED,
            .loadOp = c.WGPULoadOp_Clear,
            .storeOp = c.WGPUStoreOp_Store,
            .clearValue = .{ .r = 0.04, .g = 0.04, .b = 0.05, .a = 1 },
        };
        const pass = c.wgpuCommandEncoderBeginRenderPass(enc, &.{ .colorAttachmentCount = 1, .colorAttachments = &att });
        c.wgpuRenderPassEncoderEnd(pass);
        c.wgpuRenderPassEncoderRelease(pass);
        const cmd = c.wgpuCommandEncoderFinish(enc, null);
        c.wgpuCommandEncoderRelease(enc);
        c.wgpuQueueSubmit(queue, 1, &cmd);
        c.wgpuCommandBufferRelease(cmd);
        _ = c.wgpuSurfacePresent(surface);
        c.wgpuTextureViewRelease(view);
        c.wgpuTextureRelease(st.texture);
        if (n == 0) {
            first_frame_ms = metrics.nowMs() - t_main;
            startup_ms = metrics.processUptimeMs(init.io);
            rss = metrics.rssKb(init.io);
            t_loop_start = metrics.nowMs();
        }
        n += 1;
    }
    const loop_ms = metrics.nowMs() - t_loop_start;
    metrics.print(.{
        .spike = "wgpu-native+glfw",
        .backend = backend,
        .startup_ms = startup_ms,
        .main_to_first_frame_ms = first_frame_ms,
        .rss_kb_after_first_frame = rss,
        .frames = n,
        .avg_frame_ms = if (n > 1) loop_ms / @as(f64, @floatFromInt(n - 1)) else 0,
    });
}
