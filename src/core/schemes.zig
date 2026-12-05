//! Color schemes applied to a set of atoms (docs/SPEC.md §7 配色スキーム).
//! Pure functions over the structure's SoA arrays; the command layer calls them.
const std = @import("std");
const structure = @import("structure.zig");
const Structure = structure.Structure;
const elements = @import("elements.zig");

pub const Scheme = enum {
    bychain,
    byelement,
    byhetero,
    bfactor,
    rainbow,
    hydrophobic,
    electrostatic,
    plddt,

    pub fn describe(s: Scheme) []const u8 {
        return switch (s) {
            .bychain => "one color per chain from the chain palette",
            .byelement => "element colors (Jmol)",
            .byhetero => "element colors for non-carbon atoms; carbons keep their color",
            .bfactor => "blue → white → red by B-factor (AlphaFold models whose name starts with AF- use plddt)",
            .rainbow => "blue → red along each chain",
            .hydrophobic => "Kyte-Doolittle hydrophobicity: blue (hydrophilic) → white → orange",
            .electrostatic => "residue charge: red (−) → white → blue (+); simple approximation",
            .plddt => "AlphaFold confidence bands: > 90 blue, 70–90 cyan, 50–70 yellow, < 50 orange",
        };
    }
};

pub const scheme_names: [std.meta.fieldNames(Scheme).len][]const u8 = blk: {
    var out: [std.meta.fieldNames(Scheme).len][]const u8 = undefined;
    for (std.meta.fieldNames(Scheme), 0..) |f, i| out[i] = f;
    break :blk out;
};

/// Chain palette (first two are the mock's chain A/B colors). The theme (ui/theme_file.zig,
/// structure.chains) replaces it at startup; `chain_palette` / `chain_count` hold the live set.
pub const default_chain_palette = [_][3]u8{
    .{ 0xf0, 0x8a, 0x7e }, .{ 0x7b, 0x74, 0xf0 }, .{ 0x5f, 0xc8, 0x8f }, .{ 0xf0, 0xc0, 0x5a }, .{ 0x66, 0xc2, 0xe8 },
    .{ 0xe0, 0x87, 0xd6 }, .{ 0xb8, 0xd4, 0x5a }, .{ 0xf0, 0xa0, 0x66 }, .{ 0x8c, 0xa0, 0xf0 }, .{ 0x5a, 0xd4, 0xc0 },
};
pub const max_chain_colors = 16;
pub var chain_palette: [max_chain_colors][3]u8 = padPalette(&default_chain_palette);

/// A palette padded to the maximum length (unused slots are black).
pub fn padPalette(src: []const [3]u8) [max_chain_colors][3]u8 {
    var out: [max_chain_colors][3]u8 = @splat(.{ 0, 0, 0 });
    for (src, 0..) |c, i| out[i] = c;
    return out;
}
pub var chain_count: u8 = default_chain_palette.len;
/// Gradient schemes (low, middle, high) and the pLDDT bands (> 90, > 70, > 50, rest); theme values too.
pub const default_bfactor_ramp = [3][3]u8{ .{ 0x1e, 0x4f, 0xd8 }, .{ 0xff, 0xff, 0xff }, .{ 0xe5, 0x2b, 0x2b } };
pub const default_hydrophobic_ramp = [3][3]u8{ .{ 0x1e, 0x90, 0xff }, .{ 0xff, 0xff, 0xff }, .{ 0xff, 0x8c, 0x00 } };
pub const default_electrostatic_ramp = [3][3]u8{ .{ 0xe5, 0x48, 0x4d }, .{ 0xff, 0xff, 0xff }, .{ 0x3b, 0x6f, 0xe0 } };
pub const default_plddt_bands = [4][3]u8{ .{ 0x00, 0x53, 0xd6 }, .{ 0x65, 0xcb, 0xf3 }, .{ 0xff, 0xdb, 0x13 }, .{ 0xff, 0x7d, 0x45 } };
pub var bfactor_ramp = default_bfactor_ramp;
pub var hydrophobic_ramp = default_hydrophobic_ramp;
pub var electrostatic_ramp = default_electrostatic_ramp;
pub var plddt_bands = default_plddt_bands;
/// Okabe & Ito (2008): distinguishable under the common color vision deficiencies.
pub const okabe_ito_palette = [_][3]u8{
    .{ 0xe6, 0x9f, 0x00 }, .{ 0x56, 0xb4, 0xe9 }, .{ 0x00, 0x9e, 0x73 }, .{ 0xf0, 0xe4, 0x42 },
    .{ 0x00, 0x72, 0xb2 }, .{ 0xd5, 0x5e, 0x00 }, .{ 0xcc, 0x79, 0xa7 }, .{ 0x99, 0x99, 0x99 },
};
/// Paul Tol's "bright" qualitative scheme (also color-blind safe).
pub const tol_palette = [_][3]u8{
    .{ 0x44, 0x77, 0xaa }, .{ 0xee, 0x66, 0x77 }, .{ 0x22, 0x88, 0x33 }, .{ 0xcc, 0xbb, 0x44 },
    .{ 0x66, 0xcc, 0xee }, .{ 0xaa, 0x33, 0x77 }, .{ 0xbb, 0xbb, 0xbb },
};

pub const Palette = enum { default, okabe_ito, tol };
/// Chosen by `setting render.palette` (app.applySettings); used by `color bychain` and the
/// sequence panel's chain swatches.
pub var palette: Palette = .default;

pub fn chainColor(chain_index: usize) [3]u8 {
    return switch (palette) {
        .default => chain_palette[chain_index % @max(@as(usize, chain_count), 1)],
        .okabe_ito => okabe_ito_palette[chain_index % okabe_ito_palette.len],
        .tol => tol_palette[chain_index % tol_palette.len],
    };
}

/// What a legend for a gradient scheme shows: the value range (or 0..1 for rainbow).
pub const LegendInfo = struct {
    scheme: Scheme,
    lo: f32,
    hi: f32,

    pub fn title(self: LegendInfo) []const u8 {
        return switch (self.scheme) {
            .bfactor => "B-factor",
            .plddt => "pLDDT",
            .rainbow => "N to C",
            .hydrophobic => "hydrophobicity",
            .electrostatic => "charge",
            else => "",
        };
    }
};

/// Color of a gradient scheme at `t` in [0, 1] (low → high), null for discrete schemes.
pub fn legendColor(scheme: Scheme, t: f32) ?[3]u8 {
    return switch (scheme) {
        .bfactor => ramp3(bfactor_ramp[0], bfactor_ramp[1], bfactor_ramp[2], t),
        .plddt => plddtColor(t * 100),
        .rainbow => rainbow(t),
        .hydrophobic => ramp3(hydrophobic_ramp[0], hydrophobic_ramp[1], hydrophobic_ramp[2], t),
        .electrostatic => ramp3(electrostatic_ramp[0], electrostatic_ramp[1], electrostatic_ramp[2], t),
        else => null,
    };
}

/// Apply `scheme` to the atom colors of the atoms set in `mask` (null = all atoms). Gradient
/// schemes return what a legend should show.
pub fn apply(s: *Structure, mask: ?*const std.DynamicBitSetUnmanaged, scheme: Scheme) ?LegendInfo {
    return applyTo(s, s.atom_color, mask, scheme);
}

/// `apply` into one color layer's array (`colors` has one entry per atom; the alpha of each
/// entry is kept).
pub fn applyTo(s: *Structure, colors: [][4]u8, mask: ?*const std.DynamicBitSetUnmanaged, scheme: Scheme) ?LegendInfo {
    switch (scheme) {
        .bychain => forEach(s, colors, mask, struct {
            fn f(st: *Structure, _: [][4]u8, i: usize) [3]u8 {
                return chainColor(st.residueOfAtom(i).chain);
            }
        }.f),
        .byelement => forEach(s, colors, mask, struct {
            fn f(st: *Structure, _: [][4]u8, i: usize) [3]u8 {
                return elements.info(st.atom_element[i]).color;
            }
        }.f),
        .byhetero => forEach(s, colors, mask, struct {
            fn f(st: *Structure, cols: [][4]u8, i: usize) [3]u8 {
                const z = st.atom_element[i];
                if (z == 6) return .{ cols[i][0], cols[i][1], cols[i][2] };
                return elements.info(z).color;
            }
        }.f),
        .bfactor => {
            if (isAlphaFoldModel(s)) {
                applyPlddt(s, colors, mask);
                return .{ .scheme = .plddt, .lo = 0, .hi = 100 };
            }
            const range = applyBfactor(s, colors, mask);
            return .{ .scheme = .bfactor, .lo = range[0], .hi = range[1] };
        },
        .plddt => {
            applyPlddt(s, colors, mask);
            return .{ .scheme = .plddt, .lo = 0, .hi = 100 };
        },
        .rainbow => {
            applyRainbow(s, colors, mask);
            return .{ .scheme = .rainbow, .lo = 0, .hi = 1 };
        },
        .hydrophobic => forEach(s, colors, mask, struct {
            fn f(st: *Structure, _: [][4]u8, i: usize) [3]u8 {
                const kd = kyteDoolittle(st.residueOfAtom(i).compId()) orelse return .{ 0xc0, 0xc0, 0xc0 };
                // -4.5 (hydrophilic) → blue, 0 → white, +4.5 → orange
                return ramp3(hydrophobic_ramp[0], hydrophobic_ramp[1], hydrophobic_ramp[2], (kd + 4.5) / 9.0);
            }
        }.f),
        .electrostatic => forEach(s, colors, mask, struct {
            fn f(st: *Structure, _: [][4]u8, i: usize) [3]u8 {
                const q = residueCharge(st.residueOfAtom(i).compId());
                return ramp3(electrostatic_ramp[0], electrostatic_ramp[1], electrostatic_ramp[2], (q + 1) / 2);
            }
        }.f),
    }
    return switch (scheme) {
        .hydrophobic => .{ .scheme = .hydrophobic, .lo = -4.5, .hi = 4.5 },
        .electrostatic => .{ .scheme = .electrostatic, .lo = -1, .hi = 1 },
        else => null,
    };
}

/// Set a single color on the masked atoms of the atom colors.
pub fn fill(s: *Structure, mask: ?*const std.DynamicBitSetUnmanaged, rgb: [3]u8) void {
    fillTo(s.atom_color, mask, rgb);
}

/// `fill` into one color layer's array (alpha kept).
pub fn fillTo(colors: [][4]u8, mask: ?*const std.DynamicBitSetUnmanaged, rgb: [3]u8) void {
    if (mask) |m| {
        var it = m.iterator(.{});
        while (it.next()) |i| colors[i] = .{ rgb[0], rgb[1], rgb[2], colors[i][3] };
    } else {
        for (colors) |*c| c.* = .{ rgb[0], rgb[1], rgb[2], c[3] };
    }
}

fn forEach(s: *Structure, colors: [][4]u8, mask: ?*const std.DynamicBitSetUnmanaged, comptime f: fn (*Structure, [][4]u8, usize) [3]u8) void {
    if (mask) |m| {
        var it = m.iterator(.{});
        while (it.next()) |i| {
            const c = f(s, colors, i);
            colors[i] = .{ c[0], c[1], c[2], colors[i][3] };
        }
    } else {
        for (0..s.atomCount()) |i| {
            const c = f(s, colors, i);
            colors[i] = .{ c[0], c[1], c[2], colors[i][3] };
        }
    }
}

fn inMask(mask: ?*const std.DynamicBitSetUnmanaged, i: usize) bool {
    return if (mask) |m| m.isSet(i) else true;
}

fn applyBfactor(s: *Structure, colors: [][4]u8, mask: ?*const std.DynamicBitSetUnmanaged) [2]f32 {
    var lo: f32 = std.math.inf(f32);
    var hi: f32 = -std.math.inf(f32);
    for (0..s.atomCount()) |i| {
        if (!inMask(mask, i)) continue;
        lo = @min(lo, @as(f32, @floatCast(s.atom_bfactor[i])));
        hi = @max(hi, @as(f32, @floatCast(s.atom_bfactor[i])));
    }
    if (!(hi > lo)) {
        lo = 0;
        hi = 1;
    }
    for (0..s.atomCount()) |i| {
        if (!inMask(mask, i)) continue;
        const t = (@as(f32, @floatCast(s.atom_bfactor[i])) - lo) / (hi - lo);
        const c = ramp3(bfactor_ramp[0], bfactor_ramp[1], bfactor_ramp[2], t);
        colors[i] = .{ c[0], c[1], c[2], colors[i][3] };
    }
    return .{ lo, hi };
}

/// AlphaFold database files are named AF-<UniProt>-F1-model_vN; their B-factor column is pLDDT.
pub fn isAlphaFoldModel(s: *const Structure) bool {
    return std.ascii.startsWithIgnoreCase(s.name, "af-");
}

pub fn plddtColor(v: f32) [3]u8 {
    if (v > 90) return plddt_bands[0];
    if (v > 70) return plddt_bands[1];
    if (v > 50) return plddt_bands[2];
    return plddt_bands[3];
}

fn applyPlddt(s: *Structure, colors: [][4]u8, mask: ?*const std.DynamicBitSetUnmanaged) void {
    for (0..s.atomCount()) |i| {
        if (!inMask(mask, i)) continue;
        const c = plddtColor(@floatCast(s.atom_bfactor[i]));
        colors[i] = .{ c[0], c[1], c[2], colors[i][3] };
    }
}

fn applyRainbow(s: *Structure, colors: [][4]u8, mask: ?*const std.DynamicBitSetUnmanaged) void {
    for (s.chains) |ch| {
        if (ch.residue_count == 0) continue;
        // count polymer residues in the chain so ligands/waters do not stretch the ramp
        var n_poly: usize = 0;
        for (s.residues[ch.residue_start .. ch.residue_start + ch.residue_count]) |r| {
            if (r.is_standard) n_poly += 1;
        }
        var k: usize = 0;
        for (s.residues[ch.residue_start .. ch.residue_start + ch.residue_count]) |r| {
            const t: f32 = if (n_poly > 1 and r.is_standard) @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(n_poly - 1)) else 0.5;
            if (r.is_standard) k += 1;
            const c = rainbow(t);
            for (r.atom_start..r.atom_start + r.atom_count) |i| {
                if (!inMask(mask, i)) continue;
                colors[i] = .{ c[0], c[1], c[2], colors[i][3] };
            }
        }
    }
}

/// Blue → cyan → green → yellow → red.
pub fn rainbow(t_in: f32) [3]u8 {
    const t = std.math.clamp(t_in, 0, 1);
    const h = (1 - t) * 240.0; // hue degrees
    return hsv(h, 0.85, 0.95);
}

pub fn hsv(h_deg: f32, sat: f32, val: f32) [3]u8 {
    const h = @mod(h_deg, 360.0) / 60.0;
    const i: u32 = @intFromFloat(@floor(h));
    const f = h - @floor(h);
    const p = val * (1 - sat);
    const q = val * (1 - sat * f);
    const t = val * (1 - sat * (1 - f));
    const rgb: [3]f32 = switch (i % 6) {
        0 => .{ val, t, p },
        1 => .{ q, val, p },
        2 => .{ p, val, t },
        3 => .{ p, q, val },
        4 => .{ t, p, val },
        else => .{ val, p, q },
    };
    return .{ toByte(rgb[0]), toByte(rgb[1]), toByte(rgb[2]) };
}

fn toByte(v: f32) u8 {
    return @intFromFloat(std.math.clamp(v, 0, 1) * 255.0 + 0.5);
}

fn lerp(a: [3]u8, b: [3]u8, t: f32) [3]u8 {
    var out: [3]u8 = undefined;
    for (0..3) |k| out[k] = @intFromFloat(@as(f32, @floatFromInt(a[k])) * (1 - t) + @as(f32, @floatFromInt(b[k])) * t + 0.5);
    return out;
}

/// Three-stop ramp (t in 0..1; mid at 0.5).
pub fn ramp3(a: [3]u8, mid: [3]u8, b: [3]u8, t_in: f32) [3]u8 {
    const t = std.math.clamp(t_in, 0, 1);
    return if (t < 0.5) lerp(a, mid, t * 2) else lerp(mid, b, (t - 0.5) * 2);
}

/// Kyte-Doolittle hydropathy index.
pub fn kyteDoolittle(res: []const u8) ?f32 {
    const table = [_]struct { n: []const u8, v: f32 }{
        .{ .n = "ILE", .v = 4.5 },  .{ .n = "VAL", .v = 4.2 },  .{ .n = "LEU", .v = 3.8 },  .{ .n = "PHE", .v = 2.8 },  .{ .n = "CYS", .v = 2.5 },
        .{ .n = "MET", .v = 1.9 },  .{ .n = "ALA", .v = 1.8 },  .{ .n = "GLY", .v = -0.4 }, .{ .n = "THR", .v = -0.7 }, .{ .n = "SER", .v = -0.8 },
        .{ .n = "TRP", .v = -0.9 }, .{ .n = "TYR", .v = -1.3 }, .{ .n = "PRO", .v = -1.6 }, .{ .n = "HIS", .v = -3.2 }, .{ .n = "GLU", .v = -3.5 },
        .{ .n = "GLN", .v = -3.5 }, .{ .n = "ASP", .v = -3.5 }, .{ .n = "ASN", .v = -3.5 }, .{ .n = "LYS", .v = -3.9 }, .{ .n = "ARG", .v = -4.5 },
        .{ .n = "MSE", .v = 1.9 },
    };
    for (table) |e| if (std.mem.eql(u8, e.n, res)) return e.v;
    return null;
}

/// Formal side-chain charge at pH 7 (HIS counted as +0.5).
pub fn residueCharge(res: []const u8) f32 {
    if (std.mem.eql(u8, res, "ARG") or std.mem.eql(u8, res, "LYS")) return 1;
    if (std.mem.eql(u8, res, "ASP") or std.mem.eql(u8, res, "GLU")) return -1;
    if (std.mem.eql(u8, res, "HIS")) return 0.5;
    return 0;
}

test "ramps and hsv" {
    try std.testing.expectEqual([3]u8{ 255, 0, 0 }, hsv(0, 1, 1));
    try std.testing.expectEqual([3]u8{ 0, 255, 0 }, hsv(120, 1, 1));
    try std.testing.expectEqual([3]u8{ 0, 0, 255 }, hsv(240, 1, 1));
    try std.testing.expect(rainbow(0)[2] > rainbow(0)[0] and rainbow(1)[0] > rainbow(1)[2]);
    try std.testing.expectEqual([3]u8{ 0xff, 0xff, 0xff }, ramp3(.{ 0, 0, 0 }, .{ 0xff, 0xff, 0xff }, .{ 0, 0, 0 }, 0.5));
    try std.testing.expectEqual(@as(f32, 4.5), kyteDoolittle("ILE").?);
    try std.testing.expectEqual([3]u8{ 0x00, 0x53, 0xd6 }, plddtColor(95));
    try std.testing.expectEqual([3]u8{ 0xff, 0x7d, 0x45 }, plddtColor(20));
    try std.testing.expect(kyteDoolittle("HOH") == null);
}

test "schemes on a two-chain structure" {
    var s = Structure.init(std.testing.allocator);
    defer s.deinit();
    try s.allocAtoms(3, 1);
    var b = structure.Builder.init(std.testing.allocator, &s);
    defer b.deinit();
    try b.addAtom(.{ .name = "CA", .element = 6, .serial = 1, .chain = "A", .res_name = "ARG", .res_seq = 1, .ins_code = 0, .x = 0, .y = 0, .z = 0, .occupancy = 1, .bfactor = 10, .hetero = false });
    try b.addAtom(.{ .name = "N", .element = 7, .serial = 2, .chain = "A", .res_name = "ARG", .res_seq = 1, .ins_code = 0, .x = 1, .y = 0, .z = 0, .occupancy = 1, .bfactor = 20, .hetero = false });
    try b.addAtom(.{ .name = "CA", .element = 6, .serial = 3, .chain = "B", .res_name = "ASP", .res_seq = 1, .ins_code = 0, .x = 2, .y = 0, .z = 0, .occupancy = 1, .bfactor = 30, .hetero = false });
    try b.finish();
    _ = apply(&s, null, .bychain);
    try std.testing.expectEqual(chain_palette[0], .{ s.atom_color[1][0], s.atom_color[1][1], s.atom_color[1][2] });
    try std.testing.expectEqual(chain_palette[1], .{ s.atom_color[2][0], s.atom_color[2][1], s.atom_color[2][2] });
    _ = apply(&s, null, .byhetero);
    try std.testing.expectEqual(chain_palette[0][0], s.atom_color[0][0]); // carbon keeps chain color
    try std.testing.expectEqual(@as(u8, 0x30), s.atom_color[1][0]); // nitrogen → element color
    _ = apply(&s, null, .bfactor);
    try std.testing.expectEqual(@as(u8, 0x1e), s.atom_color[0][0]); // min → blue
    try std.testing.expectEqual(@as(u8, 0xe5), s.atom_color[2][0]); // max → red
    _ = apply(&s, null, .electrostatic);
    try std.testing.expectEqual(@as(u8, 0x3b), s.atom_color[0][0]); // ARG → blue
    try std.testing.expectEqual(@as(u8, 0xe5), s.atom_color[2][0]); // ASP → red
    var mask = try std.DynamicBitSetUnmanaged.initEmpty(std.testing.allocator, 3);
    defer mask.deinit(std.testing.allocator);
    mask.set(2);
    fill(&s, &mask, .{ 1, 2, 3 });
    try std.testing.expectEqual([4]u8{ 1, 2, 3, 255 }, s.atom_color[2]);
    try std.testing.expectEqual(@as(u8, 0x3b), s.atom_color[0][0]);
}

test "legend info and palettes" {
    const gpa = std.testing.allocator;
    var s = Structure.init(gpa);
    defer s.deinit();
    try @import("../io/pdb.zig").parse(gpa, &s, @import("fixtures").crn_pdb);
    const info = apply(&s, null, .bfactor).?;
    try std.testing.expectEqual(Scheme.bfactor, info.scheme);
    try std.testing.expect(info.hi > info.lo);
    try std.testing.expect(apply(&s, null, .bychain) == null);
    try std.testing.expectEqualStrings("N to C", apply(&s, null, .rainbow).?.title());
    try std.testing.expect(legendColor(.rainbow, 0) != null);
    try std.testing.expect(legendColor(.byelement, 0.5) == null);
    const before = chainColor(0);
    palette = .okabe_ito;
    defer palette = .default;
    try std.testing.expect(!std.mem.eql(u8, &before, &chainColor(0)));
    try std.testing.expectEqual(okabe_ito_palette[1], chainColor(1 + okabe_ito_palette.len));
}
