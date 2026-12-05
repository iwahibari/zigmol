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

// --- palette: the dark set below is the compile-time default (assets/themes/dark.json holds the
// same values; a test keeps them equal). Every color is a runtime variable: theme_file.apply
// writes a theme (built-in or a JSON file in the themes folder) over them.

pub const Palette = struct {
    app_bg: Rgb,
    panel_bg: Rgb,
    field_bg: Rgb,
    border: Rgb,
    border_active: Rgb,
    border_soft: Rgb,
    border_mid: Rgb,
    text: Rgb,
    text_strong: Rgb,
    text_soft: Rgb,
    text_muted: Rgb,
    text_dim: Rgb,
    hover_bg: Rgb,
    row_hover_bg: Rgb,
    chip_on_bg: Rgb,
    chip_on_border: Rgb,
    field_border: Rgb,
    btn_hover_bg: Rgb,
    btn_hover_border: Rgb,
    icon_hover_bg: Rgb,
    icon_on_bg: Rgb,
    tab_on_bg: Rgb,
    swatch_border: Rgb,
    scrollbar: Rgb,
    accent: Rgb,
    accent_text: Rgb,
    ok_green: Rgb,
    err_red: Rgb,
    warn_yellow: Rgb,
    cmd_green: Rgb,
    pre_text: Rgb,
    link_blue: Rgb,
    logo_gray: Rgb,
    logo_ink: Rgb,
    selection: Rgb,
    selection_text: Rgb,
    helix: Rgb,
    strand: Rgb,
    axis_x: Rgb,
    axis_y: Rgb,
    axis_z: Rgb,
    view_text_on_light: Rgb,
};

pub const dark: Palette = .{
    .app_bg = hex("#333333"),
    .panel_bg = hex("#2b2b2b"),
    .field_bg = hex("#1e1e1e"),
    .border = hex("#474747"),
    .border_active = hex("#8a8a8a"),
    .border_soft = hex("#555555"),
    .border_mid = hex("#777777"),
    .text = hex("#ececec"),
    .text_strong = hex("#ffffff"),
    .text_soft = hex("#c4c4c4"),
    .text_muted = hex("#b0b0b0"),
    .text_dim = hex("#8f8f8f"),
    .hover_bg = hex("#444444"),
    .row_hover_bg = hex("#3d3d3d"),
    .chip_on_bg = hex("#4a4a4a"),
    .chip_on_border = hex("#bdbdbd"),
    .field_border = hex("#8a8a8a"),
    .btn_hover_bg = hex("#4a4a4a"),
    .btn_hover_border = hex("#ffffff"),
    .icon_hover_bg = hex("#555555"),
    .icon_on_bg = hex("#5e5e5e"),
    .tab_on_bg = hex("#000000"),
    .swatch_border = hex("#bdbdbd"),
    .scrollbar = hex("#6a6a6a"),
    .accent = hex("#e5c07b"),
    .accent_text = hex("#1e1e1e"),
    .ok_green = hex("#9fd89f"),
    .err_red = hex("#ff9a92"),
    .warn_yellow = hex("#e5c07b"),
    .cmd_green = hex("#9fd89f"),
    .pre_text = hex("#d8d8d8"),
    .link_blue = hex("#9cc4ff"),
    .logo_gray = hex("#a0a0a0"),
    .logo_ink = hex("#ffffff"),
    .selection = hex("#39ff14"),
    .selection_text = hex("#102000"),
    .helix = hex("#0b7a7a"),
    .strand = hex("#a3229a"),
    .axis_x = hex("#e5484d"),
    .axis_y = hex("#46a758"),
    .axis_z = hex("#5b8def"),
    .view_text_on_light = hex("#1a1d22"),
};

/// Dock / window background.
pub var app_bg: Rgb = dark.app_bg;
/// Bars: header, dock headers, tab strips, user bubbles.
pub var panel_bg: Rgb = dark.panel_bg;
/// Editors and fields: command transcript input, shell, JSON, composer.
pub var field_bg: Rgb = dark.field_bg;
/// 1 px borders between docks and bars.
pub var border: Rgb = dark.border;
/// Splitter line while hovered or dragged.
pub var border_active: Rgb = dark.border_active;
/// Row separators inside a dock.
pub var border_soft: Rgb = dark.border_soft;
/// Card borders (chat tool cards, user bubbles).
pub var border_mid: Rgb = dark.border_mid;
pub var text: Rgb = dark.text;
/// Highlighted text (hovered / selected chips, tab titles).
pub var text_strong: Rgb = dark.text_strong;
pub var text_soft: Rgb = dark.text_soft;
pub var text_muted: Rgb = dark.text_muted;
pub var text_dim: Rgb = dark.text_dim;
pub var hover_bg: Rgb = dark.hover_bg;
pub var row_hover_bg: Rgb = dark.row_hover_bg;
pub var chip_on_bg: Rgb = dark.chip_on_bg;
pub var chip_on_border: Rgb = dark.chip_on_border;
pub var field_border: Rgb = dark.field_border;
pub var btn_hover_bg: Rgb = dark.btn_hover_bg;
pub var btn_hover_border: Rgb = dark.btn_hover_border;
pub var icon_hover_bg: Rgb = dark.icon_hover_bg;
pub var icon_on_bg: Rgb = dark.icon_on_bg;
/// The active tab (opens into the view).
pub var tab_on_bg: Rgb = dark.tab_on_bg;
pub var swatch_border: Rgb = dark.swatch_border;
pub var scrollbar: Rgb = dark.scrollbar;
/// Accent: primary buttons, folder names, the search highlight.
pub var accent: Rgb = dark.accent;
/// Text on the accent / primary button fill.
pub var accent_text: Rgb = dark.accent_text;
pub var ok_green: Rgb = dark.ok_green;
pub var err_red: Rgb = dark.err_red;
pub var warn_yellow: Rgb = dark.warn_yellow;
pub var cmd_green: Rgb = dark.cmd_green;
pub var pre_text: Rgb = dark.pre_text;
pub var link_blue: Rgb = dark.link_blue;
pub var logo_gray: Rgb = dark.logo_gray;
/// The logo mark.
pub var logo_ink: Rgb = dark.logo_ink;
/// Selection color in the UI (sequence cells, the status-bar square); the 3D tint is the
/// theme's structure.selection (scene.accent).
pub var selection: Rgb = dark.selection;
pub var selection_text: Rgb = dark.selection_text;
/// Sequence panel: secondary structure cell backgrounds.
pub var helix: Rgb = dark.helix;
pub var strand: Rgb = dark.strand;
pub var axis_x: Rgb = dark.axis_x;
pub var axis_y: Rgb = dark.axis_y;
pub var axis_z: Rgb = dark.axis_z;
/// Text drawn over the 3D view (scale bar, loading bar) when the view background is light.
pub var view_text_on_light: Rgb = dark.view_text_on_light;

/// True while the palette is light (the app background's luminance is above 0.5).
pub var is_light: bool = false;

/// Font files named by the theme (fonts.ui / fonts.mono), read at startup by theme_file.apply;
/// null = the bundled fonts. Read by Ui.init and the 3D label atlas (sdf_font).
pub var font_ui_data: ?[]const u8 = null;
pub var font_mono_data: ?[]const u8 = null;

/// Write a palette over every color variable (ImGui's own style is re-applied by the caller).
pub fn setPalette(p: Palette) void {
    inline for (@typeInfo(Palette).@"struct".field_names) |name| @field(@This(), name) = @field(p, name);
    is_light = luminance(p.app_bg) > 0.5;
}

/// The palette as the variables hold it now.
pub fn currentPalette() Palette {
    var p: Palette = undefined;
    inline for (@typeInfo(Palette).@"struct".field_names) |name| @field(p, name) = @field(@This(), name);
    return p;
}

// --- fixed colors (the same in every theme)
pub const white = hex("#ffffff");
pub const black = hex("#000000");

/// Layout metrics (logical pixels; scaled by UI scale at runtime).
/// Header and tab strip follow browser proportions (Chrome: toolbar ~36 px, tab strip ~34 px);
/// the mock's 22 px rows read cramped next to other desktop apps.
pub const menubar_h: f32 = 36;
pub const footer_h: f32 = 30;
/// Model info line under the 3D view.
pub const info_h: f32 = 20;
pub const bar_h: f32 = 26;
pub const tab_h: f32 = 34;
/// Dock header bars share the tab strip's height so the three bottom borders line up.
pub const dock_bar_h: f32 = tab_h;
pub const tab_min_w: f32 = 112;
pub const chip_h: f32 = 24;
pub const chip_gap: f32 = 3;
pub const section_gap: f32 = 14;
pub const icon_btn_w: f32 = 24;
pub const icon_btn_h: f32 = 22;
pub const input_h: f32 = 30;
pub const composer_h: f32 = 72;
pub const splitter_w: f32 = 10;
pub const dock_toggle_w: f32 = 30;
pub const left_default_w: f32 = 300;
pub const left_min_w: f32 = 200;
pub const left_max_w: f32 = 640;
pub const right_default_w: f32 = 340;
pub const right_min_w: f32 = 240;
pub const right_max_w: f32 = 720;
pub const center_min_w: f32 = 200;
pub const row_h: f32 = 34;
pub const dock_pad: f32 = 10;
pub const radius: f32 = 2;
/// Windows gets a larger base: next to Yu Gothic UI / Segoe UI at their usual sizes, the UI font at
/// 13.5 px reads small (x-height), and Windows apps run at 9 pt = 12 px plus the text scale.
/// Font sizes are theme values (fonts.size_* in the theme file); these are the defaults.
pub var font_ui: f32 = if (@import("builtin").os.tag == .windows) 17 else 15.5;
pub var font_mono: f32 = 14;
/// Reading text: the terminal, the command log, the command input, command cards in chat.
pub var font_code: f32 = 16;
/// Chat messages and the chat composer.
pub var font_chat: f32 = 16;
pub var font_small: f32 = 13;
pub var font_tooltip: f32 = 14;
pub const tooltip_rounding: f32 = 6;
pub var font_tiny: f32 = 11;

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
