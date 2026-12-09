//! File > Open trajectory…: a topology (structure) file and a trajectory file in one form.
//! A multi-model .cif / .pdb carries its own topology: it opens as a structure whose models
//! are the frames, and the Topology field is ignored.
//! Each field has a Browse… button (the file chooser in `pick` mode fills the field). The
//! topology is prefilled with the structure of the current tab; left as is, only the
//! trajectory opens (`open x.xtc` attaches to that structure). A different topology opens
//! like File > Open (a new tab unless the current one is empty) and the trajectory is
//! queued behind its background load (Engine.OpenRequest.then).
const std = @import("std");
const c = @import("c");
const w = @import("widgets.zig");
const theme = @import("theme.zig");
const Engine = @import("../cmd/engine.zig").Engine;
const file_dialog = @import("file_dialog.zig");
const FileDialog = file_dialog.FileDialog;

pub const TrajectoryDialog = struct {
    open: bool = false,
    topo_buf: [std.fs.max_path_bytes]u8 = @splat(0),
    traj_buf: [std.fs.max_path_bytes]u8 = @splat(0),
    /// The topology field as prefilled (the current structure): unchanged = reuse it.
    current_buf: [std.fs.max_path_bytes]u8 = @splat(0),
    error_buf: [256]u8 = @splat(0),
    focus_traj: bool = false,

    /// Show the form; `current` is the source path of the tab's last structure ("" without one).
    pub fn show(d: *TrajectoryDialog, current: []const u8) void {
        d.open = true;
        @memset(&d.topo_buf, 0);
        @memset(&d.current_buf, 0);
        @memset(&d.traj_buf, 0);
        @memset(&d.error_buf, 0);
        const n = @min(current.len, d.topo_buf.len - 1);
        @memcpy(d.topo_buf[0..n], current[0..n]);
        @memcpy(d.current_buf[0..n], current[0..n]);
        d.focus_traj = true;
    }

    fn setError(d: *TrajectoryDialog, comptime fmt: []const u8, args: anytype) void {
        @memset(&d.error_buf, 0);
        _ = std.fmt.bufPrint(d.error_buf[0 .. d.error_buf.len - 1], fmt, args) catch {};
    }

    /// What Open does for the two fields.
    pub const Plan = union(enum) {
        /// Nothing to open (the message to show).
        err: []const u8,
        /// Only the trajectory: attach to the structure already open.
        trajectory_only,
        /// Open the topology (new tab when the current one holds models), then the trajectory.
        both,
        /// A multi-model structure file (.cif / .pdb): open it as the structure, frames included.
        self_contained,
    };

    /// Structure formats whose models are frames (mmCIF pdbx_PDB_model_num, PDB MODEL records).
    pub fn selfContained(path: []const u8) bool {
        const ext = std.fs.path.extension(path);
        for ([_][]const u8{ ".cif", ".mmcif", ".pdb", ".ent" }) |e| if (std.ascii.eqlIgnoreCase(ext, e)) return true;
        return false;
    }

    pub fn plan(topo: []const u8, traj: []const u8, current: []const u8) Plan {
        if (traj.len == 0) return .{ .err = "Choose a trajectory file (.xtc / .dcd / .nc, or a multi-model .cif / .pdb)" };
        if (selfContained(traj)) return .self_contained;
        if (topo.len == 0 or std.mem.eql(u8, topo, current)) {
            if (current.len == 0) return .{ .err = "Choose a topology file (the structure the frames belong to)" };
            return .trajectory_only;
        }
        return .both;
    }

    fn confirm(d: *TrajectoryDialog, gpa: std.mem.Allocator, engine: *Engine) void {
        _ = gpa;
        const topo = std.mem.trim(u8, std.mem.sliceTo(&d.topo_buf, 0), " ");
        const traj = std.mem.trim(u8, std.mem.sliceTo(&d.traj_buf, 0), " ");
        const current = std.mem.sliceTo(&d.current_buf, 0);
        var cb: [std.fs.max_path_bytes + 32]u8 = undefined;
        const traj_cmd = std.fmt.bufPrint(&cb, "open \"{s}\"", .{traj}) catch return;
        switch (plan(topo, traj, current)) {
            .err => |msg| {
                d.setError("{s}", .{msg});
                return;
            },
            .trajectory_only => {
                const out = engine.run(.gui, traj_cmd);
                if (!out.ok) {
                    d.setError("{s}", .{out.message});
                    return;
                }
            },
            .self_contained => {
                // like File > Open: the models of the file are its frames
                if (engine.scene.models.items.len > 0) {
                    const t = engine.run(.gui, "tab new");
                    if (!t.ok) {
                        d.setError("{s}", .{t.message});
                        return;
                    }
                }
                const out = engine.run(.gui, traj_cmd);
                if (!out.ok) {
                    d.setError("{s}", .{out.message});
                    return;
                }
            },
            .both => {
                if (engine.scene.models.items.len > 0) {
                    const t = engine.run(.gui, "tab new");
                    if (!t.ok) {
                        d.setError("{s}", .{t.message});
                        return;
                    }
                }
                var tb: [std.fs.max_path_bytes + 32]u8 = undefined;
                const topo_cmd = std.fmt.bufPrint(&tb, "open \"{s}\"", .{topo}) catch return;
                const queued_before = engine.pending_opens.items.len;
                const out = engine.run(.gui, topo_cmd);
                if (!out.ok) {
                    d.setError("{s}", .{out.message});
                    return;
                }
                if (engine.pending_opens.items.len > queued_before) {
                    // loading in the background: the trajectory follows once the structure is in
                    engine.pending_opens.items[engine.pending_opens.items.len - 1].setThen(traj_cmd);
                } else {
                    const o2 = engine.run(.gui, traj_cmd);
                    if (!o2.ok) {
                        d.setError("{s}", .{o2.message});
                        return;
                    }
                }
            },
        }
        d.open = false;
    }

    /// One row of the form: label, path field, Browse… (true when Enter was pressed in the field).
    fn row(d: *TrajectoryDialog, gpa: std.mem.Allocator, engine: *Engine, fd: *FileDialog, id: [:0]const u8, label: []const u8, hint: [:0]const u8, buf: []u8, mode: file_dialog.Mode, font_mono: [*c]c.ImFont, s: f32, focus: bool, inner_w: f32) bool {
        _ = d;
        const label_w = 90 * s;
        const y = c.igGetCursorPosY();
        c.igSetCursorPosY(y + (28 * s - c.igGetTextLineHeight()) / 2);
        w.textColored(theme.text_muted, label);
        c.igSameLine(label_w, 0);
        c.igSetCursorPosY(y);
        const browse_w = w.textSize("Browse…").x + 20 * s;
        // a fixed width: with an auto-resizing window, sizing the field from the content region
        // would feed back into the window size and grow it every frame
        c.igSetNextItemWidth(inner_w - label_w - browse_w - 8 * s);
        c.igPushStyleColor_Vec4(c.ImGuiCol_FrameBg, theme.vec4(theme.field_bg, 1));
        c.igPushStyleVar_Vec2(c.ImGuiStyleVar_FramePadding, w.v2(8 * s, (28 * s - c.igGetTextLineHeight()) / 2));
        w.pushFont(font_mono, theme.font_mono);
        if (focus) c.igSetKeyboardFocusHere(0);
        const enter = c.igInputTextWithHint(id.ptr, hint.ptr, buf.ptr, buf.len, c.ImGuiInputTextFlags_EnterReturnsTrue, null, null);
        w.popFont();
        c.igPopStyleVar(1);
        c.igPopStyleColor(1);
        c.igSameLine(0, 8 * s);
        var bid: [32]u8 = undefined;
        if (w.outlineButton(w.fmtZ(&bid, "{s}-browse", .{id}), "browse…", s)) {
            // start in the folder of what is typed, else where the last file came from
            const typed = std.mem.sliceTo(buf, 0);
            const dir: ?[]const u8 = if (typed.len > 0) std.fs.path.dirname(typed) else null;
            fd.showPick(gpa, engine.io, mode, dir orelse engine.last_opened_dir orelse engine.home_dir, buf);
        }
        return enter;
    }

    pub fn draw(d: *TrajectoryDialog, gpa: std.mem.Allocator, engine: *Engine, fd: *FileDialog, font_ui: [*c]c.ImFont, font_mono: [*c]c.ImFont, s: f32) void {
        if (!d.open) return;
        const vp = c.igGetMainViewport();
        const win_w = @min(640 * s, vp.*.WorkSize.x - 40 * s);
        const pad_x = 14 * s;
        const inner_w = win_w - 2 * pad_x; // every row lays itself out in this width
        c.igSetNextWindowPos(w.v2(vp.*.WorkPos.x + (vp.*.WorkSize.x - win_w) / 2, vp.*.WorkPos.y + vp.*.WorkSize.y * 0.3), c.ImGuiCond_Appearing, w.v2(0, 0));
        c.igPushStyleVar_Vec2(c.ImGuiStyleVar_WindowPadding, w.v2(pad_x, 12 * s));
        c.igPushStyleVar_Float(c.ImGuiStyleVar_WindowRounding, 0);
        c.igPushStyleVar_Float(c.ImGuiStyleVar_WindowBorderSize, 1);
        c.igPushStyleColor_Vec4(c.ImGuiCol_WindowBg, theme.vec4(theme.app_bg, 1));
        c.igPushStyleColor_Vec4(c.ImGuiCol_Border, theme.vec4(theme.border, 1));
        const flags: c.ImGuiWindowFlags = c.ImGuiWindowFlags_NoTitleBar | c.ImGuiWindowFlags_NoCollapse | c.ImGuiWindowFlags_NoSavedSettings | c.ImGuiWindowFlags_AlwaysAutoResize;
        var keep_open = true;
        _ = c.igBegin("##trajectory-dialog", &keep_open, flags);
        defer {
            c.igEnd();
            c.igPopStyleColor(2);
            c.igPopStyleVar(3);
        }
        // the file chooser on top of this form takes the keys while it is open
        const chooser_open = fd.open or fd.nativeBusy();
        if (!chooser_open and (!keep_open or c.igIsKeyPressed_Bool(c.ImGuiKey_Escape, false))) d.open = false;

        w.pushFont(font_ui, theme.font_ui);
        w.textSlice("Open trajectory");
        w.popFont();
        c.igSameLine(0, 12 * s);
        w.pushFont(font_ui, theme.font_small);
        w.textColored(theme.text_muted, "the frames (.xtc / .dcd / .nc) and the structure they belong to; a multi-model .cif / .pdb needs no topology");
        w.popFont();
        c.igDummy(w.v2(inner_w, 6 * s)); // pins the content width so auto-resize settles on win_w

        const focus = d.focus_traj;
        d.focus_traj = false;
        var enter = d.row(gpa, engine, fd, "##td-topo", "Topology", "structure file (.pdb / .gro / .cif …)", &d.topo_buf, .open, font_mono, s, false, inner_w);
        c.igDummy(w.v2(0, 4 * s));
        enter = d.row(gpa, engine, fd, "##td-traj", "Trajectory", "frames (.xtc / .dcd / .nc) or a multi-model .cif / .pdb", &d.traj_buf, .open_trajectory, font_mono, s, focus, inner_w) or enter;
        c.igDummy(w.v2(0, 8 * s));

        const err = std.mem.sliceTo(&d.error_buf, 0);
        if (err.len > 0) {
            w.pushFont(font_ui, theme.font_small);
            w.textColored(theme.err_red, err);
            w.popFont();
            c.igSameLine(0, 10 * s);
        }
        const bw = w.textSize("open").x + 20 * s;
        const cancel_w = w.textSize("cancel").x + 20 * s;
        const x1 = c.igGetWindowPos().x + pad_x + inner_w;
        const y = c.igGetCursorScreenPos().y;
        c.igSetCursorScreenPos(w.v2(x1 - bw, y));
        if (w.outlineButton("##td-ok", "open", s) or (enter and !chooser_open)) d.confirm(gpa, engine);
        c.igSetCursorScreenPos(w.v2(x1 - bw - 8 * s - cancel_w, y));
        if (w.outlineButton("##td-cancel", "cancel", s)) d.open = false;
        c.igDummy(w.v2(0, 2 * s));
    }
};

test "plan: trajectory alone attaches, a new topology opens both, empty fields explain" {
    const P = TrajectoryDialog;
    try std.testing.expect(P.plan("", "", "") == .err);
    try std.testing.expect(P.plan("a.gro", "", "") == .err);
    try std.testing.expect(P.plan("", "t.xtc", "") == .err);
    try std.testing.expect(P.plan("", "t.xtc", "cur.pdb") == .trajectory_only);
    try std.testing.expect(P.plan("cur.pdb", "t.xtc", "cur.pdb") == .trajectory_only);
    try std.testing.expect(P.plan("a.gro", "t.xtc", "cur.pdb") == .both);
    try std.testing.expect(P.plan("a.gro", "t.xtc", "") == .both);
    // a multi-model structure file needs no topology (and ignores one)
    try std.testing.expect(P.plan("", "traj.cif", "") == .self_contained);
    try std.testing.expect(P.plan("a.gro", "models.pdb", "cur.pdb") == .self_contained);
    try std.testing.expect(P.selfContained("x.mmCIF"));
    try std.testing.expect(!P.selfContained("x.xtc"));
}
