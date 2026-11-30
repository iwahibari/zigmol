//! NetCDF trajectories (AMBER convention): classic NetCDF-3 files (CDF-1, CDF-2 with
//! 64-bit offsets, CDF-5) read without a NetCDF library. The header lists dimensions,
//! attributes and variables; `coordinates(frame, atom, spatial)` is a record variable,
//! so each frame is one record of all record variables interleaved: frame k's
//! coordinates start at `coord_begin + k * recsize`. Values are big-endian f32 in Å;
//! `time` (ps) is picked up when present.
const std = @import("std");
const traj = @import("trajectory.zig");
const Trajectory = traj.Trajectory;
const Error = traj.Error;

const nc_dimension: u32 = 0x0A;
const nc_variable: u32 = 0x0B;
const nc_attribute: u32 = 0x0C;
const nc_float: u32 = 5;
const nc_double: u32 = 6;

const Dim = struct { name: []const u8, len: u64 };
const Var = struct {
    name: []const u8,
    dims: []const u32,
    nc_type: u32,
    vsize: u64,
    begin: u64,
    record: bool,
};

pub const Header = struct {
    natoms: usize,
    /// Records in the file (null = streaming / unknown: read until the data ends).
    nrecs: ?u64,
    /// Byte offset of frame 0's coordinates and the stride between frames.
    coord_begin: u64,
    recsize: u64,
    /// `time` record variable: offset of record 0 and whether it is a double.
    time_begin: ?u64,
    time_double: bool,
    /// Bytes the header occupied (the reader is positioned here afterwards).
    end: u64,

    pub fn frameBytes(h: Header) u64 {
        return 12 * @as(u64, h.natoms);
    }
};

fn typeSize(t: u32) Error!u64 {
    return switch (t) {
        1, 2, 7 => 1, // byte, char, ubyte
        3, 8 => 2, // short, ushort
        4, 5, 9 => 4, // int, float, uint
        6, 10, 11 => 8, // double, int64, uint64
        else => error.Unsupported,
    };
}

/// Header parser over a reader; tracks the byte position.
const Parser = struct {
    r: *std.Io.Reader,
    pos: u64 = 0,
    offset64: bool,
    cdf5: bool,

    fn u32v(h: *Parser) Error!u32 {
        h.pos += 4;
        return traj.readU32(h.r, .big);
    }
    fn u64v(h: *Parser) Error!u64 {
        h.pos += 8;
        const b = h.r.takeArray(8) catch |e| return traj.mapErr(e);
        return std.mem.readInt(u64, b, .big);
    }
    /// A count field: 32-bit in CDF-1/2, 64-bit in CDF-5.
    fn count(h: *Parser) Error!u64 {
        return if (h.cdf5) try h.u64v() else try h.u32v();
    }
    fn skipBytes(h: *Parser, n: u64) Error!void {
        h.pos += n;
        try traj.skip(h.r, n);
    }
    fn name(h: *Parser, a: std.mem.Allocator) Error![]const u8 {
        const n = try h.count();
        const buf = try a.alloc(u8, @intCast(n));
        h.r.readSliceAll(buf) catch |e| return traj.mapErr(e);
        h.pos += n;
        try h.skipBytes((4 - n % 4) % 4);
        return buf;
    }
    fn attrs(h: *Parser) Error!void {
        const tag = try h.u32v();
        const n = try h.count();
        if (tag != nc_attribute and !(tag == 0 and n == 0)) return error.BadHeader;
        for (0..@intCast(n)) |_| {
            const name_len = try h.count();
            try h.skipBytes(name_len + (4 - name_len % 4) % 4);
            const t = try h.u32v();
            const nelems = try h.count();
            const bytes = nelems * try typeSize(t);
            try h.skipBytes(bytes + (4 - bytes % 4) % 4);
        }
    }
};

/// Parse the header (dimensions, attributes, variables); the reader stops at its end.
pub fn readHeader(a: std.mem.Allocator, r: *std.Io.Reader) Error!Header {
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const magic = r.takeArray(4) catch |e| return traj.mapErr(e);
    if (!std.mem.eql(u8, magic[0..3], "CDF")) return error.BadMagic;
    const version = magic[3];
    if (version != 1 and version != 2 and version != 5) return error.Unsupported;
    var h: Parser = .{ .r = r, .pos = 4, .offset64 = version >= 2, .cdf5 = version == 5 };
    const numrecs_raw = try h.count();
    const streaming = if (h.cdf5) numrecs_raw == std.math.maxInt(u64) else numrecs_raw == 0xffffffff;

    const dtag = try h.u32v();
    const ndims = try h.count();
    if (dtag != nc_dimension and !(dtag == 0 and ndims == 0)) return error.BadHeader;
    const dims = try arena.alloc(Dim, @intCast(ndims));
    for (dims) |*d| {
        d.name = try h.name(arena);
        d.len = try h.count();
    }
    try h.attrs();
    const vtag = try h.u32v();
    const nvars = try h.count();
    if (vtag != nc_variable and !(vtag == 0 and nvars == 0)) return error.BadHeader;
    const vars = try arena.alloc(Var, @intCast(nvars));
    var recsize: u64 = 0;
    var nrecvars: usize = 0;
    for (vars) |*v| {
        v.name = try h.name(arena);
        const nd = try h.count();
        const vd = try arena.alloc(u32, @intCast(nd));
        for (vd) |*x| x.* = @intCast(try h.count());
        v.dims = vd;
        try h.attrs();
        v.nc_type = try h.u32v();
        v.vsize = try h.count();
        v.begin = if (h.offset64) try h.u64v() else try h.u32v();
        v.record = vd.len > 0 and vd[0] < dims.len and dims[vd[0]].len == 0;
        if (v.record) {
            recsize += v.vsize;
            nrecvars += 1;
        }
    }
    // a lone record variable is not padded to 4 bytes
    if (nrecvars == 1) for (vars) |v| if (v.record) {
        recsize = v.vsize;
    };

    var coords: ?Var = null;
    var time_var: ?Var = null;
    for (vars) |v| {
        if (std.mem.eql(u8, v.name, "coordinates")) coords = v;
        if (std.mem.eql(u8, v.name, "time")) time_var = v;
    }
    const cv = coords orelse return error.BadHeader;
    if (!cv.record or cv.dims.len != 3 or cv.nc_type != nc_float) return error.Unsupported;
    if (cv.dims[1] >= dims.len or cv.dims[2] >= dims.len) return error.BadHeader;
    const natoms = dims[cv.dims[1]].len;
    if (dims[cv.dims[2]].len != 3 or natoms == 0) return error.Unsupported;
    const tv_ok = if (time_var) |tv| tv.record and tv.dims.len == 1 and (tv.nc_type == nc_float or tv.nc_type == nc_double) else false;
    return .{
        .natoms = @intCast(natoms),
        .nrecs = if (streaming) null else numrecs_raw,
        .coord_begin = cv.begin,
        .recsize = recsize,
        .time_begin = if (tv_ok) time_var.?.begin else null,
        .time_double = tv_ok and time_var.?.nc_type == nc_double,
        .end = h.pos,
    };
}

/// Decode one frame's coordinates (big-endian f32, `frameBytes` bytes) into `out`.
pub fn decodeFrame(h: Header, bytes: []const u8, out: []f32) Error!void {
    if (bytes.len < h.frameBytes() or out.len != 3 * h.natoms) return error.Truncated;
    for (out, 0..) |*v, i| v.* = @bitCast(std.mem.readInt(u32, bytes[4 * i ..][0..4], .big));
}

pub fn read(a: std.mem.Allocator, r: *std.Io.Reader, t: *Trajectory) Error!void {
    const h = try readHeader(a, r);
    const n = h.natoms;
    t.atoms = n;
    if (h.nrecs) |nr| try t.frames.ensureTotalCapacity(a, @intCast(nr));
    const nrecs: u64 = h.nrecs orelse std.math.maxInt(u64);
    var pos = h.end;
    const buf = try a.alloc(u8, @intCast(h.frameBytes()));
    defer a.free(buf);
    var rec: u64 = 0;
    outer: while (rec < nrecs) : (rec += 1) {
        const coord_at = h.coord_begin + rec * h.recsize;
        const time_at: u64 = if (h.time_begin) |tb| tb + rec * h.recsize else std.math.maxInt(u64);
        var got_coords = false;
        for (0..2) |pass| {
            // pass 0: whichever comes first in the record, pass 1: the other
            const want_time = (pass == 0) == (time_at < coord_at);
            if (want_time) {
                if (h.time_begin == null) continue;
                if (time_at < pos) return error.BadHeader;
                traj.skip(r, time_at - pos) catch |e| if (e == error.Truncated) break :outer else return e;
                pos = time_at;
                const tval: f32 = if (!h.time_double)
                    traj.readF32(r, .big) catch |e| if (e == error.Truncated) break :outer else return e
                else
                    @floatCast(traj.readF64(r, .big) catch |e| if (e == error.Truncated) break :outer else return e);
                pos += if (!h.time_double) 4 else 8;
                try t.times.append(a, tval);
            } else {
                if (coord_at < pos) return error.BadHeader;
                traj.skip(r, coord_at - pos) catch |e| if (e == error.Truncated) break :outer else return e;
                pos = coord_at;
                r.readSliceAll(buf) catch |e| {
                    if (e == error.EndOfStream) break :outer;
                    return traj.mapErr(e);
                };
                pos += h.frameBytes();
                const frame = try a.alloc(f32, 3 * n);
                errdefer a.free(frame);
                try decodeFrame(h, buf, frame);
                try t.frames.append(a, frame);
                got_coords = true;
            }
        }
        if (!got_coords) break;
    }
    if (t.frames.items.len == 0) return error.Truncated;
    if (t.times.items.len != t.frames.items.len) t.times.clearRetainingCapacity();
}

test "netcdf header and frames" {
    const fixtures = @import("fixtures");
    var r = std.Io.Reader.fixed(fixtures.ala2_nc);
    var t: Trajectory = .{};
    defer t.deinit(std.testing.allocator);
    try read(std.testing.allocator, &r, &t);
    try std.testing.expectEqual(@as(usize, 22), t.atoms);
    try std.testing.expectEqual(@as(usize, 501), t.frames.items.len);
    try std.testing.expect(@abs(t.frames.items[0][0] - 4.29) < 0.05);
    try std.testing.expectEqual(@as(usize, 501), t.times.items.len);
}
