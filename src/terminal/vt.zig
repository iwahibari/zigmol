//! Terminal emulator state (docs/SPEC.md §5 terminalタブ): a cell grid with
//! scrollback, an alternate screen, and a parser for the ECMA-48 / xterm
//! sequences interactive shells use (cursor movement, erase, insert/delete,
//! scroll regions, SGR with 16/256/true color, a few private modes).
//! Full-screen applications (vim) work approximately; that is out of scope for v1.0.
const std = @import("std");

pub const Color = packed struct(u32) {
    r: u8 = 0,
    g: u8 = 0,
    b: u8 = 0,
    /// 0 = terminal default (foreground or background), 1 = explicit RGB.
    set: u8 = 0,
};

pub const Attrs = packed struct(u8) {
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: bool = false,
    inverse: bool = false,
    _pad: u3 = 0,
};

pub const Cell = struct {
    ch: u21 = ' ',
    fg: Color = .{},
    bg: Color = .{},
    attrs: Attrs = .{},
};

pub const max_scrollback = 5000;

const Cursor = struct { x: usize = 0, y: usize = 0 };

const Screen = struct {
    cells: []Cell,
    cursor: Cursor = .{},
    saved: Cursor = .{},
    saved_fg: Color = .{},
    saved_bg: Color = .{},
    saved_attrs: Attrs = .{},
};

pub const Vt = struct {
    gpa: std.mem.Allocator,
    cols: usize,
    rows: usize,
    main: Screen,
    alt: Screen,
    use_alt: bool = false,
    /// Lines that scrolled off the top of the main screen (oldest first), each `cols` cells.
    scrollback: std.ArrayList([]Cell) = .empty,
    // current attributes
    fg: Color = .{},
    bg: Color = .{},
    attrs: Attrs = .{},
    // modes
    cursor_visible: bool = true,
    autowrap: bool = true,
    app_cursor: bool = false,
    bracketed_paste: bool = false,
    origin_mode: bool = false,
    /// Scroll region (inclusive rows).
    scroll_top: usize = 0,
    scroll_bottom: usize,
    /// Set after printing in the last column: the next glyph wraps first.
    pending_wrap: bool = false,
    // parser
    state: State = .ground,
    params: [16]u32 = @splat(0),
    nparams: usize = 0,
    param_has_digit: bool = false,
    private: u8 = 0,
    intermediate: u8 = 0,
    osc: std.ArrayList(u8) = .empty,
    utf8: [4]u8 = undefined,
    utf8_len: u8 = 0,
    utf8_need: u8 = 0,
    /// Bytes the application must write back to the pty (DSR, DA answers).
    responses: std.ArrayList(u8) = .empty,
    title: [128]u8 = @splat(0),
    title_len: usize = 0,
    /// Bumped on every visible change (the UI redraws when it moves).
    version: u32 = 0,

    const State = enum { ground, esc, csi, osc, osc_esc, charset };

    pub fn init(gpa: std.mem.Allocator, cols: usize, rows: usize) !Vt {
        const c = @max(cols, 1);
        const r = @max(rows, 1);
        const main_cells = try gpa.alloc(Cell, c * r);
        errdefer gpa.free(main_cells);
        @memset(main_cells, .{});
        const alt_cells = try gpa.alloc(Cell, c * r);
        @memset(alt_cells, .{});
        return .{ .gpa = gpa, .cols = c, .rows = r, .main = .{ .cells = main_cells }, .alt = .{ .cells = alt_cells }, .scroll_bottom = r - 1 };
    }

    pub fn deinit(self: *Vt) void {
        self.gpa.free(self.main.cells);
        self.gpa.free(self.alt.cells);
        for (self.scrollback.items) |line| self.gpa.free(line);
        self.scrollback.deinit(self.gpa);
        self.osc.deinit(self.gpa);
        self.responses.deinit(self.gpa);
    }

    fn screen(self: *Vt) *Screen {
        return if (self.use_alt) &self.alt else &self.main;
    }

    pub fn cursor(self: *Vt) Cursor {
        return self.screen().cursor;
    }

    /// Row `y` of the visible grid.
    pub fn row(self: *Vt, y: usize) []Cell {
        const sc = self.screen();
        return sc.cells[y * self.cols .. (y + 1) * self.cols];
    }

    /// Row `y` counted from the top of the scrollback + screen (for scrolled views).
    pub fn historyRow(self: *Vt, y: usize) []Cell {
        if (self.use_alt) return self.row(@min(y, self.rows - 1));
        if (y < self.scrollback.items.len) return self.scrollback.items[y];
        return self.row(@min(y - self.scrollback.items.len, self.rows - 1));
    }

    pub fn totalRows(self: *const Vt) usize {
        return if (self.use_alt) self.rows else self.scrollback.items.len + self.rows;
    }

    pub fn titleText(self: *const Vt) []const u8 {
        return self.title[0..self.title_len];
    }

    /// Change the grid size (contents are kept where they fit).
    pub fn resize(self: *Vt, cols: usize, rows: usize) !void {
        const c = @max(cols, 1);
        const r = @max(rows, 1);
        if (c == self.cols and r == self.rows) return;
        for ([_]*Screen{ &self.main, &self.alt }) |sc| {
            const cells = try self.gpa.alloc(Cell, c * r);
            @memset(cells, .{});
            // keep the bottom rows when shrinking (where the prompt lives)
            const keep_rows = @min(r, self.rows);
            const src_start = if (self.rows > r) self.rows - r else 0;
            for (0..keep_rows) |y| {
                const src = sc.cells[(src_start + y) * self.cols .. (src_start + y + 1) * self.cols];
                @memcpy(cells[y * c .. y * c + @min(c, self.cols)], src[0..@min(c, self.cols)]);
            }
            self.gpa.free(sc.cells);
            sc.cells = cells;
            sc.cursor.y = if (sc.cursor.y >= src_start) @min(sc.cursor.y - src_start, r - 1) else 0;
            sc.cursor.x = @min(sc.cursor.x, c - 1);
            sc.saved.x = @min(sc.saved.x, c - 1);
            sc.saved.y = @min(sc.saved.y, r - 1);
        }
        // scrollback lines keep their width; pad or cut to the new width
        for (self.scrollback.items) |*line| {
            if (line.len == c) continue;
            const nl = try self.gpa.alloc(Cell, c);
            @memset(nl, .{});
            @memcpy(nl[0..@min(c, line.len)], line.*[0..@min(c, line.len)]);
            self.gpa.free(line.*);
            line.* = nl;
        }
        self.cols = c;
        self.rows = r;
        self.scroll_top = 0;
        self.scroll_bottom = r - 1;
        self.pending_wrap = false;
        self.version +%= 1;
    }

    // ------------------------------------------------------------ feeding bytes

    pub fn feed(self: *Vt, bytes: []const u8) !void {
        for (bytes) |b| try self.byte(b);
        self.version +%= 1;
    }

    fn byte(self: *Vt, b: u8) !void {
        switch (self.state) {
            .ground => try self.ground(b),
            .esc => self.esc(b),
            .csi => try self.csi(b),
            .osc => {
                if (b == 0x07) {
                    self.oscDone();
                } else if (b == 0x1b) {
                    self.state = .osc_esc;
                } else if (self.osc.items.len < 1024) try self.osc.append(self.gpa, b);
            },
            .osc_esc => {
                // ESC \ terminates; anything else: treat as a new escape
                if (b == '\\') self.oscDone() else {
                    self.oscDone();
                    self.state = .esc;
                    self.esc(b);
                }
            },
            .charset => self.state = .ground, // ESC ( X designations are ignored
        }
    }

    fn ground(self: *Vt, b: u8) !void {
        // UTF-8 assembly
        if (self.utf8_need > 0) {
            if (b & 0xC0 == 0x80) {
                self.utf8[self.utf8_len] = b;
                self.utf8_len += 1;
                if (self.utf8_len == self.utf8_need) {
                    self.utf8_need = 0;
                    const cp = std.unicode.utf8Decode(self.utf8[0..self.utf8_len]) catch 0xFFFD;
                    try self.print(cp);
                }
                return;
            }
            self.utf8_need = 0; // broken sequence: fall through with this byte
            try self.print(0xFFFD);
        }
        switch (b) {
            0x1b => self.state = .esc,
            0x07 => {}, // bell
            0x08 => self.cursorLeft(1),
            0x09 => self.tab(),
            0x0a, 0x0b, 0x0c => try self.lineFeed(),
            0x0d => {
                self.screen().cursor.x = 0;
                self.pending_wrap = false;
            },
            0x0e, 0x0f => {}, // shift in/out (charsets ignored)
            0...0x06, 0x10...0x1a, 0x1c...0x1f, 0x7f => {},
            0x80...0xff => {
                const need: u8 = if (b & 0xE0 == 0xC0) 2 else if (b & 0xF0 == 0xE0) 3 else if (b & 0xF8 == 0xF0) 4 else 0;
                if (need == 0) return try self.print(0xFFFD);
                self.utf8[0] = b;
                self.utf8_len = 1;
                self.utf8_need = need;
            },
            else => try self.print(b),
        }
    }

    fn esc(self: *Vt, b: u8) void {
        self.state = .ground;
        switch (b) {
            '[' => {
                self.state = .csi;
                self.nparams = 0;
                self.params = @splat(0);
                self.param_has_digit = false;
                self.private = 0;
                self.intermediate = 0;
            },
            ']' => {
                self.state = .osc;
                self.osc.clearRetainingCapacity();
            },
            '(', ')', '*', '+' => self.state = .charset,
            '7' => self.saveCursor(),
            '8' => self.restoreCursor(),
            'D' => self.lineFeed() catch {},
            'E' => {
                self.screen().cursor.x = 0;
                self.lineFeed() catch {};
            },
            'M' => self.reverseIndex(),
            'c' => self.reset(),
            '=', '>' => {}, // keypad modes
            'P', 'X', '^', '_' => {
                // DCS/SOS/PM/APC: swallow until ST like an OSC
                self.state = .osc;
                self.osc.clearRetainingCapacity();
                self.osc.append(self.gpa, 0) catch {};
            },
            else => {},
        }
    }

    fn csi(self: *Vt, b: u8) !void {
        switch (b) {
            '0'...'9' => {
                if (self.nparams == 0) self.nparams = 1;
                const i = self.nparams - 1;
                if (i < self.params.len) self.params[i] = self.params[i] *| 10 +| (b - '0');
                self.param_has_digit = true;
            },
            ';' => {
                if (self.nparams == 0) self.nparams = 1;
                if (self.nparams < self.params.len) self.nparams += 1;
                self.param_has_digit = false;
            },
            ':' => {}, // sub-parameters (SGR 4:3 etc.) folded into the main parameter
            '?', '>', '<', '=' => self.private = b,
            ' ', '!', '"', '#', '$', '\'' => self.intermediate = b,
            0x40...0x7e => {
                self.state = .ground;
                try self.csiFinal(b);
            },
            0x1b => self.state = .esc,
            0x18, 0x1a => self.state = .ground,
            else => {}, // ignore other bytes inside a CSI
        }
    }

    fn param(self: *const Vt, i: usize, default: u32) u32 {
        if (i >= self.nparams) return default;
        return if (self.params[i] == 0) default else self.params[i];
    }

    fn csiFinal(self: *Vt, b: u8) !void {
        const sc = self.screen();
        const n: usize = @intCast(self.param(0, 1));
        switch (b) {
            'A' => self.cursorTo(sc.cursor.x, sc.cursor.y -| n),
            'B', 'e' => self.cursorTo(sc.cursor.x, sc.cursor.y + n),
            'C', 'a' => self.cursorTo(sc.cursor.x + n, sc.cursor.y),
            'D' => self.cursorLeft(n),
            'E' => self.cursorTo(0, sc.cursor.y + n),
            'F' => self.cursorTo(0, sc.cursor.y -| n),
            'G', '`' => self.cursorTo(n - 1, sc.cursor.y),
            'd' => self.cursorTo(sc.cursor.x, self.originRow(n - 1)),
            'H', 'f' => self.cursorTo(@as(usize, @intCast(self.param(1, 1))) - 1, self.originRow(n - 1)),
            'J' => self.eraseDisplay(self.param(0, 0)),
            'K' => self.eraseLine(self.param(0, 0)),
            'L' => try self.insertLines(n),
            'M' => try self.deleteLines(n),
            'P' => self.deleteChars(n),
            '@' => self.insertChars(n),
            'X' => self.eraseChars(n),
            'S' => try self.scrollUp(n),
            'T' => try self.scrollDown(n),
            'h', 'l' => self.setMode(b == 'h'),
            'm' => self.sgr(),
            'n' => try self.deviceStatus(),
            'c' => try self.responses.appendSlice(self.gpa, "\x1b[?62;22c"),
            'r' => {
                const top: usize = @intCast(self.param(0, 1));
                const bot: usize = @intCast(self.param(1, @intCast(self.rows)));
                if (top < bot and bot <= self.rows) {
                    self.scroll_top = top - 1;
                    self.scroll_bottom = bot - 1;
                    self.cursorTo(0, if (self.origin_mode) self.scroll_top else 0);
                }
            },
            's' => self.saveCursor(),
            'u' => self.restoreCursor(),
            't' => {}, // window manipulation
            'q' => {}, // cursor style
            else => {},
        }
    }

    fn originRow(self: *const Vt, y: usize) usize {
        return if (self.origin_mode) self.scroll_top + y else y;
    }

    fn setMode(self: *Vt, on: bool) void {
        for (self.params[0..self.nparams]) |p| {
            if (self.private == '?') {
                switch (p) {
                    1 => self.app_cursor = on,
                    6 => {
                        self.origin_mode = on;
                        self.cursorTo(0, if (on) self.scroll_top else 0);
                    },
                    7 => self.autowrap = on,
                    25 => self.cursor_visible = on,
                    47, 1047, 1049 => {
                        if (on and !self.use_alt) {
                            if (p == 1049) self.saveCursor();
                            self.use_alt = true;
                            @memset(self.alt.cells, .{});
                            self.alt.cursor = .{};
                        } else if (!on and self.use_alt) {
                            self.use_alt = false;
                            if (p == 1049) self.restoreCursor();
                        }
                    },
                    2004 => self.bracketed_paste = on,
                    else => {},
                }
            }
        }
    }

    fn sgr(self: *Vt) void {
        if (self.nparams == 0) {
            self.fg = .{};
            self.bg = .{};
            self.attrs = .{};
            return;
        }
        var i: usize = 0;
        while (i < self.nparams) : (i += 1) {
            const p = self.params[i];
            switch (p) {
                0 => {
                    self.fg = .{};
                    self.bg = .{};
                    self.attrs = .{};
                },
                1 => self.attrs.bold = true,
                2 => self.attrs.dim = true,
                3 => self.attrs.italic = true,
                4 => self.attrs.underline = true,
                7 => self.attrs.inverse = true,
                22 => {
                    self.attrs.bold = false;
                    self.attrs.dim = false;
                },
                23 => self.attrs.italic = false,
                24 => self.attrs.underline = false,
                27 => self.attrs.inverse = false,
                30...37 => self.fg = palette(@intCast(p - 30)),
                39 => self.fg = .{},
                40...47 => self.bg = palette(@intCast(p - 40)),
                49 => self.bg = .{},
                90...97 => self.fg = palette(@intCast(p - 90 + 8)),
                100...107 => self.bg = palette(@intCast(p - 100 + 8)),
                38, 48 => {
                    var col: Color = .{};
                    if (i + 1 < self.nparams and self.params[i + 1] == 5 and i + 2 < self.nparams) {
                        col = palette(@intCast(@min(self.params[i + 2], 255)));
                        i += 2;
                    } else if (i + 1 < self.nparams and self.params[i + 1] == 2 and i + 4 < self.nparams) {
                        col = .{ .r = @intCast(@min(self.params[i + 2], 255)), .g = @intCast(@min(self.params[i + 3], 255)), .b = @intCast(@min(self.params[i + 4], 255)), .set = 1 };
                        i += 4;
                    } else break;
                    if (p == 38) self.fg = col else self.bg = col;
                },
                else => {},
            }
        }
    }

    fn deviceStatus(self: *Vt) !void {
        switch (self.param(0, 0)) {
            5 => try self.responses.appendSlice(self.gpa, "\x1b[0n"),
            6 => {
                const cur = self.screen().cursor;
                var buf: [32]u8 = undefined;
                try self.responses.appendSlice(self.gpa, std.fmt.bufPrint(&buf, "\x1b[{d};{d}R", .{ cur.y + 1, cur.x + 1 }) catch "");
            },
            else => {},
        }
    }

    fn oscDone(self: *Vt) void {
        self.state = .ground;
        const text = self.osc.items;
        if (text.len == 0 or text[0] == 0) return;
        // "0;title" / "2;title"
        if (std.mem.indexOfScalar(u8, text, ';')) |semi| {
            const code = text[0..semi];
            if (std.mem.eql(u8, code, "0") or std.mem.eql(u8, code, "2")) {
                const t = text[semi + 1 ..];
                self.title_len = @min(t.len, self.title.len);
                @memcpy(self.title[0..self.title_len], t[0..self.title_len]);
            }
        }
    }

    // ------------------------------------------------------------ editing primitives

    fn print(self: *Vt, cp: u21) !void {
        const sc = self.screen();
        if (self.pending_wrap and self.autowrap) {
            sc.cursor.x = 0;
            try self.lineFeed();
            self.pending_wrap = false;
        }
        const cell = &sc.cells[sc.cursor.y * self.cols + sc.cursor.x];
        cell.* = .{ .ch = cp, .fg = self.fg, .bg = self.bg, .attrs = self.attrs };
        if (sc.cursor.x + 1 < self.cols) {
            sc.cursor.x += 1;
        } else {
            self.pending_wrap = true;
        }
    }

    fn tab(self: *Vt) void {
        const sc = self.screen();
        const next = (sc.cursor.x / 8 + 1) * 8;
        sc.cursor.x = @min(next, self.cols - 1);
        self.pending_wrap = false;
    }

    fn cursorLeft(self: *Vt, n: usize) void {
        const sc = self.screen();
        sc.cursor.x -|= n;
        self.pending_wrap = false;
    }

    fn cursorTo(self: *Vt, x: usize, y: usize) void {
        const sc = self.screen();
        sc.cursor.x = @min(x, self.cols - 1);
        sc.cursor.y = @min(y, self.rows - 1);
        if (self.origin_mode) sc.cursor.y = std.math.clamp(sc.cursor.y, self.scroll_top, self.scroll_bottom);
        self.pending_wrap = false;
    }

    fn lineFeed(self: *Vt) !void {
        const sc = self.screen();
        if (sc.cursor.y == self.scroll_bottom) {
            try self.scrollUp(1);
        } else if (sc.cursor.y + 1 < self.rows) {
            sc.cursor.y += 1;
        }
        self.pending_wrap = false;
    }

    fn reverseIndex(self: *Vt) void {
        const sc = self.screen();
        if (sc.cursor.y == self.scroll_top) {
            self.scrollDown(1) catch {};
        } else if (sc.cursor.y > 0) sc.cursor.y -= 1;
        self.pending_wrap = false;
    }

    /// Scroll the region up by `n` lines (lines leaving the top of the main screen go to the scrollback).
    fn scrollUp(self: *Vt, n: usize) !void {
        const sc = self.screen();
        const top = self.scroll_top;
        const bot = self.scroll_bottom;
        const count = @min(n, bot - top + 1);
        for (0..count) |_| {
            if (!self.use_alt and top == 0) {
                const line = try self.gpa.dupe(Cell, sc.cells[0..self.cols]);
                if (self.scrollback.items.len >= max_scrollback) {
                    self.gpa.free(self.scrollback.orderedRemove(0));
                }
                try self.scrollback.append(self.gpa, line);
            }
            std.mem.copyForwards(Cell, sc.cells[top * self.cols .. bot * self.cols], sc.cells[(top + 1) * self.cols .. (bot + 1) * self.cols]);
            @memset(sc.cells[bot * self.cols .. (bot + 1) * self.cols], .{ .bg = self.bg });
        }
    }

    fn scrollDown(self: *Vt, n: usize) !void {
        const sc = self.screen();
        const top = self.scroll_top;
        const bot = self.scroll_bottom;
        const count = @min(n, bot - top + 1);
        for (0..count) |_| {
            std.mem.copyBackwards(Cell, sc.cells[(top + 1) * self.cols .. (bot + 1) * self.cols], sc.cells[top * self.cols .. bot * self.cols]);
            @memset(sc.cells[top * self.cols .. (top + 1) * self.cols], .{ .bg = self.bg });
        }
    }

    fn eraseDisplay(self: *Vt, mode: u32) void {
        const sc = self.screen();
        const cur = sc.cursor.y * self.cols + sc.cursor.x;
        switch (mode) {
            0 => @memset(sc.cells[cur..], .{ .bg = self.bg }),
            1 => @memset(sc.cells[0 .. cur + 1], .{ .bg = self.bg }),
            2, 3 => {
                @memset(sc.cells, .{ .bg = self.bg });
                if (mode == 3) {
                    for (self.scrollback.items) |line| self.gpa.free(line);
                    self.scrollback.clearRetainingCapacity();
                }
            },
            else => {},
        }
    }

    fn eraseLine(self: *Vt, mode: u32) void {
        const sc = self.screen();
        const r = sc.cells[sc.cursor.y * self.cols .. (sc.cursor.y + 1) * self.cols];
        switch (mode) {
            0 => @memset(r[sc.cursor.x..], .{ .bg = self.bg }),
            1 => @memset(r[0 .. sc.cursor.x + 1], .{ .bg = self.bg }),
            2 => @memset(r, .{ .bg = self.bg }),
            else => {},
        }
    }

    fn insertLines(self: *Vt, n: usize) !void {
        const sc = self.screen();
        if (sc.cursor.y < self.scroll_top or sc.cursor.y > self.scroll_bottom) return;
        const saved_top = self.scroll_top;
        self.scroll_top = sc.cursor.y;
        try self.scrollDown(n);
        self.scroll_top = saved_top;
        sc.cursor.x = 0;
    }

    fn deleteLines(self: *Vt, n: usize) !void {
        const sc = self.screen();
        if (sc.cursor.y < self.scroll_top or sc.cursor.y > self.scroll_bottom) return;
        const saved_top = self.scroll_top;
        const was_alt = self.use_alt;
        self.scroll_top = sc.cursor.y;
        self.use_alt = true; // never push deleted lines into the scrollback
        const sc2 = self.screen();
        _ = sc2;
        self.use_alt = was_alt;
        // scrollUp with top > 0 does not touch the scrollback
        if (self.scroll_top == 0) {
            // emulate: copy rows up without scrollback by temporarily using the alt flag only for the push test
            const top = self.scroll_top;
            const bot = self.scroll_bottom;
            const count = @min(n, bot - top + 1);
            for (0..count) |_| {
                std.mem.copyForwards(Cell, sc.cells[top * self.cols .. bot * self.cols], sc.cells[(top + 1) * self.cols .. (bot + 1) * self.cols]);
                @memset(sc.cells[bot * self.cols .. (bot + 1) * self.cols], .{ .bg = self.bg });
            }
        } else try self.scrollUp(n);
        self.scroll_top = saved_top;
        sc.cursor.x = 0;
    }

    fn deleteChars(self: *Vt, n: usize) void {
        const sc = self.screen();
        const r = sc.cells[sc.cursor.y * self.cols .. (sc.cursor.y + 1) * self.cols];
        const x = sc.cursor.x;
        const count = @min(n, self.cols - x);
        std.mem.copyForwards(Cell, r[x .. self.cols - count], r[x + count ..]);
        @memset(r[self.cols - count ..], .{ .bg = self.bg });
    }

    fn insertChars(self: *Vt, n: usize) void {
        const sc = self.screen();
        const r = sc.cells[sc.cursor.y * self.cols .. (sc.cursor.y + 1) * self.cols];
        const x = sc.cursor.x;
        const count = @min(n, self.cols - x);
        std.mem.copyBackwards(Cell, r[x + count ..], r[x .. self.cols - count]);
        @memset(r[x .. x + count], .{ .bg = self.bg });
    }

    fn eraseChars(self: *Vt, n: usize) void {
        const sc = self.screen();
        const r = sc.cells[sc.cursor.y * self.cols .. (sc.cursor.y + 1) * self.cols];
        const x = sc.cursor.x;
        @memset(r[x..@min(self.cols, x + n)], .{ .bg = self.bg });
    }

    fn saveCursor(self: *Vt) void {
        const sc = self.screen();
        sc.saved = sc.cursor;
        sc.saved_fg = self.fg;
        sc.saved_bg = self.bg;
        sc.saved_attrs = self.attrs;
    }

    fn restoreCursor(self: *Vt) void {
        const sc = self.screen();
        sc.cursor = sc.saved;
        sc.cursor.x = @min(sc.cursor.x, self.cols - 1);
        sc.cursor.y = @min(sc.cursor.y, self.rows - 1);
        self.fg = sc.saved_fg;
        self.bg = sc.saved_bg;
        self.attrs = sc.saved_attrs;
        self.pending_wrap = false;
    }

    fn reset(self: *Vt) void {
        @memset(self.main.cells, .{});
        @memset(self.alt.cells, .{});
        self.main.cursor = .{};
        self.alt.cursor = .{};
        self.use_alt = false;
        self.fg = .{};
        self.bg = .{};
        self.attrs = .{};
        self.cursor_visible = true;
        self.autowrap = true;
        self.app_cursor = false;
        self.bracketed_paste = false;
        self.origin_mode = false;
        self.scroll_top = 0;
        self.scroll_bottom = self.rows - 1;
        self.pending_wrap = false;
    }

    /// Plain text of history rows [y0, y1) (trailing spaces trimmed), for copying.
    pub fn textOfRows(self: *Vt, gpa: std.mem.Allocator, y0: usize, y1: usize, x0: usize, x1: usize) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var y = y0;
        while (y < y1 and y < self.totalRows()) : (y += 1) {
            const r = self.historyRow(y);
            const xa = if (y == y0) @min(x0, r.len) else 0;
            const xb = if (y + 1 == y1) @min(x1, r.len) else r.len;
            var end = xb;
            while (end > xa and r[end - 1].ch == ' ') end -= 1;
            for (r[xa..end]) |cell| {
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cell.ch, &buf) catch 1;
                try out.appendSlice(gpa, buf[0..n]);
            }
            if (y + 1 < y1) try out.append(gpa, '\n');
        }
        return out.toOwnedSlice(gpa);
    }
};

/// xterm 256-color palette.
pub fn palette(i: u8) Color {
    const base = [16][3]u8{
        .{ 0, 0, 0 },       .{ 205, 49, 49 },   .{ 13, 188, 121 },  .{ 229, 229, 16 },
        .{ 36, 114, 200 },  .{ 188, 63, 188 },  .{ 17, 168, 205 },  .{ 229, 229, 229 },
        .{ 102, 102, 102 }, .{ 241, 76, 76 },   .{ 35, 209, 139 },  .{ 245, 245, 67 },
        .{ 59, 142, 234 },  .{ 214, 112, 214 }, .{ 41, 184, 219 },  .{ 255, 255, 255 },
    };
    if (i < 16) return .{ .r = base[i][0], .g = base[i][1], .b = base[i][2], .set = 1 };
    if (i < 232) {
        const k = i - 16;
        const levels = [6]u8{ 0, 95, 135, 175, 215, 255 };
        return .{ .r = levels[k / 36], .g = levels[(k / 6) % 6], .b = levels[k % 6], .set = 1 };
    }
    const g: u8 = @intCast(8 + @as(u16, i - 232) * 10);
    return .{ .r = g, .g = g, .b = g, .set = 1 };
}

// ---------------------------------------------------------------- tests

fn rowText(vt: *Vt, buf: []u8, y: usize) []const u8 {
    var n: usize = 0;
    for (vt.row(y)) |cell| {
        if (cell.ch < 128) {
            buf[n] = @intCast(cell.ch);
        } else buf[n] = '?';
        n += 1;
    }
    return std.mem.trimEnd(u8, buf[0..n], " ");
}

test "printing, wrapping, scrollback and cursor movement" {
    const gpa = std.testing.allocator;
    var vt = try Vt.init(gpa, 10, 3);
    defer vt.deinit();
    var buf: [64]u8 = undefined;
    try vt.feed("hello\r\nworld");
    try std.testing.expectEqualStrings("hello", rowText(&vt, &buf, 0));
    try std.testing.expectEqualStrings("world", rowText(&vt, &buf, 1));
    try std.testing.expectEqual(@as(usize, 5), vt.cursor().x);
    // wrap at column 10 and scroll when the last row fills
    try vt.feed("\r\n0123456789abc\r\n");
    try std.testing.expectEqual(@as(usize, 2), vt.scrollback.items.len);
    try std.testing.expectEqualStrings("0123456789", rowText(&vt, &buf, 0));
    try std.testing.expectEqualStrings("abc", rowText(&vt, &buf, 1));
    try std.testing.expectEqualStrings("hello", std.mem.trimEnd(u8, blk: {
        var b2: [16]u8 = undefined;
        var n: usize = 0;
        for (vt.historyRow(0)) |cell| {
            b2[n] = @intCast(cell.ch);
            n += 1;
        }
        break :blk b2[0..n];
    }, " "));
    // CUP + EL + CUU
    try vt.feed("\x1b[1;1HXY\x1b[K");
    try std.testing.expectEqualStrings("XY", rowText(&vt, &buf, 0));
    try vt.feed("\x1b[2;3H\x1b[1AZ");
    try std.testing.expectEqualStrings("XYZ", rowText(&vt, &buf, 0));
    // DSR answer
    try vt.feed("\x1b[6n");
    try std.testing.expectEqualStrings("\x1b[1;4R", vt.responses.items);
    // UTF-8
    vt.responses.clearRetainingCapacity();
    try vt.feed("\x1b[3;1Hé日");
    try std.testing.expectEqual(@as(u21, 0xe9), vt.row(2)[0].ch);
    try std.testing.expectEqual(@as(u21, 0x65e5), vt.row(2)[1].ch);
}

test "sgr colors, modes, alternate screen and scroll region" {
    const gpa = std.testing.allocator;
    var vt = try Vt.init(gpa, 20, 4);
    defer vt.deinit();
    try vt.feed("\x1b[1;31mA\x1b[38;5;196mB\x1b[48;2;1;2;3mC\x1b[0mD");
    const r = vt.row(0);
    try std.testing.expect(r[0].attrs.bold and r[0].fg.set == 1 and r[0].fg.r == 205);
    try std.testing.expectEqual(@as(u8, 255), r[1].fg.r);
    try std.testing.expectEqual(@as(u8, 3), r[2].bg.b);
    try std.testing.expect(r[3].fg.set == 0 and !r[3].attrs.bold);
    // private modes
    try vt.feed("\x1b[?25l\x1b[?2004h\x1b[?1h");
    try std.testing.expect(!vt.cursor_visible and vt.bracketed_paste and vt.app_cursor);
    // alternate screen keeps the main screen intact
    try vt.feed("\x1b[?1049hALT\x1b[?1049l");
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("ABCD", rowText(&vt, &buf, 0));
    try std.testing.expect(!vt.use_alt);
    // scroll region 2..3: line feeds at the bottom scroll only that region
    try vt.feed("\x1b[2;3r\x1b[2;1Hone\r\ntwo\r\nthree");
    try std.testing.expectEqualStrings("ABCD", rowText(&vt, &buf, 0));
    try std.testing.expectEqualStrings("two", rowText(&vt, &buf, 1));
    try std.testing.expectEqualStrings("three", rowText(&vt, &buf, 2));
    try std.testing.expectEqualStrings("", rowText(&vt, &buf, 3));
    // insert/delete characters
    try vt.feed("\x1b[r\x1b[4;1Habcdef\x1b[1;1H\x1b[4;2H\x1b[2P");
    try std.testing.expectEqualStrings("adef", rowText(&vt, &buf, 3));
    try vt.feed("\x1b[4;2H\x1b[2@");
    try std.testing.expectEqualStrings("a  def", rowText(&vt, &buf, 3));
    // title
    try vt.feed("\x1b]0;hello title\x07");
    try std.testing.expectEqualStrings("hello title", vt.titleText());
    // resize keeps the bottom rows
    try vt.resize(10, 2);
    try std.testing.expectEqual(@as(usize, 2), vt.rows);
    try std.testing.expectEqualStrings("a  def", rowText(&vt, &buf, 1));
    try std.testing.expectEqual(palette(196).r, 255);
    try std.testing.expectEqual(palette(232).r, 8);
}
