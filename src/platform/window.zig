//! GLFW window wrapper. The only module that talks to GLFW directly besides the
//! Dear ImGui platform backend.
const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");
const native_dialog = @import("native_dialog.zig");
const log = @import("../log.zig");

pub const Platform = enum { any, x11, wayland, win32 };

/// Native handles needed to create a WebGPU surface.
pub const Native = union(enum) {
    x11: struct { display: *anyopaque, window: u64 },
    wayland: struct { display: *anyopaque, surface: *anyopaque },
    win32: struct { hinstance: ?*anyopaque, hwnd: *anyopaque },
};

// glfw3native.h is not translated (it pulls in windows.h / Xlib.h); declare the
// handful of accessors we need by hand. Only the ones for the current OS are referenced.
extern fn glfwGetX11Display() ?*anyopaque;
extern fn glfwGetX11Window(window: ?*c.GLFWwindow) c_ulong;
extern fn glfwGetWaylandDisplay() ?*anyopaque;
extern fn glfwGetWaylandWindow(window: ?*c.GLFWwindow) ?*anyopaque;
extern fn glfwGetWin32Window(window: ?*c.GLFWwindow) ?*anyopaque;
// src/platform/glfw_wl.c (Linux build only): compositor-driven move / resize on Wayland
extern fn zm_glfw_wl_move(window: ?*c.GLFWwindow) c_int;
extern fn zm_glfw_wl_resize(window: ?*c.GLFWwindow, edges: c_int) c_int;
extern fn zm_glfw_wl_ime_init(window: ?*c.GLFWwindow, debug_log: c_int) c_int;
extern fn zm_glfw_wl_ime_update(want: c_int, x: c_int, y: c_int, w: c_int, h: c_int) void;
extern fn zm_glfw_wl_ime_preedit(buf: [*]u8, cap: c_int) c_int;
// Windows: the OS moves the window itself (the modal move loop a real title bar starts).
extern "user32" fn ReleaseCapture() callconv(.winapi) c_int;
extern "user32" fn SendMessageW(hwnd: ?*anyopaque, msg: c_uint, wparam: usize, lparam: isize) callconv(.winapi) isize;
extern "user32" fn PostMessageW(hwnd: ?*anyopaque, msg: c_uint, wparam: usize, lparam: isize) callconv(.winapi) c_int;
// src/platform/win32_frame.c (Windows build only): standard window styles with our own header
extern fn zm_win32_frame_install(hwnd: ?*anyopaque, custom: c_int) c_int;
extern fn zm_win32_frame_set_custom(custom: c_int) void;
extern fn zm_win32_frame_custom() c_int;
extern fn zm_win32_frame_set_caption(x0: c_int, x1: c_int, h: c_int, border: c_int) void;
extern fn zm_win32_dpi_scale(hwnd: ?*anyopaque) f32;
extern fn zm_win32_ime_position(hwnd: ?*anyopaque, x: c_int, y: c_int, line_h: c_int) void;
extern fn zm_win32_text_scale() f32;
const WM_NCLBUTTONDOWN: c_uint = 0x00A1;
const WM_LBUTTONUP: c_uint = 0x0202;
const HTCAPTION: usize = 2;

pub const Error = error{ GlfwInit, WindowCreate, NativeHandle };

pub const Options = struct {
    width: u32 = 1280,
    height: u32 = 800,
    title: [:0]const u8 = "zigmol",
    platform: Platform = .any,
    /// Wayland: let GLFW load libdecor for window decorations. libdecor pulls in
    /// GTK (~20 MB RSS, ~100 ms); the mock draws its own title bar, so this can be off.
    libdecor: bool = true,
    /// OS title bar. Off by default: the mock's menu bar is the title bar (docs/mock).
    decorated: bool = false,
};

pub const Window = struct {
    handle: *c.GLFWwindow,
    /// Set by callbacks when the window needs to be redrawn (resize, expose).
    dirty: bool = true,
    /// Called from the framebuffer-size callback with the new size. Windows runs resizing and
    /// moving (and the restore when a maximized window is dragged) in a modal loop inside
    /// glfwPollEvents, so without a frame drawn from here the last image is just stretched to
    /// the new size until the mouse is released.
    resize_hook: ?struct { ctx: *anyopaque, run: *const fn (*anyopaque) void } = null,

    pub fn init(opts: Options) Error!Window {
        _ = c.glfwSetErrorCallback(onError);
        switch (opts.platform) {
            .any => {},
            .x11 => c.glfwInitHint(c.GLFW_PLATFORM, c.GLFW_PLATFORM_X11),
            .wayland => c.glfwInitHint(c.GLFW_PLATFORM, c.GLFW_PLATFORM_WAYLAND),
            .win32 => c.glfwInitHint(c.GLFW_PLATFORM, c.GLFW_PLATFORM_WIN32),
        }
        if (!opts.libdecor) c.glfwInitHint(c.GLFW_WAYLAND_LIBDECOR, c.GLFW_WAYLAND_DISABLE_LIBDECOR);
        if (c.glfwInit() != c.GLFW_TRUE) return error.GlfwInit;
        errdefer c.glfwTerminate();

        c.glfwWindowHint(c.GLFW_CLIENT_API, c.GLFW_NO_API);
        c.glfwWindowHint(c.GLFW_SCALE_TO_MONITOR, c.GLFW_TRUE);
        // Windows keeps the standard frame styles (snap, shadow, system menu) and removes the
        // OS title bar through win32_frame.c instead of an undecorated (WS_POPUP) window
        const is_windows = @import("builtin").os.tag == .windows;
        c.glfwWindowHint(c.GLFW_DECORATED, if (opts.decorated or is_windows) c.GLFW_TRUE else c.GLFW_FALSE);
        // the app id / WM_CLASS the desktop matches against zigmol.desktop (--install-desktop)
        c.glfwWindowHintString(c.GLFW_WAYLAND_APP_ID, "zigmol");
        c.glfwWindowHintString(c.GLFW_X11_CLASS_NAME, "zigmol");
        c.glfwWindowHintString(c.GLFW_X11_INSTANCE_NAME, "zigmol");
        const handle = c.glfwCreateWindow(
            @intCast(opts.width),
            @intCast(opts.height),
            opts.title.ptr,
            null,
            null,
        ) orelse return error.WindowCreate;
        log.info("window: GLFW {s}, platform {s}", .{ c.glfwGetVersionString(), platformName() });
        // X11 / Windows take the icon from the window; Wayland shows the desktop entry's icon
        if (c.glfwGetPlatform() != c.GLFW_PLATFORM_WAYLAND) {
            const rgba = @import("assets").icon_64_rgba;
            var img: c.GLFWimage = .{ .width = 64, .height = 64, .pixels = @constCast(rgba.ptr) };
            c.glfwSetWindowIcon(handle, 1, &img);
        }
        if (is_windows) {
            if (zm_win32_frame_install(glfwGetWin32Window(handle), if (opts.decorated) 0 else 1) == 0) log.warn("window: could not install the custom frame", .{});
        }
        return .{ .handle = handle };
    }

    /// Windows: where the header's drag strip is this frame (client px) and the resize band.
    pub fn setCaption(_: *Window, x0: i32, x1: i32, h: i32, border: i32) void {
        if (@import("builtin").os.tag == .windows) zm_win32_frame_set_caption(x0, x1, h, border);
    }

    // ---- window controls for the undecorated (mock-style) window

    pub fn setDecorated(self: *Window, on: bool) void {
        if (@import("builtin").os.tag == .windows) return zm_win32_frame_set_custom(if (on) 0 else 1);
        c.glfwSetWindowAttrib(self.handle, c.GLFW_DECORATED, if (on) c.GLFW_TRUE else c.GLFW_FALSE);
    }

    pub fn isDecorated(self: *const Window) bool {
        if (@import("builtin").os.tag == .windows) return zm_win32_frame_custom() == 0;
        return c.glfwGetWindowAttrib(self.handle, c.GLFW_DECORATED) == c.GLFW_TRUE;
    }

    pub fn iconify(self: *Window) void {
        c.glfwIconifyWindow(self.handle);
    }

    pub fn isMaximized(self: *const Window) bool {
        return c.glfwGetWindowAttrib(self.handle, c.GLFW_MAXIMIZED) == c.GLFW_TRUE;
    }

    pub fn restore(self: *Window) void {
        c.glfwRestoreWindow(self.handle);
    }

    pub fn toggleMaximize(self: *Window) void {
        if (self.isMaximized()) c.glfwRestoreWindow(self.handle) else c.glfwMaximizeWindow(self.handle);
    }

    /// Window position and size in screen coordinates (not framebuffer pixels).
    pub fn pos(self: *const Window) [2]i32 {
        var x: c_int = 0;
        var y: c_int = 0;
        c.glfwGetWindowPos(self.handle, &x, &y);
        return .{ x, y };
    }

    pub fn setPos(self: *Window, x: i32, y: i32) void {
        c.glfwSetWindowPos(self.handle, x, y);
    }

    pub fn size(self: *const Window) [2]i32 {
        var w: c_int = 0;
        var h: c_int = 0;
        c.glfwGetWindowSize(self.handle, &w, &h);
        return .{ w, h };
    }

    pub fn setSize(self: *Window, w: i32, h: i32) void {
        c.glfwSetWindowSize(self.handle, @max(w, 320), @max(h, 240));
    }

    /// Cursor in screen coordinates (the units of `pos` / `size`), for the manual window move
    /// and resize: deriving them from this never feeds back into the next mouse delta.
    pub fn cursorScreenPos(self: *const Window) [2]f64 {
        var x: f64 = 0;
        var y: f64 = 0;
        c.glfwGetCursorPos(self.handle, &x, &y);
        const p = self.pos();
        return .{ x + @as(f64, @floatFromInt(p[0])), y + @as(f64, @floatFromInt(p[1])) };
    }

    pub fn isWayland() bool {
        return c.glfwGetPlatform() == c.GLFW_PLATFORM_WAYLAND;
    }

    /// The handle a native file dialog is made modal to (none on Wayland).
    pub fn dialogOwner(self: *const Window) native_dialog.Owner {
        if (@import("builtin").os.tag == .windows) return .{ .hwnd = glfwGetWin32Window(self.handle) };
        if (@import("builtin").os.tag == .linux and !isWayland()) return .{ .x11_window = glfwGetX11Window(self.handle) };
        return .{};
    }

    /// Bring the window to the front with keyboard focus (after a modal dialog on another thread closes).
    pub fn focus(self: *Window) void {
        c.glfwFocusWindow(self.handle);
    }

    /// Wayland: connect to the compositor's text input (IME) protocol. False when not offered
    /// (then typing Japanese needs the X11 platform, where GLFW uses XIM).
    pub fn imeInit(self: *Window, debug_log: bool) bool {
        if (@import("builtin").os.tag != .linux or !isWayland()) return false;
        return zm_glfw_wl_ime_init(self.handle, @intFromBool(debug_log)) != 0;
    }

    /// Windows IME: move the composition / candidate windows to the caret (client px).
    pub fn imePositionWin32(self: *Window, x: i32, y: i32, line_h: i32) void {
        if (@import("builtin").os.tag != .windows) return;
        zm_win32_ime_position(glfwGetWin32Window(self.handle), x, y, line_h);
    }

    /// Wayland IME: whether a text field is active and where its caret is (window px).
    pub fn imeUpdate(_: *Window, want: bool, x: i32, y: i32, w: i32, h: i32) void {
        if (@import("builtin").os.tag != .linux or !isWayland()) return;
        zm_glfw_wl_ime_update(@intFromBool(want), x, y, w, h);
    }

    /// Wayland IME: the text being composed (empty when none).
    pub fn imePreedit(_: *Window, buf: []u8) []const u8 {
        if (@import("builtin").os.tag != .linux or !isWayland()) return buf[0..0];
        const n = zm_glfw_wl_ime_preedit(buf.ptr, @intCast(buf.len));
        return buf[0..@intCast(n)];
    }

    /// Wayland: hand the current pointer drag to the compositor as a window move.
    /// Returns false where that is not available (then the caller moves the window itself).
    pub fn beginNativeMove(self: *Window) bool {
        if (@import("builtin").os.tag == .windows) {
            // Moving the window ourselves from per-frame mouse deltas makes it shake (each move
            // shifts the next delta); hand the drag to the OS like a real title bar would.
            const hwnd = glfwGetWin32Window(self.handle) orelse return false;
            _ = ReleaseCapture();
            _ = SendMessageW(hwnd, WM_NCLBUTTONDOWN, HTCAPTION, 0); // returns when the drag ends
            // the modal loop swallowed the button-up: give GLFW (and so the UI) one, or the
            // header thinks the button is still down and starts the next drag at once
            _ = PostMessageW(hwnd, WM_LBUTTONUP, 0, 0);
            return true;
        }
        if (@import("builtin").os.tag != .linux or !isWayland()) return false;
        return zm_glfw_wl_move(self.handle) != 0;
    }

    /// Wayland: compositor-driven resize from the given edges (bit 0 left, 1 right, 2 top, 3 bottom).
    pub fn beginNativeResize(self: *Window, edges: u4) bool {
        if (@import("builtin").os.tag != .linux or !isWayland()) return false;
        // xdg_toplevel edges: top 1, bottom 2, left 4, right 8
        var xdg: c_int = 0;
        if (edges & 4 != 0) xdg |= 1;
        if (edges & 8 != 0) xdg |= 2;
        if (edges & 1 != 0) xdg |= 4;
        if (edges & 2 != 0) xdg |= 8;
        return zm_glfw_wl_resize(self.handle, xdg) != 0;
    }

    pub fn deinit(self: *Window) void {
        c.glfwDestroyWindow(self.handle);
        c.glfwTerminate();
        self.* = undefined;
    }

    /// Install callbacks that mark the window dirty on any input, resize or
    /// expose. Must be called BEFORE the ImGui GLFW backend is initialized: the
    /// backend replaces the input callbacks and chains to the previous ones.
    pub fn installCallbacks(self: *Window) void {
        c.glfwSetWindowUserPointer(self.handle, self);
        _ = c.glfwSetWindowRefreshCallback(self.handle, onRefresh);
        _ = c.glfwSetFramebufferSizeCallback(self.handle, onFramebufferSize);
        _ = c.glfwSetCursorPosCallback(self.handle, onCursorPos);
        _ = c.glfwSetCursorEnterCallback(self.handle, onCursorEnter);
        _ = c.glfwSetMouseButtonCallback(self.handle, onMouseButton);
        _ = c.glfwSetScrollCallback(self.handle, onScroll);
        _ = c.glfwSetKeyCallback(self.handle, onKey);
        _ = c.glfwSetCharCallback(self.handle, onChar);
        _ = c.glfwSetWindowFocusCallback(self.handle, onFocus);
    }

    pub fn requestClose(self: *Window) void {
        c.glfwSetWindowShouldClose(self.handle, c.GLFW_TRUE);
    }

    pub fn shouldClose(self: *const Window) bool {
        return c.glfwWindowShouldClose(self.handle) == c.GLFW_TRUE;
    }

    pub fn framebufferSize(self: *const Window) [2]u32 {
        var w: c_int = 0;
        var h: c_int = 0;
        c.glfwGetFramebufferSize(self.handle, &w, &h);
        return .{ @intCast(@max(w, 0)), @intCast(@max(h, 0)) };
    }

    pub fn contentScale(self: *const Window) f32 {
        var sx: f32 = 1;
        var sy: f32 = 1;
        c.glfwGetWindowContentScale(self.handle, &sx, &sy);
        if (@import("builtin").os.tag == .windows) {
            // ask Windows directly as well: the larger answer is the real monitor scale
            const dpi = zm_win32_dpi_scale(glfwGetWin32Window(self.handle));
            if (dpi > sx) sx = dpi;
            // the accessibility text size applies on top of the display scale
            sx *= zm_win32_text_scale();
        }
        return if (sx > 0) sx else 1;
    }

    pub fn pollEvents() void {
        c.glfwPollEvents();
    }

    /// Wake a thread blocked in `waitEvents` (safe to call from any thread).
    pub fn postEmptyEvent() void {
        c.glfwPostEmptyEvent();
    }

    /// Block until an event arrives or `timeout_s` elapses.
    pub fn waitEvents(timeout_s: f64) void {
        c.glfwWaitEventsTimeout(timeout_s);
    }

    pub fn time() f64 {
        return c.glfwGetTime();
    }

    pub fn platformName() []const u8 {
        return switch (c.glfwGetPlatform()) {
            c.GLFW_PLATFORM_X11 => "x11",
            c.GLFW_PLATFORM_WAYLAND => "wayland",
            c.GLFW_PLATFORM_WIN32 => "win32",
            c.GLFW_PLATFORM_COCOA => "cocoa",
            c.GLFW_PLATFORM_NULL => "null",
            else => "unknown",
        };
    }

    pub fn native(self: *const Window) Error!Native {
        switch (builtin.os.tag) {
            .linux => switch (c.glfwGetPlatform()) {
                c.GLFW_PLATFORM_X11 => return .{ .x11 = .{
                    .display = glfwGetX11Display() orelse return error.NativeHandle,
                    .window = @intCast(glfwGetX11Window(self.handle)),
                } },
                c.GLFW_PLATFORM_WAYLAND => return .{ .wayland = .{
                    .display = glfwGetWaylandDisplay() orelse return error.NativeHandle,
                    .surface = glfwGetWaylandWindow(self.handle) orelse return error.NativeHandle,
                } },
                else => return error.NativeHandle,
            },
            .windows => return .{ .win32 = .{
                .hinstance = null,
                .hwnd = glfwGetWin32Window(self.handle) orelse return error.NativeHandle,
            } },
            else => @compileError("unsupported OS"),
        }
    }
};

fn onError(code: c_int, description: [*c]const u8) callconv(.c) void {
    log.err("glfw error 0x{x}: {s}", .{ code, description });
}

fn onRefresh(window: ?*c.GLFWwindow) callconv(.c) void {
    if (userWindow(window)) |w| w.dirty = true;
}

fn onFramebufferSize(window: ?*c.GLFWwindow, _: c_int, _: c_int) callconv(.c) void {
    if (userWindow(window)) |w| {
        w.dirty = true;
        if (w.resize_hook) |h| h.run(h.ctx);
    }
}

fn onCursorPos(window: ?*c.GLFWwindow, _: f64, _: f64) callconv(.c) void {
    if (userWindow(window)) |w| w.dirty = true;
}

fn onCursorEnter(window: ?*c.GLFWwindow, _: c_int) callconv(.c) void {
    if (userWindow(window)) |w| w.dirty = true;
}

fn onMouseButton(window: ?*c.GLFWwindow, _: c_int, _: c_int, _: c_int) callconv(.c) void {
    if (userWindow(window)) |w| w.dirty = true;
}

fn onScroll(window: ?*c.GLFWwindow, _: f64, _: f64) callconv(.c) void {
    if (userWindow(window)) |w| w.dirty = true;
}

fn onKey(window: ?*c.GLFWwindow, _: c_int, _: c_int, _: c_int, _: c_int) callconv(.c) void {
    if (userWindow(window)) |w| w.dirty = true;
}

fn onChar(window: ?*c.GLFWwindow, _: c_uint) callconv(.c) void {
    if (userWindow(window)) |w| w.dirty = true;
}

fn onFocus(window: ?*c.GLFWwindow, _: c_int) callconv(.c) void {
    if (userWindow(window)) |w| w.dirty = true;
}

fn userWindow(window: ?*c.GLFWwindow) ?*Window {
    const p = c.glfwGetWindowUserPointer(window) orelse return null;
    return @ptrCast(@alignCast(p));
}
