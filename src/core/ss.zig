//! Secondary-structure assignment for protein chains (docs/SPEC.md §7).
//!
//! File records (HELIX/SHEET, struct_conf/struct_sheet_range) win; when the
//! file carried none, DSSP (Kabsch & Sander 1983) is computed from the backbone
//! atoms N, CA, C, O: hydrogen bonds by the Kabsch–Sander energy, bridges and
//! bulge-linked ladders (E / B), n-turn helices (H / G / I), turns (T) and bends (S).
//! Each residue keeps the DSSP letter (`ss_code`); the cartoon draws H/G/I as helix
//! and E as strand.
const std = @import("std");
const structure = @import("structure.zig");
const Structure = structure.Structure;
const SecondaryStructure = structure.SecondaryStructure;

const Vec = [3]f32;

/// Backbone record of one standard amino-acid residue.
const Entry = struct {
    ri: u32,
    chain: u32,
    n: Vec,
    ca: Vec,
    c: Vec,
    o: Vec,
    /// Estimated amide hydrogen; null for PRO, chain starts and chain breaks.
    h: ?Vec = null,
    /// Peptide-connected to the previous entry (same chain, CA–CA < 4.2 Å).
    cont: bool = false,
    helix: bool = false,
    strand: bool = false,
};

/// One acceptor (C=O residue) of a donor's N-H; the two best are kept per residue.
const Partner = struct { idx: u32 = none_idx, e: f32 = 0 };
const none_idx = std.math.maxInt(u32);

const min_hbond_energy: f32 = -0.5; // kcal/mol
const min_energy: f32 = -9.9;
const min_distance: f32 = 0.5;
const neighbour_cutoff: f32 = 9.0; // Å between CA atoms
const break_distance: f32 = 4.2; // Å between consecutive CA atoms
const brute_force_limit: usize = 2000;
const min_helix_len: usize = 4;
const min_strand_len: usize = 2;

/// Compute `ss` for every standard amino-acid residue of `s` unless the file
/// already provided secondary structure (any residue with `ss != .none`).
pub fn assign(gpa: std.mem.Allocator, s: *Structure) !void {
    for (s.residues) |r| if (r.ss != .none) {
        // the file's HELIX/SHEET records win; give them DSSP-style letters for the hover text
        for (s.residues) |*rr| rr.ss_code = switch (rr.ss) {
            .helix => 'H',
            .strand => 'E',
            .none => ' ',
        };
        return;
    };

    const entries = try collectBackbone(gpa, s);
    defer gpa.free(entries);
    if (entries.len == 0) return;

    var pairs: std.ArrayList([2]u32) = .empty;
    defer pairs.deinit(gpa);
    if (entries.len <= brute_force_limit) {
        try bruteForcePairs(gpa, entries, &pairs);
    } else {
        try gridPairs(gpa, entries, &pairs);
    }

    const acc = try gpa.alloc([2]Partner, entries.len);
    defer gpa.free(acc);
    @memset(acc, .{ .{}, .{} });
    for (pairs.items) |p| {
        tryBond(entries, acc, p[0], p[1]);
        tryBond(entries, acc, p[1], p[0]);
    }

    const code = try gpa.alloc(u8, entries.len);
    defer gpa.free(code);
    try classify(gpa, entries, acc, pairs.items, code);
    writeResult(entries, code, s);
}

// ---------------------------------------------------------------- geometry

fn sub(a: Vec, b: Vec) Vec {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

fn dist2(a: Vec, b: Vec) f32 {
    const d = sub(a, b);
    return d[0] * d[0] + d[1] * d[1] + d[2] * d[2];
}

fn dist(a: Vec, b: Vec) f32 {
    return @sqrt(dist2(a, b));
}

// ---------------------------------------------------------------- backbone

fn findAtom(s: *const Structure, r: structure.Residue, name: []const u8) ?Vec {
    const end = r.atom_start + r.atom_count;
    var i: usize = r.atom_start;
    while (i < end) : (i += 1) {
        if (std.mem.eql(u8, s.atomName(i), name)) return s.atomPos(i);
    }
    return null;
}

/// Caller frees the returned slice.
fn collectBackbone(gpa: std.mem.Allocator, s: *const Structure) ![]Entry {
    var list: std.ArrayList(Entry) = .empty;
    errdefer list.deinit(gpa);
    for (s.residues, 0..) |r, ri| {
        if (!r.is_standard or !structure.isAminoAcid(r.compId())) continue;
        const n = findAtom(s, r, "N") orelse continue;
        const ca = findAtom(s, r, "CA") orelse continue;
        const c = findAtom(s, r, "C") orelse continue;
        const o = findAtom(s, r, "O") orelse continue;
        var e: Entry = .{ .ri = @intCast(ri), .chain = r.chain, .n = n, .ca = ca, .c = c, .o = o };
        if (list.items.len > 0) {
            const prev = list.items[list.items.len - 1];
            if (prev.chain == e.chain and dist(prev.ca, e.ca) < break_distance) {
                e.cont = true;
                if (!std.mem.eql(u8, r.compId(), "PRO")) {
                    // H lies on the N, 1 Å along the previous C=O direction (O→C).
                    const co = sub(prev.c, prev.o);
                    const len = @sqrt(co[0] * co[0] + co[1] * co[1] + co[2] * co[2]);
                    if (len > 0) e.h = .{ n[0] + co[0] / len, n[1] + co[1] / len, n[2] + co[2] / len };
                }
            }
        }
        try list.append(gpa, e);
    }
    return list.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------- neighbour pairs

fn bruteForcePairs(gpa: std.mem.Allocator, entries: []const Entry, pairs: *std.ArrayList([2]u32)) !void {
    const cut2 = neighbour_cutoff * neighbour_cutoff;
    for (entries, 0..) |a, i| {
        for (entries[i + 1 ..], i + 1..) |b, j| {
            if (dist2(a.ca, b.ca) < cut2) try pairs.append(gpa, .{ @intCast(i), @intCast(j) });
        }
    }
}

/// Uniform grid with `neighbour_cutoff` cells; each CA is tested against the 27 surrounding cells.
fn gridPairs(gpa: std.mem.Allocator, entries: []const Entry, pairs: *std.ArrayList([2]u32)) !void {
    const cut2 = neighbour_cutoff * neighbour_cutoff;
    var lo: Vec = entries[0].ca;
    var hi: Vec = entries[0].ca;
    for (entries) |e| {
        inline for (0..3) |k| {
            lo[k] = @min(lo[k], e.ca[k]);
            hi[k] = @max(hi[k], e.ca[k]);
        }
    }
    var dims: [3]usize = undefined;
    inline for (0..3) |k| dims[k] = @as(usize, @intFromFloat(@floor((hi[k] - lo[k]) / neighbour_cutoff))) + 1;
    const ncells = dims[0] * dims[1] * dims[2];

    const cell_of = try gpa.alloc(u32, entries.len);
    defer gpa.free(cell_of);
    const starts = try gpa.alloc(u32, ncells + 1);
    defer gpa.free(starts);
    @memset(starts, 0);
    for (entries, 0..) |e, i| {
        const c = cellIndex(e.ca, lo, dims);
        cell_of[i] = @intCast(c);
        starts[c + 1] += 1;
    }
    for (1..ncells + 1) |c| starts[c] += starts[c - 1];
    const order = try gpa.alloc(u32, entries.len);
    defer gpa.free(order);
    const fill = try gpa.alloc(u32, ncells);
    defer gpa.free(fill);
    @memcpy(fill, starts[0..ncells]);
    for (cell_of, 0..) |c, i| {
        order[fill[c]] = @intCast(i);
        fill[c] += 1;
    }

    for (entries, 0..) |a, i| {
        const cx = cell_of[i] % dims[0];
        const cy = (cell_of[i] / dims[0]) % dims[1];
        const cz = cell_of[i] / (dims[0] * dims[1]);
        const x0 = if (cx > 0) cx - 1 else 0;
        const y0 = if (cy > 0) cy - 1 else 0;
        const z0 = if (cz > 0) cz - 1 else 0;
        const x1 = @min(cx + 1, dims[0] - 1);
        const y1 = @min(cy + 1, dims[1] - 1);
        const z1 = @min(cz + 1, dims[2] - 1);
        var z = z0;
        while (z <= z1) : (z += 1) {
            var y = y0;
            while (y <= y1) : (y += 1) {
                var x = x0;
                while (x <= x1) : (x += 1) {
                    const c = (z * dims[1] + y) * dims[0] + x;
                    for (order[starts[c]..starts[c + 1]]) |j| {
                        if (j <= i) continue;
                        if (dist2(a.ca, entries[j].ca) < cut2) try pairs.append(gpa, .{ @intCast(i), j });
                    }
                }
            }
        }
    }
}

fn cellIndex(p: Vec, lo: Vec, dims: [3]usize) usize {
    var c: [3]usize = undefined;
    inline for (0..3) |k| c[k] = @min(@as(usize, @intFromFloat(@floor((p[k] - lo[k]) / neighbour_cutoff))), dims[k] - 1);
    return (c[2] * dims[1] + c[1]) * dims[0] + c[0];
}

// ---------------------------------------------------------------- hydrogen bonds

/// Kabsch–Sander energy of N-H(donor) ··· O=C(acceptor) in kcal/mol.
fn hbondEnergy(donor: Entry, acceptor: Entry) f32 {
    const h = donor.h.?;
    const r_on = dist(acceptor.o, donor.n);
    const r_ch = dist(acceptor.c, h);
    const r_oh = dist(acceptor.o, h);
    const r_cn = dist(acceptor.c, donor.n);
    if (r_on < min_distance or r_ch < min_distance or r_oh < min_distance or r_cn < min_distance) return min_energy;
    const e = 0.084 * 332.0 * (1.0 / r_on + 1.0 / r_ch - 1.0 / r_oh - 1.0 / r_cn);
    return @max(e, min_energy);
}

/// Record acceptor `j` for donor `i` when the bond is strong enough (keep the two best).
fn tryBond(entries: []const Entry, acc: [][2]Partner, i: u32, j: u32) void {
    if (entries[i].h == null) return;
    // The amide N-H of i and the C=O of i-1 belong to the same peptide bond:
    // their covalent geometry alone scores about -4 kcal/mol, so skip it (as DSSP does).
    if (i == j + 1) return;
    const e = hbondEnergy(entries[i], entries[j]);
    if (e >= min_hbond_energy) return;
    const slots = &acc[i];
    if (e < slots[0].e) {
        slots[1] = slots[0];
        slots[0] = .{ .idx = j, .e = e };
    } else if (e < slots[1].e) {
        slots[1] = .{ .idx = j, .e = e };
    }
}

/// C=O of `co` hydrogen-bonded to N-H of `nh`.
fn hbond(acc: []const [2]Partner, co: usize, nh: usize) bool {
    const slots = acc[nh];
    return (slots[0].idx == co) or (slots[1].idx == co);
}

/// Residues i..i+n all peptide-connected.
fn connected(entries: []const Entry, i: usize, n: usize) bool {
    if (i + n >= entries.len) return false;
    for (i + 1..i + n + 1) |k| if (!entries[k].cont) return false;
    return true;
}

/// n-turn at i: Hbond(CO of i, NH of i+n).
fn turn(entries: []const Entry, acc: []const [2]Partner, i: usize, n: usize) bool {
    return connected(entries, i, n) and hbond(acc, i, i + n);
}

// ---------------------------------------------------------------- DSSP classification
//
// Kabsch & Sander 1983, in the order of the reference implementation: bridges → ladders
// (bulge-linked) → E/B, then H (4-turns), G (3-turns), I (5-turns) only on unassigned
// residues, then T (turns) and S (bends). Priority H > B > E > G > I > T > S.

const HelixFlag = enum(u8) { none, start, end, start_end, middle };

const Ladder = struct {
    i_start: usize,
    i_end: usize,
    j_start: usize,
    j_end: usize,
    parallel: bool,
    count: usize,
};

fn isHelixStart(flags: []const [3]HelixFlag, i: usize, stride: usize) bool {
    const f = flags[i][stride - 3];
    return f == .start or f == .start_end;
}

/// Mark residue `i` as E (or B) when it is still a loop (helices are assigned later and win).
fn setStrand(code: []u8, i: usize, c: u8) void {
    if (code[i] == ' ' or code[i] == 'B') code[i] = c;
}

fn classify(gpa: std.mem.Allocator, entries: []const Entry, acc: []const [2]Partner, pairs: []const [2]u32, code: []u8) !void {
    const n = entries.len;
    @memset(code, ' ');

    // --- n-turn flags (stride 3, 4, 5)
    const flags = try gpa.alloc([3]HelixFlag, n);
    defer gpa.free(flags);
    @memset(flags, .{ .none, .none, .none });
    for ([_]usize{ 3, 4, 5 }) |stride| {
        const k = stride - 3;
        for (0..n) |i| {
            if (!turn(entries, acc, i, stride)) continue;
            flags[i + stride][k] = if (flags[i + stride][k] == .start) .start_end else .end;
            for (i + 1..i + stride) |j| if (flags[j][k] == .none) {
                flags[j][k] = .middle;
            };
            flags[i][k] = if (flags[i][k] == .end) .start_end else .start;
        }
    }

    // --- bridges
    const Bridge = struct { i: usize, j: usize, parallel: bool };
    var bridges: std.ArrayList(Bridge) = .empty;
    defer bridges.deinit(gpa);
    for (pairs) |p| {
        var i: usize = p[0];
        var j: usize = p[1];
        if (i > j) std.mem.swap(usize, &i, &j);
        if (i < 1 or j + 1 >= n or j < i + 3) continue;
        if (!(entries[i].cont and entries[i + 1].cont and entries[j].cont and entries[j + 1].cont)) continue;
        const parallel = (hbond(acc, i - 1, j) and hbond(acc, j, i + 1)) or (hbond(acc, j - 1, i) and hbond(acc, i, j + 1));
        const antiparallel = (hbond(acc, i, j) and hbond(acc, j, i)) or (hbond(acc, i - 1, j + 1) and hbond(acc, j - 1, i + 1));
        if (parallel) try bridges.append(gpa, .{ .i = i, .j = j, .parallel = true });
        if (antiparallel) try bridges.append(gpa, .{ .i = i, .j = j, .parallel = false });
    }
    std.mem.sort(Bridge, bridges.items, {}, struct {
        fn lt(_: void, a: Bridge, b: Bridge) bool {
            return if (a.i != b.i) a.i < b.i else a.j < b.j;
        }
    }.lt);

    // --- ladders: runs of consecutive bridges of one type
    var ladders: std.ArrayList(Ladder) = .empty;
    defer ladders.deinit(gpa);
    for (bridges.items) |b| {
        var joined = false;
        for (ladders.items) |*l| {
            if (l.parallel != b.parallel or l.i_end + 1 != b.i) continue;
            if (b.parallel and l.j_end + 1 == b.j) {
                l.i_end = b.i;
                l.j_end = b.j;
            } else if (!b.parallel and l.j_start == b.j + 1) {
                l.i_end = b.i;
                l.j_start = b.j;
            } else continue;
            l.count += 1;
            joined = true;
            break;
        }
        if (!joined) try ladders.append(gpa, .{ .i_start = b.i, .i_end = b.i, .j_start = b.j, .j_end = b.j, .parallel = b.parallel, .count = 1 });
    }

    // --- beta bulges: two ladders of one type are one sheet strand when the gap is at most
    // 4 residues on one side and 1 on the other; the residues in between become E
    var merged = true;
    while (merged) {
        merged = false;
        outer: for (ladders.items, 0..) |*a, ai| {
            for (ladders.items, 0..) |*b, bi| {
                if (ai == bi or a.parallel != b.parallel or b.i_start <= a.i_end) continue;
                const ibi = b.i_start;
                const iei = a.i_end;
                const jbi: usize = if (a.parallel) b.j_start else a.j_start;
                const jei: usize = if (a.parallel) a.j_end else b.j_end;
                if (jbi <= jei) continue;
                const di = ibi - iei;
                const dj = jbi - jei;
                const bulge = (di < 6 and dj < 3) or (di < 3 and dj < 6);
                if (!bulge) continue;
                if (!runConnected(entries, iei, ibi) or !runConnected(entries, jei, jbi)) continue;
                for (iei + 1..ibi) |r| setStrand(code, r, 'E');
                for (jei + 1..jbi) |r| setStrand(code, r, 'E');
                a.i_end = b.i_end;
                a.j_start = @min(a.j_start, b.j_start);
                a.j_end = @max(a.j_end, b.j_end);
                a.count += b.count;
                _ = ladders.orderedRemove(bi);
                merged = true;
                break :outer;
            }
        }
    }
    for (ladders.items) |l| {
        const c: u8 = if (l.count > 1) 'E' else 'B';
        for (l.i_start..l.i_end + 1) |r| setStrand(code, r, c);
        for (l.j_start..l.j_end + 1) |r| setStrand(code, r, c);
    }

    // --- helices: H (two consecutive 4-turns) overrides; G and I only on loop residues
    for (1..n) |i| {
        if (isHelixStart(flags, i, 4) and isHelixStart(flags, i - 1, 4)) {
            for (i..@min(i + 4, n)) |j| code[j] = 'H';
        }
    }
    for ([_]struct { stride: usize, c: u8 }{ .{ .stride = 3, .c = 'G' }, .{ .stride = 5, .c = 'I' } }) |h| {
        for (1..n) |i| {
            if (!(isHelixStart(flags, i, h.stride) and isHelixStart(flags, i - 1, h.stride))) continue;
            const last = @min(i + h.stride, n);
            var empty = true;
            for (i..last) |j| if (code[j] != ' ' and code[j] != h.c) {
                empty = false;
            };
            if (empty) for (i..last) |j| {
                code[j] = h.c;
            };
        }
    }

    // --- turns: loop residues inside an n-turn
    for (0..n) |i| {
        if (code[i] != ' ') continue;
        var is_turn = false;
        for ([_]usize{ 3, 4, 5 }) |stride| {
            for (1..stride) |k| {
                if (i >= k and isHelixStart(flags, i - k, stride)) is_turn = true;
            }
        }
        if (is_turn) code[i] = 'T';
    }

    // --- bends: Cα(i-2)–Cα(i)–Cα(i+2) kappa angle above 70° (needs 5 residues)
    for (2..@max(n, 2)) |i| {
        if (i + 2 >= n or code[i] != ' ') continue;
        if (!(entries[i - 1].cont and entries[i].cont and entries[i + 1].cont and entries[i + 2].cont)) continue;
        const v1 = sub(entries[i].ca, entries[i - 2].ca);
        const v2 = sub(entries[i + 2].ca, entries[i].ca);
        const l1 = @sqrt(v1[0] * v1[0] + v1[1] * v1[1] + v1[2] * v1[2]);
        const l2 = @sqrt(v2[0] * v2[0] + v2[1] * v2[1] + v2[2] * v2[2]);
        if (l1 < 1e-6 or l2 < 1e-6) continue;
        const cosk = std.math.clamp((v1[0] * v2[0] + v1[1] * v2[1] + v1[2] * v2[2]) / (l1 * l2), -1, 1);
        const kappa = std.math.acos(cosk) * 180.0 / std.math.pi;
        if (kappa > 70) code[i] = 'S';
    }
}

/// Residues lo..hi (inclusive) are peptide-connected.
fn runConnected(entries: []const Entry, lo: usize, hi: usize) bool {
    for (lo + 1..hi + 1) |k| if (!entries[k].cont) return false;
    return true;
}

/// DSSP letter → what the cartoon draws: H/G/I helices, E strands; B, T, S and loops are coil.
pub fn drawnKind(code: u8) SecondaryStructure {
    return switch (code) {
        'H', 'G', 'I' => .helix,
        'E' => .strand,
        else => .none,
    };
}

fn writeResult(entries: []const Entry, code: []const u8, s: *Structure) void {
    for (entries, code) |e, c| {
        s.residues[e.ri].ss = drawnKind(c);
        s.residues[e.ri].ss_code = c;
    }
}

// ---------------------------------------------------------------- tests

const fixtures = @import("fixtures");
const pdb = @import("../io/pdb.zig");

fn ssChar(ss: SecondaryStructure) u8 {
    return switch (ss) {
        .none => '-',
        .helix => 'H',
        .strand => 'E',
    };
}

test "DSSP assignment agrees with the HELIX/SHEET records of 1crn" {
    const gpa = std.testing.allocator;
    var s = Structure.init(gpa);
    defer s.deinit();
    try pdb.parse(gpa, &s, fixtures.crn_pdb);

    const file_ss = try gpa.alloc(SecondaryStructure, s.residues.len);
    defer gpa.free(file_ss);
    for (s.residues, 0..) |r, i| file_ss[i] = r.ss;
    for (s.residues) |*r| r.ss = .none;

    try assign(gpa, &s);

    const file_str = try gpa.alloc(u8, s.residues.len);
    defer gpa.free(file_str);
    const calc_str = try gpa.alloc(u8, s.residues.len);
    defer gpa.free(calc_str);
    var file_helix: usize = 0;
    var file_strand: usize = 0;
    var hit_helix: usize = 0;
    var hit_strand: usize = 0;
    var diff: usize = 0;
    for (s.residues, 0..) |r, i| {
        file_str[i] = ssChar(file_ss[i]);
        calc_str[i] = ssChar(r.ss);
        switch (file_ss[i]) {
            .helix => {
                file_helix += 1;
                if (r.ss == .helix) hit_helix += 1;
            },
            .strand => {
                file_strand += 1;
                if (r.ss == .strand) hit_strand += 1;
            },
            .none => {},
        }
        if (r.ss != file_ss[i]) diff += 1;
    }
    const letters = try gpa.alloc(u8, s.residues.len);
    defer gpa.free(letters);
    for (s.residues, 0..) |r, i| letters[i] = r.ss_code;
    std.debug.print("\n1crn ss  file: {s}\n1crn ss  dssp: {s}\n1crn letters : {s}\n", .{ file_str, calc_str, letters });
    std.debug.print("helix {d}/{d}, strand {d}/{d}, differing {d}\n", .{ hit_helix, file_helix, hit_strand, file_strand, diff });

    try std.testing.expectEqual(@as(usize, 21), file_helix);
    try std.testing.expectEqual(@as(usize, 8), file_strand);
    try std.testing.expect(hit_helix * 100 >= file_helix * 80);
    // DSSP assigns E only to 2-3 / 33-34 of crambin (the author's SHEET records 1-4 / 32-35
    // are more generous than the bridge rules), i.e. 4 of 8, and a 3-10 helix (GGG) at 42-44
    // that the HELIX records do not list.
    try std.testing.expect(hit_strand * 100 >= file_strand * 50);
    try std.testing.expect(diff <= 10);
    try std.testing.expectEqualStrings("EE", letters[1..3]);
    try std.testing.expectEqualStrings("HHHHHHHHHHH", letters[6..17]);
    try std.testing.expectEqualStrings("HHHHHHHH", letters[22..30]);
    try std.testing.expectEqualStrings("EE", letters[32..34]);
    try std.testing.expectEqualStrings("GGG", letters[41..44]);
}

test "assign is a no-op when the file provided secondary structure" {
    const gpa = std.testing.allocator;
    var s = Structure.init(gpa);
    defer s.deinit();
    try pdb.parse(gpa, &s, fixtures.crn_pdb);

    const before = try gpa.alloc(SecondaryStructure, s.residues.len);
    defer gpa.free(before);
    for (s.residues, 0..) |r, i| before[i] = r.ss;

    try assign(gpa, &s);
    for (s.residues, 0..) |r, i| try std.testing.expectEqual(before[i], r.ss);
}

test "grid and brute-force neighbour search find the same pairs" {
    const gpa = std.testing.allocator;
    var s = Structure.init(gpa);
    defer s.deinit();
    try pdb.parse(gpa, &s, fixtures.crn_pdb);
    const entries = try collectBackbone(gpa, &s);
    defer gpa.free(entries);
    var a: std.ArrayList([2]u32) = .empty;
    defer a.deinit(gpa);
    var b: std.ArrayList([2]u32) = .empty;
    defer b.deinit(gpa);
    try bruteForcePairs(gpa, entries, &a);
    try gridPairs(gpa, entries, &b);
    const lessThan = struct {
        fn f(_: void, x: [2]u32, y: [2]u32) bool {
            return if (x[0] != y[0]) x[0] < y[0] else x[1] < y[1];
        }
    }.f;
    std.mem.sort([2]u32, a.items, {}, lessThan);
    std.mem.sort([2]u32, b.items, {}, lessThan);
    try std.testing.expectEqualSlices([2]u32, a.items, b.items);
}
