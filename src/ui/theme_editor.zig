//! The theme editor: a center tab (Setting > theme > +) that shows every value of the current
//! theme (src/ui/theme_file.zig) with a swatch, a slider or a field. Each control issues
//! `theme set <key> <value>` through the engine, so the window restyles as the value changes;
//! Save runs `theme save <name>` (the file lands in the themes folder and becomes the selected
//! theme), Revert runs `theme reload`.
const std = @import("std");
const c = @import("c");
const theme = @import("theme.zig");
const theme_file = @import("theme_file.zig");
const w = @import("widgets.zig");
const Engine = @import("../cmd/engine.zig").Engine;
const Picker = @import("color_picker.zig").Picker;
const color = @import("../cmd/color.zig");

pub const ThemeEditor = struct {
    name: [theme_file.max_name]u8 = @splat(0),
    name_set: bool = false,
    font_ui_path: [256]u8 = @splat(0),
    font_mono_path: [256]u8 = @splat(0),
    paths_set: bool = false,
    path_active: [2]bool = .{ false, false },

    /// Called when the tab opens: the name field proposes the current custom theme's name, else `custom`.
    pub fn open(self: *ThemeEditor) void {
        const cur = theme_file.currentName();
        const proposed: []const u8 = if (theme_file.isBuiltin(cur)) "custom" else cur;
        @memset(&self.name, 0);
        @memcpy(self.name[0..proposed.len], proposed);
        self.name_set = true;
        self.paths_set = false;
    }

    pub fn drawInline(self: *ThemeEditor, engine: *Engine, picker: *Picker, font_ui: [*c]c.ImFont, font_mono: [*c]c.ImFont, scale: f32, p0: w.Vec2, p1: w.Vec2) void {
        const s = scale;
        if (!self.name_set) self.open();
        const flags: c.ImGuiWindowFlags = c.ImGuiWindowFlags_NoSavedSettings | c.ImGuiWindowFlags_NoBackground;
        w.rect(p0, p1, theme.app_bg, 255, 0);
        const head_h = 44 * s;

        // header: name, save, revert, where it goes
        w.rect(p0, w.v2(p1.x, p0.y + head_h), theme.panel_bg, 255, 0);
        w.hline(p0.x, p1.x, p0.y + head_h, theme.border);
        var x = p0.x + 12 * s;
        const cy = p0.y + head_h / 2;
        c.igSetCursorScreenPos(w.v2(x, cy - c.igGetTextLineHeight() / 2));
        w.textColored(theme.text_soft, "Name");
        x += w.textSize("Name").x + 8 * s;
        c.igSetCursorScreenPos(w.v2(x, cy - c.igGetFrameHeight() / 2));
        c.igSetNextItemWidth(180 * s);
        c.igPushStyleColor_Vec4(c.ImGuiCol_FrameBg, theme.vec4(theme.field_bg, 1));
        w.pushFont(font_mono, theme.font_mono);
        const enter = c.igInputTextWithHint("##theme-name", "theme name", &self.name, self.name.len, c.ImGuiInputTextFlags_EnterReturnsTrue, null, null);
        w.popFont();
        c.igPopStyleColor(1);
        x += 180 * s + 8 * s;
        c.igSetCursorScreenPos(w.v2(x, cy - theme.chip_h * s / 2));
        var cb: [160]u8 = undefined;
        const name = std.mem.trim(u8, std.mem.sliceTo(&self.name, 0), " \t");
        if ((w.primaryButton("##theme-save", "save", s) or enter) and name.len > 0) {
            _ = engine.run(.gui, w.fmtZ(&cb, "theme save {s}", .{name}));
        }
        x = c.igGetItemRectMax().x + 6 * s;
        c.igSetCursorScreenPos(w.v2(x, cy - theme.chip_h * s / 2));
        if (w.outlineButton("##theme-revert", "revert", s)) _ = engine.run(.gui, "theme reload");
        if (w.itemTooltip(font_ui, "Drop the unsaved changes (re-read the file or the built-in)")) {}
        x = c.igGetItemRectMax().x + 14 * s;
        c.igSetCursorScreenPos(w.v2(x, cy - c.igGetTextLineHeight() / 2));
        w.pushFont(font_ui, theme.font_small);
        var tb: [std.fs.max_path_bytes + 64]u8 = undefined;
        const path = theme_file.currentPath();
        const status = if (path.len > 0) std.fmt.bufPrint(&tb, "editing {s} ({s})", .{ theme_file.currentName(), path }) catch "" else std.fmt.bufPrint(&tb, "based on the built-in {s}; save writes <config dir>/themes/{s}.json", .{ theme_file.currentName(), name }) catch "";
        c.igPushClipRect(w.v2(x, p0.y), w.v2(p1.x - 12 * s, p0.y + head_h), true);
        w.textColored(theme.text_muted, status);
        c.igPopClipRect();
        w.popFont();

        // body: the values, scrolling
        c.igSetCursorScreenPos(w.v2(p0.x, p0.y + head_h + 1));
        c.igPushStyleVar_Vec2(c.ImGuiStyleVar_WindowPadding, w.v2(12 * s, 10 * s));
        if (c.igBeginChild_Str("##theme-body", w.v2(p1.x - p0.x, p1.y - p0.y - head_h - 1), c.ImGuiChildFlags_AlwaysUseWindowPadding, flags)) {
            self.drawRows(engine, picker, font_ui, font_mono, s);
        }
        c.igEndChild();
        c.igPopStyleVar(1);
    }

    fn section(font_ui: [*c]c.ImFont, title: []const u8, s: f32) void {
        c.igDummy(w.v2(0, 6 * s));
        w.pushFont(font_ui, theme.font_small);
        w.textColored(theme.text_dim, title);
        w.popFont();
        const y = c.igGetCursorScreenPos().y + 2 * s;
        w.hline(c.igGetCursorScreenPos().x, c.igGetCursorScreenPos().x + c.igGetContentRegionAvail().x, y, theme.border_soft);
        c.igSetCursorScreenPos(w.v2(c.igGetCursorScreenPos().x, y + 4 * s));
    }

    /// One color row: key on the left, hex and swatch on the right; the swatch opens the picker
    /// with `theme set <key> ` as the command prefix.
    fn colorRow(picker: *Picker, font_mono: [*c]c.ImFont, id: [:0]const u8, key: []const u8, label: []const u8, rgb: [3]u8, s: f32) void {
        const row_h = theme.row_h * s;
        const x0 = c.igGetCursorScreenPos().x;
        const y = c.igGetCursorScreenPos().y;
        const x1 = x0 + c.igGetContentRegionAvail().x;
        c.igSetCursorScreenPos(w.v2(x0, y + (row_h - c.igGetTextLineHeight()) / 2));
        w.pushFont(font_mono, theme.font_mono);
        w.textSlice(label);
        w.popFont();
        var hb: [7]u8 = undefined;
        const hex = color.hex(&hb, rgb);
        c.igSetCursorScreenPos(w.v2(x1 - 18 * s, y + (row_h - 18 * s) / 2));
        if (w.swatch(id, .{ .r = rgb[0], .g = rgb[1], .b = rgb[2] }, 18, s)) {
            var pb: [96]u8 = undefined;
            picker.show(label, std.fmt.bufPrint(&pb, "theme set {s} ", .{key}) catch "", rgb, w.v2(x1 - 220 * s, y + row_h));
        }
        c.igSetCursorScreenPos(w.v2(x1 - 18 * s - 8 * s - w.textSize(hex).x, y + (row_h - c.igGetTextLineHeight()) / 2));
        w.pushFont(font_mono, theme.font_small);
        w.textColored(theme.text_muted, hex);
        w.popFont();
        c.igSetCursorScreenPos(w.v2(x0, y + row_h));
        w.hline(x0, x1, y + row_h - 1, theme.border_soft);
    }

    /// A list of colors in one row (chain palette, ramps, pLDDT bands), each swatch editable;
    /// `growable` adds + / − to append a copy of the last color or drop it.
    fn listRow(engine: *Engine, picker: *Picker, font_mono: [*c]c.ImFont, key: []const u8, label: []const u8, list: []const [3]u8, growable: bool, max: usize, s: f32) void {
        const row_h = theme.row_h * s;
        const x0 = c.igGetCursorScreenPos().x;
        const y = c.igGetCursorScreenPos().y;
        const x1 = x0 + c.igGetContentRegionAvail().x;
        c.igSetCursorScreenPos(w.v2(x0, y + (row_h - c.igGetTextLineHeight()) / 2));
        w.pushFont(font_mono, theme.font_mono);
        w.textSlice(label);
        w.popFont();
        var x = x1;
        var ib: [48]u8 = undefined;
        var pb: [96]u8 = undefined;
        if (growable) {
            x -= 22 * s;
            c.igSetCursorScreenPos(w.v2(x, y + (row_h - 20 * s) / 2));
            if (w.iconButton(w.fmtZ(&ib, "##{s}-add", .{key}), .plus, false, .{ .w = 22, .h = 20, .icon_size = 12 }, s) and list.len < max) {
                var lb: [theme_file.max_chains * 9 + 32]u8 = undefined;
                var lw: std.Io.Writer = .fixed(&lb);
                lw.print("theme set {s}", .{key}) catch {};
                for (list) |rgb| {
                    var hb: [7]u8 = undefined;
                    lw.print(" {s}", .{color.hex(&hb, rgb)}) catch {};
                }
                var hb: [7]u8 = undefined;
                lw.print(" {s}", .{color.hex(&hb, list[list.len - 1])}) catch {};
                _ = engine.run(.gui, w.fmtZ(&pb, "{s}", .{lw.buffered()}));
            }
            x -= 22 * s + 2 * s;
            c.igSetCursorScreenPos(w.v2(x, y + (row_h - 20 * s) / 2));
            if (w.iconButton(w.fmtZ(&ib, "##{s}-remove", .{key}), .minus, false, .{ .w = 22, .h = 20, .icon_size = 12 }, s) and list.len > 1) {
                var lb: [theme_file.max_chains * 9 + 32]u8 = undefined;
                var lw: std.Io.Writer = .fixed(&lb);
                lw.print("theme set {s}", .{key}) catch {};
                for (list[0 .. list.len - 1]) |rgb| {
                    var hb: [7]u8 = undefined;
                    lw.print(" {s}", .{color.hex(&hb, rgb)}) catch {};
                }
                _ = engine.run(.gui, w.fmtZ(&pb, "{s}", .{lw.buffered()}));
            }
            x -= 6 * s;
        }
        var i: usize = list.len;
        while (i > 0) {
            i -= 1;
            x -= 18 * s + 3 * s;
            c.igSetCursorScreenPos(w.v2(x, y + (row_h - 18 * s) / 2));
            const rgb = list[i];
            if (w.swatch(w.fmtZ(&ib, "##{s}-{d}", .{ key, i }), .{ .r = rgb[0], .g = rgb[1], .b = rgb[2] }, 18, s)) {
                var kb: [64]u8 = undefined;
                picker.show(label, std.fmt.bufPrint(&pb, "theme set {s} ", .{std.fmt.bufPrint(&kb, "{s}.{d}", .{ key, i }) catch key}) catch "", rgb, w.v2(x - 200 * s, y + row_h));
            }
        }
        c.igSetCursorScreenPos(w.v2(x0, y + row_h));
        w.hline(x0, x1, y + row_h - 1, theme.border_soft);
    }

    fn sizeRow(engine: *Engine, font_mono: [*c]c.ImFont, id: [:0]const u8, key: []const u8, label: []const u8, value: f32, s: f32) void {
        const row_h = theme.row_h * s;
        const x0 = c.igGetCursorScreenPos().x;
        const y = c.igGetCursorScreenPos().y;
        const x1 = x0 + c.igGetContentRegionAvail().x;
        c.igSetCursorScreenPos(w.v2(x0, y + (row_h - c.igGetTextLineHeight()) / 2));
        w.pushFont(font_mono, theme.font_mono);
        w.textSlice(label);
        w.popFont();
        const slider_w = 200 * s;
        c.igSetCursorScreenPos(w.v2(x1 - slider_w, y + (row_h - c.igGetFrameHeight()) / 2));
        c.igSetNextItemWidth(slider_w);
        var v = value;
        _ = c.igSliderFloat(id, &v, 6, 48, "%.1f px", c.ImGuiSliderFlags_AlwaysClamp);
        if (c.igIsItemDeactivatedAfterEdit()) {
            var cb: [96]u8 = undefined;
            _ = engine.run(.gui, w.fmtZ(&cb, "theme set {s} {d:.1}", .{ key, @round(v * 2) / 2 }));
        }
        c.igSetCursorScreenPos(w.v2(x0, y + row_h));
        w.hline(x0, x1, y + row_h - 1, theme.border_soft);
    }

    fn pathRow(self: *ThemeEditor, engine: *Engine, font_mono: [*c]c.ImFont, which: usize, key: []const u8, label: []const u8, s: f32) void {
        const row_h = theme.row_h * s;
        const x0 = c.igGetCursorScreenPos().x;
        const y = c.igGetCursorScreenPos().y;
        const x1 = x0 + c.igGetContentRegionAvail().x;
        c.igSetCursorScreenPos(w.v2(x0, y + (row_h - c.igGetTextLineHeight()) / 2));
        w.pushFont(font_mono, theme.font_mono);
        w.textSlice(label);
        w.popFont();
        const field_w = 260 * s;
        const buf = if (which == 0) &self.font_ui_path else &self.font_mono_path;
        c.igSetCursorScreenPos(w.v2(x1 - field_w, y + (row_h - c.igGetFrameHeight()) / 2));
        c.igSetNextItemWidth(field_w);
        c.igPushStyleColor_Vec4(c.ImGuiCol_FrameBg, theme.vec4(theme.field_bg, 1));
        w.pushFont(font_mono, theme.font_mono);
        var ib: [32]u8 = undefined;
        _ = c.igInputTextWithHint(w.fmtZ(&ib, "##theme-path-{d}", .{which}), "bundled font (file path: next start)", buf, buf.len, 0, null, null);
        w.popFont();
        c.igPopStyleColor(1);
        self.path_active[which] = c.igIsItemActive();
        if (c.igIsItemDeactivatedAfterEdit()) {
            var cb: [400]u8 = undefined;
            _ = engine.run(.gui, w.fmtZ(&cb, "theme set {s} \"{s}\"", .{ key, std.mem.sliceTo(buf, 0) }));
        }
        c.igSetCursorScreenPos(w.v2(x0, y + row_h));
        w.hline(x0, x1, y + row_h - 1, theme.border_soft);
    }

    fn drawRows(self: *ThemeEditor, engine: *Engine, picker: *Picker, font_ui: [*c]c.ImFont, font_mono: [*c]c.ImFont, s: f32) void {
        const t = &theme_file.current;
        // the path fields mirror the theme unless being typed in
        if (!self.paths_set or (!self.path_active[0] and !self.path_active[1])) {
            @memset(&self.font_ui_path, 0);
            @memcpy(self.font_ui_path[0..t.fonts.uiPath().len], t.fonts.uiPath());
            @memset(&self.font_mono_path, 0);
            @memcpy(self.font_mono_path[0..t.fonts.monoPath().len], t.fonts.monoPath());
            self.paths_set = true;
        }
        section(font_ui, "UI colors", s);
        var kb: [64]u8 = undefined;
        var ib: [72]u8 = undefined;
        inline for (@typeInfo(theme.Palette).@"struct".field_names) |name| {
            const rgb = @field(t.palette, name);
            colorRow(picker, font_mono, w.fmtZ(&ib, "##theme-ui-{s}", .{name}), std.fmt.bufPrint(&kb, "ui.{s}", .{name}) catch name, name, .{ rgb.r, rgb.g, rgb.b }, s);
        }
        section(font_ui, "Structure", s);
        colorRow(picker, font_mono, "##theme-st-selection", "structure.selection", "selection (3D highlight)", t.structure.selection, s);
        listRow(engine, picker, font_mono, "structure.chains", "chains (color bychain)", t.structure.chainSlice(), true, theme_file.max_chains, s);
        listRow(engine, picker, font_mono, "structure.bfactor", "bfactor (low, mid, high)", &t.structure.bfactor, false, 3, s);
        listRow(engine, picker, font_mono, "structure.hydrophobic", "hydrophobic (philic, mid, phobic)", &t.structure.hydrophobic, false, 3, s);
        listRow(engine, picker, font_mono, "structure.electrostatic", "electrostatic (−, 0, +)", &t.structure.electrostatic, false, 3, s);
        listRow(engine, picker, font_mono, "structure.plddt", "plddt (> 90, > 70, > 50, rest)", &t.structure.plddt, false, 4, s);
        section(font_ui, "Fonts", s);
        sizeRow(engine, font_mono, "##theme-f-ui", "fonts.size_ui", "size_ui", t.fonts.size_ui, s);
        sizeRow(engine, font_mono, "##theme-f-uiw", "fonts.size_ui_windows", "size_ui_windows", t.fonts.size_ui_windows, s);
        sizeRow(engine, font_mono, "##theme-f-mono", "fonts.size_mono", "size_mono", t.fonts.size_mono, s);
        sizeRow(engine, font_mono, "##theme-f-code", "fonts.size_code", "size_code", t.fonts.size_code, s);
        sizeRow(engine, font_mono, "##theme-f-chat", "fonts.size_chat", "size_chat", t.fonts.size_chat, s);
        sizeRow(engine, font_mono, "##theme-f-small", "fonts.size_small", "size_small", t.fonts.size_small, s);
        sizeRow(engine, font_mono, "##theme-f-tooltip", "fonts.size_tooltip", "size_tooltip", t.fonts.size_tooltip, s);
        sizeRow(engine, font_mono, "##theme-f-tiny", "fonts.size_tiny", "size_tiny", t.fonts.size_tiny, s);
        self.pathRow(engine, font_mono, 0, "fonts.ui", "ui font file", s);
        self.pathRow(engine, font_mono, 1, "fonts.mono", "mono font file", s);
        c.igDummy(w.v2(0, 10 * s));
    }
};
