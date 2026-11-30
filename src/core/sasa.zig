//! Solvent accessible surface area through the zsasa library
//! (https://github.com/N283T/zsasa, MIT): Shrake–Rupley with ProtOr radii, the
//! same setup as the zsasa CLI's default. Every atom of the structure occludes;
//! the caller sums the atoms it cares about.
const std = @import("std");
const zsasa = @import("zsasa");
const structure = @import("structure.zig");
const Structure = structure.Structure;
const elements = @import("elements.zig");

pub const repo_url = "https://github.com/N283T/zsasa";

pub const Options = struct {
    /// Test points per atom (zsasa default 100).
    n_points: u32 = 100,
    /// Water probe radius in Å.
    probe_radius: f64 = 1.4,
};

/// Per-atom area (Å²) for every atom of `s` into `out` (len = atom count); returns the total.
pub fn perAtom(gpa: std.mem.Allocator, s: *const Structure, opts: Options, out: []f32) !f64 {
    const n = s.atomCount();
    if (n == 0 or out.len != n) return error.InvalidInput;
    const x = try gpa.alloc(f64, n);
    defer gpa.free(x);
    const y = try gpa.alloc(f64, n);
    defer gpa.free(y);
    const z = try gpa.alloc(f64, n);
    defer gpa.free(z);
    const r = try gpa.alloc(f64, n);
    defer gpa.free(r);
    const res_names = try gpa.alloc(zsasa.types.FixedString5, n);
    defer gpa.free(res_names);
    const atom_names = try gpa.alloc(zsasa.types.FixedString4, n);
    defer gpa.free(atom_names);

    // ProtOr radii from the residue / atom names (zsasa's static table), element-based
    // fallbacks for anything the table does not know, vdW as the last resort
    var clf = zsasa.classifier_ccd.CcdClassifier.init(gpa);
    defer clf.deinit();
    for (0..n) |i| {
        const p = s.atomPos(i);
        x[i] = p[0];
        y[i] = p[1];
        z[i] = p[2];
        const rname = s.residueOfAtom(i).compId();
        const aname = s.atomName(i);
        res_names[i] = zsasa.types.FixedString5.fromSlice(rname);
        atom_names[i] = zsasa.types.FixedString4.fromSlice(aname);
        const el = s.atom_element[i];
        r[i] = if (clf.getProperties(rname, aname)) |props| props.radius else zsasa.classifier.guessFallbackRadius(.protor, if (el > 0) el else null, rname, aname) orelse elements.vdwRadius(el);
    }
    const input: zsasa.types.AtomInput = .{
        .x = x,
        .y = y,
        .z = z,
        .r = r,
        .residue = res_names,
        .atom_name = atom_names,
        .element = s.atom_element,
        .allocator = gpa,
    };
    var result = try zsasa.shrake_rupley.calculateSasaParallel(gpa, input, .{ .n_points = opts.n_points, .probe_radius = opts.probe_radius }, 0);
    defer result.deinit();
    for (out, result.atom_areas) |*o, a| o.* = @floatCast(a);
    return result.total_area;
}

test "crambin SASA through zsasa" {
    const fixtures = @import("fixtures");
    const loader = @import("../io/loader.zig");
    const gpa = std.testing.allocator;
    var timing: loader.Timing = .{};
    const s = try loader.parseText(gpa, std.testing.io, "1crn", .pdb, fixtures.crn_pdb, &timing);
    defer {
        s.deinit();
        gpa.destroy(s);
    }
    const per_atom = try gpa.alloc(f32, s.atomCount());
    defer gpa.free(per_atom);
    const total = try perAtom(gpa, s, .{}, per_atom);
    // crambin, heavy atoms, probe 1.4 Å: ≈ 2,900–3,300 Å² (FreeSASA ProtOr: 3,086)
    try std.testing.expect(total > 2700 and total < 3500);
    var sum: f64 = 0;
    for (per_atom) |a| sum += a;
    try std.testing.expect(@abs(sum - total) < 1.0);
}
