//! Periodic table data: symbols, covalent/van der Waals radii (Å) and CPK colors.
//! Element numbers are atomic numbers; 0 means unknown.
const std = @import("std");

pub const max_element: u8 = 96;

pub const Info = struct {
    symbol: []const u8,
    covalent: f32, // Å (Cordero 2008, rounded)
    vdw: f32, // Å (Bondi / Mantina)
    color: [3]u8, // Jmol CPK
};

const unknown: Info = .{ .symbol = "X", .covalent = 0.77, .vdw = 1.70, .color = .{ 0xff, 0x14, 0x93 } };

/// Indexed by atomic number (index 0 = unknown).
pub const table = [_]Info{
    unknown,
    .{ .symbol = "H", .covalent = 0.31, .vdw = 1.10, .color = .{ 0xff, 0xff, 0xff } },
    .{ .symbol = "He", .covalent = 0.28, .vdw = 1.40, .color = .{ 0xd9, 0xff, 0xff } },
    .{ .symbol = "Li", .covalent = 1.28, .vdw = 1.82, .color = .{ 0xcc, 0x80, 0xff } },
    .{ .symbol = "Be", .covalent = 0.96, .vdw = 1.53, .color = .{ 0xc2, 0xff, 0x00 } },
    .{ .symbol = "B", .covalent = 0.84, .vdw = 1.92, .color = .{ 0xff, 0xb5, 0xb5 } },
    .{ .symbol = "C", .covalent = 0.76, .vdw = 1.70, .color = .{ 0x90, 0x90, 0x90 } },
    .{ .symbol = "N", .covalent = 0.71, .vdw = 1.55, .color = .{ 0x30, 0x50, 0xf8 } },
    .{ .symbol = "O", .covalent = 0.66, .vdw = 1.52, .color = .{ 0xff, 0x0d, 0x0d } },
    .{ .symbol = "F", .covalent = 0.57, .vdw = 1.47, .color = .{ 0x90, 0xe0, 0x50 } },
    .{ .symbol = "Ne", .covalent = 0.58, .vdw = 1.54, .color = .{ 0xb3, 0xe3, 0xf5 } },
    .{ .symbol = "Na", .covalent = 1.66, .vdw = 2.27, .color = .{ 0xab, 0x5c, 0xf2 } },
    .{ .symbol = "Mg", .covalent = 1.41, .vdw = 1.73, .color = .{ 0x8a, 0xff, 0x00 } },
    .{ .symbol = "Al", .covalent = 1.21, .vdw = 1.84, .color = .{ 0xbf, 0xa6, 0xa6 } },
    .{ .symbol = "Si", .covalent = 1.11, .vdw = 2.10, .color = .{ 0xf0, 0xc8, 0xa0 } },
    .{ .symbol = "P", .covalent = 1.07, .vdw = 1.80, .color = .{ 0xff, 0x80, 0x00 } },
    .{ .symbol = "S", .covalent = 1.05, .vdw = 1.80, .color = .{ 0xff, 0xff, 0x30 } },
    .{ .symbol = "Cl", .covalent = 1.02, .vdw = 1.75, .color = .{ 0x1f, 0xf0, 0x1f } },
    .{ .symbol = "Ar", .covalent = 1.06, .vdw = 1.88, .color = .{ 0x80, 0xd1, 0xe3 } },
    .{ .symbol = "K", .covalent = 2.03, .vdw = 2.75, .color = .{ 0x8f, 0x40, 0xd4 } },
    .{ .symbol = "Ca", .covalent = 1.76, .vdw = 2.31, .color = .{ 0x3d, 0xff, 0x00 } },
    .{ .symbol = "Sc", .covalent = 1.70, .vdw = 2.11, .color = .{ 0xe6, 0xe6, 0xe6 } },
    .{ .symbol = "Ti", .covalent = 1.60, .vdw = 2.00, .color = .{ 0xbf, 0xc2, 0xc7 } },
    .{ .symbol = "V", .covalent = 1.53, .vdw = 2.00, .color = .{ 0xa6, 0xa6, 0xab } },
    .{ .symbol = "Cr", .covalent = 1.39, .vdw = 2.00, .color = .{ 0x8a, 0x99, 0xc7 } },
    .{ .symbol = "Mn", .covalent = 1.39, .vdw = 2.00, .color = .{ 0x9c, 0x7a, 0xc7 } },
    .{ .symbol = "Fe", .covalent = 1.32, .vdw = 2.00, .color = .{ 0xe0, 0x66, 0x33 } },
    .{ .symbol = "Co", .covalent = 1.26, .vdw = 2.00, .color = .{ 0xf0, 0x90, 0xa0 } },
    .{ .symbol = "Ni", .covalent = 1.24, .vdw = 1.63, .color = .{ 0x50, 0xd0, 0x50 } },
    .{ .symbol = "Cu", .covalent = 1.32, .vdw = 1.40, .color = .{ 0xc8, 0x80, 0x33 } },
    .{ .symbol = "Zn", .covalent = 1.22, .vdw = 1.39, .color = .{ 0x7d, 0x80, 0xb0 } },
    .{ .symbol = "Ga", .covalent = 1.22, .vdw = 1.87, .color = .{ 0xc2, 0x8f, 0x8f } },
    .{ .symbol = "Ge", .covalent = 1.20, .vdw = 2.11, .color = .{ 0x66, 0x8f, 0x8f } },
    .{ .symbol = "As", .covalent = 1.19, .vdw = 1.85, .color = .{ 0xbd, 0x80, 0xe3 } },
    .{ .symbol = "Se", .covalent = 1.20, .vdw = 1.90, .color = .{ 0xff, 0xa1, 0x00 } },
    .{ .symbol = "Br", .covalent = 1.20, .vdw = 1.85, .color = .{ 0xa6, 0x29, 0x29 } },
    .{ .symbol = "Kr", .covalent = 1.16, .vdw = 2.02, .color = .{ 0x5c, 0xb8, 0xd1 } },
    .{ .symbol = "Rb", .covalent = 2.20, .vdw = 3.03, .color = .{ 0x70, 0x2e, 0xb0 } },
    .{ .symbol = "Sr", .covalent = 1.95, .vdw = 2.49, .color = .{ 0x00, 0xff, 0x00 } },
    .{ .symbol = "Y", .covalent = 1.90, .vdw = 2.00, .color = .{ 0x94, 0xff, 0xff } },
    .{ .symbol = "Zr", .covalent = 1.75, .vdw = 2.00, .color = .{ 0x94, 0xe0, 0xe0 } },
    .{ .symbol = "Nb", .covalent = 1.64, .vdw = 2.00, .color = .{ 0x73, 0xc2, 0xc9 } },
    .{ .symbol = "Mo", .covalent = 1.54, .vdw = 2.00, .color = .{ 0x54, 0xb5, 0xb5 } },
    .{ .symbol = "Tc", .covalent = 1.47, .vdw = 2.00, .color = .{ 0x3b, 0x9e, 0x9e } },
    .{ .symbol = "Ru", .covalent = 1.46, .vdw = 2.00, .color = .{ 0x24, 0x8f, 0x8f } },
    .{ .symbol = "Rh", .covalent = 1.42, .vdw = 2.00, .color = .{ 0x0a, 0x7d, 0x8c } },
    .{ .symbol = "Pd", .covalent = 1.39, .vdw = 1.63, .color = .{ 0x00, 0x69, 0x85 } },
    .{ .symbol = "Ag", .covalent = 1.45, .vdw = 1.72, .color = .{ 0xc0, 0xc0, 0xc0 } },
    .{ .symbol = "Cd", .covalent = 1.44, .vdw = 1.58, .color = .{ 0xff, 0xd9, 0x8f } },
    .{ .symbol = "In", .covalent = 1.42, .vdw = 1.93, .color = .{ 0xa6, 0x75, 0x73 } },
    .{ .symbol = "Sn", .covalent = 1.39, .vdw = 2.17, .color = .{ 0x66, 0x80, 0x80 } },
    .{ .symbol = "Sb", .covalent = 1.39, .vdw = 2.06, .color = .{ 0x9e, 0x63, 0xb5 } },
    .{ .symbol = "Te", .covalent = 1.38, .vdw = 2.06, .color = .{ 0xd4, 0x7a, 0x00 } },
    .{ .symbol = "I", .covalent = 1.39, .vdw = 1.98, .color = .{ 0x94, 0x00, 0x94 } },
    .{ .symbol = "Xe", .covalent = 1.40, .vdw = 2.16, .color = .{ 0x42, 0x9e, 0xb0 } },
    .{ .symbol = "Cs", .covalent = 2.44, .vdw = 3.43, .color = .{ 0x57, 0x17, 0x8f } },
    .{ .symbol = "Ba", .covalent = 2.15, .vdw = 2.68, .color = .{ 0x00, 0xc9, 0x00 } },
    .{ .symbol = "La", .covalent = 2.07, .vdw = 2.00, .color = .{ 0x70, 0xd4, 0xff } },
    .{ .symbol = "Ce", .covalent = 2.04, .vdw = 2.00, .color = .{ 0xff, 0xff, 0xc7 } },
    .{ .symbol = "Pr", .covalent = 2.03, .vdw = 2.00, .color = .{ 0xd9, 0xff, 0xc7 } },
    .{ .symbol = "Nd", .covalent = 2.01, .vdw = 2.00, .color = .{ 0xc7, 0xff, 0xc7 } },
    .{ .symbol = "Pm", .covalent = 1.99, .vdw = 2.00, .color = .{ 0xa3, 0xff, 0xc7 } },
    .{ .symbol = "Sm", .covalent = 1.98, .vdw = 2.00, .color = .{ 0x8f, 0xff, 0xc7 } },
    .{ .symbol = "Eu", .covalent = 1.98, .vdw = 2.00, .color = .{ 0x61, 0xff, 0xc7 } },
    .{ .symbol = "Gd", .covalent = 1.96, .vdw = 2.00, .color = .{ 0x45, 0xff, 0xc7 } },
    .{ .symbol = "Tb", .covalent = 1.94, .vdw = 2.00, .color = .{ 0x30, 0xff, 0xc7 } },
    .{ .symbol = "Dy", .covalent = 1.92, .vdw = 2.00, .color = .{ 0x1f, 0xff, 0xc7 } },
    .{ .symbol = "Ho", .covalent = 1.92, .vdw = 2.00, .color = .{ 0x00, 0xff, 0x9c } },
    .{ .symbol = "Er", .covalent = 1.89, .vdw = 2.00, .color = .{ 0x00, 0xe6, 0x75 } },
    .{ .symbol = "Tm", .covalent = 1.90, .vdw = 2.00, .color = .{ 0x00, 0xd4, 0x52 } },
    .{ .symbol = "Yb", .covalent = 1.87, .vdw = 2.00, .color = .{ 0x00, 0xbf, 0x38 } },
    .{ .symbol = "Lu", .covalent = 1.87, .vdw = 2.00, .color = .{ 0x00, 0xab, 0x24 } },
    .{ .symbol = "Hf", .covalent = 1.75, .vdw = 2.00, .color = .{ 0x4d, 0xc2, 0xff } },
    .{ .symbol = "Ta", .covalent = 1.70, .vdw = 2.00, .color = .{ 0x4d, 0xa6, 0xff } },
    .{ .symbol = "W", .covalent = 1.62, .vdw = 2.00, .color = .{ 0x21, 0x94, 0xd6 } },
    .{ .symbol = "Re", .covalent = 1.51, .vdw = 2.00, .color = .{ 0x26, 0x7d, 0xab } },
    .{ .symbol = "Os", .covalent = 1.44, .vdw = 2.00, .color = .{ 0x26, 0x66, 0x96 } },
    .{ .symbol = "Ir", .covalent = 1.41, .vdw = 2.00, .color = .{ 0x17, 0x54, 0x87 } },
    .{ .symbol = "Pt", .covalent = 1.36, .vdw = 1.75, .color = .{ 0xd0, 0xd0, 0xe0 } },
    .{ .symbol = "Au", .covalent = 1.36, .vdw = 1.66, .color = .{ 0xff, 0xd1, 0x23 } },
    .{ .symbol = "Hg", .covalent = 1.32, .vdw = 1.55, .color = .{ 0xb8, 0xb8, 0xd0 } },
    .{ .symbol = "Tl", .covalent = 1.45, .vdw = 1.96, .color = .{ 0xa6, 0x54, 0x4d } },
    .{ .symbol = "Pb", .covalent = 1.46, .vdw = 2.02, .color = .{ 0x57, 0x59, 0x61 } },
    .{ .symbol = "Bi", .covalent = 1.48, .vdw = 2.07, .color = .{ 0x9e, 0x4f, 0xb5 } },
    .{ .symbol = "Po", .covalent = 1.40, .vdw = 1.97, .color = .{ 0xab, 0x5c, 0x00 } },
    .{ .symbol = "At", .covalent = 1.50, .vdw = 2.02, .color = .{ 0x75, 0x4f, 0x45 } },
    .{ .symbol = "Rn", .covalent = 1.50, .vdw = 2.20, .color = .{ 0x42, 0x82, 0x96 } },
    .{ .symbol = "Fr", .covalent = 2.60, .vdw = 3.48, .color = .{ 0x42, 0x00, 0x66 } },
    .{ .symbol = "Ra", .covalent = 2.21, .vdw = 2.83, .color = .{ 0x00, 0x7d, 0x00 } },
    .{ .symbol = "Ac", .covalent = 2.15, .vdw = 2.00, .color = .{ 0x70, 0xab, 0xfa } },
    .{ .symbol = "Th", .covalent = 2.06, .vdw = 2.00, .color = .{ 0x00, 0xba, 0xff } },
    .{ .symbol = "Pa", .covalent = 2.00, .vdw = 2.00, .color = .{ 0x00, 0xa1, 0xff } },
    .{ .symbol = "U", .covalent = 1.96, .vdw = 1.86, .color = .{ 0x00, 0x8f, 0xff } },
    .{ .symbol = "Np", .covalent = 1.90, .vdw = 2.00, .color = .{ 0x00, 0x80, 0xff } },
    .{ .symbol = "Pu", .covalent = 1.87, .vdw = 2.00, .color = .{ 0x00, 0x6b, 0xff } },
    .{ .symbol = "Am", .covalent = 1.80, .vdw = 2.00, .color = .{ 0x54, 0x5c, 0xf2 } },
    .{ .symbol = "Cm", .covalent = 1.69, .vdw = 2.00, .color = .{ 0x78, 0x5c, 0xe3 } },
};

comptime {
    std.debug.assert(table.len == max_element + 1);
}

pub fn info(z: u8) *const Info {
    return &table[if (z <= max_element) z else 0];
}

pub fn covalentRadius(z: u8) f32 {
    return info(z).covalent;
}

pub fn vdwRadius(z: u8) f32 {
    return info(z).vdw;
}

pub fn isMetal(z: u8) bool {
    return switch (z) {
        3, 4, 11, 12, 13, 19...31, 37...50, 55...84, 87...96 => true,
        else => false,
    };
}

/// Atomic number for a symbol like "C", "FE", "Fe", "ca" (case-insensitive). 0 if unknown.
pub fn fromSymbol(sym: []const u8) u8 {
    const s = std.mem.trim(u8, sym, " \t");
    if (s.len == 0 or s.len > 2) return 0;
    var i: u8 = 1;
    while (i <= max_element) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(table[i].symbol, s)) return i;
    }
    return 0;
}

/// Guess the element from a PDB atom name when no element column is present.
/// `standard_residue` means amino acid / nucleotide, where the first letter is the element
/// (CA = carbon alpha, not calcium).
pub fn guessFromAtomName(name: []const u8, standard_residue: bool) u8 {
    const n = std.mem.trim(u8, name, " ");
    if (n.len == 0) return 0;
    // Skip leading digits (e.g. "1HB").
    var start: usize = 0;
    while (start < n.len and std.ascii.isDigit(n[start])) start += 1;
    if (start >= n.len) return 0;
    const rest = n[start..];
    if (standard_residue) return fromSymbol(rest[0..1]);
    if (rest.len >= 2 and std.ascii.isAlphabetic(rest[1])) {
        const two = fromSymbol(rest[0..2]);
        if (two != 0 and two != 1) return two;
    }
    return fromSymbol(rest[0..1]);
}

test "symbol lookup" {
    try std.testing.expectEqual(@as(u8, 6), fromSymbol("C"));
    try std.testing.expectEqual(@as(u8, 26), fromSymbol("FE"));
    try std.testing.expectEqual(@as(u8, 26), fromSymbol("Fe"));
    try std.testing.expectEqual(@as(u8, 20), fromSymbol(" CA"));
    try std.testing.expectEqual(@as(u8, 0), fromSymbol("Xx"));
    try std.testing.expectEqualStrings("Zn", info(30).symbol);
}

test "guess from atom name" {
    try std.testing.expectEqual(@as(u8, 6), guessFromAtomName(" CA ", true));
    try std.testing.expectEqual(@as(u8, 20), guessFromAtomName("CA", false));
    try std.testing.expectEqual(@as(u8, 1), guessFromAtomName("1HB", true));
    try std.testing.expectEqual(@as(u8, 26), guessFromAtomName("FE", false));
    try std.testing.expectEqual(@as(u8, 8), guessFromAtomName("OXT", true));
    try std.testing.expectEqual(@as(u8, 7), guessFromAtomName("NZ", true));
}
