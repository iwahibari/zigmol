//! Sequence panel (docs/SPEC.md §5): one block per chain. The header has a fold
//! chevron (sequence only), a tri-state checkbox (whole-chain selection), the chain
//! color swatch, name and residue count, and an eye that hides / shows the chain in
//! 3D (the sequence stays). Polymer residues are one-letter cells of a fixed size (as
//! many per row as the dock width holds), with the secondary structure as background and
//! the first residue number of each row in the left gutter; other residues (ligands,
//! ions) are named chips after the rows. Clicks and drags issue `select` commands;
//! the highlight comes straight from the shared selection, so 3D and sequence never
//! disagree.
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

/// Cell size (logical px): the density never changes, the dock width only changes the residues per row.
pub const cell_w_px: f32 = 12;
pub const cell_h_px: f32 = 16;

/// Residues per row for the available width.
pub fn pickPerRow(avail_w: f32, scale: f32) usize {
    return @max(1, @as(usize, @intFromFloat(@floor(avail_w / (cell_w_px * scale)))));
}

pub const DragState = struct {
    model: usize,
    chain: usize,
    start: usize, // residue index within the chain's displayed list
    current: usize,
};

/// Representation a chain had when the eye hid it, replayed when it is shown again.
const Remembered = struct { model: u16, chain: u16, repr: u8 };

/// Work lists the draw reuses every frame (no per-frame heap allocation).
pub const Scratch = struct {
    polymer: std.ArrayList(u32) = .empty,
    hetero: std.ArrayList(u32) = .empty,
    sel_cmd: std.ArrayList(u8) = .empty,
    matched: std.ArrayList(bool) = .empty,

    pub fn deinit(s: *Scratch, gpa: std.mem.Allocator) void {
        s.polymer.deinit(gpa);
        s.hetero.deinit(gpa);
        s.sel_cmd.deinit(gpa);
        s.matched.deinit(gpa);
    }
};

pub const State = struct {
    /// Kept across `reset` (see app.zig when the models change).
    scratch: Scratch = .{},
    drag: ?DragState = null,
    /// Residues matching the search last frame (for the panel's count).
    match_count: usize = 0,
    /// Chains whose sequence is folded (header only); keyed by chainKey.
    collapsed: std.StaticBitSet(4096) = .empty,
    remembered: [32]Remembered = undefined,
    remembered_n: usize = 0,

    fn chainKey(mi: usize, ci: usize) usize {
        return (mi * 64 + ci) % 4096; // distinct for up to 64 chains per model
    }

    fn remember(st: *State, mi: usize, ci: usize, repr: u8) void {
        for (st.remembered[0..st.remembered_n]) |*r| if (r.model == mi and r.chain == ci) {
            r.repr = repr;
            return;
        };
        const slot = if (st.remembered_n < st.remembered.len) st.remembered_n else st.remembered.len - 1;
        st.remembered[slot] = .{ .model = @intCast(mi), .chain = @intCast(ci), .repr = repr };
        if (st.remembered_n < st.remembered.len) st.remembered_n += 1;
    }

    fn recall(st: *const State, mi: usize, ci: usize) ?u8 {
        for (st.remembered[0..st.remembered_n]) |r| if (r.model == mi and r.chain == ci) return r.repr;
        return null;
    }
};

pub const Context = struct {
    engine: *Engine,
    scene: *Scene,
    picker: *Picker,
    state: *State,
    font_mono: [*c]c.ImFont,
    font_ui: [*c]c.ImFont,
    scale: f32,
    /// Search pattern over the one-letter sequence (case-insensitive; X, . or ? match any residue).
    search: []const u8 = "",
    /// Select every match this frame (Enter in the search line).
    select_matches: bool = false,
    /// Out: a delayed tooltip is pending, keep redrawing (layout ORs it into its own flag).
    keep_awake: bool = false,
};

/// Does the pattern match the polymer residues starting at `start`? Spaces in the pattern are ignored.
pub fn matchesAt(m: *const Structure, polymer: []const u32, start: usize, pattern: []const u8) bool {
    var i = start;
    for (pattern) |pc| {
        if (pc == ' ') continue;
        if (i >= polymer.len) return false;
        const r = &m.residues[polymer[i]];
        const code = std.ascii.toUpper(structure.oneLetter(r.compId()));
        const want = std.ascii.toUpper(pc);
        if (want != 'X' and want != '.' and want != '?' and want != code) return false;
        i += 1;
    }
    return true;
}

/// Residues of the pattern (letters only).
fn patternLen(pattern: []const u8) usize {
    var n: usize = 0;
    for (pattern) |pc| if (pc != ' ') {
        n += 1;
    };
    return n;
}

fn residueSelected(m: *const Structure, r: *const structure.Residue) bool {
    for (r.atom_start..r.atom_start + r.atom_count) |i| if (m.selected.isSet(i)) return true;
    return false;
}

const Tri = enum { none, some, all };

/// Whole-chain selection state over all its atoms.
fn chainSelection(m: *const Structure, ch: *const structure.Chain) Tri {
    if (ch.residue_count == 0) return .none;
    const r0 = m.residues[ch.residue_start];
    const r1 = m.residues[ch.residue_start + ch.residue_count - 1];
    var on: usize = 0;
    var total: usize = 0;
    for (r0.atom_start..r1.atom_start + r1.atom_count) |i| {
        total += 1;
        if (m.selected.isSet(i)) on += 1;
    }
    if (on == 0) return .none;
    return if (on == total) .all else .some;
}

/// OR of the representations of the chain's atoms (0 = hidden in 3D).
fn chainRepr(m: *const Structure, ch: *const structure.Chain) u8 {
    if (ch.residue_count == 0) return 0;
    const r0 = m.residues[ch.residue_start];
    const r1 = m.residues[ch.residue_start + ch.residue_count - 1];
    var bits: u8 = 0;
    for (r0.atom_start..r1.atom_start + r1.atom_count) |i| bits |= @as(u8, @bitCast(m.atom_repr[i]));
    return bits;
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

fn residueColor(m: *const Structure, r: *const structure.Residue) theme.Rgb {
    if (r.atom_count == 0) return theme.text_muted;
    var i: usize = r.atom_start;
    for (r.atom_start..r.atom_start + r.atom_count) |k| if (m.atom_element[k] == 6) {
        i = k;
        break;
    };
    const col = m.atom_color[i];
    return .{ .r = col[0], .g = col[1], .b = col[2] };
}

/// Polymer residues (one-letter cells) and the rest except water (chips).
fn splitResidues(m: *const Structure, ch: *const structure.Chain, polymer: *std.ArrayList(u32), hetero: *std.ArrayList(u32), gpa: std.mem.Allocator) !void {
    polymer.clearRetainingCapacity();
    hetero.clearRetainingCapacity();
    for (ch.residue_start..ch.residue_start + ch.residue_count) |ri| {
        const r = &m.residues[ri];
        if (structure.isWater(r.compId())) continue;
        if (r.is_standard) try polymer.append(gpa, @intCast(ri)) else try hetero.append(gpa, @intCast(ri));
    }
}

/// Put the chain's one-letter sequence (polymer residues) on the clipboard.
fn copySequence(gpa: std.mem.Allocator, m: *const Structure, ch: *const structure.Chain, polymer: []const u32) void {
    const text = gpa.alloc(u8, polymer.len + 1) catch return;
    defer gpa.free(text);
    for (polymer, 0..) |ri, i| text[i] = structure.oneLetter(m.residues[ri].compId());
    text[polymer.len] = 0;
    c.igSetClipboardText(@ptrCast(text.ptr));
    @import("../log.zig").info("copied chain {s}: {d} residues", .{ ch.name(), polymer.len });
}

/// Selection verb for a click: an already selected residue is deselected, ctrl adds, plain replaces.
fn selectVerb(ctrl: bool, already: bool) []const u8 {
    return if (already) "select subtract" else if (ctrl) "select add" else "select";
}

/// Tri-state checkbox (14 px): empty / dash / check. Returns true when clicked.
fn checkbox(id: [:0]const u8, pos: w.Vec2, state: Tri, scale: f32) bool {
    const sz = 14 * scale;
    c.igSetCursorScreenPos(pos);
    const clicked = c.igInvisibleButton(id.ptr, w.v2(sz, sz), 0);
    const hovered = c.igIsItemHovered(0);
    const dl = c.igGetWindowDrawList();
    const p1 = w.v2(pos.x + sz, pos.y + sz);
    const fill = if (state == .all) theme.selection else theme.field_bg;
    c.ImDrawList_AddRectFilled(dl, pos, p1, theme.col32(fill, 255), 2 * scale, 0);
    const border = if (state != .none) theme.selection else if (hovered) theme.text else theme.field_border;
    c.ImDrawList_AddRect(dl, pos, p1, theme.col32(border, 255), 2 * scale, 1, 0);
    switch (state) {
        .none => {},
        .some => c.ImDrawList_AddRectFilled(dl, w.v2(pos.x + 3 * scale, pos.y + sz / 2 - scale), w.v2(p1.x - 3 * scale, pos.y + sz / 2 + scale), theme.col32(theme.selection, 255), 0, 0),
        .all => {
            const k = sz / 16;
            c.ImDrawList_AddLine(dl, w.v2(pos.x + 3.5 * k, pos.y + 8.5 * k), w.v2(pos.x + 6.5 * k, pos.y + 11.5 * k), theme.col32(theme.selection_text, 255), 1.8 * scale, 0);
            c.ImDrawList_AddLine(dl, w.v2(pos.x + 6.5 * k, pos.y + 11.5 * k), w.v2(pos.x + 12.5 * k, pos.y + 4.5 * k), theme.col32(theme.selection_text, 255), 1.8 * scale, 0);
        },
    }
    return clicked;
}

/// Named residue chip ("HEM 201") with a color dot; `on` = selected. Returns the click.
fn residueChip(id: [:0]const u8, pos: w.Vec2, label: []const u8, dot: theme.Rgb, on: bool, scale: f32) struct { clicked: bool, x1: f32 } {
    const h = 18 * scale;
    const tw = w.textSize(label).x;
    const width = 7 * scale + 7 * scale + 5 * scale + tw + 7 * scale;
    c.igSetCursorScreenPos(pos);
    const clicked = c.igInvisibleButton(id.ptr, w.v2(width, h), 0);
    const hovered = c.igIsItemHovered(0);
    const dl = c.igGetWindowDrawList();
    const p1 = w.v2(pos.x + width, pos.y + h);
    if (on) c.ImDrawList_AddRectFilled(dl, pos, p1, theme.col32(theme.selection, 255), 2 * scale, 0) else if (hovered) c.ImDrawList_AddRectFilled(dl, pos, p1, theme.col32(theme.hover_bg, 255), 2 * scale, 0);
    c.ImDrawList_AddRect(dl, pos, p1, theme.col32(if (on) theme.selection else if (hovered) theme.border_active else theme.border, 255), 2 * scale, 1, 0);
    c.ImDrawList_AddCircleFilled(dl, w.v2(pos.x + 10.5 * scale, pos.y + h / 2), 3.5 * scale, theme.col32(dot, 255), 0);
    const ty = pos.y + (h - c.igGetTextLineHeight()) / 2;
    c.ImDrawList_AddText_Vec2(dl, w.v2(pos.x + 19 * scale, ty), theme.col32(if (on) theme.selection_text else theme.text_soft, 255), label.ptr, label.ptr + label.len);
    return .{ .clicked = clicked, .x1 = p1.x };
}

pub fn draw(ctx: *Context) void {
    const s = ctx.scale;
    const scene = ctx.scene;
    const st = ctx.state;
    if (scene.models.items.len == 0) {
        w.textColored(theme.text_muted, "No structure loaded. Open a file or PDB id: open 1crn");
        return;
    }
    const gpa = scene.gpa;
    const polymer = &st.scratch.polymer;
    const hetero = &st.scratch.hetero;

    const win_y0 = c.igGetWindowPos().y;
    const win_y1 = win_y0 + c.igGetWindowHeight();
    const x0 = c.igGetCursorScreenPos().x;
    const avail_w = c.igGetContentRegionAvail().x;
    const gutter_w = 30 * s;
    const grid_x0 = x0 + gutter_w;
    const grid_w = @max(avail_w - gutter_w, 10 * s);
    const per_row = pickPerRow(grid_w, s);
    const cell_w = cell_w_px * s;
    const cell_h = cell_h_px * s;
    const row_pitch = cell_h + 2 * s;
    const header_h = 24 * s;
    const chip_h = 18 * s;
    const dl = c.igGetWindowDrawList();
    const mouse = io_shim.mousePos();
    const ctrl = io_shim.zm_io_key_ctrl();
    var id_buf: [48]u8 = undefined;
    var cmd_buf: [160]u8 = undefined;
    const plen = patternLen(ctx.search);
    var match_count: usize = 0;
    const sel_cmd = &st.scratch.sel_cmd;
    sel_cmd.clearRetainingCapacity();
    const matched = &st.scratch.matched;

    for (scene.models.items, 0..) |m, mi| {
        for (m.chains, 0..) |*ch, ci| {
            splitResidues(m, ch, polymer, hetero, gpa) catch return;
            const n = polymer.items.len;
            // search: mark every residue covered by a match; collect ranges for Enter
            matched.clearRetainingCapacity();
            matched.appendNTimes(gpa, false, n) catch return;
            if (plen > 0) {
                var i: usize = 0;
                while (i + plen <= n) : (i += 1) {
                    if (!matchesAt(m, polymer.items, i, ctx.search)) continue;
                    match_count += 1;
                    for (i..i + plen) |j| matched.items[j] = true;
                    if (ctx.select_matches and sel_cmd.items.len < 900) {
                        const ra = &m.residues[polymer.items[i]];
                        const rb = &m.residues[polymer.items[i + plen - 1]];
                        var sb: [64]u8 = undefined;
                        const part = if (plen == 1) spec.residueSpec(&sb, mi, m, polymer.items[i]) else std.fmt.bufPrint(&sb, "#{d}/{s}:{d}-{d}", .{ mi + 1, ch.name(), @min(ra.seq, rb.seq), @max(ra.seq, rb.seq) }) catch "";
                        sel_cmd.appendSlice(gpa, if (sel_cmd.items.len == 0) "select " else " | ") catch return;
                        sel_cmd.appendSlice(gpa, part) catch return;
                    }
                }
            }
            if (n == 0 and hetero.items.len == 0) continue;
            const key = State.chainKey(mi, ci);
            const collapsed = st.collapsed.isSet(key);
            const rows = if (collapsed) 0 else (n + per_row - 1) / per_row;
            const y0 = c.igGetCursorScreenPos().y;

            // ---- header: fold, checkbox, swatch, name, count … eye
            var hx = x0;
            const fold_w = 18 * s;
            c.igSetCursorScreenPos(w.v2(hx, y0 + (header_h - 20 * s) / 2));
            if (w.iconButton(w.fmtZ(&id_buf, "##seq-fold-{d}-{d}", .{ mi, ci }), if (collapsed) .chevron_right else .chevron_down, false, .{ .w = 18, .h = 20, .icon_size = 12, .color = theme.text_muted }, s)) {
                st.collapsed.toggle(key);
            }
            if (w.itemTooltip(ctx.font_ui, if (collapsed) "Show sequence" else "Fold sequence")) ctx.keep_awake = true;
            hx += fold_w + 8 * s;

            const col = chainColor(m, ch);
            c.igSetCursorScreenPos(w.v2(hx, y0 + (header_h - 12 * s) / 2));
            if (w.swatch(w.fmtZ(&id_buf, "##chain-sw-{d}-{d}", .{ mi, ci }), col, 12, s)) {
                var lb: [32]u8 = undefined;
                var pb: [48]u8 = undefined;
                ctx.picker.show(
                    std.fmt.bufPrint(&lb, "Chain {s}", .{ch.name()}) catch "Chain",
                    std.fmt.bufPrint(&pb, "color #{d}/{s} ", .{ mi + 1, ch.name() }) catch "color ",
                    .{ col.r, col.g, col.b },
                    w.v2(hx, y0 + header_h),
                );
            }
            hx += 12 * s + 8 * s;

            var hb: [48]u8 = undefined;
            const name = if (scene.models.items.len > 1) w.fmtZ(&hb, "#{d} {s}", .{ mi + 1, ch.name() }) else w.fmtZ(&hb, "{s}", .{ch.name()});
            c.igSetCursorScreenPos(w.v2(hx, y0 + (header_h - c.igGetTextLineHeight()) / 2));
            w.textSlice(name);
            hx = c.igGetItemRectMax().x + 8 * s;
            w.pushFont(ctx.font_mono, theme.font_tiny);
            var rb: [24]u8 = undefined;
            c.igSetCursorScreenPos(w.v2(hx, y0 + (header_h - c.igGetTextLineHeight()) / 2));
            w.textColored(theme.text_dim, w.fmtZ(&rb, "{d}", .{if (n > 0) n else hetero.items.len}));
            w.popFont();
            // residue numbering: -/+ shift the whole chain by 1 (Shift: 10)
            if (n > 0) {
                hx = c.igGetItemRectMax().x + 6 * s;
                const step: i32 = if (io_shim.zm_io_key_shift()) 10 else 1;
                c.igSetCursorScreenPos(w.v2(hx, y0 + (header_h - 18 * s) / 2));
                if (w.iconButton(w.fmtZ(&id_buf, "##seq-num-dn-{d}-{d}", .{ mi, ci }), .minus, false, .{ .w = 18, .h = 18, .icon_size = 11, .color = theme.text_dim }, s)) {
                    _ = ctx.engine.run(.gui, w.fmtZ(&cmd_buf, "renumber #{d}/{s} -{d}", .{ mi + 1, ch.name(), step }));
                }
                if (w.itemTooltip(ctx.font_ui, "Numbering −1 (Shift: −10)")) ctx.keep_awake = true;
                c.igSetCursorScreenPos(w.v2(hx + 18 * s, y0 + (header_h - 18 * s) / 2));
                if (w.iconButton(w.fmtZ(&id_buf, "##seq-num-up-{d}-{d}", .{ mi, ci }), .plus, false, .{ .w = 18, .h = 18, .icon_size = 11, .color = theme.text_dim }, s)) {
                    _ = ctx.engine.run(.gui, w.fmtZ(&cmd_buf, "renumber #{d}/{s} +{d}", .{ mi + 1, ch.name(), step }));
                }
                if (w.itemTooltip(ctx.font_ui, "Numbering +1 (Shift: +10)")) ctx.keep_awake = true;
            }

            // right end: select chain, copy, eye
            const tri = chainSelection(m, ch);
            if (checkbox(w.fmtZ(&id_buf, "##seq-cb-{d}-{d}", .{ mi, ci }), w.v2(x0 + avail_w - 48 * s - 8 * s - 14 * s, y0 + (header_h - 14 * s) / 2), tri, s)) {
                _ = ctx.engine.run(.gui, w.fmtZ(&cmd_buf, "{s} #{d}/{s}", .{ if (tri == .all) "select subtract" else "select add", mi + 1, ch.name() }));
            }
            if (w.itemTooltip(ctx.font_ui, if (tri == .all) "Deselect chain" else "Select chain")) ctx.keep_awake = true;

            // copy the one-letter sequence
            if (n > 0) {
                c.igSetCursorScreenPos(w.v2(x0 + avail_w - 48 * s, y0 + (header_h - 20 * s) / 2));
                if (w.iconButton(w.fmtZ(&id_buf, "##seq-copy-{d}-{d}", .{ mi, ci }), .copy, false, .{ .w = 24, .h = 20, .icon_size = 14, .color = theme.text_muted }, s)) {
                    copySequence(gpa, m, ch, polymer.items);
                }
                if (w.itemTooltip(ctx.font_ui, "Copy sequence")) ctx.keep_awake = true;
            }
            const repr_bits = chainRepr(m, ch);
            const visible = repr_bits != 0;
            c.igSetCursorScreenPos(w.v2(x0 + avail_w - 24 * s, y0 + (header_h - 20 * s) / 2));
            if (w.iconButton(w.fmtZ(&id_buf, "##seq-eye-{d}-{d}", .{ mi, ci }), if (visible) .eye else .eye_off, false, .{ .w = 24, .h = 20, .icon_size = 15, .color = if (visible) theme.text_muted else theme.err_red }, s)) {
                if (visible) {
                    st.remember(mi, ci, repr_bits);
                    _ = ctx.engine.run(.gui, w.fmtZ(&cmd_buf, "hide #{d}/{s}", .{ mi + 1, ch.name() }));
                } else {
                    const bits = st.recall(mi, ci) orelse (if (n > 0) @as(u8, @bitCast(structure.Repr{ .cartoon = true })) else @as(u8, @bitCast(structure.Repr{ .sticks = true })));
                    const names = [_]struct { bit: structure.Repr, name: []const u8 }{
                        .{ .bit = .{ .cartoon = true }, .name = "cartoon" }, .{ .bit = .{ .sticks = true }, .name = "sticks" },
                        .{ .bit = .{ .spheres = true }, .name = "spheres" }, .{ .bit = .{ .ballstick = true }, .name = "ballstick" },
                        .{ .bit = .{ .lines = true }, .name = "lines" },     .{ .bit = .{ .surface = true }, .name = "surface" },
                    };
                    for (names) |it| if (bits & @as(u8, @bitCast(it.bit)) != 0) {
                        _ = ctx.engine.run(.gui, w.fmtZ(&cmd_buf, "show #{d}/{s} {s}", .{ mi + 1, ch.name(), it.name }));
                    };
                }
            }
            if (w.itemTooltip(ctx.font_ui, if (visible) "Hide chain in 3D" else "Show chain in 3D")) ctx.keep_awake = true;

            // ---- folded: header only
            const grid_y0 = y0 + header_h + 2 * s;
            if (collapsed) {
                c.igSetCursorScreenPos(w.v2(x0, y0 + header_h + 8 * s));
                continue;
            }
            const grid_h = @as(f32, @floatFromInt(rows)) * row_pitch;
            const block_visible = !(grid_y0 + grid_h < win_y0 or grid_y0 > win_y1);

            // one invisible button covers all rows of this chain
            var hover_idx: ?usize = null;
            if (rows > 0) {
                c.igSetCursorScreenPos(w.v2(grid_x0, grid_y0));
                _ = c.igInvisibleButton(w.fmtZ(&id_buf, "##seq-{d}-{d}", .{ mi, ci }), w.v2(cell_w * @as(f32, @floatFromInt(per_row)), grid_h), 0);
                const hovered = c.igIsItemHovered(0);
                const active = c.igIsItemActive();
                if (hovered or active) {
                    const rel_y = mouse.y - grid_y0;
                    const row: isize = @intFromFloat(@floor(rel_y / row_pitch));
                    const colf = @floor((mouse.x - grid_x0) / cell_w);
                    if (row >= 0 and colf >= 0 and colf < @as(f32, @floatFromInt(per_row))) {
                        const idx: usize = @as(usize, @intCast(row)) * per_row + @as(usize, @intFromFloat(colf));
                        if (idx < n) hover_idx = idx;
                    }
                }
                // drag selection
                if (active and hover_idx != null) {
                    if (st.drag) |*d| {
                        if (d.model == mi and d.chain == ci) d.current = hover_idx.?;
                    } else if (c.igIsMouseClicked_Bool(c.ImGuiMouseButton_Left, false)) {
                        st.drag = .{ .model = mi, .chain = ci, .start = hover_idx.?, .current = hover_idx.? };
                    }
                }
                if (st.drag) |d| if (d.model == mi and d.chain == ci and c.igIsMouseReleased_Nil(c.ImGuiMouseButton_Left)) {
                    const a = polymer.items[@min(d.start, d.current)];
                    const b = polymer.items[@max(d.start, d.current)];
                    const ra = &m.residues[a];
                    const rbr = &m.residues[b];
                    const single = a == b;
                    const already = single and residueSelected(m, ra);
                    var sb: [64]u8 = undefined;
                    const spec_text = if (single)
                        spec.residueSpec(&sb, mi, m, a)
                    else
                        std.fmt.bufPrint(&sb, "#{d}/{s}:{d}-{d}", .{ mi + 1, ch.name(), @min(ra.seq, rbr.seq), @max(ra.seq, rbr.seq) }) catch "";
                    _ = ctx.engine.run(.gui, w.fmtZ(&cmd_buf, "{s} {s}", .{ selectVerb(ctrl, already), spec_text }));
                    st.drag = null;
                };
            }

            // ---- rows: number in the gutter, one-letter cells
            if (block_visible) {
                w.pushFont(ctx.font_mono, theme.font_mono);
                for (0..rows) |row| {
                    const ry = grid_y0 + @as(f32, @floatFromInt(row)) * row_pitch;
                    if (ry + row_pitch < win_y0 or ry > win_y1) continue;
                    const first = &m.residues[polymer.items[row * per_row]];
                    var tb: [16]u8 = undefined;
                    const txt = std.fmt.bufPrint(&tb, "{d}", .{first.seq}) catch "";
                    w.pushFont(ctx.font_mono, theme.font_tiny);
                    const tw = w.textSize(txt).x;
                    c.ImDrawList_AddText_Vec2(dl, w.v2(grid_x0 - 4 * s - tw, ry + (cell_h - c.igGetTextLineHeight()) / 2), theme.col32(theme.text_dim, 255), txt.ptr, txt.ptr + txt.len);
                    w.popFont();
                    for (0..per_row) |col_i| {
                        const idx = row * per_row + col_i;
                        if (idx >= n) break;
                        const r = &m.residues[polymer.items[idx]];
                        const cx = grid_x0 + cell_w * @as(f32, @floatFromInt(col_i));
                        const selected = residueSelected(m, r);
                        const in_drag = if (st.drag) |d| d.model == mi and d.chain == ci and idx >= @min(d.start, d.current) and idx <= @max(d.start, d.current) else false;
                        var bg: ?theme.Rgb = null;
                        var fg = theme.text;
                        const hit = idx < matched.items.len and matched.items[idx];
                        if (selected or in_drag) {
                            bg = theme.selection;
                            fg = theme.selection_text;
                        } else if (hit) {
                            bg = theme.warn_yellow;
                            fg = theme.selection_text;
                        } else if (r.ss == .helix) {
                            bg = theme.helix;
                            fg = theme.white;
                        } else if (r.ss == .strand) {
                            bg = theme.strand;
                            fg = theme.white;
                        }
                        if (bg) |b| c.ImDrawList_AddRectFilled(dl, w.v2(cx, ry), w.v2(cx + cell_w, ry + cell_h), theme.col32(b, 255), 0, 0);
                        if (hit and (selected or in_drag)) c.ImDrawList_AddRect(dl, w.v2(cx + 0.5, ry + 0.5), w.v2(cx + cell_w - 0.5, ry + cell_h - 0.5), theme.col32(theme.warn_yellow, 255), 0, 1.5, 0);
                        const letter = [1]u8{structure.oneLetter(r.compId())};
                        const lw = w.textSize(&letter).x;
                        c.ImDrawList_AddText_Vec2(dl, w.v2(cx + (cell_w - lw) / 2, ry + (cell_h - c.igGetTextLineHeight()) / 2), theme.col32(fg, 255), &letter, @as([*]const u8, &letter) + 1);
                        if (hover_idx != null and hover_idx.? == idx) {
                            c.ImDrawList_AddRect(dl, w.v2(cx + 0.5, ry + 0.5), w.v2(cx + cell_w - 0.5, ry + cell_h - 0.5), theme.col32(theme.text, 255), 0, 1, 0);
                            var tip: [64]u8 = undefined;
                            w.tooltip(ctx.font_ui, w.fmtZ(&tip, "{s} {d}{s} /{s}", .{ r.compId(), r.seq, if (r.ins_code != 0) &[_]u8{r.ins_code} else "", ch.name() }));
                        }
                    }
                }
                w.popFont();
            }

            // ---- chips for ligands, ions and other non-polymer residues
            var cy = grid_y0 + grid_h + (if (rows > 0) 4 * s else 0);
            if (hetero.items.len > 0) {
                w.pushFont(ctx.font_mono, theme.font_tiny);
                var cx = grid_x0;
                for (hetero.items, 0..) |ri, k| {
                    const r = &m.residues[ri];
                    var lb: [24]u8 = undefined;
                    const label = std.fmt.bufPrint(&lb, "{s} {d}{s}", .{ r.compId(), r.seq, if (r.ins_code != 0) &[_]u8{r.ins_code} else "" }) catch "";
                    const cw = 26 * s + w.textSize(label).x;
                    if (cx + cw > x0 + avail_w and cx > grid_x0) {
                        cx = grid_x0;
                        cy += chip_h + 3 * s;
                    }
                    const selected = residueSelected(m, r);
                    const chip = residueChip(w.fmtZ(&id_buf, "##seq-het-{d}-{d}-{d}", .{ mi, ci, k }), w.v2(cx, cy), label, residueColor(m, r), selected, s);
                    if (chip.clicked) {
                        var sb: [64]u8 = undefined;
                        _ = ctx.engine.run(.gui, w.fmtZ(&cmd_buf, "{s} {s}", .{ selectVerb(ctrl, selected), spec.residueSpec(&sb, mi, m, ri) }));
                    }
                    cx = chip.x1 + 4 * s;
                }
                w.popFont();
                cy += chip_h;
            }
            c.igSetCursorScreenPos(w.v2(x0, cy + 10 * s));
        }
    }
    c.igDummy(w.v2(0, 2 * s));
    st.match_count = match_count;
    if (ctx.select_matches) {
        if (sel_cmd.items.len > 0) {
            sel_cmd.append(gpa, 0) catch return;
            _ = ctx.engine.run(.gui, sel_cmd.items[0 .. sel_cmd.items.len - 1 :0]);
        } else if (plen > 0) {
            _ = ctx.engine.run(.gui, "select clear");
        }
    }
}

test "sequence search matches one-letter codes with wildcards" {
    const fixtures = @import("fixtures");
    const loader = @import("../io/loader.zig");
    const gpa = std.testing.allocator;
    var timing: loader.Timing = .{};
    const s = try loader.parseText(gpa, std.testing.io, "1crn", .pdb, fixtures.crn_pdb, &timing);
    defer {
        s.deinit();
        gpa.destroy(s);
    }
    var polymer: std.ArrayList(u32) = .empty;
    defer polymer.deinit(gpa);
    var hetero: std.ArrayList(u32) = .empty;
    defer hetero.deinit(gpa);
    try splitResidues(s, &s.chains[0], &polymer, &hetero, gpa);
    // crambin starts TTCCPSIVARSNFNVCRLPGT…
    try std.testing.expect(matchesAt(s, polymer.items, 0, "TTCC"));
    try std.testing.expect(matchesAt(s, polymer.items, 0, "ttcc"));
    try std.testing.expect(matchesAt(s, polymer.items, 0, "TXCC"));
    try std.testing.expect(matchesAt(s, polymer.items, 0, "T T C C"));
    try std.testing.expect(!matchesAt(s, polymer.items, 0, "TTCA"));
    try std.testing.expect(matchesAt(s, polymer.items, 4, "PSIV"));
    try std.testing.expect(!matchesAt(s, polymer.items, polymer.items.len - 1, "AA"));
}
