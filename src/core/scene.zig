//! Scene state: open structures, the shared selection, the camera and the
//! dirty flags the renderer uses to re-upload only what changed. Only the main
//! thread writes here (docs/SPEC.md §4).
const std = @import("std");
const structure = @import("structure.zig");
const Structure = structure.Structure;
const schemes = @import("schemes.zig");
const Camera = @import("../render/camera.zig").Camera;
const math = @import("../render/math.zig");

pub const Dirty = struct {
    /// Representation or bonds changed: rebuild instance lists.
    geometry: bool = false,
    /// Measurements (distances, hydrogen bonds) changed: rebuild their dashes and labels.
    measures: bool = false,
    colors: bool = false,
    coords: bool = false,
    /// A model was added or removed.
    models: bool = false,
    /// Label flags changed: rebuild the label quads.
    labels: bool = false,
};

/// Selection highlight in the 3D view (vivid green; the UI uses the same color, theme.selection).
/// The theme's structure.selection replaces it (ui/theme_file.zig).
pub const default_accent = [3]u8{ 0x39, 0xff, 0x14 };
pub var accent: [3]u8 = default_accent;

pub const Quality = enum { low, medium, high };
pub const Lighting = enum { full, soft, flat };

/// Session-only view settings changed by the `set` command (docs/SPEC.md §5:
/// `set` affects the session, `setting` persists). Projection lives in the camera.
pub const ViewSettings = struct {
    bg: [3]u8 = .{ 0, 0, 0 },
    /// Effects are off until the user turns them on (`set outline on`, the view panel, preset 4).
    outline: bool = false,
    ambient_occlusion: bool = false,
    depth_cue: bool = false,
    shadows: bool = false,
    quality: Quality = .high,
    lighting: Lighting = .full,
    /// Cartoon cross-section style and scale (see `set cartoon`).
    cartoon_xsection: @import("../render/cartoon.zig").Xsection = .rounded,
    cartoon_width: f32 = 1.0,
    cartoon_thickness: f32 = 1.0,
    cartoon_pipe: f32 = 1.0,
    /// Coils and helices through the Cα atoms (false: coils smoothed too; strands always are).
    cartoon_trace: bool = true,
    /// Effect parameters (`set ao strength|radius`, `set outline width|color`, `set depthcue strength`,
    /// `set shadows strength`): how dark the occlusion gets (0–2) and how far it reaches (Å), the
    /// line width (px) and color (sRGB), how much distant atoms fade (0–1), how dark the shadows are (0–1).
    ao_radius: f32 = 5.0,
    ao_strength: f32 = 1.0,
    outline_width: f32 = 1.0,
    outline_color: [3]u8 = .{ 10, 11, 13 },
    depth_cue_strength: f32 = 0.5,
    shadow_strength: f32 = 1.0,
    /// HUD for figures: a color bar for the last gradient scheme, a scale bar in Å.
    legend: bool = false,
    scale_bar: bool = false,
    /// Multiplier of the glow halo (`set glow`), 0 disables it.
    glow_strength: f32 = 1.0,
};

pub const MeasureKind = enum { distance, angle, dihedral, hbond };

/// An atom reference across models.
pub const AtomRef = struct { model: u32, atom: u32 };

/// A measurement drawn in the 3D view (docs/SPEC.md M6): dashes between the
/// atoms and, for distances/angles, the value as a label.
pub const Measure = struct {
    kind: MeasureKind,
    atoms: [4]AtomRef,
    n: u8,
    value: f32,
};

/// A free text label placed at a point (`label text "…"`), drawn like a measurement value.
pub const TextLabel = struct {
    pos: [3]f32,
    buf: [64]u8 = @splat(0),
    len: u8 = 0,

    pub fn text(self: *const TextLabel) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const Scene = struct {
    gpa: std.mem.Allocator,
    models: std.ArrayList(*Structure) = .empty,
    measures: std.ArrayList(Measure) = .empty,
    /// Free text labels; rebuilt with the measurements (dirty.measures).
    texts: std.ArrayList(TextLabel) = .empty,
    camera: Camera = .{},
    view: ViewSettings = .{},
    dirty: Dirty = .{},
    /// Last gradient color scheme applied (what `set legend on` shows).
    legend: ?schemes.LegendInfo = null,
    /// Representation for newly opened models (null = by size, see `defaultReprFor`).
    default_repr: ?structure.Repr = null,

    pub fn init(gpa: std.mem.Allocator) Scene {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Scene) void {
        for (self.models.items) |m| {
            m.deinit();
            self.gpa.destroy(m);
        }
        self.models.deinit(self.gpa);
        self.measures.deinit(self.gpa);
        self.texts.deinit(self.gpa);
    }

    /// Place `text` (truncated to 64 bytes) at `pos`.
    pub fn addText(self: *Scene, pos: [3]f32, text: []const u8) !void {
        var tl: TextLabel = .{ .pos = pos };
        tl.len = @intCast(@min(text.len, tl.buf.len));
        @memcpy(tl.buf[0..tl.len], text[0..tl.len]);
        try self.texts.append(self.gpa, tl);
        self.dirty.measures = true;
    }

    pub fn clearTexts(self: *Scene) usize {
        const n = self.texts.items.len;
        self.texts.clearRetainingCapacity();
        if (n > 0) self.dirty.measures = true;
        return n;
    }

    /// Recompute every measurement's value from the current coordinates (trajectory frames).
    pub fn refreshMeasures(self: *Scene) void {
        const analysis = @import("analysis.zig");
        const V = @Vector(3, f32);
        outer: for (self.measures.items) |*m| {
            var p: [4]V = undefined;
            for (m.atoms[0..m.n], 0..) |a, i| {
                if (a.model >= self.models.items.len or a.atom >= self.models.items[a.model].atomCount()) continue :outer;
                const q = self.models.items[a.model].atomPos(a.atom);
                p[i] = .{ q[0], q[1], q[2] };
            }
            m.value = switch (m.kind) {
                .distance, .hbond => if (m.n >= 2) analysis.distance(p[0], p[1]) else m.value,
                .angle => if (m.n >= 3) analysis.angle(p[0], p[1], p[2]) else m.value,
                .dihedral => if (m.n >= 4) analysis.dihedral(p[0], p[1], p[2], p[3]) else m.value,
            };
        }
        if (self.measures.items.len > 0) self.dirty.measures = true;
    }

    pub fn addMeasure(self: *Scene, m: Measure) !void {
        try self.measures.append(self.gpa, m);
        self.dirty.measures = true;
    }

    /// Remove measurements of one kind (null = all).
    pub fn clearMeasures(self: *Scene, kind: ?MeasureKind) usize {
        var removed: usize = 0;
        var i: usize = 0;
        while (i < self.measures.items.len) {
            if (kind == null or self.measures.items[i].kind == kind.?) {
                _ = self.measures.swapRemove(i);
                removed += 1;
            } else i += 1;
        }
        if (removed > 0) self.dirty.measures = true;
        return removed;
    }

    /// Drop measurements that reference model `index` and renumber the rest.
    fn dropMeasuresOf(self: *Scene, index: usize) void {
        var i: usize = 0;
        while (i < self.measures.items.len) {
            const m = &self.measures.items[i];
            var hit = false;
            for (m.atoms[0..m.n]) |a| if (a.model == index) {
                hit = true;
            };
            if (hit) {
                _ = self.measures.orderedRemove(i);
                continue;
            }
            for (m.atoms[0..m.n]) |*a| if (a.model > index) {
                a.model -= 1;
            };
            i += 1;
        }
        self.dirty.measures = true;
    }

    /// Take ownership of a parsed structure and apply the default style. The
    /// camera is fitted when this is the first model (later models keep the view).
    pub fn addModel(self: *Scene, s: *Structure) !usize {
        try self.models.append(self.gpa, s);
        applyDefaultStyle(s, self.default_repr);
        self.dirty.models = true;
        // every model refits the view: the clip range (camera.scene_radius) must cover the new
        // one too, else a structure far from the first is cut by the near / far planes
        self.fitCamera();
        return self.models.items.len - 1;
    }

    /// Close model `index`; later models shift down (`#3` becomes `#2`).
    pub fn removeModel(self: *Scene, index: usize) void {
        if (index >= self.models.items.len) return;
        self.dropMeasuresOf(index);
        const m = self.models.orderedRemove(index);
        m.deinit();
        self.gpa.destroy(m);
        self.dirty.models = true;
    }

    /// Model and local atom index of a global pick id (atoms numbered across models in order).
    pub fn locateAtom(self: *const Scene, global: u32) ?struct { model: usize, atom: u32 } {
        var base: u32 = 0;
        for (self.models.items, 0..) |m, i| {
            const n: u32 = @intCast(m.atomCount());
            if (global < base + n) return .{ .model = i, .atom = global - base };
            base += n;
        }
        return null;
    }

    pub fn closeAll(self: *Scene) void {
        for (self.models.items) |m| {
            m.deinit();
            self.gpa.destroy(m);
        }
        self.models.clearRetainingCapacity();
        self.measures.clearRetainingCapacity();
        self.texts.clearRetainingCapacity();
        self.dirty.measures = true;
        self.dirty.models = true;
    }

    pub fn atomCount(self: *const Scene) usize {
        var n: usize = 0;
        for (self.models.items) |m| n += m.atomCount();
        return n;
    }

    pub fn selectedCount(self: *const Scene) usize {
        var n: usize = 0;
        for (self.models.items) |m| n += m.selectedCount();
        return n;
    }

    /// Bounding sphere of every open model (center of the AABB, max distance).
    pub fn boundingSphere(self: *const Scene) struct { center: math.Vec3, radius: f32 } {
        if (self.models.items.len == 0) return .{ .center = .{ 0, 0, 0 }, .radius = 1 };
        var lo = math.vec3(std.math.inf(f32), std.math.inf(f32), std.math.inf(f32));
        var hi = -lo;
        for (self.models.items) |m| {
            const b = m.bounds();
            lo = @min(lo, @as(math.Vec3, b.min));
            hi = @max(hi, @as(math.Vec3, b.max));
        }
        const center = (lo + hi) * @as(math.Vec3, @splat(0.5));
        var r2: f32 = 0;
        for (self.models.items) |m| {
            const cc = m.coords();
            var i: usize = 0;
            while (i + 2 < cc.len) : (i += 3) {
                const d = math.vec3(cc[i], cc[i + 1], cc[i + 2]) - center;
                r2 = @max(r2, math.dot(d, d));
            }
        }
        return .{ .center = center, .radius = @max(@sqrt(r2), 2.0) };
    }

    pub fn fitCamera(self: *Scene) void {
        if (self.models.items.len == 0) return;
        const b = self.boundingSphere();
        self.camera.fit(b.center, b.radius);
    }

    /// Selection edit from a click. `add` keeps the current selection (Ctrl+click).
    pub fn clickSelect(self: *Scene, model: usize, atom: u32, add: bool) void {
        if (model >= self.models.items.len) return;
        if (!add) {
            for (self.models.items, 0..) |m, i| {
                if (i != model) m.selected.unsetAll();
            }
        }
        const m = self.models.items[model];
        if (add) {
            m.selected.toggle(atom);
        } else {
            const was = m.selected.isSet(atom) and m.selected.count() == 1;
            m.selected.unsetAll();
            if (!was) m.selected.set(atom);
        }
        self.dirty.colors = true;
    }

    pub fn clearSelection(self: *Scene) void {
        for (self.models.items) |m| m.selected.unsetAll();
        self.dirty.colors = true;
    }

    /// Colors as uploaded to the GPU: atom colors with selected atoms tinted by the accent.
    pub fn displayColors(self: *const Scene, gpa: std.mem.Allocator, model: usize, layer: structure.Layer) ![][4]u8 {
        const m = self.models.items[model];
        const out = try gpa.alloc([4]u8, m.atomCount());
        @memcpy(out, m.layerColors(layer));
        // labels keep their own color (an automatic entry has no color to tint)
        if (layer == .labels) return out;
        var it = m.selected.iterator(.{});
        while (it.next()) |i| {
            inline for (0..3) |k| out[i][k] = @intCast((@as(u16, m.atom_color[i][k]) + @as(u16, accent[k]) * 3) / 4);
        }
        return out;
    }
};

/// Default look (preset 1): chain colors with hetero atoms by element; polymers as
/// cartoon, ligands and ions as sticks, water hidden. Very large structures
/// (> 500k atoms) fall back to lines. `override` forces one representation (--repr).
pub fn applyDefaultStyle(s: *Structure, override: ?structure.Repr) void {
    _ = schemes.apply(s, null, .bychain);
    _ = schemes.apply(s, null, .byhetero);
    if (override) |r| {
        @memset(s.atom_repr, r);
        return;
    }
    if (s.atomCount() > 500_000) {
        @memset(s.atom_repr, .{ .lines = true });
        return;
    }
    for (s.residues) |r| {
        const repr: structure.Repr = if (r.is_standard) .{ .cartoon = true } else if (structure.isWater(r.compId())) .{} else .{ .sticks = true };
        @memset(s.atom_repr[r.atom_start .. r.atom_start + r.atom_count], repr);
    }
}

test "default style colors carbons by chain" {
    var s = Structure.init(std.testing.allocator);
    defer s.deinit();
    try s.allocAtoms(2, 1);
    var b = structure.Builder.init(std.testing.allocator, &s);
    defer b.deinit();
    try b.addAtom(.{ .name = "CA", .element = 6, .serial = 1, .chain = "A", .res_name = "ALA", .res_seq = 1, .ins_code = 0, .x = 0, .y = 0, .z = 0, .occupancy = 1, .bfactor = 0, .hetero = false });
    try b.addAtom(.{ .name = "N", .element = 7, .serial = 2, .chain = "A", .res_name = "ALA", .res_seq = 1, .ins_code = 0, .x = 1, .y = 0, .z = 0, .occupancy = 1, .bfactor = 0, .hetero = false });
    try b.finish();
    applyDefaultStyle(&s, null);
    try std.testing.expectEqual(schemes.chain_palette[0][0], s.atom_color[0][0]);
    try std.testing.expectEqual(@as(u8, 0x30), s.atom_color[1][0]);
    try std.testing.expect(s.atom_repr[0].cartoon);
    applyDefaultStyle(&s, .{ .sticks = true });
    try std.testing.expect(s.atom_repr[0].sticks);
}

test "locateAtom maps global pick ids to models" {
    const gpa = std.testing.allocator;
    var scene = Scene.init(gpa);
    defer scene.deinit();
    for (0..2) |_| {
        const s = try gpa.create(Structure);
        s.* = Structure.init(gpa);
        try s.allocAtoms(3, 1);
        var b = structure.Builder.init(gpa, s);
        defer b.deinit();
        for (0..3) |k| try b.addAtom(.{ .name = "CA", .element = 6, .serial = @intCast(k), .chain = "A", .res_name = "GLY", .res_seq = @intCast(k), .ins_code = 0, .x = @floatFromInt(k), .y = 0, .z = 0, .occupancy = 1, .bfactor = 0, .hetero = false });
        try b.finish();
        _ = try scene.addModel(s);
    }
    try std.testing.expectEqual(@as(usize, 1), scene.locateAtom(4).?.model);
    try std.testing.expectEqual(@as(u32, 1), scene.locateAtom(4).?.atom);
    try std.testing.expect(scene.locateAtom(6) == null);
    scene.removeModel(0);
    try std.testing.expectEqual(@as(usize, 1), scene.models.items.len);
}
