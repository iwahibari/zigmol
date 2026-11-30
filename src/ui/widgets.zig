//! Small custom widgets that reproduce the mock's look (chips, tabs, icon buttons,
//! swatches, splitters). All of them are drawn by hand on top of invisible buttons
//! so the colors and sizes follow docs/mock exactly rather than ImGui defaults.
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

/// Colors left null take the theme's defaults at draw time (the palette is a runtime variable,
/// so it cannot appear in field defaults). `no_hover_bg` suppresses the hover fill.
pub const ButtonStyle = struct {
    bg: ?theme.Rgb = null,
    bg_hover: ?theme.Rgb = null,
    bg_active: ?theme.Rgb = null,
    no_hover_bg: bool = false,
    border: ?theme.Rgb = null,
    border_hover: ?theme.Rgb = null,
    text: ?theme.Rgb = null,
    text_hover: ?theme.Rgb = null,
    rounding: f32 = theme.radius,
    pad_x: f32 = 8,
    height: f32 = theme.chip_h,
    min_width: f32 = 0,
    /// Text alignment inside the button (0 = left, 0.5 = centered).
    align_x: f32 = 0.5,
    /// Draw the label as written (identifiers such as model ids are not capitalized).
    verbatim: bool = false,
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
    const label = if (style.verbatim) label_in else capitalized(&cap_buf, label_in);
    const ts = textSize(label);
    const w = @max(ts.x + 2 * style.pad_x * scale, style.min_width * scale);
    const h = style.height * scale;
    const pos = c.igGetCursorScreenPos();
    const clicked = c.igInvisibleButton(id.ptr, v2(w, h), 0);
    const hovered = c.igIsItemHovered(0);
    const active = c.igIsItemActive();
    const dl = c.igGetWindowDrawList();
    const p_max = add(pos, v2(w, h));
    const bg_hover: ?theme.Rgb = if (style.no_hover_bg) null else (style.bg_hover orelse theme.hover_bg);
    const bg_active: ?theme.Rgb = if (style.no_hover_bg) null else (style.bg_active orelse theme.chip_on_bg);
    const bg = if (active) bg_active else if (hovered) bg_hover else style.bg;
    if (bg) |col| c.ImDrawList_AddRectFilled(dl, pos, p_max, theme.col32(col, 255), style.rounding * scale, 0);
    const border = if (hovered and style.border_hover != null) style.border_hover else style.border;
    if (border) |col| c.ImDrawList_AddRect(dl, pos, p_max, theme.col32(col, 255), style.rounding * scale, 1, 0);
    const tcol = if (hovered or active) (style.text_hover orelse theme.text_strong) else (style.text orelse theme.text_soft);
    const tx = pos.x + style.pad_x * scale + (w - 2 * style.pad_x * scale - ts.x) * style.align_x;
    c.ImDrawList_AddText_Vec2(dl, v2(tx, pos.y + (h - ts.y) / 2), theme.col32(tcol, 255), label.ptr, label.ptr + label.len);
    return clicked;
}

/// Width a `button` with `style` would take for `label` (for wrapping rows before placing them).
pub fn buttonWidth(label_in: []const u8, style: ButtonStyle, scale: f32) f32 {
    var cap_buf: [256]u8 = undefined;
    const label = if (style.verbatim) label_in else capitalized(&cap_buf, label_in);
    return @max(textSize(label).x + 2 * style.pad_x * scale, style.min_width * scale);
}

/// ".chip": transparent, hover bg, "on" state with a light border and white text.
pub fn chip(id: [:0]const u8, label: []const u8, on: bool, scale: f32) bool {
    return button(id, label, .{
        .border = if (on) theme.chip_on_border else null,
        .text = if (on) theme.text_strong else theme.text_soft,
    }, scale);
}

/// ".mi": menu bar item (22 px, no border).
pub fn menuItem(id: [:0]const u8, label: []const u8, scale: f32) bool {
    return button(id, label, .{ .height = theme.bar_h, .pad_x = 10, .rounding = 0, .bg_hover = theme.btn_hover_bg }, scale);
}

/// ".btn": outlined button (transparent, gray border; hover fills and whitens the border).
pub fn outlineButton(id: [:0]const u8, label: []const u8, scale: f32) bool {
    return button(id, label, .{
        .bg = null,
        .bg_hover = theme.btn_hover_bg,
        .bg_active = theme.chip_on_bg,
        .border = theme.field_border,
        .border_hover = theme.btn_hover_border,
        .text = theme.text,
        .pad_x = 10,
    }, scale);
}

/// Filled primary button (the mock's "run" confirmation: light fill, dark text).
pub fn primaryButton(id: [:0]const u8, label: []const u8, scale: f32) bool {
    return button(id, label, .{
        .bg = theme.text,
        .bg_hover = theme.text_strong,
        .bg_active = theme.text_soft,
        .border = theme.text_strong,
        .text = theme.accent_text,
        .text_hover = theme.accent_text,
        .pad_x = 10,
    }, scale);
}

pub const TabResult = struct { clicked: bool = false, close: bool = false };

/// Width of a tab for `label` (text plus the close-button slot).
pub fn tabWidth(label: []const u8, has_icon: bool, scale: f32) f32 {
    return @max(textSize(label).x + (2 * 12 + 18) * scale + (if (has_icon) 18 * scale else 0), theme.tab_min_w * scale);
}

/// ".tab": buffer tab in the center strip. Filled bar background, 1 px right and bottom
/// borders; the active tab is black and opens into the view (no bottom border). While the
/// pointer is over the tab, a close button appears at its right end.
pub fn tab(id: [:0]const u8, label: []const u8, kind_icon: ?Icon, on: bool, scale: f32) TabResult {
    const pos = c.igGetCursorScreenPos();
    const wd = tabWidth(label, kind_icon != null, scale);
    const h = theme.tab_h * scale;
    const p_max = add(pos, v2(wd, h));
    const hovered_rect = c.igIsMouseHoveringRect(pos, p_max, true);
    var res: TabResult = .{};
    const dl = c.igGetWindowDrawList();
    c.ImDrawList_AddRectFilled(dl, pos, p_max, theme.col32(if (on) theme.tab_on_bg else theme.panel_bg, 255), 0, 0);
    // the close button first: ImGui gives the hover to the first item submitted at a position
    const cb_size = 18 * scale;
    const cb_pos = v2(p_max.x - 6 * scale - cb_size, pos.y + (h - 1 - cb_size) / 2);
    if (hovered_rect) {
        c.igSetCursorScreenPos(cb_pos);
        var cb_id: [64]u8 = undefined;
        const cid = fmtZ(&cb_id, "{s}-close", .{id});
        res.close = iconButton(cid, .close, false, .{ .w = 18, .h = 18, .icon_size = 11, .color = theme.text_soft }, scale);
    }
    c.igSetCursorScreenPos(pos);
    res.clicked = c.igInvisibleButton(id.ptr, v2(wd, h), 0);
    const hovered = c.igIsItemHovered(0) or hovered_rect;
    const ts = textSize(label);
    const tcol = theme.col32(if (on or hovered) theme.text_strong else theme.text_soft, 255);
    var tx = pos.x + 12 * scale;
    if (kind_icon) |ic| {
        icon(dl, ic, v2(pos.x + 10 * scale, pos.y + (h - 1 - 12 * scale) / 2), 12 * scale, theme.col32(if (on) theme.text_soft else theme.text_dim, 255), scale);
        tx += 18 * scale;
    }
    c.ImDrawList_AddText_Vec2(dl, v2(tx, pos.y + (h - 1 - ts.y) / 2), tcol, label.ptr, label.ptr + label.len);
    const bcol = theme.col32(theme.border, 255);
    c.ImDrawList_AddRectFilled(dl, v2(p_max.x - 1, pos.y), v2(p_max.x, p_max.y), bcol, 0, 0);
    if (!on) c.ImDrawList_AddRectFilled(dl, v2(pos.x, p_max.y - 1), v2(p_max.x, p_max.y), bcol, 0, 0);
    return res;
}

/// Toggle switch (pill with a knob). Returns true when clicked.
pub fn toggle(id: [:0]const u8, on: bool, scale: f32) bool {
    const wd = 32 * scale;
    const h = 18 * scale;
    const pos = c.igGetCursorScreenPos();
    const clicked = c.igInvisibleButton(id.ptr, v2(wd, h), 0);
    const hovered = c.igIsItemHovered(0);
    const dl = c.igGetWindowDrawList();
    const track = if (on) theme.accent else (if (hovered) theme.chip_on_bg else theme.hover_bg);
    c.ImDrawList_AddRectFilled(dl, pos, add(pos, v2(wd, h)), theme.col32(track, 255), h / 2, 0);
    c.ImDrawList_AddRect(dl, pos, add(pos, v2(wd, h)), theme.col32(if (on) theme.accent else theme.field_border, 255), h / 2, 1, 0);
    const r = h / 2 - 2 * scale;
    const cx = if (on) pos.x + wd - 2 * scale - r else pos.x + 2 * scale + r;
    c.ImDrawList_AddCircleFilled(dl, v2(cx, pos.y + h / 2), r, theme.col32(if (on) theme.accent_text else theme.text, 255), 0);
    return clicked;
}

/// Color swatch button (square, 1 px light border; white when hovered).
pub fn swatch(id: [:0]const u8, rgb: theme.Rgb, size: f32, scale: f32) bool {
    const s = size * scale;
    const pos = c.igGetCursorScreenPos();
    const clicked = c.igInvisibleButton(id.ptr, v2(s, s), 0);
    const hovered = c.igIsItemHovered(0);
    const dl = c.igGetWindowDrawList();
    c.ImDrawList_AddRectFilled(dl, pos, add(pos, v2(s, s)), theme.col32(rgb, 255), 0, 0);
    c.ImDrawList_AddRect(dl, pos, add(pos, v2(s, s)), theme.col32(if (hovered) theme.text_strong else theme.swatch_border, 255), 0, 1, 0);
    return clicked;
}

pub const Axis = enum { x, y };

pub const SplitterState = struct { hovered: bool = false, active: bool = false };

/// Hit area of a draggable divider. Submit it BEFORE the items it overlaps: ImGui gives the hover
/// to the first item submitted at a position. Draw the line afterwards with `splitterLine`.
pub fn splitterHit(id: [:0]const u8, axis: Axis, pos: Vec2, length: f32, scale: f32) SplitterState {
    const t = theme.splitter_w * scale;
    const size = if (axis == .x) v2(t, length) else v2(length, t);
    c.igSetCursorScreenPos(pos);
    _ = c.igInvisibleButton(id.ptr, size, 0);
    const st: SplitterState = .{ .hovered = c.igIsItemHovered(0), .active = c.igIsItemActive() };
    if (st.hovered or st.active) c.igSetMouseCursor(if (axis == .x) c.ImGuiMouseCursor_ResizeEW else c.ImGuiMouseCursor_ResizeNS);
    return st;
}

/// The divider line: 1 px, lighter and 2 px wide while hovered or dragged.
pub fn splitterLine(axis: Axis, pos: Vec2, length: f32, st: SplitterState, scale: f32) void {
    const t = theme.splitter_w * scale;
    const dl = c.igGetWindowDrawList();
    const lit = st.hovered or st.active;
    const thick: f32 = if (lit) @max(2, @round(2 * scale)) else 1;
    const col = theme.col32(if (lit) theme.border_active else theme.border, 255);
    const mid = @floor(t / 2);
    if (axis == .x) {
        c.ImDrawList_AddRectFilled(dl, v2(pos.x + mid - @floor(thick / 2), pos.y), v2(pos.x + mid - @floor(thick / 2) + thick, pos.y + length), col, 0, 0);
    } else {
        c.ImDrawList_AddRectFilled(dl, v2(pos.x, pos.y + mid - @floor(thick / 2)), v2(pos.x + length, pos.y + mid - @floor(thick / 2) + thick), col, 0, 0);
    }
}

/// Tooltip for the last item after the hover delay (style.HoverDelayNormal). Returns true while
/// the item is hovered at all, so the caller keeps rendering until the tooltip appears.
pub fn itemTooltip(font: [*c]c.ImFont, text: []const u8) bool {
    if (c.igIsItemHovered(c.ImGuiHoveredFlags_DelayNormal)) tooltip(font, text);
    return c.igIsItemHovered(0);
}

/// Tooltip in the UI font one step larger than the panels (theme.font_tooltip).
pub fn tooltip(font: [*c]c.ImFont, text: []const u8) void {
    if (!c.igBeginTooltip()) return;
    pushFont(font, theme.font_tooltip);
    textSlice(text);
    popFont();
    c.igEndTooltip();
}

/// Filled rectangle on the current window's draw list.
pub fn rect(p_min: Vec2, p_max: Vec2, rgb: theme.Rgb, alpha: u8, rounding: f32) void {
    c.ImDrawList_AddRectFilled(c.igGetWindowDrawList(), p_min, p_max, theme.col32(rgb, alpha), rounding, 0);
}

/// 1 px outline on the current window's draw list.
pub fn outline(p_min: Vec2, p_max: Vec2, rgb: theme.Rgb) void {
    c.ImDrawList_AddRect(c.igGetWindowDrawList(), p_min, p_max, theme.col32(rgb, 255), 0, 1, 0);
}

pub fn hline(x0: f32, x1: f32, y: f32, rgb: theme.Rgb) void {
    c.ImDrawList_AddRectFilled(c.igGetWindowDrawList(), v2(x0, y), v2(x1, y + 1), theme.col32(rgb, 255), 0, 0);
}

pub fn vline(x: f32, y0: f32, y1: f32, rgb: theme.Rgb) void {
    c.ImDrawList_AddRectFilled(c.igGetWindowDrawList(), v2(x, y0), v2(x + 1, y1), theme.col32(rgb, 255), 0, 0);
}

// ---------------------------------------------------------------- icons

/// Line icons of the mock (16×16 viewBox SVGs), drawn with the draw list.
pub const Icon = enum {
    eye, // view panel
    sequence, // three rows of dashes
    terminal, // framed prompt
    clock, // log
    chart_doc, // analysis
    puzzle, // plugin
    sidebar_left, // left dock toggle
    sidebar_right, // right dock toggle
    plus,
    dots, // "more"
    send, // paper plane
    check,
    close,
    chevron_down,
    chevron_right,
    eye_off, // eye with a slash (hidden in 3D)
    minimize,
    maximize,
    prompt, // ">_" command line
    molecule, // three atoms: structure tab
    sliders, // three slider rows: settings tab
    search, // magnifier
    copy, // two sheets
    github, // the GitHub mark (cat in a circle), simplified
    minus,
    play,
    pause,
    step_back, // ◀
    step_fwd, // ▶
    skip_back, // |◀
    skip_fwd, // ▶|
};

/// Draw `icon` inside the `size`×`size` box at `pos` (screen px) in `col`.
pub fn icon(dl: [*c]c.ImDrawList, which: Icon, pos: Vec2, size: f32, col: c.ImU32, scale: f32) void {
    const k = size / 16.0;
    const th = @max(1.0, 1.2 * scale);
    const P = struct {
        o: Vec2,
        k: f32,
        fn at(self: @This(), x: f32, y: f32) Vec2 {
            return .{ .x = self.o.x + x * self.k, .y = self.o.y + y * self.k };
        }
    };
    const p: P = .{ .o = pos, .k = k };
    switch (which) {
        .eye => {
            const pts = [_]Vec2{ p.at(1.5, 8), p.at(3.5, 5.3), p.at(8, 3.5), p.at(12.5, 5.3), p.at(14.5, 8), p.at(12.5, 10.7), p.at(8, 12.5), p.at(3.5, 10.7), p.at(1.5, 8) };
            c.ImDrawList_AddPolyline(dl, &pts, pts.len, col, th, 0);
            c.ImDrawList_AddCircle(dl, p.at(8, 8), 2 * k, col, 0, th, 0);
        },
        .sequence => {
            const rows = [_]f32{ 4.5, 8, 11.5 };
            for (rows, 0..) |y, i| {
                c.ImDrawList_AddLine(dl, p.at(2, y), p.at(5, y), col, th, 0);
                c.ImDrawList_AddLine(dl, p.at(6.5, y), p.at(9.5, y), col, th, 0);
                if (i < 2) c.ImDrawList_AddLine(dl, p.at(11, y), p.at(14, y), col, th, 0);
            }
        },
        .terminal => {
            c.ImDrawList_AddRect(dl, p.at(1.5, 2.5), p.at(14.5, 13.5), col, 1.5 * k, th, 0);
            c.ImDrawList_AddLine(dl, p.at(4.5, 6), p.at(6.5, 8), col, th, 0);
            c.ImDrawList_AddLine(dl, p.at(6.5, 8), p.at(4.5, 10), col, th, 0);
            c.ImDrawList_AddLine(dl, p.at(8, 10), p.at(11, 10), col, th, 0);
        },
        .clock => {
            c.ImDrawList_AddCircle(dl, p.at(8, 8), 6 * k, col, 0, th, 0);
            c.ImDrawList_AddLine(dl, p.at(8, 4.5), p.at(8, 8), col, th, 0);
            c.ImDrawList_AddLine(dl, p.at(8, 8), p.at(10.5, 9.5), col, th, 0);
        },
        .chart_doc => {
            const pts = [_]Vec2{ p.at(4, 1.5), p.at(9.5, 1.5), p.at(13, 5), p.at(13, 14.5), p.at(4, 14.5), p.at(4, 1.5) };
            c.ImDrawList_AddPolyline(dl, &pts, pts.len, col, th, 0);
            c.ImDrawList_AddLine(dl, p.at(6.5, 12), p.at(6.5, 9.5), col, th, 0);
            c.ImDrawList_AddLine(dl, p.at(8.5, 12), p.at(8.5, 7), col, th, 0);
            c.ImDrawList_AddLine(dl, p.at(10.5, 12), p.at(10.5, 10.5), col, th, 0);
        },
        .puzzle => {
            // square body with a knob on the top and on the right, a notch at the bottom and on the left
            const pts = [_]Vec2{ p.at(6, 5), p.at(6, 3.5), p.at(7.5, 2.2), p.at(9, 3.5), p.at(9, 5), p.at(12, 5), p.at(12, 8), p.at(13.5, 8), p.at(14.5, 9.5), p.at(13.5, 11), p.at(12, 11), p.at(12, 14), p.at(9, 14), p.at(9, 12.5), p.at(7.5, 11.5), p.at(6, 12.5), p.at(6, 14), p.at(3, 14), p.at(3, 11), p.at(4.5, 11), p.at(5.5, 9.5), p.at(4.5, 8), p.at(3, 8), p.at(3, 5), p.at(6, 5) };
            c.ImDrawList_AddPolyline(dl, &pts, pts.len, col, th, 0);
        },
        .sidebar_left, .sidebar_right => {
            c.ImDrawList_AddRect(dl, p.at(1.5, 2), p.at(14.5, 14), col, 1.5 * k, th, 0);
            const x: f32 = if (which == .sidebar_left) 6 else 10;
            c.ImDrawList_AddLine(dl, p.at(x, 2), p.at(x, 14), col, th, 0);
            const dx: f32 = if (which == .sidebar_left) 3.3 else 11.7;
            c.ImDrawList_AddLine(dl, p.at(dx, 5), p.at(dx + 1, 5), col, th, 0);
            c.ImDrawList_AddLine(dl, p.at(dx, 7.5), p.at(dx + 1, 7.5), col, th, 0);
        },
        .plus => {
            c.ImDrawList_AddLine(dl, p.at(8, 2.5), p.at(8, 13.5), col, th, 0);
            c.ImDrawList_AddLine(dl, p.at(2.5, 8), p.at(13.5, 8), col, th, 0);
        },
        .dots => {
            c.ImDrawList_AddCircleFilled(dl, p.at(3.5, 8), 1.3 * k, col, 0);
            c.ImDrawList_AddCircleFilled(dl, p.at(8, 8), 1.3 * k, col, 0);
            c.ImDrawList_AddCircleFilled(dl, p.at(12.5, 8), 1.3 * k, col, 0);
        },
        .send => {
            const pts = [_]Vec2{ p.at(14.5, 1.5), p.at(10, 14.5), p.at(7, 9), p.at(1.5, 6), p.at(14.5, 1.5) };
            c.ImDrawList_AddPolyline(dl, &pts, pts.len, col, th, 0);
            c.ImDrawList_AddLine(dl, p.at(14.5, 1.5), p.at(7, 9), col, th, 0);
        },
        .check => {
            c.ImDrawList_AddLine(dl, p.at(3, 8.5), p.at(6.5, 12), col, 1.8 * scale, 0);
            c.ImDrawList_AddLine(dl, p.at(6.5, 12), p.at(13, 4.5), col, 1.8 * scale, 0);
        },
        .close => {
            c.ImDrawList_AddLine(dl, p.at(3.5, 3.5), p.at(12.5, 12.5), col, th, 0);
            c.ImDrawList_AddLine(dl, p.at(12.5, 3.5), p.at(3.5, 12.5), col, th, 0);
        },
        .chevron_down => {
            c.ImDrawList_AddLine(dl, p.at(4, 6.5), p.at(8, 10.5), col, th, 0);
            c.ImDrawList_AddLine(dl, p.at(8, 10.5), p.at(12, 6.5), col, th, 0);
        },
        .chevron_right => {
            c.ImDrawList_AddLine(dl, p.at(6.5, 4), p.at(10.5, 8), col, th, 0);
            c.ImDrawList_AddLine(dl, p.at(10.5, 8), p.at(6.5, 12), col, th, 0);
        },
        .eye_off => {
            const pts = [_]Vec2{ p.at(1.5, 8), p.at(3.5, 5.3), p.at(8, 3.5), p.at(12.5, 5.3), p.at(14.5, 8), p.at(12.5, 10.7), p.at(8, 12.5), p.at(3.5, 10.7), p.at(1.5, 8) };
            c.ImDrawList_AddPolyline(dl, &pts, pts.len, col, th, 0);
            c.ImDrawList_AddLine(dl, p.at(3, 13), p.at(13, 3), col, th, 0);
        },
        .prompt => {
            c.ImDrawList_AddLine(dl, p.at(2.5, 4.5), p.at(6.5, 8), col, th, 0);
            c.ImDrawList_AddLine(dl, p.at(6.5, 8), p.at(2.5, 11.5), col, th, 0);
            c.ImDrawList_AddLine(dl, p.at(8.5, 12), p.at(13.5, 12), col, th, 0);
        },
        .molecule => {
            c.ImDrawList_AddLine(dl, p.at(5, 10), p.at(8, 5), col, th, 0);
            c.ImDrawList_AddLine(dl, p.at(8, 5), p.at(11.5, 10.5), col, th, 0);
            c.ImDrawList_AddCircleFilled(dl, p.at(4.5, 11), 2.2 * k, col, 0);
            c.ImDrawList_AddCircleFilled(dl, p.at(8, 4.5), 2.2 * k, col, 0);
            c.ImDrawList_AddCircleFilled(dl, p.at(12, 11), 2.2 * k, col, 0);
        },
        .github => {
            c.ImDrawList_AddCircleFilled(dl, p.at(8, 8), 7 * k, col, 0);
            const hole = theme.col32(theme.panel_bg, 255);
            // head with ears
            c.ImDrawList_AddCircleFilled(dl, p.at(8, 7.2), 3.4 * k, hole, 0);
            c.ImDrawList_AddTriangleFilled(dl, p.at(4.9, 6.2), p.at(5.2, 3.0), p.at(7.6, 4.3), hole);
            c.ImDrawList_AddTriangleFilled(dl, p.at(11.1, 6.2), p.at(10.8, 3.0), p.at(8.4, 4.3), hole);
            // body and tail
            c.ImDrawList_AddRectFilled(dl, p.at(6.1, 9.6), p.at(9.9, 13.6), hole, 1.2 * k, 0);
            c.ImDrawList_AddRectFilled(dl, p.at(3.6, 10.6), p.at(6.2, 11.6), hole, 0.5 * k, 0);
        },
        .copy => {
            c.ImDrawList_AddRect(dl, p.at(5.5, 5.5), p.at(13.5, 13.5), col, 1.5 * k, th, 0);
            c.ImDrawList_AddLine(dl, p.at(3.5, 10.5), p.at(2.5, 10.5), col, th, 0);
            c.ImDrawList_AddLine(dl, p.at(2.5, 10.5), p.at(2.5, 2.5), col, th, 0);
            c.ImDrawList_AddLine(dl, p.at(2.5, 2.5), p.at(10.5, 2.5), col, th, 0);
            c.ImDrawList_AddLine(dl, p.at(10.5, 2.5), p.at(10.5, 3.5), col, th, 0);
        },
        .search => {
            c.ImDrawList_AddCircle(dl, p.at(7, 7), 4.3 * k, col, 0, th, 0);
            c.ImDrawList_AddLine(dl, p.at(10.3, 10.3), p.at(14, 14), col, th * 1.2, 0);
        },
        .sliders => {
            const rows = [_]struct { y: f32, knob: f32 }{ .{ .y = 4, .knob = 10.5 }, .{ .y = 8, .knob = 5.5 }, .{ .y = 12, .knob = 8.5 } };
            for (rows) |r| {
                c.ImDrawList_AddLine(dl, p.at(2.5, r.y), p.at(13.5, r.y), col, th, 0);
                c.ImDrawList_AddCircleFilled(dl, p.at(r.knob, r.y), 1.9 * k, col, 0);
            }
        },
        .play => c.ImDrawList_AddTriangleFilled(dl, p.at(4.5, 3), p.at(13, 8), p.at(4.5, 13), col),
        .pause => {
            c.ImDrawList_AddRectFilled(dl, p.at(4, 3), p.at(7, 13), col, 0, 0);
            c.ImDrawList_AddRectFilled(dl, p.at(9, 3), p.at(12, 13), col, 0, 0);
        },
        .step_back => c.ImDrawList_AddTriangleFilled(dl, p.at(11.5, 3), p.at(4, 8), p.at(11.5, 13), col),
        .step_fwd => c.ImDrawList_AddTriangleFilled(dl, p.at(4.5, 3), p.at(12, 8), p.at(4.5, 13), col),
        .skip_back => {
            c.ImDrawList_AddRectFilled(dl, p.at(3, 3), p.at(4.5, 13), col, 0, 0);
            c.ImDrawList_AddTriangleFilled(dl, p.at(13, 3), p.at(5.5, 8), p.at(13, 13), col);
        },
        .skip_fwd => {
            c.ImDrawList_AddTriangleFilled(dl, p.at(3, 3), p.at(10.5, 8), p.at(3, 13), col);
            c.ImDrawList_AddRectFilled(dl, p.at(11.5, 3), p.at(13, 13), col, 0, 0);
        },
        .minus => c.ImDrawList_AddLine(dl, p.at(4, 8), p.at(12, 8), col, th * 1.1, 0),
        .minimize => c.ImDrawList_AddLine(dl, p.at(3.5, 8.5), p.at(12.5, 8.5), col, th, 0),
        .maximize => c.ImDrawList_AddRect(dl, p.at(3.5, 3.5), p.at(12.5, 12.5), col, 0, th, 0),
    }
}

pub const IconStyle = struct {
    w: f32 = theme.icon_btn_w,
    h: f32 = theme.icon_btn_h,
    icon_size: f32 = 15,
    /// null = theme defaults (icon_hover_bg; text_soft, text when on)
    bg_hover: ?theme.Rgb = null,
    color: ?theme.Rgb = null,
    rounding: f32 = theme.radius,
};

/// ".ib": icon button (22×20, hover fill, "on" fill). Returns true when clicked.
pub fn iconButton(id: [:0]const u8, which: Icon, on: bool, style: IconStyle, scale: f32) bool {
    const size = v2(style.w * scale, style.h * scale);
    const pos = c.igGetCursorScreenPos();
    const clicked = c.igInvisibleButton(id.ptr, size, 0);
    const hovered = c.igIsItemHovered(0);
    const dl = c.igGetWindowDrawList();
    if (on) {
        c.ImDrawList_AddRectFilled(dl, pos, add(pos, size), theme.col32(theme.icon_on_bg, 255), style.rounding * scale, 0);
    } else if (hovered) {
        c.ImDrawList_AddRectFilled(dl, pos, add(pos, size), theme.col32(style.bg_hover orelse theme.icon_hover_bg, 255), style.rounding * scale, 0);
    }
    const isz = style.icon_size * scale;
    const col = style.color orelse (if (on) theme.text else theme.text_soft);
    icon(dl, which, v2(pos.x + (size.x - isz) / 2, pos.y + (size.y - isz) / 2), isz, theme.col32(col, 255), scale);
    return clicked;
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
    c.ImDrawList_AddPolyline(dl, &z, z.len, theme.col32(theme.logo_ink, 255), 22 * k, 0);
    c.ImDrawList_AddLine(dl, T.map(v2(26, 86), pos, k, tan12), T.map(v2(66, 86), pos, k, tan12), theme.col32(theme.logo_gray, 255), 8 * k, 0);
    c.ImDrawList_AddLine(dl, T.map(v2(14, 110), pos, k, tan12), T.map(v2(44, 110), pos, k, tan12), theme.col32(theme.logo_gray, 255), 8 * k, 0);
}

test "fmtZ truncates and terminates" {
    var buf: [8]u8 = undefined;
    const s = fmtZ(&buf, "{s}", .{"0123456789"});
    try std.testing.expectEqual(@as(usize, 7), s.len);
    try std.testing.expectEqual(@as(u8, 0), s[s.len]);
}
