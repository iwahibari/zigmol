//! zigmol entry point: parses the command line and runs the app.
//!
//!   zigmol [file|PDB id] [--repr ...] [--cmd "..."] [--platform any|x11|wayland|win32] [--frames N] ...
const std = @import("std");
const build_options = @import("build_options");
const App = @import("app.zig").App;
const AppOptions = @import("app.zig").Options;
const Platform = @import("platform/window.zig").Platform;
const Repr = @import("core/structure.zig").Repr;
const fetch = @import("io/fetch.zig");
const settings_mod = @import("platform/settings.zig");
const registry = @import("cmd/registry.zig");
const commands = @import("cmd/commands.zig");
const ipc = @import("platform/ipc.zig");
const mcp = @import("agent/mcp.zig");

pub const std_options: std.Options = .{
    .log_level = .info,
};

const usage =
    \\usage: zigmol [file|PDB id ...] [options]
    \\       zigmol mcp [--headless]           MCP server on stdio: relayed to the running window,
    \\                                         or served in this process without a window (--headless,
    \\                                         also when no window is running)
    \\  --repr <spheres|sticks|ballstick|lines>  initial representation
    \\  --cmd "<commands>"                  run commands after opening (';'-separated)
    \\  --platform <any|x11|wayland|win32>  window system (default: any)
    \\  --size <W>x<H>                      initial window size (default 1280x800)
    \\  --no-vsync                          present immediately
    \\  --no-libdecor                       Wayland: no libdecor decorations (saves GTK load)
    \\  --frames <N>                        exit after N frames (tests)
    \\  --screenshot <file.ppm>             save the last frame (with --frames) as PPM
    \\  --pick <x,y>                        test hook: click the view at this point on frame 2
    \\  --drag <x0,y0,x1,y1>                test hook: left-drag between these points (logical px) over frames 3-23
    \\  --ui <view|view-menu|view-fx|view-color|sequence|command|terminal|analysis|plugin|chat|chat-model|docks-closed|tabs|tab-menu|tab-rename|settings|theme|picker|open|open-native|open-traj>
    \\                                      test hook: initial panel / window for screenshots
    \\  --ask "<message>"                   test hook: send one chat message, print the transcript, exit
    \\  --plugin-dir <dir>                  also load plugins from <dir>/*/plugin.toml with permissions pre-approved
    \\  zigmol open <file>                  open a file in the already running window (used from the terminal tab)
    \\  --bench                             open, rotate 300 frames without vsync, print JSON
    \\  --bench-frames <N>                  with --bench: play N synthetic trajectory frames at 60 fps
    \\  --render <file.png|.ppm>            headless: render the view at --size, write it, exit
    \\  --headless                          no window: run --cmd / --script (and --render), then exit.
    \\                                      Headless runs start with the figure look (white, outline, AO, shadows)
    \\  --script <file|->                   run commands from a file, one per line (# comments); - = stdin
    \\  --json                              headless: print one JSON line per command on stdout
    \\                                      (exit status 1 when a command failed)
    \\  --strict                            headless: stop at the first failing command
    \\  --golden <dir> [--update-golden]    headless: run the golden image tests in <dir>
    \\  --write-commands-doc <file.md>      write docs/commands.md from the registry and exit
    \\  --install-desktop / --uninstall-desktop   Linux: add / remove the desktop entry and icons (~/.local/share)
    \\  --version / --help
    \\
    \\environment: ZIGMOL_NO_SETTINGS=1 keeps settings in memory (tests);
    \\             ZIGMOL_DEBUG_PICK=<out.pgm> dumps the pick id buffer.
    \\
;

extern "kernel32" fn AttachConsole(dwProcessId: u32) callconv(.winapi) c_int;

pub fn main(init: std.process.Init) !void {
    // Windows builds are GUI-subsystem (no console window from Explorer); when started from
    // a console, attach to it so --help, --version and --bench still talk to it. Only when no
    // standard handles were inherited: a parent that pipes stdio (`claude` running `zigmol mcp`,
    // or `> out.txt`) must keep its pipes.
    if (@import("builtin").os.tag == .windows) {
        const pp = std.os.windows.peb().ProcessParameters;
        if (@intFromPtr(pp.hStdOutput) == 0 and @intFromPtr(pp.hStdError) == 0 and @intFromPtr(pp.hStdInput) == 0) _ = AttachConsole(0xFFFFFFFF);
    }
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var cli = parseArgs(args[1..]) catch |e| switch (e) {
        error.Help => {
            std.debug.print("{s}", .{usage});
            return;
        },
        error.Version => {
            std.debug.print("zigmol {s}\n", .{build_options.version});
            return;
        },
        else => {
            std.debug.print("zigmol: invalid arguments\n{s}", .{usage});
            std.process.exit(2);
        },
    };
    if (cli.commands_doc) |path| {
        try writeCommandsDoc(init.io, path);
        return;
    }
    var socket_buf: [std.fs.max_path_bytes]u8 = undefined;
    const socket_path: ?[]const u8 = ipc.socketPath(&socket_buf, init.io, init.environ_map) catch null;
    if (cli.mcp and !cli.app.headless) {
        // relay to the window when one is listening; otherwise serve from this process
        if (socket_path != null and mcp.windowListening(init.io, socket_path.?)) {
            try mcp.serve(init.gpa, init.io, socket_path.?);
            return;
        }
        cli.app.headless = true;
    }
    if (cli.open_remote) |file| {
        // `zigmol open model.cif` from the terminal tab: open in the running window
        var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
        const abs: []const u8 = if (std.Io.Dir.cwd().realPathFile(init.io, file, &abs_buf)) |n| abs_buf[0..n] else |_| file;
        var js: std.Io.Writer.Allocating = .init(init.gpa);
        defer js.deinit();
        const open_cmd = try std.fmt.allocPrint(init.gpa, "open \"{s}\"", .{abs});
        defer init.gpa.free(open_cmd);
        try js.writer.print("{{\"commands\":[{f}]}}", .{std.json.fmt(open_cmd, .{})});
        const resp = ipc.call(init.gpa, init.io, socket_path orelse return error.NoSocketPath, "run_commands", js.written()) catch |e| {
            std.debug.print("zigmol open: no running zigmol window ({s})\n", .{@errorName(e)});
            std.process.exit(1);
        };
        defer init.gpa.free(resp.text);
        std.debug.print("{s}\n", .{if (resp.ok) "opened in the running window" else resp.text});
        if (!resp.ok) std.process.exit(1);
        return;
    }

    var opts = cli.app;
    var cache_buf: [std.fs.max_path_bytes]u8 = undefined;
    opts.cache_dir = fetch.cacheDir(&cache_buf, init.environ_map) catch ".";
    var config_buf: [std.fs.max_path_bytes]u8 = undefined;
    opts.config_dir = if (init.environ_map.get("ZIGMOL_NO_SETTINGS") != null) null else settings_mod.configDir(&config_buf, init.environ_map) catch null;
    opts.environ = init.environ_map;
    opts.socket_path = socket_path;
    if (init.environ_map.get("ZIGMOL_DEBUG_PICK")) |path| @import("render/mol_renderer.zig").MolRenderer.debug_dump_path = path;
    if (init.environ_map.get("ZIGMOL_NO_CJK") != null) @import("ui/imgui.zig").disable_cjk = true;
    if (init.environ_map.get("ZIGMOL_DEBUG_WINDOW") != null) opts.debug_window = true;
    if (init.environ_map.get("ZIGMOL_PLUGIN_LOG")) |lvl| opts.plugin_log = std.meta.stringToEnum(@import("plugin/runtime.zig").LogLevel, lvl) orelse .warning;
    if (cli.desktop != .none) {
        const desktop = @import("desktop.zig");
        var out: std.Io.Writer.Allocating = .init(init.gpa);
        defer out.deinit();
        const res = if (cli.desktop == .install) desktop.install(init.gpa, init.io, init.environ_map, &out.writer) else desktop.uninstall(init.io, init.environ_map, &out.writer);
        res catch |e| {
            std.debug.print("desktop entry: {s}\n", .{@errorName(e)});
            return error.DesktopEntry;
        };
        std.debug.print("{s}", .{out.written()});
        return;
    }
    if (cli.golden_dir) |dir| {
        opts.headless = true;
        opts.config_dir = null; // golden renders must not depend on the user's setting.json
        const app = try App.init(init.gpa, init.io, opts);
        defer app.deinit();
        const ok = try @import("golden.zig").run(init.gpa, init.io, app, dir, cli.update_golden);
        if (!ok) std.process.exit(1);
        return;
    }
    if (opts.render != null) opts.headless = true;
    if (cli.mcp) {
        opts.headless = true;
        opts.socket_path = null; // no IPC server of our own
    }
    // headless figure runs start from the publication look (golden tests above keep the interactive defaults)
    if (opts.headless) opts.figure_defaults = true;
    const app = try App.init(init.gpa, init.io, opts);
    defer app.deinit();
    if (cli.mcp) {
        try app.serveMcp();
        return;
    }
    if (opts.headless) {
        app.runHeadless() catch |e| switch (e) {
            error.CommandFailed => std.process.exit(1),
            else => return e,
        };
        return;
    }
    try app.run();
}

/// Generate docs/commands.md from the command registry (`zig build docs`).
fn writeCommandsDoc(io: std.Io, path: []const u8) !void {
    var file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var wbuf: [8192]u8 = undefined;
    var writer = file.writer(io, &wbuf);
    const reg: registry.Registry = .{ .commands = &commands.all };
    try reg.writeMarkdown(&writer.interface);
    try writer.interface.flush();
}

const ParseError = error{ Help, Version, InvalidArgument, MissingValue };

pub const Cli = struct {
    app: AppOptions = .{},
    commands_doc: ?[]const u8 = null,
    golden_dir: ?[]const u8 = null,
    desktop: enum { none, install, uninstall } = .none,
    mcp: bool = false,
    update_golden: bool = false,
    /// `zigmol open <file>`: forward to the running window.
    open_remote: ?[]const u8 = null,
};

pub fn parseArgs(args: []const [:0]const u8) ParseError!Cli {
    var cli: Cli = .{};
    const opts = &cli.app;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) return error.Help;
        if (std.mem.eql(u8, a, "--version")) return error.Version;
        if (std.mem.eql(u8, a, "--no-vsync")) {
            opts.vsync = false;
        } else if (std.mem.eql(u8, a, "--no-libdecor")) {
            opts.libdecor = false;
        } else if (std.mem.eql(u8, a, "--bench")) {
            opts.bench = true;
        } else if (std.mem.eql(u8, a, "--bench-frames")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opts.bench_frames = std.fmt.parseInt(u32, args[i], 10) catch return error.InvalidArgument;
        } else if (std.mem.eql(u8, a, "--pick")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            const comma = std.mem.indexOfScalar(u8, args[i], ',') orelse return error.InvalidArgument;
            opts.pick_test = .{
                std.fmt.parseFloat(f32, args[i][0..comma]) catch return error.InvalidArgument,
                std.fmt.parseFloat(f32, args[i][comma + 1 ..]) catch return error.InvalidArgument,
            };
        } else if (std.mem.eql(u8, a, "--drag")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            var it = std.mem.splitScalar(u8, args[i], ',');
            var vals: [4]f32 = undefined;
            for (&vals) |*v| v.* = std.fmt.parseFloat(f32, it.next() orelse return error.InvalidArgument) catch return error.InvalidArgument;
            opts.drag_test = vals;
        } else if (std.mem.eql(u8, a, "--cmd")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opts.cmd = args[i];
        } else if (std.mem.eql(u8, a, "--script")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opts.script = args[i];
        } else if (std.mem.eql(u8, a, "--headless")) {
            opts.headless = true;
        } else if (std.mem.eql(u8, a, "--json")) {
            opts.json = true;
        } else if (std.mem.eql(u8, a, "--strict")) {
            opts.strict = true;
        } else if (std.mem.eql(u8, a, "--plugin-dir")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            if (opts.plugin_dir_count < opts.plugin_dirs.len) {
                opts.plugin_dirs[opts.plugin_dir_count] = args[i];
                opts.plugin_dir_count += 1;
            }
        } else if (std.mem.eql(u8, a, "--ask")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opts.ask = args[i];
        } else if (std.mem.eql(u8, a, "--ui")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opts.ui = args[i];
        } else if (std.mem.eql(u8, a, "--render")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opts.render = args[i];
        } else if (std.mem.eql(u8, a, "--install-desktop")) {
            cli.desktop = .install;
        } else if (std.mem.eql(u8, a, "--uninstall-desktop")) {
            cli.desktop = .uninstall;
        } else if (std.mem.eql(u8, a, "--golden")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            cli.golden_dir = args[i];
        } else if (std.mem.eql(u8, a, "--update-golden")) {
            cli.update_golden = true;
        } else if (std.mem.eql(u8, a, "--write-commands-doc")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            cli.commands_doc = args[i];
        } else if (std.mem.eql(u8, a, "--repr")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            const r = args[i];
            opts.repr = if (std.mem.eql(u8, r, "spheres")) Repr{ .spheres = true } else if (std.mem.eql(u8, r, "sticks")) Repr{ .sticks = true } else if (std.mem.eql(u8, r, "ballstick")) Repr{ .ballstick = true } else if (std.mem.eql(u8, r, "lines")) Repr{ .lines = true } else return error.InvalidArgument;
        } else if (std.mem.eql(u8, a, "--platform")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opts.platform = std.meta.stringToEnum(Platform, args[i]) orelse return error.InvalidArgument;
        } else if (std.mem.eql(u8, a, "--frames")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opts.frames = std.fmt.parseInt(u32, args[i], 10) catch return error.InvalidArgument;
        } else if (std.mem.eql(u8, a, "--screenshot")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opts.screenshot = args[i];
        } else if (std.mem.eql(u8, a, "--size")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            const x = std.mem.indexOfScalar(u8, args[i], 'x') orelse return error.InvalidArgument;
            opts.width = std.fmt.parseInt(u32, args[i][0..x], 10) catch return error.InvalidArgument;
            opts.height = std.fmt.parseInt(u32, args[i][x + 1 ..], 10) catch return error.InvalidArgument;
        } else if (std.mem.startsWith(u8, a, "-")) {
            return error.InvalidArgument;
        } else if (std.mem.eql(u8, a, "mcp") and opts.file == null) {
            cli.mcp = true;
        } else if (std.mem.eql(u8, a, "open") and opts.file == null and i + 1 < args.len) {
            i += 1;
            cli.open_remote = args[i];
        } else if (opts.file == null) {
            opts.file = a;
        } else {
            if (opts.more_files_len >= @import("app.zig").max_more_files) return error.InvalidArgument;
            opts.more_files[opts.more_files_len] = a;
            opts.more_files_len += 1;
        }
    }
    return cli;
}

test "parseArgs" {
    const cli = try parseArgs(&.{ "model.cif", "--frames", "3", "--platform", "x11", "--no-vsync", "--size", "640x480", "--cmd", "color red; show spheres" });
    const o = cli.app;
    try std.testing.expectEqualStrings("model.cif", o.file.?);
    const two = try parseArgs(&.{ "a.pdb", "--no-vsync", "b.cif", "c.sdf" });
    try std.testing.expectEqualStrings("a.pdb", two.app.file.?);
    try std.testing.expectEqual(@as(usize, 2), two.app.more_files_len);
    try std.testing.expectEqualStrings("c.sdf", two.app.more_files[1]);
    try std.testing.expectEqual(@as(u32, 3), o.frames);
    try std.testing.expectEqual(Platform.x11, o.platform);
    try std.testing.expect(!o.vsync);
    try std.testing.expectEqual(@as(u32, 640), o.width);
    try std.testing.expectEqual(@as(u32, 480), o.height);
    try std.testing.expectEqualStrings("color red; show spheres", o.cmd.?);
    try std.testing.expectError(error.InvalidArgument, parseArgs(&.{"--bogus"}));
    try std.testing.expectError(error.MissingValue, parseArgs(&.{"--frames"}));
    try std.testing.expectError(error.Help, parseArgs(&.{"-h"}));
    const d = try parseArgs(&.{ "--write-commands-doc", "x.md" });
    try std.testing.expectEqualStrings("x.md", d.commands_doc.?);
    const h = try parseArgs(&.{ "mcp", "--headless" });
    try std.testing.expect(h.mcp and h.app.headless);
    const sc = try parseArgs(&.{ "1crn.pdb", "--headless", "--script", "-", "--json", "--strict" });
    try std.testing.expect(sc.app.headless and sc.app.json and sc.app.strict);
    try std.testing.expectEqualStrings("-", sc.app.script.?);
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("log.zig");
    _ = @import("ui/theme.zig");
    _ = @import("ui/widgets.zig");
    _ = @import("render/gpu.zig");
    _ = @import("core/elements.zig");
    _ = @import("core/structure.zig");
    _ = @import("core/bonds.zig");
    _ = @import("core/ss.zig");
    _ = @import("io/pdb.zig");
    _ = @import("io/mmcif.zig");
    _ = @import("io/trajectory.zig");
    _ = @import("core/sasa.zig");
    _ = @import("io/loader.zig");
    _ = @import("core/scene.zig");
    _ = @import("render/math.zig");
    _ = @import("render/camera.zig");
    _ = @import("cmd/camera_path.zig");
    _ = @import("ui/theme_file.zig");
    _ = @import("cmd/spec.zig");
    _ = @import("cmd/color.zig");
    _ = @import("core/schemes.zig");
    _ = @import("platform/settings.zig");
    _ = @import("cmd/engine.zig");
    _ = @import("io/png.zig");
    _ = @import("io/gif.zig");
    _ = @import("io/apng.zig");
    _ = @import("render/cartoon.zig");
    _ = @import("render/sdf_font.zig");
    _ = @import("golden.zig");
    _ = @import("agent/tools.zig");
    _ = @import("agent/bridge.zig");
    _ = @import("platform/ipc.zig");
    _ = @import("agent/mcp.zig");
    _ = @import("agent/guide.zig");
    _ = @import("agent/llm.zig");
    _ = @import("agent/chat.zig");
    _ = @import("plugin/runtime.zig");
    _ = @import("plugin/manifest.zig");
    _ = @import("plugin/host.zig");
    _ = @import("plugin/manager.zig");
    _ = @import("render/overlay.zig");
    _ = @import("core/analysis.zig");
    _ = @import("io/sdf.zig");
    _ = @import("io/session.zig");
    _ = @import("terminal/vt.zig");
    _ = @import("agent/claude_code.zig");
    _ = @import("agent/copilot.zig");
    _ = @import("platform/native_dialog.zig");
    _ = @import("terminal/pty.zig");
    _ = @import("terminal/terminal.zig");
    _ = @import("io/mol2.zig");
    _ = @import("io/gro.zig");
    _ = @import("ui/trajectory_dialog.zig");
    _ = @import("render/surface.zig");
}
