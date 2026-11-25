//! Structural analysis (docs/SPEC.md M6): distances and angles, hydrogen bonds,
//! residue contacts, Kabsch superposition and Shrake–Rupley SASA. Pure functions
//! over the SoA structure; the command layer turns results into scene state.
const std = @import("std");
const structure = @import("structure.zig");
const elements = @import("elements.zig");
const Structure = structure.Structure;
const Vec3 = @Vector(3, f32);

fn pos(s: *const Structure, i: usize) Vec3 {
    const p = s.atomPos(i);
    return .{ p[0], p[1], p[2] };
}

fn len(v: Vec3) f32 {
    return @sqrt(@reduce(.Add, v * v));
}

fn dot(a: Vec3, b: Vec3) f32 {
    return @reduce(.Add, a * b);
}

pub fn distance(a: Vec3, b: Vec3) f32 {
    return len(a - b);
}

/// Angle a-b-c in degrees.
pub fn angle(a: Vec3, b: Vec3, c: Vec3) f32 {
    const u = a - b;
    const v = c - b;
    const d = dot(u, v) / (@max(len(u), 1e-6) * @max(len(v), 1e-6));
    return std.math.radiansToDegrees(std.math.acos(std.math.clamp(d, -1.0, 1.0)));
}

/// Dihedral a-b-c-d in degrees (−180..180).
pub fn dihedral(a: Vec3, b: Vec3, c: Vec3, d: Vec3) f32 {
    const b1 = b - a;
    const b2 = c - b;
    const b3 = d - c;
    const n1 = cross(b1, b2);
    const n2 = cross(b2, b3);
    const x = dot(n1, n2);
    const y = dot(cross(n1, n2), b2 / @as(Vec3, @splat(@max(len(b2), 1e-6))));
    return std.math.radiansToDegrees(std.math.atan2(y, x));
}

fn cross(a: Vec3, b: Vec3) Vec3 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

// ---------------------------------------------------------------- spatial grid

/// Uniform hash grid over atom positions for neighbour queries.
pub const Grid = struct {
    cell: f32,
    min: Vec3,
    dims: [3]u32,
    /// For each cell, the start into `atoms` (CSR layout).
    starts: []u32,
    atoms: []u32,

    pub fn init(gpa: std.mem.Allocator, s: *const Structure, cell: f32, mask: ?*const std.DynamicBitSetUnmanaged) !Grid {
        const n = s.atomCount();
        var lo: Vec3 = @splat(std.math.inf(f32));
        var hi: Vec3 = @splat(-std.math.inf(f32));
        var count: usize = 0;
        for (0..n) |i| {
            if (mask) |m| if (!m.isSet(i)) continue;
            const p = pos(s, i);
            lo = @min(lo, p);
            hi = @max(hi, p);
            count += 1;
        }
        if (count == 0) {
            lo = .{ 0, 0, 0 };
            hi = .{ 0, 0, 0 };
        }
        const ext: [3]f32 = hi - lo;
        var dims: [3]u32 = undefined;
        for (0..3) |k| dims[k] = @max(1, @as(u32, @intFromFloat(@floor(ext[k] / cell))) + 1);
        const ncell: usize = @as(usize, dims[0]) * dims[1] * dims[2];
        const starts = try gpa.alloc(u32, ncell + 1);
        errdefer gpa.free(starts);
        @memset(starts, 0);
        var g: Grid = .{ .cell = cell, .min = lo, .dims = dims, .starts = starts, .atoms = &.{} };
        for (0..n) |i| {
            if (mask) |m| if (!m.isSet(i)) continue;
            starts[g.cellOf(pos(s, i)) + 1] += 1;
        }
        for (1..ncell + 1) |k| starts[k] += starts[k - 1];
        const atoms = try gpa.alloc(u32, count);
        errdefer gpa.free(atoms);
        const fill = try gpa.alloc(u32, ncell);
        defer gpa.free(fill);
        @memset(fill, 0);
        for (0..n) |i| {
            if (mask) |m| if (!m.isSet(i)) continue;
            const cidx = g.cellOf(pos(s, i));
            atoms[starts[cidx] + fill[cidx]] = @intCast(i);
            fill[cidx] += 1;
        }
        g.atoms = atoms;
        return g;
    }

    pub fn deinit(g: *Grid, gpa: std.mem.Allocator) void {
        gpa.free(g.starts);
        gpa.free(g.atoms);
    }

    fn cellCoord(g: *const Grid, p: Vec3) [3]i64 {
        var c: [3]i64 = undefined;
        const rel: [3]f32 = (p - g.min) / @as(Vec3, @splat(g.cell));
        for (0..3) |k| c[k] = std.math.clamp(@as(i64, @intFromFloat(@floor(rel[k]))), 0, @as(i64, g.dims[k]) - 1);
        return c;
    }

    fn cellOf(g: *const Grid, p: Vec3) usize {
        const c = g.cellCoord(p);
        return @intCast((c[2] * g.dims[1] + c[1]) * g.dims[0] + c[0]);
    }

    /// Call `f(ctx, atom)` for every atom in the 27 cells around `p`.
    pub fn forNeighbours(g: *const Grid, p: Vec3, ctx: anytype, comptime f: fn (@TypeOf(ctx), u32) void) void {
        const c = g.cellCoord(p);
        var dz: i64 = -1;
        while (dz <= 1) : (dz += 1) {
            const z = c[2] + dz;
            if (z < 0 or z >= g.dims[2]) continue;
            var dy: i64 = -1;
            while (dy <= 1) : (dy += 1) {
                const y = c[1] + dy;
                if (y < 0 or y >= g.dims[1]) continue;
                var dx: i64 = -1;
                while (dx <= 1) : (dx += 1) {
                    const x = c[0] + dx;
                    if (x < 0 or x >= g.dims[0]) continue;
                    const cidx: usize = @intCast((z * g.dims[1] + y) * g.dims[0] + x);
                    for (g.atoms[g.starts[cidx]..g.starts[cidx + 1]]) |a| f(ctx, a);
                }
            }
        }
    }
};

// ---------------------------------------------------------------- hydrogen bonds

pub const HBond = struct { donor: u32, acceptor: u32, dist: f32 };

/// Donor / acceptor roles by atom name for standard residues (hetero N/O play both).
fn hbRole(s: *const Structure, i: usize) struct { donor: bool, acceptor: bool } {
    const z = s.atom_element[i];
    if (z != 7 and z != 8) return .{ .donor = false, .acceptor = false };
    const r = s.residueOfAtom(i);
    if (!r.is_standard) return .{ .donor = true, .acceptor = true };
    const name = s.atomName(i);
    const res = r.compId();
    if (z == 7) {
        if (std.mem.eql(u8, name, "N")) return .{ .donor = !std.mem.eql(u8, res, "PRO"), .acceptor = false };
        if (std.mem.eql(u8, res, "HIS")) return .{ .donor = true, .acceptor = true };
        return .{ .donor = true, .acceptor = false }; // NE, NH1, NH2, NZ, ND2, NE2, NE1
    }
    // oxygen
    if (std.mem.eql(u8, name, "OG") or std.mem.eql(u8, name, "OG1") or std.mem.eql(u8, name, "OH")) return .{ .donor = true, .acceptor = true };
    return .{ .donor = false, .acceptor = true }; // O, OXT, OD1/2, OE1/2
}

fn isBackboneNO(s: *const Structure, i: usize) bool {
    const name = s.atomName(i);
    return std.mem.eql(u8, name, "N") or std.mem.eql(u8, name, "O") or std.mem.eql(u8, name, "OXT");
}

/// Geometric hydrogen bonds: donor…acceptor heavy-atom distance ≤ `cutoff` (Å),
/// roles from the atom names (any N/O for hetero groups), not bonded, not in the
/// same residue, backbone N–O of adjacent residues excluded, and when the donor
/// carries explicit hydrogens the D-H…A angle must be ≥ 120°.
/// `mask` limits the pairs (either end inside the set counts).
pub fn hbonds(gpa: std.mem.Allocator, s: *const Structure, mask: ?*const std.DynamicBitSetUnmanaged, cutoff: f32) ![]HBond {
    const n = s.atomCount();
    var grid = try Grid.init(gpa, s, @max(cutoff, 1.0), null);
    defer grid.deinit(gpa);
    // adjacency for bonded checks and explicit hydrogens
    const bond_start = try gpa.alloc(u32, n + 1);
    defer gpa.free(bond_start);
    @memset(bond_start, 0);
    for (s.bonds) |b| {
        bond_start[b.a + 1] += 1;
        bond_start[b.b + 1] += 1;
    }
    for (1..n + 1) |i| bond_start[i] += bond_start[i - 1];
    const adj = try gpa.alloc(u32, bond_start[n]);
    defer gpa.free(adj);
    const fill = try gpa.alloc(u32, n);
    defer gpa.free(fill);
    @memset(fill, 0);
    for (s.bonds) |b| {
        adj[bond_start[b.a] + fill[b.a]] = b.b;
        fill[b.a] += 1;
        adj[bond_start[b.b] + fill[b.b]] = b.a;
        fill[b.b] += 1;
    }
    var out: std.ArrayList(HBond) = .empty;
    errdefer out.deinit(gpa);
    const Ctx = struct {
        s: *const Structure,
        gpa: std.mem.Allocator,
        out: *std.ArrayList(HBond),
        donor: u32,
        dpos: Vec3,
        cutoff: f32,
        bond_start: []const u32,
        adj: []const u32,
        mask: ?*const std.DynamicBitSetUnmanaged,
        fn visit(c: @This(), a: u32) void {
            const s2 = c.s;
            if (a == c.donor) return;
            if (!hbRole(s2, a).acceptor) return;
            const ra = s2.atom_residue[a];
            const rd = s2.atom_residue[c.donor];
            if (ra == rd) return;
            if (c.mask) |m| if (!m.isSet(c.donor) and !m.isSet(a)) return;
            // backbone N and O of neighbouring residues are covalently close, not bonded
            if (isBackboneNO(s2, c.donor) and isBackboneNO(s2, a) and s2.residues[ra].chain == s2.residues[rd].chain and (ra + 1 == rd or rd + 1 == ra)) return;
            const apos = pos(s2, a);
            const d = distance(c.dpos, apos);
            if (d > c.cutoff or d < 2.4) return;
            for (c.adj[c.bond_start[c.donor]..c.bond_start[c.donor + 1]]) |nb| if (nb == a) return;
            // explicit hydrogens on the donor: require a reasonable D-H…A angle
            var has_h = false;
            var ok_angle = false;
            for (c.adj[c.bond_start[c.donor]..c.bond_start[c.donor + 1]]) |nb| if (s2.atom_element[nb] == 1) {
                has_h = true;
                if (angle(c.dpos, pos(s2, nb), apos) >= 120.0) ok_angle = true;
            };
            if (has_h and !ok_angle) return;
            // both ends can play both roles (e.g. two hydroxyls): keep one orientation
            if (!has_h and hbRole(s2, c.donor).acceptor and hbRole(s2, a).donor and a < c.donor) return;
            c.out.append(c.gpa, .{ .donor = c.donor, .acceptor = a, .dist = d }) catch {};
        }
    };
    for (0..n) |i| {
        if (!hbRole(s, i).donor) continue;
        const ctx: Ctx = .{ .s = s, .gpa = gpa, .out = &out, .donor = @intCast(i), .dpos = pos(s, i), .cutoff = cutoff, .bond_start = bond_start, .adj = adj, .mask = mask };
        grid.forNeighbours(ctx.dpos, ctx, Ctx.visit);
    }
    return out.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------- contacts

pub const Contact = struct { res_a: u32, res_b: u32, atom_a: u32, atom_b: u32, dist: f32 };

/// Residue pairs with any atom-atom distance ≤ `cutoff` where one residue is in
/// `mask` and the other is not (or any pair when `mask` is null), excluding
/// sequence neighbours. Reports the closest atom pair per residue pair, sorted by distance.
pub fn contacts(gpa: std.mem.Allocator, s: *const Structure, mask: ?*const std.DynamicBitSetUnmanaged, cutoff: f32) ![]Contact {
    var grid = try Grid.init(gpa, s, @max(cutoff, 1.0), null);
    defer grid.deinit(gpa);
    var map: std.AutoHashMapUnmanaged(u64, Contact) = .empty;
    defer map.deinit(gpa);
    const Ctx = struct {
        s: *const Structure,
        gpa: std.mem.Allocator,
        map: *std.AutoHashMapUnmanaged(u64, Contact),
        a: u32,
        apos: Vec3,
        cutoff: f32,
        mask: ?*const std.DynamicBitSetUnmanaged,
        fn visit(c: @This(), b: u32) void {
            if (b == c.a) return;
            const ra = c.s.atom_residue[c.a];
            const rb = c.s.atom_residue[b];
            if (ra == rb) return;
            // covalent neighbours along a chain are not "contacts"
            if (c.s.residues[ra].chain == c.s.residues[rb].chain and (ra + 1 == rb or rb + 1 == ra)) return;
            if (c.mask) |m| {
                if (m.isSet(c.a) == m.isSet(b)) return; // across the boundary of the set only
            } else if (rb < ra) return;
            const d = distance(c.apos, pos(c.s, b));
            if (d > c.cutoff) return;
            const key = (@as(u64, @min(ra, rb)) << 32) | @max(ra, rb);
            const gop = c.map.getOrPut(c.gpa, key) catch return;
            if (!gop.found_existing or gop.value_ptr.dist > d) {
                gop.value_ptr.* = .{ .res_a = ra, .res_b = rb, .atom_a = c.a, .atom_b = b, .dist = d };
            }
        }
    };
    for (0..s.atomCount()) |i| {
        if (mask) |m| if (!m.isSet(i)) continue;
        const ctx: Ctx = .{ .s = s, .gpa = gpa, .map = &map, .a = @intCast(i), .apos = pos(s, i), .cutoff = cutoff, .mask = mask };
        grid.forNeighbours(ctx.apos, ctx, Ctx.visit);
    }
    const out = try gpa.alloc(Contact, map.count());
    var it = map.valueIterator();
    var k: usize = 0;
    while (it.next()) |v| : (k += 1) out[k] = v.*;
    std.mem.sort(Contact, out, {}, struct {
        fn lt(_: void, x: Contact, y: Contact) bool {
            return x.dist < y.dist;
        }
    }.lt);
    return out;
}

// ---------------------------------------------------------------- superposition

pub const Superposition = struct {
    /// Row-major 3×3 rotation applied to the mobile coordinates (after centering).
    rot: [9]f32,
    centroid_mobile: Vec3,
    centroid_ref: Vec3,
    rmsd: f32,
    pairs: usize,

    pub fn apply(sp: *const Superposition, p: Vec3) Vec3 {
        const q = p - sp.centroid_mobile;
        const r = sp.rot;
        return Vec3{
            r[0] * q[0] + r[1] * q[1] + r[2] * q[2],
            r[3] * q[0] + r[4] * q[1] + r[5] * q[2],
            r[6] * q[0] + r[7] * q[1] + r[8] * q[2],
        } + sp.centroid_ref;
    }
};

/// Kabsch: rotation that best superposes `mobile` onto `ref` (same length, paired by index).
pub fn kabsch(mobile: []const Vec3, ref: []const Vec3) ?Superposition {
    const n = @min(mobile.len, ref.len);
    if (n < 3) return null;
    const fnn: f32 = @floatFromInt(n);
    var cm: Vec3 = .{ 0, 0, 0 };
    var cr: Vec3 = .{ 0, 0, 0 };
    for (0..n) |i| {
        cm += mobile[i];
        cr += ref[i];
    }
    cm /= @splat(fnn);
    cr /= @splat(fnn);
    // covariance H = Σ (m-cm)(r-cr)^T
    var h: [9]f64 = @splat(0);
    for (0..n) |i| {
        const a: [3]f32 = mobile[i] - cm;
        const b: [3]f32 = ref[i] - cr;
        for (0..3) |r| for (0..3) |c| {
            h[r * 3 + c] += @as(f64, a[r]) * @as(f64, b[c]);
        };
    }
    // SVD via the symmetric eigen-decomposition of H^T H (Jacobi), then R = V diag(1,1,d) U^T
    const svd = svd3(h);
    var rot: [9]f64 = undefined;
    // R = V * S * U^T with S = diag(1,1,sign(det(V U^T)))
    var vut: [9]f64 = undefined;
    for (0..3) |r| for (0..3) |c| {
        var sum: f64 = 0;
        for (0..3) |k| sum += svd.v[r * 3 + k] * svd.u[c * 3 + k];
        vut[r * 3 + c] = sum;
    };
    const d = det3(vut);
    const sgn: f64 = if (d < 0) -1 else 1;
    for (0..3) |r| for (0..3) |c| {
        var sum: f64 = 0;
        for (0..3) |k| {
            const sk: f64 = if (k == 2) sgn else 1;
            sum += svd.v[r * 3 + k] * sk * svd.u[c * 3 + k];
        }
        rot[r * 3 + c] = sum;
    };
    var sp: Superposition = .{ .rot = undefined, .centroid_mobile = cm, .centroid_ref = cr, .rmsd = 0, .pairs = n };
    for (0..9) |i| sp.rot[i] = @floatCast(rot[i]);
    var ss: f64 = 0;
    for (0..n) |i| {
        const q = sp.apply(mobile[i]) - ref[i];
        ss += @as(f64, dot(q, q));
    }
    sp.rmsd = @floatCast(@sqrt(ss / fnn));
    return sp;
}

fn det3(m: [9]f64) f64 {
    return m[0] * (m[4] * m[8] - m[5] * m[7]) - m[1] * (m[3] * m[8] - m[5] * m[6]) + m[2] * (m[3] * m[7] - m[4] * m[6]);
}

/// Thin SVD of a 3×3 matrix H = U diag(s) V^T via Jacobi eigen-decomposition of H^T H.
fn svd3(h: [9]f64) struct { u: [9]f64, v: [9]f64, s: [3]f64 } {
    // A = H^T H (symmetric)
    var a: [9]f64 = undefined;
    for (0..3) |r| for (0..3) |c| {
        var sum: f64 = 0;
        for (0..3) |k| sum += h[k * 3 + r] * h[k * 3 + c];
        a[r * 3 + c] = sum;
    };
    var v: [9]f64 = .{ 1, 0, 0, 0, 1, 0, 0, 0, 1 };
    // cyclic Jacobi rotations
    for (0..30) |_| {
        var off: f64 = 0;
        for (0..3) |r| for (0..3) |c| if (r != c) {
            off += a[r * 3 + c] * a[r * 3 + c];
        };
        if (off < 1e-22) break;
        for (0..3) |p| for (p + 1..3) |q| {
            if (@abs(a[p * 3 + q]) < 1e-300) continue;
            const theta = (a[q * 3 + q] - a[p * 3 + p]) / (2 * a[p * 3 + q]);
            const t = (if (theta >= 0) @as(f64, 1) else @as(f64, -1)) / (@abs(theta) + @sqrt(theta * theta + 1));
            const cs = 1 / @sqrt(t * t + 1);
            const sn = t * cs;
            for (0..3) |k| {
                const akp = a[k * 3 + p];
                const akq = a[k * 3 + q];
                a[k * 3 + p] = cs * akp - sn * akq;
                a[k * 3 + q] = sn * akp + cs * akq;
            }
            for (0..3) |k| {
                const apk = a[p * 3 + k];
                const aqk = a[q * 3 + k];
                a[p * 3 + k] = cs * apk - sn * aqk;
                a[q * 3 + k] = sn * apk + cs * aqk;
            }
            for (0..3) |k| {
                const vkp = v[k * 3 + p];
                const vkq = v[k * 3 + q];
                v[k * 3 + p] = cs * vkp - sn * vkq;
                v[k * 3 + q] = sn * vkp + cs * vkq;
            }
        };
    }
    // sort eigenvalues descending
    var order = [3]usize{ 0, 1, 2 };
    var eig = [3]f64{ a[0], a[4], a[8] };
    for (0..3) |i| for (i + 1..3) |j| if (eig[j] > eig[i]) {
        std.mem.swap(f64, &eig[i], &eig[j]);
        std.mem.swap(usize, &order[i], &order[j]);
    };
    var vs: [9]f64 = undefined;
    var s: [3]f64 = undefined;
    for (0..3) |c| {
        s[c] = @sqrt(@max(eig[c], 0));
        for (0..3) |r| vs[r * 3 + c] = v[r * 3 + order[c]];
    }
    // U columns = H v_i / s_i; complete with cross products when singular
    var u: [9]f64 = undefined;
    for (0..3) |c| {
        var col: [3]f64 = undefined;
        for (0..3) |r| {
            var sum: f64 = 0;
            for (0..3) |k| sum += h[r * 3 + k] * vs[k * 3 + c];
            col[r] = sum;
        }
        if (s[c] > 1e-9) {
            for (0..3) |r| u[r * 3 + c] = col[r] / s[c];
        } else {
            // orthogonal to the previous columns
            const prev0 = [3]f64{ u[0], u[3], u[6] };
            const prev1 = if (c == 2) [3]f64{ u[1], u[4], u[7] } else [3]f64{ 0, 0, 1 };
            var cp = [3]f64{ prev0[1] * prev1[2] - prev0[2] * prev1[1], prev0[2] * prev1[0] - prev0[0] * prev1[2], prev0[0] * prev1[1] - prev0[1] * prev1[0] };
            if (c == 0) cp = .{ 1, 0, 0 };
            const l = @sqrt(cp[0] * cp[0] + cp[1] * cp[1] + cp[2] * cp[2]);
            if (l < 1e-12) cp = .{ 0, 1, 0 };
            for (0..3) |r| u[r * 3 + c] = cp[r] / @max(l, 1e-12);
        }
    }
    return .{ .u = u, .v = vs, .s = s };
}

/// Pair CA atoms of `mobile` and `ref` by chain order and residue index (common
/// prefix of each chain pairing, same residue count assumed in order). Returns
/// matched atom indices (mobile, ref).
pub fn pairCA(gpa: std.mem.Allocator, mobile: *const Structure, ref: *const Structure) !struct { a: []u32, b: []u32 } {
    var a: std.ArrayList(u32) = .empty;
    errdefer a.deinit(gpa);
    var b: std.ArrayList(u32) = .empty;
    errdefer b.deinit(gpa);
    const ca_m = try caList(gpa, mobile);
    defer gpa.free(ca_m);
    const ca_r = try caList(gpa, ref);
    defer gpa.free(ca_r);
    // align by residue sequence number within chains of the same index
    var i: usize = 0;
    var j: usize = 0;
    while (i < ca_m.len and j < ca_r.len) {
        const rm = mobile.residueOfAtom(ca_m[i]);
        const rr = ref.residueOfAtom(ca_r[j]);
        if (rm.chain != rr.chain) {
            if (rm.chain < rr.chain) i += 1 else j += 1;
            continue;
        }
        if (rm.seq == rr.seq) {
            try a.append(gpa, ca_m[i]);
            try b.append(gpa, ca_r[j]);
            i += 1;
            j += 1;
        } else if (rm.seq < rr.seq) i += 1 else j += 1;
    }
    return .{ .a = try a.toOwnedSlice(gpa), .b = try b.toOwnedSlice(gpa) };
}

fn caList(gpa: std.mem.Allocator, s: *const Structure) ![]u32 {
    var list: std.ArrayList(u32) = .empty;
    errdefer list.deinit(gpa);
    for (0..s.atomCount()) |i| {
        if (std.mem.eql(u8, s.atomName(i), "CA") and s.atom_element[i] == 6) try list.append(gpa, @intCast(i));
    }
    return list.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------- SASA

pub const probe_radius: f32 = 1.4;

/// Shrake–Rupley solvent accessible surface area (Å²) per atom in `mask`
/// (all atoms of the structure occlude). `points` sphere samples per atom.
pub fn sasa(gpa: std.mem.Allocator, s: *const Structure, mask: ?*const std.DynamicBitSetUnmanaged, points: u32, out: []f32) !f32 {
    const n = s.atomCount();
    const radii = try gpa.alloc(f32, n);
    defer gpa.free(radii);
    var max_r: f32 = 0;
    for (0..n) |i| {
        radii[i] = elements.vdwRadius(s.atom_element[i]) + probe_radius;
        max_r = @max(max_r, radii[i]);
    }
    var grid = try Grid.init(gpa, s, 2 * max_r, null);
    defer grid.deinit(gpa);
    // golden-section spiral sample directions
    const dirs = try gpa.alloc(Vec3, points);
    defer gpa.free(dirs);
    const golden = std.math.pi * (3.0 - @sqrt(5.0));
    for (0..points) |k| {
        const y = 1.0 - 2.0 * (@as(f32, @floatFromInt(k)) + 0.5) / @as(f32, @floatFromInt(points));
        const r = @sqrt(@max(0, 1 - y * y));
        const th = golden * @as(f32, @floatFromInt(k));
        dirs[k] = .{ r * @cos(th), y, r * @sin(th) };
    }
    const Ctx = struct {
        s: *const Structure,
        radii: []const f32,
        i: u32,
        p: Vec3,
        neigh: *std.ArrayList(u32),
        gpa: std.mem.Allocator,
        fn visit(c: @This(), j: u32) void {
            if (j == c.i) return;
            const d = distance(c.p, pos(c.s, j));
            if (d < c.radii[c.i] + c.radii[j]) c.neigh.append(c.gpa, j) catch {};
        }
    };
    var neigh: std.ArrayList(u32) = .empty;
    defer neigh.deinit(gpa);
    var total: f32 = 0;
    @memset(out, 0);
    for (0..n) |i| {
        if (mask) |m| if (!m.isSet(i)) continue;
        neigh.clearRetainingCapacity();
        const p = pos(s, i);
        grid.forNeighbours(p, Ctx{ .s = s, .radii = radii, .i = @intCast(i), .p = p, .neigh = &neigh, .gpa = gpa }, Ctx.visit);
        var exposed: u32 = 0;
        for (dirs) |dir| {
            const q = p + dir * @as(Vec3, @splat(radii[i]));
            var buried = false;
            for (neigh.items) |j| {
                const dq = q - pos(s, j);
                if (dot(dq, dq) < radii[j] * radii[j]) {
                    buried = true;
                    break;
                }
            }
            if (!buried) exposed += 1;
        }
        const area = 4.0 * std.math.pi * radii[i] * radii[i] * @as(f32, @floatFromInt(exposed)) / @as(f32, @floatFromInt(points));
        out[i] = area;
        total += area;
    }
    return total;
}

// ---------------------------------------------------------------- tests

test "angle, dihedral and kabsch recover a known transform" {
    try std.testing.expectApproxEqAbs(@as(f32, 90), angle(.{ 1, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 1, 0 }), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 180), angle(.{ 1, 0, 0 }, .{ 0, 0, 0 }, .{ -1, 0, 0 }), 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 90), dihedral(.{ 1, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 1 }, .{ 0, 1, 1 }), 1e-3);
    // rotate a point cloud by 40° about z and translate; kabsch must undo it with rmsd ≈ 0
    const ref = [_]Vec3{ .{ 0, 0, 0 }, .{ 3, 0, 0 }, .{ 0, 2, 0 }, .{ 1, 1, 4 }, .{ -2, 1, 1 } };
    const th: f32 = std.math.degreesToRadians(40.0);
    var mob: [5]Vec3 = undefined;
    for (ref, 0..) |p, i| mob[i] = .{ @cos(th) * p[0] - @sin(th) * p[1] + 5, @sin(th) * p[0] + @cos(th) * p[1] - 2, p[2] + 1 };
    const sp = kabsch(&mob, &ref).?;
    try std.testing.expect(sp.rmsd < 1e-3);
    for (ref, 0..) |p, i| {
        const q = sp.apply(mob[i]);
        try std.testing.expect(distance(p, q) < 1e-3);
    }
    // a mirrored cloud must not produce an improper rotation (det must be +1)
    var mir: [5]Vec3 = undefined;
    for (ref, 0..) |p, i| mir[i] = .{ -p[0], p[1], p[2] };
    const sp2 = kabsch(&mir, &ref).?;
    const r = sp2.rot;
    const d = r[0] * (r[4] * r[8] - r[5] * r[7]) - r[1] * (r[3] * r[8] - r[5] * r[6]) + r[2] * (r[3] * r[7] - r[4] * r[6]);
    try std.testing.expectApproxEqAbs(@as(f32, 1), d, 1e-3);
}

test "hbonds, contacts and sasa on crambin" {
    const gpa = std.testing.allocator;
    const fixtures = @import("fixtures");
    const loader = @import("../io/loader.zig");
    var timing: loader.Timing = .{};
    const s = try loader.parseText(gpa, std.testing.io, "1crn", .pdb, fixtures.crn_pdb, &timing);
    defer {
        s.deinit();
        gpa.destroy(s);
    }
    const hb = try hbonds(gpa, s, null, 3.5);
    defer gpa.free(hb);
    // crambin (no hydrogens in the file) has ~50 backbone/side-chain hydrogen bonds at 3.5 Å
    try std.testing.expect(hb.len > 30 and hb.len < 90);
    for (hb) |b| {
        try std.testing.expect(b.dist <= 3.5 and b.dist >= 2.4);
        try std.testing.expect(s.atom_residue[b.donor] != s.atom_residue[b.acceptor]);
    }
    // contacts of residue 1 (THR 1) within 4 Å
    var mask = try std.DynamicBitSetUnmanaged.initEmpty(gpa, s.atomCount());
    defer mask.deinit(gpa);
    for (0..s.atomCount()) |i| if (s.atom_residue[i] == 0) mask.set(i);
    const ct = try contacts(gpa, s, &mask, 4.0);
    defer gpa.free(ct);
    try std.testing.expect(ct.len >= 2);
    for (ct, 0..) |cc, i| {
        try std.testing.expect(cc.dist <= 4.0);
        try std.testing.expect(mask.isSet(cc.atom_a) != mask.isSet(cc.atom_b));
        if (i > 0) try std.testing.expect(ct[i - 1].dist <= cc.dist);
    }
    // SASA of crambin ≈ 2,900–3,300 Å² (heavy atoms, probe 1.4)
    const per_atom = try gpa.alloc(f32, s.atomCount());
    defer gpa.free(per_atom);
    const total = try sasa(gpa, s, null, 200, per_atom);
    try std.testing.expect(total > 2500 and total < 3800);
    // an isolated atom: full sphere
    const pa = try pairCA(gpa, s, s);
    defer gpa.free(pa.a);
    defer gpa.free(pa.b);
    try std.testing.expectEqual(@as(usize, 46), pa.a.len);
}
