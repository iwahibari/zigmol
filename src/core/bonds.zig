//! Distance-based bond inference with a uniform grid (cell lists).
//! Two atoms are bonded when d <= r_cov(a) + r_cov(b) + tolerance (and d > 0.4 Å).
//! Hydrogens get at most one bond. Bonds listed in the file (CONECT) are kept and
//! deduplicated against the inferred ones.
const std = @import("std");
const structure = @import("structure.zig");
const elements = @import("elements.zig");
const Structure = structure.Structure;
const Bond = structure.Bond;

pub const tolerance: f32 = 0.45;
pub const max_bond_len: f32 = 2.5; // S-S 2.05, metal-ligand up to ~2.5

/// Infer bonds for the current frame and store them in `s.bonds` (arena).
pub fn infer(gpa: std.mem.Allocator, s: *Structure) !void {
    return inferWith(gpa, s, null);
}

/// `progress` (when given) follows the per-atom neighbour search.
pub fn inferWith(gpa: std.mem.Allocator, s: *Structure, progress: ?*@import("../io/loader.zig").Progress) !void {
    if (s.atomCount() == 0) return;
    const found = try inferFrom(gpa, s.coords(), s.atom_element, s.bonds, progress);
    defer gpa.free(found);
    s.bonds = try s.allocator().dupe(Bond, found);
}

/// The search itself, on plain arrays (a snapshot a worker thread may own while the structure
/// is already shown): `coords` is the frame (3 floats per atom), `existing` the bonds from the
/// file to merge (CONECT). Returns gpa-owned bonds.
pub fn inferFrom(gpa: std.mem.Allocator, c: []const f32, elem: []const u8, existing: []const Bond, progress: ?*@import("../io/loader.zig").Progress) ![]Bond {
    const n = elem.len;
    if (n == 0) return try gpa.alloc(Bond, 0);
    var b: struct { min: [3]f32, max: [3]f32 } = .{ .min = .{ std.math.inf(f32), std.math.inf(f32), std.math.inf(f32) }, .max = .{ -std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) } };
    for (0..n) |i| inline for (0..3) |k| {
        b.min[k] = @min(b.min[k], c[3 * i + k]);
        b.max[k] = @max(b.max[k], c[3 * i + k]);
    };
    // cell = the longest bond; coarsen for sparse placeholder coordinates (9999.999 Å) so the
    // grid never outgrows the atom count
    var cell: f32 = max_bond_len;
    var dims: [3]u32 = undefined;
    var ncell: usize = 0;
    while (true) {
        inline for (0..3) |k| {
            const span = (b.max[k] - b.min[k]) / cell;
            if (!std.math.isFinite(span)) return error.InvalidCoordinate;
            dims[k] = @max(1, @as(u32, @intFromFloat(@floor(@min(span, 1.0e6)))) + 1);
        }
        ncell = @as(usize, dims[0]) * dims[1] * dims[2];
        if (ncell <= 4 * n + 64) break;
        cell *= 2;
    }

    // counting sort of atoms into cells
    const cell_of = try gpa.alloc(u32, n);
    defer gpa.free(cell_of);
    const cell_start = try gpa.alloc(u32, ncell + 1);
    defer gpa.free(cell_start);
    @memset(cell_start, 0);
    for (0..n) |i| {
        const ci = cellIndex(c, i, b.min, cell, dims);
        cell_of[i] = ci;
        cell_start[ci + 1] += 1;
    }
    for (0..ncell) |ci| cell_start[ci + 1] += cell_start[ci];
    const sorted = try gpa.alloc(u32, n);
    defer gpa.free(sorted);
    const fill = try gpa.alloc(u32, ncell);
    defer gpa.free(fill);
    @memcpy(fill, cell_start[0..ncell]);
    for (0..n) |i| {
        const ci = cell_of[i];
        sorted[fill[ci]] = @intCast(i);
        fill[ci] += 1;
    }

    // The neighbour search runs on all cores over atom ranges; each range yields candidate
    // pairs in the same order the single-threaded loop would, so the sequential merge below
    // (the one-bond-per-hydrogen rule) gives the same result.
    const grid: Grid = .{ .c = c, .elem = elem, .cell_of = cell_of, .cell_start = cell_start, .sorted = sorted, .dims = dims };
    const cpus = std.Thread.getCpuCount() catch 1;
    const threads: usize = if (n < parallel_from) 1 else @min(@min(cpus, 16), n / 8192);
    const parts = try gpa.alloc(Part, threads);
    defer gpa.free(parts);
    for (parts, 0..) |*part, k| part.* = .{ .grid = &grid, .from = k * n / threads, .to = if (k + 1 == threads) n else (k + 1) * n / threads, .gpa = gpa, .progress = if (k == 0) progress else null };
    defer for (parts) |*part| part.found.deinit(gpa);
    if (threads == 1) parts[0].run() else {
        const handles = try gpa.alloc(?std.Thread, threads);
        defer gpa.free(handles);
        for (parts, 0..) |*part, k| handles[k] = std.Thread.spawn(.{}, Part.run, .{part}) catch null;
        for (parts, 0..) |*part, k| if (handles[k]) |h| h.join() else part.run();
    }
    for (parts) |*part| if (part.err) |e| return e;

    var bonds: std.ArrayList(Bond) = .empty;
    defer bonds.deinit(gpa);
    try bonds.ensureTotalCapacity(gpa, n + n / 8);
    const h_bonded = try gpa.alloc(bool, n);
    defer gpa.free(h_bonded);
    @memset(h_bonded, false);
    for (parts) |*part| for (part.found.items) |bd| {
        if (elem[bd.a] == 1) {
            if (h_bonded[bd.a]) continue;
            h_bonded[bd.a] = true;
        }
        if (elem[bd.b] == 1) {
            if (h_bonded[bd.b]) continue;
            h_bonded[bd.b] = true;
        }
        try bonds.append(gpa, bd);
    };

    // Merge with bonds from the file (CONECT etc.).
    if (existing.len > 0) {
        var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer seen.deinit(gpa);
        for (bonds.items) |bd| try seen.put(gpa, key(bd), {});
        for (existing) |bd| {
            if (bd.a >= n or bd.b >= n or bd.a == bd.b) continue;
            const k = key(bd);
            if (seen.contains(k)) continue;
            try seen.put(gpa, k, {});
            try bonds.append(gpa, .{ .a = @min(bd.a, bd.b), .b = @max(bd.a, bd.b) });
        }
    }
    return try bonds.toOwnedSlice(gpa);
}

/// Structures with at least this many atoms search on several threads.
const parallel_from: usize = 50_000;

const Grid = struct {
    c: []const f32,
    elem: []const u8,
    cell_of: []const u32,
    cell_start: []const u32,
    sorted: []const u32,
    dims: [3]u32,
};

/// One atom range of the neighbour search (a worker thread). `found` holds the candidate
/// pairs (i < j, distance and element filters applied) in loop order.
const Part = struct {
    grid: *const Grid,
    from: usize,
    to: usize,
    gpa: std.mem.Allocator,
    progress: ?*@import("../io/loader.zig").Progress,
    found: std.ArrayList(Bond) = .empty,
    err: ?anyerror = null,

    fn run(part: *Part) void {
        part.scan() catch |e| {
            part.err = e;
        };
    }

    fn scan(part: *Part) !void {
        const g = part.grid;
        const c = g.c;
        const dims = g.dims;
        const n = part.to - part.from;
        try part.found.ensureTotalCapacity(part.gpa, n + n / 8);
        for (part.from..part.to) |ia| {
            if (ia % 16384 == 0) if (part.progress) |p| p.set(.bonds, ia - part.from, n);
            const i: u32 = @intCast(ia);
            const ei = g.elem[i];
            const ri = elements.covalentRadius(ei);
            const px = c[3 * ia];
            const py = c[3 * ia + 1];
            const pz = c[3 * ia + 2];
            const ci = g.cell_of[i];
            const cz = ci / (dims[0] * dims[1]);
            const cy = (ci / dims[0]) % dims[1];
            const cx = ci % dims[0];
            var dz: i32 = -1;
            while (dz <= 1) : (dz += 1) {
                const z = @as(i32, @intCast(cz)) + dz;
                if (z < 0 or z >= dims[2]) continue;
                var dy: i32 = -1;
                while (dy <= 1) : (dy += 1) {
                    const y = @as(i32, @intCast(cy)) + dy;
                    if (y < 0 or y >= dims[1]) continue;
                    var dx: i32 = -1;
                    while (dx <= 1) : (dx += 1) {
                        const x = @as(i32, @intCast(cx)) + dx;
                        if (x < 0 or x >= dims[0]) continue;
                        const cj: usize = @as(usize, @intCast(x)) + dims[0] * (@as(usize, @intCast(y)) + dims[1] * @as(usize, @intCast(z)));
                        for (g.sorted[g.cell_start[cj]..g.cell_start[cj + 1]]) |j| {
                            if (j <= i) continue;
                            const ej = g.elem[j];
                            if (ei == 1 and ej == 1) continue;
                            // water molecules only bond internally (O-H); never O-O
                            if (ei == 8 and ej == 8) continue;
                            const ddx = c[3 * j] - px;
                            const ddy = c[3 * j + 1] - py;
                            const ddz = c[3 * j + 2] - pz;
                            const d2 = ddx * ddx + ddy * ddy + ddz * ddz;
                            const lim = ri + elements.covalentRadius(ej) + tolerance;
                            if (d2 > lim * lim or d2 < 0.16) continue;
                            try part.found.append(part.gpa, .{ .a = i, .b = j });
                        }
                    }
                }
            }
        }
    }
};

fn key(b: Bond) u64 {
    const lo: u64 = @min(b.a, b.b);
    const hi: u64 = @max(b.a, b.b);
    return (lo << 32) | hi;
}

fn cellIndex(c: []const f32, i: usize, min: [3]f32, cell: f32, dims: [3]u32) u32 {
    var idx: [3]u32 = undefined;
    inline for (0..3) |k| {
        const v: i64 = @intFromFloat(@floor((c[3 * i + k] - min[k]) / cell));
        idx[k] = @intCast(std.math.clamp(v, 0, @as(i64, dims[k]) - 1));
    }
    return idx[0] + dims[0] * (idx[1] + dims[1] * idx[2]);
}

test "infer bonds for a water and a peptide fragment" {
    var s = Structure.init(std.testing.allocator);
    defer s.deinit();
    try s.allocAtoms(6, 1);
    var b = structure.Builder.init(std.testing.allocator, &s);
    defer b.deinit();
    // water: O at origin, two H at 0.96 Å
    try b.addAtom(.{ .name = "O", .element = 8, .serial = 1, .chain = "W", .res_name = "HOH", .res_seq = 1, .ins_code = 0, .x = 0, .y = 0, .z = 0, .occupancy = 1, .bfactor = 0, .hetero = true });
    try b.addAtom(.{ .name = "H1", .element = 1, .serial = 2, .chain = "W", .res_name = "HOH", .res_seq = 1, .ins_code = 0, .x = 0.96, .y = 0, .z = 0, .occupancy = 1, .bfactor = 0, .hetero = true });
    try b.addAtom(.{ .name = "H2", .element = 1, .serial = 3, .chain = "W", .res_name = "HOH", .res_seq = 1, .ins_code = 0, .x = -0.24, .y = 0.93, .z = 0, .occupancy = 1, .bfactor = 0, .hetero = true });
    // another water 3 Å away: must not bond O-O
    try b.addAtom(.{ .name = "O", .element = 8, .serial = 4, .chain = "W", .res_name = "HOH", .res_seq = 2, .ins_code = 0, .x = 2.8, .y = 0, .z = 0, .occupancy = 1, .bfactor = 0, .hetero = true });
    // C-N peptide 1.33 Å far away
    try b.addAtom(.{ .name = "C", .element = 6, .serial = 5, .chain = "A", .res_name = "ALA", .res_seq = 1, .ins_code = 0, .x = 20, .y = 0, .z = 0, .occupancy = 1, .bfactor = 0, .hetero = false });
    try b.addAtom(.{ .name = "N", .element = 7, .serial = 6, .chain = "A", .res_name = "GLY", .res_seq = 2, .ins_code = 0, .x = 21.33, .y = 0, .z = 0, .occupancy = 1, .bfactor = 0, .hetero = false });
    try b.finish();
    try infer(std.testing.allocator, &s);
    try std.testing.expectEqual(@as(usize, 3), s.bonds.len);
    var has_cn = false;
    for (s.bonds) |bd| if (bd.a == 4 and bd.b == 5) {
        has_cn = true;
    };
    try std.testing.expect(has_cn);
}

test "1crn bond count is plausible" {
    const mmcif = @import("../io/mmcif.zig");
    var s = Structure.init(std.testing.allocator);
    defer s.deinit();
    try mmcif.parse(std.testing.allocator, &s, @import("fixtures").crn_cif);
    try infer(std.testing.allocator, &s);
    // crambin: 327 heavy atoms, 46 residues, 3 disulfides → ~337 bonds
    try std.testing.expect(s.bonds.len >= 325 and s.bonds.len <= 345);
}
