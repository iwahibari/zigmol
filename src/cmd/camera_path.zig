//! Camera paths: a list of timed segments, each of which eases the camera toward an absolute
//! goal (a fitted view, numeric camera, or a stored keyframe) and/or applies relative moves
//! (turn about a screen axis, zoom, move) in proportion to its progress. The same segments
//! drive `movie … path` (one camera per output frame) and the live transition the window plays
//! when a camera command runs (one segment from the shown camera to the new one).
//! Pure math: no engine or GPU here.
const std = @import("std");
const Camera = @import("../render/camera.zig").Camera;
const math = @import("../render/math.zig");

pub const Ease = enum { smooth, linear };

/// A relative move, applied scaled by the segment's progress (so `turn y 360` is a full turn
/// with no shortest-path ambiguity, `zoom 2` zooms in geometrically, `move x 5` slides 5 Å).
pub const Move = union(enum) {
    /// Screen axis (0 x / 1 y / 2 z) and angle in radians.
    turn: struct { axis: u2, angle: f32 },
    /// Zoom factor (> 1 zooms in).
    zoom: f32,
    /// Screen axis and distance in Å (x right, y up, z toward the viewer).
    move: struct { axis: u2, dist: f32 },
};

pub const max_moves = 8;

pub const Segment = struct {
    /// Seconds; 0 = jump (the movie starts there, the live view does not animate it).
    duration: f32 = 2,
    ease: Ease = .smooth,
    /// Absolute goal reached at the end of the segment (target, distance, rotation, fov).
    goal: ?Camera = null,
    moves: [max_moves]Move = undefined,
    n_moves: u8 = 0,

    pub fn addMove(s: *Segment, m: Move) bool {
        if (s.n_moves >= max_moves) return false;
        s.moves[s.n_moves] = m;
        s.n_moves += 1;
        return true;
    }

    pub fn movesSlice(s: *const Segment) []const Move {
        return s.moves[0..s.n_moves];
    }

    pub fn isHold(s: *const Segment) bool {
        return s.goal == null and s.n_moves == 0;
    }

    /// Camera at progress `u` in [0, 1] (before easing) starting from `start`.
    pub fn at(s: *const Segment, start: Camera, u: f32) Camera {
        const uc = @min(@max(u, 0), 1);
        const t = switch (s.ease) {
            .smooth => uc * uc * (3 - 2 * uc),
            .linear => uc,
        };
        var c = if (s.goal) |g| lerpCamera(start, g, t) else start;
        for (s.movesSlice()) |m| switch (m) {
            .turn => |tr| c.turn(tr.axis, tr.angle * t),
            .zoom => |f| c.zoom(std.math.pow(f32, 1.0 / f, t)),
            .move => |mv| {
                const unit: math.Vec3 = switch (mv.axis) {
                    0 => .{ 1, 0, 0 },
                    1 => .{ 0, 1, 0 },
                    else => .{ 0, 0, 1 },
                };
                c.target = c.target + math.scale(c.rot.rotate(unit), mv.dist * t);
            },
        };
        return c;
    }

    pub fn end(s: *const Segment, start: Camera) Camera {
        return s.at(start, 1);
    }
};

/// Interpolate two cameras: target linearly, distance geometrically, orientation by slerp,
/// field of view linearly; the projection flips half way, the clip radius covers both.
pub fn lerpCamera(a: Camera, b: Camera, t: f32) Camera {
    var c = a;
    c.target = math.lerp3(a.target, b.target, t);
    c.distance = @exp(std.math.lerp(@log(a.distance), @log(b.distance), t));
    c.rot = math.Quat.slerp(a.rot, b.rot, t);
    c.fov_y = std.math.lerp(a.fov_y, b.fov_y, t);
    c.ortho = if (t < 0.5) a.ortho else b.ortho;
    c.scene_radius = @max(a.scene_radius, b.scene_radius);
    return c;
}

/// Total duration of a path in seconds.
pub fn duration(segs: []const Segment) f32 {
    var total: f32 = 0;
    for (segs) |s| total += @max(s.duration, 0);
    return total;
}

/// Camera after the whole path, starting from `start`.
pub fn endCamera(segs: []const Segment, start: Camera) Camera {
    var c = start;
    for (segs) |s| c = s.end(c);
    return c;
}

/// Camera at `time` seconds into the path (clamped to its ends), starting from `start`.
pub fn sample(segs: []const Segment, start: Camera, time: f32) Camera {
    var c = start;
    var t0: f32 = 0;
    for (segs) |s| {
        const d = @max(s.duration, 0);
        if (d > 0 and time < t0 + d) return s.at(c, (time - t0) / d);
        c = s.end(c);
        t0 += d;
    }
    return c;
}

/// Angle between two orientations in radians (0 … π).
pub fn rotationAngle(a: math.Quat, b: math.Quat) f32 {
    const d = @abs(a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w);
    return 2 * std.math.acos(@min(d, 1));
}

/// Duration for a live transition between two cameras: a nudge takes 0.35 s, a half turn or
/// a 4× zoom about a second.
pub fn transitionDuration(from: Camera, to: Camera) f32 {
    const ang = rotationAngle(from.rot, to.rot) / std.math.pi;
    const zoom_amt = @abs(@log(to.distance / from.distance)) / @log(4.0);
    const shift = math.length(to.target - from.target) / @max(from.distance, 1);
    const amount = @max(ang, @max(zoom_amt, shift));
    return std.math.clamp(0.35 + 0.65 * amount, 0.35, 1.2);
}

/// Duration for a live `turn` of `angle` radians.
pub fn turnDuration(angle: f32) f32 {
    return std.math.clamp(0.35 + 0.65 * @abs(angle) / std.math.pi, 0.35, 1.5);
}

pub const Describe = struct {
    pub fn write(w: *std.Io.Writer, s: *const Segment) !void {
        if (s.goal) |g| try w.print(" to target {d:.2} {d:.2} {d:.2} distance {d:.2} fov {d:.1}", .{ g.target[0], g.target[1], g.target[2], g.distance, std.math.radiansToDegrees(g.fov_y) });
        for (s.movesSlice()) |m| switch (m) {
            .turn => |t| try w.print(" turn {c} {d:.1}", .{ axisName(t.axis), std.math.radiansToDegrees(t.angle) }),
            .zoom => |f| try w.print(" zoom {d:.3}", .{f}),
            .move => |mv| try w.print(" move {c} {d:.2}", .{ axisName(mv.axis), mv.dist }),
        };
        if (s.isHold()) try w.writeAll(" hold");
        try w.print(" over {d:.2}{s}", .{ s.duration, if (s.ease == .linear) " linear" else "" });
    }
};

pub fn axisName(axis: u2) u8 {
    return switch (axis) {
        0 => 'x',
        1 => 'y',
        else => 'z',
    };
}

test "a full turn is a full turn, not the shortest path" {
    var seg: Segment = .{ .duration = 1, .ease = .linear };
    _ = seg.addMove(.{ .turn = .{ .axis = 1, .angle = 2 * std.math.pi } });
    const start = Camera{};
    const quarter = seg.at(start, 0.25);
    try std.testing.expectApproxEqAbs(@as(f32, std.math.pi / 2.0), rotationAngle(start.rot, quarter.rot), 1e-4);
    const half = seg.at(start, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, std.math.pi), rotationAngle(start.rot, half.rot), 1e-3);
    // the end is where it began
    const e = seg.end(start);
    try std.testing.expectApproxEqAbs(@as(f32, 0), rotationAngle(start.rot, e.rot), 1e-3);
    try std.testing.expectApproxEqAbs(start.distance, e.distance, 1e-5);
}

test "goal and relative moves combine; zoom is geometric; move follows the screen axes" {
    var seg: Segment = .{ .duration = 2, .ease = .linear };
    var goal = Camera{};
    goal.target = .{ 10, 0, 0 };
    goal.distance = 20;
    seg.goal = goal;
    _ = seg.addMove(.{ .zoom = 2 });
    _ = seg.addMove(.{ .move = .{ .axis = 1, .dist = 4 } });
    var start = Camera{};
    start.distance = 80;
    const mid = seg.at(start, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 5), mid.target[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 2), mid.target[1], 1e-4); // half the move along screen y
    // distance: geometric mean of 80 and 20 (= 40), then half the zoom (×1/√2)
    try std.testing.expectApproxEqAbs(@as(f32, 40.0 / std.math.sqrt2), mid.distance, 1e-3);
    const e = seg.end(start);
    try std.testing.expectApproxEqAbs(@as(f32, 10), e.distance, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 4), e.target[1], 1e-4);
}

test "sampling walks the segments; zero-length segments jump" {
    var first: Segment = .{ .duration = 0 };
    var k = Camera{};
    k.distance = 10;
    first.goal = k;
    var hold: Segment = .{ .duration = 1 };
    hold.goal = null;
    var turn: Segment = .{ .duration = 2, .ease = .linear };
    _ = turn.addMove(.{ .turn = .{ .axis = 1, .angle = std.math.pi } });
    const segs = [_]Segment{ first, hold, turn };
    try std.testing.expectApproxEqAbs(@as(f32, 3), duration(&segs), 1e-6);
    const start = Camera{}; // distance 50: the jump to 10 is immediate
    try std.testing.expectApproxEqAbs(@as(f32, 10), sample(&segs, start, 0).distance, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0), rotationAngle(start.rot, sample(&segs, start, 0.5).rot), 1e-5); // holding
    try std.testing.expectApproxEqAbs(@as(f32, std.math.pi / 2.0), rotationAngle(start.rot, sample(&segs, start, 2).rot), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, std.math.pi), rotationAngle(start.rot, sample(&segs, start, 99).rot), 1e-3);
    const e = endCamera(&segs, start);
    try std.testing.expectApproxEqAbs(@as(f32, 10), e.distance, 1e-5);
}

test "transition durations grow with the size of the move" {
    const a = Camera{};
    var b = a;
    try std.testing.expectApproxEqAbs(@as(f32, 0.35), transitionDuration(a, b), 1e-6);
    b.distance = a.distance * 4;
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), transitionDuration(a, b), 1e-5);
    b = a;
    b.turn(1, std.math.pi);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), transitionDuration(a, b), 1e-4);
    try std.testing.expect(turnDuration(2 * std.math.pi) > turnDuration(std.math.pi / 2.0));
}
