//! Background cartoon builds for trajectory playback: the app snapshots what the
//! builder reads (names, representation, residues, chains, the frame's coordinates),
//! a thread runs `cartoon.buildFrom`, and the mesh is collected on the main thread
//! with `poll` and uploaded one frame late. One job per structure at a time; the
//! generation tells a stale result from the current one. During interpolated playback
//! the snapshot takes the interpolated coordinates (app.lerp_buf), so the cartoon follows
//! the atoms between frames instead of stepping once per trajectory frame.
const std = @import("std");
const cartoon = @import("cartoon.zig");
const Structure = @import("../core/structure.zig").Structure;

pub const Job = struct {
    key: usize,
    gen: u32,
    /// Submission order (the app applies results in this order and drops a late older one).
    seq: u64 = 0,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),
    src: cartoon.Source,
    opts: cartoon.Options,
    mesh: cartoon.Mesh = .{},
    err: ?anyerror = null,
    ms: f64 = 0,
};

pub const Completed = struct { key: usize, gen: u32, seq: u64, mesh: cartoon.Mesh, ms: f64, failed: bool };

pub const Jobs = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    jobs: std.ArrayList(*Job) = .empty,
    next_seq: u64 = 1,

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
        self.gpa.free(j.src.atom_name);
        self.gpa.free(j.src.atom_repr);
        self.gpa.free(j.src.residues);
        self.gpa.free(j.src.chains);
        self.gpa.free(j.src.coords);
        self.gpa.destroy(j);
    }

    /// A job for `key` is still running.
    pub fn inflight(self: *const Jobs, key: usize) bool {
        return self.inflightCount(key) > 0;
    }

    /// Jobs of `key` not yet collected (playback keeps several in flight so that the cartoon
    /// keeps up with the frame rate when one build takes longer than a frame).
    pub fn inflightCount(self: *const Jobs, key: usize) usize {
        var n: usize = 0;
        for (self.jobs.items) |j| if (j.key == key) {
            n += 1;
        };
        return n;
    }

    pub fn pending(self: *const Jobs) bool {
        for (self.jobs.items) |j| if (!j.done.load(.acquire)) return true;
        return false;
    }

    /// Snapshot `s` with `coords` (the positions on screen: during interpolated playback the
    /// blend between two frames, not `s.coords()`, so the cartoon moves as smoothly as the
    /// atoms) and build on a thread.
    pub fn submit(self: *Jobs, key: usize, gen: u32, s: *const Structure, coords: []const f32, opts: cartoon.Options) !void {
        const j = try self.gpa.create(Job);
        errdefer self.gpa.destroy(j);
        j.* = .{ .key = key, .gen = gen, .seq = self.next_seq, .opts = opts, .src = .{ .atom_name = &.{}, .atom_repr = &.{}, .residues = &.{}, .chains = &.{}, .coords = &.{} } };
        self.next_seq += 1;
        errdefer {
            self.gpa.free(j.src.atom_name);
            self.gpa.free(j.src.atom_repr);
            self.gpa.free(j.src.residues);
            self.gpa.free(j.src.chains);
            self.gpa.free(j.src.coords);
        }
        j.src.atom_name = try self.gpa.dupe([4]u8, s.atom_name);
        j.src.atom_repr = try self.gpa.dupe(@TypeOf(s.atom_repr[0]), s.atom_repr);
        j.src.residues = try self.gpa.dupe(@TypeOf(s.residues[0]), s.residues);
        j.src.chains = try self.gpa.dupe(@TypeOf(s.chains[0]), s.chains);
        j.src.coords = try self.gpa.dupe(f32, coords);
        try self.jobs.append(self.gpa, j);
        j.thread = std.Thread.spawn(.{}, run, .{ j, self.gpa, self.io }) catch |e| {
            _ = self.jobs.pop();
            return e;
        };
    }

    fn run(j: *Job, gpa: std.mem.Allocator, io: std.Io) void {
        const t0 = now(io);
        j.mesh = cartoon.buildFrom(gpa, j.src, j.opts) catch |e| blk: {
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

    /// Take one finished job (the caller owns the mesh), or null.
    pub fn poll(self: *Jobs) ?Completed {
        for (self.jobs.items, 0..) |j, i| {
            if (!j.done.load(.acquire)) continue;
            if (j.thread) |t| t.join();
            j.thread = null;
            const out: Completed = .{ .key = j.key, .gen = j.gen, .seq = j.seq, .mesh = j.mesh, .ms = j.ms, .failed = j.err != null };
            j.mesh = .{};
            self.destroy(j);
            _ = self.jobs.orderedRemove(i);
            return out;
        }
        return null;
    }
};
