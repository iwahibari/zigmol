//! Themes as JSON files. The built-in `dark` and `light` are assets/themes/*.json (embedded);
//! custom themes are `<config dir>/themes/<name>.json` and are listed next to the built-in ones
//! in `setting appearance.theme`. A file holds three objects: `ui` (every color of the panels,
//! text, bars and the sequence panel), `structure` (the 3D selection tint, the chain palette and
//! the gradient schemes) and `fonts` (font files and sizes). Missing keys fall back to `base`
//! ("dark" or "light"), so a custom file can hold only what it changes. The file of the current
//! theme is re-read when it changes on disk (`poll`), so edits show up in the window as they are
//! saved; `theme save <name>` writes the current theme as a starting point.
const std = @import("std");
const theme = @import("theme.zig");
const schemes = @import("../core/schemes.zig");
const scene_mod = @import("../core/scene.zig");
const color = @import("../cmd/color.zig");
const assets = @import("assets");
const log = std.log.scoped(.theme);

pub const max_chains = 16;
pub const max_name = 64;
pub const max_themes = 32;

/// Colors used when painting the structure (the scene, not the panels).
pub const Structure = struct {
    selection: [3]u8,
    chains: [max_chains][3]u8,
    n_chains: u8,
    bfactor: [3][3]u8,
    hydrophobic: [3][3]u8,
    electrostatic: [3][3]u8,
    plddt: [4][3]u8,

    pub fn chainSlice(s: *const Structure) []const [3]u8 {
        return s.chains[0..s.n_chains];
    }
};

pub const Fonts = struct {
    /// Font file paths ("" = the bundled Noto Sans JP / JetBrains Mono); relative to the theme file.
    ui: [256]u8 = @splat(0),
    mono: [256]u8 = @splat(0),
    size_ui: f32,
    size_ui_windows: f32,
    size_mono: f32,
    size_code: f32,
    size_chat: f32,
    size_small: f32,
    size_tooltip: f32,
    size_tiny: f32,

    pub fn uiPath(f: *const Fonts) []const u8 {
        return std.mem.sliceTo(&f.ui, 0);
    }
    pub fn monoPath(f: *const Fonts) []const u8 {
        return std.mem.sliceTo(&f.mono, 0);
    }
};

pub const Theme = struct {
    palette: theme.Palette,
    structure: Structure,
    fonts: Fonts,
};

/// The compile-time theme: what the program shows before any file is read (= dark.json).
pub const defaults: Theme = .{
    .palette = theme.dark,
    .structure = .{
        .selection = scene_mod.default_accent,
        .chains = schemes.padPalette(&schemes.default_chain_palette),
        .n_chains = schemes.default_chain_palette.len,
        .bfactor = schemes.default_bfactor_ramp,
        .hydrophobic = schemes.default_hydrophobic_ramp,
        .electrostatic = schemes.default_electrostatic_ramp,
        .plddt = schemes.default_plddt_bands,
    },
    .fonts = .{
        .size_ui = 15.5,
        .size_ui_windows = 17,
        .size_mono = 14,
        .size_code = 16,
        .size_chat = 16,
        .size_small = 13,
        .size_tooltip = 14,
        .size_tiny = 11,
    },
};

pub const builtin_names = [_][]const u8{ "dark", "light" };

pub fn isBuiltin(name: []const u8) bool {
    for (builtin_names) |b| if (std.mem.eql(u8, b, name)) return true;
    return false;
}

/// Problems found while parsing: `err` is fatal (the theme is not applied), `warnings` lists
/// unknown keys and bad values that were skipped.
pub const Diag = struct {
    err_buf: [256]u8 = @splat(0),
    warn_buf: [512]u8 = @splat(0),
    warn_len: usize = 0,

    pub fn err(d: *const Diag) []const u8 {
        return std.mem.sliceTo(&d.err_buf, 0);
    }
    pub fn warnings(d: *const Diag) []const u8 {
        return d.warn_buf[0..d.warn_len];
    }
    fn warn(d: *Diag, comptime fmt: []const u8, args: anytype) void {
        var w: std.Io.Writer = .fixed(d.warn_buf[d.warn_len..]);
        if (d.warn_len > 0) w.writeAll("; ") catch return;
        w.print(fmt, args) catch return;
        d.warn_len += w.end;
    }
    fn fail(d: *Diag, comptime fmt: []const u8, args: anytype) error{InvalidTheme} {
        _ = std.fmt.bufPrint(&d.err_buf, fmt, args) catch {};
        return error.InvalidTheme;
    }
};

pub const ParseError = error{ InvalidTheme, OutOfMemory };

/// Parse a theme file. Keys that are absent keep the value of `base`; `"base": "light"` in the
/// file picks the built-in to start from instead (default: dark).
pub fn parse(gpa: std.mem.Allocator, text: []const u8, diag: *Diag) ParseError!Theme {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |e| return diag.fail("not valid JSON ({s})", .{@errorName(e)});
    if (root != .object) return diag.fail("the theme must be a JSON object", .{});
    var base = defaults;
    if (root.object.get("base")) |b| {
        if (b != .string) return diag.fail("\"base\" must be \"dark\" or \"light\"", .{});
        base = builtin(b.string) orelse return diag.fail("\"base\" must be \"dark\" or \"light\", not \"{s}\"", .{b.string});
    }
    return parseInto(root.object, base, diag);
}

fn parseInto(obj: std.json.ObjectMap, base: Theme, diag: *Diag) ParseError!Theme {
    var t = base;
    var it = obj.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        const v = kv.value_ptr.*;
        if (std.mem.eql(u8, key, "name") or std.mem.eql(u8, key, "base") or std.mem.eql(u8, key, "$schema") or std.mem.startsWith(u8, key, "_")) continue;
        if (std.mem.eql(u8, key, "ui")) {
            if (v != .object) return diag.fail("\"ui\" must be an object of colors", .{});
            try parseUi(v.object, &t.palette, diag);
        } else if (std.mem.eql(u8, key, "structure")) {
            if (v != .object) return diag.fail("\"structure\" must be an object", .{});
            try parseStructure(v.object, &t.structure, diag);
        } else if (std.mem.eql(u8, key, "fonts")) {
            if (v != .object) return diag.fail("\"fonts\" must be an object", .{});
            try parseFonts(v.object, &t.fonts, diag);
        } else {
            diag.warn("unknown key \"{s}\"", .{key});
        }
    }
    return t;
}

fn parseColor(v: std.json.Value) ?[3]u8 {
    if (v != .string) return null;
    return color.parse(v.string);
}

fn isPaletteKey(key: []const u8) bool {
    inline for (@typeInfo(theme.Palette).@"struct".field_names) |name| if (std.mem.eql(u8, key, name)) return true;
    return false;
}

fn setPaletteColor(p: *theme.Palette, key: []const u8, rgb: [3]u8) void {
    inline for (@typeInfo(theme.Palette).@"struct".field_names) |name| if (std.mem.eql(u8, key, name)) {
        @field(p, name) = .{ .r = rgb[0], .g = rgb[1], .b = rgb[2] };
        return;
    };
}

fn parseUi(obj: std.json.ObjectMap, p: *theme.Palette, diag: *Diag) ParseError!void {
    var it = obj.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        if (!isPaletteKey(key)) {
            diag.warn("ui.{s}: unknown key", .{key});
            continue;
        }
        const rgb = parseColor(kv.value_ptr.*) orelse {
            diag.warn("ui.{s}: expected \"#rrggbb\" or a color name", .{key});
            continue;
        };
        setPaletteColor(p, key, rgb);
    }
}

fn parseColorList(v: std.json.Value, comptime n: usize, out: *[n][3]u8, what: []const u8, diag: *Diag) bool {
    if (v != .array or v.array.items.len != n) {
        diag.warn("{s}: expected a list of {d} colors", .{ what, n });
        return false;
    }
    var tmp: [n][3]u8 = undefined;
    for (v.array.items, 0..) |item, i| tmp[i] = parseColor(item) orelse {
        diag.warn("{s}[{d}]: expected \"#rrggbb\" or a color name", .{ what, i });
        return false;
    };
    out.* = tmp;
    return true;
}

fn parseStructure(obj: std.json.ObjectMap, s: *Structure, diag: *Diag) ParseError!void {
    var it = obj.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        const v = kv.value_ptr.*;
        if (std.mem.eql(u8, key, "selection")) {
            s.selection = parseColor(v) orelse {
                diag.warn("structure.selection: expected \"#rrggbb\" or a color name", .{});
                continue;
            };
        } else if (std.mem.eql(u8, key, "chains")) {
            if (v != .array or v.array.items.len == 0 or v.array.items.len > max_chains) {
                diag.warn("structure.chains: expected a list of 1 to {d} colors", .{max_chains});
                continue;
            }
            var tmp: [max_chains][3]u8 = @splat(.{ 0, 0, 0 });
            var ok = true;
            for (v.array.items, 0..) |item, i| tmp[i] = parseColor(item) orelse {
                diag.warn("structure.chains[{d}]: expected \"#rrggbb\" or a color name", .{i});
                ok = false;
                break;
            };
            if (!ok) continue;
            s.chains = tmp;
            s.n_chains = @intCast(v.array.items.len);
        } else if (std.mem.eql(u8, key, "bfactor")) {
            _ = parseColorList(v, 3, &s.bfactor, "structure.bfactor", diag);
        } else if (std.mem.eql(u8, key, "hydrophobic")) {
            _ = parseColorList(v, 3, &s.hydrophobic, "structure.hydrophobic", diag);
        } else if (std.mem.eql(u8, key, "electrostatic")) {
            _ = parseColorList(v, 3, &s.electrostatic, "structure.electrostatic", diag);
        } else if (std.mem.eql(u8, key, "plddt")) {
            _ = parseColorList(v, 4, &s.plddt, "structure.plddt", diag);
        } else {
            diag.warn("structure.{s}: unknown key", .{key});
        }
    }
}

fn parseFonts(obj: std.json.ObjectMap, f: *Fonts, diag: *Diag) ParseError!void {
    var it = obj.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        const v = kv.value_ptr.*;
        if (std.mem.eql(u8, key, "ui") or std.mem.eql(u8, key, "mono")) {
            if (v != .string or v.string.len >= f.ui.len) {
                diag.warn("fonts.{s}: expected a file path", .{key});
                continue;
            }
            const dst = if (key[0] == 'u') &f.ui else &f.mono;
            @memset(dst, 0);
            @memcpy(dst[0..v.string.len], v.string);
            continue;
        }
        const num: ?f32 = switch (v) {
            .integer => |i| @floatFromInt(i),
            .float => |x| @floatCast(x),
            else => null,
        };
        const size = num orelse {
            diag.warn("fonts.{s}: expected a number", .{key});
            continue;
        };
        if (!(size >= 6 and size <= 48)) {
            diag.warn("fonts.{s}: size must be between 6 and 48 px", .{key});
            continue;
        }
        var known = false;
        inline for (.{ "size_ui", "size_ui_windows", "size_mono", "size_code", "size_chat", "size_small", "size_tooltip", "size_tiny" }) |name| {
            if (std.mem.eql(u8, key, name)) {
                @field(f, name) = size;
                known = true;
            }
        }
        if (!known) diag.warn("fonts.{s}: unknown key", .{key});
    }
}

/// One of the built-in themes (parsed from the embedded JSON), or null.
pub fn builtin(name: []const u8) ?Theme {
    const text: []const u8 = if (std.mem.eql(u8, name, "dark")) assets.theme_dark else if (std.mem.eql(u8, name, "light")) assets.theme_light else return null;
    var diag: Diag = .{};
    var buf: [64 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const root = std.json.parseFromSliceLeaky(std.json.Value, fba.allocator(), text, .{}) catch return null;
    if (root != .object) return null;
    return parseInto(root.object, defaults, &diag) catch null;
}

/// Write a theme as a complete file (every key, so it is a template to edit).
pub fn write(w: *std.Io.Writer, name: []const u8, t: *const Theme) !void {
    var js: std.json.Stringify = .{ .writer = w, .options = .{ .whitespace = .indent_2 } };
    try js.beginObject();
    try js.objectField("name");
    try js.write(name);
    try js.objectField("ui");
    try js.beginObject();
    inline for (@typeInfo(theme.Palette).@"struct".field_names) |field| {
        const rgb = @field(t.palette, field);
        try js.objectField(field);
        try writeColor(&js, .{ rgb.r, rgb.g, rgb.b });
    }
    try js.endObject();
    try js.objectField("structure");
    try js.beginObject();
    try js.objectField("selection");
    try writeColor(&js, t.structure.selection);
    try js.objectField("chains");
    try writeColors(&js, t.structure.chainSlice());
    try js.objectField("bfactor");
    try writeColors(&js, &t.structure.bfactor);
    try js.objectField("hydrophobic");
    try writeColors(&js, &t.structure.hydrophobic);
    try js.objectField("electrostatic");
    try writeColors(&js, &t.structure.electrostatic);
    try js.objectField("plddt");
    try writeColors(&js, &t.structure.plddt);
    try js.endObject();
    try js.objectField("fonts");
    try js.beginObject();
    try js.objectField("ui");
    try js.write(t.fonts.uiPath());
    try js.objectField("mono");
    try js.write(t.fonts.monoPath());
    inline for (.{ "size_ui", "size_ui_windows", "size_mono", "size_code", "size_chat", "size_small", "size_tooltip", "size_tiny" }) |field| {
        try js.objectField(field);
        try js.write(@field(t.fonts, field));
    }
    try js.endObject();
    try js.endObject();
    try w.writeByte('\n');
}

fn writeColor(js: *std.json.Stringify, rgb: [3]u8) !void {
    var hb: [7]u8 = undefined;
    try js.write(color.hex(&hb, rgb));
}

fn writeColors(js: *std.json.Stringify, list: []const [3]u8) !void {
    try js.beginArray();
    for (list) |rgb| try writeColor(js, rgb);
    try js.endArray();
}

// ---------------------------------------------------------------- the active theme

pub var current: Theme = defaults;
var name_buf: [max_name]u8 = @splat(0);
var name_len: usize = 4;
/// Path of the current theme's file ("" for a built-in).
var path_buf: [std.fs.max_path_bytes]u8 = undefined;
var path_len: usize = 0;
var file_mtime: i96 = 0;
/// Font file bytes loaded for `fonts.ui` / `fonts.mono` (gpa-owned; theme.font_*_data point here).
var font_ui_owned: ?[]u8 = null;
var font_mono_owned: ?[]u8 = null;

/// Names of the theme files found in the themes folder (stable for the session: a name keeps its
/// slot, so a `setting appearance.theme` value can point into it).
var names: [max_themes][max_name]u8 = undefined;
var name_lens: [max_themes]usize = @splat(0);
var n_names: usize = 0;
var name_slices: [max_themes][]const u8 = undefined;

pub fn currentName() []const u8 {
    return name_buf[0..name_len];
}

pub fn currentPath() []const u8 {
    return path_buf[0..path_len];
}

/// `<dir of setting.json>/themes` (null without a config directory).
pub fn themesDir(buf: []u8, settings_path: []const u8) ?[]const u8 {
    if (settings_path.len == 0) return null;
    const dir = std.fs.path.dirname(settings_path) orelse return null;
    return std.fmt.bufPrint(buf, "{s}{c}themes", .{ dir, std.fs.path.sep }) catch null;
}

/// Register a custom theme name (returns the stable slice).
fn registerName(name: []const u8) ?[]const u8 {
    if (name.len == 0 or name.len >= max_name or isBuiltin(name)) return null;
    for (0..n_names) |i| if (std.mem.eql(u8, names[i][0..name_lens[i]], name)) return name_slices[i];
    if (n_names >= max_themes) return null;
    @memcpy(names[n_names][0..name.len], name);
    name_lens[n_names] = name.len;
    name_slices[n_names] = names[n_names][0..name.len];
    n_names += 1;
    return name_slices[n_names - 1];
}

/// Scan the themes folder for `*.json` and register their names.
pub fn scan(io: std.Io, dir: ?[]const u8) void {
    const d_path = dir orelse return;
    var d = std.Io.Dir.cwd().openDir(io, d_path, .{ .iterate = true }) catch return;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        if (!std.ascii.endsWithIgnoreCase(entry.name, ".json")) continue;
        _ = registerName(entry.name[0 .. entry.name.len - 5]);
    }
}

/// Custom theme names (for the setting's choice list); `key` is the setting asked about.
pub fn extraChoices(key: []const u8, buf: [][]const u8) []const []const u8 {
    if (!std.mem.eql(u8, key, "appearance.theme")) return buf[0..0];
    const n = @min(n_names, buf.len);
    for (0..n) |i| buf[i] = name_slices[i];
    return buf[0..n];
}

pub fn customNames() []const []const u8 {
    return name_slices[0..n_names];
}

/// Push the theme into the program: the palette variables, the structure colors (schemes,
/// scene.accent), the font sizes and the font file bytes.
pub fn apply(gpa: std.mem.Allocator, io: std.Io, t: *const Theme, base_dir: ?[]const u8) void {
    current = t.*;
    theme.setPalette(t.palette);
    scene_mod.accent = t.structure.selection;
    schemes.chain_palette = t.structure.chains;
    schemes.chain_count = t.structure.n_chains;
    schemes.bfactor_ramp = t.structure.bfactor;
    schemes.hydrophobic_ramp = t.structure.hydrophobic;
    schemes.electrostatic_ramp = t.structure.electrostatic;
    schemes.plddt_bands = t.structure.plddt;
    theme.font_ui = if (@import("builtin").os.tag == .windows) t.fonts.size_ui_windows else t.fonts.size_ui;
    theme.font_mono = t.fonts.size_mono;
    theme.font_code = t.fonts.size_code;
    theme.font_chat = t.fonts.size_chat;
    theme.font_small = t.fonts.size_small;
    theme.font_tooltip = t.fonts.size_tooltip;
    theme.font_tiny = t.fonts.size_tiny;
    theme.font_ui_data = loadFont(gpa, io, t.fonts.uiPath(), base_dir, &font_ui_owned);
    theme.font_mono_data = loadFont(gpa, io, t.fonts.monoPath(), base_dir, &font_mono_owned);
}

fn loadFont(gpa: std.mem.Allocator, io: std.Io, path: []const u8, base_dir: ?[]const u8, slot: *?[]u8) ?[]const u8 {
    if (slot.*) |old| gpa.free(old);
    slot.* = null;
    if (path.len == 0) return null;
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const full: []const u8 = if (std.fs.path.isAbsolute(path) or base_dir == null) path else std.fmt.bufPrint(&pb, "{s}{c}{s}", .{ base_dir.?, std.fs.path.sep, path }) catch path;
    const data = std.Io.Dir.cwd().readFileAlloc(io, full, gpa, .limited(64 << 20)) catch |e| {
        log.warn("font file {s}: {s} (the bundled font is used)", .{ full, @errorName(e) });
        return null;
    };
    slot.* = data;
    return data;
}

/// Make `name` the current theme: a built-in, or `<themes_dir>/<name>.json`. On failure the
/// theme is unchanged and `err_buf` holds the reason.
pub fn select(gpa: std.mem.Allocator, io: std.Io, name: []const u8, themes_dir: ?[]const u8, err_buf: []u8) error{ThemeUnavailable}!void {
    if (builtin(name)) |t| {
        apply(gpa, io, &t, null);
        setName(name);
        path_len = 0;
        file_mtime = 0;
        return;
    }
    const dir = themes_dir orelse {
        _ = std.fmt.bufPrint(err_buf, "theme '{s}': no config directory for custom themes", .{name}) catch {};
        return error.ThemeUnavailable;
    };
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&pb, "{s}{c}{s}.json", .{ dir, std.fs.path.sep, name }) catch {
        _ = std.fmt.bufPrint(err_buf, "theme '{s}': path too long", .{name}) catch {};
        return error.ThemeUnavailable;
    };
    const t = loadFile(gpa, io, path, err_buf) orelse return error.ThemeUnavailable;
    apply(gpa, io, &t, dir);
    setName(name);
    @memcpy(path_buf[0..path.len], path);
    path_len = path.len;
    file_mtime = mtimeOf(io, path);
    _ = registerName(name);
}

fn setName(name: []const u8) void {
    const n = @min(name.len, name_buf.len);
    @memset(&name_buf, 0);
    @memcpy(name_buf[0..n], name[0..n]);
    name_len = n;
}

fn loadFile(gpa: std.mem.Allocator, io: std.Io, path: []const u8, err_buf: []u8) ?Theme {
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20)) catch |e| {
        _ = std.fmt.bufPrint(err_buf, "cannot read {s}: {s}", .{ path, @errorName(e) }) catch {};
        return null;
    };
    defer gpa.free(text);
    var diag: Diag = .{};
    const t = parse(gpa, text, &diag) catch |e| {
        _ = std.fmt.bufPrint(err_buf, "{s}: {s}", .{ path, if (e == error.OutOfMemory) "out of memory" else diag.err() }) catch {};
        return null;
    };
    if (diag.warn_len > 0) log.warn("{s}: {s}", .{ path, diag.warnings() });
    return t;
}

fn mtimeOf(io: std.Io, path: []const u8) i96 {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return 0;
    return st.mtime.nanoseconds;
}

/// Re-read the current theme's file when it changed on disk (about once a second from the
/// app). True when a new version was applied.
pub fn poll(gpa: std.mem.Allocator, io: std.Io) bool {
    if (path_len == 0) return false;
    const path = currentPath();
    const m = mtimeOf(io, path);
    if (m == file_mtime) return false;
    file_mtime = m;
    var err_buf: [512]u8 = @splat(0);
    const t = loadFile(gpa, io, path, &err_buf) orelse {
        log.err("{s}", .{std.mem.sliceTo(&err_buf, 0)});
        return false;
    };
    apply(gpa, io, &t, std.fs.path.dirname(path));
    log.info("theme: reloaded {s}", .{path});
    return true;
}

/// Re-read the current theme's file now (`theme reload`); a built-in is re-applied, which drops
/// unsaved `theme set` edits.
pub fn reload(gpa: std.mem.Allocator, io: std.Io) bool {
    if (path_len == 0) {
        const t = builtin(currentName()) orelse return false;
        apply(gpa, io, &t, null);
        return true;
    }
    file_mtime = -1;
    return poll(gpa, io);
}

/// Change one value of the current theme (`theme set <key> <value>`) and apply it. Keys:
/// `ui.<color>`, `structure.selection`, `structure.chains` (a list: "#a #b" or "#a,#b"),
/// `structure.chains.<i>`, `structure.<bfactor|hydrophobic|electrostatic|plddt>.<i>`,
/// `fonts.<size_*>`, `fonts.<ui|mono>` (a path). The edit lives in memory until `theme save`.
pub fn setValue(gpa: std.mem.Allocator, io: std.Io, key: []const u8, value: []const u8, err_buf: []u8) error{InvalidValue}!void {
    var t = current;
    try setField(&t, key, value, err_buf);
    const base_dir: ?[]const u8 = if (path_len > 0) std.fs.path.dirname(currentPath()) else null;
    apply(gpa, io, &t, base_dir);
}

fn invalid(err_buf: []u8, comptime fmt: []const u8, args: anytype) error{InvalidValue} {
    _ = std.fmt.bufPrint(err_buf, fmt, args) catch {};
    return error.InvalidValue;
}

fn colorValue(value: []const u8, key: []const u8, err_buf: []u8) error{InvalidValue}![3]u8 {
    return color.parse(std.mem.trim(u8, value, " \t\"")) orelse invalid(err_buf, "{s}: expected #rrggbb or a color name, got '{s}'", .{ key, value });
}

fn setField(t: *Theme, key: []const u8, value: []const u8, err_buf: []u8) error{InvalidValue}!void {
    if (std.mem.startsWith(u8, key, "ui.")) {
        const name = key[3..];
        if (!isPaletteKey(name)) return invalid(err_buf, "unknown theme key '{s}' (see docs/themes.md)", .{key});
        setPaletteColor(&t.palette, name, try colorValue(value, key, err_buf));
        return;
    }
    if (std.mem.startsWith(u8, key, "structure.")) {
        const rest = key[10..];
        if (std.mem.eql(u8, rest, "selection")) {
            t.structure.selection = try colorValue(value, key, err_buf);
            return;
        }
        if (std.mem.eql(u8, rest, "chains")) {
            var list: [max_chains][3]u8 = @splat(.{ 0, 0, 0 });
            var n: usize = 0;
            var it = std.mem.tokenizeAny(u8, value, " ,\t\"");
            while (it.next()) |tok| {
                if (n >= max_chains) return invalid(err_buf, "structure.chains: at most {d} colors", .{max_chains});
                list[n] = try colorValue(tok, key, err_buf);
                n += 1;
            }
            if (n == 0) return invalid(err_buf, "structure.chains: expected a list of colors", .{});
            t.structure.chains = list;
            t.structure.n_chains = @intCast(n);
            return;
        }
        const dot = std.mem.indexOfScalar(u8, rest, '.') orelse return invalid(err_buf, "unknown theme key '{s}' (see docs/themes.md)", .{key});
        const list_name = rest[0..dot];
        const idx = std.fmt.parseInt(usize, rest[dot + 1 ..], 10) catch return invalid(err_buf, "{s}: expected an index after the list name", .{key});
        const rgb = try colorValue(value, key, err_buf);
        if (std.mem.eql(u8, list_name, "chains")) {
            if (idx >= t.structure.n_chains) return invalid(err_buf, "structure.chains has {d} colors (index {d})", .{ t.structure.n_chains, idx });
            t.structure.chains[idx] = rgb;
        } else if (std.mem.eql(u8, list_name, "bfactor")) {
            if (idx >= 3) return invalid(err_buf, "structure.bfactor has 3 colors", .{});
            t.structure.bfactor[idx] = rgb;
        } else if (std.mem.eql(u8, list_name, "hydrophobic")) {
            if (idx >= 3) return invalid(err_buf, "structure.hydrophobic has 3 colors", .{});
            t.structure.hydrophobic[idx] = rgb;
        } else if (std.mem.eql(u8, list_name, "electrostatic")) {
            if (idx >= 3) return invalid(err_buf, "structure.electrostatic has 3 colors", .{});
            t.structure.electrostatic[idx] = rgb;
        } else if (std.mem.eql(u8, list_name, "plddt")) {
            if (idx >= 4) return invalid(err_buf, "structure.plddt has 4 colors", .{});
            t.structure.plddt[idx] = rgb;
        } else return invalid(err_buf, "unknown theme key '{s}' (see docs/themes.md)", .{key});
        return;
    }
    if (std.mem.startsWith(u8, key, "fonts.")) {
        const name = key[6..];
        if (std.mem.eql(u8, name, "ui") or std.mem.eql(u8, name, "mono")) {
            const path = std.mem.trim(u8, value, " \t\"");
            if (path.len >= t.fonts.ui.len) return invalid(err_buf, "{s}: path too long", .{key});
            const dst = if (name[0] == 'u') &t.fonts.ui else &t.fonts.mono;
            @memset(dst, 0);
            @memcpy(dst[0..path.len], path);
            return;
        }
        const size = std.fmt.parseFloat(f32, std.mem.trim(u8, value, " \t")) catch return invalid(err_buf, "{s}: expected a size in px, got '{s}'", .{ key, value });
        if (!(size >= 6 and size <= 48)) return invalid(err_buf, "{s}: size must be between 6 and 48 px", .{key});
        inline for (.{ "size_ui", "size_ui_windows", "size_mono", "size_code", "size_chat", "size_small", "size_tooltip", "size_tiny" }) |f| {
            if (std.mem.eql(u8, name, f)) {
                @field(t.fonts, f) = size;
                return;
            }
        }
        return invalid(err_buf, "unknown theme key '{s}' (see docs/themes.md)", .{key});
    }
    return invalid(err_buf, "unknown theme key '{s}' (see docs/themes.md)", .{key});
}

test "setField edits one value and validates" {
    var t = defaults;
    var eb: [256]u8 = @splat(0);
    try setField(&t, "ui.accent", "#ff0000", &eb);
    try std.testing.expectEqual(@as(u8, 0xff), t.palette.accent.r);
    try setField(&t, "structure.chains", "#010203, red #0000ff", &eb);
    try std.testing.expectEqual(@as(u8, 3), t.structure.n_chains);
    try setField(&t, "structure.chains.2", "white", &eb);
    try std.testing.expectEqual([3]u8{ 255, 255, 255 }, t.structure.chains[2]);
    try std.testing.expectError(error.InvalidValue, setField(&t, "structure.chains.3", "white", &eb));
    try setField(&t, "structure.plddt.3", "#123456", &eb);
    try setField(&t, "fonts.size_ui", "18", &eb);
    try std.testing.expectEqual(@as(f32, 18), t.fonts.size_ui);
    try setField(&t, "fonts.mono", "fonts/Mono.ttf", &eb);
    try std.testing.expectEqualStrings("fonts/Mono.ttf", t.fonts.monoPath());
    try std.testing.expectError(error.InvalidValue, setField(&t, "ui.nothing", "#000", &eb));
    try std.testing.expectError(error.InvalidValue, setField(&t, "fonts.size_ui", "200", &eb));
    try std.testing.expectError(error.InvalidValue, setField(&t, "ui.accent", "notacolor", &eb));
    try std.testing.expect(std.mem.indexOf(u8, std.mem.sliceTo(&eb, 0), "ui.accent") != null);
}

/// Write the current theme to `<dir>/<name>.json` (creating the folder) and return the path
/// (in `path_out`).
pub fn save(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8, path_out: []u8) ![]const u8 {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, dir);
    const path = try std.fmt.bufPrint(path_out, "{s}{c}{s}.json", .{ dir, std.fs.path.sep, name });
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try write(&aw.writer, name, &current);
    try cwd.writeFile(io, .{ .sub_path = path, .data = aw.written() });
    _ = registerName(name);
    return path;
}

pub fn deinit(gpa: std.mem.Allocator) void {
    if (font_ui_owned) |d| gpa.free(d);
    if (font_mono_owned) |d| gpa.free(d);
    font_ui_owned = null;
    font_mono_owned = null;
}

/// A valid theme name: letters, digits, '-' and '_' (it becomes a file name).
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len >= max_name) return false;
    for (name) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_')) return false;
    return true;
}

test "the embedded dark theme is the compile-time default; light differs only where it should" {
    const dark = builtin("dark").?;
    try std.testing.expect(std.meta.eql(defaults, dark));
    const light = builtin("light").?;
    try std.testing.expect(!std.meta.eql(light.palette.app_bg, dark.palette.app_bg));
    try std.testing.expect(theme.luminance(light.palette.app_bg) > 0.5);
    try std.testing.expect(std.meta.eql(light.structure, dark.structure));
    try std.testing.expect(std.meta.eql(light.fonts, dark.fonts));
    try std.testing.expect(builtin("blue") == null);
}

test "a partial file keeps its base; bad values warn; bad JSON fails" {
    const gpa = std.testing.allocator;
    var diag: Diag = .{};
    const t = try parse(gpa,
        \\{"base": "light", "ui": {"accent": "#ff0000", "nonsense": "#000"},
        \\ "structure": {"chains": ["red", "#00ff00"], "plddt": ["#000"]},
        \\ "fonts": {"size_ui": 18, "size_tiny": 2, "mono": "my.ttf"}}
    , &diag);
    const light = builtin("light").?;
    try std.testing.expectEqual(light.palette.app_bg, t.palette.app_bg);
    try std.testing.expectEqual(@as(u8, 0xff), t.palette.accent.r);
    try std.testing.expectEqual(@as(u8, 2), t.structure.n_chains);
    try std.testing.expectEqual([3]u8{ 255, 0, 0 }, t.structure.chains[0]);
    try std.testing.expectEqual(light.structure.plddt, t.structure.plddt); // the bad list was skipped
    try std.testing.expectEqual(@as(f32, 18), t.fonts.size_ui);
    try std.testing.expectEqual(light.fonts.size_tiny, t.fonts.size_tiny);
    try std.testing.expectEqualStrings("my.ttf", t.fonts.monoPath());
    try std.testing.expect(std.mem.indexOf(u8, diag.warnings(), "ui.nonsense") != null);
    try std.testing.expect(std.mem.indexOf(u8, diag.warnings(), "plddt") != null);
    try std.testing.expect(std.mem.indexOf(u8, diag.warnings(), "size_tiny") != null);
    try std.testing.expectError(error.InvalidTheme, parse(gpa, "{\"ui\": 3}", &diag));
    try std.testing.expectError(error.InvalidTheme, parse(gpa, "nope", &diag));
    try std.testing.expectError(error.InvalidTheme, parse(gpa, "{\"base\": \"blue\"}", &diag));
}

test "write then parse gives the same theme" {
    const gpa = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const light = builtin("light").?;
    try write(&aw.writer, "copy", &light);
    var diag: Diag = .{};
    const back = try parse(gpa, aw.written(), &diag);
    try std.testing.expectEqualStrings("", diag.warnings());
    try std.testing.expect(std.meta.eql(light, back));
    try std.testing.expect(validName("my-theme_2") and !validName("my theme") and !validName(""));
}
