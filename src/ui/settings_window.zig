//! The setting screen (docs/SPEC.md §5 設定): a window generated from the
//! settings schema. Every control issues `setting <key> <value>` through the
//! engine; the right pane shows setting.json and accepts direct edits.
const std = @import("std");
const c = @import("c");
const theme = @import("theme.zig");
const w = @import("widgets.zig");
const io_shim = @import("io_shim.zig");
const settings_mod = @import("../platform/settings.zig");
const Settings = settings_mod.Settings;
const Engine = @import("../cmd/engine.zig").Engine;
const Picker = @import("color_picker.zig").Picker;
const color = @import("../cmd/color.zig");

pub const SettingsWindow = struct {
    open: bool = false,
    json_buf: [16384]u8 = @splat(0),
    json_generation: ?u32 = null,
    json_error: [256]u8 = @splat(0),

    pub fn draw(self: *SettingsWindow, engine: *Engine, settings: *Settings, picker: *Picker, font_ui: [*c]c.ImFont, font_mono: [*c]c.ImFont, scale: f32) void {
        if (!self.open) return;
        const s = scale;
        const vp = c.igGetMainViewport();
        const width = @min(900 * s, vp.*.Size.x - 48 * s);
        const height = @min(600 * s, vp.*.Size.y - 48 * s);
        c.igSetNextWindowPos(w.v2(vp.*.Pos.x + (vp.*.Size.x - width) / 2, vp.*.Pos.y + (vp.*.Size.y - height) / 2), c.ImGuiCond_Appearing, w.v2(0, 0));
        c.igSetNextWindowSize(w.v2(width, height), c.ImGuiCond_Appearing);
        c.igPushStyleVar_Vec2(c.ImGuiStyleVar_WindowPadding, w.v2(0, 0));
        c.igPushStyleVar_Float(c.ImGuiStyleVar_WindowRounding, 0);
        c.igPushStyleVar_Float(c.ImGuiStyleVar_WindowBorderSize, 1);
        c.igPushStyleColor_Vec4(c.ImGuiCol_WindowBg, theme.vec4(theme.app_bg, 1));
        c.igPushStyleColor_Vec4(c.ImGuiCol_Border, theme.vec4(theme.border, 1));
        const flags: c.ImGuiWindowFlags = c.ImGuiWindowFlags_NoTitleBar | c.ImGuiWindowFlags_NoCollapse | c.ImGuiWindowFlags_NoSavedSettings | c.ImGuiWindowFlags_NoScrollbar;
        var keep_open = true;
        _ = c.igBegin("##setting", &keep_open, flags);
        defer {
            c.igEnd();
            c.igPopStyleColor(2);
            c.igPopStyleVar(3);
        }
        if (!keep_open or c.igIsKeyPressed_Bool(c.ImGuiKey_Escape, false) and !picker.open) self.open = false;
        const win_pos = c.igGetWindowPos();
        const win_w = c.igGetWindowWidth();
        const win_h = c.igGetWindowHeight();

        // header (24 px bar)
        const head_h = 24 * s;
        w.rect(win_pos, w.v2(win_pos.x + win_w, win_pos.y + head_h), theme.panel_bg, 255, 0);
        w.hline(win_pos.x, win_pos.x + win_w, win_pos.y + head_h - 1, theme.border);
        c.igSetCursorScreenPos(w.v2(win_pos.x + 10 * s, win_pos.y + (head_h - c.igGetTextLineHeight()) / 2));
        w.textSlice("Setting");
        c.igSameLine(0, 12 * s);
        w.pushFont(font_mono, theme.font_small);
        w.textColored(theme.text_muted, if (settings.path.len > 0) settings.path else "(not saved: no config directory)");
        w.popFont();
        c.igSetCursorScreenPos(w.v2(win_pos.x + win_w - 4 * s - theme.icon_btn_w * s, win_pos.y + (head_h - 1 - theme.icon_btn_h * s) / 2));
        if (w.iconButton("##setting-close", .close, false, .{ .icon_size = 11 }, s)) self.open = false;

        // body: left = generated controls, right = JSON
        const foot_h = 22 * s;
        const body_y = win_pos.y + head_h;
        const body_h = win_h - head_h - foot_h;
        const left_w = @max(@round(win_w * 0.5), 300 * s);
        c.igSetCursorScreenPos(w.v2(win_pos.x, body_y));
        c.igPushStyleVar_Vec2(c.ImGuiStyleVar_WindowPadding, w.v2(12 * s, 8 * s));
        if (c.igBeginChild_Str("##setting-left", w.v2(left_w, body_h), c.ImGuiChildFlags_AlwaysUseWindowPadding, c.ImGuiWindowFlags_NoSavedSettings | c.ImGuiWindowFlags_NoBackground)) {
            w.pushFont(font_ui, theme.font_small);
            w.textColored(theme.text_muted, "Setting screen — every change runs `setting <key> <value>` and is written to setting.json");
            w.popFont();
            c.igDummy(w.v2(0, 2 * s));
            drawRows(engine, settings, picker, font_mono, s);
        }
        c.igEndChild();
        c.igPopStyleVar(1);

        // right: JSON on the editor background with a left border
        w.rect(w.v2(win_pos.x + left_w, body_y), w.v2(win_pos.x + win_w, body_y + body_h), theme.field_bg, 255, 0);
        w.vline(win_pos.x + left_w, body_y, body_y + body_h, theme.border);
        c.igSetCursorScreenPos(w.v2(win_pos.x + left_w + 1, body_y));
        c.igPushStyleVar_Vec2(c.ImGuiStyleVar_WindowPadding, w.v2(12 * s, 8 * s));
        if (c.igBeginChild_Str("##setting-right", w.v2(win_w - left_w - 1, body_h), c.ImGuiChildFlags_AlwaysUseWindowPadding, c.ImGuiWindowFlags_NoSavedSettings | c.ImGuiWindowFlags_NoBackground)) {
            w.pushFont(font_ui, theme.font_small);
            w.textColored(theme.text_muted, "setting.json (editable; applied when the field loses focus)");
            w.popFont();
            c.igDummy(w.v2(0, 2 * s));
            self.drawJson(engine, settings, font_mono, s, c.igGetContentRegionAvail());
        }
        c.igEndChild();
        c.igPopStyleVar(1);

        // footer: sync status
        w.rect(w.v2(win_pos.x, win_pos.y + win_h - foot_h), w.v2(win_pos.x + win_w, win_pos.y + win_h), theme.panel_bg, 255, 0);
        w.hline(win_pos.x, win_pos.x + win_w, win_pos.y + win_h - foot_h, theme.border);
        c.igSetCursorScreenPos(w.v2(win_pos.x + 10 * s, win_pos.y + win_h - foot_h + (foot_h - c.igGetTextLineHeight()) / 2));
        w.pushFont(font_ui, theme.font_small);
        const json_err = std.mem.sliceTo(&self.json_error, 0);
        if (json_err.len > 0) {
            w.textColored(theme.err_red, json_err);
        } else if (settings.error_text) |e| {
            w.textColored(theme.err_red, e);
        } else {
            w.textColored(theme.text_muted, "in sync: the setting screen and setting.json have the same content");
        }
        w.popFont();
    }

    fn drawRows(engine: *Engine, settings: *Settings, picker: *Picker, font_mono: [*c]c.ImFont, s: f32) void {
        const x0 = c.igGetCursorScreenPos().x;
        const x1 = x0 + c.igGetContentRegionAvail().x;
        var y = c.igGetCursorScreenPos().y;
        const row_h = 32 * s;
        var id_buf: [64]u8 = undefined;
        var cmd_buf: [256]u8 = undefined;
        inline for (settings_mod.schema, 0..) |e, i| {
            const val = settings.get(i);
            c.igSetCursorScreenPos(w.v2(x0, y + (row_h - c.igGetTextLineHeight()) / 2));
            w.pushFont(font_mono, theme.font_mono);
            w.textSlice(e.key);
            w.popFont();
            if (e.since.len > 0) {
                c.igSameLine(0, 8 * s);
                w.pushFont(font_mono, theme.font_small);
                w.textColored(theme.text_dim, e.since);
                w.popFont();
            }
            if (c.igIsItemHovered(0)) c.igSetTooltip("%s", e.desc.ptr);
            // control, right-aligned
            switch (e.kind) {
                .boolean => {
                    const labels = [_][]const u8{ "off", "on" };
                    var x = x1;
                    var k: usize = 2;
                    while (k > 0) {
                        k -= 1;
                        x -= w.textSize(labels[k]).x + 18 * s + 2 * s;
                        c.igSetCursorScreenPos(w.v2(x, y + (row_h - theme.chip_h * s) / 2));
                        if (w.chip(w.fmtZ(&id_buf, "##s{d}-{d}", .{ i, k }), labels[k], val.boolean == (k == 1), s)) {
                            _ = engine.run(.gui, w.fmtZ(&cmd_buf, "setting {s} {s}", .{ e.key, labels[k] }));
                        }
                    }
                },
                .choice => |ch| {
                    var x = x1;
                    var k: usize = ch.options.len;
                    while (k > 0) {
                        k -= 1;
                        x -= w.textSize(ch.options[k]).x + 18 * s + 2 * s;
                        c.igSetCursorScreenPos(w.v2(x, y + (row_h - theme.chip_h * s) / 2));
                        if (w.chip(w.fmtZ(&id_buf, "##s{d}-{d}", .{ i, k }), ch.options[k], std.mem.eql(u8, val.choice, ch.options[k]), s)) {
                            _ = engine.run(.gui, w.fmtZ(&cmd_buf, "setting {s} {s}", .{ e.key, ch.options[k] }));
                        }
                    }
                },
                .integer => |spec| {
                    var x = x1;
                    var v: i64 = spec.max;
                    while (v >= spec.min) : (v -= 1) {
                        var nb: [16]u8 = undefined;
                        const label = w.fmtZ(&nb, "{d}", .{v});
                        x -= w.textSize(label).x + 18 * s + 2 * s;
                        c.igSetCursorScreenPos(w.v2(x, y + (row_h - theme.chip_h * s) / 2));
                        if (w.chip(w.fmtZ(&id_buf, "##s{d}-{d}", .{ i, v }), label, val.integer == v, s)) {
                            _ = engine.run(.gui, w.fmtZ(&cmd_buf, "setting {s} {d}", .{ e.key, v }));
                        }
                    }
                },
                .float => |spec| {
                    const slider_w = 160 * s;
                    c.igSetCursorScreenPos(w.v2(x1 - slider_w, y + (row_h - c.igGetFrameHeight()) / 2));
                    c.igSetNextItemWidth(slider_w);
                    var fv: f32 = @floatCast(val.float);
                    _ = c.igSliderFloat(w.fmtZ(&id_buf, "##s{d}", .{i}), &fv, @floatCast(spec.min), @floatCast(spec.max), "%.1f", c.ImGuiSliderFlags_AlwaysClamp);
                    if (c.igIsItemDeactivatedAfterEdit()) {
                        const stepped = @round(fv / @as(f32, @floatCast(spec.step))) * @as(f32, @floatCast(spec.step));
                        _ = engine.run(.gui, w.fmtZ(&cmd_buf, "setting {s} {d:.2}", .{ e.key, stepped }));
                    }
                },
                .color => {
                    var hb: [7]u8 = undefined;
                    const hex = color.hex(&hb, val.color);
                    c.igSetCursorScreenPos(w.v2(x1 - 18 * s, y + (row_h - 18 * s) / 2));
                    if (w.swatch(w.fmtZ(&id_buf, "##s{d}", .{i}), .{ .r = val.color[0], .g = val.color[1], .b = val.color[2] }, 18, s)) {
                        var pb: [96]u8 = undefined;
                        const prefix = std.fmt.bufPrint(&pb, "setting {s} ", .{e.key}) catch "";
                        picker.show(e.key, prefix, val.color, w.v2(x1 - 220 * s, y + row_h));
                    }
                    const sw_x = c.igGetItemRectMin().x;
                    c.igSetCursorScreenPos(w.v2(sw_x - 8 * s - w.textSize(hex).x, y + (row_h - c.igGetTextLineHeight()) / 2));
                    w.pushFont(font_mono, theme.font_small);
                    w.textColored(theme.text_muted, hex);
                    w.popFont();
                },
                .string => {
                    const field_w = 200 * s;
                    c.igSetCursorScreenPos(w.v2(x1 - field_w, y + (row_h - c.igGetFrameHeight()) / 2));
                    c.igSetNextItemWidth(field_w);
                    const S = struct {
                        var bufs: [settings_mod.schema.len][256]u8 = undefined;
                        var inited: [settings_mod.schema.len]bool = @splat(false);
                    };
                    if (!S.inited[i] or !c.igIsItemActive()) {
                        @memset(&S.bufs[i], 0);
                        const n = @min(val.string.len, S.bufs[i].len - 1);
                        @memcpy(S.bufs[i][0..n], val.string[0..n]);
                        S.inited[i] = true;
                    }
                    w.pushFont(font_mono, theme.font_mono);
                    _ = c.igInputText(w.fmtZ(&id_buf, "##s{d}", .{i}), &S.bufs[i], S.bufs[i].len, 0, null, null);
                    w.popFont();
                    if (c.igIsItemDeactivatedAfterEdit()) {
                        _ = engine.run(.gui, w.fmtZ(&cmd_buf, "setting {s} \"{s}\"", .{ e.key, std.mem.sliceTo(&S.bufs[i], 0) }));
                    }
                },
            }
            y += row_h;
            w.hline(x0, x1, y - 1, theme.border_soft);
        }
        c.igSetCursorScreenPos(w.v2(x0, y));
        c.igDummy(w.v2(0, 8 * s));
    }

    fn drawJson(self: *SettingsWindow, engine: *Engine, settings: *Settings, font_mono: [*c]c.ImFont, s: f32, avail: c.ImVec2) void {
        // refresh the buffer from the live settings unless the user is editing it
        if (self.json_generation == null or (self.json_generation.? != settings.generation and !c.igIsAnyItemActive())) {
            self.json_generation = settings.generation;
            if (settings.render(std.heap.page_allocator, null)) |text| {
                defer std.heap.page_allocator.free(text);
                @memset(&self.json_buf, 0);
                const n = @min(text.len, self.json_buf.len - 1);
                @memcpy(self.json_buf[0..n], text[0..n]);
            } else |_| {}
        }
        c.igPushStyleColor_Vec4(c.ImGuiCol_FrameBg, theme.vec4(theme.field_bg, 1));
        w.pushFont(font_mono, theme.font_mono);
        _ = io_shim.zm_input_text_multiline("##json", &self.json_buf, self.json_buf.len, avail.x, @max(avail.y - 4 * s, 80 * s), c.ImGuiInputTextFlags_AllowTabInput);
        w.popFont();
        c.igPopStyleColor(1);
        if (c.igIsItemDeactivatedAfterEdit()) self.applyJson(engine, settings);
    }

    /// Parse the edited JSON and issue `setting` commands for the keys that differ.
    fn applyJson(self: *SettingsWindow, engine: *Engine, settings: *Settings) void {
        @memset(&self.json_error, 0);
        var tmp = Settings.init(settings.gpa, settings.io);
        defer tmp.deinit();
        // start from current values so untouched keys compare equal
        for (settings_mod.schema, 0..) |_, i| tmp.setValueNoWrite(i, settings.get(i));
        tmp.loadText(std.mem.sliceTo(&self.json_buf, 0));
        if (tmp.error_text) |e| {
            const n = @min(e.len, self.json_error.len - 1);
            @memcpy(self.json_error[0..n], e[0..n]);
            self.json_generation = null; // show the valid text again
            return;
        }
        var cmd_buf: [512]u8 = undefined;
        for (settings_mod.schema, 0..) |e, i| {
            if (tmp.get(i).eql(settings.get(i))) continue;
            _ = engine.run(.gui, w.fmtZ(&cmd_buf, "setting {s} {f}", .{ e.key, tmp.get(i) }));
        }
        self.json_generation = null;
    }
};
