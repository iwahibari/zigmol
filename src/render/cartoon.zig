//! Cartoon mesh generation (docs/SPEC.md §7 M3): a Catmull-Rom spline through
//! the Cα trace (C4' for nucleic acids) extruded with a cross-section that
//! depends on the secondary structure — helix: flat ribbon, strand: ribbon
//! ending in an arrow head, loop: round tube. Pure CPU code; the renderer
//! uploads the result. Vertex colors are looked up per atom on the GPU, so
//! the mesh is rebuilt only when geometry (representation / SS) changes.
const std = @import("std");
const structure = @import("../core/structure.zig");
const Structure = structure.Structure;
const math = @import("math.zig");
const Vec3 = math.Vec3;

/// Interleaved vertex: position, normal, representative atom (for color + picking).
pub const Vertex = extern struct {
    pos: [3]f32,
    normal: [3]f32,
    atom: u32,
    _pad: u32 = 0,
};

pub const Mesh = struct {
    vertices: std.ArrayList(Vertex) = .empty,
    indices: std.ArrayList(u32) = .empty,

    pub fn deinit(m: *Mesh, gpa: std.mem.Allocator) void {
        m.vertices.deinit(gpa);
        m.indices.deinit(gpa);
    }
};

pub const Options = struct {
    /// Spline samples per residue.
    samples: u32 = 6,
    /// Vertices around the cross-section.
    ring: u32 = 12,
    helix_width: f32 = 1.5,
    helix_thickness: f32 = 0.3,
    strand_width: f32 = 1.5,
    strand_thickness: f32 = 0.35,
    arrow_width: f32 = 2.4,
    loop_radius: f32 = 0.3,
    nucleic_radius: f32 = 0.55,

    /// Degrade detail for very large structures (keeps the mesh under a few million vertices).
    pub fn forResidueCount(n: usize) Options {
        if (n > 100_000) return .{ .samples = 2, .ring = 6 };
        if (n > 20_000) return .{ .samples = 4, .ring = 8 };
        return .{};
    }
};

/// One control point of a trace.
const Point = struct {
    pos: Vec3,
    /// Direction across the ribbon (unit, perpendicular-ish to the trace).
    side: Vec3,
    ss: structure.SecondaryStructure,
    atom: u32,
    /// Last residue of a strand (arrow head).
    arrow: bool,
    nucleic: bool,
};

fn findAtom(s: *const Structure, r: *const structure.Residue, name: []const u8) ?u32 {
    for (r.atom_start..r.atom_start + r.atom_count) |i| if (std.mem.eql(u8, s.atomName(i), name)) return @intCast(i);
    return null;
}

fn posOf(s: *const Structure, i: u32) Vec3 {
    const p = s.atomPos(i);
    return .{ p[0], p[1], p[2] };
}

/// Build the cartoon mesh of every chain whose residues carry the cartoon bit.
pub fn build(gpa: std.mem.Allocator, s: *const Structure, opts: Options) !Mesh {
    var mesh: Mesh = .{};
    errdefer mesh.deinit(gpa);
    var trace: std.ArrayList(Point) = .empty;
    defer trace.deinit(gpa);

    for (s.chains) |ch| {
        trace.clearRetainingCapacity();
        var last_pos: ?Vec3 = null;
        for (ch.residue_start..ch.residue_start + ch.residue_count) |ri| {
            const r = &s.residues[ri];
            if (!r.is_standard) continue;
            const nucleic = structure.isNucleotide(r.compId());
            const ca = (if (nucleic) findAtom(s, r, "C4'") orelse findAtom(s, r, "P") else findAtom(s, r, "CA")) orelse continue;
            if (!s.atom_repr[ca].cartoon) {
                // hidden residue: end the current segment
                try flushTrace(gpa, &mesh, trace.items, opts);
                trace.clearRetainingCapacity();
                last_pos = null;
                continue;
            }
            const pos = posOf(s, ca);
            if (last_pos) |lp| {
                const gap = math.length(pos - lp);
                const max_gap: f32 = if (nucleic) 10.0 else 4.5;
                if (gap > max_gap) {
                    try flushTrace(gpa, &mesh, trace.items, opts);
                    trace.clearRetainingCapacity();
                }
            }
            last_pos = pos;
            var side: Vec3 = .{ 0, 0, 1 };
            if (nucleic) {
                if (findAtom(s, r, "C1'")) |c1| side = math.normalize(posOf(s, c1) - pos);
            } else if (findAtom(s, r, "O")) |o| {
                side = math.normalize(posOf(s, o) - pos);
            }
            try trace.append(gpa, .{ .pos = pos, .side = side, .ss = if (nucleic) .none else r.ss, .atom = ca, .arrow = false, .nucleic = nucleic });
        }
        try flushTrace(gpa, &mesh, trace.items, opts);
    }
    return mesh;
}

/// Catmull-Rom position and tangent on segment i (between p[i] and p[i+1]) at t.
fn spline(p: []const Vec3, i: usize, t: f32) struct { pos: Vec3, tan: Vec3 } {
    const n = p.len;
    const p0 = p[if (i == 0) 0 else i - 1];
    const p1 = p[i];
    const p2 = p[@min(i + 1, n - 1)];
    const p3 = p[@min(i + 2, n - 1)];
    const t2 = t * t;
    const t3 = t2 * t;
    const a = math.scale(p1, 2);
    const b = p2 - p0;
    const cc = math.scale(p0, 2) - math.scale(p1, 5) + math.scale(p2, 4) - p3;
    const d = -p0 + math.scale(p1, 3) - math.scale(p2, 3) + p3;
    const pos = math.scale(a + math.scale(b, t) + math.scale(cc, t2) + math.scale(d, t3), 0.5);
    var tan = math.scale(b + math.scale(cc, 2 * t) + math.scale(d, 3 * t2), 0.5);
    if (math.dot(tan, tan) < 1e-8) tan = p2 - p1;
    if (math.dot(tan, tan) < 1e-8) tan = .{ 0, 0, 1 };
    return .{ .pos = pos, .tan = math.normalize(tan) };
}

const Section = struct { w: f32, h: f32, round: bool };

fn sectionOf(pt: Point, opts: Options) Section {
    if (pt.nucleic) return .{ .w = opts.nucleic_radius, .h = opts.nucleic_radius, .round = true };
    return switch (pt.ss) {
        .helix => .{ .w = opts.helix_width, .h = opts.helix_thickness, .round = false },
        .strand => .{ .w = opts.strand_width, .h = opts.strand_thickness, .round = false },
        .none => .{ .w = opts.loop_radius, .h = opts.loop_radius, .round = true },
    };
}

/// Extrude one continuous trace.
fn flushTrace(gpa: std.mem.Allocator, mesh: *Mesh, pts_in: []Point, opts: Options) !void {
    if (pts_in.len < 2) return;
    const n = pts_in.len;
    // mark arrow heads and make side vectors consistent along the trace
    for (pts_in, 0..) |*pt, i| {
        pt.arrow = pt.ss == .strand and (i + 1 == n or pts_in[i + 1].ss != .strand);
        if (i > 0 and math.dot(pt.side, pts_in[i - 1].side) < 0) pt.side = -pt.side;
    }
    // smoothed control positions: strands and loops use a 3-point average, helices keep the true trace
    const ctrl = try gpa.alloc(Vec3, n);
    defer gpa.free(ctrl);
    for (pts_in, 0..) |pt, i| {
        if (pt.ss == .helix or i == 0 or i + 1 == n) {
            ctrl[i] = pt.pos;
        } else {
            ctrl[i] = math.scale(pts_in[i - 1].pos + math.scale(pt.pos, 2) + pts_in[i + 1].pos, 0.25);
        }
    }
    // side vectors averaged over neighbours (strands twist less)
    const sides = try gpa.alloc(Vec3, n);
    defer gpa.free(sides);
    for (pts_in, 0..) |pt, i| {
        var v = pt.side;
        if (i > 0) v = v + pts_in[i - 1].side;
        if (i + 1 < n) v = v + pts_in[i + 1].side;
        sides[i] = math.normalize(v);
    }

    const ring = opts.ring;
    const samples = opts.samples;
    var prev_ring_start: ?u32 = null;
    var prev_frame_x: ?Vec3 = null;
    var seg: usize = 0;
    while (seg + 1 < n) : (seg += 1) {
        const a = pts_in[seg];
        const b = pts_in[seg + 1];
        const sa = sectionOf(a, opts);
        const sb = sectionOf(b, opts);
        const last_seg = seg + 2 == n;
        const count = if (last_seg) samples + 1 else samples;
        for (0..count) |k| {
            const t = @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(samples));
            const sp = spline(ctrl, seg, t);
            // ribbon frame: x across the ribbon (from side vectors), y = thickness direction
            var x = math.normalize(math.lerp3(sides[seg], sides[seg + 1], t));
            x = x - math.scale(sp.tan, math.dot(x, sp.tan));
            if (math.dot(x, x) < 1e-6) x = math.normalize(math.cross(sp.tan, .{ 0, 1, 0 }));
            x = math.normalize(x);
            if (prev_frame_x) |px| if (math.dot(x, px) < 0) {
                x = -x;
            };
            prev_frame_x = x;
            const y = math.normalize(math.cross(sp.tan, x));
            // cross-section size, blended across the segment; arrow heads taper over the last segment
            var w = sa.w * (1 - t) + sb.w * t;
            var h = sa.h * (1 - t) + sb.h * t;
            if (a.arrow) {
                // the arrow is wide at the strand's last residue and narrows to a point
                w = opts.arrow_width * (1 - t) + opts.loop_radius * t;
                h = opts.strand_thickness * (1 - t) + opts.loop_radius * t;
            } else if (b.arrow and !last_seg) {
                // widen into the arrow base over the preceding segment
                w = sa.w * (1 - t) + opts.strand_width * t;
            }
            const round = (sa.round and sb.round) or (sa.round and t > 0.5) or (sb.round and t < 0.5);
            const atom = if (t < 0.5) a.atom else b.atom;
            const ring_start: u32 = @intCast(mesh.vertices.items.len);
            for (0..ring) |ri| {
                const ang = 2.0 * std.math.pi * @as(f32, @floatFromInt(ri)) / @as(f32, @floatFromInt(ring));
                var cx = @cos(ang);
                var cy = @sin(ang);
                var nx = cx;
                var ny = cy;
                if (!round) {
                    // rounded rectangle: push ring points toward the flat faces
                    const sx = std.math.sign(cx);
                    const sy = std.math.sign(cy);
                    cx = sx * std.math.pow(f32, @abs(cx), 0.5);
                    cy = sy * std.math.pow(f32, @abs(cy), 0.5);
                    nx = cx / @max(w, 1e-3);
                    ny = cy / @max(h, 1e-3);
                }
                const pos = sp.pos + math.scale(x, cx * w) + math.scale(y, cy * h);
                var nrm = math.scale(x, nx * h) + math.scale(y, ny * w); // ellipse normal
                if (round) nrm = math.scale(x, cx) + math.scale(y, cy);
                nrm = math.normalize(nrm);
                try mesh.vertices.append(gpa, .{ .pos = .{ pos[0], pos[1], pos[2] }, .normal = .{ nrm[0], nrm[1], nrm[2] }, .atom = atom });
            }
            if (prev_ring_start) |prs| {
                for (0..ring) |ri| {
                    const r0: u32 = @intCast(ri);
                    const r1: u32 = @intCast((ri + 1) % ring);
                    try mesh.indices.appendSlice(gpa, &.{ prs + r0, ring_start + r0, prs + r1, prs + r1, ring_start + r0, ring_start + r1 });
                }
            } else {
                try capRing(gpa, mesh, ring_start, ring, true);
            }
            prev_ring_start = ring_start;
        }
    }
    if (prev_ring_start) |prs| try capRing(gpa, mesh, prs, ring, false);
}

/// Close a tube end with a fan (duplicate ring with the tangent as normal).
fn capRing(gpa: std.mem.Allocator, mesh: *Mesh, ring_start: u32, ring: u32, start: bool) !void {
    const base: u32 = @intCast(mesh.vertices.items.len);
    // center vertex = average of the ring
    var center: Vec3 = .{ 0, 0, 0 };
    for (0..ring) |ri| {
        const v = mesh.vertices.items[ring_start + ri];
        center += Vec3{ v.pos[0], v.pos[1], v.pos[2] };
    }
    center = math.scale(center, 1.0 / @as(f32, @floatFromInt(ring)));
    const v0 = mesh.vertices.items[ring_start];
    const v1 = mesh.vertices.items[ring_start + ring / 4];
    var nrm = math.cross(Vec3{ v0.pos[0], v0.pos[1], v0.pos[2] } - center, Vec3{ v1.pos[0], v1.pos[1], v1.pos[2] } - center);
    if (math.dot(nrm, nrm) < 1e-12) nrm = .{ 0, 0, 1 };
    nrm = math.normalize(nrm);
    if (!start) nrm = -nrm;
    try mesh.vertices.append(gpa, .{ .pos = .{ center[0], center[1], center[2] }, .normal = .{ nrm[0], nrm[1], nrm[2] }, .atom = v0.atom });
    for (0..ring) |ri| {
        const v = mesh.vertices.items[ring_start + ri];
        try mesh.vertices.append(gpa, .{ .pos = v.pos, .normal = .{ nrm[0], nrm[1], nrm[2] }, .atom = v.atom });
    }
    for (0..ring) |ri| {
        const r0: u32 = @intCast(ri);
        const r1: u32 = @intCast((ri + 1) % ring);
        if (start) {
            try mesh.indices.appendSlice(gpa, &.{ base, base + 1 + r1, base + 1 + r0 });
        } else {
            try mesh.indices.appendSlice(gpa, &.{ base, base + 1 + r0, base + 1 + r1 });
        }
    }
}

// ---------------------------------------------------------------- tests

const fixtures = @import("fixtures");
const pdb = @import("../io/pdb.zig");

test "crambin cartoon mesh" {
    const gpa = std.testing.allocator;
    var s = Structure.init(gpa);
    defer s.deinit();
    try pdb.parse(gpa, &s, fixtures.crn_pdb);
    @memset(s.atom_repr, .{ .cartoon = true });
    var mesh = try build(gpa, &s, .{});
    defer mesh.deinit(gpa);
    // 46 residues × 6 samples × 12 ring (+ caps) ≈ 3.4k vertices
    try std.testing.expect(mesh.vertices.items.len > 3000 and mesh.vertices.items.len < 5000);
    try std.testing.expect(mesh.indices.items.len % 3 == 0);
    for (mesh.vertices.items) |v| {
        for (v.pos) |x| try std.testing.expect(std.math.isFinite(x));
        for (v.normal) |x| try std.testing.expect(std.math.isFinite(x));
        try std.testing.expect(v.atom < s.atomCount());
    }
    for (mesh.indices.items) |i| try std.testing.expect(i < mesh.vertices.items.len);
    // hiding half the residues yields a smaller mesh
    for (0..s.atomCount()) |i| if (s.atom_residue[i] >= 23) {
        s.atom_repr[i] = .{};
    };
    var half = try build(gpa, &s, .{});
    defer half.deinit(gpa);
    try std.testing.expect(half.vertices.items.len < mesh.vertices.items.len);
}
