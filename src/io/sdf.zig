//! MDL molfile / SDF reader (V2000). The first molecule of an SD file becomes
//! one hetero residue with the bonds of the bond block (no bond inference).
const std = @import("std");
const structure = @import("../core/structure.zig");
const elements = @import("../core/elements.zig");
const Structure = structure.Structure;

pub const Error = error{ NoAtoms, TooManyAtoms, OutOfMemory, InvalidCoordinate, UnsupportedVersion, Truncated };

fn parseF(s: []const u8) ?f32 {
    return std.fmt.parseFloat(f32, std.mem.trim(u8, s, " \t\r")) catch null;
}

fn parseI(s: []const u8) ?usize {
    return std.fmt.parseInt(usize, std.mem.trim(u8, s, " \t\r"), 10) catch null;
}

fn fieldAt(line: []const u8, start: usize, end: usize) []const u8 {
    if (line.len <= start) return "";
    return line[start..@min(end, line.len)];
}

pub fn parse(gpa: std.mem.Allocator, s: *Structure, text: []const u8) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    const title = std.mem.trim(u8, lines.next() orelse return error.Truncated, " \t\r");
    _ = lines.next() orelse return error.Truncated; // program/timestamp
    _ = lines.next() orelse return error.Truncated; // comment
    const counts = lines.next() orelse return error.Truncated;
    if (std.mem.indexOf(u8, counts, "V3000") != null) return error.UnsupportedVersion;
    const natoms = parseI(fieldAt(counts, 0, 3)) orelse return error.Truncated;
    const nbonds = parseI(fieldAt(counts, 3, 6)) orelse 0;
    if (natoms == 0) return error.NoAtoms;
    try s.allocAtoms(natoms, 1);
    var b = structure.Builder.init(gpa, s);
    defer b.deinit();
    // residue name: up to 3 letters of the title, else LIG
    var res_name: [3]u8 = .{ 'L', 'I', 'G' };
    var rn: usize = 0;
    for (title) |ch| {
        if (rn == 3) break;
        if (std.ascii.isAlphanumeric(ch)) {
            res_name[rn] = std.ascii.toUpper(ch);
            rn += 1;
        }
    }
    const rname: []const u8 = if (rn == 3) &res_name else "LIG";
    var counts_per_el: [128]u32 = @splat(0);
    for (0..natoms) |i| {
        const line = lines.next() orelse return error.Truncated;
        const x = parseF(fieldAt(line, 0, 10)) orelse return error.InvalidCoordinate;
        const y = parseF(fieldAt(line, 10, 20)) orelse return error.InvalidCoordinate;
        const z = parseF(fieldAt(line, 20, 30)) orelse return error.InvalidCoordinate;
        const sym = std.mem.trim(u8, fieldAt(line, 31, 34), " \t\r");
        const z_num = elements.fromSymbol(sym);
        // atom names like C1, C2, O1 (per element counters) so specifiers can address them
        const idx = @min(@as(usize, z_num), 127);
        counts_per_el[idx] += 1;
        var nb: [8]u8 = undefined;
        const name = std.fmt.bufPrint(&nb, "{s}{d}", .{ sym, counts_per_el[idx] }) catch sym;
        try b.addAtom(.{
            .name = name[0..@min(name.len, 4)],
            .element = z_num,
            .serial = @intCast(i + 1),
            .chain = "A",
            .res_name = rname,
            .res_seq = 1,
            .ins_code = 0,
            .x = x,
            .y = y,
            .z = z,
            .occupancy = 1,
            .bfactor = 0,
            .hetero = true,
        });
    }
    try b.finish();
    var bonds: std.ArrayList(structure.Bond) = .empty;
    defer bonds.deinit(gpa);
    for (0..nbonds) |_| {
        const line = lines.next() orelse break;
        const a = parseI(fieldAt(line, 0, 3)) orelse continue;
        const bb = parseI(fieldAt(line, 3, 6)) orelse continue;
        if (a == 0 or bb == 0 or a > natoms or bb > natoms or a == bb) continue;
        try bonds.append(gpa, .{ .a = @intCast(@min(a, bb) - 1), .b = @intCast(@max(a, bb) - 1) });
    }
    s.bonds = try s.allocator().dupe(structure.Bond, bonds.items);
    if (title.len > 0) s.name = try s.allocator().dupe(u8, title);
}

test "parse ethanol sdf" {
    const gpa = std.testing.allocator;
    const fixtures = @import("fixtures");
    var s = Structure.init(gpa);
    defer s.deinit();
    try parse(gpa, &s, fixtures.ethanol_sdf);
    try std.testing.expectEqual(@as(usize, 9), s.atomCount());
    try std.testing.expectEqual(@as(usize, 8), s.bonds.len);
    try std.testing.expectEqual(@as(usize, 1), s.residues.len);
    try std.testing.expectEqualStrings("ETH", s.residues[0].compId());
    try std.testing.expectEqual(@as(u8, 8), s.atom_element[2]);
    try std.testing.expectEqualStrings("O1", s.atomName(2));
    try std.testing.expect(s.atom_hetero[0]);
    try std.testing.expectEqualStrings("ethanol", s.name);
    try std.testing.expectError(error.UnsupportedVersion, parse(gpa, &s, "x\n\n\n  0  0  0  0  0  0            999 V3000\n"));
}
