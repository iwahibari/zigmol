//! Theme matching docs/mock (zigmol メイン画面, Zed-like: flat gray docks, 1 px borders,
//! 22 px bars). Values are the mock's CSS.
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
/// Dock / window background.
pub const app_bg = hex("#333333");
/// Bars: header, dock headers, tab strips, user bubbles.
pub const panel_bg = hex("#2b2b2b");
/// Editors and fields: command transcript input, shell, JSON, composer.
pub const field_bg = hex("#1e1e1e");
/// 1 px borders between docks and bars (dark, so they do not draw the eye).
pub const border = hex("#474747");
/// Splitter line while hovered or dragged.
pub const border_active = hex("#8a8a8a");
/// Row separators inside a dock.
pub const border_soft = hex("#555555");
/// Card borders (chat tool cards, user bubbles).
pub const border_mid = hex("#777777");
pub const text = hex("#ececec");
pub const text_soft = hex("#c4c4c4");
pub const text_muted = hex("#b0b0b0");
pub const text_dim = hex("#8f8f8f");
pub const hover_bg = hex("#444444");
pub const row_hover_bg = hex("#3d3d3d");
pub const chip_on_bg = hex("#4a4a4a");
pub const chip_on_border = hex("#bdbdbd");
pub const field_border = hex("#8a8a8a");
pub const btn_hover_bg = hex("#4a4a4a");
pub const btn_hover_border = hex("#ffffff");
pub const icon_hover_bg = hex("#555555");
pub const icon_on_bg = hex("#5e5e5e");
pub const tab_on_bg = hex("#000000");
pub const swatch_border = hex("#bdbdbd");
pub const scrollbar = hex("#6a6a6a");
pub const accent = hex("#e5c07b");
pub const accent_text = hex("#1e1e1e");
/// Selection color (same as scene.accent): sequence cells, the status-bar square.
pub const selection = hex("#39ff14");
pub const selection_text = hex("#102000");
pub const ok_green = hex("#9fd89f");
pub const err_red = hex("#ff9a92");
pub const warn_yellow = hex("#e5c07b");
pub const helix = hex("#0b7a7a");
pub const strand = hex("#a3229a");
pub const chain_a = hex("#f08a7e");
pub const chain_b = hex("#7b74f0");
pub const cmd_green = hex("#9fd89f");
pub const pre_text = hex("#d8d8d8");
pub const link_blue = hex("#9cc4ff");
pub const axis_x = hex("#e5484d");
pub const axis_y = hex("#46a758");
pub const axis_z = hex("#5b8def");
pub const logo_gray = hex("#a0a0a0");
pub const white = hex("#ffffff");
pub const black = hex("#000000");

/// Layout metrics (logical pixels; scaled by UI scale at runtime).
pub const menubar_h: f32 = 28;
pub const footer_h: f32 = 24;
pub const bar_h: f32 = 26;
pub const tab_h: f32 = 26;
pub const tab_min_w: f32 = 112;
pub const chip_h: f32 = 24;
pub const chip_gap: f32 = 3;
pub const section_gap: f32 = 14;
pub const icon_btn_w: f32 = 24;
pub const icon_btn_h: f32 = 22;
pub const input_h: f32 = 30;
pub const composer_h: f32 = 88;
pub const splitter_w: f32 = 10;
pub const dock_collapsed_w: f32 = 30;
pub const dock_toggle_w: f32 = 30;
pub const left_default_w: f32 = 390;
pub const left_min_w: f32 = 200;
pub const left_max_w: f32 = 640;
pub const right_default_w: f32 = 430;
pub const right_min_w: f32 = 240;
pub const right_max_w: f32 = 720;
pub const center_min_w: f32 = 200;
pub const row_h: f32 = 34;
pub const dock_pad: f32 = 10;
pub const radius: f32 = 2;
pub const font_ui: f32 = 13.5;
pub const font_mono: f32 = 13;
pub const font_small: f32 = 12;
pub const font_tooltip: f32 = 14;
pub const tooltip_rounding: f32 = 6;
pub const font_tiny: f32 = 11;

/// Apply global ImGui style values. Colors for custom widgets are pushed per widget.
pub fn apply(style: *c.ImGuiStyle) void {
    style.WindowRounding = 0;
    style.WindowBorderSize = 0;
    style.WindowPadding = .{ .x = 10, .y = 7 }; // only tooltips use the default; every other window pushes its own
    style.ChildRounding = 0;
    style.ChildBorderSize = 0;
    style.PopupRounding = 0;
    style.PopupBorderSize = 1;
    style.FrameRounding = radius;
    style.FrameBorderSize = 0;
    style.FramePadding = .{ .x = 6, .y = 4 };
    style.ItemSpacing = .{ .x = 4, .y = 4 };
    style.ItemInnerSpacing = .{ .x = 6, .y = 4 };
    style.ScrollbarSize = 6;
    style.ScrollbarRounding = 0;
    style.GrabRounding = 0;
    style.GrabMinSize = 8;
    style.TabRounding = 0;
    style.WindowMinSize = .{ .x = 1, .y = 1 };

    const col = &style.Colors;
    col[@intCast(c.ImGuiCol_Text)] = vec4(text, 1);
    col[@intCast(c.ImGuiCol_TextDisabled)] = vec4(text_dim, 1);
    col[@intCast(c.ImGuiCol_WindowBg)] = vec4(app_bg, 1);
    col[@intCast(c.ImGuiCol_ChildBg)] = vec4(app_bg, 0);
    col[@intCast(c.ImGuiCol_PopupBg)] = vec4(panel_bg, 1);
    col[@intCast(c.ImGuiCol_Border)] = vec4(border, 1);
    col[@intCast(c.ImGuiCol_FrameBg)] = vec4(field_bg, 1);
    col[@intCast(c.ImGuiCol_FrameBgHovered)] = vec4(field_bg, 1);
    col[@intCast(c.ImGuiCol_FrameBgActive)] = vec4(field_bg, 1);
    col[@intCast(c.ImGuiCol_TitleBg)] = vec4(panel_bg, 1);
    col[@intCast(c.ImGuiCol_TitleBgActive)] = vec4(panel_bg, 1);
    col[@intCast(c.ImGuiCol_MenuBarBg)] = vec4(panel_bg, 1);
    col[@intCast(c.ImGuiCol_ScrollbarBg)] = vec4(app_bg, 0);
    col[@intCast(c.ImGuiCol_ScrollbarGrab)] = vec4(scrollbar, 1);
    col[@intCast(c.ImGuiCol_ScrollbarGrabHovered)] = vec4(field_border, 1);
    col[@intCast(c.ImGuiCol_ScrollbarGrabActive)] = vec4(border, 1);
    col[@intCast(c.ImGuiCol_CheckMark)] = vec4(text, 1);
    col[@intCast(c.ImGuiCol_SliderGrab)] = vec4(text, 1);
    col[@intCast(c.ImGuiCol_SliderGrabActive)] = vec4(white, 1);
    col[@intCast(c.ImGuiCol_Button)] = vec4(app_bg, 1);
    col[@intCast(c.ImGuiCol_ButtonHovered)] = vec4(hover_bg, 1);
    col[@intCast(c.ImGuiCol_ButtonActive)] = vec4(chip_on_bg, 1);
    col[@intCast(c.ImGuiCol_Header)] = vec4(chip_on_bg, 1);
    col[@intCast(c.ImGuiCol_HeaderHovered)] = vec4(row_hover_bg, 1);
    col[@intCast(c.ImGuiCol_HeaderActive)] = vec4(chip_on_bg, 1);
    col[@intCast(c.ImGuiCol_Separator)] = vec4(border_soft, 1);
    col[@intCast(c.ImGuiCol_TextSelectedBg)] = vec4(link_blue, 0.35);
    col[@intCast(c.ImGuiCol_NavCursor)] = vec4(white, 0.8);
}

test "hex parsing" {
    const std = @import("std");
    const v = hex("#e5c07b");
    try std.testing.expectEqual(@as(u8, 0xe5), v.r);
    try std.testing.expectEqual(@as(u8, 0xc0), v.g);
    try std.testing.expectEqual(@as(u8, 0x7b), v.b);
    try std.testing.expectEqual(@as(c.ImU32, 0xff7bc0e5), col32(v, 255));
}
