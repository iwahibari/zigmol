//! Chat session for the chat tab (docs/SPEC.md §8 経路A): one worker thread per
//! turn talks to the LLM API, streams text into the transcript and executes
//! tool calls on the main thread through the bridge. The commands of one turn
//! form one undo group. The main thread reads the transcript under `mutex`.
const std = @import("std");
const llm = @import("llm.zig");
const tools = @import("tools.zig");
const guide = @import("guide.zig");
const Bridge = @import("bridge.zig").Bridge;
const Settings = @import("../platform/settings.zig").Settings;
const registry = @import("../cmd/registry.zig");
const log = @import("../log.zig");
const claude_code = @import("claude_code.zig");
const copilot = @import("copilot.zig");
const Pty = @import("../terminal/pty.zig").Pty;

pub const Role = enum { user, assistant, tool, status, err };

pub const Entry = struct {
    role: Role,
    text: std.ArrayList(u8) = .empty,
};

pub const KeyState = enum { unknown, ok, missing };

fn containsIgnoreCase(hay: []const u8, needle: []const u8) bool {
    if (needle.len > hay.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return true;
    }
    return false;
}

const TaskKind = enum { status, logout, copilot_login, copilot_user, models };

/// Open a URL in the user's browser (best effort; `ZIGMOL_NO_BROWSER` disables it for tests).
pub fn openBrowser(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, url: []const u8) bool {
    if (env.get("ZIGMOL_NO_BROWSER") != null) return true;
    const argv: []const []const u8 = switch (@import("builtin").os.tag) {
        .windows => &.{ "rundll32", "url.dll,FileProtocolHandler", url },
        .macos => &.{ "open", url },
        else => &.{ "xdg-open", url },
    };
    const res = std.process.run(gpa, io, .{ .argv = argv, .stdout_limit = .limited(4096), .stderr_limit = .limited(4096) }) catch return false;
    gpa.free(res.stdout);
    gpa.free(res.stderr);
    return true;
}

/// A fixed-size copy of a settings string (see Chat.t_*).
const Snap = struct {
    buf: [512]u8 = @splat(0),
    len: usize = 0,
    fn set(s: *Snap, v: []const u8) void {
        s.len = @min(v.len, s.buf.len);
        @memcpy(s.buf[0..s.len], v[0..s.len]);
    }
    fn get(s: *const Snap) []const u8 {
        return s.buf[0..s.len];
    }
};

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
    cc_task_kind: TaskKind = .status,
    cc_task_result: claude_code.Status = .{},
    /// Command snapshot for the task thread (settings are main-thread only).
    cc_task_cmd: [256]u8 = @splat(0),
    /// `claude auth login` running on a hidden pty (chat-tab login without the terminal tab).
    cc_login: ?*Pty = null,
    cc_login_out: std.ArrayList(u8) = .empty,
    cc_login_url: [512]u8 = @splat(0),
    cc_login_url_len: usize = 0,
    cc_login_browser_opened: bool = false,
    cc_login_wants_code: bool = false,
    // ---- GitHub Copilot (device flow)
    cred_copilot: ?[]u8 = null,
    gh_user: [64]u8 = @splat(0),
    gh_user_len: usize = 0,
    /// Device-flow state shared with the task thread (guarded by `mutex`).
    device_user_code: [32]u8 = @splat(0),
    device_user_code_len: usize = 0,
    device_uri: [256]u8 = @splat(0),
    device_uri_len: usize = 0,
    device_message: []const u8 = "",
    device_token: ?[]u8 = null,
    /// Copilot API token cache (worker thread only).
    copilot_token: ?[]u8 = null,
    copilot_api_url: ?[]u8 = null,
    copilot_expires_at: i64 = 0,
    /// Set by `cancelLogin`.
    login_cancel: std.atomic.Value(bool) = .init(false),
    // ---- model list fetched from the provider (`/v1/models`) for the composer's menu
    models_state: enum { none, pending, done } = .none,
    /// Snapshot for the task thread (settings and keys are main-thread only).
    models_task_provider: llm.Provider = .anthropic,
    models_task_endpoint: [512]u8 = @splat(0),
    models_task_key: [512]u8 = @splat(0),
    /// Written by the task thread, moved to `fetched_models` by `pollClaudeTask` (gpa-owned strings).
    models_task_result: std.ArrayList(ModelChoice) = .empty,
    // ---- settings copied by `send` on the main thread; the worker reads only these (the live
    // strings are freed when a setting changes or setting.json is reloaded during a turn)
    t_provider: Snap = .{},
    t_model: Snap = .{},
    t_copilot_model: Snap = .{},
    t_claude_model: Snap = .{},
    t_endpoint: Snap = .{},
    t_claude_cmd: Snap = .{},
    t_key_cmd: Snap = .{},
    /// Worker asks the main thread to re-probe `claude auth status` (after a failed turn).
    cc_recheck: std.atomic.Value(bool) = .init(false),
    fetched_models: std.ArrayList(ModelChoice) = .empty,
    /// Provider/model shown in the footer (copied from settings at init / turn start).
    label: [128]u8 = @splat(0),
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

    pub fn usesCopilot(self: *const Chat) bool {
        return std.mem.eql(u8, self.settings.getKey("agent.provider").?.choice, "copilot");
    }

    pub fn githubUser(self: *const Chat) []const u8 {
        return self.gh_user[0..self.gh_user_len];
    }

    /// Device-flow code to show the user (empty when no login is in progress).
    pub fn deviceCode(self: *const Chat) []const u8 {
        return self.device_user_code[0..self.device_user_code_len];
    }

    pub fn deviceUri(self: *const Chat) []const u8 {
        return self.device_uri[0..self.device_uri_len];
    }

    pub fn loginInProgress(self: *const Chat) bool {
        return self.cc_login != null or (self.cc_task != null and (self.cc_task_kind == .copilot_login));
    }

    fn githubUrl(self: *const Chat) []const u8 {
        return self.env.get("ZIGMOL_GITHUB_URL") orelse copilot.default_github_url;
    }

    fn githubApiUrl(self: *const Chat) []const u8 {
        return self.env.get("ZIGMOL_GITHUB_API_URL") orelse copilot.default_api_url;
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
        defer self.cc_task_done.store(true, .release);
        switch (self.cc_task_kind) {
            .status, .logout => {
                const cmd = std.mem.sliceTo(&self.cc_task_cmd, 0);
                if (self.cc_task_kind == .logout) claude_code.logout(self.gpa, self.io, cmd);
                self.cc_task_result = claude_code.status(self.gpa, self.io, cmd);
            },
            .copilot_login => self.copilotLoginMain(),
            .copilot_user => self.copilotUserMain(),
            .models => self.modelsMain(),
        }
    }

    /// Task thread: GET the provider's model list into `models_task_result`.
    fn modelsMain(self: *Chat) void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const cfg: llm.Config = .{
            .provider = self.models_task_provider,
            .model = "",
            .endpoint = std.mem.sliceTo(&self.models_task_endpoint, 0),
            .api_key = std.mem.sliceTo(&self.models_task_key, 0),
        };
        const list = llm.listModels(arena, self.io, cfg) catch |e| {
            log.info("chat: model list from {s} unavailable ({s})", .{ @tagName(cfg.provider), @errorName(e) });
            return;
        };
        for (list) |m| {
            const id = self.gpa.dupe(u8, m.id) catch return;
            const name = self.gpa.dupe(u8, m.name) catch {
                self.gpa.free(id);
                return;
            };
            self.models_task_result.append(self.gpa, .{ .id = id, .label = name }) catch {
                self.gpa.free(id);
                self.gpa.free(name);
                return;
            };
        }
        log.info("chat: {d} models listed by {s}", .{ self.models_task_result.items.len, @tagName(cfg.provider) });
    }

    fn freeModels(self: *Chat, list: *std.ArrayList(ModelChoice)) void {
        for (list.items) |m| {
            self.gpa.free(m.id);
            self.gpa.free(m.label);
        }
        list.clearAndFree(self.gpa);
    }

    /// Main thread: start fetching the model list once per provider / key / endpoint
    /// (the menu calls this while open; a change of settings or login resets it).
    /// Claude Code has no list and Copilot's endpoint is not public, so those stay static.
    pub fn requestModels(self: *Chat) void {
        if (self.models_state != .none or self.cc_task != null) return;
        if (self.usesClaudeCode() or self.usesCopilot()) return;
        const provider_name = self.settings.getKey("agent.provider").?.choice;
        const provider = std.meta.stringToEnum(llm.Provider, provider_name) orelse return;
        const endpoint = self.settings.getKey("agent.endpoint").?.string;
        // the key as `resolveKey` would find it, without running agent.api_key_command
        const var_name: []const u8 = if (provider == .openai) "OPENAI_API_KEY" else "ANTHROPIC_API_KEY";
        const key: []const u8 = self.key orelse self.credSlot(provider_name).* orelse (self.env.get(var_name) orelse (if (endpoint.len > 0) "none" else return));
        if (key.len == 0 or key.len >= self.models_task_key.len or endpoint.len >= self.models_task_endpoint.len) return;
        self.models_task_provider = provider;
        @memset(&self.models_task_endpoint, 0);
        @memcpy(self.models_task_endpoint[0..endpoint.len], endpoint);
        @memset(&self.models_task_key, 0);
        @memcpy(self.models_task_key[0..key.len], key);
        self.models_state = .pending;
        self.startClaudeTask(.models);
        if (self.cc_task == null) self.models_state = .done;
    }

    /// Models the provider listed (empty until fetched; see `requestModels`).
    pub fn fetchedModels(self: *const Chat) []const ModelChoice {
        return self.fetched_models.items;
    }

    pub fn modelsPending(self: *const Chat) bool {
        return self.models_state == .pending;
    }

    /// Forget the fetched list (provider, endpoint or key changed).
    fn resetModels(self: *Chat) void {
        if (self.models_state == .pending) return; // the task thread still owns the snapshot
        self.freeModels(&self.fetched_models);
        self.models_state = .none;
    }

    /// Task thread: GitHub device flow. Publishes the user code early, then polls until authorized.
    fn copilotLoginMain(self: *Chat) void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const dc = copilot.deviceStart(arena, self.io, self.githubUrl()) catch {
            self.setDeviceMessage("Could not reach GitHub to start the login", null, null);
            return;
        };
        self.setDeviceMessage("Enter the code on GitHub (the browser is open); waiting for approval…", dc.user_code, dc.verification_uri);
        _ = openBrowser(self.gpa, self.io, self.env, dc.verification_uri);
        var waited: u32 = 0;
        var interval = dc.interval_s;
        while (waited < dc.expires_in_s) {
            if (self.login_cancel.load(.acquire)) {
                self.setDeviceMessage("Login cancelled", "", null);
                return;
            }
            // sleep in slices so cancel / quit do not wait the whole interval
            var slept_ms: i64 = 0;
            while (slept_ms < @as(i64, interval) * 1000 and !self.login_cancel.load(.acquire)) : (slept_ms += 250) {
                std.Io.Timeout.sleep(.{ .duration = .{ .raw = .fromMilliseconds(250), .clock = .awake } }, self.io) catch {};
            }
            waited += interval;
            const r = copilot.devicePoll(arena, self.io, self.githubUrl(), dc.device_code) catch {
                self.setDeviceMessage("GitHub did not answer the login poll", "", null);
                return;
            };
            switch (r) {
                .pending => {},
                .slow_down => interval += 5,
                .token => |t| {
                    self.mutex.lockUncancelable(self.io);
                    self.device_token = self.gpa.dupe(u8, t) catch null;
                    self.mutex.unlock(self.io);
                    self.setDeviceMessage("Authorized by GitHub", "", null);
                    self.fetchGithubUser(arena, t);
                    return;
                },
                .failed => |why| {
                    self.setDeviceMessage(if (std.mem.indexOf(u8, why, "expired") != null) "The code expired; start the login again" else "GitHub refused the login", "", null);
                    return;
                },
            }
        }
        self.setDeviceMessage("The code expired; start the login again", "", null);
    }

    fn copilotUserMain(self: *Chat) void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        self.mutex.lockUncancelable(self.io);
        const tok = if (self.cred_copilot) |t| (arena_state.allocator().dupe(u8, t) catch null) else null;
        self.mutex.unlock(self.io);
        if (tok) |t| self.fetchGithubUser(arena_state.allocator(), t);
    }

    fn fetchGithubUser(self: *Chat, arena: std.mem.Allocator, token: []const u8) void {
        const name = copilot.userLogin(arena, self.io, self.githubApiUrl(), token) orelse return;
        self.mutex.lockUncancelable(self.io);
        self.gh_user_len = @min(name.len, self.gh_user.len);
        @memcpy(self.gh_user[0..self.gh_user_len], name[0..self.gh_user_len]);
        self.mutex.unlock(self.io);
    }

    fn setDeviceMessage(self: *Chat, msg: []const u8, code: ?[]const u8, uri: ?[]const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.device_message = msg;
        if (code) |cc| {
            self.device_user_code_len = @min(cc.len, self.device_user_code.len);
            @memcpy(self.device_user_code[0..self.device_user_code_len], cc[0..self.device_user_code_len]);
        }
        if (uri) |u| {
            self.device_uri_len = @min(u.len, self.device_uri.len);
            @memcpy(self.device_uri[0..self.device_uri_len], u[0..self.device_uri_len]);
        }
    }

    /// Chat tab: start the GitHub device-flow login for Copilot.
    pub fn startCopilotLogin(self: *Chat) void {
        if (self.cc_task != null) return;
        self.login_cancel.store(false, .release);
        self.device_user_code_len = 0;
        self.device_uri_len = 0;
        self.device_message = "Contacting GitHub…";
        self.login_message = "";
        self.startClaudeTask(.copilot_login);
    }

    pub fn cancelLogin(self: *Chat) void {
        self.login_cancel.store(true, .release);
        if (self.cc_login) |p| {
            p.deinit();
            self.cc_login = null;
            self.login_message = "Login cancelled";
        }
    }

    // ---- Claude login on a hidden pty (no terminal tab needed)

    /// Chat tab: run `claude auth login` on a hidden pty, open the browser URL it prints, forward a pasted code.
    pub fn startClaudeLogin(self: *Chat) void {
        if (self.cc_login != null) return;
        self.cc_login_out.clearRetainingCapacity();
        self.cc_login_url_len = 0;
        self.cc_login_browser_opened = false;
        self.cc_login_wants_code = false;
        const extra = [_][]const u8{ "TERM=dumb", "NO_COLOR=1", "BROWSER=true" };
        // the program (Pty.spawn resolves a bare name on PATH) with its arguments separate
        const p = Pty.spawn(self.gpa, self.io, .{ .shell = self.claudeCommand(), .cwd = ".", .cols = 120, .rows = 40, .env = &extra, .environ = self.env, .args = &.{ "auth", "login" } }) catch |e| {
            self.login_message = if (e == error.Spawn or e == error.OpenPty) "Could not start the Claude Code CLI (is it installed? setting agent.claude_command)" else "Could not start the login";
            return;
        };
        self.cc_login = p;
        self.login_message = "Starting the Claude login…";
    }

    /// Main thread: follow the hidden login: capture the URL, open the browser, notice prompts, detect exit.
    fn pollClaudeLogin(self: *Chat) void {
        const p = self.cc_login orelse return;
        p.drain(&self.cc_login_out) catch {};
        const out = self.cc_login_out.items;
        if (self.cc_login_url_len == 0) {
            if (std.mem.indexOf(u8, out, "https://")) |start| {
                var end = start;
                while (end < out.len and !std.ascii.isWhitespace(out[end]) and out[end] != 0x1b and out[end] != '"' and out[end] != '\'') end += 1;
                const url = out[start..end];
                self.cc_login_url_len = @min(url.len, self.cc_login_url.len);
                @memcpy(self.cc_login_url[0..self.cc_login_url_len], url[0..self.cc_login_url_len]);
            }
        }
        if (self.cc_login_url_len > 0 and !self.cc_login_browser_opened) {
            log.info("chat: the Claude CLI printed its login URL; opening the browser", .{});
            self.cc_login_browser_opened = true;
            _ = openBrowser(self.gpa, self.io, self.env, self.cc_login_url[0..self.cc_login_url_len]);
            self.login_message = "Finish the login in your browser; this box updates when the CLI confirms it";
        }
        if (!self.cc_login_wants_code and (containsIgnoreCase(out, "paste") or containsIgnoreCase(out, "enter the code"))) {
            self.cc_login_wants_code = true;
        }
        if (p.hasExited()) {
            p.drain(&self.cc_login_out) catch {};
            p.deinit();
            self.cc_login = null;
            self.login_message = "Checking the login…";
            log.info("chat: the Claude login process finished; checking the status", .{});
            self.startClaudeTask(.status);
        }
    }

    pub fn claudeLoginUrl(self: *const Chat) []const u8 {
        return self.cc_login_url[0..self.cc_login_url_len];
    }

    pub fn claudeLoginWantsCode(self: *const Chat) bool {
        return self.cc_login != null and self.cc_login_wants_code;
    }

    /// Paste the authorization code into the hidden login.
    pub fn submitClaudeCode(self: *Chat, code: []const u8) void {
        const p = self.cc_login orelse return;
        p.write(std.mem.trim(u8, code, " \t\r\n"));
        p.write("\r");
        self.cc_login_wants_code = false;
        self.login_message = "Code sent; waiting for the CLI…";
    }

    /// Main thread: collect a finished status/logout task.
    fn pollClaudeTask(self: *Chat) void {
        self.pollClaudeLogin();
        if (self.cc_recheck.swap(false, .acquire)) self.startClaudeTask(.status);
        if (self.cc_task == null or !self.cc_task_done.load(.acquire)) return;
        self.cc_task.?.join();
        self.cc_task = null;
        if (self.cc_task_kind == .copilot_login) {
            self.mutex.lockUncancelable(self.io);
            const tok = self.device_token;
            self.device_token = null;
            self.mutex.unlock(self.io);
            if (tok) |t| {
                defer self.gpa.free(t);
                self.setCred("copilot", t);
                self.saveCredentials() catch {};
                if (self.copilot_token) |ct| self.gpa.free(ct);
                self.copilot_token = null;
                self.key_state = .ok;
                self.login_message = "Logged in to GitHub Copilot";
                log.info("chat: GitHub Copilot login completed", .{});
            } else {
                self.key_state = .missing;
                self.login_message = self.device_message;
            }
            self.refreshLabel();
            return;
        }
        if (self.cc_task_kind == .copilot_user) {
            self.refreshLabel();
            return;
        }
        if (self.cc_task_kind == .models) {
            self.freeModels(&self.fetched_models);
            std.mem.swap(std.ArrayList(ModelChoice), &self.fetched_models, &self.models_task_result);
            self.models_state = .done;
            return;
        }
        self.cc_status = self.cc_task_result;
        self.cc_probed = true;
        if (self.cc_status.logged_in) log.info("chat: Claude Code is logged in as {s}", .{self.cc_status.email()}) else if (self.cc_status.problem.len > 0) log.warn("chat: {s}", .{self.cc_status.problem});
        if (self.usesClaudeCode()) {
            self.key_state = if (self.cc_status.logged_in) .ok else .missing;
            self.login_message = if (self.cc_status.problem.len > 0) self.cc_status.problem else if (self.cc_status.logged_in) "Logged in with your Claude subscription" else if (self.cc_task_kind == .logout) "Logged out" else "Not logged in: press Log in with Claude";
            self.refreshLabel();
        }
    }

    /// Re-check the Claude Code login (after `claude auth login` in the terminal tab).
    pub fn recheckClaude(self: *Chat) void {
        self.startClaudeTask(.status);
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
        if (self.cred_copilot) |k| self.gpa.free(k);
        if (self.cc_login) |p| p.deinit();
        self.cc_login_out.deinit(self.gpa);
        self.login_cancel.store(true, .release);
        if (self.cc_task) |t| t.join(); // before freeing what the task may still write
        self.freeModels(&self.fetched_models);
        self.freeModels(&self.models_task_result);
        if (self.device_token) |t| self.gpa.free(t);
        if (self.copilot_token) |t| self.gpa.free(t);
        if (self.copilot_api_url) |u| self.gpa.free(u);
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
        if (std.mem.eql(u8, provider, "openai")) return &self.cred_openai;
        if (std.mem.eql(u8, provider, "copilot")) return &self.cred_copilot;
        return &self.cred_anthropic;
    }

    fn setCred(self: *Chat, provider: []const u8, key: ?[]const u8) void {
        self.resetModels();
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
        for ([_][]const u8{ "anthropic", "openai", "copilot" }) |prov| {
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
        if (self.cred_copilot) |k| {
            try js.objectField("copilot");
            try js.write(k);
        }
        try js.endObject();
        try aw.writer.writeByte('\n');
        const cwd = std.Io.Dir.cwd();
        if (self.cred_anthropic == null and self.cred_openai == null and self.cred_copilot == null) {
            cwd.deleteFile(self.io, path) catch {};
            return;
        }
        var file = try cwd.createFile(self.io, path, .{ .permissions = @fromBackingInt(@intCast(0o600)) });
        defer file.close(self.io);
        try file.writeStreamingAll(self.io, aw.written());
        file.setPermissions(self.io, @fromBackingInt(@intCast(0o600))) catch {};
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
        if (self.usesCopilot()) {
            self.setCred("copilot", null);
            self.saveCredentials() catch {};
            if (self.copilot_token) |t| self.gpa.free(t);
            self.copilot_token = null;
            self.gh_user_len = 0;
            self.key_state = .missing;
            self.login_message = "Logged out (revoke the token at github.com/settings/applications if you like)";
            self.refreshLabel();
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
        if (self.usesCopilot()) {
            self.key_state = if (self.cred_copilot != null) .ok else .missing;
            if (self.cred_copilot != null and self.gh_user_len == 0) self.startClaudeTask(.copilot_user);
            return;
        }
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

    /// `chat <sub> [arg]` from the command layer.
    pub fn hookRun(ctx: *anyopaque, arena: std.mem.Allocator, sub: []const u8, arg: []const u8) anyerror![]const u8 {
        const self: *Chat = @ptrCast(@alignCast(ctx));
        self.poll();
        if (std.mem.eql(u8, sub, "status")) {
            const state: []const u8 = switch (self.key_state) {
                .ok => "logged in",
                .missing => "not logged in",
                .unknown => "not checked yet",
            };
            return std.fmt.allocPrint(arena, "{s} — {s}{s}{s}", .{ self.labelText(), state, if (self.login_message.len > 0) "; " else "", self.login_message });
        }
        if (std.mem.eql(u8, sub, "cancel")) {
            self.cancelLogin();
            return "login cancelled";
        }
        if (std.mem.eql(u8, sub, "code")) {
            if (self.cc_login == null) return error.NoLoginInProgress;
            self.submitClaudeCode(arg);
            return "code sent to the Claude login";
        }
        if (std.mem.eql(u8, sub, "logout")) {
            self.logout();
            return std.fmt.allocPrint(arena, "{s}", .{self.login_message});
        }
        // login
        if (self.usesClaudeCode()) {
            self.startClaudeLogin();
        } else if (self.usesCopilot()) {
            self.startCopilotLogin();
        } else {
            const key = std.mem.trim(u8, arg, " ");
            if (key.len == 0) return error.ApiKeyRequired;
            self.login(key, true);
        }
        return std.fmt.allocPrint(arena, "{s}", .{if (self.login_message.len > 0) self.login_message else "login started"});
    }

    pub fn isBusy(self: *const Chat) bool {
        return self.busy.load(.acquire);
    }

    pub fn labelText(self: *const Chat) []const u8 {
        return self.label[0..self.label_len];
    }

    /// A model offered in the composer's model menu (`id` is what the setting receives).
    pub const ModelChoice = struct { id: []const u8, label: []const u8 };

    const anthropic_models = [_]ModelChoice{
        .{ .id = "claude-fable-5-1", .label = "Claude Fable 5.1" },
        .{ .id = "claude-opus-5-5", .label = "Claude Opus 5.5" },
        .{ .id = "claude-sonnet-5-5", .label = "Claude Sonnet 5.5" },
        .{ .id = "claude-haiku-5-5", .label = "Claude Haiku 5.5" },
    };
    const openai_models = [_]ModelChoice{
        .{ .id = "gpt-5.1", .label = "GPT-5.1" },
        .{ .id = "gpt-5", .label = "GPT-5" },
        .{ .id = "gpt-5-mini", .label = "GPT-5 mini" },
        .{ .id = "gpt-4.1", .label = "GPT-4.1" },
    };
    // Claude Code accepts its own aliases; "" keeps the CLI's default.
    const claude_code_models = [_]ModelChoice{
        .{ .id = "", .label = "default (Claude Code)" },
        .{ .id = "opus", .label = "Opus" },
        .{ .id = "sonnet", .label = "Sonnet" },
        .{ .id = "haiku", .label = "Haiku" },
    };
    const copilot_models = [_]ModelChoice{
        .{ .id = "gpt-4.1", .label = "GPT-4.1" },
        .{ .id = "gpt-5", .label = "GPT-5" },
        .{ .id = "gpt-5-mini", .label = "GPT-5 mini" },
        .{ .id = "claude-sonnet-4.5", .label = "Claude Sonnet 4.5" },
        .{ .id = "gemini-2.5-pro", .label = "Gemini 2.5 Pro" },
    };

    /// The setting key that holds the model for the current provider.
    pub fn modelKey(self: *const Chat) []const u8 {
        if (self.usesCopilot()) return "agent.copilot_model";
        if (self.usesClaudeCode()) return "agent.claude_model";
        return "agent.model";
    }

    /// Models suggested for the current provider (any other id can be typed in the menu).
    pub fn modelChoices(self: *const Chat) []const ModelChoice {
        const provider = self.settings.getKey("agent.provider").?.choice;
        if (std.mem.eql(u8, provider, "copilot")) return &copilot_models;
        if (std.mem.eql(u8, provider, "claude-code")) return &claude_code_models;
        if (std.mem.eql(u8, provider, "openai")) return &openai_models;
        return &anthropic_models;
    }

    /// The model id the current provider will be asked for.
    pub fn currentModel(self: *const Chat) []const u8 {
        return self.settings.getKey(self.modelKey()).?.string;
    }

    fn refreshLabel(self: *Chat) void {
        const provider = self.settings.getKey("agent.provider").?.choice;
        const model = self.settings.getKey("agent.model").?.string;
        const text = if (std.mem.eql(u8, provider, "copilot"))
            (if (self.gh_user_len > 0) std.fmt.bufPrint(&self.label, "GitHub Copilot: {s} · {s}", .{ self.githubUser(), self.settings.getKey("agent.copilot_model").?.string }) catch "GitHub Copilot" else std.fmt.bufPrint(&self.label, "GitHub Copilot · {s}", .{self.settings.getKey("agent.copilot_model").?.string}) catch "GitHub Copilot")
        else if (std.mem.eql(u8, provider, "claude-code")) blk: {
            const cc_model = self.settings.getKey("agent.claude_model").?.string;
            const who = if (self.cc_status.logged_in) self.cc_status.email() else "Claude Code";
            break :blk if (cc_model.len > 0) std.fmt.bufPrint(&self.label, "Claude subscription: {s} · {s}", .{ who, cc_model }) catch "Claude subscription" else std.fmt.bufPrint(&self.label, "Claude subscription: {s}", .{who}) catch "Claude subscription";
        } else std.fmt.bufPrint(&self.label, "{s}: {s}", .{ provider, model }) catch "agent";
        // a fallback literal (bufPrint ran out of room) must land in the buffer the UI reads
        if (text.ptr != @as([*]const u8, &self.label)) @memcpy(self.label[0..text.len], text);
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
        self.snapshotSettings();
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

    /// Main thread: copy the agent settings a turn needs (see the t_* fields).
    pub fn snapshotSettings(self: *Chat) void {
        self.t_provider.set(self.settings.getKey("agent.provider").?.choice);
        self.t_model.set(self.settings.getKey("agent.model").?.string);
        self.t_copilot_model.set(self.settings.getKey("agent.copilot_model").?.string);
        self.t_claude_model.set(self.settings.getKey("agent.claude_model").?.string);
        self.t_endpoint.set(self.settings.getKey("agent.endpoint").?.string);
        self.t_claude_cmd.set(self.settings.getKey("agent.claude_command").?.string);
        self.t_key_cmd.set(self.settings.getKey("agent.api_key_command").?.string);
    }

    /// Worker: the Claude Code executable from the snapshot.
    fn turnClaudeCommand(self: *const Chat) []const u8 {
        const cmd = self.t_claude_cmd.get();
        return if (cmd.len > 0) cmd else "claude";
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

    /// Worker: a valid Copilot API token (exchanged from the GitHub token, cached until it expires).
    fn resolveCopilotToken(self: *Chat) ![]const u8 {
        const now = std.Io.Clock.real.now(self.io).toSeconds();
        if (self.copilot_token) |t| if (self.copilot_expires_at - 60 > now) return t;
        self.mutex.lockUncancelable(self.io);
        const gh = self.cred_copilot;
        self.mutex.unlock(self.io);
        const gh_token = gh orelse {
            self.addEntry(.err, "not logged in to GitHub Copilot: press Log in with GitHub in the chat tab");
            self.key_state = .missing;
            return error.NoApiKey;
        };
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const tok = copilot.exchange(arena_state.allocator(), self.io, self.githubApiUrl(), gh_token) catch {
            self.addEntry(.err, "GitHub refused the Copilot token (no Copilot subscription on this account, or the login expired: log in again)");
            self.key_state = .missing;
            return error.NoApiKey;
        };
        if (self.copilot_token) |t| self.gpa.free(t);
        if (self.copilot_api_url) |u| self.gpa.free(u);
        self.copilot_token = try self.gpa.dupe(u8, tok.token);
        self.copilot_api_url = try self.gpa.dupe(u8, tok.api_url);
        self.copilot_expires_at = tok.expires_at;
        self.key_state = .ok;
        return self.copilot_token.?;
    }

    fn runTurn(self: *Chat) !void {
        if (std.mem.eql(u8, self.t_provider.get(), "claude-code")) return self.runClaudeTurn();
        const provider = std.meta.stringToEnum(llm.Provider, self.t_provider.get()) orelse .anthropic;
        const key = if (provider == .copilot) try self.resolveCopilotToken() else try self.resolveKey();
        const cfg: llm.Config = .{
            .provider = provider,
            .model = if (provider == .copilot) self.t_copilot_model.get() else self.t_model.get(),
            .endpoint = if (provider == .copilot) (self.copilot_api_url orelse "") else self.t_endpoint.get(),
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
            .cmd = self.turnClaudeCommand(),
            .prompt = prompt,
            .system_prompt = self.system_prompt,
            .resume_id = self.cc_session,
            .mcp_config = mcp.written(),
            .model = self.t_claude_model.get(),
        }, sink) catch |e| {
            self.dropEmptyAssistant();
            var buf: [256]u8 = undefined;
            self.addEntry(.err, std.fmt.bufPrint(&buf, "cannot run Claude Code ({s}): {s}", .{ self.turnClaudeCommand(), if (e == error.FileNotFound) "not found; install it or set agent.claude_command" else @errorName(e) }) catch "cannot run Claude Code");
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
            // a failed login shows up here: ask the main thread to re-probe so the login box reappears
            self.cc_recheck.store(true, .release);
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
        if (self.credSlot(self.t_provider.get()).*) |k| {
            self.key = try self.gpa.dupe(u8, k);
            self.key_state = .ok;
            return self.key.?;
        }
        const cmd = self.t_key_cmd.get();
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
        const provider = self.t_provider.get();
        const var_name: []const u8 = if (std.mem.eql(u8, provider, "openai")) "OPENAI_API_KEY" else "ANTHROPIC_API_KEY";
        if (self.env.get(var_name)) |v| if (v.len > 0) {
            self.key = try self.gpa.dupe(u8, v);
            self.key_state = .ok;
            return self.key.?;
        };
        // an OpenAI-compatible local server may need no key at all
        if (self.t_endpoint.get().len > 0) {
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
        self.resetModels();
        self.probeKey();
        self.refreshLabel();
        self.login_message = "";
    }
};

fn buildSystemPrompt(gpa: std.mem.Allocator, help: []const u8) ![]u8 {
    // The same guide agents read from AGENTS.md (embedded at build time), then the exact
    // command syntax from the registry, so the prompt never lags behind the viewer.
    return std.fmt.allocPrint(gpa,
        \\You are the assistant built into zigmol, a molecular structure viewer. You control the
        \\viewer only through tools; never claim to have changed the view without calling run_commands.
        \\Work in short steps: inspect with get_scene / query when the request depends on what is
        \\loaded, run the commands, check with capture_view when the look matters, then reply briefly
        \\(one or two sentences) in the user's language. Irreversible commands (save, close, quit)
        \\need the user's explicit approval before you call run_commands with confirm=true.
        \\
        \\# Guide
        \\{s}
        \\# Command syntax (verb + atom specifier + arguments; a missing specifier means the current
        \\selection, or everything)
        \\{s}
    , .{ guide.essentials, help });
}

test "system prompt embeds the command help" {
    const p = try buildSystemPrompt(std.testing.allocator, "color [spec] <color>  Color atoms");
    defer std.testing.allocator.free(p);
    try std.testing.expect(std.mem.indexOf(u8, p, "color [spec] <color>") != null);
    try std.testing.expect(std.mem.indexOf(u8, p, "confirm=true") != null);
    // the guide: tools table, specifiers and recipes from AGENTS.md
    try std.testing.expect(std.mem.indexOf(u8, p, "## Recipes") != null);
    try std.testing.expect(std.mem.indexOf(u8, p, "glow ligand") != null);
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
        chat.snapshotSettings();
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
        try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(@backingInt(st.permissions) & 0o777)));
    }
    var chat2 = Chat.init(gpa, io, &bridge, &settings, &env);
    defer chat2.deinit();
    chat2.probeKey();
    try std.testing.expectEqual(KeyState.ok, chat2.key_state);
    chat2.logout();
    try std.testing.expectEqual(KeyState.missing, chat2.key_state);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, cp, .{}));
}
