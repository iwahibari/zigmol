//! Tripos MOL2 reader: @<TRIPOS>MOLECULE / ATOM / BOND. Residues come from the
//! substructure columns (name + id), elements from the SYBYL atom type, bonds
//! from the bond block (no inference).
const std = @import("std");
const structure = @import("../core/structure.zig");
const elements = @import("../core/elements.zig");
const Structure = structure.Structure;

pub const Error = error{ NoAtoms, TooManyAtoms, OutOfMemory, InvalidCoordinate, Truncated };

const Section = enum { none, molecule, atom, bond, other };

fn section(line: []const u8) ?Section {
    if (!std.mem.startsWith(u8, line, "@<TRIPOS>")) return null;
    const name = line["@<TRIPOS>".len..];
    if (std.mem.startsWith(u8, name, "MOLECULE")) return .molecule;
    if (std.mem.startsWith(u8, name, "ATOM")) return .atom;
    if (std.mem.startsWith(u8, name, "BOND")) return .bond;
    return .other;
}

/// Element from a SYBYL type like "C.ar", "N.am", "Cl", "Du", "H".
fn elementOfType(t: []const u8) u8 {
    const dot = std.mem.indexOfScalar(u8, t, '.') orelse t.len;
    const base = t[0..dot];
    if (std.mem.eql(u8, base, "Du") or std.mem.eql(u8, base, "LP")) return 0;
    return elements.fromSymbol(base);
}

pub fn parse(gpa: std.mem.Allocator, s: *Structure, text: []const u8) !void {
    // pass 1: count atoms of the first molecule
    var natoms: usize = 0;
    var mol_seen: usize = 0;
    var title: []const u8 = "";
    {
        var it = std.mem.splitScalar(u8, text, '\n');
        var sec: Section = .none;
        var mol_line: usize = 0;
        while (it.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (section(line)) |sc| {
                sec = sc;
                if (sc == .molecule) {
                    mol_seen += 1;
                    if (mol_seen > 1) break;
                    mol_line = 0;
                }
                continue;
            }
            if (sec == .molecule) {
                mol_line += 1;
                if (mol_line == 1) title = std.mem.trim(u8, line, " \t");
            } else if (sec == .atom) {
                // pass 2 skips blank and '#' lines the same way
                const t = std.mem.trim(u8, line, " \t");
                if (t.len > 0 and t[0] != '#') natoms += 1;
            }
        }
    }
    if (natoms == 0) return error.NoAtoms;
    try s.allocAtoms(natoms, 1);
    var b = structure.Builder.init(gpa, s);
    defer b.deinit();
    var bonds: std.ArrayList(structure.Bond) = .empty;
    defer bonds.deinit(gpa);
    var it = std.mem.splitScalar(u8, text, '\n');
    var sec: Section = .none;
    var mols: usize = 0;
    var added: usize = 0;
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (section(line)) |sc| {
            sec = sc;
            if (sc == .molecule) {
                mols += 1;
                if (mols > 1) break;
            }
            continue;
        }
        if (line.len == 0 or line[0] == '#') continue;
        switch (sec) {
            .atom => {
                var f = std.mem.tokenizeAny(u8, line, " \t");
                _ = f.next() orelse continue; // id
                const name = f.next() orelse continue;
                const x = std.fmt.parseFloat(f32, f.next() orelse return error.InvalidCoordinate) catch return error.InvalidCoordinate;
                const y = std.fmt.parseFloat(f32, f.next() orelse return error.InvalidCoordinate) catch return error.InvalidCoordinate;
                const z = std.fmt.parseFloat(f32, f.next() orelse return error.InvalidCoordinate) catch return error.InvalidCoordinate;
                const atype = f.next() orelse "Du";
                const subst_id = if (f.next()) |t| (std.fmt.parseInt(i32, t, 10) catch 1) else 1;
                const subst = f.next() orelse "LIG";
                const charge = if (f.next()) |t| (std.fmt.parseFloat(f32, t) catch 0) else 0;
                // residue name = leading letters of the substructure name, seq = trailing digits or subst_id
                var letters: usize = 0;
                while (letters < subst.len and std.ascii.isAlphabetic(subst[letters])) letters += 1;
                const res_name: []const u8 = if (letters > 0) subst[0..@min(letters, 3)] else "LIG";
                var seq: i32 = subst_id;
                if (letters < subst.len) seq = std.fmt.parseInt(i32, subst[letters..], 10) catch subst_id;
                const z_num = elementOfType(atype);
                try b.addAtom(.{
                    .name = name[0..@min(name.len, 4)],
                    .element = z_num,
                    .serial = @intCast(added + 1),
                    .chain = "A",
                    .res_name = res_name,
                    .res_seq = seq,
                    .ins_code = 0,
                    .x = x,
                    .y = y,
                    .z = z,
                    .occupancy = 1,
                    .bfactor = charge, // partial charge rides in the B-factor column (color bfactor)
                    .hetero = !structure.isStandardResidue(res_name),
                });
                added += 1;
            },
            .bond => {
                var f = std.mem.tokenizeAny(u8, line, " \t");
                _ = f.next() orelse continue;
                const a = std.fmt.parseInt(usize, f.next() orelse continue, 10) catch continue;
                const bb = std.fmt.parseInt(usize, f.next() orelse continue, 10) catch continue;
                if (a == 0 or bb == 0 or a > natoms or bb > natoms or a == bb) continue;
                try bonds.append(gpa, .{ .a = @intCast(@min(a, bb) - 1), .b = @intCast(@max(a, bb) - 1) });
            },
            else => {},
        }
    }
    try b.finish();
    // rows that failed to parse shrank the atom table: keep only bonds inside it
    var kept: usize = 0;
    for (bonds.items) |bd| if (bd.a < s.atomCount() and bd.b < s.atomCount()) {
        bonds.items[kept] = bd;
        kept += 1;
    };
    s.bonds = try s.allocator().dupe(structure.Bond, bonds.items[0..kept]);
    if (title.len > 0) s.name = try s.allocator().dupe(u8, title);
}

test "parse benzene mol2" {
    const gpa = std.testing.allocator;
    const fixtures = @import("fixtures");
    var s = Structure.init(gpa);
    defer s.deinit();
    try parse(gpa, &s, fixtures.benzene_mol2);
    try std.testing.expectEqual(@as(usize, 12), s.atomCount());
    try std.testing.expectEqual(@as(usize, 12), s.bonds.len);
    try std.testing.expectEqual(@as(usize, 1), s.residues.len);
    try std.testing.expectEqualStrings("BNZ", s.residues[0].compId());
    try std.testing.expectEqual(@as(i32, 1), s.residues[0].seq);
    try std.testing.expectEqual(@as(u8, 6), s.atom_element[0]);
    try std.testing.expectEqual(@as(u8, 1), s.atom_element[11]);
    try std.testing.expectEqualStrings("C1", s.atomName(0));
    try std.testing.expectEqualStrings("benzene", s.name);
    try std.testing.expectEqual(@as(u8, 17), elementOfType("Cl"));
    try std.testing.expectEqual(@as(u8, 7), elementOfType("N.am"));
}
