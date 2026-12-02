//! GIF writer: animated GIF from RGBA frames with no external tool (docs/ROADMAP.md
//! A3). Each frame gets its own 256-color palette (median cut over a 15-bit
//! histogram) and is LZW-compressed. Built in memory, written on finish.
const std = @import("std");

pub const Writer = struct {
    gpa: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,
    width: u32,
    height: u32,
    /// Frame delay in hundredths of a second.
    delay_cs: u16,
    frames: u32 = 0,
    /// LZW dictionary: child[(prefix << 8) | byte] = code (0 = none), reset per clear.
    child: []u16,
    /// Nearest-palette cache per 15-bit color (0xFF = not yet mapped).
    cache: []u8,

    pub fn init(gpa: std.mem.Allocator, width: u32, height: u32, fps: u32) !Writer {
        var w: Writer = .{
            .gpa = gpa,
            .width = width,
            .height = height,
            .delay_cs = @intCast(@max(100 / @max(fps, 1), 2)),
            .child = try gpa.alloc(u16, 4096 * 256),
            .cache = try gpa.alloc(u8, 32768),
        };
        errdefer gpa.free(w.child);
        errdefer gpa.free(w.cache);
        try w.out.appendSlice(gpa, "GIF89a");
        var lsd: [7]u8 = undefined;
        std.mem.writeInt(u16, lsd[0..2], @intCast(width), .little);
        std.mem.writeInt(u16, lsd[2..4], @intCast(height), .little);
        lsd[4] = 0x70; // no global color table, 8 bits per primary
        lsd[5] = 0;
        lsd[6] = 0;
        try w.out.appendSlice(gpa, &lsd);
        // NETSCAPE2.0 loop forever
        try w.out.appendSlice(gpa, &[_]u8{ 0x21, 0xFF, 0x0B } ++ "NETSCAPE2.0" ++ [_]u8{ 0x03, 0x01, 0x00, 0x00, 0x00 });
        return w;
    }

    pub fn deinit(self: *Writer) void {
        self.out.deinit(self.gpa);
        self.gpa.free(self.child);
        self.gpa.free(self.cache);
    }

    pub fn addFrame(self: *Writer, rgba: []const u8) !void {
        const gpa = self.gpa;
        const n = @as(usize, self.width) * self.height;
        std.debug.assert(rgba.len == n * 4);
        var palette: [256][3]u8 = undefined;
        const ncolors = quantize(rgba, &palette);
        const indices = try gpa.alloc(u8, n);
        defer gpa.free(indices);
        @memset(self.cache, 0xFF);
        for (0..n) |i| {
            const p = rgba[i * 4 ..][0..3];
            const key: usize = (@as(usize, p[0] >> 3) << 10) | (@as(usize, p[1] >> 3) << 5) | (p[2] >> 3);
            if (self.cache[key] == 0xFF) self.cache[key] = nearest(&palette, ncolors, p.*);
            indices[i] = self.cache[key];
        }
        // graphic control extension
        var gce: [8]u8 = .{ 0x21, 0xF9, 0x04, 0x00, 0, 0, 0, 0 };
        std.mem.writeInt(u16, gce[4..6], self.delay_cs, .little);
        try self.out.appendSlice(gpa, &gce);
        // image descriptor with a 256-entry local color table
        var desc: [10]u8 = undefined;
        desc[0] = 0x2C;
        std.mem.writeInt(u16, desc[1..3], 0, .little);
        std.mem.writeInt(u16, desc[3..5], 0, .little);
        std.mem.writeInt(u16, desc[5..7], @intCast(self.width), .little);
        std.mem.writeInt(u16, desc[7..9], @intCast(self.height), .little);
        desc[9] = 0x87; // local color table, 256 entries
        try self.out.appendSlice(gpa, &desc);
        for (0..256) |i| try self.out.appendSlice(gpa, &(if (i < ncolors) palette[i] else [3]u8{ 0, 0, 0 }));
        try self.out.append(gpa, 8); // LZW minimum code size
        try self.lzw(indices);
        try self.out.append(gpa, 0); // block terminator
        self.frames += 1;
    }

    pub fn finish(self: *Writer) ![]u8 {
        try self.out.append(self.gpa, 0x3B);
        return self.out.toOwnedSlice(self.gpa);
    }

    // ---------------------------------------------------------------- LZW

    const BitWriter = struct {
        out: *std.ArrayList(u8),
        gpa: std.mem.Allocator,
        acc: u32 = 0,
        nbits: u5 = 0,
        block: [255]u8 = undefined,
        block_len: u8 = 0,

        fn put(self: *BitWriter, code: u16, width: u5) !void {
            self.acc |= @as(u32, code) << self.nbits;
            self.nbits += width;
            while (self.nbits >= 8) {
                try self.byte(@truncate(self.acc));
                self.acc >>= 8;
                self.nbits -= 8;
            }
        }

        fn byte(self: *BitWriter, b: u8) !void {
            self.block[self.block_len] = b;
            self.block_len += 1;
            if (self.block_len == 255) try self.flushBlock();
        }

        fn flushBlock(self: *BitWriter) !void {
            if (self.block_len == 0) return;
            try self.out.append(self.gpa, self.block_len);
            try self.out.appendSlice(self.gpa, self.block[0..self.block_len]);
            self.block_len = 0;
        }

        fn finish(self: *BitWriter) !void {
            if (self.nbits > 0) try self.byte(@truncate(self.acc));
            try self.flushBlock();
        }
    };

    fn lzw(self: *Writer, data: []const u8) !void {
        const clear: u16 = 256;
        const eoi: u16 = 257;
        var bw: BitWriter = .{ .out = &self.out, .gpa = self.gpa };
        var width: u5 = 9;
        var next: u16 = 258;
        @memset(self.child, 0);
        try bw.put(clear, width);
        if (data.len == 0) {
            try bw.put(eoi, width);
            return bw.finish();
        }
        var prefix: u16 = data[0];
        for (data[1..]) |b| {
            const slot = (@as(usize, prefix) << 8) | b;
            if (self.child[slot] != 0) {
                prefix = self.child[slot];
                continue;
            }
            try bw.put(prefix, width);
            if (next < 4096) {
                self.child[slot] = next;
                next += 1;
                if (next > (@as(u16, 1) << @as(u4, @intCast(width))) and width < 12) width += 1;
            } else {
                try bw.put(clear, width);
                @memset(self.child, 0);
                next = 258;
                width = 9;
            }
            prefix = b;
        }
        try bw.put(prefix, width);
        try bw.put(eoi, width);
        try bw.finish();
    }

    // ---------------------------------------------------------------- palette

    const Bin = struct { key: u16, count: u32 };

    /// Median cut over the 15-bit histogram of the frame. Returns the palette size.
    fn quantize(rgba: []const u8, palette: *[256][3]u8) usize {
        var hist: [32768]u32 = @splat(0);
        var i: usize = 0;
        while (i + 3 < rgba.len) : (i += 4) {
            const key = (@as(u16, rgba[i] >> 3) << 10) | (@as(u16, rgba[i + 1] >> 3) << 5) | (rgba[i + 2] >> 3);
            hist[key] += 1;
        }
        var bins_buf: [32768]Bin = undefined;
        var nbins: usize = 0;
        for (hist, 0..) |c, k| if (c > 0) {
            bins_buf[nbins] = .{ .key = @intCast(k), .count = c };
            nbins += 1;
        };
        const bins = bins_buf[0..nbins];
        // boxes are index ranges over `bins`
        var boxes: [256][2]usize = undefined;
        var nboxes: usize = 1;
        boxes[0] = .{ 0, nbins };
        while (nboxes < 256) {
            // split the box with the most bins (ties: first)
            var best: ?usize = null;
            for (boxes[0..nboxes], 0..) |b, k| if (b[1] - b[0] > 1 and (best == null or b[1] - b[0] > boxes[best.?][1] - boxes[best.?][0])) {
                best = k;
            };
            const bi = best orelse break;
            const b = boxes[bi];
            const slice = bins[b[0]..b[1]];
            // longest axis
            var lo = [3]u8{ 31, 31, 31 };
            var hi = [3]u8{ 0, 0, 0 };
            for (slice) |s| {
                const c = split(s.key);
                inline for (0..3) |ch| {
                    lo[ch] = @min(lo[ch], c[ch]);
                    hi[ch] = @max(hi[ch], c[ch]);
                }
            }
            var axis: usize = 0;
            if (hi[1] - lo[1] > hi[axis] - lo[axis]) axis = 1;
            if (hi[2] - lo[2] > hi[axis] - lo[axis]) axis = 2;
            std.mem.sort(Bin, slice, axis, lessOnAxis);
            // split at the count median
            var total: u64 = 0;
            for (slice) |s| total += s.count;
            var acc: u64 = 0;
            var cut: usize = 1;
            for (slice, 0..) |s, k| {
                acc += s.count;
                if (acc * 2 >= total) {
                    cut = @max(k, 1);
                    break;
                }
            }
            if (cut >= slice.len) cut = slice.len - 1;
            boxes[bi] = .{ b[0], b[0] + cut };
            boxes[nboxes] = .{ b[0] + cut, b[1] };
            nboxes += 1;
        }
        for (boxes[0..nboxes], 0..) |b, k| {
            var sum = [3]u64{ 0, 0, 0 };
            var cnt: u64 = 0;
            for (bins[b[0]..b[1]]) |s| {
                const c = split(s.key);
                inline for (0..3) |ch| sum[ch] += @as(u64, c[ch] * 8 + 4) * s.count;
                cnt += s.count;
            }
            inline for (0..3) |ch| palette[k][ch] = if (cnt > 0) @intCast(@min(sum[ch] / cnt, 255)) else 0;
        }
        return nboxes;
    }

    fn split(key: u16) [3]u8 {
        return .{ @intCast((key >> 10) & 31), @intCast((key >> 5) & 31), @intCast(key & 31) };
    }

    fn lessOnAxis(axis: usize, a: Bin, b: Bin) bool {
        return split(a.key)[axis] < split(b.key)[axis];
    }

    fn nearest(palette: *const [256][3]u8, n: usize, c: [3]u8) u8 {
        var best: usize = 0;
        var best_d: i32 = std.math.maxInt(i32);
        for (palette[0..n], 0..) |p, k| {
            const dr = @as(i32, p[0]) - c[0];
            const dg = @as(i32, p[1]) - c[1];
            const db = @as(i32, p[2]) - c[2];
            const d = dr * dr + dg * dg + db * db;
            if (d < best_d) {
                best_d = d;
                best = k;
            }
        }
        return @intCast(best);
    }
};

// ---------------------------------------------------------------- tests

/// Minimal LZW decoder for the test (first image of a GIF written above).
fn decodeLzw(gpa: std.mem.Allocator, blocks: []const u8, expected: usize) ![]u8 {
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);
    var p: usize = 0;
    while (blocks[p] != 0) {
        const len = blocks[p];
        try data.appendSlice(gpa, blocks[p + 1 ..][0..len]);
        p += 1 + len;
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var dict: [4096][]u8 = undefined;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    for (0..256) |i| dict[i] = try a.dupe(u8, &.{@intCast(i)});
    var next: usize = 258;
    var width: u5 = 9;
    var acc: u32 = 0;
    var nbits: u5 = 0;
    var bp: usize = 0;
    var prev: ?[]u8 = null;
    while (out.items.len < expected) {
        while (nbits < width) {
            acc |= @as(u32, data.items[bp]) << nbits;
            bp += 1;
            nbits += 8;
        }
        const code: usize = acc & ((@as(u32, 1) << @as(u5, width)) - 1);
        acc >>= width;
        nbits -= width;
        if (code == 256) {
            next = 258;
            width = 9;
            prev = null;
            continue;
        }
        if (code == 257) break;
        var entry: []u8 = undefined;
        if (code < next) {
            entry = dict[code];
        } else {
            entry = try a.alloc(u8, prev.?.len + 1);
            @memcpy(entry[0..prev.?.len], prev.?);
            entry[prev.?.len] = prev.?[0];
        }
        try out.appendSlice(gpa, entry);
        if (prev) |pv| if (next < 4096) {
            const e = try a.alloc(u8, pv.len + 1);
            @memcpy(e[0..pv.len], pv);
            e[pv.len] = entry[0];
            dict[next] = e;
            next += 1;
            if (next > (@as(usize, 1) << @as(u6, width)) and width < 12) width += 1;
        };
        prev = entry;
    }
    return out.toOwnedSlice(gpa);
}

test "gif: palette and LZW round trip" {
    const gpa = std.testing.allocator;
    const w: u32 = 16;
    const h: u32 = 8;
    var rgba: [w * h * 4]u8 = undefined;
    for (0..w * h) |i| {
        rgba[i * 4] = @intCast((i * 16) & 255);
        rgba[i * 4 + 1] = @intCast((i * 7) & 255);
        rgba[i * 4 + 2] = 40;
        rgba[i * 4 + 3] = 255;
    }
    var g = try Writer.init(gpa, w, h, 20);
    defer g.deinit();
    try g.addFrame(&rgba);
    try g.addFrame(&rgba);
    const bytes = try g.finish();
    defer gpa.free(bytes);
    try std.testing.expect(std.mem.startsWith(u8, bytes, "GIF89a"));
    try std.testing.expectEqual(@as(u8, 0x3B), bytes[bytes.len - 1]);
    // first image: after header 13 + netscape 19 + gce 8 + descriptor 10 + palette 768 + min code size 1
    const start = 13 + 19 + 8 + 10 + 768 + 1;
    const idx = try decodeLzw(gpa, bytes[start..], w * h);
    defer gpa.free(idx);
    try std.testing.expectEqual(@as(usize, w * h), idx.len);
    // every pixel maps to a palette color within quantization error (5 bits per channel)
    const pal = bytes[start - 769 ..][0..768];
    for (0..w * h) |i| {
        const p = pal[@as(usize, idx[i]) * 3 ..][0..3];
        try std.testing.expect(@abs(@as(i32, p[0]) - rgba[i * 4]) <= 8);
    }
}
