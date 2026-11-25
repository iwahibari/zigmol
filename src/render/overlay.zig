//! Extra geometry from plugins (`zm_add_geometry`): lines, spheres and triangle
//! lists turned into one colored triangle mesh that the renderer draws into
//! the G-buffer alongside the molecule (so AO and outlines apply).
const std = @import("std");
const math = @import("math.zig");
const Vec3 = math.Vec3;

pub const Vertex = extern struct {
    pos: [3]f32,
    normal: [3]f32,
    color: u32,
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

pub const Kind = enum { lines, spheres, triangles };

/// Radius of plugin lines (Å).
pub const line_radius: f32 = 0.08;

pub fn addBatch(gpa: std.mem.Allocator, mesh: *Mesh, kind: Kind, data: []const f32, color: u32) !void {
    switch (kind) {
        .lines => {
            var i: usize = 0;
            while (i + 6 <= data.len) : (i += 6) try addCylinder(gpa, mesh, .{ data[i], data[i + 1], data[i + 2] }, .{ data[i + 3], data[i + 4], data[i + 5] }, line_radius, color);
        },
        .spheres => {
            var i: usize = 0;
            while (i + 4 <= data.len) : (i += 4) try addSphere(gpa, mesh, .{ data[i], data[i + 1], data[i + 2] }, data[i + 3], color);
        },
        .triangles => {
            var i: usize = 0;
            while (i + 9 <= data.len) : (i += 9) {
                const a: Vec3 = .{ data[i], data[i + 1], data[i + 2] };
                const b: Vec3 = .{ data[i + 3], data[i + 4], data[i + 5] };
                const cc: Vec3 = .{ data[i + 6], data[i + 7], data[i + 8] };
                var n = math.cross(b - a, cc - a);
                if (math.dot(n, n) < 1e-12) n = .{ 0, 0, 1 };
                n = math.normalize(n);
                const base: u32 = @intCast(mesh.vertices.items.len);
                for ([_]Vec3{ a, b, cc }) |p| try mesh.vertices.append(gpa, .{ .pos = .{ p[0], p[1], p[2] }, .normal = .{ n[0], n[1], n[2] }, .color = color });
                try mesh.indices.appendSlice(gpa, &.{ base, base + 1, base + 2 });
            }
        },
    }
}

/// Dashed line from `a` to `b` (dash/gap lengths in Å).
pub fn addDashes(gpa: std.mem.Allocator, mesh: *Mesh, a: Vec3, b: Vec3, r: f32, dash: f32, gap: f32, color: u32) !void {
    const total = math.length(b - a);
    if (total < 1e-4) return;
    const dir = (b - a) / @as(Vec3, @splat(total));
    var t: f32 = 0;
    while (t < total) : (t += dash + gap) {
        const t1 = @min(t + dash, total);
        try addCylinder(gpa, mesh, a + math.scale(dir, t), a + math.scale(dir, t1), r, color);
    }
}

/// Six-sided prism from `a` to `b`.
pub fn addCylinder(gpa: std.mem.Allocator, mesh: *Mesh, a: Vec3, b: Vec3, r: f32, color: u32) !void {
    const axis = b - a;
    if (math.dot(axis, axis) < 1e-10) return;
    const t = math.normalize(axis);
    var x = math.cross(t, .{ 0, 0, 1 });
    if (math.dot(x, x) < 1e-6) x = math.cross(t, .{ 0, 1, 0 });
    x = math.normalize(x);
    const y = math.cross(t, x);
    const sides = 6;
    const base: u32 = @intCast(mesh.vertices.items.len);
    for (0..sides) |k| {
        const ang = 2.0 * std.math.pi * @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(sides));
        const n = math.scale(x, @cos(ang)) + math.scale(y, @sin(ang));
        const pa = a + math.scale(n, r);
        const pb = b + math.scale(n, r);
        try mesh.vertices.append(gpa, .{ .pos = .{ pa[0], pa[1], pa[2] }, .normal = .{ n[0], n[1], n[2] }, .color = color });
        try mesh.vertices.append(gpa, .{ .pos = .{ pb[0], pb[1], pb[2] }, .normal = .{ n[0], n[1], n[2] }, .color = color });
    }
    for (0..sides) |k| {
        const k0: u32 = @intCast(k);
        const k1: u32 = @intCast((k + 1) % sides);
        try mesh.indices.appendSlice(gpa, &.{ base + 2 * k0, base + 2 * k0 + 1, base + 2 * k1, base + 2 * k1, base + 2 * k0 + 1, base + 2 * k1 + 1 });
    }
}

/// UV sphere with 8 × 6 segments.
fn addSphere(gpa: std.mem.Allocator, mesh: *Mesh, center: Vec3, r: f32, color: u32) !void {
    const seg: usize = 8;
    const rings: usize = 6;
    const base: u32 = @intCast(mesh.vertices.items.len);
    for (0..rings + 1) |i| {
        const phi = std.math.pi * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(rings));
        for (0..seg) |j| {
            const th = 2.0 * std.math.pi * @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(seg));
            const n: Vec3 = .{ @sin(phi) * @cos(th), @cos(phi), @sin(phi) * @sin(th) };
            const p = center + math.scale(n, r);
            try mesh.vertices.append(gpa, .{ .pos = .{ p[0], p[1], p[2] }, .normal = .{ n[0], n[1], n[2] }, .color = color });
        }
    }
    for (0..rings) |i| for (0..seg) |j| {
        const a: u32 = @intCast(i * seg + j);
        const b: u32 = @intCast(i * seg + (j + 1) % seg);
        const cc: u32 = @intCast((i + 1) * seg + j);
        const d: u32 = @intCast((i + 1) * seg + (j + 1) % seg);
        try mesh.indices.appendSlice(gpa, &.{ base + a, base + cc, base + b, base + b, base + cc, base + d });
    };
}

test "overlay batches produce triangle meshes" {
    const gpa = std.testing.allocator;
    var m: Mesh = .{};
    defer m.deinit(gpa);
    try addBatch(gpa, &m, .lines, &.{ 0, 0, 0, 1, 0, 0, 5, 5, 5, 5, 6, 5 }, 0xff0000ff);
    try std.testing.expectEqual(@as(usize, 24), m.vertices.items.len);
    try addBatch(gpa, &m, .spheres, &.{ 0, 0, 0, 1.5 }, 0xff00ff00);
    try addBatch(gpa, &m, .triangles, &.{ 0, 0, 0, 1, 0, 0, 0, 1, 0 }, 0xffffffff);
    try std.testing.expect(m.indices.items.len % 3 == 0);
    for (m.indices.items) |i| try std.testing.expect(i < m.vertices.items.len);
}
