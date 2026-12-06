//! Session files (`save session.zms` / `open session.zms`, docs/SPEC.md M6):
//! JSON with the opened sources, per-atom style arrays (run-length encoded),
//! selection, camera, view settings and measurements. Structures are re-read
//! from their sources on restore, so a session stays small.
const std = @import("std");
const scene_mod = @import("../core/scene.zig");
const structure = @import("../core/structure.zig");
const Scene = scene_mod.Scene;
const Structure = structure.Structure;
const Camera = @import("../render/camera.zig").Camera;

pub const version: u32 = 1;

pub const ModelState = struct {
    source: []const u8,
    name: []const u8,
    atoms: usize,
    repr: []const u8,
    colors: []const u8,
    labels: []const u8,
    selected: []const u8,
    /// Color layers that differ from the atom colors (Structure.cartoon_color …); absent when
    /// the layer follows the atom colors (labels: automatic).
    cartoon_colors: ?[]const u8 = null,
    surface_colors: ?[]const u8 = null,
    label_colors: ?[]const u8 = null,
    /// Glow strengths (`glow`): absent while nothing glows; the cartoon / surface layers only
    /// when they glow on their own (Structure.cartoon_glow …).
    glow: ?[]const u8 = null,
    cartoon_glow: ?[]const u8 = null,
    surface_glow: ?[]const u8 = null,
    /// Per-atom outlines (`outline`), likewise.
    outline: ?[]const u8 = null,
    cartoon_outline: ?[]const u8 = null,
    surface_outline: ?[]const u8 = null,
    /// Trajectory file attached with `open` ("" = none) and the frame shown.
    trajectory: []const u8 = "",
    frame: u32 = 0,
};

pub const MeasureState = struct { kind: []const u8, atoms: []const [2]u32, value: f32 };

pub const CameraState = struct {
    target: [3]f32,
    distance: f32,
    rot: [4]f32,
    fov_y: f32,
    ortho: bool,
    scene_radius: f32,
};

pub const Session = struct {
    zigmol_session: u32 = version,
    models: []const ModelState,
    camera: CameraState,
    view: scene_mod.ViewSettings,
    measures: []const MeasureState,
    /// Free text labels (`label text`); absent in sessions written before 0.5.6.
    texts: []const TextState = &.{},
};

pub const TextState = struct { pos: [3]f32, text: []const u8 };

// ---------------------------------------------------------------- run-length coding

/// "n:v,n:v,…" where v is a hex word of `width` bytes.
fn rle(w: *std.Io.Writer, bytes: []const u8, width: usize) !void {
    var i: usize = 0;
    var first = true;
    while (i + width <= bytes.len) {
        const v = bytes[i .. i + width];
        var n: usize = 1;
        while (i + (n + 1) * width <= bytes.len and std.mem.eql(u8, bytes[i + n * width .. i + (n + 1) * width], v)) n += 1;
        if (!first) try w.writeByte(',');
        first = false;
        try w.print("{d}:", .{n});
        for (v) |b| try w.print("{x:0>2}", .{b});
        i += n * width;
    }
}

fn unrle(text: []const u8, out: []u8, width: usize) !void {
    var i: usize = 0;
    var it = std.mem.splitScalar(u8, text, ',');
    while (it.next()) |run| {
        if (run.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, run, ':') orelse return error.BadRun;
        const n = try std.fmt.parseInt(usize, run[0..colon], 10);
        const hex = run[colon + 1 ..];
        if (hex.len != width * 2) return error.BadRun;
        var v: [8]u8 = undefined;
        for (0..width) |k| v[k] = try std.fmt.parseInt(u8, hex[k * 2 .. k * 2 + 2], 16);
        for (0..n) |_| {
            if (i + width > out.len) return error.TooLong;
            @memcpy(out[i .. i + width], v[0..width]);
            i += width;
        }
    }
    if (i != out.len) return error.TooShort;
}

fn anyNonZero(bytes: []const u8) bool {
    for (bytes) |b| if (b != 0) return true;
    return false;
}

fn rleAlloc(arena: std.mem.Allocator, bytes: []const u8, width: usize) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    try rle(&aw.writer, bytes, width);
    return aw.written();
}

// ---------------------------------------------------------------- capture / apply

/// Snapshot the scene into a session (strings live in `arena`).
pub fn capture(arena: std.mem.Allocator, scene: *const Scene) !Session {
    const models = try arena.alloc(ModelState, scene.models.items.len);
    for (scene.models.items, 0..) |m, i| {
        const sel = try arena.alloc(u8, m.atomCount());
        for (sel, 0..) |*b, k| b.* = @intFromBool(m.selected.isSet(k));
        models[i] = .{
            .source = m.source,
            .name = m.name,
            .atoms = m.atomCount(),
            .repr = try rleAlloc(arena, std.mem.sliceAsBytes(m.atom_repr), 1),
            .colors = try rleAlloc(arena, std.mem.sliceAsBytes(m.atom_color), 4),
            .labels = try rleAlloc(arena, std.mem.sliceAsBytes(m.atom_label), 1),
            .selected = try rleAlloc(arena, sel, 1),
            .cartoon_colors = if (m.cartoon_color) |cc| try rleAlloc(arena, std.mem.sliceAsBytes(cc), 4) else null,
            .surface_colors = if (m.surface_color) |sc| try rleAlloc(arena, std.mem.sliceAsBytes(sc), 4) else null,
            .label_colors = if (m.label_color) |lc| try rleAlloc(arena, std.mem.sliceAsBytes(lc), 4) else null,
            .glow = if (anyNonZero(m.atom_glow)) try rleAlloc(arena, m.atom_glow, 1) else null,
            .cartoon_glow = if (m.cartoon_glow) |g| try rleAlloc(arena, g, 1) else null,
            .surface_glow = if (m.surface_glow) |g| try rleAlloc(arena, g, 1) else null,
            .outline = if (anyNonZero(m.atom_outline)) try rleAlloc(arena, m.atom_outline, 1) else null,
            .cartoon_outline = if (m.cartoon_outline) |g| try rleAlloc(arena, g, 1) else null,
            .surface_outline = if (m.surface_outline) |g| try rleAlloc(arena, g, 1) else null,
            .trajectory = m.trajectory_source,
            .frame = m.current_frame,
        };
    }
    const measures = try arena.alloc(MeasureState, scene.measures.items.len);
    for (scene.measures.items, 0..) |ms, i| {
        const atoms = try arena.alloc([2]u32, ms.n);
        for (atoms, 0..) |*a, k| a.* = .{ ms.atoms[k].model, ms.atoms[k].atom };
        measures[i] = .{ .kind = @tagName(ms.kind), .atoms = atoms, .value = ms.value };
    }
    const texts = try arena.alloc(TextState, scene.texts.items.len);
    for (scene.texts.items, 0..) |*tl, i| texts[i] = .{ .pos = tl.pos, .text = tl.text() };
    const cam = scene.camera;
    return .{
        .models = models,
        .camera = .{ .target = cam.target, .distance = cam.distance, .rot = .{ cam.rot.x, cam.rot.y, cam.rot.z, cam.rot.w }, .fov_y = cam.fov_y, .ortho = cam.ortho, .scene_radius = cam.scene_radius },
        .view = scene.view,
        .measures = measures,
        .texts = texts,
    };
}

pub fn write(w: *std.Io.Writer, session: Session) !void {
    var js: std.json.Stringify = .{ .writer = w, .options = .{ .whitespace = .indent_2, .emit_null_optional_fields = false } };
    try js.write(session);
    try w.writeByte('\n');
}

pub fn parse(arena: std.mem.Allocator, text: []const u8) !Session {
    const s = try std.json.parseFromSliceLeaky(Session, arena, text, .{ .ignore_unknown_fields = true });
    if (s.zigmol_session != version) return error.UnsupportedSessionVersion;
    return s;
}

/// Apply the per-atom arrays of one model state to a freshly opened structure.
/// Returns false (and leaves the default style) when the atom count differs.
pub fn applyModel(st: ModelState, m: *Structure) bool {
    if (st.atoms != m.atomCount()) return false;
    unrle(st.repr, std.mem.sliceAsBytes(m.atom_repr), 1) catch return false;
    unrle(st.colors, std.mem.sliceAsBytes(m.atom_color), 4) catch return false;
    unrle(st.labels, std.mem.sliceAsBytes(m.atom_label), 1) catch return false;
    inline for (.{ .{ st.cartoon_colors, structure.Layer.cartoon }, .{ st.surface_colors, structure.Layer.surface }, .{ st.label_colors, structure.Layer.labels } }) |pair| {
        if (pair[0]) |text| {
            const own = m.ensureLayer(pair[1]) catch return false;
            unrle(text, std.mem.sliceAsBytes(own), 4) catch return false;
        }
    }
    if (st.glow) |text| unrle(text, m.atom_glow, 1) catch return false;
    if (st.outline) |text| unrle(text, m.atom_outline, 1) catch return false;
    inline for (.{
        .{ st.cartoon_glow, structure.Structure.Attr.glow, structure.Layer.cartoon },
        .{ st.surface_glow, structure.Structure.Attr.glow, structure.Layer.surface },
        .{ st.cartoon_outline, structure.Structure.Attr.outline, structure.Layer.cartoon },
        .{ st.surface_outline, structure.Structure.Attr.outline, structure.Layer.surface },
    }) |triple| {
        if (triple[0]) |text| {
            const own = m.ensureAttrLayer(triple[1], triple[2]) catch return false;
            unrle(text, own, 1) catch return false;
        }
    }
    // an edited file must not smuggle values outside the enums
    for (std.mem.sliceAsBytes(m.atom_repr)) |*v| v.* &= 0x3f;
    for (std.mem.sliceAsBytes(m.atom_label)) |*v| if (v.* > 2) {
        v.* = 0;
    };
    var sel_buf: [4096]u8 = undefined;
    const n = m.atomCount();
    var i: usize = 0;
    // decode the selection in chunks to avoid a large temporary
    var pos: usize = 0;
    var it = std.mem.splitScalar(u8, st.selected, ',');
    _ = &sel_buf;
    while (it.next()) |run| {
        if (run.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, run, ':') orelse return false;
        const count = std.fmt.parseInt(usize, run[0..colon], 10) catch return false;
        const v = std.fmt.parseInt(u8, run[colon + 1 ..], 16) catch return false;
        i = 0;
        while (i < count and pos < n) : (i += 1) {
            m.selected.setValue(pos, v != 0);
            pos += 1;
        }
    }
    return true;
}

/// Camera, view settings and measurements (models must already be open).
pub fn applyScene(session: Session, scene: *Scene) !void {
    const c = session.camera;
    scene.camera = .{ .target = c.target, .distance = c.distance, .rot = .{ .x = c.rot[0], .y = c.rot[1], .z = c.rot[2], .w = c.rot[3] }, .fov_y = c.fov_y, .ortho = c.ortho, .scene_radius = c.scene_radius };
    scene.view = session.view;
    _ = scene.clearMeasures(null);
    for (session.measures) |ms| {
        const kind = std.meta.stringToEnum(scene_mod.MeasureKind, ms.kind) orelse continue;
        if (ms.atoms.len == 0 or ms.atoms.len > 4) continue;
        var m: scene_mod.Measure = .{ .kind = kind, .atoms = undefined, .n = @intCast(ms.atoms.len), .value = ms.value };
        var ok = true;
        for (ms.atoms, 0..) |a, k| {
            if (a[0] >= scene.models.items.len or a[1] >= scene.models.items[a[0]].atomCount()) ok = false;
            m.atoms[k] = .{ .model = a[0], .atom = a[1] };
        }
        if (ok) try scene.addMeasure(m);
    }
    _ = scene.clearTexts();
    for (session.texts) |ts| try scene.addText(ts.pos, ts.text);
    scene.dirty = .{ .geometry = true, .colors = true, .labels = true, .measures = true, .models = true };
}

test "session round trip" {
    const gpa = std.testing.allocator;
    const fixtures = @import("fixtures");
    const loader = @import("loader.zig");
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var scene = Scene.init(gpa);
    defer scene.deinit();
    var timing: loader.Timing = .{};
    const s = try loader.parseText(gpa, std.testing.io, "1crn", .pdb, fixtures.crn_pdb, &timing);
    s.source = try s.allocator().dupe(u8, "tests/fixtures/1crn.pdb");
    _ = try scene.addModel(s);
    s.atom_color[5] = .{ 1, 2, 3, 255 };
    s.atom_repr[7] = .{ .spheres = true };
    s.atom_label[9] = .residue;
    s.selected.set(11);
    (try s.ensureLayer(.cartoon))[5] = .{ 4, 5, 6, 255 };
    (try s.ensureLayer(.labels))[9] = .{ 7, 8, 9, 255 };
    s.atom_glow[3] = 200;
    (try s.ensureAttrLayer(.glow, .surface))[3] = 50;
    s.atom_outline[4] = 255;
    (try s.ensureAttrLayer(.outline, .cartoon))[4] = 0;
    scene.camera.distance = 42;
    scene.view.bg = .{ 9, 8, 7 };
    try scene.addMeasure(.{ .kind = .distance, .atoms = .{ .{ .model = 0, .atom = 1 }, .{ .model = 0, .atom = 2 }, undefined, undefined }, .n = 2, .value = 1.5 });
    try scene.addText(.{ 1, 2, 3 }, "heme");

    const session = try capture(arena, &scene);
    var aw: std.Io.Writer.Allocating = .init(arena);
    try write(&aw.writer, session);
    const text = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "\"zigmol_session\": 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"surface_colors\"") == null); // a layer that follows the atoms is not written

    const back = try parse(arena, text);
    try std.testing.expectEqual(@as(usize, 1), back.models.len);
    try std.testing.expectEqualStrings("tests/fixtures/1crn.pdb", back.models[0].source);
    try std.testing.expectEqual(@as(f32, 42), back.camera.distance);
    try std.testing.expectEqual(@as(u8, 9), back.view.bg[0]);
    // apply onto a fresh copy of the structure
    const s2 = try loader.parseText(gpa, std.testing.io, "1crn", .pdb, fixtures.crn_pdb, &timing);
    defer {
        s2.deinit();
        gpa.destroy(s2);
    }
    try std.testing.expect(applyModel(back.models[0], s2));
    try std.testing.expectEqual([4]u8{ 1, 2, 3, 255 }, s2.atom_color[5]);
    try std.testing.expectEqual([4]u8{ 4, 5, 6, 255 }, s2.cartoon_color.?[5]);
    try std.testing.expectEqual(s2.atom_color[6], s2.cartoon_color.?[6]);
    try std.testing.expectEqual([4]u8{ 7, 8, 9, 255 }, s2.label_color.?[9]);
    try std.testing.expectEqual(@as(u8, structure.label_auto_alpha), s2.label_color.?[8][3]);
    try std.testing.expect(s2.surface_color == null);
    try std.testing.expectEqual(@as(u8, 200), s2.atom_glow[3]);
    try std.testing.expectEqual(@as(u8, 50), s2.surface_glow.?[3]);
    try std.testing.expect(s2.cartoon_glow == null);
    try std.testing.expectEqual(@as(u8, 255), s2.atom_outline[4]);
    try std.testing.expectEqual(@as(u8, 0), s2.cartoon_outline.?[4]);
    try std.testing.expect(s2.surface_outline == null);
    try std.testing.expect(s2.atom_repr[7].spheres);
    try std.testing.expectEqual(structure.Label.residue, s2.atom_label[9]);
    try std.testing.expect(s2.selected.isSet(11) and !s2.selected.isSet(10));
    var scene2 = Scene.init(gpa);
    defer scene2.deinit();
    const s3 = try loader.parseText(gpa, std.testing.io, "1crn", .pdb, fixtures.crn_pdb, &timing);
    _ = try scene2.addModel(s3);
    try applyScene(back, &scene2);
    try std.testing.expectEqual(@as(usize, 1), scene2.measures.items.len);
    try std.testing.expectEqual(@as(usize, 1), scene2.texts.items.len);
    try std.testing.expectEqualStrings("heme", scene2.texts.items[0].text());
    try std.testing.expectEqual(@as(f32, 2), scene2.texts.items[0].pos[1]);
    try std.testing.expectEqual(@as(f32, 42), scene2.camera.distance);
    // a mismatching atom count is refused
    var bad = back.models[0];
    bad.atoms = 3;
    try std.testing.expect(!applyModel(bad, s2));
}
