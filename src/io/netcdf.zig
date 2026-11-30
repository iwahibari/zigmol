//! NetCDF trajectories (AMBER convention): classic NetCDF-3 files (CDF-1, CDF-2 with
//! 64-bit offsets, CDF-5) read without a NetCDF library. The header lists dimensions,
//! attributes and variables; `coordinates(frame, atom, spatial)` is a record variable,
//! so each frame is one record of all record variables interleaved. Values are
//! big-endian f32 in Å; `time` (ps) is picked up when present.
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

fn typeSize(t: u32) Error!u64 {
    return switch (t) {
        1, 2 => 1, // byte, char
        3 => 2, // short
        4, 5 => 4, // int, float
        6 => 8, // double
        7 => 1, // ubyte
        8 => 2, // ushort
        9, 10 => 4, // uint, int64? (CDF-5: 9 = uint, 10 = int64)
        11 => 8, // uint64
        else => error.Unsupported,
    };
}

/// Header parser over a reader; tracks the byte position so data can be reached by skipping.
const Header = struct {
    r: *std.Io.Reader,
    pos: u64 = 0,
    offset64: bool,
    cdf5: bool,

    fn u32v(h: *Header) Error!u32 {
        h.pos += 4;
        return traj.readU32(h.r, .big);
    }
    fn u64v(h: *Header) Error!u64 {
        h.pos += 8;
        const b = h.r.takeArray(8) catch |e| return traj.mapErr(e);
        return std.mem.readInt(u64, b, .big);
    }
    /// A count field: 32-bit in CDF-1/2, 64-bit in CDF-5.
    fn count(h: *Header) Error!u64 {
        return if (h.cdf5) try h.u64v() else try h.u32v();
    }
    fn skipBytes(h: *Header, n: u64) Error!void {
        h.pos += n;
        try traj.skip(h.r, n);
    }
    fn name(h: *Header, a: std.mem.Allocator) Error![]const u8 {
        const n = try h.count();
        const buf = try a.alloc(u8, @intCast(n));
        h.r.readSliceAll(buf) catch |e| return traj.mapErr(e);
        h.pos += n;
        const pad = (4 - n % 4) % 4;
        try h.skipBytes(pad);
        return buf;
    }
    fn attrs(h: *Header) Error!void {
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

pub fn read(a: std.mem.Allocator, r: *std.Io.Reader, t: *Trajectory) Error!void {
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const magic = r.takeArray(4) catch |e| return traj.mapErr(e);
    if (!std.mem.eql(u8, magic[0..3], "CDF")) return error.BadMagic;
    const version = magic[3];
    if (version != 1 and version != 2 and version != 5) return error.Unsupported;
    var h: Header = .{ .r = r, .pos = 4, .offset64 = version >= 2, .cdf5 = version == 5 };
    const numrecs_raw = try h.count();
    const streaming = if (h.cdf5) numrecs_raw == std.math.maxInt(u64) else numrecs_raw == 0xffffffff;

    // dimensions
    const dtag = try h.u32v();
    const ndims = try h.count();
    if (dtag != nc_dimension and !(dtag == 0 and ndims == 0)) return error.BadHeader;
    const dims = try arena.alloc(Dim, @intCast(ndims));
    for (dims) |*d| {
        d.name = try h.name(arena);
        d.len = try h.count();
    }
    try h.attrs(); // global attributes
    // variables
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
        v.record = vd.len > 0 and dims[vd[0]].len == 0;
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
    const natoms = dims[cv.dims[1]].len;
    const spatial = dims[cv.dims[2]].len;
    if (spatial != 3 or natoms == 0) return error.Unsupported;
    const n: usize = @intCast(natoms);
    t.atoms = n;
    const frame_bytes: u64 = 12 * natoms;
    const nrecs: u64 = if (streaming) std.math.maxInt(u64) else numrecs_raw;
    if (!streaming) try t.frames.ensureTotalCapacity(a, @intCast(nrecs));

    // the data: walk record by record; within a record, time and coordinates in file order
    const tv_ok = if (time_var) |tv| tv.record and tv.dims.len == 1 and (tv.nc_type == nc_float or tv.nc_type == nc_double) else false;
    var rec: u64 = 0;
    outer: while (rec < nrecs) : (rec += 1) {
        const coord_at = cv.begin + rec * recsize;
        const time_at: u64 = if (tv_ok) time_var.?.begin + rec * recsize else std.math.maxInt(u64);
        var got_coords = false;
        for (0..2) |pass| {
            // pass 0: whichever comes first in the record, pass 1: the other
            const want_time = (pass == 0) == (time_at < coord_at);
            if (want_time) {
                if (!tv_ok) continue;
                if (time_at < h.pos) return error.BadHeader;
                traj.skip(r, time_at - h.pos) catch |e| if (e == error.Truncated) break :outer else return e;
                h.pos = time_at;
                const tv = time_var.?;
                const tval: f32 = if (tv.nc_type == nc_float)
                    traj.readF32(r, .big) catch |e| if (e == error.Truncated) break :outer else return e
                else
                    @floatCast(traj.readF64(r, .big) catch |e| if (e == error.Truncated) break :outer else return e);
                h.pos += if (tv.nc_type == nc_float) 4 else 8;
                try t.times.append(a, tval);
            } else {
                if (coord_at < h.pos) return error.BadHeader;
                traj.skip(r, coord_at - h.pos) catch |e| if (e == error.Truncated) break :outer else return e;
                h.pos = coord_at;
                const frame = try a.alloc(f32, 3 * n);
                traj.readF32Slice(r, frame, .big) catch |e| {
                    a.free(frame);
                    if (e == error.Truncated) break :outer;
                    return e;
                };
                h.pos += frame_bytes;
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
}
