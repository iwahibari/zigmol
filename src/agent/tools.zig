//! Tool definitions shared by the in-app chat and the MCP server (docs/SPEC.md §8).
//! One table holds name, description and JSON schema; `call` executes a tool
//! against the live scene. Calls must run on the main thread (see bridge.zig).
const std = @import("std");
const Engine = @import("../cmd/engine.zig").Engine;
const Scene = @import("../core/scene.zig").Scene;
const spec = @import("../cmd/spec.zig");
const structure = @import("../core/structure.zig");
const png = @import("../io/png.zig");
const log = @import("../log.zig");

pub const Tool = struct {
    name: []const u8,
    description: []const u8,
    /// JSON Schema of the input object.
    schema: []const u8,
};

pub const all = [_]Tool{
    .{
        .name = "run_commands",
        .description =
        \\Run zigmol commands (one per array element; a `;`-separated line is also accepted).
        \\Syntax is ChimeraX-like: verb + atom specifier + arguments, e.g. "select /A:10-50",
        \\"show ligand sticks", "color sel red", "color bychain", "hide solvent", "view ligand",
        \\"label ligand residues", "set bg white", "preset 2". Specifiers: #model /chain :residue @atom,
        \\keywords protein ligand solvent ions helix strand sel, operators & | ~, zones like "ligand :< 5".
        \\Returns each command's success, the number of atoms affected and a message; errors include
        \\a suggestion you can use to correct the command. Commands that cannot be undone
        \\(overwriting a file with "save", "close", "quit") are refused unless `confirm` is true —
        \\ask the user before setting it. Use get_command_help for exact syntax.
        ,
        .schema =
        \\{"type":"object","properties":{"commands":{"type":"array","items":{"type":"string"},"description":"commands to run in order"},"confirm":{"type":"boolean","description":"true only after the user approved an irreversible command"}},"required":["commands"]}
        ,
    },
    .{
        .name = "get_scene",
        .description = "Summary of what is open: models with their chains, residue counts, ligands, ions, water, the selection size, representations in use and view settings.",
        .schema = "{\"type\":\"object\",\"properties\":{}}",
    },
    .{
        .name = "query",
        .description = "List the residues (and atom count) matched by an atom specifier, e.g. \"ligand\", \"/A:10-20\", \"protein & ligand :< 5\". Limited to `limit` residues (default 200).",
        .schema =
        \\{"type":"object","properties":{"spec":{"type":"string","description":"atom specifier"},"limit":{"type":"integer","description":"maximum residues to list (default 200)"}},"required":["spec"]}
        ,
    },
    .{
        .name = "get_selection",
        .description = "The current selection as residues (same format as query).",
        .schema = "{\"type\":\"object\",\"properties\":{\"limit\":{\"type\":\"integer\",\"description\":\"maximum residues to list (default 200)\"}}}",
    },
    .{
        .name = "capture_view",
        .description = "Render the current 3D view to a PNG image (base64) so you can check the result visually. Default 800x600.",
        .schema = "{\"type\":\"object\",\"properties\":{\"width\":{\"type\":\"integer\"},\"height\":{\"type\":\"integer\"}}}",
    },
    .{
        .name = "get_command_help",
        .description = "Syntax help generated from the command registry: all commands, or one command in detail.",
        .schema = "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\",\"description\":\"command name (omit for the overview)\"}}}",
    },
};

pub fn find(name: []const u8) ?*const Tool {
    for (&all) |*t| if (std.mem.eql(u8, t.name, name)) return t;
    return null;
}

/// What a tool needs from the application. `capture` is null when no GPU is available.
pub const Host = struct {
    engine: *Engine,
    scene: *Scene,
    capture_ctx: ?*anyopaque = null,
    capture: ?*const fn (ctx: ?*anyopaque, gpa: std.mem.Allocator, w: u32, h: u32) anyerror!png.Image = null,
    /// Which log source the commands are attributed to.
    source: @import("../log.zig").Source = .chat,
};

pub const Result = struct {
    /// JSON text (gpa-owned).
    json: []u8,
    /// Set when the tool failed; `json` then holds a JSON string with the message.
    is_error: bool = false,
    /// PNG bytes (gpa-owned) for capture_view, so transports can attach an image.
    image: ?[]u8 = null,

    pub fn deinit(r: *Result, gpa: std.mem.Allocator) void {
        gpa.free(r.json);
        if (r.image) |i| gpa.free(i);
    }
};

/// Execute tool `name` with `args_json` (a JSON object, may be empty). Never returns
/// an error for user-facing problems: those come back as `is_error` results.
pub fn call(host: Host, gpa: std.mem.Allocator, name: []const u8, args_json: []const u8) std.mem.Allocator.Error!Result {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const trimmed = std.mem.trim(u8, args_json, " \t\r\n");
    const args: std.json.Value = std.json.parseFromSliceLeaky(std.json.Value, arena, if (trimmed.len == 0) "{}" else trimmed, .{}) catch return errorResult(gpa, "arguments are not valid JSON");
    if (args != .object) return errorResult(gpa, "arguments must be a JSON object");
    const obj = args.object;

    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    var js: std.json.Stringify = .{ .writer = &aw.writer };

    // internal control calls from the chat worker (not exposed through MCP/IPC)
    if (std.mem.eql(u8, name, "_begin_turn") or std.mem.eql(u8, name, "_end_turn")) {
        if (name[1] == 'b') host.engine.beginTurn() else host.engine.endTurn();
        aw.deinit();
        return .{ .json = try gpa.dupe(u8, "{}") };
    }
    if (std.mem.eql(u8, name, "run_commands")) {
        const cmds = obj.get("commands") orelse return errorResult(gpa, "missing 'commands'");
        const confirm = if (obj.get("confirm")) |c| c == .bool and c.bool else false;
        if (cmds != .array) return errorResult(gpa, "'commands' must be an array of strings");
        js.beginObject() catch return error.OutOfMemory;
        js.objectField("results") catch return error.OutOfMemory;
        js.beginArray() catch return error.OutOfMemory;
        var all_ok = true;
        for (cmds.array.items) |item| {
            if (item != .string) continue;
            const text = item.string;
            js.beginObject() catch return error.OutOfMemory;
            js.objectField("command") catch return error.OutOfMemory;
            js.write(text) catch return error.OutOfMemory;
            if (!confirm) if (irreversible(text)) |why| {
                js.objectField("ok") catch return error.OutOfMemory;
                js.write(false) catch return error.OutOfMemory;
                js.objectField("error") catch return error.OutOfMemory;
                js.print("\"confirmation required: {s}. Ask the user, then call again with confirm=true\"", .{why}) catch return error.OutOfMemory;
                js.endObject() catch return error.OutOfMemory;
                all_ok = false;
                continue;
            };
            const o = host.engine.run(host.source, text);
            js.objectField("ok") catch return error.OutOfMemory;
            js.write(o.ok) catch return error.OutOfMemory;
            js.objectField("atoms") catch return error.OutOfMemory;
            js.write(o.count) catch return error.OutOfMemory;
            js.objectField(if (o.ok) "message" else "error") catch return error.OutOfMemory;
            js.write(o.message) catch return error.OutOfMemory;
            js.endObject() catch return error.OutOfMemory;
            if (!o.ok) all_ok = false;
        }
        js.endArray() catch return error.OutOfMemory;
        js.objectField("all_ok") catch return error.OutOfMemory;
        js.write(all_ok) catch return error.OutOfMemory;
        js.endObject() catch return error.OutOfMemory;
        return .{ .json = try aw.toOwnedSlice() };
    }
    if (std.mem.eql(u8, name, "get_scene")) {
        writeScene(&js, host) catch return error.OutOfMemory;
        return .{ .json = try aw.toOwnedSlice() };
    }
    if (std.mem.eql(u8, name, "query") or std.mem.eql(u8, name, "get_selection")) {
        const limit: usize = if (obj.get("limit")) |l| (if (l == .integer and l.integer > 0) @intCast(l.integer) else 200) else 200;
        const text: []const u8 = if (std.mem.eql(u8, name, "query")) (if (obj.get("spec")) |sp| (if (sp == .string) sp.string else "") else "") else "sel";
        if (text.len == 0) return errorResult(gpa, "missing 'spec'");
        const models = host.scene.models.items;
        var diag: spec.Diag = .{};
        const parsed = spec.parse(arena, text, &diag) catch |e| switch (e) {
            error.Syntax => {
                aw.deinit();
                const msg = try std.fmt.allocPrint(gpa, "{s} (at column {d})", .{ diag.msg, diag.pos + 1 });
                defer gpa.free(msg);
                return errorResult(gpa, msg);
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        if (parsed.root == null or parsed.consumed < std.mem.trimEnd(u8, text, " ").len) {
            aw.deinit();
            const bad = std.mem.trim(u8, text[parsed.consumed..], " ");
            const first = bad[0 .. std.mem.indexOfScalar(u8, bad, ' ') orelse bad.len];
            if (spec.suggestKeyword(first)) |sug| {
                const msg = try std.fmt.allocPrint(gpa, "unknown keyword '{s}' — did you mean '{s}'?", .{ first, sug });
                defer gpa.free(msg);
                return errorResult(gpa, msg);
            }
            const msg = try std.fmt.allocPrint(gpa, "not an atom specifier: '{s}'", .{bad});
            defer gpa.free(msg);
            return errorResult(gpa, msg);
        }
        const set = try spec.evaluate(arena, models, parsed);
        writeResidues(&js, models, set, limit) catch return error.OutOfMemory;
        return .{ .json = try aw.toOwnedSlice() };
    }
    if (std.mem.eql(u8, name, "capture_view")) {
        const w: u32 = if (obj.get("width")) |v| (if (v == .integer and v.integer > 0) @intCast(@min(v.integer, 4096)) else 800) else 800;
        const h: u32 = if (obj.get("height")) |v| (if (v == .integer and v.integer > 0) @intCast(@min(v.integer, 4096)) else 600) else 600;
        const cap = host.capture orelse return errorResult(gpa, "no GPU available for capture_view");
        const img = cap(host.capture_ctx, gpa, w, h) catch |e| {
            aw.deinit();
            const msg = try std.fmt.allocPrint(gpa, "capture failed: {s}", .{@errorName(e)});
            defer gpa.free(msg);
            return errorResult(gpa, msg);
        };
        defer gpa.free(img.rgba);
        const bytes = png.encode(gpa, img) catch return errorResult(gpa, "png encoding failed");
        errdefer gpa.free(bytes);
        const enc = std.base64.standard.Encoder;
        const b64 = try gpa.alloc(u8, enc.calcSize(bytes.len));
        defer gpa.free(b64);
        _ = enc.encode(b64, bytes);
        js.beginObject() catch return error.OutOfMemory;
        js.objectField("width") catch return error.OutOfMemory;
        js.write(img.width) catch return error.OutOfMemory;
        js.objectField("height") catch return error.OutOfMemory;
        js.write(img.height) catch return error.OutOfMemory;
        js.objectField("png_base64") catch return error.OutOfMemory;
        js.write(b64) catch return error.OutOfMemory;
        js.endObject() catch return error.OutOfMemory;
        return .{ .json = try aw.toOwnedSlice(), .image = bytes };
    }
    if (std.mem.eql(u8, name, "get_command_help")) {
        const cmd: ?[]const u8 = if (obj.get("command")) |c| (if (c == .string and c.string.len > 0) c.string else null) else null;
        var help: std.Io.Writer.Allocating = .init(gpa);
        defer help.deinit();
        host.engine.registry.help(&help.writer, cmd) catch return error.OutOfMemory;
        js.beginObject() catch return error.OutOfMemory;
        js.objectField("help") catch return error.OutOfMemory;
        js.write(help.written()) catch return error.OutOfMemory;
        js.endObject() catch return error.OutOfMemory;
        return .{ .json = try aw.toOwnedSlice() };
    }
    aw.deinit();
    const msg = try std.fmt.allocPrint(gpa, "unknown tool '{s}'", .{name});
    defer gpa.free(msg);
    return errorResult(gpa, msg);
}

fn errorResult(gpa: std.mem.Allocator, msg: []const u8) std.mem.Allocator.Error!Result {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    var js: std.json.Stringify = .{ .writer = &aw.writer };
    js.write(msg) catch return error.OutOfMemory;
    return .{ .json = try aw.toOwnedSlice(), .is_error = true };
}

/// Commands an LLM may only run after the user agreed (docs/SPEC.md §8).
fn irreversible(line: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, line, ';');
    while (it.next()) |stmt| {
        const t = std.mem.trim(u8, stmt, " \t");
        const name = t[0 .. std.mem.indexOfScalar(u8, t, ' ') orelse t.len];
        if (std.mem.eql(u8, name, "quit")) return "quit exits the application";
        if (std.mem.eql(u8, name, "close")) return "close discards open models (not undoable)";
        if (std.mem.eql(u8, name, "save")) return "save writes a file";
    }
    return null;
}

fn writeScene(js: *std.json.Stringify, host: Host) !void {
    const scene = host.scene;
    try js.beginObject();
    try js.objectField("models");
    try js.beginArray();
    for (scene.models.items, 0..) |m, mi| {
        try js.beginObject();
        try js.objectField("id");
        try js.print("\"#{d}\"", .{mi + 1});
        try js.objectField("name");
        try js.write(m.name);
        try js.objectField("atoms");
        try js.write(m.atomCount());
        try js.objectField("residues");
        try js.write(m.residues.len);
        try js.objectField("chains");
        try js.beginArray();
        for (m.chains) |ch| {
            var polymer: usize = 0;
            var ligands: usize = 0;
            var waters: usize = 0;
            var ions: usize = 0;
            for (m.residues[ch.residue_start .. ch.residue_start + ch.residue_count]) |r| {
                if (r.is_standard) polymer += 1 else if (structure.isWater(r.compId())) waters += 1 else if (r.atom_count == 1) ions += 1 else ligands += 1;
            }
            try js.beginObject();
            try js.objectField("id");
            try js.write(ch.name());
            try js.objectField("polymer_residues");
            try js.write(polymer);
            if (ligands > 0) {
                try js.objectField("ligand_residues");
                try js.write(ligands);
            }
            if (ions > 0) {
                try js.objectField("ions");
                try js.write(ions);
            }
            if (waters > 0) {
                try js.objectField("waters");
                try js.write(waters);
            }
            try js.endObject();
        }
        try js.endArray();
        // ligands by name
        try js.objectField("ligands");
        try js.beginArray();
        var listed: usize = 0;
        for (m.residues, 0..) |r, ri| {
            if (r.is_standard or structure.isWater(r.compId()) or r.atom_count == 1) continue;
            if (listed >= 50) break;
            listed += 1;
            var buf: [64]u8 = undefined;
            try js.write(spec.residueSpec(&buf, mi, m, ri));
        }
        try js.endArray();
        // representations in use
        var counts: [6]usize = @splat(0);
        var hidden: usize = 0;
        for (m.atom_repr) |r| {
            const bits: u8 = @bitCast(r);
            if (bits == 0) hidden += 1;
            inline for (0..6) |k| if (bits & (@as(u8, 1) << k) != 0) {
                counts[k] += 1;
            };
        }
        const names = [_][]const u8{ "spheres", "sticks", "lines", "ballstick", "cartoon", "surface" };
        try js.objectField("representations");
        try js.beginObject();
        for (names, 0..) |nm, k| if (counts[k] > 0) {
            try js.objectField(nm);
            try js.write(counts[k]);
        };
        if (hidden > 0) {
            try js.objectField("hidden");
            try js.write(hidden);
        }
        try js.endObject();
        try js.endObject();
    }
    try js.endArray();
    try js.objectField("selected_atoms");
    try js.write(scene.selectedCount());
    try js.objectField("view");
    try js.beginObject();
    try js.objectField("background");
    try js.print("\"#{x:0>2}{x:0>2}{x:0>2}\"", .{ scene.view.bg[0], scene.view.bg[1], scene.view.bg[2] });
    try js.objectField("projection");
    try js.write(if (scene.camera.ortho) "orthographic" else "perspective");
    try js.objectField("ambient_occlusion");
    try js.write(scene.view.ambient_occlusion);
    try js.objectField("outline");
    try js.write(scene.view.outline);
    try js.objectField("quality");
    try js.write(@tagName(scene.view.quality));
    try js.objectField("lighting");
    try js.write(@tagName(scene.view.lighting));
    try js.endObject();
    try js.endObject();
}

fn writeResidues(js: *std.json.Stringify, models: []const *structure.Structure, set: spec.Set, limit: usize) !void {
    try js.beginObject();
    try js.objectField("atoms");
    try js.write(set.count());
    try js.objectField("residue_count");
    try js.write(set.residueCount(models));
    try js.objectField("residues");
    try js.beginArray();
    var listed: usize = 0;
    var truncated = false;
    outer: for (models, 0..) |m, mi| {
        var last: ?u32 = null;
        var it = set.masks[mi].iterator(.{});
        while (it.next()) |i| {
            const ri = m.atom_residue[i];
            if (last != null and last.? == ri) continue;
            last = ri;
            if (listed >= limit) {
                truncated = true;
                break :outer;
            }
            listed += 1;
            const r = &m.residues[ri];
            var buf: [64]u8 = undefined;
            try js.beginObject();
            try js.objectField("spec");
            try js.write(spec.residueSpec(&buf, mi, m, ri));
            try js.objectField("name");
            try js.write(r.compId());
            try js.objectField("ss");
            try js.write(@tagName(r.ss));
            try js.endObject();
        }
    }
    try js.endArray();
    if (truncated) {
        try js.objectField("truncated");
        try js.write(true);
    }
    try js.endObject();
}

/// JSON array of tool definitions in MCP/Anthropic form (`input_schema`) or OpenAI form.
pub fn writeDefinitions(w: *std.Io.Writer, style: enum { anthropic, openai, mcp }) !void {
    try w.writeByte('[');
    for (all, 0..) |t, i| {
        if (i > 0) try w.writeByte(',');
        var js: std.json.Stringify = .{ .writer = w };
        switch (style) {
            .anthropic, .mcp => {
                try js.beginObject();
                try js.objectField("name");
                try js.write(t.name);
                try js.objectField("description");
                try js.write(t.description);
                try js.objectField(if (style == .mcp) "inputSchema" else "input_schema");
                try js.beginWriteRaw();
                try w.writeAll(t.schema);
                js.endWriteRaw();
                try js.endObject();
            },
            .openai => {
                try js.beginObject();
                try js.objectField("type");
                try js.write("function");
                try js.objectField("function");
                try js.beginObject();
                try js.objectField("name");
                try js.write(t.name);
                try js.objectField("description");
                try js.write(t.description);
                try js.objectField("parameters");
                try js.beginWriteRaw();
                try w.writeAll(t.schema);
                js.endWriteRaw();
                try js.endObject();
                try js.endObject();
            },
        }
    }
    try w.writeByte(']');
}

// ---------------------------------------------------------------- tests

const fixtures = @import("fixtures");
const pdb = @import("../io/pdb.zig");
const Settings = @import("../platform/settings.zig").Settings;

test "tools run against a headless engine" {
    const gpa = std.testing.allocator;
    var scene = Scene.init(gpa);
    defer scene.deinit();
    var settings = Settings.init(gpa, std.testing.io);
    defer settings.deinit();
    var engine = Engine.init(gpa, std.testing.io, &scene, &settings);
    defer engine.deinit();
    const s = try gpa.create(structure.Structure);
    s.* = structure.Structure.init(gpa);
    try pdb.parse(gpa, s, fixtures.crn_pdb);
    s.name = "1crn";
    _ = try scene.addModel(s);
    const host: Host = .{ .engine = &engine, .scene = &scene };

    var r = try call(host, gpa, "run_commands", "{\"commands\":[\"select :1-5\",\"color sel red\",\"colr x\"]}");
    defer r.deinit(gpa);
    try std.testing.expect(!r.is_error);
    try std.testing.expect(std.mem.indexOf(u8, r.json, "\"all_ok\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.json, "did you mean 'color'") != null);

    var q = try call(host, gpa, "query", "{\"spec\":\"helix\",\"limit\":3}");
    defer q.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, q.json, "\"truncated\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, q.json, "#1/A:7") != null);

    var bad = try call(host, gpa, "query", "{\"spec\":\"ligad\"}");
    defer bad.deinit(gpa);
    try std.testing.expect(bad.is_error);
    try std.testing.expect(std.mem.indexOf(u8, bad.json, "ligand") != null);

    var sc = try call(host, gpa, "get_scene", "");
    defer sc.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, sc.json, "\"name\":\"1crn\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sc.json, "\"selected_atoms\":") != null);

    var sel = try call(host, gpa, "get_selection", "{}");
    defer sel.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, sel.json, "\"residue_count\":5") != null);

    var guard = try call(host, gpa, "run_commands", "{\"commands\":[\"close\"]}");
    defer guard.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, guard.json, "confirmation required") != null);
    try std.testing.expectEqual(@as(usize, 1), scene.models.items.len);

    var help = try call(host, gpa, "get_command_help", "{\"command\":\"color\"}");
    defer help.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, help.json, "color [spec]") != null);

    var cap = try call(host, gpa, "capture_view", "{}");
    defer cap.deinit(gpa);
    try std.testing.expect(cap.is_error);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeDefinitions(&aw.writer, .mcp);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, aw.written(), .{});
    defer parsed.deinit();
    try std.testing.expectEqual(all.len, parsed.value.array.items.len);
}
