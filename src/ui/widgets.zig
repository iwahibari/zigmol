//! Small custom widgets that reproduce the mock's look (chips, tabs, swatches,
//! splitters). All of them are drawn by hand on top of invisible buttons so the
//! colors and sizes follow docs/mock exactly rather than ImGui defaults.
const std = @import("std");
const c = @import("c");
const theme = @import("theme.zig");
const io_shim = @import("io_shim.zig");

pub const Vec2 = c.ImVec2;

pub fn v2(x: f32, y: f32) Vec2 {
    return .{ .x = x, .y = y };
}

pub fn add(a: Vec2, b: Vec2) Vec2 {
    return .{ .x = a.x + b.x, .y = a.y + b.y };
}

/// Format into a stack buffer as a NUL-terminated string (ImGui needs C strings).
pub fn fmtZ(buf: []u8, comptime fmt: []const u8, args: anytype) [:0]const u8 {
    const s = std.fmt.bufPrint(buf[0 .. buf.len - 1], fmt, args) catch buf[0 .. buf.len - 1];
    buf[s.len] = 0;
    return buf[0..s.len :0];
}

pub fn textSlice(s: []const u8) void {
    c.igTextUnformatted(s.ptr, s.ptr + s.len);
}

pub fn textColored(rgb: theme.Rgb, s: []const u8) void {
    c.igPushStyleColor_Vec4(c.ImGuiCol_Text, theme.vec4(rgb, 1));
    textSlice(s);
    c.igPopStyleColor(1);
}

pub fn pushFont(font: [*c]c.ImFont, size: f32) void {
    c.igPushFont(font, size);
}

pub fn popFont() void {
    c.igPopFont();
}

pub fn textSize(s: []const u8) Vec2 {
    return c.igCalcTextSize(s.ptr, s.ptr + s.len, false, -1);
}

pub const ButtonStyle = struct {
    bg: ?theme.Rgb = null,
    bg_hover: ?theme.Rgb = theme.hover_bg,
    bg_active: ?theme.Rgb = theme.chip_on_bg,
    border: ?theme.Rgb = null,
    border_hover: ?theme.Rgb = null,
    text: theme.Rgb = theme.text_soft,
    text_hover: theme.Rgb = theme.white,
    rounding: f32 = 5,
    pad_x: f32 = 9,
    height: f32 = theme.chip_h,
    min_width: f32 = 0,
};

/// Button labels start with a capital letter (user preference); the rest is left as written.
fn capitalized(buf: []u8, label: []const u8) []const u8 {
    if (label.len == 0 or label.len > buf.len or !std.ascii.isLower(label[0])) return label;
    @memcpy(buf[0..label.len], label);
    buf[0] = std.ascii.toUpper(label[0]);
    return buf[0..label.len];
}

/// Text button drawn by hand. `id` must be unique within the current ID scope.
pub fn button(id: [:0]const u8, label_in: []const u8, style: ButtonStyle, scale: f32) bool {
    var cap_buf: [256]u8 = undefined;
    const label = capitalized(&cap_buf, label_in);
    const ts = textSize(label);
    const w = @max(ts.x + 2 * style.pad_x * scale, style.min_width * scale);
    const h = style.height * scale;
    const pos = c.igGetCursorScreenPos();
    const clicked = c.igInvisibleButton(id.ptr, v2(w, h), 0);
    const hovered = c.igIsItemHovered(0);
    const active = c.igIsItemActive();
    const dl = c.igGetWindowDrawList();
    const p_max = add(pos, v2(w, h));
    const bg = if (active) style.bg_active else if (hovered) style.bg_hover else style.bg;
    if (bg) |col| c.ImDrawList_AddRectFilled(dl, pos, p_max, theme.col32(col, 255), style.rounding * scale, 0);
    const border = if (hovered and style.border_hover != null) style.border_hover else style.border;
    if (border) |col| c.ImDrawList_AddRect(dl, pos, p_max, theme.col32(col, 255), style.rounding * scale, 1, 0);
    const tcol = if (hovered or active) style.text_hover else style.text;
    c.ImDrawList_AddText_Vec2(dl, v2(pos.x + (w - ts.x) / 2, pos.y + (h - ts.y) / 2), theme.col32(tcol, 255), label.ptr, label.ptr + label.len);
    return clicked;
}

/// Quick bar chip: transparent, hover bg, "on" state with filled bg and border.
pub fn chip(id: [:0]const u8, label: []const u8, on: bool, scale: f32) bool {
    return button(id, label, .{
        .bg = if (on) theme.chip_on_bg else null,
        .border = if (on) theme.chip_on_border else null,
        .text = if (on) theme.white else theme.text_soft,
    }, scale);
}

/// Menu bar item.
pub fn menuItem(id: [:0]const u8, label: []const u8, scale: f32) bool {
    return button(id, label, .{ .height = 26, .pad_x = 10 }, scale);
}

/// Outlined button (".btn" in the mock).
pub fn outlineButton(id: [:0]const u8, label: []const u8, scale: f32) bool {
    return button(id, label, .{
        .bg = theme.field_bg,
        .bg_hover = theme.btn_hover_bg,
        .bg_active = theme.chip_on_bg,
        .border = theme.field_border,
        .border_hover = theme.btn_hover_border,
        .text = theme.text,
        .pad_x = 10,
    }, scale);
}

/// Tab header: transparent, muted text, 2px underline when selected.
pub fn tab(id: [:0]const u8, label: []const u8, on: bool, scale: f32) bool {
    const pos = c.igGetCursorScreenPos();
    const clicked = button(id, label, .{
        .bg = null,
        .bg_hover = null,
        .bg_active = null,
        .text = if (on) theme.white else theme.text_muted,
        .text_hover = if (on) theme.white else theme.text,
        .height = theme.tab_h,
        .pad_x = 12,
        .rounding = 0,
    }, scale);
    if (on) {
        const r_max = c.igGetItemRectMax();
        const dl = c.igGetWindowDrawList();
        c.ImDrawList_AddRectFilled(dl, v2(pos.x, r_max.y - 2 * scale), v2(r_max.x, r_max.y), theme.col32(theme.text, 255), 0, 0);
    }
    return clicked;
}

/// Color swatch button. Returns true when clicked (M2 opens the color picker).
pub fn swatch(id: [:0]const u8, rgb: theme.Rgb, size: f32, scale: f32) bool {
    const s = size * scale;
    const pos = c.igGetCursorScreenPos();
    const clicked = c.igInvisibleButton(id.ptr, v2(s, s), 0);
    const hovered = c.igIsItemHovered(0);
    const dl = c.igGetWindowDrawList();
    const r = 4 * scale * (size / 18.0);
    c.ImDrawList_AddRectFilled(dl, pos, add(pos, v2(s, s)), theme.col32(rgb, 255), r, 0);
    c.ImDrawList_AddRect(dl, pos, add(pos, v2(s, s)), theme.col32(if (hovered) theme.white else theme.swatch_border, 255), r, 1, 0);
    return clicked;
}

pub const Axis = enum { x, y };

/// Draggable divider. Returns the drag delta along the axis for this frame (0 when idle).
pub fn splitter(id: [:0]const u8, axis: Axis, pos: Vec2, length: f32, scale: f32) f32 {
    const t = theme.splitter_w * scale;
    const size = if (axis == .x) v2(t, length) else v2(length, t);
    c.igSetCursorScreenPos(pos);
    _ = c.igInvisibleButton(id.ptr, size, 0);
    const hovered = c.igIsItemHovered(0);
    const active = c.igIsItemActive();
    if (hovered or active) c.igSetMouseCursor(if (axis == .x) c.ImGuiMouseCursor_ResizeEW else c.ImGuiMouseCursor_ResizeNS);
    const dl = c.igGetWindowDrawList();
    const thick: f32 = if (hovered or active) 3 * scale else 1;
    const col = theme.col32(if (hovered or active) theme.white else theme.border, 255);
    const mid = t / 2;
    if (axis == .x) {
        c.ImDrawList_AddRectFilled(dl, v2(pos.x + mid - thick / 2, pos.y), v2(pos.x + mid + thick / 2, pos.y + length), col, 0, 0);
    } else {
        c.ImDrawList_AddRectFilled(dl, v2(pos.x, pos.y + mid - thick / 2), v2(pos.x + length, pos.y + mid + thick / 2), col, 0, 0);
    }
    if (!active) return 0;
    const d = io_shim.mouseDelta();
    return if (axis == .x) d.x else d.y;
}

/// Filled rectangle on the current window's draw list.
pub fn rect(p_min: Vec2, p_max: Vec2, rgb: theme.Rgb, alpha: u8, rounding: f32) void {
    c.ImDrawList_AddRectFilled(c.igGetWindowDrawList(), p_min, p_max, theme.col32(rgb, alpha), rounding, 0);
}

pub fn hline(x0: f32, x1: f32, y: f32, rgb: theme.Rgb) void {
    c.ImDrawList_AddRectFilled(c.igGetWindowDrawList(), v2(x0, y), v2(x1, y + 1), theme.col32(rgb, 255), 0, 0);
}

/// The zigmol "Z" mark from assets/logo, drawn as polylines (viewBox 4 36 172 128).
pub fn logo(pos: Vec2, height: f32) void {
    const dl = c.igGetWindowDrawList();
    const k = height / 128.0;
    const tan12: f32 = -0.21256; // skewX(-12deg)
    const T = struct {
        fn map(p: Vec2, origin: Vec2, kk: f32, tan: f32) Vec2 {
            const x = p.x + tan * p.y + 21.26; // skew then translate (SVG order)
            return .{ .x = origin.x + (x - 4) * kk, .y = origin.y + (p.y - 36) * kk };
        }
    };
    const z = [_]Vec2{ T.map(v2(60, 52), pos, k, tan12), T.map(v2(148, 52), pos, k, tan12), T.map(v2(52, 148), pos, k, tan12), T.map(v2(140, 148), pos, k, tan12) };
    c.ImDrawList_AddPolyline(dl, &z, z.len, theme.col32(theme.white, 255), 22 * k, 0);
    c.ImDrawList_AddLine(dl, T.map(v2(26, 86), pos, k, tan12), T.map(v2(66, 86), pos, k, tan12), theme.col32(theme.logo_gray, 255), 8 * k, 0);
    c.ImDrawList_AddLine(dl, T.map(v2(14, 110), pos, k, tan12), T.map(v2(44, 110), pos, k, tan12), theme.col32(theme.logo_gray, 255), 8 * k, 0);
}

test "fmtZ truncates and terminates" {
    var buf: [8]u8 = undefined;
    const s = fmtZ(&buf, "{s}", .{"0123456789"});
    try std.testing.expectEqual(@as(usize, 7), s.len);
    try std.testing.expectEqual(@as(u8, 0), s[s.len]);
}
