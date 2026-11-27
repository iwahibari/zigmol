//! LLM API client for the chat tab (docs/SPEC.md §8 経路A): streaming requests
//! to the Anthropic Messages API or an OpenAI-compatible chat/completions
//! endpoint, with tool calling. The conversation is kept provider-neutral
//! (`Message`) and serialized per provider when a request is built.
const std = @import("std");
const tools = @import("tools.zig");

pub const Provider = enum {
    anthropic,
    openai,
    /// GitHub Copilot: OpenAI-compatible endpoint with Copilot's editor headers.
    copilot,

    /// Wire format used for bodies and streams.
    pub fn wire(p: Provider) Wire {
        return if (p == .anthropic) .anthropic else .openai;
    }
};

pub const Wire = enum { anthropic, openai };

pub const Config = struct {
    provider: Provider,
    model: []const u8,
    /// Base URL ("" = the provider's public endpoint).
    endpoint: []const u8 = "",
    api_key: []const u8,
    max_tokens: u32 = 4096,
};

pub const ToolCall = struct { id: []const u8, name: []const u8, args_json: []const u8 };

pub const ToolResult = struct {
    id: []const u8,
    name: []const u8,
    /// JSON text of the result (or the error message).
    text: []const u8,
    is_error: bool = false,
    /// Base64 PNG for capture_view results (Anthropic receives it as an image block).
    image_b64: ?[]const u8 = null,
};

pub const Message = union(enum) {
    user: []const u8,
    assistant: struct { text: []const u8, calls: []const ToolCall },
    tool_results: []const ToolResult,
};

pub const Stop = enum { end, tool_use, max_tokens, other };

/// Completed assistant turn; strings are owned by `arena`.
pub const Turn = struct {
    text: []const u8,
    calls: []const ToolCall,
    stop: Stop,
};

/// Streaming callback: text deltas as they arrive.
pub const Sink = struct {
    ctx: ?*anyopaque,
    on_text: *const fn (ctx: ?*anyopaque, delta: []const u8) void,
    /// Polled between events; true aborts the request.
    cancelled: *const fn (ctx: ?*anyopaque) bool,
};

pub fn defaultUrl(cfg: Config, buf: []u8) ![]const u8 {
    const base = if (cfg.endpoint.len > 0) std.mem.trimEnd(u8, cfg.endpoint, "/") else switch (cfg.provider) {
        .anthropic => "https://api.anthropic.com",
        .openai => "https://api.openai.com",
        .copilot => "https://api.githubcopilot.com",
    };
    return switch (cfg.provider) {
        .anthropic => std.fmt.bufPrint(buf, "{s}/v1/messages", .{base}),
        .openai => if (std.mem.endsWith(u8, base, "/v1")) std.fmt.bufPrint(buf, "{s}/chat/completions", .{base}) else std.fmt.bufPrint(buf, "{s}/v1/chat/completions", .{base}),
        .copilot => std.fmt.bufPrint(buf, "{s}/chat/completions", .{base}),
    };
}

// ---------------------------------------------------------------- model list

/// One model as listed by the provider.
pub const ModelInfo = struct { id: []const u8, name: []const u8 };

/// URL of the model list (Anthropic `/v1/models`, OpenAI-compatible `/v1/models`).
pub fn modelsUrl(cfg: Config, buf: []u8) ![]const u8 {
    const base = if (cfg.endpoint.len > 0) std.mem.trimEnd(u8, cfg.endpoint, "/") else switch (cfg.provider) {
        .anthropic => "https://api.anthropic.com",
        .openai => "https://api.openai.com",
        .copilot => return error.Unsupported,
    };
    return switch (cfg.provider) {
        .anthropic => std.fmt.bufPrint(buf, "{s}/v1/models?limit=100", .{base}),
        .openai => if (std.mem.endsWith(u8, base, "/v1")) std.fmt.bufPrint(buf, "{s}/models", .{base}) else std.fmt.bufPrint(buf, "{s}/v1/models", .{base}),
        .copilot => error.Unsupported,
    };
}

/// api.openai.com lists embeddings, audio and image models too; keep the chat models.
fn isOpenAiChatModel(id: []const u8) bool {
    const chat_prefix = std.mem.startsWith(u8, id, "gpt-") or (id.len >= 2 and id[0] == 'o' and std.ascii.isDigit(id[1]));
    if (!chat_prefix) return false;
    const skip = [_][]const u8{ "audio", "realtime", "transcribe", "tts", "image", "embedding", "instruct", "search", "moderation" };
    for (skip) |k| if (std.mem.indexOf(u8, id, k) != null) return false;
    return true;
}

fn modelIdDesc(_: void, a: ModelInfo, b: ModelInfo) bool {
    return std.mem.order(u8, a.id, b.id) == .gt;
}

/// Parse a `/v1/models` response (`arena` owns the result). `filter` drops OpenAI's
/// non-chat models (only sensible for api.openai.com itself).
pub fn parseModels(arena: std.mem.Allocator, wire: Wire, text: []const u8, filter: bool) ![]ModelInfo {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return error.Api;
    if (root != .object) return error.Api;
    const data = root.object.get("data") orelse return error.Api;
    if (data != .array) return error.Api;
    var out: std.ArrayList(ModelInfo) = .empty;
    for (data.array.items) |item| {
        if (item != .object) continue;
        const idv = item.object.get("id") orelse continue;
        if (idv != .string or idv.string.len == 0) continue;
        if (filter and wire == .openai and !isOpenAiChatModel(idv.string)) continue;
        const namev = item.object.get("display_name");
        const name = if (namev != null and namev.? == .string) namev.?.string else idv.string;
        try out.append(arena, .{ .id = idv.string, .name = name });
    }
    // Anthropic lists newest first already; OpenAI's order is arbitrary
    if (wire == .openai) std.mem.sort(ModelInfo, out.items, {}, modelIdDesc);
    return out.items;
}

/// GET the provider's model list (`arena` owns the result).
pub fn listModels(arena: std.mem.Allocator, io: std.Io, cfg: Config) Error![]ModelInfo {
    var url_buf: [1024]u8 = undefined;
    const url = modelsUrl(cfg, &url_buf) catch return error.Http;
    const uri = std.Uri.parse(url) catch return error.Http;
    var client: std.http.Client = .{ .allocator = arena, .io = io };
    defer client.deinit();
    var auth_buf: [1024]u8 = undefined;
    const bearer = std.fmt.bufPrint(&auth_buf, "Bearer {s}", .{cfg.api_key}) catch return error.Http;
    const headers_anthropic = [_]std.http.Header{
        .{ .name = "x-api-key", .value = cfg.api_key },
        .{ .name = "anthropic-version", .value = "2023-06-01" },
        .{ .name = "accept", .value = "application/json" },
    };
    const headers_openai = [_]std.http.Header{
        .{ .name = "authorization", .value = bearer },
        .{ .name = "accept", .value = "application/json" },
    };
    var req = client.request(.GET, uri, .{
        .keep_alive = false,
        .headers = .{ .accept_encoding = .{ .override = "identity" } },
        .extra_headers = if (cfg.provider == .anthropic) &headers_anthropic else &headers_openai,
    }) catch return error.Http;
    defer req.deinit();
    req.sendBodiless() catch return error.Http;
    var response = req.receiveHead(&.{}) catch return error.Http;
    const transfer = arena.alloc(u8, 64 * 1024) catch return error.OutOfMemory;
    const reader = response.reader(transfer);
    const text = reader.allocRemaining(arena, .limited(1 << 20)) catch return error.Http;
    if (response.head.status != .ok) return error.Api;
    return parseModels(arena, cfg.provider.wire(), text, cfg.endpoint.len == 0) catch return error.Api;
}

test "parseModels keeps chat models and display names" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const openai =
        \\{"object":"list","data":[{"id":"gpt-4.1","object":"model"},{"id":"text-embedding-3-small"},
        \\{"id":"gpt-4o-audio-preview"},{"id":"o3-mini"},{"id":"gpt-5"},{"id":"whisper-1"}]}
    ;
    const filtered = try parseModels(arena, .openai, openai, true);
    try std.testing.expectEqual(@as(usize, 3), filtered.len);
    try std.testing.expectEqualStrings("o3-mini", filtered[0].id);
    try std.testing.expectEqualStrings("gpt-5", filtered[1].id);
    try std.testing.expectEqualStrings("gpt-4.1", filtered[2].id);
    // a local server lists whatever it serves; nothing is dropped
    const local = try parseModels(arena, .openai, "{\"data\":[{\"id\":\"llama3.2:3b\"},{\"id\":\"qwen2.5\"}]}", false);
    try std.testing.expectEqual(@as(usize, 2), local.len);
    const anthropic =
        \\{"data":[{"type":"model","id":"claude-opus-5-5","display_name":"Claude Opus 5.5","created_at":"2026-01-01T00:00:00Z"},
        \\{"type":"model","id":"claude-haiku-5-5","display_name":"Claude Haiku 5.5"}],"has_more":false}
    ;
    const a = try parseModels(arena, .anthropic, anthropic, true);
    try std.testing.expectEqual(@as(usize, 2), a.len);
    try std.testing.expectEqualStrings("Claude Opus 5.5", a[0].name);
    try std.testing.expectEqualStrings("claude-haiku-5-5", a[1].id);
    try std.testing.expectError(error.Api, parseModels(arena, .openai, "[]", true));
}

// ---------------------------------------------------------------- request bodies

/// JSON request body for `history` (+ system prompt).
pub fn buildRequest(gpa: std.mem.Allocator, cfg: Config, system: []const u8, history: []const Message) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    const w = &aw.writer;
    var js: std.json.Stringify = .{ .writer = w };
    try js.beginObject();
    try js.objectField("model");
    try js.write(cfg.model);
    try js.objectField("stream");
    try js.write(true);
    switch (cfg.provider.wire()) {
        .anthropic => {
            try js.objectField("max_tokens");
            try js.write(cfg.max_tokens);
            try js.objectField("system");
            try js.write(system);
            try js.objectField("tools");
            try js.beginWriteRaw();
            try tools.writeDefinitions(w, .anthropic);
            js.endWriteRaw();
            try js.objectField("messages");
            try js.beginArray();
            for (history) |m| switch (m) {
                .user => |t| {
                    try js.beginObject();
                    try js.objectField("role");
                    try js.write("user");
                    try js.objectField("content");
                    try js.write(t);
                    try js.endObject();
                },
                .assistant => |a| {
                    try js.beginObject();
                    try js.objectField("role");
                    try js.write("assistant");
                    try js.objectField("content");
                    try js.beginArray();
                    if (a.text.len > 0 or a.calls.len == 0) {
                        try js.beginObject();
                        try js.objectField("type");
                        try js.write("text");
                        try js.objectField("text");
                        try js.write(if (a.text.len > 0) a.text else "(no text)");
                        try js.endObject();
                    }
                    for (a.calls) |c| {
                        try js.beginObject();
                        try js.objectField("type");
                        try js.write("tool_use");
                        try js.objectField("id");
                        try js.write(c.id);
                        try js.objectField("name");
                        try js.write(c.name);
                        try js.objectField("input");
                        try js.beginWriteRaw();
                        try w.writeAll(if (c.args_json.len > 0) c.args_json else "{}");
                        js.endWriteRaw();
                        try js.endObject();
                    }
                    try js.endArray();
                    try js.endObject();
                },
                .tool_results => |results| {
                    try js.beginObject();
                    try js.objectField("role");
                    try js.write("user");
                    try js.objectField("content");
                    try js.beginArray();
                    for (results) |r| {
                        try js.beginObject();
                        try js.objectField("type");
                        try js.write("tool_result");
                        try js.objectField("tool_use_id");
                        try js.write(r.id);
                        if (r.is_error) {
                            try js.objectField("is_error");
                            try js.write(true);
                        }
                        try js.objectField("content");
                        try js.beginArray();
                        try js.beginObject();
                        try js.objectField("type");
                        try js.write("text");
                        try js.objectField("text");
                        try js.write(r.text);
                        try js.endObject();
                        if (r.image_b64) |b64| {
                            try js.beginObject();
                            try js.objectField("type");
                            try js.write("image");
                            try js.objectField("source");
                            try js.beginObject();
                            try js.objectField("type");
                            try js.write("base64");
                            try js.objectField("media_type");
                            try js.write("image/png");
                            try js.objectField("data");
                            try js.write(b64);
                            try js.endObject();
                            try js.endObject();
                        }
                        try js.endArray();
                        try js.endObject();
                    }
                    try js.endArray();
                    try js.endObject();
                },
            };
            try js.endArray();
        },
        .openai => {
            try js.objectField("max_tokens");
            try js.write(cfg.max_tokens);
            try js.objectField("tools");
            try js.beginWriteRaw();
            try tools.writeDefinitions(w, .openai);
            js.endWriteRaw();
            try js.objectField("messages");
            try js.beginArray();
            try js.beginObject();
            try js.objectField("role");
            try js.write("system");
            try js.objectField("content");
            try js.write(system);
            try js.endObject();
            for (history) |m| switch (m) {
                .user => |t| {
                    try js.beginObject();
                    try js.objectField("role");
                    try js.write("user");
                    try js.objectField("content");
                    try js.write(t);
                    try js.endObject();
                },
                .assistant => |a| {
                    try js.beginObject();
                    try js.objectField("role");
                    try js.write("assistant");
                    try js.objectField("content");
                    if (a.text.len > 0) try js.write(a.text) else try js.write(null);
                    if (a.calls.len > 0) {
                        try js.objectField("tool_calls");
                        try js.beginArray();
                        for (a.calls) |c| {
                            try js.beginObject();
                            try js.objectField("id");
                            try js.write(c.id);
                            try js.objectField("type");
                            try js.write("function");
                            try js.objectField("function");
                            try js.beginObject();
                            try js.objectField("name");
                            try js.write(c.name);
                            try js.objectField("arguments");
                            try js.write(if (c.args_json.len > 0) c.args_json else "{}");
                            try js.endObject();
                            try js.endObject();
                        }
                        try js.endArray();
                    }
                    try js.endObject();
                },
                .tool_results => |results| for (results) |r| {
                    try js.beginObject();
                    try js.objectField("role");
                    try js.write("tool");
                    try js.objectField("tool_call_id");
                    try js.write(r.id);
                    try js.objectField("content");
                    if (r.image_b64 != null) {
                        try js.print("\"{s} (image captured; this endpoint cannot receive images)\"", .{"capture_view done"});
                    } else {
                        try js.write(r.text);
                    }
                    try js.endObject();
                },
            };
            try js.endArray();
        },
    }
    try js.endObject();
    return aw.toOwnedSlice();
}

// ---------------------------------------------------------------- streaming parser

/// Accumulates one assistant turn from SSE events of either provider.
pub const StreamState = struct {
    arena: std.mem.Allocator,
    provider: Wire,
    text: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(PendingCall) = .empty,
    stop: Stop = .other,
    err: ?[]const u8 = null,
    finished: bool = false,

    const PendingCall = struct { id: []const u8, name: []const u8, args: std.ArrayList(u8), index: i64 };

    pub fn init(arena: std.mem.Allocator, provider: Wire) StreamState {
        return .{ .arena = arena, .provider = provider };
    }

    /// Feed one SSE `data:` payload.
    pub fn feed(self: *StreamState, sink: ?Sink, data: []const u8) !void {
        if (self.provider == .openai and std.mem.eql(u8, std.mem.trim(u8, data, " "), "[DONE]")) {
            self.finished = true;
            return;
        }
        const v = std.json.parseFromSliceLeaky(std.json.Value, self.arena, data, .{}) catch return;
        if (v != .object) return;
        switch (self.provider) {
            .anthropic => try self.feedAnthropic(sink, v.object),
            .openai => try self.feedOpenAi(sink, v.object),
        }
    }

    fn emit(self: *StreamState, sink: ?Sink, delta: []const u8) !void {
        try self.text.appendSlice(self.arena, delta);
        if (sink) |s| s.on_text(s.ctx, delta);
    }

    fn feedAnthropic(self: *StreamState, sink: ?Sink, o: std.json.ObjectMap) !void {
        const kind = str(o.get("type")) orelse return;
        if (std.mem.eql(u8, kind, "content_block_start")) {
            const block = o.get("content_block") orelse return;
            if (block != .object) return;
            if (std.mem.eql(u8, str(block.object.get("type")) orelse "", "tool_use")) {
                try self.calls.append(self.arena, .{
                    .id = try self.arena.dupe(u8, str(block.object.get("id")) orelse ""),
                    .name = try self.arena.dupe(u8, str(block.object.get("name")) orelse ""),
                    .args = .empty,
                    .index = if (o.get("index")) |i| (if (i == .integer) i.integer else -1) else -1,
                });
            }
        } else if (std.mem.eql(u8, kind, "content_block_delta")) {
            const delta = o.get("delta") orelse return;
            if (delta != .object) return;
            const dt = str(delta.object.get("type")) orelse "";
            if (std.mem.eql(u8, dt, "text_delta")) {
                try self.emit(sink, str(delta.object.get("text")) orelse "");
            } else if (std.mem.eql(u8, dt, "input_json_delta")) {
                if (self.calls.items.len > 0) try self.calls.items[self.calls.items.len - 1].args.appendSlice(self.arena, str(delta.object.get("partial_json")) orelse "");
            }
        } else if (std.mem.eql(u8, kind, "message_delta")) {
            const delta = o.get("delta") orelse return;
            if (delta != .object) return;
            self.stop = stopOf(str(delta.object.get("stop_reason")) orelse "");
        } else if (std.mem.eql(u8, kind, "message_stop")) {
            self.finished = true;
        } else if (std.mem.eql(u8, kind, "error")) {
            const e = o.get("error") orelse return;
            self.err = try self.arena.dupe(u8, if (e == .object) str(e.object.get("message")) orelse "error" else "error");
            self.finished = true;
        }
    }

    fn feedOpenAi(self: *StreamState, sink: ?Sink, o: std.json.ObjectMap) !void {
        if (o.get("error")) |e| {
            self.err = try self.arena.dupe(u8, if (e == .object) str(e.object.get("message")) orelse "error" else "error");
            self.finished = true;
            return;
        }
        const choices = o.get("choices") orelse return;
        if (choices != .array or choices.array.items.len == 0) return;
        const ch = choices.array.items[0];
        if (ch != .object) return;
        if (ch.object.get("delta")) |delta| if (delta == .object) {
            if (str(delta.object.get("content"))) |t| try self.emit(sink, t);
            if (delta.object.get("tool_calls")) |tc| if (tc == .array) for (tc.array.items) |item| {
                if (item != .object) continue;
                const index: i64 = if (item.object.get("index")) |i| (if (i == .integer) i.integer else 0) else 0;
                var slot: ?*PendingCall = null;
                for (self.calls.items) |*pc| if (pc.index == index) {
                    slot = pc;
                };
                if (slot == null) {
                    try self.calls.append(self.arena, .{ .id = "", .name = "", .args = .empty, .index = index });
                    slot = &self.calls.items[self.calls.items.len - 1];
                }
                const pc = slot.?;
                if (str(item.object.get("id"))) |id| if (id.len > 0) {
                    pc.id = try self.arena.dupe(u8, id);
                };
                if (item.object.get("function")) |f| if (f == .object) {
                    if (str(f.object.get("name"))) |n| if (n.len > 0) {
                        pc.name = try self.arena.dupe(u8, n);
                    };
                    if (str(f.object.get("arguments"))) |a| try pc.args.appendSlice(self.arena, a);
                };
            };
        };
        if (str(ch.object.get("finish_reason"))) |fr| self.stop = stopOf(fr);
    }

    pub fn turn(self: *StreamState) !Turn {
        const calls = try self.arena.alloc(ToolCall, self.calls.items.len);
        for (self.calls.items, 0..) |pc, i| calls[i] = .{ .id = pc.id, .name = pc.name, .args_json = if (pc.args.items.len > 0) pc.args.items else "{}" };
        if (calls.len > 0 and self.stop == .other) self.stop = .tool_use;
        return .{ .text = self.text.items, .calls = calls, .stop = self.stop };
    }
};

fn str(v: ?std.json.Value) ?[]const u8 {
    const val = v orelse return null;
    return if (val == .string) val.string else null;
}

fn stopOf(reason: []const u8) Stop {
    if (std.mem.eql(u8, reason, "end_turn") or std.mem.eql(u8, reason, "stop")) return .end;
    if (std.mem.eql(u8, reason, "tool_use") or std.mem.eql(u8, reason, "tool_calls")) return .tool_use;
    if (std.mem.eql(u8, reason, "max_tokens") or std.mem.eql(u8, reason, "length")) return .max_tokens;
    return .other;
}

/// Parse SSE text (`event:`/`data:` lines separated by blank lines) into `state`.
/// Used for tests and for non-streamed bodies.
pub fn feedSse(state: *StreamState, sink: ?Sink, text: []const u8) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "data:")) try state.feed(sink, std.mem.trimStart(u8, line[5..], " "));
    }
}

pub const Error = error{ Http, Api, Cancelled, OutOfMemory };

/// Send the conversation and stream the reply. `arena` owns the returned turn.
/// API errors come back as `error.Api` with the message in `err_out` (arena).
pub fn complete(arena: std.mem.Allocator, io: std.Io, cfg: Config, system: []const u8, history: []const Message, sink: ?Sink, err_out: *[]const u8) Error!Turn {
    err_out.* = "";
    const body = buildRequest(arena, cfg, system, history) catch return error.OutOfMemory;
    var url_buf: [1024]u8 = undefined;
    const url = defaultUrl(cfg, &url_buf) catch return error.Http;
    const uri = std.Uri.parse(url) catch {
        err_out.* = "invalid endpoint URL";
        return error.Http;
    };
    var client: std.http.Client = .{ .allocator = arena, .io = io };
    defer client.deinit();
    var auth_buf: [1024]u8 = undefined;
    const bearer = std.fmt.bufPrint(&auth_buf, "Bearer {s}", .{cfg.api_key}) catch return error.Http;
    const headers_anthropic = [_]std.http.Header{
        .{ .name = "x-api-key", .value = cfg.api_key },
        .{ .name = "anthropic-version", .value = "2023-06-01" },
        .{ .name = "accept", .value = "text/event-stream" },
    };
    const headers_openai = [_]std.http.Header{
        .{ .name = "authorization", .value = bearer },
        .{ .name = "accept", .value = "text/event-stream" },
    };
    const copilot = @import("copilot.zig");
    const headers_copilot = [_]std.http.Header{
        .{ .name = "authorization", .value = bearer },
        .{ .name = "accept", .value = "text/event-stream" },
    } ++ copilot.chat_headers;
    var req = client.request(.POST, uri, .{
        .keep_alive = false,
        .headers = .{ .content_type = .{ .override = "application/json" }, .accept_encoding = .{ .override = "identity" } },
        .extra_headers = switch (cfg.provider) {
            .anthropic => &headers_anthropic,
            .openai => &headers_openai,
            .copilot => &headers_copilot,
        },
    }) catch |e| {
        err_out.* = std.fmt.allocPrint(arena, "connection failed: {s}", .{@errorName(e)}) catch "connection failed";
        return error.Http;
    };
    defer req.deinit();
    req.transfer_encoding = .{ .content_length = body.len };
    {
        var bw = req.sendBodyUnflushed(&.{}) catch return error.Http;
        bw.writer.writeAll(body) catch return error.Http;
        bw.end() catch return error.Http;
        req.connection.?.flush() catch return error.Http;
    }
    var response = req.receiveHead(&.{}) catch |e| {
        err_out.* = std.fmt.allocPrint(arena, "no response: {s}", .{@errorName(e)}) catch "no response";
        return error.Http;
    };
    const transfer = arena.alloc(u8, 64 * 1024) catch return error.OutOfMemory;
    const reader = response.reader(transfer);
    if (response.head.status != .ok) {
        const text = reader.allocRemaining(arena, .limited(64 * 1024)) catch "";
        err_out.* = std.fmt.allocPrint(arena, "HTTP {d}: {s}", .{ @backingInt(response.head.status), apiErrorMessage(arena, text) }) catch "HTTP error";
        return error.Api;
    }
    var state = StreamState.init(arena, cfg.provider.wire());
    while (!state.finished) {
        const maybe = reader.takeDelimiter('\n') catch |e| {
            err_out.* = std.fmt.allocPrint(arena, "stream read failed: {s}", .{@errorName(e)}) catch "stream read failed";
            if (state.text.items.len == 0 and state.calls.items.len == 0) return error.Http;
            break;
        };
        const line = maybe orelse break;
        const trimmed = std.mem.trimEnd(u8, line, "\r");
        if (!std.mem.startsWith(u8, trimmed, "data:")) continue;
        state.feed(sink, std.mem.trimStart(u8, trimmed[5..], " ")) catch return error.OutOfMemory;
        if (sink) |s| if (s.cancelled(s.ctx)) return error.Cancelled;
    }
    if (state.err) |e| {
        err_out.* = e;
        return error.Api;
    }
    return state.turn() catch return error.OutOfMemory;
}

/// Pull `error.message` out of an API error body when present.
fn apiErrorMessage(arena: std.mem.Allocator, body: []const u8) []const u8 {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch return body;
    if (v != .object) return body;
    const e = v.object.get("error") orelse return body;
    if (e == .object) if (str(e.object.get("message"))) |m| return m;
    if (e == .string) return e.string;
    return body;
}

// ---------------------------------------------------------------- tests

test "anthropic request body and stream parsing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cfg: Config = .{ .provider = .anthropic, .model = "m", .api_key = "k" };
    const calls = [_]ToolCall{.{ .id = "t1", .name = "run_commands", .args_json = "{\"commands\":[\"color red\"]}" }};
    const results = [_]ToolResult{.{ .id = "t1", .name = "run_commands", .text = "{\"all_ok\":true}" }};
    const history = [_]Message{ .{ .user = "hi" }, .{ .assistant = .{ .text = "sure", .calls = &calls } }, .{ .tool_results = &results } };
    const body = try buildRequest(arena, cfg, "sys", &history);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    try std.testing.expectEqualStrings("sys", parsed.object.get("system").?.string);
    const msgs = parsed.object.get("messages").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), msgs.len);
    try std.testing.expectEqualStrings("tool_use", msgs[1].object.get("content").?.array.items[1].object.get("type").?.string);
    try std.testing.expectEqualStrings("tool_result", msgs[2].object.get("content").?.array.items[0].object.get("type").?.string);
    try std.testing.expect(parsed.object.get("tools").?.array.items.len == tools.all.len);

    var state = StreamState.init(arena, .anthropic);
    try feedSse(&state, null,
        \\event: message_start
        \\data: {"type":"message_start"}
        \\
        \\data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}
        \\data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hel"}}
        \\data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"lo"}}
        \\data: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"tu_1","name":"run_commands"}}
        \\data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"commands\":"}}
        \\data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"[\"show ligand sticks\"]}"}}
        \\data: {"type":"message_delta","delta":{"stop_reason":"tool_use"}}
        \\data: {"type":"message_stop"}
    );
    const turn = try state.turn();
    try std.testing.expectEqualStrings("Hello", turn.text);
    try std.testing.expectEqual(Stop.tool_use, turn.stop);
    try std.testing.expectEqual(@as(usize, 1), turn.calls.len);
    try std.testing.expectEqualStrings("tu_1", turn.calls[0].id);
    try std.testing.expectEqualStrings("{\"commands\":[\"show ligand sticks\"]}", turn.calls[0].args_json);
}

test "openai request body and stream parsing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cfg: Config = .{ .provider = .openai, .model = "m", .api_key = "k", .endpoint = "http://localhost:11434/v1" };
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("http://localhost:11434/v1/chat/completions", try defaultUrl(cfg, &buf));
    const results = [_]ToolResult{.{ .id = "c1", .name = "get_scene", .text = "{}" }};
    const history = [_]Message{ .{ .user = "hi" }, .{ .assistant = .{ .text = "", .calls = &.{.{ .id = "c1", .name = "get_scene", .args_json = "{}" }} } }, .{ .tool_results = &results } };
    const body = try buildRequest(arena, cfg, "sys", &history);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    const msgs = parsed.object.get("messages").?.array.items;
    try std.testing.expectEqualStrings("system", msgs[0].object.get("role").?.string);
    try std.testing.expectEqualStrings("tool", msgs[3].object.get("role").?.string);
    try std.testing.expect(parsed.object.get("tools").?.array.items[0].object.get("function") != null);

    var state = StreamState.init(arena, .openai);
    try feedSse(&state, null,
        \\data: {"choices":[{"delta":{"role":"assistant","content":"Ok"},"finish_reason":null}]}
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"query","arguments":"{\"sp"}}]},"finish_reason":null}]}
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"ec\":\"ligand\"}"}}]},"finish_reason":null}]}
        \\data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}
        \\data: [DONE]
    );
    const turn = try state.turn();
    try std.testing.expectEqualStrings("Ok", turn.text);
    try std.testing.expect(state.finished);
    try std.testing.expectEqual(Stop.tool_use, turn.stop);
    try std.testing.expectEqualStrings("call_1", turn.calls[0].id);
    try std.testing.expectEqualStrings("query", turn.calls[0].name);
    try std.testing.expectEqualStrings("{\"spec\":\"ligand\"}", turn.calls[0].args_json);
}
