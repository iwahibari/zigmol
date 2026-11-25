//! GitHub Copilot as a chat backend: GitHub's OAuth *device flow* for the login
//! (the user enters a short code on github.com, no secret ever leaves GitHub's
//! page), then the GitHub token is exchanged for a short-lived Copilot API token
//! and chat runs against Copilot's OpenAI-compatible endpoint. The OAuth client
//! is the one GitHub publishes for editor plugins (copilot.vim and friends).
const std = @import("std");

/// GitHub's OAuth app for Copilot editor integrations.
pub const client_id = "Iv1.b507a08c87ecfe98";
pub const default_github_url = "https://github.com";
pub const default_api_url = "https://api.github.com";
pub const editor_version = "zigmol/0.1";

/// Headers Copilot's API expects from an editor integration.
pub const chat_headers = [_]std.http.Header{
    .{ .name = "editor-version", .value = editor_version },
    .{ .name = "editor-plugin-version", .value = editor_version },
    .{ .name = "copilot-integration-id", .value = "vscode-chat" },
    .{ .name = "openai-intent", .value = "conversation-panel" },
    .{ .name = "user-agent", .value = editor_version },
};

pub const DeviceCode = struct {
    device_code: []const u8,
    user_code: []const u8,
    verification_uri: []const u8,
    interval_s: u32,
    expires_in_s: u32,
};

pub const PollResult = union(enum) {
    pending,
    slow_down,
    token: []const u8,
    failed: []const u8,
};

pub const Token = struct {
    token: []const u8,
    /// Unix seconds.
    expires_at: i64,
    /// Chat completions base, e.g. https://api.githubcopilot.com
    api_url: []const u8,
};

pub const Error = error{ Http, Api, OutOfMemory };

const Response = struct { status: u16, body: []u8 };

fn request(arena: std.mem.Allocator, io: std.Io, method: std.http.Method, url: []const u8, headers: []const std.http.Header, body: ?[]const u8) Error!Response {
    const uri = std.Uri.parse(url) catch return error.Http;
    var client: std.http.Client = .{ .allocator = arena, .io = io };
    defer client.deinit();
    var req = client.request(method, uri, .{
        .keep_alive = false,
        .headers = .{ .content_type = if (body != null) .{ .override = "application/json" } else .default, .accept_encoding = .{ .override = "identity" } },
        .extra_headers = headers,
    }) catch return error.Http;
    defer req.deinit();
    if (body) |b| {
        req.transfer_encoding = .{ .content_length = b.len };
        var bw = req.sendBodyUnflushed(&.{}) catch return error.Http;
        bw.writer.writeAll(b) catch return error.Http;
        bw.end() catch return error.Http;
        req.connection.?.flush() catch return error.Http;
    } else {
        req.sendBodiless() catch return error.Http;
    }
    var response = req.receiveHead(&.{}) catch return error.Http;
    const transfer = arena.alloc(u8, 64 * 1024) catch return error.OutOfMemory;
    const reader = response.reader(transfer);
    const text = reader.allocRemaining(arena, .limited(1 << 20)) catch return error.Http;
    return .{ .status = @backingInt(response.head.status), .body = text };
}

const json_accept = [_]std.http.Header{.{ .name = "accept", .value = "application/json" }};

/// Step 1: ask GitHub for a device code (the user then enters `user_code` at `verification_uri`).
pub fn deviceStart(arena: std.mem.Allocator, io: std.Io, github_url: []const u8) Error!DeviceCode {
    const url = std.fmt.allocPrint(arena, "{s}/login/device/code", .{std.mem.trimEnd(u8, github_url, "/")}) catch return error.OutOfMemory;
    const body = std.fmt.allocPrint(arena, "{{\"client_id\":\"{s}\",\"scope\":\"read:user\"}}", .{client_id}) catch return error.OutOfMemory;
    const res = try request(arena, io, .POST, url, &json_accept, body);
    if (res.status != 200) return error.Api;
    return parseDeviceCode(arena, res.body);
}

pub fn parseDeviceCode(arena: std.mem.Allocator, text: []const u8) Error!DeviceCode {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return error.Api;
    if (v != .object) return error.Api;
    const dc = str(v.object.get("device_code")) orelse return error.Api;
    const uc = str(v.object.get("user_code")) orelse return error.Api;
    const uri = str(v.object.get("verification_uri")) orelse "https://github.com/login/device";
    return .{
        .device_code = dc,
        .user_code = uc,
        .verification_uri = uri,
        .interval_s = @intCast(@max(1, int(v.object.get("interval")) orelse 5)),
        .expires_in_s = @intCast(@max(30, int(v.object.get("expires_in")) orelse 900)),
    };
}

/// Step 2: poll until the user has authorized (call every `interval_s`).
pub fn devicePoll(arena: std.mem.Allocator, io: std.Io, github_url: []const u8, device_code: []const u8) Error!PollResult {
    const url = std.fmt.allocPrint(arena, "{s}/login/oauth/access_token", .{std.mem.trimEnd(u8, github_url, "/")}) catch return error.OutOfMemory;
    const body = std.fmt.allocPrint(arena, "{{\"client_id\":\"{s}\",\"device_code\":{f},\"grant_type\":\"urn:ietf:params:oauth:grant-type:device_code\"}}", .{ client_id, std.json.fmt(device_code, .{}) }) catch return error.OutOfMemory;
    const res = try request(arena, io, .POST, url, &json_accept, body);
    return parsePoll(arena, res.body);
}

pub fn parsePoll(arena: std.mem.Allocator, text: []const u8) Error!PollResult {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return error.Api;
    if (v != .object) return error.Api;
    if (str(v.object.get("access_token"))) |t| return .{ .token = t };
    const err = str(v.object.get("error")) orelse return error.Api;
    if (std.mem.eql(u8, err, "authorization_pending")) return .pending;
    if (std.mem.eql(u8, err, "slow_down")) return .slow_down;
    return .{ .failed = str(v.object.get("error_description")) orelse err };
}

/// Step 3: exchange the GitHub token for a Copilot API token (valid ~30 minutes).
pub fn exchange(arena: std.mem.Allocator, io: std.Io, api_url: []const u8, github_token: []const u8) Error!Token {
    const url = std.fmt.allocPrint(arena, "{s}/copilot_internal/v2/token", .{std.mem.trimEnd(u8, api_url, "/")}) catch return error.OutOfMemory;
    const auth = std.fmt.allocPrint(arena, "token {s}", .{github_token}) catch return error.OutOfMemory;
    const headers = [_]std.http.Header{
        .{ .name = "authorization", .value = auth },
        .{ .name = "accept", .value = "application/json" },
        .{ .name = "editor-version", .value = editor_version },
        .{ .name = "editor-plugin-version", .value = editor_version },
        .{ .name = "user-agent", .value = editor_version },
    };
    const res = try request(arena, io, .GET, url, &headers, null);
    if (res.status != 200) return error.Api;
    return parseToken(arena, res.body);
}

pub fn parseToken(arena: std.mem.Allocator, text: []const u8) Error!Token {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return error.Api;
    if (v != .object) return error.Api;
    const token = str(v.object.get("token")) orelse return error.Api;
    var api: []const u8 = "https://api.githubcopilot.com";
    if (v.object.get("endpoints")) |ep| if (ep == .object) if (str(ep.object.get("api"))) |a| {
        api = a;
    };
    return .{ .token = token, .expires_at = int(v.object.get("expires_at")) orelse 0, .api_url = api };
}

/// The GitHub login name of the token's user (for the chat header).
pub fn userLogin(arena: std.mem.Allocator, io: std.Io, api_url: []const u8, github_token: []const u8) ?[]const u8 {
    const url = std.fmt.allocPrint(arena, "{s}/user", .{std.mem.trimEnd(u8, api_url, "/")}) catch return null;
    const auth = std.fmt.allocPrint(arena, "token {s}", .{github_token}) catch return null;
    const headers = [_]std.http.Header{
        .{ .name = "authorization", .value = auth },
        .{ .name = "accept", .value = "application/json" },
        .{ .name = "user-agent", .value = editor_version },
    };
    const res = request(arena, io, .GET, url, &headers, null) catch return null;
    if (res.status != 200) return null;
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, res.body, .{}) catch return null;
    if (v != .object) return null;
    return str(v.object.get("login"));
}

fn str(v: ?std.json.Value) ?[]const u8 {
    const val = v orelse return null;
    return if (val == .string) val.string else null;
}

fn int(v: ?std.json.Value) ?i64 {
    const val = v orelse return null;
    return switch (val) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        else => null,
    };
}

test "device flow and token responses parse" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dc = try parseDeviceCode(arena, "{\"device_code\":\"d1\",\"user_code\":\"ABCD-1234\",\"verification_uri\":\"https://github.com/login/device\",\"interval\":5,\"expires_in\":899}");
    try std.testing.expectEqualStrings("ABCD-1234", dc.user_code);
    try std.testing.expectEqual(@as(u32, 5), dc.interval_s);
    try std.testing.expect((try parsePoll(arena, "{\"error\":\"authorization_pending\"}")) == .pending);
    try std.testing.expect((try parsePoll(arena, "{\"error\":\"slow_down\"}")) == .slow_down);
    const ok = try parsePoll(arena, "{\"access_token\":\"gho_x\",\"token_type\":\"bearer\"}");
    try std.testing.expectEqualStrings("gho_x", ok.token);
    const bad = try parsePoll(arena, "{\"error\":\"expired_token\",\"error_description\":\"The device code has expired.\"}");
    try std.testing.expectEqualStrings("The device code has expired.", bad.failed);
    const tok = try parseToken(arena, "{\"token\":\"tid=1;exp=2\",\"expires_at\":1700000000,\"endpoints\":{\"api\":\"https://api.individual.githubcopilot.com\"}}");
    try std.testing.expectEqualStrings("https://api.individual.githubcopilot.com", tok.api_url);
    try std.testing.expectEqual(@as(i64, 1700000000), tok.expires_at);
}
