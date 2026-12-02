//! Plugin manager (docs/SPEC.md §9): discovers `plugin.toml` + `.wasm` pairs,
//! asks for permissions once, runs each plugin on its own worker thread inside
//! a WAMR sandbox, and implements the host API callbacks on the main thread.
//! A plugin that traps or exceeds its instruction budget is reported in the
//! log and the plugin tab; zigmol keeps running.
const std = @import("std");
const runtime = @import("runtime.zig");
const manifest = @import("manifest.zig");
const host = @import("host.zig");
const Bridge = @import("../agent/bridge.zig").Bridge;
const Engine = @import("../cmd/engine.zig").Engine;
const Scene = @import("../core/scene.zig").Scene;
const settings_mod = @import("../platform/settings.zig");
const Settings = settings_mod.Settings;
const structure = @import("../core/structure.zig");
const log = @import("../log.zig");
const c = @import("c");

pub const Status = enum(u8) { pending_permission, loading, ready, failed, unloaded };

const Job = union(enum) {
    init,
    command: struct { index: u32, args: []u8 },
    event: struct { id: i32, value: f32 },
    stop,
};

pub const CommandRef = struct { plugin: *Plugin, index: u32, name: []u8, desc: []u8 };

pub const Plugin = struct {
    mgr: *Manager,
    dir: []u8,
    man: manifest.Manifest,
    wasm: []u8,
    status: std.atomic.Value(u8) = .init(@backingInt(Status.loading)),
    err_buf: [256]u8 = @splat(0),
    binding: host.Binding,
    // worker side
    thread: ?std.Thread = null,
    inst: std.atomic.Value(?*runtime.Instance) = .init(null),
    /// True while the worker runs plugin code.
    busy: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),
    queue: std.ArrayList(Job) = .empty,
    qmutex: std.Io.Mutex = .init,
    qcond: std.Io.Condition = .init,
    // main-thread side
    commands: std.ArrayList(*CommandRef) = .empty,
    panel: std.ArrayList(host.Widget) = .empty,
    geometry: std.ArrayList(host.GeometryBatch) = .empty,
    calls: u32 = 0,
    failures: u32 = 0,

    pub fn getStatus(p: *const Plugin) Status {
        return @fromBackingInt(@intCast(p.status.load(.acquire)));
    }

    fn setStatus(p: *Plugin, s: Status) void {
        p.status.store(@backingInt(s), .release);
    }

    pub fn errorText(p: *const Plugin) []const u8 {
        return std.mem.sliceTo(&p.err_buf, 0);
    }

    fn setError(p: *Plugin, comptime fmt: []const u8, args: anytype) void {
        @memset(&p.err_buf, 0);
        _ = std.fmt.bufPrint(p.err_buf[0 .. p.err_buf.len - 1], fmt, args) catch {};
        p.setStatus(.failed);
    }

    pub fn name(p: *const Plugin) []const u8 {
        return p.man.name;
    }

    fn push(p: *Plugin, job: Job) void {
        p.qmutex.lockUncancelable(p.mgr.io);
        p.queue.append(p.mgr.gpa, job) catch {};
        p.qcond.signal(p.mgr.io);
        p.qmutex.unlock(p.mgr.io);
    }

    // ---- worker thread

    fn workerMain(p: *Plugin) void {
        defer p.finished.store(true, .release);
        const mgr = p.mgr;
        p.busy.store(true, .release);
        const inst = runtime.Instance.load(mgr.gpa, p.wasm, .{ .memory_mb = p.man.memory_limit_mb }, &p.binding) catch |e| {
            p.setError("cannot load {s}: {s}", .{ p.man.entry, @errorName(e) });
            p.busy.store(false, .release);
            return;
        };
        p.inst.store(inst, .release);
        defer {
            p.inst.store(null, .release);
            inst.deinit();
        }
        if (inst.hasExport("zm_init")) {
            _ = inst.call("zm_init", &.{}) catch {
                p.setError("zm_init trapped: {s}", .{inst.lastError()});
                mgr.logFrom(p, .err, inst.lastError());
                p.busy.store(false, .release);
                return;
            };
        }
        p.setStatus(.ready);
        p.busy.store(false, .release);
        while (true) {
            p.qmutex.lockUncancelable(mgr.io);
            while (p.queue.items.len == 0) p.qcond.waitUncancelable(mgr.io, &p.qmutex);
            const job = p.queue.orderedRemove(0);
            p.busy.store(true, .release);
            p.qmutex.unlock(mgr.io);
            defer p.busy.store(false, .release);
            switch (job) {
                .stop => return,
                .init => {},
                .command => |cmd| {
                    defer mgr.gpa.free(cmd.args);
                    p.runCommand(inst, cmd.index, cmd.args);
                },
                .event => |ev| {
                    if (!inst.hasExport("zm_event")) continue;
                    p.calls += 1;
                    _ = inst.call("zm_event", &.{ @bitCast(ev.id), @bitCast(ev.value) }) catch {
                        p.failures += 1;
                        mgr.logFrom(p, .err, inst.lastError());
                    };
                },
            }
        }
    }

    fn runCommand(p: *Plugin, inst: *runtime.Instance, index: u32, args: []const u8) void {
        const mgr = p.mgr;
        if (!inst.hasExport("zm_run")) {
            mgr.logFrom(p, .err, "plugin registers commands but exports no zm_run");
            return;
        }
        const mem = inst.alloc(@max(args.len, 1)) catch {
            mgr.logFrom(p, .err, "out of plugin memory");
            return;
        };
        defer inst.free(mem.addr);
        @memcpy(mem.host[0..args.len], args);
        p.calls += 1;
        _ = inst.call("zm_run", &.{ index, mem.addr, @intCast(args.len) }) catch {
            p.failures += 1;
            var buf: [320]u8 = undefined;
            mgr.logFrom(p, .err, std.fmt.bufPrint(&buf, "command failed: {s}", .{inst.lastError()}) catch "command failed");
        };
    }
};

pub const Manager = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    bridge: *Bridge,
    engine: *Engine,
    settings: *Settings,
    plugins: std.ArrayList(*Plugin) = .empty,
    /// Unloaded plugins whose worker threads have not exited yet.
    graveyard: std.ArrayList(*Plugin) = .empty,
    /// Set when any plugin geometry changed (the renderer re-uploads).
    geometry_dirty: bool = false,
    /// Set when the plugin tab should redraw.
    changed: bool = false,
    runtime_ok: bool = false,
    /// The user's plugins folder (`plugin rescan`), gpa-owned.
    home_dir: ?[]u8 = null,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, bridge: *Bridge, engine: *Engine, settings: *Settings, log_level: runtime.LogLevel) Manager {
        var m: Manager = .{ .gpa = gpa, .io = io, .bridge = bridge, .engine = engine, .settings = settings };
        runtime.init(&host.natives, log_level) catch |e| {
            log.err("plugins: WAMR init failed: {s}", .{@errorName(e)});
            return m;
        };
        m.runtime_ok = true;
        return m;
    }

    pub fn deinit(self: *Manager) void {
        for (self.plugins.items) |p| self.retire(p);
        self.plugins.deinit(self.gpa);
        for (self.graveyard.items) |p| self.release(p);
        self.graveyard.deinit(self.gpa);
        if (self.home_dir) |d| self.gpa.free(d);
    }

    /// Remember and scan the user's plugins folder.
    pub fn scanHome(self: *Manager, dir: []const u8) void {
        if (self.home_dir) |d| self.gpa.free(d);
        self.home_dir = self.gpa.dupe(u8, dir) catch null;
        self.scan(dir, false);
    }

    /// True when no plugin is loading or running code (host-side queues may still need a drain).
    pub fn idle(self: *Manager) bool {
        self.poll();
        for (self.plugins.items) |p| {
            if (p.getStatus() == .loading) return false;
            if (p.busy.load(.acquire)) return false;
            p.qmutex.lockUncancelable(self.io);
            const n = p.queue.items.len;
            p.qmutex.unlock(self.io);
            if (n > 0) return false;
        }
        return true;
    }

    /// Main thread: serve host calls until every plugin is idle or `timeout_ms` passes.
    pub fn waitIdle(self: *Manager, timeout_ms: u64) bool {
        var waited: u64 = 0;
        while (!self.idle()) {
            _ = self.bridge.drainJobs();
            if (waited >= timeout_ms) return false;
            std.Io.Timeout.sleep(.{ .duration = .{ .raw = .fromMilliseconds(2), .clock = .awake } }, self.io) catch {};
            waited += 2;
        }
        _ = self.bridge.drainJobs();
        return true;
    }

    /// `plugin <sub> <arg>` from the command layer (engine hook).
    pub fn hookRun(ctx: *anyopaque, arena: std.mem.Allocator, sub: []const u8, arg: []const u8) anyerror![]const u8 {
        const self: *Manager = @ptrCast(@alignCast(ctx));
        if (std.mem.eql(u8, sub, "list")) {
            var aw: std.Io.Writer.Allocating = .init(arena);
            if (self.plugins.items.len == 0) try aw.writer.writeAll("no plugins loaded");
            for (self.plugins.items, 0..) |p, i| {
                var pb: [256]u8 = undefined;
                try aw.writer.print("{s}{s} {s}  [{s}]  permissions: {s}", .{ if (i > 0) "\n" else "", p.name(), p.man.version, @tagName(p.getStatus()), p.man.permissionText(&pb) });
                if (p.errorText().len > 0) try aw.writer.print("  ({s})", .{p.errorText()});
            }
            return aw.written();
        }
        if (std.mem.eql(u8, sub, "rescan")) {
            const dir = self.home_dir orelse return error.NoPluginsFolder;
            self.scan(dir, false);
            return std.fmt.allocPrint(arena, "rescanned {s}: {d} plugin(s)", .{ dir, self.plugins.items.len });
        }
        if (std.mem.eql(u8, sub, "load")) {
            try self.loadDir(arg, false);
            const p = self.plugins.items[self.plugins.items.len - 1];
            return std.fmt.allocPrint(arena, "{s} {s}: {s}", .{ p.name(), p.man.version, if (p.getStatus() == .pending_permission) "waiting for permission approval (plugin tab or `plugin approve`)" else "loaded" });
        }
        const p = self.find(arg) orelse return error.NoSuchPlugin;
        if (std.mem.eql(u8, sub, "unload")) {
            self.unload(p);
            return std.fmt.allocPrint(arena, "{s} unloaded", .{arg});
        }
        if (std.mem.eql(u8, sub, "reload")) {
            self.reload(p);
            return std.fmt.allocPrint(arena, "{s} reloaded", .{arg});
        }
        if (std.mem.eql(u8, sub, "approve")) {
            if (p.getStatus() != .pending_permission and p.getStatus() != .unloaded) return error.AlreadyRunning;
            self.approve(p);
            return std.fmt.allocPrint(arena, "{s}: permissions approved", .{arg});
        }
        if (std.mem.eql(u8, sub, "deny")) {
            self.deny(p);
            return std.fmt.allocPrint(arena, "{s}: permissions denied", .{arg});
        }
        return error.UnknownSubcommand;
    }

    /// Load every `<dir>/*/plugin.toml` (already loaded names are replaced).
    pub fn scan(self: *Manager, dir: []const u8, auto_approve: bool) void {
        const cwd = std.Io.Dir.cwd();
        var d = cwd.openDir(self.io, dir, .{ .iterate = true }) catch return;
        defer d.close(self.io);
        var it = d.iterate();
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        while (it.next(self.io) catch null) |entry| {
            if (entry.kind != .directory and entry.kind != .sym_link) continue;
            const sub = std.fmt.bufPrint(&path_buf, "{s}{c}{s}", .{ dir, std.fs.path.sep, entry.name }) catch continue;
            self.loadDir(sub, auto_approve) catch |e| log.warn("plugins: {s}: {s}", .{ sub, @errorName(e) });
        }
    }

    /// Load one plugin directory. `auto_approve` grants the declared permissions without asking.
    pub fn loadDir(self: *Manager, dir: []const u8, auto_approve: bool) !void {
        if (!self.runtime_ok) return error.RuntimeUnavailable;
        const cwd = std.Io.Dir.cwd();
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const toml_path = try std.fmt.bufPrint(&pb, "{s}{c}plugin.toml", .{ dir, std.fs.path.sep });
        const toml = try cwd.readFileAlloc(self.io, toml_path, self.gpa, .limited(1 << 20));
        defer self.gpa.free(toml);
        var diag: manifest.Diag = .{};
        var man = manifest.parse(self.gpa, toml, &diag) catch |e| {
            if (e == error.Syntax) log.err("plugins: {s} line {d}: {s}", .{ toml_path, diag.line, diag.msg });
            return e;
        };
        errdefer man.deinit(self.gpa);
        if (man.api != host.api_version) {
            log.err("plugins: {s} needs api {d}; this zigmol provides {d}", .{ man.name, man.api, host.api_version });
            return error.ApiMismatch;
        }
        for (man.unknown_permissions.items) |perm| log.warn("plugins: {s} asks for unknown permission '{s}' (ignored)", .{ man.name, perm });
        if (man.has(.file) or man.has(.network)) log.warn("plugins: {s}: file/network access is not available in API v1", .{man.name});
        // replace a plugin of the same name
        for (self.plugins.items, 0..) |p, i| if (std.mem.eql(u8, p.name(), man.name)) {
            self.retire(p);
            _ = self.plugins.orderedRemove(i);
            break;
        };
        var wb: [std.fs.max_path_bytes]u8 = undefined;
        const wasm_path = try std.fmt.bufPrint(&wb, "{s}{c}{s}", .{ dir, std.fs.path.sep, man.entry });
        const wasm = try cwd.readFileAlloc(self.io, wasm_path, self.gpa, .limited(256 << 20));
        errdefer self.gpa.free(wasm);

        const p = try self.gpa.create(Plugin);
        errdefer self.gpa.destroy(p);
        p.* = .{ .mgr = self, .dir = try self.gpa.dupe(u8, dir), .man = man, .wasm = wasm, .binding = undefined };
        p.binding = .{ .plugin = p, .vt = &vtable, .gpa = self.gpa };
        try self.plugins.append(self.gpa, p);
        self.changed = true;
        if (auto_approve or self.isApproved(p)) {
            self.start(p);
        } else {
            p.setStatus(.pending_permission);
            log.info("plugins: {s} {s} waits for permission approval in the plugin tab", .{ man.name, man.version });
        }
    }

    fn approvalKey(p: *const Plugin, buf: []u8) []const u8 {
        var perms: [256]u8 = undefined;
        return std.fmt.bufPrint(buf, "{s}@{s}", .{ p.name(), p.man.permissionText(&perms) }) catch "";
    }

    fn isApproved(self: *Manager, p: *const Plugin) bool {
        if (p.man.permissions.count() == 0) return true;
        var kb: [320]u8 = undefined;
        const key = approvalKey(p, &kb);
        const approved = (self.settings.getKey("plugins.approved") orelse return false).string;
        var it = std.mem.splitScalar(u8, approved, ';');
        while (it.next()) |item| if (std.mem.eql(u8, std.mem.trim(u8, item, " "), key)) return true;
        return false;
    }

    /// Approve the declared permissions (remembered in setting.json) and start the plugin.
    pub fn approve(self: *Manager, p: *Plugin) void {
        var kb: [320]u8 = undefined;
        const key = approvalKey(p, &kb);
        const current = (self.settings.getKey("plugins.approved") orelse settings_mod.Value{ .string = "" }).string;
        var cmd: [1024]u8 = undefined;
        const line = std.fmt.bufPrint(&cmd, "setting plugins.approved \"{s}{s}{s}\"", .{ current, if (current.len > 0) ";" else "", key }) catch return;
        _ = self.engine.run(.gui, line);
        self.start(p);
    }

    pub fn deny(self: *Manager, p: *Plugin) void {
        p.setError("permissions denied", .{});
        p.setStatus(.unloaded);
        self.changed = true;
    }

    fn start(self: *Manager, p: *Plugin) void {
        p.setStatus(.loading);
        p.thread = std.Thread.spawn(.{}, Plugin.workerMain, .{p}) catch |e| {
            p.setError("cannot start thread: {s}", .{@errorName(e)});
            return;
        };
        log.info("plugins: {s} {s} loaded ({d} KB wasm, memory limit {d} MB)", .{ p.name(), p.man.version, p.wasm.len / 1024, p.man.memory_limit_mb });
        self.changed = true;
    }

    /// Take the plugin out of service at once: its commands, panel and geometry go away now;
    /// the worker is told to stop and the memory is released by `poll` once the thread has exited
    /// (a runaway plugin may spin until its instruction budget trips, which must not block the UI).
    fn retire(self: *Manager, p: *Plugin) void {
        if (p.inst.load(.acquire)) |inst| inst.terminate();
        if (p.thread != null) p.push(.stop);
        p.setStatus(.unloaded);
        for (p.commands.items) |cr| {
            self.engine.removeDynamic(cr);
            self.gpa.free(cr.name);
            self.gpa.free(cr.desc);
            self.gpa.destroy(cr);
        }
        p.commands.clearRetainingCapacity();
        for (p.panel.items) |*w| w.deinit(self.gpa);
        p.panel.clearRetainingCapacity();
        for (p.geometry.items) |g| self.gpa.free(g.data);
        p.geometry.clearRetainingCapacity();
        self.geometry_dirty = true;
        self.changed = true;
        self.graveyard.append(self.gpa, p) catch self.release(p);
    }

    /// Free a retired plugin whose worker has exited (or never started).
    fn release(self: *Manager, p: *Plugin) void {
        if (p.thread) |t| {
            while (!p.finished.load(.acquire)) {
                _ = self.bridge.drainJobs();
                std.Thread.yield() catch {};
            }
            t.join();
        }
        for (p.commands.items) |cr| {
            self.gpa.free(cr.name);
            self.gpa.free(cr.desc);
            self.gpa.destroy(cr);
        }
        p.commands.deinit(self.gpa);
        for (p.panel.items) |*w| w.deinit(self.gpa);
        p.panel.deinit(self.gpa);
        for (p.geometry.items) |g| self.gpa.free(g.data);
        p.geometry.deinit(self.gpa);
        for (p.queue.items) |job| if (job == .command) self.gpa.free(job.command.args);
        p.queue.deinit(self.gpa);
        p.man.deinit(self.gpa);
        self.gpa.free(p.wasm);
        self.gpa.free(p.dir);
        self.gpa.destroy(p);
    }

    /// Main thread, once per frame: free retired plugins whose threads have finished.
    pub fn poll(self: *Manager) void {
        var i: usize = 0;
        while (i < self.graveyard.items.len) {
            const p = self.graveyard.items[i];
            if (p.thread == null or p.finished.load(.acquire)) {
                self.release(p);
                _ = self.graveyard.swapRemove(i);
            } else i += 1;
        }
    }

    pub fn unload(self: *Manager, p: *Plugin) void {
        for (self.plugins.items, 0..) |q, i| if (q == p) {
            log.info("plugins: {s} unloaded", .{p.name()});
            self.retire(p);
            _ = self.plugins.orderedRemove(i);
            return;
        };
    }

    pub fn reload(self: *Manager, p: *Plugin) void {
        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = @min(p.dir.len, dir_buf.len);
        @memcpy(dir_buf[0..n], p.dir[0..n]);
        const was_approved = self.isApproved(p) or p.getStatus() == .ready or p.getStatus() == .failed;
        self.unload(p);
        self.loadDir(dir_buf[0..n], was_approved) catch |e| log.err("plugins: reload failed: {s}", .{@errorName(e)});
    }

    pub fn find(self: *Manager, name: []const u8) ?*Plugin {
        for (self.plugins.items) |p| if (std.mem.eql(u8, p.name(), name)) return p;
        return null;
    }

    /// Panel interaction from the plugin tab (main thread) → plugin worker.
    pub fn panelEvent(self: *Manager, p: *Plugin, id: i32, value: f32) void {
        _ = self;
        if (p.getStatus() != .ready) return;
        p.push(.{ .event = .{ .id = id, .value = value } });
    }

    /// Every geometry batch of every plugin (for the renderer).
    pub fn eachGeometry(self: *Manager, ctx: anytype, comptime f: fn (@TypeOf(ctx), host.GeometryBatch) void) void {
        for (self.plugins.items) |p| for (p.geometry.items) |g| f(ctx, g);
    }

    fn logFrom(self: *Manager, p: *Plugin, level: host.LogLevel, msg: []const u8) void {
        // runs on the worker: hop to the main thread (the log is not thread-safe)
        const Ctx = struct { mgr: *Manager, p: *Plugin, level: host.LogLevel, msg: []const u8 };
        var ctx: Ctx = .{ .mgr = self, .p = p, .level = level, .msg = msg };
        self.bridge.runOnMain(struct {
            fn run(raw: ?*anyopaque) void {
                const x: *Ctx = @ptrCast(@alignCast(raw));
                hostLog(x.p, x.level, x.msg);
            }
        }.run, &ctx);
    }

    // ---- host vtable (each entry runs on the worker and hops to the main thread)

    fn onMain(self: *Manager, comptime Ctx: type, ctx: *Ctx, comptime f: fn (*Ctx) void) void {
        self.bridge.runOnMain(struct {
            fn run(raw: ?*anyopaque) void {
                f(@ptrCast(@alignCast(raw)));
            }
        }.run, ctx);
    }

    pub const vtable: host.HostVTable = .{
        .log = vtLog,
        .register_command = vtRegisterCommand,
        .atom_count = vtAtomCount,
        .residue_count = vtResidueCount,
        .read_coords = vtReadCoords,
        .read_atom_info = vtReadAtomInfo,
        .read_selection = vtReadSelection,
        .write_colors = vtWriteColors,
        .write_selection = vtWriteSelection,
        .run_command = vtRunCommand,
        .add_geometry = vtAddGeometry,
        .clear_geometry = vtClearGeometry,
        .panel_clear = vtPanelClear,
        .panel_add = vtPanelAdd,
        .has_permission = vtHasPermission,
    };

    fn plug(raw: *anyopaque) *Plugin {
        return @ptrCast(@alignCast(raw));
    }

    fn hostLog(p: *Plugin, level: host.LogLevel, msg: []const u8) void {
        var buf: [1100]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "{s}: {s}", .{ p.name(), msg }) catch msg;
        switch (level) {
            .info => log.command(.plugin, line),
            .warn => log.warn("{s}", .{line}),
            .err => log.err("{s}", .{line}),
        }
        p.mgr.changed = true;
    }

    fn vtLog(raw: *anyopaque, level: host.LogLevel, msg: []const u8) void {
        const p = plug(raw);
        p.mgr.logFrom(p, level, msg);
    }

    fn vtHasPermission(raw: *anyopaque, perm: manifest.Permission) bool {
        return plug(raw).man.has(perm);
    }

    fn vtRegisterCommand(raw: *anyopaque, name: []const u8, desc: []const u8) i32 {
        const p = plug(raw);
        const Ctx = struct { p: *Plugin, name: []const u8, desc: []const u8, result: i32 = -1 };
        var ctx: Ctx = .{ .p = p, .name = name, .desc = desc };
        p.mgr.onMain(Ctx, &ctx, struct {
            fn f(x: *Ctx) void {
                const mgr = x.p.mgr;
                for (x.name) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-')) return;
                if (x.name.len == 0 or mgr.engine.registry.find(x.name) != null) {
                    hostLog(x.p, .err, "command name is empty or shadows a built-in command");
                    return;
                }
                const cr = mgr.gpa.create(CommandRef) catch return;
                cr.* = .{ .plugin = x.p, .index = @intCast(x.p.commands.items.len), .name = mgr.gpa.dupe(u8, x.name) catch {
                    mgr.gpa.destroy(cr);
                    return;
                }, .desc = mgr.gpa.dupe(u8, x.desc) catch "" };
                x.p.commands.append(mgr.gpa, cr) catch return;
                mgr.engine.addDynamic(.{ .name = cr.name, .description = cr.desc, .ctx = cr, .run = dynRun }) catch return;
                x.result = @intCast(cr.index);
                mgr.changed = true;
            }
        }.f);
        return ctx.result;
    }

    /// Engine → plugin: queue the command on the plugin's worker (returns at once).
    fn dynRun(ctx: ?*anyopaque, args: []const u8, out: *[256]u8) ?usize {
        const cr: *CommandRef = @ptrCast(@alignCast(ctx));
        const p = cr.plugin;
        if (p.getStatus() != .ready) {
            const msg = std.fmt.bufPrint(out, "plugin {s} is not running ({s})", .{ p.name(), @tagName(p.getStatus()) }) catch "plugin not running";
            _ = msg;
            return null;
        }
        const copy = p.mgr.gpa.dupe(u8, args) catch return null;
        p.push(.{ .command = .{ .index = cr.index, .args = copy } });
        const msg = std.fmt.bufPrint(out, "{s}: running {s} (plugin thread)", .{ p.name(), cr.name }) catch "running";
        return msg.len;
    }

    fn vtAtomCount(raw: *anyopaque) usize {
        const p = plug(raw);
        const Ctx = struct { p: *Plugin, n: usize = 0 };
        var ctx: Ctx = .{ .p = p };
        p.mgr.onMain(Ctx, &ctx, struct {
            fn f(x: *Ctx) void {
                x.n = if (x.p.mgr.engine.scene.models.items.len > 0) x.p.mgr.engine.scene.models.items[0].atomCount() else 0;
            }
        }.f);
        return ctx.n;
    }

    fn vtResidueCount(raw: *anyopaque) usize {
        const p = plug(raw);
        const Ctx = struct { p: *Plugin, n: usize = 0 };
        var ctx: Ctx = .{ .p = p };
        p.mgr.onMain(Ctx, &ctx, struct {
            fn f(x: *Ctx) void {
                x.n = if (x.p.mgr.engine.scene.models.items.len > 0) x.p.mgr.engine.scene.models.items[0].residues.len else 0;
            }
        }.f);
        return ctx.n;
    }

    fn vtReadCoords(raw: *anyopaque, out: []f32) usize {
        const p = plug(raw);
        const Ctx = struct { p: *Plugin, out: []f32, n: usize = 0 };
        var ctx: Ctx = .{ .p = p, .out = out };
        p.mgr.onMain(Ctx, &ctx, struct {
            fn f(x: *Ctx) void {
                const models = x.p.mgr.engine.scene.models.items;
                if (models.len == 0) return;
                const src = models[0].coords();
                const n = @min(src.len, x.out.len);
                @memcpy(x.out[0..n], src[0..n]);
                x.n = n / 3;
            }
        }.f);
        return ctx.n;
    }

    fn vtReadAtomInfo(raw: *anyopaque, field: host.Field, out: []u8) usize {
        const p = plug(raw);
        const Ctx = struct { p: *Plugin, field: host.Field, out: []u8, n: usize = 0 };
        var ctx: Ctx = .{ .p = p, .field = field, .out = out };
        p.mgr.onMain(Ctx, &ctx, struct {
            fn f(x: *Ctx) void {
                const models = x.p.mgr.engine.scene.models.items;
                if (models.len == 0) return;
                const m = models[0];
                const count = m.atomCount();
                switch (x.field) {
                    .element, .hetero, .secondary_structure => {
                        const n = @min(count, x.out.len);
                        for (0..n) |i| x.out[i] = switch (x.field) {
                            .element => m.atom_element[i],
                            .hetero => @intFromBool(m.atom_hetero[i]),
                            else => @backingInt(m.residueOfAtom(i).ss),
                        };
                        x.n = n;
                    },
                    .residue_index, .chain_index, .residue_seq, .bfactor => {
                        const n = @min(count, x.out.len / 4);
                        for (0..n) |i| {
                            const v: u32 = switch (x.field) {
                                .residue_index => m.atom_residue[i],
                                .chain_index => m.residueOfAtom(i).chain,
                                .residue_seq => @bitCast(m.residueOfAtom(i).seq),
                                else => @bitCast(@as(f32, @floatCast(m.atom_bfactor[i]))),
                            };
                            std.mem.writeInt(u32, x.out[i * 4 ..][0..4], v, .little);
                        }
                        x.n = n;
                    },
                    .atom_name => {
                        const n = @min(count, x.out.len / 4);
                        for (0..n) |i| @memcpy(x.out[i * 4 ..][0..4], &m.atom_name[i]);
                        x.n = n;
                    },
                    .residue_name => {
                        const n = @min(count, x.out.len / 6);
                        for (0..n) |i| @memcpy(x.out[i * 6 ..][0..6], &m.residueOfAtom(i).name);
                        x.n = n;
                    },
                }
            }
        }.f);
        return ctx.n;
    }

    fn vtReadSelection(raw: *anyopaque, out: []u8) usize {
        const p = plug(raw);
        const Ctx = struct { p: *Plugin, out: []u8, n: usize = 0 };
        var ctx: Ctx = .{ .p = p, .out = out };
        p.mgr.onMain(Ctx, &ctx, struct {
            fn f(x: *Ctx) void {
                const models = x.p.mgr.engine.scene.models.items;
                if (models.len == 0) return;
                const m = models[0];
                const n = @min(m.atomCount(), x.out.len);
                for (0..n) |i| x.out[i] = @intFromBool(m.selected.isSet(i));
                x.n = n;
            }
        }.f);
        return ctx.n;
    }

    fn vtWriteColors(raw: *anyopaque, rgba: []const u32) usize {
        const p = plug(raw);
        const Ctx = struct { p: *Plugin, rgba: []const u32, n: usize = 0 };
        var ctx: Ctx = .{ .p = p, .rgba = rgba };
        p.mgr.onMain(Ctx, &ctx, struct {
            fn f(x: *Ctx) void {
                const scene = x.p.mgr.engine.scene;
                if (scene.models.items.len == 0) return;
                const m = scene.models.items[0];
                const n = @min(m.atomCount(), x.rgba.len);
                for (0..n) |i| m.atom_color[i] = @bitCast(x.rgba[i]);
                scene.dirty.colors = true;
                x.n = n;
                var buf: [96]u8 = undefined;
                log.command(.plugin, std.fmt.bufPrint(&buf, "{s}: colored {d} atoms", .{ x.p.name(), n }) catch "colored atoms");
            }
        }.f);
        return ctx.n;
    }

    fn vtWriteSelection(raw: *anyopaque, flags: []const u8) usize {
        const p = plug(raw);
        const Ctx = struct { p: *Plugin, flags: []const u8, n: usize = 0 };
        var ctx: Ctx = .{ .p = p, .flags = flags };
        p.mgr.onMain(Ctx, &ctx, struct {
            fn f(x: *Ctx) void {
                const scene = x.p.mgr.engine.scene;
                if (scene.models.items.len == 0) return;
                const m = scene.models.items[0];
                const n = @min(m.atomCount(), x.flags.len);
                for (0..n) |i| m.selected.setValue(i, x.flags[i] != 0);
                scene.dirty.colors = true;
                x.n = n;
                var buf: [96]u8 = undefined;
                log.command(.plugin, std.fmt.bufPrint(&buf, "{s}: selected {d} atoms", .{ x.p.name(), m.selectedCount() }) catch "selection changed");
            }
        }.f);
        return ctx.n;
    }

    fn vtRunCommand(raw: *anyopaque, cmd: []const u8) i32 {
        const p = plug(raw);
        const Ctx = struct { p: *Plugin, cmd: []const u8, result: i32 = -1 };
        var ctx: Ctx = .{ .p = p, .cmd = cmd };
        p.mgr.onMain(Ctx, &ctx, struct {
            fn f(x: *Ctx) void {
                const o = x.p.mgr.engine.run(.plugin, x.cmd);
                x.result = if (o.ok) @intCast(@min(o.count, std.math.maxInt(i32))) else -1;
            }
        }.f);
        return ctx.result;
    }

    fn vtAddGeometry(raw: *anyopaque, kind: host.Geometry, data: []const f32, color: u32) i32 {
        const p = plug(raw);
        const Ctx = struct { p: *Plugin, kind: host.Geometry, data: []const f32, color: u32, result: i32 = -1 };
        var ctx: Ctx = .{ .p = p, .kind = kind, .data = data, .color = color };
        p.mgr.onMain(Ctx, &ctx, struct {
            fn f(x: *Ctx) void {
                const stride: usize = switch (x.kind) {
                    .lines => 6,
                    .spheres => 4,
                    .triangles => 9,
                };
                const usable = x.data.len - x.data.len % stride;
                if (usable == 0) return;
                var total: usize = 0;
                for (x.p.geometry.items) |g| total += g.data.len;
                if (total + usable > 8 << 20) {
                    hostLog(x.p, .err, "geometry limit (32 MB of floats) reached");
                    return;
                }
                const copy = x.p.mgr.gpa.dupe(f32, x.data[0..usable]) catch return;
                x.p.geometry.append(x.p.mgr.gpa, .{ .kind = x.kind, .data = copy, .color = x.color }) catch {
                    x.p.mgr.gpa.free(copy);
                    return;
                };
                x.p.mgr.geometry_dirty = true;
                x.result = @intCast(usable / stride);
            }
        }.f);
        return ctx.result;
    }

    fn vtClearGeometry(raw: *anyopaque) void {
        const p = plug(raw);
        const Ctx = struct { p: *Plugin };
        var ctx: Ctx = .{ .p = p };
        p.mgr.onMain(Ctx, &ctx, struct {
            fn f(x: *Ctx) void {
                for (x.p.geometry.items) |g| x.p.mgr.gpa.free(g.data);
                x.p.geometry.clearRetainingCapacity();
                x.p.mgr.geometry_dirty = true;
            }
        }.f);
    }

    fn vtPanelClear(raw: *anyopaque) void {
        const p = plug(raw);
        const Ctx = struct { p: *Plugin };
        var ctx: Ctx = .{ .p = p };
        p.mgr.onMain(Ctx, &ctx, struct {
            fn f(x: *Ctx) void {
                for (x.p.panel.items) |*w| w.deinit(x.p.mgr.gpa);
                x.p.panel.clearRetainingCapacity();
                x.p.mgr.changed = true;
            }
        }.f);
    }

    fn vtPanelAdd(raw: *anyopaque, widget: host.Widget) void {
        const p = plug(raw);
        const Ctx = struct { p: *Plugin, widget: host.Widget };
        var ctx: Ctx = .{ .p = p, .widget = widget };
        p.mgr.onMain(Ctx, &ctx, struct {
            fn f(x: *Ctx) void {
                if (x.p.panel.items.len >= 256) {
                    var w = x.widget;
                    w.deinit(x.p.mgr.gpa);
                    return;
                }
                x.p.panel.append(x.p.mgr.gpa, x.widget) catch {
                    var w = x.widget;
                    w.deinit(x.p.mgr.gpa);
                };
                x.p.mgr.changed = true;
            }
        }.f);
    }
};
