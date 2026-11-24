//! M0 spike: sokol_app + sokol_gfx (OpenGL on Linux, D3D11 on Windows), clear only.
//! Prints the same JSON line as wgpu_spike.zig for comparison.
const std = @import("std");
const builtin = @import("builtin");
const sk = @import("sokol");
const metrics = @import("metrics.zig");

var g_frames: u32 = 120;
var g_n: u32 = 0;
var g_t_main: f64 = 0;
var g_first_frame_ms: f64 = 0;
var g_startup_ms: ?f64 = null;
var g_rss: ?u64 = null;
var g_t_loop_start: f64 = 0;
var g_io: std.Io = undefined;

fn onInit() callconv(.c) void {
    var desc: sk.sg_desc = .{};
    desc.environment = sk.sglue_environment();
    desc.logger.func = sk.slog_func;
    sk.sg_setup(&desc);
}

fn onFrame() callconv(.c) void {
    var pass: sk.sg_pass = .{};
    pass.action.colors[0].load_action = sk.SG_LOADACTION_CLEAR;
    pass.action.colors[0].clear_value = .{ .r = 0.04, .g = 0.04, .b = 0.05, .a = 1 };
    pass.swapchain = sk.sglue_swapchain();
    sk.sg_begin_pass(&pass);
    sk.sg_end_pass();
    sk.sg_commit();
    if (g_n == 0) {
        g_first_frame_ms = metrics.nowMs() - g_t_main;
        g_startup_ms = metrics.processUptimeMs(g_io);
        g_rss = metrics.rssKb(g_io);
        g_t_loop_start = metrics.nowMs();
    }
    g_n += 1;
    if (g_n >= g_frames) sk.sapp_request_quit();
}

fn onCleanup() callconv(.c) void {
    sk.sg_shutdown();
}

pub fn main(init: std.process.Init) !void {
    g_t_main = metrics.nowMs();
    g_io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    g_frames = metrics.parseFrames(args, 120);

    var desc: sk.sapp_desc = .{};
    desc.init_cb = onInit;
    desc.frame_cb = onFrame;
    desc.cleanup_cb = onCleanup;
    desc.width = 1280;
    desc.height = 800;
    desc.window_title = "spike-sokol";
    desc.swap_interval = 0;
    desc.logger.func = sk.slog_func;
    // Note (Linux/XWayland + Mesa): with vsync the GLX swap can wait forever for a
    // present event; run with `vblank_mode=0` to measure. See docs/spike-gpu.md.
    sk.sapp_run(&desc);

    const loop_ms = metrics.nowMs() - g_t_loop_start;
    metrics.print(.{
        .spike = "sokol_app+sokol_gfx",
        .backend = if (builtin.os.tag == .windows) "D3D11" else "OpenGL",
        .startup_ms = g_startup_ms,
        .main_to_first_frame_ms = g_first_frame_ms,
        .rss_kb_after_first_frame = g_rss,
        .frames = g_n,
        .avg_frame_ms = if (g_n > 1) loop_ms / @as(f64, @floatFromInt(g_n - 1)) else 0,
    });
}
