//! Chat session for the chat tab (docs/SPEC.md §8 経路A): one worker thread per
//! turn talks to the LLM API, streams text into the transcript and executes
//! tool calls on the main thread through the bridge. The commands of one turn
//! form one undo group. The main thread reads the transcript under `mutex`.
const std = @import("std");
const llm = @import("llm.zig");
const tools = @import("tools.zig");
const Bridge = @import("bridge.zig").Bridge;
const Settings = @import("../platform/settings.zig").Settings;
const registry = @import("../cmd/registry.zig");
const log = @import("../log.zig");
const claude_code = @import("claude_code.zig");

pub const Role = enum { user, assistant, tool, status, err };

pub const Entry = struct {
    role: Role,
    text: std.ArrayList(u8) = .empty,
};

pub const KeyState = enum { unknown, ok, missing };

pub const Chat = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    bridge: *Bridge,
    settings: *Settings,
    env: *const std.process.Environ.Map,
    mutex: std.Io.Mutex = .init,
    entries: std.ArrayList(Entry) = .empty,
    /// Conversation as sent to the API; strings live in `hist_arena`.
    history: std.ArrayList(llm.Message) = .empty,
    hist_arena: std.heap.ArenaAllocator,
    system_prompt: []u8 = &.{},
    worker: ?std.Thread = null,
    busy: std.atomic.Value(bool) = .init(false),
    cancel_flag: std.atomic.Value(bool) = .init(false),
    /// Set by the worker when it finished; the main thread joins it.
    finished: std.atomic.Value(bool) = .init(false),
    key: ?[]u8 = null,
    key_state: KeyState = .unknown,
    /// Keys entered in the chat tab (or loaded from the credentials file), per provider.
    cred_anthropic: ?[]u8 = null,
    cred_openai: ?[]u8 = null,
    /// Feedback line for the chat tab's login box (static text).
    login_message: []const u8 = "",
    // ---- claude-code provider (Claude subscription through the Claude Code CLI)
    socket_path: ?[]const u8 = null,
    exe_path: ?[:0]u8 = null,
    cc_status: claude_code.Status = .{},
    cc_probed: bool = false,
    /// Session id of the running conversation (gpa-owned) for `--resume`.
    cc_session: ?[]u8 = null,
    cc_task: ?std.Thread = null,
    cc_task_done: std.atomic.Value(bool) = .init(false),
    cc_task_kind: enum { status, logout } = .status,
    cc_task_result: claude_code.Status = .{},
    /// Command snapshot for the task thread (settings are main-thread only).
    cc_task_cmd: [256]u8 = @splat(0),
    /// Provider/model shown in the footer (copied from settings at init / turn start).
    label: [96]u8 = @splat(0),
    label_len: usize = 0,
    turns: u32 = 0,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, bridge: *Bridge, settings: *Settings, env: *const std.process.Environ.Map) Chat {
        var c: Chat = .{ .gpa = gpa, .io = io, .bridge = bridge, .settings = settings, .env = env, .hist_arena = std.heap.ArenaAllocator.init(gpa) };
        c.refreshLabel();
        c.loadCredentials();
        c.exe_path = std.process.executablePathAlloc(io, gpa) catch null;
        // probeKey() is called by the owner once the Chat sits at its final address (it may start a thread)
        return c;
    }

    pub fn usesClaudeCode(self: *const Chat) bool {
        return std.mem.eql(u8, self.settings.getKey("agent.provider").?.choice, "claude-code");
    }

    fn claudeCommand(self: *const Chat) []const u8 {
        const cmd = self.settings.getKey("agent.claude_command").?.string;
        return if (cmd.len > 0) cmd else "claude";
    }

    /// Start a background `claude auth status` (or logout) when none is running.
    fn startClaudeTask(self: *Chat, kind: @TypeOf(self.cc_task_kind)) void {
        if (self.cc_task != null) return;
        self.cc_task_kind = kind;
        const cmd = self.claudeCommand();
        @memset(&self.cc_task_cmd, 0);
        @memcpy(self.cc_task_cmd[0..@min(cmd.len, self.cc_task_cmd.len - 1)], cmd[0..@min(cmd.len, self.cc_task_cmd.len - 1)]);
        self.cc_task_done.store(false, .release);
        self.cc_task = std.Thread.spawn(.{}, claudeTaskMain, .{self}) catch null;
    }

    fn claudeTaskMain(self: *Chat) void {
        const cmd = std.mem.sliceTo(&self.cc_task_cmd, 0);
        if (self.cc_task_kind == .logout) claude_code.logout(self.gpa, self.io, cmd);
        self.cc_task_result = claude_code.status(self.gpa, self.io, cmd);
        self.cc_task_done.store(true, .release);
    }

    /// Main thread: collect a finished status/logout task.
    fn pollClaudeTask(self: *Chat) void {
        if (self.cc_task == null or !self.cc_task_done.load(.acquire)) return;
        self.cc_task.?.join();
        self.cc_task = null;
        self.cc_status = self.cc_task_result;
        self.cc_probed = true;
        if (self.usesClaudeCode()) {
            self.key_state = if (self.cc_status.logged_in) .ok else .missing;
            self.login_message = if (self.cc_status.problem.len > 0) self.cc_status.problem else if (self.cc_status.logged_in) "Logged in with your Claude subscription" else if (self.cc_task_kind == .logout) "Logged out" else "Not logged in: use Log in with Claude (the terminal tab runs `claude auth login`)";
            self.refreshLabel();
        }
    }

    /// Re-check the Claude Code login (after `claude auth login` in the terminal tab).
    pub fn recheckClaude(self: *Chat) void {
        self.startClaudeTask(.status);
    }

    /// Shell command the terminal tab runs to log in with the Claude subscription.
    pub fn claudeLoginCommand(self: *const Chat, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "{s} auth login", .{self.claudeCommand()}) catch "claude auth login";
    }

    pub fn deinit(self: *Chat) void {
        self.cancel_flag.store(true, .release);
        if (self.worker) |t| t.join();
        for (self.entries.items) |*e| e.text.deinit(self.gpa);
        self.entries.deinit(self.gpa);
        self.history.deinit(self.gpa);
        self.hist_arena.deinit();
        if (self.key) |k| self.gpa.free(k);
        if (self.cred_anthropic) |k| self.gpa.free(k);
        if (self.cred_openai) |k| self.gpa.free(k);
        if (self.cc_task) |t| t.join();
        if (self.cc_session) |sid| self.gpa.free(sid);
        if (self.exe_path) |p| self.gpa.free(p);
        self.gpa.free(self.system_prompt);
    }

    // ---- credentials (chat tab login)

    fn credentialsPath(self: *Chat, buf: []u8) ?[]const u8 {
        if (self.settings.path.len == 0) return null;
        const dir = std.fs.path.dirname(self.settings.path) orelse return null;
        return std.fmt.bufPrint(buf, "{s}{c}credentials.json", .{ dir, std.fs.path.sep }) catch null;
    }

    fn credSlot(self: *Chat, provider: []const u8) *?[]u8 {
        return if (std.mem.eql(u8, provider, "openai")) &self.cred_openai else &self.cred_anthropic;
    }

    fn setCred(self: *Chat, provider: []const u8, key: ?[]const u8) void {
        const slot = self.credSlot(provider);
        if (slot.*) |old| self.gpa.free(old);
        slot.* = if (key) |k| (self.gpa.dupe(u8, k) catch null) else null;
    }

    /// `credentials.json` next to setting.json: {"anthropic": "...", "openai": "..."} (mode 0600).
    fn loadCredentials(self: *Chat) void {
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const path = self.credentialsPath(&pb) orelse return;
        const text = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(64 * 1024)) catch return;
        defer self.gpa.free(text);
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const root = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), text, .{}) catch return;
        if (root != .object) return;
        for ([_][]const u8{ "anthropic", "openai" }) |prov| {
            if (root.object.get(prov)) |v| if (v == .string and v.string.len > 0) self.setCred(prov, v.string);
        }
    }

    fn saveCredentials(self: *Chat) !void {
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const path = self.credentialsPath(&pb) orelse return error.NoConfigDir;
        var aw: std.Io.Writer.Allocating = .init(self.gpa);
        defer aw.deinit();
        var js: std.json.Stringify = .{ .writer = &aw.writer, .options = .{ .whitespace = .indent_2 } };
        try js.beginObject();
        if (self.cred_anthropic) |k| {
            try js.objectField("anthropic");
            try js.write(k);
        }
        if (self.cred_openai) |k| {
            try js.objectField("openai");
            try js.write(k);
        }
        try js.endObject();
        try aw.writer.writeByte('\n');
        const cwd = std.Io.Dir.cwd();
        if (self.cred_anthropic == null and self.cred_openai == null) {
            cwd.deleteFile(self.io, path) catch {};
            return;
        }
        var file = try cwd.createFile(self.io, path, .{ .permissions = @enumFromInt(0o600) });
        defer file.close(self.io);
        try file.writeStreamingAll(self.io, aw.written());
        file.setPermissions(self.io, @enumFromInt(0o600)) catch {};
    }

    /// Chat tab: use `key` for the current provider from now on (and remember it on disk when asked).
    pub fn login(self: *Chat, key: []const u8, remember: bool) void {
        if (self.isBusy()) {
            self.login_message = "Wait for the current turn to finish";
            return;
        }
        const provider = self.settings.getKey("agent.provider").?.choice;
        self.setCred(provider, key);
        if (self.key) |k| self.gpa.free(k);
        self.key = self.gpa.dupe(u8, key) catch null;
        self.key_state = if (self.key != null) .ok else .missing;
        if (remember) {
            self.saveCredentials() catch |e| {
                self.login_message = if (e == error.NoConfigDir) "Logged in for this session (no config directory to remember the key)" else "Logged in, but the credentials file could not be written";
                return;
            };
            self.login_message = "Logged in; the key is remembered in credentials.json";
        } else self.login_message = "Logged in for this session";
        log.info("chat: API key set for {s} from the chat tab", .{provider});
    }

    /// Forget the current provider's key (memory and credentials file).
    pub fn logout(self: *Chat) void {
        if (self.isBusy()) return;
        if (self.usesClaudeCode()) {
            self.login_message = "Logging out…";
            self.startClaudeTask(.logout);
            return;
        }
        const provider = self.settings.getKey("agent.provider").?.choice;
        self.setCred(provider, null);
        self.saveCredentials() catch {};
        if (self.key) |k| self.gpa.free(k);
        self.key = null;
        self.probeKey();
        self.login_message = "Logged out";
        log.info("chat: API key for {s} forgotten", .{provider});
    }

    /// Cheap key check for the UI (no command is run): credentials, environment, endpoint.
    pub fn probeKey(self: *Chat) void {
        if (self.usesClaudeCode()) {
            self.key_state = if (self.cc_probed) (if (self.cc_status.logged_in) .ok else .missing) else .unknown;
            if (!self.cc_probed) self.startClaudeTask(.status);
            return;
        }
        if (self.key != null) {
            self.key_state = .ok;
            return;
        }
        const provider = self.settings.getKey("agent.provider").?.choice;
        if (self.credSlot(provider).* != null) {
            self.key_state = .ok;
            return;
        }
        if (self.settings.getKey("agent.api_key_command").?.string.len > 0) {
            self.key_state = .unknown;
            return;
        }
        const var_name: []const u8 = if (std.mem.eql(u8, provider, "openai")) "OPENAI_API_KEY" else "ANTHROPIC_API_KEY";
        if (self.env.get(var_name)) |v| if (v.len > 0) {
            self.key_state = .ok;
            return;
        };
        self.key_state = if (self.settings.getKey("agent.endpoint").?.string.len > 0) .ok else .missing;
    }

    pub fn isBusy(self: *const Chat) bool {
        return self.busy.load(.acquire);
    }

    pub fn labelText(self: *const Chat) []const u8 {
        return self.label[0..self.label_len];
    }

    fn refreshLabel(self: *Chat) void {
        const provider = self.settings.getKey("agent.provider").?.choice;
        const model = self.settings.getKey("agent.model").?.string;
        const text = if (std.mem.eql(u8, provider, "claude-code"))
            (if (self.cc_status.logged_in) std.fmt.bufPrint(&self.label, "Claude subscription: {s}", .{self.cc_status.email()}) catch "Claude subscription" else std.fmt.bufPrint(&self.label, "Claude subscription (Claude Code)", .{}) catch "Claude")
        else
            std.fmt.bufPrint(&self.label, "{s}: {s}", .{ provider, model }) catch "agent";
        self.label_len = text.len;
    }

    /// Main thread: reap a finished worker thread (call once per frame).
    pub fn poll(self: *Chat) void {
        self.pollClaudeTask();
        if (self.finished.load(.acquire)) {
            if (self.worker) |t| t.join();
            self.worker = null;
            self.finished.store(false, .release);
        }
    }

    fn addEntry(self: *Chat, role: Role, text: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var e: Entry = .{ .role = role };
        e.text.appendSlice(self.gpa, text) catch {};
        self.entries.append(self.gpa, e) catch e.text.deinit(self.gpa);
    }

    /// Main thread: send a user message and start a turn.
    pub fn send(self: *Chat, text: []const u8, help: []const u8) !void {
        if (self.isBusy()) return error.Busy;
        self.poll();
        if (self.system_prompt.len == 0) self.system_prompt = try buildSystemPrompt(self.gpa, help);
        self.refreshLabel();
        self.addEntry(.user, text);
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const owned = try self.hist_arena.allocator().dupe(u8, text);
            try self.history.append(self.gpa, .{ .user = owned });
        }
        log.command(.chat, text);
        self.cancel_flag.store(false, .release);
        self.busy.store(true, .release);
        self.worker = std.Thread.spawn(.{}, workerMain, .{self}) catch |e| {
            self.busy.store(false, .release);
            return e;
        };
    }

    pub fn cancel(self: *Chat) void {
        self.cancel_flag.store(true, .release);
    }

    /// Main thread: forget the conversation (when idle).
    pub fn clear(self: *Chat) void {
        if (self.isBusy()) return;
        self.poll();
        for (self.entries.items) |*e| e.text.deinit(self.gpa);
        self.entries.clearRetainingCapacity();
        self.history.clearRetainingCapacity();
        _ = self.hist_arena.reset(.retain_capacity);
        if (self.cc_session) |sid| self.gpa.free(sid);
        self.cc_session = null;
    }

    // ---------------------------------------------------------------- worker

    fn onText(ctx: ?*anyopaque, delta: []const u8) void {
        const self: *Chat = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.entries.items.len == 0) return;
        const last = &self.entries.items[self.entries.items.len - 1];
        if (last.role != .assistant) return;
        last.text.appendSlice(self.gpa, delta) catch {};
    }

    fn isCancelled(ctx: ?*anyopaque) bool {
        const self: *Chat = @ptrCast(@alignCast(ctx));
        return self.cancel_flag.load(.acquire);
    }

    fn workerMain(self: *Chat) void {
        defer self.finished.store(true, .release);
        defer self.busy.store(false, .release);
        self.runTurn() catch |e| {
            var buf: [128]u8 = undefined;
            self.addEntry(.err, std.fmt.bufPrint(&buf, "chat failed: {s}", .{@errorName(e)}) catch "chat failed");
        };
    }

    fn runTurn(self: *Chat) !void {
        if (self.usesClaudeCode()) return self.runClaudeTurn();
        const key = try self.resolveKey();
        const provider = std.meta.stringToEnum(llm.Provider, self.settings.getKey("agent.provider").?.choice) orelse .anthropic;
        const cfg: llm.Config = .{
            .provider = provider,
            .model = self.settings.getKey("agent.model").?.string,
            .endpoint = self.settings.getKey("agent.endpoint").?.string,
            .api_key = key,
        };
        log.info("chat: turn {d} with {s} {s}", .{ self.turns + 1, @tagName(provider), cfg.model });
        var begin = try self.bridge.call("_begin_turn", "{}");
        begin.deinit(self.gpa);
        defer {
            if (self.bridge.call("_end_turn", "{}")) |r| {
                var rr = r;
                rr.deinit(self.gpa);
            } else |_| {}
        }
        self.turns += 1;
        var rounds: u32 = 0;
        while (rounds < 12) : (rounds += 1) {
            if (self.cancel_flag.load(.acquire)) {
                self.addEntry(.status, "stopped");
                return;
            }
            var arena_state = std.heap.ArenaAllocator.init(self.gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            self.addEntry(.assistant, "");
            const sink: llm.Sink = .{ .ctx = self, .on_text = onText, .cancelled = isCancelled };
            var err_text: []const u8 = "";
            // snapshot of the history for this request (the worker is the only writer while busy)
            self.mutex.lockUncancelable(self.io);
            const hist = try arena.dupe(llm.Message, self.history.items);
            self.mutex.unlock(self.io);
            log.info("chat: request {d} ({d} messages)", .{ rounds + 1, hist.len });
            const turn = llm.complete(arena, self.io, cfg, self.system_prompt, hist, sink, &err_text) catch |e| switch (e) {
                error.Cancelled => {
                    self.addEntry(.status, "stopped");
                    return;
                },
                error.OutOfMemory => return e,
                else => {
                    self.dropEmptyAssistant();
                    var buf: [1024]u8 = undefined;
                    self.addEntry(.err, std.fmt.bufPrint(&buf, "{s}", .{if (err_text.len > 0) err_text else @errorName(e)}) catch "request failed");
                    return;
                },
            };
            log.info("chat: reply {d} chars, {d} tool call(s), stop {s}", .{ turn.text.len, turn.calls.len, @tagName(turn.stop) });
            if (turn.text.len == 0) self.dropEmptyAssistant();
            // record the assistant message
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                const ha = self.hist_arena.allocator();
                const calls = try ha.alloc(llm.ToolCall, turn.calls.len);
                for (turn.calls, 0..) |c, i| calls[i] = .{ .id = try ha.dupe(u8, c.id), .name = try ha.dupe(u8, c.name), .args_json = try ha.dupe(u8, c.args_json) };
                try self.history.append(self.gpa, .{ .assistant = .{ .text = try ha.dupe(u8, turn.text), .calls = calls } });
            }
            if (turn.calls.len == 0) {
                if (turn.stop == .max_tokens) self.addEntry(.status, "(reply cut off at the token limit)");
                return;
            }
            // execute the tool calls on the main thread
            const results = try arena.alloc(llm.ToolResult, turn.calls.len);
            for (turn.calls, 0..) |c, i| {
                self.showCall(c);
                var r = self.bridge.call(c.name, c.args_json) catch |e| {
                    results[i] = .{ .id = c.id, .name = c.name, .text = @errorName(e), .is_error = true };
                    continue;
                };
                defer r.deinit(self.gpa);
                self.showResult(c, r);
                const text = try arena.dupe(u8, r.json);
                var image: ?[]const u8 = null;
                if (r.image) |png_bytes| {
                    const enc = std.base64.standard.Encoder;
                    const b64 = try arena.alloc(u8, enc.calcSize(png_bytes.len));
                    _ = enc.encode(b64, png_bytes);
                    image = b64;
                }
                results[i] = .{ .id = c.id, .name = c.name, .text = if (image != null) "image attached" else text, .is_error = r.is_error, .image_b64 = image };
            }
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                const ha = self.hist_arena.allocator();
                const owned = try ha.alloc(llm.ToolResult, results.len);
                for (results, 0..) |r, i| owned[i] = .{
                    .id = try ha.dupe(u8, r.id),
                    .name = try ha.dupe(u8, r.name),
                    .text = try ha.dupe(u8, r.text),
                    .is_error = r.is_error,
                    .image_b64 = if (r.image_b64) |b| try ha.dupe(u8, b) else null,
                };
                try self.history.append(self.gpa, .{ .tool_results = owned });
            }
        }
        self.addEntry(.status, "(stopped after 12 tool rounds)");
    }

    // ---- claude-code route

    /// Text from Claude Code: appended to the current assistant entry, or starts one.
    fn ccOnText(ctx: ?*anyopaque, delta: []const u8) void {
        const self: *Chat = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        const last_is_assistant = self.entries.items.len > 0 and self.entries.items[self.entries.items.len - 1].role == .assistant;
        self.mutex.unlock(self.io);
        if (last_is_assistant) onText(ctx, delta) else self.addEntry(.assistant, delta);
    }

    fn ccOnTool(ctx: ?*anyopaque, name: []const u8, input_json: []const u8) void {
        const self: *Chat = @ptrCast(@alignCast(ctx));
        self.dropEmptyAssistant();
        const short = if (std.mem.startsWith(u8, name, "mcp__zigmol__")) name["mcp__zigmol__".len..] else name;
        self.showCall(.{ .id = "", .name = short, .args_json = input_json });
    }

    fn ccOnResult(ctx: ?*anyopaque, text: []const u8, is_error: bool) void {
        const self: *Chat = @ptrCast(@alignCast(ctx));
        self.dropEmptyAssistant();
        var buf: [600]u8 = undefined;
        const n = @min(text.len, 400);
        self.addEntry(if (is_error) .err else .status, std.fmt.bufPrint(&buf, "  {s}{s}", .{ text[0..n], if (text.len > n) "…" else "" }) catch "  …");
    }

    fn runClaudeTurn(self: *Chat) !void {
        const exe = self.exe_path orelse {
            self.addEntry(.err, "cannot locate the zigmol executable for the MCP server");
            return;
        };
        const socket = self.socket_path orelse {
            self.addEntry(.err, "the MCP socket is disabled (setting agent.mcp_enabled); the claude-code route needs it");
            return;
        };
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var mcp: std.Io.Writer.Allocating = .init(arena);
        try mcp.writer.print("{{\"mcpServers\":{{\"zigmol\":{{\"type\":\"stdio\",\"command\":{f},\"args\":[\"mcp\"],\"env\":{{\"ZIGMOL_SOCKET\":{f}}}}}}}}}", .{ std.json.fmt(exe, .{}), std.json.fmt(socket, .{}) });
        const prompt = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const last = self.history.items[self.history.items.len - 1];
            break :blk try arena.dupe(u8, last.user);
        };
        log.info("chat: turn {d} through Claude Code{s}", .{ self.turns + 1, if (self.cc_session != null) " (resumed session)" else "" });
        var begin = try self.bridge.call("_begin_turn", "{}");
        begin.deinit(self.gpa);
        defer {
            if (self.bridge.call("_end_turn", "{}")) |r| {
                var rr = r;
                rr.deinit(self.gpa);
            } else |_| {}
        }
        self.turns += 1;
        const sink: claude_code.Sink = .{ .ctx = self, .on_text = ccOnText, .on_tool_use = ccOnTool, .on_tool_result = ccOnResult, .cancelled = isCancelled };
        var result = claude_code.runTurn(self.gpa, self.io, .{
            .cmd = self.claudeCommand(),
            .prompt = prompt,
            .system_prompt = self.system_prompt,
            .resume_id = self.cc_session,
            .mcp_config = mcp.written(),
            .model = self.settings.getKey("agent.claude_model").?.string,
        }, sink) catch |e| {
            self.dropEmptyAssistant();
            var buf: [256]u8 = undefined;
            self.addEntry(.err, std.fmt.bufPrint(&buf, "cannot run Claude Code ({s}): {s}", .{ self.claudeCommand(), if (e == error.FileNotFound) "not found; install it or set agent.claude_command" else @errorName(e) }) catch "cannot run Claude Code");
            return;
        };
        defer if (result.session_id) |sid| self.gpa.free(sid);
        self.dropEmptyAssistant();
        if (result.session_id) |sid| {
            if (self.cc_session) |old| self.gpa.free(old);
            self.cc_session = try self.gpa.dupe(u8, sid);
        }
        if (result.cancelled) {
            self.addEntry(.status, "stopped");
            return;
        }
        if (result.is_error) {
            self.addEntry(.err, result.errorText());
            // a failed login shows up here: re-probe so the login box reappears
            self.startClaudeTask(.status);
        }
    }

    fn dropEmptyAssistant(self: *Chat) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.entries.items.len == 0) return;
        const last = &self.entries.items[self.entries.items.len - 1];
        if (last.role == .assistant and last.text.items.len == 0) {
            last.text.deinit(self.gpa);
            _ = self.entries.pop();
        }
    }

    /// Transcript line for a tool call: the commands themselves for run_commands, else name + args.
    fn showCall(self: *Chat, c: llm.ToolCall) void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        if (std.mem.eql(u8, c.name, "run_commands")) {
            if (std.json.parseFromSliceLeaky(std.json.Value, arena, c.args_json, .{})) |v| {
                if (v == .object) if (v.object.get("commands")) |cmds| if (cmds == .array) {
                    for (cmds.array.items) |item| if (item == .string) {
                        var buf: [1100]u8 = undefined;
                        self.addEntry(.tool, std.fmt.bufPrint(&buf, "> {s}", .{item.string}) catch "> …");
                    };
                    return;
                };
            } else |_| {}
        }
        var buf: [1200]u8 = undefined;
        self.addEntry(.tool, std.fmt.bufPrint(&buf, "{s} {s}", .{ c.name, if (c.args_json.len > 400) c.args_json[0..400] else c.args_json }) catch c.name);
    }

    fn showResult(self: *Chat, c: llm.ToolCall, r: tools.Result) void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        if (r.is_error) {
            var buf: [600]u8 = undefined;
            self.addEntry(.err, std.fmt.bufPrint(&buf, "{s}: {s}", .{ c.name, r.json }) catch "tool error");
            return;
        }
        if (std.mem.eql(u8, c.name, "run_commands")) {
            if (std.json.parseFromSliceLeaky(std.json.Value, arena, r.json, .{})) |v| {
                if (v == .object) if (v.object.get("results")) |rs| if (rs == .array) {
                    for (rs.array.items) |item| {
                        if (item != .object) continue;
                        const ok = if (item.object.get("ok")) |o| o == .bool and o.bool else false;
                        const msg = item.object.get(if (ok) "message" else "error") orelse continue;
                        if (msg != .string) continue;
                        var buf: [600]u8 = undefined;
                        self.addEntry(if (ok) .status else .err, std.fmt.bufPrint(&buf, "  {s}", .{msg.string}) catch "  …");
                    }
                    return;
                };
            } else |_| {}
        }
        if (r.image != null) {
            self.addEntry(.status, "  (view captured and sent to the model)");
            return;
        }
        var buf: [400]u8 = undefined;
        const n = @min(r.json.len, 300);
        self.addEntry(.status, std.fmt.bufPrint(&buf, "  {s}{s}", .{ r.json[0..n], if (r.json.len > n) "…" else "" }) catch "  …");
    }

    /// API key: `agent.api_key_command` output, else the provider's environment variable.
    fn resolveKey(self: *Chat) ![]const u8 {
        if (self.key) |k| return k;
        // keys entered in the chat tab (or remembered in credentials.json) come first
        if (self.credSlot(self.settings.getKey("agent.provider").?.choice).*) |k| {
            self.key = try self.gpa.dupe(u8, k);
            self.key_state = .ok;
            return self.key.?;
        }
        const cmd = self.settings.getKey("agent.api_key_command").?.string;
        if (cmd.len > 0) {
            var argv: std.ArrayList([]const u8) = .empty;
            defer argv.deinit(self.gpa);
            var it = std.mem.tokenizeScalar(u8, cmd, ' ');
            while (it.next()) |a| try argv.append(self.gpa, a);
            const res = std.process.run(self.gpa, self.io, .{ .argv = argv.items, .stdout_limit = .limited(64 * 1024), .stderr_limit = .limited(4096) }) catch |e| {
                var buf: [256]u8 = undefined;
                self.addEntry(.err, std.fmt.bufPrint(&buf, "agent.api_key_command failed: {s}", .{@errorName(e)}) catch "api key command failed");
                self.key_state = .missing;
                return error.NoApiKey;
            };
            defer self.gpa.free(res.stdout);
            defer self.gpa.free(res.stderr);
            const trimmed = std.mem.trim(u8, res.stdout, " \t\r\n");
            if (trimmed.len == 0) {
                self.addEntry(.err, "agent.api_key_command printed nothing");
                self.key_state = .missing;
                return error.NoApiKey;
            }
            self.key = try self.gpa.dupe(u8, trimmed);
            self.key_state = .ok;
            return self.key.?;
        }
        const provider = self.settings.getKey("agent.provider").?.choice;
        const var_name: []const u8 = if (std.mem.eql(u8, provider, "openai")) "OPENAI_API_KEY" else "ANTHROPIC_API_KEY";
        if (self.env.get(var_name)) |v| if (v.len > 0) {
            self.key = try self.gpa.dupe(u8, v);
            self.key_state = .ok;
            return self.key.?;
        };
        // an OpenAI-compatible local server may need no key at all
        if (self.settings.getKey("agent.endpoint").?.string.len > 0) {
            self.key = try self.gpa.dupe(u8, "none");
            self.key_state = .ok;
            return self.key.?;
        }
        var buf: [256]u8 = undefined;
        self.addEntry(.err, std.fmt.bufPrint(&buf, "no API key: log in from the chat tab, set {s}, or `setting agent.api_key_command <command>`", .{var_name}) catch "no API key");
        self.key_state = .missing;
        return error.NoApiKey;
    }

    /// Forget the cached key (after settings change).
    pub fn resetKey(self: *Chat) void {
        if (self.isBusy()) return;
        if (self.key) |k| self.gpa.free(k);
        self.key = null;
        self.key_state = .unknown;
        self.probeKey();
        self.login_message = "";
    }
};

fn buildSystemPrompt(gpa: std.mem.Allocator, help: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa,
        \\You are the assistant built into zigmol, a molecular structure viewer. You control the
        \\viewer only through tools; never claim to have changed the view without calling run_commands.
        \\Work in short steps: inspect with get_scene / query when the request depends on what is
        \\loaded, run the commands, then reply briefly (one or two sentences) in the user's language.
        \\Command syntax (verb + atom specifier + arguments; a missing specifier means the current
        \\selection, or everything):
        \\{s}
        \\Specifier examples: /A:10-50@CA, ligand, protein & ligand :< 5 (residues within 5 Å of a ligand),
        \\~solvent, #2. Representations: sticks, spheres, ballstick, lines, cartoon (surface is not yet
        \\rendered). Colors: names, #rrggbb, or schemes bychain, byelement, byhetero, bfactor, rainbow,
        \\hydrophobic, electrostatic, plddt. Irreversible commands (save, close, quit) need the user's
        \\explicit approval before you call run_commands with confirm=true.
    , .{help});
}

test "system prompt embeds the command help" {
    const p = try buildSystemPrompt(std.testing.allocator, "color [spec] <color>  Color atoms");
    defer std.testing.allocator.free(p);
    try std.testing.expect(std.mem.indexOf(u8, p, "color [spec] <color>") != null);
    try std.testing.expect(std.mem.indexOf(u8, p, "confirm=true") != null);
}

test "chat tab login remembers the key in credentials.json" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    var settings = Settings.init(gpa, io);
    defer settings.deinit();
    try settings.attach(dir);
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    var bridge = Bridge.init(gpa, io);
    defer bridge.deinit();
    {
        var chat = Chat.init(gpa, io, &bridge, &settings, &env);
        defer chat.deinit();
        chat.probeKey();
        try std.testing.expectEqual(KeyState.missing, chat.key_state);
        chat.login("sk-test-123", true);
        try std.testing.expectEqual(KeyState.ok, chat.key_state);
        try std.testing.expectEqualStrings("sk-test-123", try chat.resolveKey());
    }
    // a new session finds the remembered key; the file is private
    var creds_path: [std.fs.max_path_bytes]u8 = undefined;
    const cp = try std.fmt.bufPrint(&creds_path, "{s}/credentials.json", .{dir});
    const text = try std.Io.Dir.cwd().readFileAlloc(io, cp, gpa, .limited(4096));
    defer gpa.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "sk-test-123") != null);
    if (@import("builtin").os.tag != .windows) {
        const st = try std.Io.Dir.cwd().statFile(io, cp, .{});
        try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(@intFromEnum(st.permissions) & 0o777)));
    }
    var chat2 = Chat.init(gpa, io, &bridge, &settings, &env);
    defer chat2.deinit();
    chat2.probeKey();
    try std.testing.expectEqual(KeyState.ok, chat2.key_state);
    chat2.logout();
    try std.testing.expectEqual(KeyState.missing, chat2.key_state);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, cp, .{}));
}
