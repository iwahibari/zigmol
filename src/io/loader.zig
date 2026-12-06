//! Open a structure from a file path or a PDB id (fetched from RCSB into the cache).
const std = @import("std");
const structure = @import("../core/structure.zig");
const Structure = structure.Structure;
const pdb = @import("pdb.zig");
const mmcif = @import("mmcif.zig");
const sdf = @import("sdf.zig");
const mol2 = @import("mol2.zig");
const gro = @import("gro.zig");
const bonds = @import("../core/bonds.zig");
const ss = @import("../core/ss.zig");
const fetch = @import("fetch.zig");
const log = @import("../log.zig");

pub const Format = enum { pdb, mmcif, sdf, mol2, gro, session };

pub const Timing = struct {
    read_ms: f64 = 0,
    parse_ms: f64 = 0,
    bonds_ms: f64 = 0,
    bytes: usize = 0,
};

pub const max_file_size: usize = 4 << 30;

/// Files this big are memory-mapped instead of read into the heap (POSIX): the parse touches
/// them once, and mapped pages are reclaimable, so a 240 MB mmCIF no longer sits on top of the
/// atom arrays at the peak.
const mmap_from: usize = 1 << 20;

/// A file's contents for parsing: mapped or heap-owned.
pub const FileText = struct {
    bytes: []const u8,
    mapped: bool = false,

    pub fn deinit(self: FileText, gpa: std.mem.Allocator) void {
        if (self.mapped) {
            if (@import("builtin").os.tag == .windows) {
                _ = win.UnmapViewOfFile(self.bytes.ptr);
            } else std.posix.munmap(@alignCast(self.bytes));
        } else gpa.free(self.bytes);
    }
};

/// Windows file mapping (the POSIX path uses mmap). Read-only views; pages are reclaimable
/// like on Linux, though decoded pages are not dropped early there (madvise has no equivalent).
const win = struct {
    const HANDLE = *anyopaque;
    extern "kernel32" fn CreateFileMappingW(file: HANDLE, attrs: ?*anyopaque, protect: u32, size_hi: u32, size_lo: u32, name: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn MapViewOfFile(mapping: HANDLE, access: u32, off_hi: u32, off_lo: u32, bytes: usize) callconv(.winapi) ?[*]u8;
    extern "kernel32" fn UnmapViewOfFile(base: *const anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) c_int;
    const PAGE_READONLY: u32 = 0x02;
    const FILE_MAP_READ: u32 = 0x04;

    fn map(handle: HANDLE, size: usize) ?[]const u8 {
        const mapping = CreateFileMappingW(handle, null, PAGE_READONLY, 0, 0, null) orelse return null;
        defer _ = CloseHandle(mapping); // the view keeps the mapping alive
        const view = MapViewOfFile(mapping, FILE_MAP_READ, 0, 0, size) orelse return null;
        return view[0..size];
    }
};

/// Read `path` for parsing (see `mmap_from`). A missing file is `error.FileNotFound`.
pub fn readText(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !FileText {
    const cwd = std.Io.Dir.cwd();
    const file = try cwd.openFile(io, path, .{});
    defer file.close(io);
    const size = try file.length(io);
    if (size >= mmap_from and size <= max_file_size) {
        if (@import("builtin").os.tag == .windows) {
            if (win.map(file.handle, @intCast(size))) |m| return .{ .bytes = m, .mapped = true };
        } else if (std.posix.mmap(null, @intCast(size), .{ .READ = true }, .{ .TYPE = .PRIVATE }, file.handle, 0)) |m| {
            // the parallel parser reads it from many places: ask for readahead now
            std.posix.madvise(m.ptr, m.len, std.posix.MADV.WILLNEED) catch {};
            return .{ .bytes = m, .mapped = true };
        } else |_| {}
    }
    var rbuf: [64 * 1024]u8 = undefined;
    var reader = file.reader(io, &rbuf);
    return .{ .bytes = try reader.interface.allocRemaining(gpa, .limited(max_file_size)) };
}

/// Structures with at least this many atoms are shown before their bonds are inferred
/// (the interactive `open`): the cartoon needs no bonds, sticks of ligands come a moment later.
pub const defer_bonds_from: usize = 200_000;

/// What the bond search needs, copied out of the structure so a worker can run `bonds.inferFrom`
/// after the structure has been handed to the scene (gpa-owned; `deinit` frees it).
pub const DeferredBonds = struct {
    pending: bool = false,
    coords: []f32 = &.{},
    elements: []u8 = &.{},
    existing: []structure.Bond = &.{},

    fn take(self: *DeferredBonds, gpa: std.mem.Allocator, s: *const Structure) !void {
        self.coords = try gpa.dupe(f32, s.coords());
        errdefer gpa.free(self.coords);
        self.elements = try gpa.dupe(u8, s.atom_element);
        errdefer gpa.free(self.elements);
        self.existing = try gpa.dupe(structure.Bond, s.bonds);
        self.pending = true;
    }

    pub fn deinit(self: *DeferredBonds, gpa: std.mem.Allocator) void {
        gpa.free(self.coords);
        gpa.free(self.elements);
        gpa.free(self.existing);
        self.* = .{};
    }
};

pub fn detectFormat(path: []const u8, text: []const u8) Format {
    const ext = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(ext, ".cif") or std.ascii.eqlIgnoreCase(ext, ".mmcif")) return .mmcif;
    if (std.ascii.eqlIgnoreCase(ext, ".pdb") or std.ascii.eqlIgnoreCase(ext, ".ent")) return .pdb;
    if (std.ascii.eqlIgnoreCase(ext, ".sdf") or std.ascii.eqlIgnoreCase(ext, ".sd") or std.ascii.eqlIgnoreCase(ext, ".mol")) return .sdf;
    if (std.ascii.eqlIgnoreCase(ext, ".mol2")) return .mol2;
    if (std.ascii.eqlIgnoreCase(ext, ".gro")) return .gro;
    if (std.ascii.eqlIgnoreCase(ext, ".zms")) return .session;
    if (std.mem.startsWith(u8, text, "@<TRIPOS>")) return .mol2;
    if (std.mem.startsWith(u8, text, "data_")) return .mmcif;
    return .pdb;
}

/// Looks like a 4-character PDB id (digit followed by 3 alphanumerics).
pub fn looksLikePdbId(s: []const u8) bool {
    return fetch.looksLikePdbId(s);
}

pub fn nowMs(io: std.Io) f64 {
    return @as(f64, @floatFromInt(std.Io.Timestamp.now(io, .awake).nanoseconds)) / 1e6;
}

/// Progress of a load, written by the loading thread and read by the UI (atomics only).
/// `done / total` is the position inside the current stage; `fraction` weighs the stages
/// by their usual share of the time (parsing dominates).
pub const Progress = struct {
    stage: std.atomic.Value(u8) = .init(0),
    done: std.atomic.Value(u64) = .init(0),
    total: std.atomic.Value(u64) = .init(0),

    pub const Stage = enum(u8) { read, parse, bonds, ss, finished };
    const weights = [_]f32{ 0.05, 0.65, 0.25, 0.05 };

    pub fn set(p: *Progress, stage: Stage, done: u64, total: u64) void {
        p.total.store(total, .monotonic);
        p.done.store(done, .monotonic);
        p.stage.store(@backingInt(stage), .release);
    }

    /// Worker threads of one stage add their share (after `set(stage, 0, total)`).
    pub fn add(p: *Progress, delta: u64) void {
        _ = p.done.fetchAdd(delta, .monotonic);
    }

    pub fn stageName(p: *const Progress) []const u8 {
        return switch (@as(Stage, @fromBackingInt(@intCast(p.stage.load(.acquire))))) {
            .read => "reading",
            .parse => "parsing",
            .bonds => "bonds",
            .ss => "secondary structure",
            .finished => "done",
        };
    }

    /// 0..1 over the whole load; 0 while nothing measurable has happened yet.
    pub fn fraction(p: *const Progress) f32 {
        const st = p.stage.load(.acquire);
        if (st >= weights.len) return 1;
        var f: f32 = 0;
        for (weights[0..st]) |wgt| f += wgt;
        const total = p.total.load(.monotonic);
        if (total > 0) f += weights[st] * @min(1, @as(f32, @floatFromInt(p.done.load(.monotonic))) / @as(f32, @floatFromInt(total)));
        return f;
    }
};

/// Parse text into a new heap-allocated structure and infer bonds.
pub fn parseText(gpa: std.mem.Allocator, io: std.Io, name: []const u8, format: Format, text: []const u8, timing: *Timing) !*Structure {
    return parseTextWith(gpa, io, name, format, text, timing, null);
}

pub fn parseTextWith(gpa: std.mem.Allocator, io: std.Io, name: []const u8, format: Format, text: []const u8, timing: *Timing, progress: ?*Progress) !*Structure {
    return parseTextDeferring(gpa, io, name, format, text, timing, progress, null);
}

/// As `parseTextWith`; with `deferred`, a structure of `defer_bonds_from` atoms or more is returned
/// without inferred bonds and `deferred` holds the snapshot for `bonds.inferFrom`.
pub fn parseTextDeferring(gpa: std.mem.Allocator, io: std.Io, name: []const u8, format: Format, text: []const u8, timing: *Timing, progress: ?*Progress, deferred: ?*DeferredBonds) !*Structure {
    return parseTextFull(gpa, io, name, format, text, timing, progress, deferred, false);
}

/// `mapped`: `text` comes from `readText` as a file mapping (the mmCIF parser drops decoded pages).
fn parseTextFull(gpa: std.mem.Allocator, io: std.Io, name: []const u8, format: Format, text: []const u8, timing: *Timing, progress: ?*Progress, deferred: ?*DeferredBonds, mapped: bool) !*Structure {
    const s = try gpa.create(Structure);
    errdefer gpa.destroy(s);
    s.* = Structure.init(gpa);
    errdefer s.deinit();
    const t0 = nowMs(io);
    if (progress) |p| p.set(.parse, 0, text.len);
    switch (format) {
        .pdb => try pdb.parseWith(gpa, s, text, progress),
        .mmcif => try mmcif.parseMapped(gpa, s, text, progress, mapped),
        .sdf => try sdf.parse(gpa, s, text),
        .mol2 => try mol2.parse(gpa, s, text),
        .gro => try gro.parse(gpa, s, text),
        .session => return error.NotAStructure,
    }
    const t1 = nowMs(io);
    // small-molecule formats carry their own bond block
    if (progress) |p| p.set(.bonds, 0, s.atomCount());
    if (format != .sdf and format != .mol2) {
        if (deferred != null and s.atomCount() >= defer_bonds_from) try deferred.?.take(gpa, s) else try bonds.inferWith(gpa, s, progress);
    }
    // secondary structure from the file wins; otherwise a DSSP-like assignment
    if (progress) |p| p.set(.ss, 0, 1);
    ss.assign(gpa, s) catch |e| log.warn("secondary structure assignment failed: {s}", .{@errorName(e)});
    if (progress) |p| p.set(.finished, 1, 1);
    const t2 = nowMs(io);
    timing.parse_ms = t1 - t0;
    timing.bonds_ms = t2 - t1;
    timing.bytes = text.len;
    s.name = try s.allocator().dupe(u8, name);
    return s;
}

/// Open `spec`: an existing file path, or a PDB id to fetch.
pub fn open(gpa: std.mem.Allocator, io: std.Io, spec: []const u8, cache_dir: []const u8, timing: *Timing) !*Structure {
    return openWith(gpa, io, spec, cache_dir, timing, null);
}

pub fn openWith(gpa: std.mem.Allocator, io: std.Io, spec: []const u8, cache_dir: []const u8, timing: *Timing, progress: ?*Progress) !*Structure {
    return openDeferring(gpa, io, spec, cache_dir, timing, progress, null);
}

/// As `openWith`, optionally deferring the bond search (see `parseTextDeferring`).
pub fn openDeferring(gpa: std.mem.Allocator, io: std.Io, spec: []const u8, cache_dir: []const u8, timing: *Timing, progress: ?*Progress, deferred: ?*DeferredBonds) !*Structure {
    const t0 = nowMs(io);
    if (progress) |p| p.set(.read, 0, 0);
    var name: []const u8 = spec;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var path: []const u8 = spec;
    var remote_buf: [160]u8 = undefined;
    const file_text: FileText = readText(gpa, io, spec) catch |e| blk: {
        if (e != error.FileNotFound) return e;
        const remote = fetch.parseRemote(&remote_buf, spec) orelse return e;
        path = try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ cache_dir, remote.file });
        name = remote.file;
        break :blk .{ .bytes = try fetch.remoteEntry(gpa, io, remote, path) };
    };
    defer file_text.deinit(gpa);
    const text = file_text.bytes;
    timing.read_ms = nowMs(io) - t0;
    const base = std.fs.path.basename(name);
    const format = detectFormat(path, text);
    const s = try parseTextFull(gpa, io, base, format, text, timing, progress, deferred, file_text.mapped);
    s.source = try s.allocator().dupe(u8, path);
    return s;
}

test "format detection" {
    try std.testing.expectEqual(Format.mmcif, detectFormat("x.cif", ""));
    try std.testing.expectEqual(Format.pdb, detectFormat("x.pdb", "data_"));
    try std.testing.expectEqual(Format.mmcif, detectFormat("x", "data_1ABC"));
    try std.testing.expectEqual(Format.sdf, detectFormat("lig.sdf", ""));
    try std.testing.expectEqual(Format.gro, detectFormat("conf.gro", ""));
    try std.testing.expectEqual(Format.mol2, detectFormat("x", "@<TRIPOS>MOLECULE"));
    try std.testing.expectEqual(Format.session, detectFormat("s.zms", "{"));
    try std.testing.expect(looksLikePdbId("1crn"));
    try std.testing.expect(!looksLikePdbId("crn1"));
    try std.testing.expect(!looksLikePdbId("1crn.pdb"));
}
