//! Hand-off of tool calls from worker threads (IPC connections, the chat
//! worker) to the main thread, which is the only one allowed to touch the
//! scene (docs/SPEC.md §4). Workers block in `call` until the main loop drains
//! the queue; `wake` nudges the event loop so a sleeping GUI reacts at once.
const std = @import("std");
const tools = @import("tools.zig");

pub const Request = struct {
    tool: []const u8,
    args: []const u8,
    result: ?tools.Result = null,
    done: bool = false,
};

/// A closure to run on the main thread (plugins' host API calls).
pub const Job = struct {
    func: *const fn (ctx: ?*anyopaque) void,
    ctx: ?*anyopaque,
    done: bool = false,
};

pub const Bridge = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    queue: std.ArrayList(*Request) = .empty,
    jobs: std.ArrayList(*Job) = .empty,
    /// Called (from any thread) after a request is queued; the app posts an empty GLFW event.
    wake: ?*const fn () void = null,
    /// Statistics for the footer.
    calls: u32 = 0,

    pub fn init(gpa: std.mem.Allocator, io: std.Io) Bridge {
        return .{ .io = io, .gpa = gpa };
    }

    pub fn deinit(self: *Bridge) void {
        self.queue.deinit(self.gpa);
        self.jobs.deinit(self.gpa);
    }

    /// Worker side: run `func(ctx)` on the main thread and wait for it.
    pub fn runOnMain(self: *Bridge, func: *const fn (ctx: ?*anyopaque) void, ctx: ?*anyopaque) void {
        var job: Job = .{ .func = func, .ctx = ctx };
        self.mutex.lockUncancelable(self.io);
        self.jobs.append(self.gpa, &job) catch {
            self.mutex.unlock(self.io);
            return;
        };
        self.mutex.unlock(self.io);
        if (self.wake) |w| w();
        self.mutex.lockUncancelable(self.io);
        while (!job.done) self.cond.waitUncancelable(self.io, &self.mutex);
        self.mutex.unlock(self.io);
    }

    /// Worker side: run `tool` on the main thread and wait for its result (gpa-owned).
    pub fn call(self: *Bridge, tool: []const u8, args: []const u8) !tools.Result {
        var req: Request = .{ .tool = tool, .args = args };
        self.mutex.lockUncancelable(self.io);
        try self.queue.append(self.gpa, &req);
        self.mutex.unlock(self.io);
        if (self.wake) |w| w();
        self.mutex.lockUncancelable(self.io);
        while (!req.done) self.cond.waitUncancelable(self.io, &self.mutex);
        self.mutex.unlock(self.io);
        return req.result orelse error.NoResult;
    }

    /// Main thread: execute every queued request. Returns the number handled.
    /// Main thread: run queued jobs only (plugin host calls). Returns the number handled.
    pub fn drainJobs(self: *Bridge) usize {
        var handled: usize = 0;
        while (true) {
            self.mutex.lockUncancelable(self.io);
            const job: ?*Job = if (self.jobs.items.len > 0) self.jobs.orderedRemove(0) else null;
            self.mutex.unlock(self.io);
            const j = job orelse break;
            j.func(j.ctx);
            self.mutex.lockUncancelable(self.io);
            j.done = true;
            self.cond.broadcast(self.io);
            self.mutex.unlock(self.io);
            handled += 1;
        }
        return handled;
    }

    pub fn drain(self: *Bridge, host: tools.Host) usize {
        var handled: usize = self.drainJobs();
        while (true) {
            self.mutex.lockUncancelable(self.io);
            const req: ?*Request = if (self.queue.items.len > 0) self.queue.orderedRemove(0) else null;
            self.mutex.unlock(self.io);
            const r = req orelse break;
            const result = tools.call(host, self.gpa, r.tool, r.args) catch null;
            self.mutex.lockUncancelable(self.io);
            r.result = result;
            r.done = true;
            self.calls += 1;
            self.cond.broadcast(self.io);
            self.mutex.unlock(self.io);
            handled += 1;
        }
        return handled;
    }

    pub fn pending(self: *Bridge) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.queue.items.len > 0 or self.jobs.items.len > 0;
    }
};

test "bridge hands calls to the draining thread" {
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

    const Worker = struct {
        fn run(b: *Bridge, out: *?tools.Result, done: *std.atomic.Value(bool)) void {
            out.* = b.call("get_command_help", "{}") catch null;
            done.store(true, .release);
        }
    };
    var result: ?tools.Result = null;
    var done = std.atomic.Value(bool).init(false);
    const t = try std.Thread.spawn(.{}, Worker.run, .{ &bridge, &result, &done });
    const host: tools.Host = .{ .engine = &engine, .scene = &scene };
    // play the main loop: drain until the worker has its answer
    while (!done.load(.acquire)) {
        _ = bridge.drain(host);
        std.Thread.yield() catch {};
    }
    t.join();
    try std.testing.expect(result != null);
    defer result.?.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, result.?.json, "help") != null);
}
