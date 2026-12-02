//! Per-atom geometry lists derived from the representation mask: which atoms get a
//! sphere (and its radius), which bonds a stick, which a line, and the selection's
//! highlight lines. No GPU here: `mol_renderer` uploads these, `io/html_export`
//! writes them into a page.
const std = @import("std");
const structure = @import("../core/structure.zig");
const Structure = structure.Structure;
const elements = @import("../core/elements.zig");

pub const Style = struct {
    stick_radius: f32 = 0.2,
    ball_scale: f32 = 0.3, // ball radius = ball_scale * vdW
    line_width_px: f32 = 1.5,
    ambient: f32 = 0.12, // fraction of linear light (see app.applyLighting)
    specular: f32 = 0.15,

    /// The light's direction in view space (toward the light).
    pub const light_dir = [3]f32{ 0.35, 0.45, 0.82 };
};

pub const AtomGeometry = struct {
    /// Atom index per sphere instance.
    sphere_atoms: std.ArrayList(u32) = .empty,
    /// Atom pairs per stick instance.
    bond_atoms: std.ArrayList(u32) = .empty,
    /// Atom pairs per line bond.
    line_atoms: std.ArrayList(u32) = .empty,
    /// Sphere radius per atom (0 = no sphere).
    radii: []f32 = &.{},

    pub fn deinit(g: *AtomGeometry, gpa: std.mem.Allocator) void {
        g.sphere_atoms.deinit(gpa);
        g.bond_atoms.deinit(gpa);
        g.line_atoms.deinit(gpa);
        gpa.free(g.radii);
        g.* = .{};
    }
};

/// Instance lists and radii from the per-atom representation mask.
pub fn build(gpa: std.mem.Allocator, s: *const Structure, style: Style) !AtomGeometry {
    var g: AtomGeometry = .{};
    errdefer g.deinit(gpa);
    const n = s.atomCount();
    g.radii = try gpa.alloc(f32, n);
    const bonded = try gpa.alloc(bool, n);
    defer gpa.free(bonded);
    @memset(bonded, false);
    const line_bonded = try gpa.alloc(bool, n);
    defer gpa.free(line_bonded);
    @memset(line_bonded, false);

    for (s.bonds) |b| {
        const ra = s.atom_repr[b.a];
        const rb = s.atom_repr[b.b];
        if ((ra.sticks or ra.ballstick) and (rb.sticks or rb.ballstick)) {
            try g.bond_atoms.appendSlice(gpa, &.{ b.a, b.b });
            bonded[b.a] = true;
            bonded[b.b] = true;
        }
        if (ra.lines and rb.lines) {
            try g.line_atoms.appendSlice(gpa, &.{ b.a, b.b });
            line_bonded[b.a] = true;
            line_bonded[b.b] = true;
        }
    }
    for (0..n) |i| {
        const r = s.atom_repr[i];
        const vdw = elements.vdwRadius(s.atom_element[i]);
        var radius: f32 = 0;
        if (r.spheres) {
            radius = vdw;
        } else if (r.ballstick) {
            radius = vdw * style.ball_scale;
        } else if (r.sticks) {
            radius = if (bonded[i]) style.stick_radius else style.stick_radius * 1.5;
        } else if (r.lines and !bonded[i] and !line_bonded[i] and s.atom_element[i] != 1) {
            // lines draw no atom balls; only an atom with no bond at all (ion, water oxygen)
            // gets a tiny one so it stays visible
            radius = 0.15;
        }
        g.radii[i] = radius;
        if (radius > 0) try g.sphere_atoms.append(gpa, @intCast(i));
    }
    return g;
}

/// Lines for the selected atoms that are not drawn as atoms (hidden or cartoon-only): the
/// bonds touching a selected atom that no stick, line or sphere already shows. Atom pairs.
pub fn selectionLines(gpa: std.mem.Allocator, s: *const Structure) !std.ArrayList(u32) {
    var list: std.ArrayList(u32) = .empty;
    errdefer list.deinit(gpa);
    if (s.selected.count() == 0) return list;
    for (s.bonds) |b| {
        if (!s.selected.isSet(b.a) and !s.selected.isSet(b.b)) continue;
        const ra = s.atom_repr[b.a];
        const rb = s.atom_repr[b.b];
        const drawn = ((ra.sticks or ra.ballstick) and (rb.sticks or rb.ballstick)) or (ra.lines and rb.lines) or (ra.spheres and rb.spheres);
        if (!drawn) try list.appendSlice(gpa, &.{ b.a, b.b });
    }
    return list;
}
