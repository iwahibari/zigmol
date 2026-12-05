//! Color values for commands: `#rgb`, `#rrggbb`, or a named color.
const std = @import("std");

pub const Rgb = [3]u8;

pub const Named = struct { name: []const u8, rgb: Rgb };

/// Common names (CSS/X11 subset). Kept short on purpose: schemes do the heavy lifting.
pub const names = [_]Named{
    .{ .name = "black", .rgb = .{ 0x00, 0x00, 0x00 } },
    .{ .name = "white", .rgb = .{ 0xff, 0xff, 0xff } },
    .{ .name = "red", .rgb = .{ 0xff, 0x00, 0x00 } },
    .{ .name = "green", .rgb = .{ 0x00, 0x80, 0x00 } },
    .{ .name = "blue", .rgb = .{ 0x00, 0x00, 0xff } },
    .{ .name = "yellow", .rgb = .{ 0xff, 0xff, 0x00 } },
    .{ .name = "cyan", .rgb = .{ 0x00, 0xff, 0xff } },
    .{ .name = "magenta", .rgb = .{ 0xff, 0x00, 0xff } },
    .{ .name = "orange", .rgb = .{ 0xff, 0xa5, 0x00 } },
    .{ .name = "purple", .rgb = .{ 0x80, 0x00, 0x80 } },
    .{ .name = "pink", .rgb = .{ 0xff, 0xc0, 0xcb } },
    .{ .name = "brown", .rgb = .{ 0xa5, 0x2a, 0x2a } },
    .{ .name = "gray", .rgb = .{ 0x80, 0x80, 0x80 } },
    .{ .name = "grey", .rgb = .{ 0x80, 0x80, 0x80 } },
    .{ .name = "lightgray", .rgb = .{ 0xd3, 0xd3, 0xd3 } },
    .{ .name = "darkgray", .rgb = .{ 0xa9, 0xa9, 0xa9 } },
    .{ .name = "dimgray", .rgb = .{ 0x69, 0x69, 0x69 } },
    .{ .name = "silver", .rgb = .{ 0xc0, 0xc0, 0xc0 } },
    .{ .name = "salmon", .rgb = .{ 0xfa, 0x80, 0x72 } },
    .{ .name = "coral", .rgb = .{ 0xff, 0x7f, 0x50 } },
    .{ .name = "tomato", .rgb = .{ 0xff, 0x63, 0x47 } },
    .{ .name = "orangered", .rgb = .{ 0xff, 0x45, 0x00 } },
    .{ .name = "crimson", .rgb = .{ 0xdc, 0x14, 0x3c } },
    .{ .name = "firebrick", .rgb = .{ 0xb2, 0x22, 0x22 } },
    .{ .name = "darkred", .rgb = .{ 0x8b, 0x00, 0x00 } },
    .{ .name = "maroon", .rgb = .{ 0x80, 0x00, 0x00 } },
    .{ .name = "gold", .rgb = .{ 0xff, 0xd7, 0x00 } },
    .{ .name = "goldenrod", .rgb = .{ 0xda, 0xa5, 0x20 } },
    .{ .name = "khaki", .rgb = .{ 0xf0, 0xe6, 0x8c } },
    .{ .name = "tan", .rgb = .{ 0xd2, 0xb4, 0x8c } },
    .{ .name = "wheat", .rgb = .{ 0xf5, 0xde, 0xb3 } },
    .{ .name = "beige", .rgb = .{ 0xf5, 0xf5, 0xdc } },
    .{ .name = "ivory", .rgb = .{ 0xff, 0xff, 0xf0 } },
    .{ .name = "lime", .rgb = .{ 0x00, 0xff, 0x00 } },
    .{ .name = "limegreen", .rgb = .{ 0x32, 0xcd, 0x32 } },
    .{ .name = "chartreuse", .rgb = .{ 0x7f, 0xff, 0x00 } },
    .{ .name = "lightgreen", .rgb = .{ 0x90, 0xee, 0x90 } },
    .{ .name = "forestgreen", .rgb = .{ 0x22, 0x8b, 0x22 } },
    .{ .name = "seagreen", .rgb = .{ 0x2e, 0x8b, 0x57 } },
    .{ .name = "darkgreen", .rgb = .{ 0x00, 0x64, 0x00 } },
    .{ .name = "olive", .rgb = .{ 0x80, 0x80, 0x00 } },
    .{ .name = "teal", .rgb = .{ 0x00, 0x80, 0x80 } },
    .{ .name = "aquamarine", .rgb = .{ 0x7f, 0xff, 0xd4 } },
    .{ .name = "turquoise", .rgb = .{ 0x40, 0xe0, 0xd0 } },
    .{ .name = "lightblue", .rgb = .{ 0xad, 0xd8, 0xe6 } },
    .{ .name = "skyblue", .rgb = .{ 0x87, 0xce, 0xeb } },
    .{ .name = "deepskyblue", .rgb = .{ 0x00, 0xbf, 0xff } },
    .{ .name = "dodgerblue", .rgb = .{ 0x1e, 0x90, 0xff } },
    .{ .name = "cornflowerblue", .rgb = .{ 0x64, 0x95, 0xed } },
    .{ .name = "steelblue", .rgb = .{ 0x46, 0x82, 0xb4 } },
    .{ .name = "royalblue", .rgb = .{ 0x41, 0x69, 0xe1 } },
    .{ .name = "navy", .rgb = .{ 0x00, 0x00, 0x80 } },
    .{ .name = "darkblue", .rgb = .{ 0x00, 0x00, 0x8b } },
    .{ .name = "slategray", .rgb = .{ 0x70, 0x80, 0x90 } },
    .{ .name = "indigo", .rgb = .{ 0x4b, 0x00, 0x82 } },
    .{ .name = "violet", .rgb = .{ 0xee, 0x82, 0xee } },
    .{ .name = "orchid", .rgb = .{ 0xda, 0x70, 0xd6 } },
    .{ .name = "plum", .rgb = .{ 0xdd, 0xa0, 0xdd } },
    .{ .name = "lavender", .rgb = .{ 0xe6, 0xe6, 0xfa } },
    .{ .name = "hotpink", .rgb = .{ 0xff, 0x69, 0xb4 } },
    .{ .name = "deeppink", .rgb = .{ 0xff, 0x14, 0x93 } },
    .{ .name = "lightyellow", .rgb = .{ 0xff, 0xff, 0xe0 } },
    .{ .name = "sandybrown", .rgb = .{ 0xf4, 0xa4, 0x60 } },
    .{ .name = "chocolate", .rgb = .{ 0xd2, 0x69, 0x1e } },
    .{ .name = "sienna", .rgb = .{ 0xa0, 0x52, 0x2d } },
};

pub fn nameList(buf: [][]const u8) []const []const u8 {
    for (names, 0..) |n, i| buf[i] = n.name;
    return buf[0..names.len];
}

fn hexDigit(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => null,
    };
}

/// Parse `#rgb`, `#rrggbb` or a name (case-insensitive). Null when not a color.
pub fn parse(text: []const u8) ?Rgb {
    if (text.len == 0) return null;
    if (text[0] == '#') {
        const digits = text[1..];
        if (digits.len == 6) {
            var out: Rgb = undefined;
            for (0..3) |i| {
                const hi = hexDigit(digits[2 * i]) orelse return null;
                const lo = hexDigit(digits[2 * i + 1]) orelse return null;
                out[i] = hi * 16 + lo;
            }
            return out;
        }
        if (digits.len == 3) {
            var out: Rgb = undefined;
            for (0..3) |i| {
                const d = hexDigit(digits[i]) orelse return null;
                out[i] = d * 17;
            }
            return out;
        }
        return null;
    }
    for (names) |n| if (std.ascii.eqlIgnoreCase(n.name, text)) return n.rgb;
    return null;
}

/// `#rrggbb` text of a color.
pub fn hex(buf: *[7]u8, rgb: Rgb) []const u8 {
    return std.fmt.bufPrint(buf, "#{x:0>2}{x:0>2}{x:0>2}", .{ rgb[0], rgb[1], rgb[2] }) catch unreachable;
}

/// A color with an optional alpha: `#rrggbbaa` gives one, every other spelling leaves it null.
pub const Rgba = struct { rgb: Rgb, alpha: ?u8 = null };

pub fn parseRgba(text: []const u8) ?Rgba {
    if (text.len == 9 and text[0] == '#') {
        var out: [4]u8 = undefined;
        for (0..4) |i| {
            const hi = hexDigit(text[1 + 2 * i]) orelse return null;
            const lo = hexDigit(text[2 + 2 * i]) orelse return null;
            out[i] = hi * 16 + lo;
        }
        return .{ .rgb = .{ out[0], out[1], out[2] }, .alpha = out[3] };
    }
    return .{ .rgb = parse(text) orelse return null };
}

/// `#rrggbbaa`.
pub fn hexRgba(buf: *[9]u8, rgb: Rgb, alpha: u8) []const u8 {
    return std.fmt.bufPrint(buf, "#{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{ rgb[0], rgb[1], rgb[2], alpha }) catch unreachable;
}

/// Name of a color when it is in the table, else its hex text.
pub fn describe(buf: *[7]u8, rgb: Rgb) []const u8 {
    for (names) |n| if (std.mem.eql(u8, &n.rgb, &rgb)) return n.name;
    return hex(buf, rgb);
}

/// Closest table name for a misspelled color (edit distance ≤ 2).
pub fn suggest(word: []const u8) ?[]const u8 {
    var buf: [names.len][]const u8 = undefined;
    return @import("spec.zig").closest(word, nameList(&buf), 2);
}

test "color parsing" {
    try std.testing.expectEqual(Rgb{ 0xff, 0xaa, 0x00 }, parse("#ffaa00").?);
    try std.testing.expectEqual(@as(?u8, 0x80), parseRgba("#ffaa0080").?.alpha);
    try std.testing.expectEqual(@as(?u8, null), parseRgba("red").?.alpha);
    try std.testing.expect(parseRgba("#ffaa00zz") == null);
    try std.testing.expectEqual(Rgb{ 0xff, 0xff, 0xff }, parse("#FFF").?);
    try std.testing.expectEqual(Rgb{ 0xff, 0x00, 0x00 }, parse("Red").?);
    try std.testing.expect(parse("#ggg") == null);
    try std.testing.expect(parse("bychain") == null);
    var buf: [7]u8 = undefined;
    try std.testing.expectEqualStrings("#0a0b0c", hex(&buf, .{ 10, 11, 12 }));
    try std.testing.expectEqualStrings("red", describe(&buf, .{ 255, 0, 0 }));
    try std.testing.expectEqualStrings("red", suggest("rde").?);
}
