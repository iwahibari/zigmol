//! `zigmol mcp`: a Model Context Protocol server on stdio (newline-delimited
//! JSON-RPC 2.0) that exposes the shared tools and relays every call to the
//! running zigmol window over the local socket (docs/SPEC.md §8 経路B).
const std = @import("std");
const tools = @import("tools.zig");
const guide = @import("guide.zig");
const ipc = @import("../platform/ipc.zig");
const build_options = @import("build_options");

pub const protocol_version = "2024-11-05";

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

    const bad = (try handle(gpa, "not json", caller)).?;
    defer gpa.free(bad);
    try std.testing.expect(std.mem.indexOf(u8, bad, "-32700") != null);
}
