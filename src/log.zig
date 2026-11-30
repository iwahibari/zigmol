//! Application log: an in-memory line buffer shown in the log tab, mirrored to
//! stderr through std.log. Every GUI/chat/plugin action is recorded here as the
//! command it issued, tagged with its source (docs/SPEC.md §5 UIの原則).
const std = @import("std");

pub const Source = enum {
    info,
    warn,
    err,
    gui,
    cmd,
    chat,
    plugin,

    pub fn tag(s: Source) []const u8 {
        return switch (s) {
            .info => "[info]",
            .warn => "[warn]",
            .err => "[err ]",
            .gui => "[gui ]",
            .cmd => "[cmd ]",
            .chat => "[chat]",
            .plugin => "[plug]",
        };
    }
};

pub const Line = struct {
    source: Source,
    text: []const u8,
};

pub const Log = struct {
    gpa: std.mem.Allocator,
    /// Guarded by `mutex`: worker threads (background open, chat, surface jobs) log too.
    /// Readers hold the lock while iterating `lines` (layout.drawLogLines).
    lines: std.ArrayList(Line) = .empty,
    max_lines: usize = 5000,
    /// A spin lock: the critical sections are an append or one pass over the lines, and
    /// the Log has no std.Io handle for std.Io.Mutex.
    locked: std.atomic.Value(bool) = .init(false),

    pub fn lock(self: *Log) void {
        while (self.locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }

    pub fn unlock(self: *Log) void {
        self.locked.store(false, .release);
    }

    pub fn init(gpa: std.mem.Allocator) Log {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Log) void {
        for (self.lines.items) |l| self.gpa.free(l.text);
        self.lines.deinit(self.gpa);
    }

    pub fn add(self: *Log, source: Source, comptime fmt: []const u8, args: anytype) void {
        const text = std.fmt.allocPrint(self.gpa, fmt, args) catch return;
        self.lock();
        defer self.unlock();
        if (self.lines.items.len >= self.max_lines) {
            const first = self.lines.orderedRemove(0);
            self.gpa.free(first.text);
        }
        self.lines.append(self.gpa, .{ .source = source, .text = text }) catch {
            self.gpa.free(text);
        };
    }
};

/// Process-wide log sink. Set once by the app; C callbacks (GLFW, wgpu) have no
/// user pointer so they reach the log through this.
pub var global: ?*Log = null;

pub fn info(comptime fmt: []const u8, args: anytype) void {
    std.log.info(fmt, args);
    if (global) |g| g.add(.info, fmt, args);
}

pub fn warn(comptime fmt: []const u8, args: anytype) void {
    std.log.warn(fmt, args);
    if (global) |g| g.add(.warn, fmt, args);
}

pub fn err(comptime fmt: []const u8, args: anytype) void {
    // std.testing counts error logs as test failures; expected errors (bad input) stay in the Log buffer.
    if (@import("builtin").is_test) std.log.warn(fmt, args) else std.log.err(fmt, args);
    if (global) |g| g.add(.err, fmt, args);
}

/// Record a command issued by a GUI element, chat turn or plugin.
pub fn command(source: Source, text: []const u8) void {
    std.log.info("{s} {s}", .{ source.tag(), text });
    if (global) |g| g.add(source, "{s}", .{text});
}

test "log keeps lines in order and bounds them" {
    var l = Log.init(std.testing.allocator);
    defer l.deinit();
    l.max_lines = 3;
    l.add(.info, "a{d}", .{1});
    l.add(.gui, "b", .{});
    l.add(.chat, "c", .{});
    l.add(.warn, "d", .{});
    try std.testing.expectEqual(@as(usize, 3), l.lines.items.len);
    try std.testing.expectEqualStrings("b", l.lines.items[0].text);
    try std.testing.expectEqualStrings("d", l.lines.items[2].text);
    try std.testing.expectEqual(Source.warn, l.lines.items[2].source);
}
