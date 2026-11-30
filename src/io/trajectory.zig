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
    const arena = s.allocator();
    const frames = try arena.alloc([]f32, t.frames.items.len);
    for (frames, t.frames.items) |*dst, src| dst.* = try arena.dupe(f32, src);
    s.frames = frames;
    s.current_frame = 0;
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
