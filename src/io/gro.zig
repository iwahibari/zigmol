//! GROMACS .gro coordinate files (fixed columns, nm): the usual partner of an .xtc.
//!
//!   title
//!   natoms
//!   %5d%-5s%5s%5d%8.3f%8.3f%8.3f[%8.4f%8.4f%8.4f]   (resnum resname atomname atomnum x y z [vx vy vz])
//!   box vectors
//!
//! The coordinate width is read from the first atom line (the precision is free), only the
//! first frame of a concatenated file is used, and velocities are ignored. The format has no
//! chains: a new chain starts wherever the residue number drops (the next molecule), named
//! A, B, … AA, AB, … so that `/A`, bychain and the sequence panel work on the molecules.
const std = @import("std");
const structure = @import("../core/structure.zig");
const elements = @import("../core/elements.zig");
const Structure = structure.Structure;

pub fn parse(gpa: std.mem.Allocator, s: *Structure, text: []const u8) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    const title = std.mem.trim(u8, std.mem.trimEnd(u8, lines.next() orelse return error.NoAtoms, "\r"), " \t");
    _ = title;
    const count_line = std.mem.trim(u8, std.mem.trimEnd(u8, lines.next() orelse return error.NoAtoms, "\r"), " \t");
    const natoms = std.fmt.parseInt(usize, count_line, 10) catch return error.NoAtoms;
    if (natoms == 0) return error.NoAtoms;
    try s.allocAtoms(natoms, 1);
    var b = structure.Builder.init(gpa, s);
    defer b.deinit();

    var width: usize = 0; // characters per coordinate, from the first atom line
    var chain: usize = 0;
    var chain_buf: [4]u8 = undefined;
    var prev_seq: ?i32 = null;
    var added: usize = 0;
    while (added < natoms) {
        const raw = lines.next() orelse return error.NoAtoms;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len < 20) return error.InvalidCoordinate;
        if (width == 0) {
            const dot1 = std.mem.indexOfScalarPos(u8, line, 20, '.') orelse return error.InvalidCoordinate;
            const dot2 = std.mem.indexOfScalarPos(u8, line, dot1 + 1, '.') orelse return error.InvalidCoordinate;
            width = dot2 - dot1;
            if (width < 5 or width > 20) return error.InvalidCoordinate;
        }
        if (line.len < 20 + 3 * width) return error.InvalidCoordinate;
        const res_seq_raw = std.mem.trim(u8, line[0..5], " ");
        const res_seq = std.fmt.parseInt(i32, res_seq_raw, 10) catch 0;
        const res_name = std.mem.trim(u8, line[5..10], " ");
        const name = std.mem.trim(u8, line[10..15], " ");
        const serial: u32 = @intCast(@max(std.fmt.parseInt(i32, std.mem.trim(u8, line[15..20], " "), 10) catch @as(i32, @intCast(added + 1)), 0));
        const x = parseNm(line[20 .. 20 + width]) orelse return error.InvalidCoordinate;
        const y = parseNm(line[20 + width .. 20 + 2 * width]) orelse return error.InvalidCoordinate;
        const z = parseNm(line[20 + 2 * width .. 20 + 3 * width]) orelse return error.InvalidCoordinate;
        // the residue number drops where the next molecule starts (or wraps at 100000)
        if (prev_seq) |p| if (res_seq < p) {
            chain += 1;
        };
        prev_seq = res_seq;
        const standard = structure.isStandardResidue(res_name);
        try b.addAtom(.{
            .name = name[0..@min(name.len, 4)],
            .element = elements.guessFromAtomName(name, standard),
            .serial = serial,
            .chain = chainName(&chain_buf, chain),
            .res_name = res_name,
            .res_seq = res_seq,
            .ins_code = 0,
            .x = x,
            .y = y,
            .z = z,
            .occupancy = 1,
            .bfactor = 0,
            .hetero = !standard,
        });
        added += 1;
    }
    try b.finish();
}

/// A coordinate field in nm → Å.
fn parseNm(field: []const u8) ?f32 {
    const t = std.mem.trim(u8, field, " ");
    if (t.len == 0) return null;
    const v = std.fmt.parseFloat(f32, t) catch return null;
    return v * 10;
}

/// Chain names in sequence: A … Z, AA … AZ, BA …
fn chainName(buf: *[4]u8, index: usize) []const u8 {
    if (index < 26) {
        buf[0] = 'A' + @as(u8, @intCast(index));
        return buf[0..1];
    }
    const hi = (index / 26 - 1) % 26;
    buf[0] = 'A' + @as(u8, @intCast(hi));
    buf[1] = 'A' + @as(u8, @intCast(index % 26));
    return buf[0..2];
}

test "parse a gro file: nm to Å, free precision, chains at residue-number drops" {
    const text =
        \\Two alanines and a water, t= 0.0
        \\    7
        \\    1ALA      N    1   0.100   0.200   0.300  0.1000 -0.2000  0.3000
        \\    1ALA     CA    2   0.250   0.200   0.300
        \\    2GLY     CA    3   0.400   0.200   0.300
        \\    1ALA      N    4   1.000   1.000   1.000
        \\    1ALA     CA    5   1.150   1.000   1.000
        \\    1SOL     OW    6   2.000   2.000   2.000
        \\    1SOL    HW1    7   2.050   2.000   2.000
        \\   3.00000   3.00000   3.00000
    ;
    var s = Structure.init(std.testing.allocator);
    defer s.deinit();
    try parse(std.testing.allocator, &s, text);
    try std.testing.expectEqual(@as(usize, 7), s.atomCount());
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), s.atomPos(0)[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 2.5), s.atomPos(1)[0], 1e-5);
    try std.testing.expectEqual(@as(u8, 7), s.atom_element[0]);
    try std.testing.expectEqual(@as(u8, 6), s.atom_element[1]);
    try std.testing.expectEqual(@as(usize, 4), s.residues.len);
    try std.testing.expectEqualStrings("ALA", s.residues[0].compId());
    try std.testing.expectEqualStrings("SOL", s.residues[3].compId());
    try std.testing.expect(structure.isWater(s.residues[3].compId()));
    // chain A: residues 1-2; chain B starts where the number drops back to 1 (the water keeps
    // the number, so it stays in B: only a drop starts a chain)
    try std.testing.expectEqual(@as(usize, 2), s.chains.len);
    try std.testing.expectEqualStrings("A", s.chains[0].name());
    try std.testing.expectEqualStrings("B", s.chains[1].name());
    try std.testing.expectEqual(@as(u32, 2), s.chains[0].residue_count);
    try std.testing.expectEqual(@as(u32, 2), s.chains[1].residue_count);
    try std.testing.expect(!s.atom_hetero[0]);
    try std.testing.expect(s.atom_hetero[5]);
}

test "gro with higher precision coordinates" {
    const text =
        \\high precision
        \\    2
        \\    1ALA      N    1   0.10000   0.20000   0.30000
        \\    1ALA     CA    2   0.25000   0.20000   0.30000
        \\   3.00000   3.00000   3.00000
    ;
    var s = Structure.init(std.testing.allocator);
    defer s.deinit();
    try parse(std.testing.allocator, &s, text);
    try std.testing.expectEqual(@as(usize, 2), s.atomCount());
    try std.testing.expectApproxEqAbs(@as(f32, 2.5), s.atomPos(1)[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), s.atomPos(1)[2], 1e-5);
}

test "gro chain names past Z" {
    var buf: [4]u8 = undefined;
    try std.testing.expectEqualStrings("Z", chainName(&buf, 25));
    try std.testing.expectEqualStrings("AA", chainName(&buf, 26));
    try std.testing.expectEqualStrings("AZ", chainName(&buf, 51));
    try std.testing.expectEqualStrings("BA", chainName(&buf, 52));
}
