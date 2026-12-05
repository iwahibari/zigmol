//! `save view.html`: the current 3D view as one self-contained web page. The page
//! carries the same geometry zigmol draws (impostor spheres and sticks, lines, the
//! cartoon and surface meshes, measurement and chain-break dashes, labels) plus the
//! camera, background and lighting, and a small WebGL2 viewer (src/io/view_template.html)
//! that rotates, pans and zooms like the app. Effects (AO, outline, depth cue, shadows)
//! and plugin geometry are not exported.
const std = @import("std");
const Scene = @import("../core/scene.zig").Scene;
const scene_mod = @import("../core/scene.zig");
const structure = @import("../core/structure.zig");
const elements = @import("../core/elements.zig");
const geometry = @import("../render/geometry.zig");
const cartoon = @import("../render/cartoon.zig");
const surface = @import("../render/surface.zig");
const overlay = @import("../render/overlay.zig");
const labels = @import("../render/labels.zig");

const template = @embedFile("view_template.html");
const marker = "__ZIGMOL_JSON__";

/// Binary blobs are little-endian:
///   mesh    20 B/vertex: pos f32×3, normal i8×4 (xyz, pad), color u8×4; indices u32
///   spheres 20 B: center f32×3, radius f32, color u8×4
///   sticks  32 B: a f32×3, b f32×3, color_a u8×4, color_b u8×4
///   lines   16 B/vertex (GL_LINES): pos f32×3, color u8×4
const ExportLabel = struct { pos: [3]f32, text: []const u8, color: ?[4]u8 = null };

pub const Stats = struct { spheres: usize = 0, sticks: usize = 0, line_verts: usize = 0, mesh_verts: usize = 0, mesh_tris: usize = 0, labels: usize = 0 };

const Buffers = struct {
    mesh: std.ArrayList(u8) = .empty,
    idx: std.ArrayList(u8) = .empty,
    spheres: std.ArrayList(u8) = .empty,
    sticks: std.ArrayList(u8) = .empty,
    lines: std.ArrayList(u8) = .empty,
    labels: std.ArrayList(ExportLabel) = .empty,
    stats: Stats = .{},
    vertex_count: u32 = 0,

    fn appendF32(list: *std.ArrayList(u8), gpa: std.mem.Allocator, v: f32) !void {
        try list.appendSlice(gpa, std.mem.asBytes(&v));
    }
    fn appendVec(list: *std.ArrayList(u8), gpa: std.mem.Allocator, v: [3]f32) !void {
        try list.appendSlice(gpa, std.mem.sliceAsBytes(v[0..]));
    }
    fn appendColor(list: *std.ArrayList(u8), gpa: std.mem.Allocator, c: [4]u8) !void {
        try list.appendSlice(gpa, &.{ c[0], c[1], c[2], 255 });
    }

    fn meshVertex(b: *Buffers, gpa: std.mem.Allocator, pos: [3]f32, normal: [3]f32, color: [4]u8) !void {
        try appendVec(&b.mesh, gpa, pos);
        var n: [4]i8 = .{ 0, 0, 0, 0 };
        for (0..3) |k| n[k] = @intFromFloat(std.math.clamp(normal[k], -1, 1) * 127);
        try b.mesh.appendSlice(gpa, @ptrCast(n[0..]));
        try appendColor(&b.mesh, gpa, color);
        b.vertex_count += 1;
        b.stats.mesh_verts += 1;
    }

    fn meshIndices(b: *Buffers, gpa: std.mem.Allocator, base: u32, indices: []const u32) !void {
        for (indices) |i| {
            const v: u32 = base + i;
            try b.idx.appendSlice(gpa, std.mem.asBytes(&v));
        }
        b.stats.mesh_tris += indices.len / 3;
    }

    fn lineVertex(b: *Buffers, gpa: std.mem.Allocator, pos: [3]f32, color: [4]u8) !void {
        try appendVec(&b.lines, gpa, pos);
        try appendColor(&b.lines, gpa, color);
        b.stats.line_verts += 1;
    }
};

fn unpackAbgr(c: u32) [4]u8 {
    return .{ @truncate(c), @truncate(c >> 8), @truncate(c >> 16), @truncate(c >> 24) };
}

/// Write the page for `scene` to `w`; scratch allocations come from `arena`.
pub fn write(arena: std.mem.Allocator, w: *std.Io.Writer, scene: *const Scene) !Stats {
    var b: Buffers = .{};
    const style: geometry.Style = switch (scene.view.lighting) {
        .full => .{ .ambient = 0.35, .specular = 0.25 },
        .soft => .{ .ambient = 0.55, .specular = 0.1 },
        .flat => .{ .ambient = 0.8, .specular = 0.0 },
    };
    const accent: [4]u8 = .{ scene_mod.accent[0], scene_mod.accent[1], scene_mod.accent[2], 255 };

    for (scene.models.items, 0..) |s, mi| {
        // colors as drawn: selected atoms tinted by the accent
        const colors = try scene.displayColors(arena, mi, .atom);
        const geo = try geometry.build(arena, s, style);
        for (geo.sphere_atoms.items) |i| {
            try Buffers.appendVec(&b.spheres, arena, s.atomPos(i));
            try Buffers.appendF32(&b.spheres, arena, geo.radii[i]);
            try Buffers.appendColor(&b.spheres, arena, colors[i]);
            b.stats.spheres += 1;
        }
        var k: usize = 0;
        while (k + 1 < geo.bond_atoms.items.len) : (k += 2) {
            const a = geo.bond_atoms.items[k];
            const c = geo.bond_atoms.items[k + 1];
            try Buffers.appendVec(&b.sticks, arena, s.atomPos(a));
            try Buffers.appendVec(&b.sticks, arena, s.atomPos(c));
            try Buffers.appendColor(&b.sticks, arena, colors[a]);
            try Buffers.appendColor(&b.sticks, arena, colors[c]);
            b.stats.sticks += 1;
        }
        // lines: two halves per bond, each in its atom's color
        k = 0;
        while (k + 1 < geo.line_atoms.items.len) : (k += 2) {
            const a = geo.line_atoms.items[k];
            const c = geo.line_atoms.items[k + 1];
            const pa = s.atomPos(a);
            const pc = s.atomPos(c);
            const mid: [3]f32 = .{ (pa[0] + pc[0]) / 2, (pa[1] + pc[1]) / 2, (pa[2] + pc[2]) / 2 };
            try b.lineVertex(arena, pa, colors[a]);
            try b.lineVertex(arena, mid, colors[a]);
            try b.lineVertex(arena, mid, colors[c]);
            try b.lineVertex(arena, pc, colors[c]);
        }
        // selection highlight lines (selected atoms without geometry of their own)
        const sel = try geometry.selectionLines(arena, s);
        k = 0;
        while (k + 1 < sel.items.len) : (k += 2) {
            try b.lineVertex(arena, s.atomPos(sel.items[k]), accent);
            try b.lineVertex(arena, s.atomPos(sel.items[k + 1]), accent);
        }
        // cartoon
        var any_cartoon = false;
        var surface_count: usize = 0;
        for (s.atom_repr) |r| {
            if (r.cartoon) any_cartoon = true;
            if (r.surface) surface_count += 1;
        }
        if (any_cartoon) {
            var mesh = try cartoon.build(arena, s, cartoon.Options.fromView(scene.view, s.residues.len));
            try appendMesh(&b, arena, try scene.displayColors(arena, mi, .cartoon), &mesh);
        }
        if (surface_count > 0) {
            const pos = try arena.alloc([3]f32, surface_count);
            const radius = try arena.alloc(f32, surface_count);
            const atoms = try arena.alloc(u32, surface_count);
            var j: usize = 0;
            for (s.atom_repr, 0..) |r, i| if (r.surface) {
                pos[j] = s.atomPos(i);
                radius[j] = elements.vdwRadius(s.atom_element[i]);
                atoms[j] = @intCast(i);
                j += 1;
            };
            var mesh = try surface.build(arena, .{ .pos = pos, .radius = radius, .atom = atoms }, surface.Params.forAtomCount(surface_count));
            try appendMesh(&b, arena, try scene.displayColors(arena, mi, .surface), &mesh);
        }
        // atom / residue labels
        var tb: [48]u8 = undefined;
        for (s.atom_label, 0..) |lab, i| {
            if (lab == .none) continue;
            const text = labels.Labels.labelText(&tb, s, i, lab);
            // an explicit label color (alpha set) travels with the label; automatic ones follow the background
            const lc: ?[4]u8 = if (s.label_color) |lcs| (if (lcs[i][3] != structure.label_auto_alpha) lcs[i] else null) else null;
            try b.labels.append(arena, .{ .pos = s.atomPos(i), .text = try arena.dupe(u8, text), .color = lc });
        }
    }
    // overlays: measurement dashes (+ value texts) and chain-break dashes
    var ov: overlay.Mesh = .{};
    var texts: std.ArrayList(overlay.Text) = .empty;
    try overlay.addMeasures(arena, &ov, &texts, arena, scene);
    try overlay.addGaps(arena, &ov, scene);
    b.stats.labels = b.labels.items.len + texts.items.len;
    const base = b.vertex_count;
    for (ov.vertices.items) |v| try b.meshVertex(arena, v.pos, v.normal, unpackAbgr(v.color));
    try b.meshIndices(arena, base, ov.indices.items);

    // ---- the page: template head, JSON, template tail
    const split = std.mem.indexOf(u8, template, marker) orelse return error.BadTemplate;
    try w.writeAll(template[0..split]);
    const cam = scene.camera;
    const bg = scene.view.bg;
    try w.print("{{\"camera\":{{\"target\":[{d},{d},{d}],\"distance\":{d},\"rot\":[{d},{d},{d},{d}],\"fov\":{d},\"ortho\":{},\"radius\":{d}}},", .{
        cam.target[0], cam.target[1], cam.target[2],    cam.distance, cam.rot.x, cam.rot.y, cam.rot.z, cam.rot.w,
        cam.fov_y,     cam.ortho,     cam.scene_radius,
    });
    try w.print("\"bg\":[{d},{d},{d}],\"ambient\":{d},\"specular\":{d},\"light\":[{d},{d},{d}],\"stick\":{d},", .{
        bg[0], bg[1], bg[2], style.ambient, style.specular, geometry.Style.light_dir[0], geometry.Style.light_dir[1], geometry.Style.light_dir[2], style.stick_radius,
    });
    try w.print("\"counts\":{{\"spheres\":{d},\"sticks\":{d},\"lineVerts\":{d},\"meshVerts\":{d},\"meshIdx\":{d}}},", .{
        b.stats.spheres, b.stats.sticks, b.stats.line_verts, b.stats.mesh_verts, b.stats.mesh_tris * 3,
    });
    try w.writeAll("\"labels\":[");
    var first = true;
    for (b.labels.items) |t| {
        if (!first) try w.writeAll(",");
        first = false;
        try w.print("{{\"p\":[{d},{d},{d}],", .{ t.pos[0], t.pos[1], t.pos[2] });
        if (t.color) |col| try w.print("\"k\":\"#{x:0>2}{x:0>2}{x:0>2}\",", .{ col[0], col[1], col[2] });
        try w.writeAll("\"t\":");
        try writeJsonString(w, t.text);
        try w.writeAll("}");
    }
    for (texts.items) |t| {
        if (!first) try w.writeAll(",");
        first = false;
        try w.print("{{\"p\":[{d},{d},{d}],\"c\":true,\"t\":", .{ t.pos[0], t.pos[1], t.pos[2] });
        try writeJsonString(w, t.text);
        try w.writeAll("}");
    }
    try w.writeAll("],\"data\":{");
    const blobs = [_]struct { name: []const u8, bytes: []const u8 }{
        .{ .name = "mesh", .bytes = b.mesh.items },       .{ .name = "idx", .bytes = b.idx.items },
        .{ .name = "spheres", .bytes = b.spheres.items }, .{ .name = "sticks", .bytes = b.sticks.items },
        .{ .name = "lines", .bytes = b.lines.items },
    };
    for (blobs, 0..) |blob, i| {
        if (i > 0) try w.writeAll(",");
        try w.print("\"{s}\":\"", .{blob.name});
        try writeBase64(arena, w, blob.bytes);
        try w.writeAll("\"");
    }
    try w.writeAll("}}");
    try w.writeAll(template[split + marker.len ..]);
    return b.stats;
}

fn appendMesh(b: *Buffers, arena: std.mem.Allocator, colors: []const [4]u8, mesh: *const cartoon.Mesh) !void {
    const base = b.vertex_count;
    for (mesh.vertices.items) |v| {
        const color = if (v.atom < colors.len) colors[v.atom] else [4]u8{ 200, 200, 200, 255 };
        try b.meshVertex(arena, v.pos, v.normal, color);
    }
    try b.meshIndices(arena, base, mesh.indices.items);
}

fn writeBase64(arena: std.mem.Allocator, w: *std.Io.Writer, bytes: []const u8) !void {
    // encode in chunks so the scratch stays small
    const chunk = 3 * 16384;
    const buf = try arena.alloc(u8, std.base64.standard.Encoder.calcSize(chunk));
    defer arena.free(buf);
    var off: usize = 0;
    while (off < bytes.len) : (off += chunk) {
        const part = bytes[off..@min(off + chunk, bytes.len)];
        try w.writeAll(std.base64.standard.Encoder.encode(buf, part));
    }
}

/// JSON string literal; `<` is escaped so the text can never close the script tag.
fn writeJsonString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeAll("\"");
    for (s) |ch| switch (ch) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '<' => try w.writeAll("\\u003c"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        0...8, 11, 12, 14...31 => try w.print("\\u{x:0>4}", .{ch}),
        else => try w.writeByte(ch),
    };
    try w.writeAll("\"");
}

test "html export carries the geometry and the camera" {
    const fixtures = @import("fixtures");
    const loader = @import("loader.zig");
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var scene = Scene.init(gpa);
    defer scene.deinit();
    var timing: loader.Timing = .{};
    const s = try loader.parseText(gpa, std.testing.io, "1crn", .pdb, fixtures.crn_pdb, &timing);
    _ = try scene.addModel(s);
    for (s.atom_repr) |*r| r.* = .{ .cartoon = true, .sticks = true };
    s.atom_label[0] = .residue;
    scene.camera.fit(.{ 1, 2, 3 }, 12);
    var aw: std.Io.Writer.Allocating = .init(arena);
    const stats = try write(arena, &aw.writer, &scene);
    const html = aw.written();
    try std.testing.expect(stats.spheres > 0 and stats.sticks > 0 and stats.mesh_tris > 0 and stats.labels == 1);
    try std.testing.expect(std.mem.indexOf(u8, html, "<canvas id=\"gl\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "\"target\":[1,2,3]") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "\"t\":\"THR 1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, marker) == null);
}
