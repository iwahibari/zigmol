//! The one color picker popup shared by every swatch (docs/SPEC.md §5 カラーピッカー):
//! saturation/value square, hue bar, hex field, palette and recent colors.
//! Dragging previews through `Engine.preview`; closing by clicking outside
//! commits exactly one command; Esc cancels and restores the original color.
const std = @import("std");
const c = @import("c");
const theme = @import("theme.zig");
const w = @import("widgets.zig");
const io_shim = @import("io_shim.zig");
const color = @import("../cmd/color.zig");
const Engine = @import("../cmd/engine.zig").Engine;

pub const palette = [_][3]u8{
    .{ 0x00, 0x00, 0x00 }, .{ 0xff, 0xff, 0xff }, .{ 0x7d, 0x83, 0x8c }, .{ 0xf0, 0x8a, 0x7e },
    .{ 0x7b, 0x74, 0xf0 }, .{ 0x2a, 0xa1, 0x98 }, .{ 0xe0, 0xa0, 0x30 }, .{ 0x46, 0xa7, 0x58 },
};

pub const Picker = struct {
    open: bool = false,
    label_buf: [64]u8 = undefined,
    label_len: usize = 0,
    /// Command prefix the hex color is appended to, e.g. "set bg ", and what follows the
    /// color (" cartoon": the layer of a `color` command).
    prefix_buf: [160]u8 = undefined,
    prefix_len: usize = 0,
    suffix_buf: [32]u8 = undefined,
    suffix_len: usize = 0,
    original: [3]u8 = .{ 0, 0, 0 },
    current: [3]u8 = .{ 0xf0, 0x8a, 0x7e },
    /// Opacity (255 = opaque) with its slider, and the "colored by" scheme row: a layer
    /// picker (showLayer) has both (labels: schemes only), other pickers neither.
    alpha: u8 = 255,
    original_alpha: u8 = 255,
    with_alpha: bool = false,
    with_schemes: bool = false,
    h: f32 = 0,
    s: f32 = 0,
    v: f32 = 0,
    hex_buf: [16]u8 = @splat(0),
    anchor: w.Vec2 = .{ .x = 0, .y = 0 },
    frames_open: u32 = 0,
    previewed: bool = false,
    recent: [8]?[3]u8 = @splat(null),

    /// Open the picker next to `anchor` (screen px). `prefix` + "#rrggbb" is the command issued.
    pub fn show(p: *Picker, label: []const u8, prefix: []const u8, rgb: [3]u8, anchor: w.Vec2) void {
        p.showWith(label, prefix, "", rgb, anchor);
    }

    /// The picker of one color layer of the view panel (`color … <layer>`): opacity slider
    /// (not for labels) and the scheme row.
    pub fn showLayer(p: *Picker, label: []const u8, layer: []const u8, rgba: [4]u8, anchor: w.Vec2) void {
        var sb: [16]u8 = undefined;
        p.showWith(label, "color ", w.fmtZ(&sb, " {s}", .{layer}), .{ rgba[0], rgba[1], rgba[2] }, anchor);
        p.with_schemes = true;
        p.with_alpha = !std.mem.eql(u8, layer, "labels");
        p.alpha = if (p.with_alpha) rgba[3] else 255;
        p.original_alpha = p.alpha;
    }

    /// `show` with text after the color: `prefix` + "#rrggbb" + `suffix` is the command.
    pub fn showWith(p: *Picker, label: []const u8, prefix: []const u8, suffix: []const u8, rgb: [3]u8, anchor: w.Vec2) void {
        p.suffix_len = @min(suffix.len, p.suffix_buf.len);
        @memcpy(p.suffix_buf[0..p.suffix_len], suffix[0..p.suffix_len]);
        p.with_alpha = false;
        p.with_schemes = false;
        p.alpha = 255;
        p.original_alpha = 255;
        p.open = true;
        p.frames_open = 0;
        p.previewed = false;
        p.label_len = @min(label.len, p.label_buf.len);
        @memcpy(p.label_buf[0..p.label_len], label[0..p.label_len]);
        p.prefix_len = @min(prefix.len, p.prefix_buf.len);
        @memcpy(p.prefix_buf[0..p.prefix_len], prefix[0..p.prefix_len]);
        p.original = rgb;
        p.setRgb(rgb);
        p.anchor = anchor;
    }

    fn setRgb(p: *Picker, rgb: [3]u8) void {
        p.current = rgb;
        c.igColorConvertRGBtoHSV(f(rgb[0]), f(rgb[1]), f(rgb[2]), &p.h, &p.s, &p.v);
        p.syncHex();
    }

    fn setHsv(p: *Picker, h: f32, s: f32, v: f32) void {
        p.h = h;
        p.s = s;
        p.v = v;
        var r: f32 = 0;
        var g: f32 = 0;
        var b: f32 = 0;
        c.igColorConvertHSVtoRGB(h, s, v, &r, &g, &b);
        p.current = .{ toByte(r), toByte(g), toByte(b) };
        p.syncHex();
    }

    fn syncHex(p: *Picker) void {
        var hb: [7]u8 = undefined;
        const hex = color.hex(&hb, p.current);
        @memset(&p.hex_buf, 0);
        @memcpy(p.hex_buf[0..hex.len], hex);
    }

    fn command(p: *const Picker, buf: []u8) []const u8 {
        var hb: [9]u8 = undefined;
        // the alpha travels in the hex whenever it is or was not opaque
        const hex = if (p.with_alpha and (p.alpha != 255 or p.original_alpha != 255)) color.hexRgba(&hb, p.current, p.alpha) else color.hex(hb[0..7], p.current);
        return std.fmt.bufPrint(buf, "{s}{s}{s}", .{ p.prefix_buf[0..p.prefix_len], hex, p.suffix_buf[0..p.suffix_len] }) catch buf[0..0];
    }

    /// A scheme chip of the picker: runs `color <scheme><suffix>` at once and closes.
    fn runScheme(p: *Picker, engine: *Engine, scheme: []const u8) void {
        engine.cancelPreview();
        var cb: [96]u8 = undefined;
        _ = engine.run(.gui, std.fmt.bufPrint(&cb, "{s}{s}{s}", .{ p.prefix_buf[0..p.prefix_len], scheme, p.suffix_buf[0..p.suffix_len] }) catch return);
        p.open = false;
    }

    fn preview(p: *Picker, engine: *Engine) void {
        var cb: [192]u8 = undefined;
        engine.preview(p.command(&cb));
        p.previewed = true;
    }

    fn pushRecent(p: *Picker, rgb: [3]u8) void {
        var i: usize = p.recent.len - 1;
        while (i > 0) : (i -= 1) p.recent[i] = p.recent[i - 1];
        p.recent[0] = rgb;
    }

    fn commit(p: *Picker, engine: *Engine) void {
        if (std.mem.eql(u8, &p.current, &p.original) and p.alpha == p.original_alpha) {
            engine.cancelPreview();
        } else {
            var cb: [192]u8 = undefined;
            _ = engine.commitPreview(.gui, p.command(&cb));
            p.pushRecent(p.current);
        }
        p.open = false;
    }

    fn cancel(p: *Picker, engine: *Engine) void {
        engine.cancelPreview();
        p.open = false;
    }

    /// Draw the popup window (call after the main layout each frame).
    pub fn draw(p: *Picker, engine: *Engine, font_mono: [*c]c.ImFont, scale: f32) void {
        if (!p.open) return;
        const s = scale;
        const width = 216 * s;
        const vp = c.igGetMainViewport();
        var pos = p.anchor;
        pos.x = std.math.clamp(pos.x, vp.*.Pos.x + 8 * s, vp.*.Pos.x + vp.*.Size.x - width - 8 * s);
        const est: f32 = if (p.with_schemes) 420 else 300;
        if (pos.y + est * s > vp.*.Pos.y + vp.*.Size.y) pos.y = @max(vp.*.Pos.y + 8 * s, p.anchor.y - (est + 10) * s);
        c.igSetNextWindowPos(pos, c.ImGuiCond_Always, w.v2(0, 0));
        c.igSetNextWindowSize(w.v2(width, 0), c.ImGuiCond_Always);
        c.igPushStyleVar_Vec2(c.ImGuiStyleVar_WindowPadding, w.v2(8 * s, 8 * s));
        c.igPushStyleVar_Float(c.ImGuiStyleVar_WindowRounding, 0);
        c.igPushStyleColor_Vec4(c.ImGuiCol_WindowBg, theme.vec4(theme.app_bg, 1));
        c.igPushStyleColor_Vec4(c.ImGuiCol_Border, theme.vec4(theme.border, 1));
        const flags: c.ImGuiWindowFlags = c.ImGuiWindowFlags_NoTitleBar | c.ImGuiWindowFlags_NoResize | c.ImGuiWindowFlags_AlwaysAutoResize |
            c.ImGuiWindowFlags_NoSavedSettings | c.ImGuiWindowFlags_NoMove | c.ImGuiWindowFlags_NoScrollbar | c.ImGuiWindowFlags_NoCollapse;
        c.igSetNextWindowFocus();
        _ = c.igBegin("##color-picker", null, flags);
        defer {
            c.igEnd();
            c.igPopStyleColor(2);
            c.igPopStyleVar(2);
        }
        p.frames_open += 1;

        // header: label + hex
        w.textSlice(p.label_buf[0..p.label_len]);
        c.igSameLine(0, 0);
        var hb: [9]u8 = undefined;
        const hex = if (p.with_alpha and p.alpha != 255) color.hexRgba(&hb, p.current, p.alpha) else color.hex(hb[0..7], p.current);
        const hex_w = w.textSize(hex).x;
        c.igSetCursorPosX(c.igGetWindowWidth() - 8 * s - hex_w);
        w.pushFont(font_mono, theme.font_small);
        w.textColored(theme.text_muted, hex);
        w.popFont();

        p.drawBody(engine, font_mono, 200 * s, s);

        // close rules: Esc cancels; a click outside (after the opening click) commits
        if (c.igIsKeyPressed_Bool(c.ImGuiKey_Escape, false)) {
            p.cancel(engine);
            return;
        }
        const outside = c.igIsMouseClicked_Bool(c.ImGuiMouseButton_Left, false) or c.igIsMouseClicked_Bool(c.ImGuiMouseButton_Right, false);
        if (outside and p.frames_open > 1 and !c.igIsWindowHovered(c.ImGuiHoveredFlags_AllowWhenBlockedByActiveItem | c.ImGuiHoveredFlags_ChildWindows)) {
            p.commit(engine);
        }
    }

    fn drawBody(p: *Picker, engine: *Engine, font_mono: [*c]c.ImFont, sq: f32, scale: f32) void {
        const s = scale;
        const dl = c.igGetWindowDrawList();

        // saturation / value square
        const sq_h = 120 * s;
        const sq_pos = c.igGetCursorScreenPos();
        var hr: f32 = 0;
        var hg: f32 = 0;
        var hbv: f32 = 0;
        c.igColorConvertHSVtoRGB(p.h, 1, 1, &hr, &hg, &hbv);
        const hue_col = theme.col32(.{ .r = toByte(hr), .g = toByte(hg), .b = toByte(hbv) }, 255);
        const white = theme.col32(theme.white, 255);
        const black = theme.col32(theme.black, 255);
        const black0 = theme.col32(theme.black, 0);
        const sq_max = w.v2(sq_pos.x + sq, sq_pos.y + sq_h);
        c.ImDrawList_AddRectFilledMultiColor(dl, sq_pos, sq_max, white, hue_col, hue_col, white);
        c.ImDrawList_AddRectFilledMultiColor(dl, sq_pos, sq_max, black0, black0, black, black);
        c.ImDrawList_AddRect(dl, sq_pos, sq_max, theme.col32(theme.border_mid, 255), 0, 1, 0);
        _ = c.igInvisibleButton("##sv", w.v2(sq, sq_h), 0);
        if (c.igIsItemActive()) {
            const mp = io_shim.mousePos();
            const ns = std.math.clamp((mp.x - sq_pos.x) / sq, 0, 1);
            const nv = std.math.clamp(1 - (mp.y - sq_pos.y) / sq_h, 0, 1);
            if (ns != p.s or nv != p.v) {
                p.setHsv(p.h, ns, nv);
                p.preview(engine);
            }
        }
        const mark = w.v2(sq_pos.x + p.s * sq, sq_pos.y + (1 - p.v) * sq_h);
        c.ImDrawList_AddCircle(dl, mark, 6 * s, white, 0, 2 * s, 0);
        c.ImDrawList_AddCircle(dl, mark, 7 * s, black, 0, 1, 0);

        // hue bar
        c.igDummy(w.v2(0, 6 * s));
        const bar_pos = c.igGetCursorScreenPos();
        const bar_h = 10 * s;
        const seg = sq / 6;
        const stops = [_]theme.Rgb{ .{ .r = 255, .g = 0, .b = 0 }, .{ .r = 255, .g = 255, .b = 0 }, .{ .r = 0, .g = 255, .b = 0 }, .{ .r = 0, .g = 255, .b = 255 }, .{ .r = 0, .g = 0, .b = 255 }, .{ .r = 255, .g = 0, .b = 255 }, .{ .r = 255, .g = 0, .b = 0 } };
        for (0..6) |i| {
            const x0 = bar_pos.x + seg * @as(f32, @floatFromInt(i));
            const c0 = theme.col32(stops[i], 255);
            const c1 = theme.col32(stops[i + 1], 255);
            c.ImDrawList_AddRectFilledMultiColor(dl, w.v2(x0, bar_pos.y), w.v2(x0 + seg + 1, bar_pos.y + bar_h), c0, c1, c1, c0);
        }
        _ = c.igInvisibleButton("##hue", w.v2(sq, bar_h), 0);
        if (c.igIsItemActive()) {
            const mp = io_shim.mousePos();
            const nh = std.math.clamp((mp.x - bar_pos.x) / sq, 0, 0.9999);
            if (nh != p.h) {
                p.setHsv(nh, p.s, p.v);
                p.preview(engine);
            }
        }
        const hx = bar_pos.x + p.h * sq;
        c.ImDrawList_AddRectFilled(dl, w.v2(hx - 5 * s, bar_pos.y - 3 * s), w.v2(hx + 5 * s, bar_pos.y + bar_h + 3 * s), white, 0, 0);
        c.ImDrawList_AddRect(dl, w.v2(hx - 5 * s, bar_pos.y - 3 * s), w.v2(hx + 5 * s, bar_pos.y + bar_h + 3 * s), theme.col32(theme.field_bg, 255), 0, 1, 0);

        // opacity bar: checkerboard under a ramp from clear to the color; the value at the right
        if (p.with_alpha) {
            c.igDummy(w.v2(0, 8 * s));
            const op_pos = c.igGetCursorScreenPos();
            const op_w = sq - 44 * s;
            const cell = 5 * s;
            var cx: f32 = 0;
            var k: usize = 0;
            while (cx < op_w) : (cx += cell) {
                const dark = (k % 2) == 0;
                k += 1;
                const x1 = @min(cx + cell, op_w);
                c.ImDrawList_AddRectFilled(dl, w.v2(op_pos.x + cx, op_pos.y), w.v2(op_pos.x + x1, op_pos.y + bar_h / 2), theme.col32(if (dark) theme.text_muted else theme.white, 255), 0, 0);
                c.ImDrawList_AddRectFilled(dl, w.v2(op_pos.x + cx, op_pos.y + bar_h / 2), w.v2(op_pos.x + x1, op_pos.y + bar_h), theme.col32(if (dark) theme.white else theme.text_muted, 255), 0, 0);
            }
            const cur = theme.col32(.{ .r = p.current[0], .g = p.current[1], .b = p.current[2] }, 255);
            const cur0 = theme.col32(.{ .r = p.current[0], .g = p.current[1], .b = p.current[2] }, 0);
            c.ImDrawList_AddRectFilledMultiColor(dl, op_pos, w.v2(op_pos.x + op_w, op_pos.y + bar_h), cur0, cur, cur, cur0);
            _ = c.igInvisibleButton("##opacity", w.v2(op_w, bar_h), 0);
            if (c.igIsItemActive()) {
                const mp = io_shim.mousePos();
                const na = toByte(std.math.clamp((mp.x - op_pos.x) / op_w, 0, 1));
                if (na != p.alpha) {
                    p.alpha = na;
                    p.preview(engine);
                }
            }
            const ax = op_pos.x + f(p.alpha) * op_w;
            c.ImDrawList_AddRectFilled(dl, w.v2(ax - 5 * s, op_pos.y - 3 * s), w.v2(ax + 5 * s, op_pos.y + bar_h + 3 * s), white, 0, 0);
            c.ImDrawList_AddRect(dl, w.v2(ax - 5 * s, op_pos.y - 3 * s), w.v2(ax + 5 * s, op_pos.y + bar_h + 3 * s), theme.col32(theme.field_bg, 255), 0, 1, 0);
            var pb: [8]u8 = undefined;
            const pct = std.fmt.bufPrint(&pb, "{d} %", .{@as(u32, @intFromFloat(@round(f(p.alpha) * 100)))}) catch "";
            w.pushFont(font_mono, theme.font_small);
            const pw = w.textSize(pct).x;
            c.ImDrawList_AddText_Vec2(dl, w.v2(op_pos.x + sq - pw, op_pos.y + (bar_h - c.igGetTextLineHeight()) / 2), theme.col32(theme.text_muted, 255), pct.ptr, pct.ptr + pct.len);
            w.popFont();
        }

        // hex field
        c.igDummy(w.v2(0, 8 * s));
        const sw_pos = c.igGetCursorScreenPos();
        c.ImDrawList_AddRectFilled(dl, sw_pos, w.v2(sw_pos.x + 22 * s, sw_pos.y + 22 * s), theme.col32(.{ .r = p.current[0], .g = p.current[1], .b = p.current[2] }, 255), 0, 0);
        c.ImDrawList_AddRect(dl, sw_pos, w.v2(sw_pos.x + 22 * s, sw_pos.y + 22 * s), theme.col32(theme.swatch_border, 255), 0, 1, 0);
        c.igSetCursorScreenPos(w.v2(sw_pos.x + 30 * s, sw_pos.y));
        c.igSetNextItemWidth(sq - 30 * s);
        c.igPushStyleColor_Vec4(c.ImGuiCol_Border, theme.vec4(theme.field_border, 1));
        c.igPushStyleVar_Float(c.ImGuiStyleVar_FrameBorderSize, 1);
        defer c.igPopStyleVar(1);
        defer c.igPopStyleColor(1);
        w.pushFont(font_mono, theme.font_mono);
        if (c.igInputText("##hex", &p.hex_buf, p.hex_buf.len, c.ImGuiInputTextFlags_CharsNoBlank, null, null)) {
            if (color.parseRgba(std.mem.sliceTo(&p.hex_buf, 0))) |rgba| {
                const a = if (p.with_alpha) rgba.alpha orelse p.alpha else 255;
                if (!std.mem.eql(u8, &rgba.rgb, &p.current) or a != p.alpha) {
                    const keep = p.hex_buf;
                    p.setRgb(rgba.rgb);
                    p.alpha = a;
                    p.hex_buf = keep; // keep what the user typed while valid
                    p.preview(engine);
                }
            }
        }
        w.popFont();

        // palette + recent (8 columns across the width)
        c.igDummy(w.v2(0, 8 * s));
        var id_buf: [24]u8 = undefined;
        const sw_gap = (sq - 8 * 18 * s) / 7;
        for (palette, 0..) |rgb, i| {
            if (i > 0) c.igSameLine(0, sw_gap);
            if (w.swatch(w.fmtZ(&id_buf, "##pal-{d}", .{i}), .{ .r = rgb[0], .g = rgb[1], .b = rgb[2] }, 18, s)) {
                p.setRgb(rgb);
                p.preview(engine);
            }
        }
        var any_recent = false;
        for (p.recent) |r| if (r != null) {
            any_recent = true;
        };
        if (any_recent) {
            c.igDummy(w.v2(0, 2 * s));
            w.pushFont(font_mono, theme.font_small);
            w.textColored(theme.text_dim, "recent");
            w.popFont();
            var shown: usize = 0;
            for (p.recent, 0..) |maybe, i| {
                const rgb = maybe orelse continue;
                if (shown > 0) c.igSameLine(0, sw_gap);
                shown += 1;
                if (w.swatch(w.fmtZ(&id_buf, "##rec-{d}", .{i}), .{ .r = rgb[0], .g = rgb[1], .b = rgb[2] }, 18, s)) {
                    p.setRgb(rgb);
                    p.preview(engine);
                }
            }
        }

        // colored by: scheme chips in a wrapping row (each runs its command and closes)
        if (p.with_schemes) {
            c.igDummy(w.v2(0, 8 * s));
            w.pushFont(font_mono, theme.font_small);
            w.textColored(theme.text_dim, "colored by");
            w.popFont();
            const labels_layer = std.mem.endsWith(u8, p.suffix_buf[0..p.suffix_len], "labels");
            const atom_layer = std.mem.endsWith(u8, p.suffix_buf[0..p.suffix_len], "atom");
            const schemes = [_][2][]const u8{
                .{ "chain", "bychain" },   .{ "element", "byelement" }, .{ "hetero", "byhetero" },        .{ "rainbow", "rainbow" },
                .{ "B-factor", "bfactor" }, .{ "hydrophobic", "hydrophobic" }, .{ "charge", "electrostatic" },
                .{ if (labels_layer) "automatic" else "follow atoms", "auto" },
            };
            const chip_style: w.ButtonStyle = .{ .height = 24, .pad_x = 8, .rounding = 12, .border = theme.field_border, .border_hover = theme.btn_hover_border, .text = theme.text };
            const row_x0 = c.igGetCursorScreenPos().x;
            var x = row_x0;
            var y = c.igGetCursorScreenPos().y + 2 * s;
            for (schemes, 0..) |sc, i| {
                if (atom_layer and i == schemes.len - 1) break; // the atom layer is what the others follow
                const bw = w.buttonWidth(sc[0], chip_style, s);
                if (x + bw > row_x0 + sq and x > row_x0) {
                    x = row_x0;
                    y += 24 * s + 4 * s;
                }
                c.igSetCursorScreenPos(w.v2(x, y));
                if (w.button(w.fmtZ(&id_buf, "##scheme-{d}", .{i}), sc[0], chip_style, s)) p.runScheme(engine, sc[1]);
                x += bw + 4 * s;
            }
            c.igSetCursorScreenPos(w.v2(row_x0, y + 24 * s));
            c.igDummy(w.v2(0, 0));
        }
    }
};

fn f(v: u8) f32 {
    return @as(f32, @floatFromInt(v)) / 255.0;
}

fn toByte(v: f32) u8 {
    return @intFromFloat(std.math.clamp(v, 0, 1) * 255.0 + 0.5);
}
