//! Download structures into the user cache (~/.cache/zigmol/pdb): PDB entries from RCSB
//! (`4hhb`) or PDBe (`pdbe:4hhb`), AlphaFold models (`AF-P69905-F1`, `af:P69905`) and
//! PubChem compounds as 3-D SDF (`pubchem:aspirin`, `pubchem:2244`).
const std = @import("std");
const log = @import("../log.zig");

pub const rcsb_url = "https://files.rcsb.org/download/";
pub const pdbe_url = "https://www.ebi.ac.uk/pdbe/entry-files/download/";
pub const alphafold_url = "https://alphafold.ebi.ac.uk/files/";
pub const pubchem_url = "https://pubchem.ncbi.nlm.nih.gov/rest/pug/compound/";

pub const Source = enum { rcsb, pdbe, alphafold, pubchem };

/// What an `open` argument that is not a file refers to: the source, the id to fetch and the
/// cache file name (with its extension). Null when it is not a fetch spec.
pub const Remote = struct {
    source: Source,
    id: []const u8,
    /// Cache file name without directory, e.g. "4hhb.cif", "af-p69905-f1.cif", "pubchem-aspirin.sdf".
    file: []const u8,
};

/// Recognise fetch specs. Buffers the lowercase id / file name in `buf` (>= 160 bytes).
pub fn parseRemote(buf: []u8, spec: []const u8) ?Remote {
    if (spec.len == 0 or spec.len > 120 or buf.len < 160) return null;
    var lower_buf: [128]u8 = undefined;
    const lower = std.ascii.lowerString(&lower_buf, spec);
    if (std.mem.startsWith(u8, lower, "pdbe:")) {
        const id = spec[5..];
        if (!looksLikePdbId(id)) return null;
        const file = std.fmt.bufPrint(buf, "{s}.cif", .{lower[5..]}) catch return null;
        return .{ .source = .pdbe, .id = id, .file = file };
    }
    if (std.mem.startsWith(u8, lower, "pubchem:")) {
        const id = spec[8..];
        if (id.len == 0 or !safeName(id)) return null;
        const file = std.fmt.bufPrint(buf, "pubchem-{s}.sdf", .{lower[8..]}) catch return null;
        return .{ .source = .pubchem, .id = id, .file = file };
    }
    if (std.mem.startsWith(u8, lower, "af:") or std.mem.startsWith(u8, lower, "alphafold:")) {
        const acc = spec[(std.mem.indexOfScalar(u8, spec, ':') orelse 0) + 1 ..];
        if (acc.len < 6 or acc.len > 10 or !safeName(acc)) return null;
        const file = std.fmt.bufPrint(buf, "af-{s}-f1.cif", .{lower[lower.len - acc.len ..]}) catch return null;
        return .{ .source = .alphafold, .id = acc, .file = file };
    }
    if (std.mem.startsWith(u8, lower, "af-") and std.mem.endsWith(u8, lower, "-f1") and spec.len >= 10) {
        const acc = spec[3 .. spec.len - 3];
        if (!safeName(acc)) return null;
        const file = std.fmt.bufPrint(buf, "{s}.cif", .{lower}) catch return null;
        return .{ .source = .alphafold, .id = acc, .file = file };
    }
    if (looksLikePdbId(spec)) {
        const file = std.fmt.bufPrint(buf, "{s}.cif", .{lower}) catch return null;
        return .{ .source = .rcsb, .id = spec, .file = file };
    }
    return null;
}

fn safeName(s: []const u8) bool {
    for (s) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_')) return false;
    return s.len > 0;
}

pub fn looksLikePdbId(s: []const u8) bool {
    if (s.len != 4) return false;
    if (!std.ascii.isDigit(s[0])) return false;
    for (s[1..]) |ch| if (!std.ascii.isAlphanumeric(ch)) return false;
    return true;
}

/// Download the entry described by `r` (or return the cached copy at `path`).
pub fn remoteEntry(gpa: std.mem.Allocator, io: std.Io, r: Remote, path: []const u8) ![]u8 {
    const cwd = std.Io.Dir.cwd();
    if (cwd.readFileAlloc(io, path, gpa, .limited(4 << 30))) |text| {
        log.info("open {s}: using cached {s}", .{ r.id, path });
        return text;
    } else |_| {}
    var upper_buf: [128]u8 = undefined;
    const upper = std.ascii.upperString(&upper_buf, r.id);
    var url_buf: [320]u8 = undefined;
    const url = switch (r.source) {
        .rcsb => try std.fmt.bufPrint(&url_buf, "{s}{s}.cif", .{ rcsb_url, upper }),
        .pdbe => try std.fmt.bufPrint(&url_buf, "{s}{s}_updated.cif", .{ pdbe_url, std.ascii.lowerString(&upper_buf, r.id) }),
        .alphafold => blk: {
            // the model version changes over time: ask the API for the current cif URL
            var api_buf: [256]u8 = undefined;
            const api = try std.fmt.bufPrint(&api_buf, "https://alphafold.ebi.ac.uk/api/prediction/{s}", .{upper});
            const json = try getBody(gpa, io, r.id, api);
            defer gpa.free(json);
            const key = "\"cifUrl\":\"";
            const at = std.mem.indexOf(u8, json, key) orelse return error.HttpError;
            const rest = json[at + key.len ..];
            const end = std.mem.indexOfScalar(u8, rest, '"') orelse return error.HttpError;
            if (end >= url_buf.len) return error.HttpError;
            @memcpy(url_buf[0..end], rest[0..end]);
            break :blk url_buf[0..end];
        },
        .pubchem => blk: {
            const numeric = for (r.id) |ch| {
                if (!std.ascii.isDigit(ch)) break false;
            } else true;
            break :blk try std.fmt.bufPrint(&url_buf, "{s}{s}/{s}/SDF?record_type=3d", .{ pubchem_url, if (numeric) "cid" else "name", r.id });
        },
    };
    return download(gpa, io, r.id, url, path);
}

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

/// Return the mmCIF text of PDB entry `id`, downloading it from RCSB to `path` if it is not cached.
pub fn pdbEntry(gpa: std.mem.Allocator, io: std.Io, id: []const u8, path: []const u8) ![]u8 {
    return remoteEntry(gpa, io, .{ .source = .rcsb, .id = id, .file = "" }, path);
}

fn getBody(gpa: std.mem.Allocator, io: std.Io, id: []const u8, url: []const u8) ![]u8 {
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var body: std.Io.Writer.Allocating = .init(gpa);
    defer body.deinit();
    const result = try client.fetch(.{
        .location = .{ .url = url },
        .response_writer = &body.writer,
    });
    if (result.status != .ok) {
        log.err("open {s}: HTTP {d} for {s}", .{ id, @backingInt(result.status), url });
        return error.HttpError;
    }
    return body.toOwnedSlice();
}

fn download(gpa: std.mem.Allocator, io: std.Io, id: []const u8, url: []const u8, path: []const u8) ![]u8 {
    const cwd = std.Io.Dir.cwd();
    log.info("open {s}: downloading {s}", .{ id, url });
    const text = try getBody(gpa, io, id, url);
    errdefer gpa.free(text);

    // Cache it (best effort).
    if (std.fs.path.dirname(path)) |dir| {
        cwd.createDirPath(io, dir) catch {};
    }
    cwd.writeFile(io, .{ .sub_path = path, .data = text }) catch |e| log.warn("open {s}: could not cache ({s})", .{ id, @errorName(e) });
    return text;
}

test "remote specs" {
    var buf: [160]u8 = undefined;
    try std.testing.expectEqual(Source.rcsb, parseRemote(&buf, "4HHB").?.source);
    try std.testing.expectEqualStrings("4hhb.cif", parseRemote(&buf, "4HHB").?.file);
    try std.testing.expectEqual(Source.pdbe, parseRemote(&buf, "pdbe:4hhb").?.source);
    const af = parseRemote(&buf, "AF-P69905-F1").?;
    try std.testing.expectEqual(Source.alphafold, af.source);
    try std.testing.expectEqualStrings("P69905", af.id);
    try std.testing.expectEqualStrings("af-p69905-f1.cif", af.file);
    try std.testing.expectEqualStrings("P69905", parseRemote(&buf, "af:P69905").?.id);
    const pc = parseRemote(&buf, "pubchem:aspirin").?;
    try std.testing.expectEqual(Source.pubchem, pc.source);
    try std.testing.expectEqualStrings("pubchem-aspirin.sdf", pc.file);
    try std.testing.expect(parseRemote(&buf, "model.cif") == null);
    try std.testing.expect(parseRemote(&buf, "pubchem:../x") == null);
}
