//! The terminal tab's model: a shell on a pty feeding a `Vt`, plus key encoding
//! for the UI. Only user key presses reach the shell (docs/SPEC.md §5:
//! LLM and plugins cannot type here).
const std = @import("std");
const builtin = @import("builtin");
const Vt = @import("vt.zig").Vt;
const Pty = @import("pty.zig").Pty;

pub const Terminal = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    vt: Vt,
    pty: ?*Pty = null,
    shell: []u8,
    cwd: []u8,
    inbox: std.ArrayList(u8) = .empty,
    /// Rows scrolled back from the bottom (0 = live view).
    scroll_offset: usize = 0,
    /// Text selection in history rows/cols (inclusive start, exclusive end).
    selection: ?struct { y0: usize, x0: usize, y1: usize, x1: usize } = null,
    exited_notified: bool = false,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, shell: []const u8, cwd: []const u8) !*Terminal {
        const self = try gpa.create(Terminal);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .io = io, .vt = try Vt.init(gpa, 80, 24), .shell = try gpa.dupe(u8, shell), .cwd = &.{} };
        errdefer self.vt.deinit();
        self.cwd = try gpa.dupe(u8, cwd);
        return self;
    }

    pub fn deinit(self: *Terminal) void {
        if (self.pty) |p| p.deinit();
        self.vt.deinit();
        self.inbox.deinit(self.gpa);
        self.gpa.free(self.shell);
        self.gpa.free(self.cwd);
        self.gpa.destroy(self);
    }

    pub fn running(self: *const Terminal) bool {
        return self.pty != null and !self.pty.?.hasExited();
    }

    /// Start (or restart) the shell with the current grid size.
    pub fn start(self: *Terminal, environ: ?*const std.process.Environ.Map, wake: ?*const fn () void) !void {
        if (self.pty) |p| {
            p.deinit();
            self.pty = null;
        }
        const extra = [_][]const u8{ "TERM=xterm-256color", "COLORTERM=truecolor", "ZIGMOL=1" };
        const p = try Pty.spawn(self.gpa, self.io, .{ .shell = self.shell, .cwd = self.cwd, .cols = @intCast(@min(self.vt.cols, 65535)), .rows = @intCast(@min(self.vt.rows, 65535)), .env = &extra, .environ = environ });
        p.wake = wake;
        self.pty = p;
        self.exited_notified = false;
        try self.vt.feed("\x1bc");
    }

    /// Main thread, once per frame: feed the shell output to the emulator and answer queries.
    pub fn poll(self: *Terminal) !bool {
        const p = self.pty orelse return false;
        self.inbox.clearRetainingCapacity();
        try p.drain(&self.inbox);
        var changed = false;
        if (self.inbox.items.len > 0) {
            const before = self.vt.version;
            try self.vt.feed(self.inbox.items);
            changed = self.vt.version != before;
            if (self.vt.responses.items.len > 0) {
                p.write(self.vt.responses.items);
                self.vt.responses.clearRetainingCapacity();
            }
            // new output snaps the view back to the live screen
            self.scroll_offset = 0;
        }
        if (p.hasExited() and !self.exited_notified) {
            self.exited_notified = true;
            try self.vt.feed("\r\n[shell exited — press Enter to start a new one]\r\n");
            changed = true;
        }
        return changed;
    }

    pub fn resize(self: *Terminal, cols: usize, rows: usize) !void {
        if (cols == self.vt.cols and rows == self.vt.rows) return;
        try self.vt.resize(cols, rows);
        if (self.pty) |p| p.resize(@intCast(@min(cols, 65535)), @intCast(@min(rows, 65535)));
    }

    pub fn write(self: *Terminal, bytes: []const u8) void {
        if (self.pty) |p| p.write(bytes);
    }

    /// Typed text (a Unicode codepoint from the UI's character queue).
    pub fn typeChar(self: *Terminal, cp: u21) void {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch return;
        self.write(buf[0..n]);
    }

    pub const Key = enum { enter, backspace, tab, escape, up, down, left, right, home, end, page_up, page_down, insert, delete, f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12 };

    /// A special key with modifiers; letters with Ctrl arrive through `ctrlLetter`.
    pub fn pressKey(self: *Terminal, key: Key, shift: bool, ctrl: bool, alt: bool) void {
        const app = self.vt.app_cursor;
        var buf: [16]u8 = undefined;
        const mod: u8 = 1 + @as(u8, @intFromBool(shift)) + 2 * @as(u8, @intFromBool(alt)) + 4 * @as(u8, @intFromBool(ctrl));
        const seq: []const u8 = switch (key) {
            .enter => "\r",
            .backspace => if (ctrl) "\x08" else "\x7f",
            .tab => if (shift) "\x1b[Z" else "\t",
            .escape => "\x1b",
            .up, .down, .right, .left => blk: {
                const letter: u8 = switch (key) {
                    .up => 'A',
                    .down => 'B',
                    .right => 'C',
                    else => 'D',
                };
                if (mod > 1) break :blk std.fmt.bufPrint(&buf, "\x1b[1;{d}{c}", .{ mod, letter }) catch "";
                break :blk std.fmt.bufPrint(&buf, "\x1b{c}{c}", .{ @as(u8, if (app) 'O' else '['), letter }) catch "";
            },
            .home => if (mod > 1) std.fmt.bufPrint(&buf, "\x1b[1;{d}H", .{mod}) catch "" else if (app) "\x1bOH" else "\x1b[H",
            .end => if (mod > 1) std.fmt.bufPrint(&buf, "\x1b[1;{d}F", .{mod}) catch "" else if (app) "\x1bOF" else "\x1b[F",
            .page_up => if (mod > 1) std.fmt.bufPrint(&buf, "\x1b[5;{d}~", .{mod}) catch "" else "\x1b[5~",
            .page_down => if (mod > 1) std.fmt.bufPrint(&buf, "\x1b[6;{d}~", .{mod}) catch "" else "\x1b[6~",
            .insert => "\x1b[2~",
            .delete => if (mod > 1) std.fmt.bufPrint(&buf, "\x1b[3;{d}~", .{mod}) catch "" else "\x1b[3~",
            .f1 => "\x1bOP",
            .f2 => "\x1bOQ",
            .f3 => "\x1bOR",
            .f4 => "\x1bOS",
            .f5 => "\x1b[15~",
            .f6 => "\x1b[17~",
            .f7 => "\x1b[18~",
            .f8 => "\x1b[19~",
            .f9 => "\x1b[20~",
            .f10 => "\x1b[21~",
            .f11 => "\x1b[23~",
            .f12 => "\x1b[24~",
        };
        if (self.pty == null or self.pty.?.hasExited()) return;
        self.write(seq);
    }

    /// Ctrl + letter / symbol (Ctrl-C → 0x03, Ctrl-[ → ESC, …).
    pub fn ctrlKey(self: *Terminal, ch: u8) void {
        const upper = std.ascii.toUpper(ch);
        const code: u8 = switch (upper) {
            'A'...'Z' => upper - 'A' + 1,
            '[' => 0x1b,
            '\\' => 0x1c,
            ']' => 0x1d,
            '^', '6' => 0x1e,
            '_', '-' => 0x1f,
            ' ', '@', '2' => 0,
            else => return,
        };
        self.write(&.{code});
    }

    /// Paste text (bracketed when the application asked for it).
    pub fn paste(self: *Terminal, text: []const u8) void {
        if (self.vt.bracketed_paste) self.write("\x1b[200~");
        // normalize newlines to CR as a terminal would
        var it = std.mem.splitScalar(u8, text, '\n');
        var first = true;
        while (it.next()) |line| {
            if (!first) self.write("\r");
            first = false;
            self.write(std.mem.trimEnd(u8, line, "\r"));
        }
        if (self.vt.bracketed_paste) self.write("\x1b[201~");
    }

    /// Scroll the view by `delta` rows (positive = back in history).
    pub fn scroll(self: *Terminal, delta: i32) void {
        const max_off = self.vt.totalRows() - self.vt.rows;
        if (delta > 0) {
            self.scroll_offset = @min(self.scroll_offset + @as(usize, @intCast(delta)), max_off);
        } else {
            self.scroll_offset -|= @as(usize, @intCast(-delta));
        }
    }

    /// History row index of visible row `y` under the current scroll offset.
    pub fn visibleRow(self: *Terminal, y: usize) []@import("vt.zig").Cell {
        const top = self.vt.totalRows() - self.vt.rows - self.scroll_offset;
        return self.vt.historyRow(top + y);
    }

    pub fn topRow(self: *const Terminal) usize {
        return self.vt.totalRows() - self.vt.rows - self.scroll_offset;
    }

    /// Selected text (history coordinates), or null.
    pub fn selectedText(self: *Terminal, gpa: std.mem.Allocator) !?[]u8 {
        const sel = self.selection orelse return null;
        var y0 = sel.y0;
        var x0 = sel.x0;
        var y1 = sel.y1;
        var x1 = sel.x1;
        if (y1 < y0 or (y1 == y0 and x1 < x0)) {
            std.mem.swap(usize, &y0, &y1);
            std.mem.swap(usize, &x0, &x1);
        }
        if (y0 == y1 and x0 == x1) return null;
        return try self.vt.textOfRows(gpa, y0, y1 + 1, x0, x1);
    }
};

/// Default shell per docs/SPEC.md §5: $SHELL or /bin/sh; PowerShell or %COMSPEC% on Windows.
pub fn defaultShell(buf: []u8, environ: ?*const std.process.Environ.Map) []const u8 {
    if (builtin.os.tag == .windows) {
        if (environ) |env| if (env.get("SystemRoot")) |root| {
            return std.fmt.bufPrint(buf, "{s}\\System32\\WindowsPowerShell\\v1.0\\powershell.exe", .{root}) catch "powershell.exe";
        };
        if (environ) |env| if (env.get("COMSPEC")) |cs| return std.fmt.bufPrint(buf, "{s}", .{cs}) catch "cmd.exe";
        return "powershell.exe";
    }
    if (environ) |env| if (env.get("SHELL")) |sh| if (sh.len > 0) return std.fmt.bufPrint(buf, "{s}", .{sh}) catch "/bin/sh";
    return "/bin/sh";
}

test "key encoding" {
    const gpa = std.testing.allocator;
    const t = try Terminal.init(gpa, std.testing.io, "/bin/sh", "/");
    defer t.deinit();
    // without a pty nothing is written, but the encoder must not crash
    t.pressKey(.up, false, false, false);
    t.ctrlKey('c');
    t.paste("a\nb");
    var sb: [64]u8 = undefined;
    try std.testing.expect(defaultShell(&sb, null).len > 0);
}
