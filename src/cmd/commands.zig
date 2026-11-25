//! Built-in commands (docs/SPEC.md §6 MVP). Each entry carries its argument
//! schema, description and examples; help, completion and docs/commands.md are
//! generated from this table. Undo is recorded by the engine from the
//! `begin*` calls made here.
const std = @import("std");
const registry = @import("registry.zig");
const Command = registry.Command;
const Context = registry.Context;
const Args = registry.Args;
const Result = registry.Result;
const RunError = registry.RunError;
const spec = @import("spec.zig");
const color = @import("color.zig");
const schemes = @import("../core/schemes.zig");
const structure = @import("../core/structure.zig");
const Repr = structure.Repr;
const scene_mod = @import("../core/scene.zig");
const settings_mod = @import("../platform/settings.zig");
const loader = @import("../io/loader.zig");
const math = @import("../render/math.zig");
const log = @import("../log.zig");

pub const all = [_]Command{
    .{
        .name = "open",
        .summary = "Open a structure file (PDB / mmCIF) or fetch a PDB id from RCSB as a new model",
        .usage = "open <file|PDB id>",
        .args = &.{.{ .name = "file", .kind = .path, .desc = "path or 4-character PDB id" }},
        .examples = &.{ "open 1crn", "open ./model.cif" },
        .undoable = false,
        .run = cmdOpen,
    },
    .{
        .name = "close",
        .summary = "Close models (all when no specifier is given)",
        .usage = "close [spec]",
        .args = &.{.{ .name = "spec", .kind = .spec, .optional = true, .desc = "models to close, e.g. #2" }},
        .examples = &.{ "close", "close #2" },
        .undoable = false,
        .run = cmdClose,
    },
    .{
        .name = "select",
        .summary = "Replace, extend, reduce or clear the selection shared by the 3D view, the sequence panel and `sel`",
        .usage = "select [add|subtract|clear] [spec]",
        .args = &.{
            .{ .name = "mode", .kind = .choice, .optional = true, .choices = &.{ "add", "subtract", "clear" }, .desc = "add to / subtract from / clear the selection" },
            .{ .name = "spec", .kind = .spec, .optional = true, .desc = "atoms to select (reports the current selection when omitted)" },
        },
        .examples = &.{ "select /A:10-50", "select add ligand", "select clear" },
        .run = cmdSelect,
    },
    .{
        .name = "show",
        .summary = "Show atoms in a representation",
        .usage = "show [spec] [sticks|spheres|ballstick|lines|cartoon|surface]",
        .args = &.{
            .{ .name = "spec", .kind = .spec, .optional = true, .desc = "target (selection or everything when omitted)" },
            .{ .name = "repr", .kind = .repr, .optional = true, .choices = &registry.repr_names, .desc = "representation (default sticks; cartoon arrives in M3, surface in M6)" },
        },
        .examples = &.{ "show ligand sticks", "show spheres" },
        .run = cmdShow,
    },
    .{
        .name = "hide",
        .summary = "Hide a representation (all representations when none is given)",
        .usage = "hide [spec] [repr]",
        .args = &.{
            .{ .name = "spec", .kind = .spec, .optional = true, .desc = "target (selection or everything when omitted)" },
            .{ .name = "repr", .kind = .repr, .optional = true, .choices = &registry.repr_names, .desc = "representation to hide" },
        },
        .examples = &.{ "hide solvent", "hide /B spheres" },
        .run = cmdHide,
    },
    .{
        .name = "color",
        .summary = "Color atoms with a single color or a scheme",
        .usage = "color [spec] <color|scheme>",
        .args = &.{
            .{ .name = "spec", .kind = .spec, .optional = true, .desc = "target (selection or everything when omitted)" },
            .{ .name = "color", .kind = .color_or_scheme, .choices = &schemes.scheme_names, .desc = "color name, #rrggbb, or a scheme" },
        },
        .examples = &.{ "color /A red", "color sel #ffaa00", "color bychain", "color ligand :< 5 byhetero" },
        .run = cmdColor,
    },
    .{
        .name = "label",
        .summary = "Show residue or atom labels, or remove labels",
        .usage = "label [spec] [residues|atoms|off]",
        .args = &.{
            .{ .name = "spec", .kind = .spec, .optional = true, .desc = "target (selection or everything when omitted; `label off` alone clears all)" },
            .{ .name = "mode", .kind = .choice, .optional = true, .choices = &.{ "residues", "atoms", "off" }, .desc = "what to label (default residues)" },
        },
        .examples = &.{ "label sel residues", "label ligand atoms", "label off" },
        .run = cmdLabel,
    },
    .{
        .name = "view",
        .summary = "Fit the view to atoms, or move the center of rotation to them",
        .usage = "view [center] [spec]",
        .args = &.{
            .{ .name = "center", .kind = .choice, .optional = true, .choices = &.{"center"}, .desc = "only move the target point (keeps the zoom)" },
            .{ .name = "spec", .kind = .spec, .optional = true, .desc = "atoms to look at (everything when omitted)" },
        },
        .examples = &.{ "view", "view ligand", "view center #1/A:44@CZ" },
        .run = cmdView,
    },
    .{
        .name = "turn",
        .summary = "Rotate the view about a screen axis",
        .usage = "turn <x|y|z> [degrees]",
        .args = &.{
            .{ .name = "axis", .kind = .choice, .choices = &.{ "x", "y", "z" }, .desc = "screen axis" },
            .{ .name = "degrees", .kind = .number, .optional = true, .desc = "angle (default 90)" },
        },
        .examples = &.{ "turn y 90", "turn x -30" },
        .run = cmdTurn,
    },
    .{
        .name = "zoom",
        .summary = "Zoom by a factor (> 1 zooms in)",
        .usage = "zoom <factor>",
        .args = &.{.{ .name = "factor", .kind = .number, .desc = "e.g. 1.5 or 0.5" }},
        .examples = &.{"zoom 1.5"},
        .run = cmdZoom,
    },
    .{
        .name = "set",
        .summary = "Change a view setting for this session (not saved; use `setting` to persist)",
        .usage = "set <key> <value>",
        .args = &.{
            .{ .name = "key", .kind = .choice, .choices = &.{ "bg", "projection", "outline", "ao", "depthcue", "shadows", "quality", "lighting", "cartoon" }, .desc = "see the `set` key table" },
            .{ .name = "value", .kind = .text, .desc = "color, on/off, perspective/orthographic, low/medium/high, full/soft/flat; cartoon: xsection|width|thickness|pipe <value>" },
        },
        .examples = &.{ "set bg white", "set projection orthographic", "set outline on", "set cartoon xsection barbell", "set cartoon width 1.3" },
        .run = cmdSet,
    },
    .{
        .name = "setting",
        .summary = "Show or change persistent settings (setting.json); the setting screen issues this command",
        .usage = "setting [key [value]]",
        .args = &.{
            .{ .name = "key", .kind = .setting_key, .optional = true, .desc = "dotted key, e.g. render.background" },
            .{ .name = "value", .kind = .text, .optional = true, .desc = "new value (validated against the schema)" },
        },
        .examples = &.{ "setting", "setting mouse.zoom_invert on", "setting render.background #1a2b3c" },
        .run = cmdSetting,
    },
    .{
        .name = "preset",
        .summary = "Apply a display preset: 1 cartoon + chain colors, 2 ligand site, 3 surface (spheres until M6) + electrostatic, 4 publication figure",
        .usage = "preset <1-4>",
        .args = &.{.{ .name = "number", .kind = .choice, .choices = &.{ "1", "2", "3", "4" }, .desc = "preset number" }},
        .examples = &.{"preset 2"},
        .run = cmdPreset,
    },
    .{
        .name = "save",
        .summary = "Save the 3D view as an image (.png or .ppm) at any size; sessions arrive in M6",
        .usage = "save <file.png> [width W] [height H] [transparent] [supersample N]",
        .args = &.{
            .{ .name = "file", .kind = .path, .desc = "output path (.png or .ppm)" },
            .{ .name = "width", .kind = .number, .optional = true, .desc = "image width in pixels (default: the view's size)" },
            .{ .name = "height", .kind = .number, .optional = true, .desc = "image height (default: keeps the view's aspect)" },
            .{ .name = "transparent", .kind = .choice, .optional = true, .choices = &.{"transparent"}, .desc = "transparent background (PNG)" },
            .{ .name = "supersample", .kind = .number, .optional = true, .desc = "render at N× and downsample (1-4, default 1)" },
        },
        .examples = &.{ "save figure.png width 3000 transparent", "save view.png supersample 2" },
        .undoable = false,
        .run = cmdSave,
    },
    .{
        .name = "undo",
        .summary = "Undo the last command",
        .usage = "undo",
        .undoable = false,
        .run = cmdUndo,
    },
    .{
        .name = "redo",
        .summary = "Redo the last undone command",
        .usage = "redo",
        .undoable = false,
        .run = cmdRedo,
    },
    .{
        .name = "help",
        .summary = "List commands, or show the syntax of one command",
        .usage = "help [command]",
        .args = &.{.{ .name = "command", .kind = .command, .optional = true, .desc = "command name" }},
        .examples = &.{ "help", "help color" },
        .undoable = false,
        .run = cmdHelp,
    },
    .{
        .name = "run",
        .summary = "Run the commands in a script file, one per line (# starts a comment)",
        .usage = "run <file>",
        .args = &.{.{ .name = "file", .kind = .path, .desc = "script path (.zmol)" }},
        .examples = &.{"run setup.zmol"},
        .undoable = false,
        .run = cmdRun,
    },
    .{
        .name = "plugin",
        .summary = "List, load, unload, reload, approve or deny WASM plugins",
        .usage = "plugin list | plugin rescan | plugin load <dir> | plugin unload <name> | plugin reload <name> | plugin approve <name> | plugin deny <name>",
        .undoable = false,
        .run = cmdPlugin,
    },
    .{
        .name = "quit",
        .summary = "Exit zigmol",
        .usage = "quit",
        .undoable = false,
        .run = cmdQuit,
    },
};

// ---------------------------------------------------------------- helpers

fn parseRepr(name: []const u8) ?Repr {
    if (std.mem.eql(u8, name, "sticks")) return .{ .sticks = true };
    if (std.mem.eql(u8, name, "spheres")) return .{ .spheres = true };
    if (std.mem.eql(u8, name, "ballstick")) return .{ .ballstick = true };
    if (std.mem.eql(u8, name, "lines")) return .{ .lines = true };
    if (std.mem.eql(u8, name, "cartoon")) return .{ .cartoon = true };
    if (std.mem.eql(u8, name, "surface")) return .{ .surface = true };
    return null;
}

fn reprNote(name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "surface")) return " (surface rendering arrives in M6)";
    return "";
}

fn parseBool(text: []const u8) ?bool {
    if (std.ascii.eqlIgnoreCase(text, "on") or std.ascii.eqlIgnoreCase(text, "true") or std.ascii.eqlIgnoreCase(text, "yes") or std.mem.eql(u8, text, "1")) return true;
    if (std.ascii.eqlIgnoreCase(text, "off") or std.ascii.eqlIgnoreCase(text, "false") or std.ascii.eqlIgnoreCase(text, "no") or std.mem.eql(u8, text, "0")) return false;
    return null;
}

/// Centroid and radius of the atoms in `set` (null when empty).
fn setBounds(ctx: *Context, set: spec.Set) ?struct { center: math.Vec3, radius: f32 } {
    var sum: math.Vec3 = .{ 0, 0, 0 };
    var n: usize = 0;
    for (ctx.models(), 0..) |m, mi| {
        var it = set.masks[mi].iterator(.{});
        while (it.next()) |i| {
            const p = m.atomPos(i);
            sum += math.Vec3{ p[0], p[1], p[2] };
            n += 1;
        }
    }
    if (n == 0) return null;
    const center = sum / @as(math.Vec3, @splat(@floatFromInt(n)));
    var r2: f32 = 0;
    for (ctx.models(), 0..) |m, mi| {
        var it = set.masks[mi].iterator(.{});
        while (it.next()) |i| {
            const p = m.atomPos(i);
            const d = math.Vec3{ p[0], p[1], p[2] } - center;
            r2 = @max(r2, math.dot(d, d));
        }
    }
    return .{ .center = center, .radius = @sqrt(r2) };
}

// ---------------------------------------------------------------- commands

fn cmdOpen(ctx: *Context, args: *Args) RunError!Result {
    const tok = args.next() orelse return ctx.fail(null, "usage: open <file|PDB id>", .{});
    try ctx.rejectExtra(args);
    const eng = ctx.engine;
    var timing: loader.Timing = .{};
    const s = loader.open(eng.gpa, eng.io, tok.text, eng.cache_dir, &timing) catch |e| {
        return ctx.fail(tok.pos, "cannot open '{s}': {s}", .{ tok.text, @errorName(e) });
    };
    const index = eng.scene.addModel(s) catch |e| {
        s.deinit();
        eng.gpa.destroy(s);
        return ctx.fail(null, "cannot add model: {s}", .{@errorName(e)});
    };
    eng.last_timing = timing;
    eng.clearHistory();
    eng.models_changed = true;
    // startup.preset (setting.json) is applied to the first model; preset 1 is the default style itself
    const startup = eng.settings.getKey("startup.preset").?.integer;
    if (startup > 1 and startup <= presets.len and eng.scene.models.items.len == 1) {
        applyPreset(ctx, @intCast(startup)) catch |e| if (e == error.OutOfMemory) return e;
        eng.clearHistory();
    }
    log.info("open {s}: read {d:.0} ms, parse {d:.0} ms, bonds {d:.0} ms", .{ tok.text, timing.read_ms, timing.parse_ms, timing.bonds_ms });
    return ctx.ok(s.atomCount(), "#{d} {s}: {d} atoms, {d} residues, {d} chains, {d} bonds, {d} frame(s)", .{
        index + 1, s.name, s.atomCount(), s.residues.len, s.chains.len, s.bonds.len, s.frames.len,
    });
}

fn cmdClose(ctx: *Context, args: *Args) RunError!Result {
    const eng = ctx.engine;
    if (eng.scene.models.items.len == 0) return ctx.ok(0, "no models open", .{});
    const set = try ctx.parseSpec(args);
    try ctx.rejectExtra(args);
    var closed: usize = 0;
    var i = eng.scene.models.items.len;
    while (i > 0) {
        i -= 1;
        const hit = if (set) |s| s.masks[i].count() > 0 else true;
        if (!hit) continue;
        eng.scene.removeModel(i);
        closed += 1;
    }
    if (closed == 0) return ctx.fail(null, "no model matches", .{});
    eng.clearHistory();
    eng.models_changed = true;
    eng.needs_redraw = true;
    return ctx.ok(closed, "closed {d} model(s)", .{closed});
}

fn cmdSelect(ctx: *Context, args: *Args) RunError!Result {
    try ctx.requireModels();
    const models = ctx.models();
    const Mode = enum { replace, add, subtract, clear };
    var mode: Mode = .replace;
    if (args.peek()) |tok| {
        if (std.mem.eql(u8, tok.text, "add")) mode = .add else if (std.mem.eql(u8, tok.text, "subtract")) mode = .subtract else if (std.mem.eql(u8, tok.text, "clear")) mode = .clear;
        if (mode != .replace) _ = args.next();
    }
    if (mode == .clear) {
        try ctx.rejectExtra(args);
        try ctx.beginSelection();
        for (models) |m| m.selected.unsetAll();
        ctx.scene().dirty.colors = true;
        return ctx.ok(0, "selection cleared", .{});
    }
    const set = (try ctx.parseSpec(args)) orelse {
        if (mode != .replace) return ctx.fail(args.i, "expected an atom specifier after '{s}'", .{@tagName(mode)});
        if (args.peek()) |tok| return ctx.failUnknown(tok, "keyword", spec.suggestKeyword(tok.text));
        const n = ctx.scene().selectedCount();
        const sel = try spec.Set.fromSelection(ctx.arena, models);
        return ctx.ok(n, "{d} atoms in {d} residues selected", .{ n, sel.residueCount(models) });
    };
    try ctx.rejectExtra(args);
    try ctx.beginSelection();
    for (models, 0..) |m, i| {
        switch (mode) {
            .replace => {
                m.selected.unsetAll();
                m.selected.setUnion(set.masks[i]);
            },
            .add => m.selected.setUnion(set.masks[i]),
            .subtract => {
                var inv = set.masks[i];
                inv.toggleAll();
                m.selected.setIntersection(inv);
            },
            .clear => unreachable,
        }
    }
    ctx.scene().dirty.colors = true;
    const n = ctx.scene().selectedCount();
    const sel = try spec.Set.fromSelection(ctx.arena, models);
    return ctx.ok(n, "{d} atoms in {d} residues selected", .{ n, sel.residueCount(models) });
}

fn applyRepr(ctx: *Context, set: spec.Set, repr: ?Repr, show: bool) RunError!usize {
    var n: usize = 0;
    for (ctx.models(), 0..) |m, mi| {
        if (set.masks[mi].count() == 0) continue;
        try ctx.beginEdit(mi, .repr);
        var it = set.masks[mi].iterator(.{});
        while (it.next()) |i| {
            if (repr) |r| {
                const bits: u8 = @bitCast(r);
                const cur: u8 = @bitCast(m.atom_repr[i]);
                m.atom_repr[i] = @bitCast(if (show) cur | bits else cur & ~bits);
            } else {
                m.atom_repr[i] = Repr.none;
            }
            n += 1;
        }
    }
    ctx.scene().dirty.geometry = true;
    return n;
}

fn cmdShow(ctx: *Context, args: *Args) RunError!Result {
    try ctx.requireModels();
    const set = try ctx.target(args);
    var name: []const u8 = "sticks";
    if (args.next()) |tok| {
        if (parseRepr(tok.text) == null) return ctx.failUnknown(tok, "representation", spec.closest(tok.text, &registry.repr_names, 2));
        name = tok.text;
    }
    try ctx.rejectExtra(args);
    const repr = parseRepr(name).?;
    const n = try applyRepr(ctx, set, repr, true);
    return ctx.ok(n, "{d} atoms shown as {s}{s}", .{ n, name, reprNote(name) });
}

fn cmdHide(ctx: *Context, args: *Args) RunError!Result {
    try ctx.requireModels();
    const set = try ctx.target(args);
    var repr: ?Repr = null;
    var name: []const u8 = "all representations";
    if (args.next()) |tok| {
        repr = parseRepr(tok.text) orelse return ctx.failUnknown(tok, "representation", spec.closest(tok.text, &registry.repr_names, 2));
        name = tok.text;
    }
    try ctx.rejectExtra(args);
    const n = try applyRepr(ctx, set, repr, false);
    return ctx.ok(n, "{d} atoms hidden ({s})", .{ n, name });
}

fn cmdColor(ctx: *Context, args: *Args) RunError!Result {
    try ctx.requireModels();
    const set = try ctx.target(args);
    const tok = args.next() orelse return ctx.fail(args.i, "expected a color or scheme", .{});
    try ctx.rejectExtra(args);
    var n: usize = 0;
    if (std.meta.stringToEnum(schemes.Scheme, tok.text)) |scheme| {
        for (ctx.models(), 0..) |m, mi| {
            if (set.masks[mi].count() == 0) continue;
            try ctx.beginEdit(mi, .colors);
            schemes.apply(m, &set.masks[mi], scheme);
            n += set.masks[mi].count();
        }
        ctx.scene().dirty.colors = true;
        return ctx.ok(n, "{d} atoms colored {s}", .{ n, tok.text });
    }
    const rgb = color.parse(tok.text) orelse {
        const suggestion = color.suggest(tok.text) orelse spec.closest(tok.text, &schemes.scheme_names, 2);
        return ctx.failUnknown(tok, "color", suggestion);
    };
    for (ctx.models(), 0..) |m, mi| {
        if (set.masks[mi].count() == 0) continue;
        try ctx.beginEdit(mi, .colors);
        schemes.fill(m, &set.masks[mi], rgb);
        n += set.masks[mi].count();
    }
    ctx.scene().dirty.colors = true;
    var hb: [7]u8 = undefined;
    return ctx.ok(n, "{d} atoms colored {s}", .{ n, color.describe(&hb, rgb) });
}

fn cmdLabel(ctx: *Context, args: *Args) RunError!Result {
    try ctx.requireModels();
    const explicit = try ctx.parseSpec(args);
    const Mode = enum { residues, atoms, off };
    var mode: Mode = .residues;
    if (args.next()) |tok| {
        mode = std.meta.stringToEnum(Mode, tok.text) orelse return ctx.failUnknown(tok, "label mode", spec.closest(tok.text, &.{ "residues", "atoms", "off" }, 2));
    }
    try ctx.rejectExtra(args);
    const set = explicit orelse if (mode == .off) try spec.Set.initFull(ctx.arena, ctx.models()) else blk: {
        const sel = try spec.Set.fromSelection(ctx.arena, ctx.models());
        break :blk if (sel.isEmpty()) try spec.Set.initFull(ctx.arena, ctx.models()) else sel;
    };
    var n: usize = 0;
    for (ctx.models(), 0..) |m, mi| {
        const mask = &set.masks[mi];
        if (mask.count() == 0) continue;
        try ctx.beginEdit(mi, .labels);
        switch (mode) {
            .off => {
                var it = mask.iterator(.{});
                while (it.next()) |i| m.atom_label[i] = .none;
            },
            .atoms => {
                var it = mask.iterator(.{});
                while (it.next()) |i| {
                    m.atom_label[i] = .atom;
                    n += 1;
                }
            },
            .residues => for (m.residues) |r| {
                // one label per residue on its representative atom (CA / C1' / first atom)
                var rep: ?usize = null;
                var any = false;
                for (r.atom_start..r.atom_start + r.atom_count) |i| {
                    if (!mask.isSet(i)) continue;
                    any = true;
                    const nm = m.atomName(i);
                    if (rep == null or std.mem.eql(u8, nm, "CA") or std.mem.eql(u8, nm, "C1'")) rep = i;
                    if (std.mem.eql(u8, nm, "CA")) break;
                }
                if (!any) continue;
                for (r.atom_start..r.atom_start + r.atom_count) |i| if (mask.isSet(i)) {
                    m.atom_label[i] = .none;
                };
                m.atom_label[rep.?] = .residue;
                n += 1;
            },
        }
    }
    ctx.scene().dirty.labels = true;
    ctx.redraw();
    return switch (mode) {
        .off => ctx.ok(0, "labels removed", .{}),
        .atoms => ctx.ok(n, "{d} atom labels", .{n}),
        .residues => ctx.ok(n, "{d} residue labels", .{n}),
    };
}

fn cmdView(ctx: *Context, args: *Args) RunError!Result {
    try ctx.requireModels();
    var center_only = false;
    if (args.peek()) |tok| if (std.mem.eql(u8, tok.text, "center")) {
        center_only = true;
        _ = args.next();
    };
    const set = (try ctx.parseSpec(args)) orelse try spec.Set.initFull(ctx.arena, ctx.models());
    try ctx.rejectExtra(args);
    const b = setBounds(ctx, set) orelse return ctx.fail(null, "no atoms match", .{});
    ctx.beginCamera();
    const cam = &ctx.scene().camera;
    if (center_only) {
        cam.target = b.center;
    } else {
        const whole = ctx.scene().boundingSphere();
        cam.fit(b.center, @max(b.radius, 2.0));
        // keep the clip planes wide enough for the rest of the scene
        cam.scene_radius = @max(cam.scene_radius, whole.radius + math.length(whole.center - b.center));
    }
    ctx.redraw();
    return ctx.ok(set.count(), "{s} {d} atoms", .{ if (center_only) "centered on" else "viewing", set.count() });
}

fn cmdTurn(ctx: *Context, args: *Args) RunError!Result {
    const axis_tok = args.next() orelse return ctx.fail(null, "usage: turn <x|y|z> [degrees]", .{});
    const axis: u2 = if (std.mem.eql(u8, axis_tok.text, "x")) 0 else if (std.mem.eql(u8, axis_tok.text, "y")) 1 else if (std.mem.eql(u8, axis_tok.text, "z")) 2 else return ctx.fail(axis_tok.pos, "axis must be x, y or z", .{});
    var deg: f32 = 90;
    if (args.next()) |tok| deg = std.fmt.parseFloat(f32, tok.text) catch return ctx.fail(tok.pos, "expected an angle in degrees, got '{s}'", .{tok.text});
    try ctx.rejectExtra(args);
    ctx.beginCamera();
    ctx.scene().camera.turn(axis, std.math.degreesToRadians(deg));
    ctx.redraw();
    return ctx.ok(0, "turned {s} {d:.0}°", .{ axis_tok.text, deg });
}

fn cmdZoom(ctx: *Context, args: *Args) RunError!Result {
    const tok = args.next() orelse return ctx.fail(null, "usage: zoom <factor>", .{});
    const f = std.fmt.parseFloat(f32, tok.text) catch return ctx.fail(tok.pos, "expected a zoom factor, got '{s}'", .{tok.text});
    if (!(f > 0)) return ctx.fail(tok.pos, "zoom factor must be positive", .{});
    try ctx.rejectExtra(args);
    ctx.beginCamera();
    ctx.scene().camera.zoom(1.0 / f);
    ctx.redraw();
    return ctx.ok(0, "zoom ×{d}", .{f});
}

fn cmdSet(ctx: *Context, args: *Args) RunError!Result {
    const key = args.next() orelse return ctx.fail(null, "usage: set <key> <value>", .{});
    const val = args.next() orelse return ctx.fail(args.i, "expected a value for '{s}'", .{key.text});
    const sc = ctx.scene();
    const k = key.text;
    if (!std.mem.eql(u8, k, "cartoon")) try ctx.rejectExtra(args);
    if (std.mem.eql(u8, k, "bg") or std.mem.eql(u8, k, "background")) {
        const rgb = color.parse(val.text) orelse return ctx.failUnknown(val, "color", color.suggest(val.text));
        ctx.beginView();
        sc.view.bg = rgb;
        ctx.redraw();
        var hb: [7]u8 = undefined;
        return ctx.ok(0, "background {s}", .{color.describe(&hb, rgb)});
    }
    if (std.mem.eql(u8, k, "projection")) {
        const ortho = if (std.mem.eql(u8, val.text, "orthographic") or std.mem.eql(u8, val.text, "ortho")) true else if (std.mem.eql(u8, val.text, "perspective")) false else return ctx.fail(val.pos, "projection must be perspective or orthographic", .{});
        ctx.beginCamera();
        sc.camera.ortho = ortho;
        ctx.redraw();
        return ctx.ok(0, "projection {s}", .{val.text});
    }
    if (std.mem.eql(u8, k, "cartoon")) {
        // set cartoon xsection rounded|oval|barbell | width F | thickness F | pipe F
        const what = val;
        const v2 = args.next() orelse return ctx.fail(args.i, "usage: set cartoon xsection|width|thickness|pipe <value>", .{});
        try ctx.rejectExtra(args);
        ctx.beginView();
        if (std.mem.eql(u8, what.text, "xsection")) {
            sc.view.cartoon_xsection = std.meta.stringToEnum(@import("../render/cartoon.zig").Xsection, v2.text) orelse return ctx.fail(v2.pos, "xsection must be rounded, oval or barbell", .{});
        } else {
            const f = std.fmt.parseFloat(f32, v2.text) catch return ctx.fail(v2.pos, "expected a number, got '{s}'", .{v2.text});
            if (!(f > 0.05 and f < 10)) return ctx.fail(v2.pos, "value must be between 0.05 and 10", .{});
            if (std.mem.eql(u8, what.text, "width")) sc.view.cartoon_width = f else if (std.mem.eql(u8, what.text, "thickness")) sc.view.cartoon_thickness = f else if (std.mem.eql(u8, what.text, "pipe")) sc.view.cartoon_pipe = f else return ctx.fail(what.pos, "cartoon option must be xsection, width, thickness or pipe", .{});
        }
        sc.dirty.geometry = true;
        ctx.redraw();
        return ctx.ok(0, "cartoon {s} {s}", .{ what.text, v2.text });
    }
    if (std.mem.eql(u8, k, "lighting")) {
        const l = std.meta.stringToEnum(scene_mod.Lighting, val.text) orelse return ctx.fail(val.pos, "lighting must be full, soft or flat", .{});
        ctx.beginView();
        sc.view.lighting = l;
        ctx.redraw();
        return ctx.ok(0, "lighting {s}", .{val.text});
    }
    if (std.mem.eql(u8, k, "quality")) {
        const q = std.meta.stringToEnum(scene_mod.Quality, val.text) orelse return ctx.fail(val.pos, "quality must be low, medium or high", .{});
        ctx.beginView();
        sc.view.quality = q;
        ctx.redraw();
        return ctx.ok(0, "quality {s}", .{val.text});
    }
    const flags = [_]struct { key: []const u8, field: []const u8 }{
        .{ .key = "outline", .field = "outline" },
        .{ .key = "ao", .field = "ambient_occlusion" },
        .{ .key = "depthcue", .field = "depth_cue" },
        .{ .key = "shadows", .field = "shadows" },
    };
    inline for (flags) |f| {
        if (std.mem.eql(u8, k, f.key)) {
            const on = parseBool(val.text) orelse return ctx.fail(val.pos, "{s} must be on or off", .{f.key});
            ctx.beginView();
            @field(sc.view, f.field) = on;
            ctx.redraw();
            return ctx.ok(0, "{s} {s}{s}", .{ f.key, if (on) "on" else "off", if (std.mem.eql(u8, f.key, "shadows")) " (shadows are not rendered yet)" else "" });
        }
    }
    var kb: [16][]const u8 = undefined;
    return ctx.failUnknown(key, "set key", spec.closest(k, registry.setKeyList(&kb), 2));
}

fn cmdSetting(ctx: *Context, args: *Args) RunError!Result {
    const st = ctx.engine.settings;
    const key = args.next() orelse {
        var aw: std.Io.Writer.Allocating = .init(ctx.arena);
        st.list(&aw.writer) catch return error.OutOfMemory;
        if (st.error_text) |e| aw.writer.print("\n{s}", .{e}) catch {};
        return .{ .message = std.mem.trimEnd(u8, aw.written(), "\n") };
    };
    const index = settings_mod.indexOf(key.text) orelse {
        var kb: [settings_mod.schema.len][]const u8 = undefined;
        return ctx.failUnknown(key, "setting", spec.closest(key.text, settings_mod.keyList(&kb), 3));
    };
    if (args.atEnd()) return ctx.ok(0, "{s} = {f}", .{ key.text, st.get(index) });
    const value = args.rest();
    try ctx.beginSetting(index);
    var err_buf: [256]u8 = @splat(0);
    st.setFromText(index, value, &err_buf) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidValue => return ctx.fail(args.i, "{s}", .{std.mem.sliceTo(&err_buf, 0)}),
    };
    ctx.engine.settings_changed = true;
    return ctx.ok(0, "{s} = {f} (saved to {s})", .{ key.text, st.get(index), if (st.path.len > 0) st.path else "memory" });
}

pub const presets = [_][]const []const u8{
    // 1: cartoon + chain colors (the default look of a freshly opened model)
    &.{ "hide all", "show protein|nucleic cartoon", "show ligand|ions sticks", "color bychain", "color byhetero", "set lighting full" },
    // 2: ligand binding site: thin context cartoon, ligand and residues within 5 Å as sticks
    &.{ "hide all", "show protein|nucleic cartoon", "show ligand sticks", "show (ligand :< 5) & ~solvent sticks", "color bychain", "color byhetero", "view ligand" },
    // 3: surface + electrostatic (surface is drawn as spheres until M6)
    &.{ "hide all", "show all & ~solvent spheres", "color electrostatic", "set lighting soft" },
    // 4: publication figure: white background, outlines, flat shading
    &.{ "set bg white", "set outline on", "set ao on", "set lighting flat", "hide all", "show protein|nucleic cartoon", "show ligand|ions sticks", "color bychain", "color byhetero" },
};

fn cmdPreset(ctx: *Context, args: *Args) RunError!Result {
    const tok = args.next() orelse return ctx.fail(null, "usage: preset <1-4>", .{});
    const n = std.fmt.parseInt(usize, tok.text, 10) catch 0;
    if (n < 1 or n > presets.len) return ctx.fail(tok.pos, "preset number must be 1..{d}", .{presets.len});
    try ctx.rejectExtra(args);
    try ctx.requireModels();
    try applyPreset(ctx, n);
    return ctx.ok(0, "preset {d} applied ({d} steps)", .{ n, presets[n - 1].len });
}

/// Run a preset's commands in the current context (one undo step).
fn applyPreset(ctx: *Context, n: usize) RunError!void {
    for (presets[n - 1]) |line| {
        var sub: Args = .{ .line = line, .i = 0 };
        const name = sub.next().?;
        const cmd = ctx.engine.registry.find(name.text).?;
        _ = cmd.run(ctx, &sub) catch |e| switch (e) {
            error.CommandFailed => {
                // e.g. `view ligand` with no ligand: skip the step, keep the preset
                log.warn("preset {d}: '{s}' skipped: {s}", .{ n, line, ctx.engine.err_text });
            },
            else => return e,
        };
    }
    ctx.engine.preset = @intCast(n);
}

fn cmdSave(ctx: *Context, args: *Args) RunError!Result {
    const file = args.next() orelse return ctx.fail(null, "usage: save <file.png> [width W] [height H] [transparent] [supersample N]", .{});
    const ext = std.fs.path.extension(file.text);
    if (std.ascii.eqlIgnoreCase(ext, ".zms")) return ctx.fail(file.pos, "session files arrive in M6", .{});
    if (!std.ascii.eqlIgnoreCase(ext, ".png") and !std.ascii.eqlIgnoreCase(ext, ".ppm")) return ctx.fail(file.pos, "image format must be .png or .ppm", .{});
    if (file.text.len >= 512) return ctx.fail(file.pos, "path too long", .{});
    var req: @import("engine.zig").SaveRequest = .{};
    @memcpy(req.path_buf[0..file.text.len], file.text);
    req.path_len = file.text.len;
    while (args.next()) |tok| {
        if (std.mem.eql(u8, tok.text, "transparent")) {
            req.transparent = true;
        } else if (std.mem.eql(u8, tok.text, "width") or std.mem.eql(u8, tok.text, "height") or std.mem.eql(u8, tok.text, "supersample")) {
            const v = args.next() orelse return ctx.fail(args.i, "expected a number after '{s}'", .{tok.text});
            const n = std.fmt.parseInt(u32, v.text, 10) catch return ctx.fail(v.pos, "expected an integer, got '{s}'", .{v.text});
            if (std.mem.eql(u8, tok.text, "width")) req.width = n else if (std.mem.eql(u8, tok.text, "height")) req.height = n else req.supersample = n;
        } else {
            return ctx.failUnknown(tok, "save option", spec.closest(tok.text, &.{ "width", "height", "transparent", "supersample" }, 2));
        }
    }
    if (req.width > 16384 or req.height > 16384) return ctx.fail(null, "image size must be at most 16384 pixels", .{});
    if (req.supersample < 1 or req.supersample > 4) return ctx.fail(null, "supersample must be 1..4", .{});
    try ctx.requireModels();
    try ctx.engine.pending_saves.append(ctx.engine.gpa, req);
    return ctx.ok(0, "rendering {s}…", .{file.text});
}

fn cmdUndo(ctx: *Context, args: *Args) RunError!Result {
    try ctx.rejectExtra(args);
    const text = ctx.engine.undo() orelse return ctx.fail(null, "nothing to undo", .{});
    return ctx.ok(0, "undo: {s}", .{text});
}

fn cmdRedo(ctx: *Context, args: *Args) RunError!Result {
    try ctx.rejectExtra(args);
    const text = (try ctx.engine.redo(ctx.source)) orelse return ctx.fail(null, "nothing to redo", .{});
    return ctx.ok(0, "redo: {s}", .{text});
}

fn cmdHelp(ctx: *Context, args: *Args) RunError!Result {
    const name = if (args.next()) |t| t.text else null;
    try ctx.rejectExtra(args);
    var aw: std.Io.Writer.Allocating = .init(ctx.arena);
    ctx.engine.help(&aw.writer, name) catch return error.OutOfMemory;
    return .{ .message = aw.written() };
}

fn cmdRun(ctx: *Context, args: *Args) RunError!Result {
    // Scripts are executed by Engine.run (it needs to re-enter the engine per line).
    _ = args;
    return ctx.fail(null, "run: internal error (script execution bypassed the engine)", .{});
}

fn cmdPlugin(ctx: *Context, args: *Args) RunError!Result {
    const sub_tok = args.next() orelse return ctx.fail(null, "plugin: expected list, rescan, load, unload, reload, approve or deny", .{});
    const sub = sub_tok.text;
    const known = [_][]const u8{ "list", "rescan", "load", "unload", "reload", "approve", "deny" };
    var ok = false;
    for (known) |k| ok = ok or std.mem.eql(u8, k, sub);
    if (!ok) return ctx.fail(sub_tok.pos, "plugin: unknown subcommand '{s}'", .{sub});
    const arg: []const u8 = if (std.mem.eql(u8, sub, "list") or std.mem.eql(u8, sub, "rescan")) blk: {
        try ctx.rejectExtra(args);
        break :blk "";
    } else blk: {
        const t = args.next() orelse return ctx.fail(null, "plugin {s}: expected a {s}", .{ sub, if (std.mem.eql(u8, sub, "load")) "directory" else "plugin name" });
        try ctx.rejectExtra(args);
        break :blk t.text;
    };
    const hook = ctx.engine.plugin_hook orelse return ctx.fail(null, "plugin: plugins are not available in this session", .{});
    const msg = hook.run(hook.ctx, ctx.arena, sub, arg) catch |e| return ctx.fail(null, "plugin {s}: {s}", .{ sub, @errorName(e) });
    return .{ .message = msg };
}

fn cmdQuit(ctx: *Context, args: *Args) RunError!Result {
    try ctx.rejectExtra(args);
    ctx.engine.quit_requested = true;
    return ctx.ok(0, "bye", .{});
}
