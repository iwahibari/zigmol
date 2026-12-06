//! Main screen layout following docs/mock (Zed-like docks): a 22 px header with the
//! menus, a left dock whose icon bar switches between view / sequence / terminal /
//! log / analysis / plugin, the center with one tab per open model above the 3D
//! view, a right dock with the chat thread and its composer, and a 22 px status bar.
//!
//! The layout never changes scene state directly: every control turns into a
//! command string that goes through the engine (and therefore into the log).
const std = @import("std");
const c = @import("c");
const theme = @import("theme.zig");
const theme_file = @import("theme_file.zig");
const w = @import("widgets.zig");
const log = @import("../log.zig");
const build_options = @import("build_options");
const io_shim = @import("io_shim.zig");
const Engine = @import("../cmd/engine.zig").Engine;
const AnalysisKind = @import("../cmd/engine.zig").AnalysisKind;
const Scene = @import("../core/scene.zig").Scene;
const structure = @import("../core/structure.zig");
const Settings = @import("../platform/settings.zig").Settings;
const Chat = @import("../agent/chat.zig").Chat;
const PluginManager = @import("../plugin/manager.zig").Manager;
const Terminal = @import("../terminal/terminal.zig").Terminal;
const FileDialog = @import("file_dialog.zig").FileDialog;
const TrajectoryDialog = @import("trajectory_dialog.zig").TrajectoryDialog;
const vt_mod = @import("../terminal/vt.zig");
const Picker = @import("color_picker.zig").Picker;
const color_mod = @import("../cmd/color.zig");
const SettingsWindow = @import("settings_window.zig").SettingsWindow;
const ThemeEditor = @import("theme_editor.zig").ThemeEditor;
const sequence = @import("sequence.zig");
const math = @import("../render/math.zig");

/// Left dock panels (the icon bar, in this order).
pub const Panel = enum { view, sequence, command, terminal, analysis, plugin };

pub const panel_labels = [_][]const u8{ "view", "sequence", "command", "terminal", "analysis", "plugin" };

/// How the view panel's Atom row shows atoms (its options menu picks one).
pub const AtomStyle = enum { sticks, spheres, ballstick, lines };
const atom_style_labels = [_][]const u8{ "sticks", "spheres", "ball & stick", "lines" };
pub const LabelMode = enum { residues, atoms };
const panel_icons = [_]w.Icon{ .eye, .sequence, .prompt, .terminal, .chart_doc, .puzzle };

/// Persistent UI state (owned by the app).
pub const State = struct {
    left_w: f32 = theme.left_default_w,
    right_w: f32 = theme.right_default_w,
    left_open: bool = true,
    right_open: bool = true,
    panel: Panel = .view,
    input: [1024]u8 = @splat(0),
    chat_input: [1024]u8 = @splat(0),
    log_filter: [128]u8 = @splat(0),
    /// Sequence panel search pattern (one-letter codes, X = any).
    seq_search: [64]u8 = @splat(0),
    show_demo: bool = false,
    picker: Picker = .{},
    /// The view panel: the specifier and background fields, the atom style and label mode the
    /// Atom / Labels rows show with, and the row whose options menu (⋯) is open.
    spec_input: [128]u8 = @splat(0),
    bg_hex: [16]u8 = @splat(0),
    atom_style: AtomStyle = .sticks,
    label_mode: LabelMode = .residues,
    repr_menu: ?usize = null,
    repr_menu_open: bool = false,
    repr_menu_pos: w.Vec2 = .{ .x = 0, .y = 0 },
    /// Options menu (⋯) of the Effects rows: which effect, test hook, where it opens.
    fx_menu: ?usize = null,
    fx_menu_open: bool = false,
    fx_menu_pos: w.Vec2 = .{ .x = 0, .y = 0 },
    /// Test hook: open the Atom row's color picker on the next frame.
    repr_picker_open: bool = false,
    settings_win: SettingsWindow = .{},
    /// The setting page as a center tab (exists / is the active tab).
    settings_tab: bool = false,
    settings_active: bool = false,
    /// The theme editor as a center tab (Setting > theme > +).
    theme_editor: ThemeEditor = .{},
    theme_tab: bool = false,
    theme_active: bool = false,
    /// Analysis page shown in the center (index into engine.s.pages).
    analysis_active: ?usize = null,
    /// Right-clicked model tab (its menu: open here / rename / reload) and the rename box.
    tab_menu: ?usize = null,
    tab_menu_open: bool = false,
    tab_menu_pos: w.Vec2 = .{ .x = 0, .y = 0 },
    tab_rename: ?usize = null,
    tab_rename_buf: [80]u8 = @splat(0),
    tab_rename_focus: bool = false,
    /// Put the keyboard focus back into the chat field on the next frame (after sending).
    chat_refocus: bool = false,
    file_dialog: FileDialog = .{},
    /// File > Open trajectory…: topology + trajectory form (src/ui/trajectory_dialog.zig).
    traj_dialog: TrajectoryDialog = .{},
    /// Chat login box: typed key / code and the "remember" choice.
    chat_key_buf: [256]u8 = @splat(0),
    chat_remember: bool = true,
    chat_show_login: bool = false,
    /// Model menu above the composer: open it next frame (test hook) and the typed custom id.
    chat_model_menu: bool = false,
    chat_model_buf: [64]u8 = @splat(0),
    seq: sequence.State = .{},
    /// Command history navigation (index from the end; null = editing a new line).
    history_pos: ?usize = null,
    /// Request keyboard focus on the command input (status bar) next frame.
    focus_input: bool = false,
    /// Keyboard goes to the terminal (set by clicking it).
    terminal_focus: bool = false,
    /// Mouse selection in progress in the terminal.
    terminal_drag: bool = false,
    /// Edge-resize drag in progress (edge bits), for the undecorated window.
    resize_edges: u4 = 0,
    /// Header drag in progress (moves the window).
    title_drag: bool = false,
    /// Dock splitter drag: pane width and mouse x when it started (the width follows the mouse).
    split_drag: ?struct { side: enum { left, right }, start_w: f32, start_x: f32 } = null,

    /// True when the shell grid is on screen (the app starts the shell the first time).
    pub fn terminalShown(st: *const State) bool {
        return st.left_open and st.panel == .terminal;
    }

    /// `--ui <name>` test hook: view|view-menu|view-fx|view-color|sequence|command|terminal|analysis|plugin|chat|chat-model|docks-closed|settings|open|open-native|open-traj
    /// ("log" is an alias of command).
    pub fn selectUi(st: *State, name: []const u8) bool {
        if (std.mem.eql(u8, name, "docks-closed")) {
            st.left_open = false;
            st.right_open = false;
            return true;
        }
        if (std.mem.eql(u8, name, "chat")) {
            st.right_open = true;
            return true;
        }
        if (std.mem.eql(u8, name, "tab-menu")) {
            st.tab_menu = 0;
            st.tab_menu_open = true;
            return true;
        }
        if (std.mem.eql(u8, name, "view-menu")) {
            st.left_open = true;
            st.panel = .view;
            st.repr_menu = 0;
            st.repr_menu_open = true;
            return true;
        }
        if (std.mem.eql(u8, name, "view-fx")) {
            st.left_open = true;
            st.panel = .view;
            st.fx_menu = 0;
            st.fx_menu_open = true;
            return true;
        }
        if (std.mem.eql(u8, name, "view-color")) {
            st.left_open = true;
            st.panel = .view;
            st.repr_picker_open = true;
            return true;
        }
        if (std.mem.eql(u8, name, "tab-rename")) {
            st.tab_rename = 0;
            st.tab_rename_focus = true;
            @memset(&st.tab_rename_buf, 0);
            return true;
        }
        if (std.mem.eql(u8, name, "chat-model")) {
            st.right_open = true;
            st.chat_model_menu = true;
            return true;
        }
        if (std.mem.eql(u8, name, "settings")) {
            st.settings_tab = true;
            st.settings_active = true;
            return true;
        }
        if (std.mem.eql(u8, name, "theme")) {
            st.theme_tab = true;
            st.theme_active = true;
            st.theme_editor.open();
            return true;
        }
        const alias = if (std.mem.eql(u8, name, "log")) "command" else name;
        if (std.meta.stringToEnum(Panel, alias)) |p| {
            st.left_open = true;
            st.panel = p;
            if (p == .command) st.focus_input = true;
            return true;
        }
        return false;
    }
};

/// Per-frame inputs from the app.
pub const Context = struct {
    gpa: std.mem.Allocator,
    /// Process environment (opening links in the browser; ZIGMOL_NO_BROWSER in tests).
    environ: *const std.process.Environ.Map,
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
    rss_kb: ?u64,
    chat: *Chat,
    plugins: *PluginManager,
    /// The terminal panel's shell (null until first shown).
    terminal: ?*Terminal = null,
    /// Output: the user pressed Enter on an exited shell.
    restart_terminal: bool = false,
    /// Output: a command line to type into the terminal (static text).
    terminal_input: ?[]const u8 = null,
    /// Input: the OS title bar is shown (then the header draws no window controls).
    decorated: bool = false,
    maximized: bool = false,
    /// Output: window control pressed in the header.
    window_cmd: enum { none, iconify, maximize, close } = .none,
    /// Output: drag of the header's empty area this frame (framebuffer px), to move the window.
    window_drag: ?w.Vec2 = null,
    /// Out: the header's drag strip (framebuffer px) for Windows, which routes clicks there
    /// to the OS move (WM_NCHITTEST → HTCAPTION, see platform/win32_frame.c).
    caption: ?struct { x0: f32, x1: f32, h: f32 } = null,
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
    /// Output: the whole viewport width in logical pixels (framebuffer px / UI scale).
    logical_w: f32 = 1,
    /// Input: the tabs (sessions) and which one is active.
    tabs: []const TabInfo = &.{},
    active_tab: usize = 0,
    /// Input: IME composition text (drawn at the caret of the active text field).
    ime_preedit: []const u8 = "",
    /// Input: what is under the pointer in the 3D view (residue / atom), shown as a tooltip.
    hover_text: []const u8 = "",
    /// Output: an item with a delayed tooltip is hovered; keep rendering until it shows.
    keep_awake: bool = false,
};

pub const Rect = struct { x: f32 = 0, y: f32 = 0, w: f32 = 0, h: f32 = 0 };

/// One tab of the center strip (a session): its title and how many models it holds.
pub const TabInfo = struct {
    name: []const u8,
    models: usize,
    /// File loading in the background for this tab, its progress (0 = unknown yet) and stage.
    loading: ?[]const u8 = null,
    progress: f32 = 0,
    stage: []const u8 = "",
};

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
    /// Pointer position (logical px, relative to the view) while hovering with no button held.
    hover_pos: ?w.Vec2 = null,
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
    ctx.logical_w = @max(W / s, 1);

    c.igSetNextWindowPos(vp.*.Pos, c.ImGuiCond_Always, w.v2(0, 0));
    c.igSetNextWindowSize(vp.*.Size, c.ImGuiCond_Always);
    c.igPushStyleVar_Vec2(c.ImGuiStyleVar_WindowPadding, w.v2(0, 0));
    c.igPushStyleVar_Float(c.ImGuiStyleVar_WindowRounding, 0);
    _ = c.igBegin("##root", null, root_flags);
    c.igPopStyleVar(2);

    const menubar_h = theme.menubar_h * s;
    const footer_h = theme.footer_h * s;
    const main_y0 = menubar_h;
    const main_y1 = H - footer_h;

    // dock widths (logical px), keeping the center at least center_min_w wide. A closed dock takes
    // no room at all: the center reaches the window edge and its toggle sits in the tab strip.
    const logical_w = W / s;
    const right_eff: f32 = if (st.right_open) st.right_w else 0;
    st.left_w = std.math.clamp(st.left_w, theme.left_min_w, @max(theme.left_min_w, @min(theme.left_max_w, logical_w - right_eff - theme.center_min_w)));
    const left_eff: f32 = if (st.left_open) st.left_w else 0;
    st.right_w = std.math.clamp(st.right_w, theme.right_min_w, @max(theme.right_min_w, @min(theme.right_max_w, logical_w - left_eff - theme.center_min_w)));
    const x_l1: f32 = if (st.left_open) @round(st.left_w * s) else 0;
    const x_r0: f32 = if (st.right_open) @round(W - st.right_w * s) else W;

    // splitter hit areas first (the first item submitted at a position gets the hover); the dock
    // contents stop short of the band so their child windows do not cover it
    const half = @floor(theme.splitter_w * s / 2);
    const mouse_x = io_shim.mousePos().x;
    const sl: w.SplitterState = if (st.left_open) w.splitterHit("##split-left", .x, w.v2(x_l1 - half, main_y0), main_y1 - main_y0, s) else .{};
    const sr: w.SplitterState = if (st.right_open) w.splitterHit("##split-right", .x, w.v2(x_r0 - half, main_y0), main_y1 - main_y0, s) else .{};

    drawMenuBar(ctx, W, menubar_h);
    if (st.left_open) drawLeftDock(ctx, w.v2(0, main_y0), w.v2(x_l1, main_y1));
    drawCenter(ctx, w.v2(x_l1, main_y0), w.v2(x_r0, main_y1));
    if (st.right_open) drawRightDock(ctx, w.v2(x_r0, main_y0), w.v2(W, main_y1));
    if (st.left_open) w.splitterLine(.x, w.v2(x_l1 - half, main_y0), main_y1 - main_y0, sl, s);
    if (st.right_open) w.splitterLine(.x, w.v2(x_r0 - half, main_y0), main_y1 - main_y0, sr, s);

    // the pane width follows the mouse while a splitter is held
    if (sl.active) {
        if (st.split_drag == null or st.split_drag.?.side != .left) st.split_drag = .{ .side = .left, .start_w = st.left_w, .start_x = mouse_x };
        st.left_w = st.split_drag.?.start_w + (mouse_x - st.split_drag.?.start_x) / s;
    }
    if (sr.active) {
        if (st.split_drag == null or st.split_drag.?.side != .right) st.split_drag = .{ .side = .right, .start_w = st.right_w, .start_x = mouse_x };
        st.right_w = st.split_drag.?.start_w - (mouse_x - st.split_drag.?.start_x) / s;
    }
    if (!sl.active and !sr.active) st.split_drag = null;

    drawFooter(ctx, w.v2(0, main_y1), w.v2(W, H));
    handleEdgeResize(ctx, W, H); // inside the root window (items after igEnd would open ImGui's "Debug" window)
    c.igEnd();
    drawPreedit(ctx);

    // floating windows on top of the root
    st.picker.draw(ctx.engine, ctx.font_mono, s);
    st.traj_dialog.draw(ctx.gpa, ctx.engine, &st.file_dialog, ctx.font_ui, ctx.font_mono, s);
    st.file_dialog.draw(ctx.gpa, ctx.engine, ctx.font_ui, ctx.font_mono, s);
    if (build_options.imgui_demo and st.show_demo) c.igShowDemoWindow(&st.show_demo);
}

/// IME composition text, drawn over the caret of the active text field (ImGui has no preedit of its own).
fn drawPreedit(ctx: *Context) void {
    if (ctx.ime_preedit.len == 0) return;
    const s = ctx.scale;
    var x: f32 = 0;
    var y: f32 = 0;
    var lh: f32 = 0;
    if (!io_shim.zm_io_ime_data(&x, &y, &lh)) return;
    const dl = c.igGetForegroundDrawList_Nil();
    w.pushFont(ctx.font_ui, theme.font_ui);
    defer w.popFont();
    const ts = w.textSize(ctx.ime_preedit);
    const h = @max(lh, c.igGetTextLineHeight());
    c.ImDrawList_AddRectFilled(dl, w.v2(x, y), w.v2(x + ts.x + 2 * s, y + h), theme.col32(theme.field_bg, 255), 0, 0);
    c.ImDrawList_AddText_Vec2(dl, w.v2(x + 1 * s, y + (h - ts.y) / 2), theme.col32(theme.text, 255), ctx.ime_preedit.ptr, ctx.ime_preedit.ptr + ctx.ime_preedit.len);
    c.ImDrawList_AddLine(dl, w.v2(x + 1 * s, y + h - 1), w.v2(x + 1 * s + ts.x, y + h - 1), theme.col32(theme.accent, 255), 1, 0);
}

// ---------------------------------------------------------------- header

const MenuEntry = struct { label: []const u8, cmd: []const u8, enabled: bool = true };
const menus = [_]struct { label: []const u8, items: []const MenuEntry }{
    .{ .label = "file", .items = &.{
        .{ .label = "open in new tab…", .cmd = "@open" },
        .{ .label = "open in this tab…", .cmd = "@open-here" },
        .{ .label = "open trajectory…", .cmd = "@open-traj" },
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
        .{ .label = "web page…", .cmd = "@save-html" },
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
    w.rect(w.v2(0, 0), w.v2(W, h), theme.panel_bg, 255, 0);
    w.hline(0, W, h - 1, theme.border);

    const logo_h = 16 * s;
    w.logo(w.v2(10 * s, (h - 1 - logo_h) / 2), logo_h);
    var x = (10 + 20 + 10) * s;
    // menu buttons are bar_h tall, centered in the taller header
    const item_y = @floor((h - 1 - theme.bar_h * s) / 2);
    var id_buf: [32]u8 = undefined;
    // while one menu is open, hovering another menu's name switches to it (opening a popup at
    // this level closes the one that was open)
    var any_open = false;
    for (menus, 0..) |_, i| any_open = any_open or c.igIsPopupOpen_Str(w.fmtZ(&id_buf, "##menu-{d}", .{i}).ptr, 0);
    for (menus, 0..) |menu, i| {
        c.igSetCursorScreenPos(w.v2(x, item_y));
        const popup_id = w.fmtZ(&id_buf, "##menu-{d}", .{i});
        const item_pos = c.igGetCursorScreenPos();
        var ib: [32]u8 = undefined;
        const clicked = w.menuItem(w.fmtZ(&ib, "##menu-btn-{d}", .{i}), menu.label, s);
        const switch_to = any_open and !c.igIsPopupOpen_Str(popup_id.ptr, 0) and c.igIsItemHovered(c.ImGuiHoveredFlags_AllowWhenBlockedByPopup);
        if (clicked or switch_to) {
            _ = c.igOpenPopup_Str(popup_id.ptr, 0);
        }
        x = c.igGetItemRectMax().x;
        if (i + 1 == menus.len) drawWindowControls(ctx, x, W, h);
        if (std.mem.eql(u8, menu.label, "setting")) {
            drawSettingMenu(ctx, popup_id, item_pos.x, h);
            continue;
        }
        if (menu.items.len == 0) continue;
        c.igSetNextWindowPos(w.v2(item_pos.x, h - 1), c.ImGuiCond_Always, w.v2(0, 0));
        c.igPushStyleVar_Vec2(c.ImGuiStyleVar_WindowPadding, w.v2(0, 2 * s));
        c.igPushStyleColor_Vec4(c.ImGuiCol_PopupBg, theme.vec4(theme.panel_bg, 1));
        c.igPushStyleColor_Vec4(c.ImGuiCol_Border, theme.vec4(theme.border, 1));
        if (c.igBeginPopup(popup_id.ptr, c.ImGuiWindowFlags_NoMove)) {
            var mb: [48]u8 = undefined;
            for (menu.items, 0..) |item, k| {
                if (!item.enabled) {
                    c.igSetCursorPosX(c.igGetCursorPosX() + 10 * s);
                    w.textColored(theme.text_dim, item.label);
                    continue;
                }
                if (w.button(w.fmtZ(&mb, "##mi-{d}-{d}", .{ i, k }), item.label, .{ .pad_x = 10, .min_width = 160, .height = theme.bar_h, .rounding = 0, .align_x = 0, .bg_hover = theme.btn_hover_bg }, s)) {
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

/// Right-click menu of a model tab: open a file into it, rename it, reload its files. Each
/// entry switches to that tab first (the commands act on the current tab).
fn drawTabMenu(ctx: *Context) void {
    const s = ctx.scale;
    const st = ctx.state;
    if (st.tab_rename) |r| if (r >= ctx.tabs.len) {
        st.tab_rename = null;
    };
    drawTabRename(ctx);
    const i = st.tab_menu orelse return;
    if (i >= ctx.tabs.len) {
        st.tab_menu = null;
        return;
    }
    c.igPushStyleVar_Vec2(c.ImGuiStyleVar_WindowPadding, w.v2(0, 2 * s));
    c.igPushStyleColor_Vec4(c.ImGuiCol_PopupBg, theme.vec4(theme.panel_bg, 1));
    c.igPushStyleColor_Vec4(c.ImGuiCol_Border, theme.vec4(theme.border, 1));
    defer {
        c.igPopStyleColor(2);
        c.igPopStyleVar(1);
    }
    const item: w.ButtonStyle = .{ .pad_x = 10, .min_width = 200, .height = theme.bar_h, .rounding = 0, .align_x = 0, .bg_hover = theme.btn_hover_bg };
    c.igSetNextWindowPos(st.tab_menu_pos, c.ImGuiCond_Appearing, w.v2(0, 0));
    if (c.igBeginPopup("##tab-menu", c.ImGuiWindowFlags_NoMove)) {
        var cb: [32]u8 = undefined;
        if (w.button("##tm-open", "open file in this tab…", item, s)) {
            if (i != ctx.active_tab) _ = ctx.engine.run(.gui, w.fmtZ(&cb, "tab {d}", .{i + 1}));
            st.settings_active = false;
            st.theme_active = false;
            st.analysis_active = null;
            menuAction(ctx, "@open-here");
            c.igCloseCurrentPopup();
        }
        if (w.button("##tm-rename", "rename…", item, s)) {
            st.tab_rename = i;
            @memset(&st.tab_rename_buf, 0);
            const name = ctx.tabs[i].name;
            const n = @min(name.len, st.tab_rename_buf.len - 1);
            @memcpy(st.tab_rename_buf[0..n], name[0..n]);
            st.tab_rename_focus = true;
            c.igCloseCurrentPopup();
        }
        if (w.button("##tm-reload", "reload", item, s)) {
            if (i != ctx.active_tab) _ = ctx.engine.run(.gui, w.fmtZ(&cb, "tab {d}", .{i + 1}));
            _ = ctx.engine.run(.gui, "reload");
            c.igCloseCurrentPopup();
        }
        c.igEndPopup();
    } else {
        st.tab_menu = null;
    }
}

/// The rename box under a tab (tab menu > rename…): Enter renames (an empty name restores the
/// file name), Escape or a click elsewhere cancels.
fn drawTabRename(ctx: *Context) void {
    const s = ctx.scale;
    const st = ctx.state;
    const r = st.tab_rename orelse return;
    if (st.tab_rename_focus) _ = c.igOpenPopup_Str("##tab-rename", 0);
    c.igSetNextWindowPos(st.tab_menu_pos, c.ImGuiCond_Appearing, w.v2(0, 0));
    c.igPushStyleVar_Vec2(c.ImGuiStyleVar_WindowPadding, w.v2(8 * s, 6 * s));
    c.igPushStyleColor_Vec4(c.ImGuiCol_PopupBg, theme.vec4(theme.panel_bg, 1));
    c.igPushStyleColor_Vec4(c.ImGuiCol_Border, theme.vec4(theme.border, 1));
    defer {
        c.igPopStyleColor(2);
        c.igPopStyleVar(1);
    }
    if (c.igBeginPopup("##tab-rename", c.ImGuiWindowFlags_NoMove)) {
        if (st.tab_rename_focus) c.igSetKeyboardFocusHere(0);
        st.tab_rename_focus = false;
        c.igSetNextItemWidth(220 * s);
        const enter = c.igInputTextWithHint("##tab-rename-field", "tab name", &st.tab_rename_buf, st.tab_rename_buf.len, c.ImGuiInputTextFlags_EnterReturnsTrue | c.ImGuiInputTextFlags_AutoSelectAll, null, null);
        if (enter) {
            for (&st.tab_rename_buf) |*b| if (b.* == '"') {
                b.* = '\'';
            };
            var line: [128]u8 = undefined;
            const name = std.mem.trim(u8, std.mem.sliceTo(&st.tab_rename_buf, 0), " ");
            _ = ctx.engine.run(.gui, w.fmtZ(&line, "tab rename {d} \"{s}\"", .{ r + 1, name }));
            c.igCloseCurrentPopup();
            st.tab_rename = null;
        }
        c.igEndPopup();
    } else {
        st.tab_rename = null;
    }
}

/// The Setting menu: theme switch, the setting.json path, and the setting page as a tab.
fn drawSettingMenu(ctx: *Context, popup_id: [:0]const u8, x: f32, h: f32) void {
    const s = ctx.scale;
    const st = ctx.state;
    c.igSetNextWindowPos(w.v2(x, h - 1), c.ImGuiCond_Always, w.v2(0, 0));
    c.igPushStyleVar_Vec2(c.ImGuiStyleVar_WindowPadding, w.v2(0, 2 * s));
    c.igPushStyleColor_Vec4(c.ImGuiCol_PopupBg, theme.vec4(theme.panel_bg, 1));
    c.igPushStyleColor_Vec4(c.ImGuiCol_Border, theme.vec4(theme.border, 1));
    defer {
        c.igPopStyleColor(2);
        c.igPopStyleVar(1);
    }
    if (!c.igBeginPopup(popup_id.ptr, c.ImGuiWindowFlags_NoMove)) return;
    defer c.igEndPopup();
    const item: w.ButtonStyle = .{ .pad_x = 10, .min_width = 200, .height = theme.bar_h, .rounding = 0, .align_x = 0, .bg_hover = theme.btn_hover_bg };
    // theme ▸ submenu: dark, light, the files in the themes folder, and + (the theme editor)
    const current = ctx.settings.getKey("appearance.theme").?.choice;
    const dl = c.igGetWindowDrawList();
    const menu_w = 200 * s;
    const row = c.igGetCursorScreenPos();
    const theme_clicked = w.button("##sm-theme", "theme", item, s);
    const theme_hovered = c.igIsItemHovered(0);
    w.icon(dl, .chevron_right, w.v2(row.x + menu_w - 10 * s - 12 * s, row.y + (theme.bar_h * s - 12 * s) / 2), 12 * s, theme.col32(theme.text_soft, 255), s);
    if (theme_clicked or theme_hovered) _ = c.igOpenPopup_Str("##sm-theme-sub", 0);
    var close_all = false;
    // the parent menu's rect: hovering one of its other rows closes the submenu
    const parent_min = c.igGetWindowPos();
    const parent_size = c.igGetWindowSize();
    const parent_max = w.v2(parent_min.x + parent_size.x, parent_min.y + parent_size.y);
    const row_max = w.v2(row.x + menu_w, row.y + theme.bar_h * s);
    c.igSetNextWindowPos(w.v2(row.x + menu_w, row.y - 2 * s), c.ImGuiCond_Always, w.v2(0, 0));
    if (c.igBeginPopup("##sm-theme-sub", c.ImGuiWindowFlags_NoMove)) {
        if (c.igIsMouseHoveringRect(parent_min, parent_max, false) and !c.igIsMouseHoveringRect(row, row_max, false)) c.igCloseCurrentPopup();
        var ib: [32]u8 = undefined;
        var cb: [160]u8 = undefined;
        const builtin_names = [_][]const u8{ "dark", "light" };
        var all: [theme_file.max_themes + 2][]const u8 = undefined;
        var n: usize = 0;
        for (builtin_names) |name| {
            all[n] = name;
            n += 1;
        }
        for (theme_file.customNames()) |name| if (n < all.len) {
            all[n] = name;
            n += 1;
        };
        const sub_w = 160 * s;
        const sub_item: w.ButtonStyle = .{ .pad_x = 10, .min_width = 160, .height = theme.bar_h, .rounding = 0, .align_x = 0, .bg_hover = theme.btn_hover_bg };
        for (all[0..n], 0..) |name, i| {
            const r = c.igGetCursorScreenPos();
            var style = sub_item;
            style.verbatim = i >= builtin_names.len;
            if (w.button(w.fmtZ(&ib, "##sm-theme-{d}", .{i}), name, style, s)) {
                _ = ctx.engine.run(.gui, w.fmtZ(&cb, "setting appearance.theme {s}", .{name}));
                close_all = true;
                c.igCloseCurrentPopup();
            }
            if (std.mem.eql(u8, name, current)) w.icon(c.igGetWindowDrawList(), .check, w.v2(r.x + sub_w - 10 * s - 12 * s, r.y + (theme.bar_h * s - 12 * s) / 2), 12 * s, theme.col32(theme.accent, 255), s);
        }
        w.hline(c.igGetCursorScreenPos().x, c.igGetCursorScreenPos().x + sub_w, c.igGetCursorScreenPos().y, theme.border);
        c.igSetCursorScreenPos(w.v2(c.igGetCursorScreenPos().x, c.igGetCursorScreenPos().y + 1));
        const plus_row = c.igGetCursorScreenPos();
        if (w.button("##sm-theme-new", "    new theme…", sub_item, s)) {
            st.theme_tab = true;
            st.theme_active = true;
            st.settings_active = false;
            st.analysis_active = null;
            st.theme_editor.open();
            log.command(.gui, "theme (open editor)");
            close_all = true;
            c.igCloseCurrentPopup();
        }
        w.icon(c.igGetWindowDrawList(), .plus, w.v2(plus_row.x + 10 * s, plus_row.y + (theme.bar_h * s - 12 * s) / 2), 12 * s, theme.col32(theme.text_soft, 255), s);
        c.igEndPopup();
    }
    if (close_all) c.igCloseCurrentPopup();
    if (w.button("##sm-copy-themes", "copy themes folder path", item, s)) {
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        var db: [std.fs.max_path_bytes]u8 = undefined;
        c.igSetClipboardText(w.fmtZ(&pb, "{s}", .{theme_file.themesDir(&db, ctx.settings.path) orelse "(no config directory)"}));
        c.igCloseCurrentPopup();
    }
    if (w.button("##sm-copy", "copy setting.json path", item, s)) {
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        c.igSetClipboardText(w.fmtZ(&pb, "{s}", .{if (ctx.settings.path.len > 0) ctx.settings.path else "(no config directory)"}));
        c.igCloseCurrentPopup();
    }
    if (w.button("##sm-open", "open settings", item, s)) {
        st.settings_tab = true;
        st.settings_active = true;
        log.command(.gui, "setting (open page)");
        c.igCloseCurrentPopup();
    }
}

/// Right end of the header when the OS title bar is off: the empty area drags the
/// window (double-click maximizes), then minimize / maximize / close.
fn drawWindowControls(ctx: *Context, x_after_menus: f32, W: f32, h: f32) void {
    const s = ctx.scale;
    const st = ctx.state;
    if (ctx.decorated) return;
    const btn_w = 30 * s;
    var x = W - 3 * btn_w - 4 * s;
    // drag area between the menus and the buttons
    const drag_w = @max(0, x - x_after_menus - 8 * s);
    if (drag_w > 0) {
        ctx.caption = .{ .x0 = x_after_menus + 4 * s, .x1 = x_after_menus + 4 * s + drag_w, .h = h };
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
    const icons = [_]w.Icon{ .minimize, .maximize, .close };
    const cmds = [_]@TypeOf(ctx.window_cmd){ .iconify, .maximize, .close };
    for (icons, 0..) |ic, i| {
        c.igSetCursorScreenPos(w.v2(x, 0));
        var id_buf: [24]u8 = undefined;
        const style: w.IconStyle = .{
            .w = btn_w / s,
            .h = (h - 1) / s,
            .icon_size = 14,
            .bg_hover = if (i == 2) theme.err_red else theme.btn_hover_bg,
            .color = theme.text_soft,
            .rounding = 0,
        };
        if (w.iconButton(w.fmtZ(&id_buf, "##wc-{d}", .{i}), ic, false, style, s)) ctx.window_cmd = cmds[i];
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

/// Source path of the tab's last structure (what a trajectory attaches to), "" without one.
pub fn currentSource(scene: *const Scene) []const u8 {
    if (scene.models.items.len == 0) return "";
    return scene.models.items[scene.models.items.len - 1].source;
}

fn menuAction(ctx: *Context, cmd: []const u8) void {
    const st = ctx.state;
    if (std.mem.eql(u8, cmd, "@open")) {
        st.file_dialog.show(ctx.gpa, ctx.engine.io, .open, ctx.engine.last_opened_dir orelse ctx.engine.home_dir);
        return;
    }
    if (std.mem.eql(u8, cmd, "@open-here")) { // adds the structure to the current tab (like `open`)
        st.file_dialog.show(ctx.gpa, ctx.engine.io, .open, ctx.engine.last_opened_dir orelse ctx.engine.home_dir);
        st.file_dialog.into_new_tab = false;
        return;
    }
    if (std.mem.eql(u8, cmd, "@open-traj")) { // topology + trajectory form
        st.traj_dialog.show(currentSource(ctx.scene));
        return;
    }
    if (std.mem.eql(u8, cmd, "@save-image")) {
        st.file_dialog.show(ctx.gpa, ctx.engine.io, .save_image, ctx.engine.last_opened_dir orelse ctx.engine.home_dir);
        return;
    }
    if (std.mem.eql(u8, cmd, "@save-html")) {
        st.file_dialog.show(ctx.gpa, ctx.engine.io, .save_html, ctx.engine.last_opened_dir orelse ctx.engine.home_dir);
        return;
    }
    if (std.mem.eql(u8, cmd, "@save-session")) {
        st.file_dialog.show(ctx.gpa, ctx.engine.io, .save_session, ctx.engine.last_opened_dir orelse ctx.engine.home_dir);
        return;
    }
    if (std.mem.eql(u8, cmd, "@help")) {
        _ = st.selectUi("command");
        _ = ctx.engine.run(.cmd, "help");
        return;
    }
    if (std.mem.eql(u8, cmd, "@plugin")) {
        _ = st.selectUi("plugin");
        return;
    }
    if (std.mem.eql(u8, cmd, "@about")) {
        log.info("zigmol {s} — {s} on {s}", .{ build_options.version, ctx.backend_name, ctx.adapter_name });
        _ = st.selectUi("log");
        return;
    }
    _ = ctx.engine.run(.gui, cmd);
}

// ---------------------------------------------------------------- dock frame

/// Dock header bar (tab-strip height, bar background, 1 px bottom border). Returns the y below it.
fn dockHeader(p0: w.Vec2, x1: f32, s: f32) f32 {
    const h = theme.dock_bar_h * s;
    w.rect(p0, w.v2(x1, p0.y + h), theme.panel_bg, 255, 0);
    w.hline(p0.x, x1, p0.y + h - 1, theme.border);
    return p0.y + h;
}

/// The dock-header cell with the dock open/close toggle. `left_side` puts its border on the right.
/// While the dock is closed the same cell is drawn at the end of the center's tab strip (no border).
fn dockToggle(ctx: *Context, id: [:0]const u8, x: f32, y: f32, open: bool, icon: w.Icon, left_side: bool, font: [*c]c.ImFont, s: f32) bool {
    const cell_w = theme.dock_toggle_w * s;
    const h = theme.dock_bar_h * s;
    if (open) {
        if (left_side) w.vline(x + cell_w - 1, y, y + h - 1, theme.border) else w.vline(x, y, y + h - 1, theme.border);
    }
    c.igSetCursorScreenPos(w.v2(x + (cell_w - 22 * s) / 2, y + (h - 1 - 20 * s) / 2));
    const clicked = w.iconButton(id, icon, false, .{ .w = 22, .h = 20, .icon_size = 15 }, s);
    if (w.itemTooltip(font, if (open) "Hide panel" else "Show panel")) ctx.keep_awake = true;
    return clicked;
}

// ---------------------------------------------------------------- left dock

/// The open left dock (a closed one draws nothing: its toggle is in the center's tab strip).
fn drawLeftDock(ctx: *Context, p0: w.Vec2, p1: w.Vec2) void {
    const s = ctx.scale;
    const st = ctx.state;
    w.rect(p0, p1, theme.app_bg, 255, 0);
    const body_y = dockHeader(p0, p1.x, s);
    const toggle_x = p1.x - theme.dock_toggle_w * s;
    // icon bar: one button per panel
    var x = p0.x + 6 * s;
    var id_buf: [24]u8 = undefined;
    for (panel_labels, 0..) |label, i| {
        if (x + theme.icon_btn_w * s > toggle_x - 2 * s) break;
        c.igSetCursorScreenPos(w.v2(x, p0.y + (theme.dock_bar_h * s - 1 - theme.icon_btn_h * s) / 2));
        const pnl: Panel = @fromBackingInt(@intCast(i));
        if (w.iconButton(w.fmtZ(&id_buf, "##panel-{d}", .{i}), panel_icons[i], st.panel == pnl, .{}, s)) {
            st.panel = pnl;
            if (pnl == .command) st.focus_input = true;
            if (pnl == .terminal) st.terminal_focus = true;
        }
        if (w.itemTooltip(ctx.font_ui, label)) ctx.keep_awake = true;
        x = c.igGetItemRectMax().x + 3 * s;
    }
    if (dockToggle(ctx, "##left-toggle", toggle_x, p0.y, true, .sidebar_left, true, ctx.font_ui, s)) st.left_open = false;

    // body (stops short of the splitter band so the splitter keeps the hover)
    const pad: f32 = switch (st.panel) {
        .view => theme.dock_pad,
        .sequence, .command, .terminal => 0,
        .analysis, .plugin => 4,
    };
    const inner = w.v2(p1.x - @floor(theme.splitter_w * s / 2), p1.y);
    c.igSetCursorScreenPos(w.v2(p0.x, body_y));
    switch (st.panel) {
        .command => drawLogPanel(ctx, w.v2(p0.x, body_y), inner),
        .sequence => drawSequencePanel(ctx, w.v2(p0.x, body_y), inner),
        .terminal => drawShellPanel(ctx, w.v2(p0.x, body_y), inner),
        else => {
            c.igPushStyleVar_Vec2(c.ImGuiStyleVar_WindowPadding, w.v2(pad * s, pad * s));
            if (c.igBeginChild_Str("##left-body", w.v2(inner.x - p0.x, p1.y - body_y), c.ImGuiChildFlags_AlwaysUseWindowPadding, child_flags)) {
                switch (st.panel) {
                    .view => drawViewPanel(ctx),
                    .analysis => drawAnalysisPanel(ctx),
                    .plugin => drawPluginPanel(ctx),
                    .sequence, .command, .terminal => {},
                }
            }
            c.igEndChild();
            c.igPopStyleVar(1);
        },
    }
}

/// Chips laid out left to right, wrapping at `x1` (the mock's flex-wrap rows with a 2 px gap).
const Flow = struct {
    x0: f32,
    x1: f32,
    x: f32,
    y: f32,
    gap: f32,
    row_h: f32,

    fn init(x0: f32, x1: f32, y: f32, s: f32) Flow {
        return .{ .x0 = x0, .x1 = x1, .x = x0, .y = y, .gap = theme.chip_gap * s, .row_h = theme.chip_h * s };
    }

    /// Position the cursor for an item `width` wide, wrapping when it does not fit.
    fn place(f: *Flow, width: f32) void {
        if (f.x > f.x0 and f.x + width > f.x1) {
            f.x = f.x0;
            f.y += f.row_h + f.gap;
        }
        c.igSetCursorScreenPos(w.v2(f.x, f.y));
    }

    /// Advance past the item that was just drawn.
    fn next(f: *Flow) void {
        f.x = c.igGetItemRectMax().x + f.gap;
    }

    fn end(f: *const Flow) f32 {
        return f.y + f.row_h;
    }
};

fn chipFlow(f: *Flow, id: [:0]const u8, label: []const u8, on: bool, s: f32) bool {
    f.place(w.buttonWidth(label, .{}, s));
    const clicked = w.chip(id, label, on, s);
    f.next();
    return clicked;
}

/// Section label above a chip row ("Preset", "Colored by", …). Returns the y of the row.
fn sectionLabel(x: f32, y: f32, label: []const u8, s: f32) f32 {
    c.igSetCursorScreenPos(w.v2(x, y));
    w.textColored(theme.text_muted, label);
    return c.igGetItemRectMax().y + 5 * s;
}

/// The view panel: Preset / Background / Colored by / Representation / Effects / Projection / Quality / Labels.
// ---------------------------------------------------------------- view panel (docs/mock/View.html)

const grid_gap: f32 = 6;
const cell_h: f32 = 28;

/// Section title ("SELECTION", "SCENE", …): small, upper-case, muted. Returns the y below it.
fn sectionTitle(ctx: *Context, x: f32, y: f32, title: []const u8) f32 {
    const s = ctx.scale;
    var buf: [32]u8 = undefined;
    const n = @min(title.len, buf.len);
    for (title[0..n], 0..) |ch, i| buf[i] = std.ascii.toUpper(ch);
    c.igSetCursorScreenPos(w.v2(x, y));
    w.pushFont(ctx.font_ui, theme.font_small);
    w.textColored(theme.text_muted, buf[0..n]);
    w.popFont();
    return c.igGetItemRectMax().y + 8 * s;
}

/// Small muted label inside a section ("Colored by", "Quality"). Returns the y below it.
fn subLabel(x: f32, y: f32, label: []const u8, s: f32) f32 {
    c.igSetCursorScreenPos(w.v2(x, y));
    w.textColored(theme.text_muted, label);
    return c.igGetItemRectMax().y + 5 * s;
}

/// Equal-width button cells in `cols` columns: the x and width of cell `i` in a row.
const Grid = struct {
    x0: f32,
    cell_w: f32,
    cols: usize,
    gap: f32,

    fn init(x0: f32, x1: f32, cols: usize, s: f32) Grid {
        const gap = grid_gap * s;
        return .{ .x0 = x0, .cols = cols, .gap = gap, .cell_w = @floor((x1 - x0 - gap * @as(f32, @floatFromInt(cols - 1))) / @as(f32, @floatFromInt(cols))) };
    }

    fn x(g: Grid, i: usize) f32 {
        return g.x0 + @as(f32, @floatFromInt(i % g.cols)) * (g.cell_w + g.gap);
    }

    fn y(g: Grid, y0: f32, i: usize, s: f32) f32 {
        return y0 + @as(f32, @floatFromInt(i / g.cols)) * (cell_h * s + g.gap);
    }

    /// Height of `n` cells laid out in rows.
    fn height(g: Grid, n: usize, s: f32) f32 {
        const rows = (n + g.cols - 1) / g.cols;
        return @as(f32, @floatFromInt(rows)) * (cell_h * s + g.gap) - g.gap;
    }
};

/// One outlined cell: label centered, no "on" state (pressing it runs the command).
fn gridButton(id: [:0]const u8, label: []const u8, x: f32, y: f32, width: f32, s: f32) bool {
    c.igSetCursorScreenPos(w.v2(x, y));
    return w.button(id, label, .{ .height = cell_h, .min_width = width / s, .pad_x = 4, .border = theme.field_border, .border_hover = theme.btn_hover_border, .text = theme.text }, s);
}

/// Grid of commands: the label is shown, the command runs on click.
fn commandGrid(ctx: *Context, id_prefix: []const u8, x0: f32, x1: f32, y: f32, cols: usize, items: []const [2][]const u8) f32 {
    const s = ctx.scale;
    const g = Grid.init(x0, x1, cols, s);
    var id_buf: [48]u8 = undefined;
    for (items, 0..) |it, i| {
        if (gridButton(w.fmtZ(&id_buf, "##{s}-{d}", .{ id_prefix, i }), it[0], g.x(i), g.y(y, i, s), g.cell_w, s)) {
            _ = ctx.engine.run(.gui, it[1]);
        }
    }
    return y + g.height(items.len, s);
}

/// "cartoon [eye] [eye-off]": the representation name with show and hide buttons.
fn reprCell(ctx: *Context, name: []const u8, x: f32, y: f32, width: f32) void {
    const s = ctx.scale;
    const h = cell_h * s;
    const dl = c.igGetWindowDrawList();
    const bw = 26 * s;
    c.ImDrawList_AddRect(dl, w.v2(x, y), w.v2(x + width, y + h), theme.col32(theme.field_border, 255), theme.radius * s, 1, 0);
    var cap: [32]u8 = undefined;
    const label = if (name.len > 0 and name.len < cap.len) blk: {
        @memcpy(cap[0..name.len], name);
        cap[0] = std.ascii.toUpper(cap[0]);
        break :blk cap[0..name.len];
    } else name;
    const ts = w.textSize(label);
    c.ImDrawList_AddText_Vec2(dl, w.v2(x + 8 * s, y + (h - ts.y) / 2), theme.col32(theme.text, 255), label.ptr, label.ptr + label.len);
    const bx = x + width - 2 * bw;
    w.vline(bx, y + 1, y + h - 1, theme.field_border);
    w.vline(bx + bw, y + 1, y + h - 1, theme.field_border);
    var id_buf: [48]u8 = undefined;
    var cb: [48]u8 = undefined;
    const style: w.IconStyle = .{ .w = bw / s - 1, .h = (h - 2) / s, .icon_size = 15, .rounding = 0 };
    c.igSetCursorScreenPos(w.v2(bx + 1, y + 1));
    if (w.iconButton(w.fmtZ(&id_buf, "##show-{s}", .{name}), .eye, false, style, s)) _ = ctx.engine.run(.gui, w.fmtZ(&cb, "show {s}", .{name}));
    if (w.itemTooltip(ctx.font_ui, "Show")) ctx.keep_awake = true;
    c.igSetCursorScreenPos(w.v2(bx + bw + 1, y + 1));
    if (w.iconButton(w.fmtZ(&id_buf, "##hide-{s}", .{name}), .eye_off, false, style, s)) _ = ctx.engine.run(.gui, w.fmtZ(&cb, "hide {s}", .{name}));
    if (w.itemTooltip(ctx.font_ui, "Hide")) ctx.keep_awake = true;
}

/// Single-line text field across the width; returns true when Enter was pressed.
fn lineField(id: [:0]const u8, hint: [:0]const u8, buf: []u8, x: f32, y: f32, width: f32, mono: bool, ctx: *Context) bool {
    const s = ctx.scale;
    c.igSetCursorScreenPos(w.v2(x, y));
    c.igSetNextItemWidth(width);
    c.igPushStyleColor_Vec4(c.ImGuiCol_Border, theme.vec4(theme.field_border, 1));
    c.igPushStyleVar_Float(c.ImGuiStyleVar_FrameBorderSize, 1);
    c.igPushStyleVar_Vec2(c.ImGuiStyleVar_FramePadding, w.v2(8 * s, (cell_h * s - c.igGetTextLineHeight()) / 2));
    defer c.igPopStyleVar(2);
    defer c.igPopStyleColor(1);
    if (mono) w.pushFont(ctx.font_mono, theme.font_mono);
    defer if (mono) w.popFont();
    return c.igInputTextWithHint(id.ptr, hint.ptr, buf.ptr, buf.len, c.ImGuiInputTextFlags_EnterReturnsTrue, null, null);
}

/// Pill-shaped quick button ("All", "Protein", …) in a wrapping row.
fn pillStyle() w.ButtonStyle {
    return .{ .height = 26, .pad_x = 10, .rounding = 13, .border = theme.field_border, .border_hover = theme.btn_hover_border, .text = theme.text };
}

/// Outlined cell whose fill shows an on state (effects, projection).
fn toggleCell(id: [:0]const u8, label: []const u8, on: bool, x: f32, y: f32, width: f32, s: f32) bool {
    c.igSetCursorScreenPos(w.v2(x, y));
    return w.button(id, label, .{
        .height = cell_h,
        .min_width = width / s,
        .pad_x = 4,
        .bg = if (on) theme.chip_on_bg else null,
        .border = if (on) theme.chip_on_border else theme.field_border,
        .border_hover = theme.btn_hover_border,
        .text = if (on) theme.text_strong else theme.text,
    }, s);
}

/// Target of the view panel's commands: the selection when there is one, else everything.
/// Returns the first atom of it (model, atom) for the swatches, null without models.
fn targetAtom(scene: *const Scene) ?struct { model: usize, atom: usize } {
    for (scene.models.items, 0..) |m, mi| {
        if (m.selected.findFirstSet()) |i| return .{ .model = mi, .atom = i };
    }
    if (scene.models.items.len > 0 and scene.models.items[0].atomCount() > 0) return .{ .model = 0, .atom = 0 };
    return null;
}

/// One representation row: name, color swatch, show / hide, options (⋯).
fn reprRow(ctx: *Context, layer: structure.Layer, x: f32, y: f32, width: f32) void {
    const s = ctx.scale;
    const st = ctx.state;
    const scene = ctx.scene;
    const i: usize = @intFromEnum(layer);
    const h = 36 * s;
    const dl = c.igGetWindowDrawList();
    c.ImDrawList_AddRectFilled(dl, w.v2(x, y), w.v2(x + width, y + h), theme.col32(theme.panel_bg, 255), 6 * s, 0);
    c.ImDrawList_AddRect(dl, w.v2(x, y), w.v2(x + width, y + h), theme.col32(theme.border, 255), 6 * s, 1, 0);
    const names = [_][]const u8{ "Atom", "Cartoon", "Surface", "Labels" };
    const ts = w.textSize(names[i]);
    c.ImDrawList_AddText_Vec2(dl, w.v2(x + 10 * s, y + (h - ts.y) / 2), theme.col32(theme.text_strong, 255), names[i].ptr, names[i].ptr + names[i].len);

    var id_buf: [48]u8 = undefined;
    var cb: [96]u8 = undefined;
    const sel_any = blk: {
        for (scene.models.items) |m| if (m.selectedCount() > 0) break :blk true;
        break :blk false;
    };
    // right to left: ⋯ (Atom: style and glow, Cartoon / Surface: glow, Labels: mode and size; the
    // colors are in the picker), show / hide, swatch
    const dots_w = 24 * s;
    const eye_w = 26 * s;
    const act_h = 26 * s;
    const act_y = y + (h - act_h) / 2;
    const dots_x = x + width - 4 * s - dots_w;
    {
        c.igSetCursorScreenPos(w.v2(dots_x, act_y));
        const menu_on = st.repr_menu == i and c.igIsPopupOpen_Str("##repr-menu", 0);
        if (w.iconButton(w.fmtZ(&id_buf, "##repr-more-{d}", .{i}), .dots, menu_on, .{ .w = dots_w / s, .h = act_h / s, .icon_size = 15 }, s)) {
            st.repr_menu = i;
            st.repr_menu_pos = w.v2(dots_x, act_y + act_h + 2 * s);
            _ = c.igOpenPopup_Str("##repr-menu", 0);
        }
        if (w.itemTooltip(ctx.font_ui, "Options")) ctx.keep_awake = true;
    }
    const act_x = dots_x - 6 * s - 2 * eye_w;
    c.ImDrawList_AddRect(dl, w.v2(act_x, act_y), w.v2(act_x + 2 * eye_w, act_y + act_h), theme.col32(theme.field_border, 255), theme.radius * s, 1, 0);
    w.vline(act_x + eye_w, act_y + 1, act_y + act_h - 1, theme.field_border);
    const eye_style: w.IconStyle = .{ .w = eye_w / s - 1, .h = (act_h - 2) / s, .icon_size = 15, .rounding = 0 };
    c.igSetCursorScreenPos(w.v2(act_x + 1, act_y + 1));
    if (w.iconButton(w.fmtZ(&id_buf, "##repr-show-{d}", .{i}), .eye, false, eye_style, s)) {
        const cmd: []const u8 = switch (layer) {
            .atom => w.fmtZ(&cb, "show {s}", .{@tagName(st.atom_style)}),
            .cartoon => "show cartoon",
            .surface => "show surface",
            .labels => w.fmtZ(&cb, "label {s}", .{@tagName(st.label_mode)}),
        };
        _ = ctx.engine.run(.gui, cmd);
    }
    if (w.itemTooltip(ctx.font_ui, "Show")) ctx.keep_awake = true;
    c.igSetCursorScreenPos(w.v2(act_x + eye_w + 1, act_y + 1));
    if (w.iconButton(w.fmtZ(&id_buf, "##repr-hide-{d}", .{i}), .eye_off, false, eye_style, s)) {
        const cmd: []const u8 = switch (layer) {
            .atom => "hide atoms",
            .cartoon => "hide cartoon",
            .surface => "hide surface",
            // `label off` alone clears everything (free texts too): keep it to the selection when there is one
            .labels => if (sel_any) "label sel off" else "label off",
        };
        _ = ctx.engine.run(.gui, cmd);
    }
    if (w.itemTooltip(ctx.font_ui, "Hide")) ctx.keep_awake = true;
    // the swatch shows the layer's color of the target's first atom (labels: automatic = text color)
    const sw = 18 * s;
    var rgb: theme.Rgb = theme.text_strong;
    var alpha: u8 = 255;
    if (targetAtom(scene)) |t| {
        const m = scene.models.items[t.model];
        if (layer != .labels or m.label_color != null) {
            const col = m.layerColors(layer)[t.atom];
            if (!(layer == .labels and col[3] == structure.label_auto_alpha)) {
                rgb = .{ .r = col[0], .g = col[1], .b = col[2] };
                alpha = col[3];
            }
        }
    }
    c.igSetCursorScreenPos(w.v2(act_x - 8 * s - sw, y + (h - sw) / 2));
    const open_hook = layer == .atom and st.repr_picker_open;
    if (open_hook) st.repr_picker_open = false;
    if (w.swatch(w.fmtZ(&id_buf, "##repr-color-{d}", .{i}), rgb, 18, s) or open_hook) {
        var lb: [24]u8 = undefined;
        st.picker.showLayer(w.fmtZ(&lb, "{s} color", .{names[i]}), layer.name(), .{ rgb.r, rgb.g, rgb.b, alpha }, w.v2(c.igGetItemRectMin().x, c.igGetItemRectMax().y + 6 * s));
    }
    if (w.itemTooltip(ctx.font_ui, "Color and scheme")) ctx.keep_awake = true;
}

const fx_names = [_][]const u8{ "AO", "Outline", "Depth cue", "Shadows", "Glow" };
const fx_tips = [_][]const u8{ "Ambient occlusion: darken crevices and pockets", "Silhouette lines around everything", "Fade distant atoms toward the background", "Shadows from the light", "Halo around the atoms marked with `glow`" };

/// Whether any atom of the scene is marked to glow (the Glow row's state).
fn anyGlow(scene: *const Scene) bool {
    for (scene.models.items) |m| {
        for (m.atom_glow) |gl| if (gl > 0) return true;
    }
    return false;
}

/// One Effects row: name, on / off switch, options (⋯). The switch runs the `set` command
/// (Glow marks the target with `glow` / `glow off`); the options menu holds the parameters.
fn fxRow(ctx: *Context, i: usize, x: f32, y: f32, width: f32, h: f32) void {
    const s = ctx.scale;
    const st = ctx.state;
    const v = ctx.scene.view;
    const dl = c.igGetWindowDrawList();
    c.ImDrawList_AddRectFilled(dl, w.v2(x, y), w.v2(x + width, y + h), theme.col32(theme.panel_bg, 255), 6 * s, 0);
    c.ImDrawList_AddRect(dl, w.v2(x, y), w.v2(x + width, y + h), theme.col32(theme.border, 255), 6 * s, 1, 0);
    const name = fx_names[i];
    const ts = w.textSize(name);
    c.ImDrawList_AddText_Vec2(dl, w.v2(x + 10 * s, y + (h - ts.y) / 2), theme.col32(theme.text_strong, 255), name.ptr, name.ptr + name.len);
    var id_buf: [32]u8 = undefined;
    // the name explains the effect in a (delayed) tooltip
    c.igSetCursorScreenPos(w.v2(x, y));
    _ = c.igInvisibleButton(w.fmtZ(&id_buf, "##fx-name-{d}", .{i}), w.v2(@max(ts.x + 20 * s, 1), h), 0);
    if (w.itemTooltip(ctx.font_ui, fx_tips[i])) ctx.keep_awake = true;
    const dots_w = 24 * s;
    const act_h = 26 * s;
    const act_y = y + (h - act_h) / 2;
    const dots_x = x + width - 4 * s - dots_w;
    c.igSetCursorScreenPos(w.v2(dots_x, act_y));
    const menu_on = st.fx_menu == i and c.igIsPopupOpen_Str("##fx-menu", 0);
    if (w.iconButton(w.fmtZ(&id_buf, "##fx-more-{d}", .{i}), .dots, menu_on, .{ .w = dots_w / s, .h = act_h / s, .icon_size = 15 }, s)) {
        st.fx_menu = i;
        st.fx_menu_pos = w.v2(dots_x, act_y + act_h + 2 * s);
        _ = c.igOpenPopup_Str("##fx-menu", 0);
    }
    if (w.itemTooltip(ctx.font_ui, "Options")) ctx.keep_awake = true;
    const on = switch (i) {
        0 => v.ambient_occlusion,
        1 => v.outline,
        2 => v.depth_cue,
        3 => v.shadows,
        else => anyGlow(ctx.scene),
    };
    c.igSetCursorScreenPos(w.v2(dots_x - 8 * s - 32 * s, y + (h - 18 * s) / 2));
    if (w.toggle(w.fmtZ(&id_buf, "##fx-on-{d}", .{i}), on, s)) {
        const cmd: []const u8 = switch (i) {
            0 => if (on) "set ao off" else "set ao on",
            1 => if (on) "set outline off" else "set outline on",
            2 => if (on) "set depthcue off" else "set depthcue on",
            3 => if (on) "set shadows off" else "set shadows on",
            else => if (on) "glow off" else "glow",
        };
        _ = ctx.engine.run(.gui, cmd);
    }
    if (w.itemTooltip(ctx.font_ui, if (on) "Turn off" else "Turn on")) ctx.keep_awake = true;
}

/// Options menu (⋯) of the Effects rows: AO has strength and radius, Outline width and color,
/// Depth cue / Shadows / Glow a strength. Every choice runs one `set` command.
fn drawFxMenu(ctx: *Context) void {
    const s = ctx.scale;
    const st = ctx.state;
    const i = st.fx_menu orelse return;
    const v = ctx.scene.view;
    c.igPushStyleVar_Vec2(c.ImGuiStyleVar_WindowPadding, w.v2(0, 2 * s));
    c.igPushStyleColor_Vec4(c.ImGuiCol_PopupBg, theme.vec4(theme.panel_bg, 1));
    c.igPushStyleColor_Vec4(c.ImGuiCol_Border, theme.vec4(theme.border, 1));
    defer {
        c.igPopStyleColor(2);
        c.igPopStyleVar(1);
    }
    const menu_w = 150 * s;
    const item: w.ButtonStyle = .{ .pad_x = 10, .min_width = 150, .height = theme.bar_h, .rounding = 0, .align_x = 0, .bg_hover = theme.btn_hover_bg };
    const sub_item: w.ButtonStyle = .{ .pad_x = 26, .min_width = 140, .height = theme.bar_h, .rounding = 0, .align_x = 0, .bg_hover = theme.btn_hover_bg };
    c.igSetNextWindowPos(st.fx_menu_pos, c.ImGuiCond_Appearing, w.v2(1, 0));
    if (!c.igBeginPopup("##fx-menu", c.ImGuiWindowFlags_NoMove)) return;
    defer c.igEndPopup();
    var close_all = false;
    var ib: [32]u8 = undefined;
    var cb: [96]u8 = undefined;
    const check = struct {
        fn draw(r: w.Vec2, sc: f32) void {
            w.icon(c.igGetWindowDrawList(), .check, w.v2(r.x + 8 * sc, r.y + (theme.bar_h * sc - 12 * sc) / 2), 12 * sc, theme.col32(theme.accent, 255), sc);
        }
    };
    // a submenu of numeric levels: `label` shows them (percent or with a unit), `cmd` takes the value
    const Levels = struct {
        id: [:0]const u8,
        sub_id: [:0]const u8,
        title: []const u8,
        values: []const f32,
        /// Displayed as percent of 1.0 when true, else as the number with `unit`.
        percent: bool,
        unit: []const u8 = "",
        cmd: []const u8,
        current: f32,
    };
    const levels: []const Levels = switch (i) {
        0 => &.{
            .{ .id = "##fx-str", .sub_id = "##fx-str-sub", .title = "strength", .values = &.{ 0.25, 0.5, 0.75, 1.0, 1.5, 2.0 }, .percent = true, .cmd = "set ao strength", .current = v.ao_strength },
            .{ .id = "##fx-rad", .sub_id = "##fx-rad-sub", .title = "radius", .values = &.{ 2, 3, 5, 8, 12 }, .percent = false, .unit = " Å", .cmd = "set ao radius", .current = v.ao_radius },
        },
        1 => &.{
            .{ .id = "##fx-wid", .sub_id = "##fx-wid-sub", .title = "width", .values = &.{ 0.5, 1.0, 1.5, 2.0, 3.0 }, .percent = false, .unit = " px", .cmd = "set outline width", .current = v.outline_width },
        },
        2 => &.{
            .{ .id = "##fx-str", .sub_id = "##fx-str-sub", .title = "strength", .values = &.{ 0.25, 0.5, 0.75, 1.0 }, .percent = true, .cmd = "set depthcue strength", .current = v.depth_cue_strength },
        },
        3 => &.{
            .{ .id = "##fx-str", .sub_id = "##fx-str-sub", .title = "strength", .values = &.{ 0.25, 0.5, 0.75, 1.0 }, .percent = true, .cmd = "set shadows strength", .current = v.shadow_strength },
        },
        else => &.{
            .{ .id = "##fx-str", .sub_id = "##fx-str-sub", .title = "strength", .values = &.{ 0.5, 1.0, 2.0, 3.0 }, .percent = true, .cmd = "set glow", .current = v.glow_strength },
        },
    };
    for (levels, 0..) |lv, li| {
        if (subMenuRow(lv.id, lv.sub_id, lv.title, item, menu_w, s)) {
            for (lv.values, 0..) |val, k| {
                var lb: [16]u8 = undefined;
                const r = c.igGetCursorScreenPos();
                const text: []const u8 = if (lv.percent) w.fmtZ(&lb, "{d:.0} %", .{val * 100}) else w.fmtZ(&lb, "{d}{s}", .{ val, lv.unit });
                if (w.button(w.fmtZ(&ib, "##fx-lv-{d}-{d}", .{ li, k }), text, sub_item, s)) {
                    _ = ctx.engine.run(.gui, w.fmtZ(&cb, "{s} {d}", .{ lv.cmd, val }));
                    close_all = true;
                    c.igCloseCurrentPopup();
                }
                if (@abs(val - lv.current) < 0.01) check.draw(r, s);
            }
            c.igEndPopup();
        }
    }
    if (i == 1) {
        if (subMenuRow("##fx-col", "##fx-col-sub", "color", item, menu_w, s)) {
            const Choice = struct { name: []const u8, rgb: ?[3]u8 };
            const choices = [_]Choice{
                .{ .name = "black", .rgb = .{ 10, 11, 13 } },
                .{ .name = "gray", .rgb = .{ 128, 128, 128 } },
                .{ .name = "white", .rgb = .{ 255, 255, 255 } },
                .{ .name = "custom…", .rgb = null },
            };
            for (choices, 0..) |ch, k| {
                const r = c.igGetCursorScreenPos();
                if (w.button(w.fmtZ(&ib, "##fx-col-{d}", .{k}), ch.name, sub_item, s)) {
                    if (ch.rgb) |rgb| {
                        var hb: [7]u8 = undefined;
                        _ = ctx.engine.run(.gui, w.fmtZ(&cb, "set outline color {s}", .{color_mod.hex(&hb, rgb)}));
                    } else {
                        st.picker.show("Outline color", "set outline color ", v.outline_color, w.v2(r.x, r.y + theme.bar_h * s + 6 * s));
                    }
                    close_all = true;
                    c.igCloseCurrentPopup();
                }
                if (ch.rgb) |rgb| {
                    // swatch of the choice at the right edge
                    const sw = 12 * s;
                    w.rect(w.v2(r.x + 140 * s - 10 * s - sw, r.y + (theme.bar_h * s - sw) / 2), w.v2(r.x + 140 * s - 10 * s, r.y + (theme.bar_h * s + sw) / 2), .{ .r = rgb[0], .g = rgb[1], .b = rgb[2] }, 255, 2 * s);
                    if (std.mem.eql(u8, &rgb, &v.outline_color)) check.draw(r, s);
                } else if (!matchesFxColor(v.outline_color, &choices)) check.draw(r, s);
            }
            c.igEndPopup();
        }
    }
    if (close_all) c.igCloseCurrentPopup();
}

fn matchesFxColor(rgb: [3]u8, choices: anytype) bool {
    for (choices) |ch| if (ch.rgb) |r| if (std.mem.eql(u8, &r, &rgb)) return true;
    return false;
}

/// A "label ▸" row of a popup menu: opens the submenu `sub_id` beside it while hovered.
/// Returns true while the submenu is open (the caller draws its rows and calls igEndPopup).
fn subMenuRow(id: [:0]const u8, sub_id: [:0]const u8, label: []const u8, item: w.ButtonStyle, menu_w: f32, s: f32) bool {
    const row = c.igGetCursorScreenPos();
    const clicked = w.button(id, label, item, s);
    const hovered = c.igIsItemHovered(0);
    w.icon(c.igGetWindowDrawList(), .chevron_right, w.v2(row.x + menu_w - 10 * s - 12 * s, row.y + (theme.bar_h * s - 12 * s) / 2), 12 * s, theme.col32(theme.text_soft, 255), s);
    if (clicked or hovered) _ = c.igOpenPopup_Str(sub_id.ptr, 0);
    const parent_min = c.igGetWindowPos();
    const parent_size = c.igGetWindowSize();
    const parent_max = w.v2(parent_min.x + parent_size.x, parent_min.y + parent_size.y);
    const row_max = w.v2(row.x + menu_w, row.y + theme.bar_h * s);
    c.igSetNextWindowPos(w.v2(row.x + menu_w, row.y - 2 * s), c.ImGuiCond_Always, w.v2(0, 0));
    if (!c.igBeginPopup(sub_id.ptr, c.ImGuiWindowFlags_NoMove)) return false;
    // hovering another row of the parent closes the submenu
    if (c.igIsMouseHoveringRect(parent_min, parent_max, false) and !c.igIsMouseHoveringRect(row, row_max, false)) c.igCloseCurrentPopup();
    return true;
}

/// Glow / outline of the target's first atom in `layer`, as the percentage the command takes.
fn targetAttrPercent(scene: *const Scene, attr: structure.Structure.Attr, layer: structure.Layer) u8 {
    const t = targetAtom(scene) orelse return 0;
    const g: u32 = scene.models.items[t.model].layerAttr(attr, layer)[t.atom];
    return @intCast((g * 100 + 127) / 255);
}

/// Options menu (⋯) of the representation rows: Atom has atom style, glow and outline, Cartoon and
/// Surface have glow and outline, Labels has what to label and the text size.
/// Colors and schemes live in the swatch's picker. Every choice runs one command.
fn drawReprMenu(ctx: *Context) void {
    const s = ctx.scale;
    const st = ctx.state;
    const i = st.repr_menu orelse return;
    const layer: structure.Layer = @enumFromInt(@min(i, structure.layer_names.len - 1));
    c.igPushStyleVar_Vec2(c.ImGuiStyleVar_WindowPadding, w.v2(0, 2 * s));
    c.igPushStyleColor_Vec4(c.ImGuiCol_PopupBg, theme.vec4(theme.panel_bg, 1));
    c.igPushStyleColor_Vec4(c.ImGuiCol_Border, theme.vec4(theme.border, 1));
    defer {
        c.igPopStyleColor(2);
        c.igPopStyleVar(1);
    }
    const menu_w = 150 * s;
    const item: w.ButtonStyle = .{ .pad_x = 10, .min_width = 150, .height = theme.bar_h, .rounding = 0, .align_x = 0, .bg_hover = theme.btn_hover_bg };
    const sub_item: w.ButtonStyle = .{ .pad_x = 26, .min_width = 140, .height = theme.bar_h, .rounding = 0, .align_x = 0, .bg_hover = theme.btn_hover_bg };
    c.igSetNextWindowPos(st.repr_menu_pos, c.ImGuiCond_Appearing, w.v2(1, 0));
    if (!c.igBeginPopup("##repr-menu", c.ImGuiWindowFlags_NoMove)) return;
    defer c.igEndPopup();
    var close_all = false;
    var ib: [32]u8 = undefined;
    var cb: [96]u8 = undefined;
    const check = struct {
        fn draw(r: w.Vec2, sc: f32) void {
            w.icon(c.igGetWindowDrawList(), .check, w.v2(r.x + 8 * sc, r.y + (theme.bar_h * sc - 12 * sc) / 2), 12 * sc, theme.col32(theme.accent, 255), sc);
        }
    };
    if (layer == .atom) {
        if (subMenuRow("##rm-style", "##rm-style-sub", "atom style", item, menu_w, s)) {
            for (std.enums.values(AtomStyle), 0..) |style, k| {
                const r = c.igGetCursorScreenPos();
                if (w.button(w.fmtZ(&ib, "##rm-style-{d}", .{k}), atom_style_labels[k], sub_item, s)) {
                    st.atom_style = style;
                    // the chosen style replaces the other atom styles on the target
                    _ = ctx.engine.run(.gui, w.fmtZ(&cb, "hide atoms; show {s}", .{@tagName(style)}));
                    close_all = true;
                    c.igCloseCurrentPopup();
                }
                if (style == st.atom_style) check.draw(r, s);
            }
            c.igEndPopup();
        }
    }
    if (layer != .labels) {
        if (subMenuRow("##rm-glow", "##rm-glow-sub", "glow", item, menu_w, s)) {
            const current = targetAttrPercent(ctx.scene, .glow, layer);
            const levels = [_]u8{ 0, 25, 50, 75, 100 };
            for (levels, 0..) |pct, k| {
                var lb: [12]u8 = undefined;
                const r = c.igGetCursorScreenPos();
                const text: []const u8 = if (pct == 0) "off" else w.fmtZ(&lb, "{d} %", .{pct});
                if (w.button(w.fmtZ(&ib, "##rm-glow-{d}", .{k}), text, sub_item, s)) {
                    // the target is the selection when there is one (the command's default)
                    _ = ctx.engine.run(.gui, w.fmtZ(&cb, "glow {d} {s}", .{ pct, layer.name() }));
                    close_all = true;
                    c.igCloseCurrentPopup();
                }
                if (pct == current) check.draw(r, s);
            }
            c.igEndPopup();
        }
    }
    if (layer != .labels) {
        if (subMenuRow("##rm-outline", "##rm-outline-sub", "outline", item, menu_w, s)) {
            const current = targetAttrPercent(ctx.scene, .outline, layer);
            const choices = [_][]const u8{ "off", "on" };
            for (choices, 0..) |text, k| {
                const r = c.igGetCursorScreenPos();
                if (w.button(w.fmtZ(&ib, "##rm-outline-{d}", .{k}), text, sub_item, s)) {
                    _ = ctx.engine.run(.gui, w.fmtZ(&cb, "outline {s} {s}", .{ text, layer.name() }));
                    close_all = true;
                    c.igCloseCurrentPopup();
                }
                if ((current > 0) == (k == 1)) check.draw(r, s);
            }
            c.igEndPopup();
        }
    }
    if (layer == .labels) {
        if (subMenuRow("##rm-label", "##rm-label-sub", "label", item, menu_w, s)) {
            for (std.enums.values(LabelMode), 0..) |mode, k| {
                const r = c.igGetCursorScreenPos();
                if (w.button(w.fmtZ(&ib, "##rm-label-{d}", .{k}), @tagName(mode), sub_item, s)) {
                    st.label_mode = mode;
                    _ = ctx.engine.run(.gui, w.fmtZ(&cb, "label {s}", .{@tagName(mode)}));
                    close_all = true;
                    c.igCloseCurrentPopup();
                }
                if (mode == st.label_mode) check.draw(r, s);
            }
            c.igEndPopup();
        }
    }
    if (layer == .labels) {
        if (subMenuRow("##rm-size", "##rm-size-sub", "size", item, menu_w, s)) {
            const current = ctx.settings.getKey("render.label_size").?.integer;
            const sizes = [_]i64{ 12, 14, 18, 24, 32 };
            for (sizes, 0..) |px, k| {
                var lb: [12]u8 = undefined;
                const r = c.igGetCursorScreenPos();
                if (w.button(w.fmtZ(&ib, "##rm-size-{d}", .{k}), w.fmtZ(&lb, "{d} px", .{px}), sub_item, s)) {
                    _ = ctx.engine.run(.gui, w.fmtZ(&cb, "setting render.label_size {d}", .{px}));
                    close_all = true;
                    c.igCloseCurrentPopup();
                }
                if (px == current) check.draw(r, s);
            }
            c.igEndPopup();
        }
    }
    if (close_all) c.igCloseCurrentPopup();
}

fn drawViewPanel(ctx: *Context) void {
    const s = ctx.scale;
    const st = ctx.state;
    const scene = ctx.scene;
    const x0 = c.igGetCursorScreenPos().x;
    const x1 = x0 + c.igGetContentRegionAvail().x;
    var y = c.igGetCursorScreenPos().y;
    const pad = theme.dock_pad * s;
    const gap = grid_gap * s;
    var cb: [192]u8 = undefined;
    var id_buf: [48]u8 = undefined;
    const dl = c.igGetWindowDrawList();

    // --- Selection: what the rows below act on
    y = sectionTitle(ctx, x0, y, "Selection");
    {
        var n_sel: usize = 0;
        for (scene.models.items) |m| n_sel += m.selectedCount();
        const h = 32 * s;
        c.ImDrawList_AddRectFilled(dl, w.v2(x0, y), w.v2(x1, y + h), theme.col32(theme.panel_bg, 255), theme.radius * s, 0);
        c.ImDrawList_AddRect(dl, w.v2(x0, y), w.v2(x1, y + h), theme.col32(theme.border, 255), theme.radius * s, 1, 0);
        var nb: [48]u8 = undefined;
        const summary: []const u8 = if (n_sel > 0) w.fmtZ(&nb, "{d} atoms selected", .{n_sel}) else "all atoms";
        const ts = w.textSize(summary);
        c.ImDrawList_AddText_Vec2(dl, w.v2(x0 + 10 * s, y + (h - ts.y) / 2), theme.col32(if (n_sel > 0) theme.text_strong else theme.text_muted, 255), summary.ptr, summary.ptr + summary.len);
        if (n_sel > 0) {
            c.igSetCursorScreenPos(w.v2(x1 - 4 * s - 24 * s, y + (h - 22 * s) / 2));
            if (w.iconButton("##sel-clear", .close, false, .{ .w = 24, .h = 22, .icon_size = 13 }, s)) _ = ctx.engine.run(.gui, "select clear");
            if (w.itemTooltip(ctx.font_ui, "Clear the selection")) ctx.keep_awake = true;
        }
        y += h + gap + 2 * s;
        // quick picks in a wrapping row, then chain ▸
        const quick = [_][2][]const u8{
            .{ "all", "select all" },         .{ "protein", "select protein" }, .{ "ligand", "select ligand" },
            .{ "nucleic", "select nucleic" }, .{ "solvent", "select solvent" },
        };
        var x = x0;
        const row_h = 26 * s;
        for (quick, 0..) |q, i| {
            const bw = w.buttonWidth(q[0], pillStyle(), s);
            if (x + bw > x1 and x > x0) {
                x = x0;
                y += row_h + gap;
            }
            c.igSetCursorScreenPos(w.v2(x, y));
            if (w.button(w.fmtZ(&id_buf, "##sel-{d}", .{i}), q[0], pillStyle(), s)) _ = ctx.engine.run(.gui, q[1]);
            x += bw + gap;
        }
        var chain_style = pillStyle();
        chain_style.pad_x = 10;
        const chain_w = w.buttonWidth("chain", chain_style, s) + 14 * s;
        if (x + chain_w > x1 and x > x0) {
            x = x0;
            y += row_h + gap;
        }
        c.igSetCursorScreenPos(w.v2(x, y));
        chain_style.min_width = chain_w / s;
        chain_style.align_x = 0;
        if (w.button("##sel-chain", "chain", chain_style, s)) _ = c.igOpenPopup_Str("##chain-menu", 0);
        w.icon(dl, .chevron_down, w.v2(x + chain_w - 10 * s - 10 * s, y + (row_h - 10 * s) / 2), 10 * s, theme.col32(theme.text_soft, 255), s);
        c.igSetNextWindowPos(w.v2(x, y + row_h), c.ImGuiCond_Always, w.v2(0, 0));
        c.igPushStyleVar_Vec2(c.ImGuiStyleVar_WindowPadding, w.v2(0, 2 * s));
        c.igPushStyleColor_Vec4(c.ImGuiCol_PopupBg, theme.vec4(theme.panel_bg, 1));
        c.igPushStyleColor_Vec4(c.ImGuiCol_Border, theme.vec4(theme.border, 1));
        if (c.igBeginPopup("##chain-menu", c.ImGuiWindowFlags_NoMove)) {
            var lb: [48]u8 = undefined;
            var k: usize = 0;
            for (scene.models.items, 0..) |m, mi| {
                for (m.chains) |*ch| {
                    const label = if (scene.models.items.len > 1) w.fmtZ(&lb, "#{d}/{s}", .{ mi + 1, ch.name() }) else w.fmtZ(&lb, "/{s}", .{ch.name()});
                    if (w.button(w.fmtZ(&id_buf, "##chain-{d}", .{k}), label, .{ .pad_x = 10, .min_width = 120, .height = theme.bar_h, .rounding = 0, .align_x = 0, .bg_hover = theme.btn_hover_bg, .verbatim = true }, s)) {
                        _ = ctx.engine.run(.gui, w.fmtZ(&cb, "select {s}", .{label}));
                        c.igCloseCurrentPopup();
                    }
                    k += 1;
                }
            }
            if (k == 0) {
                c.igSetCursorPosX(c.igGetCursorPosX() + 10 * s);
                w.textColored(theme.text_dim, "no chains");
            }
            c.igEndPopup();
        }
        c.igPopStyleColor(2);
        c.igPopStyleVar(1);
        y += row_h + gap;
        if (lineField("##sel-spec", "/A:35-39 or :HEM", &st.spec_input, x0, y, x1 - x0, true, ctx)) {
            const text = std.mem.trim(u8, std.mem.sliceTo(&st.spec_input, 0), " ");
            if (text.len > 0) _ = ctx.engine.run(.gui, w.fmtZ(&cb, "select {s}", .{text}));
        }
        y += cell_h * s;
    }
    y = sectionEnd(x0, x1, y, pad, s);

    // --- Representations: one row each, acting on the target
    y = sectionTitle(ctx, x0, y, "Representations");
    {
        const row_h = 36 * s;
        for (std.enums.values(structure.Layer)) |layer| {
            reprRow(ctx, layer, x0, y, x1 - x0);
            y += row_h + 4 * s;
        }
        y -= 4 * s;
        if (st.repr_menu_open) {
            // test hook: open the first row's menu
            st.repr_menu_open = false;
            st.repr_menu_pos = w.v2(x1 - 4 * s, y - 3 * row_h);
            _ = c.igOpenPopup_Str("##repr-menu", 0);
        }
        drawReprMenu(ctx);
    }
    y = sectionEnd(x0, x1, y, pad, s);

    // --- Scene: background, effects, camera
    y = sectionTitle(ctx, x0, y, "Scene");
    {
        const label_w = 80 * s;
        const row_h = cell_h * s;
        const lh = c.igGetTextLineHeight();
        // background: swatch + hex field (the field follows the scene while not being edited)
        c.igSetCursorScreenPos(w.v2(x0, y + (row_h - lh) / 2));
        w.textColored(theme.text_muted, "Background");
        const bg: theme.Rgb = .{ .r = scene.view.bg[0], .g = scene.view.bg[1], .b = scene.view.bg[2] };
        c.igSetCursorScreenPos(w.v2(x0 + label_w, y + (row_h - 22 * s) / 2));
        if (w.swatch("##bg-swatch", bg, 22, s)) {
            st.picker.show("Background", "set bg ", scene.view.bg, w.v2(c.igGetItemRectMin().x, c.igGetItemRectMax().y + 6 * s));
        }
        if (!c.igIsItemActive()) {
            var hb: [7]u8 = undefined;
            const hex = color_mod.hex(&hb, scene.view.bg);
            if (!std.mem.eql(u8, std.mem.sliceTo(&st.bg_hex, 0), hex)) {
                @memset(&st.bg_hex, 0);
                @memcpy(st.bg_hex[0..hex.len], hex);
            }
        }
        if (lineField("##bg-hex", "#000000", &st.bg_hex, x0 + label_w + 30 * s, y, x1 - x0 - label_w - 30 * s, true, ctx)) {
            if (color_mod.parse(std.mem.sliceTo(&st.bg_hex, 0)) != null) _ = ctx.engine.run(.gui, w.fmtZ(&cb, "set bg {s}", .{std.mem.sliceTo(&st.bg_hex, 0)}));
        }
        y += row_h + gap + 2 * s;
        // effects: one row each (name, on / off switch, ⋯ options)
        c.igSetCursorScreenPos(w.v2(x0, y + (row_h - lh) / 2));
        w.textColored(theme.text_muted, "Effects");
        const fx_row_h = 32 * s;
        for (0..fx_names.len) |i| {
            fxRow(ctx, i, x0 + label_w, y, x1 - x0 - label_w, fx_row_h);
            y += fx_row_h + 4 * s;
        }
        y -= 4 * s;
        if (st.fx_menu_open) {
            // test hook: open the first row's menu
            st.fx_menu_open = false;
            st.fx_menu_pos = w.v2(x1 - 4 * s, y - 4 * (fx_row_h + 4 * s));
            _ = c.igOpenPopup_Str("##fx-menu", 0);
        }
        drawFxMenu(ctx);
        y += gap + 2 * s;
        // camera projection
        c.igSetCursorScreenPos(w.v2(x0, y + (row_h - lh) / 2));
        w.textColored(theme.text_muted, "Camera");
        const g2 = Grid.init(x0 + label_w, x1, 2, s);
        const ortho = scene.camera.ortho;
        if (toggleCell("##proj-0", "perspective", !ortho, g2.x(0), y, g2.cell_w, s)) _ = ctx.engine.run(.gui, "set projection perspective");
        if (toggleCell("##proj-1", "orthographic", ortho, g2.x(1), y, g2.cell_w, s)) _ = ctx.engine.run(.gui, "set projection orthographic");
        y += row_h;
    }
    c.igSetCursorScreenPos(w.v2(x0, y));
    c.igDummy(w.v2(0, pad));
}

/// Space below a section and a rule across the dock. Returns the y of the next title.
fn sectionEnd(x0: f32, x1: f32, y: f32, pad: f32, s: f32) f32 {
    w.hline(x0 - pad, x1 + pad, y + 12 * s, theme.border);
    return y + 12 * s + 1 + 10 * s;
}

/// ".row": name (mono) over a muted description, an action button at the right. Hover tints the row.
fn drawListRows(ctx: *Context, rows: []const [3][]const u8, action: []const u8) void {
    const s = ctx.scale;
    var id_buf: [48]u8 = undefined;
    const x0 = c.igGetCursorScreenPos().x;
    const x1 = x0 + c.igGetContentRegionAvail().x;
    var y = c.igGetCursorScreenPos().y;
    const line_h = c.igGetTextLineHeight();
    const row_h = @max(theme.row_h * s, 2 * line_h + 8 * s);
    for (rows, 0..) |row, i| {
        const hovered = c.igIsMouseHoveringRect(w.v2(x0, y), w.v2(x1, y + row_h), true);
        if (hovered) w.rect(w.v2(x0, y), w.v2(x1, y + row_h), theme.row_hover_bg, 255, 0);
        c.igSetCursorScreenPos(w.v2(x0 + 6 * s, y + 3 * s));
        w.pushFont(ctx.font_mono, theme.font_mono);
        w.textSlice(row[0]);
        w.popFont();
        c.igSetCursorScreenPos(w.v2(x0 + 6 * s, y + 3 * s + line_h + 1 * s));
        w.pushFont(ctx.font_ui, theme.font_small);
        c.igPushClipRect(w.v2(x0, y), w.v2(x1 - 70 * s, y + row_h), true);
        w.textColored(theme.text_muted, row[1]);
        c.igPopClipRect();
        w.popFont();
        const bw = w.buttonWidth(action, .{ .pad_x = 10 }, s);
        c.igSetCursorScreenPos(w.v2(x1 - 6 * s - bw, y + (row_h - theme.chip_h * s) / 2));
        if (w.outlineButton(w.fmtZ(&id_buf, "##row-{s}-{d}", .{ action, i }), action, s)) {
            _ = ctx.engine.run(.gui, row[2]);
        }
        y += row_h;
    }
    c.igSetCursorScreenPos(w.v2(x0, y + 8 * s));
}

fn drawAnalysisPanel(ctx: *Context) void {
    const s = ctx.scale;
    const st = ctx.state;
    const eng = ctx.engine;
    const x0 = c.igGetCursorScreenPos().x;
    const x1 = x0 + c.igGetContentRegionAvail().x;
    var y = c.igGetCursorScreenPos().y;
    const line_h = c.igGetTextLineHeight();
    const row_h = @max(theme.row_h * s, 2 * line_h + 8 * s);
    var id_buf: [32]u8 = undefined;
    var nb: [16]u8 = undefined;
    for (std.enums.values(AnalysisKind)) |k| {
        const open_count = eng.s.pagesOfKind(k);
        // analysis_active is app-wide while pages are per tab: a `tab`/`open x.zms` from the
        // status bar can leave it past the end before drawCenter clamps it
        const on = if (st.analysis_active) |a| a < eng.s.pages.items.len and eng.s.pages.items[a].kind == k else false;
        c.igSetCursorScreenPos(w.v2(x0, y));
        const clicked = c.igInvisibleButton(w.fmtZ(&id_buf, "##an-row-{d}", .{@backingInt(k)}), w.v2(x1 - x0, row_h), 0);
        if (on) w.rect(w.v2(x0, y), w.v2(x1, y + row_h), theme.chip_on_bg, 255, 0) else if (c.igIsItemHovered(0)) w.rect(w.v2(x0, y), w.v2(x1, y + row_h), theme.row_hover_bg, 255, 0);
        c.igSetCursorScreenPos(w.v2(x0 + 6 * s, y + 3 * s));
        w.textColored(if (on) theme.text_strong else theme.text, k.title());
        if (open_count > 0) {
            c.igSameLine(0, 8 * s);
            w.pushFont(ctx.font_ui, theme.font_tiny);
            w.textColored(theme.text_dim, w.fmtZ(&nb, "{d} open", .{open_count}));
            w.popFont();
        }
        c.igSetCursorScreenPos(w.v2(x0 + 6 * s, y + 3 * s + line_h + 1 * s));
        w.pushFont(ctx.font_ui, theme.font_small);
        c.igPushClipRect(w.v2(x0, y), w.v2(x1 - 34 * s, y + row_h), true);
        w.textColored(theme.text_muted, k.blurb());
        c.igPopClipRect();
        w.popFont();
        // SASA is computed by zsasa: its repository, one click away
        if (k == .sasa) {
            c.igSetCursorScreenPos(w.v2(x1 - 30 * s, y + (row_h - 22 * s) / 2));
            if (w.iconButton("##an-zsasa-gh", .link, false, .{ .w = 24, .h = 22, .icon_size = 15 }, s)) openZsasa(ctx);
            if (w.itemTooltip(ctx.font_ui, "zsasa (github.com/N283T/zsasa)")) ctx.keep_awake = true;
        }
        if (clicked and !c.igIsItemHovered(0)) {
            // every click opens another page of this analysis
            if (eng.s.openPage(ctx.gpa, k)) |idx| {
                st.analysis_active = idx;
                st.settings_active = false;
                st.theme_active = false;
            } else |e| log.err("analysis page: {s}", .{@errorName(e)});
        }
        y += row_h;
    }
    c.igSetCursorScreenPos(w.v2(x0, y));
    c.igDummy(w.v2(0, 4 * s));
}

fn drawPluginPanel(ctx: *Context) void {
    const s = ctx.scale;
    const mgr = ctx.plugins;
    var id_buf: [64]u8 = undefined;
    var cb: [1100]u8 = undefined;
    const x0 = c.igGetCursorScreenPos().x;
    const x1 = x0 + c.igGetContentRegionAvail().x;
    var y = c.igGetCursorScreenPos().y;
    const line_h = c.igGetTextLineHeight();
    const row_h = @max(theme.row_h * s, 2 * line_h + 8 * s);
    if (mgr.plugins.items.len == 0) {
        c.igSetCursorScreenPos(w.v2(x0 + 6 * s, y + 6 * s));
        w.textColored(theme.text_muted, if (mgr.runtime_ok) "No plugins installed." else "Plugin runtime unavailable.");
        y += row_h;
    }
    for (mgr.plugins.items, 0..) |p, i| {
        const status = p.getStatus();
        if (c.igIsMouseHoveringRect(w.v2(x0, y), w.v2(x1, y + row_h), true)) w.rect(w.v2(x0, y), w.v2(x1, y + row_h), theme.row_hover_bg, 255, 0);
        c.igSetCursorScreenPos(w.v2(x0 + 6 * s, y + 3 * s));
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
        for (actions) |label| actions_w += w.buttonWidth(label, .{ .pad_x = 10 }, s) + 6 * s;
        c.igSetCursorScreenPos(w.v2(x0 + 6 * s, y + 3 * s + line_h + 1 * s));
        w.pushFont(ctx.font_ui, theme.font_small);
        c.igPushClipRect(w.v2(x0, y), w.v2(x1 - actions_w - 6 * s, y + row_h), true);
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
        var bx = x1 - 6 * s;
        for (actions, 0..) |label, k| {
            const bw = w.buttonWidth(label, .{ .pad_x = 10 }, s);
            bx -= bw;
            c.igSetCursorScreenPos(w.v2(bx, y + (row_h - theme.chip_h * s) / 2));
            if (w.outlineButton(w.fmtZ(&id_buf, "##plugin-{d}-{d}", .{ i, k }), label, s)) {
                const sub: []const u8 = if (std.mem.eql(u8, label, "allow")) "approve" else label;
                _ = ctx.engine.run(.gui, w.fmtZ(&cb, "plugin {s} {s}", .{ sub, p.name() }));
                return; // the list may have changed
            }
            bx -= 6 * s;
        }
        y += row_h;
        // the plugin's panel widgets
        if (status == .ready and p.panel.items.len > 0) {
            y += 4 * s;
            for (p.panel.items, 0..) |*widget, k| {
                c.igSetCursorScreenPos(w.v2(x0 + 12 * s, y));
                switch (widget.*) {
                    .label => |t| {
                        c.igPushTextWrapPos(x1 - 6 * s - c.igGetWindowPos().x);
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
                        c.igSetNextItemWidth(@min(220 * s, x1 - 6 * s - c.igGetCursorScreenPos().x));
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
            w.hline(x0, x1, y - 1, theme.border_soft);
        }
    }
    c.igSetCursorScreenPos(w.v2(x0 + 6 * s, y + 10 * s));
    if (w.outlineButton("##plugin-reload-all", "rescan plugins folder", s)) _ = ctx.engine.run(.gui, "plugin rescan");
    c.igSameLine(0, 6 * s);
    if (w.outlineButton("##plugin-list", "list", s)) _ = ctx.engine.run(.gui, "plugin list");
    c.igSetCursorScreenPos(w.v2(x0, c.igGetItemRectMax().y));
    c.igDummy(w.v2(0, 10 * s));
}

// ---------------------------------------------------------------- terminal / log panels

/// A search line at the top of a panel (editor bg, bottom border, magnifier). `trailing`
/// is drawn muted at the right end (e.g. a match count). Returns true when Enter was pressed.
fn drawSearchBar(ctx: *Context, p0: w.Vec2, p1: w.Vec2, id: [:0]const u8, hint: [:0]const u8, buf: []u8, trailing: []const u8) bool {
    const s = ctx.scale;
    w.rect(p0, p1, theme.field_bg, 255, 0);
    w.hline(p0.x, p1.x, p1.y - 1, theme.border);
    const dl = c.igGetWindowDrawList();
    w.icon(dl, .search, w.v2(p0.x + 10 * s, p0.y + ((p1.y - p0.y) - 14 * s) / 2), 14 * s, theme.col32(theme.text_muted, 255), s);
    w.pushFont(ctx.font_mono, theme.font_mono);
    defer w.popFont();
    var right = p1.x - 8 * s;
    if (trailing.len > 0) {
        const tw = w.textSize(trailing).x;
        right -= tw + 6 * s;
        c.igSetCursorScreenPos(w.v2(right + 6 * s, p0.y + ((p1.y - p0.y) - c.igGetTextLineHeight()) / 2));
        w.textColored(theme.text_dim, trailing);
    }
    const field_x0 = p0.x + 30 * s;
    c.igSetCursorScreenPos(w.v2(field_x0, p0.y + ((p1.y - p0.y) - c.igGetFrameHeight()) / 2));
    c.igSetNextItemWidth(@max(40 * s, right - field_x0));
    c.igPushStyleColor_Vec4(c.ImGuiCol_FrameBg, theme.vec4(theme.field_bg, 0));
    c.igPushStyleColor_Vec4(c.ImGuiCol_FrameBgHovered, theme.vec4(theme.field_bg, 0));
    c.igPushStyleColor_Vec4(c.ImGuiCol_FrameBgActive, theme.vec4(theme.field_bg, 0));
    defer c.igPopStyleColor(3);
    return c.igInputTextWithHint(id, hint, buf.ptr, buf.len, c.ImGuiInputTextFlags_EnterReturnsTrue, null, null);
}

/// The sequence panel: a search line (one-letter pattern, X = any; Enter selects the matches)
/// over the chains.
fn drawSequencePanel(ctx: *Context, p0: w.Vec2, p1: w.Vec2) void {
    const s = ctx.scale;
    const st = ctx.state;
    const input_h = theme.input_h * s;
    const query = std.mem.sliceTo(&st.seq_search, 0);
    var tb: [32]u8 = undefined;
    const trailing = if (query.len > 0) w.fmtZ(&tb, "{d} match(es)", .{st.seq.match_count}) else "";
    const enter = drawSearchBar(ctx, p0, w.v2(p1.x, p0.y + input_h), "##seqsearch", "search sequence (e.g. GXGXXG)", &st.seq_search, trailing);
    c.igSetCursorScreenPos(w.v2(p0.x, p0.y + input_h));
    c.igPushStyleVar_Vec2(c.ImGuiStyleVar_WindowPadding, w.v2(theme.dock_pad * s, theme.dock_pad * s));
    if (c.igBeginChild_Str("##seq-body", w.v2(p1.x - p0.x, @max(1, p1.y - input_h - p0.y)), c.ImGuiChildFlags_AlwaysUseWindowPadding, child_flags)) {
        var sctx: sequence.Context = .{ .engine = ctx.engine, .scene = ctx.scene, .picker = &st.picker, .state = &st.seq, .font_mono = ctx.font_mono, .font_ui = ctx.font_ui, .scale = s, .search = query, .select_matches = enter };
        sequence.draw(&sctx);
        if (sctx.keep_awake) ctx.keep_awake = true;
    }
    c.igEndChild();
    c.igPopStyleVar(1);
}

/// The command line (status bar): `>` prompt and the input with history / completion.
/// `x0..x1` is the horizontal room, `y0..y1` the bar's height; the field is centered vertically.
fn drawCommandField(ctx: *Context, x0: f32, x1: f32, y0: f32, y1: f32) void {
    const s = ctx.scale;
    const st = ctx.state;
    w.pushFont(ctx.font_mono, theme.font_code);
    defer w.popFont();
    c.igPushStyleVar_Vec2(c.ImGuiStyleVar_FramePadding, w.v2(4 * s, 2 * s));
    defer c.igPopStyleVar(1);
    c.igSetCursorScreenPos(w.v2(x0, y0 + ((y1 - y0) - c.igGetTextLineHeight()) / 2));
    w.textColored(theme.text_muted, ">");
    const field_x0 = c.igGetItemRectMax().x + 6 * s;
    c.igSetCursorScreenPos(w.v2(field_x0, y0 + ((y1 - y0) - c.igGetFrameHeight()) / 2));
    c.igSetNextItemWidth(@max(40 * s, x1 - field_x0));
    c.igPushStyleColor_Vec4(c.ImGuiCol_FrameBg, theme.vec4(theme.app_bg, 0));
    c.igPushStyleColor_Vec4(c.ImGuiCol_FrameBgHovered, theme.vec4(theme.app_bg, 0));
    c.igPushStyleColor_Vec4(c.ImGuiCol_FrameBgActive, theme.vec4(theme.app_bg, 0));
    defer c.igPopStyleColor(3);
    if (st.focus_input) {
        c.igSetKeyboardFocusHere(0);
        st.focus_input = false;
    }
    const flags: c_int = c.ImGuiInputTextFlags_EnterReturnsTrue | c.ImGuiInputTextFlags_CallbackHistory | c.ImGuiInputTextFlags_CallbackCompletion;
    const submitted = io_shim.zm_input_text("##input", "color /A:10-50 red", &st.input, st.input.len, flags, inputCallback, ctx);
    if (submitted) {
        c.igSetKeyboardFocusHere(-1);
        submitCommand(ctx);
    }
}

/// The terminal panel: the OS shell.
fn drawShellPanel(ctx: *Context, p0: w.Vec2, p1: w.Vec2) void {
    const s = ctx.scale;
    w.rect(p0, p1, theme.field_bg, 255, 0);
    c.igSetCursorScreenPos(p0);
    c.igPushStyleVar_Vec2(c.ImGuiStyleVar_WindowPadding, w.v2(10 * s, 8 * s));
    if (c.igBeginChild_Str("##shell-body", w.v2(p1.x - p0.x, @max(1, p1.y - p0.y)), c.ImGuiChildFlags_AlwaysUseWindowPadding, child_flags | c.ImGuiWindowFlags_NoScrollbar | c.ImGuiWindowFlags_NoScrollWithMouse)) {
        drawShell(ctx);
    }
    c.igEndChild();
    c.igPopStyleVar(1);
}

/// The command panel: the log (commands, results, messages) with the filter line on top;
/// the command input is the status bar's.
fn drawLogPanel(ctx: *Context, p0: w.Vec2, p1: w.Vec2) void {
    const s = ctx.scale;
    const input_h = theme.input_h * s;
    _ = drawSearchBar(ctx, p0, w.v2(p1.x, p0.y + input_h), "##logfilter", "filter log", &ctx.state.log_filter, "");
    c.igSetCursorScreenPos(w.v2(p0.x, p0.y + input_h));
    c.igPushStyleVar_Vec2(c.ImGuiStyleVar_WindowPadding, w.v2(12 * s, 10 * s));
    if (c.igBeginChild_Str("##log-body", w.v2(p1.x - p0.x, @max(1, p1.y - input_h - p0.y)), c.ImGuiChildFlags_AlwaysUseWindowPadding, child_flags)) {
        drawLogLines(ctx);
    }
    c.igEndChild();
    c.igPopStyleVar(1);
}

fn drawLogLines(ctx: *Context) void {
    const filter = std.mem.sliceTo(&ctx.state.log_filter, 0);
    w.pushFont(ctx.font_mono, theme.font_code);
    c.igPushTextWrapPos(0);
    ctx.log.lock();
    defer ctx.log.unlock();
    for (ctx.log.lines.items) |line| {
        if (filter.len > 0 and !containsIgnoreCase(line.text, filter) and !containsIgnoreCase(line.source.tag(), filter)) continue;
        const col = switch (line.source) {
            .warn => theme.warn_yellow,
            .err => theme.err_red,
            else => theme.text_muted,
        };
        w.textColored(col, line.source.tag());
        c.igSameLine(0, 0);
        w.textSlice(" ");
        c.igSameLine(0, 0);
        w.textColored(if (line.source == .err) theme.err_red else theme.text, line.text);
    }
    c.igPopTextWrapPos();
    w.popFont();
    if (c.igGetScrollY() >= c.igGetScrollMaxY() - 1) c.igSetScrollHereY(1.0);
}

/// Command reference: every registered command (and plugin commands) with usage, summary and examples.
fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn drawShell(ctx: *Context) void {
    const s = ctx.scale;
    const st = ctx.state;
    const term = ctx.terminal orelse {
        w.pushFont(ctx.font_ui, theme.font_small);
        w.textColored(theme.text_muted, "Starting the shell…");
        w.popFont();
        return;
    };
    w.pushFont(ctx.font_mono, theme.font_code);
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
                fg = bg orelse theme.col32(theme.field_bg, 255);
                bg = tmp;
            }
            if (cell.attrs.dim) fg = dimColor(fg);
            if (cell.attrs.bold and cell.fg.set == 0) fg = theme.col32(theme.text_strong, 255);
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
                c.ImDrawList_AddText_Vec2(dl, w.v2(px, py + s), theme.col32(theme.field_bg, 255), &ub, @as([*]const u8, &ub) + un);
            }
        } else {
            c.ImDrawList_AddRect(dl, w.v2(px, py), w.v2(px + cw, py + lh), theme.col32(theme.text, 160), 0, 1, 0);
        }
    }
    if (term.scroll_offset > 0) {
        var sb: [48]u8 = undefined;
        const text = w.fmtZ(&sb, "[{d} rows back]", .{term.scroll_offset});
        const ts = w.textSize(text);
        c.ImDrawList_AddRectFilled(dl, w.v2(origin.x + size.x - ts.x - 12 * s, origin.y), w.v2(origin.x + size.x, origin.y + ts.y + 4 * s), theme.col32(theme.app_bg, 230), 0, 0);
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

/// InputText callback: history (Up/Down) and completion (Tab) for the command input.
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

fn submitCommand(ctx: *Context) void {
    const st = ctx.state;
    const text = std.mem.sliceTo(&st.input, 0);
    const trimmed = std.mem.trim(u8, text, " \t");
    if (trimmed.len > 0) _ = ctx.engine.run(.cmd, trimmed);
    st.history_pos = null;
    @memset(&st.input, 0);
}

// ---------------------------------------------------------------- center: model tabs + 3D view

/// The only session is blank (no model, nothing loading, no analysis page): the strip shows no
/// tab for it and the view shows the placeholder (drawEmptyView), so the app starts "with no
/// tab open". The session still exists underneath: `open` and the Open button fill it.
fn blankOnly(ctx: *const Context) bool {
    if (ctx.tabs.len != 1) return false;
    const t = ctx.tabs[0];
    return t.models == 0 and t.loading == null and ctx.engine.s.pages.items.len == 0;
}

fn drawCenter(ctx: *Context, p0: w.Vec2, p1: w.Vec2) void {
    const s = ctx.scale;
    const st = ctx.state;
    const eng = ctx.engine;
    const blank = blankOnly(ctx);
    const strip_h = theme.tab_h * s;
    const strip_y1 = p0.y + strip_h;
    w.rect(p0, w.v2(p1.x, strip_y1), theme.panel_bg, 255, 0);

    // a closed dock is only its toggle, at the matching end of the tab strip
    var x = p0.x;
    var strip_x1 = p1.x;
    if (!st.left_open) {
        if (dockToggle(ctx, "##left-toggle", x, p0.y, false, .sidebar_left, true, ctx.font_ui, s)) st.left_open = true;
        x += theme.dock_toggle_w * s;
        w.hline(p0.x, x, strip_y1 - 1, theme.border);
    }
    if (!st.right_open) {
        strip_x1 -= theme.dock_toggle_w * s;
        if (dockToggle(ctx, "##right-toggle", strip_x1, p0.y, false, .sidebar_right, false, ctx.font_ui, s)) st.right_open = true;
    }

    // one tab per session; the active one is black and merges into the view
    var id_buf: [32]u8 = undefined;
    var lb: [96]u8 = undefined;
    c.igPushClipRect(p0, w.v2(strip_x1 - 30 * s, strip_y1), true);
    // a page a command just filled takes the center; a closed page drops out
    if (eng.s.analysis_focus) |k| {
        st.analysis_active = k;
        st.settings_active = false;
        st.theme_active = false;
        eng.s.analysis_focus = null;
    }
    if (st.analysis_active) |k| if (k >= eng.s.pages.items.len) {
        st.analysis_active = null;
    };
    for (ctx.tabs, 0..) |tab, i| {
        if (blank) break;
        if (x >= strip_x1 - 30 * s) break;
        c.igSetCursorScreenPos(w.v2(x, p0.y));
        const shown = if (tab.models == 0 and tab.loading != null) tab.loading.? else tab.name;
        const name = if (shown.len > 28) shown[0..28] else shown;
        const label = if (tab.models > 1) w.fmtZ(&lb, "{s} +{d}", .{ name, tab.models - 1 }) else if (tab.models == 0 and tab.loading != null) w.fmtZ(&lb, "{s} …", .{name}) else w.fmtZ(&lb, "{s}", .{name});
        const tr = w.tab(w.fmtZ(&id_buf, "##tab-{d}", .{i}), label, .molecule, i == ctx.active_tab and !st.settings_active and !st.theme_active and st.analysis_active == null, s);
        const tab_x1 = c.igGetItemRectMax().x;
        if (tr.clicked) {
            st.settings_active = false;
            st.theme_active = false;
            st.analysis_active = null;
            if (i != ctx.active_tab) {
                var cb: [32]u8 = undefined;
                _ = ctx.engine.run(.gui, w.fmtZ(&cb, "tab {d}", .{i + 1}));
            }
        }
        if ((c.igIsItemHovered(0) and c.igIsMouseClicked_Bool(c.ImGuiMouseButton_Right, false)) or (st.tab_menu_open and st.tab_menu == i)) {
            st.tab_menu = i;
            st.tab_menu_open = false;
            st.tab_menu_pos = w.v2(c.igGetItemRectMin().x, strip_y1 - 1);
            _ = c.igOpenPopup_Str("##tab-menu", 0);
        }
        if (st.tab_rename == i and st.tab_rename_focus) st.tab_menu_pos = w.v2(c.igGetItemRectMin().x, strip_y1 - 1);
        if (tr.close or (c.igIsItemHovered(0) and c.igIsMouseClicked_Bool(c.ImGuiMouseButton_Middle, false))) {
            var cb: [32]u8 = undefined;
            _ = ctx.engine.run(.gui, w.fmtZ(&cb, "tab close {d}", .{i + 1}));
            // closing the active tab switches eng.s to another session, whose pages differ
            if (i == ctx.active_tab) st.analysis_active = null;
            break; // the strip changed
        }
        x = tab_x1;
    }
    // analysis pages of the active session ("Contacts", "Contacts (2)", …)
    for (eng.s.pages.items, 0..) |page, k| {
        if (x >= strip_x1 - 30 * s) break;
        c.igSetCursorScreenPos(w.v2(x, p0.y));
        const ord = eng.s.pageOrdinal(k);
        const rl = if (ord > 1) w.fmtZ(&lb, "{s} ({d})", .{ page.kind.title(), ord }) else w.fmtZ(&lb, "{s}", .{page.kind.title()});
        const tr = w.tab(w.fmtZ(&id_buf, "##tab-an-{d}", .{k}), rl, .chart_doc, st.analysis_active == k, s);
        x = c.igGetItemRectMax().x;
        if (tr.clicked) {
            st.analysis_active = k;
            st.settings_active = false;
            st.theme_active = false;
        }
        if (tr.close or (c.igIsItemHovered(0) and c.igIsMouseClicked_Bool(c.ImGuiMouseButton_Middle, false))) {
            eng.s.closePage(ctx.gpa, k);
            if (st.analysis_active) |a| st.analysis_active = if (a == k) null else if (a > k) a - 1 else a;
            break;
        }
    }
    if (st.settings_tab and x < strip_x1 - 30 * s) {
        c.igSetCursorScreenPos(w.v2(x, p0.y));
        const tr = w.tab("##tab-settings", "Settings", .sliders, st.settings_active, s);
        x = c.igGetItemRectMax().x;
        if (tr.clicked) {
            st.settings_active = true;
            st.theme_active = false;
            st.analysis_active = null;
        }
        if (tr.close or (c.igIsItemHovered(0) and c.igIsMouseClicked_Bool(c.ImGuiMouseButton_Middle, false))) {
            st.settings_tab = false;
            st.settings_active = false;
        }
    }
    if (st.theme_tab and x < strip_x1 - 30 * s) {
        c.igSetCursorScreenPos(w.v2(x, p0.y));
        const tr = w.tab("##tab-theme", "Theme", .sliders, st.theme_active, s);
        x = c.igGetItemRectMax().x;
        if (tr.clicked) {
            st.theme_active = true;
            st.settings_active = false;
            st.analysis_active = null;
        }
        if (tr.close or (c.igIsItemHovered(0) and c.igIsMouseClicked_Bool(c.ImGuiMouseButton_Middle, false))) {
            st.theme_tab = false;
            st.theme_active = false;
        }
    }
    c.igPopClipRect();
    drawTabMenu(ctx);
    // remainder of the strip: bottom border and the "+" (new tab, then open a file into it)
    w.hline(x, p1.x, strip_y1 - 1, theme.border);
    c.igSetCursorScreenPos(w.v2(x + 6 * s, p0.y + (strip_h - 1 - 18 * s) / 2));
    if (w.iconButton("##open-tab", .plus, false, .{ .w = 22, .h = 18, .icon_size = 12 }, s)) {
        // with no tab shown the blank session takes the file; otherwise a new tab does
        if (blank or ctx.engine.run(.gui, "tab new").ok) menuAction(ctx, "@open");
    }
    if (w.itemTooltip(ctx.font_ui, if (blank) "Open a file" else "New tab")) ctx.keep_awake = true;

    if (st.settings_active) {
        ctx.view_rect = .{};
        st.settings_win.drawInline(ctx.engine, ctx.settings, &st.picker, ctx.font_ui, ctx.font_mono, s, w.v2(p0.x, strip_y1), p1);
        return;
    }
    if (st.theme_active) {
        ctx.view_rect = .{};
        st.theme_editor.drawInline(ctx.engine, &st.picker, ctx.font_ui, ctx.font_mono, s, w.v2(p0.x, strip_y1), p1);
        return;
    }
    if (st.analysis_active) |k| if (k < eng.s.pages.items.len) {
        ctx.view_rect = .{};
        drawAnalysisPage(ctx, k, w.v2(p0.x, strip_y1), p1);
        return;
    } else {
        st.analysis_active = null;
    };
    if (blank) {
        // no tab: the placeholder fills the center, no model info line
        drawView(ctx, w.v2(p0.x, strip_y1), p1);
        return;
    }
    const info_y0 = p1.y - theme.info_h * s;
    drawView(ctx, w.v2(p0.x, strip_y1), w.v2(p1.x, info_y0));
    drawModelInfo(ctx, w.v2(p0.x, info_y0), p1);
}

/// An analysis page (center tab): title and blurb, the parameters, Run, and the latest table.
fn drawAnalysisPage(ctx: *Context, index: usize, p0: w.Vec2, p1: w.Vec2) void {
    const s = ctx.scale;
    const eng = ctx.engine;
    const page = eng.s.pages.items[index];
    const kind = page.kind;
    w.rect(p0, p1, theme.app_bg, 255, 0);
    const pad = 16 * s;
    const x0 = p0.x + pad;
    const x1 = p1.x - pad;
    var y = p0.y + 14 * s;
    c.igSetCursorScreenPos(w.v2(x0, y));
    w.pushFont(ctx.font_ui, theme.font_ui + 3);
    w.textColored(theme.text_strong, kind.title());
    w.popFont();
    if (kind == .sasa) {
        c.igSameLine(0, 10 * s);
        c.igSetCursorPosY(c.igGetCursorPosY() + 2 * s);
        if (w.iconButton("##an-page-zsasa-gh", .link, false, .{ .w = 24, .h = 22, .icon_size = 15 }, s)) openZsasa(ctx);
        if (w.itemTooltip(ctx.font_ui, "zsasa (github.com/N283T/zsasa) — the SASA engine")) ctx.keep_awake = true;
    }
    y = c.igGetItemRectMax().y + 2 * s;
    c.igSetCursorScreenPos(w.v2(x0, y));
    w.pushFont(ctx.font_ui, theme.font_small);
    w.textColored(theme.text_muted, kind.blurb());
    w.popFont();
    y = c.igGetItemRectMax().y + 12 * s;

    // ---- parameters
    var id_buf: [32]u8 = undefined;
    var cmd: [256]u8 = undefined;
    var cmd_len: usize = 0;
    const spec_text = std.mem.sliceTo(&page.spec, 0);
    const nmodels = ctx.scene.models.items.len;
    switch (kind) {
        .measure => {
            var f = Flow.init(x0, x1, y, s);
            const kinds = [_][]const u8{ "distance", "angle", "dihedral" };
            for (kinds, 0..) |label, i| {
                if (chipFlow(&f, w.fmtZ(&id_buf, "##an-mk-{d}", .{i}), label, page.measure == i, s)) page.measure = @intCast(i);
            }
            y = f.end() + 8 * s;
            y = specField(ctx, page, x0, x1, y, "atoms (the selection when empty; name them with @, e.g. :10@CA | :20@CA)");
            cmd_len = (std.fmt.bufPrint(&cmd, "measure {s} {s}", .{ kinds[page.measure], if (spec_text.len > 0) spec_text else @as([]const u8, "sel") }) catch @as([]const u8, "")).len;
        },
        .hbonds => {
            y = cutoffSlider(ctx, x0, y, "##an-hc", &page.cutoff, 2.5, 4.5, "donor–acceptor cutoff");
            y = specField(ctx, page, x0, x1, y, "atoms involved (the selection, or everything when empty)");
            cmd_len = (std.fmt.bufPrint(&cmd, "hbonds {s}{s}cutoff {d:.1}", .{ spec_text, if (spec_text.len > 0) " " else "", page.cutoff }) catch @as([]const u8, "")).len;
        },
        .contacts => {
            y = cutoffSlider(ctx, x0, y, "##an-cc", &page.cutoff, 3.0, 8.0, "atom–atom cutoff");
            y = specField(ctx, page, x0, x1, y, "atoms to look around (the selection, or everything when empty)");
            cmd_len = (std.fmt.bufPrint(&cmd, "contacts {s}{s}cutoff {d:.1}", .{ spec_text, if (spec_text.len > 0) " " else "", page.cutoff }) catch @as([]const u8, "")).len;
        },
        .superpose => {
            if (page.mobile >= nmodels) page.mobile = @intCast(nmodels -| 1);
            if (page.ref >= nmodels) page.ref = 0;
            var lb2: [16]u8 = undefined;
            for ([_]struct { label: []const u8, which: *u8 }{ .{ .label = "Model to move", .which = &page.mobile }, .{ .label = "Reference", .which = &page.ref } }, 0..) |row, r| {
                y = sectionLabel(x0, y, row.label, s);
                var f = Flow.init(x0, x1, y, s);
                for (0..nmodels) |mi| {
                    if (chipFlow(&f, w.fmtZ(&id_buf, "##an-al-{d}-{d}", .{ r, mi }), w.fmtZ(&lb2, "#{d}", .{mi + 1}), row.which.* == mi, s)) row.which.* = @intCast(mi);
                }
                y = f.end() + 8 * s;
            }
            if (nmodels < 2) {
                c.igSetCursorScreenPos(w.v2(x0, y));
                w.textColored(theme.text_muted, "Open a second model to align (File > Open or `open`).");
                y = c.igGetItemRectMax().y + 8 * s;
            }
            cmd_len = (std.fmt.bufPrint(&cmd, "align #{d} #{d}", .{ page.mobile + 1, page.ref + 1 }) catch @as([]const u8, "")).len;
        },
        .sasa => {
            y = specField(ctx, page, x0, x1, y, "atoms (the selection, or everything when empty)");
            cmd_len = (std.mem.trimEnd(u8, std.fmt.bufPrint(&cmd, "measure sasa {s}", .{spec_text}) catch @as([]const u8, ""), " ")).len;
        },
    }
    // the command the page will run, Run, and the extras
    c.igSetCursorScreenPos(w.v2(x0, y + 4 * s));
    w.pushFont(ctx.font_mono, theme.font_small);
    var cb: [280]u8 = undefined;
    w.textColored(theme.text_dim, w.fmtZ(&cb, "> {s}", .{cmd[0..cmd_len]}));
    w.popFont();
    y = c.igGetItemRectMax().y + 8 * s;
    c.igSetCursorScreenPos(w.v2(x0, y));
    const can_run = kind != .superpose or nmodels >= 2;
    if (w.button("##an-run", "run", .{ .pad_x = 18, .border = theme.chip_on_border, .text = theme.text_strong }, s) and can_run) {
        var line: [256]u8 = undefined;
        eng.s.run_page = index; // the result lands on this page
        _ = eng.run(.gui, w.fmtZ(&line, "{s}", .{cmd[0..cmd_len]}));
        eng.s.run_page = null;
        return; // the page's table changed
    }
    c.igSameLine(0, 8 * s);
    if (kind == .hbonds or kind == .measure) {
        if (w.outlineButton("##an-clear", "clear", s)) _ = eng.run(.gui, if (kind == .hbonds) "hbonds clear" else "measure clear");
        c.igSameLine(0, 8 * s);
    }
    if (page.results) |res| {
        if (w.outlineButton("##an-copy", "copy", s)) copyResults(ctx, res);
    }
    y = c.igGetItemRectMax().y + 12 * s;
    w.hline(x0, x1, y, theme.border_soft);
    y += 1;

    // ---- results
    if (page.results) |res| {
        drawResultTable(ctx, res, x0, x1, y, p1.y - 8 * s);
    } else {
        c.igSetCursorScreenPos(w.v2(x0, y + 12 * s));
        w.textColored(theme.text_muted, "No results yet.");
    }
}

/// Open the zsasa repository in the browser (the SASA numbers come from that library).
fn openZsasa(ctx: *Context) void {
    const url = @import("../core/sasa.zig").repo_url;
    if (!@import("../agent/chat.zig").openBrowser(ctx.gpa, ctx.engine.io, ctx.environ, url)) log.warn("cannot open a browser; the address is {s}", .{url});
    log.info("opened {s}", .{url});
}

/// A one-line specifier field for the analysis pages; returns the y below it.
fn specField(ctx: *Context, page: *@import("../cmd/engine.zig").AnalysisPage, x0: f32, x1: f32, y: f32, hint: [:0]const u8) f32 {
    const s = ctx.scale;
    c.igSetCursorScreenPos(w.v2(x0, y));
    c.igSetNextItemWidth(@min(x1 - x0, 520 * s));
    w.pushFont(ctx.font_mono, theme.font_mono);
    c.igPushStyleColor_Vec4(c.ImGuiCol_FrameBg, theme.vec4(theme.field_bg, 1));
    _ = c.igInputTextWithHint("##an-spec", hint, &page.spec, page.spec.len, 0, null, null);
    c.igPopStyleColor(1);
    w.popFont();
    return c.igGetItemRectMax().y + 8 * s;
}

/// A labelled Å slider for the analysis pages; returns the y below it.
fn cutoffSlider(ctx: *Context, x0: f32, y: f32, id: [:0]const u8, value: *f32, min: f32, max: f32, label: []const u8) f32 {
    const s = ctx.scale;
    c.igSetCursorScreenPos(w.v2(x0, y + 2 * s));
    w.pushFont(ctx.font_ui, theme.font_small);
    w.textColored(theme.text_muted, label);
    w.popFont();
    c.igSameLine(0, 10 * s);
    c.igSetNextItemWidth(200 * s);
    c.igPushStyleColor_Vec4(c.ImGuiCol_FrameBg, theme.vec4(theme.field_bg, 1));
    c.igPushStyleColor_Vec4(c.ImGuiCol_SliderGrab, theme.vec4(theme.text_soft, 1));
    _ = c.igSliderFloat(id, value, min, max, "", c.ImGuiSliderFlags_AlwaysClamp);
    c.igPopStyleColor(2);
    const y1 = c.igGetItemRectMax().y;
    c.igSameLine(0, 8 * s);
    w.pushFont(ctx.font_mono, theme.font_mono);
    var vb: [16]u8 = undefined;
    w.textColored(theme.text, w.fmtZ(&vb, "{d:.1} Å", .{value.*}));
    w.popFont();
    return y1 + 8 * s;
}

/// The rows of a result table in a scrolling region between y0 and y1 (click = `view`).
fn drawResultTable(ctx: *Context, res: *const @import("../cmd/engine.zig").Results, x0: f32, x1: f32, y0: f32, y1: f32) void {
    const s = ctx.scale;
    const eng = ctx.engine;
    c.igSetCursorScreenPos(w.v2(x0, y0));
    c.igPushStyleVar_Vec2(c.ImGuiStyleVar_WindowPadding, w.v2(0, 6 * s));
    defer c.igPopStyleVar(1);
    if (!c.igBeginChild_Str("##result-body", w.v2(x1 - x0, @max(1, y1 - y0)), c.ImGuiChildFlags_AlwaysUseWindowPadding, child_flags)) {
        c.igEndChild();
        return;
    }
    defer c.igEndChild();
    const bx0 = c.igGetCursorScreenPos().x;
    const avail = c.igGetContentRegionAvail().x;
    const bx1 = bx0 + avail;
    var ry = c.igGetCursorScreenPos().y;
    const ncols: usize = res.ncols;
    if (ncols == 0) return;
    var col_x: [5]f32 = undefined;
    for (0..ncols + 1) |k| col_x[k] = bx0 + avail * @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(ncols));
    w.pushFont(ctx.font_ui, theme.font_small);
    for (0..ncols) |k| {
        c.igSetCursorScreenPos(w.v2(col_x[k] + 2 * s, ry));
        w.textColored(theme.text_muted, res.columns[k]);
    }
    w.popFont();
    ry += c.igGetTextLineHeight() + 6 * s;
    w.hline(bx0, bx1, ry, theme.border_soft);
    ry += 3 * s;
    w.pushFont(ctx.font_mono, theme.font_mono);
    const row_h = c.igGetTextLineHeight() + 8 * s;
    var id_buf: [32]u8 = undefined;
    for (res.rows.items, 0..) |row, i| {
        c.igSetCursorScreenPos(w.v2(bx0, ry));
        const clicked = c.igInvisibleButton(w.fmtZ(&id_buf, "##rrow-{d}", .{i}), w.v2(avail, row_h), 0);
        if (c.igIsItemHovered(0)) w.rect(w.v2(bx0, ry), w.v2(bx1, ry + row_h), theme.row_hover_bg, 255, 0);
        if (i % 2 == 1) w.rect(w.v2(bx0, ry), w.v2(bx1, ry + row_h), theme.panel_bg, 120, 0);
        for (0..ncols) |k| {
            c.igSetCursorScreenPos(w.v2(col_x[k] + 4 * s, ry + 4 * s));
            c.igPushClipRect(w.v2(col_x[k], ry), w.v2(col_x[k + 1] - 4 * s, ry + row_h), true);
            w.textSlice(row.cells[k]);
            c.igPopClipRect();
        }
        if (clicked and row.spec.len > 0) {
            var vb: [160]u8 = undefined;
            _ = eng.run(.gui, w.fmtZ(&vb, "view {s}", .{row.spec}));
        }
        ry += row_h;
    }
    w.popFont();
    c.igSetCursorScreenPos(w.v2(bx0, ry));
    c.igDummy(w.v2(0, 4 * s));
}

/// The table as tab-separated text on the clipboard.
fn copyResults(ctx: *Context, res: *const @import("../cmd/engine.zig").Results) void {
    var aw: std.Io.Writer.Allocating = .init(ctx.gpa);
    defer aw.deinit();
    const wtr = &aw.writer;
    for (res.columns[0..res.ncols], 0..) |col, k| wtr.print("{s}{s}", .{ if (k > 0) "\t" else "", col }) catch return;
    wtr.writeAll("\n") catch return;
    for (res.rows.items) |row| {
        for (row.cells[0..res.ncols], 0..) |cell, k| wtr.print("{s}{s}", .{ if (k > 0) "\t" else "", cell }) catch return;
        wtr.writeAll("\n") catch return;
    }
    wtr.writeByte(0) catch return;
    c.igSetClipboardText(@ptrCast(aw.written().ptr));
    log.info("copied {d} row(s) of {s}", .{ res.rows.items.len, res.title });
}

/// "Loading x …" with an indeterminate bar while a file is read on a thread: centered in an
/// empty view, in the top-left corner when models are already shown. No progress is known
/// (parsing has no fixed size), so a segment sweeps the bar.
fn drawLoading(ctx: *Context, p0: w.Vec2, p1: w.Vec2) void {
    const s = ctx.scale;
    const tab = if (ctx.active_tab < ctx.tabs.len) ctx.tabs[ctx.active_tab] else return;
    const name = tab.loading orelse return;
    ctx.keep_awake = true;
    const dl = c.igGetWindowDrawList();
    const scene = ctx.scene;
    const bg: theme.Rgb = .{ .r = scene.view.bg[0], .g = scene.view.bg[1], .b = scene.view.bg[2] };
    const light = theme.luminance(bg) > 0.5;
    const fg = if (light) theme.view_text_on_light else theme.text_soft;
    const empty = scene.models.items.len == 0;
    const bar_w = @as(f32, if (empty) 240 else 140) * s;
    const bar_h = 4 * s;
    var lb: [128]u8 = undefined;
    const pct: u32 = @intFromFloat(@round(tab.progress * 100));
    const text = if (tab.progress > 0)
        w.fmtZ(&lb, "Loading {s} — {s} {d}%", .{ name[0..@min(name.len, 60)], tab.stage, pct })
    else
        w.fmtZ(&lb, "Loading {s} …", .{name[0..@min(name.len, 60)]});
    w.pushFont(ctx.font_ui, if (empty) theme.font_ui else theme.font_small);
    const ts = w.textSize(text);
    const cx = if (empty) (p0.x + p1.x) / 2 else p0.x + 16 * s + bar_w / 2;
    const ty = if (empty) (p0.y + p1.y) / 2 - ts.y else p0.y + 12 * s;
    c.ImDrawList_AddText_Vec2(dl, w.v2(cx - ts.x / 2, ty), theme.col32(fg, 255), text.ptr, text.ptr + text.len);
    w.popFont();
    const by = ty + ts.y + 10 * s;
    const bx0 = cx - bar_w / 2;
    c.ImDrawList_AddRectFilled(dl, w.v2(bx0, by), w.v2(bx0 + bar_w, by + bar_h), theme.col32(fg, 60), bar_h / 2, 0);
    if (tab.progress > 0) {
        // measured progress: the parsers and the bond search report their position
        c.ImDrawList_AddRectFilled(dl, w.v2(bx0, by), w.v2(bx0 + bar_w * @min(1, tab.progress), by + bar_h), theme.col32(theme.accent, 255), bar_h / 2, 0);
        return;
    }
    // nothing measurable yet (reading / downloading): a sweeping segment, 2 s cycle
    const t: f32 = @floatCast(@mod(c.igGetTime(), 2.0) / 2.0);
    const seg = bar_w * 0.3;
    const x = bx0 - seg + (bar_w + seg) * t;
    const sx0 = @max(bx0, x);
    const sx1 = @min(bx0 + bar_w, x + seg);
    if (sx1 > sx0) c.ImDrawList_AddRectFilled(dl, w.v2(sx0, by), w.v2(sx1, by + bar_h), theme.col32(theme.accent, 255), bar_h / 2, 0);
}

/// The line under the 3D view: model name and chain / residue / atom counts.
fn drawModelInfo(ctx: *Context, p0: w.Vec2, p1: w.Vec2) void {
    const s = ctx.scale;
    const scene = ctx.scene;
    w.rect(p0, p1, theme.tab_on_bg, 255, 0);
    w.hline(p0.x, p1.x, p0.y, theme.border_soft);
    w.pushFont(ctx.font_ui, theme.font_small);
    defer w.popFont();
    const line_h = c.igGetTextLineHeight();
    const ty = p0.y + 1 + ((p1.y - p0.y - 1) - line_h) / 2;
    const gap = 16 * s;
    var x = p0.x + 12 * s;
    var buf: [256]u8 = undefined;
    var cb: [64]u8 = undefined;
    var chains: usize = 0;
    var residues: usize = 0;
    for (scene.models.items) |m| {
        chains += m.chains.len;
        residues += m.residues.len;
    }
    const items = [_][]const u8{
        if (scene.models.items.len == 1) w.fmtZ(&buf, "#1 {s}", .{scene.models.items[0].name}) else if (scene.models.items.len > 1) w.fmtZ(&buf, "{d} models", .{scene.models.items.len}) else "no model",
        w.fmtZ(&cb, "{d} chains · {d} residues · {d} atoms", .{ chains, residues, scene.atomCount() }),
    };
    c.igPushClipRect(p0, p1, true);
    defer c.igPopClipRect();
    for (items) |it| {
        c.igSetCursorScreenPos(w.v2(x, ty));
        w.textColored(theme.text_muted, it);
        x = c.igGetItemRectMax().x + gap;
    }
    drawTransport(ctx, x, p1.x - 12 * s, p0.y + 1, p1.y - 1);
}

/// Trajectory controls at the right of the model info line: |◀ ◀ ▶/❚❚ ▶ ▶| , a frame
/// slider (scrubbing previews, release commits one `frame` command) and "k / N".
fn drawTransport(ctx: *Context, x_min: f32, x1: f32, y0: f32, y1: f32) void {
    const s = ctx.scale;
    const eng = ctx.engine;
    const n = eng.frameCount();
    if (n < 2) return;
    const cur = eng.currentFrame();
    const pb = &eng.s.playback;
    if (pb.playing) ctx.keep_awake = true;
    const h = y1 - y0;
    var cb: [48]u8 = undefined;
    var x = x1;

    // "k / N"
    w.pushFont(ctx.font_mono, theme.font_tiny);
    const label = w.fmtZ(&cb, "{d} / {d}", .{ cur + 1, n });
    const tw = w.textSize(label).x;
    x -= tw;
    c.igSetCursorScreenPos(w.v2(x, y0 + (h - c.igGetTextLineHeight()) / 2));
    w.textColored(theme.text_muted, label);
    w.popFont();
    x -= 10 * s;

    // slider
    const slider_w = @min(160 * s, @max(0, x - x_min - 5 * 20 * s - 20 * s));
    if (slider_w > 30 * s) {
        x -= slider_w;
        c.igPushStyleVar_Vec2(c.ImGuiStyleVar_FramePadding, w.v2(2 * s, 1 * s));
        c.igPushStyleVar_Float(c.ImGuiStyleVar_GrabMinSize, 6 * s);
        c.igPushStyleColor_Vec4(c.ImGuiCol_FrameBg, theme.vec4(theme.panel_bg, 1));
        c.igPushStyleColor_Vec4(c.ImGuiCol_FrameBgHovered, theme.vec4(theme.hover_bg, 1));
        c.igPushStyleColor_Vec4(c.ImGuiCol_FrameBgActive, theme.vec4(theme.hover_bg, 1));
        c.igPushStyleColor_Vec4(c.ImGuiCol_SliderGrab, theme.vec4(theme.text_soft, 1));
        c.igPushStyleColor_Vec4(c.ImGuiCol_SliderGrabActive, theme.vec4(theme.text_strong, 1));
        w.pushFont(ctx.font_ui, theme.font_tiny);
        c.igSetCursorScreenPos(w.v2(x, y0 + (h - c.igGetFrameHeight()) / 2));
        c.igSetNextItemWidth(slider_w);
        var v: c_int = @intCast(cur + 1);
        if (c.igSliderInt("##frame-slider", &v, 1, @intCast(n), "", c.ImGuiSliderFlags_AlwaysClamp | c.ImGuiSliderFlags_NoInput)) {
            eng.preview(w.fmtZ(&cb, "frame {d}", .{v}));
        }
        if (c.igIsItemDeactivatedAfterEdit()) _ = eng.commitPreview(.gui, w.fmtZ(&cb, "frame {d}", .{v}));
        w.popFont();
        c.igPopStyleColor(5);
        c.igPopStyleVar(2);
        x -= 8 * s;
    }

    // buttons, right to left
    const Btn = struct { id: [:0]const u8, icon: w.Icon, cmd: []const u8, tip: []const u8 };
    const btns = [_]Btn{
        .{ .id = "##tr-last", .icon = .skip_fwd, .cmd = "frame last", .tip = "Last frame" },
        .{ .id = "##tr-next", .icon = .step_fwd, .cmd = "frame next", .tip = "Next frame" },
        .{ .id = "##tr-play", .icon = if (pb.playing) .pause else .play, .cmd = if (pb.playing) "play stop" else "play", .tip = if (pb.playing) "Stop" else "Play" },
        .{ .id = "##tr-prev", .icon = .step_back, .cmd = "frame prev", .tip = "Previous frame" },
        .{ .id = "##tr-first", .icon = .skip_back, .cmd = "frame first", .tip = "First frame" },
    };
    for (btns) |b| {
        x -= 20 * s;
        if (x < x_min) break;
        c.igSetCursorScreenPos(w.v2(x, y0 + (h - 18 * s) / 2));
        if (w.iconButton(b.id, b.icon, false, .{ .w = 20, .h = 18, .icon_size = 12 }, s)) _ = eng.run(.gui, b.cmd);
        if (w.itemTooltip(ctx.font_ui, b.tip)) ctx.keep_awake = true;
    }
}

/// An empty tab (no model, nothing loading): the logo, one line of what to do and an Open button.
fn drawEmptyView(ctx: *Context, p0: w.Vec2, p1: w.Vec2) void {
    const s = ctx.scale;
    const scene = ctx.scene;
    if (scene.models.items.len != 0) return;
    if (ctx.active_tab < ctx.tabs.len and ctx.tabs[ctx.active_tab].loading != null) return;
    // the placeholder sits on the theme's panel color, not on the 3D view's background
    w.rect(p0, p1, theme.panel_bg, 255, 0);
    const fg = theme.text_soft;
    const strong = theme.text_strong;
    const dl = c.igGetWindowDrawList();
    const cx = (p0.x + p1.x) / 2;
    const logo_h = 56 * s;
    const title: []const u8 = "No structure open";
    const hint: []const u8 = "Open a PDB, mmCIF, SDF, MOL2 or GRO file, or type a command such as  open 1crn  below.";
    const btn_label: []const u8 = "Open file…";
    const btn_h = theme.bar_h * s;
    w.pushFont(ctx.font_ui, theme.font_ui);
    const title_sz = w.textSize(title);
    const btn_w = w.textSize(btn_label).x + 2 * 16 * s;
    w.popFont();
    w.pushFont(ctx.font_ui, theme.font_small);
    const hint_sz = w.textSize(hint);
    w.popFont();
    // the hint line goes first when the center is too narrow for it; the rest needs the height
    const with_hint = p1.x - p0.x >= hint_sz.x + 32 * s;
    const total = logo_h + 18 * s + title_sz.y + 8 * s + (if (with_hint) hint_sz.y else 0) + 20 * s + btn_h;
    var y = (p0.y + p1.y) / 2 - total / 2;
    if (p1.x - p0.x < @max(title_sz.x, btn_w) + 32 * s or total > p1.y - p0.y) return; // too small: just the panel color
    w.logo(w.v2(cx - logo_h * 172.0 / 128.0 / 2, y), logo_h);
    y += logo_h + 18 * s;
    w.pushFont(ctx.font_ui, theme.font_ui);
    c.ImDrawList_AddText_Vec2(dl, w.v2(cx - title_sz.x / 2, y), theme.col32(strong, 255), title.ptr, title.ptr + title.len);
    w.popFont();
    y += title_sz.y + 8 * s;
    if (with_hint) {
        w.pushFont(ctx.font_ui, theme.font_small);
        c.ImDrawList_AddText_Vec2(dl, w.v2(cx - hint_sz.x / 2, y), theme.col32(fg, 255), hint.ptr, hint.ptr + hint.len);
        w.popFont();
        y += hint_sz.y;
    }
    y += 20 * s;
    c.igSetCursorScreenPos(w.v2(cx - btn_w / 2, y));
    if (w.button("##empty-open", btn_label, .{ .bg = null, .bg_hover = theme.btn_hover_bg, .bg_active = theme.chip_on_bg, .border = theme.field_border, .border_hover = theme.btn_hover_border, .text = strong, .pad_x = 16, .min_width = btn_w / s, .height = theme.bar_h }, s)) {
        menuAction(ctx, "@open");
    }
}

fn drawView(ctx: *Context, p0: w.Vec2, p1: w.Vec2) void {
    const s = ctx.scale;
    const scene = ctx.scene;
    const bg: theme.Rgb = .{ .r = scene.view.bg[0], .g = scene.view.bg[1], .b = scene.view.bg[2] };
    const light = theme.luminance(bg) > 0.5;
    const hud_fg = if (light) theme.view_text_on_light else theme.text_soft;
    const dl = c.igGetWindowDrawList();

    // The 3D scene is rendered underneath by the GPU layer (clear color = view.bg);
    // only the axis gizmo is drawn here. An invisible button captures mouse input.
    ctx.view_rect = .{ .x = p0.x / s, .y = p0.y / s, .w = (p1.x - p0.x) / s, .h = (p1.y - p0.y) / s };
    // the empty tab's placeholder goes first: its button must take the hover before the view's input catcher
    drawEmptyView(ctx, p0, p1);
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
        if (!c.igIsMouseDown_Nil(0) and !c.igIsMouseDown_Nil(1) and !c.igIsMouseDown_Nil(2)) {
            vin.hover_pos = rel;
            if (ctx.hover_text.len > 0) w.tooltip(ctx.font_ui, ctx.hover_text);
        }
        // keyboard shortcuts while the pointer is over the view
        if (!io_shim.zm_io_want_text_input() and vin.ctrl) {
            if (c.igIsKeyPressed_Bool(c.ImGuiKey_Z, false)) _ = ctx.engine.run(.gui, if (vin.shift) "redo" else "undo");
            if (c.igIsKeyPressed_Bool(c.ImGuiKey_Y, false)) _ = ctx.engine.run(.gui, "redo");
        }
    }
    ctx.view_input = vin;
    drawLoading(ctx, p0, p1);
    if (scene.models.items.len == 0) return;

    // bottom-right: axis gizmo (52x52, viewBox 56) following the camera
    w.pushFont(ctx.font_mono, theme.font_small);
    defer w.popFont();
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

// ---------------------------------------------------------------- right dock: chat

/// The open right dock (a closed one draws nothing: its toggle is in the center's tab strip).
fn drawRightDock(ctx: *Context, p0: w.Vec2, p1: w.Vec2) void {
    const s = ctx.scale;
    const st = ctx.state;
    const chat = ctx.chat;
    w.rect(p0, p1, theme.app_bg, 255, 0);
    const body_y = dockHeader(p0, p1.x, s);
    if (dockToggle(ctx, "##right-toggle", p0.x, p0.y, true, .sidebar_right, false, ctx.font_ui, s)) st.right_open = false;

    // header actions, right-aligned: new thread, more
    const by = p0.y + (theme.dock_bar_h * s - 1 - theme.icon_btn_h * s) / 2;
    var bx = p1.x - 6 * s - theme.icon_btn_w * s;
    c.igSetCursorScreenPos(w.v2(bx, by));
    if (w.iconButton("##chat-more", .dots, false, .{}, s)) _ = c.igOpenPopup_Str("##chat-more-menu", 0);
    if (w.itemTooltip(ctx.font_ui, "More")) ctx.keep_awake = true;
    c.igSetNextWindowPos(w.v2(p1.x - 6 * s, body_y), c.ImGuiCond_Always, w.v2(1, 0));
    c.igPushStyleVar_Vec2(c.ImGuiStyleVar_WindowPadding, w.v2(0, 2 * s));
    c.igPushStyleColor_Vec4(c.ImGuiCol_Border, theme.vec4(theme.border, 1));
    if (c.igBeginPopup("##chat-more-menu", c.ImGuiWindowFlags_NoMove)) {
        const item: w.ButtonStyle = .{ .pad_x = 10, .min_width = 170, .height = theme.bar_h, .rounding = 0, .align_x = 0, .bg_hover = theme.btn_hover_bg };
        if (chat.isBusy()) {
            if (w.button("##cm-stop", "stop the agent", item, s)) {
                chat.cancel();
                c.igCloseCurrentPopup();
            }
        } else {
            if (w.button("##cm-login", if (chat.key_state == .ok) "log out" else "log in…", item, s)) {
                if (chat.key_state == .ok) chat.logout() else st.chat_show_login = true;
                c.igCloseCurrentPopup();
            }
            if (ctx.engine.canUndo()) {
                if (w.button("##cm-undo", "undo last turn", item, s)) {
                    _ = ctx.engine.run(.gui, "undo");
                    c.igCloseCurrentPopup();
                }
            }
            if (w.button("##cm-clear", "clear the thread", item, s)) {
                chat.clear();
                c.igCloseCurrentPopup();
            }
        }
        c.igEndPopup();
    }
    c.igPopStyleColor(1);
    c.igPopStyleVar(1);
    bx -= 4 * s + theme.icon_btn_w * s;
    c.igSetCursorScreenPos(w.v2(bx, by));
    if (w.iconButton("##chat-new", .plus, false, .{ .icon_size = 13 }, s)) chat.clear();
    if (w.itemTooltip(ctx.font_ui, "New thread")) ctx.keep_awake = true;
    // provider / model chip, left of the actions
    const chip_x0 = p0.x + theme.dock_toggle_w * s + 6 * s;
    drawModelChip(ctx, w.v2(chip_x0, p0.y + (theme.dock_bar_h * s - 1 - theme.chip_h * s) / 2), bx - 6 * s - chip_x0);

    // body (transcript) above the composer
    const composer_h = composerHeight(ctx, p1.x - p0.x);
    const composer_y = p1.y - composer_h;
    const inner_x0 = p0.x + @floor(theme.splitter_w * s / 2);
    c.igSetCursorScreenPos(w.v2(inner_x0, body_y));
    c.igPushStyleVar_Vec2(c.ImGuiStyleVar_WindowPadding, w.v2(theme.dock_pad * s, theme.dock_pad * s));
    if (c.igBeginChild_Str("##chat-body", w.v2(p1.x - inner_x0, @max(1, composer_y - body_y)), c.ImGuiChildFlags_AlwaysUseWindowPadding, child_flags)) {
        drawChatBody(ctx);
    }
    c.igEndChild();
    c.igPopStyleVar(1);

    drawComposer(ctx, w.v2(p0.x, composer_y), p1);
}

/// Login box in the chat dock (instead of the setting screen): provider chips, masked key /
/// device code; "remember" writes a 0600 credentials file next to setting.json.
fn drawChatLogin(ctx: *Context) void {
    const s = ctx.scale;
    const st = ctx.state;
    const chat = ctx.chat;
    const x0 = c.igGetCursorScreenPos().x;
    const x1 = x0 + c.igGetContentRegionAvail().x;
    const y0 = c.igGetCursorScreenPos().y;
    const pad = 12 * s;
    const win_x = c.igGetWindowPos().x;
    const dl = c.igGetWindowDrawList();
    // the box height depends on wrapping: contents go to channel 1, the frame to channel 0 afterwards
    c.ImDrawList_ChannelsSplit(dl, 2);
    c.ImDrawList_ChannelsSetCurrent(dl, 1);

    c.igSetCursorScreenPos(w.v2(x0 + pad, y0 + 10 * s));
    w.pushFont(ctx.font_ui, theme.font_small);
    w.textColored(theme.text_muted, "Log in");
    w.popFont();
    var y = c.igGetItemRectMax().y + 8 * s;

    // provider chips (wrapping)
    const provider = ctx.settings.getKey("agent.provider").?.choice;
    var cb: [128]u8 = undefined;
    const providers = [_]struct { key: []const u8, label: []const u8 }{ .{ .key = "claude-code", .label = "Claude subscription" }, .{ .key = "copilot", .label = "GitHub Copilot" }, .{ .key = "anthropic", .label = "Anthropic API key" }, .{ .key = "openai", .label = "OpenAI API key" } };
    var f = Flow.init(x0 + pad, x1 - pad, y, s);
    for (providers, 0..) |p, i| {
        if (chipFlow(&f, w.fmtZ(&cb, "##login-prov-{d}", .{i}), p.label, std.mem.eql(u8, provider, p.key), s)) {
            _ = ctx.engine.run(.gui, w.fmtZ(&cb, "setting agent.provider {s}", .{p.key}));
        }
    }
    y = f.end() + 8 * s;

    var do_login = false;
    if (chat.usesClaudeCode() or chat.usesCopilot()) {
        // OAuth logins: Claude Code's own login on a hidden pty / GitHub's device flow; zigmol never sees a secret
        const copilot = chat.usesCopilot();
        c.igSetCursorScreenPos(w.v2(x0 + pad, y));
        if (chat.loginInProgress()) {
            if (w.outlineButton("##login-cancel", "cancel", s)) chat.cancelLogin();
            c.igSameLine(0, 8 * s);
            if (copilot and chat.deviceCode().len > 0) {
                w.pushFont(ctx.font_mono, theme.font_ui);
                w.textColored(theme.text_strong, "Code:");
                c.igSameLine(0, 6 * s);
                w.textColored(theme.accent, chat.deviceCode());
                w.popFont();
                c.igSameLine(0, 10 * s);
                if (w.outlineButton("##login-copy", "copy", s)) c.igSetClipboardText(w.fmtZ(&cb, "{s}", .{chat.deviceCode()}));
                c.igSameLine(0, 6 * s);
                if (w.outlineButton("##login-open", "open GitHub", s)) _ = @import("../agent/chat.zig").openBrowser(ctx.gpa, ctx.engine.io, chat.env, chat.deviceUri());
            } else if (!copilot and chat.claudeLoginWantsCode()) {
                w.pushFont(ctx.font_mono, theme.font_mono);
                c.igSetNextItemWidth(@max(80 * s, x1 - pad - c.igGetCursorScreenPos().x - w.buttonWidth("send", .{ .pad_x = 10 }, s) - 6 * s));
                const enter = c.igInputTextWithHint("##login-code", "paste the code from the browser", &st.chat_key_buf, st.chat_key_buf.len, c.ImGuiInputTextFlags_EnterReturnsTrue, null, null);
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
        const msg: []const u8 = if (copilot and chat.loginInProgress()) chat.device_message else chat.login_message;
        if (msg.len > 0) {
            y = c.igGetItemRectMax().y + 8 * s;
            c.igSetCursorScreenPos(w.v2(x0 + pad, y));
            w.pushFont(ctx.font_ui, theme.font_small);
            c.igPushTextWrapPos(x1 - pad - win_x);
            w.textColored(if (chat.key_state == .ok) theme.ok_green else theme.text_muted, msg);
            c.igPopTextWrapPos();
            w.popFont();
        }
    } else {
        // key field + button
        const btn_w = w.buttonWidth("log in", .{ .pad_x = 10 }, s);
        c.igSetCursorScreenPos(w.v2(x0 + pad, y));
        w.pushFont(ctx.font_mono, theme.font_mono);
        c.igSetNextItemWidth(@max(80 * s, x1 - x0 - 2 * pad - btn_w - 6 * s));
        const enter = c.igInputTextWithHint("##login-key", "sk-… (API key)", &st.chat_key_buf, st.chat_key_buf.len, c.ImGuiInputTextFlags_Password | c.ImGuiInputTextFlags_EnterReturnsTrue, null, null);
        w.popFont();
        c.igSameLine(0, 6 * s);
        do_login = w.outlineButton("##login-go", "log in", s) or enter;
        y = c.igGetItemRectMax().y + 8 * s;
        // remember + message
        c.igSetCursorScreenPos(w.v2(x0 + pad, y));
        if (w.chip("##login-remember", "remember on this computer", st.chat_remember, s)) st.chat_remember = !st.chat_remember;
        if (chat.login_message.len > 0) {
            y = c.igGetItemRectMax().y + 6 * s;
            c.igSetCursorScreenPos(w.v2(x0 + pad, y));
            w.pushFont(ctx.font_ui, theme.font_small);
            c.igPushTextWrapPos(x1 - pad - win_x);
            w.textColored(if (chat.key_state == .ok) theme.ok_green else theme.err_red, chat.login_message);
            c.igPopTextWrapPos();
            w.popFont();
        }
    }
    const y1 = c.igGetItemRectMax().y + 12 * s;
    c.ImDrawList_ChannelsSetCurrent(dl, 0);
    w.rect(w.v2(x0, y0), w.v2(x1, y1), theme.panel_bg, 255, 0);
    w.outline(w.v2(x0, y0), w.v2(x1, y1), theme.border_mid);
    c.ImDrawList_ChannelsMerge(dl);
    c.igSetCursorScreenPos(w.v2(x0, y1));
    c.igDummy(w.v2(0, 10 * s));
    if (do_login) {
        const key = std.mem.trim(u8, std.mem.sliceTo(&st.chat_key_buf, 0), " \t");
        if (key.len > 0) {
            chat.login(key, st.chat_remember);
            @memset(&st.chat_key_buf, 0);
            if (chat.key_state == .ok) st.chat_show_login = false;
        }
    }
}

/// Transcript: user bubbles, tool-call cards, assistant text, status / error lines.
fn drawChatBody(ctx: *Context) void {
    const s = ctx.scale;
    const st = ctx.state;
    const chat = ctx.chat;
    if (chat.key_state != .ok or st.chat_show_login) drawChatLogin(ctx);

    const x0 = c.igGetCursorScreenPos().x;
    const x1 = x0 + c.igGetContentRegionAvail().x;
    const win_x = c.igGetWindowPos().x;
    const wrap_x = x1 - win_x;

    // transcript (read under the chat mutex; the worker appends while streaming)
    chat.mutex.lockUncancelable(chat.io);
    defer chat.mutex.unlock(chat.io);
    const entries = chat.entries.items;
    if (entries.len == 0) return;
    const dl = c.igGetWindowDrawList();
    var last_tool_card: ?usize = null;
    {
        var i: usize = entries.len;
        while (i > 0) : (i -= 1) if (entries[i - 1].role == .tool) {
            last_tool_card = i - 1;
            break;
        };
    }
    var i: usize = 0;
    var card_idx: usize = 0;
    while (i < entries.len) {
        const e = entries[i];
        switch (e.role) {
            .user => {
                // bubble: bar background, 1 px mid border, 6/9 padding
                const y0 = c.igGetCursorScreenPos().y;
                c.ImDrawList_ChannelsSplit(dl, 2);
                c.ImDrawList_ChannelsSetCurrent(dl, 1);
                c.igSetCursorScreenPos(w.v2(x0 + 9 * s, y0 + 6 * s));
                w.pushFont(ctx.font_ui, theme.font_chat);
                c.igPushTextWrapPos(wrap_x - 9 * s);
                w.textSlice(e.text.items);
                c.igPopTextWrapPos();
                w.popFont();
                const y1 = c.igGetItemRectMax().y + 6 * s;
                c.ImDrawList_ChannelsSetCurrent(dl, 0);
                c.ImDrawList_AddRectFilled(dl, w.v2(x0, y0), w.v2(x1, y1), theme.col32(theme.panel_bg, 255), 0, 0);
                c.ImDrawList_AddRect(dl, w.v2(x0, y0), w.v2(x1, y1), theme.col32(theme.border_mid, 255), 0, 1, 0);
                c.ImDrawList_ChannelsMerge(dl);
                c.igSetCursorScreenPos(w.v2(x0, y1));
                c.igDummy(w.v2(0, 10 * s));
                i += 1;
            },
            .assistant => {
                w.pushFont(ctx.font_ui, theme.font_chat);
                c.igPushTextWrapPos(wrap_x);
                w.textSlice(if (e.text.items.len > 0) e.text.items else "…");
                c.igPopTextWrapPos();
                w.popFont();
                c.igDummy(w.v2(0, 10 * s));
                i += 1;
            },
            .tool => {
                // card: header row (check, "commands · N", copy / undo) + pre block with the commands
                var end = i;
                while (end < entries.len and entries[end].role == .tool) end += 1;
                const count = end - i;
                const y0 = c.igGetCursorScreenPos().y;
                const head_h = 24 * s;
                w.rect(w.v2(x0, y0), w.v2(x1, y0 + head_h), theme.panel_bg, 255, 0);
                w.icon(dl, .check, w.v2(x0 + 8 * s, y0 + (head_h - 12 * s) / 2), 12 * s, theme.col32(theme.ok_green, 255), s);
                c.igSetCursorScreenPos(w.v2(x0 + 26 * s, y0 + (head_h - c.igGetTextLineHeight()) / 2));
                w.pushFont(ctx.font_ui, theme.font_small);
                var hb: [48]u8 = undefined;
                w.textColored(theme.text_muted, w.fmtZ(&hb, "commands · {d}", .{count}));
                w.popFont();
                var bx = x1 - 2 * s;
                var id_buf: [32]u8 = undefined;
                const chip_style: w.ButtonStyle = .{ .height = 20, .pad_x = 8 };
                if (last_tool_card != null and last_tool_card.? >= i and last_tool_card.? < end and ctx.engine.canUndo() and !chat.isBusy()) {
                    bx -= w.buttonWidth("undo", chip_style, s);
                    c.igSetCursorScreenPos(w.v2(bx, y0 + (head_h - 20 * s) / 2));
                    if (w.button(w.fmtZ(&id_buf, "##card-undo-{d}", .{card_idx}), "undo", chip_style, s)) _ = ctx.engine.run(.gui, "undo");
                    bx -= 2 * s;
                }
                bx -= w.buttonWidth("copy", chip_style, s);
                c.igSetCursorScreenPos(w.v2(bx, y0 + (head_h - 20 * s) / 2));
                if (w.button(w.fmtZ(&id_buf, "##card-copy-{d}", .{card_idx}), "copy", chip_style, s)) {
                    var zb: [4096]u8 = undefined;
                    var wr: std.Io.Writer = .fixed(zb[0 .. zb.len - 1]);
                    for (entries[i..end]) |t| {
                        wr.writeAll(stripPrompt(t.text.items)) catch break;
                        wr.writeByte('\n') catch break;
                    }
                    const n = wr.buffered().len;
                    zb[n] = 0;
                    c.igSetClipboardText(zb[0..n :0]);
                }
                // pre block (text in channel 1, the editor background under it in channel 0)
                const pre_y0 = y0 + head_h;
                c.ImDrawList_ChannelsSplit(dl, 2);
                c.ImDrawList_ChannelsSetCurrent(dl, 1);
                var ly = pre_y0 + 6 * s;
                w.pushFont(ctx.font_mono, theme.font_code);
                c.igPushTextWrapPos(wrap_x - 9 * s);
                for (entries[i..end]) |t| {
                    c.igSetCursorScreenPos(w.v2(x0 + 9 * s, ly));
                    w.textColored(theme.pre_text, stripPrompt(t.text.items));
                    ly = c.igGetItemRectMax().y + 2 * s;
                }
                c.igPopTextWrapPos();
                w.popFont();
                const y1 = ly - 2 * s + 6 * s;
                c.ImDrawList_ChannelsSetCurrent(dl, 0);
                c.ImDrawList_AddRectFilled(dl, w.v2(x0, pre_y0), w.v2(x1, y1), theme.col32(theme.field_bg, 255), 0, 0);
                c.ImDrawList_ChannelsMerge(dl);
                c.ImDrawList_AddRect(dl, w.v2(x0, y0), w.v2(x1, y1), theme.col32(theme.border_mid, 255), 0, 1, 0);
                c.igSetCursorScreenPos(w.v2(x0, y1));
                c.igDummy(w.v2(0, 10 * s));
                card_idx += 1;
                i = end;
            },
            .status => {
                w.pushFont(ctx.font_mono, theme.font_mono);
                c.igPushTextWrapPos(wrap_x);
                w.textColored(theme.text_muted, e.text.items);
                c.igPopTextWrapPos();
                w.popFont();
                c.igDummy(w.v2(0, 4 * s));
                i += 1;
            },
            .err => {
                w.pushFont(ctx.font_mono, theme.font_mono);
                c.igPushTextWrapPos(wrap_x);
                w.textColored(theme.err_red, e.text.items);
                c.igPopTextWrapPos();
                w.popFont();
                c.igDummy(w.v2(0, 4 * s));
                i += 1;
            },
        }
    }
    if (chat.isBusy()) {
        w.pushFont(ctx.font_ui, theme.font_small);
        w.textColored(theme.text_dim, "thinking…");
        w.popFont();
    }
    if (c.igGetScrollY() >= c.igGetScrollMaxY() - 40 * s) c.igSetScrollHereY(1.0);
}

fn stripPrompt(text: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, text, "> ")) text[2..] else text;
}

const composer_pad_x: f32 = 10;
const composer_max_lines: f32 = 6;

/// Wrap width of the message field's text: the field is `dock width − 2 × pad`, the multiline
/// input wraps at its content width minus the scrollbar (ImGui's rule).
fn composerWrapWidth(dock_w: f32, s: f32) f32 {
    return @max(1, dock_w - 2 * composer_pad_x * s - 2 * c.igGetStyle().*.FramePadding.x - c.igGetStyle().*.ScrollbarSize);
}

/// Height of the composer: the base height holds one line of the chat font; the field grows
/// with the wrapped text up to `composer_max_lines` lines (then it scrolls).
fn composerHeight(ctx: *Context, dock_w: f32) f32 {
    const s = ctx.scale;
    const text = std.mem.sliceTo(&ctx.state.chat_input, 0);
    w.pushFont(ctx.font_ui, theme.font_chat);
    defer w.popFont();
    const line_h = c.igGetTextLineHeight();
    if (text.len == 0) return theme.composer_h * s;
    const h = c.igCalcTextSize(text.ptr, text.ptr + text.len, false, composerWrapWidth(dock_w, s)).y;
    const lines = @min(@max(@round(h / line_h), 1), composer_max_lines);
    return theme.composer_h * s + (lines - 1) * line_h;
}

/// The composer at the bottom of the chat dock: editor background, top border, the message
/// field (word-wrapped; Enter sends, Ctrl+Enter breaks the line), then a row with the
/// provider/model chip (opens the login box) and the send button.
fn drawComposer(ctx: *Context, p0: w.Vec2, p1: w.Vec2) void {
    const s = ctx.scale;
    const st = ctx.state;
    const chat = ctx.chat;
    w.rect(p0, p1, theme.field_bg, 255, 0);
    w.hline(p0.x, p1.x, p0.y, theme.border);
    const pad_x = composer_pad_x * s;
    const row_h = 26 * s;
    const row_y = p1.y - 6 * s - row_h;

    // message field
    const field_pos = w.v2(p0.x + pad_x, p0.y + 1 + 8 * s);
    const field_w = p1.x - p0.x - 2 * pad_x;
    c.igSetCursorScreenPos(field_pos);
    c.igPushStyleColor_Vec4(c.ImGuiCol_FrameBg, theme.vec4(theme.field_bg, 0));
    c.igPushStyleColor_Vec4(c.ImGuiCol_FrameBgHovered, theme.vec4(theme.field_bg, 0));
    c.igPushStyleColor_Vec4(c.ImGuiCol_FrameBgActive, theme.vec4(theme.field_bg, 0));
    c.igPushStyleColor_Vec4(c.ImGuiCol_ChildBg, theme.vec4(theme.field_bg, 0));
    w.pushFont(ctx.font_ui, theme.font_chat);
    const field_h = row_y - 4 * s - field_pos.y;
    if (st.chat_refocus) c.igSetKeyboardFocusHere(0);
    st.chat_refocus = false;
    const flags = c.ImGuiInputTextFlags_EnterReturnsTrue | c.ImGuiInputTextFlags_CtrlEnterForNewLine | c.ImGuiInputTextFlags_WordWrap;
    const submitted = io_shim.zm_input_text_multiline("##chat-input", &st.chat_input, st.chat_input.len, field_w, field_h, flags);
    if (st.chat_input[0] == 0 and !c.igIsItemActive()) { // the hint (a multiline field has none of its own)
        const hint = "Ask or instruct the agent";
        c.ImDrawList_AddText_Vec2(c.igGetWindowDrawList(), w.v2(field_pos.x + c.igGetStyle().*.FramePadding.x, field_pos.y + c.igGetStyle().*.FramePadding.y), theme.col32(theme.text_dim, 255), hint.ptr, hint.ptr + hint.len);
    }
    w.popFont();
    c.igPopStyleColor(4);
    if (submitted) st.chat_refocus = true;

    // send / stop
    c.igSetCursorScreenPos(w.v2(p1.x - pad_x - 24 * s, row_y + (row_h - 22 * s) / 2));
    if (chat.isBusy()) {
        if (w.button("##chat-stop", "stop", .{ .height = 22, .pad_x = 8, .border = theme.field_border, .text = theme.text }, s)) chat.cancel();
    } else if (w.iconButton("##chat-send", .send, false, .{ .w = 24, .h = 22, .icon_size = 17 }, s) or submitted) {
        submitChat(ctx);
    }
}

/// The provider / model chip in the right dock's header: status dot, label, chevron. Opens the model menu.
fn drawModelChip(ctx: *Context, pos: w.Vec2, max_w: f32) void {
    const s = ctx.scale;
    const st = ctx.state;
    const chat = ctx.chat;
    const label = chat.labelText();
    const dot: theme.Rgb = switch (chat.key_state) {
        .ok => theme.ok_green,
        .missing => theme.err_red,
        .unknown => theme.text_muted,
    };
    c.igSetCursorScreenPos(pos);
    const chip_w = @max(@min(w.textSize(label).x + 36 * s, max_w), 40 * s);
    const chip_clicked = c.igInvisibleButton("##chat-model", w.v2(chip_w, theme.chip_h * s), 0);
    const chip_hover = c.igIsItemHovered(0);
    const dl = c.igGetWindowDrawList();
    if (chip_hover) c.ImDrawList_AddRectFilled(dl, pos, c.igGetItemRectMax(), theme.col32(theme.hover_bg, 255), theme.radius * s, 0);
    c.ImDrawList_AddCircleFilled(dl, w.v2(pos.x + 9 * s, pos.y + theme.chip_h * s / 2), 3 * s, theme.col32(dot, 255), 0);
    c.igPushClipRect(pos, w.v2(c.igGetItemRectMax().x - 14 * s, c.igGetItemRectMax().y), true);
    c.ImDrawList_AddText_Vec2(dl, w.v2(pos.x + 17 * s, pos.y + (theme.chip_h * s - c.igGetTextLineHeight()) / 2), theme.col32(if (chip_hover) theme.text_strong else theme.text_soft, 255), label.ptr, label.ptr + label.len);
    c.igPopClipRect();
    w.icon(dl, .chevron_down, w.v2(c.igGetItemRectMax().x - 14 * s, pos.y + (theme.chip_h * s - 10 * s) / 2), 10 * s, theme.col32(if (chip_hover) theme.text_strong else theme.text_soft, 255), s);
    if (chip_clicked or st.chat_model_menu) _ = c.igOpenPopup_Str("##chat-model-menu", 0);
    st.chat_model_menu = false;
    if (w.itemTooltip(ctx.font_ui, "Model, provider and login")) ctx.keep_awake = true;
    drawModelMenu(ctx, w.v2(pos.x, pos.y + theme.chip_h * s));
}

/// The model menu that pops up below the provider chip: one row per suggested model of the
/// current provider (check mark on the active one), a field for any other id, and the login box.
fn drawModelMenu(ctx: *Context, below: w.Vec2) void {
    const s = ctx.scale;
    const st = ctx.state;
    const chat = ctx.chat;
    const menu_w = 240 * s;
    c.igSetNextWindowPos(w.v2(below.x, below.y + 4 * s), c.ImGuiCond_Always, w.v2(0, 0));
    c.igPushStyleVar_Vec2(c.ImGuiStyleVar_WindowPadding, w.v2(0, 2 * s));
    c.igPushStyleColor_Vec4(c.ImGuiCol_PopupBg, theme.vec4(theme.panel_bg, 1));
    c.igPushStyleColor_Vec4(c.ImGuiCol_Border, theme.vec4(theme.border, 1));
    defer {
        c.igPopStyleColor(2);
        c.igPopStyleVar(1);
    }
    c.igSetNextWindowSizeConstraints(w.v2(0, 0), w.v2(1e9, 460 * s), null, null);
    if (!c.igBeginPopup("##chat-model-menu", c.ImGuiWindowFlags_NoMove)) return;
    defer c.igEndPopup();
    // the provider's own list arrives in the background and is appended below the suggestions
    chat.requestModels();
    if (chat.modelsPending()) ctx.keep_awake = true;
    const item: w.ButtonStyle = .{ .pad_x = 10, .min_width = 240, .height = theme.bar_h, .rounding = 0, .align_x = 0, .bg_hover = theme.btn_hover_bg };
    const dl = c.igGetWindowDrawList();
    const key = chat.modelKey();
    const current = chat.currentModel();
    var cb: [160]u8 = undefined;
    var ib: [32]u8 = undefined;
    for (chat.modelChoices(), 0..) |m, i| {
        const on = std.mem.eql(u8, m.id, current);
        const row = c.igGetCursorScreenPos();
        if (w.button(w.fmtZ(&ib, "##cm-model-{d}", .{i}), m.label, item, s)) {
            _ = ctx.engine.run(.gui, w.fmtZ(&cb, "setting {s} \"{s}\"", .{ key, m.id }));
            c.igCloseCurrentPopup();
        }
        if (on) w.icon(dl, .check, w.v2(row.x + menu_w - 10 * s - 12 * s, row.y + (theme.bar_h * s - 12 * s) / 2), 12 * s, theme.col32(theme.accent, 255), s);
    }
    var fetched_shown: usize = 0;
    for (chat.fetchedModels(), 0..) |m, i| {
        var dup = false;
        for (chat.modelChoices()) |sm| dup = dup or std.mem.eql(u8, sm.id, m.id);
        if (dup) continue;
        if (fetched_shown == 0) {
            c.igDummy(w.v2(0, 2 * s));
            const y = c.igGetCursorScreenPos().y;
            w.hline(c.igGetCursorScreenPos().x, c.igGetCursorScreenPos().x + menu_w, y, theme.border);
            c.igSetCursorScreenPos(w.v2(c.igGetCursorScreenPos().x, y + 3 * s));
        }
        fetched_shown += 1;
        const on = std.mem.eql(u8, m.id, current);
        const row = c.igGetCursorScreenPos();
        var raw = item;
        raw.verbatim = true;
        if (w.button(w.fmtZ(&ib, "##cm-fetched-{d}", .{i}), m.label, raw, s)) {
            _ = ctx.engine.run(.gui, w.fmtZ(&cb, "setting {s} \"{s}\"", .{ key, m.id }));
            c.igCloseCurrentPopup();
        }
        if (on) w.icon(dl, .check, w.v2(row.x + menu_w - 10 * s - 12 * s, row.y + (theme.bar_h * s - 12 * s) / 2), 12 * s, theme.col32(theme.accent, 255), s);
    }
    // any other model id
    c.igSetCursorScreenPos(w.v2(c.igGetCursorScreenPos().x + 10 * s, c.igGetCursorScreenPos().y + 3 * s));
    c.igSetNextItemWidth(menu_w - 20 * s);
    c.igPushStyleColor_Vec4(c.ImGuiCol_FrameBg, theme.vec4(theme.field_bg, 1));
    const enter = c.igInputTextWithHint("##cm-model-custom", "other model id", &st.chat_model_buf, st.chat_model_buf.len, c.ImGuiInputTextFlags_EnterReturnsTrue, null, null);
    c.igPopStyleColor(1);
    if (enter) {
        const id = std.mem.trim(u8, std.mem.sliceTo(&st.chat_model_buf, 0), " \t");
        if (id.len > 0) {
            _ = ctx.engine.run(.gui, w.fmtZ(&cb, "setting {s} \"{s}\"", .{ key, id }));
            @memset(&st.chat_model_buf, 0);
            c.igCloseCurrentPopup();
        }
    }
    c.igDummy(w.v2(0, 3 * s));
    const sep_y = c.igGetCursorScreenPos().y;
    w.hline(c.igGetCursorScreenPos().x, c.igGetCursorScreenPos().x + menu_w, sep_y, theme.border);
    c.igSetCursorScreenPos(w.v2(c.igGetCursorScreenPos().x, sep_y + 1));
    if (w.button("##cm-provider", "provider and login…", item, s)) {
        st.chat_show_login = true;
        c.igCloseCurrentPopup();
    }
}

fn submitChat(ctx: *Context) void {
    const st = ctx.state;
    const text = std.mem.sliceTo(&st.chat_input, 0);
    const trimmed = std.mem.trim(u8, text, " \t");
    if (trimmed.len == 0) return;
    var aw: std.Io.Writer.Allocating = .init(ctx.gpa);
    defer aw.deinit();
    ctx.engine.help(&aw.writer, null) catch {};
    ctx.chat.send(trimmed, aw.written()) catch |e| log.err("chat: {s}", .{@errorName(e)});
    @memset(&st.chat_input, 0);
}

// ---------------------------------------------------------------- status bar

fn drawFooter(ctx: *Context, p0: w.Vec2, p1: w.Vec2) void {
    const s = ctx.scale;
    w.rect(p0, p1, theme.app_bg, 255, 0);
    w.hline(p0.x, p1.x, p0.y, theme.border);
    const gap = 16 * s;

    // right side: backend, MCP, memory
    w.pushFont(ctx.font_ui, theme.font_small);
    const line_h = c.igGetTextLineHeight();
    const ty = p0.y + 1 + ((p1.y - p0.y - 1) - line_h) / 2;
    var rx = p1.x - 12 * s;
    var mb: [32]u8 = undefined;
    const Item = struct { text: []const u8, dot: ?theme.Rgb = null };
    var right: [3]Item = undefined;
    var nr: usize = 0;
    right[nr] = .{ .text = ctx.backend_name };
    nr += 1;
    right[nr] = .{ .text = "MCP", .dot = if (ctx.mcp_connections) |n| (if (n > 0) theme.ok_green else theme.text_muted) else theme.text_dim };
    nr += 1;
    if (ctx.rss_kb) |kb| {
        right[nr] = .{ .text = w.fmtZ(&mb, "{d} MB", .{kb / 1024}) };
        nr += 1;
    }
    const min_field_x1 = p0.x + 200 * s;
    for (right[0..nr]) |it| {
        const tw = w.textSize(it.text).x;
        if (rx - tw < min_field_x1) break;
        rx -= tw;
        c.igSetCursorScreenPos(w.v2(rx, ty));
        w.textColored(theme.text_muted, it.text);
        if (it.dot) |d| {
            rx -= 5 * s + 6 * s;
            c.ImDrawList_AddCircleFilled(c.igGetWindowDrawList(), w.v2(rx + 3 * s, ty + line_h / 2), 3 * s, theme.col32(d, 255), 0);
        }
        rx -= gap;
    }
    w.popFont();

    // left: the command line fills the rest
    drawCommandField(ctx, p0.x + 12 * s, rx, p0.y + 1, p1.y);
}
