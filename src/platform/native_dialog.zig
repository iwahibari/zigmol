//! The OS file chooser (File > Open…, Save > Image… / Session…). Linux uses the
//! desktop's dialog through `zenity` (GNOME) or `kdialog` (KDE); Windows uses the
//! common dialog (comdlg32). Runs on a worker thread so the window keeps
//! drawing; the in-app browser (src/ui/file_dialog.zig) is the fallback.
const std = @import("std");
const builtin = @import("builtin");

pub const Mode = enum {
    open,
    open_trajectory,
    save_image,
    save_session,
    save_html,
    save_movie,
    save_script,

    /// A file chooser (as opposed to a save dialog).
    pub fn isOpen(m: Mode) bool {
        return m == .open or m == .open_trajectory;
    }
};

pub const Result = struct {
    /// Chosen path (gpa-owned), null when cancelled or unavailable.
    path: ?[]u8 = null,
    cancelled: bool = false,
    /// Static text when the dialog could not run.
    problem: []const u8 = "",
};

/// The window the dialog belongs to. Windows makes the dialog modal to it (the window is
/// disabled, and a click on it flashes the dialog, as with any Windows app); on X11 kdialog and
/// zenity 3 attach to it so the window manager keeps the dialog in front. Wayland has no handle.
pub const Owner = struct {
    hwnd: ?*anyopaque = null,
    x11_window: c_ulong = 0,
};

const Tool = enum { zenity, kdialog };

fn findTool(env: ?*const std.process.Environ.Map, io: std.Io) ?Tool {
    const path_env = if (env) |e| (e.get("PATH") orelse "/usr/local/bin:/usr/bin:/bin") else "/usr/local/bin:/usr/bin:/bin";
    // KDE sessions prefer kdialog, everything else zenity
    const kde = if (env) |e| blk: {
        const desk = e.get("XDG_CURRENT_DESKTOP") orelse "";
        break :blk std.mem.indexOf(u8, desk, "KDE") != null;
    } else false;
    const order: [2]Tool = if (kde) .{ .kdialog, .zenity } else .{ .zenity, .kdialog };
    for (order) |tool| {
        const name: []const u8 = switch (tool) {
            .zenity => "zenity",
            .kdialog => "kdialog",
        };
        var it = std.mem.splitScalar(u8, path_env, ':');
        while (it.next()) |dir| {
            if (dir.len == 0) continue;
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const cand = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, name }) catch continue;
            std.Io.Dir.cwd().access(io, cand, .{}) catch continue;
            return tool;
        }
    }
    return null;
}

/// Is a native dialog available on this system?
pub fn available(env: ?*const std.process.Environ.Map, io: std.Io) bool {
    if (builtin.os.tag == .windows) return true;
    if (builtin.os.tag != .linux) return false;
    return findTool(env, io) != null;
}

/// The file name a save dialog starts with (null = the mode's generic one).
pub fn defaultName(mode: Mode, name: ?[]const u8) []const u8 {
    if (name) |n| if (n.len > 0) return n;
    return switch (mode) {
        .open, .open_trajectory => "",
        .save_image => "zigmol.png",
        .save_session => "zigmol.zms",
        .save_html => "zigmol.html",
        .save_movie => "zigmol.gif",
        .save_script => "zigmol.zmc",
    };
}

pub fn title(mode: Mode) []const u8 {
    return switch (mode) {
        .open => "Open structure or session",
        .open_trajectory => "Open trajectory",
        .save_image => "Save image",
        .save_session => "Save session",
        .save_html => "Export web page",
        .save_movie => "Save movie",
        .save_script => "Save command script",
    };
}

/// Blocking: show the dialog and return the choice. Call from a worker thread.
/// `name` is the file name a save dialog starts with (null = generic).
pub fn run(gpa: std.mem.Allocator, io: std.Io, env: ?*const std.process.Environ.Map, mode: Mode, start_dir: ?[]const u8, name: ?[]const u8, owner: Owner) Result {
    if (builtin.os.tag == .windows) return runWindows(gpa, mode, start_dir, name, owner);
    if (builtin.os.tag != .linux) return .{ .problem = "no native file dialog on this platform" };
    const tool = findTool(env, io) orelse return .{ .problem = "no zenity / kdialog found" };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var argv: std.ArrayList([]const u8) = .empty;
    const default_name = defaultName(mode, name);
    const dir = start_dir orelse ".";
    switch (tool) {
        .zenity => {
            argv.appendSlice(arena, &.{ "zenity", "--file-selection", "--title", title(mode) }) catch return .{ .problem = "out of memory" };
            if (!mode.isOpen()) argv.appendSlice(arena, &.{ "--save", "--confirm-overwrite" }) catch return .{ .problem = "out of memory" };
            const filename = std.fmt.allocPrint(arena, "--filename={s}/{s}", .{ std.mem.trimEnd(u8, dir, "/"), default_name }) catch return .{ .problem = "out of memory" };
            argv.append(arena, filename) catch return .{ .problem = "out of memory" };
            const filter: []const u8 = switch (mode) {
                .open => "--file-filter=Structures and sessions | *.pdb *.ent *.cif *.mmcif *.sdf *.sd *.mol *.mol2 *.gro *.zms *.gz",
                .open_trajectory => "--file-filter=Trajectories | *.xtc *.dcd *.nc *.cif *.mmcif *.pdb *.ent",
                .save_image => "--file-filter=Images | *.png *.ppm",
                .save_session => "--file-filter=zigmol sessions | *.zms",
                .save_html => "--file-filter=Web pages | *.html *.htm",
                .save_movie => "--file-filter=Movies | *.gif *.apng *.mp4",
                .save_script => "--file-filter=zigmol scripts | *.zmc",
            };
            argv.appendSlice(arena, &.{ filter, "--file-filter=All files | *" }) catch return .{ .problem = "out of memory" };
            // modal to the window on X11 (zenity 4 accepts --attach and ignores it)
            argv.append(arena, "--modal") catch return .{ .problem = "out of memory" };
            if (owner.x11_window != 0) argv.append(arena, std.fmt.allocPrint(arena, "--attach={d}", .{owner.x11_window}) catch return .{ .problem = "out of memory" }) catch return .{ .problem = "out of memory" };
        },
        .kdialog => {
            const start = if (mode.isOpen()) dir else (std.fmt.allocPrint(arena, "{s}/{s}", .{ std.mem.trimEnd(u8, dir, "/"), default_name }) catch return .{ .problem = "out of memory" });
            const filter: []const u8 = switch (mode) {
                .open => "Structures and sessions (*.pdb *.ent *.cif *.mmcif *.sdf *.sd *.mol *.mol2 *.gro *.zms *.gz);;All files (*)",
                .open_trajectory => "Trajectories (*.xtc *.dcd *.nc *.cif *.mmcif *.pdb *.ent);;All files (*)",
                .save_image => "Images (*.png *.ppm);;All files (*)",
                .save_session => "zigmol sessions (*.zms);;All files (*)",
                .save_html => "Web pages (*.html *.htm);;All files (*)",
                .save_movie => "Movies (*.gif *.apng *.mp4);;All files (*)",
                .save_script => "zigmol scripts (*.zmc);;All files (*)",
            };
            argv.appendSlice(arena, &.{ "kdialog", if (mode.isOpen()) "--getopenfilename" else "--getsavefilename", start, filter, "--title", title(mode) }) catch return .{ .problem = "out of memory" };
            if (owner.x11_window != 0) argv.appendSlice(arena, &.{ "--attach", std.fmt.allocPrint(arena, "{d}", .{owner.x11_window}) catch return .{ .problem = "out of memory" } }) catch return .{ .problem = "out of memory" };
        },
    }
    const res = std.process.run(gpa, io, .{ .argv = argv.items, .stdout_limit = .limited(64 * 1024), .stderr_limit = .limited(16 * 1024) }) catch |e| {
        return .{ .problem = if (e == error.FileNotFound) "the file dialog tool disappeared" else "could not run the file dialog" };
    };
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    const chosen = std.mem.trim(u8, res.stdout, " \t\r\n");
    if (chosen.len == 0) return .{ .cancelled = true };
    return .{ .path = gpa.dupe(u8, chosen) catch null };
}

// ---------------------------------------------------------------- Windows (comdlg32)

const OPENFILENAMEW = extern struct {
    lStructSize: u32,
    hwndOwner: ?*anyopaque,
    hInstance: ?*anyopaque,
    lpstrFilter: ?[*:0]const u16,
    lpstrCustomFilter: ?[*:0]u16,
    nMaxCustFilter: u32,
    nFilterIndex: u32,
    lpstrFile: [*:0]u16,
    nMaxFile: u32,
    lpstrFileTitle: ?[*:0]u16,
    nMaxFileTitle: u32,
    lpstrInitialDir: ?[*:0]const u16,
    lpstrTitle: ?[*:0]const u16,
    Flags: u32,
    nFileOffset: u16,
    nFileExtension: u16,
    lpstrDefExt: ?[*:0]const u16,
    lCustData: usize,
    lpfnHook: ?*anyopaque,
    lpTemplateName: ?[*:0]const u16,
    pvReserved: ?*anyopaque,
    dwReserved: u32,
    FlagsEx: u32,
};

extern "comdlg32" fn GetOpenFileNameW(ofn: *OPENFILENAMEW) callconv(.winapi) c_int;
extern "comdlg32" fn GetSaveFileNameW(ofn: *OPENFILENAMEW) callconv(.winapi) c_int;

const OFN_FILEMUSTEXIST: u32 = 0x00001000;
const OFN_PATHMUSTEXIST: u32 = 0x00000800;
const OFN_OVERWRITEPROMPT: u32 = 0x00000002;
const OFN_NOCHANGEDIR: u32 = 0x00000008;
const OFN_EXPLORER: u32 = 0x00080000;

fn runWindows(gpa: std.mem.Allocator, mode: Mode, start_dir: ?[]const u8, name: ?[]const u8, owner: Owner) Result {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // filter: "name\0pattern\0...\0\0" as UTF-16
    const filter_utf8: []const u8 = switch (mode) {
        .open => "Structures and sessions\x00*.pdb;*.ent;*.cif;*.mmcif;*.sdf;*.sd;*.mol;*.mol2;*.gro;*.zms;*.gz\x00All files\x00*.*\x00",
        .open_trajectory => "Trajectories\x00*.xtc;*.dcd;*.nc;*.cif;*.mmcif;*.pdb;*.ent\x00All files\x00*.*\x00",
        .save_image => "PNG image\x00*.png\x00PPM image\x00*.ppm\x00",
        .save_session => "zigmol session\x00*.zms\x00",
        .save_html => "Web page\x00*.html\x00",
        .save_movie => "GIF movie\x00*.gif\x00APNG movie\x00*.apng\x00MP4 movie\x00*.mp4\x00",
        .save_script => "zigmol script\x00*.zmc\x00",
    };
    const filter = std.unicode.utf8ToUtf16LeAllocZ(arena, filter_utf8) catch return .{ .problem = "out of memory" };
    const file_buf = arena.allocSentinel(u16, 4096, 0) catch return .{ .problem = "out of memory" };
    @memset(file_buf, 0);
    const name16 = std.unicode.utf8ToUtf16LeAlloc(arena, defaultName(mode, name)) catch return .{ .problem = "out of memory" };
    @memcpy(file_buf[0..name16.len], name16);
    const dir16 = if (start_dir) |d| (std.unicode.utf8ToUtf16LeAllocZ(arena, d) catch null) else null;
    const title16 = std.unicode.utf8ToUtf16LeAllocZ(arena, title(mode)) catch return .{ .problem = "out of memory" };
    const def_ext = std.unicode.utf8ToUtf16LeAllocZ(arena, switch (mode) {
        .open, .open_trajectory => "",
        .save_image => "png",
        .save_session => "zms",
        .save_html => "html",
        .save_movie => "gif",
        .save_script => "zmc",
    }) catch return .{ .problem = "out of memory" };
    var ofn: OPENFILENAMEW = std.mem.zeroes(OPENFILENAMEW);
    ofn.lStructSize = @sizeOf(OPENFILENAMEW);
    // the dialog is modal to the main window: the OS disables it until the dialog closes and
    // flashes the dialog when the window is clicked
    ofn.hwndOwner = owner.hwnd;
    ofn.lpstrFilter = filter.ptr;
    ofn.nFilterIndex = 1;
    ofn.lpstrFile = file_buf.ptr;
    ofn.nMaxFile = @intCast(file_buf.len);
    ofn.lpstrInitialDir = if (dir16) |d| d.ptr else null;
    ofn.lpstrTitle = title16.ptr;
    ofn.lpstrDefExt = if (mode.isOpen()) null else def_ext.ptr;
    ofn.Flags = OFN_EXPLORER | OFN_NOCHANGEDIR | OFN_PATHMUSTEXIST | (if (mode.isOpen()) OFN_FILEMUSTEXIST else OFN_OVERWRITEPROMPT);
    const ok = if (mode.isOpen()) GetOpenFileNameW(&ofn) else GetSaveFileNameW(&ofn);
    if (ok == 0) return .{ .cancelled = true };
    const chosen = std.mem.sliceTo(file_buf, 0);
    const utf8 = std.unicode.utf16LeToUtf8Alloc(gpa, chosen) catch return .{ .problem = "bad path encoding" };
    return .{ .path = utf8 };
}

test "tool lookup does not crash without an environment" {
    _ = available(null, std.testing.io);
}
