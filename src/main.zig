//! zigmol entry point: parses the command line and runs the app.
//!
//!   zigmol [file] [--platform any|x11|wayland|win32] [--frames N] [--no-vsync] [--size WxH]
const std = @import("std");
const build_options = @import("build_options");
const App = @import("app.zig").App;
const AppOptions = @import("app.zig").Options;
const Platform = @import("platform/window.zig").Platform;

pub const std_options: std.Options = .{
    .log_level = .info,
};

const usage =
    \\usage: zigmol [file] [options]
    \\  --platform <any|x11|wayland|win32>  window system (default: any)
    \\  --frames <N>                        exit after N frames (tests)
    \\  --no-vsync                          present immediately
    \\  --size <W>x<H>                      initial window size (default 1280x800)
    \\  --screenshot <file.ppm>             save the last frame (with --frames) as PPM
    \\  --no-libdecor                       Wayland: no libdecor decorations (saves GTK load)
    \\  --version / --help
    \\
;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const opts = parseArgs(args[1..]) catch |e| switch (e) {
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

    const app = try App.init(init.gpa, init.io, opts);
    defer app.deinit();
    try app.run();
}

const ParseError = error{ Help, Version, InvalidArgument, MissingValue };

pub fn parseArgs(args: []const [:0]const u8) ParseError!AppOptions {
    var opts: AppOptions = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) return error.Help;
        if (std.mem.eql(u8, a, "--version")) return error.Version;
        if (std.mem.eql(u8, a, "--no-vsync")) {
            opts.vsync = false;
        } else if (std.mem.eql(u8, a, "--no-libdecor")) {
            opts.libdecor = false;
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
        } else {
            opts.file = a;
        }
    }
    return opts;
}

test "parseArgs" {
    const o = try parseArgs(&.{ "model.cif", "--frames", "3", "--platform", "x11", "--no-vsync", "--size", "640x480" });
    try std.testing.expectEqualStrings("model.cif", o.file.?);
    try std.testing.expectEqual(@as(u32, 3), o.frames);
    try std.testing.expectEqual(Platform.x11, o.platform);
    try std.testing.expect(!o.vsync);
    try std.testing.expectEqual(@as(u32, 640), o.width);
    try std.testing.expectEqual(@as(u32, 480), o.height);
    try std.testing.expectError(error.InvalidArgument, parseArgs(&.{"--bogus"}));
    try std.testing.expectError(error.MissingValue, parseArgs(&.{"--frames"}));
    try std.testing.expectError(error.Help, parseArgs(&.{"-h"}));
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("log.zig");
    _ = @import("ui/theme.zig");
    _ = @import("ui/widgets.zig");
    _ = @import("render/gpu.zig");
}
