//! `zigmol --install-desktop`: register the app with the Linux desktop so docks, Alt-Tab and
//! file managers show its name and icon instead of "unknown application". Writes a
//! freedesktop.org entry (`applications/zigmol.desktop`, Exec = this binary) and the icon
//! set (`icons/hicolor/<size>x<size>/apps/zigmol.png`) under `$XDG_DATA_HOME`
//! (default `~/.local/share`). The window's app id / WM_CLASS is "zigmol" (window.zig), which
//! is what the desktop entry is matched by.
const std = @import("std");
const assets = @import("assets");

pub const app_id = "zigmol";

const icons = [_]struct { size: []const u8, png: []const u8 }{
    .{ .size = "16", .png = assets.icon_16 },
    .{ .size = "24", .png = assets.icon_24 },
    .{ .size = "32", .png = assets.icon_32 },
    .{ .size = "48", .png = assets.icon_48 },
    .{ .size = "64", .png = assets.icon_64 },
    .{ .size = "128", .png = assets.icon_128 },
    .{ .size = "256", .png = assets.icon_256 },
    .{ .size = "512", .png = assets.icon_512 },
};

/// Where entries go: `$XDG_DATA_HOME`, else `$HOME/.local/share`.
fn dataHome(buf: []u8, env: *const std.process.Environ.Map) ![]const u8 {
    if (env.get("XDG_DATA_HOME")) |d| if (d.len > 0) return try std.fmt.bufPrint(buf, "{s}", .{d});
    const home = env.get("HOME") orelse return error.NoHome;
    return try std.fmt.bufPrint(buf, "{s}/.local/share", .{home});
}

/// Install the desktop entry and icons; `w` receives a report of what was written.
pub fn install(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, w: *std.Io.Writer) !void {
    var data_buf: [std.fs.max_path_bytes]u8 = undefined;
    const data = try dataHome(&data_buf, env);
    const exe = try std.process.executablePathAlloc(io, gpa);
    defer gpa.free(exe);
    const cwd = std.Io.Dir.cwd();

    // icons
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    for (icons) |ic| {
        const dir = try std.fmt.bufPrint(&path_buf, "{s}/icons/hicolor/{s}x{s}/apps", .{ data, ic.size, ic.size });
        try cwd.createDirPath(io, dir);
        var file_buf: [std.fs.max_path_bytes]u8 = undefined;
        const file = try std.fmt.bufPrint(&file_buf, "{s}/{s}.png", .{ dir, app_id });
        try cwd.writeFile(io, .{ .sub_path = file, .data = ic.png });
    }
    try w.print("icons: {s}/icons/hicolor/<size>x<size>/apps/{s}.png ({d} sizes)\n", .{ data, app_id, icons.len });

    // the entry
    const app_dir = try std.fmt.bufPrint(&path_buf, "{s}/applications", .{data});
    try cwd.createDirPath(io, app_dir);
    var entry: std.Io.Writer.Allocating = .init(gpa);
    defer entry.deinit();
    try entry.writer.print(
        \\[Desktop Entry]
        \\Type=Application
        \\Version=1.5
        \\Name=zigmol
        \\GenericName=Molecular viewer
        \\Comment=Fast, light viewer for molecular structures
        \\Exec="{s}" %F
        \\Icon={s}
        \\Terminal=false
        \\Categories=Science;Chemistry;Biology;Education;
        \\MimeType=chemical/x-pdb;chemical/x-mmcif;chemical/x-cif;chemical/x-mdl-sdfile;chemical/x-mdl-molfile;chemical/x-mol2;
        \\StartupWMClass={s}
        \\Keywords=protein;structure;pdb;molecule;
        \\
    , .{ exe, app_id, app_id });
    var entry_buf: [std.fs.max_path_bytes]u8 = undefined;
    const entry_path = try std.fmt.bufPrint(&entry_buf, "{s}/{s}.desktop", .{ app_dir, app_id });
    try cwd.writeFile(io, .{ .sub_path = entry_path, .data = entry.written() });
    try w.print("entry: {s} (Exec={s})\n", .{ entry_path, exe });
    try w.print("Desktops pick the entry up at once or after a re-login; run `update-desktop-database {s}` if a file manager does not offer zigmol for structure files.\n", .{app_dir});
}

/// Remove what `install` wrote.
pub fn uninstall(io: std.Io, env: *const std.process.Environ.Map, w: *std.Io.Writer) !void {
    var data_buf: [std.fs.max_path_bytes]u8 = undefined;
    const data = try dataHome(&data_buf, env);
    const cwd = std.Io.Dir.cwd();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    for (icons) |ic| {
        const file = try std.fmt.bufPrint(&path_buf, "{s}/icons/hicolor/{s}x{s}/apps/{s}.png", .{ data, ic.size, ic.size, app_id });
        cwd.deleteFile(io, file) catch {};
    }
    const entry_path = try std.fmt.bufPrint(&path_buf, "{s}/applications/{s}.desktop", .{ data, app_id });
    cwd.deleteFile(io, entry_path) catch {};
    try w.print("removed {s} and the icons\n", .{entry_path});
}
