//! In-app file dialog (file > Open…, save > Image… / Session…). zigmol has no
//! native-dialog dependency, so this is a small ImGui browser: path bar, folder
//! list, extension filter, filename field for saving. Confirming issues an
//! `open "<path>"` or `save "<path>"` command through the engine.
const std = @import("std");
const c = @import("c");
const w = @import("widgets.zig");
const theme = @import("theme.zig");
const engine_mod = @import("../cmd/engine.zig");
const Engine = engine_mod.Engine;
const log = @import("../log.zig");
const native = @import("../platform/native_dialog.zig");

pub const Mode = native.Mode;

const Entry = struct { name: []u8, is_dir: bool, size: u64 };

pub const FileDialog = struct {
    open: bool = false,
    mode: Mode = .open,
    dir: [std.fs.max_path_bytes]u8 = undefined,
    dir_len: usize = 0,
    /// Editable path bar (Enter navigates / opens).
    path_buf: [std.fs.max_path_bytes]u8 = @splat(0),
    name_buf: [256]u8 = @splat(0),
    entries: std.ArrayList(Entry) = .empty,
    selected: ?usize = null,
    all_files: bool = false,
    error_buf: [256]u8 = @splat(0),
    needs_refresh: bool = true,
    focus_path: bool = false,
    /// Environment for the native dialog (PATH, desktop), set by the app.
    env: ?*const std.process.Environ.Map = null,
    /// The main window, for a modal native dialog (set by the app).
    owner: native.Owner = .{},
    /// Prefer the OS dialog (setting files.dialog); the in-app browser is the fallback.
    prefer_native: bool = true,
    /// Native dialog in flight on a worker thread.
    native_thread: ?std.Thread = null,
    native_done: std.atomic.Value(bool) = .init(false),
    native_result: native.Result = .{},
    native_mode: Mode = .open,
    native_dir: [std.fs.max_path_bytes]u8 = undefined,
    native_dir_len: usize = 0,
    /// What confirming runs: `open "<path>"`, `save "<path>" <extra>` or `movie "<path>" <extra>`.
    verb: Verb = .open,
    /// Options after the file name (an agent's `save`/`movie` handed to the dialog, Engine.SavePrompt).
    extra_buf: [512]u8 = undefined,
    extra_len: usize = 0,
    /// The file name a save dialog starts with (the agent's proposal; empty = generic).
    default_name: [256]u8 = undefined,
    default_name_len: usize = 0,
    /// Opened for an agent's request (cancelling is logged so the chat shows what happened).
    from_prompt: bool = false,
    /// File > Open: a structure goes to a new tab (false: File > Open in this tab / the tab menu).
    into_new_tab: bool = true,
    /// `pick`: where the chosen path goes (NUL-terminated) instead of running a command.
    pick_dest: ?[]u8 = null,

    pub const Verb = enum { open, save, movie, pick };

    const structure_exts = [_][]const u8{ ".pdb", ".ent", ".cif", ".mmcif", ".sdf", ".sd", ".mol", ".mol2", ".gro", ".zms", ".gz" };
    const trajectory_exts = [_][]const u8{ ".xtc", ".dcd", ".nc", ".cif", ".mmcif", ".pdb", ".ent" };

    pub fn deinit(d: *FileDialog, gpa: std.mem.Allocator) void {
        if (d.native_thread) |t| t.join();
        if (d.native_result.path) |p| gpa.free(p);
        d.clearEntries(gpa);
        d.entries.deinit(gpa);
    }

    pub fn nativeBusy(d: *const FileDialog) bool {
        return d.native_thread != null;
    }

    /// Start the OS dialog on a worker thread; false when none is available.
    fn startNative(d: *FileDialog, gpa: std.mem.Allocator, io: std.Io, mode: Mode, start_dir: ?[]const u8) bool {
        if (d.native_thread != null) return true;
        if (!native.available(d.env, io)) return false;
        d.native_mode = mode;
        d.native_dir_len = 0;
        if (start_dir) |sd| {
            d.native_dir_len = @min(sd.len, d.native_dir.len);
            @memcpy(d.native_dir[0..d.native_dir_len], sd[0..d.native_dir_len]);
        }
        d.native_done.store(false, .release);
        d.native_result = .{};
        d.native_thread = std.Thread.spawn(.{}, nativeMain, .{ d, gpa, io }) catch return false;
        return true;
    }

    fn nativeMain(d: *FileDialog, gpa: std.mem.Allocator, io: std.Io) void {
        const dir: ?[]const u8 = if (d.native_dir_len > 0) d.native_dir[0..d.native_dir_len] else null;
        d.native_result = native.run(gpa, io, d.env, d.native_mode, dir, d.defaultName(), d.owner);
        d.native_done.store(true, .release);
    }

    /// Main thread: apply a finished native dialog (open / save the chosen file).
    fn pollNative(d: *FileDialog, gpa: std.mem.Allocator, engine: *Engine) void {
        if (d.native_thread == null or !d.native_done.load(.acquire)) return;
        d.native_thread.?.join();
        d.native_thread = null;
        const r = d.native_result;
        d.native_result = .{};
        if (r.path) |p| {
            defer gpa.free(p);
            d.mode = d.native_mode;
            d.confirm(engine, p);
            d.open = false;
        } else if (r.problem.len > 0) {
            // fall back to the in-app browser
            log.warn("file dialog: {s}; using the built-in browser", .{r.problem});
            d.prefer_native = false;
            d.startBuiltin(d.native_mode, if (d.native_dir_len > 0) d.native_dir[0..d.native_dir_len] else null);
        } else {
            d.cancelled();
        }
    }

    /// The dialog closed without a choice.
    fn cancelled(d: *FileDialog) void {
        d.open = false;
        if (d.from_prompt) log.info("{s} {s} cancelled: no file written", .{ @tagName(d.verb), d.defaultName() orelse "" });
        d.from_prompt = false;
    }

    fn defaultName(d: *const FileDialog) ?[]const u8 {
        return if (d.default_name_len > 0) d.default_name[0..d.default_name_len] else null;
    }

    fn extra(d: *const FileDialog) []const u8 {
        return d.extra_buf[0..d.extra_len];
    }

    /// Reset what a menu-opened dialog runs (the agent's prompt sets these itself).
    fn plain(d: *FileDialog, mode: Mode) void {
        d.verb = if (mode.isOpen()) .open else .save;
        d.extra_len = 0;
        d.default_name_len = 0;
        d.from_prompt = false;
        d.into_new_tab = true;
        d.pick_dest = null;
    }

    /// An agent's `save` / `movie` with a bare name: ask where to put it, starting in the
    /// folder of the last opened file. Confirming runs the statement with the chosen path.
    pub fn showPrompt(d: *FileDialog, gpa: std.mem.Allocator, engine: *Engine, p: engine_mod.SavePrompt) void {
        const ext = std.fs.path.extension(p.name());
        const mode: Mode = switch (p.verb) {
            .movie => .save_movie,
            .save => if (std.ascii.eqlIgnoreCase(ext, ".zms")) .save_session else if (std.ascii.eqlIgnoreCase(ext, ".html") or std.ascii.eqlIgnoreCase(ext, ".htm")) .save_html else if (std.ascii.eqlIgnoreCase(ext, ".zmc")) .save_script else .save_image,
        };
        d.verb = switch (p.verb) {
            .save => .save,
            .movie => .movie,
        };
        d.extra_len = @min(p.extra().len, d.extra_buf.len);
        @memcpy(d.extra_buf[0..d.extra_len], p.extra()[0..d.extra_len]);
        d.default_name_len = @min(p.name().len, d.default_name.len);
        @memcpy(d.default_name[0..d.default_name_len], p.name()[0..d.default_name_len]);
        d.from_prompt = true;
        d.start(gpa, engine.io, mode, engine.last_opened_dir orelse engine.home_dir);
    }

    fn clearEntries(d: *FileDialog, gpa: std.mem.Allocator) void {
        for (d.entries.items) |e| gpa.free(e.name);
        d.entries.clearRetainingCapacity();
        d.selected = null;
    }

    pub fn dirText(d: *const FileDialog) []const u8 {
        return d.dir[0..d.dir_len];
    }

    /// Open the dialog in `start_dir` (null = keep the last folder, else the current directory).
    /// The OS dialog is used when available; otherwise the in-app browser.
    pub fn show(d: *FileDialog, gpa: std.mem.Allocator, io: std.Io, mode: Mode, start_dir: ?[]const u8) void {
        d.plain(mode);
        d.start(gpa, io, mode, start_dir);
    }

    fn start(d: *FileDialog, gpa: std.mem.Allocator, io: std.Io, mode: Mode, start_dir: ?[]const u8) void {
        if (d.prefer_native and d.startNative(gpa, io, mode, start_dir)) return;
        d.startBuiltin(mode, start_dir);
    }

    /// Choose a file for a form field: the path lands in `dest` (NUL-terminated), nothing runs.
    pub fn showPick(d: *FileDialog, gpa: std.mem.Allocator, io: std.Io, mode: Mode, start_dir: ?[]const u8, dest: []u8) void {
        d.plain(mode);
        d.verb = .pick;
        d.pick_dest = dest;
        d.into_new_tab = false;
        d.start(gpa, io, mode, start_dir);
    }

    pub fn showBuiltin(d: *FileDialog, mode: Mode, start_dir: ?[]const u8) void {
        d.plain(mode);
        d.startBuiltin(mode, start_dir);
    }

    fn startBuiltin(d: *FileDialog, mode: Mode, start_dir: ?[]const u8) void {
        d.open = true;
        d.mode = mode;
        d.focus_path = !mode.isOpen();
        @memset(&d.error_buf, 0);
        if (start_dir) |sd| d.setDir(sd) else if (d.dir_len == 0) d.setDir(".");
        const default_name = native.defaultName(mode, d.defaultName());
        @memset(&d.name_buf, 0);
        const n = @min(default_name.len, d.name_buf.len - 1);
        @memcpy(d.name_buf[0..n], default_name[0..n]);
        d.needs_refresh = true;
    }

    fn setDir(d: *FileDialog, path: []const u8) void {
        d.dir_len = @min(path.len, d.dir.len - 1);
        @memcpy(d.dir[0..d.dir_len], path[0..d.dir_len]);
        @memset(&d.path_buf, 0);
        @memcpy(d.path_buf[0..d.dir_len], d.dir[0..d.dir_len]);
        d.needs_refresh = true;
    }

    fn setError(d: *FileDialog, comptime fmt: []const u8, args: anytype) void {
        @memset(&d.error_buf, 0);
        _ = std.fmt.bufPrint(d.error_buf[0 .. d.error_buf.len - 1], fmt, args) catch {};
    }

    fn showsFile(d: *const FileDialog, name: []const u8) bool {
        if (d.all_files) return true;
        const ext = std.fs.path.extension(name);
        switch (d.mode) {
            .save_image => return std.ascii.eqlIgnoreCase(ext, ".png") or std.ascii.eqlIgnoreCase(ext, ".ppm"),
            .save_session => return std.ascii.eqlIgnoreCase(ext, ".zms"),
            .save_html => return std.ascii.eqlIgnoreCase(ext, ".html") or std.ascii.eqlIgnoreCase(ext, ".htm"),
            .save_movie => return std.ascii.eqlIgnoreCase(ext, ".gif") or std.ascii.eqlIgnoreCase(ext, ".apng") or std.ascii.eqlIgnoreCase(ext, ".mp4"),
            .save_script => return std.ascii.eqlIgnoreCase(ext, ".zmc"),
            .open, .open_trajectory => {
                const exts: []const []const u8 = if (d.mode == .open_trajectory) &trajectory_exts else &structure_exts;
                for (exts) |e| if (std.ascii.eqlIgnoreCase(ext, e)) return true;
                return false;
            },
        }
    }

    fn refresh(d: *FileDialog, gpa: std.mem.Allocator, io: std.Io) void {
        d.needs_refresh = false;
        d.clearEntries(gpa);
        const cwd = std.Io.Dir.cwd();
        // resolve to an absolute path so the bar shows where we are
        var abs: [std.fs.max_path_bytes]u8 = undefined;
        var dir = cwd.openDir(io, d.dirText(), .{ .iterate = true }) catch |e| {
            d.setError("cannot open folder: {s}", .{@errorName(e)});
            return;
        };
        defer dir.close(io);
        if (dir.realPath(io, &abs)) |n| d.setDir(abs[0..n]) else |_| {}
        d.needs_refresh = false;
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.name.len == 0 or entry.name[0] == '.') continue;
            const is_dir = entry.kind == .directory;
            if (!is_dir and entry.kind != .file and entry.kind != .sym_link) continue;
            if (!is_dir and !d.showsFile(entry.name)) continue;
            var size: u64 = 0;
            if (!is_dir) {
                if (dir.statFile(io, entry.name, .{})) |st| size = st.size else |_| {}
            }
            const name = gpa.dupe(u8, entry.name) catch continue;
            d.entries.append(gpa, .{ .name = name, .is_dir = is_dir, .size = size }) catch {
                gpa.free(name);
                continue;
            };
        }
        std.mem.sort(Entry, d.entries.items, {}, struct {
            fn lt(_: void, a: Entry, b: Entry) bool {
                if (a.is_dir != b.is_dir) return a.is_dir;
                return std.ascii.lessThanIgnoreCase(a.name, b.name);
            }
        }.lt);
    }

    fn navigate(d: *FileDialog, gpa: std.mem.Allocator, io: std.Io, sub: []const u8) void {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const joined = std.fmt.bufPrint(&buf, "{s}{c}{s}", .{ d.dirText(), std.fs.path.sep, sub }) catch return;
        d.setDir(joined);
        d.refresh(gpa, io);
    }

    fn parent(d: *FileDialog, gpa: std.mem.Allocator, io: std.Io) void {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const joined = std.fmt.bufPrint(&buf, "{s}{c}..", .{ d.dirText(), std.fs.path.sep }) catch return;
        d.setDir(joined);
        d.refresh(gpa, io);
    }

    /// Confirm with `path` (absolute or relative to the dialog folder).
    fn confirm(d: *FileDialog, engine: *Engine, path: []const u8) void {
        var cb: [std.fs.max_path_bytes + 32]u8 = undefined;
        if (d.verb == .pick) {
            if (d.pick_dest) |dest| {
                const n = @min(path.len, dest.len - 1);
                @memcpy(dest[0..n], path[0..n]);
                dest[n] = 0;
            }
            d.pick_dest = null;
            d.open = false;
            return;
        }
        // a structure opens in a new tab unless the current one is still empty (File > Open in
        // new tab). `tab new` runs on its own first: `open` loads in the background (progress bar
        // in the tab) only when it is the lone statement of its line
        if (d.mode == .open and d.into_new_tab and engine.scene.models.items.len > 0) {
            const t = engine.run(.gui, "tab new");
            if (!t.ok) {
                d.setError("{s}", .{t.message});
                return;
            }
        }
        const cmd = switch (d.verb) {
            .open => std.fmt.bufPrint(&cb, "open \"{s}\"", .{path}) catch return,
            .save, .movie => std.fmt.bufPrint(&cb, "{s} \"{s}\"{s}{s}", .{ @tagName(d.verb), path, if (d.extra_len > 0) " " else "", d.extra() }) catch return,
            .pick => unreachable,
        };
        const out = engine.run(.gui, cmd);
        if (out.ok) {
            d.open = false;
            d.from_prompt = false;
        } else {
            d.setError("{s}", .{out.message});
        }
    }

    fn fullPath(d: *const FileDialog, buf: []u8, name: []const u8) []const u8 {
        if (std.fs.path.isAbsolute(name)) return name;
        return std.fmt.bufPrint(buf, "{s}{c}{s}", .{ d.dirText(), std.fs.path.sep, name }) catch name;
    }

    pub fn draw(d: *FileDialog, gpa: std.mem.Allocator, engine: *Engine, font_ui: [*c]c.ImFont, font_mono: [*c]c.ImFont, s: f32) void {
        d.pollNative(gpa, engine);
        // an agent asked to save with a bare name: ask where (one dialog at a time)
        if (!d.open and d.native_thread == null and engine.pending_prompts.items.len > 0) {
            const p = engine.pending_prompts.orderedRemove(0);
            d.showPrompt(gpa, engine, p);
        }
        if (!d.open) return;
        const io = engine.io;
        if (d.needs_refresh) d.refresh(gpa, io);
        const vp = c.igGetMainViewport();
        const win_w = @min(620 * s, vp.*.WorkSize.x - 40 * s);
        const win_h = @min(460 * s, vp.*.WorkSize.y - 40 * s);
        c.igSetNextWindowPos(w.v2(vp.*.WorkPos.x + (vp.*.WorkSize.x - win_w) / 2, vp.*.WorkPos.y + (vp.*.WorkSize.y - win_h) / 2), c.ImGuiCond_Appearing, w.v2(0, 0));
        c.igSetNextWindowSize(w.v2(win_w, win_h), c.ImGuiCond_Appearing);
        c.igPushStyleVar_Vec2(c.ImGuiStyleVar_WindowPadding, w.v2(14 * s, 12 * s));
        c.igPushStyleVar_Float(c.ImGuiStyleVar_WindowRounding, 0);
        c.igPushStyleVar_Float(c.ImGuiStyleVar_WindowBorderSize, 1);
        c.igPushStyleColor_Vec4(c.ImGuiCol_WindowBg, theme.vec4(theme.app_bg, 1));
        c.igPushStyleColor_Vec4(c.ImGuiCol_Border, theme.vec4(theme.border, 1));
        const flags: c.ImGuiWindowFlags = c.ImGuiWindowFlags_NoTitleBar | c.ImGuiWindowFlags_NoCollapse | c.ImGuiWindowFlags_NoSavedSettings;
        var keep_open = true;
        _ = c.igBegin("##file-dialog", &keep_open, flags);
        defer {
            c.igEnd();
            c.igPopStyleColor(2);
            c.igPopStyleVar(3);
        }
        if (!keep_open or c.igIsKeyPressed_Bool(c.ImGuiKey_Escape, false)) d.cancelled();

        // header
        w.pushFont(font_ui, theme.font_ui);
        w.textSlice(native.title(d.mode));
        w.popFont();
        c.igSameLine(0, 12 * s);
        w.pushFont(font_ui, theme.font_small);
        w.textColored(theme.text_muted, switch (d.mode) {
            .open => "PDB / mmCIF / SDF / MOL2 / .zms — or type a PDB id",
            .open_trajectory => ".xtc / .dcd / .nc, or a multi-model .cif / .pdb",
            .save_image => ".png or .ppm",
            .save_session => ".zms",
            .save_html => ".html",
            .save_movie => ".gif / .apng / .mp4",
            .save_script => ".zmc",
        });
        w.popFont();

        // path bar: [up] [home] [path field]
        c.igDummy(w.v2(0, 4 * s));
        if (w.outlineButton("##fd-up", "up", s)) d.parent(gpa, io);
        c.igSameLine(0, 6 * s);
        if (w.outlineButton("##fd-home", "home", s)) {
            if (engine.home_dir) |h| {
                d.setDir(h);
                d.refresh(gpa, io);
            }
        }
        c.igSameLine(0, 6 * s);
        if (w.chip("##fd-all", "all files", d.all_files, s)) {
            d.all_files = !d.all_files;
            d.needs_refresh = true;
        }
        c.igSameLine(0, 10 * s);
        w.pushFont(font_mono, theme.font_mono);
        c.igSetNextItemWidth(-1);
        c.igPushStyleColor_Vec4(c.ImGuiCol_FrameBg, theme.vec4(theme.field_bg, 1));
        if (d.focus_path) {
            c.igSetKeyboardFocusHere(0);
            d.focus_path = false;
        }
        if (c.igInputText("##fd-path", &d.path_buf, d.path_buf.len, c.ImGuiInputTextFlags_EnterReturnsTrue, null, null)) {
            const typed = std.mem.trim(u8, std.mem.sliceTo(&d.path_buf, 0), " ");
            if (std.Io.Dir.cwd().openDir(io, typed, .{})) |dir_handle| {
                var dh = dir_handle;
                dh.close(io);
                d.setDir(typed);
                d.refresh(gpa, io);
            } else |_| {
                // a file path or a PDB id: open it (save modes treat it as the file name)
                if (d.mode.isOpen()) d.confirm(engine, typed) else {
                    @memset(&d.name_buf, 0);
                    const base = std.fs.path.basename(typed);
                    @memcpy(d.name_buf[0..@min(base.len, d.name_buf.len - 1)], base[0..@min(base.len, d.name_buf.len - 1)]);
                }
            }
        }
        c.igPopStyleColor(1);
        w.popFont();

        // entries
        const foot_h = 44 * s;
        const list_h = c.igGetContentRegionAvail().y - foot_h;
        c.igPushStyleColor_Vec4(c.ImGuiCol_ChildBg, theme.vec4(theme.field_bg, 1));
        if (c.igBeginChild_Str("##fd-list", w.v2(-1, list_h), c.ImGuiChildFlags_AlwaysUseWindowPadding | c.ImGuiChildFlags_Borders, c.ImGuiWindowFlags_NoSavedSettings)) {
            w.pushFont(font_mono, theme.font_mono);
            var id_buf: [32]u8 = undefined;
            var activate: ?usize = null;
            for (d.entries.items, 0..) |e, i| {
                const sel = d.selected == i;
                var lb: [300]u8 = undefined;
                const label = if (e.is_dir) std.fmt.bufPrint(&lb, "{s}/", .{e.name}) catch e.name else e.name;
                if (c.igSelectable_Bool(w.fmtZ(&id_buf, "##fd-{d}", .{i}), sel, c.ImGuiSelectableFlags_AllowDoubleClick, w.v2(0, 0))) {
                    d.selected = i;
                    if (!e.is_dir) {
                        @memset(&d.name_buf, 0);
                        @memcpy(d.name_buf[0..@min(e.name.len, d.name_buf.len - 1)], e.name[0..@min(e.name.len, d.name_buf.len - 1)]);
                    }
                    if (c.igIsMouseDoubleClicked_Nil(0)) activate = i;
                }
                const rmin = c.igGetItemRectMin();
                const rmax = c.igGetItemRectMax();
                const dl = c.igGetWindowDrawList();
                const col = if (e.is_dir) theme.col32(theme.accent, 255) else theme.col32(theme.text, 255);
                c.ImDrawList_AddText_Vec2(dl, w.v2(rmin.x + 4 * s, rmin.y + 1 * s), col, label.ptr, label.ptr + label.len);
                if (!e.is_dir) {
                    var sb: [24]u8 = undefined;
                    const size_text = fmtSize(&sb, e.size);
                    const ts = w.textSize(size_text);
                    c.ImDrawList_AddText_Vec2(dl, w.v2(rmax.x - ts.x - 8 * s, rmin.y + 1 * s), theme.col32(theme.text_muted, 255), size_text.ptr, size_text.ptr + size_text.len);
                }
            }
            w.popFont();
            if (activate) |i| {
                const e = d.entries.items[i];
                if (e.is_dir) {
                    const name_copy = gpa.dupe(u8, e.name) catch null;
                    if (name_copy) |nc| {
                        defer gpa.free(nc);
                        d.navigate(gpa, io, nc);
                    }
                } else if (d.mode.isOpen()) {
                    var pb: [std.fs.max_path_bytes]u8 = undefined;
                    d.confirm(engine, d.fullPath(&pb, e.name));
                }
            }
            if (d.entries.items.len == 0) {
                w.pushFont(font_ui, theme.font_small);
                w.textColored(theme.text_muted, if (d.all_files) "Empty folder" else "No matching files here (toggle 'all files')");
                w.popFont();
            }
        }
        c.igEndChild();
        c.igPopStyleColor(1);

        // footer: name field (save) / selection, error, buttons
        c.igDummy(w.v2(0, 4 * s));
        const err = std.mem.sliceTo(&d.error_buf, 0);
        if (!d.mode.isOpen()) {
            w.pushFont(font_ui, theme.font_small);
            w.textColored(theme.text_muted, "Name");
            w.popFont();
            c.igSameLine(0, 8 * s);
            w.pushFont(font_mono, theme.font_mono);
            c.igSetNextItemWidth(260 * s);
            c.igPushStyleColor_Vec4(c.ImGuiCol_FrameBg, theme.vec4(theme.field_bg, 1));
            const enter = c.igInputText("##fd-name", &d.name_buf, d.name_buf.len, c.ImGuiInputTextFlags_EnterReturnsTrue, null, null);
            c.igPopStyleColor(1);
            w.popFont();
            if (enter) d.confirmName(engine);
            c.igSameLine(0, 10 * s);
        }
        if (err.len > 0) {
            w.pushFont(font_ui, theme.font_small);
            w.textColored(theme.err_red, err);
            w.popFont();
            c.igSameLine(0, 10 * s);
        }
        const action: []const u8 = if (d.mode.isOpen()) "open" else "save";
        const bw = w.textSize(action).x + 20 * s;
        const cancel_w = w.textSize("cancel").x + 20 * s;
        const x1 = c.igGetWindowPos().x + c.igGetWindowWidth() - 14 * s;
        const y = c.igGetCursorScreenPos().y;
        c.igSetCursorScreenPos(w.v2(x1 - bw, y));
        if (w.outlineButton("##fd-ok", action, s)) {
            if (d.mode.isOpen()) {
                if (d.selected) |i| {
                    const e = d.entries.items[i];
                    if (e.is_dir) {
                        const name_copy = gpa.dupe(u8, e.name) catch null;
                        if (name_copy) |nc| {
                            defer gpa.free(nc);
                            d.navigate(gpa, io, nc);
                        }
                    } else {
                        var pb: [std.fs.max_path_bytes]u8 = undefined;
                        d.confirm(engine, d.fullPath(&pb, e.name));
                    }
                } else {
                    const typed = std.mem.trim(u8, std.mem.sliceTo(&d.path_buf, 0), " ");
                    if (!std.mem.eql(u8, typed, d.dirText()) and typed.len > 0) d.confirm(engine, typed) else d.setError("Select a file or type a path / PDB id", .{});
                }
            } else d.confirmName(engine);
        }
        c.igSetCursorScreenPos(w.v2(x1 - bw - 8 * s - cancel_w, y));
        if (w.outlineButton("##fd-cancel", "cancel", s)) d.cancelled();
        c.igDummy(w.v2(0, 2 * s));
    }

    fn confirmName(d: *FileDialog, engine: *Engine) void {
        const name = std.mem.trim(u8, std.mem.sliceTo(&d.name_buf, 0), " ");
        if (name.len == 0) {
            d.setError("Type a file name", .{});
            return;
        }
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        d.confirm(engine, d.fullPath(&pb, name));
    }
};

fn fmtSize(buf: []u8, n: u64) []const u8 {
    if (n < 1024) return std.fmt.bufPrint(buf, "{d} B", .{n}) catch "";
    if (n < 1024 * 1024) return std.fmt.bufPrint(buf, "{d} KB", .{n / 1024}) catch "";
    return std.fmt.bufPrint(buf, "{d:.1} MB", .{@as(f64, @floatFromInt(n)) / (1024.0 * 1024.0)}) catch "";
}
