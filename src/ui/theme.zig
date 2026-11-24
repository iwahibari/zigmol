//! Dark theme matching docs/mock (zigmol UIモック). Values are the mock's CSS.
const c = @import("c");

pub const Rgb = struct { r: u8, g: u8, b: u8 };

pub inline fn hex(comptime s: []const u8) Rgb {
    if (s.len != 7 or s[0] != '#') @compileError("expected #rrggbb");
    return comptime .{
        .r = parseHexByte(s[1..3]),
        .g = parseHexByte(s[3..5]),
        .b = parseHexByte(s[5..7]),
    };
}

fn parseHexByte(comptime s: []const u8) u8 {
    var v: u8 = 0;
    for (s) |ch| {
        const d: u8 = switch (ch) {
            '0'...'9' => ch - '0',
            'a'...'f' => ch - 'a' + 10,
            'A'...'F' => ch - 'A' + 10,
            else => @compileError("bad hex digit"),
        };
        v = v * 16 + d;
    }
    return v;
}

pub fn vec4(rgb: Rgb, a: f32) c.ImVec4 {
    return .{
        .x = @as(f32, @floatFromInt(rgb.r)) / 255.0,
        .y = @as(f32, @floatFromInt(rgb.g)) / 255.0,
        .z = @as(f32, @floatFromInt(rgb.b)) / 255.0,
        .w = a,
    };
}

/// IM_COL32 packing (ABGR in memory order R,G,B,A).
pub fn col32(rgb: Rgb, a: u8) c.ImU32 {
    return @as(c.ImU32, rgb.r) | (@as(c.ImU32, rgb.g) << 8) | (@as(c.ImU32, rgb.b) << 16) | (@as(c.ImU32, a) << 24);
}

pub fn luminance(rgb: Rgb) f32 {
    return (0.2126 * @as(f32, @floatFromInt(rgb.r)) + 0.7152 * @as(f32, @floatFromInt(rgb.g)) + 0.0722 * @as(f32, @floatFromInt(rgb.b))) / 255.0;
}

// --- palette (mock)
pub const app_bg = hex("#0a0b0d");
pub const panel_bg = hex("#111317");
pub const border = hex("#23272e");
pub const text = hex("#e7e9ee");
pub const text_muted = hex("#9aa1ad");
pub const text_dim = hex("#7d8591");
pub const text_soft = hex("#c9cdd4");
pub const hover_bg = hex("#1f232a");
pub const chip_on_bg = hex("#262b33");
pub const chip_on_border = hex("#434a56");
pub const field_bg = hex("#181b20");
pub const field_border = hex("#343a44");
pub const btn_hover_bg = hex("#22262d");
pub const btn_hover_border = hex("#4a515c");
pub const swatch_border = hex("#5a626e");
pub const accent = hex("#f5c84c");
pub const accent_text = hex("#111317");
pub const ok_green = hex("#46a758");
pub const err_red = hex("#ff8a80");
pub const warn_yellow = hex("#f5c84c");
pub const helix = hex("#0b7a7a");
pub const strand = hex("#a3229a");
pub const chain_a = hex("#f08a7e");
pub const chain_b = hex("#7b74f0");
pub const cmd_green = hex("#b9e6c9");
pub const link_blue = hex("#9ecbff");
pub const axis_x = hex("#e5484d");
pub const axis_y = hex("#46a758");
pub const axis_z = hex("#5b8def");
pub const logo_gray = hex("#8a8f9c");
pub const white = hex("#ffffff");
pub const black = hex("#000000");

/// Layout metrics (logical pixels; scaled by UI scale at runtime).
pub const menubar_h: f32 = 36;
pub const footer_h: f32 = 24;
pub const tab_h: f32 = 32;
pub const chip_h: f32 = 24;
pub const input_h: f32 = 36;
pub const splitter_w: f32 = 11;
pub const panel_min_w: f32 = 320;
pub const panel_default_w: f32 = 540;
pub const upper_default_h: f32 = 284;
pub const upper_min_h: f32 = 80;
pub const font_ui: f32 = 12.5;
pub const font_mono: f32 = 12.0;
pub const font_small: f32 = 11.5;

/// Apply global ImGui style values. Colors for custom widgets are pushed per widget.
pub fn apply(style: *c.ImGuiStyle) void {
    style.WindowRounding = 0;
    style.WindowBorderSize = 0;
    style.WindowPadding = .{ .x = 0, .y = 0 };
    style.ChildRounding = 0;
    style.ChildBorderSize = 0;
    style.PopupRounding = 8;
    style.PopupBorderSize = 1;
    style.FrameRounding = 5;
    style.FrameBorderSize = 0;
    style.FramePadding = .{ .x = 9, .y = 3 };
    style.ItemSpacing = .{ .x = 2, .y = 2 };
    style.ItemInnerSpacing = .{ .x = 6, .y = 4 };
    style.ScrollbarSize = 8;
    style.ScrollbarRounding = 4;
    style.GrabRounding = 4;
    style.TabRounding = 0;
    style.WindowMinSize = .{ .x = 1, .y = 1 };

    const col = &style.Colors;
    col[@intCast(c.ImGuiCol_Text)] = vec4(text, 1);
    col[@intCast(c.ImGuiCol_TextDisabled)] = vec4(text_dim, 1);
    col[@intCast(c.ImGuiCol_WindowBg)] = vec4(panel_bg, 1);
    col[@intCast(c.ImGuiCol_ChildBg)] = vec4(panel_bg, 0);
    col[@intCast(c.ImGuiCol_PopupBg)] = vec4(field_bg, 1);
    col[@intCast(c.ImGuiCol_Border)] = vec4(border, 1);
    col[@intCast(c.ImGuiCol_FrameBg)] = vec4(app_bg, 1);
    col[@intCast(c.ImGuiCol_FrameBgHovered)] = vec4(field_bg, 1);
    col[@intCast(c.ImGuiCol_FrameBgActive)] = vec4(field_bg, 1);
    col[@intCast(c.ImGuiCol_TitleBg)] = vec4(panel_bg, 1);
    col[@intCast(c.ImGuiCol_TitleBgActive)] = vec4(panel_bg, 1);
    col[@intCast(c.ImGuiCol_MenuBarBg)] = vec4(panel_bg, 1);
    col[@intCast(c.ImGuiCol_ScrollbarBg)] = vec4(panel_bg, 0);
    col[@intCast(c.ImGuiCol_ScrollbarGrab)] = vec4(field_border, 1);
    col[@intCast(c.ImGuiCol_ScrollbarGrabHovered)] = vec4(chip_on_border, 1);
    col[@intCast(c.ImGuiCol_ScrollbarGrabActive)] = vec4(btn_hover_border, 1);
    col[@intCast(c.ImGuiCol_CheckMark)] = vec4(text, 1);
    col[@intCast(c.ImGuiCol_SliderGrab)] = vec4(text_soft, 1);
    col[@intCast(c.ImGuiCol_Button)] = vec4(field_bg, 1);
    col[@intCast(c.ImGuiCol_ButtonHovered)] = vec4(btn_hover_bg, 1);
    col[@intCast(c.ImGuiCol_ButtonActive)] = vec4(chip_on_bg, 1);
    col[@intCast(c.ImGuiCol_Header)] = vec4(chip_on_bg, 1);
    col[@intCast(c.ImGuiCol_HeaderHovered)] = vec4(hover_bg, 1);
    col[@intCast(c.ImGuiCol_HeaderActive)] = vec4(chip_on_bg, 1);
    col[@intCast(c.ImGuiCol_Separator)] = vec4(border, 1);
    col[@intCast(c.ImGuiCol_TextSelectedBg)] = vec4(link_blue, 0.35);
    col[@intCast(c.ImGuiCol_NavCursor)] = vec4(link_blue, 0.8);
}

test "hex parsing" {
    const std = @import("std");
    const v = hex("#f5c84c");
    try std.testing.expectEqual(@as(u8, 0xf5), v.r);
    try std.testing.expectEqual(@as(u8, 0xc8), v.g);
    try std.testing.expectEqual(@as(u8, 0x4c), v.b);
    try std.testing.expectEqual(@as(c.ImU32, 0xff4cc8f5), col32(v, 255));
}
