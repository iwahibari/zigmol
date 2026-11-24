//! Orbit camera: looks at `target` from `distance` along the rotated -z axis.
const std = @import("std");
const m = @import("math.zig");

pub const Camera = struct {
    target: m.Vec3 = .{ 0, 0, 0 },
    distance: f32 = 50,
    rot: m.Quat = .ident, // orientation of the camera frame (world = rot * camera)
    fov_y: f32 = std.math.degreesToRadians(30.0),
    ortho: bool = false,
    /// Radius of the scene, used to place the clip planes.
    scene_radius: f32 = 25,

    pub fn viewMatrix(c: *const Camera) m.Mat4 {
        // view = T(0,0,-d) * R^-1 * T(-target)
        const r_inv = c.rot.conj().toMat4();
        return m.mul(m.translation(.{ 0, 0, -c.distance }), m.mul(r_inv, m.translation(-c.target)));
    }

    pub fn near(c: *const Camera) f32 {
        return @max(c.distance - c.scene_radius * 1.5, 0.1);
    }

    pub fn far(c: *const Camera) f32 {
        return c.distance + c.scene_radius * 1.5 + 1.0;
    }

    pub fn projMatrix(c: *const Camera, aspect: f32) m.Mat4 {
        if (c.ortho) return m.orthographic(c.distance * @tan(c.fov_y / 2), aspect, c.near(), c.far());
        return m.perspective(c.fov_y, aspect, c.near(), c.far());
    }

    /// Rotate by mouse deltas (pixels); the structure turns about the target.
    pub fn orbit(c: *Camera, dx: f32, dy: f32) void {
        const k: f32 = 0.008;
        const up = c.rot.rotate(.{ 0, 1, 0 });
        const right = c.rot.rotate(.{ 1, 0, 0 });
        const qy = m.Quat.fromAxisAngle(up, -dx * k);
        const qx = m.Quat.fromAxisAngle(right, -dy * k);
        c.rot = qy.mulq(qx).mulq(c.rot).normalized();
    }

    /// Rotate about a screen axis (0 = x/right, 1 = y/up, 2 = z/viewing) by `angle` radians.
    pub fn turn(c: *Camera, axis: u2, angle: f32) void {
        const unit: m.Vec3 = switch (axis) {
            0 => .{ 1, 0, 0 },
            1 => .{ 0, 1, 0 },
            else => .{ 0, 0, 1 },
        };
        const world_axis = c.rot.rotate(unit);
        c.rot = m.Quat.fromAxisAngle(world_axis, angle).mulq(c.rot).normalized();
    }

    /// Rotate about the viewing axis.
    pub fn roll(c: *Camera, angle: f32) void {
        const fwd = c.rot.rotate(.{ 0, 0, 1 });
        c.rot = m.Quat.fromAxisAngle(fwd, angle).mulq(c.rot).normalized();
    }

    /// Pan by mouse deltas (pixels) given the viewport height (pixels).
    pub fn pan(c: *Camera, dx: f32, dy: f32, viewport_h: f32) void {
        const world_per_px = 2 * c.distance * @tan(c.fov_y / 2) / @max(viewport_h, 1);
        const right = c.rot.rotate(.{ 1, 0, 0 });
        const up = c.rot.rotate(.{ 0, 1, 0 });
        c.target = c.target - m.scale(right, dx * world_per_px) + m.scale(up, dy * world_per_px);
    }

    pub fn zoom(c: *Camera, factor: f32) void {
        c.distance = std.math.clamp(c.distance * factor, 0.5, 1.0e5);
    }

    pub fn fit(c: *Camera, center: m.Vec3, radius: f32) void {
        c.target = center;
        c.scene_radius = @max(radius, 1);
        c.distance = c.scene_radius / @sin(c.fov_y / 2) * 1.05;
    }

    /// Camera position in world space.
    pub fn eye(c: *const Camera) m.Vec3 {
        return c.target + c.rot.rotate(.{ 0, 0, c.distance });
    }
};

test "fit puts the whole sphere in view" {
    var c = Camera{};
    c.fit(.{ 1, 2, 3 }, 10);
    const e = c.eye();
    try std.testing.expectApproxEqAbs(@as(f32, 1), e[0], 1e-5);
    try std.testing.expect(c.distance > 10);
    const v = c.viewMatrix();
    const p = m.transformPoint(v, .{ 1, 2, 3 });
    try std.testing.expectApproxEqAbs(@as(f32, -c.distance), p[2], 1e-4);
}

test "orbit keeps distance" {
    var c = Camera{};
    c.fit(.{ 0, 0, 0 }, 5);
    c.orbit(100, -40);
    const e = c.eye();
    try std.testing.expectApproxEqAbs(c.distance, m.length(e), 1e-3);
}
