//! Minimal PNG writer/reader for 8-bit RGB/RGBA images (std only).
//!
//! Encoder: 8-bit RGBA (color type 6), filter 0 on every scanline, a single
//! zlib-compressed IDAT chunk. Decoder: 8-bit RGB (2) or RGBA (6),
//! non-interlaced, any per-row filter (0..4); output is always RGBA.
//! Used by `save image.png` and the golden-image tests.

const std = @import("std");
const flate = std.compress.flate;
const Crc32 = std.hash.Crc32;

/// Row-major, top row first. `rgba.len == width * height * 4`.
pub const Image = struct {
    width: u32,
    height: u32,
    rgba: []u8,
};

pub const Error = error{
    InvalidSignature,
    InvalidData,
    BadCrc,
    Unsupported,
    OutOfMemory,
};

pub const signature = [8]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' };

const ColorType = enum(u8) {
    rgb = 2,
    rgba = 6,

    fn channels(ct: ColorType) usize {
        return switch (ct) {
            .rgb => 3,
            .rgba => 4,
        };
    }
};

const Ihdr = struct {
    width: u32,
    height: u32,
    color: ColorType,
};

// ---------------------------------------------------------------------------
// Encoding
// ---------------------------------------------------------------------------

/// Encode `img` as an 8-bit RGBA PNG. Caller owns the returned bytes.
pub fn encode(gpa: std.mem.Allocator, img: Image) ![]u8 {
    std.debug.assert(img.rgba.len == @as(usize, img.width) * img.height * 4);

    const stride: usize = @as(usize, img.width) * 4;
    const scanlines = try gpa.alloc(u8, (stride + 1) * img.height);
    defer gpa.free(scanlines);
    var y: usize = 0;
    while (y < img.height) : (y += 1) {
        const dst = scanlines[y * (stride + 1) ..][0 .. stride + 1];
        dst[0] = 0; // filter: None
        @memcpy(dst[1..], img.rgba[y * stride ..][0..stride]);
    }

    const idat = try zlibCompress(gpa, scanlines);
    defer gpa.free(idat);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, &signature);

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], img.width, .big);
    std.mem.writeInt(u32, ihdr[4..8], img.height, .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = @backingInt(ColorType.rgba);
    ihdr[10] = 0; // compression
    ihdr[11] = 0; // filter method
    ihdr[12] = 0; // interlace
    try writeChunk(&out, gpa, "IHDR", &ihdr);
    try writeChunk(&out, gpa, "IDAT", idat);
    try writeChunk(&out, gpa, "IEND", &.{});
    return out.toOwnedSlice(gpa);
}

pub fn writeChunk(out: *std.ArrayList(u8), gpa: std.mem.Allocator, kind: *const [4]u8, data: []const u8) !void {
    var be: [4]u8 = undefined;
    std.mem.writeInt(u32, &be, @intCast(data.len), .big);
    try out.appendSlice(gpa, &be);
    try out.appendSlice(gpa, kind);
    try out.appendSlice(gpa, data);
    var crc = Crc32.init();
    crc.update(kind);
    crc.update(data);
    std.mem.writeInt(u32, &be, crc.final(), .big);
    try out.appendSlice(gpa, &be);
}

pub fn zlibCompress(gpa: std.mem.Allocator, data: []const u8) ![]u8 {
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    // Compress.init asserts the output writer has some buffer capacity.
    var aw = try std.Io.Writer.Allocating.initCapacity(gpa, @max(data.len / 2, 1024));
    defer aw.deinit();
    var comp = try flate.Compress.init(&aw.writer, window, .zlib, .default);
    try comp.writer.writeAll(data);
    try comp.finish();
    return aw.toOwnedSlice();
}

// ---------------------------------------------------------------------------
// Decoding
// ---------------------------------------------------------------------------

/// Decode an 8-bit RGB or RGBA non-interlaced PNG into RGBA. Caller owns `rgba`.
pub fn decode(gpa: std.mem.Allocator, data: []const u8) !Image {
    if (data.len < signature.len or !std.mem.eql(u8, data[0..signature.len], &signature))
        return error.InvalidSignature;

    var ihdr: ?Ihdr = null;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(gpa);

    var pos: usize = signature.len;
    while (true) {
        if (data.len - pos < 12) return error.InvalidData;
        const len: usize = std.mem.readInt(u32, data[pos..][0..4], .big);
        const kind = data[pos + 4 ..][0..4];
        if (data.len - pos - 12 < len) return error.InvalidData;
        const body = data[pos + 8 ..][0..len];
        const crc_stored = std.mem.readInt(u32, data[pos + 8 + len ..][0..4], .big);
        var crc = Crc32.init();
        crc.update(kind);
        crc.update(body);
        if (crc.final() != crc_stored) return error.BadCrc;
        pos += 12 + len;

        if (std.mem.eql(u8, kind, "IHDR")) {
            if (ihdr != null or len != 13) return error.InvalidData;
            if (body[8] != 8) return error.Unsupported; // bit depth
            const color: ColorType = switch (body[9]) {
                2 => .rgb,
                6 => .rgba,
                else => return error.Unsupported,
            };
            if (body[10] != 0 or body[11] != 0) return error.InvalidData;
            if (body[12] != 0) return error.Unsupported; // interlaced
            const w = std.mem.readInt(u32, body[0..4], .big);
            const h = std.mem.readInt(u32, body[4..8], .big);
            if (w == 0 or h == 0) return error.InvalidData;
            ihdr = .{ .width = w, .height = h, .color = color };
        } else if (std.mem.eql(u8, kind, "IDAT")) {
            if (ihdr == null) return error.InvalidData;
            try idat.appendSlice(gpa, body);
        } else if (std.mem.eql(u8, kind, "IEND")) {
            break;
        }
        // Ancillary chunks are ignored.
    }
    const hdr = ihdr orelse return error.InvalidData;
    const bpp = hdr.color.channels();
    const stride = @as(usize, hdr.width) * bpp;
    const raw_len = (stride + 1) * hdr.height;

    const raw = try zlibDecompress(gpa, idat.items, raw_len);
    defer gpa.free(raw);
    if (raw.len != raw_len) return error.InvalidData;

    try unfilter(raw, stride, bpp, hdr.height);

    const rgba = try gpa.alloc(u8, @as(usize, hdr.width) * hdr.height * 4);
    errdefer gpa.free(rgba);
    var y: usize = 0;
    while (y < hdr.height) : (y += 1) {
        const row = raw[y * (stride + 1) + 1 ..][0..stride];
        const dst = rgba[y * @as(usize, hdr.width) * 4 ..][0 .. @as(usize, hdr.width) * 4];
        switch (hdr.color) {
            .rgba => @memcpy(dst, row),
            .rgb => {
                var x: usize = 0;
                while (x < hdr.width) : (x += 1) {
                    dst[x * 4 + 0] = row[x * 3 + 0];
                    dst[x * 4 + 1] = row[x * 3 + 1];
                    dst[x * 4 + 2] = row[x * 3 + 2];
                    dst[x * 4 + 3] = 255;
                }
            },
        }
    }
    return .{ .width = hdr.width, .height = hdr.height, .rgba = rgba };
}

fn zlibDecompress(gpa: std.mem.Allocator, data: []const u8, expected_len: usize) ![]u8 {
    var r: std.Io.Reader = .fixed(data);
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var dec = flate.Decompress.init(&r, .zlib, window);
    return dec.reader.allocRemaining(gpa, .limited(expected_len)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong, error.ReadFailed => return error.InvalidData,
    };
}

/// Reverse the per-row PNG filters in place. Each row is `1 + stride` bytes
/// (filter byte followed by pixel data); rows are processed top to bottom so
/// the previous row is already reconstructed when needed.
fn unfilter(raw: []u8, stride: usize, bpp: usize, height: usize) !void {
    var y: usize = 0;
    while (y < height) : (y += 1) {
        const filter = raw[y * (stride + 1)];
        const cur = raw[y * (stride + 1) + 1 ..][0..stride];
        const prev: ?[]const u8 = if (y == 0) null else raw[(y - 1) * (stride + 1) + 1 ..][0..stride];
        switch (filter) {
            0 => {},
            1 => { // Sub
                var i: usize = bpp;
                while (i < stride) : (i += 1) cur[i] +%= cur[i - bpp];
            },
            2 => { // Up
                if (prev) |p| for (cur, p) |*c, b| {
                    c.* +%= b;
                };
            },
            3 => { // Average
                var i: usize = 0;
                while (i < stride) : (i += 1) {
                    const a: u16 = if (i >= bpp) cur[i - bpp] else 0;
                    const b: u16 = if (prev) |p| p[i] else 0;
                    cur[i] +%= @intCast((a + b) >> 1);
                }
            },
            4 => { // Paeth
                var i: usize = 0;
                while (i < stride) : (i += 1) {
                    const a: u8 = if (i >= bpp) cur[i - bpp] else 0;
                    const b: u8 = if (prev) |p| p[i] else 0;
                    const c: u8 = if (prev != null and i >= bpp) prev.?[i - bpp] else 0;
                    cur[i] +%= paeth(a, b, c);
                }
            },
            else => return error.InvalidData,
        }
    }
}

fn paeth(a: u8, b: u8, c: u8) u8 {
    const p: i16 = @as(i16, a) + @as(i16, b) - @as(i16, c);
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

// ---------------------------------------------------------------------------
// Files
// ---------------------------------------------------------------------------

pub fn writeFile(io: std.Io, gpa: std.mem.Allocator, path: []const u8, img: Image) !void {
    return writeFileIn(io, gpa, std.Io.Dir.cwd(), path, img);
}

pub fn readFile(io: std.Io, gpa: std.mem.Allocator, path: []const u8) !Image {
    return readFileIn(io, gpa, std.Io.Dir.cwd(), path);
}

fn writeFileIn(io: std.Io, gpa: std.mem.Allocator, dir: std.Io.Dir, path: []const u8, img: Image) !void {
    const bytes = try encode(gpa, img);
    defer gpa.free(bytes);
    try dir.writeFile(io, .{ .sub_path = path, .data = bytes });
}

fn readFileIn(io: std.Io, gpa: std.mem.Allocator, dir: std.Io.Dir, path: []const u8) !Image {
    const bytes = try dir.readFileAlloc(io, path, gpa, .limited(256 << 20));
    defer gpa.free(bytes);
    return decode(gpa, bytes);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn gradient(gpa: std.mem.Allocator, w: u32, h: u32) ![]u8 {
    const px = try gpa.alloc(u8, @as(usize, w) * h * 4);
    var y: usize = 0;
    while (y < h) : (y += 1) {
        var x: usize = 0;
        while (x < w) : (x += 1) {
            const i = (y * w + x) * 4;
            px[i + 0] = @intCast((x * 255) / (w - 1));
            px[i + 1] = @intCast((y * 255) / (h - 1));
            px[i + 2] = @intCast((x * 7 + y * 13) & 0xff);
            px[i + 3] = @intCast(255 - ((x + y) & 0x3f));
        }
    }
    return px;
}

test "encode/decode round-trip 37x23 RGBA" {
    const gpa = testing.allocator;
    const px = try gradient(gpa, 37, 23);
    defer gpa.free(px);
    const src: Image = .{ .width = 37, .height = 23, .rgba = px };

    const bytes = try encode(gpa, src);
    defer gpa.free(bytes);
    try testing.expectEqualSlices(u8, &signature, bytes[0..8]);
    try testing.expectEqualStrings("IHDR", bytes[12..16]);
    try testing.expectEqualStrings("IEND", bytes[bytes.len - 8 ..][0..4]);

    const out = try decode(gpa, bytes);
    defer gpa.free(out.rgba);
    try testing.expectEqual(@as(u32, 37), out.width);
    try testing.expectEqual(@as(u32, 23), out.height);
    try testing.expectEqualSlices(u8, px, out.rgba);
}

/// Forward PNG filter (the inverse of `unfilter`) for building test inputs.
fn applyFilter(filter: u8, cur: []const u8, prev: ?[]const u8, bpp: usize, dst: []u8) void {
    for (cur, 0..) |x, i| {
        const a: u8 = if (i >= bpp) cur[i - bpp] else 0;
        const b: u8 = if (prev) |p| p[i] else 0;
        const c: u8 = if (prev != null and i >= bpp) prev.?[i - bpp] else 0;
        dst[i] = switch (filter) {
            0 => x,
            1 => x -% a,
            2 => x -% b,
            3 => x -% @as(u8, @intCast((@as(u16, a) + b) >> 1)),
            4 => x -% paeth(a, b, c),
            else => unreachable,
        };
    }
}

test "decode RGB with each filter type" {
    const gpa = testing.allocator;
    const w = 5;
    const h = 4;
    const bpp = 3;
    const stride = w * bpp;
    // Deterministic but non-trivial RGB pixels.
    var rgb: [stride * h]u8 = undefined;
    for (&rgb, 0..) |*p, i| p.* = @intCast((i * 37 + (i / stride) * 101 + 11) & 0xff);
    var expected: [w * h * 4]u8 = undefined;
    var i: usize = 0;
    while (i < w * h) : (i += 1) {
        expected[i * 4 + 0] = rgb[i * 3 + 0];
        expected[i * 4 + 1] = rgb[i * 3 + 1];
        expected[i * 4 + 2] = rgb[i * 3 + 2];
        expected[i * 4 + 3] = 255;
    }

    var filter: u8 = 0;
    while (filter <= 4) : (filter += 1) {
        var scan: [(stride + 1) * h]u8 = undefined;
        var y: usize = 0;
        while (y < h) : (y += 1) {
            scan[y * (stride + 1)] = filter;
            const cur = rgb[y * stride ..][0..stride];
            const prev: ?[]const u8 = if (y == 0) null else rgb[(y - 1) * stride ..][0..stride];
            applyFilter(filter, cur, prev, bpp, scan[y * (stride + 1) + 1 ..][0..stride]);
        }
        const idat = try zlibCompress(gpa, &scan);
        defer gpa.free(idat);

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try out.appendSlice(gpa, &signature);
        var ihdr: [13]u8 = .{ 0, 0, 0, w, 0, 0, 0, h, 8, 2, 0, 0, 0 };
        try writeChunk(&out, gpa, "IHDR", &ihdr);
        // Split IDAT in two chunks to exercise concatenation.
        const half = idat.len / 2;
        try writeChunk(&out, gpa, "IDAT", idat[0..half]);
        try writeChunk(&out, gpa, "IDAT", idat[half..]);
        try writeChunk(&out, gpa, "IEND", &.{});

        const img = try decode(gpa, out.items);
        defer gpa.free(img.rgba);
        try testing.expectEqual(@as(u32, w), img.width);
        try testing.expectEqual(@as(u32, h), img.height);
        try testing.expectEqualSlices(u8, &expected, img.rgba);
    }
}

test "decode rejects bad signature and unsupported formats" {
    const gpa = testing.allocator;
    try testing.expectError(error.InvalidSignature, decode(gpa, "not a png at all"));
    try testing.expectError(error.InvalidSignature, decode(gpa, "\x89PNG"));

    // Valid chunks but 16-bit grayscale → Unsupported.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try out.appendSlice(gpa, &signature);
    const ihdr: [13]u8 = .{ 0, 0, 0, 1, 0, 0, 0, 1, 16, 0, 0, 0, 0 };
    try writeChunk(&out, gpa, "IHDR", &ihdr);
    try testing.expectError(error.Unsupported, decode(gpa, out.items));

    // Corrupt CRC → BadCrc.
    const px = [_]u8{ 1, 2, 3, 4 };
    const bytes = try encode(gpa, .{ .width = 1, .height = 1, .rgba = @constCast(&px) });
    defer gpa.free(bytes);
    bytes[bytes.len - 1] ^= 0xff; // IEND CRC
    try testing.expectError(error.BadCrc, decode(gpa, bytes));
}

test "writeFile/readFile round-trip" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const px = try gradient(gpa, 9, 6);
    defer gpa.free(px);
    try writeFileIn(testing.io, gpa, tmp.dir, "t.png", .{ .width = 9, .height = 6, .rgba = px });
    const img = try readFileIn(testing.io, gpa, tmp.dir, "t.png");
    defer gpa.free(img.rgba);
    try testing.expectEqual(@as(u32, 9), img.width);
    try testing.expectEqual(@as(u32, 6), img.height);
    try testing.expectEqualSlices(u8, px, img.rgba);
}
