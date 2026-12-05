//! `zigmol mcp`: a Model Context Protocol server on stdio (newline-delimited
//! JSON-RPC 2.0) that exposes the shared tools and relays every call to the
//! running zigmol window over the local socket (docs/SPEC.md §8 経路B).
const std = @import("std");
const tools = @import("tools.zig");
const guide = @import("guide.zig");
const ipc = @import("../platform/ipc.zig");
const build_options = @import("build_options");

pub const protocol_version = "2024-11-05";

/// Recipes offered as MCP prompts (Claude Code shows them as slash commands). Each expands
/// to one user message built from the arguments.
pub const Prompt = struct {
    name: []const u8,
    description: []const u8,
    args: []const Arg,
    /// `{name}` placeholders are replaced by the arguments.
    template: []const u8,
    pub const Arg = struct { name: []const u8, description: []const u8, required: bool = true };
};

pub const prompts = [_]Prompt{
    .{
        .name = "binding_site_figure",
        .description = "Figure of a ligand in its binding site: cartoon context, ligand and nearby residues as sticks, glow on the ligand, rendered to a PNG",
        .args = &.{ .{ .name = "structure", .description = "PDB id, af:ACC, pubchem:name or a file path" }, .{ .name = "ligand", .description = "specifier of the ligand (default: ligand)", .required = false }, .{ .name = "output", .description = "PNG path (default: site.png)", .required = false } },
        .template = "Open {structure} in zigmol and make a binding-site figure of {ligand}: `preset 2; hide solvent; color protein lightgray; color {ligand} byelement; label {ligand} residues; glow {ligand}; view {ligand}`. Check the framing with check_framing (fix with view / zoom / turn until most of the target is visible), look once with capture_view, then render_to_file to {output} at 1600 px wide, transparent background. Reply with what the figure shows.",
    },
    .{
        .name = "confidence_figure",
        .description = "AlphaFold model colored by pLDDT (or any structure by B-factor) with a legend",
        .args = &.{.{ .name = "structure", .description = "af:ACC (AlphaFold) or a PDB id / file" }},
        .template = "Open {structure} in zigmol, color it by confidence (`color plddt` for an AlphaFold model, else `color bfactor`), `set legend on; set lighting soft`, check it with capture_view and render it with render_to_file. Summarize which regions are low confidence (describe_model gives residue ranges).",
    },
    .{
        .name = "superposition",
        .description = "Superpose two structures (Cα RMSD) and color them apart",
        .args = &.{ .{ .name = "mobile", .description = "structure to move (PDB id or file)" }, .{ .name = "reference", .description = "structure to align onto" } },
        .template = "In zigmol open {reference} then {mobile}, run `align #2 #1`, color them `color #1 cornflowerblue; color #2 salmon`, `view`, capture the view, and report the RMSD and the number of aligned atoms from get_measurements.",
    },
    .{
        .name = "turntable_movie",
        .description = "A turntable movie (GIF or MP4) of a structure in the figure look",
        .args = &.{ .{ .name = "structure", .description = "PDB id, af:ACC or a file path" }, .{ .name = "output", .description = "movie path (.gif, .apng or .mp4)" } },
        .template = "Open {structure} in zigmol, style it (`preset 2; hide solvent`, chains by `color bychain`), then `movie {output} turntable frames 90 width 960`. Tell me where the file is and how long it took.",
    },
    .{
        .name = "flythrough_movie",
        .description = "A flythrough movie: a camera path that starts on the whole structure, turns and zooms onto a target, lingers, and pulls back",
        .args = &.{ .{ .name = "structure", .description = "PDB id, af:ACC or a file path" }, .{ .name = "target", .description = "specifier to fly to (default: ligand)", .required = false }, .{ .name = "output", .description = "movie path (.gif, .apng or .mp4; default: fly.mp4)", .required = false } },
        .template = "Open {structure} in zigmol, style it (`preset 2; hide solvent; color protein lightgray; color {target} byelement; glow {target}`), then build a camera path: `camera path clear; camera path view over 0; camera path turn y 180 view {target} zoom 1.3 over 4; camera path hold over 1; camera path turn y 60 view over 3`. Check it with `camera path list`, preview with `camera path play` if a window is open, render `movie {output} path fps 30 width 960` and tell me where the file is.",
    },
    .{
        .name = "explain_structure",
        .description = "A short explanation of a structure with figures: overview, chains, ligands and a binding site",
        .args = &.{.{ .name = "structure", .description = "PDB id or file path" }},
        .template = "Open {structure} in zigmol, call describe_model and get_scene, then produce three figures with render_to_file: (1) overview colored by chain with `set legend on` if a gradient is used, (2) secondary structure (`color rainbow` on one chain), (3) the main ligand's site (`preset 2; glow ligand; view ligand`, check_framing). Write a paragraph explaining the structure using what you saw.",
    },
};

/// Resources an MCP client can read without calling a tool: the live scene, the command log,
/// the replay script and the agent guide.
pub const Resource = struct { uri: []const u8, name: []const u8, description: []const u8, mime: []const u8, tool: ?[]const u8 };
pub const resources = [_]Resource{
    .{ .uri = "zigmol://scene", .name = "Scene", .description = "What is open (get_scene as JSON)", .mime = "application/json", .tool = "get_scene" },
    .{ .uri = "zigmol://log", .name = "Command log", .description = "Commands run in the active tab (get_log)", .mime = "application/json", .tool = "get_log" },
    .{ .uri = "zigmol://script", .name = "Replay script", .description = "The commands that rebuild the scene (export_script)", .mime = "application/json", .tool = "export_script" },
    .{ .uri = "zigmol://view", .name = "Camera", .description = "The camera and view settings (get_view)", .mime = "application/json", .tool = "get_view" },
    .{ .uri = "zigmol://guide", .name = "Agent guide", .description = "AGENTS.md: tools, specifiers, recipes", .mime = "text/markdown", .tool = null },
};

/// Progress notifications for long tool calls (movies): set by `handle` for the duration of a
/// call whose request carried `_meta.progressToken`; the app reports frames through `progress`.
var progress_token: ?[]const u8 = null;
var progress_writer: ?*std.Io.Writer = null;

/// Called by the app while rendering movie frames; a no-op outside an MCP call with a token.
pub fn progress(done: usize, total: usize) void {
    const tok = progress_token orelse return;
    const w = progress_writer orelse return;
    w.print("{{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{{\"progressToken\":{s},\"progress\":{d},\"total\":{d}}}}}\n", .{ tok, done, total }) catch return;
    w.flush() catch {};
}

/// How tool calls reach zigmol (the IPC client in production, a stub in tests).
pub const Caller = struct {
    ctx: ?*anyopaque,
    call: *const fn (ctx: ?*anyopaque, gpa: std.mem.Allocator, tool: []const u8, args_json: []const u8) anyerror!ipc.Response,
};

/// Handle one JSON-RPC line. Returns the response line (gpa-owned) or null for notifications.
pub fn handle(gpa: std.mem.Allocator, line: []const u8, caller: Caller) !?[]u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const msg = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch {
        return try rpcError(gpa, .{ .null = {} }, -32700, "parse error");
    };
    if (msg != .object) return try rpcError(gpa, .{ .null = {} }, -32600, "invalid request");
    const id = msg.object.get("id");
    const method_v = msg.object.get("method") orelse return try rpcError(gpa, id orelse .{ .null = {} }, -32600, "missing method");
    if (method_v != .string) return try rpcError(gpa, id orelse .{ .null = {} }, -32600, "method must be a string");
    const method = method_v.string;
    const params: std.json.Value = msg.object.get("params") orelse .{ .null = {} };

    if (std.mem.startsWith(u8, method, "notifications/")) return null;
    const rid = id orelse return null; // a request without id is a notification

    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.print("{{\"jsonrpc\":\"2.0\",\"id\":{f},\"result\":", .{std.json.fmt(rid, .{})});

    if (std.mem.eql(u8, method, "initialize")) {
        // `instructions` is the agent guide (AGENTS.md), so a client that never read the file
        // still learns the tools, specifiers and recipes
        var js: std.json.Stringify = .{ .writer = w };
        try js.beginObject();
        try js.objectField("protocolVersion");
        try js.write(protocol_version);
        try js.objectField("capabilities");
        try js.beginObject();
        try js.objectField("tools");
        try js.beginObject();
        try js.endObject();
        try js.objectField("prompts");
        try js.beginObject();
        try js.endObject();
        try js.objectField("resources");
        try js.beginObject();
        try js.endObject();
        try js.endObject();
        try js.objectField("serverInfo");
        try js.beginObject();
        try js.objectField("name");
        try js.write("zigmol");
        try js.objectField("version");
        try js.write(build_options.version);
        try js.endObject();
        try js.objectField("instructions");
        try js.write(guide.essentials);
        try js.endObject();
    } else if (std.mem.eql(u8, method, "ping")) {
        try w.writeAll("{}");
    } else if (std.mem.eql(u8, method, "tools/list")) {
        try w.writeAll("{\"tools\":");
        try tools.writeDefinitions(w, .mcp);
        try w.writeAll("}");
    } else if (std.mem.eql(u8, method, "tools/call")) {
        if (params != .object) {
            aw.deinit();
            return try rpcError(gpa, rid, -32602, "params must be an object");
        }
        const name_v = params.object.get("name") orelse {
            aw.deinit();
            return try rpcError(gpa, rid, -32602, "missing tool name");
        };
        if (name_v != .string or tools.find(name_v.string) == null) {
            aw.deinit();
            return try rpcError(gpa, rid, -32602, "unknown tool");
        }
        const args_text = if (params.object.get("arguments")) |a| try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(a, .{})}) else "{}";
        // progress notifications go out while the call runs (movies report their frames)
        if (params.object.get("_meta")) |meta| if (meta == .object) if (meta.object.get("progressToken")) |tok| {
            progress_token = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(tok, .{})});
        };
        defer progress_token = null;
        var resp = caller.call(caller.ctx, gpa, name_v.string, args_text) catch |e| {
            // zigmol is not running (or the socket is stale): report as a tool error, not a protocol error
            var js: std.json.Stringify = .{ .writer = w };
            try js.beginObject();
            try js.objectField("content");
            try js.beginArray();
            try js.beginObject();
            try js.objectField("type");
            try js.write("text");
            try js.objectField("text");
            try js.print("\"cannot reach zigmol ({s}). Start zigmol (the window must be open and agent.mcp_enabled true).\"", .{@errorName(e)});
            try js.endObject();
            try js.endArray();
            try js.objectField("isError");
            try js.write(true);
            try js.endObject();
            try w.writeAll("}");
            return try aw.toOwnedSlice();
        };
        defer resp.deinit(gpa);
        var js: std.json.Stringify = .{ .writer = w };
        try js.beginObject();
        try js.objectField("content");
        try js.beginArray();
        try js.beginObject();
        try js.objectField("type");
        try js.write("text");
        try js.objectField("text");
        try js.write(resp.text);
        try js.endObject();
        // capture_view (and render_to_file with thumbnail): attach the image so the model can look at it
        if (resp.ok and std.mem.indexOf(u8, resp.text, "\"png_base64\"") != null) {
            if (std.json.parseFromSliceLeaky(std.json.Value, arena, resp.text, .{})) |rv| {
                if (rv == .object) if (rv.object.get("png_base64")) |b64| if (b64 == .string) {
                    try js.beginObject();
                    try js.objectField("type");
                    try js.write("image");
                    try js.objectField("data");
                    try js.write(b64.string);
                    try js.objectField("mimeType");
                    try js.write("image/png");
                    try js.endObject();
                };
            } else |_| {}
        }
        try js.endArray();
        if (!resp.ok) {
            try js.objectField("isError");
            try js.write(true);
        }
        try js.endObject();
    } else if (std.mem.eql(u8, method, "prompts/list")) {
        var js: std.json.Stringify = .{ .writer = w };
        try js.beginObject();
        try js.objectField("prompts");
        try js.beginArray();
        for (prompts) |p| {
            try js.beginObject();
            try js.objectField("name");
            try js.write(p.name);
            try js.objectField("description");
            try js.write(p.description);
            try js.objectField("arguments");
            try js.beginArray();
            for (p.args) |a| {
                try js.beginObject();
                try js.objectField("name");
                try js.write(a.name);
                try js.objectField("description");
                try js.write(a.description);
                try js.objectField("required");
                try js.write(a.required);
                try js.endObject();
            }
            try js.endArray();
            try js.endObject();
        }
        try js.endArray();
        try js.endObject();
    } else if (std.mem.eql(u8, method, "prompts/get")) {
        const name_v = if (params == .object) params.object.get("name") else null;
        const p = blk: {
            if (name_v) |nv| if (nv == .string) for (&prompts) |*p| if (std.mem.eql(u8, p.name, nv.string)) break :blk p;
            aw.deinit();
            return try rpcError(gpa, rid, -32602, "unknown prompt");
        };
        const args_v = if (params == .object) params.object.get("arguments") else null;
        var text: std.Io.Writer.Allocating = .init(arena);
        var rest = p.template;
        while (std.mem.indexOfScalar(u8, rest, '{')) |open| {
            try text.writer.writeAll(rest[0..open]);
            const close = std.mem.indexOfScalarPos(u8, rest, open, '}') orelse break;
            const key = rest[open + 1 .. close];
            var value: ?[]const u8 = null;
            if (args_v) |av| if (av == .object) if (av.object.get(key)) |v| if (v == .string) {
                value = v.string;
            };
            if (value == null) for (p.args) |a| if (std.mem.eql(u8, a.name, key) and !a.required) {
                // defaults are spelled in the description as "(default: x)"
                const d = a.description;
                if (std.mem.indexOf(u8, d, "(default: ")) |i| value = d[i + 10 .. std.mem.indexOfScalarPos(u8, d, i, ')') orelse d.len];
            };
            try text.writer.writeAll(value orelse key);
            rest = rest[close + 1 ..];
        }
        try text.writer.writeAll(rest);
        var js: std.json.Stringify = .{ .writer = w };
        try js.beginObject();
        try js.objectField("description");
        try js.write(p.description);
        try js.objectField("messages");
        try js.beginArray();
        try js.beginObject();
        try js.objectField("role");
        try js.write("user");
        try js.objectField("content");
        try js.beginObject();
        try js.objectField("type");
        try js.write("text");
        try js.objectField("text");
        try js.write(text.written());
        try js.endObject();
        try js.endObject();
        try js.endArray();
        try js.endObject();
    } else if (std.mem.eql(u8, method, "resources/list")) {
        var js: std.json.Stringify = .{ .writer = w };
        try js.beginObject();
        try js.objectField("resources");
        try js.beginArray();
        for (resources) |r| {
            try js.beginObject();
            try js.objectField("uri");
            try js.write(r.uri);
            try js.objectField("name");
            try js.write(r.name);
            try js.objectField("description");
            try js.write(r.description);
            try js.objectField("mimeType");
            try js.write(r.mime);
            try js.endObject();
        }
        try js.endArray();
        try js.endObject();
    } else if (std.mem.eql(u8, method, "resources/read")) {
        const uri_v = if (params == .object) params.object.get("uri") else null;
        const r = blk: {
            if (uri_v) |uv| if (uv == .string) for (&resources) |*r| if (std.mem.eql(u8, r.uri, uv.string)) break :blk r;
            aw.deinit();
            return try rpcError(gpa, rid, -32002, "unknown resource");
        };
        var text: []const u8 = guide.full;
        var owned: ?ipc.Response = null;
        defer if (owned) |*o| o.deinit(gpa);
        if (r.tool) |tool| {
            owned = caller.call(caller.ctx, gpa, tool, "{}") catch |e| {
                aw.deinit();
                return try rpcError(gpa, rid, -32603, @errorName(e));
            };
            text = owned.?.text;
        }
        var js: std.json.Stringify = .{ .writer = w };
        try js.beginObject();
        try js.objectField("contents");
        try js.beginArray();
        try js.beginObject();
        try js.objectField("uri");
        try js.write(r.uri);
        try js.objectField("mimeType");
        try js.write(r.mime);
        try js.objectField("text");
        try js.write(text);
        try js.endObject();
        try js.endArray();
        try js.endObject();
    } else {
        aw.deinit();
        return try rpcError(gpa, rid, -32601, "method not found");
    }
    try w.writeAll("}");
    return try aw.toOwnedSlice();
}

fn rpcError(gpa: std.mem.Allocator, id: std.json.Value, code: i32, message: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"error\":{{\"code\":{d},\"message\":\"{s}\"}}}}", .{ std.json.fmt(id, .{}), code, message });
}

const IpcCtx = struct { path: []const u8, io: std.Io };

fn ipcCall(ctx: ?*anyopaque, gpa: std.mem.Allocator, tool: []const u8, args_json: []const u8) anyerror!ipc.Response {
    const c: *IpcCtx = @ptrCast(@alignCast(ctx));
    return ipc.call(gpa, c.io, c.path, tool, args_json);
}

/// Run the stdio server until stdin closes, relaying calls to the running window.
pub fn serve(gpa: std.mem.Allocator, io: std.Io, socket_path: []const u8) !void {
    var ctx: IpcCtx = .{ .path = socket_path, .io = io };
    try serveWith(gpa, io, .{ .ctx = &ctx, .call = ipcCall });
}

/// True when a zigmol window is listening on `socket_path` (so `zigmol mcp` can relay to it).
pub fn windowListening(io: std.Io, socket_path: []const u8) bool {
    const addr = std.Io.net.UnixAddress.init(socket_path) catch return false;
    const stream = addr.connect(io) catch return false;
    stream.close(io);
    return true;
}

/// Run the stdio server until stdin closes with any caller (IPC relay, or the
/// in-process headless app).
pub fn serveWith(gpa: std.mem.Allocator, io: std.Io, caller: Caller) !void {
    const rbuf = try gpa.alloc(u8, ipc.max_line);
    defer gpa.free(rbuf);
    // stdio are pipes: streaming mode (plain read/write), not positional pread/pwrite
    var stdin = std.Io.File.stdin().readerStreaming(io, rbuf);
    var wbuf: [64 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &wbuf);
    progress_writer = &stdout.interface;
    defer progress_writer = null;
    while (true) {
        const line = (try stdin.interface.takeDelimiter('\n')) orelse return;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        const response = (try handle(gpa, trimmed, caller)) orelse continue;
        defer gpa.free(response);
        try stdout.interface.writeAll(response);
        try stdout.interface.writeByte('\n');
        try stdout.interface.flush();
    }
}

// ---------------------------------------------------------------- tests

fn stubCall(_: ?*anyopaque, gpa: std.mem.Allocator, tool: []const u8, args_json: []const u8) anyerror!ipc.Response {
    if (std.mem.eql(u8, tool, "capture_view")) return .{ .ok = true, .text = try gpa.dupe(u8, "{\"width\":2,\"height\":1,\"png_base64\":\"AAAA\"}") };
    return .{ .ok = true, .text = try std.fmt.allocPrint(gpa, "{{\"echo\":{s}}}", .{args_json}) };
}

fn failingCall(_: ?*anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8) anyerror!ipc.Response {
    return error.ConnectionRefused;
}

test "mcp handshake, tool listing and calls" {
    const gpa = std.testing.allocator;
    const caller: Caller = .{ .ctx = null, .call = stubCall };
    const init = (try handle(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2024-11-05\"}}", caller)).?;
    defer gpa.free(init);
    try std.testing.expect(std.mem.indexOf(u8, init, "\"serverInfo\":{\"name\":\"zigmol\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, init, "\"instructions\":\"## Tools") != null);
    try std.testing.expect((try handle(gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}", caller)) == null);

    const list = (try handle(gpa, "{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"method\":\"tools/list\"}", caller)).?;
    defer gpa.free(list);
    try std.testing.expect(std.mem.indexOf(u8, list, "\"id\":\"a\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, list, "\"name\":\"run_commands\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, list, "inputSchema") != null);
    try std.testing.expect(std.mem.indexOf(u8, list, "\"readOnlyHint\":false,\"destructiveHint\":true") != null);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, list, .{});
    defer parsed.deinit();

    const call_line = (try handle(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"run_commands\",\"arguments\":{\"commands\":[\"color red\"]}}}", caller)).?;
    defer gpa.free(call_line);
    try std.testing.expect(std.mem.indexOf(u8, call_line, "\\\"echo\\\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, call_line, "isError") == null);

    const cap = (try handle(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"capture_view\",\"arguments\":{}}}", caller)).?;
    defer gpa.free(cap);
    try std.testing.expect(std.mem.indexOf(u8, cap, "\"type\":\"image\"") != null);

    const unknown = (try handle(gpa, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"nope\"}}", caller)).?;
    defer gpa.free(unknown);
    try std.testing.expect(std.mem.indexOf(u8, unknown, "-32602") != null);

    const down = (try handle(gpa, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"get_scene\"}}", .{ .ctx = null, .call = failingCall })).?;
    defer gpa.free(down);
    try std.testing.expect(std.mem.indexOf(u8, down, "cannot reach zigmol") != null);
    try std.testing.expect(std.mem.indexOf(u8, down, "\"isError\":true") != null);

    const pl = (try handle(gpa, "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"prompts/list\"}", caller)).?;
    defer gpa.free(pl);
    try std.testing.expect(std.mem.indexOf(u8, pl, "\"name\":\"binding_site_figure\"") != null);
    const pg = (try handle(gpa, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"prompts/get\",\"params\":{\"name\":\"binding_site_figure\",\"arguments\":{\"structure\":\"4hhb\"}}}", caller)).?;
    defer gpa.free(pg);
    try std.testing.expect(std.mem.indexOf(u8, pg, "Open 4hhb in zigmol") != null);
    try std.testing.expect(std.mem.indexOf(u8, pg, "glow ligand") != null); // default filled in
    try std.testing.expect(std.mem.indexOf(u8, pg, "to site.png") != null);
    const rl = (try handle(gpa, "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"resources/list\"}", caller)).?;
    defer gpa.free(rl);
    try std.testing.expect(std.mem.indexOf(u8, rl, "zigmol://scene") != null);
    const rr = (try handle(gpa, "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"resources/read\",\"params\":{\"uri\":\"zigmol://guide\"}}", caller)).?;
    defer gpa.free(rr);
    try std.testing.expect(std.mem.indexOf(u8, rr, "text/markdown") != null and std.mem.indexOf(u8, rr, "# zigmol for AI agents") != null);
    const rs = (try handle(gpa, "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"resources/read\",\"params\":{\"uri\":\"zigmol://scene\"}}", caller)).?;
    defer gpa.free(rs);
    try std.testing.expect(std.mem.indexOf(u8, rs, "\\\"echo\\\"") != null);

    const bad = (try handle(gpa, "not json", caller)).?;
    defer gpa.free(bad);
    try std.testing.expect(std.mem.indexOf(u8, bad, "-32700") != null);
}
