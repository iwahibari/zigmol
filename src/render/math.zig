//! Small linear algebra for the renderer: column-major 4x4 matrices (WebGPU
//! conventions, depth range 0..1), vectors and quaternions.
const std = @import("std");

pub const Vec3 = @Vector(3, f32);
pub const Vec4 = @Vector(4, f32);

pub fn vec3(x: f32, y: f32, z: f32) Vec3 {
    return .{ x, y, z };
}

pub fn dot(a: Vec3, b: Vec3) f32 {
    return @reduce(.Add, a * b);
}

pub fn cross(a: Vec3, b: Vec3) Vec3 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

pub fn length(a: Vec3) f32 {
    return @sqrt(dot(a, a));
}

pub fn normalize(a: Vec3) Vec3 {
    const l = length(a);
    return if (l > 0) a / @as(Vec3, @splat(l)) else a;
}

pub fn lerp3(a: Vec3, b: Vec3, t: f32) Vec3 {
    return a + scale(b - a, t);
}

pub fn scale(a: Vec3, s: f32) Vec3 {
    return a * @as(Vec3, @splat(s));
}

/// Column-major 4x4: m[col*4 + row].
pub const Mat4 = [16]f32;

pub const identity: Mat4 = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };

pub fn mul(a: Mat4, b: Mat4) Mat4 {
    var out: Mat4 = undefined;
    for (0..4) |col| {
        for (0..4) |row| {
            var s: f32 = 0;
            for (0..4) |k| s += a[k * 4 + row] * b[col * 4 + k];
            out[col * 4 + row] = s;
        }
    }
    return out;
}

pub fn translation(t: Vec3) Mat4 {
    var m = identity;
    m[12] = t[0];
    m[13] = t[1];
    m[14] = t[2];
    return m;
}

pub fn transformPoint(m: Mat4, p: Vec3) Vec3 {
    const x = m[0] * p[0] + m[4] * p[1] + m[8] * p[2] + m[12];
    const y = m[1] * p[0] + m[5] * p[1] + m[9] * p[2] + m[13];
    const z = m[2] * p[0] + m[6] * p[1] + m[10] * p[2] + m[14];
    return .{ x, y, z };
}

/// General 4x4 inverse (cofactor expansion); returns identity for singular matrices.
pub fn inverse(m: Mat4) Mat4 {
    var inv: Mat4 = undefined;
    inv[0] = m[5] * m[10] * m[15] - m[5] * m[11] * m[14] - m[9] * m[6] * m[15] + m[9] * m[7] * m[14] + m[13] * m[6] * m[11] - m[13] * m[7] * m[10];
    inv[4] = -m[4] * m[10] * m[15] + m[4] * m[11] * m[14] + m[8] * m[6] * m[15] - m[8] * m[7] * m[14] - m[12] * m[6] * m[11] + m[12] * m[7] * m[10];
    inv[8] = m[4] * m[9] * m[15] - m[4] * m[11] * m[13] - m[8] * m[5] * m[15] + m[8] * m[7] * m[13] + m[12] * m[5] * m[11] - m[12] * m[7] * m[9];
    inv[12] = -m[4] * m[9] * m[14] + m[4] * m[10] * m[13] + m[8] * m[5] * m[14] - m[8] * m[6] * m[13] - m[12] * m[5] * m[10] + m[12] * m[6] * m[9];
    inv[1] = -m[1] * m[10] * m[15] + m[1] * m[11] * m[14] + m[9] * m[2] * m[15] - m[9] * m[3] * m[14] - m[13] * m[2] * m[11] + m[13] * m[3] * m[10];
    inv[5] = m[0] * m[10] * m[15] - m[0] * m[11] * m[14] - m[8] * m[2] * m[15] + m[8] * m[3] * m[14] + m[12] * m[2] * m[11] - m[12] * m[3] * m[10];
    inv[9] = -m[0] * m[9] * m[15] + m[0] * m[11] * m[13] + m[8] * m[1] * m[15] - m[8] * m[3] * m[13] - m[12] * m[1] * m[11] + m[12] * m[3] * m[9];
    inv[13] = m[0] * m[9] * m[14] - m[0] * m[10] * m[13] - m[8] * m[1] * m[14] + m[8] * m[2] * m[13] + m[12] * m[1] * m[10] - m[12] * m[2] * m[9];
    inv[2] = m[1] * m[6] * m[15] - m[1] * m[7] * m[14] - m[5] * m[2] * m[15] + m[5] * m[3] * m[14] + m[13] * m[2] * m[7] - m[13] * m[3] * m[6];
    inv[6] = -m[0] * m[6] * m[15] + m[0] * m[7] * m[14] + m[4] * m[2] * m[15] - m[4] * m[3] * m[14] - m[12] * m[2] * m[7] + m[12] * m[3] * m[6];
    inv[10] = m[0] * m[5] * m[15] - m[0] * m[7] * m[13] - m[4] * m[1] * m[15] + m[4] * m[3] * m[13] + m[12] * m[1] * m[7] - m[12] * m[3] * m[5];
    inv[14] = -m[0] * m[5] * m[14] + m[0] * m[6] * m[13] + m[4] * m[1] * m[14] - m[4] * m[2] * m[13] - m[12] * m[1] * m[6] + m[12] * m[2] * m[5];
    inv[3] = -m[1] * m[6] * m[11] + m[1] * m[7] * m[10] + m[5] * m[2] * m[11] - m[5] * m[3] * m[10] - m[9] * m[2] * m[7] + m[9] * m[3] * m[6];
    inv[7] = m[0] * m[6] * m[11] - m[0] * m[7] * m[10] - m[4] * m[2] * m[11] + m[4] * m[3] * m[10] + m[8] * m[2] * m[7] - m[8] * m[3] * m[6];
    inv[11] = -m[0] * m[5] * m[11] + m[0] * m[7] * m[9] + m[4] * m[1] * m[11] - m[4] * m[3] * m[9] - m[8] * m[1] * m[7] + m[8] * m[3] * m[5];
    inv[15] = m[0] * m[5] * m[10] - m[0] * m[6] * m[9] - m[4] * m[1] * m[10] + m[4] * m[2] * m[9] + m[8] * m[1] * m[6] - m[8] * m[2] * m[5];
    const det = m[0] * inv[0] + m[1] * inv[4] + m[2] * inv[8] + m[3] * inv[12];
    if (@abs(det) < 1e-20) return identity;
    const inv_det = 1.0 / det;
    for (&inv) |*v| v.* *= inv_det;
    return inv;
}

test "inverse of a perspective matrix" {
    const p = perspective(0.8, 1.5, 1.0, 100.0);
    const inv = inverse(p);
    const id = mul(p, inv);
    for (0..16) |i| {
        const expect: f32 = if (i % 5 == 0) 1 else 0;
        try std.testing.expectApproxEqAbs(expect, id[i], 1e-4);
    }
}

/// Full homogeneous transform (x, y, z, w) of a point.
pub fn transformPoint4(m: Mat4, p: Vec3) [4]f32 {
    return .{
        m[0] * p[0] + m[4] * p[1] + m[8] * p[2] + m[12],
        m[1] * p[0] + m[5] * p[1] + m[9] * p[2] + m[13],
        m[2] * p[0] + m[6] * p[1] + m[10] * p[2] + m[14],
        m[3] * p[0] + m[7] * p[1] + m[11] * p[2] + m[15],
    };
}

/// Perspective projection, right-handed, camera looking down -z, depth 0..1.
pub fn perspective(fov_y: f32, aspect: f32, near: f32, far: f32) Mat4 {
    const f = 1.0 / @tan(fov_y / 2.0);
    var m: Mat4 = @splat(0);
    m[0] = f / aspect;
    m[5] = f;
    m[10] = far / (near - far);
    m[11] = -1;
    m[14] = near * far / (near - far);
    return m;
}

/// Orthographic projection with half-height `h`, depth 0..1.
pub fn orthographic(h: f32, aspect: f32, near: f32, far: f32) Mat4 {
    var m: Mat4 = @splat(0);
    m[0] = 1.0 / (h * aspect);
    m[5] = 1.0 / h;
    m[10] = 1.0 / (near - far);
    m[14] = near / (near - far);
    m[15] = 1;
    return m;
}

pub const Quat = struct {
    x: f32 = 0,
    y: f32 = 0,
    z: f32 = 0,
    w: f32 = 1,

    pub const ident: Quat = .{};

    pub fn fromAxisAngle(axis: Vec3, angle: f32) Quat {
        const a = normalize(axis);
        const s = @sin(angle / 2);
        return .{ .x = a[0] * s, .y = a[1] * s, .z = a[2] * s, .w = @cos(angle / 2) };
    }

    pub fn mulq(a: Quat, b: Quat) Quat {
        return .{
            .w = a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z,
            .x = a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
            .y = a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
            .z = a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w,
        };
    }

    pub fn conj(q: Quat) Quat {
        return .{ .x = -q.x, .y = -q.y, .z = -q.z, .w = q.w };
    }

    pub fn normalized(q: Quat) Quat {
        const l = @sqrt(q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w);
        if (l == 0) return ident;
        return .{ .x = q.x / l, .y = q.y / l, .z = q.z / l, .w = q.w / l };
    }

    /// Spherical interpolation along the shorter arc (t = 0 → a, 1 → b).
    pub fn slerp(a: Quat, b_in: Quat, t: f32) Quat {
        var b = b_in;
        var cos_t = a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w;
        if (cos_t < 0) {
            b = .{ .x = -b.x, .y = -b.y, .z = -b.z, .w = -b.w };
            cos_t = -cos_t;
        }
        var wa: f32 = 1 - t;
        var wb: f32 = t;
        if (cos_t < 0.9995) {
            const theta = std.math.acos(@min(cos_t, 1));
            const s = @sin(theta);
            wa = @sin((1 - t) * theta) / s;
            wb = @sin(t * theta) / s;
        }
        return (Quat{ .x = wa * a.x + wb * b.x, .y = wa * a.y + wb * b.y, .z = wa * a.z + wb * b.z, .w = wa * a.w + wb * b.w }).normalized();
    }

    pub fn rotate(q: Quat, v: Vec3) Vec3 {
        const u = vec3(q.x, q.y, q.z);
        const s = q.w;
        return scale(u, 2 * dot(u, v)) + scale(v, s * s - dot(u, u)) + scale(cross(u, v), 2 * s);
    }

    pub fn toMat4(q: Quat) Mat4 {
        const x = q.x;
        const y = q.y;
        const z = q.z;
        const w = q.w;
        var m = identity;
        m[0] = 1 - 2 * (y * y + z * z);
        m[1] = 2 * (x * y + z * w);
        m[2] = 2 * (x * z - y * w);
        m[4] = 2 * (x * y - z * w);
        m[5] = 1 - 2 * (x * x + z * z);
        m[6] = 2 * (y * z + x * w);
        m[8] = 2 * (x * z + y * w);
        m[9] = 2 * (y * z - x * w);
        m[10] = 1 - 2 * (x * x + y * y);
        return m;
    }
};

test "matrix multiply and translation" {
    const t = translation(vec3(1, 2, 3));
    const p = transformPoint(mul(identity, t), vec3(1, 1, 1));
    try std.testing.expectEqual(@as(f32, 2), p[0]);
    try std.testing.expectEqual(@as(f32, 4), p[2]);
}

test "quaternion rotation about z by 90 degrees" {
    const q = Quat.fromAxisAngle(vec3(0, 0, 1), std.math.pi / 2.0);
    const v = q.rotate(vec3(1, 0, 0));
    try std.testing.expectApproxEqAbs(@as(f32, 0), v[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), v[1], 1e-6);
    const m = transformPoint(q.toMat4(), vec3(1, 0, 0));
    try std.testing.expectApproxEqAbs(@as(f32, 1), m[1], 1e-6);
}

test "perspective maps near to 0 and far to 1" {
    const m = perspective(1.0, 1.0, 1.0, 100.0);
    const near = [4]f32{ 0, 0, -1, 1 };
    const zn = m[10] * near[2] + m[14];
    const wn = m[11] * near[2];
    try std.testing.expectApproxEqAbs(@as(f32, 0), zn / wn, 1e-5);
    const zf = m[10] * -100 + m[14];
    const wf = m[11] * -100;
    try std.testing.expectApproxEqAbs(@as(f32, 1), zf / wf, 1e-5);
}
