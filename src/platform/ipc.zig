//! Local IPC between a running zigmol window and helper processes such as
//! `zigmol mcp` (docs/SPEC.md §8 経路B). A Unix-domain socket (also available on
//! Windows 10+) in a per-user directory; newline-delimited JSON:
//!   → {"id":1,"tool":"run_commands","args":{...}}
//!   ← {"id":1,"ok":true,"result":{...}}   or   {"id":1,"ok":false,"error":"..."}
//! Tool calls are executed on the main thread through agent/bridge.zig.
const std = @import("std");
const builtin = @import("builtin");
const log = @import("../log.zig");
const Bridge = @import("../agent/bridge.zig").Bridge;

pub const max_line = 8 << 20;

/// Socket path: $ZIGMOL_SOCKET, else $XDG_RUNTIME_DIR/zigmol.sock, else a private
/// per-user directory under the temp dir. The directory is created with mode 0700.
pub fn socketPath(buf: []u8, io: std.Io, env: *const std.process.Environ.Map) ![]const u8 {
    if (env.get("ZIGMOL_SOCKET")) |p| return std.fmt.bufPrint(buf, "{s}", .{p});
    if (builtin.os.tag != .windows) {
        if (env.get("XDG_RUNTIME_DIR")) |d| return std.fmt.bufPrint(buf, "{s}/zigmol.sock", .{d});
        const uid = if (builtin.os.tag == .linux) std.os.linux.getuid() else 0;
        var dir_buf: [256]u8 = undefined;
        const tmp = env.get("TMPDIR") orelse "/tmp";
        const dir = try std.fmt.bufPrint(&dir_buf, "{s}/zigmol-{d}", .{ tmp, uid });
        const cwd = std.Io.Dir.cwd();
        cwd.createDirPath(io, dir) catch {};
        if (cwd.openDir(io, dir, .{})) |d| {
            var dd = d;
            defer dd.close(io);
            dd.setPermissions(io, std.Io.File.Permissions.fromMode(0o700)) catch {};
        } else |_| {}
        return std.fmt.bufPrint(buf, "{s}/zigmol.sock", .{dir});
    }
    const tmp = env.get("TEMP") orelse env.get("TMP") orelse ".";
    const user = env.get("USERNAME") orelse "user";
    return std.fmt.bufPrint(buf, "{s}\\zigmol-{s}.sock", .{ tmp, user });
}

// ---------------------------------------------------------------- server (GUI side)

pub const Server = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    bridge: *Bridge,
    path: []u8,
    listener: std.Io.net.Server,
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    connections: std.atomic.Value(u32) = .init(0),
    served: std.atomic.Value(u32) = .init(0),
    /// Live connection threads (joined on stop so no thread outlives the server).
    conns: std.ArrayList(Conn) = .empty,
    conns_mutex: std.Io.Mutex = .init,

    const Conn = struct { thread: std.Thread, stream: std.Io.net.Stream, done: *std.atomic.Value(bool) };

    pub fn start(gpa: std.mem.Allocator, io: std.Io, bridge: *Bridge, path: []const u8) !*Server {
        const self = try gpa.create(Server);
        errdefer gpa.destroy(self);
        const owned = try gpa.dupe(u8, path);
        errdefer gpa.free(owned);
        // a stale socket file from a crashed instance would make listen fail
        std.Io.Dir.cwd().deleteFile(io, path) catch {};
        const addr = try std.Io.net.UnixAddress.init(path);
        const listener = try addr.listen(io, .{});
        self.* = .{ .gpa = gpa, .io = io, .bridge = bridge, .path = owned, .listener = listener };
        self.thread = try std.Thread.spawn(.{}, acceptLoop, .{self});
        log.info("mcp: listening on {s}", .{path});
        return self;
    }

    /// Phase 1 of shutdown: stop accepting and wake every connection thread. Returns at once;
    /// the caller keeps serving bridge requests until `connections` drops to 0, then calls `stop`.
    pub fn beginStop(self: *Server) void {
        if (self.stopping.swap(true, .release)) return;
        // shutdown wakes the blocked accept() on the other thread; close alone may not
        const st: std.Io.net.Stream = .{ .socket = self.listener.socket };
        st.shutdown(self.io, .both) catch {};
        self.conns_mutex.lockUncancelable(self.io);
        for (self.conns.items) |cn| if (!cn.done.load(.acquire)) {
            cn.stream.shutdown(self.io, .both) catch {};
        };
        self.conns_mutex.unlock(self.io);
    }

    /// Phase 2: join the threads and free everything (sockets are closed here, not by the threads).
    pub fn stop(self: *Server) void {
        self.beginStop();
        self.listener.socket.close(self.io);
        if (self.thread) |t| t.join();
        for (self.conns.items) |cn| {
            cn.thread.join();
            cn.stream.close(self.io);
            self.gpa.destroy(cn.done);
        }
        self.conns.deinit(self.gpa);
        std.Io.Dir.cwd().deleteFile(self.io, self.path) catch {};
        self.gpa.free(self.path);
        self.gpa.destroy(self);
    }

    fn acceptLoop(self: *Server) void {
        while (!self.stopping.load(.acquire)) {
            const stream = self.listener.accept(self.io) catch |e| {
                if (self.stopping.load(.acquire)) return;
                log.warn("mcp: accept failed: {s}", .{@errorName(e)});
                if (e == error.SocketNotListening) return;
                continue;
            };
            const done = self.gpa.create(std.atomic.Value(bool)) catch {
                stream.close(self.io);
                continue;
            };
            done.* = .init(false);
            const t = std.Thread.spawn(.{}, serve, .{ self, stream, done }) catch {
                stream.close(self.io);
                self.gpa.destroy(done);
                continue;
            };
            self.conns_mutex.lockUncancelable(self.io);
            // reap finished connections so the list stays short
            var i: usize = 0;
            while (i < self.conns.items.len) {
                if (self.conns.items[i].done.load(.acquire)) {
                    const cn = self.conns.swapRemove(i);
                    cn.thread.join();
                    cn.stream.close(self.io);
                    self.gpa.destroy(cn.done);
                } else i += 1;
            }
            self.conns.append(self.gpa, .{ .thread = t, .stream = stream, .done = done }) catch {};
            self.conns_mutex.unlock(self.io);
        }
    }

    fn serve(self: *Server, stream: std.Io.net.Stream, done: *std.atomic.Value(bool)) void {
        _ = self.connections.fetchAdd(1, .monotonic);
        defer _ = self.connections.fetchSub(1, .monotonic);
        defer done.store(true, .release);
        // the stream is closed by the server (reaping or stop), never here
        const rbuf = self.gpa.alloc(u8, max_line) catch return;
        defer self.gpa.free(rbuf);
        var wbuf: [64 * 1024]u8 = undefined;
        var reader = stream.reader(self.io, rbuf);
        var writer = stream.writer(self.io, &wbuf);
        while (!self.stopping.load(.acquire)) {
            const maybe = reader.interface.takeDelimiter('\n') catch |e| {
                log.warn("mcp: connection read failed: {s}", .{@errorName(e)});
                return;
            };
            const line = maybe orelse return;
            const response = self.handle(line) catch |e| blk: {
                break :blk std.fmt.allocPrint(self.gpa, "{{\"id\":null,\"ok\":false,\"error\":\"{s}\"}}", .{@errorName(e)}) catch return;
            };
            defer self.gpa.free(response);
            writer.interface.writeAll(response) catch return;
            writer.interface.writeByte('\n') catch return;
            writer.interface.flush() catch return;
            _ = self.served.fetchAdd(1, .monotonic);
        }
    }

    /// One request line → one response line (gpa-owned).
    fn handle(self: *Server, line: []const u8) ![]u8 {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const req = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch {
            return std.fmt.allocPrint(self.gpa, "{{\"id\":null,\"ok\":false,\"error\":\"invalid JSON\"}}", .{});
        };
        if (req != .object) return std.fmt.allocPrint(self.gpa, "{{\"id\":null,\"ok\":false,\"error\":\"request must be an object\"}}", .{});
        const id = req.object.get("id") orelse std.json.Value{ .null = {} };
        const tool = req.object.get("tool") orelse return std.fmt.allocPrint(self.gpa, "{{\"id\":{f},\"ok\":false,\"error\":\"missing tool\"}}", .{std.json.fmt(id, .{})});
        if (tool != .string) return std.fmt.allocPrint(self.gpa, "{{\"id\":{f},\"ok\":false,\"error\":\"tool must be a string\"}}", .{std.json.fmt(id, .{})});
        if (@import("../agent/tools.zig").find(tool.string) == null) return std.fmt.allocPrint(self.gpa, "{{\"id\":{f},\"ok\":false,\"error\":\"unknown tool\"}}", .{std.json.fmt(id, .{})});
        const args_text = if (req.object.get("args")) |a| try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(a, .{})}) else "{}";
        var result = try self.bridge.call(tool.string, args_text);
        defer result.deinit(self.gpa);
        if (result.is_error) return std.fmt.allocPrint(self.gpa, "{{\"id\":{f},\"ok\":false,\"error\":{s}}}", .{ std.json.fmt(id, .{}), result.json });
        return std.fmt.allocPrint(self.gpa, "{{\"id\":{f},\"ok\":true,\"result\":{s}}}", .{ std.json.fmt(id, .{}), result.json });
    }
};

// ---------------------------------------------------------------- client (helper processes)

pub const Response = struct {
    ok: bool,
    /// Result JSON text on success, the error message on failure (gpa-owned).
    text: []u8,

    pub fn deinit(r: *Response, gpa: std.mem.Allocator) void {
        gpa.free(r.text);
    }
};

/// One round trip to the running zigmol: connect, send, receive, close.
pub fn call(gpa: std.mem.Allocator, io: std.Io, path: []const u8, tool: []const u8, args_json: []const u8) !Response {
    const addr = try std.Io.net.UnixAddress.init(path);
    const stream = try addr.connect(io);
    defer stream.close(io);
    var wbuf: [64 * 1024]u8 = undefined;
    var writer = stream.writer(io, &wbuf);
    var js: std.json.Stringify = .{ .writer = &writer.interface };
    try js.beginObject();
    try js.objectField("id");
    try js.write(1);
    try js.objectField("tool");
    try js.write(tool);
    try js.objectField("args");
    try js.beginWriteRaw();
    try writer.interface.writeAll(if (std.mem.trim(u8, args_json, " \t\r\n").len == 0) "{}" else args_json);
    js.endWriteRaw();
    try js.endObject();
    try writer.interface.writeByte('\n');
    try writer.interface.flush();

    const rbuf = try gpa.alloc(u8, max_line);
    defer gpa.free(rbuf);
    var reader = stream.reader(io, rbuf);
    const line = (try reader.interface.takeDelimiter('\n')) orelse return error.EndOfStream;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const resp = try std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{});
    if (resp != .object) return error.BadResponse;
    const ok = if (resp.object.get("ok")) |o| o == .bool and o.bool else false;
    if (ok) {
        const result = resp.object.get("result") orelse return error.BadResponse;
        return .{ .ok = true, .text = try std.fmt.allocPrint(gpa, "{f}", .{std.json.fmt(result, .{})}) };
    }
    const err = resp.object.get("error") orelse std.json.Value{ .string = "unknown error" };
    return .{ .ok = false, .text = try gpa.dupe(u8, if (err == .string) err.string else "unknown error") };
}

// ---------------------------------------------------------------- tests

test "server and client round trip over a unix socket" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var scene = @import("../core/scene.zig").Scene.init(gpa);
    defer scene.deinit();
    var settings = @import("../platform/settings.zig").Settings.init(gpa, io);
    defer settings.deinit();
    var engine = try @import("../cmd/engine.zig").Engine.init(gpa, io, &scene, &settings);
    defer engine.deinit();
    var bridge = Bridge.init(gpa, io);
    defer bridge.deinit();

    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/zigmol-test-{d}.sock", .{std.os.linux.getpid()});
    const server = try Server.start(gpa, io, &bridge, path);
    defer server.stop();

    const Client = struct {
        fn run(p: []const u8, out: *?Response, done: *std.atomic.Value(bool)) void {
            out.* = call(std.testing.allocator, std.testing.io, p, "get_command_help", "{\"command\":\"color\"}") catch null;
            done.store(true, .release);
        }
    };
    var response: ?Response = null;
    var done = std.atomic.Value(bool).init(false);
    const t = try std.Thread.spawn(.{}, Client.run, .{ path, &response, &done });
    const host: @import("../agent/tools.zig").Host = .{ .engine = &engine, .scene = &scene };
    while (!done.load(.acquire)) {
        _ = bridge.drain(host);
        std.Thread.yield() catch {};
    }
    t.join();
    try std.testing.expect(response != null);
    defer response.?.deinit(gpa);
    try std.testing.expect(response.?.ok);
    try std.testing.expect(std.mem.indexOf(u8, response.?.text, "color [spec]") != null);
}
