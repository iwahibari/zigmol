//! PDB format reader (fixed-column ATOM/HETATM, MODEL/ENDMDL, HELIX/SHEET, CONECT).
//! Alternate locations: only the first (blank, 'A' or '1') is kept.
const std = @import("std");
const structure = @import("../core/structure.zig");
const elements = @import("../core/elements.zig");
const Structure = structure.Structure;

pub const Error = error{ NoAtoms, TooManyAtoms, OutOfMemory, InvalidCoordinate };

pub const Result = struct {
    /// Bonds given by CONECT records (atom indices), appended to inferred bonds.
    conect: []structure.Bond,
    /// Residues flagged by HELIX/SHEET (ranges on chain + seq), applied after parsing.
    helix_count: usize,
    sheet_count: usize,
};

fn field(line: []const u8, start: usize, end: usize) []const u8 {
    // 1-based inclusive columns as in the PDB spec.
    if (line.len < start) return "";
    const e = @min(end, line.len);
    return std.mem.trim(u8, line[start - 1 .. e], " ");
}

fn parseF(s: []const u8) ?f32 {
    if (s.len == 0) return null;
    return @import("mmcif.zig").parseF(s);
}

fn parseI(s: []const u8) ?i32 {
    if (s.len == 0) return null;
    return std.fmt.parseInt(i32, s, 10) catch null;
}

fn keepAltloc(c: u8) bool {
    return c == ' ' or c == 'A' or c == '1' or c == 0;
}

fn isAtomLine(line: []const u8) bool {
    return std.mem.startsWith(u8, line, "ATOM  ") or std.mem.startsWith(u8, line, "HETATM");
}

const SsRange = struct { chain: [4]u8, start: i32, end: i32, kind: structure.SecondaryStructure };

/// Parse PDB text into `s` (which must be freshly initialized).
pub fn parse(gpa: std.mem.Allocator, s: *Structure, text: []const u8) !void {
    return parseWith(gpa, s, text, null);
}

/// `progress` (when given) is advanced over both passes (0..2·text.len).
pub fn parseWith(gpa: std.mem.Allocator, s: *Structure, text: []const u8, progress: ?*@import("loader.zig").Progress) !void {
    // Pass 1: count atoms of the first model and the number of models.
    var atom_count: usize = 0;
    var model_count: usize = 0;
    var in_first_model = true;
    var seen_model = false;
    var lines_seen: usize = 0;
    {
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |raw| {
            lines_seen += 1;
            if (lines_seen % 4096 == 0) if (progress) |p| p.set(.parse, @intFromPtr(raw.ptr) - @intFromPtr(text.ptr), 2 * text.len);
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (std.mem.startsWith(u8, line, "MODEL ")) {
                model_count += 1;
                in_first_model = model_count == 1;
                seen_model = true;
            } else if (in_first_model and isAtomLine(line)) {
                if (line.len >= 17 and !keepAltloc(line[16])) continue;
                atom_count += 1;
            }
        }
    }
    if (atom_count == 0) return error.NoAtoms;
    const frames: usize = if (model_count > 1) model_count else 1;
    try s.allocAtoms(atom_count, frames);

    var b = structure.Builder.init(gpa, s);
    defer b.deinit();
    var ss_ranges: std.ArrayList(SsRange) = .empty;
    defer ss_ranges.deinit(gpa);
    var conect: std.ArrayList(structure.Bond) = .empty;
    defer conect.deinit(gpa);
    // serial → atom index for CONECT (serials may repeat across models; first model wins)
    var serial_map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer serial_map.deinit(gpa);

    // Pass 2: fill.
    var frame: usize = 0;
    var frame_atom: usize = 0; // atom cursor within later frames
    var frames_valid = true;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        lines_seen += 1;
        if (lines_seen % 4096 == 0) if (progress) |p| p.set(.parse, text.len + (@intFromPtr(raw.ptr) - @intFromPtr(text.ptr)), 2 * text.len);
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len < 6) continue;
        if (std.mem.startsWith(u8, line, "MODEL ")) {
            if (seen_model) {
                // first MODEL opens frame 0; later ones open further frames
                // a later model with fewer atoms than the first leaves its frame half filled
                if (frame > 0 and frame_atom != atom_count) frames_valid = false;
                if (b.atom_index > 0 or frame > 0) frame += 1;
                frame_atom = 0;
            }
            continue;
        }
        if (std.mem.startsWith(u8, line, "ENDMDL")) continue;
        if (std.mem.startsWith(u8, line, "HELIX ")) {
            const chain = field(line, 20, 20);
            const start = parseI(field(line, 22, 25)) orelse continue;
            const end = parseI(field(line, 34, 37)) orelse continue;
            try ss_ranges.append(gpa, .{ .chain = structure.fixed(4, chain), .start = start, .end = end, .kind = .helix });
            continue;
        }
        if (std.mem.startsWith(u8, line, "SHEET ")) {
            const chain = field(line, 22, 22);
            const start = parseI(field(line, 23, 26)) orelse continue;
            const end = parseI(field(line, 34, 37)) orelse continue;
            try ss_ranges.append(gpa, .{ .chain = structure.fixed(4, chain), .start = start, .end = end, .kind = .strand });
            continue;
        }
        if (std.mem.startsWith(u8, line, "CONECT")) {
            const a_serial = parseI(field(line, 7, 11)) orelse continue;
            const a_idx = serial_map.get(@intCast(@max(a_serial, 0))) orelse continue;
            var col: usize = 12;
            while (col + 4 <= line.len + 1 and col <= 27) : (col += 5) {
                const b_serial = parseI(field(line, col, col + 4)) orelse continue;
                const b_idx = serial_map.get(@intCast(@max(b_serial, 0))) orelse continue;
                if (b_idx > a_idx) try conect.append(gpa, .{ .a = a_idx, .b = b_idx });
            }
            continue;
        }
        if (!isAtomLine(line)) continue;
        if (line.len >= 17 and !keepAltloc(line[16])) continue;

        const x = parseF(field(line, 31, 38)) orelse return error.InvalidCoordinate;
        const y = parseF(field(line, 39, 46)) orelse return error.InvalidCoordinate;
        const z = parseF(field(line, 47, 54)) orelse return error.InvalidCoordinate;

        if (frame > 0) {
            if (frame < s.frames.len and frame_atom < atom_count) {
                b.setFrameCoord(frame, frame_atom, x, y, z);
                frame_atom += 1;
            } else frames_valid = false;
            continue;
        }

        const name = field(line, 13, 16);
        // residue names are 3 columns (18-20); force-field files (POPC, TIP3, HSD …) use a 4th
        // in column 21, which standard files leave blank
        const res_name = field(line, 18, 21);
        var chain = field(line, 22, 22);
        // MD inputs (CHARMM-GUI, NAMD, GROMACS exports) leave the chain blank and keep the
        // segment id (columns 73-76: PROA, MEMB, TIP3 …) — use it as the chain
        if (chain.len == 0) chain = field(line, 73, 76);
        const res_seq = parseI(field(line, 23, 26)) orelse 0;
        const ins_raw = field(line, 27, 27);
        const ins: u8 = if (ins_raw.len > 0) ins_raw[0] else 0;
        const occ = parseF(field(line, 55, 60)) orelse 1.0;
        const bf = parseF(field(line, 61, 66)) orelse 0.0;
        const elem_sym = field(line, 77, 78);
        var element = elements.fromSymbol(elem_sym);
        if (element == 0) element = elements.guessFromAtomName(name, structure.isStandardResidue(res_name));
        const serial: u32 = @intCast(@max(parseI(field(line, 7, 11)) orelse 0, 0));
        const idx: u32 = @intCast(b.atom_index);
        try b.addAtom(.{
            .name = name,
            .element = element,
            .serial = serial,
            .chain = chain,
            .res_name = res_name,
            .res_seq = res_seq,
            .ins_code = ins,
            .x = x,
            .y = y,
            .z = z,
            .occupancy = occ,
            .bfactor = bf,
            .hetero = line[0] == 'H',
        });
        try serial_map.put(gpa, serial, idx);
    }
    try b.finish();

    // Later models with a different atom count are not usable as frames: keep frame 0 only.
    if (!frames_valid or (s.frames.len > 1 and frame_atom != atom_count and frame_atom != 0)) {
        s.frames = s.frames[0..1];
    }

    // Apply HELIX/SHEET.
    for (ss_ranges.items) |r| {
        for (s.chains) |ch| {
            if (!std.mem.eql(u8, &ch.id, &r.chain)) continue;
            for (s.residues[ch.residue_start .. ch.residue_start + ch.residue_count]) |*res| {
                if (res.seq >= r.start and res.seq <= r.end) res.ss = r.kind;
            }
        }
    }
    s.bonds = try s.allocator().dupe(structure.Bond, conect.items);
}

test "parse minimal pdb" {
    const text =
        \\HEADER    TEST
        \\HELIX    1   1 ALA A    1  GLY A    2  1                                   2
        \\ATOM      1  N   ALA A   1      -0.966   0.493   1.500  1.00 10.00           N
        \\ATOM      2  CA  ALA A   1       0.257   0.418   0.692  1.00 10.00           C
        \\ATOM      3  CA AGLY A   2       1.000   0.418   0.692  0.50 10.00           C
        \\ATOM      4  CA BGLY A   2       1.100   0.418   0.692  0.50 10.00           C
        \\HETATM    5 FE   HEM B 101       5.000   5.000   5.000  1.00 20.00          FE
        \\HETATM    6  O   HOH B 201       8.000   5.000   5.000  1.00 30.00           O
        \\CONECT    5    6
        \\END
    ;
    var s = Structure.init(std.testing.allocator);
    defer s.deinit();
    try parse(std.testing.allocator, &s, text);
    try std.testing.expectEqual(@as(usize, 5), s.atomCount());
    try std.testing.expectEqual(@as(usize, 2), s.chains.len);
    try std.testing.expectEqual(@as(usize, 4), s.residues.len);
    try std.testing.expectEqual(@as(u8, 26), s.atom_element[3]);
    try std.testing.expectEqual(@as(u8, 6), s.atom_element[2]);
    try std.testing.expect(s.atom_hetero[3]);
    try std.testing.expectEqual(structure.SecondaryStructure.helix, s.residues[0].ss);
    try std.testing.expectEqual(structure.SecondaryStructure.helix, s.residues[1].ss);
    try std.testing.expectEqual(structure.SecondaryStructure.none, s.residues[2].ss);
    try std.testing.expectEqual(@as(usize, 1), s.bonds.len);
    try std.testing.expectEqual(@as(u32, 3), s.bonds[0].a);
    try std.testing.expectEqual(@as(u32, 4), s.bonds[0].b);
    try std.testing.expectApproxEqAbs(@as(f32, 0.257), s.atomPos(1)[0], 1e-6);
}

test "segment id serves as the chain when the chain column is blank" {
    const text =
        \\ATOM      1  N   HSD     1      44.019 100.102 189.060  1.00  0.00      PROA N
        \\ATOM      2  CA  HSD     1      44.741 100.694 189.535  1.00  0.00      PROA C
        \\ATOM      3  CA  ALA     2      46.000 100.694 189.535  1.00  0.00      PROA C
        \\ATOM      4  N   POPC    1      10.000  10.000  10.000  1.00  0.00      MEMB N
        \\ATOM      5  OH2 TIP3    1      20.000  20.000  20.000  1.00  0.00      TIP3 O
        \\ATOM      6  CA  GLY     3       1.000   0.000   0.000  1.00 10.00           C
        \\END
    ;
    var s = Structure.init(std.testing.allocator);
    defer s.deinit();
    try parse(std.testing.allocator, &s, text);
    try std.testing.expectEqual(@as(usize, 6), s.atomCount());
    try std.testing.expectEqual(@as(usize, 4), s.chains.len);
    try std.testing.expectEqualStrings("PROA", s.chains[0].name());
    try std.testing.expectEqualStrings("MEMB", s.chains[1].name());
    try std.testing.expectEqualStrings("TIP3", s.chains[2].name());
    try std.testing.expectEqualStrings("", s.chains[3].name()); // neither column: still a (blank) chain
    try std.testing.expectEqual(@as(usize, 2), s.chains[0].residue_count);
    // 4-letter residue names keep their 4th column
    try std.testing.expectEqualStrings("POPC", s.residues[2].compId());
    try std.testing.expectEqualStrings("TIP3", s.residues[3].compId());
    try std.testing.expect(structure.isWater(s.residues[3].compId()));
}

test "parse multi-model pdb as frames" {
    const text =
        \\MODEL        1
        \\ATOM      1  CA  ALA A   1       0.000   0.000   0.000  1.00 10.00           C
        \\ATOM      2  CA  GLY A   2       1.000   0.000   0.000  1.00 10.00           C
        \\ENDMDL
        \\MODEL        2
        \\ATOM      1  CA  ALA A   1       0.000   1.000   0.000  1.00 10.00           C
        \\ATOM      2  CA  GLY A   2       1.000   1.000   0.000  1.00 10.00           C
        \\ENDMDL
        \\END
    ;
    var s = Structure.init(std.testing.allocator);
    defer s.deinit();
    try parse(std.testing.allocator, &s, text);
    try std.testing.expectEqual(@as(usize, 2), s.atomCount());
    try std.testing.expectEqual(@as(usize, 2), s.frames.len);
    try std.testing.expectEqual(@as(f32, 1.0), s.frames[1][1]);
}

test "parse 1crn fixture" {
    const text = @import("fixtures").crn_pdb;
    var s = Structure.init(std.testing.allocator);
    defer s.deinit();
    try parse(std.testing.allocator, &s, text);
    try std.testing.expectEqual(@as(usize, 327), s.atomCount());
    try std.testing.expectEqual(@as(usize, 1), s.chains.len);
    try std.testing.expectEqual(@as(usize, 46), s.residues.len);
    try std.testing.expectEqualStrings("THR", s.residues[0].compId());
    try std.testing.expectEqual(structure.SecondaryStructure.helix, s.residues[7].ss); // residues 7-19 helix
}
