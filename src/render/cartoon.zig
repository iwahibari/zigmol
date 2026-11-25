//! Cartoon mesh generation (docs/SPEC.md §7 M3).
//!
//! Path: a Catmull-Rom spline through the Cα trace (C4' for nucleic acids);
//! strand control points are smoothed so sheets come out flat.
//! Orientation: a rotation-minimizing frame (parallel transport) is carried
//! along the spline and the per-residue peptide-plane direction is expressed
//! as a twist angle in that frame; the angle is unwrapped and interpolated with
//! a cubic spline, so the ribbon never pinches or flips between residues.
//! Cross-section: an outline resampled at equal arc length — a circle for
//! coils, a "barbell" (flat band with round pipes on both edges, ChimeraX's
//! piped-edge style) for helices and strands, an arrow head at strand ends —
//! and consecutive residues of different kinds blend point by point.
//! Pure CPU code; vertex colors and pick ids are looked up per atom on the
//! GPU, so the mesh is rebuilt only when geometry changes.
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

pub const Xsection = enum { barbell, oval, rectangle };

pub const Options = struct {
    /// Spline samples per residue.
    samples: u32 = 8,
    /// Vertices around the cross-section (multiple of 4).
    ring: u32 = 24,
    xsection: Xsection = .barbell,
    helix_width: f32 = 2.3,
    strand_width: f32 = 2.1,
    /// Thickness of the flat band (barbell/rectangle) or minor axis (oval).
    thickness: f32 = 0.3,
    /// Radius of the pipes along the ribbon edges (barbell).
    pipe_radius: f32 = 0.25,
    arrow_width: f32 = 3.2,
    coil_radius: f32 = 0.3,
    nucleic_radius: f32 = 0.6,

    /// Degrade detail for very large structures (keeps the mesh under a few million vertices).
    pub fn forResidueCount(n: usize) Options {
        if (n > 100_000) return .{ .samples = 2, .ring = 8 };
        if (n > 20_000) return .{ .samples = 4, .ring = 12 };
        if (n > 5_000) return .{ .samples = 6, .ring = 16 };
        return .{};
    }
};

/// One control point of a trace.
const Point = struct {
    pos: Vec3,
    /// Peptide-plane direction (unit, roughly perpendicular to the trace).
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
    var ext = Extruder.init(gpa, opts);
    defer ext.deinit();

    for (s.chains) |ch| {
        trace.clearRetainingCapacity();
        var last_pos: ?Vec3 = null;
        for (ch.residue_start..ch.residue_start + ch.residue_count) |ri| {
            const r = &s.residues[ri];
            if (!r.is_standard) continue;
            const nucleic = structure.isNucleotide(r.compId());
            const ca = (if (nucleic) findAtom(s, r, "C4'") orelse findAtom(s, r, "P") else findAtom(s, r, "CA")) orelse continue;
            if (!s.atom_repr[ca].cartoon) {
                try ext.flush(&mesh, trace.items);
                trace.clearRetainingCapacity();
                last_pos = null;
                continue;
            }
            const pos = posOf(s, ca);
            if (last_pos) |lp| {
                const max_gap: f32 = if (nucleic) 10.0 else 4.5;
                if (math.length(pos - lp) > max_gap) {
                    try ext.flush(&mesh, trace.items);
                    trace.clearRetainingCapacity();
                }
            }
            last_pos = pos;
            var side: Vec3 = .{ 0, 0, 1 };
            if (nucleic) {
                if (findAtom(s, r, "C1'")) |c1| side = math.normalize(posOf(s, c1) - pos);
            } else if (findAtom(s, r, "O")) |o| {
                // peptide-plane direction: carbonyl O relative to the CA→CA(next) midpoint is the
                // classic choice; O - C is nearly the same and always available
                side = math.normalize(posOf(s, o) - (if (findAtom(s, r, "C")) |cc| posOf(s, cc) else pos));
            }
            try trace.append(gpa, .{ .pos = pos, .side = side, .ss = if (nucleic) .none else r.ss, .atom = ca, .arrow = false, .nucleic = nucleic });
        }
        try ext.flush(&mesh, trace.items);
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

/// 1-D Catmull-Rom (for the twist angle).
fn spline1(v: []const f32, i: usize, t: f32) f32 {
    const n = v.len;
    const v0 = v[if (i == 0) 0 else i - 1];
    const v1 = v[i];
    const v2 = v[@min(i + 1, n - 1)];
    const v3 = v[@min(i + 2, n - 1)];
    const t2 = t * t;
    const t3 = t2 * t;
    return 0.5 * (2 * v1 + (v2 - v0) * t + (2 * v0 - 5 * v1 + 4 * v2 - v3) * t2 + (-v0 + 3 * v1 - 3 * v2 + v3) * t3);
}

// ---------------------------------------------------------------- cross-sections

/// A point of the 2-D cross-section outline: position and outward normal (ribbon frame: x across, y thick).
const ProfilePoint = struct { x: f32, y: f32, nx: f32, ny: f32 };

const Shape = enum { round, ribbon };

/// Parameters of one cross-section (blended per sample).
const Section = struct {
    shape: Shape,
    /// Half-extent across the ribbon (round: radius).
    hw: f32,
    /// Half-thickness of the flat band (round: radius).
    ht: f32,
    /// Pipe radius (barbell) — 0 for a plain rectangle/oval.
    pipe: f32,
};

/// Resample a closed outline polyline into `n` points at equal arc length,
/// starting at the point of the outline nearest to angle 0 (+x axis).
fn resample(outline: []const ProfilePoint, out: []ProfilePoint) void {
    const n = out.len;
    const m = outline.len;
    var total: f32 = 0;
    for (0..m) |i| {
        const a = outline[i];
        const b = outline[(i + 1) % m];
        total += @sqrt((b.x - a.x) * (b.x - a.x) + (b.y - a.y) * (b.y - a.y));
    }
    var seg: usize = 0;
    var seg_start: f32 = 0;
    var seg_len = segLen(outline, 0);
    for (0..n) |k| {
        const target = total * @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(n));
        while (seg_start + seg_len < target and seg + 1 < m) {
            seg_start += seg_len;
            seg += 1;
            seg_len = segLen(outline, seg);
        }
        const a = outline[seg];
        const b = outline[(seg + 1) % m];
        const t = if (seg_len > 1e-9) std.math.clamp((target - seg_start) / seg_len, 0, 1) else 0;
        var nx = a.nx * (1 - t) + b.nx * t;
        var ny = a.ny * (1 - t) + b.ny * t;
        const nl = @sqrt(nx * nx + ny * ny);
        if (nl > 1e-6) {
            nx /= nl;
            ny /= nl;
        }
        out[k] = .{ .x = a.x * (1 - t) + b.x * t, .y = a.y * (1 - t) + b.y * t, .nx = nx, .ny = ny };
    }
}

fn segLen(outline: []const ProfilePoint, i: usize) f32 {
    const a = outline[i];
    const b = outline[(i + 1) % outline.len];
    return @sqrt((b.x - a.x) * (b.x - a.x) + (b.y - a.y) * (b.y - a.y));
}

const outline_max = 160;

/// Build the outline polyline of a section (counter-clockwise, starting at +x).
fn outlineOf(sec: Section, xs: Xsection, buf: *[outline_max]ProfilePoint) []ProfilePoint {
    var n: usize = 0;
    if (sec.shape == .round or xs == .oval) {
        // ellipse (circle when hw == ht)
        const steps = 64;
        for (0..steps) |i| {
            const a = 2.0 * std.math.pi * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(steps));
            const cx = @cos(a);
            const cy = @sin(a);
            var nx = cx / @max(sec.hw, 1e-3);
            var ny = cy / @max(sec.ht, 1e-3);
            const l = @sqrt(nx * nx + ny * ny);
            nx /= l;
            ny /= l;
            buf[n] = .{ .x = cx * sec.hw, .y = cy * sec.ht, .nx = nx, .ny = ny };
            n += 1;
        }
        return buf[0..n];
    }
    if (xs == .rectangle or sec.pipe <= 1e-4) {
        // rounded rectangle (small corner radius)
        const r = @min(sec.ht * 0.6, sec.hw * 0.5);
        const corners = [_][2]f32{ .{ sec.hw - r, sec.ht - r }, .{ -(sec.hw - r), sec.ht - r }, .{ -(sec.hw - r), -(sec.ht - r) }, .{ sec.hw - r, -(sec.ht - r) } };
        const steps = 6;
        // start at (+hw, 0): right edge going up, then corners counter-clockwise
        buf[n] = .{ .x = sec.hw, .y = 0, .nx = 1, .ny = 0 };
        n += 1;
        for (corners, 0..) |cnr, ci| {
            const a0 = -std.math.pi / 2.0 + std.math.pi / 2.0 * @as(f32, @floatFromInt(ci)) + std.math.pi / 2.0; // first corner spans 0..90°
            for (0..steps + 1) |k| {
                const a = a0 + (std.math.pi / 2.0) * @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(steps));
                buf[n] = .{ .x = cnr[0] + r * @cos(a), .y = cnr[1] + r * @sin(a), .nx = @cos(a), .ny = @sin(a) };
                n += 1;
            }
        }
        return buf[0..n];
    }
    // barbell: flat band of half-thickness ht between two pipes of radius `pipe` centred at ±(hw - pipe)
    const rp = @min(sec.pipe, sec.hw);
    const cx = @max(sec.hw - rp, 0);
    const ht = @min(sec.ht, rp * 0.98);
    const alpha = std.math.asin(ht / rp); // where the band meets the pipe
    const arc_steps = 24;
    // right pipe: from -(π-α)... go counter-clockwise starting at angle 0 up to π-α (top junction),
    // but we must start the outline at +x: right pipe arc from 0 to π-α
    var k: usize = 0;
    while (k <= arc_steps) : (k += 1) {
        const a = (std.math.pi - alpha) * @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(arc_steps));
        buf[n] = .{ .x = cx + rp * @cos(a), .y = rp * @sin(a), .nx = @cos(a), .ny = @sin(a) };
        n += 1;
    }
    // top band from right junction to left junction
    const jx = cx + rp * @cos(std.math.pi - alpha);
    buf[n] = .{ .x = jx, .y = ht, .nx = 0, .ny = 1 };
    n += 1;
    buf[n] = .{ .x = -jx, .y = ht, .nx = 0, .ny = 1 };
    n += 1;
    // left pipe: from α to 2π-α (counter-clockwise around the left pipe)
    k = 0;
    while (k <= 2 * arc_steps) : (k += 1) {
        const a = alpha + (2.0 * std.math.pi - 2.0 * alpha) * @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(2 * arc_steps));
        buf[n] = .{ .x = -cx + rp * @cos(a), .y = rp * @sin(a), .nx = @cos(a), .ny = @sin(a) };
        n += 1;
    }
    // bottom band back to the right pipe
    buf[n] = .{ .x = -jx, .y = -ht, .nx = 0, .ny = -1 };
    n += 1;
    buf[n] = .{ .x = jx, .y = -ht, .nx = 0, .ny = -1 };
    n += 1;
    // right pipe: from π+α to 2π
    k = 0;
    while (k < arc_steps) : (k += 1) {
        const a = std.math.pi + alpha + (std.math.pi - alpha) * @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(arc_steps));
        buf[n] = .{ .x = cx + rp * @cos(a), .y = rp * @sin(a), .nx = @cos(a), .ny = @sin(a) };
        n += 1;
    }
    return buf[0..n];
}

// ---------------------------------------------------------------- extrusion

const Extruder = struct {
    gpa: std.mem.Allocator,
    opts: Options,
    ring_a: []ProfilePoint,
    ring_b: []ProfilePoint,
    /// Cached rings of recently used sections (there are only a handful of distinct ones).
    cache: [8]struct { sec: Section, ring: []ProfilePoint } = undefined,
    cache_len: usize = 0,
    cache_next: usize = 0,

    fn init(gpa: std.mem.Allocator, opts: Options) Extruder {
        return .{ .gpa = gpa, .opts = opts, .ring_a = &.{}, .ring_b = &.{} };
    }

    fn deinit(e: *Extruder) void {
        if (e.ring_a.len > 0) e.gpa.free(e.ring_a);
        if (e.ring_b.len > 0) e.gpa.free(e.ring_b);
        for (e.cache[0..e.cache_len]) |c| e.gpa.free(c.ring);
    }

    /// Ring of `sec` from the cache (computing it on a miss).
    fn cachedRing(e: *Extruder, sec: Section) ![]const ProfilePoint {
        for (e.cache[0..e.cache_len]) |c| if (std.meta.eql(c.sec, sec)) return c.ring;
        const ring_mem = try e.gpa.alloc(ProfilePoint, e.opts.ring);
        e.ring(sec, ring_mem);
        if (e.cache_len < e.cache.len) {
            e.cache[e.cache_len] = .{ .sec = sec, .ring = ring_mem };
            e.cache_len += 1;
            return ring_mem;
        }
        e.gpa.free(e.cache[e.cache_next].ring);
        e.cache[e.cache_next] = .{ .sec = sec, .ring = ring_mem };
        e.cache_next = (e.cache_next + 1) % e.cache.len;
        return ring_mem;
    }

    fn sectionOf(e: *const Extruder, pt: Point) Section {
        const o = e.opts;
        if (pt.nucleic) return .{ .shape = .round, .hw = o.nucleic_radius, .ht = o.nucleic_radius, .pipe = 0 };
        return switch (pt.ss) {
            .helix => .{ .shape = .ribbon, .hw = o.helix_width / 2, .ht = o.thickness / 2, .pipe = o.pipe_radius },
            .strand => .{ .shape = .ribbon, .hw = o.strand_width / 2, .ht = o.thickness / 2, .pipe = o.pipe_radius },
            .none => .{ .shape = .round, .hw = o.coil_radius, .ht = o.coil_radius, .pipe = 0 },
        };
    }

    fn ring(e: *Extruder, sec: Section, out: []ProfilePoint) void {
        var buf: [outline_max]ProfilePoint = undefined;
        const outline = outlineOf(sec, e.opts.xsection, &buf);
        resample(outline, out);
    }

    /// Extrude one continuous trace.
    fn flush(
        e: *Extruder,
        mesh: *Mesh,
        pts_in: []Point,
    ) !void {
        if (pts_in.len < 2) return;
        const gpa = e.gpa;
        const opts = e.opts;
        const n = pts_in.len;
        const ring_n: usize = opts.ring;
        if (e.ring_a.len != ring_n) {
            if (e.ring_a.len > 0) gpa.free(e.ring_a);
            if (e.ring_b.len > 0) gpa.free(e.ring_b);
            e.ring_a = try gpa.alloc(ProfilePoint, ring_n);
            e.ring_b = try gpa.alloc(ProfilePoint, ring_n);
        }

        // --- helix residues: the ribbon face must point away from the helix axis. The sum of the
        // vectors to both neighbours points at the axis, so width = tangent × that vector (ChimeraX
        // does the same with a fitted axis). Strands/coils keep the peptide-plane direction.
        for (pts_in, 0..) |*pt, i| {
            if (pt.ss != .helix or i == 0 or i + 1 == n) continue;
            const to_axis = (pts_in[i - 1].pos - pt.pos) + (pts_in[i + 1].pos - pt.pos);
            const tan = pts_in[i + 1].pos - pts_in[i - 1].pos;
            const w = math.cross(tan, to_axis);
            if (math.dot(w, w) > 1e-6) pt.side = math.normalize(w);
        }
        for (pts_in, 0..) |*pt, i| {
            if (pt.ss != .helix or (i > 0 and i + 1 < n)) continue;
            // helix ends: copy the neighbour's direction
            if (i == 0 and n > 1 and pts_in[1].ss == .helix) pt.side = pts_in[1].side;
            if (i + 1 == n and n > 1 and pts_in[n - 2].ss == .helix) pt.side = pts_in[n - 2].side;
        }
        // --- arrow heads and consistent side vectors
        for (pts_in, 0..) |*pt, i| {
            pt.arrow = pt.ss == .strand and (i + 1 == n or pts_in[i + 1].ss != .strand);
            if (i > 0 and math.dot(pt.side, pts_in[i - 1].side) < 0) pt.side = -pt.side;
        }

        // --- control positions: strands smoothed twice (flat sheets), coils once, helices raw
        const ctrl = try gpa.alloc(Vec3, n);
        defer gpa.free(ctrl);
        const tmp = try gpa.alloc(Vec3, n);
        defer gpa.free(tmp);
        for (pts_in, 0..) |pt, i| ctrl[i] = pt.pos;
        for (0..2) |pass| {
            @memcpy(tmp, ctrl);
            for (pts_in, 0..) |pt, i| {
                if (i == 0 or i + 1 == n or pt.ss == .helix) continue;
                if (pass == 1 and pt.ss != .strand) continue;
                ctrl[i] = math.scale(tmp[i - 1] + math.scale(tmp[i], 2) + tmp[i + 1], 0.25);
            }
        }
        // side vectors averaged with neighbours of the same kind (strands twist gently)
        const sides = try gpa.alloc(Vec3, n);
        defer gpa.free(sides);
        for (pts_in, 0..) |pt, i| {
            var v = pt.side;
            if (i > 0 and pts_in[i - 1].ss == pt.ss) v = v + pts_in[i - 1].side;
            if (i + 1 < n and pts_in[i + 1].ss == pt.ss) v = v + pts_in[i + 1].side;
            sides[i] = math.normalize(v);
        }

        // --- sample the spline and carry a rotation-minimizing frame along it
        const samples: usize = opts.samples;
        const total = (n - 1) * samples + 1;
        const spos = try gpa.alloc(Vec3, total);
        defer gpa.free(spos);
        const stan = try gpa.alloc(Vec3, total);
        defer gpa.free(stan);
        const sref = try gpa.alloc(Vec3, total);
        defer gpa.free(sref);
        for (0..total) |k| {
            const seg = @min(k / samples, n - 2);
            const t = @as(f32, @floatFromInt(k - seg * samples)) / @as(f32, @floatFromInt(samples));
            const sp = spline(ctrl, seg, t);
            spos[k] = sp.pos;
            stan[k] = sp.tan;
        }
        // initial reference from the first side vector
        var r0 = sides[0] - math.scale(stan[0], math.dot(sides[0], stan[0]));
        if (math.dot(r0, r0) < 1e-6) r0 = math.cross(stan[0], .{ 0, 1, 0 });
        if (math.dot(r0, r0) < 1e-6) r0 = math.cross(stan[0], .{ 1, 0, 0 });
        sref[0] = math.normalize(r0);
        for (1..total) |k| {
            // double-reflection parallel transport (Wang et al. 2008)
            const v1 = spos[k] - spos[k - 1];
            const c1 = math.dot(v1, v1);
            var rl = sref[k - 1];
            var tl = stan[k - 1];
            if (c1 > 1e-12) {
                rl = rl - math.scale(v1, 2 * math.dot(v1, rl) / c1);
                tl = tl - math.scale(v1, 2 * math.dot(v1, tl) / c1);
            }
            const v2 = stan[k] - tl;
            const c2 = math.dot(v2, v2);
            var rk = rl;
            if (c2 > 1e-12) rk = rl - math.scale(v2, 2 * math.dot(v2, rl) / c2);
            rk = rk - math.scale(stan[k], math.dot(rk, stan[k]));
            if (math.dot(rk, rk) < 1e-8) rk = math.cross(stan[k], .{ 0, 1, 0 });
            sref[k] = math.normalize(rk);
        }
        // --- twist angle of each residue's side vector in the transported frame, unwrapped
        const phi = try gpa.alloc(f32, n);
        defer gpa.free(phi);
        var prev: f32 = 0;
        for (0..n) |i| {
            const k = i * samples;
            const bin = math.cross(stan[k], sref[k]);
            var a = std.math.atan2(math.dot(sides[i], bin), math.dot(sides[i], sref[k]));
            if (i > 0) {
                while (a - prev > std.math.pi) a -= 2 * std.math.pi;
                while (a - prev < -std.math.pi) a += 2 * std.math.pi;
            }
            phi[i] = a;
            prev = a;
        }

        // --- extrude
        var prev_ring_start: ?u32 = null;
        for (0..total) |k| {
            const seg = @min(k / samples, n - 2);
            const t = @as(f32, @floatFromInt(k - seg * samples)) / @as(f32, @floatFromInt(samples));
            const a = pts_in[seg];
            const b = pts_in[seg + 1];
            const last_seg = seg + 2 == n;
            const ang = spline1(phi, seg, t);
            const x = math.normalize(math.scale(sref[k], @cos(ang)) + math.scale(math.cross(stan[k], sref[k]), @sin(ang)));
            const y = math.normalize(math.cross(stan[k], x));

            // cross-sections of both residues, with arrow handling, blended by t
            var sa = e.sectionOf(a);
            var sb = e.sectionOf(b);
            var blend = t;
            if (a.arrow) {
                // arrow: wide base at the strand's last residue tapering to a point at the next one
                const tip_w = opts.coil_radius;
                sa = .{ .shape = .ribbon, .hw = opts.arrow_width / 2, .ht = opts.thickness / 2, .pipe = opts.pipe_radius };
                sb = .{ .shape = .ribbon, .hw = tip_w * 0.5, .ht = opts.thickness / 2, .pipe = @min(opts.pipe_radius, tip_w * 0.5) };
                if (last_seg) blend = t else blend = @min(t * 1.15, 1);
            } else if (b.arrow and !last_seg) {
                // widen into the arrow base over the last part of the preceding segment
                sb = .{ .shape = .ribbon, .hw = opts.arrow_width / 2, .ht = opts.thickness / 2, .pipe = opts.pipe_radius };
                blend = if (t < 0.7) 0 else (t - 0.7) / 0.3;
            } else if (sa.shape != sb.shape) {
                // kind change: switch over the middle of the segment
                blend = std.math.clamp((t - 0.3) / 0.4, 0, 1);
            }
            const ra = try e.cachedRing(sa);
            const rb = try e.cachedRing(sb);
            const atom = if (t < 0.5) a.atom else b.atom;
            const ring_start: u32 = @intCast(mesh.vertices.items.len);
            for (0..ring_n) |ri| {
                const pa = ra[ri];
                const pb = rb[ri];
                const px = pa.x * (1 - blend) + pb.x * blend;
                const py = pa.y * (1 - blend) + pb.y * blend;
                var nxp = pa.nx * (1 - blend) + pb.nx * blend;
                var nyp = pa.ny * (1 - blend) + pb.ny * blend;
                const nl = @sqrt(nxp * nxp + nyp * nyp);
                if (nl > 1e-6) {
                    nxp /= nl;
                    nyp /= nl;
                }
                const pos = spos[k] + math.scale(x, px) + math.scale(y, py);
                const nrm = math.normalize(math.scale(x, nxp) + math.scale(y, nyp));
                try mesh.vertices.append(gpa, .{ .pos = .{ pos[0], pos[1], pos[2] }, .normal = .{ nrm[0], nrm[1], nrm[2] }, .atom = atom });
            }
            if (prev_ring_start) |prs| {
                for (0..ring_n) |ri| {
                    const r0i: u32 = @intCast(ri);
                    const r1i: u32 = @intCast((ri + 1) % ring_n);
                    try mesh.indices.appendSlice(gpa, &.{ prs + r0i, ring_start + r0i, prs + r1i, prs + r1i, ring_start + r0i, ring_start + r1i });
                }
            } else {
                try capRing(gpa, mesh, ring_start, @intCast(ring_n), -stan[k]);
            }
            prev_ring_start = ring_start;
        }
        if (prev_ring_start) |prs| try capRing(gpa, mesh, prs, @intCast(ring_n), stan[total - 1]);
    }
};

/// Close a tube end with a fan whose normal is `nrm` (duplicates the ring with flat normals).
fn capRing(gpa: std.mem.Allocator, mesh: *Mesh, ring_start: u32, ring_n: u32, nrm_in: Vec3) !void {
    const base: u32 = @intCast(mesh.vertices.items.len);
    var center: Vec3 = .{ 0, 0, 0 };
    for (0..ring_n) |ri| {
        const v = mesh.vertices.items[ring_start + ri];
        center += Vec3{ v.pos[0], v.pos[1], v.pos[2] };
    }
    center = math.scale(center, 1.0 / @as(f32, @floatFromInt(ring_n)));
    const nrm = math.normalize(nrm_in);
    const v0 = mesh.vertices.items[ring_start];
    try mesh.vertices.append(gpa, .{ .pos = .{ center[0], center[1], center[2] }, .normal = .{ nrm[0], nrm[1], nrm[2] }, .atom = v0.atom });
    for (0..ring_n) |ri| {
        const v = mesh.vertices.items[ring_start + ri];
        try mesh.vertices.append(gpa, .{ .pos = v.pos, .normal = .{ nrm[0], nrm[1], nrm[2] }, .atom = v.atom });
    }
    for (0..ring_n) |ri| {
        const r0: u32 = @intCast(ri);
        const r1: u32 = @intCast((ri + 1) % ring_n);
        try mesh.indices.appendSlice(gpa, &.{ base, base + 1 + r0, base + 1 + r1 });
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
    // 46 residues × 8 samples × 24 ring (+ caps) ≈ 8.7k vertices
    try std.testing.expect(mesh.vertices.items.len > 8000 and mesh.vertices.items.len < 10000);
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
    // other cross-sections build too
    var oval = try build(gpa, &s, .{ .xsection = .oval });
    defer oval.deinit(gpa);
    var rect = try build(gpa, &s, .{ .xsection = .rectangle });
    defer rect.deinit(gpa);
    try std.testing.expect(oval.vertices.items.len == half.vertices.items.len and rect.vertices.items.len == half.vertices.items.len);
}

test "ring widths never pinch along a strand" {
    // a straight strand with alternating carbonyl directions must keep its width everywhere
    const gpa = std.testing.allocator;
    var pts: [8]Point = undefined;
    for (&pts, 0..) |*p, i| {
        const fi: f32 = @floatFromInt(i);
        p.* = .{ .pos = .{ fi * 3.3, 0, 0 }, .side = .{ 0, if (i % 2 == 0) 1 else -1, 0.2 }, .ss = .strand, .atom = 0, .arrow = false, .nucleic = false };
        p.side = math.normalize(p.side);
    }
    var mesh: Mesh = .{};
    defer mesh.deinit(gpa);
    var ext = Extruder.init(gpa, .{});
    defer ext.deinit();
    try ext.flush(&mesh, &pts);
    // every ring (24 vertices) of the first 5 residues spans the full strand width
    const ring_n = 24;
    var k: usize = 0;
    while (k < 5 * 8) : (k += 1) {
        const base = if (k == 0) 0 else 25 + (k - 1) * ring_n; // the first ring is followed by a 25-vertex cap
        var lo: f32 = 1e9;
        var hi: f32 = -1e9;
        for (0..ring_n) |ri| {
            const v = mesh.vertices.items[base + ri];
            lo = @min(lo, v.pos[1]);
            hi = @max(hi, v.pos[1]);
        }
        try std.testing.expect(hi - lo > 1.5);
    }
}
