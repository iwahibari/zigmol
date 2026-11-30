//! Trajectory files (docs/SPEC.md M7): DCD (CHARMM / NAMD), XTC (GROMACS) and
//! NetCDF (AMBER). Each reader streams one frame at a time from an `std.Io.Reader`
//! and hands back one `f32[3 * atoms]` per frame in Å. A trajectory attaches to a
//! structure with the same atom count (`attach`), replacing its frames.
const std = @import("std");
const Structure = @import("../core/structure.zig").Structure;
pub const dcd = @import("dcd.zig");
pub const xtc = @import("xtc.zig");
pub const netcdf = @import("netcdf.zig");

pub const Format = enum { dcd, xtc, netcdf };

/// Format by file extension (null = not a trajectory).
pub fn detect(path: []const u8) ?Format {
    const ext = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(ext, ".dcd")) return .dcd;
    if (std.ascii.eqlIgnoreCase(ext, ".xtc")) return .xtc;
    if (std.ascii.eqlIgnoreCase(ext, ".nc") or std.ascii.eqlIgnoreCase(ext, ".ncdf") or std.ascii.eqlIgnoreCase(ext, ".netcdf")) return .netcdf;
    return null;
}

pub const Trajectory = struct {
    atoms: usize = 0,
    /// One coordinate array per frame, allocated from the allocator given to `read`.
    frames: std.ArrayList([]f32) = .empty,
    /// Frame times (ps) when the file has them (XTC, NetCDF).
    times: std.ArrayList(f32) = .empty,

    pub fn deinit(t: *Trajectory, a: std.mem.Allocator) void {
        for (t.frames.items) |f| a.free(f);
        t.frames.deinit(a);
        t.times.deinit(a);
        t.* = .{};
    }
};

pub const Error = error{ BadMagic, BadHeader, AtomCountMismatch, FixedAtomsUnsupported, Truncated, Unsupported, OutOfMemory, ReadFailed, EndOfStream };

/// Read every frame. `expect_atoms` (when given) must match the file's atom count.
pub fn read(a: std.mem.Allocator, r: *std.Io.Reader, format: Format, expect_atoms: ?usize) Error!Trajectory {
    var t: Trajectory = .{};
    errdefer t.deinit(a);
    switch (format) {
        .dcd => try dcd.read(a, r, &t),
        .xtc => try xtc.read(a, r, &t),
        .netcdf => try netcdf.read(a, r, &t),
    }
    if (expect_atoms) |n| if (n != t.atoms) return error.AtomCountMismatch;
    return t;
}

/// Read a file from disk (streamed through a 1 MB buffer).
pub fn readFile(a: std.mem.Allocator, io: std.Io, path: []const u8, format: Format, expect_atoms: ?usize) !Trajectory {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const buf = try a.alloc(u8, 1 << 20);
    defer a.free(buf);
    var fr = file.reader(io, buf);
    return read(a, &fr.interface, format, expect_atoms);
}

/// Replace the structure's frames with the trajectory's (copied into its arena).
pub fn attach(s: *Structure, t: *const Trajectory) !void {
    if (t.atoms != s.atomCount()) return error.AtomCountMismatch;
    s.detachTrajectory();
    const arena = s.allocator();
    const frames = try arena.alloc([]f32, t.frames.items.len);
    for (frames, t.frames.items) |*dst, src| dst.* = try arena.dupe(f32, src);
    s.frames = frames;
    s.current_frame = 0;
}

/// Attach an on-disk trajectory: frames are read on demand (`Lazy`). Takes ownership.
pub fn attachLazy(s: *Structure, lz: *Lazy) !void {
    if (lz.atoms != s.atomCount()) return error.AtomCountMismatch;
    s.detachTrajectory();
    s.traj = lz;
    s.current_frame = 0;
}

// ---------------------------------------------------------------- lazy (on-demand) trajectories

/// A trajectory left on disk: the file is indexed once (frame offsets), and frames are read
/// and decoded on demand into a small cache, so memory stays at a few frames however long
/// the file is. Positional reads (not mmap) keep it portable to Windows.
pub const Lazy = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    format: Format,
    atoms: usize,
    frame_count: usize,
    /// Byte offset of every frame (+ one past the last for XTC's variable sizes).
    offsets: []u64,
    /// Frame times (ps) when the format has them; empty otherwise.
    times: []f32,
    dcd: ?dcd.Header = null,
    nc: ?netcdf.Header = null,
    xtc_scratch: xtc.Scratch = .{},
    /// Raw bytes of one frame (reused).
    raw: []u8,
    slots: []Slot,
    stamp: u64 = 0,
    /// Set after a read error so the log is not flooded.
    failed: bool = false,

    const Slot = struct { frame: u32 = std.math.maxInt(u32), stamp: u64 = 0, data: []f32 };

    pub const Options = struct {
        /// Upper bound on cached frames; memory is also capped by `cache_bytes`.
        max_cache_frames: usize = 64,
        cache_bytes: usize = 256 << 20,
    };

    /// Open and index `path`. `expect_atoms` must match when given.
    pub fn open(gpa: std.mem.Allocator, io: std.Io, path: []const u8, format: Format, expect_atoms: ?usize, opts: Options) !*Lazy {
        const file = try std.Io.Dir.cwd().openFile(io, path, .{});
        errdefer file.close(io);
        const size = try file.length(io);
        const buf = try gpa.alloc(u8, 1 << 20);
        defer gpa.free(buf);
        var fr = file.reader(io, buf);
        const r = &fr.interface;

        var offsets: std.ArrayList(u64) = .empty;
        errdefer offsets.deinit(gpa);
        var times: std.ArrayList(f32) = .empty;
        errdefer times.deinit(gpa);
        var atoms: usize = 0;
        var dcd_h: ?dcd.Header = null;
        var nc_h: ?netcdf.Header = null;
        switch (format) {
            .dcd => {
                const h = try dcd.readHeader(r);
                atoms = h.natoms;
                if (h.frame_bytes == 0) return error.BadHeader;
                const n: u64 = (size -| h.data_start) / h.frame_bytes;
                try offsets.ensureTotalCapacity(gpa, @intCast(n + 1));
                for (0..@intCast(n + 1)) |k| offsets.appendAssumeCapacity(h.data_start + @as(u64, k) * h.frame_bytes);
                dcd_h = h;
            },
            .netcdf => {
                const h = try netcdf.readHeader(gpa, r);
                atoms = h.natoms;
                if (h.recsize == 0) return error.BadHeader;
                var n: u64 = h.nrecs orelse (size -| h.coord_begin) / h.recsize;
                // trust the file length over a stale record count (a bogus count must not spin)
                const last_frame_end = h.coord_begin +| h.frameBytes();
                n = if (size < last_frame_end) 0 else @min(n, (size - last_frame_end) / h.recsize + 1);
                try offsets.ensureTotalCapacity(gpa, @intCast(n + 1));
                for (0..@intCast(n + 1)) |k| offsets.appendAssumeCapacity(h.coord_begin + @as(u64, k) * h.recsize);
                if (h.time_begin) |tb| {
                    try times.ensureTotalCapacity(gpa, @intCast(n));
                    var tbuf: [8]u8 = undefined;
                    for (0..@intCast(n)) |k| {
                        const at = tb + @as(u64, k) * h.recsize;
                        const want: usize = if (h.time_double) 8 else 4;
                        const got = try file.readPositionalAll(io, tbuf[0..want], at);
                        if (got != want) break;
                        times.appendAssumeCapacity(if (h.time_double) @floatCast(@as(f64, @bitCast(std.mem.readInt(u64, tbuf[0..8], .big)))) else @bitCast(std.mem.readInt(u32, tbuf[0..4], .big)));
                    }
                    if (times.items.len != n) times.clearRetainingCapacity();
                }
                nc_h = h;
            },
            .xtc => {
                var off: u64 = 0;
                try offsets.append(gpa, 0);
                while (try xtc.scanFrame(r)) |fi| {
                    if (atoms == 0) atoms = fi.natoms else if (atoms != fi.natoms) return error.BadHeader;
                    off += fi.len;
                    try offsets.append(gpa, off);
                    try times.append(gpa, fi.time);
                }
            },
        }
        const frame_count = offsets.items.len - 1;
        if (frame_count == 0 or atoms == 0) return error.Truncated;
        if (expect_atoms) |n| if (n != atoms) return error.AtomCountMismatch;

        const frame_bytes: usize = 12 * atoms;
        const by_mem = @max(2, opts.cache_bytes / @max(frame_bytes, 1));
        const nslots = @max(2, @min(opts.max_cache_frames, @min(by_mem, frame_count)));
        const slots = try gpa.alloc(Slot, nslots);
        var made: usize = 0;
        errdefer for (slots[0..made]) |sl| gpa.free(sl.data);
        for (slots) |*sl| {
            sl.* = .{ .data = try gpa.alloc(f32, 3 * atoms) };
            made += 1;
        }
        var max_raw: u64 = 0;
        for (0..frame_count) |k| max_raw = @max(max_raw, offsets.items[k + 1] - offsets.items[k]);
        if (format == .netcdf) max_raw = nc_h.?.frameBytes();
        const raw = try gpa.alloc(u8, @intCast(max_raw));
        errdefer gpa.free(raw);

        const self = try gpa.create(Lazy);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .file = file,
            .format = format,
            .atoms = atoms,
            .frame_count = frame_count,
            .offsets = try offsets.toOwnedSlice(gpa),
            .times = try times.toOwnedSlice(gpa),
            .dcd = dcd_h,
            .nc = nc_h,
            .raw = raw,
            .slots = slots,
        };
        return self;
    }

    pub fn deinit(self: *Lazy) void {
        const gpa = self.gpa;
        self.file.close(self.io);
        for (self.slots) |sl| gpa.free(sl.data);
        gpa.free(self.slots);
        gpa.free(self.raw);
        gpa.free(self.offsets);
        gpa.free(self.times);
        self.xtc_scratch.deinit(gpa);
        gpa.destroy(self);
    }

    /// Bytes held by the cache and the index.
    pub fn memoryBytes(self: *const Lazy) usize {
        return self.slots.len * 12 * self.atoms + self.raw.len + self.offsets.len * 8;
    }

    /// Coordinates of frame `k` (cached; decoded from the file on a miss). Main thread only.
    pub fn frame(self: *Lazy, k: usize) Error![]f32 {
        if (k >= self.frame_count) return error.Truncated;
        self.stamp += 1;
        var victim: usize = 0;
        for (self.slots, 0..) |*sl, i| {
            if (sl.frame == k) {
                sl.stamp = self.stamp;
                return sl.data;
            }
            if (sl.stamp < self.slots[victim].stamp) victim = i;
        }
        const sl = &self.slots[victim];
        sl.frame = std.math.maxInt(u32);
        const off = self.offsets[k];
        const len: usize = @intCast(if (self.format == .netcdf) self.nc.?.frameBytes() else self.offsets[k + 1] - off);
        const got = self.file.readPositionalAll(self.io, self.raw[0..len], off) catch return error.ReadFailed;
        if (got != len) return error.Truncated;
        switch (self.format) {
            .dcd => try dcd.decodeFrame(self.dcd.?, self.raw[0..len], sl.data),
            .netcdf => try netcdf.decodeFrame(self.nc.?, self.raw[0..len], sl.data),
            .xtc => _ = try xtc.decodeFrame(self.gpa, self.raw[0..len], sl.data, &self.xtc_scratch),
        }
        sl.frame = @intCast(k);
        sl.stamp = self.stamp;
        return sl.data;
    }
};

test "lazy trajectories match the in-memory readers" {
    const fixtures = @import("fixtures");
    const gpa = std.testing.allocator;
    const cases = [_]struct { path: []const u8, fmt: Format, bytes: []const u8 }{
        .{ .path = "tests/fixtures/ala2.xtc", .fmt = .xtc, .bytes = fixtures.ala2_xtc },
        .{ .path = "tests/fixtures/ala2.dcd", .fmt = .dcd, .bytes = fixtures.ala2_dcd },
        .{ .path = "tests/fixtures/ala2.nc", .fmt = .netcdf, .bytes = fixtures.ala2_nc },
    };
    for (cases) |cs| {
        var r = std.Io.Reader.fixed(cs.bytes);
        var mem = try read(gpa, &r, cs.fmt, 22);
        defer mem.deinit(gpa);
        const lz = try Lazy.open(gpa, std.testing.io, cs.path, cs.fmt, 22, .{ .max_cache_frames = 3 });
        defer lz.deinit();
        try std.testing.expectEqual(@as(usize, 501), lz.frame_count);
        try std.testing.expectEqual(@as(usize, 3), lz.slots.len);
        // random access, with the 3-slot cache evicting along the way
        for ([_]usize{ 0, 300, 500, 1, 300, 2, 3, 0 }) |k| {
            try std.testing.expectEqualSlices(f32, mem.frames.items[k], try lz.frame(k));
        }
        if (cs.fmt != .dcd) try std.testing.expectEqual(mem.times.items.len, lz.times.len);
        try std.testing.expectError(error.Truncated, lz.frame(501));
    }
    try std.testing.expectError(error.AtomCountMismatch, Lazy.open(gpa, std.testing.io, "tests/fixtures/ala2.xtc", .xtc, 23, .{}));
}

// ---------------------------------------------------------------- shared helpers

pub fn readU32(r: *std.Io.Reader, endian: std.builtin.Endian) Error!u32 {
    const b = r.takeArray(4) catch |e| return mapErr(e);
    return std.mem.readInt(u32, b, endian);
}

pub fn readI32(r: *std.Io.Reader, endian: std.builtin.Endian) Error!i32 {
    const b = r.takeArray(4) catch |e| return mapErr(e);
    return std.mem.readInt(i32, b, endian);
}

pub fn readF32(r: *std.Io.Reader, endian: std.builtin.Endian) Error!f32 {
    return @bitCast(try readU32(r, endian));
}

pub fn readF64(r: *std.Io.Reader, endian: std.builtin.Endian) Error!f64 {
    const b = r.takeArray(8) catch |e| return mapErr(e);
    return @bitCast(std.mem.readInt(u64, b, endian));
}

/// Read `out.len` f32 values with the given byte order.
pub fn readF32Slice(r: *std.Io.Reader, out: []f32, endian: std.builtin.Endian) Error!void {
    r.readSliceAll(std.mem.sliceAsBytes(out)) catch |e| return mapErr(e);
    if (endian != @import("builtin").cpu.arch.endian()) for (out) |*v| {
        v.* = @bitCast(@byteSwap(@as(u32, @bitCast(v.*))));
    };
}

pub fn skip(r: *std.Io.Reader, n: u64) Error!void {
    r.discardAll64(n) catch |e| return mapErr(e);
}

pub fn mapErr(e: anyerror) Error {
    return switch (e) {
        error.EndOfStream => error.Truncated,
        error.OutOfMemory => error.OutOfMemory,
        else => error.ReadFailed,
    };
}

test "trajectory formats agree on the alanine dipeptide" {
    const fixtures = @import("fixtures");
    const gpa = std.testing.allocator;
    var rx = std.Io.Reader.fixed(fixtures.ala2_xtc);
    var tx = try read(gpa, &rx, .xtc, 22);
    defer tx.deinit(gpa);
    var rd = std.Io.Reader.fixed(fixtures.ala2_dcd);
    var td = try read(gpa, &rd, .dcd, 22);
    defer td.deinit(gpa);
    var rn = std.Io.Reader.fixed(fixtures.ala2_nc);
    var tn = try read(gpa, &rn, .netcdf, 22);
    defer tn.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 501), tx.frames.items.len);
    try std.testing.expectEqual(@as(usize, 501), td.frames.items.len);
    try std.testing.expectEqual(@as(usize, 501), tn.frames.items.len);
    var max_xd: f32 = 0;
    var max_dn: f32 = 0;
    for (tx.frames.items, td.frames.items, tn.frames.items) |fx, fd, fn_| {
        for (fx, fd, fn_) |x, d, n| {
            max_xd = @max(max_xd, @abs(x - d));
            max_dn = @max(max_dn, @abs(d - n));
        }
    }
    // the DCD was written from the XTC (identical values); the NetCDF differs by one XTC quantum (0.01 Å)
    try std.testing.expect(max_xd < 1e-4);
    try std.testing.expect(max_dn < 0.02);
    // the topology file's coordinates are frame 0
    const loader = @import("loader.zig");
    var timing: loader.Timing = .{};
    const s = try loader.parseText(gpa, std.testing.io, "ala2", .pdb, fixtures.ala2_pdb, &timing);
    defer {
        s.deinit();
        gpa.destroy(s);
    }
    try std.testing.expectEqual(@as(usize, 22), s.atomCount());
    for (s.coords(), td.frames.items[0]) |a, b| try std.testing.expect(@abs(a - b) < 0.02);
    try attach(s, &td);
    try std.testing.expectEqual(@as(usize, 501), s.frames.len);
    try std.testing.expect(tx.times.items.len == 501 and tn.times.items.len == 501);
    // wrong atom count is refused
    var rx2 = std.Io.Reader.fixed(fixtures.ala2_xtc);
    try std.testing.expectError(error.AtomCountMismatch, read(gpa, &rx2, .xtc, 23));
}

test "format detection" {
    try std.testing.expectEqual(Format.dcd, detect("run.DCD").?);
    try std.testing.expectEqual(Format.xtc, detect("traj.xtc").?);
    try std.testing.expectEqual(Format.netcdf, detect("mdcrd.nc").?);
    try std.testing.expect(detect("1crn.pdb") == null);
}
