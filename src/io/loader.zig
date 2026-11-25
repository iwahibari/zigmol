//! Open a structure from a file path or a PDB id (fetched from RCSB into the cache).
const std = @import("std");
const structure = @import("../core/structure.zig");
const Structure = structure.Structure;
const pdb = @import("pdb.zig");
const mmcif = @import("mmcif.zig");
const sdf = @import("sdf.zig");
const mol2 = @import("mol2.zig");
const bonds = @import("../core/bonds.zig");
const ss = @import("../core/ss.zig");
const fetch = @import("fetch.zig");
const log = @import("../log.zig");

pub const Format = enum { pdb, mmcif, sdf, mol2, session };

pub const Timing = struct {
    read_ms: f64 = 0,
    parse_ms: f64 = 0,
    bonds_ms: f64 = 0,
    bytes: usize = 0,
};

pub const max_file_size: usize = 4 << 30;

pub fn detectFormat(path: []const u8, text: []const u8) Format {
    const ext = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(ext, ".cif") or std.ascii.eqlIgnoreCase(ext, ".mmcif")) return .mmcif;
    if (std.ascii.eqlIgnoreCase(ext, ".pdb") or std.ascii.eqlIgnoreCase(ext, ".ent")) return .pdb;
    if (std.ascii.eqlIgnoreCase(ext, ".sdf") or std.ascii.eqlIgnoreCase(ext, ".sd") or std.ascii.eqlIgnoreCase(ext, ".mol")) return .sdf;
    if (std.ascii.eqlIgnoreCase(ext, ".mol2")) return .mol2;
    if (std.ascii.eqlIgnoreCase(ext, ".zms")) return .session;
    if (std.mem.startsWith(u8, text, "@<TRIPOS>")) return .mol2;
    if (std.mem.startsWith(u8, text, "data_")) return .mmcif;
    return .pdb;
}

/// Looks like a 4-character PDB id (digit followed by 3 alphanumerics).
pub fn looksLikePdbId(s: []const u8) bool {
    if (s.len != 4) return false;
    if (!std.ascii.isDigit(s[0])) return false;
    for (s[1..]) |ch| if (!std.ascii.isAlphanumeric(ch)) return false;
    return true;
}

fn nowMs(io: std.Io) f64 {
    return @as(f64, @floatFromInt(std.Io.Timestamp.now(io, .awake).nanoseconds)) / 1e6;
}

/// Parse text into a new heap-allocated structure and infer bonds.
pub fn parseText(gpa: std.mem.Allocator, io: std.Io, name: []const u8, format: Format, text: []const u8, timing: *Timing) !*Structure {
    const s = try gpa.create(Structure);
    errdefer gpa.destroy(s);
    s.* = Structure.init(gpa);
    errdefer s.deinit();
    const t0 = nowMs(io);
    switch (format) {
        .pdb => try pdb.parse(gpa, s, text),
        .mmcif => try mmcif.parse(gpa, s, text),
        .sdf => try sdf.parse(gpa, s, text),
        .mol2 => try mol2.parse(gpa, s, text),
        .session => return error.NotAStructure,
    }
    const t1 = nowMs(io);
    // small-molecule formats carry their own bond block
    if (format != .sdf and format != .mol2) try bonds.infer(gpa, s);
    // secondary structure from the file wins; otherwise a DSSP-like assignment
    ss.assign(gpa, s) catch |e| log.warn("secondary structure assignment failed: {s}", .{@errorName(e)});
    const t2 = nowMs(io);
    timing.parse_ms = t1 - t0;
    timing.bonds_ms = t2 - t1;
    timing.bytes = text.len;
    s.name = try s.allocator().dupe(u8, name);
    return s;
}

/// Open `spec`: an existing file path, or a PDB id to fetch.
pub fn open(gpa: std.mem.Allocator, io: std.Io, spec: []const u8, cache_dir: []const u8, timing: *Timing) !*Structure {
    const t0 = nowMs(io);
    var text: []u8 = undefined;
    var name: []const u8 = spec;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var path: []const u8 = spec;
    const cwd = std.Io.Dir.cwd();
    text = cwd.readFileAlloc(io, spec, gpa, .limited(max_file_size)) catch |e| blk: {
        if (e != error.FileNotFound or !looksLikePdbId(spec)) return e;
        path = try fetch.cachedPath(&path_buf, cache_dir, spec);
        name = spec;
        break :blk try fetch.pdbEntry(gpa, io, spec, path);
    };
    defer gpa.free(text);
    timing.read_ms = nowMs(io) - t0;
    const base = std.fs.path.basename(name);
    const format = detectFormat(path, text);
    const s = try parseText(gpa, io, base, format, text, timing);
    s.source = try s.allocator().dupe(u8, path);
    return s;
}

test "format detection" {
    try std.testing.expectEqual(Format.mmcif, detectFormat("x.cif", ""));
    try std.testing.expectEqual(Format.pdb, detectFormat("x.pdb", "data_"));
    try std.testing.expectEqual(Format.mmcif, detectFormat("x", "data_1ABC"));
    try std.testing.expectEqual(Format.sdf, detectFormat("lig.sdf", ""));
    try std.testing.expectEqual(Format.mol2, detectFormat("x", "@<TRIPOS>MOLECULE"));
    try std.testing.expectEqual(Format.session, detectFormat("s.zms", "{"));
    try std.testing.expect(looksLikePdbId("1crn"));
    try std.testing.expect(!looksLikePdbId("crn1"));
    try std.testing.expect(!looksLikePdbId("1crn.pdb"));
}
