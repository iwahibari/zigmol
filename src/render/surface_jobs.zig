//! Background molecular-surface builds (docs/SPEC.md §7: "生成はワーカースレッド").
//! The app submits a snapshot of the atoms to surface; a thread runs
//! `surface.build`; the finished mesh is collected on the main thread with
//! `poll`. Results are tagged with a key (the structure) and a generation so a
//! stale build is dropped when the atoms changed again meanwhile.
const std = @import("std");
const surface = @import("surface.zig");

pub const Job = struct {
    key: usize,
    gen: u32,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),
    pos: [][3]f32,
    radius: []f32,
    atom: []u32,
    params: surface.Params,
    mesh: surface.Mesh = .{},
    err: ?anyerror = null,
    ms: f64 = 0,
};

pub const Completed = struct { key: usize, gen: u32, mesh: surface.Mesh, ms: f64, failed: bool };

pub const Jobs = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    jobs: std.ArrayList(*Job) = .empty,

    pub fn init(gpa: std.mem.Allocator, io: std.Io) Jobs {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(self: *Jobs) void {
        for (self.jobs.items) |j| self.destroy(j);
        self.jobs.deinit(self.gpa);
    }

    fn destroy(self: *Jobs, j: *Job) void {
        if (j.thread) |t| t.join();
        j.mesh.deinit(self.gpa);
        self.gpa.free(j.pos);
        self.gpa.free(j.radius);
        self.gpa.free(j.atom);
        self.gpa.destroy(j);
    }

    /// Submit a build; the slices are copied. Earlier jobs with the same key are left to
    /// finish but their results are discarded by the caller (generation mismatch).
    pub fn submit(self: *Jobs, key: usize, gen: u32, pos: []const [3]f32, radius: []const f32, atom: []const u32, params: surface.Params) !void {
        const j = try self.gpa.create(Job);
        errdefer self.gpa.destroy(j);
        j.* = .{ .key = key, .gen = gen, .pos = try self.gpa.dupe([3]f32, pos), .radius = &.{}, .atom = &.{}, .params = params };
        errdefer self.gpa.free(j.pos);
        j.radius = try self.gpa.dupe(f32, radius);
        errdefer self.gpa.free(j.radius);
        j.atom = try self.gpa.dupe(u32, atom);
        errdefer self.gpa.free(j.atom);
        try self.jobs.append(self.gpa, j);
        j.thread = std.Thread.spawn(.{}, run, .{ j, self.gpa, self.io }) catch |e| {
            _ = self.jobs.pop();
            return e;
        };
    }

    fn run(j: *Job, gpa: std.mem.Allocator, io: std.Io) void {
        const t0 = now(io);
        j.mesh = surface.build(gpa, .{ .pos = j.pos, .radius = j.radius, .atom = j.atom }, j.params) catch |e| blk: {
            j.err = e;
            break :blk .{};
        };
        j.ms = now(io) - t0;
        j.done.store(true, .release);
    }

    fn now(io: std.Io) f64 {
        const ts = std.Io.Clock.awake.now(io);
        return @as(f64, @floatFromInt(ts.nanoseconds)) / 1e6;
    }

    /// Any build still running?
    pub fn pending(self: *const Jobs) bool {
        for (self.jobs.items) |j| if (!j.done.load(.acquire)) return true;
        return false;
    }

    /// Take one finished job (the caller owns the mesh), or null.
    pub fn poll(self: *Jobs) ?Completed {
        for (self.jobs.items, 0..) |j, i| {
            if (!j.done.load(.acquire)) continue;
            if (j.thread) |t| t.join();
            j.thread = null;
            const out: Completed = .{ .key = j.key, .gen = j.gen, .mesh = j.mesh, .ms = j.ms, .failed = j.err != null };
            j.mesh = .{};
            self.destroy(j);
            _ = self.jobs.orderedRemove(i);
            return out;
        }
        return null;
    }
};
