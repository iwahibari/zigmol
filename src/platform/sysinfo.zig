//! Process metrics (resident memory) for the status HUD and benchmarks.
const std = @import("std");
const builtin = @import("builtin");

/// Resident set size in KiB, or null when unavailable.
pub fn rssKb(io: std.Io) ?u64 {
    switch (builtin.os.tag) {
        .linux => {
            var buf: [256]u8 = undefined;
            const n = readSmall(io, "/proc/self/statm", &buf) orelse return null;
            // statm: size resident shared text lib data dt (pages)
            var it = std.mem.tokenizeScalar(u8, buf[0..n], ' ');
            _ = it.next() orelse return null;
            const resident = it.next() orelse return null;
            const pages = std.fmt.parseInt(u64, resident, 10) catch return null;
            return pages * (std.heap.pageSize() / 1024);
        },
        .windows => return windowsRssKb(),
        else => return null,
    }
}

/// Milliseconds since the process started (Linux: from /proc; others: null).
pub fn processUptimeMs(io: std.Io) ?f64 {
    if (builtin.os.tag != .linux) return null;
    var buf: [1024]u8 = undefined;
    const n = readSmall(io, "/proc/self/stat", &buf) orelse return null;
    // field 22 (1-based) = starttime in clock ticks since boot; comm may contain spaces, so skip past ')'.
    const close = std.mem.lastIndexOfScalar(u8, buf[0..n], ')') orelse return null;
    var it = std.mem.tokenizeScalar(u8, buf[close + 1 .. n], ' ');
    var idx: usize = 3; // next token is field 3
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
    const hz: f64 = 100; // CLK_TCK on Linux x86_64
    return (up - @as(f64, @floatFromInt(ticks)) / hz) * 1000.0;
}

fn readSmall(io: std.Io, path: []const u8, buf: []u8) ?usize {
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    var rb: [64]u8 = undefined;
    var reader = file.reader(io, &rb);
    const n = reader.interface.readSliceShort(buf) catch return null;
    return n;
}

const windows = if (builtin.os.tag == .windows) struct {
    const PROCESS_MEMORY_COUNTERS = extern struct {
        cb: u32,
        PageFaultCount: u32,
        PeakWorkingSetSize: usize,
        WorkingSetSize: usize,
        QuotaPeakPagedPoolUsage: usize,
        QuotaPagedPoolUsage: usize,
        QuotaPeakNonPagedPoolUsage: usize,
        QuotaNonPagedPoolUsage: usize,
        PagefileUsage: usize,
        PeakPagefileUsage: usize,
    };
    extern "kernel32" fn GetCurrentProcess() callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn K32GetProcessMemoryInfo(process: ?*anyopaque, counters: *PROCESS_MEMORY_COUNTERS, cb: u32) callconv(.winapi) c_int;
} else struct {};

fn windowsRssKb() ?u64 {
    if (builtin.os.tag != .windows) return null;
    var pmc: windows.PROCESS_MEMORY_COUNTERS = undefined;
    pmc.cb = @sizeOf(windows.PROCESS_MEMORY_COUNTERS);
    if (windows.K32GetProcessMemoryInfo(windows.GetCurrentProcess(), &pmc, pmc.cb) == 0) return null;
    return pmc.WorkingSetSize / 1024;
}
