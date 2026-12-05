//! Glyph atlas for codepoints 32..255 (ASCII + Latin-1, so labels can show Å and °), built at
//! runtime from the embedded Noto Sans JP, the UI font (a proportional sans is far more legible than a monospace at
//! label sizes). It is a plain anti-aliased coverage bitmap at the size the labels are shown at,
//! not a distance field: see sdf_font.c. Rasterization is done by stb_truetype there; this
//! module owns the pixel buffer and exposes the glyph table to the GPU label renderer.
const std = @import("std");
const assets = @import("assets");

pub const first_codepoint: u21 = 32;
pub const last_codepoint: u21 = 255;
pub const glyph_count = last_codepoint - first_codepoint + 1; // 224

/// Mirrors `zm_glyph` in sdf_font.c.
pub const Glyph = extern struct {
    x0: c_int,
    y0: c_int,
    x1: c_int,
    y1: c_int,
    xoff: f32,
    yoff: f32,
    advance: f32,
};

extern fn zm_sdf_atlas_build(
    ttf: [*]const u8,
    ttf_len: c_int,
    pixel_height: f32,
    padding: c_int,
    atlas: [*]u8,
    atlas_w: c_int,
    atlas_h: c_int,
    glyphs: [*]Glyph,
    ascent_px: *f32,
    descent_px: *f32,
    line_gap_px: *f32,
) c_int;

pub const Atlas = struct {
    width: u32,
    height: u32,
    /// gpa-owned, width*height bytes; coverage, 255 = fully inside a stroke.
    pixels: []u8,
    /// index = codepoint - 32
    glyphs: [glyph_count]Glyph,
    px_height: f32,
    padding: f32,
    ascent: f32,
    descent: f32,
    line_gap: f32,

    /// Glyph for codepoint `ch`; '?' for codepoints outside 32..255 (and the C1 controls).
    pub fn glyph(self: *const Atlas, ch: u21) *const Glyph {
        const c: u21 = if ((ch >= first_codepoint and ch < 127) or (ch >= 160 and ch <= last_codepoint)) ch else '?';
        return &self.glyphs[c - first_codepoint];
    }

    /// Call `f(ctx, glyph)` for each UTF-8 codepoint of `text` (invalid bytes count as '?').
    pub fn eachGlyph(self: *const Atlas, text: []const u8, ctx: anytype, comptime f: fn (@TypeOf(ctx), *const Glyph) anyerror!void) !void {
        var i: usize = 0;
        while (i < text.len) {
            const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
            const cp: u21 = if (i + n <= text.len) (std.unicode.utf8Decode(text[i .. i + n]) catch '?') else '?';
            i += n;
            try f(ctx, self.glyph(cp));
        }
    }

    pub fn deinit(self: *Atlas, gpa: std.mem.Allocator) void {
        gpa.free(self.pixels);
        self.* = undefined;
    }
};

/// Empty pixels kept around every glyph bitmap: the shader grows the halo by sampling
/// neighboring texels, so the margin must cover its reach (1.5 px).
pub const default_padding: c_int = 2;
const atlas_sizes = [_]u32{ 256, 512, 1024 };

/// Build from the embedded UI font (Noto Sans JP) at `px_height` (the size labels are shown at) with `default_padding`,
/// trying atlas sizes 256, 512, 1024 until the C builder succeeds.
/// The font the atlas is built from: the bundled UI font unless the theme names another
/// (the app sets this from theme.font_ui_data before the first atlas is built).
pub var font_data: []const u8 = assets.font_noto_jp;

pub fn build(gpa: std.mem.Allocator, px_height: f32) !Atlas {
    const ttf = font_data;
    for (atlas_sizes) |size| {
        const pixels = try gpa.alloc(u8, @as(usize, size) * size);
        errdefer gpa.free(pixels);
        var atlas = Atlas{
            .width = size,
            .height = size,
            .pixels = pixels,
            .glyphs = undefined,
            .px_height = px_height,
            .padding = @floatFromInt(default_padding),
            .ascent = 0,
            .descent = 0,
            .line_gap = 0,
        };
        const rc = zm_sdf_atlas_build(
            ttf.ptr,
            @intCast(ttf.len),
            px_height,
            default_padding,
            pixels.ptr,
            @intCast(size),
            @intCast(size),
            &atlas.glyphs,
            &atlas.ascent,
            &atlas.descent,
            &atlas.line_gap,
        );
        switch (rc) {
            0 => return atlas,
            -1 => return error.FontLoadFailed,
            else => gpa.free(pixels), // too small: try the next size
        }
    }
    return error.AtlasTooSmall;
}

test "glyph atlas: Noto Sans JP at 48 px" {
    const gpa = std.testing.allocator;
    var atlas = try build(gpa, 48);
    defer atlas.deinit(gpa);

    try std.testing.expect(atlas.width >= 256 and atlas.height >= 256);
    try std.testing.expectEqual(@as(usize, atlas.width) * atlas.height, atlas.pixels.len);
    try std.testing.expect(atlas.ascent > 0);
    try std.testing.expect(atlas.descent < 0);

    // 'A' has a non-empty box that is partially covered (>128).
    const a = atlas.glyph('A');
    try std.testing.expect(a.x1 > a.x0 and a.y1 > a.y0);
    var inside: usize = 0;
    var y: usize = @intCast(a.y0);
    while (y < @as(usize, @intCast(a.y1))) : (y += 1) {
        var x: usize = @intCast(a.x0);
        while (x < @as(usize, @intCast(a.x1))) : (x += 1) {
            if (atlas.pixels[y * atlas.width + x] > 128) inside += 1;
        }
    }
    const area: usize = @intCast((a.x1 - a.x0) * (a.y1 - a.y0));
    try std.testing.expect(inside > 0);
    try std.testing.expect(inside < area);

    try std.testing.expect(atlas.glyph('M').advance > 0);

    // Space has no outline: zero-size box but a proper advance.
    const sp = atlas.glyph(' ');
    try std.testing.expectEqual(sp.x0, sp.x1);
    try std.testing.expect(sp.advance > 0);

    // Out-of-range codepoints map to '?'; Latin-1 Å and ° have outlines.
    try std.testing.expectEqual(atlas.glyph('?'), atlas.glyph(0));
    try std.testing.expectEqual(atlas.glyph('?'), atlas.glyph(0x2192));
    try std.testing.expect(atlas.glyph(0xC5).x1 > atlas.glyph(0xC5).x0);
    try std.testing.expect(atlas.glyph(0xB0).x1 > atlas.glyph(0xB0).x0);

    // All boxes lie inside the atlas; the font is proportional ('i' narrower than 'M').
    const w: c_int = @intCast(atlas.width);
    const h: c_int = @intCast(atlas.height);
    for (atlas.glyphs) |g| {
        try std.testing.expect(g.x0 >= 0 and g.y0 >= 0 and g.x1 <= w and g.y1 <= h);
        try std.testing.expect(g.x0 <= g.x1 and g.y0 <= g.y1);
    }
    try std.testing.expect(atlas.glyph('i').advance < atlas.glyph('M').advance);
}
