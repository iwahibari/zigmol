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

/// Chain palette (first two are the mock's chain A/B colors).
pub const chain_palette = [_][3]u8{
    .{ 0xf0, 0x8a, 0x7e }, .{ 0x7b, 0x74, 0xf0 }, .{ 0x5f, 0xc8, 0x8f }, .{ 0xf0, 0xc0, 0x5a }, .{ 0x66, 0xc2, 0xe8 },
    .{ 0xe0, 0x87, 0xd6 }, .{ 0xb8, 0xd4, 0x5a }, .{ 0xf0, 0xa0, 0x66 }, .{ 0x8c, 0xa0, 0xf0 }, .{ 0x5a, 0xd4, 0xc0 },
};

pub fn chainColor(chain_index: usize) [3]u8 {
    return chain_palette[chain_index % chain_palette.len];
}

/// Apply `scheme` to the atoms set in `mask` (null = all atoms).
pub fn apply(s: *Structure, mask: ?*const std.DynamicBitSetUnmanaged, scheme: Scheme) void {
    switch (scheme) {
        .bychain => forEach(s, mask, struct {
            fn f(st: *Structure, i: usize) [3]u8 {
                return chainColor(st.residueOfAtom(i).chain);
            }
        }.f),
        .byelement => forEach(s, mask, struct {
            fn f(st: *Structure, i: usize) [3]u8 {
                return elements.info(st.atom_element[i]).color;
            }
        }.f),
        .byhetero => forEach(s, mask, struct {
            fn f(st: *Structure, i: usize) [3]u8 {
                const z = st.atom_element[i];
                if (z == 6) return .{ st.atom_color[i][0], st.atom_color[i][1], st.atom_color[i][2] };
                return elements.info(z).color;
            }
        }.f),
        .bfactor => if (isAlphaFoldModel(s)) applyPlddt(s, mask) else applyBfactor(s, mask),
        .plddt => applyPlddt(s, mask),
        .rainbow => applyRainbow(s, mask),
        .hydrophobic => forEach(s, mask, struct {
            fn f(st: *Structure, i: usize) [3]u8 {
                const kd = kyteDoolittle(st.residueOfAtom(i).compId()) orelse return .{ 0xc0, 0xc0, 0xc0 };
                // -4.5 (hydrophilic) → blue, 0 → white, +4.5 → orange
                return ramp3(.{ 0x1e, 0x90, 0xff }, .{ 0xff, 0xff, 0xff }, .{ 0xff, 0x8c, 0x00 }, (kd + 4.5) / 9.0);
            }
        }.f),
        .electrostatic => forEach(s, mask, struct {
            fn f(st: *Structure, i: usize) [3]u8 {
                const q = residueCharge(st.residueOfAtom(i).compId());
                return ramp3(.{ 0xe5, 0x48, 0x4d }, .{ 0xff, 0xff, 0xff }, .{ 0x3b, 0x6f, 0xe0 }, (q + 1) / 2);
            }
        }.f),
    }
}

/// Set a single color on the masked atoms.
pub fn fill(s: *Structure, mask: ?*const std.DynamicBitSetUnmanaged, rgb: [3]u8) void {
    if (mask) |m| {
        var it = m.iterator(.{});
        while (it.next()) |i| s.atom_color[i] = .{ rgb[0], rgb[1], rgb[2], s.atom_color[i][3] };
    } else {
        for (s.atom_color) |*c| c.* = .{ rgb[0], rgb[1], rgb[2], c[3] };
    }
}

fn forEach(s: *Structure, mask: ?*const std.DynamicBitSetUnmanaged, comptime f: fn (*Structure, usize) [3]u8) void {
    if (mask) |m| {
        var it = m.iterator(.{});
        while (it.next()) |i| {
            const c = f(s, i);
            s.atom_color[i] = .{ c[0], c[1], c[2], s.atom_color[i][3] };
        }
    } else {
        for (0..s.atomCount()) |i| {
            const c = f(s, i);
            s.atom_color[i] = .{ c[0], c[1], c[2], s.atom_color[i][3] };
        }
    }
}

fn inMask(mask: ?*const std.DynamicBitSetUnmanaged, i: usize) bool {
    return if (mask) |m| m.isSet(i) else true;
}

fn applyBfactor(s: *Structure, mask: ?*const std.DynamicBitSetUnmanaged) void {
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
        const c = ramp3(.{ 0x1e, 0x4f, 0xd8 }, .{ 0xff, 0xff, 0xff }, .{ 0xe5, 0x2b, 0x2b }, t);
        s.atom_color[i] = .{ c[0], c[1], c[2], s.atom_color[i][3] };
    }
}

/// AlphaFold database files are named AF-<UniProt>-F1-model_vN; their B-factor column is pLDDT.
pub fn isAlphaFoldModel(s: *const Structure) bool {
    return std.ascii.startsWithIgnoreCase(s.name, "af-");
}

pub fn plddtColor(v: f32) [3]u8 {
    if (v > 90) return .{ 0x00, 0x53, 0xd6 };
    if (v > 70) return .{ 0x65, 0xcb, 0xf3 };
    if (v > 50) return .{ 0xff, 0xdb, 0x13 };
    return .{ 0xff, 0x7d, 0x45 };
}

fn applyPlddt(s: *Structure, mask: ?*const std.DynamicBitSetUnmanaged) void {
    for (0..s.atomCount()) |i| {
        if (!inMask(mask, i)) continue;
        const c = plddtColor(@floatCast(s.atom_bfactor[i]));
        s.atom_color[i] = .{ c[0], c[1], c[2], s.atom_color[i][3] };
    }
}

fn applyRainbow(s: *Structure, mask: ?*const std.DynamicBitSetUnmanaged) void {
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
                s.atom_color[i] = .{ c[0], c[1], c[2], s.atom_color[i][3] };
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
    apply(&s, null, .bychain);
    try std.testing.expectEqual(chain_palette[0], .{ s.atom_color[1][0], s.atom_color[1][1], s.atom_color[1][2] });
    try std.testing.expectEqual(chain_palette[1], .{ s.atom_color[2][0], s.atom_color[2][1], s.atom_color[2][2] });
    apply(&s, null, .byhetero);
    try std.testing.expectEqual(chain_palette[0][0], s.atom_color[0][0]); // carbon keeps chain color
    try std.testing.expectEqual(@as(u8, 0x30), s.atom_color[1][0]); // nitrogen → element color
    apply(&s, null, .bfactor);
    try std.testing.expectEqual(@as(u8, 0x1e), s.atom_color[0][0]); // min → blue
    try std.testing.expectEqual(@as(u8, 0xe5), s.atom_color[2][0]); // max → red
    apply(&s, null, .electrostatic);
    try std.testing.expectEqual(@as(u8, 0x3b), s.atom_color[0][0]); // ARG → blue
    try std.testing.expectEqual(@as(u8, 0xe5), s.atom_color[2][0]); // ASP → red
    var mask = try std.DynamicBitSetUnmanaged.initEmpty(std.testing.allocator, 3);
    defer mask.deinit(std.testing.allocator);
    mask.set(2);
    fill(&s, &mask, .{ 1, 2, 3 });
    try std.testing.expectEqual([4]u8{ 1, 2, 3, 255 }, s.atom_color[2]);
    try std.testing.expectEqual(@as(u8, 0x3b), s.atom_color[0][0]);
}
