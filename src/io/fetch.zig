//! Download PDB entries from RCSB into the user cache (~/.cache/zigmol/pdb).
const std = @import("std");
const log = @import("../log.zig");

pub const rcsb_url = "https://files.rcsb.org/download/";

/// Cache directory for downloaded entries: $XDG_CACHE_HOME/zigmol/pdb or ~/.cache/zigmol/pdb.
pub fn cacheDir(buf: []u8, env: *const std.process.Environ.Map) ![]const u8 {
    if (env.get("XDG_CACHE_HOME")) |x| return std.fmt.bufPrint(buf, "{s}/zigmol/pdb", .{x});
    const home = env.get("HOME") orelse env.get("USERPROFILE") orelse ".";
    return std.fmt.bufPrint(buf, "{s}/.cache/zigmol/pdb", .{home});
}

pub fn cachedPath(buf: []u8, cache_dir: []const u8, id: []const u8) ![]const u8 {
    const dir = cache_dir;
    var lower: [8]u8 = undefined;
    const n = @min(id.len, lower.len);
    for (id[0..n], 0..) |ch, i| lower[i] = std.ascii.toLower(ch);
    return std.fmt.bufPrint(buf, "{s}/{s}.cif", .{ dir, lower[0..n] });
}

/// Return the mmCIF text of `id`, downloading it to `path` if it is not cached.
pub fn pdbEntry(gpa: std.mem.Allocator, io: std.Io, id: []const u8, path: []const u8) ![]u8 {
    const cwd = std.Io.Dir.cwd();
    if (cwd.readFileAlloc(io, path, gpa, .limited(4 << 30))) |text| {
        log.info("open {s}: using cached {s}", .{ id, path });
        return text;
    } else |_| {}

    var upper: [8]u8 = undefined;
    const n = @min(id.len, upper.len);
    for (id[0..n], 0..) |ch, i| upper[i] = std.ascii.toUpper(ch);
    var url_buf: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "{s}{s}.cif", .{ rcsb_url, upper[0..n] });
    log.info("open {s}: downloading {s}", .{ id, url });

    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var body: std.Io.Writer.Allocating = .init(gpa);
    defer body.deinit();
    const result = try client.fetch(.{
        .location = .{ .url = url },
        .response_writer = &body.writer,
    });
    if (result.status != .ok) {
        log.err("open {s}: HTTP {d}", .{ id, @backingInt(result.status) });
        return error.HttpError;
    }
    const text = try body.toOwnedSlice();
    errdefer gpa.free(text);

    // Cache it (best effort).
    if (std.fs.path.dirname(path)) |dir| {
        cwd.createDirPath(io, dir) catch {};
    }
    cwd.writeFile(io, .{ .sub_path = path, .data = text }) catch |e| log.warn("open {s}: could not cache ({s})", .{ id, @errorName(e) });
    return text;
}
