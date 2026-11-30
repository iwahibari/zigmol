//! XTC trajectories (GROMACS): XDR (big-endian) frames with a header (magic 1995,
//! atoms, step, time, box) and coordinates in nm compressed by xdr3dfcoord — integers
//! at a fixed precision, packed to the bit with run-length "small" deltas. This is a
//! port of the decoder in GROMACS' xdrfile (BSD), output converted to Å.
const std = @import("std");
const traj = @import("trajectory.zig");
const Trajectory = traj.Trajectory;
const Error = traj.Error;

const magic_number: i32 = 1995;

const magicints = [_]u32{
    0,      0,      0,      0,       0,       0,       0,       0,       0,       8,       10,      12,      16,      20,       25,       32,       40,     50,     64,
    80,     101,    128,    161,     203,     256,     322,     406,     512,     645,     812,     1024,    1290,    1625,     2048,     2580,     3250,   4096,   5060,
    6501,   8192,   10321,  13003,   16384,   20642,   26007,   32768,   41285,   52015,   65536,   82570,   104031,  131072,   165140,   208063,   262144, 330280, 416127,
    524287, 660561, 832255, 1048576, 1321122, 1664510, 2097152, 2642245, 3329021, 4194304, 5284491, 6658042, 8388607, 10568983, 13316085, 16777216,
};
const first_idx: usize = 9;

/// Scratch lists reused across frames (no allocation per frame once sized).
pub const Scratch = struct {
    bytes: std.ArrayList(u8) = .empty,
    ints: std.ArrayList(i32) = .empty,

    pub fn deinit(sc: *Scratch, a: std.mem.Allocator) void {
        sc.bytes.deinit(a);
        sc.ints.deinit(a);
    }
};

/// One frame's fixed header: magic, atoms, step, time, box.
const FrameHead = struct { natoms: usize, time: f32 };

fn readHead(r: *std.Io.Reader) Error!?FrameHead {
    const magic = traj.readI32(r, .big) catch |e| if (e == error.Truncated) return null else return e;
    if (magic != magic_number) return error.BadMagic;
    const natoms_i = try traj.readI32(r, .big);
    if (natoms_i <= 0) return error.BadHeader;
    _ = try traj.readI32(r, .big); // step
    const time = try traj.readF32(r, .big);
    try traj.skip(r, 9 * 4); // box
    return .{ .natoms = @intCast(natoms_i), .time = time };
}

pub const FrameInfo = struct { natoms: usize, time: f32, len: u64 };

/// Read one frame's headers and skip its payload; returns its atom count, time and total
/// byte length (null at the end of the stream). Used to index a file for lazy loading.
pub fn scanFrame(r: *std.Io.Reader) Error!?FrameInfo {
    const head = (try readHead(r)) orelse return null;
    const n = head.natoms;
    var len: u64 = 52; // magic, atoms, step, time, box
    const lsize = try traj.readI32(r, .big);
    len += 4;
    if (lsize < 0 or @as(usize, @intCast(lsize)) != n) return error.BadHeader;
    if (n <= 9) {
        try traj.skip(r, 12 * n);
        len += 12 * @as(u64, n);
    } else {
        try traj.skip(r, 4 + 24 + 4); // precision, minint, maxint, smallidx
        const nbytes_i = try traj.readI32(r, .big);
        if (nbytes_i < 0) return error.BadHeader;
        const padded: u64 = (@as(u64, @intCast(nbytes_i)) + 3) & ~@as(u64, 3);
        try traj.skip(r, padded);
        len += 32 + 4 + padded;
    }
    return .{ .natoms = n, .time = head.time, .len = len };
}

/// Decode one frame (its complete bytes) into `out` (Å); returns the frame time.
pub fn decodeFrame(a: std.mem.Allocator, bytes: []const u8, out: []f32, sc: *Scratch) Error!f32 {
    var r = std.Io.Reader.fixed(bytes);
    const head = (try readHead(&r)) orelse return error.Truncated;
    if (out.len != 3 * head.natoms) return error.AtomCountMismatch;
    try readCoords(a, &r, head.natoms, out, &sc.bytes, &sc.ints);
    for (out) |*v| v.* *= 10.0; // nm -> Å
    return head.time;
}

pub fn read(a: std.mem.Allocator, r: *std.Io.Reader, t: *Trajectory) Error!void {
    var sc: Scratch = .{};
    defer sc.deinit(a);
    while (true) {
        const head = (try readHead(r)) orelse break;
        const n = head.natoms;
        if (t.atoms == 0) t.atoms = n else if (t.atoms != n) return error.BadHeader;
        const frame = try a.alloc(f32, 3 * n);
        errdefer a.free(frame);
        try readCoords(a, r, n, frame, &sc.bytes, &sc.ints);
        for (frame) |*v| v.* *= 10.0; // nm -> Å
        try t.frames.append(a, frame);
        try t.times.append(a, head.time);
    }
    if (t.frames.items.len == 0) return error.Truncated;
}

/// Bit reader over the compressed block (xdrfile's receivebits / receiveints).
const Bits = struct {
    buf: []const u8,
    cnt: usize = 0,
    lastbits: u32 = 0,
    lastbyte: u32 = 0,

    fn byte(b: *Bits) u32 {
        if (b.cnt >= b.buf.len) return 0;
        const v = b.buf[b.cnt];
        b.cnt += 1;
        return v;
    }

    fn receive(b: *Bits, num_of_bits_in: u32) u32 {
        var num_of_bits = num_of_bits_in;
        const mask: u32 = if (num_of_bits >= 32) 0xffffffff else (@as(u32, 1) << @intCast(num_of_bits)) - 1;
        var num: u32 = 0;
        while (num_of_bits >= 8) {
            b.lastbyte = (b.lastbyte << 8) | b.byte();
            num |= (b.lastbyte >> @intCast(b.lastbits)) << @intCast(num_of_bits - 8);
            num_of_bits -= 8;
        }
        if (num_of_bits > 0) {
            if (b.lastbits < num_of_bits) {
                b.lastbits += 8;
                b.lastbyte = (b.lastbyte << 8) | b.byte();
            }
            b.lastbits -= num_of_bits;
            num |= (b.lastbyte >> @intCast(b.lastbits)) & ((@as(u32, 1) << @intCast(num_of_bits)) - 1);
        }
        return num & mask;
    }

    /// Unpack `nums.len` integers that were packed together into `num_of_bits` bits.
    fn receiveInts(b: *Bits, num_of_bits_in: u32, sizes: []const u32, nums: []i32) void {
        var bytes: [32]u32 = @splat(0);
        var num_of_bytes: usize = 0;
        var num_of_bits = num_of_bits_in;
        while (num_of_bits > 8) {
            bytes[num_of_bytes] = b.receive(8);
            num_of_bytes += 1;
            num_of_bits -= 8;
        }
        if (num_of_bits > 0) {
            bytes[num_of_bytes] = b.receive(num_of_bits);
            num_of_bytes += 1;
        }
        var i: usize = nums.len - 1;
        while (i > 0) : (i -= 1) {
            var num: u32 = 0;
            var j: usize = num_of_bytes;
            while (j > 0) {
                j -= 1;
                num = (num << 8) | bytes[j];
                const p = num / sizes[i];
                bytes[j] = p;
                num = num - p * sizes[i];
            }
            nums[i] = @intCast(num);
        }
        nums[0] = @bitCast(bytes[0] | (bytes[1] << 8) | (bytes[2] << 16) | (bytes[3] << 24));
    }
};

fn sizeofint(size: u32) u32 {
    var num: u64 = 1;
    var bits: u32 = 0;
    while (size >= num and bits < 32) : (bits += 1) num <<= 1;
    return bits;
}

fn sizeofints(sizes: []const u32) u32 {
    var bytes: [32]u32 = undefined;
    var num_of_bytes: usize = 1;
    bytes[0] = 1;
    var num_of_bits: u32 = 0;
    for (sizes) |size| {
        var tmp: u32 = 0;
        var bytecnt: usize = 0;
        while (bytecnt < num_of_bytes) : (bytecnt += 1) {
            tmp = bytes[bytecnt] * size + tmp;
            bytes[bytecnt] = tmp & 0xff;
            tmp >>= 8;
        }
        while (tmp != 0) {
            bytes[bytecnt] = tmp & 0xff;
            bytecnt += 1;
            tmp >>= 8;
        }
        num_of_bytes = bytecnt;
    }
    var num: u32 = 1;
    num_of_bytes -= 1;
    while (bytes[num_of_bytes] >= num) {
        num_of_bits += 1;
        num *= 2;
    }
    return num_of_bits + @as(u32, @intCast(num_of_bytes)) * 8;
}

/// One frame's coordinate block (xdr3dfcoord, read direction) into `out` (nm).
fn readCoords(a: std.mem.Allocator, r: *std.Io.Reader, n: usize, out: []f32, scratch: *std.ArrayList(u8), ints: *std.ArrayList(i32)) Error!void {
    const lsize = try traj.readI32(r, .big);
    if (lsize < 0 or @as(usize, @intCast(lsize)) != n) return error.BadHeader;
    if (n <= 9) {
        try traj.readF32Slice(r, out, .big);
        return;
    }
    const precision = try traj.readF32(r, .big);
    var minint: [3]i32 = undefined;
    var maxint: [3]i32 = undefined;
    for (&minint) |*v| v.* = try traj.readI32(r, .big);
    for (&maxint) |*v| v.* = try traj.readI32(r, .big);
    var sizeint: [3]u32 = undefined;
    var bitsizeint: [3]u32 = .{ 0, 0, 0 };
    for (0..3) |k| {
        const d = @as(i64, maxint[k]) - @as(i64, minint[k]) + 1;
        if (d <= 0 or d > 0xffffffff) return error.BadHeader;
        sizeint[k] = @intCast(d);
    }
    var bitsize: u32 = 0;
    if ((sizeint[0] | sizeint[1] | sizeint[2]) > 0xffffff) {
        for (0..3) |k| bitsizeint[k] = sizeofint(sizeint[k]);
    } else {
        bitsize = sizeofints(&sizeint);
    }
    const smallidx_i = try traj.readI32(r, .big);
    // below first_idx the magic table is 0 and the run decoder would divide by zero
    if (smallidx_i < first_idx or @as(usize, @intCast(smallidx_i)) >= magicints.len) return error.BadHeader;
    var smallidx: usize = @intCast(smallidx_i);
    var smaller: i32 = @intCast(magicints[@max(first_idx, smallidx -| 1)] / 2);
    var smallnum: i32 = @intCast(magicints[smallidx] / 2);
    var sizesmall: [3]u32 = .{ magicints[smallidx], magicints[smallidx], magicints[smallidx] };

    const nbytes_i = try traj.readI32(r, .big);
    if (nbytes_i < 0) return error.BadHeader;
    const nbytes: usize = @intCast(nbytes_i);
    const padded = (nbytes + 3) & ~@as(usize, 3);
    try scratch.resize(a, padded);
    r.readSliceAll(scratch.items) catch |e| return traj.mapErr(e);
    try ints.resize(a, 3 * n);

    var bits: Bits = .{ .buf = scratch.items[0..nbytes] };
    const inv_precision: f32 = 1.0 / precision;
    var i: usize = 0;
    var o: usize = 0;
    var run: u32 = 0;
    var thiscoord: [3]i32 = undefined;
    var prevcoord: [3]i32 = undefined;
    while (i < n) {
        if (bitsize == 0) {
            for (0..3) |k| thiscoord[k] = @bitCast(bits.receive(bitsizeint[k]));
        } else {
            bits.receiveInts(bitsize, &sizeint, &thiscoord);
        }
        i += 1;
        for (0..3) |k| thiscoord[k] +%= minint[k];
        prevcoord = thiscoord;
        const flag = bits.receive(1);
        var is_smaller: i32 = 0;
        if (flag == 1) {
            run = bits.receive(5);
            is_smaller = @intCast(run % 3);
            run -= @intCast(is_smaller);
            is_smaller -= 1;
        }
        if (run > 0) {
            var k: u32 = 0;
            while (k < run) : (k += 3) {
                if (i >= n or o + (if (k == 0) @as(usize, 6) else 3) > out.len) return error.BadHeader;
                bits.receiveInts(@intCast(smallidx), &sizesmall, &thiscoord);
                i += 1;
                for (0..3) |q| thiscoord[q] +%= prevcoord[q] - smallnum;
                if (k == 0) {
                    // the first two atoms of a run are stored swapped (water molecules compress better)
                    const tmp = thiscoord;
                    thiscoord = prevcoord;
                    prevcoord = tmp;
                    for (0..3) |q| out[o + q] = @as(f32, @floatFromInt(prevcoord[q])) * inv_precision;
                    o += 3;
                } else {
                    prevcoord = thiscoord;
                }
                for (0..3) |q| out[o + q] = @as(f32, @floatFromInt(thiscoord[q])) * inv_precision;
                o += 3;
            }
        } else {
            if (o + 3 > out.len) return error.BadHeader;
            for (0..3) |q| out[o + q] = @as(f32, @floatFromInt(thiscoord[q])) * inv_precision;
            o += 3;
        }
        if (is_smaller < 0) {
            if (smallidx <= first_idx) return error.BadHeader; // an encoder never goes below first_idx
            smallidx -= 1;
            smallnum = smaller;
            smaller = if (smallidx > first_idx) @intCast(magicints[smallidx - 1] / 2) else 0;
        } else if (is_smaller > 0) {
            smallidx += 1;
            if (smallidx >= magicints.len) return error.BadHeader;
            smaller = smallnum;
            smallnum = @intCast(magicints[smallidx] / 2);
        }
        sizesmall = .{ magicints[smallidx], magicints[smallidx], magicints[smallidx] };
    }
    if (o != out.len) return error.BadHeader;
}

test "xtc frames and times" {
    const fixtures = @import("fixtures");
    var r = std.Io.Reader.fixed(fixtures.ala2_xtc);
    var t: Trajectory = .{};
    defer t.deinit(std.testing.allocator);
    try read(std.testing.allocator, &r, &t);
    try std.testing.expectEqual(@as(usize, 22), t.atoms);
    try std.testing.expectEqual(@as(usize, 501), t.frames.items.len);
    try std.testing.expect(t.times.items[1] > t.times.items[0]);
    try std.testing.expect(@abs(t.frames.items[0][0] - 4.29) < 0.05);
    // scanning finds the same frames; decoding one from its bytes matches the stream
    var r2 = std.Io.Reader.fixed(fixtures.ala2_xtc);
    var off: u64 = 0;
    var count: usize = 0;
    var off_300: u64 = 0;
    var len_300: u64 = 0;
    while (try scanFrame(&r2)) |fi| {
        if (count == 300) {
            off_300 = off;
            len_300 = fi.len;
        }
        off += fi.len;
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 501), count);
    try std.testing.expectEqual(@as(u64, fixtures.ala2_xtc.len), off);
    var sc: Scratch = .{};
    defer sc.deinit(std.testing.allocator);
    var out: [66]f32 = undefined;
    _ = try decodeFrame(std.testing.allocator, fixtures.ala2_xtc[off_300 .. off_300 + len_300], &out, &sc);
    try std.testing.expectEqualSlices(f32, t.frames.items[300], &out);
}
