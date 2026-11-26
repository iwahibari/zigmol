//! Sequence panel (docs/SPEC.md §5): one block per chain, 50 / 25 / 10 residues per
//! row depending on the dock width, backgrounds by secondary structure and selection.
//! Clicks and drags issue `select` commands; the highlight comes straight from
//! the shared selection, so 3D and sequence never disagree.
const std = @import("std");
const c = @import("c");
const theme = @import("theme.zig");
const w = @import("widgets.zig");
const io_shim = @import("io_shim.zig");
const structure = @import("../core/structure.zig");
const Structure = structure.Structure;
const Scene = @import("../core/scene.zig").Scene;
const Engine = @import("../cmd/engine.zig").Engine;
const Picker = @import("color_picker.zig").Picker;
const spec = @import("../cmd/spec.zig");

pub const max_per_row = 50;

/// Residues per row for the available width: 50 in a wide dock, else 25, else 10 (ticks every 5).
pub fn pickPerRow(avail_w: f32, scale: f32) usize {
    if (avail_w / 50 >= 11 * scale) return 50;
    if (avail_w / 25 >= 10 * scale) return 25;
    return 10;
}

pub const DragState = struct {
    model: usize,
    chain: usize,
    start: usize, // residue index within the chain's displayed list
    current: usize,
};

pub const State = struct {
    drag: ?DragState = null,
    /// Selection generation last seen; the per-residue cache is rebuilt when it changes.
    cache_valid: bool = false,
};

pub const Context = struct {
    engine: *Engine,
    scene: *Scene,
    picker: *Picker,
    state: *State,
    font_mono: [*c]c.ImFont,
    font_ui: [*c]c.ImFont,
    scale: f32,
};

fn residueSelected(m: *const Structure, r: *const structure.Residue) bool {
    for (r.atom_start..r.atom_start + r.atom_count) |i| if (m.selected.isSet(i)) return true;
    return false;
}

fn chainColor(m: *const Structure, ch: *const structure.Chain) theme.Rgb {
    // color of the first carbon (or first atom) in the chain
    if (ch.residue_count == 0) return theme.text_muted;
    const r0 = m.residues[ch.residue_start];
    const r1 = m.residues[ch.residue_start + ch.residue_count - 1];
    var first: ?usize = null;
    for (r0.atom_start..r1.atom_start + r1.atom_count) |i| {
        if (first == null) first = i;
        if (m.atom_element[i] == 6) {
            first = i;
            break;
        }
    }
    const col = m.atom_color[first orelse return theme.text_muted];
    return .{ .r = col[0], .g = col[1], .b = col[2] };
}

/// Residues shown for a chain: everything except water.
fn displayedResidues(m: *const Structure, ch: *const structure.Chain, out: *std.ArrayList(u32), gpa: std.mem.Allocator) !void {
    out.clearRetainingCapacity();
    for (ch.residue_start..ch.residue_start + ch.residue_count) |ri| {
        if (structure.isWater(m.residues[ri].compId())) continue;
        try out.append(gpa, @intCast(ri));
    }
}

pub fn draw(ctx: *Context) void {
    const s = ctx.scale;
    const scene = ctx.scene;
    if (scene.models.items.len == 0) {
        w.textColored(theme.text_muted, "No structure loaded. Open a file or PDB id: open 1crn");
        return;
    }
    const gpa = scene.gpa;
    var list: std.ArrayList(u32) = .empty;
    defer list.deinit(gpa);

    const win_y0 = c.igGetWindowPos().y;
    const win_y1 = win_y0 + c.igGetWindowHeight();
    const x0 = c.igGetCursorScreenPos().x;
    const avail_w = c.igGetContentRegionAvail().x;
    const per_row = pickPerRow(avail_w, s);
    const cell_w = avail_w / @as(f32, @floatFromInt(per_row));
    const cell_h = 19 * s;
    const tick_h = 13 * s;
    const row_pitch = tick_h + cell_h + 2 * s;
    const dl = c.igGetWindowDrawList();
    const mouse = io_shim.mousePos();
    const ctrl = io_shim.zm_io_key_ctrl();
    var id_buf: [48]u8 = undefined;
    var cmd_buf: [160]u8 = undefined;
    var waters_total: usize = 0;

    for (scene.models.items, 0..) |m, mi| {
        for (m.chains, 0..) |*ch, ci| {
            displayedResidues(m, ch, &list, gpa) catch return;
            const n = list.items.len;
            waters_total += ch.residue_count - n;
            if (n == 0) continue;
            const rows = (n + per_row - 1) / per_row;
            const header_h = 22 * s;
            const block_h = header_h + @as(f32, @floatFromInt(rows)) * row_pitch + 10 * s;
            const y0 = c.igGetCursorScreenPos().y;
            if (y0 + block_h < win_y0 or y0 > win_y1) {
                c.igDummy(w.v2(avail_w, block_h));
                continue;
            }

            // header: swatch, "Chain A", "N residues"
            const col = chainColor(m, ch);
            c.igSetCursorScreenPos(w.v2(x0, y0 + (header_h - 12 * s) / 2));
            if (w.swatch(w.fmtZ(&id_buf, "##chain-sw-{d}-{d}", .{ mi, ci }), col, 12, s)) {
                var lb: [32]u8 = undefined;
                var pb: [48]u8 = undefined;
                ctx.picker.show(
                    std.fmt.bufPrint(&lb, "Chain {s}", .{ch.name()}) catch "Chain",
                    std.fmt.bufPrint(&pb, "color #{d}/{s} ", .{ mi + 1, ch.name() }) catch "color ",
                    .{ col.r, col.g, col.b },
                    w.v2(x0, y0 + header_h),
                );
            }
            c.igSameLine(0, 8 * s);
            c.igSetCursorPosY(c.igGetCursorPosY() + (header_h - c.igGetTextLineHeight()) / 2 - (header_h - 12 * s) / 2);
            var hb: [64]u8 = undefined;
            w.textSlice(if (scene.models.items.len > 1) w.fmtZ(&hb, "#{d} Chain {s}", .{ mi + 1, ch.name() }) else w.fmtZ(&hb, "Chain {s}", .{ch.name()}));
            c.igSameLine(0, 8 * s);
            w.pushFont(ctx.font_ui, theme.font_small);
            var rb: [48]u8 = undefined;
            w.textColored(theme.text_muted, w.fmtZ(&rb, "{d} residues", .{n}));
            w.popFont();

            // one invisible button covers all rows of this chain
            const grid_y0 = y0 + header_h;
            c.igSetCursorScreenPos(w.v2(x0, grid_y0));
            _ = c.igInvisibleButton(w.fmtZ(&id_buf, "##seq-{d}-{d}", .{ mi, ci }), w.v2(avail_w, @as(f32, @floatFromInt(rows)) * row_pitch), 0);
            const hovered = c.igIsItemHovered(0);
            const active = c.igIsItemActive();
            var hover_idx: ?usize = null;
            if (hovered or active) {
                const rel_y = mouse.y - grid_y0;
                const row: isize = @intFromFloat(@floor(rel_y / row_pitch));
                const in_cells = rel_y - @as(f32, @floatFromInt(row)) * row_pitch >= tick_h;
                const colf = @floor((mouse.x - x0) / cell_w);
                if (row >= 0 and colf >= 0 and colf < @as(f32, @floatFromInt(per_row)) and (in_cells or active)) {
                    const idx: usize = @as(usize, @intCast(row)) * per_row + @as(usize, @intFromFloat(colf));
                    if (idx < n) hover_idx = idx;
                }
            }
            // drag selection
            if (active and hover_idx != null) {
                if (ctx.state.drag) |*d| {
                    if (d.model == mi and d.chain == ci) d.current = hover_idx.?;
                } else if (c.igIsMouseClicked_Bool(c.ImGuiMouseButton_Left, false)) {
                    ctx.state.drag = .{ .model = mi, .chain = ci, .start = hover_idx.?, .current = hover_idx.? };
                }
            }
            if (ctx.state.drag) |d| if (d.model == mi and d.chain == ci and c.igIsMouseReleased_Nil(c.ImGuiMouseButton_Left)) {
                const a = list.items[@min(d.start, d.current)];
                const b = list.items[@max(d.start, d.current)];
                const ra = &m.residues[a];
                const rbr = &m.residues[b];
                const single = a == b;
                const already = single and residueSelected(m, ra);
                var sb: [64]u8 = undefined;
                const spec_text = if (single)
                    spec.residueSpec(&sb, mi, m, a)
                else
                    std.fmt.bufPrint(&sb, "#{d}/{s}:{d}-{d}", .{ mi + 1, ch.name(), @min(ra.seq, rbr.seq), @max(ra.seq, rbr.seq) }) catch "";
                const verb: []const u8 = if (ctrl and already) "select subtract" else if (ctrl) "select add" else "select";
                _ = ctx.engine.run(.gui, w.fmtZ(&cmd_buf, "{s} {s}", .{ verb, spec_text }));
                ctx.state.drag = null;
            };

            // rows
            w.pushFont(ctx.font_mono, theme.font_mono);
            for (0..rows) |row| {
                const ry = grid_y0 + @as(f32, @floatFromInt(row)) * row_pitch;
                if (ry + row_pitch < win_y0 or ry > win_y1) continue;
                // ticks: sequence numbers at every 5th position, right-aligned to the cell
                for (0..per_row / 5) |t| {
                    const idx = row * per_row + (t + 1) * 5 - 1;
                    if (idx >= n) break;
                    const r = &m.residues[list.items[idx]];
                    var tb: [16]u8 = undefined;
                    const txt = std.fmt.bufPrint(&tb, "{d}", .{r.seq}) catch "";
                    w.pushFont(ctx.font_mono, theme.font_tiny);
                    const tw = w.textSize(txt).x;
                    const tx = x0 + cell_w * @as(f32, @floatFromInt(idx % per_row + 1)) - tw - 2 * s;
                    c.ImDrawList_AddText_Vec2(dl, w.v2(tx, ry), theme.col32(theme.text_muted, 255), txt.ptr, txt.ptr + txt.len);
                    w.popFont();
                }
                // residue cells
                const cy = ry + tick_h;
                for (0..per_row) |col_i| {
                    const idx = row * per_row + col_i;
                    if (idx >= n) break;
                    const r = &m.residues[list.items[idx]];
                    const cx = x0 + cell_w * @as(f32, @floatFromInt(col_i));
                    const selected = residueSelected(m, r);
                    const in_drag = if (ctx.state.drag) |d| d.model == mi and d.chain == ci and idx >= @min(d.start, d.current) and idx <= @max(d.start, d.current) else false;
                    var bg: ?theme.Rgb = null;
                    var fg = theme.hex("#e0e0e0");
                    if (selected or in_drag) {
                        bg = theme.accent;
                        fg = theme.accent_text;
                    } else if (r.ss == .helix) {
                        bg = theme.helix;
                        fg = theme.white;
                    } else if (r.ss == .strand) {
                        bg = theme.strand;
                        fg = theme.white;
                    } else if (!r.is_standard) {
                        fg = theme.text_muted;
                    }
                    if (bg) |b| c.ImDrawList_AddRectFilled(dl, w.v2(cx, cy), w.v2(cx + cell_w, cy + cell_h), theme.col32(b, 255), 0, 0);
                    const letter = [1]u8{structure.oneLetter(r.compId())};
                    const lw = w.textSize(&letter).x;
                    c.ImDrawList_AddText_Vec2(dl, w.v2(cx + (cell_w - lw) / 2, cy + (cell_h - c.igGetTextLineHeight()) / 2), theme.col32(fg, 255), &letter, @as([*]const u8, &letter) + 1);
                    if (hover_idx != null and hover_idx.? == idx) {
                        c.ImDrawList_AddRect(dl, w.v2(cx + 0.5, cy + 0.5), w.v2(cx + cell_w - 0.5, cy + cell_h - 0.5), theme.col32(theme.text, 255), 0, 1, 0);
                        var tip: [64]u8 = undefined;
                        c.igSetTooltip("%s", w.fmtZ(&tip, "{s} {d}{s} /{s}", .{ r.compId(), r.seq, if (r.ins_code != 0) &[_]u8{r.ins_code} else "", ch.name() }).ptr);
                    }
                }
            }
            w.popFont();
            c.igSetCursorScreenPos(w.v2(x0, grid_y0 + @as(f32, @floatFromInt(rows)) * row_pitch + 10 * s));
        }
    }

    // legend + select clear (as in the mock)
    w.pushFont(ctx.font_ui, theme.font_small);
    const ly = c.igGetCursorScreenPos().y;
    var lx = x0;
    const legend = [_]struct { col: theme.Rgb, label: []const u8 }{ .{ .col = theme.helix, .label = "helix" }, .{ .col = theme.strand, .label = "strand" }, .{ .col = theme.accent, .label = "selected" } };
    for (legend) |item| {
        c.ImDrawList_AddRectFilled(dl, w.v2(lx, ly + 5 * s), w.v2(lx + 9 * s, ly + 14 * s), theme.col32(item.col, 255), 0, 0);
        c.igSetCursorScreenPos(w.v2(lx + 14 * s, ly + 2 * s));
        w.textColored(theme.text_muted, item.label);
        lx = c.igGetItemRectMax().x + 12 * s;
    }
    if (waters_total > 0) {
        var wb: [48]u8 = undefined;
        c.igSetCursorScreenPos(w.v2(lx, ly + 2 * s));
        w.textColored(theme.text_dim, w.fmtZ(&wb, "{d} waters not shown", .{waters_total}));
    }
    w.popFont();
    const btn_w = w.buttonWidth("select clear", .{ .pad_x = 10 }, s);
    c.igSetCursorScreenPos(w.v2(x0 + avail_w - btn_w, ly - 2 * s));
    if (w.outlineButton("##seq-clear", "select clear", s)) _ = ctx.engine.run(.gui, "select clear");
    c.igDummy(w.v2(0, 8 * s));
}
