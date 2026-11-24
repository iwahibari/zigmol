//! Shared measurement helpers for the M0 GPU-layer spike binaries.
const std = @import("std");
const builtin = @import("builtin");

pub const Report = struct {
    spike: []const u8,
    backend: []const u8,
    /// Time from process start to the first presented frame (Linux: /proc based).
    startup_ms: ?f64,
    /// Time from main() entry to the first presented frame.
    main_to_first_frame_ms: f64,
    rss_kb_after_first_frame: ?u64,
    frames: u32,
    avg_frame_ms: f64,
};

pub fn nowMs() f64 {
    return @as(f64, @floatFromInt(std.Io.Timestamp.now(std.Options.debug_io, .awake).nanoseconds)) / 1e6;
}

pub fn print(r: Report) void {
    std.debug.print(
        "{{\"spike\":\"{s}\",\"backend\":\"{s}\",\"startup_ms\":{?d:.1},\"main_to_first_frame_ms\":{d:.1},\"rss_kb\":{?d},\"frames\":{d},\"avg_frame_ms\":{d:.3}}}\n",
        .{ r.spike, r.backend, r.startup_ms, r.main_to_first_frame_ms, r.rss_kb_after_first_frame, r.frames, r.avg_frame_ms },
    );
}

pub fn rssKb(io: std.Io) ?u64 {
    if (builtin.os.tag != .linux) return null;
    var buf: [256]u8 = undefined;
    const n = readSmall(io, "/proc/self/statm", &buf) orelse return null;
    var it = std.mem.tokenizeScalar(u8, buf[0..n], ' ');
    _ = it.next() orelse return null;
    const resident = it.next() orelse return null;
    const pages = std.fmt.parseInt(u64, resident, 10) catch return null;
    return pages * (std.heap.pageSize() / 1024);
}

pub fn processUptimeMs(io: std.Io) ?f64 {
    if (builtin.os.tag != .linux) return null;
    var buf: [1024]u8 = undefined;
    const n = readSmall(io, "/proc/self/stat", &buf) orelse return null;
    const close = std.mem.lastIndexOfScalar(u8, buf[0..n], ')') orelse return null;
    var it = std.mem.tokenizeScalar(u8, buf[close + 1 .. n], ' ');
    var idx: usize = 3;
    var start_ticks: ?u64 = null;
    while (it.next()) |tok| : (idx += 1) {
        if (idx == 22) {
            start_ticks = std.fmt.parseInt(u64, tok, 10) catch return null;
            break;
        }
    }
    const ticks = start_ticks orelse return null;
    var ub: [128]u8 = undefined;
    const un = readSmall(io, "/proc/uptime", &ub) orelse return null;
    var uit = std.mem.tokenizeScalar(u8, ub[0..un], ' ');
    const up = std.fmt.parseFloat(f64, uit.next() orelse return null) catch return null;
    return (up - @as(f64, @floatFromInt(ticks)) / 100.0) * 1000.0;
}

fn readSmall(io: std.Io, path: []const u8, buf: []u8) ?usize {
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    var rb: [64]u8 = undefined;
    var reader = file.reader(io, &rb);
    return reader.interface.readSliceShort(buf) catch null;
}

pub fn parseFrames(args: []const [:0]const u8, default: u32) u32 {
    var i: usize = 0;
    while (i + 1 < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--frames")) return std.fmt.parseInt(u32, args[i + 1], 10) catch default;
    }
    return default;
}
