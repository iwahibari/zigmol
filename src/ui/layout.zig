//! Main screen layout following docs/mock: menu bar, 3D view (left), operation
//! panel (right: quick bar, upper tabs, lower tabs, input line), footer.
//!
//! The layout never changes scene state directly: every control turns into a
//! command string that goes through the engine (and therefore into the log).
const std = @import("std");
const c = @import("c");
const theme = @import("theme.zig");
const w = @import("widgets.zig");
const log = @import("../log.zig");
const build_options = @import("build_options");
const io_shim = @import("io_shim.zig");
const Engine = @import("../cmd/engine.zig").Engine;
const Scene = @import("../core/scene.zig").Scene;
const structure = @import("../core/structure.zig");
const Settings = @import("../platform/settings.zig").Settings;
const Chat = @import("../agent/chat.zig").Chat;
const PluginManager = @import("../plugin/manager.zig").Manager;
const Terminal = @import("../terminal/terminal.zig").Terminal;
const FileDialog = @import("file_dialog.zig").FileDialog;
const vt_mod = @import("../terminal/vt.zig");
const Picker = @import("color_picker.zig").Picker;
const SettingsWindow = @import("settings_window.zig").SettingsWindow;
const sequence = @import("sequence.zig");
const math = @import("../render/math.zig");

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
    scheme: ?Scheme = .chain,
    input: [1024]u8 = @splat(0),
    log_filter: [128]u8 = @splat(0),
    show_demo: bool = false,
    picker: Picker = .{},
    settings_win: SettingsWindow = .{},
    file_dialog: FileDialog = .{},
    /// Chat tab login box: typed key and the "remember" choice.
    chat_key_buf: [256]u8 = @splat(0),
    chat_remember: bool = true,
    chat_show_login: bool = false,
    seq: sequence.State = .{},
    /// Command history navigation (index from the end; null = editing a new line).
    history_pos: ?usize = null,
    /// Request keyboard focus on the input line next frame.
    focus_input: bool = false,
    /// Keyboard goes to the terminal tab (set by clicking it).
    terminal_focus: bool = false,
    /// Mouse selection in progress in the terminal (history row/col of the anchor).
    terminal_drag: bool = false,
    /// Edge-resize drag in progress (edge bits), for the undecorated window.
    resize_edges: u4 = 0,
    /// Menu-bar drag in progress (moves the window).
    title_drag: bool = false,
};

/// Per-frame inputs from the app.
pub const Context = struct {
    gpa: std.mem.Allocator,
    state: *State,
    log: *log.Log,
    engine: *Engine,
    scene: *Scene,
    settings: *Settings,
    font_ui: [*c]c.ImFont,
    font_mono: [*c]c.ImFont,
    scale: f32,
    backend_name: []const u8,
    adapter_name: []const u8,
    fps: f32,
    rss_kb: ?u64,
    chat: *Chat,
    plugins: *PluginManager,
    /// The terminal tab's shell (null until the tab is first shown).
    terminal: ?*Terminal = null,
    /// Output: the user pressed Enter on an exited shell.
    restart_terminal: bool = false,
    /// Output: a command line to type into the terminal tab (static text).
    terminal_input: ?[]const u8 = null,
    /// Input: the OS title bar is shown (then the menu bar draws no window controls).
    decorated: bool = false,
    maximized: bool = false,
    /// Output: window control pressed in the menu bar.
    window_cmd: enum { none, iconify, maximize, close } = .none,
    /// Output: drag of the menu bar's empty area this frame (framebuffer px), to move the window.
    window_drag: ?w.Vec2 = null,
    /// Output: edge resize: which edges (bit 0 left, 1 right, 2 top, 3 bottom) and the mouse delta.
    window_resize: ?struct { edges: u4, delta: w.Vec2 } = null,
    /// Output: a title drag / edge resize began this frame (compositor-driven on Wayland).
    window_drag_start: bool = false,
    window_resize_start: ?u4 = null,
    /// Connected `zigmol mcp` clients (null = not listening).
    mcp_connections: ?u32 = null,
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
    handleEdgeResize(ctx, W, H); // inside the root window (items after igEnd would open ImGui's "Debug" window)
    c.igEnd();

    // floating windows on top of the root
    st.settings_win.draw(ctx.engine, ctx.settings, &st.picker, ctx.font_ui, ctx.font_mono, s);
    st.picker.draw(ctx.engine, ctx.font_mono, s);
    st.file_dialog.draw(ctx.gpa, ctx.engine, ctx.font_ui, ctx.font_mono, s);
    if (build_options.imgui_demo and st.show_demo) c.igShowDemoWindow(&st.show_demo);
}

// ---------------------------------------------------------------- menu bar

const MenuEntry = struct { label: []const u8, cmd: []const u8, enabled: bool = true };
const menus = [_]struct { label: []const u8, items: []const MenuEntry }{
    .{ .label = "file", .items = &.{
        .{ .label = "open…", .cmd = "@open" },
        .{ .label = "close all", .cmd = "close" },
        .{ .label = "quit", .cmd = "quit" },
    } },
    .{ .label = "select", .items = &.{
        .{ .label = "all", .cmd = "select all" },
        .{ .label = "clear", .cmd = "select clear" },
        .{ .label = "invert", .cmd = "select ~sel" },
        .{ .label = "protein", .cmd = "select protein" },
        .{ .label = "ligand", .cmd = "select ligand" },
        .{ .label = "solvent", .cmd = "select solvent" },
        .{ .label = "undo", .cmd = "undo" },
        .{ .label = "redo", .cmd = "redo" },
    } },
    .{ .label = "actions", .items = &.{
        .{ .label = "show sticks", .cmd = "show sticks" },
        .{ .label = "show spheres", .cmd = "show spheres" },
        .{ .label = "show ball & stick", .cmd = "show ballstick" },
        .{ .label = "show lines", .cmd = "show lines" },
        .{ .label = "hide", .cmd = "hide" },
        .{ .label = "color by chain", .cmd = "color bychain" },
        .{ .label = "color by element", .cmd = "color byelement" },
        .{ .label = "color by B-factor", .cmd = "color bfactor" },
        .{ .label = "color rainbow", .cmd = "color rainbow" },
        .{ .label = "label residues", .cmd = "label residues" },
        .{ .label = "label atoms", .cmd = "label atoms" },
        .{ .label = "label off", .cmd = "label off" },
        .{ .label = "view all", .cmd = "view" },
    } },
    .{ .label = "save", .items = &.{
        .{ .label = "image…", .cmd = "@save-image" },
        .{ .label = "session…", .cmd = "@save-session" },
    } },
    .{ .label = "tools", .items = &.{
        .{ .label = "measure distance (2 selected atoms)", .cmd = "measure distance sel" },
        .{ .label = "hydrogen bonds", .cmd = "hbonds" },
        .{ .label = "contacts of selection", .cmd = "contacts" },
        .{ .label = "clear measurements", .cmd = "measure clear; hbonds clear" },
        .{ .label = "plugins", .cmd = "@plugin" },
    } },
    .{ .label = "setting", .items = &.{} },
    .{ .label = "help", .items = &.{
        .{ .label = "commands", .cmd = "@help" },
        .{ .label = "about", .cmd = "@about" },
    } },
};

fn drawMenuBar(ctx: *Context, W: f32, h: f32) void {
    const s = ctx.scale;
    const st = ctx.state;
    w.rect(w.v2(0, 0), w.v2(W, h), theme.panel_bg, 255, 0);
    w.hline(0, W, h - 1, theme.border);

    w.logo(w.v2(12 * s, (h - 16 * s) / 2), 16 * s);
    var x = (12 + 21 + 10) * s;
    var id_buf: [32]u8 = undefined;
    for (menus, 0..) |menu, i| {
        c.igSetCursorScreenPos(w.v2(x, (h - 26 * s) / 2));
        const popup_id = w.fmtZ(&id_buf, "##menu-{d}", .{i});
        const item_pos = c.igGetCursorScreenPos();
        var ib: [32]u8 = undefined;
        if (w.menuItem(w.fmtZ(&ib, "##menu-btn-{d}", .{i}), menu.label, s)) {
            if (std.mem.eql(u8, menu.label, "setting")) {
                st.settings_win.open = !st.settings_win.open;
                log.command(.gui, if (st.settings_win.open) "setting (open screen)" else "setting (close screen)");
            } else {
                _ = c.igOpenPopup_Str(popup_id.ptr, 0);
            }
        }
        x = c.igGetItemRectMax().x + 2 * s;
        if (menu.items.len == 0) {
            if (i + 1 == menus.len) drawWindowControls(ctx, x, W, h);
            continue;
        }
        if (i + 1 == menus.len) drawWindowControls(ctx, x, W, h);
        c.igSetNextWindowPos(w.v2(item_pos.x, h), c.ImGuiCond_Always, w.v2(0, 0));
        c.igPushStyleVar_Vec2(c.ImGuiStyleVar_WindowPadding, w.v2(6 * s, 6 * s));
        c.igPushStyleColor_Vec4(c.ImGuiCol_PopupBg, theme.vec4(theme.panel_bg, 1));
        c.igPushStyleColor_Vec4(c.ImGuiCol_Border, theme.vec4(theme.field_border, 1));
        if (c.igBeginPopup(popup_id.ptr, c.ImGuiWindowFlags_NoMove)) {
            var mb: [48]u8 = undefined;
            for (menu.items, 0..) |item, k| {
                if (!item.enabled) {
                    c.igSetCursorPosX(c.igGetCursorPosX() + 10 * s);
                    w.textColored(theme.text_dim, item.label);
                    continue;
                }
                if (w.button(w.fmtZ(&mb, "##mi-{d}-{d}", .{ i, k }), item.label, .{ .pad_x = 10, .min_width = 150, .height = 26 }, s)) {
                    menuAction(ctx, item.cmd);
                    c.igCloseCurrentPopup();
                }
            }
            c.igEndPopup();
        }
        c.igPopStyleColor(2);
        c.igPopStyleVar(1);
    }
}

/// Right end of the menu bar when the OS title bar is off: the empty area drags the
/// window (double-click maximizes), then minimize / maximize / close.
fn drawWindowControls(ctx: *Context, x_after_menus: f32, W: f32, h: f32) void {
    const s = ctx.scale;
    const st = ctx.state;
    if (ctx.decorated) return;
    const btn_w = 34 * s;
    var x = W - 3 * btn_w - 6 * s;
    // drag area between the menus and the buttons
    const drag_w = @max(0, x - x_after_menus - 8 * s);
    if (drag_w > 0) {
        c.igSetCursorScreenPos(w.v2(x_after_menus + 4 * s, 0));
        _ = c.igInvisibleButton("##titlebar-drag", w.v2(drag_w, h), 0);
        if (c.igIsItemHovered(0) and c.igIsMouseDoubleClicked_Nil(0)) {
            ctx.window_cmd = .maximize;
            st.title_drag = false;
        } else if (c.igIsItemActive()) {
            if (c.igIsMouseDragging(0, 0)) {
                const d = io_shim.mouseDelta();
                if (d.x != 0 or d.y != 0) ctx.window_drag = d;
                if (!st.title_drag) ctx.window_drag_start = true;
                st.title_drag = true;
            }
        } else st.title_drag = false;
    }
    const labels = [_][]const u8{ "\xe2\x80\x93", "\xe2\x96\xa1", "X" }; // – □ X (the UI font has no ✕)
    const cmds = [_]@TypeOf(ctx.window_cmd){ .iconify, .maximize, .close };
    for (labels, 0..) |label, i| {
        c.igSetCursorScreenPos(w.v2(x, 0));
        var id_buf: [24]u8 = undefined;
        const style: w.ButtonStyle = .{
            .bg = null,
            .bg_hover = if (i == 2) theme.err_red else theme.btn_hover_bg,
            .bg_active = theme.chip_on_bg,
            .text = theme.text_muted,
            .text_hover = if (i == 2) theme.white else theme.text,
            .height = h / s,
            .min_width = btn_w / s,
            .pad_x = 0,
            .rounding = 0,
        };
        if (w.button(w.fmtZ(&id_buf, "##wc-{d}", .{i}), label, style, s)) ctx.window_cmd = cmds[i];
        x += btn_w;
    }
}

/// Edge resize for the undecorated window: a 6 px band along the window border.
/// Drawn last so the bands win hover over the view and the panels.
fn handleEdgeResize(ctx: *Context, W: f32, H: f32) void {
    const s = ctx.scale;
    const st = ctx.state;
    if (ctx.decorated or ctx.maximized) return;
    const band = 6 * s;
    const mp = io_shim.mousePos();
    // claim the bands with invisible buttons (left, right, top, bottom)
    const rects = [4][4]f32{ .{ 0, 0, band, H }, .{ W - band, 0, band, H }, .{ 0, 0, W, band }, .{ 0, H - band, W, band } };
    var hovered = false;
    var activated = false;
    for (rects, 0..) |r, i| {
        c.igSetCursorScreenPos(w.v2(r[0], r[1]));
        var id_buf: [24]u8 = undefined;
        _ = c.igInvisibleButton(w.fmtZ(&id_buf, "##edge-{d}", .{i}), w.v2(@max(r[2], 1), @max(r[3], 1)), 0);
        if (c.igIsItemHovered(0)) hovered = true;
        if (c.igIsItemActivated()) activated = true;
    }
    var edges: u4 = st.resize_edges;
    if (edges == 0 and hovered) {
        if (mp.x < band) edges |= 1;
        if (mp.x > W - band) edges |= 2;
        if (mp.y < band) edges |= 4;
        if (mp.y > H - band) edges |= 8;
    }
    if (edges == 0) return;
    const horiz = edges & 3 != 0;
    const vert = edges & 12 != 0;
    const diag_nwse = (edges == 1 | 4) or (edges == 2 | 8);
    c.igSetMouseCursor(if (horiz and vert) (if (diag_nwse) c.ImGuiMouseCursor_ResizeNWSE else c.ImGuiMouseCursor_ResizeNESW) else if (horiz) c.ImGuiMouseCursor_ResizeEW else c.ImGuiMouseCursor_ResizeNS);
    if (st.resize_edges == 0 and activated) {
        st.resize_edges = edges;
        ctx.window_resize_start = edges;
    }
    if (st.resize_edges != 0) {
        if (!c.igIsMouseDown_Nil(0)) {
            st.resize_edges = 0;
            return;
        }
        const d = io_shim.mouseDelta();
        if (d.x != 0 or d.y != 0) ctx.window_resize = .{ .edges = st.resize_edges, .delta = d };
    }
}

fn menuAction(ctx: *Context, cmd: []const u8) void {
    const st = ctx.state;
    if (std.mem.eql(u8, cmd, "@open")) {
        st.file_dialog.show(ctx.gpa, ctx.engine.io, .open, ctx.engine.last_opened_dir orelse ctx.engine.home_dir);
        return;
    }
    if (std.mem.eql(u8, cmd, "@save-image")) {
        st.file_dialog.show(ctx.gpa, ctx.engine.io, .save_image, ctx.engine.last_opened_dir orelse ctx.engine.home_dir);
        return;
    }
    if (std.mem.eql(u8, cmd, "@save-session")) {
        st.file_dialog.show(ctx.gpa, ctx.engine.io, .save_session, ctx.engine.last_opened_dir orelse ctx.engine.home_dir);
        return;
    }
    if (std.mem.eql(u8, cmd, "@help")) {
        st.lower_tab = .command;
        _ = ctx.engine.run(.cmd, "help");
        return;
    }
    if (std.mem.eql(u8, cmd, "@plugin")) {
        st.upper_tab = .plugin;
        return;
    }
    if (std.mem.eql(u8, cmd, "@about")) {
        log.info("zigmol {s} — {s} on {s}", .{ build_options.version, ctx.backend_name, ctx.adapter_name });
        st.lower_tab = .log;
        return;
    }
    _ = ctx.engine.run(.gui, cmd);
}

// ---------------------------------------------------------------- 3D view

fn drawView(ctx: *Context, p0: w.Vec2, p1: w.Vec2) void {
    const s = ctx.scale;
    const st = ctx.state;
    const scene = ctx.scene;
    const bg: theme.Rgb = .{ .r = scene.view.bg[0], .g = scene.view.bg[1], .b = scene.view.bg[2] };
    const light = theme.luminance(bg) > 0.5;
    const hud_fg = if (light) theme.hex("#1a1d22") else theme.text_soft;
    const hud_bg: theme.Rgb = if (light) theme.app_bg else theme.white;
    const hud_alpha: u8 = 20; // rgba(…, 0.08)
    const dl = c.igGetWindowDrawList();

    // The 3D scene is rendered underneath by the GPU layer (clear color = view.bg);
    // only the HUD and labels are drawn here. An invisible button captures mouse input.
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
        // keyboard shortcuts while the pointer is over the view
        if (!io_shim.zm_io_want_text_input() and vin.ctrl) {
            if (c.igIsKeyPressed_Bool(c.ImGuiKey_Z, false)) _ = ctx.engine.run(.gui, if (vin.shift) "redo" else "undo");
            if (c.igIsKeyPressed_Bool(c.ImGuiKey_Y, false)) _ = ctx.engine.run(.gui, "redo");
        }
    }
    ctx.view_input = vin;

    w.pushFont(ctx.font_mono, theme.font_small);
    defer w.popFont();

    // top-left: one chip per model
    var buf: [256]u8 = undefined;
    var ty = p0.y + 12 * s;
    if (scene.models.items.len == 0) {
        _ = drawHudChip(dl, w.v2(p0.x + 12 * s, ty), "no structure — open <file|PDB id>", hud_bg, hud_alpha, hud_fg, s, 26);
    } else for (scene.models.items, 0..) |m, i| {
        if (i >= 6) {
            _ = drawHudChip(dl, w.v2(p0.x + 12 * s, ty), w.fmtZ(&buf, "… {d} models", .{scene.models.items.len}), hud_bg, hud_alpha, hud_fg, s, 26);
            break;
        }
        _ = drawHudChip(dl, w.v2(p0.x + 12 * s, ty), w.fmtZ(&buf, "#{d}  {s}", .{ i + 1, m.name }), hud_bg, hud_alpha, hud_fg, s, 26);
        ty += 30 * s;
    }

    // bottom-left: status chips (atoms · selection · fps · memory) per SPEC §5
    var sb: [128]u8 = undefined;
    var x = p0.x + 12 * s;
    const y = p1.y - (12 + 22) * s;
    const repr = reprName(scene);
    if (repr.len > 0) {
        var rb: [64]u8 = undefined;
        const label = if (st.scheme) |sc| w.fmtZ(&rb, "{s} · {s}", .{ repr, scheme_labels[@backingInt(sc)] }) else w.fmtZ(&rb, "{s}", .{repr});
        x = drawHudChip(dl, w.v2(x, y), label, hud_bg, hud_alpha, hud_fg, s, 22) + 6 * s;
    }
    x = drawHudChip(dl, w.v2(x, y), w.fmtZ(&sb, "{d} atoms", .{scene.atomCount()}), hud_bg, hud_alpha, hud_fg, s, 22) + 6 * s;
    var sb2: [64]u8 = undefined;
    x = drawHudChip(dl, w.v2(x, y), w.fmtZ(&sb2, "sel {d}", .{scene.selectedCount()}), hud_bg, hud_alpha, hud_fg, s, 22) + 6 * s;
    var sb3: [64]u8 = undefined;
    x = drawHudChip(dl, w.v2(x, y), w.fmtZ(&sb3, "{d:.0} fps", .{ctx.fps}), hud_bg, hud_alpha, hud_fg, s, 22) + 6 * s;
    if (ctx.rss_kb) |kb| {
        var sb4: [64]u8 = undefined;
        x = drawHudChip(dl, w.v2(x, y), w.fmtZ(&sb4, "{d} MB", .{kb / 1024}), hud_bg, hud_alpha, hud_fg, s, 22) + 6 * s;
    }

    // bottom-right: axis gizmo (52x52, viewBox 56) following the camera
    const gz = w.v2(p1.x - (12 + 52) * s, p1.y - (10 + 52) * s);
    const k = 52.0 * s / 56.0;
    const o = w.v2(gz.x + 28 * k, gz.y + 28 * k);
    const inv = scene.camera.rot.conj();
    const axes = [_]struct { v: math.Vec3, col: theme.Rgb, label: [*:0]const u8 }{
        .{ .v = .{ 1, 0, 0 }, .col = theme.axis_x, .label = "x" },
        .{ .v = .{ 0, 1, 0 }, .col = theme.axis_y, .label = "y" },
        .{ .v = .{ 0, 0, 1 }, .col = theme.axis_z, .label = "z" },
    };
    const fg = theme.col32(hud_fg, 255);
    for (axes) |a| {
        const d = inv.rotate(a.v);
        const tip = w.v2(o.x + d[0] * 20 * k, o.y - d[1] * 20 * k);
        c.ImDrawList_AddLine(dl, o, tip, theme.col32(a.col, 255), 1.5 * s, 0);
        c.ImDrawList_AddText_Vec2(dl, w.v2(o.x + d[0] * 26 * k - 3 * s, o.y - d[1] * 26 * k - 6 * s), fg, a.label, null);
    }
}

fn reprName(scene: *const Scene) []const u8 {
    if (scene.models.items.len == 0) return "";
    const m = scene.models.items[0];
    if (m.atomCount() == 0) return "";
    const r = m.atom_repr[0];
    if (r.cartoon) return "cartoon";
    if (r.spheres) return "spheres";
    if (r.ballstick) return "ballstick";
    if (r.sticks) return "sticks";
    if (r.lines) return "lines";
    if (r.surface) return "surface";
    return "hidden";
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

// ---------------------------------------------------------------- right panel

fn drawPanel(ctx: *Context, p0: w.Vec2, p1: w.Vec2) void {
    const s = ctx.scale;
    const st = ctx.state;
    const scene = ctx.scene;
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
        if (w.chip(w.fmtZ(&id_buf, "##preset-{d}", .{i}), label, ctx.engine.preset == i + 1, s)) {
            var cb: [32]u8 = undefined;
            _ = ctx.engine.run(.gui, w.fmtZ(&cb, "preset {d}", .{i + 1}));
        }
        x = c.igGetItemRectMax().x + 2 * s;
    }
    c.igSetCursorScreenPos(w.v2(x, y));
    if (w.chip("##preset-add", "+", false, s)) log.command(.gui, "preset save (M3)");
    y += row_h + row_gap;

    // Background row
    c.igSetCursorScreenPos(w.v2(p0.x + pad_x, y + (row_h - c.igGetTextLineHeight()) / 2));
    w.textColored(theme.text_muted, "Background");
    c.igSetCursorScreenPos(w.v2(p0.x + pad_x + label_w + 5 * s, y + (row_h - 18 * s) / 2));
    const bg: theme.Rgb = .{ .r = scene.view.bg[0], .g = scene.view.bg[1], .b = scene.view.bg[2] };
    if (w.swatch("##bg-swatch", bg, 18, s)) {
        st.picker.show("Background", "set bg ", scene.view.bg, w.v2(c.igGetItemRectMin().x, c.igGetItemRectMax().y + 6 * s));
    }
    c.igSetCursorScreenPos(w.v2(c.igGetItemRectMax().x + 8 * s, y + (row_h - c.igGetTextLineHeight()) / 2));
    w.pushFont(ctx.font_mono, theme.font_small);
    var hb: [16]u8 = undefined;
    w.textColored(theme.text_muted, w.fmtZ(&hb, "#{x:0>2}{x:0>2}{x:0>2}", .{ bg.r, bg.g, bg.b }));
    w.popFont();
    y += row_h + row_gap;

    // Colored by row
    c.igSetCursorScreenPos(w.v2(p0.x + pad_x, y + (row_h - c.igGetTextLineHeight()) / 2));
    w.textColored(theme.text_muted, "Colored by");
    x = p0.x + pad_x + label_w;
    for (scheme_labels, 0..) |label, i| {
        c.igSetCursorScreenPos(w.v2(x, y));
        const on = if (st.scheme) |sc| @backingInt(sc) == i else false;
        if (w.chip(w.fmtZ(&id_buf, "##scheme-{d}", .{i}), label, on, s)) {
            const o = ctx.engine.run(.gui, scheme_commands[i]);
            if (o.ok) st.scheme = @fromBackingInt(@intCast(i));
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
    if (tabClicked("upper")) |i| st.upper_tab = @fromBackingInt(@intCast(i));

    // ---- upper content (scrollable)
    const remaining_after_upper = (theme.tab_h + theme.input_h + 12 + 120) * s; // lower tabs + input + min lower content
    const upper_max = @max(theme.upper_min_h * s, (p1.y - y) - remaining_after_upper - theme.splitter_w * s);
    st.upper_h = std.math.clamp(st.upper_h, theme.upper_min_h, upper_max / s);
    const upper_h = st.upper_h * s;
    c.igSetCursorScreenPos(w.v2(p0.x, y));
    c.igPushStyleVar_Vec2(c.ImGuiStyleVar_WindowPadding, w.v2(12 * s, 12 * s));
    if (c.igBeginChild_Str("##upper", w.v2(p1.x - p0.x, upper_h), c.ImGuiChildFlags_AlwaysUseWindowPadding, child_flags)) {
        switch (st.upper_tab) {
            .sequence => {
                var sctx: sequence.Context = .{ .engine = ctx.engine, .scene = scene, .picker = &st.picker, .state = &st.seq, .font_mono = ctx.font_mono, .font_ui = ctx.font_ui, .scale = s };
                sequence.draw(&sctx);
            },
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
    if (tabClicked("lower")) |i| {
        st.lower_tab = @fromBackingInt(@intCast(i));
        if (st.lower_tab == .command) st.focus_input = true;
    }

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

fn tabClicked(group: []const u8) ?usize {
    const t = tab_clicked orelse return null;
    if (!std.mem.eql(u8, t.group, group)) return null;
    tab_clicked = null;
    return t.index;
}

// ---------------------------------------------------------------- upper tabs

/// Representation / label bits present in the current target (selection, else everything).
const TargetState = struct { repr: u8 = 0, label_atom: bool = false, label_res: bool = false };

fn targetState(scene: *const Scene) TargetState {
    var ts: TargetState = .{};
    const any_sel = scene.selectedCount() > 0;
    for (scene.models.items) |m| {
        if (any_sel) {
            var it = m.selected.iterator(.{});
            while (it.next()) |i| {
                ts.repr |= @as(u8, @bitCast(m.atom_repr[i]));
                switch (m.atom_label[i]) {
                    .atom => ts.label_atom = true,
                    .residue => ts.label_res = true,
                    .none => {},
                }
            }
        } else {
            for (m.atom_repr, 0..) |r, i| {
                ts.repr |= @as(u8, @bitCast(r));
                switch (m.atom_label[i]) {
                    .atom => ts.label_atom = true,
                    .residue => ts.label_res = true,
                    .none => {},
                }
                if (ts.repr == 0x3f and ts.label_atom and ts.label_res) break;
            }
        }
    }
    return ts;
}

fn drawViewTab(ctx: *Context) void {
    const s = ctx.scale;
    const scene = ctx.scene;
    const ts = targetState(scene);
    const reprs = [_]struct { name: []const u8, bit: structure.Repr }{
        .{ .name = "cartoon", .bit = .{ .cartoon = true } },
        .{ .name = "sticks", .bit = .{ .sticks = true } },
        .{ .name = "spheres", .bit = .{ .spheres = true } },
        .{ .name = "ballstick", .bit = .{ .ballstick = true } },
        .{ .name = "lines", .bit = .{ .lines = true } },
        .{ .name = "surface", .bit = .{ .surface = true } },
    };
    const x0 = c.igGetCursorScreenPos().x;
    var y = c.igGetCursorScreenPos().y;
    var id_buf: [48]u8 = undefined;
    var cb: [96]u8 = undefined;

    const Row = struct { label: []const u8 };
    const rows = [_]Row{ .{ .label = "Representation" }, .{ .label = "Effects" }, .{ .label = "Projection" }, .{ .label = "Quality" }, .{ .label = "Labels" } };
    for (rows, 0..) |row, r| {
        c.igSetCursorScreenPos(w.v2(x0, y + (theme.chip_h * s - c.igGetTextLineHeight()) / 2));
        w.textColored(theme.text_muted, row.label);
        var x = x0 + 110 * s;
        switch (r) {
            0 => for (reprs, 0..) |rp, i| {
                c.igSetCursorScreenPos(w.v2(x, y));
                const on = ts.repr & @as(u8, @bitCast(rp.bit)) != 0;
                if (w.chip(w.fmtZ(&id_buf, "##view-repr-{d}", .{i}), rp.name, on, s)) {
                    _ = ctx.engine.run(.gui, w.fmtZ(&cb, "{s} {s}", .{ if (on) "hide" else "show", rp.name }));
                }
                x = c.igGetItemRectMax().x + 2 * s;
            },
            1 => {
                const effects = [_]struct { label: []const u8, key: []const u8, on: bool }{
                    .{ .label = "ambient occlusion", .key = "ao", .on = scene.view.ambient_occlusion },
                    .{ .label = "outline", .key = "outline", .on = scene.view.outline },
                    .{ .label = "depth cue", .key = "depthcue", .on = scene.view.depth_cue },
                    .{ .label = "shadows", .key = "shadows", .on = scene.view.shadows },
                };
                for (effects, 0..) |e, i| {
                    c.igSetCursorScreenPos(w.v2(x, y));
                    if (w.chip(w.fmtZ(&id_buf, "##view-fx-{d}", .{i}), e.label, e.on, s)) {
                        _ = ctx.engine.run(.gui, w.fmtZ(&cb, "set {s} {s}", .{ e.key, if (e.on) "off" else "on" }));
                    }
                    x = c.igGetItemRectMax().x + 2 * s;
                }
            },
            2 => {
                const items = [_][]const u8{ "perspective", "orthographic" };
                for (items, 0..) |it, i| {
                    c.igSetCursorScreenPos(w.v2(x, y));
                    const on = scene.camera.ortho == (i == 1);
                    if (w.chip(w.fmtZ(&id_buf, "##view-proj-{d}", .{i}), it, on, s) and !on) {
                        _ = ctx.engine.run(.gui, w.fmtZ(&cb, "set projection {s}", .{it}));
                    }
                    x = c.igGetItemRectMax().x + 2 * s;
                }
            },
            3 => {
                const items = [_][]const u8{ "low", "medium", "high" };
                for (items, 0..) |it, i| {
                    c.igSetCursorScreenPos(w.v2(x, y));
                    const on = @backingInt(scene.view.quality) == i;
                    if (w.chip(w.fmtZ(&id_buf, "##view-q-{d}", .{i}), it, on, s) and !on) {
                        _ = ctx.engine.run(.gui, w.fmtZ(&cb, "set quality {s}", .{it}));
                    }
                    x = c.igGetItemRectMax().x + 2 * s;
                }
            },
            else => {
                const items = [_]struct { label: []const u8, on: bool }{
                    .{ .label = "residues", .on = ts.label_res },
                    .{ .label = "atoms", .on = ts.label_atom },
                    .{ .label = "off", .on = !ts.label_res and !ts.label_atom },
                };
                for (items, 0..) |it, i| {
                    c.igSetCursorScreenPos(w.v2(x, y));
                    if (w.chip(w.fmtZ(&id_buf, "##view-lab-{d}", .{i}), it.label, it.on, s)) {
                        _ = ctx.engine.run(.gui, w.fmtZ(&cb, "label {s}", .{it.label}));
                    }
                    x = c.igGetItemRectMax().x + 2 * s;
                }
            },
        }
        y += (theme.chip_h + 10) * s;
    }
    c.igSetCursorScreenPos(w.v2(x0, y));
    w.pushFont(ctx.font_ui, theme.font_small);
    c.igPushTextWrapPos(0);
    w.textColored(theme.text_muted, "Applies to the selection, or to everything when nothing is selected. Every action is recorded in log as a command. The surface is built in the background; shadows are not rendered yet.");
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
            _ = ctx.engine.run(.gui, row[2]);
        }
        y += row_h;
        w.hline(x0, x1, y - 1, theme.border);
    }
    c.igSetCursorScreenPos(w.v2(x0, y + 12 * s));
}

fn drawAnalysisTab(ctx: *Context) void {
    const s = ctx.scale;
    drawListRows(ctx, &.{
        .{ "distance", "distance between two selected atoms", "measure distance sel" },
        .{ "hbonds", "hydrogen bonds in the selection, drawn as dashes", "hbonds" },
        .{ "contacts", "residues in contact within 4 Å of the selection", "contacts" },
        .{ "align", "superpose #2 onto #1 by CA atoms and report RMSD", "align #2 #1" },
        .{ "sasa", "solvent accessible surface area per residue", "measure sasa" },
    }, 96, "run");
    const res = &ctx.engine.results;
    if (res.ncols == 0) {
        w.pushFont(ctx.font_ui, theme.font_small);
        c.igPushTextWrapPos(0);
        w.textColored(theme.text_muted, "Results are listed here as a table; clicking a row moves the 3D view to it. Commands: measure, hbonds, contacts, align.");
        c.igPopTextWrapPos();
        w.popFont();
        return;
    }
    const x0 = c.igGetCursorScreenPos().x;
    const x1 = x0 + c.igGetContentRegionAvail().x;
    var y = c.igGetCursorScreenPos().y;
    var hb: [64]u8 = undefined;
    w.textSlice(w.fmtZ(&hb, "{s} — {d} row(s)", .{ res.title, res.rows.items.len }));
    c.igSameLine(0, 12 * s);
    if (w.outlineButton("##results-clear", "clear", s)) {
        res.clear(ctx.gpa);
        _ = ctx.engine.run(.gui, "measure clear; hbonds clear");
        return;
    }
    y = c.igGetItemRectMax().y + 6 * s;
    // column widths: share the row, last column narrower
    const ncols: usize = res.ncols;
    const avail = x1 - x0;
    var col_x: [5]f32 = undefined;
    col_x[0] = x0;
    for (1..ncols + 1) |k| col_x[k] = x0 + avail * @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(ncols));
    w.pushFont(ctx.font_ui, theme.font_small);
    for (0..ncols) |k| {
        c.igSetCursorScreenPos(w.v2(col_x[k], y));
        w.textColored(theme.text_muted, res.columns[k]);
    }
    w.popFont();
    y += c.igGetTextLineHeight() + 4 * s;
    w.hline(x0, x1, y, theme.border);
    y += 3 * s;
    w.pushFont(ctx.font_mono, theme.font_small);
    const row_h = c.igGetTextLineHeight() + 6 * s;
    var id_buf: [32]u8 = undefined;
    for (res.rows.items, 0..) |row, i| {
        c.igSetCursorScreenPos(w.v2(x0, y));
        const clicked = c.igInvisibleButton(w.fmtZ(&id_buf, "##res-{d}", .{i}), w.v2(avail, row_h), 0);
        if (c.igIsItemHovered(0)) w.rect(w.v2(x0, y), w.v2(x1, y + row_h), theme.btn_hover_bg, 255, 4 * s);
        for (0..ncols) |k| {
            c.igSetCursorScreenPos(w.v2(col_x[k] + 2 * s, y + 3 * s));
            c.igPushClipRect(w.v2(col_x[k], y), w.v2(col_x[k + 1] - 4 * s, y + row_h), true);
            w.textSlice(row.cells[k]);
            c.igPopClipRect();
        }
        if (clicked and row.spec.len > 0) {
            var cb: [160]u8 = undefined;
            _ = ctx.engine.run(.gui, w.fmtZ(&cb, "view {s}", .{row.spec}));
        }
        y += row_h;
    }
    w.popFont();
    c.igSetCursorScreenPos(w.v2(x0, y));
    c.igDummy(w.v2(0, 4 * s));
}

fn drawPluginTab(ctx: *Context) void {
    const s = ctx.scale;
    const mgr = ctx.plugins;
    var id_buf: [64]u8 = undefined;
    var cb: [1100]u8 = undefined;
    const x0 = c.igGetCursorScreenPos().x;
    const x1 = x0 + c.igGetContentRegionAvail().x;
    var y = c.igGetCursorScreenPos().y;
    const row_h = (7 + 24 + 7) * s;
    if (mgr.plugins.items.len == 0) {
        c.igSetCursorScreenPos(w.v2(x0, y));
        w.textColored(theme.text_muted, if (mgr.runtime_ok) "No plugins installed." else "Plugin runtime unavailable.");
        y += row_h;
    }
    for (mgr.plugins.items, 0..) |p, i| {
        const status = p.getStatus();
        c.igSetCursorScreenPos(w.v2(x0, y + (row_h - c.igGetTextLineHeight()) / 2));
        w.pushFont(ctx.font_mono, theme.font_mono);
        w.textSlice(p.name());
        w.popFont();
        // right-aligned actions
        const actions: []const []const u8 = switch (status) {
            .pending_permission => &.{ "deny", "allow" },
            .unloaded => &.{ "unload", "allow" },
            else => &.{ "unload", "reload" },
        };
        var actions_w: f32 = 0;
        for (actions) |label| actions_w += w.textSize(label).x + 26 * s;
        c.igSetCursorScreenPos(w.v2(x0 + 120 * s, y + (row_h - c.igGetTextLineHeight()) / 2));
        w.pushFont(ctx.font_ui, theme.font_small);
        c.igPushClipRect(w.v2(x0, y), w.v2(x1 - actions_w, y + row_h), true);
        var pb: [256]u8 = undefined;
        switch (status) {
            .pending_permission => w.textColored(theme.warn_yellow, w.fmtZ(&cb, "asks for: {s}", .{p.man.permissionText(&pb)})),
            .failed => w.textColored(theme.err_red, w.fmtZ(&cb, "failed: {s}", .{p.errorText()})),
            .unloaded => w.textColored(theme.text_muted, "disabled"),
            .loading => w.textColored(theme.text_muted, "loading…"),
            .ready => w.textColored(theme.text_muted, w.fmtZ(&cb, "{s} · {s}", .{ p.man.version, p.man.permissionText(&pb) })),
        }
        c.igPopClipRect();
        w.popFont();
        var bx = x1;
        for (actions, 0..) |label, k| {
            const bw = w.textSize(label).x + 20 * s;
            bx -= bw;
            c.igSetCursorScreenPos(w.v2(bx, y + 7 * s));
            if (w.outlineButton(w.fmtZ(&id_buf, "##plugin-{d}-{d}", .{ i, k }), label, s)) {
                const sub: []const u8 = if (std.mem.eql(u8, label, "allow")) "approve" else label;
                _ = ctx.engine.run(.gui, w.fmtZ(&cb, "plugin {s} {s}", .{ sub, p.name() }));
                return; // the list may have changed
            }
            bx -= 6 * s;
        }
        y += row_h;
        w.hline(x0, x1, y - 1, theme.border);
        // the plugin's panel widgets
        if (status == .ready and p.panel.items.len > 0) {
            y += 6 * s;
            for (p.panel.items, 0..) |*widget, k| {
                c.igSetCursorScreenPos(w.v2(x0 + 12 * s, y));
                switch (widget.*) {
                    .label => |t| {
                        c.igPushTextWrapPos(x1);
                        w.textSlice(t);
                        c.igPopTextWrapPos();
                        y = c.igGetItemRectMax().y + 6 * s;
                    },
                    .button => |b| {
                        if (w.outlineButton(w.fmtZ(&id_buf, "##pw-{d}-{d}", .{ i, k }), b.label, s)) mgr.panelEvent(p, b.id, 0);
                        y = c.igGetItemRectMax().y + 6 * s;
                    },
                    .slider => |*sl| {
                        w.pushFont(ctx.font_ui, theme.font_small);
                        w.textColored(theme.text_muted, sl.label);
                        w.popFont();
                        c.igSameLine(0, 8 * s);
                        c.igSetNextItemWidth(@min(220 * s, x1 - c.igGetCursorScreenPos().x));
                        _ = c.igSliderFloat(w.fmtZ(&id_buf, "##pw-{d}-{d}", .{ i, k }), &sl.value, sl.min, sl.max, "%.1f", c.ImGuiSliderFlags_AlwaysClamp);
                        if (c.igIsItemDeactivatedAfterEdit()) mgr.panelEvent(p, sl.id, sl.value);
                        y = c.igGetItemRectMax().y + 6 * s;
                    },
                    .table => |t| {
                        w.pushFont(ctx.font_mono, theme.font_mono);
                        var rows = std.mem.splitScalar(u8, t, '\n');
                        var ry = y;
                        while (rows.next()) |row| {
                            var cells = std.mem.splitScalar(u8, row, '\t');
                            var cx = x0 + 12 * s;
                            while (cells.next()) |cell| {
                                c.igSetCursorScreenPos(w.v2(cx, ry));
                                w.textSlice(cell);
                                cx += @max(w.textSize(cell).x + 16 * s, 120 * s);
                            }
                            ry += c.igGetTextLineHeight() + 3 * s;
                        }
                        w.popFont();
                        y = ry + 6 * s;
                    },
                }
            }
            w.hline(x0, x1, y - 1, theme.border);
        }
    }
    c.igSetCursorScreenPos(w.v2(x0, y + 12 * s));
    if (w.outlineButton("##plugin-reload-all", "rescan plugins folder", s)) _ = ctx.engine.run(.gui, "plugin rescan");
    c.igSameLine(0, 8 * s);
    if (w.outlineButton("##plugin-list", "list", s)) _ = ctx.engine.run(.gui, "plugin list");
    w.pushFont(ctx.font_ui, theme.font_small);
    c.igPushTextWrapPos(0);
    w.textColored(theme.text_muted, "Plugins run in a WASM sandbox and may only use the permissions they declare. Install one by copying its folder (plugin.toml + plugin.wasm) into ~/.config/zigmol/plugins/.");
    c.igPopTextWrapPos();
    w.popFont();
}

// ---------------------------------------------------------------- lower tabs

/// API key entry in the chat tab (instead of the setting screen): provider chips, masked key,
/// "remember" writes a 0600 credentials file next to setting.json; nothing goes to setting.json or the log.
fn drawChatLogin(ctx: *Context) void {
    const s = ctx.scale;
    const st = ctx.state;
    const chat = ctx.chat;
    const x0 = c.igGetCursorScreenPos().x;
    const x1 = x0 + c.igGetContentRegionAvail().x;
    const y0 = c.igGetCursorScreenPos().y;
    const box_h = 130 * s;
    w.rect(w.v2(x0, y0), w.v2(x1, y0 + box_h), theme.field_bg, 255, 8 * s);
    const pad = 12 * s;
    c.igSetCursorScreenPos(w.v2(x0 + pad, y0 + 10 * s));
    w.pushFont(ctx.font_ui, theme.font_small);
    w.textColored(theme.text_muted, "Log in");
    w.popFont();
    // provider chips + hint
    c.igSetCursorScreenPos(w.v2(x0 + pad, y0 + 30 * s));
    const provider = ctx.settings.getKey("agent.provider").?.choice;
    var cb: [128]u8 = undefined;
    const providers = [_]struct { key: []const u8, label: []const u8 }{ .{ .key = "claude-code", .label = "Claude subscription" }, .{ .key = "copilot", .label = "GitHub Copilot" }, .{ .key = "anthropic", .label = "Anthropic API key" }, .{ .key = "openai", .label = "OpenAI API key" } };
    for (providers, 0..) |p, i| {
        if (i > 0) c.igSameLine(0, 4 * s);
        if (w.chip(w.fmtZ(&cb, "##login-prov-{d}", .{i}), p.label, std.mem.eql(u8, provider, p.key), s)) {
            _ = ctx.engine.run(.gui, w.fmtZ(&cb, "setting agent.provider {s}", .{p.key}));
        }
    }
    if (chat.usesClaudeCode() or chat.usesCopilot()) {
        // OAuth logins: Claude Code's own login on a hidden pty / GitHub's device flow; zigmol never sees a secret
        const copilot = chat.usesCopilot();
        c.igSetCursorScreenPos(w.v2(x0 + pad, y0 + 62 * s));
        if (chat.loginInProgress()) {
            if (w.outlineButton("##login-cancel", "cancel", s)) chat.cancelLogin();
            c.igSameLine(0, 8 * s);
            if (copilot and chat.deviceCode().len > 0) {
                w.pushFont(ctx.font_mono, theme.font_ui);
                w.textColored(theme.white, "Code:");
                c.igSameLine(0, 6 * s);
                w.textColored(theme.accent, chat.deviceCode());
                w.popFont();
                c.igSameLine(0, 10 * s);
                if (w.outlineButton("##login-copy", "copy", s)) c.igSetClipboardText(w.fmtZ(&cb, "{s}", .{chat.deviceCode()}));
                c.igSameLine(0, 6 * s);
                if (w.outlineButton("##login-open", "open GitHub", s)) _ = @import("../agent/chat.zig").openBrowser(ctx.gpa, ctx.engine.io, chat.env, chat.deviceUri());
            } else if (!copilot and chat.claudeLoginWantsCode()) {
                w.pushFont(ctx.font_mono, theme.font_mono);
                c.igSetNextItemWidth(260 * s);
                c.igPushStyleColor_Vec4(c.ImGuiCol_FrameBg, theme.vec4(theme.panel_bg, 1));
                const enter = c.igInputTextWithHint("##login-code", "paste the code from the browser", &st.chat_key_buf, st.chat_key_buf.len, c.ImGuiInputTextFlags_EnterReturnsTrue, null, null);
                c.igPopStyleColor(1);
                w.popFont();
                c.igSameLine(0, 6 * s);
                if (w.outlineButton("##login-code-go", "send", s) or enter) {
                    chat.submitClaudeCode(std.mem.sliceTo(&st.chat_key_buf, 0));
                    @memset(&st.chat_key_buf, 0);
                }
            } else if (!copilot and chat.claudeLoginUrl().len > 0) {
                if (w.outlineButton("##login-open", "open browser again", s)) _ = @import("../agent/chat.zig").openBrowser(ctx.gpa, ctx.engine.io, chat.env, chat.claudeLoginUrl());
            }
        } else {
            if (w.outlineButton("##login-go", if (copilot) "log in with GitHub" else "log in with Claude", s)) {
                if (copilot) chat.startCopilotLogin() else chat.startClaudeLogin();
            }
            if (!copilot) {
                c.igSameLine(0, 8 * s);
                if (w.outlineButton("##login-check", "check", s)) chat.recheckClaude();
            }
        }
        c.igSetCursorScreenPos(w.v2(x0 + pad, y0 + 94 * s));
        w.pushFont(ctx.font_ui, theme.font_small);
        c.igPushTextWrapPos(x1 - pad - c.igGetWindowPos().x);
        const msg: []const u8 = if (copilot and chat.loginInProgress()) chat.device_message else chat.login_message;
        if (msg.len > 0) w.textColored(if (chat.key_state == .ok) theme.cmd_green else theme.text_dim, msg) else w.textColored(theme.text_dim, if (copilot) "GitHub's device login: a code is shown here and entered on github.com; needs a Copilot subscription on the account." else "Uses the Claude Code CLI with your claude.ai subscription; the browser opens for the login.");
        c.igPopTextWrapPos();
        w.popFont();
        c.igSetCursorScreenPos(w.v2(x0, y0 + box_h));
        c.igDummy(w.v2(0, 8 * s));
        return;
    }
    // key field + button
    const btn_w = w.textSize("Log in").x + 20 * s;
    c.igSetCursorScreenPos(w.v2(x0 + pad, y0 + 62 * s));
    w.pushFont(ctx.font_mono, theme.font_mono);
    c.igSetNextItemWidth(@max(80 * s, x1 - x0 - 2 * pad - btn_w - 8 * s));
    c.igPushStyleColor_Vec4(c.ImGuiCol_FrameBg, theme.vec4(theme.panel_bg, 1));
    const enter = c.igInputTextWithHint("##login-key", "sk-… (API key)", &st.chat_key_buf, st.chat_key_buf.len, c.ImGuiInputTextFlags_Password | c.ImGuiInputTextFlags_EnterReturnsTrue, null, null);
    c.igPopStyleColor(1);
    w.popFont();
    c.igSetCursorScreenPos(w.v2(x1 - pad - btn_w, y0 + 61 * s));
    const do_login = w.outlineButton("##login-go", "log in", s) or enter;
    // remember + message
    c.igSetCursorScreenPos(w.v2(x0 + pad, y0 + 94 * s));
    if (w.chip("##login-remember", "remember on this computer", st.chat_remember, s)) st.chat_remember = !st.chat_remember;
    c.igSameLine(0, 10 * s);
    w.pushFont(ctx.font_ui, theme.font_small);
    c.igPushTextWrapPos(x1 - pad - c.igGetWindowPos().x);
    if (chat.login_message.len > 0) w.textColored(if (chat.key_state == .ok) theme.cmd_green else theme.err_red, chat.login_message) else w.textColored(theme.text_dim, if (st.chat_remember) "Stored only in zigmol's credentials file, never in setting.json or the log. The ANTHROPIC_API_KEY / OPENAI_API_KEY variables also work." else "Kept in memory until zigmol exits. The ANTHROPIC_API_KEY / OPENAI_API_KEY variables also work.");
    c.igPopTextWrapPos();
    w.popFont();
    c.igSetCursorScreenPos(w.v2(x0, y0 + box_h));
    c.igDummy(w.v2(0, 8 * s));
    if (do_login) {
        const key = std.mem.trim(u8, std.mem.sliceTo(&st.chat_key_buf, 0), " \t");
        if (key.len > 0) {
            chat.login(key, st.chat_remember);
            @memset(&st.chat_key_buf, 0);
            if (chat.key_state == .ok) st.chat_show_login = false;
        }
    }
}

fn drawChatTab(ctx: *Context) void {
    const s = ctx.scale;
    const chat = ctx.chat;
    // header: provider/model, key state, actions
    w.pushFont(ctx.font_ui, theme.font_small);
    const key_text: []const u8 = if (chat.usesClaudeCode() or chat.usesCopilot()) switch (chat.key_state) {
        .ok => "logged in",
        .missing => "not logged in",
        .unknown => "checking login…",
    } else switch (chat.key_state) {
        .ok => "key ok",
        .missing => "no API key",
        .unknown => "key not checked",
    };
    var hb: [160]u8 = undefined;
    w.textColored(theme.text_muted, w.fmtZ(&hb, "{s} · {s}", .{ chat.labelText(), key_text }));
    w.popFont();
    const btn_y = c.igGetItemRectMin().y - 4 * s;
    var bx = c.igGetWindowPos().x + c.igGetWindowWidth() - 12 * s;
    const st = ctx.state;
    if (chat.isBusy()) {
        bx -= w.textSize("stop").x + 20 * s;
        c.igSetCursorScreenPos(w.v2(bx, btn_y));
        if (w.outlineButton("##chat-stop", "stop", s)) chat.cancel();
    } else {
        bx -= w.textSize("clear").x + 20 * s;
        c.igSetCursorScreenPos(w.v2(bx, btn_y));
        if (w.outlineButton("##chat-clear", "clear", s)) chat.clear();
        if (ctx.engine.canUndo()) {
            bx -= w.textSize("undo turn").x + 20 * s + 6 * s;
            c.igSetCursorScreenPos(w.v2(bx, btn_y));
            if (w.outlineButton("##chat-undo", "undo turn", s)) _ = ctx.engine.run(.gui, "undo");
        }
        const login_label: []const u8 = if (chat.key_state == .ok) "log out" else "log in";
        bx -= w.textSize(login_label).x + 20 * s + 6 * s;
        c.igSetCursorScreenPos(w.v2(bx, btn_y));
        if (w.outlineButton("##chat-login", login_label, s)) {
            if (chat.key_state == .ok) chat.logout() else st.chat_show_login = !st.chat_show_login;
        }
    }
    c.igDummy(w.v2(0, 6 * s));
    if (chat.key_state != .ok or st.chat_show_login) drawChatLogin(ctx);

    // transcript (read under the chat mutex; the worker appends while streaming)
    chat.mutex.lockUncancelable(chat.io);
    defer chat.mutex.unlock(chat.io);
    if (chat.entries.items.len == 0) {
        w.pushFont(ctx.font_ui, theme.font_small);
        c.igPushTextWrapPos(0);
        w.textColored(theme.text_muted, "Ask in plain language, e.g. \"show the residues around the ligand as sticks\". The agent runs zigmol commands through tools; they are listed here and can be undone as one turn.");
        c.igPopTextWrapPos();
        w.popFont();
        return;
    }
    c.igPushTextWrapPos(0);
    for (chat.entries.items) |e| {
        switch (e.role) {
            .user => {
                w.pushFont(ctx.font_ui, theme.font_ui);
                w.textColored(theme.text_dim, "you");
                w.textSlice(e.text.items);
                w.popFont();
                c.igDummy(w.v2(0, 4 * s));
            },
            .assistant => {
                w.pushFont(ctx.font_ui, theme.font_ui);
                w.textColored(theme.accent, "agent");
                w.textSlice(if (e.text.items.len > 0) e.text.items else "…");
                w.popFont();
                c.igDummy(w.v2(0, 4 * s));
            },
            .tool => {
                w.pushFont(ctx.font_mono, theme.font_mono);
                w.textColored(theme.cmd_green, e.text.items);
                w.popFont();
            },
            .status => {
                w.pushFont(ctx.font_mono, theme.font_small);
                w.textColored(theme.text_muted, e.text.items);
                w.popFont();
            },
            .err => {
                w.pushFont(ctx.font_mono, theme.font_small);
                w.textColored(theme.err_red, e.text.items);
                w.popFont();
            },
        }
    }
    c.igPopTextWrapPos();
    if (chat.isBusy()) {
        w.pushFont(ctx.font_ui, theme.font_small);
        w.textColored(theme.text_dim, "thinking…");
        w.popFont();
    }
    if (c.igGetScrollY() >= c.igGetScrollMaxY() - 40 * s) c.igSetScrollHereY(1.0);
}

fn drawCommandTab(ctx: *Context) void {
    const s = ctx.scale;
    w.pushFont(ctx.font_mono, theme.font_mono);
    c.igPushTextWrapPos(0);
    for (ctx.engine.transcript.items) |line| {
        switch (line.kind) {
            .input => {
                w.textColored(theme.text_dim, "> ");
                c.igSameLine(0, 0);
                w.textSlice(line.text);
            },
            .output => w.textColored(theme.cmd_green, line.text),
            .err => w.textColored(theme.err_red, line.text),
        }
    }
    c.igPopTextWrapPos();
    w.popFont();
    if (c.igGetScrollY() >= c.igGetScrollMaxY() - 1) c.igSetScrollHereY(1.0);
    c.igDummy(w.v2(0, 10 * s));
    w.pushFont(ctx.font_ui, theme.font_small);
    w.textColored(theme.text_muted, "Tab: complete   Up/Down: history   help <command>: syntax   ; separates commands");
    w.popFont();
}

fn drawTerminalTab(ctx: *Context) void {
    const s = ctx.scale;
    const st = ctx.state;
    const term = ctx.terminal orelse {
        w.pushFont(ctx.font_ui, theme.font_small);
        w.textColored(theme.text_muted, "Starting the shell…");
        w.popFont();
        return;
    };
    w.pushFont(ctx.font_mono, theme.font_mono);
    defer w.popFont();
    const cw = w.textSize("M").x;
    const lh = c.igGetTextLineHeight() + 2 * s;
    const avail = c.igGetContentRegionAvail();
    const cols: usize = @intFromFloat(@max(2, @floor(avail.x / cw)));
    const rows: usize = @intFromFloat(@max(1, @floor(avail.y / lh)));
    term.resize(cols, rows) catch {};
    const origin = c.igGetCursorScreenPos();
    const size = w.v2(@as(f32, @floatFromInt(cols)) * cw, @as(f32, @floatFromInt(rows)) * lh);
    _ = c.igInvisibleButton("##terminal", size, 0);
    const hovered = c.igIsItemHovered(0);
    if (c.igIsItemActivated() or (hovered and c.igIsMouseClicked_Bool(0, false))) st.terminal_focus = true;
    if (c.igIsMouseClicked_Bool(0, false) and !hovered) st.terminal_focus = false;
    const dl = c.igGetWindowDrawList();
    const vt = &term.vt;

    // ---- mouse: wheel scrolls history, drag selects
    if (hovered) {
        const wheel = io_shim.zm_io_mouse_wheel();
        if (wheel != 0) term.scroll(@intFromFloat(wheel * 3));
        const mp = io_shim.mousePos();
        const cx: usize = @intFromFloat(@max(0, @floor((mp.x - origin.x) / cw)));
        const cy: usize = @intFromFloat(@max(0, @floor((mp.y - origin.y) / lh)));
        const hy = term.topRow() + @min(cy, rows - 1);
        const hx = @min(cx, cols);
        if (c.igIsMouseClicked_Bool(0, false)) {
            term.selection = .{ .y0 = hy, .x0 = hx, .y1 = hy, .x1 = hx };
            st.terminal_drag = true;
        }
        if (st.terminal_drag and c.igIsMouseDown_Nil(0)) {
            if (term.selection) |*sel| {
                sel.y1 = hy;
                sel.x1 = hx;
            }
        }
    }
    if (!c.igIsMouseDown_Nil(0)) st.terminal_drag = false;

    // ---- keyboard (only when focused): characters, special keys, ctrl combos
    if (st.terminal_focus) {
        c.igSetNextFrameWantCaptureKeyboard(true);
        const ctrl = io_shim.zm_io_key_ctrl();
        const shift = io_shim.zm_io_key_shift();
        const alt = io_shim.zm_io_key_alt();
        if (!term.running() and c.igIsKeyPressed_Bool(c.ImGuiKey_Enter, false)) {
            ctx.restart_terminal = true;
        } else {
            var chars: [64]c_uint = undefined;
            const n = io_shim.zm_io_take_chars(&chars, chars.len);
            if (!ctrl) for (chars[0..@intCast(n)]) |cp| term.typeChar(@intCast(cp));
            const keys = [_]struct { key: c_uint, k: Terminal.Key }{
                .{ .key = c.ImGuiKey_Enter, .k = .enter },         .{ .key = c.ImGuiKey_KeypadEnter, .k = .enter },
                .{ .key = c.ImGuiKey_Backspace, .k = .backspace }, .{ .key = c.ImGuiKey_Tab, .k = .tab },
                .{ .key = c.ImGuiKey_Escape, .k = .escape },       .{ .key = c.ImGuiKey_UpArrow, .k = .up },
                .{ .key = c.ImGuiKey_DownArrow, .k = .down },      .{ .key = c.ImGuiKey_LeftArrow, .k = .left },
                .{ .key = c.ImGuiKey_RightArrow, .k = .right },    .{ .key = c.ImGuiKey_Home, .k = .home },
                .{ .key = c.ImGuiKey_End, .k = .end },             .{ .key = c.ImGuiKey_PageUp, .k = .page_up },
                .{ .key = c.ImGuiKey_PageDown, .k = .page_down },  .{ .key = c.ImGuiKey_Insert, .k = .insert },
                .{ .key = c.ImGuiKey_Delete, .k = .delete },       .{ .key = c.ImGuiKey_F1, .k = .f1 },
                .{ .key = c.ImGuiKey_F2, .k = .f2 },               .{ .key = c.ImGuiKey_F3, .k = .f3 },
                .{ .key = c.ImGuiKey_F4, .k = .f4 },               .{ .key = c.ImGuiKey_F5, .k = .f5 },
                .{ .key = c.ImGuiKey_F6, .k = .f6 },               .{ .key = c.ImGuiKey_F7, .k = .f7 },
                .{ .key = c.ImGuiKey_F8, .k = .f8 },               .{ .key = c.ImGuiKey_F9, .k = .f9 },
                .{ .key = c.ImGuiKey_F10, .k = .f10 },             .{ .key = c.ImGuiKey_F11, .k = .f11 },
                .{ .key = c.ImGuiKey_F12, .k = .f12 },
            };
            for (keys) |e| if (c.igIsKeyPressed_Bool(e.key, true)) {
                if (shift and (e.k == .page_up or e.k == .page_down)) {
                    term.scroll(if (e.k == .page_up) @intCast(rows) else -@as(i32, @intCast(rows)));
                } else term.pressKey(e.k, shift, ctrl, alt);
            };
            if (ctrl) {
                // Ctrl+Shift+C / V: copy & paste; other Ctrl+letter: control codes
                if (shift and c.igIsKeyPressed_Bool(c.ImGuiKey_C, false)) {
                    if (term.selectedText(ctx.gpa) catch null) |text| {
                        defer ctx.gpa.free(text);
                        var zb: [4096]u8 = undefined;
                        c.igSetClipboardText(w.fmtZ(&zb, "{s}", .{text[0..@min(text.len, zb.len - 1)]}));
                    }
                } else if (shift and c.igIsKeyPressed_Bool(c.ImGuiKey_V, false)) {
                    const clip = c.igGetClipboardText();
                    if (clip != null) term.paste(std.mem.span(clip));
                } else {
                    var k: c_uint = c.ImGuiKey_A;
                    while (k <= c.ImGuiKey_Z) : (k += 1) {
                        if (c.igIsKeyPressed_Bool(k, true)) term.ctrlKey(@intCast('a' + (k - c.ImGuiKey_A)));
                    }
                    if (c.igIsKeyPressed_Bool(c.ImGuiKey_LeftBracket, true)) term.ctrlKey('[');
                    if (c.igIsKeyPressed_Bool(c.ImGuiKey_Backslash, true)) term.ctrlKey('\\');
                    if (c.igIsKeyPressed_Bool(c.ImGuiKey_RightBracket, true)) term.ctrlKey(']');
                    if (c.igIsKeyPressed_Bool(c.ImGuiKey_Space, true)) term.ctrlKey(' ');
                }
            }
        }
    }

    // ---- draw the grid
    const default_fg = theme.col32(theme.text, 255);
    const sel = term.selection;
    for (0..rows) |y| {
        const hist_y = term.topRow() + y;
        const line = term.visibleRow(y);
        const py = origin.y + @as(f32, @floatFromInt(y)) * lh;
        var x: usize = 0;
        while (x < cols and x < line.len) {
            // run of cells with identical style
            const cell = line[x];
            var end = x + 1;
            while (end < cols and end < line.len and sameStyle(line[end], cell)) end += 1;
            const px = origin.x + @as(f32, @floatFromInt(x)) * cw;
            const px1 = origin.x + @as(f32, @floatFromInt(end)) * cw;
            var fg = if (cell.fg.set != 0) colorOf(cell.fg) else default_fg;
            var bg: ?c.ImU32 = if (cell.bg.set != 0) colorOf(cell.bg) else null;
            if (cell.attrs.inverse) {
                const tmp = fg;
                fg = bg orelse theme.col32(theme.panel_bg, 255);
                bg = tmp;
            }
            if (cell.attrs.dim) fg = dimColor(fg);
            if (cell.attrs.bold and cell.fg.set == 0) fg = theme.col32(theme.white, 255);
            if (bg) |b| c.ImDrawList_AddRectFilled(dl, w.v2(px, py), w.v2(px1, py + lh), b, 0, 0);
            // text (skip pure spaces)
            var tb: [1024]u8 = undefined;
            var tn: usize = 0;
            var any = false;
            for (line[x..end]) |cl| {
                var ub: [4]u8 = undefined;
                const un = std.unicode.utf8Encode(cl.ch, &ub) catch 1;
                if (tn + un > tb.len) break;
                @memcpy(tb[tn .. tn + un], ub[0..un]);
                tn += un;
                if (cl.ch != ' ') any = true;
            }
            if (any) c.ImDrawList_AddText_Vec2(dl, w.v2(px, py + s), fg, &tb, @as([*]const u8, &tb) + tn);
            if (cell.attrs.underline) c.ImDrawList_AddLine(dl, w.v2(px, py + lh - 2 * s), w.v2(px1, py + lh - 2 * s), fg, 1, 0);
            x = end;
        }
        // selection highlight
        if (sel) |sl| {
            var y0 = sl.y0;
            var x0 = sl.x0;
            var y1 = sl.y1;
            var x1 = sl.x1;
            if (y1 < y0 or (y1 == y0 and x1 < x0)) {
                std.mem.swap(usize, &y0, &y1);
                std.mem.swap(usize, &x0, &x1);
            }
            if (hist_y >= y0 and hist_y <= y1 and !(y0 == y1 and x0 == x1)) {
                const sx0: usize = if (hist_y == y0) x0 else 0;
                const sx1: usize = if (hist_y == y1) x1 else cols;
                if (sx1 > sx0) c.ImDrawList_AddRectFilled(dl, w.v2(origin.x + @as(f32, @floatFromInt(sx0)) * cw, py), w.v2(origin.x + @as(f32, @floatFromInt(sx1)) * cw, py + lh), theme.col32(theme.accent, 70), 0, 0);
            }
        }
    }
    // cursor
    if (vt.cursor_visible and term.scroll_offset == 0 and term.running()) {
        const cur = vt.cursor();
        const px = origin.x + @as(f32, @floatFromInt(cur.x)) * cw;
        const py = origin.y + @as(f32, @floatFromInt(cur.y)) * lh;
        if (st.terminal_focus) {
            c.ImDrawList_AddRectFilled(dl, w.v2(px, py), w.v2(px + cw, py + lh), theme.col32(theme.text, 200), 0, 0);
            const under = vt.row(cur.y)[cur.x];
            if (under.ch != ' ') {
                var ub: [4]u8 = undefined;
                const un = std.unicode.utf8Encode(under.ch, &ub) catch 1;
                c.ImDrawList_AddText_Vec2(dl, w.v2(px, py + s), theme.col32(theme.panel_bg, 255), &ub, @as([*]const u8, &ub) + un);
            }
        } else {
            c.ImDrawList_AddRect(dl, w.v2(px, py), w.v2(px + cw, py + lh), theme.col32(theme.text, 160), 0, 1, 0);
        }
    }
    if (term.scroll_offset > 0) {
        var sb: [48]u8 = undefined;
        const text = w.fmtZ(&sb, "[{d} rows back]", .{term.scroll_offset});
        const ts = w.textSize(text);
        c.ImDrawList_AddRectFilled(dl, w.v2(origin.x + size.x - ts.x - 12 * s, origin.y), w.v2(origin.x + size.x, origin.y + ts.y + 4 * s), theme.col32(theme.field_bg, 230), 4 * s, 0);
        c.ImDrawList_AddText_Vec2(dl, w.v2(origin.x + size.x - ts.x - 6 * s, origin.y + 2 * s), theme.col32(theme.text_muted, 255), text.ptr, text.ptr + text.len);
    }
}

fn sameStyle(a: vt_mod.Cell, b: vt_mod.Cell) bool {
    return @as(u32, @bitCast(a.fg)) == @as(u32, @bitCast(b.fg)) and @as(u32, @bitCast(a.bg)) == @as(u32, @bitCast(b.bg)) and @as(u8, @bitCast(a.attrs)) == @as(u8, @bitCast(b.attrs));
}

fn colorOf(col: vt_mod.Color) c.ImU32 {
    return theme.col32(.{ .r = col.r, .g = col.g, .b = col.b }, 255);
}

fn dimColor(col: c.ImU32) c.ImU32 {
    const r = (col & 0xff) * 2 / 3;
    const g = ((col >> 8) & 0xff) * 2 / 3;
    const b = ((col >> 16) & 0xff) * 2 / 3;
    return (col & 0xff000000) | (b << 16) | (g << 8) | r;
}

fn drawLogTab(ctx: *Context) void {
    const filter = std.mem.sliceTo(&ctx.state.log_filter, 0);
    w.pushFont(ctx.font_mono, theme.font_small);
    c.igPushTextWrapPos(0);
    for (ctx.log.lines.items) |line| {
        if (filter.len > 0 and !containsIgnoreCase(line.text, filter) and !containsIgnoreCase(line.source.tag(), filter)) continue;
        const col = switch (line.source) {
            .warn => theme.warn_yellow,
            .err => theme.err_red,
            .gui, .cmd, .chat, .plugin => theme.cmd_green,
            else => theme.text_dim,
        };
        w.textColored(col, line.source.tag());
        c.igSameLine(0, 0);
        w.textSlice(" ");
        c.igSameLine(0, 0);
        w.textSlice(line.text);
    }
    c.igPopTextWrapPos();
    w.popFont();
    if (c.igGetScrollY() >= c.igGetScrollMaxY() - 1) c.igSetScrollHereY(1.0);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

// ---------------------------------------------------------------- input line

/// InputText callback: history (Up/Down) and completion (Tab) for the command tab.
fn inputCallback(user: ?*anyopaque, event_flag: c_int, event_key: c_int, data: ?*anyopaque) callconv(.c) c_int {
    const ctx: *Context = @ptrCast(@alignCast(user));
    const st = ctx.state;
    const eng = ctx.engine;
    if (event_flag == c.ImGuiInputTextFlags_CallbackHistory) {
        const n = eng.history.items.len;
        if (n == 0) return 0;
        if (event_key == c.ImGuiKey_UpArrow) {
            st.history_pos = if (st.history_pos) |p| @min(p + 1, n) else 1;
        } else if (event_key == c.ImGuiKey_DownArrow) {
            if (st.history_pos) |p| st.history_pos = if (p <= 1) null else p - 1;
        }
        if (st.history_pos) |p| {
            const text = eng.history.items[n - p];
            io_shim.zm_itcd_replace(data, text.ptr, @intCast(text.len));
        } else {
            io_shim.zm_itcd_replace(data, "", 0);
        }
    } else if (event_flag == c.ImGuiInputTextFlags_CallbackCompletion) {
        const line = io_shim.inputBuf(data);
        var cands: [64][]const u8 = undefined;
        const comp = eng.registry.complete(line, &cands);
        if (comp.items.len == 0) return 0;
        // longest common prefix of the candidates
        var common = comp.items[0];
        for (comp.items[1..]) |cand| {
            var k: usize = 0;
            while (k < common.len and k < cand.len and common[k] == cand[k]) k += 1;
            common = common[0..k];
        }
        var buf: [1024]u8 = undefined;
        const head = line[0 .. line.len - comp.partial.len];
        const suffix: []const u8 = if (comp.items.len == 1) " " else "";
        const new_line = std.fmt.bufPrint(&buf, "{s}{s}{s}", .{ head, common, suffix }) catch return 0;
        io_shim.zm_itcd_replace(data, new_line.ptr, @intCast(new_line.len));
        if (comp.items.len > 1) {
            var lb: [512]u8 = undefined;
            var wr: std.Io.Writer = .fixed(&lb);
            for (comp.items, 0..) |cand, i| {
                if (i > 0) wr.writeAll("  ") catch break;
                wr.writeAll(cand) catch break;
            }
            eng.note(wr.buffered());
        }
    }
    return 0;
}

fn drawInput(ctx: *Context, p0: w.Vec2, p1: w.Vec2) void {
    const s = ctx.scale;
    const st = ctx.state;
    // rounded field box
    w.rect(p0, p1, theme.field_bg, 255, 8 * s);
    c.ImDrawList_AddRect(c.igGetWindowDrawList(), p0, p1, theme.col32(theme.field_border, 255), 8 * s, 1, 0);

    const prompt: []const u8 = if (st.lower_tab == .chat) "\xE2\x80\xBA" else ">";
    const hint: [:0]const u8 = switch (st.lower_tab) {
        .chat => "Ask or instruct claude agent (M4)",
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
    if (st.focus_input) {
        c.igSetKeyboardFocusHere(0);
        st.focus_input = false;
    }
    w.pushFont(ctx.font_mono, theme.font_mono);
    var submitted = false;
    if (st.lower_tab == .log) {
        _ = c.igInputTextWithHint("##logfilter", hint.ptr, &st.log_filter, st.log_filter.len, 0, null, null);
    } else {
        const flags: c_int = c.ImGuiInputTextFlags_EnterReturnsTrue | c.ImGuiInputTextFlags_CallbackHistory | c.ImGuiInputTextFlags_CallbackCompletion;
        submitted = io_shim.zm_input_text("##input", hint.ptr, &st.input, st.input.len, flags, inputCallback, ctx);
    }
    w.popFont();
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
        .command => _ = ctx.engine.run(.cmd, trimmed),
        .chat => {
            var aw: std.Io.Writer.Allocating = .init(ctx.gpa);
            defer aw.deinit();
            ctx.engine.help(&aw.writer, null) catch {};
            ctx.chat.send(trimmed, aw.written()) catch |e| log.err("chat: {s}", .{@errorName(e)});
        },
        .log, .terminal => {},
    }
    st.history_pos = null;
    @memset(&st.input, 0);
}

// ---------------------------------------------------------------- footer

fn drawFooter(ctx: *Context, p0: w.Vec2, p1: w.Vec2) void {
    const s = ctx.scale;
    const scene = ctx.scene;
    w.rect(p0, p1, theme.panel_bg, 255, 0);
    w.hline(p0.x, p1.x, p0.y, theme.border);
    w.pushFont(ctx.font_ui, theme.font_small);
    defer w.popFont();
    const ty = p0.y + ((p1.y - p0.y) - c.igGetTextLineHeight()) / 2;
    var x = p0.x + 12 * s;
    var buf: [256]u8 = undefined;
    var cb: [32]u8 = undefined;
    var rb: [32]u8 = undefined;
    var chains: usize = 0;
    var residues: usize = 0;
    for (scene.models.items) |m| {
        chains += m.chains.len;
        residues += m.residues.len;
    }
    const items = [_][]const u8{
        if (scene.models.items.len == 1) w.fmtZ(&buf, "#1 {s}", .{scene.models.items[0].name}) else if (scene.models.items.len > 1) w.fmtZ(&buf, "{d} models", .{scene.models.items.len}) else "no model",
        w.fmtZ(&cb, "{d} chains", .{chains}),
        w.fmtZ(&rb, "{d} residues", .{residues}),
    };
    for (items) |it| {
        c.igSetCursorScreenPos(w.v2(x, ty));
        w.textColored(theme.text_muted, it);
        x = c.igGetItemRectMax().x + 16 * s;
    }
    var sb: [32]u8 = undefined;
    c.igSetCursorScreenPos(w.v2(x, ty));
    w.textColored(theme.text_muted, w.fmtZ(&sb, "sel {d}", .{scene.selectedCount()}));
    x = c.igGetItemRectMax().x + 16 * s;
    if (ctx.engine.canUndo()) {
        var ub: [32]u8 = undefined;
        c.igSetCursorScreenPos(w.v2(x, ty));
        w.textColored(theme.text_dim, w.fmtZ(&ub, "undo {d}", .{ctx.engine.undo_stack.items.len}));
    }

    // right side: agent / MCP / backend
    var rx = p1.x - 12 * s;
    var mcp_buf: [32]u8 = undefined;
    const mcp_text: []const u8 = if (ctx.mcp_connections) |n| (if (n > 0) w.fmtZ(&mcp_buf, "MCP on ({d})", .{n}) else "MCP on") else "MCP off";
    const right = [_]struct { text: []const u8, dot: ?theme.Rgb }{
        .{ .text = ctx.backend_name, .dot = null },
        .{ .text = mcp_text, .dot = if (ctx.mcp_connections) |n| (if (n > 0) theme.ok_green else theme.text_muted) else theme.text_dim },
        .{ .text = ctx.chat.labelText(), .dot = switch (ctx.chat.key_state) {
            .ok => theme.ok_green,
            .missing => theme.err_red,
            .unknown => theme.text_muted,
        } },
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
