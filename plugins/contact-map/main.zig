//! Sample plugin "contact-map": for every residue counts the other residues
//! with a CA within `cutoff` Å, colors the structure blue (few) → red (many)
//! and draws lines between contacting CA atoms (`contactmap [cutoff]`).
const std = @import("std");
const zm = @import("zigmol");

var cmd: i32 = -1;
var scratch: [256]u8 = undefined;
var cutoff: f32 = 8.0;
const gpa = zm.bumpAllocator(96 << 20);

export fn zm_init() i32 {
    cmd = zm.registerCommand("contactmap", "color residues by CA contact count and draw contact lines: contactmap [cutoff Å]");
    zm.panelClear();
    zm.panelLabel("contact-map: run `contactmap [cutoff]`");
    zm.panelSlider(1, "cutoff (Å)", 4, 15, cutoff);
    zm.panelButton(2, "recompute");
    return 0;
}

export fn zm_event(id: i32, value: f32) i32 {
    if (id == 1) cutoff = value;
    if (id == 2 or id == 1) compute();
    return 0;
}

export fn zm_run(c: i32, args_ptr: [*]const u8, args_len: i32) i32 {
    if (c != cmd) return -1;
    const args = std.mem.trim(u8, args_ptr[0..@intCast(args_len)], " ");
    if (args.len > 0) cutoff = std.fmt.parseFloat(f32, args) catch cutoff;
    compute();
    return 0;
}

fn compute() void {
    const n = zm.atomCount();
    if (n == 0) {
        zm.warn("contactmap: no structure open");
        return;
    }
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const coords = arena.alloc(f32, n * 3) catch return;
    _ = zm.readCoords(coords);
    const names = arena.alloc(u8, n * 4) catch return;
    _ = zm.readAtomInfo(.atom_name, names);
    const res_of = arena.alloc(u32, n) catch return;
    _ = zm.readAtomInfo(.residue_index, std.mem.sliceAsBytes(res_of));
    // CA per residue
    const nres = zm.residueCount();
    const ca = arena.alloc(i32, nres) catch return;
    @memset(ca, -1);
    for (0..n) |i| if (std.mem.eql(u8, std.mem.sliceTo(names[i * 4 ..][0..4], 0), "CA")) {
        ca[res_of[i]] = @intCast(i);
    };
    const counts = arena.alloc(u32, nres) catch return;
    @memset(counts, 0);
    var lines: std.ArrayList(f32) = .empty;
    const c2 = cutoff * cutoff;
    var pairs: usize = 0;
    for (0..nres) |a| {
        if (ca[a] < 0) continue;
        const pa = coords[@as(usize, @intCast(ca[a])) * 3 ..][0..3];
        for (a + 1..nres) |b| {
            if (ca[b] < 0) continue;
            const pb = coords[@as(usize, @intCast(ca[b])) * 3 ..][0..3];
            const dx = pa[0] - pb[0];
            const dy = pa[1] - pb[1];
            const dz = pa[2] - pb[2];
            if (dx * dx + dy * dy + dz * dz > c2) continue;
            counts[a] += 1;
            counts[b] += 1;
            pairs += 1;
            if (b > a + 2 and lines.items.len < 60000) lines.appendSlice(arena, &.{ pa[0], pa[1], pa[2], pb[0], pb[1], pb[2] }) catch {};
        }
    }
    var max: u32 = 1;
    for (counts) |v| max = @max(max, v);
    const colors = arena.alloc(u32, n) catch return;
    for (0..n) |i| {
        const t: f32 = @as(f32, @floatFromInt(counts[res_of[i]])) / @as(f32, @floatFromInt(max));
        const r: u8 = @intFromFloat(255.0 * t);
        const b: u8 = @intFromFloat(255.0 * (1 - t));
        colors[i] = zm.rgba(r, @intFromFloat(80 + 100 * (1 - @abs(2 * t - 1))), b);
    }
    _ = zm.writeColors(colors);
    zm.clearGeometry();
    _ = zm.addGeometry(.lines, lines.items, zm.rgba(255, 220, 80));
    zm.panelClear();
    zm.panelLabel("contact-map");
    zm.panelSlider(1, "cutoff (Å)", 4, 15, cutoff);
    zm.panelButton(2, "recompute");
    var row: [128]u8 = undefined;
    const text = std.fmt.bufPrint(&row, "cutoff\t{d:.1} Å\nresidues\t{d}\ncontact pairs\t{d}\nmax contacts\t{d}", .{ cutoff, nres, pairs, max }) catch return;
    zm.panelTable(text);
    zm.logf(&scratch, "contactmap: {d} residues, {d} contact pairs within {d:.1} Å (max {d})", .{ nres, pairs, cutoff, max });
}
