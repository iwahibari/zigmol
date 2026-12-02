//! APNG writer: an animated PNG assembled from RGBA frames without any external
//! tool (docs/ROADMAP.md A3). Frame 1 is a normal IDAT (so ordinary PNG readers show
//! it); later frames are fdAT chunks, each a complete zlib stream of the frame's
//! filtered scanlines. The file is built in memory and written on finish.
const std = @import("std");
const png = @import("png.zig");

pub const Writer = struct {
    gpa: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,
    width: u32,
    height: u32,
    frames: u32 = 0,
    seq: u32 = 0,
    actl_offset: usize = 0,
    /// Frame delay as a fraction of a second.
    delay_num: u16,
    delay_den: u16,

    pub fn init(gpa: std.mem.Allocator, width: u32, height: u32, fps: u32) !Writer {
        var w: Writer = .{ .gpa = gpa, .width = width, .height = height, .delay_num = 1, .delay_den = @intCast(@max(fps, 1)) };
        errdefer w.out.deinit(gpa);
        try w.out.appendSlice(gpa, &png.signature);
        var ihdr: [13]u8 = undefined;
        std.mem.writeInt(u32, ihdr[0..4], width, .big);
        std.mem.writeInt(u32, ihdr[4..8], height, .big);
        ihdr[8] = 8;
        ihdr[9] = 6; // RGBA
        ihdr[10] = 0;
        ihdr[11] = 0;
        ihdr[12] = 0;
        try png.writeChunk(&w.out, gpa, "IHDR", &ihdr);
        // acTL: frame count patched on finish, loop forever
        w.actl_offset = w.out.items.len;
        var actl: [8]u8 = @splat(0);
        try png.writeChunk(&w.out, gpa, "acTL", &actl);
        return w;
    }

    pub fn deinit(self: *Writer) void {
        self.out.deinit(self.gpa);
    }

    pub fn addFrame(self: *Writer, rgba: []const u8) !void {
        std.debug.assert(rgba.len == @as(usize, self.width) * self.height * 4);
        const gpa = self.gpa;
        // fcTL
        var fctl: [26]u8 = undefined;
        std.mem.writeInt(u32, fctl[0..4], self.seq, .big);
        self.seq += 1;
        std.mem.writeInt(u32, fctl[4..8], self.width, .big);
        std.mem.writeInt(u32, fctl[8..12], self.height, .big);
        std.mem.writeInt(u32, fctl[12..16], 0, .big);
        std.mem.writeInt(u32, fctl[16..20], 0, .big);
        std.mem.writeInt(u16, fctl[20..22], self.delay_num, .big);
        std.mem.writeInt(u16, fctl[22..24], self.delay_den, .big);
        fctl[24] = 0; // dispose: none
        fctl[25] = 0; // blend: source
        try png.writeChunk(&self.out, gpa, "fcTL", &fctl);
        // filtered scanlines (filter 0) -> zlib
        const stride: usize = @as(usize, self.width) * 4;
        const scan = try gpa.alloc(u8, (stride + 1) * self.height);
        defer gpa.free(scan);
        for (0..self.height) |y| {
            const dst = scan[y * (stride + 1) ..][0 .. stride + 1];
            dst[0] = 0;
            @memcpy(dst[1..], rgba[y * stride ..][0..stride]);
        }
        const z = try png.zlibCompress(gpa, scan);
        defer gpa.free(z);
        if (self.frames == 0) {
            try png.writeChunk(&self.out, gpa, "IDAT", z);
        } else {
            const fdat = try gpa.alloc(u8, 4 + z.len);
            defer gpa.free(fdat);
            std.mem.writeInt(u32, fdat[0..4], self.seq, .big);
            self.seq += 1;
            @memcpy(fdat[4..], z);
            try png.writeChunk(&self.out, gpa, "fdAT", fdat);
        }
        self.frames += 1;
    }

    /// Patch the frame count, close the file and return its bytes (caller owns them).
    pub fn finish(self: *Writer) ![]u8 {
        const gpa = self.gpa;
        // acTL payload starts after the 4-byte length and 4-byte type
        const payload = self.out.items[self.actl_offset + 8 ..][0..8];
        std.mem.writeInt(u32, payload[0..4], self.frames, .big);
        std.mem.writeInt(u32, payload[4..8], 0, .big);
        var crc = std.hash.Crc32.init();
        crc.update("acTL");
        crc.update(payload);
        std.mem.writeInt(u32, self.out.items[self.actl_offset + 16 ..][0..4], crc.final(), .big);
        try png.writeChunk(&self.out, gpa, "IEND", &.{});
        return self.out.toOwnedSlice(gpa);
    }
};

test "apng: two frames, the first readable as a plain PNG" {
    const gpa = std.testing.allocator;
    var w = try Writer.init(gpa, 2, 2, 10);
    defer w.deinit();
    var a: [16]u8 = undefined;
    var b: [16]u8 = undefined;
    for (0..4) |i| {
        a[i * 4 ..][0..4].* = .{ 255, 0, 0, 255 };
        b[i * 4 ..][0..4].* = .{ 0, 255, 0, 255 };
    }
    try w.addFrame(&a);
    try w.addFrame(&b);
    const bytes = try w.finish();
    defer gpa.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "acTL") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "fdAT") != null);
    const img = try png.decode(gpa, bytes);
    defer gpa.free(img.rgba);
    try std.testing.expectEqual(@as(u32, 2), img.width);
    try std.testing.expectEqual(@as(u8, 255), img.rgba[0]);
    try std.testing.expectEqual(@as(u8, 0), img.rgba[1]);
}
