//! DCD trajectories (CHARMM / NAMD / X-PLOR): Fortran records with 32-bit length
//! markers, a "CORD" header with 20 control ints, title lines, the atom count, then
//! per frame an optional unit cell block (6 doubles, CHARMM) and the X, Y, Z arrays
//! as f32. Both byte orders are accepted (the first marker is always 84). Frames have
//! a fixed size, so any frame can be decoded from its bytes (`decodeFrame`).
const std = @import("std");
const traj = @import("trajectory.zig");
const Trajectory = traj.Trajectory;
const Error = traj.Error;

pub const Header = struct {
    endian: std.builtin.Endian,
    natoms: usize,
    has_cell: bool,
    has_4d: bool,
    /// Frames in the header (0 = unknown; the stream decides).
    nframes: usize,
    /// Byte offset of the first frame.
    data_start: u64,
    /// Bytes per frame (cell block + 3 axis records + 4D record).
    frame_bytes: u64,
};

/// Parse the header records; `pos` receives the byte offset reached.
pub fn readHeader(r: *std.Io.Reader) Error!Header {
    var pos: u64 = 0;
    const m = r.takeArray(4) catch |e| return traj.mapErr(e);
    const endian: std.builtin.Endian = if (std.mem.readInt(u32, m, .little) == 84) .little else if (std.mem.readInt(u32, m, .big) == 84) .big else return error.BadMagic;
    const tag = r.takeArray(4) catch |e| return traj.mapErr(e);
    if (!std.mem.eql(u8, tag, "CORD")) return error.BadMagic;
    var icntrl: [20]i32 = undefined;
    for (&icntrl) |*v| v.* = try traj.readI32(r, endian);
    if (try traj.readU32(r, endian) != 84) return error.BadHeader;
    pos += 4 + 4 + 80 + 4;
    const nfixed = icntrl[8];
    if (nfixed != 0) return error.FixedAtomsUnsupported;
    const has_cell = icntrl[10] != 0;
    const has_4d = icntrl[11] != 0;
    // title record
    const title_len = try traj.readU32(r, endian);
    try traj.skip(r, title_len);
    if (try traj.readU32(r, endian) != title_len) return error.BadHeader;
    pos += 4 + title_len + 4;
    // atom count record
    if (try traj.readU32(r, endian) != 4) return error.BadHeader;
    const natoms_i = try traj.readI32(r, endian);
    if (natoms_i <= 0) return error.BadHeader;
    if (try traj.readU32(r, endian) != 4) return error.BadHeader;
    pos += 12;
    const n: usize = @intCast(natoms_i);
    var frame_bytes: u64 = 3 * (8 + 4 * @as(u64, n));
    if (has_cell) frame_bytes += 8 + 48;
    if (has_4d) frame_bytes += 8 + 4 * @as(u64, n);
    return .{
        .endian = endian,
        .natoms = n,
        .has_cell = has_cell,
        .has_4d = has_4d,
        .nframes = if (icntrl[0] > 0) @intCast(icntrl[0]) else 0,
        .data_start = pos,
        .frame_bytes = frame_bytes,
    };
}

/// Decode one frame (`frame_bytes` bytes) into `out` (x,y,z interleaved).
pub fn decodeFrame(h: Header, bytes: []const u8, out: []f32) Error!void {
    if (bytes.len < h.frame_bytes or out.len != 3 * h.natoms) return error.Truncated;
    var r = std.Io.Reader.fixed(bytes);
    if (h.has_cell) {
        const len = try traj.readU32(&r, h.endian);
        if (len != 48) return error.BadHeader;
        try traj.skip(&r, len);
        if (try traj.readU32(&r, h.endian) != len) return error.BadHeader;
    }
    for (0..3) |k| {
        const len = try traj.readU32(&r, h.endian);
        if (len != 4 * h.natoms) return error.BadHeader;
        const axis = r.take(4 * h.natoms) catch |e| return traj.mapErr(e);
        for (0..h.natoms) |i| {
            const v = std.mem.readInt(u32, axis[4 * i ..][0..4], h.endian);
            out[3 * i + k] = @bitCast(v);
        }
        if (try traj.readU32(&r, h.endian) != len) return error.BadHeader;
    }
}

pub fn read(a: std.mem.Allocator, r: *std.Io.Reader, t: *Trajectory) Error!void {
    const h = try readHeader(r);
    t.atoms = h.natoms;
    if (h.nframes > 0) try t.frames.ensureTotalCapacity(a, h.nframes);
    const buf = try a.alloc(u8, @intCast(h.frame_bytes));
    defer a.free(buf);
    while (true) {
        r.readSliceAll(buf) catch |e| {
            if (e == error.EndOfStream) break;
            return traj.mapErr(e);
        };
        const frame = try a.alloc(f32, 3 * h.natoms);
        errdefer a.free(frame);
        try decodeFrame(h, buf, frame);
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
    // the header's frame size matches the file
    var r2 = std.Io.Reader.fixed(fixtures.ala2_dcd);
    const h = try readHeader(&r2);
    try std.testing.expectEqual(@as(u64, fixtures.ala2_dcd.len), h.data_start + 501 * h.frame_bytes);
}
