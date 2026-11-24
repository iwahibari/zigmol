//! Scene state: open structures, the shared selection, the camera and the
//! dirty flags the renderer uses to re-upload only what changed. Only the main
//! thread writes here (docs/SPEC.md §4).
const std = @import("std");
const structure = @import("structure.zig");
const Structure = structure.Structure;
const elements = @import("elements.zig");
const Camera = @import("../render/camera.zig").Camera;
const math = @import("../render/math.zig");

pub const Dirty = struct {
    /// Representation or bonds changed: rebuild instance lists.
    geometry: bool = false,
    colors: bool = false,
    coords: bool = false,
    /// A model was added or removed.
    models: bool = false,
};

/// Chain palette (first two are the mock's chain A/B colors).
pub const chain_palette = [_][3]u8{
    .{ 0xf0, 0x8a, 0x7e }, .{ 0x7b, 0x74, 0xf0 }, .{ 0x5f, 0xc8, 0x8f }, .{ 0xf0, 0xc0, 0x5a }, .{ 0x66, 0xc2, 0xe8 },
    .{ 0xe0, 0x87, 0xd6 }, .{ 0xb8, 0xd4, 0x5a }, .{ 0xf0, 0xa0, 0x66 }, .{ 0x8c, 0xa0, 0xf0 }, .{ 0x5a, 0xd4, 0xc0 },
};

pub const accent = [3]u8{ 0xf5, 0xc8, 0x4c };

pub const Scene = struct {
    gpa: std.mem.Allocator,
    models: std.ArrayList(*Structure) = .empty,
    camera: Camera = .{},
    dirty: Dirty = .{},

    pub fn init(gpa: std.mem.Allocator) Scene {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Scene) void {
        for (self.models.items) |m| {
            m.deinit();
            self.gpa.destroy(m);
        }
        self.models.deinit(self.gpa);
    }

    /// Take ownership of a parsed structure, apply default style and fit the camera.
    pub fn addModel(self: *Scene, s: *Structure, default_repr: structure.Repr) !void {
        try self.models.append(self.gpa, s);
        applyDefaultStyle(s, default_repr);
        self.dirty.models = true;
        self.fitCamera();
    }

    pub fn closeAll(self: *Scene) void {
        for (self.models.items) |m| {
            m.deinit();
            self.gpa.destroy(m);
        }
        self.models.clearRetainingCapacity();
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

    pub fn fitCamera(self: *Scene) void {
        if (self.models.items.len == 0) return;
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
        self.camera.fit(center, @max(@sqrt(r2), 2.0));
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
    pub fn displayColors(self: *const Scene, gpa: std.mem.Allocator, model: usize) ![][4]u8 {
        const m = self.models.items[model];
        const out = try gpa.alloc([4]u8, m.atomCount());
        @memcpy(out, m.atom_color);
        var it = m.selected.iterator(.{});
        while (it.next()) |i| {
            inline for (0..3) |k| out[i][k] = @intCast((@as(u16, m.atom_color[i][k]) + @as(u16, accent[k]) * 2) / 3);
        }
        return out;
    }
};

/// Default look: element colors with carbons in the chain color; representation per SPEC
/// (sticks for everything; large structures fall back to lines).
pub fn applyDefaultStyle(s: *Structure, repr: structure.Repr) void {
    for (0..s.atomCount()) |i| {
        const z = s.atom_element[i];
        var col = elements.info(z).color;
        if (z == 6) {
            const chain = s.residueOfAtom(i).chain;
            col = chain_palette[chain % chain_palette.len];
        }
        s.atom_color[i] = .{ col[0], col[1], col[2], 255 };
        s.atom_repr[i] = repr;
    }
}

pub fn defaultReprFor(atom_count: usize) structure.Repr {
    return if (atom_count > 500_000) .{ .lines = true } else .{ .sticks = true };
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
    applyDefaultStyle(&s, .{ .sticks = true });
    try std.testing.expectEqual(chain_palette[0][0], s.atom_color[0][0]);
    try std.testing.expectEqual(@as(u8, 0x30), s.atom_color[1][0]);
    try std.testing.expect(s.atom_repr[0].sticks);
}
