//! Main screen layout following docs/mock: menu bar, 3D view (left), operation
//! panel (right: quick bar, upper tabs, lower tabs, input line), footer.
//!
//! M0 scope: the frame, tabs and quick bar are real widgets; their actions are
//! recorded as commands in the log (they will go through src/cmd in M2).
const std = @import("std");
const c = @import("c");
const theme = @import("theme.zig");
const w = @import("widgets.zig");
const log = @import("../log.zig");
const build_options = @import("build_options");
const io_shim = @import("io_shim.zig");

pub const UpperTab = enum { sequence, view, analysis, plugin };
pub const LowerTab = enum { chat, command, terminal, log };
pub const Scheme = enum { chain, heteroatom, electrostatic, hydrophobic, bfactor };

pub const scheme_labels = [_][]const u8{ "chain", "heteroatom", "electrostatic", "hydrophobic", "b-factor" };
pub const scheme_commands = [_][]const u8{ "color bychain", "color byhetero", "color electrostatic", "color hydrophobic", "color bfactor" };
pub const upper_labels = [_][]const u8{ "sequence", "view", "analysis", "plugin" };
pub const lower_labels = [_][]const u8{ "chat", "command", "terminal", "log" };

/// Persistent UI state (owned by the app).
pub const State = struct {
    panel_w: f32 = theme.panel_default_w,
    upper_h: f32 = theme.upper_default_h,
    upper_tab: UpperTab = .sequence,
    lower_tab: LowerTab = .chat,
    preset: u8 = 1,
    scheme: Scheme = .chain,
    bg: theme.Rgb = theme.black,
    input: [1024]u8 = @splat(0),
    show_demo: bool = false,
    /// Command tab transcript (M0: echo only; M2 wires the command layer).
    transcript: std.ArrayList(TranscriptLine) = .empty,

    pub const TranscriptLine = struct { kind: enum { input, output, err }, text: []const u8 };
};

/// Per-frame inputs from the app.
pub const Context = struct {
    gpa: std.mem.Allocator,
    state: *State,
    log: *log.Log,
    font_ui: [*c]c.ImFont,
    font_mono: [*c]c.ImFont,
    scale: f32,
    backend_name: []const u8,
    adapter_name: []const u8,
    fps: f32,
    rss_kb: ?u64,
    model_name: ?[]const u8,
    atom_count: usize,
    sel_count: usize,
    chain_count: usize = 0,
    residue_count: usize = 0,
    repr_name: []const u8 = "",
    /// Set by the layout when the user asked to quit (file > quit).
    quit: bool = false,
    /// Output: 3D view rectangle (logical pixels) and the mouse interaction that happened in it.
    view_rect: Rect = .{},
    view_input: ViewInput = .{},
};

pub const Rect = struct { x: f32 = 0, y: f32 = 0, w: f32 = 0, h: f32 = 0 };

pub const ViewInput = struct {
    hovered: bool = false,
    /// Mouse delta while dragging with the given button (logical px).
    drag_left: ?w.Vec2 = null,
    drag_middle: ?w.Vec2 = null,
    drag_right: ?w.Vec2 = null,
    wheel: f32 = 0,
    /// Click position (logical px, relative to the view) when a click without drag was released.
    click: ?w.Vec2 = null,
    double_click: ?w.Vec2 = null,
    ctrl: bool = false,
    shift: bool = false,
};

const root_flags: c.ImGuiWindowFlags = c.ImGuiWindowFlags_NoTitleBar | c.ImGuiWindowFlags_NoResize | c.ImGuiWindowFlags_NoMove |
    c.ImGuiWindowFlags_NoScrollbar | c.ImGuiWindowFlags_NoScrollWithMouse | c.ImGuiWindowFlags_NoCollapse |
    c.ImGuiWindowFlags_NoBackground | c.ImGuiWindowFlags_NoSavedSettings | c.ImGuiWindowFlags_NoBringToFrontOnFocus |
    c.ImGuiWindowFlags_NoNavFocus;

const child_flags: c.ImGuiWindowFlags = c.ImGuiWindowFlags_NoSavedSettings | c.ImGuiWindowFlags_NoBackground;

pub fn draw(ctx: *Context) void {
    const s = ctx.scale;
    const st = ctx.state;
    const vp = c.igGetMainViewport();
    const W = vp.*.Size.x;
    const H = vp.*.Size.y;

    c.igSetNextWindowPos(vp.*.Pos, c.ImGuiCond_Always, w.v2(0, 0));
    c.igSetNextWindowSize(vp.*.Size, c.ImGuiCond_Always);
    c.igPushStyleVar_Vec2(c.ImGuiStyleVar_WindowPadding, w.v2(0, 0));
    _ = c.igBegin("##root", null, root_flags);
    c.igPopStyleVar(1);
    defer c.igEnd();

    const menubar_h = theme.menubar_h * s;
    const footer_h = theme.footer_h * s;
    st.panel_w = std.math.clamp(st.panel_w, theme.panel_min_w, @max(theme.panel_min_w, (W / s) - 320));
    const panel_w = st.panel_w * s;
    const panel_x = W - panel_w;
    const main_y0 = menubar_h;
    const main_y1 = H - footer_h;

    drawMenuBar(ctx, W, menubar_h);
    drawView(ctx, w.v2(0, main_y0), w.v2(panel_x, main_y1));

    // vertical splitter between view and panel
    const half = theme.splitter_w * s / 2;
    const dx = w.splitter("##split-x", .x, w.v2(panel_x - half, main_y0), main_y1 - main_y0, s);
    if (dx != 0) st.panel_w -= dx / s;

    drawPanel(ctx, w.v2(panel_x, main_y0), w.v2(W, main_y1));
    drawFooter(ctx, w.v2(0, main_y1), w.v2(W, H));

    if (build_options.imgui_demo and st.show_demo) c.igShowDemoWindow(&st.show_demo);
}

fn drawMenuBar(ctx: *Context, W: f32, h: f32) void {
    const s = ctx.scale;
    w.rect(w.v2(0, 0), w.v2(W, h), theme.panel_bg, 255, 0);
    w.hline(0, W, h - 1, theme.border);

    w.logo(w.v2(12 * s, (h - 16 * s) / 2), 16 * s);
    var x = (12 + 21 + 10) * s;
    const items = [_][]const u8{ "file", "select", "actions", "save", "tools", "setting", "help" };
    var id_buf: [32]u8 = undefined;
    for (items, 0..) |label, i| {
        c.igSetCursorScreenPos(w.v2(x, (h - 26 * s) / 2));
        if (w.menuItem(w.fmtZ(&id_buf, "##menu-{d}", .{i}), label, s)) {
            log.command(.gui, label);
            if (build_options.imgui_demo and std.mem.eql(u8, label, "help")) ctx.state.show_demo = !ctx.state.show_demo;
        }
        x = c.igGetItemRectMax().x + 2 * s;
    }
}

fn drawView(ctx: *Context, p0: w.Vec2, p1: w.Vec2) void {
    const s = ctx.scale;
    const st = ctx.state;
    const light = theme.luminance(st.bg) > 0.5;
    const hud_fg = if (light) theme.hex("#1a1d22") else theme.text_soft;
    const hud_bg: theme.Rgb = if (light) theme.app_bg else theme.white;
    const hud_alpha: u8 = 20; // rgba(…, 0.08)
    const dl = c.igGetWindowDrawList();

    // The 3D scene is rendered underneath by the GPU layer (clear color = st.bg);
    // only the HUD is drawn here. An invisible button captures mouse input for the view.
    ctx.view_rect = .{ .x = p0.x / s, .y = p0.y / s, .w = (p1.x - p0.x) / s, .h = (p1.y - p0.y) / s };
    c.igSetCursorScreenPos(p0);
    _ = c.igInvisibleButton("##view3d", w.v2(@max(p1.x - p0.x, 1), @max(p1.y - p0.y, 1)), c.ImGuiButtonFlags_MouseButtonLeft | c.ImGuiButtonFlags_MouseButtonMiddle | c.ImGuiButtonFlags_MouseButtonRight);
    const hovered = c.igIsItemHovered(0);
    const active = c.igIsItemActive();
    var vin: ViewInput = .{ .hovered = hovered, .ctrl = io_shim.zm_io_key_ctrl(), .shift = io_shim.zm_io_key_shift() };
    if (active) {
        const d = io_shim.mouseDelta();
        if (c.igIsMouseDragging(c.ImGuiMouseButton_Left, -1)) vin.drag_left = w.v2(d.x / s, d.y / s);
        if (c.igIsMouseDragging(c.ImGuiMouseButton_Middle, -1)) vin.drag_middle = w.v2(d.x / s, d.y / s);
        if (c.igIsMouseDragging(c.ImGuiMouseButton_Right, -1)) vin.drag_right = w.v2(d.x / s, d.y / s);
    }
    if (hovered) {
        vin.wheel = io_shim.zm_io_mouse_wheel();
        const mp = io_shim.mousePos();
        const rel = w.v2((mp.x - p0.x) / s, (mp.y - p0.y) / s);
        if (c.igIsMouseDoubleClicked_Nil(c.ImGuiMouseButton_Left)) {
            vin.double_click = rel;
        } else if (c.igIsMouseReleased_Nil(c.ImGuiMouseButton_Left) and !c.igIsMouseDragPastThreshold(c.ImGuiMouseButton_Left, -1)) {
            vin.click = rel;
        }
    }
    ctx.view_input = vin;

    w.pushFont(ctx.font_mono, theme.font_small);
    defer w.popFont();

    // top-left: model chip
    var buf: [256]u8 = undefined;
    const title = if (ctx.model_name) |m| w.fmtZ(&buf, "#1  {s}", .{m}) else w.fmtZ(&buf, "no structure — open <file|PDB id>", .{});
    _ = drawHudChip(dl, w.v2(p0.x + 12 * s, p0.y + 12 * s), title, hud_bg, hud_alpha, hud_fg, s, 26);

    // bottom-left: status chips (atoms · selection · fps · memory) per SPEC §5
    var sb: [128]u8 = undefined;
    var x = p0.x + 12 * s;
    const y = p1.y - (12 + 22) * s;
    if (ctx.repr_name.len > 0) {
        var rb: [64]u8 = undefined;
        x = drawHudChip(dl, w.v2(x, y), w.fmtZ(&rb, "{s} · {s}", .{ ctx.repr_name, scheme_labels[@backingInt(st.scheme)] }), hud_bg, hud_alpha, hud_fg, s, 22) + 6 * s;
    }
    const stat1 = w.fmtZ(&sb, "{d} atoms", .{ctx.atom_count});
    x = drawHudChip(dl, w.v2(x, y), stat1, hud_bg, hud_alpha, hud_fg, s, 22) + 6 * s;
    var sb2: [64]u8 = undefined;
    const stat2 = w.fmtZ(&sb2, "sel {d}", .{ctx.sel_count});
    x = drawHudChip(dl, w.v2(x, y), stat2, hud_bg, hud_alpha, hud_fg, s, 22) + 6 * s;
    var sb3: [64]u8 = undefined;
    const stat3 = w.fmtZ(&sb3, "{d:.0} fps", .{ctx.fps});
    x = drawHudChip(dl, w.v2(x, y), stat3, hud_bg, hud_alpha, hud_fg, s, 22) + 6 * s;
    if (ctx.rss_kb) |kb| {
        var sb4: [64]u8 = undefined;
        const stat4 = w.fmtZ(&sb4, "{d} MB", .{kb / 1024});
        _ = drawHudChip(dl, w.v2(x, y), stat4, hud_bg, hud_alpha, hud_fg, s, 22);
    }

    // bottom-right: axis gizmo (52x52, viewBox 56)
    const gz = w.v2(p1.x - (12 + 52) * s, p1.y - (10 + 52) * s);
    const k = 52.0 * s / 56.0;
    const o = w.v2(gz.x + 22 * k, gz.y + 34 * k);
    c.ImDrawList_AddLine(dl, o, w.v2(gz.x + 48 * k, gz.y + 30 * k), theme.col32(theme.axis_x, 255), 1.5 * s, 0);
    c.ImDrawList_AddLine(dl, o, w.v2(gz.x + 20 * k, gz.y + 8 * k), theme.col32(theme.axis_y, 255), 1.5 * s, 0);
    c.ImDrawList_AddLine(dl, o, w.v2(gz.x + 8 * k, gz.y + 48 * k), theme.col32(theme.axis_z, 255), 1.5 * s, 0);
    const fg = theme.col32(hud_fg, 255);
    c.ImDrawList_AddText_Vec2(dl, w.v2(gz.x + 50 * k, gz.y + 26 * k), fg, "x", null);
    c.ImDrawList_AddText_Vec2(dl, w.v2(gz.x + 24 * k, gz.y + 0 * k), fg, "y", null);
    c.ImDrawList_AddText_Vec2(dl, w.v2(gz.x + 2 * k, gz.y + 44 * k), fg, "z", null);
}

/// Draw a rounded HUD chip with text; returns the right edge x.
fn drawHudChip(dl: [*c]c.ImDrawList, pos: w.Vec2, text: [:0]const u8, bg: theme.Rgb, bg_alpha: u8, fg: theme.Rgb, s: f32, h_px: f32) f32 {
    const ts = w.textSize(text);
    const pad = 8 * s;
    const h = h_px * s;
    const p1 = w.v2(pos.x + ts.x + 2 * pad, pos.y + h);
    c.ImDrawList_AddRectFilled(dl, pos, p1, theme.col32(bg, bg_alpha), 5 * s, 0);
    c.ImDrawList_AddText_Vec2(dl, w.v2(pos.x + pad, pos.y + (h - ts.y) / 2), theme.col32(fg, 255), text.ptr, text.ptr + text.len);
    return p1.x;
}

fn drawPanel(ctx: *Context, p0: w.Vec2, p1: w.Vec2) void {
    const s = ctx.scale;
    const st = ctx.state;
    w.rect(p0, p1, theme.panel_bg, 255, 0);
    const pad_x = 12 * s;
    var y = p0.y;

    // ---- quick bar: Preset / Background / Colored by
    y += 10 * s;
    const label_w = 84 * s;
    const row_h = theme.chip_h * s;
    const row_gap = 6 * s;
    var id_buf: [32]u8 = undefined;

    // Preset row
    c.igSetCursorScreenPos(w.v2(p0.x + pad_x, y + (row_h - c.igGetTextLineHeight()) / 2));
    w.textColored(theme.text_muted, "Preset");
    var x = p0.x + pad_x + label_w;
    for (0..4) |i| {
        c.igSetCursorScreenPos(w.v2(x, y));
        var lb: [4]u8 = undefined;
        const label = w.fmtZ(&lb, "{d}", .{i + 1});
        if (w.chip(w.fmtZ(&id_buf, "##preset-{d}", .{i}), label, st.preset == i + 1, s)) {
            st.preset = @intCast(i + 1);
            var cb: [32]u8 = undefined;
            log.command(.gui, w.fmtZ(&cb, "preset {d}", .{i + 1}));
        }
        x = c.igGetItemRectMax().x + 2 * s;
    }
    c.igSetCursorScreenPos(w.v2(x, y));
    if (w.chip("##preset-add", "+", false, s)) log.command(.gui, "preset save");
    y += row_h + row_gap;

    // Background row
    c.igSetCursorScreenPos(w.v2(p0.x + pad_x, y + (row_h - c.igGetTextLineHeight()) / 2));
    w.textColored(theme.text_muted, "Background");
    c.igSetCursorScreenPos(w.v2(p0.x + pad_x + label_w + 5 * s, y + (row_h - 18 * s) / 2));
    if (w.swatch("##bg-swatch", st.bg, 18, s)) {
        // M2: color picker. M0: toggle black/white so the chip is exercised.
        st.bg = if (theme.luminance(st.bg) > 0.5) theme.black else theme.white;
        var cb: [32]u8 = undefined;
        log.command(.gui, w.fmtZ(&cb, "set bg #{x:0>2}{x:0>2}{x:0>2}", .{ st.bg.r, st.bg.g, st.bg.b }));
    }
    c.igSetCursorScreenPos(w.v2(c.igGetItemRectMax().x + 8 * s, y + (row_h - c.igGetTextLineHeight()) / 2));
    w.pushFont(ctx.font_mono, theme.font_small);
    var hb: [16]u8 = undefined;
    w.textColored(theme.text_muted, w.fmtZ(&hb, "#{x:0>2}{x:0>2}{x:0>2}", .{ st.bg.r, st.bg.g, st.bg.b }));
    w.popFont();
    y += row_h + row_gap;

    // Colored by row
    c.igSetCursorScreenPos(w.v2(p0.x + pad_x, y + (row_h - c.igGetTextLineHeight()) / 2));
    w.textColored(theme.text_muted, "Colored by");
    x = p0.x + pad_x + label_w;
    for (scheme_labels, 0..) |label, i| {
        c.igSetCursorScreenPos(w.v2(x, y));
        if (w.chip(w.fmtZ(&id_buf, "##scheme-{d}", .{i}), label, @backingInt(st.scheme) == i, s)) {
            st.scheme = @fromBackingInt(@intCast(i));
            log.command(.gui, scheme_commands[i]);
        }
        x = c.igGetItemRectMax().x + 2 * s;
        if (x > p1.x - 60 * s and i + 1 < scheme_labels.len) { // wrap
            x = p0.x + pad_x + label_w;
            y += row_h + 2 * s;
        }
    }
    y += row_h + 10 * s;
    w.hline(p0.x, p1.x, y, theme.border);

    // ---- upper tabs
    y = drawTabs(ctx, p0.x, p1.x, y, &upper_labels, @backingInt(st.upper_tab), "upper");
    if (tabClicked(&upper_labels, "upper")) |i| st.upper_tab = @fromBackingInt(@intCast(i));

    // ---- upper content (scrollable)
    const remaining_after_upper = (theme.tab_h + theme.input_h + 12 + 120) * s; // lower tabs + input + min lower content
    const upper_max = @max(theme.upper_min_h * s, (p1.y - y) - remaining_after_upper - theme.splitter_w * s);
    st.upper_h = std.math.clamp(st.upper_h, theme.upper_min_h, upper_max / s);
    const upper_h = st.upper_h * s;
    c.igSetCursorScreenPos(w.v2(p0.x, y));
    c.igPushStyleVar_Vec2(c.ImGuiStyleVar_WindowPadding, w.v2(12 * s, 12 * s));
    if (c.igBeginChild_Str("##upper", w.v2(p1.x - p0.x, upper_h), c.ImGuiChildFlags_AlwaysUseWindowPadding, child_flags)) {
        switch (st.upper_tab) {
            .sequence => drawSequenceTab(ctx),
            .view => drawViewTab(ctx),
            .analysis => drawAnalysisTab(ctx),
            .plugin => drawPluginTab(ctx),
        }
    }
    c.igEndChild();
    c.igPopStyleVar(1);
    y += upper_h;

    // ---- horizontal splitter
    const half = theme.splitter_w * s / 2;
    const dy = w.splitter("##split-y", .y, w.v2(p0.x, y - half), p1.x - p0.x, s);
    if (dy != 0) st.upper_h += dy / s;

    // ---- lower tabs
    y = drawTabs(ctx, p0.x, p1.x, y, &lower_labels, @backingInt(st.lower_tab), "lower");
    if (tabClicked(&lower_labels, "lower")) |i| st.lower_tab = @fromBackingInt(@intCast(i));

    // ---- lower content
    const show_input = st.lower_tab != .terminal;
    const input_block = if (show_input) (theme.input_h + 12) * s else 12 * s;
    const lower_h = @max(0, p1.y - y - input_block);
    c.igSetCursorScreenPos(w.v2(p0.x, y));
    c.igPushStyleVar_Vec2(c.ImGuiStyleVar_WindowPadding, w.v2(12 * s, 12 * s));
    if (c.igBeginChild_Str("##lower", w.v2(p1.x - p0.x, lower_h), c.ImGuiChildFlags_AlwaysUseWindowPadding, child_flags)) {
        switch (st.lower_tab) {
            .chat => drawChatTab(ctx),
            .command => drawCommandTab(ctx),
            .terminal => drawTerminalTab(ctx),
            .log => drawLogTab(ctx),
        }
    }
    c.igEndChild();
    c.igPopStyleVar(1);
    y += lower_h;

    // ---- input line
    if (show_input) drawInput(ctx, w.v2(p0.x + pad_x, y), w.v2(p1.x - pad_x, y + theme.input_h * s));
}

var tab_clicked: ?struct { group: []const u8, index: usize } = null;

fn drawTabs(ctx: *Context, x0: f32, x1: f32, y: f32, labels: []const []const u8, current: usize, group: []const u8) f32 {
    const s = ctx.scale;
    var x = x0 + 4 * s;
    var id_buf: [32]u8 = undefined;
    for (labels, 0..) |label, i| {
        c.igSetCursorScreenPos(w.v2(x, y));
        if (w.tab(w.fmtZ(&id_buf, "##tab-{s}-{d}", .{ group, i }), label, i == current, s)) {
            tab_clicked = .{ .group = group, .index = i };
        }
        x = c.igGetItemRectMax().x;
    }
    const y1 = y + theme.tab_h * s;
    w.hline(x0, x1, y1 - 1, theme.border);
    return y1;
}

fn tabClicked(labels: []const []const u8, group: []const u8) ?usize {
    _ = labels;
    const t = tab_clicked orelse return null;
    if (!std.mem.eql(u8, t.group, group)) return null;
    tab_clicked = null;
    return t.index;
}

fn drawSequenceTab(ctx: *Context) void {
    const s = ctx.scale;
    if (ctx.model_name == null) {
        w.textColored(theme.text_muted, "No structure loaded. Open a file or PDB ID (M1).");
        return;
    }
    _ = s;
    w.textColored(theme.text_muted, "Chain sequences appear here (M2).");
}

fn drawViewTab(ctx: *Context) void {
    const s = ctx.scale;
    const rows = [_]struct { label: []const u8, items: []const []const u8, on: usize, cmd_prefix: []const u8 }{
        .{ .label = "Representation", .items = &.{ "cartoon", "sticks", "spheres", "ballstick", "lines", "surface" }, .on = 0, .cmd_prefix = "show" },
        .{ .label = "Effects", .items = &.{ "ambient occlusion", "outline", "depth cue", "shadows" }, .on = 0, .cmd_prefix = "set" },
        .{ .label = "Projection", .items = &.{ "perspective", "orthographic" }, .on = 0, .cmd_prefix = "set projection" },
        .{ .label = "Quality", .items = &.{ "low", "medium", "high" }, .on = 2, .cmd_prefix = "set quality" },
        .{ .label = "Labels", .items = &.{ "residues", "atoms", "off" }, .on = 2, .cmd_prefix = "label" },
    };
    const x0 = c.igGetCursorScreenPos().x;
    var y = c.igGetCursorScreenPos().y;
    var id_buf: [48]u8 = undefined;
    for (rows, 0..) |row, r| {
        c.igSetCursorScreenPos(w.v2(x0, y + (theme.chip_h * s - c.igGetTextLineHeight()) / 2));
        w.textColored(theme.text_muted, row.label);
        var x = x0 + 110 * s;
        for (row.items, 0..) |item, i| {
            c.igSetCursorScreenPos(w.v2(x, y));
            if (w.chip(w.fmtZ(&id_buf, "##view-{d}-{d}", .{ r, i }), item, i == row.on, s)) {
                var cb: [96]u8 = undefined;
                log.command(.gui, w.fmtZ(&cb, "{s} {s}", .{ row.cmd_prefix, item }));
            }
            x = c.igGetItemRectMax().x + 2 * s;
        }
        y += (theme.chip_h + 10) * s;
    }
    c.igSetCursorScreenPos(w.v2(x0, y));
    w.pushFont(ctx.font_ui, theme.font_small);
    c.igPushTextWrapPos(0);
    w.textColored(theme.text_muted, "Applies to the selection, or to everything when nothing is selected. Every action is recorded in log as a command.");
    c.igPopTextWrapPos();
    w.popFont();
}

fn drawListRows(ctx: *Context, rows: []const [3][]const u8, name_w: f32, action: []const u8) void {
    const s = ctx.scale;
    var id_buf: [48]u8 = undefined;
    const x0 = c.igGetCursorScreenPos().x;
    const x1 = x0 + c.igGetContentRegionAvail().x;
    var y = c.igGetCursorScreenPos().y;
    const row_h = (7 + 24 + 7) * s;
    for (rows, 0..) |row, i| {
        c.igSetCursorScreenPos(w.v2(x0, y + (row_h - c.igGetTextLineHeight()) / 2));
        w.pushFont(ctx.font_mono, theme.font_mono);
        w.textSlice(row[0]);
        w.popFont();
        c.igSetCursorScreenPos(w.v2(x0 + name_w * s, y + (row_h - c.igGetTextLineHeight()) / 2));
        w.textColored(theme.text_muted, row[1]);
        const bw = w.textSize(action).x + 20 * s;
        c.igSetCursorScreenPos(w.v2(x1 - bw, y + 7 * s));
        if (w.outlineButton(w.fmtZ(&id_buf, "##row-{s}-{d}", .{ action, i }), action, s)) {
            log.command(.gui, row[2]);
        }
        y += row_h;
        w.hline(x0, x1, y - 1, theme.border);
    }
    c.igSetCursorScreenPos(w.v2(x0, y + 12 * s));
}

fn drawAnalysisTab(ctx: *Context) void {
    drawListRows(ctx, &.{
        .{ "distance", "distance between two selected atoms", "measure distance sel" },
        .{ "hbonds", "hydrogen bonds in the selection, drawn as dashes", "hbonds sel" },
        .{ "contacts", "residues in contact within a cutoff", "contacts sel" },
        .{ "align", "superpose two models and report RMSD", "align #1 #2" },
        .{ "sasa", "solvent accessible surface area", "measure sasa sel" },
    }, 96, "run");
    w.pushFont(ctx.font_ui, theme.font_small);
    c.igPushTextWrapPos(0);
    w.textColored(theme.text_muted, "Results are listed here as a table; clicking a row moves the 3D view to it (M6).");
    c.igPopTextWrapPos();
    w.popFont();
}

fn drawPluginTab(ctx: *Context) void {
    const s = ctx.scale;
    w.textColored(theme.text_muted, "No plugins installed (M5: WASM plugins from ~/.config/zigmol/plugins).");
    c.igDummy(w.v2(0, 8 * s));
    if (w.outlineButton("##plugin-install", "install from file…", s)) log.command(.gui, "plugin install");
    c.igSameLine(0, 8 * s);
    if (w.outlineButton("##plugin-folder", "open plugins folder", s)) log.command(.gui, "plugin folder");
}

fn drawChatTab(ctx: *Context) void {
    w.pushFont(ctx.font_ui, theme.font_small);
    c.igPushTextWrapPos(0);
    w.textColored(theme.text_muted, "Chat with an LLM agent arrives in M4. Commands it runs are shown here and can be undone as one turn.");
    c.igPopTextWrapPos();
    w.popFont();
}

fn drawCommandTab(ctx: *Context) void {
    const s = ctx.scale;
    w.pushFont(ctx.font_mono, theme.font_mono);
    for (ctx.state.transcript.items) |line| {
        switch (line.kind) {
            .input => {
                w.textColored(theme.text_dim, "> ");
                c.igSameLine(0, 0);
                w.textSlice(line.text);
            },
            .output => w.textColored(theme.text_muted, line.text),
            .err => w.textColored(theme.err_red, line.text),
        }
    }
    w.popFont();
    if (c.igGetScrollY() >= c.igGetScrollMaxY() - 1) c.igSetScrollHereY(1.0);
    c.igDummy(w.v2(0, 10 * s));
    w.pushFont(ctx.font_ui, theme.font_small);
    w.textColored(theme.text_muted, "Tab: complete   Up/Down: history   help <command>: syntax");
    w.popFont();
}

fn drawTerminalTab(ctx: *Context) void {
    w.pushFont(ctx.font_ui, theme.font_small);
    c.igPushTextWrapPos(0);
    w.textColored(theme.text_muted, "Embedded OS shell (bash / PowerShell) arrives in M6.");
    c.igPopTextWrapPos();
    w.popFont();
}

fn drawLogTab(ctx: *Context) void {
    w.pushFont(ctx.font_mono, theme.font_small);
    for (ctx.log.lines.items) |line| {
        const col = switch (line.source) {
            .warn => theme.warn_yellow,
            .err => theme.err_red,
            else => theme.text_dim,
        };
        w.textColored(col, line.source.tag());
        c.igSameLine(0, 0);
        w.textSlice(" ");
        c.igSameLine(0, 0);
        w.textSlice(line.text);
    }
    w.popFont();
    if (c.igGetScrollY() >= c.igGetScrollMaxY() - 1) c.igSetScrollHereY(1.0);
}

fn drawInput(ctx: *Context, p0: w.Vec2, p1: w.Vec2) void {
    const s = ctx.scale;
    const st = ctx.state;
    // rounded field box
    w.rect(p0, p1, theme.field_bg, 255, 8 * s);
    c.ImDrawList_AddRect(c.igGetWindowDrawList(), p0, p1, theme.col32(theme.field_border, 255), 8 * s, 1, 0);

    const prompt: []const u8 = if (st.lower_tab == .chat) "\xE2\x80\xBA" else ">";
    const hint: [:0]const u8 = switch (st.lower_tab) {
        .chat => "Ask or instruct claude agent",
        .command => "Enter command — e.g. color /A:10-50 red",
        .log => "filter log",
        .terminal => "",
    };
    w.pushFont(ctx.font_mono, theme.font_mono);
    c.igSetCursorScreenPos(w.v2(p0.x + 12 * s, p0.y + ((p1.y - p0.y) - c.igGetTextLineHeight()) / 2));
    w.textColored(theme.text_dim, prompt);
    w.popFont();

    const btn = 26 * s;
    const field_x0 = c.igGetItemRectMax().x + 8 * s;
    const field_x1 = p1.x - 5 * s - btn - 8 * s;
    c.igSetCursorScreenPos(w.v2(field_x0, p0.y + ((p1.y - p0.y) - c.igGetFrameHeight()) / 2));
    c.igSetNextItemWidth(field_x1 - field_x0);
    c.igPushStyleColor_Vec4(c.ImGuiCol_FrameBg, theme.vec4(theme.field_bg, 0));
    c.igPushStyleColor_Vec4(c.ImGuiCol_FrameBgHovered, theme.vec4(theme.field_bg, 0));
    c.igPushStyleColor_Vec4(c.ImGuiCol_FrameBgActive, theme.vec4(theme.field_bg, 0));
    const submitted = c.igInputTextWithHint("##input", hint.ptr, &st.input, st.input.len, c.ImGuiInputTextFlags_EnterReturnsTrue, null, null);
    c.igPopStyleColor(3);
    if (submitted) c.igSetKeyboardFocusHere(-1);

    // send button (white rounded square with up arrow)
    c.igSetCursorScreenPos(w.v2(p1.x - 5 * s - btn, p0.y + ((p1.y - p0.y) - btn) / 2));
    const bpos = c.igGetCursorScreenPos();
    const send = c.igInvisibleButton("##send", w.v2(btn, btn), 0);
    const dl = c.igGetWindowDrawList();
    c.ImDrawList_AddRectFilled(dl, bpos, w.add(bpos, w.v2(btn, btn)), theme.col32(if (c.igIsItemHovered(0)) theme.white else theme.text, 255), 6 * s, 0);
    const cx = bpos.x + btn / 2;
    const cy = bpos.y + btn / 2;
    const arrow = theme.col32(theme.accent_text, 255);
    c.ImDrawList_AddLine(dl, w.v2(cx, cy + 5 * s), w.v2(cx, cy - 5 * s), arrow, 1.8 * s, 0);
    c.ImDrawList_AddLine(dl, w.v2(cx - 4.5 * s, cy - 0.5 * s), w.v2(cx, cy - 5 * s), arrow, 1.8 * s, 0);
    c.ImDrawList_AddLine(dl, w.v2(cx + 4.5 * s, cy - 0.5 * s), w.v2(cx, cy - 5 * s), arrow, 1.8 * s, 0);

    if (submitted or send) submit(ctx);
}

fn submit(ctx: *Context) void {
    const st = ctx.state;
    const text = std.mem.sliceTo(&st.input, 0);
    const trimmed = std.mem.trim(u8, text, " \t");
    if (trimmed.len == 0) return;
    switch (st.lower_tab) {
        .command => {
            const dup = ctx.gpa.dupe(u8, trimmed) catch return;
            st.transcript.append(ctx.gpa, .{ .kind = .input, .text = dup }) catch {
                ctx.gpa.free(dup);
                return;
            };
            log.command(.cmd, trimmed);
            // M2 wires the command layer; until then every command is reported as unknown.
            const first_len = std.mem.indexOfScalar(u8, trimmed, ' ') orelse trimmed.len;
            const msg = std.fmt.allocPrint(ctx.gpa, " unknown command '{s}' — command layer arrives in M2", .{trimmed[0..first_len]}) catch return;
            st.transcript.append(ctx.gpa, .{ .kind = .err, .text = msg }) catch ctx.gpa.free(msg);
        },
        .chat => log.command(.chat, trimmed),
        .log => {},
        .terminal => {},
    }
    @memset(&st.input, 0);
}

fn drawFooter(ctx: *Context, p0: w.Vec2, p1: w.Vec2) void {
    const s = ctx.scale;
    w.rect(p0, p1, theme.panel_bg, 255, 0);
    w.hline(p0.x, p1.x, p0.y, theme.border);
    w.pushFont(ctx.font_ui, theme.font_small);
    defer w.popFont();
    const ty = p0.y + ((p1.y - p0.y) - c.igGetTextLineHeight()) / 2;
    var x = p0.x + 12 * s;
    var buf: [256]u8 = undefined;
    var cb: [32]u8 = undefined;
    var rb: [32]u8 = undefined;
    const items = [_][]const u8{
        if (ctx.model_name) |m| w.fmtZ(&buf, "#1 {s}", .{m}) else "no model",
        w.fmtZ(&cb, "{d} chains", .{ctx.chain_count}),
        w.fmtZ(&rb, "{d} residues", .{ctx.residue_count}),
    };
    for (items) |it| {
        c.igSetCursorScreenPos(w.v2(x, ty));
        w.textColored(theme.text_muted, it);
        x = c.igGetItemRectMax().x + 16 * s;
    }
    var sb: [32]u8 = undefined;
    c.igSetCursorScreenPos(w.v2(x, ty));
    w.textColored(theme.text_muted, w.fmtZ(&sb, "sel {d}", .{ctx.sel_count}));

    // right side: agent / MCP / backend
    var rx = p1.x - 12 * s;
    const right = [_]struct { text: []const u8, dot: ?theme.Rgb }{
        .{ .text = ctx.backend_name, .dot = null },
        .{ .text = "MCP off", .dot = theme.text_dim },
        .{ .text = "agent: none", .dot = theme.text_dim },
    };
    for (right) |it| {
        const tw = w.textSize(it.text).x;
        rx -= tw;
        c.igSetCursorScreenPos(w.v2(rx, ty));
        w.textColored(theme.text_muted, it.text);
        if (it.dot) |d| {
            rx -= 6 * s + 7 * s;
            c.ImDrawList_AddCircleFilled(c.igGetWindowDrawList(), w.v2(rx + 3.5 * s, ty + c.igGetTextLineHeight() / 2), 3.5 * s, theme.col32(d, 255), 0);
        }
        rx -= 16 * s;
    }
}
