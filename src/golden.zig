//! Golden image tests (docs/SPEC.md §11 M3): render fixed scenes headless and
//! compare them with the PNGs in tests/golden. Cases live in `cases.txt`, one
//! per line: `name | file | commands`. `--update-golden` rewrites the references.
//! Actual renders always go to zig-out/golden/<name>.png for inspection.
const std = @import("std");
const App = @import("app.zig").App;
const png = @import("io/png.zig");
const log = @import("log.zig");

pub const width: u32 = 640;
pub const height: u32 = 480;

/// Tolerances: a pixel is "bad" when any channel differs by more than `bad_delta`;
/// the case fails when more than `max_bad_fraction` of pixels are bad or the mean
/// absolute difference exceeds `max_mean`. GPUs (Intel vs lavapipe) differ slightly.
pub const bad_delta: u8 = 32;
pub const max_bad_fraction: f64 = 0.01;
pub const max_mean: f64 = 2.0;

pub const Case = struct { name: []const u8, file: []const u8, commands: []const u8 };

pub fn parseCases(arena: std.mem.Allocator, text: []const u8) ![]Case {
    var list: std.ArrayList(Case) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var parts = std.mem.splitScalar(u8, line, '|');
        const name = std.mem.trim(u8, parts.next() orelse continue, " \t");
        const file = std.mem.trim(u8, parts.next() orelse return error.BadCase, " \t");
        const cmds = std.mem.trim(u8, parts.next() orelse "", " \t");
        try list.append(arena, .{ .name = name, .file = file, .commands = cmds });
    }
    return list.items;
}

pub const Diff = struct { bad: usize, mean: f64, total: usize };

pub fn compare(a: png.Image, b: png.Image) ?Diff {
    if (a.width != b.width or a.height != b.height) return null;
    var bad: usize = 0;
    var sum: u64 = 0;
    const n = @as(usize, a.width) * a.height;
    for (0..n) |i| {
        var worst: u8 = 0;
        for (0..3) |ch| {
            const d = @abs(@as(i16, a.rgba[i * 4 + ch]) - @as(i16, b.rgba[i * 4 + ch]));
            sum += @intCast(d);
            worst = @max(worst, @as(u8, @intCast(d)));
        }
        if (worst > bad_delta) bad += 1;
    }
    return .{ .bad = bad, .mean = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(n * 3)), .total = n };
}

pub fn run(gpa: std.mem.Allocator, io: std.Io, app: *App, dir: []const u8, update: bool) !bool {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = std.Io.Dir.cwd();
    const cases_path = try std.fmt.allocPrint(arena, "{s}/cases.txt", .{dir});
    const text = try cwd.readFileAlloc(io, cases_path, arena, .limited(1 << 20));
    const cases = try parseCases(arena, text);
    cwd.createDirPath(io, "zig-out/golden") catch {};
    var all_ok = true;
    for (cases) |cs| {
        _ = app.engine.run(.cmd, "close");
        // every case starts from the interactive defaults: `set` changes of one case (legend,
        // effects, background) must not leak into the next
        app.scene.view = .{};
        var cb: [1024]u8 = undefined;
        const open_cmd = try std.fmt.bufPrint(&cb, "open \"{s}\"", .{cs.file});
        const o = app.engine.run(.cmd, open_cmd);
        if (!o.ok) {
            std.debug.print("golden {s}: cannot open {s}: {s}\n", .{ cs.name, cs.file, o.message });
            all_ok = false;
            continue;
        }
        if (cs.commands.len > 0) {
            const r = app.engine.run(.cmd, cs.commands);
            if (!r.ok) {
                std.debug.print("golden {s}: command failed: {s}\n", .{ cs.name, r.message });
                all_ok = false;
                continue;
            }
        }
        var img = try app.renderImage(width, height, false, 1);
        defer img.deinit(gpa);
        const actual: png.Image = .{ .width = img.width, .height = img.height, .rgba = img.rgba };
        const out_path = try std.fmt.allocPrint(arena, "zig-out/golden/{s}.png", .{cs.name});
        try png.writeFile(io, gpa, out_path, actual);
        const ref_path = try std.fmt.allocPrint(arena, "{s}/{s}.png", .{ dir, cs.name });
        if (update) {
            try png.writeFile(io, gpa, ref_path, actual);
            std.debug.print("golden {s}: updated {s}\n", .{ cs.name, ref_path });
            continue;
        }
        const ref = png.readFile(io, gpa, ref_path) catch |e| {
            std.debug.print("golden {s}: missing reference {s} ({s}); run with --update-golden\n", .{ cs.name, ref_path, @errorName(e) });
            all_ok = false;
            continue;
        };
        defer gpa.free(ref.rgba);
        const d = compare(actual, ref) orelse {
            std.debug.print("golden {s}: size mismatch\n", .{cs.name});
            all_ok = false;
            continue;
        };
        const frac = @as(f64, @floatFromInt(d.bad)) / @as(f64, @floatFromInt(d.total));
        const ok = frac <= max_bad_fraction and d.mean <= max_mean;
        std.debug.print("golden {s}: {s} (bad {d:.3}% of pixels, mean diff {d:.2})\n", .{ cs.name, if (ok) "ok" else "FAIL", frac * 100, d.mean });
        if (!ok) all_ok = false;
    }
    return all_ok;
}

test "parse cases" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const cases = try parseCases(arena_state.allocator(),
        \\# comment
        \\crn_cartoon | tests/fixtures/1crn.pdb | color rainbow
        \\crn_plain | tests/fixtures/1crn.pdb |
    );
    try std.testing.expectEqual(@as(usize, 2), cases.len);
    try std.testing.expectEqualStrings("crn_cartoon", cases[0].name);
    try std.testing.expectEqualStrings("color rainbow", cases[0].commands);
    try std.testing.expectEqualStrings("", cases[1].commands);
}

test "compare counts bad pixels" {
    var a = [_]u8{ 0, 0, 0, 255, 100, 100, 100, 255 };
    var b = [_]u8{ 0, 0, 0, 255, 100, 100, 180, 255 };
    const d = compare(.{ .width = 2, .height = 1, .rgba = &a }, .{ .width = 2, .height = 1, .rgba = &b }).?;
    try std.testing.expectEqual(@as(usize, 1), d.bad);
    try std.testing.expectEqual(@as(usize, 2), d.total);
}
