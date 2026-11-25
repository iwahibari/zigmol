//! Molecular surface (docs/SPEC.md §7 "surface": Gaussian surface first). A sum
//! of per-atom Gaussians is sampled on a grid and contoured with naive surface
//! nets (one vertex per sign-changing cell, quads across sign-changing edges),
//! which gives smooth meshes without lookup tables. Built on a worker thread;
//! vertices carry the nearest atom so colors and picking follow the atoms.
const std = @import("std");
const cartoon = @import("cartoon.zig");
const math = @import("math.zig");
const Vec3 = math.Vec3;

pub const Mesh = cartoon.Mesh;
pub const Vertex = cartoon.Vertex;

pub const Params = struct {
    /// Grid spacing in Å (raised automatically to respect `max_points`).
    spacing: f32 = 0.5,
    /// Added to the van der Waals radius before blurring (probe-like inflation).
    inflate: f32 = 0.9,
    /// Gaussian sharpness: contribution = exp(-blob * (d²/R² - 1)).
    blob: f32 = 2.5,
    /// Iso level of the summed density.
    iso: f32 = 1.0,
    /// Upper bound on grid points (memory: ~12 bytes per point while building).
    max_points: usize = 8_000_000,
    /// Laplacian smoothing passes over the vertices.
    smooth: u8 = 2,

    /// Spacing by structure size (finer for small molecules).
    pub fn forAtomCount(n: usize) Params {
        return .{ .spacing = if (n < 5_000) 0.45 else if (n < 60_000) 0.7 else 1.0 };
    }
};

/// Atoms to surface: positions, radii (vdW) and their indices in the structure.
pub const Input = struct {
    pos: []const [3]f32,
    radius: []const f32,
    atom: []const u32,
};

const none: u32 = std.math.maxInt(u32);

pub fn build(gpa: std.mem.Allocator, in: Input, params_in: Params) !Mesh {
    var mesh: Mesh = .{};
    errdefer mesh.deinit(gpa);
    const n = in.pos.len;
    if (n == 0) return mesh;
    var p = params_in;
    // bounds with margin for the Gaussian tails
    var lo: Vec3 = @splat(std.math.inf(f32));
    var hi: Vec3 = @splat(-std.math.inf(f32));
    var max_r: f32 = 0;
    for (in.pos, in.radius) |q, r| {
        const v: Vec3 = q;
        lo = @min(lo, v);
        hi = @max(hi, v);
        max_r = @max(max_r, r + p.inflate);
    }
    const reach_factor: f32 = @sqrt(1.0 + @log(100.0) / p.blob); // contribution < 1% beyond
    const margin = max_r * reach_factor + p.spacing;
    lo -= @splat(margin);
    hi += @splat(margin);
    const ext: [3]f32 = hi - lo;
    // respect the point budget
    var spacing = p.spacing;
    while (true) {
        const pts = (ext[0] / spacing + 1) * (ext[1] / spacing + 1) * (ext[2] / spacing + 1);
        if (pts <= @as(f32, @floatFromInt(p.max_points))) break;
        spacing *= 1.15;
    }
    p.spacing = spacing;
    var dims: [3]usize = undefined;
    for (0..3) |k| dims[k] = @as(usize, @intFromFloat(@ceil(ext[k] / spacing))) + 1;
    const total = dims[0] * dims[1] * dims[2];
    const density = try gpa.alloc(f32, total);
    defer gpa.free(density);
    @memset(density, 0);
    const owner = try gpa.alloc(u32, total);
    defer gpa.free(owner);
    @memset(owner, none);
    const best = try gpa.alloc(f32, total);
    defer gpa.free(best);
    @memset(best, 0);

    // ---- density
    const inv_sp = 1.0 / spacing;
    for (in.pos, in.radius, in.atom) |q, r0, atom| {
        const r = r0 + p.inflate;
        const reach = r * reach_factor;
        const c: [3]f32 = Vec3{ q[0], q[1], q[2] } - lo;
        var lo_i: [3]usize = undefined;
        var hi_i: [3]usize = undefined;
        for (0..3) |k| {
            lo_i[k] = @intFromFloat(@max(0, @floor((c[k] - reach) * inv_sp)));
            hi_i[k] = @min(dims[k] - 1, @as(usize, @intFromFloat(@ceil((c[k] + reach) * inv_sp))));
        }
        const inv_r2 = 1.0 / (r * r);
        var z = lo_i[2];
        while (z <= hi_i[2]) : (z += 1) {
            const dz = @as(f32, @floatFromInt(z)) * spacing - c[2];
            var y = lo_i[1];
            while (y <= hi_i[1]) : (y += 1) {
                const dy = @as(f32, @floatFromInt(y)) * spacing - c[1];
                const row = (z * dims[1] + y) * dims[0];
                var x = lo_i[0];
                while (x <= hi_i[0]) : (x += 1) {
                    const dx = @as(f32, @floatFromInt(x)) * spacing - c[0];
                    const d2 = dx * dx + dy * dy + dz * dz;
                    const v = @exp(-p.blob * (d2 * inv_r2 - 1.0));
                    if (v < 0.01) continue;
                    const idx = row + x;
                    density[idx] += v;
                    if (v > best[idx]) {
                        best[idx] = v;
                        owner[idx] = atom;
                    }
                }
            }
        }
    }

    // ---- surface nets: one vertex per cell crossing the iso level
    const cells = (dims[0] - 1) * (dims[1] - 1) * (dims[2] - 1);
    const cell_vertex = try gpa.alloc(u32, cells);
    defer gpa.free(cell_vertex);
    @memset(cell_vertex, none);
    const corner_off = [8][3]usize{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 1, 1, 0 }, .{ 0, 0, 1 }, .{ 1, 0, 1 }, .{ 0, 1, 1 }, .{ 1, 1, 1 } };
    // the 12 cube edges as corner pairs
    const edges = [12][2]u8{ .{ 0, 1 }, .{ 2, 3 }, .{ 4, 5 }, .{ 6, 7 }, .{ 0, 2 }, .{ 1, 3 }, .{ 4, 6 }, .{ 5, 7 }, .{ 0, 4 }, .{ 1, 5 }, .{ 2, 6 }, .{ 3, 7 } };
    const gidx = struct {
        fn f(d: [3]usize, x: usize, y: usize, z: usize) usize {
            return (z * d[1] + y) * d[0] + x;
        }
    }.f;
    var cz: usize = 0;
    while (cz + 1 < dims[2]) : (cz += 1) {
        var cy: usize = 0;
        while (cy + 1 < dims[1]) : (cy += 1) {
            var cx: usize = 0;
            while (cx + 1 < dims[0]) : (cx += 1) {
                var vals: [8]f32 = undefined;
                var inside: u8 = 0;
                for (corner_off, 0..) |o, k| {
                    vals[k] = density[gidx(dims, cx + o[0], cy + o[1], cz + o[2])] - p.iso;
                    if (vals[k] > 0) inside |= @as(u8, 1) << @intCast(k);
                }
                if (inside == 0 or inside == 0xff) continue;
                var sum: Vec3 = .{ 0, 0, 0 };
                var count: f32 = 0;
                for (edges) |e| {
                    const a = vals[e[0]];
                    const b = vals[e[1]];
                    if ((a > 0) == (b > 0)) continue;
                    const t = a / (a - b);
                    const pa: Vec3 = .{ @floatFromInt(corner_off[e[0]][0]), @floatFromInt(corner_off[e[0]][1]), @floatFromInt(corner_off[e[0]][2]) };
                    const pb: Vec3 = .{ @floatFromInt(corner_off[e[1]][0]), @floatFromInt(corner_off[e[1]][1]), @floatFromInt(corner_off[e[1]][2]) };
                    sum += pa + (pb - pa) * @as(Vec3, @splat(t));
                    count += 1;
                }
                const local = sum / @as(Vec3, @splat(count));
                const world = lo + (Vec3{ @floatFromInt(cx), @floatFromInt(cy), @floatFromInt(cz) } + local) * @as(Vec3, @splat(spacing));
                // gradient of the density across the cell (face differences)
                var g: Vec3 = .{
                    (vals[1] + vals[3] + vals[5] + vals[7]) - (vals[0] + vals[2] + vals[4] + vals[6]),
                    (vals[2] + vals[3] + vals[6] + vals[7]) - (vals[0] + vals[1] + vals[4] + vals[5]),
                    (vals[4] + vals[5] + vals[6] + vals[7]) - (vals[0] + vals[1] + vals[2] + vals[3]),
                };
                if (math.dot(g, g) < 1e-12) g = .{ 0, 0, 1 };
                const nrm = math.normalize(-g);
                // the atom of the densest corner colors the vertex
                var best_k: usize = 0;
                for (1..8) |k| if (vals[k] > vals[best_k]) {
                    best_k = k;
                };
                const o = corner_off[best_k];
                var atom = owner[gidx(dims, cx + o[0], cy + o[1], cz + o[2])];
                if (atom == none) atom = in.atom[0];
                cell_vertex[(cz * (dims[1] - 1) + cy) * (dims[0] - 1) + cx] = @intCast(mesh.vertices.items.len);
                try mesh.vertices.append(gpa, .{ .pos = .{ world[0], world[1], world[2] }, .normal = .{ nrm[0], nrm[1], nrm[2] }, .atom = atom });
            }
        }
    }
    // quads across sign-changing grid edges; the 4 cells around an edge share it
    const cdims = [3]usize{ dims[0] - 1, dims[1] - 1, dims[2] - 1 };
    const cidx = struct {
        fn f(d: [3]usize, x: usize, y: usize, z: usize) usize {
            return (z * d[1] + y) * d[0] + x;
        }
    }.f;
    var z: usize = 1;
    while (z < dims[2] - 1) : (z += 1) {
        var y: usize = 1;
        while (y < dims[1] - 1) : (y += 1) {
            var x: usize = 1;
            while (x < dims[0] - 1) : (x += 1) {
                const v0 = density[gidx(dims, x, y, z)] - p.iso;
                const in0 = v0 > 0;
                // x edge: cells (x, y-1..y, z-1..z)
                if ((density[gidx(dims, x + 1, y, z)] - p.iso > 0) != in0) {
                    const q = [4]u32{ cell_vertex[cidx(cdims, x, y - 1, z - 1)], cell_vertex[cidx(cdims, x, y, z - 1)], cell_vertex[cidx(cdims, x, y, z)], cell_vertex[cidx(cdims, x, y - 1, z)] };
                    try emitQuad(gpa, &mesh, q, in0);
                }
                // y edge: cells (x-1..x, y, z-1..z)
                if ((density[gidx(dims, x, y + 1, z)] - p.iso > 0) != in0) {
                    const q = [4]u32{ cell_vertex[cidx(cdims, x - 1, y, z - 1)], cell_vertex[cidx(cdims, x - 1, y, z)], cell_vertex[cidx(cdims, x, y, z)], cell_vertex[cidx(cdims, x, y, z - 1)] };
                    try emitQuad(gpa, &mesh, q, in0);
                }
                // z edge: cells (x-1..x, y-1..y, z)
                if ((density[gidx(dims, x, y, z + 1)] - p.iso > 0) != in0) {
                    const q = [4]u32{ cell_vertex[cidx(cdims, x - 1, y - 1, z)], cell_vertex[cidx(cdims, x, y - 1, z)], cell_vertex[cidx(cdims, x, y, z)], cell_vertex[cidx(cdims, x - 1, y, z)] };
                    try emitQuad(gpa, &mesh, q, in0);
                }
            }
        }
    }
    if (p.smooth > 0 and mesh.indices.items.len > 0) try smoothMesh(gpa, &mesh, p.smooth);
    try analyticNormals(gpa, &mesh, in, p, reach_factor);
    return mesh;
}

/// Replace the normals with the exact gradient of the Gaussian density at each
/// vertex (the grid gradient is quantized and shows as terraces under the outline pass).
fn analyticNormals(gpa: std.mem.Allocator, mesh: *Mesh, in: Input, p: Params, reach_factor: f32) !void {
    const n = in.pos.len;
    if (n == 0 or mesh.vertices.items.len == 0) return;
    var max_reach: f32 = 0;
    var lo: Vec3 = @splat(std.math.inf(f32));
    for (in.pos, in.radius) |q, r| {
        max_reach = @max(max_reach, (r + p.inflate) * reach_factor);
        lo = @min(lo, @as(Vec3, q));
    }
    const cell = max_reach;
    // bucket atoms by cell (CSR)
    var dims: [3]usize = .{ 1, 1, 1 };
    var hi: Vec3 = @splat(-std.math.inf(f32));
    for (in.pos) |q| hi = @max(hi, @as(Vec3, q));
    const ext: [3]f32 = hi - lo;
    for (0..3) |k| dims[k] = @as(usize, @intFromFloat(@floor(ext[k] / cell))) + 1;
    const ncell = dims[0] * dims[1] * dims[2];
    const starts = try gpa.alloc(u32, ncell + 1);
    defer gpa.free(starts);
    @memset(starts, 0);
    const cellOf = struct {
        fn f(d: [3]usize, l: Vec3, c: f32, q: Vec3) [3]usize {
            const rel: [3]f32 = (q - l) / @as(Vec3, @splat(c));
            var o: [3]usize = undefined;
            for (0..3) |k| o[k] = @intCast(std.math.clamp(@as(i64, @intFromFloat(@floor(rel[k]))), 0, @as(i64, @intCast(d[k])) - 1));
            return o;
        }
    }.f;
    for (in.pos) |q| {
        const o = cellOf(dims, lo, cell, q);
        starts[(o[2] * dims[1] + o[1]) * dims[0] + o[0] + 1] += 1;
    }
    for (1..ncell + 1) |k| starts[k] += starts[k - 1];
    const order = try gpa.alloc(u32, n);
    defer gpa.free(order);
    const fill = try gpa.alloc(u32, ncell);
    defer gpa.free(fill);
    @memset(fill, 0);
    for (in.pos, 0..) |q, i| {
        const o = cellOf(dims, lo, cell, q);
        const ci = (o[2] * dims[1] + o[1]) * dims[0] + o[0];
        order[starts[ci] + fill[ci]] = @intCast(i);
        fill[ci] += 1;
    }
    for (mesh.vertices.items) |*v| {
        const x: Vec3 = v.pos;
        const o = cellOf(dims, lo, cell, x);
        var grad: Vec3 = .{ 0, 0, 0 };
        var best: f32 = 0;
        var best_atom: u32 = v.atom;
        var dz: i64 = -1;
        while (dz <= 1) : (dz += 1) {
            const z = @as(i64, @intCast(o[2])) + dz;
            if (z < 0 or z >= dims[2]) continue;
            var dy: i64 = -1;
            while (dy <= 1) : (dy += 1) {
                const y = @as(i64, @intCast(o[1])) + dy;
                if (y < 0 or y >= dims[1]) continue;
                var dx: i64 = -1;
                while (dx <= 1) : (dx += 1) {
                    const xx = @as(i64, @intCast(o[0])) + dx;
                    if (xx < 0 or xx >= dims[0]) continue;
                    const ci: usize = @intCast((z * @as(i64, @intCast(dims[1])) + y) * @as(i64, @intCast(dims[0])) + xx);
                    for (order[starts[ci]..starts[ci + 1]]) |ai| {
                        const r = in.radius[ai] + p.inflate;
                        const d: Vec3 = x - @as(Vec3, in.pos[ai]);
                        const d2 = math.dot(d, d);
                        const inv_r2 = 1.0 / (r * r);
                        const val = @exp(-p.blob * (d2 * inv_r2 - 1.0));
                        if (val < 1e-4) continue;
                        // dρ/dx = -2·blob/R² · d · val
                        grad += d * @as(Vec3, @splat(-2.0 * p.blob * inv_r2 * val));
                        if (val > best) {
                            best = val;
                            best_atom = in.atom[ai];
                        }
                    }
                }
            }
        }
        if (math.dot(grad, grad) > 1e-16) v.normal = math.normalize(-grad);
        v.atom = best_atom;
    }
}

fn emitQuad(gpa: std.mem.Allocator, mesh: *Mesh, q: [4]u32, flip: bool) !void {
    for (q) |v| if (v == none) return;
    if (flip) {
        try mesh.indices.appendSlice(gpa, &.{ q[0], q[2], q[1], q[0], q[3], q[2] });
    } else {
        try mesh.indices.appendSlice(gpa, &.{ q[0], q[1], q[2], q[0], q[2], q[3] });
    }
}

/// Laplacian smoothing of positions (and re-averaged normals) over the triangle adjacency.
fn smoothMesh(gpa: std.mem.Allocator, mesh: *Mesh, passes: u8) !void {
    const verts = mesh.vertices.items;
    const idx = mesh.indices.items;
    const sum = try gpa.alloc(Vec3, verts.len);
    defer gpa.free(sum);
    const cnt = try gpa.alloc(f32, verts.len);
    defer gpa.free(cnt);
    for (0..passes) |_| {
        @memset(sum, .{ 0, 0, 0 });
        @memset(cnt, 0);
        var t: usize = 0;
        while (t + 2 < idx.len) : (t += 3) {
            const a = idx[t];
            const b = idx[t + 1];
            const cc = idx[t + 2];
            const pa: Vec3 = verts[a].pos;
            const pb: Vec3 = verts[b].pos;
            const pc: Vec3 = verts[cc].pos;
            sum[a] += pb + pc;
            cnt[a] += 2;
            sum[b] += pa + pc;
            cnt[b] += 2;
            sum[cc] += pa + pb;
            cnt[cc] += 2;
        }
        for (verts, 0..) |*v, i| if (cnt[i] > 0) {
            const avg = sum[i] / @as(Vec3, @splat(cnt[i]));
            const cur: Vec3 = v.pos;
            v.pos = cur + (avg - cur) * @as(Vec3, @splat(0.5));
        };
    }
    // normals from the smoothed faces, blended with the density gradient already stored
    @memset(sum, .{ 0, 0, 0 });
    var t: usize = 0;
    while (t + 2 < idx.len) : (t += 3) {
        const a = idx[t];
        const b = idx[t + 1];
        const cc = idx[t + 2];
        const pa: Vec3 = verts[a].pos;
        const pb: Vec3 = verts[b].pos;
        const pc: Vec3 = verts[cc].pos;
        const fnrm = math.cross(pb - pa, pc - pa);
        sum[a] += fnrm;
        sum[b] += fnrm;
        sum[cc] += fnrm;
    }
    for (verts, 0..) |*v, i| {
        const g: Vec3 = v.normal;
        const f = sum[i];
        if (math.dot(f, f) < 1e-20) continue;
        const blended = math.normalize(f) + g;
        if (math.dot(blended, blended) > 1e-12) v.normal = math.normalize(blended);
    }
}

test "gaussian surface of two atoms is a closed smooth mesh" {
    const gpa = std.testing.allocator;
    const pos = [_][3]f32{ .{ 0, 0, 0 }, .{ 2.5, 0, 0 } };
    const rad = [_]f32{ 1.7, 1.7 };
    const atoms = [_]u32{ 0, 1 };
    var mesh = try build(gpa, .{ .pos = &pos, .radius = &rad, .atom = &atoms }, .{ .spacing = 0.4 });
    defer mesh.deinit(gpa);
    try std.testing.expect(mesh.vertices.items.len > 100);
    try std.testing.expect(mesh.indices.items.len % 3 == 0);
    // every index valid, unit normals, vertices around the expected radius (~2.6 Å) and atom ids 0/1
    var left: usize = 0;
    for (mesh.vertices.items) |v| {
        const n: Vec3 = v.normal;
        try std.testing.expectApproxEqAbs(@as(f32, 1), math.length(n), 1e-3);
        try std.testing.expect(v.atom == 0 or v.atom == 1);
        if (v.atom == 0) left += 1;
        const p: Vec3 = v.pos;
        const d = @min(math.length(p), math.length(p - Vec3{ 2.5, 0, 0 }));
        try std.testing.expect(d > 1.8 and d < 3.6);
    }
    try std.testing.expect(left > 0 and left < mesh.vertices.items.len);
    for (mesh.indices.items) |i| try std.testing.expect(i < mesh.vertices.items.len);
    // closed surface: every edge is shared by exactly two triangles
    var edges: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    defer edges.deinit(gpa);
    var t: usize = 0;
    while (t + 2 < mesh.indices.items.len) : (t += 3) {
        const tri = mesh.indices.items[t .. t + 3];
        for (0..3) |k| {
            const a = tri[k];
            const b = tri[(k + 1) % 3];
            const key = (@as(u64, @min(a, b)) << 32) | @max(a, b);
            const gop = try edges.getOrPut(gpa, key);
            if (!gop.found_existing) gop.value_ptr.* = 0;
            gop.value_ptr.* += 1;
        }
    }
    var it = edges.valueIterator();
    while (it.next()) |cnt| try std.testing.expectEqual(@as(u32, 2), cnt.*);
}
