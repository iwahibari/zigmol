//! Persistent settings: the schema, `setting.json` reading/writing and change
//! detection (docs/SPEC.md §5 "設定"). The schema is the single source of truth:
//! the setting screen, validation, defaults and docs/commands.md are generated
//! from it. The app applies values; this module never touches scene or UI state.
const std = @import("std");
const log = @import("../log.zig");
const color = @import("../cmd/color.zig");

pub const format_version: i64 = 1;

pub const Kind = union(enum) {
    boolean: bool,
    integer: struct { default: i64, min: i64, max: i64 },
    float: struct { default: f64, min: f64, max: f64, step: f64 },
    choice: struct { default: []const u8, options: []const []const u8 },
    color: [3]u8,
    string: []const u8,
};

pub const Entry = struct {
    /// Dotted key: `section.name`.
    key: []const u8,
    kind: Kind,
    desc: []const u8,
    /// Milestone from which the value takes effect ("" = now).
    since: []const u8 = "",

    pub fn section(e: Entry) []const u8 {
        return e.key[0..std.mem.indexOfScalar(u8, e.key, '.').?];
    }
    pub fn name(e: Entry) []const u8 {
        return e.key[std.mem.indexOfScalar(u8, e.key, '.').? + 1 ..];
    }
};

pub const schema = [_]Entry{
    .{ .key = "appearance.theme", .kind = .{ .choice = .{ .default = "dark", .options = &.{ "dark", "light" } } }, .desc = "Theme: dark, light, or a custom file <config dir>/themes/<name>.json (colors, structure palettes, fonts; `theme save <name>` writes one to edit)", .since = "M3" },
    .{ .key = "appearance.ui_scale", .kind = .{ .float = .{ .default = 1.0, .min = 0.8, .max = 1.5, .step = 0.1 } }, .desc = "UI scale multiplier (on top of the monitor's scale)" },
    .{ .key = "render.background", .kind = .{ .color = .{ 0, 0, 0 } }, .desc = "Background color of the 3D view" },
    .{ .key = "render.quality", .kind = .{ .choice = .{ .default = "high", .options = &.{ "low", "medium", "high" } } }, .desc = "Rendering quality preset" },
    .{ .key = "render.label_size", .kind = .{ .integer = .{ .default = 18, .min = 8, .max = 48 } }, .desc = "Label text size (px, times the UI scale): residue / atom labels and measurement values" },
    .{ .key = "render.palette", .kind = .{ .choice = .{ .default = "default", .options = &.{ "default", "okabe-ito", "tol" } } }, .desc = "Chain colors (color bychain, sequence panel): default, Okabe-Ito or Tol bright (color-blind safe); takes effect on the next color bychain" },
    .{ .key = "files.dialog", .kind = .{ .choice = .{ .default = "native", .options = &.{ "native", "builtin" } } }, .desc = "File chooser: the OS dialog (zenity/kdialog on Linux, the Windows common dialog) or zigmol's built-in browser" },
    .{ .key = "window.decorations", .kind = .{ .boolean = false }, .desc = "Show the OS title bar (off: the menu bar holds the window controls and can drag the window). On Wayland this takes effect at the next start" },
    .{ .key = "mouse.zoom_invert", .kind = .{ .boolean = false }, .desc = "Invert the wheel zoom direction" },
    .{ .key = "agent.provider", .kind = .{ .choice = .{ .default = "anthropic", .options = &.{ "anthropic", "openai", "claude-code", "copilot" } } }, .desc = "Chat route: Anthropic Messages API, an OpenAI-compatible endpoint, the Claude Code CLI (Claude subscription login), or GitHub Copilot (GitHub login)" },
    .{ .key = "agent.copilot_model", .kind = .{ .string = "gpt-4.1" }, .desc = "Model requested from GitHub Copilot" },
    .{ .key = "agent.claude_command", .kind = .{ .string = "claude" }, .desc = "Claude Code CLI used by the claude-code provider" },
    .{ .key = "agent.claude_model", .kind = .{ .string = "" }, .desc = "Model passed to Claude Code (empty = its default)" },
    .{ .key = "agent.model", .kind = .{ .string = "claude-sonnet-5-5" }, .desc = "Model id sent to the API" },
    .{ .key = "agent.endpoint", .kind = .{ .string = "" }, .desc = "Base URL for an OpenAI-compatible server (empty = api.anthropic.com / api.openai.com)" },
    .{ .key = "agent.api_key_command", .kind = .{ .string = "" }, .desc = "Shell-free command whose stdout is the API key (e.g. `secret-tool lookup service zigmol`); empty = ANTHROPIC_API_KEY / OPENAI_API_KEY" },
    .{ .key = "agent.mcp_enabled", .kind = .{ .boolean = true }, .desc = "Listen on the local socket for `zigmol mcp` (takes effect at startup)" },
    .{ .key = "startup.preset", .kind = .{ .integer = .{ .default = 1, .min = 1, .max = 4 } }, .desc = "Preset applied when a structure is opened" },
    .{ .key = "terminal.shell", .kind = .{ .string = "" }, .desc = "Shell for the terminal tab (empty = OS default)", .since = "M6" },
    .{ .key = "plugins.approved", .kind = .{ .string = "" }, .desc = "Plugins whose permissions were approved (name@permissions entries separated by ';'); managed by the plugin tab" },
};

pub const Value = union(enum) {
    boolean: bool,
    integer: i64,
    float: f64,
    /// Points into the schema's option list.
    choice: []const u8,
    color: [3]u8,
    /// Owned by the Settings allocator.
    string: []const u8,

    pub fn format(v: Value, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (v) {
            .boolean => |b| try w.writeAll(if (b) "true" else "false"),
            .integer => |i| try w.print("{d}", .{i}),
            .float => |f| try w.print("{d}", .{f}),
            .choice => |s| try w.writeAll(s),
            .color => |c| try w.print("#{x:0>2}{x:0>2}{x:0>2}", .{ c[0], c[1], c[2] }),
            .string => |s| try w.writeAll(s),
        }
    }

    pub fn eql(a: Value, b: Value) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .boolean => |x| x == b.boolean,
            .integer => |x| x == b.integer,
            .float => |x| x == b.float,
            .choice => |x| std.mem.eql(u8, x, b.choice),
            .color => |x| std.mem.eql(u8, &x, &b.color),
            .string => |x| std.mem.eql(u8, x, b.string),
        };
    }
};

pub fn defaultValue(e: Entry) Value {
    return switch (e.kind) {
        .boolean => |b| .{ .boolean = b },
        .integer => |i| .{ .integer = i.default },
        .float => |f| .{ .float = f.default },
        .choice => |c| .{ .choice = c.default },
        .color => |c| .{ .color = c },
        .string => |s| .{ .string = s },
    };
}

pub fn indexOf(key: []const u8) ?usize {
    for (schema, 0..) |e, i| if (std.mem.eql(u8, e.key, key)) return i;
    return null;
}

pub fn keyList(buf: [][]const u8) []const []const u8 {
    for (schema, 0..) |e, i| buf[i] = e.key;
    return buf[0..schema.len];
}

pub const ParseValueError = error{ InvalidValue, OutOfMemory };

/// Extra values a choice setting accepts at runtime (custom theme names for appearance.theme);
/// set by the app. The returned slices must stay valid for the session (the value points into them).
pub var extra_choices: ?*const fn (key: []const u8, buf: [][]const u8) []const []const u8 = null;

pub fn extraChoicesFor(key: []const u8, buf: [][]const u8) []const []const u8 {
    const f = extra_choices orelse return buf[0..0];
    return f(key, buf);
}

/// Parse user text for entry `e` (as typed in `setting <key> <value>`). Error text goes to `err_buf`.
pub fn parseValue(gpa: std.mem.Allocator, e: Entry, text: []const u8, err_buf: []u8) ParseValueError!Value {
    const t = std.mem.trim(u8, text, " \t\"");
    switch (e.kind) {
        .boolean => {
            if (std.ascii.eqlIgnoreCase(t, "true") or std.ascii.eqlIgnoreCase(t, "on") or std.ascii.eqlIgnoreCase(t, "yes") or std.mem.eql(u8, t, "1")) return .{ .boolean = true };
            if (std.ascii.eqlIgnoreCase(t, "false") or std.ascii.eqlIgnoreCase(t, "off") or std.ascii.eqlIgnoreCase(t, "no") or std.mem.eql(u8, t, "0")) return .{ .boolean = false };
            _ = std.fmt.bufPrint(err_buf, "{s}: expected on or off, got '{s}'", .{ e.key, t }) catch {};
            return error.InvalidValue;
        },
        .integer => |spec| {
            const v = std.fmt.parseInt(i64, t, 10) catch {
                _ = std.fmt.bufPrint(err_buf, "{s}: expected an integer {d}..{d}, got '{s}'", .{ e.key, spec.min, spec.max, t }) catch {};
                return error.InvalidValue;
            };
            if (v < spec.min or v > spec.max) {
                _ = std.fmt.bufPrint(err_buf, "{s}: {d} is outside {d}..{d}", .{ e.key, v, spec.min, spec.max }) catch {};
                return error.InvalidValue;
            }
            return .{ .integer = v };
        },
        .float => |spec| {
            const v = std.fmt.parseFloat(f64, t) catch {
                _ = std.fmt.bufPrint(err_buf, "{s}: expected a number {d}..{d}, got '{s}'", .{ e.key, spec.min, spec.max, t }) catch {};
                return error.InvalidValue;
            };
            if (v < spec.min or v > spec.max) {
                _ = std.fmt.bufPrint(err_buf, "{s}: {d} is outside {d}..{d}", .{ e.key, v, spec.min, spec.max }) catch {};
                return error.InvalidValue;
            }
            return .{ .float = v };
        },
        .choice => |spec| {
            for (spec.options) |o| if (std.ascii.eqlIgnoreCase(o, t)) return .{ .choice = o };
            var xb: [32][]const u8 = undefined;
            const extra = extraChoicesFor(e.key, &xb);
            for (extra) |o| if (std.mem.eql(u8, o, t)) return .{ .choice = o };
            var w: std.Io.Writer = .fixed(err_buf);
            w.print("{s}: expected one of", .{e.key}) catch {};
            for (spec.options) |o| w.print(" {s}", .{o}) catch {};
            for (extra) |o| w.print(" {s}", .{o}) catch {};
            w.print(", got '{s}'", .{t}) catch {};
            if (w.end < err_buf.len) err_buf[w.end] = 0;
            return error.InvalidValue;
        },
        .color => {
            const c = color.parse(t) orelse {
                _ = std.fmt.bufPrint(err_buf, "{s}: expected a color name or #rrggbb, got '{s}'", .{ e.key, t }) catch {};
                return error.InvalidValue;
            };
            return .{ .color = c };
        },
        .string => return .{ .string = try gpa.dupe(u8, t) },
    }
}

/// Parse a JSON value for entry `e` (from setting.json).
fn parseJsonValue(gpa: std.mem.Allocator, e: Entry, v: std.json.Value, err_buf: []u8) ParseValueError!Value {
    var text_buf: [256]u8 = undefined;
    const text: []const u8 = switch (v) {
        .bool => |b| if (b) "true" else "false",
        .integer => |i| std.fmt.bufPrint(&text_buf, "{d}", .{i}) catch return error.InvalidValue,
        .float => |f| std.fmt.bufPrint(&text_buf, "{d}", .{f}) catch return error.InvalidValue,
        .number_string => |s| s,
        .string => |s| s,
        else => {
            _ = std.fmt.bufPrint(err_buf, "{s}: unexpected JSON type", .{e.key}) catch {};
            return error.InvalidValue;
        },
    };
    // a JSON string is not accepted for booleans/numbers (keeps the file strictly typed)
    switch (e.kind) {
        .boolean => if (v != .bool) {
            _ = std.fmt.bufPrint(err_buf, "{s}: expected true or false", .{e.key}) catch {};
            return error.InvalidValue;
        },
        .integer, .float => if (v != .integer and v != .float and v != .number_string) {
            _ = std.fmt.bufPrint(err_buf, "{s}: expected a number", .{e.key}) catch {};
            return error.InvalidValue;
        },
        else => if (v != .string) {
            _ = std.fmt.bufPrint(err_buf, "{s}: expected a string", .{e.key}) catch {};
            return error.InvalidValue;
        },
    }
    return parseValue(gpa, e, text, err_buf);
}

/// `$XDG_CONFIG_HOME/zigmol`, `~/.config/zigmol`, or `%APPDATA%\zigmol`.
pub fn configDir(buf: []u8, env: *const std.process.Environ.Map) ![]const u8 {
    if (@import("builtin").os.tag == .windows) {
        if (env.get("APPDATA")) |a| return std.fmt.bufPrint(buf, "{s}\\zigmol", .{a});
    }
    if (env.get("XDG_CONFIG_HOME")) |x| return std.fmt.bufPrint(buf, "{s}/zigmol", .{x});
    const home = env.get("HOME") orelse env.get("USERPROFILE") orelse ".";
    return std.fmt.bufPrint(buf, "{s}/.config/zigmol", .{home});
}

pub const Settings = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// Full path of setting.json ("" = in-memory only, for tests).
    path: []const u8 = "",
    tmp_path: []const u8 = "",
    values: [schema.len]Value,
    /// Last file text successfully parsed or written (to ignore our own writes and unchanged files).
    last_text: []u8 = &.{},
    last_mtime_ns: i96 = 0,
    /// Current problem with the file, shown in the log and the setting screen; null = in sync.
    error_text: ?[]u8 = null,
    /// Incremented whenever a value changes (the app applies values when it sees a new generation).
    generation: u32 = 0,
    last_check: f64 = 0,

    pub fn init(gpa: std.mem.Allocator, io: std.Io) Settings {
        var s: Settings = .{ .gpa = gpa, .io = io, .values = undefined };
        for (schema, 0..) |e, i| s.values[i] = defaultValue(e);
        return s;
    }

    pub fn deinit(self: *Settings) void {
        for (schema, 0..) |e, i| if (e.kind == .string) self.freeString(i);
        self.gpa.free(self.last_text);
        if (self.error_text) |t| self.gpa.free(t);
        if (self.path.len > 0) self.gpa.free(self.path);
        if (self.tmp_path.len > 0) self.gpa.free(self.tmp_path);
    }

    /// Attach to `<dir>/setting.json`: load it, or create it with defaults.
    pub fn attach(self: *Settings, dir: []const u8) !void {
        self.path = try std.fmt.allocPrint(self.gpa, "{s}{c}setting.json", .{ dir, std.fs.path.sep });
        self.tmp_path = try std.fmt.allocPrint(self.gpa, "{s}.tmp", .{self.path});
        const cwd = std.Io.Dir.cwd();
        if (cwd.readFileAlloc(self.io, self.path, self.gpa, .limited(1 << 20))) |text| {
            defer self.gpa.free(text);
            self.loadText(text);
            self.last_mtime_ns = self.fileMtime();
            if (self.error_text == null) log.info("settings: loaded {s}", .{self.path});
        } else |e| switch (e) {
            error.FileNotFound => {
                cwd.createDirPath(self.io, dir) catch {};
                try self.writeFile(null);
                log.info("settings: created {s} with defaults", .{self.path});
            },
            else => {
                self.setError("cannot read {s}: {s}", .{ self.path, @errorName(e) });
            },
        }
    }

    pub fn get(self: *const Settings, index: usize) Value {
        return self.values[index];
    }

    pub fn getKey(self: *const Settings, key: []const u8) ?Value {
        const i = indexOf(key) orelse return null;
        return self.values[i];
    }

    pub fn getBool(self: *const Settings, comptime key: []const u8) bool {
        return self.values[comptime indexOf(key).?].boolean;
    }

    pub fn getFloat(self: *const Settings, comptime key: []const u8) f64 {
        return self.values[comptime indexOf(key).?].float;
    }

    pub fn getColor(self: *const Settings, comptime key: []const u8) [3]u8 {
        return self.values[comptime indexOf(key).?].color;
    }

    /// Free a string value unless it is the schema default (a static literal).
    fn freeString(self: *Settings, index: usize) void {
        const v = self.values[index];
        if (v != .string or v.string.len == 0) return;
        if (schema[index].kind == .string and v.string.ptr == schema[index].kind.string.ptr) return;
        self.gpa.free(v.string);
    }

    fn storeValue(self: *Settings, index: usize, v: Value) bool {
        if (self.values[index].eql(v)) {
            if (v == .string and v.string.len > 0 and v.string.ptr != schema[index].kind.string.ptr) self.gpa.free(v.string);
            return false;
        }
        self.freeString(index);
        self.values[index] = v;
        self.generation +%= 1;
        return true;
    }

    /// Set from user text, then persist (the `setting` command). Returns the error text on failure.
    pub fn setFromText(self: *Settings, index: usize, text: []const u8, err_buf: []u8) ParseValueError!void {
        const v = try parseValue(self.gpa, schema[index], text, err_buf);
        if (self.storeValue(index, v)) self.writeFile(index) catch |e| {
            _ = std.fmt.bufPrint(err_buf, "cannot write {s}: {s}", .{ self.path, @errorName(e) }) catch {};
            return error.InvalidValue;
        };
    }

    /// Set a value directly (undo) and persist.
    pub fn setValue(self: *Settings, index: usize, v: Value) void {
        const owned: Value = if (v == .string) .{ .string = self.gpa.dupe(u8, v.string) catch return } else v;
        if (self.storeValue(index, owned)) self.writeFile(index) catch |e| log.err("settings: cannot write {s}: {s}", .{ self.path, @errorName(e) });
    }

    /// Apply the JSON text of a settings file. Invalid keys keep their previous
    /// value and are reported; a syntax error keeps everything and reports the line.
    pub fn loadText(self: *Settings, text: []const u8) void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var scanner = std.json.Scanner.initCompleteInput(arena, text);
        var diag: std.json.Diagnostics = .{};
        scanner.enableDiagnostics(&diag);
        const root = std.json.parseFromTokenSourceLeaky(std.json.Value, arena, &scanner, .{}) catch |e| {
            self.setError("setting.json line {d} column {d}: {s} — keeping the last valid settings", .{ diag.getLine(), diag.getColumn(), @errorName(e) });
            return;
        };
        if (root != .object) {
            self.setError("setting.json: top level must be an object — keeping the last valid settings", .{});
            return;
        }
        var problems: std.Io.Writer.Allocating = .init(self.gpa);
        defer problems.deinit();
        var err_buf: [256]u8 = undefined;
        for (schema, 0..) |e, i| {
            const sec = root.object.get(e.section()) orelse continue;
            if (sec != .object) continue;
            const jv = sec.object.get(e.name()) orelse continue;
            @memset(&err_buf, 0);
            const v = parseJsonValue(self.gpa, e, jv, &err_buf) catch {
                if (problems.written().len > 0) problems.writer.writeAll("; ") catch {};
                problems.writer.writeAll(std.mem.sliceTo(&err_buf, 0)) catch {};
                continue;
            };
            _ = self.storeValue(i, v);
        }
        // unknown keys: warn once per load
        var it = root.object.iterator();
        while (it.next()) |kv| {
            if (std.mem.eql(u8, kv.key_ptr.*, "version")) continue;
            if (kv.value_ptr.* != .object) {
                log.warn("settings: unknown key '{s}' (kept)", .{kv.key_ptr.*});
                continue;
            }
            var it2 = kv.value_ptr.object.iterator();
            while (it2.next()) |kv2| {
                var kb: [128]u8 = undefined;
                const full = std.fmt.bufPrint(&kb, "{s}.{s}", .{ kv.key_ptr.*, kv2.key_ptr.* }) catch continue;
                if (indexOf(full) == null) log.warn("settings: unknown key '{s}' (kept)", .{full});
            }
        }
        self.rememberText(text);
        if (problems.written().len > 0) {
            self.setError("setting.json: {s} — those keys keep their previous values", .{problems.written()});
        } else {
            self.clearError();
        }
    }

    fn rememberText(self: *Settings, text: []const u8) void {
        const dup = self.gpa.dupe(u8, text) catch return;
        self.gpa.free(self.last_text);
        self.last_text = dup;
    }

    fn setError(self: *Settings, comptime fmt: []const u8, args: anytype) void {
        const t = std.fmt.allocPrint(self.gpa, fmt, args) catch return;
        if (self.error_text) |old| self.gpa.free(old);
        self.error_text = t;
        log.err("settings: {s}", .{t});
    }

    fn clearError(self: *Settings) void {
        if (self.error_text) |old| self.gpa.free(old);
        self.error_text = null;
    }

    fn fileMtime(self: *Settings) i96 {
        const st = std.Io.Dir.cwd().statFile(self.io, self.path, .{}) catch return 0;
        return st.mtime.nanoseconds;
    }

    /// Poll the file for external edits (called about once a second by the app).
    /// Returns true when values changed.
    pub fn poll(self: *Settings) bool {
        if (self.path.len == 0) return false;
        const mtime = self.fileMtime();
        if (mtime == self.last_mtime_ns) return false;
        self.last_mtime_ns = mtime;
        const text = std.Io.Dir.cwd().readFileAlloc(self.io, self.path, self.gpa, .limited(1 << 20)) catch |e| {
            if (e == error.FileNotFound) return false;
            self.setError("cannot read {s}: {s}", .{ self.path, @errorName(e) });
            return false;
        };
        defer self.gpa.free(text);
        if (std.mem.eql(u8, text, self.last_text)) return false; // our own write
        const gen = self.generation;
        self.loadText(text);
        if (self.error_text == null) log.info("settings: reloaded {s}", .{self.path});
        return gen != self.generation;
    }

    /// Serialize current values (+ unknown keys of `extra`) as the canonical file text.
    pub fn render(self: *const Settings, gpa: std.mem.Allocator, extra: ?std.json.Value) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(gpa);
        errdefer aw.deinit();
        var js: std.json.Stringify = .{ .writer = &aw.writer, .options = .{ .whitespace = .indent_2 } };
        try js.beginObject();
        try js.objectField("version");
        try js.write(format_version);
        // sections in schema order
        var done_sections: [schema.len][]const u8 = undefined;
        var n_done: usize = 0;
        for (schema, 0..) |e, i| {
            const sec = e.section();
            var seen = false;
            for (done_sections[0..n_done]) |d| if (std.mem.eql(u8, d, sec)) {
                seen = true;
            };
            if (seen) continue;
            done_sections[n_done] = sec;
            n_done += 1;
            try js.objectField(sec);
            try js.beginObject();
            for (schema[i..], i..) |e2, j| {
                if (!std.mem.eql(u8, e2.section(), sec)) continue;
                try js.objectField(e2.name());
                try writeValue(&js, self.values[j]);
            }
            // unknown keys of this section
            if (extra) |x| if (x == .object) if (x.object.get(sec)) |xs| if (xs == .object) {
                var it = xs.object.iterator();
                while (it.next()) |kv| {
                    var kb: [128]u8 = undefined;
                    const full = std.fmt.bufPrint(&kb, "{s}.{s}", .{ sec, kv.key_ptr.* }) catch continue;
                    if (indexOf(full) != null) continue;
                    try js.objectField(kv.key_ptr.*);
                    try js.write(kv.value_ptr.*);
                }
            };
            try js.endObject();
        }
        // unknown root keys
        if (extra) |x| if (x == .object) {
            var it = x.object.iterator();
            while (it.next()) |kv| {
                if (std.mem.eql(u8, kv.key_ptr.*, "version")) continue;
                var known = false;
                for (done_sections[0..n_done]) |d| if (std.mem.eql(u8, d, kv.key_ptr.*)) {
                    known = true;
                };
                if (known) continue;
                try js.objectField(kv.key_ptr.*);
                try js.write(kv.value_ptr.*);
            }
        };
        try js.endObject();
        try aw.writer.writeByte('\n');
        return aw.toOwnedSlice();
    }

    fn writeValue(js: *std.json.Stringify, v: Value) !void {
        switch (v) {
            .boolean => |b| try js.write(b),
            .integer => |i| try js.write(i),
            .float => |f| try js.write(f),
            .choice => |s| try js.write(s),
            .color => |c| {
                var buf: [7]u8 = undefined;
                try js.write(color.hex(&buf, c));
            },
            .string => |s| try js.write(s),
        }
    }

    /// Write the file: re-read it first so external edits (and unknown keys) are
    /// kept, replace only `changed` (all keys when null), write to a temp file and rename.
    fn writeFile(self: *Settings, changed: ?usize) !void {
        if (self.path.len == 0) return;
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const cwd = std.Io.Dir.cwd();
        var extra: ?std.json.Value = null;
        if (cwd.readFileAlloc(self.io, self.path, arena, .limited(1 << 20))) |text| {
            if (std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{})) |root| {
                extra = root;
                if (changed) |ci| {
                    // take over values edited externally since our last read, except the key being set
                    const keep = self.values[ci];
                    const keep_copy: Value = if (keep == .string) .{ .string = try arena.dupe(u8, keep.string) } else keep;
                    if (!std.mem.eql(u8, text, self.last_text)) {
                        self.loadText(text);
                        self.setValueNoWrite(ci, keep_copy);
                    }
                }
            } else |_| {}
        } else |_| {}
        const out = try self.render(self.gpa, extra);
        defer self.gpa.free(out);
        try cwd.writeFile(self.io, .{ .sub_path = self.tmp_path, .data = out });
        try cwd.rename(self.tmp_path, cwd, self.path, self.io);
        self.rememberText(out);
        self.last_mtime_ns = self.fileMtime();
    }

    pub fn setValueNoWrite(self: *Settings, index: usize, v: Value) void {
        const owned: Value = if (v == .string) .{ .string = self.gpa.dupe(u8, v.string) catch return } else v;
        _ = self.storeValue(index, owned);
    }

    /// Human-readable listing (the `setting` command without arguments).
    pub fn list(self: *const Settings, w: *std.Io.Writer) !void {
        for (schema, 0..) |e, i| {
            try w.print("{s} = {f}", .{ e.key, self.values[i] });
            if (e.since.len > 0) try w.print("  ({s})", .{e.since});
            try w.writeByte('\n');
        }
    }
};

test "defaults render and reload" {
    const gpa = std.testing.allocator;
    var s = Settings.init(gpa, std.testing.io);
    defer s.deinit();
    const text = try s.render(gpa, null);
    defer gpa.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"version\": 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"background\": \"#000000\"") != null);
    try std.testing.expect(std.mem.startsWith(u8, text, "{\n  \"version\""));

    // load a file with a changed value, an invalid value and unknown keys
    s.loadText(
        \\{ "render": { "background": "white", "quality": "ultra" }, "mouse": { "zoom_invert": true, "extra": 1 }, "plugin_x": { "a": 2 } }
    );
    try std.testing.expectEqual([3]u8{ 255, 255, 255 }, s.getColor("render.background"));
    try std.testing.expect(s.getBool("mouse.zoom_invert"));
    try std.testing.expectEqualStrings("high", s.getKey("render.quality").?.choice); // invalid → kept
    try std.testing.expect(s.error_text != null);
    try std.testing.expect(std.mem.indexOf(u8, s.error_text.?, "render.quality") != null);

    // unknown keys survive a write
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), s.last_text, .{});
    const out = try s.render(gpa, root);
    defer gpa.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"extra\": 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"plugin_x\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"background\": \"#ffffff\"") != null);

    // syntax error keeps values and reports the line
    const gen = s.generation;
    s.loadText("{\n  \"render\": {\n    \"background\": \n}");
    try std.testing.expectEqual(gen, s.generation);
    try std.testing.expect(std.mem.indexOf(u8, s.error_text.?, "line") != null);

    // user text parsing
    var err_buf: [256]u8 = undefined;
    try s.setFromText(indexOf("appearance.ui_scale").?, "1.2", &err_buf);
    try std.testing.expectEqual(@as(f64, 1.2), s.getFloat("appearance.ui_scale"));
    try std.testing.expectError(error.InvalidValue, s.setFromText(indexOf("appearance.ui_scale").?, "9", &err_buf));
    try std.testing.expectError(error.InvalidValue, s.setFromText(indexOf("render.quality").?, "ultra", &err_buf));
    try s.setFromText(indexOf("terminal.shell").?, "/bin/zsh", &err_buf);
    try std.testing.expectEqualStrings("/bin/zsh", s.getKey("terminal.shell").?.string);
}
