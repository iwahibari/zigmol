//! Tool definitions shared by the in-app chat and the MCP server (docs/SPEC.md §8).
//! One table holds name, description and JSON schema; `call` executes a tool
//! against the live scene. Calls must run on the main thread (see bridge.zig).
const std = @import("std");
const engine_mod = @import("../cmd/engine.zig");
const Engine = engine_mod.Engine;
const commands = @import("../cmd/commands.zig");
const elements = @import("../core/elements.zig");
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
    /// MCP annotations: a read-only tool never changes the scene or the disk; a destructive
    /// one can do something the user cannot undo (clients use these to decide what to auto-approve).
    read_only: bool = true,
    destructive: bool = false,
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
        .read_only = false,
        .destructive = true,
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
        .name = "render_to_file",
        .description = "Render the current view to a PNG file on disk at any size (use this for figures; capture_view is only for looking). The file is not overwritten unless `overwrite` is true. With `thumbnail` true a small copy of the written image is returned inline so you can check it without another call.",
        .schema =
        \\{"type":"object","properties":{"path":{"type":"string","description":"output file (.png, or .ppm)"},"thumbnail":{"type":"boolean","description":"also return a 400 px wide preview of the file"},"width":{"type":"integer","description":"pixels (default 1600)"},"height":{"type":"integer","description":"pixels (default: keeps the view's aspect)"},"transparent":{"type":"boolean","description":"transparent background"},"supersample":{"type":"integer","description":"1-4: render larger and downsample (default 2)"},"overwrite":{"type":"boolean","description":"replace an existing file"}},"required":["path"]}
        ,
        .read_only = false,
    },
    .{
        .name = "get_view",
        .description = "The camera (target, distance, rotation quaternion, field of view, projection) and the view settings, in the form set_view / the `camera` command accept, so a view can be saved and reproduced.",
        .schema = "{\"type\":\"object\",\"properties\":{}}",
    },
    .{
        .name = "set_view",
        .description = "Set the camera numerically (any subset of target, distance, rotation, fov, orthographic); runs the `camera` command so it is logged and undoable.",
        .schema =
        \\{"type":"object","properties":{"target":{"type":"array","items":{"type":"number"},"description":"[x, y, z] the point the camera looks at (Å)"},"distance":{"type":"number","description":"eye distance from the target (Å)"},"rotation":{"type":"array","items":{"type":"number"},"description":"[x, y, z, w] orientation quaternion"},"fov":{"type":"number","description":"vertical field of view in degrees"},"orthographic":{"type":"boolean"}}}
        ,
        .read_only = false,
    },
    .{
        .name = "get_measurements",
        .description = "Measurements drawn in the view (distances, angles, dihedrals, hydrogen bonds with their values) and the analysis tables (hbonds, contacts, superpose RMSD, SASA) as JSON rows.",
        .schema = "{\"type\":\"object\",\"properties\":{\"limit\":{\"type\":\"integer\",\"description\":\"maximum rows per table (default 500)\"}}}",
    },
    .{
        .name = "list_tabs",
        .description = "The open tabs (independent sessions): index, name, number of models and which one is active. Commands act on the active tab; `tab <n>` switches.",
        .schema = "{\"type\":\"object\",\"properties\":{}}",
    },
    .{
        .name = "describe_model",
        .description = "Chains of a model with their sequence (one-letter), secondary structure string (H helix, E strand, blank coil), residue numbering, ligands and ions; plus frames and B-factor range.",
        .schema = "{\"type\":\"object\",\"properties\":{\"model\":{\"type\":\"string\",\"description\":\"model id such as \\\"#1\\\" (default: the first model)\"}}}",
    },
    .{
        .name = "get_log",
        .description = "The commands run in the active tab so far, oldest first, from every source (gui = the person clicked or dragged, cmd = typed, chat/mcp = an agent, plugin), with success, atom count and whether a later undo reverted them. Call it to learn what the person did in the window before you act.",
        .schema = "{\"type\":\"object\",\"properties\":{\"limit\":{\"type\":\"integer\",\"description\":\"newest N entries (default 100)\"}}}",
    },
    .{
        .name = "export_script",
        .description = "The commands that rebuild the current scene as a script (successful, not undone commands in order, then the exact `camera` line). Save it as a .zmc file and replay with `open file.zmc` or `zigmol --headless --script file.zmc`; `save figure.zmc` writes the same text from inside zigmol.",
        .schema = "{\"type\":\"object\",\"properties\":{}}",
    },
    .{
        .name = "get_atoms",
        .description = "Atoms matched by a specifier with their chain, residue, name, element, coordinates (Å), B-factor and occupancy, so you can measure, pick the closest residue or place a camera numerically. Limited to `limit` atoms (default 500); use @CA to get one atom per residue.",
        .schema = "{\"type\":\"object\",\"properties\":{\"spec\":{\"type\":\"string\",\"description\":\"atom specifier, e.g. \\\"ligand\\\", \\\"/A:40-60@CA\\\"\"},\"limit\":{\"type\":\"integer\"}},\"required\":[\"spec\"]}",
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
    /// Write the view to an image file (render_to_file); null without a GPU.
    render_file: ?*const fn (ctx: ?*anyopaque, path: []const u8, w: u32, h: u32, transparent: bool, supersample: u32) anyerror!void = null,
    /// Append the tab list as JSON objects (list_tabs); null when there is one session only.
    tabs: ?*const fn (ctx: ?*anyopaque, js: *std.json.Stringify) anyerror!void = null,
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
        const set = switch (try parseSet(gpa, arena, models, text)) {
            .set => |st| st,
            .failure => |r| {
                aw.deinit();
                return r;
            },
        };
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
    if (std.mem.eql(u8, name, "render_to_file")) {
        const path_v = obj.get("path") orelse return errorResult(gpa, "missing 'path'");
        if (path_v != .string or path_v.string.len == 0 or path_v.string.len > 500) return errorResult(gpa, "'path' must be a file name");
        const path = path_v.string;
        const ext = std.fs.path.extension(path);
        if (!std.ascii.eqlIgnoreCase(ext, ".png") and !std.ascii.eqlIgnoreCase(ext, ".ppm")) return errorResult(gpa, "path must end in .png or .ppm");
        const w: u32 = if (obj.get("width")) |v| (if (v == .integer and v.integer > 0) @intCast(@min(v.integer, 16384)) else 1600) else 1600;
        const h: u32 = if (obj.get("height")) |v| (if (v == .integer and v.integer > 0) @intCast(@min(v.integer, 16384)) else 0) else 0;
        const transparent = if (obj.get("transparent")) |v| v == .bool and v.bool else false;
        const ss: u32 = if (obj.get("supersample")) |v| (if (v == .integer and v.integer > 0) @intCast(@min(v.integer, 4)) else 2) else 2;
        const overwrite = if (obj.get("overwrite")) |v| v == .bool and v.bool else false;
        const render = host.render_file orelse return errorResult(gpa, "no GPU available for render_to_file");
        if (!overwrite) {
            if (std.Io.Dir.cwd().access(host.engine.io, path, .{})) |_| {
                aw.deinit();
                const msg = try std.fmt.allocPrint(gpa, "'{s}' exists; ask the user, then call again with overwrite=true", .{path});
                defer gpa.free(msg);
                return errorResult(gpa, msg);
            } else |_| {}
        }
        render(host.capture_ctx, path, w, h, transparent, ss) catch |e| {
            aw.deinit();
            const msg = try std.fmt.allocPrint(gpa, "render failed: {s}", .{@errorName(e)});
            defer gpa.free(msg);
            return errorResult(gpa, msg);
        };
        js.beginObject() catch return error.OutOfMemory;
        js.objectField("path") catch return error.OutOfMemory;
        js.write(path) catch return error.OutOfMemory;
        js.objectField("width") catch return error.OutOfMemory;
        js.write(w) catch return error.OutOfMemory;
        if (h > 0) {
            js.objectField("height") catch return error.OutOfMemory;
            js.write(h) catch return error.OutOfMemory;
        }
        var thumb: ?[]u8 = null;
        if (obj.get("thumbnail")) |t| if (t == .bool and t.bool) if (host.capture) |cap| {
            // a quick preview at the same aspect, 400 px wide
            const th: u32 = if (h > 0) @max(1, 400 * h / w) else 300;
            if (cap(host.capture_ctx, gpa, 400, th)) |img| {
                defer gpa.free(img.rgba);
                if (png.encode(gpa, img)) |bytes| {
                    thumb = bytes;
                    const enc = std.base64.standard.Encoder;
                    const b64 = try gpa.alloc(u8, enc.calcSize(bytes.len));
                    defer gpa.free(b64);
                    _ = enc.encode(b64, bytes);
                    js.objectField("png_base64") catch return error.OutOfMemory;
                    js.write(b64) catch return error.OutOfMemory;
                } else |_| {}
            } else |_| {}
        };
        js.endObject() catch return error.OutOfMemory;
        return .{ .json = try aw.toOwnedSlice(), .image = thumb };
    }
    if (std.mem.eql(u8, name, "get_log")) {
        const limit: usize = if (obj.get("limit")) |l| (if (l == .integer and l.integer > 0) @intCast(l.integer) else 100) else 100;
        const items = host.engine.s.journal.items;
        const first = if (items.len > limit) items.len - limit else 0;
        js.beginObject() catch return error.OutOfMemory;
        js.objectField("total") catch return error.OutOfMemory;
        js.write(items.len) catch return error.OutOfMemory;
        js.objectField("entries") catch return error.OutOfMemory;
        js.beginArray() catch return error.OutOfMemory;
        for (items[first..]) |e| {
            js.beginObject() catch return error.OutOfMemory;
            js.objectField("source") catch return error.OutOfMemory;
            js.write(@tagName(e.source)) catch return error.OutOfMemory;
            js.objectField("command") catch return error.OutOfMemory;
            js.write(e.text) catch return error.OutOfMemory;
            js.objectField("ok") catch return error.OutOfMemory;
            js.write(e.ok) catch return error.OutOfMemory;
            if (e.count > 0) {
                js.objectField("count") catch return error.OutOfMemory;
                js.write(e.count) catch return error.OutOfMemory;
            }
            if (e.undone) {
                js.objectField("undone") catch return error.OutOfMemory;
                js.write(true) catch return error.OutOfMemory;
            }
            js.endObject() catch return error.OutOfMemory;
        }
        js.endArray() catch return error.OutOfMemory;
        js.endObject() catch return error.OutOfMemory;
        return .{ .json = try aw.toOwnedSlice() };
    }
    if (std.mem.eql(u8, name, "export_script")) {
        var text: std.Io.Writer.Allocating = .init(arena);
        var ctx: engine_mod.Context = .{ .engine = host.engine, .arena = arena, .source = host.source };
        const n = commands.writeScript(&ctx, &text.writer) catch return error.OutOfMemory;
        js.beginObject() catch return error.OutOfMemory;
        js.objectField("commands") catch return error.OutOfMemory;
        js.write(n) catch return error.OutOfMemory;
        js.objectField("script") catch return error.OutOfMemory;
        js.write(text.written()) catch return error.OutOfMemory;
        js.endObject() catch return error.OutOfMemory;
        return .{ .json = try aw.toOwnedSlice() };
    }
    if (std.mem.eql(u8, name, "get_atoms")) {
        const limit: usize = if (obj.get("limit")) |l| (if (l == .integer and l.integer > 0) @intCast(l.integer) else 500) else 500;
        const text: []const u8 = if (obj.get("spec")) |sp| (if (sp == .string) sp.string else "") else "";
        if (text.len == 0) return errorResult(gpa, "missing 'spec'");
        const models = host.scene.models.items;
        const set = switch (try parseSet(gpa, arena, models, text)) {
            .set => |st| st,
            .failure => |r| {
                aw.deinit();
                return r;
            },
        };
        writeAtoms(&js, models, set, limit) catch return error.OutOfMemory;
        return .{ .json = try aw.toOwnedSlice() };
    }
    if (std.mem.eql(u8, name, "get_view")) {
        writeView(&js, host) catch return error.OutOfMemory;
        return .{ .json = try aw.toOwnedSlice() };
    }
    if (std.mem.eql(u8, name, "set_view")) {
        var cmd: std.Io.Writer.Allocating = .init(arena);
        const cw = &cmd.writer;
        cw.writeAll("camera") catch return error.OutOfMemory;
        var any = false;
        if (obj.get("target")) |t| {
            if (t != .array or t.array.items.len != 3) return errorResult(gpa, "'target' must be [x, y, z]");
            cw.writeAll(" target") catch return error.OutOfMemory;
            for (t.array.items) |v| cw.print(" {d}", .{numberOf(v) orelse return errorResult(gpa, "'target' must hold numbers")}) catch return error.OutOfMemory;
            any = true;
        }
        if (obj.get("distance")) |d| {
            cw.print(" distance {d}", .{numberOf(d) orelse return errorResult(gpa, "'distance' must be a number")}) catch return error.OutOfMemory;
            any = true;
        }
        if (obj.get("rotation")) |r| {
            if (r != .array or r.array.items.len != 4) return errorResult(gpa, "'rotation' must be [x, y, z, w]");
            cw.writeAll(" rotation") catch return error.OutOfMemory;
            for (r.array.items) |v| cw.print(" {d}", .{numberOf(v) orelse return errorResult(gpa, "'rotation' must hold numbers")}) catch return error.OutOfMemory;
            any = true;
        }
        if (obj.get("fov")) |f| {
            cw.print(" fov {d}", .{numberOf(f) orelse return errorResult(gpa, "'fov' must be a number")}) catch return error.OutOfMemory;
            any = true;
        }
        if (obj.get("orthographic")) |o| {
            if (o != .bool) return errorResult(gpa, "'orthographic' must be true or false");
            cw.print("; set projection {s}", .{if (o.bool) "orthographic" else "perspective"}) catch return error.OutOfMemory;
            any = true;
        }
        if (!any) return errorResult(gpa, "nothing to set (target, distance, rotation, fov or orthographic)");
        const o = host.engine.run(host.source, cmd.written());
        if (!o.ok) {
            aw.deinit();
            return errorResult(gpa, o.message);
        }
        writeView(&js, host) catch return error.OutOfMemory;
        return .{ .json = try aw.toOwnedSlice() };
    }
    if (std.mem.eql(u8, name, "get_measurements")) {
        const limit: usize = if (obj.get("limit")) |l| (if (l == .integer and l.integer > 0) @intCast(l.integer) else 500) else 500;
        writeMeasurements(&js, host, limit) catch return error.OutOfMemory;
        return .{ .json = try aw.toOwnedSlice() };
    }
    if (std.mem.eql(u8, name, "list_tabs")) {
        js.beginObject() catch return error.OutOfMemory;
        js.objectField("tabs") catch return error.OutOfMemory;
        js.beginArray() catch return error.OutOfMemory;
        if (host.tabs) |tabs| {
            tabs(host.capture_ctx, &js) catch return error.OutOfMemory;
        } else {
            js.beginObject() catch return error.OutOfMemory;
            js.objectField("index") catch return error.OutOfMemory;
            js.write(1) catch return error.OutOfMemory;
            js.objectField("name") catch return error.OutOfMemory;
            js.write(if (host.scene.models.items.len > 0) host.scene.models.items[0].name else "untitled") catch return error.OutOfMemory;
            js.objectField("models") catch return error.OutOfMemory;
            js.write(host.scene.models.items.len) catch return error.OutOfMemory;
            js.objectField("active") catch return error.OutOfMemory;
            js.write(true) catch return error.OutOfMemory;
            js.endObject() catch return error.OutOfMemory;
        }
        js.endArray() catch return error.OutOfMemory;
        js.endObject() catch return error.OutOfMemory;
        return .{ .json = try aw.toOwnedSlice() };
    }
    if (std.mem.eql(u8, name, "describe_model")) {
        const models = host.scene.models.items;
        if (models.len == 0) return errorResult(gpa, "no model is open");
        var index: usize = 0;
        if (obj.get("model")) |mv| {
            const text: []const u8 = if (mv == .string) std.mem.trimStart(u8, mv.string, "#") else if (mv == .integer) "" else return errorResult(gpa, "'model' must be like \"#1\"");
            const n: usize = if (mv == .integer) @intCast(@max(mv.integer, 0)) else std.fmt.parseInt(usize, text, 10) catch return errorResult(gpa, "'model' must be like \"#1\"");
            if (n < 1 or n > models.len) {
                aw.deinit();
                const msg = try std.fmt.allocPrint(gpa, "no model #{d} ({d} open)", .{ n, models.len });
                defer gpa.free(msg);
                return errorResult(gpa, msg);
            }
            index = n - 1;
        }
        writeModel(&js, arena, index, models[index]) catch return error.OutOfMemory;
        return .{ .json = try aw.toOwnedSlice() };
    }
    if (std.mem.eql(u8, name, "get_command_help")) {
        const cmd: ?[]const u8 = if (obj.get("command")) |c| (if (c == .string and c.string.len > 0) c.string else null) else null;
        var help: std.Io.Writer.Allocating = .init(gpa);
        defer help.deinit();
        host.engine.help(&help.writer, cmd) catch return error.OutOfMemory;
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

/// Parse and evaluate an atom specifier for a tool; syntax problems come back as an error Result
/// (with the "did you mean" suggestion the command line gives).
fn parseSet(gpa: std.mem.Allocator, arena: std.mem.Allocator, models: []const *structure.Structure, text: []const u8) std.mem.Allocator.Error!union(enum) { set: spec.Set, failure: Result } {
    var diag: spec.Diag = .{};
    const parsed = spec.parse(arena, text, &diag) catch |e| switch (e) {
        error.Syntax => {
            const msg = try std.fmt.allocPrint(gpa, "{s} (at column {d})", .{ diag.msg, diag.pos + 1 });
            defer gpa.free(msg);
            return .{ .failure = try errorResult(gpa, msg) };
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    if (parsed.root == null or parsed.consumed < std.mem.trimEnd(u8, text, " ").len) {
        const bad = std.mem.trim(u8, text[parsed.consumed..], " ");
        const first = bad[0 .. std.mem.indexOfScalar(u8, bad, ' ') orelse bad.len];
        if (spec.suggestKeyword(first)) |sug| {
            const msg = try std.fmt.allocPrint(gpa, "unknown keyword '{s}' — did you mean '{s}'?", .{ first, sug });
            defer gpa.free(msg);
            return .{ .failure = try errorResult(gpa, msg) };
        }
        const msg = try std.fmt.allocPrint(gpa, "not an atom specifier: '{s}'", .{bad});
        defer gpa.free(msg);
        return .{ .failure = try errorResult(gpa, msg) };
    }
    return .{ .set = try spec.evaluate(arena, models, parsed) };
}

/// get_atoms: one object per atom with the fields an agent needs to reason numerically.
fn writeAtoms(js: *std.json.Stringify, models: []const *structure.Structure, set: spec.Set, limit: usize) !void {
    try js.beginObject();
    try js.objectField("atoms");
    try js.write(set.count());
    try js.objectField("listed");
    try js.beginArray();
    var listed: usize = 0;
    var truncated = false;
    outer: for (models, 0..) |m, mi| {
        const xyz = m.coords();
        var it = set.masks[mi].iterator(.{});
        while (it.next()) |i| {
            if (listed >= limit) {
                truncated = true;
                break :outer;
            }
            listed += 1;
            const r = m.residueOfAtom(i);
            var buf: [96]u8 = undefined;
            try js.beginObject();
            try js.objectField("spec");
            try js.write(spec.atomSpec(&buf, mi, m, i));
            try js.objectField("chain");
            try js.write(m.chainOfAtom(i).name());
            try js.objectField("residue");
            try js.write(r.compId());
            try js.objectField("seq");
            try js.write(r.seq);
            try js.objectField("name");
            try js.write(m.atomName(i));
            try js.objectField("element");
            try js.write(elements.info(m.atom_element[i]).symbol);
            try js.objectField("xyz");
            try js.write([3]f32{ xyz[3 * i], xyz[3 * i + 1], xyz[3 * i + 2] });
            try js.objectField("bfactor");
            try js.write(@as(f32, @floatCast(m.atom_bfactor[i])));
            try js.objectField("occupancy");
            try js.write(@as(f32, @floatCast(m.atom_occupancy[i])));
            if (m.atom_hetero[i]) {
                try js.objectField("hetero");
                try js.write(true);
            }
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

fn numberOf(v: std.json.Value) ?f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => null,
    };
}

fn writeView(js: *std.json.Stringify, host: Host) !void {
    const scene = host.scene;
    const cam = scene.camera;
    try js.beginObject();
    try js.objectField("target");
    try js.write([3]f32{ cam.target[0], cam.target[1], cam.target[2] });
    try js.objectField("distance");
    try js.write(cam.distance);
    try js.objectField("rotation");
    try js.write([4]f32{ cam.rot.x, cam.rot.y, cam.rot.z, cam.rot.w });
    try js.objectField("fov");
    try js.write(std.math.radiansToDegrees(cam.fov_y));
    try js.objectField("orthographic");
    try js.write(cam.ortho);
    try js.objectField("command");
    try js.print("\"camera target {d:.3} {d:.3} {d:.3} distance {d:.3} rotation {d:.5} {d:.5} {d:.5} {d:.5} fov {d:.2}\"", .{ cam.target[0], cam.target[1], cam.target[2], cam.distance, cam.rot.x, cam.rot.y, cam.rot.z, cam.rot.w, std.math.radiansToDegrees(cam.fov_y) });
    try js.objectField("background");
    try js.print("\"#{x:0>2}{x:0>2}{x:0>2}\"", .{ scene.view.bg[0], scene.view.bg[1], scene.view.bg[2] });
    try js.objectField("effects");
    try js.beginObject();
    try js.objectField("ao");
    try js.write(scene.view.ambient_occlusion);
    try js.objectField("outline");
    try js.write(scene.view.outline);
    try js.objectField("depthcue");
    try js.write(scene.view.depth_cue);
    try js.objectField("shadows");
    try js.write(scene.view.shadows);
    try js.endObject();
    try js.objectField("quality");
    try js.write(@tagName(scene.view.quality));
    try js.objectField("lighting");
    try js.write(@tagName(scene.view.lighting));
    try js.endObject();
}

fn writeMeasurements(js: *std.json.Stringify, host: Host, limit: usize) !void {
    const scene = host.scene;
    const models = scene.models.items;
    try js.beginObject();
    try js.objectField("measures");
    try js.beginArray();
    for (scene.measures.items) |m| {
        try js.beginObject();
        try js.objectField("kind");
        try js.write(@tagName(m.kind));
        try js.objectField("atoms");
        try js.beginArray();
        for (m.atoms[0..m.n]) |a| {
            if (a.model >= models.len) continue;
            var buf: [96]u8 = undefined;
            try js.write(spec.atomSpec(&buf, a.model, models[a.model], a.atom));
        }
        try js.endArray();
        try js.objectField("value");
        try js.write(m.value);
        try js.objectField("unit");
        try js.write(if (m.kind == .distance or m.kind == .hbond) "Å" else "°");
        try js.endObject();
    }
    try js.endArray();
    try js.objectField("tables");
    try js.beginArray();
    for (host.engine.s.pages.items) |page| {
        const r = page.results orelse continue;
        if (r.ncols == 0) continue;
        try js.beginObject();
        try js.objectField("kind");
        try js.write(@tagName(page.kind));
        try js.objectField("title");
        try js.write(r.title);
        try js.objectField("command");
        try js.write(r.command);
        try js.objectField("columns");
        try js.write(r.columns[0..r.ncols]);
        try js.objectField("rows");
        try js.beginArray();
        for (r.rows.items, 0..) |row, i| {
            if (i >= limit) break;
            try js.beginArray();
            for (row.cells[0..r.ncols]) |cell| try js.write(cell);
            try js.endArray();
        }
        try js.endArray();
        try js.objectField("row_count");
        try js.write(r.rows.items.len);
        try js.endObject();
    }
    try js.endArray();
    try js.endObject();
}

fn writeModel(js: *std.json.Stringify, arena: std.mem.Allocator, index: usize, m: *const structure.Structure) !void {
    try js.beginObject();
    try js.objectField("id");
    try js.print("\"#{d}\"", .{index + 1});
    try js.objectField("name");
    try js.write(m.name);
    if (m.source.len > 0) {
        try js.objectField("source");
        try js.write(m.source);
    }
    try js.objectField("atoms");
    try js.write(m.atomCount());
    try js.objectField("residues");
    try js.write(m.residues.len);
    try js.objectField("frames");
    try js.write(m.frameCount());
    if (m.atomCount() > 0) {
        var lo: f32 = std.math.inf(f32);
        var hi: f32 = -std.math.inf(f32);
        for (m.atom_bfactor) |b| {
            lo = @min(lo, @as(f32, @floatCast(b)));
            hi = @max(hi, @as(f32, @floatCast(b)));
        }
        try js.objectField("bfactor_range");
        try js.write([2]f32{ lo, hi });
    }
    try js.objectField("chains");
    try js.beginArray();
    for (m.chains) |ch| {
        const res = m.residues[ch.residue_start .. ch.residue_start + ch.residue_count];
        var seq: std.ArrayList(u8) = .empty;
        var ss: std.ArrayList(u8) = .empty;
        var first: ?i32 = null;
        var last: i32 = 0;
        var polymer: usize = 0;
        try js.beginObject();
        try js.objectField("id");
        try js.write(ch.name());
        try js.objectField("ligands");
        try js.beginArray();
        for (res, 0..) |r, k| {
            if (r.is_standard) {
                polymer += 1;
                if (first == null) first = r.seq;
                last = r.seq;
                try seq.append(arena, structure.oneLetter(r.compId()));
                try ss.append(arena, switch (r.ss_code) {
                    'H', 'G', 'I' => 'H',
                    'E', 'B' => 'E',
                    else => ' ',
                });
            } else if (!structure.isWater(r.compId())) {
                var buf: [64]u8 = undefined;
                try js.write(spec.residueSpec(&buf, index, m, ch.residue_start + k));
            }
        }
        try js.endArray();
        try js.objectField("polymer_residues");
        try js.write(polymer);
        if (first) |f| {
            try js.objectField("first");
            try js.write(f);
            try js.objectField("last");
            try js.write(last);
            try js.objectField("sequence");
            try js.write(seq.items);
            try js.objectField("secondary_structure");
            try js.write(ss.items);
        }
        try js.endObject();
    }
    try js.endArray();
    try js.endObject();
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
                if (style == .mcp) {
                    try js.objectField("annotations");
                    try js.beginObject();
                    try js.objectField("readOnlyHint");
                    try js.write(t.read_only);
                    try js.objectField("destructiveHint");
                    try js.write(t.destructive);
                    try js.objectField("openWorldHint");
                    try js.write(false);
                    try js.endObject();
                }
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
    var engine = try Engine.init(gpa, std.testing.io, &scene, &settings);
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

    var atoms = try call(host, gpa, "get_atoms", "{\"spec\":\":1@CA\"}");
    defer atoms.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, atoms.json, "\"spec\":\"#1/A:1@CA\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, atoms.json, "\"element\":\"C\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, atoms.json, "\"xyz\":[") != null);

    var lg = try call(host, gpa, "get_log", "{\"limit\":2}");
    defer lg.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, lg.json, "\"command\":\"colr x\",\"ok\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, lg.json, "\"source\":\"chat\"") != null);

    var ex = try call(host, gpa, "export_script", "{}");
    defer ex.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, ex.json, "select :1-5\\ncolor sel red\\ncamera target") != null);
    try std.testing.expect(std.mem.indexOf(u8, ex.json, "colr x") == null);

    var help = try call(host, gpa, "get_command_help", "{\"command\":\"color\"}");
    defer help.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, help.json, "color [spec]") != null);

    var cap = try call(host, gpa, "capture_view", "{}");
    defer cap.deinit(gpa);
    try std.testing.expect(cap.is_error);

    var view = try call(host, gpa, "set_view", "{\"distance\":42.5,\"rotation\":[0,1,0,0],\"orthographic\":true}");
    defer view.deinit(gpa);
    try std.testing.expect(!view.is_error);
    try std.testing.expect(std.mem.indexOf(u8, view.json, "\"distance\":42.5") != null);
    try std.testing.expect(std.mem.indexOf(u8, view.json, "\"orthographic\":true") != null);
    try std.testing.expectEqual(@as(f32, 42.5), scene.camera.distance);
    var gv = try call(host, gpa, "get_view", "");
    defer gv.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, gv.json, "\"command\":\"camera target") != null);
    var badv = try call(host, gpa, "set_view", "{\"target\":[1,2]}");
    defer badv.deinit(gpa);
    try std.testing.expect(badv.is_error);

    var meas = try call(host, gpa, "run_commands", "{\"commands\":[\"hbonds\",\"select :1@N; select add :5@O\",\"measure distance sel\"]}");
    defer meas.deinit(gpa);
    var gm = try call(host, gpa, "get_measurements", "{\"limit\":2}");
    defer gm.deinit(gpa);
    try std.testing.expect(!gm.is_error);
    try std.testing.expect(std.mem.indexOf(u8, gm.json, "\"kind\":\"distance\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, gm.json, "\"kind\":\"hbonds\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, gm.json, "\"row_count\":") != null);

    var dm = try call(host, gpa, "describe_model", "{\"model\":\"#1\"}");
    defer dm.deinit(gpa);
    try std.testing.expect(!dm.is_error);
    try std.testing.expect(std.mem.indexOf(u8, dm.json, "\"sequence\":\"TTCCPSIVARSNFNVCRLPGTPEAICATYTGCIIIPGATCPGDYAN\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, dm.json, "\"secondary_structure\":\"") != null);
    var dm2 = try call(host, gpa, "describe_model", "{\"model\":\"#7\"}");
    defer dm2.deinit(gpa);
    try std.testing.expect(dm2.is_error);

    var tabs = try call(host, gpa, "list_tabs", "");
    defer tabs.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, tabs.json, "\"active\":true") != null);

    var rf = try call(host, gpa, "render_to_file", "{\"path\":\"x.png\"}");
    defer rf.deinit(gpa);
    try std.testing.expect(rf.is_error);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try writeDefinitions(&aw.writer, .mcp);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, aw.written(), .{});
    defer parsed.deinit();
    try std.testing.expectEqual(all.len, parsed.value.array.items.len);
}
