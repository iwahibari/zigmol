//! Chat through the Claude Code CLI (docs/SPEC.md §8, route "chatタブが裏でClaude Codeを
//! 非対話モードで起動"): the user's Claude subscription login is the CLI's own
//! OAuth login (`claude auth login`), zigmol never sees a token. A turn runs
//! `claude -p … --output-format stream-json` with zigmol's MCP server as the
//! only tool set; the CLI connects back to this window over the IPC socket.
const std = @import("std");

pub const Status = struct {
    logged_in: bool = false,
    email_buf: [128]u8 = @splat(0),
    email_len: usize = 0,
    /// Error text when the CLI could not be run (static).
    problem: []const u8 = "",

    pub fn email(s: *const Status) []const u8 {
        return s.email_buf[0..s.email_len];
    }
};

/// `claude auth status` → login state (blocks for the CLI's startup, ~0.5 s).
pub fn status(gpa: std.mem.Allocator, io: std.Io, cmd: []const u8) Status {
    const res = std.process.run(gpa, io, .{ .argv = &.{ cmd, "auth", "status" }, .stdout_limit = .limited(16 * 1024), .stderr_limit = .limited(4096) }) catch |e| {
        return .{ .problem = switch (e) {
            error.FileNotFound => "Claude Code CLI not found (install it, or set agent.claude_command)",
            else => "could not run the Claude Code CLI",
        } };
    };
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    return parseStatus(gpa, res.stdout);
}

pub fn parseStatus(gpa: std.mem.Allocator, json: []const u8) Status {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), json, .{}) catch return .{ .problem = "unexpected output from `claude auth status`" };
    if (root != .object) return .{ .problem = "unexpected output from `claude auth status`" };
    var st: Status = .{};
    if (root.object.get("loggedIn")) |v| st.logged_in = v == .bool and v.bool;
    if (root.object.get("email")) |v| if (v == .string) {
        st.email_len = @min(v.string.len, st.email_buf.len);
        @memcpy(st.email_buf[0..st.email_len], v.string[0..st.email_len]);
    };
    return st;
}

/// `claude auth logout`.
pub fn logout(gpa: std.mem.Allocator, io: std.Io, cmd: []const u8) void {
    const res = std.process.run(gpa, io, .{ .argv = &.{ cmd, "auth", "logout" }, .stdout_limit = .limited(16 * 1024), .stderr_limit = .limited(4096) }) catch return;
    gpa.free(res.stdout);
    gpa.free(res.stderr);
}

/// Streaming callbacks for one turn (all run on the chat worker thread).
pub const Sink = struct {
    ctx: ?*anyopaque,
    on_text: *const fn (ctx: ?*anyopaque, delta: []const u8) void,
    on_tool_use: *const fn (ctx: ?*anyopaque, name: []const u8, input_json: []const u8) void,
    on_tool_result: *const fn (ctx: ?*anyopaque, text: []const u8, is_error: bool) void,
    cancelled: *const fn (ctx: ?*anyopaque) bool,
};

pub const TurnOptions = struct {
    cmd: []const u8,
    prompt: []const u8,
    system_prompt: []const u8,
    /// Session id of the previous turn (conversation continues), or null.
    resume_id: ?[]const u8,
    /// Inline MCP config JSON (zigmol's own server).
    mcp_config: []const u8,
    /// Model name for `--model` ("" = the CLI's default).
    model: []const u8,
};

pub const TurnResult = struct {
    /// gpa-owned session id from the init event (null when the CLI printed none).
    session_id: ?[]u8 = null,
    is_error: bool = false,
    error_buf: [512]u8 = @splat(0),
    cancelled: bool = false,

    pub fn errorText(r: *const TurnResult) []const u8 {
        return std.mem.sliceTo(&r.error_buf, 0);
    }
};

pub fn runTurn(gpa: std.mem.Allocator, io: std.Io, opts: TurnOptions, sink: Sink) !TurnResult {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{
        opts.cmd,                 "-p",                         "--output-format",    "stream-json",
        "--verbose",              "--include-partial-messages", "--mcp-config",       opts.mcp_config,
        "--strict-mcp-config",    "--allowedTools",             "mcp__zigmol__*",     "--tools",
        "",                       "--permission-mode",          "dontAsk",            "--append-system-prompt",
        opts.system_prompt,
    });
    if (opts.resume_id) |id| try argv.appendSlice(gpa, &.{ "--resume", id });
    if (opts.model.len > 0) try argv.appendSlice(gpa, &.{ "--model", opts.model });
    try argv.appendSlice(gpa, &.{ "--", opts.prompt });
    var child = try std.process.spawn(io, .{ .argv = argv.items, .stdin = .ignore, .stdout = .pipe, .stderr = .ignore });
    var result: TurnResult = .{};
    var parser: EventParser = .{ .gpa = gpa, .sink = sink, .result = &result };
    defer parser.deinit();
    const rbuf = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(rbuf);
    var reader = child.stdout.?.readerStreaming(io, rbuf);
    while (true) {
        if (sink.cancelled(sink.ctx)) {
            child.kill(io);
            result.cancelled = true;
            return result;
        }
        const line = reader.interface.takeDelimiter('\n') catch |e| switch (e) {
            error.StreamTooLong => {
                _ = std.fmt.bufPrint(&result.error_buf, "Claude Code printed a line over 1 MB", .{}) catch {};
                result.is_error = true;
                child.kill(io);
                return result;
            },
            else => break,
        } orelse break;
        parser.feed(line);
    }
    const term = child.wait(io) catch |e| {
        if (!result.is_error) {
            _ = std.fmt.bufPrint(&result.error_buf, "Claude Code exited abnormally: {s}", .{@errorName(e)}) catch {};
            result.is_error = true;
        }
        return result;
    };
    if (!term.success() and !result.is_error) {
        _ = std.fmt.bufPrint(&result.error_buf, "Claude Code exited with {f} (not logged in? run `claude auth login` in the terminal tab)", .{term}) catch {};
        result.is_error = true;
    }
    return result;
}

/// Parses the CLI's stream-json lines and forwards them to the sink.
pub const EventParser = struct {
    gpa: std.mem.Allocator,
    sink: Sink,
    result: *TurnResult,
    /// Text already shown via partial deltas (so the final assistant message is not repeated).
    streamed_text: usize = 0,

    pub fn deinit(_: *EventParser) void {}

    pub fn feed(p: *EventParser, line: []const u8) void {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0 or trimmed[0] != '{') return;
        var arena_state = std.heap.ArenaAllocator.init(p.gpa);
        defer arena_state.deinit();
        const root = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), trimmed, .{}) catch return;
        if (root != .object) return;
        const kind = str(root.object.get("type")) orelse return;
        if (std.mem.eql(u8, kind, "system")) {
            if (str(root.object.get("session_id"))) |sid| {
                if (p.result.session_id == null) p.result.session_id = p.gpa.dupe(u8, sid) catch null;
            }
        } else if (std.mem.eql(u8, kind, "stream_event")) {
            const ev = root.object.get("event") orelse return;
            if (ev != .object) return;
            const et = str(ev.object.get("type")) orelse return;
            if (std.mem.eql(u8, et, "content_block_delta")) {
                const delta = ev.object.get("delta") orelse return;
                if (delta != .object) return;
                if (str(delta.object.get("text"))) |t| {
                    p.sink.on_text(p.sink.ctx, t);
                    p.streamed_text += t.len;
                }
            } else if (std.mem.eql(u8, et, "message_start")) {
                p.streamed_text = 0;
            }
        } else if (std.mem.eql(u8, kind, "assistant")) {
            const msg = root.object.get("message") orelse return;
            if (msg != .object) return;
            const content = msg.object.get("content") orelse return;
            if (content != .array) return;
            for (content.array.items) |block| {
                if (block != .object) continue;
                const bt = str(block.object.get("type")) orelse continue;
                if (std.mem.eql(u8, bt, "text")) {
                    // without partial messages the text arrives only here
                    const t = str(block.object.get("text")) orelse continue;
                    if (p.streamed_text == 0) p.sink.on_text(p.sink.ctx, t);
                    p.streamed_text = 0;
                } else if (std.mem.eql(u8, bt, "tool_use")) {
                    const name = str(block.object.get("name")) orelse "tool";
                    var aw: std.Io.Writer.Allocating = .init(arena_state.allocator());
                    if (block.object.get("input")) |input| aw.writer.print("{f}", .{std.json.fmt(input, .{})}) catch {};
                    p.sink.on_tool_use(p.sink.ctx, name, aw.written());
                }
            }
        } else if (std.mem.eql(u8, kind, "user")) {
            const msg = root.object.get("message") orelse return;
            if (msg != .object) return;
            const content = msg.object.get("content") orelse return;
            if (content != .array) return;
            for (content.array.items) |block| {
                if (block != .object) continue;
                const bt = str(block.object.get("type")) orelse continue;
                if (!std.mem.eql(u8, bt, "tool_result")) continue;
                const is_error = if (block.object.get("is_error")) |v| v == .bool and v.bool else false;
                const c = block.object.get("content") orelse continue;
                if (c == .string) {
                    p.sink.on_tool_result(p.sink.ctx, c.string, is_error);
                } else if (c == .array) {
                    for (c.array.items) |part| if (part == .object) if (str(part.object.get("text"))) |t| p.sink.on_tool_result(p.sink.ctx, t, is_error);
                }
            }
        } else if (std.mem.eql(u8, kind, "result")) {
            if (str(root.object.get("session_id"))) |sid| if (p.result.session_id == null) {
                p.result.session_id = p.gpa.dupe(u8, sid) catch null;
            };
            const is_error = if (root.object.get("is_error")) |v| v == .bool and v.bool else false;
            if (is_error) {
                p.result.is_error = true;
                const text = str(root.object.get("result")) orelse "Claude Code reported an error";
                _ = std.fmt.bufPrint(&p.result.error_buf, "{s}", .{text[0..@min(text.len, p.result.error_buf.len - 1)]}) catch {};
            }
        }
    }

    fn str(v: ?std.json.Value) ?[]const u8 {
        const val = v orelse return null;
        return if (val == .string) val.string else null;
    }
};

test "stream-json events reach the sink" {
    const gpa = std.testing.allocator;
    const Collected = struct {
        text: std.ArrayList(u8) = .empty,
        tools: std.ArrayList(u8) = .empty,
        results: usize = 0,
        fn onText(ctx: ?*anyopaque, d: []const u8) void {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            c.text.appendSlice(std.testing.allocator, d) catch {};
        }
        fn onTool(ctx: ?*anyopaque, name: []const u8, input: []const u8) void {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            c.tools.appendSlice(std.testing.allocator, name) catch {};
            c.tools.appendSlice(std.testing.allocator, input) catch {};
        }
        fn onResult(ctx: ?*anyopaque, _: []const u8, _: bool) void {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            c.results += 1;
        }
        fn cancelled(_: ?*anyopaque) bool {
            return false;
        }
    };
    var col: Collected = .{};
    defer col.text.deinit(gpa);
    defer col.tools.deinit(gpa);
    var result: TurnResult = .{};
    defer if (result.session_id) |s| gpa.free(s);
    var p: EventParser = .{ .gpa = gpa, .sink = .{ .ctx = &col, .on_text = Collected.onText, .on_tool_use = Collected.onTool, .on_tool_result = Collected.onResult, .cancelled = Collected.cancelled }, .result = &result };
    p.feed("{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"abc-123\"}");
    p.feed("{\"type\":\"stream_event\",\"event\":{\"type\":\"message_start\"}}");
    p.feed("{\"type\":\"stream_event\",\"event\":{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"Hel\"}}}");
    p.feed("{\"type\":\"stream_event\",\"event\":{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"lo\"}}}");
    // the full assistant message repeats the streamed text: it must not be shown twice
    p.feed("{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"Hello\"},{\"type\":\"tool_use\",\"name\":\"mcp__zigmol__run_commands\",\"input\":{\"commands\":[\"color red\"]}}]}}");
    p.feed("{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"tool_result\",\"content\":[{\"type\":\"text\",\"text\":\"ok\"}],\"is_error\":false}]}}");
    p.feed("{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"Hello\",\"session_id\":\"abc-123\"}");
    try std.testing.expectEqualStrings("Hello", col.text.items);
    try std.testing.expect(std.mem.indexOf(u8, col.tools.items, "run_commands") != null and std.mem.indexOf(u8, col.tools.items, "color red") != null);
    try std.testing.expectEqual(@as(usize, 1), col.results);
    try std.testing.expectEqualStrings("abc-123", result.session_id.?);
    try std.testing.expect(!result.is_error);
    const st = parseStatus(gpa, "{\"loggedIn\": true, \"email\": \"a@b.c\"}");
    try std.testing.expect(st.logged_in);
    try std.testing.expectEqualStrings("a@b.c", st.email());
}
