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

/// Cross-section family: `rounded` = flat ribbon with rounded edges (helices fully round
/// like a stadium, strands nearly square), `oval` = ellipse, `barbell` = flat band with edge pipes.
pub const Xsection = enum { rounded, oval, barbell };

pub const Options = struct {
    /// Spline samples per residue (even, so arrow bases fall on a sample).
    samples: u32 = 16,
    /// Vertices around the cross-section (multiple of 4).
    ring: u32 = 32,
    xsection: Xsection = .rounded,
    helix_width: f32 = 2.3,
    strand_width: f32 = 2.1,
    /// Ribbon thickness (minor axis for oval, band thickness for barbell).
    thickness: f32 = 0.4,
    /// Radius of the pipes along the ribbon edges (barbell only).
    pipe_radius: f32 = 0.25,
    /// Corner radius of strand ribbons (rounded); helices use fully round edges.
    strand_corner: f32 = 0.06,
    arrow_width: f32 = 3.2,
    coil_radius: f32 = 0.3,
    nucleic_radius: f32 = 0.6,
    /// Coils and helices pass through the Cα atoms; strands are always smoothed (a sheet through
    /// the Cα zigzag looks crumpled). False also smooths the coils.
    trace: bool = true,
    /// Nucleic acids: a flat slab per base from the backbone to the far edge of the ring(s).
    ladders: bool = true,
    ladder_thickness: f32 = 0.3,

    /// Options for a structure from the view settings (`set cartoon …`) and its size.
    pub fn fromView(v: @import("../core/scene.zig").ViewSettings, residues: usize) Options {
        const base: Options = .{};
        var o = Options.forResidueCount(residues);
        o.xsection = v.cartoon_xsection;
        o.helix_width = base.helix_width * v.cartoon_width;
        o.strand_width = base.strand_width * v.cartoon_width;
        o.arrow_width = base.arrow_width * v.cartoon_width;
        o.thickness = base.thickness * v.cartoon_thickness;
        o.pipe_radius = base.pipe_radius * v.cartoon_pipe;
        o.trace = v.cartoon_trace;
        return o;
    }

    /// Degrade detail for very large structures (keeps the mesh under a few million vertices).
    pub fn forResidueCount(n: usize) Options {
        if (n > 100_000) return .{ .samples = 2, .ring = 8 };
        if (n > 20_000) return .{ .samples = 4, .ring = 12 };
        if (n > 5_000) return .{ .samples = 6, .ring = 16 };
        if (n > 2_000) return .{ .samples = 10, .ring = 24 };
        return .{};
    }
};

/// One control point of a trace.
const Point = struct {
    pos: Vec3,
    /// Width direction hint (O − Cα for amino acids, C1' − C4' for nucleotides).
    side: Vec3,
    has_side: bool,
    ss: structure.SecondaryStructure,
    atom: u32,
    /// Last residue of a strand (arrow head).
    arrow: bool,
    nucleic: bool,
};

/// What the builder reads from a structure. A snapshot of these slices (one frame of
/// coordinates) can be built on another thread (cartoon_jobs).
pub const Source = struct {
    atom_name: []const [4]u8,
    atom_repr: []const structure.Repr,
    residues: []const structure.Residue,
    chains: []const structure.Chain,
    coords: []const f32,

    pub fn fromStructure(s: *const Structure) Source {
        return .{ .atom_name = s.atom_name, .atom_repr = s.atom_repr, .residues = s.residues, .chains = s.chains, .coords = s.coords() };
    }

    pub fn atomName(self: *const Source, i: usize) []const u8 {
        return std.mem.sliceTo(&self.atom_name[i], 0);
    }

    pub fn atomPos(self: *const Source, i: usize) [3]f32 {
        return .{ self.coords[3 * i], self.coords[3 * i + 1], self.coords[3 * i + 2] };
    }
};

fn findAtom(s: *const Source, r: *const structure.Residue, name: []const u8) ?u32 {
    for (r.atom_start..r.atom_start + r.atom_count) |i| if (std.mem.eql(u8, s.atomName(i), name)) return @intCast(i);
    return null;
}

fn posOf(s: *const Source, i: u32) Vec3 {
    const p = s.atomPos(i);
    return .{ p[0], p[1], p[2] };
}

/// Build the cartoon mesh of every chain whose residues carry the cartoon bit.
pub fn build(gpa: std.mem.Allocator, st: *const Structure, opts: Options) !Mesh {
    return buildFrom(gpa, Source.fromStructure(st), opts);
}

/// Same from a snapshot (see cartoon_jobs).
pub fn buildFrom(gpa: std.mem.Allocator, src: Source, opts: Options) !Mesh {
    const s = &src;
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
            var has_side = false;
            if (nucleic) {
                if (findAtom(s, r, "C1'")) |c1| {
                    side = math.normalize(posOf(s, c1) - pos);
                    has_side = true;
                }
            } else if (findAtom(s, r, "O")) |o| {
                side = math.normalize(posOf(s, o) - pos);
                has_side = true;
            }
            try trace.append(gpa, .{ .pos = pos, .side = side, .has_side = has_side, .ss = if (nucleic) .none else r.ss, .atom = ca, .arrow = false, .nucleic = nucleic });
            if (nucleic and opts.ladders) try addBaseSlab(gpa, &mesh, s, r, pos, ca, opts);
        }
        try ext.flush(&mesh, trace.items);
    }
    return mesh;
}

const purine_ring = [_][]const u8{ "N9", "C8", "N7", "C5", "C6", "N1", "C2", "N3", "C4" };
const pyrimidine_ring = [_][]const u8{ "N1", "C2", "N3", "C4", "C5", "C6" };

/// A base as a thin rectangular slab in the plane of its ring(s), running from the backbone
/// trace point `start` (C4' / P) past the glycosidic bond to the far edge of the base.
/// Vertices carry the C1' atom (the residue's color; picking lands on the residue).
fn addBaseSlab(gpa: std.mem.Allocator, mesh: *Mesh, s: *const Source, r: *const structure.Residue, start: Vec3, trace_atom: u32, opts: Options) !void {
    const names: []const []const u8 = if (findAtom(s, r, "N9") != null) &purine_ring else &pyrimidine_ring;
    var ring: [9]Vec3 = undefined;
    var n: usize = 0;
    for (names) |nm| if (findAtom(s, r, nm)) |i| {
        ring[n] = posOf(s, i);
        n += 1;
    };
    if (n < 5) return;
    var center: Vec3 = .{ 0, 0, 0 };
    for (ring[0..n]) |p| center += p;
    center = math.scale(center, 1.0 / @as(f32, @floatFromInt(n)));
    // plane normal: sum of the cross products around the ring (robust to a missing atom)
    var normal: Vec3 = .{ 0, 0, 0 };
    for (0..n) |i| normal += math.cross(ring[i] - center, ring[(i + 1) % n] - center);
    if (math.length(normal) < 1e-4) return;
    normal = math.normalize(normal);
    const c1: u32 = findAtom(s, r, "C1'") orelse trace_atom;
    const glyco = posOf(s, c1);
    var axis = center - glyco;
    axis -= math.scale(normal, math.dot(axis, normal));
    if (math.length(axis) < 1e-3) return;
    axis = math.normalize(axis);
    const across = math.normalize(math.cross(normal, axis));
    var far: f32 = 0;
    var half_w: f32 = 0;
    for (ring[0..n]) |p| {
        far = @max(far, math.dot(p - center, axis));
        half_w = @max(half_w, @abs(math.dot(p - center, across)));
    }
    const end = center + math.scale(axis, far + 0.2);
    half_w = half_w * 0.75; // a little narrower than the ring so neighbouring slabs stay apart
    const ht = opts.ladder_thickness / 2;
    // the slab starts inside the backbone tube so it never floats
    const dir = end - start;
    if (math.length(dir) < 1e-3) return;
    const corners = [8]Vec3{
        start - math.scale(across, half_w) - math.scale(normal, ht),
        start + math.scale(across, half_w) - math.scale(normal, ht),
        start + math.scale(across, half_w) + math.scale(normal, ht),
        start - math.scale(across, half_w) + math.scale(normal, ht),
        end - math.scale(across, half_w) - math.scale(normal, ht),
        end + math.scale(across, half_w) - math.scale(normal, ht),
        end + math.scale(across, half_w) + math.scale(normal, ht),
        end - math.scale(across, half_w) + math.scale(normal, ht),
    };
    // faces: (corner indices, outward normal)
    const faces = [6]struct { i: [4]u8, nrm: Vec3 }{
        .{ .i = .{ 3, 2, 6, 7 }, .nrm = normal },
        .{ .i = .{ 0, 4, 5, 1 }, .nrm = -normal },
        .{ .i = .{ 1, 5, 6, 2 }, .nrm = across },
        .{ .i = .{ 0, 3, 7, 4 }, .nrm = -across },
        .{ .i = .{ 4, 7, 6, 5 }, .nrm = math.normalize(dir) },
        .{ .i = .{ 0, 1, 2, 3 }, .nrm = -math.normalize(dir) },
    };
    for (faces) |f| {
        const base: u32 = @intCast(mesh.vertices.items.len);
        for (f.i) |ci| {
            const p = corners[ci];
            try mesh.vertices.append(gpa, .{ .pos = .{ p[0], p[1], p[2] }, .normal = .{ f.nrm[0], f.nrm[1], f.nrm[2] }, .atom = c1 });
        }
        try mesh.indices.appendSlice(gpa, &.{ base, base + 1, base + 2, base, base + 2, base + 3 });
    }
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
    /// Edge pipe radius (barbell) or corner radius (rounded); 0 for oval/round.
    pipe: f32,
};

/// Weight of the turning angle against the arc length when placing ring vertices: a circle
/// stays uniform, while a ribbon spends most of its vertices on the rounded edges (where the
/// silhouette and shading bend) instead of the flat faces.
const turn_weight: f32 = 1.5;

/// Resample a closed outline polyline into `n` points, starting at +x. Points are spread by
/// arc length plus turning angle (`turn_weight`), so corners get dense vertices.
fn resample(outline: []const ProfilePoint, out: []ProfilePoint) void {
    const n = out.len;
    const m = outline.len;
    var length: f32 = 0;
    var turning: f32 = 0;
    for (0..m) |i| {
        length += segLen(outline, i);
        turning += segTurn(outline, i);
    }
    const total = 1.0 + turn_weight;
    var seg: usize = 0;
    var seg_start: f32 = 0;
    var seg_len = segMeasure(outline, 0, length, turning);
    for (0..n) |k| {
        const target = total * @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(n));
        while (seg_start + seg_len < target and seg + 1 < m) {
            seg_start += seg_len;
            seg += 1;
            seg_len = segMeasure(outline, seg, length, turning);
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

/// Angle between the outward normals at the ends of segment `i` (how much the outline turns).
fn segTurn(outline: []const ProfilePoint, i: usize) f32 {
    const a = outline[i];
    const b = outline[(i + 1) % outline.len];
    return std.math.acos(std.math.clamp(a.nx * b.nx + a.ny * b.ny, -1, 1));
}

/// Normalized measure of segment `i`: its share of the perimeter plus its share of the turning.
fn segMeasure(outline: []const ProfilePoint, i: usize, length: f32, turning: f32) f32 {
    const by_len = if (length > 1e-9) segLen(outline, i) / length else 0;
    const by_turn = if (turning > 1e-9) segTurn(outline, i) / turning else 0;
    return by_len + turn_weight * by_turn;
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
    if (xs == .rounded or sec.pipe <= 1e-4) {
        // rounded rectangle; `pipe` carries the corner radius here (ht = fully round edges)
        const r = std.math.clamp(sec.pipe, 0.02, @min(sec.ht, sec.hw));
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

    /// Cache slot holding the ring of `sec` (computing it on a miss). A miss in a full cache
    /// evicts the oldest slot, but never `keep`: a ring the caller still reads (emitRing blends
    /// two rings; evicting the first while fetching the second freed memory it was about to use,
    /// which crashed on structures whose tapering strands produce many distinct sections).
    fn cacheSlot(e: *Extruder, sec: Section, keep: ?usize) !usize {
        for (e.cache[0..e.cache_len], 0..) |c, i| if (std.meta.eql(c.sec, sec)) return i;
        const ring_mem = try e.gpa.alloc(ProfilePoint, e.opts.ring);
        e.ring(sec, ring_mem);
        if (e.cache_len < e.cache.len) {
            const i = e.cache_len;
            e.cache[i] = .{ .sec = sec, .ring = ring_mem };
            e.cache_len += 1;
            return i;
        }
        if (keep != null and e.cache_next == keep.?) e.cache_next = (e.cache_next + 1) % e.cache.len;
        const i = e.cache_next;
        e.gpa.free(e.cache[i].ring);
        e.cache[i] = .{ .sec = sec, .ring = ring_mem };
        e.cache_next = (i + 1) % e.cache.len;
        return i;
    }

    fn ring(e: *Extruder, sec: Section, out: []ProfilePoint) void {
        var buf: [outline_max]ProfilePoint = undefined;
        const outline = outlineOf(sec, e.opts.xsection, &buf);
        resample(outline, out);
    }

    /// Section parameters of residue `i` at trace parameter `u` (residue units):
    /// helix/strand ribbons, coil tubes, and the arrow head of a strand's last residue.
    fn sectionAt(e: *const Extruder, pts: []const Point, arrow_start: []const f32, arrow_end: []const f32, i: usize, u: f32) Section {
        const o = e.opts;
        const pt = pts[i];
        if (pt.nucleic) return .{ .shape = .round, .hw = o.nucleic_radius, .ht = o.nucleic_radius, .pipe = 0 };
        const barbell = o.xsection == .barbell;
        const helix_edge: f32 = if (barbell) o.pipe_radius else o.thickness / 2;
        const strand_edge: f32 = if (barbell) o.pipe_radius else o.strand_corner;
        switch (pt.ss) {
            .helix => return .{ .shape = .ribbon, .hw = o.helix_width / 2, .ht = o.thickness / 2, .pipe = helix_edge },
            .strand => {
                if (u < arrow_start[i]) return .{ .shape = .ribbon, .hw = o.strand_width / 2, .ht = o.thickness / 2, .pipe = strand_edge };
                // arrow head: linear taper from the wide base to a point (or to the following coil's radius)
                const f = std.math.clamp((u - arrow_start[i]) / @max(arrow_end[i] - arrow_start[i], 1e-3), 0, 1);
                const chain_end = i + 1 == pts.len;
                const tip_hw: f32 = if (chain_end) 0.03 else o.coil_radius;
                const tip_ht: f32 = if (chain_end) o.thickness / 2 else o.coil_radius;
                const hw = o.arrow_width / 2 + (tip_hw - o.arrow_width / 2) * f;
                const ht = o.thickness / 2 + (tip_ht - o.thickness / 2) * f;
                // the tip becomes a round tube of the coil's radius so the join is seamless
                const edge: f32 = if (barbell) @min(o.pipe_radius, hw) else strand_edge + (@min(hw, ht) - strand_edge) * f;
                return .{ .shape = .ribbon, .hw = hw, .ht = ht, .pipe = edge };
            },
            .none => return .{ .shape = .round, .hw = o.coil_radius, .ht = o.coil_radius, .pipe = 0 },
        }
    }

    /// Extrude one continuous trace.
    fn flush(e: *Extruder, mesh: *Mesh, pts_in: []Point) !void {
        if (pts_in.len < 2) return;
        const gpa = e.gpa;
        const opts = e.opts;
        const n = pts_in.len;
        const ring_n: usize = opts.ring;
        const samples: usize = opts.samples;

        // --- control positions: coils smoothed with weight 4, strands (and nucleic) with weight 2,
        // helices keep the true Cα path (one pass, as in the reference viewer)
        const ctrl = try gpa.alloc(Vec3, n);
        defer gpa.free(ctrl);
        for (pts_in, 0..) |pt, i| ctrl[i] = pt.pos;
        for (1..n - 1) |i| {
            const pt = pts_in[i];
            if (pt.ss == .helix) continue;
            if (opts.trace and pt.ss != .strand and !pt.nucleic) continue;
            const w: f32 = if (pt.ss == .strand or pt.nucleic) 2 else 4;
            ctrl[i] = math.scale(pts_in[i - 1].pos + math.scale(pt.pos, w) + pts_in[i + 1].pos, 1.0 / (w + 2));
        }

        // --- per-residue width directions: the O−Cα direction made perpendicular to the local
        // chain direction, carried over where missing, sign-aligned, then smoothed twice ([1 2 1])
        const nrm = try gpa.alloc(Vec3, n);
        defer gpa.free(nrm);
        const has = try gpa.alloc(bool, n);
        defer gpa.free(has);
        for (0..n) |i| {
            const c = @min(i, n - 2);
            const t = ctrl[c + 1] - ctrl[c];
            const v = pts_in[i].side;
            const perp = math.cross(math.cross(t, v), t);
            has[i] = pts_in[i].has_side and math.dot(perp, perp) > 1e-6;
            nrm[i] = if (has[i]) math.normalize(perp) else .{ 0, 0, 0 };
        }
        var first: ?usize = null;
        for (0..n) |i| if (has[i]) {
            first = i;
            break;
        };
        if (first == null) {
            const t = ctrl[1] - ctrl[0];
            var r = math.cross(t, .{ 0, 1, 0 });
            if (math.dot(r, r) < 1e-6) r = math.cross(t, .{ 1, 0, 0 });
            nrm[0] = math.normalize(r);
            has[0] = true;
            first = 0;
        }
        var i: usize = first.?;
        while (i > 0) : (i -= 1) nrm[i - 1] = nrm[i];
        for (first.? + 1..n) |k| {
            if (has[k]) continue;
            const c = @min(k, n - 2);
            const t = math.normalize(ctrl[c + 1] - ctrl[c]);
            var v = nrm[k - 1] - math.scale(t, math.dot(nrm[k - 1], t));
            if (math.dot(v, v) < 1e-8) v = nrm[k - 1];
            nrm[k] = math.normalize(v);
        }
        for (1..n) |k| if (math.dot(nrm[k], nrm[k - 1]) < 0) {
            nrm[k] = -nrm[k];
        };
        const tmp = try gpa.alloc(Vec3, n);
        defer gpa.free(tmp);
        for (0..2) |_| {
            @memcpy(tmp, nrm);
            for (1..n - 1) |k| {
                const v = tmp[k - 1] + math.scale(tmp[k], 2) + tmp[k + 1];
                if (math.dot(v, v) > 1e-8) nrm[k] = math.normalize(v);
            }
        }

        // --- interpolating uniform cubic B-spline through the control positions (C2 continuous):
        // solve the tridiagonal system (c[i-1] + 4 c[i] + c[i+1]) / 6 = ctrl[i] for the de Boor points
        const bs = try gpa.alloc(Vec3, n);
        defer gpa.free(bs);
        @memcpy(bs, ctrl);
        if (n > 2) {
            const uu = try gpa.alloc(f32, n);
            defer gpa.free(uu);
            const pp = try gpa.alloc(Vec3, n);
            defer gpa.free(pp);
            uu[0] = 0;
            pp[0] = ctrl[0];
            for (1..n - 1) |k| {
                const f = 4 - uu[k - 1];
                uu[k] = 1 / f;
                var rhs = math.scale(ctrl[k], 6) - pp[k - 1];
                if (k == n - 2) rhs = rhs - ctrl[n - 1];
                pp[k] = math.scale(rhs, 1 / f);
            }
            bs[n - 2] = pp[n - 2];
            var k: usize = n - 3;
            while (k >= 1) : (k -= 1) bs[k] = pp[k] - math.scale(bs[k + 1], uu[k]);
        }

        // --- arrow heads: from half a residue before a strand's last residue to half a residue after it
        const arrow_start = try gpa.alloc(f32, n);
        defer gpa.free(arrow_start);
        const arrow_end = try gpa.alloc(f32, n);
        defer gpa.free(arrow_end);
        @memset(arrow_start, 1e9);
        @memset(arrow_end, 1e9);
        {
            var k: usize = 0;
            while (k < n) {
                if (pts_in[k].ss != .strand or pts_in[k].nucleic) {
                    k += 1;
                    continue;
                }
                var last = k;
                while (last + 1 < n and pts_in[last + 1].ss == .strand) last += 1;
                const a_end = @min(@as(f32, @floatFromInt(last)) + 0.5, @as(f32, @floatFromInt(n - 1)));
                const a_start = @max(a_end - 1, @max(@as(f32, @floatFromInt(k)) - 0.5, 0));
                for (k..last + 1) |j| {
                    arrow_start[j] = a_start;
                    arrow_end[j] = a_end;
                }
                k = last + 1;
            }
        }

        // --- sample the spline: position, tangent, width direction (B-spline blend of residue
        // directions, re-orthogonalized), thickness direction
        const total = (n - 1) * samples + 1;
        const spos = try gpa.alloc(Vec3, total);
        defer gpa.free(spos);
        const stan = try gpa.alloc(Vec3, total);
        defer gpa.free(stan);
        const sx = try gpa.alloc(Vec3, total);
        defer gpa.free(sx);
        const sy = try gpa.alloc(Vec3, total);
        defer gpa.free(sy);
        const sspeed = try gpa.alloc(f32, total);
        defer gpa.free(sspeed);
        var prev_x: Vec3 = .{ 0, 0, 0 };
        for (0..total) |k| {
            const seg = @min(k / samples, n - 2);
            const t = @as(f32, @floatFromInt(k - seg * samples)) / @as(f32, @floatFromInt(samples));
            const t2 = t * t;
            const t3 = t2 * t;
            const v = 1 - t;
            // cubic B-spline basis and its derivative
            const b0 = v * v * v / 6;
            const b1 = (3 * t3 - 6 * t2 + 4) / 6;
            const b2 = (-3 * t3 + 3 * t2 + 3 * t + 1) / 6;
            const b3 = t3 / 6;
            const d0 = -v * v / 2;
            const d1 = (3 * t2 - 4 * t) / 2;
            const d2 = (-3 * t2 + 2 * t + 1) / 2;
            const d3 = t2 / 2;
            const c0 = deBoor(bs, @as(isize, @intCast(seg)) - 1);
            const c1 = deBoor(bs, @intCast(seg));
            const c2 = deBoor(bs, @as(isize, @intCast(seg)) + 1);
            const c3 = deBoor(bs, @as(isize, @intCast(seg)) + 2);
            spos[k] = math.scale(c0, b0) + math.scale(c1, b1) + math.scale(c2, b2) + math.scale(c3, b3);
            var tan = math.scale(c0, d0) + math.scale(c1, d1) + math.scale(c2, d2) + math.scale(c3, d3);
            const speed = math.length(tan);
            if (speed < 1e-6) tan = ctrl[seg + 1] - ctrl[seg] else tan = math.scale(tan, 1 / speed);
            tan = math.normalize(tan);
            sspeed[k] = @max(speed, 1e-4);
            const n0 = nrm[clampIdx(@as(isize, @intCast(seg)) - 1, n)];
            const n1 = nrm[seg];
            const n2 = nrm[clampIdx(@as(isize, @intCast(seg)) + 1, n)];
            const n3 = nrm[clampIdx(@as(isize, @intCast(seg)) + 2, n)];
            var x = math.scale(n0, b0) + math.scale(n1, b1) + math.scale(n2, b2) + math.scale(n3, b3);
            x = x - math.scale(tan, math.dot(x, tan));
            if (math.dot(x, x) < 1e-8) {
                x = prev_x - math.scale(tan, math.dot(prev_x, tan));
                if (math.dot(x, x) < 1e-8) x = math.cross(tan, .{ 0, 1, 0 });
            }
            x = math.normalize(x);
            prev_x = x;
            stan[k] = tan;
            sx[k] = x;
            sy[k] = math.normalize(math.cross(tan, x));
        }

        // --- extrude
        var prev_ring: ?u32 = null;
        var cap_done = false;
        for (0..total) |k| {
            const seg = @min(k / samples, n - 2);
            const u = @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(samples));
            const atom = if (u - @as(f32, @floatFromInt(seg)) < 0.5) pts_in[seg].atom else pts_in[seg + 1].atom;
            // a helix starts or ends exactly at this sample (residue boundary): emit the section
            // before and the section after at the same position and close the step with a flat
            // ring whose normals point along the trace, so the cut is a right angle
            const in_seg = k - seg * samples;
            const helix_cut = k > 0 and in_seg == samples / 2 and seg + 1 < n and
                pts_in[seg].ss != pts_in[seg + 1].ss and (pts_in[seg].ss == .helix or pts_in[seg + 1].ss == .helix) and
                pts_in[seg].nucleic == pts_in[seg + 1].nucleic;
            if (helix_cut) {
                const before = try e.emitRing(mesh, pts_in, arrow_start, arrow_end, spos[k], stan[k], sx[k], sy[k], sspeed[k], u - 1e-3, atom, 0, 0);
                if (prev_ring) |pr| try connectRings(gpa, mesh, pr, before, @intCast(ring_n));
                const after = try e.emitRing(mesh, pts_in, arrow_start, arrow_end, spos[k], stan[k], sx[k], sy[k], sspeed[k], u + 1e-3, atom, 0, 0);
                const widening = e.sectionAt(pts_in, arrow_start, arrow_end, seg + 1, u).hw > e.sectionAt(pts_in, arrow_start, arrow_end, seg, u).hw;
                try wallRings(gpa, mesh, before, after, @intCast(ring_n), if (widening) -stan[k] else stan[k]);
                prev_ring = after;
                continue;
            }
            // an arrow starts exactly at this sample: close the strand with a wide base ring
            const arrow_here = pts_in[@min(@as(usize, @intFromFloat(@round(u))), n - 1)].ss == .strand and
                @abs(u - arrow_start[@min(@as(usize, @intFromFloat(@round(u))), n - 1)]) < 1e-3 and k > 0;
            if (arrow_here) {
                const narrow = try e.emitRing(mesh, pts_in, arrow_start, arrow_end, spos[k], stan[k], sx[k], sy[k], sspeed[k], u - 1e-3, atom, 0, 0);
                if (prev_ring) |pr| try connectRings(gpa, mesh, pr, narrow, @intCast(ring_n));
                prev_ring = narrow;
            }
            const dw = e.widthSlope(pts_in, arrow_start, arrow_end, u, sspeed[k], samples);
            const ring_start = try e.emitRing(mesh, pts_in, arrow_start, arrow_end, spos[k], stan[k], sx[k], sy[k], sspeed[k], if (arrow_here) u + 1e-3 else u, atom, dw[0], dw[1]);
            if (prev_ring) |pr| {
                try connectRings(gpa, mesh, pr, ring_start, @intCast(ring_n));
            } else if (!cap_done) {
                try capRing(gpa, mesh, ring_start, @intCast(ring_n), -stan[k]);
                cap_done = true;
            }
            prev_ring = ring_start;
        }
        if (prev_ring) |pr| try capRing(gpa, mesh, pr, @intCast(ring_n), stan[total - 1]);
    }

    /// Blended section at trace parameter `u` (smoothstep between the two residues of the segment).
    fn sectionBlend(e: *Extruder, pts: []const Point, arrow_start: []const f32, arrow_end: []const f32, u: f32, out_a: *Section, out_b: *Section) f32 {
        const n = pts.len;
        const seg = @min(@as(usize, @intFromFloat(@max(u, 0))), n - 2);
        const w = u - @as(f32, @floatFromInt(seg));
        out_a.* = e.sectionAt(pts, arrow_start, arrow_end, seg, u);
        out_b.* = e.sectionAt(pts, arrow_start, arrow_end, seg + 1, u);
        const same = pts[seg].ss == pts[seg + 1].ss and pts[seg].nucleic == pts[seg + 1].nucleic;
        if (same) return if (w < 0.5) 0 else 1;
        // a helix starts and ends with a step (no taper); the strand arrow keeps its ramp
        if (pts[seg].ss == .helix or pts[seg + 1].ss == .helix) return if (w < 0.5) 0 else 1;
        return if (pts[seg].ss == .strand) smoothstep(0.5, 0.85, w) else smoothstep(0.2, 0.8, w);
    }

    /// d(half-width)/ds and d(half-thickness)/ds along the trace (tilts normals on tapering arrows).
    fn widthSlope(e: *Extruder, pts: []const Point, arrow_start: []const f32, arrow_end: []const f32, u: f32, speed: f32, samples: usize) [2]f32 {
        const n = pts.len;
        const eps: f32 = 0.02;
        const ua = @max(u - eps, 0);
        const ub = @min(u + eps, @as(f32, @floatFromInt(n - 1)));
        var a0: Section = undefined;
        var b0: Section = undefined;
        var a1: Section = undefined;
        var b1: Section = undefined;
        const f0 = e.sectionBlend(pts, arrow_start, arrow_end, ua, &a0, &b0);
        const f1 = e.sectionBlend(pts, arrow_start, arrow_end, ub, &a1, &b1);
        const hw0 = a0.hw * (1 - f0) + b0.hw * f0;
        const hw1 = a1.hw * (1 - f1) + b1.hw * f1;
        const ht0 = a0.ht * (1 - f0) + b0.ht * f0;
        const ht1 = a1.ht * (1 - f1) + b1.ht * f1;
        _ = samples;
        const ds = @max(ub - ua, 1e-6) * speed; // speed = |dP/du| in Å per residue unit
        return .{ (hw1 - hw0) / ds, (ht1 - ht0) / ds };
    }

    /// Emit one ring at trace parameter `u`; returns its first vertex index.
    fn emitRing(e: *Extruder, mesh: *Mesh, pts: []const Point, arrow_start: []const f32, arrow_end: []const f32, pos: Vec3, tan: Vec3, x: Vec3, y: Vec3, speed: f32, u: f32, atom: u32, dw: f32, dh: f32) !u32 {
        _ = speed;
        var sa: Section = undefined;
        var sb: Section = undefined;
        const f = e.sectionBlend(pts, arrow_start, arrow_end, u, &sa, &sb);
        const ia = try e.cacheSlot(sa, null);
        const ib = try e.cacheSlot(sb, ia);
        const ra = e.cache[ia].ring;
        const rb = e.cache[ib].ring;
        const ring_n = e.opts.ring;
        const start: u32 = @intCast(mesh.vertices.items.len);
        for (0..ring_n) |ri| {
            const pa = ra[ri];
            const pb = rb[ri];
            const px = pa.x * (1 - f) + pb.x * f;
            const py = pa.y * (1 - f) + pb.y * f;
            var nxp = pa.nx * (1 - f) + pb.nx * f;
            var nyp = pa.ny * (1 - f) + pb.ny * f;
            const nl = @sqrt(nxp * nxp + nyp * nyp);
            if (nl > 1e-6) {
                nxp /= nl;
                nyp /= nl;
            }
            const p = pos + math.scale(x, px) + math.scale(y, py);
            // where the section widens/narrows along the trace, tilt the normal (arrow taper)
            const tilt = @abs(nxp) * dw + @abs(nyp) * dh;
            const nv = math.normalize(math.scale(x, nxp) + math.scale(y, nyp) - math.scale(tan, tilt));
            try mesh.vertices.append(e.gpa, .{ .pos = .{ p[0], p[1], p[2] }, .normal = .{ nv[0], nv[1], nv[2] }, .atom = atom });
        }
        return start;
    }
};

fn smoothstep(a: f32, b: f32, t: f32) f32 {
    const r = std.math.clamp((t - a) / (b - a), 0, 1);
    return r * r * (3 - 2 * r);
}

fn clampIdx(i: isize, n: usize) usize {
    return @intCast(std.math.clamp(i, 0, @as(isize, @intCast(n)) - 1));
}

/// De Boor point with mirrored extrapolation beyond the ends (the curve then passes through them).
fn deBoor(bs: []const Vec3, i: isize) Vec3 {
    const n: isize = @intCast(bs.len);
    if (i < 0) return math.scale(bs[0], 2) - bs[1];
    if (i >= n) return math.scale(bs[bs.len - 1], 2) - bs[bs.len - 2];
    return bs[@intCast(i)];
}

fn connectRings(gpa: std.mem.Allocator, mesh: *Mesh, a: u32, b: u32, ring_n: u32) !void {
    for (0..ring_n) |ri| {
        const r0: u32 = @intCast(ri);
        const r1: u32 = @intCast((ri + 1) % ring_n);
        try mesh.indices.appendSlice(gpa, &.{ a + r0, b + r0, a + r1, a + r1, b + r0, b + r1 });
    }
}

/// Flat annulus between two rings at the same position (a step in the section): both rings are
/// duplicated with the normal `nrm_in` (along the trace) and connected.
fn wallRings(gpa: std.mem.Allocator, mesh: *Mesh, a: u32, b: u32, ring_n: u32, nrm_in: Vec3) !void {
    const nrm = math.normalize(nrm_in);
    const base_a: u32 = @intCast(mesh.vertices.items.len);
    for (0..ring_n) |ri| {
        const v = mesh.vertices.items[a + ri];
        try mesh.vertices.append(gpa, .{ .pos = v.pos, .normal = .{ nrm[0], nrm[1], nrm[2] }, .atom = v.atom });
    }
    const base_b: u32 = @intCast(mesh.vertices.items.len);
    for (0..ring_n) |ri| {
        const v = mesh.vertices.items[b + ri];
        try mesh.vertices.append(gpa, .{ .pos = v.pos, .normal = .{ nrm[0], nrm[1], nrm[2] }, .atom = v.atom });
    }
    try connectRings(gpa, mesh, base_a, base_b, ring_n);
}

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

test "DNA cartoon: a base slab per nucleotide" {
    const gpa = std.testing.allocator;
    var s = Structure.init(gpa);
    defer s.deinit();
    try pdb.parse(gpa, &s, fixtures.bna_pdb);
    @memset(s.atom_repr, .{ .cartoon = true });
    var with = try build(gpa, &s, .{});
    defer with.deinit(gpa);
    var without = try build(gpa, &s, .{ .ladders = false });
    defer without.deinit(gpa);
    // 24 nucleotides × 6 faces × 4 vertices
    try std.testing.expectEqual(@as(usize, 24 * 24), with.vertices.items.len - without.vertices.items.len);
    for (with.vertices.items) |v| {
        for (v.pos) |x| try std.testing.expect(std.math.isFinite(x));
        try std.testing.expect(v.atom < s.atomCount());
    }
}

test "crambin cartoon mesh" {
    const gpa = std.testing.allocator;
    var s = Structure.init(gpa);
    defer s.deinit();
    try pdb.parse(gpa, &s, fixtures.crn_pdb);
    @memset(s.atom_repr, .{ .cartoon = true });
    var mesh = try build(gpa, &s, .{});
    defer mesh.deinit(gpa);
    // 46 residues × 16 samples × 32 ring (+ caps, arrow bases) ≈ 24k vertices
    try std.testing.expect(mesh.vertices.items.len > 23000 and mesh.vertices.items.len < 28000);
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
    var rect = try build(gpa, &s, .{ .xsection = .barbell });
    defer rect.deinit(gpa);
    try std.testing.expect(oval.vertices.items.len == half.vertices.items.len and rect.vertices.items.len == half.vertices.items.len);
}

test "ring cache: fetching a second ring never evicts the one still in use" {
    const gpa = std.testing.allocator;
    var ext = Extruder.init(gpa, .{ .ring = 16 });
    defer ext.deinit();
    // fill every slot with a distinct section; the next eviction would take slot 0
    var secs: [ext.cache.len + 1]Section = undefined;
    for (&secs, 0..) |*sec, i| sec.* = .{ .shape = .ribbon, .hw = 1.0 + 0.1 * @as(f32, @floatFromInt(i)), .ht = 0.2, .pipe = 0 };
    for (secs[0..ext.cache.len]) |sec| _ = try ext.cacheSlot(sec, null);
    try std.testing.expectEqual(@as(usize, 0), ext.cache_next);
    const ia = try ext.cacheSlot(secs[0], null); // hit in slot 0, the eviction candidate
    try std.testing.expectEqual(@as(usize, 0), ia);
    const ib = try ext.cacheSlot(secs[ext.cache.len], ia); // miss: must not free slot 0
    try std.testing.expect(ib != ia);
    try std.testing.expect(std.meta.eql(ext.cache[ia].sec, secs[0]));
    try std.testing.expect(std.meta.eql(ext.cache[ib].sec, secs[ext.cache.len]));
    // the whole blend path on a long strand with a tapering arrow cycles the cache many times
    var pts: [40]Point = undefined;
    for (&pts, 0..) |*p, i| {
        const fi: f32 = @floatFromInt(i);
        p.* = .{ .pos = .{ fi * 3.3, 0, 0 }, .side = .{ 0, if (i % 2 == 0) 1 else -1, 0.2 }, .has_side = true, .ss = if (i % 10 < 7) .strand else .none, .atom = 0, .arrow = false, .nucleic = false };
        p.side = math.normalize(p.side);
    }
    var mesh: Mesh = .{};
    defer mesh.deinit(gpa);
    try ext.flush(&mesh, &pts);
    try std.testing.expect(mesh.vertices.items.len > 0);
}

test "ring widths never pinch along a strand" {
    // a straight strand with alternating carbonyl directions must keep its width everywhere
    const gpa = std.testing.allocator;
    var pts: [8]Point = undefined;
    for (&pts, 0..) |*p, i| {
        const fi: f32 = @floatFromInt(i);
        p.* = .{ .pos = .{ fi * 3.3, 0, 0 }, .side = .{ 0, if (i % 2 == 0) 1 else -1, 0.2 }, .has_side = true, .ss = .strand, .atom = 0, .arrow = false, .nucleic = false };
        p.side = math.normalize(p.side);
    }
    var mesh: Mesh = .{};
    defer mesh.deinit(gpa);
    var ext = Extruder.init(gpa, .{ .samples = 10, .ring = 24 });
    defer ext.deinit();
    try ext.flush(&mesh, &pts);
    // every ring (24 vertices) of the first 5 residues spans the full strand width
    const ring_n = 24;
    var k: usize = 0;
    while (k < 5 * 10) : (k += 1) {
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
