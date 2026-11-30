//! DCD trajectories (CHARMM / NAMD / X-PLOR): Fortran records with 32-bit length
//! markers, a "CORD" header with 20 control ints, title lines, the atom count, then
//! per frame an optional unit cell block (6 doubles, CHARMM) and the X, Y, Z arrays
//! as f32. Both byte orders are accepted (the first marker is always 84).
const std = @import("std");
const traj = @import("trajectory.zig");
const Trajectory = traj.Trajectory;
const Error = traj.Error;

pub fn read(a: std.mem.Allocator, r: *std.Io.Reader, t: *Trajectory) Error!void {
    // first record marker: 84 in the file's byte order
    const m = r.takeArray(4) catch |e| return traj.mapErr(e);
    const endian: std.builtin.Endian = if (std.mem.readInt(u32, m, .little) == 84) .little else if (std.mem.readInt(u32, m, .big) == 84) .big else return error.BadMagic;
    const tag = r.takeArray(4) catch |e| return traj.mapErr(e);
    if (!std.mem.eql(u8, tag, "CORD")) return error.BadMagic;
    var icntrl: [20]i32 = undefined;
    for (&icntrl) |*v| v.* = try traj.readI32(r, endian);
    if (try traj.readU32(r, endian) != 84) return error.BadHeader;
    const nframes_hdr: usize = if (icntrl[0] > 0) @intCast(icntrl[0]) else 0;
    const nfixed = icntrl[8];
    const has_cell = icntrl[10] != 0;
    const has_4d = icntrl[11] != 0;
    if (nfixed != 0) return error.FixedAtomsUnsupported;

    // title record
    const title_len = try traj.readU32(r, endian);
    try traj.skip(r, title_len);
    if (try traj.readU32(r, endian) != title_len) return error.BadHeader;
    // atom count record
    if (try traj.readU32(r, endian) != 4) return error.BadHeader;
    const natoms_i = try traj.readI32(r, endian);
    if (natoms_i <= 0) return error.BadHeader;
    if (try traj.readU32(r, endian) != 4) return error.BadHeader;
    const n: usize = @intCast(natoms_i);
    t.atoms = n;
    if (nframes_hdr > 0) try t.frames.ensureTotalCapacity(a, nframes_hdr);

    const axis = try a.alloc(f32, n);
    defer a.free(axis);
    // frames until the stream ends (the header count is only a hint)
    while (true) {
        if (has_cell) {
            const len = traj.readU32(r, endian) catch |e| if (e == error.Truncated) break else return e;
            try traj.skip(r, len);
            if (try traj.readU32(r, endian) != len) return error.BadHeader;
        }
        const frame = try a.alloc(f32, 3 * n);
        errdefer a.free(frame);
        var got_any = false;
        for (0..3) |k| {
            const len = traj.readU32(r, endian) catch |e| {
                if (e == error.Truncated and k == 0 and !has_cell) break;
                return e;
            };
            if (len != 4 * n) return error.BadHeader;
            try traj.readF32Slice(r, axis, endian);
            if (try traj.readU32(r, endian) != len) return error.BadHeader;
            for (axis, 0..) |v, i| frame[3 * i + k] = v;
            got_any = true;
        }
        if (!got_any) {
            a.free(frame);
            break;
        }
        if (has_4d) {
            const len = try traj.readU32(r, endian);
            try traj.skip(r, len);
            if (try traj.readU32(r, endian) != len) return error.BadHeader;
        }
        try t.frames.append(a, frame);
    }
    if (t.frames.items.len == 0) return error.Truncated;
}

test "dcd header and frame count" {
    const fixtures = @import("fixtures");
    var r = std.Io.Reader.fixed(fixtures.ala2_dcd);
    var t: Trajectory = .{};
    defer t.deinit(std.testing.allocator);
    try read(std.testing.allocator, &r, &t);
    try std.testing.expectEqual(@as(usize, 22), t.atoms);
    try std.testing.expectEqual(@as(usize, 501), t.frames.items.len);
    try std.testing.expect(@abs(t.frames.items[0][0] - 4.29) < 0.05);
}
