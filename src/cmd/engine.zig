//! Command engine: the single path through which GUI, command tab, chat and
//! plugins change scene state (CLAUDE.md 設計ルール). Parses a line, dispatches
//! to the registry, records what changed for undo, and logs every command.
const std = @import("std");
const log = @import("../log.zig");
const spec = @import("spec.zig");
const registry = @import("registry.zig");
const commands = @import("commands.zig");
const scene_mod = @import("../core/scene.zig");
const Scene = scene_mod.Scene;
const structure = @import("../core/structure.zig");
const Structure = structure.Structure;
const Camera = @import("../render/camera.zig").Camera;
pub const camera_path = @import("camera_path.zig");
const settings_mod = @import("../platform/settings.zig");
const Settings = settings_mod.Settings;
const loader = @import("../io/loader.zig");

pub const RunError = error{ CommandFailed, OutOfMemory };

/// Structured result of one command (docs/SPEC.md §6: "結果を構造化データで返す").
pub const Result = struct {
    /// Atoms affected (0 when not applicable).
    count: usize = 0,
    /// Human readable summary; valid until the next command runs.
    message: []const u8 = "",
};

pub const Outcome = struct {
    ok: bool,
    count: usize = 0,
    message: []const u8 = "",
    /// Byte offset of the error in the line, when known.
    err_pos: ?usize = null,
};

pub const Token = struct { text: []const u8, pos: usize };

/// Cursor over the argument text of one command.
pub const Args = struct {
    line: []const u8,
    i: usize,

    pub fn skipSpaces(a: *Args) void {
        while (a.i < a.line.len and (a.line[a.i] == ' ' or a.line[a.i] == '\t')) a.i += 1;
    }

    pub fn atEnd(a: *Args) bool {
        a.skipSpaces();
        return a.i >= a.line.len;
    }

    /// Next whitespace-separated word (double quotes group words).
    pub fn next(a: *Args) ?Token {
        a.skipSpaces();
        if (a.i >= a.line.len) return null;
        const start = a.i;
        if (a.line[a.i] == '"') {
            a.i += 1;
            const s = a.i;
            while (a.i < a.line.len and a.line[a.i] != '"') a.i += 1;
            const t = a.line[s..a.i];
            if (a.i < a.line.len) a.i += 1;
            return .{ .text = t, .pos = start };
        }
        while (a.i < a.line.len and a.line[a.i] != ' ' and a.line[a.i] != '\t') a.i += 1;
        return .{ .text = a.line[start..a.i], .pos = start };
    }

    pub fn peek(a: *Args) ?Token {
        const save = a.i;
        defer a.i = save;
        return a.next();
    }

    /// Everything left (trimmed), consumed.
    pub fn rest(a: *Args) []const u8 {
        a.skipSpaces();
        const r = std.mem.trimEnd(u8, a.line[a.i..], " \t");
        a.i = a.line.len;
        return r;
    }
};

pub const EditKind = enum {
    colors,
    /// The cartoon / surface / label color layers (structure.Layer); the array exists
    /// before the edit begins (Structure.ensureLayer), so the snapshot covers it.
    cartoon_colors,
    surface_colors,
    label_colors,
    repr,
    labels,
    coords,
    /// Residue numbering (`renumber`): the residue table is snapshotted whole.
    numbering,
    /// Per-atom glow / outline strength (`glow`, `outline`), and the cartoon / surface layers of
    /// each (the array exists before the edit begins, Structure.ensureAttrLayer).
    glow,
    cartoon_glow,
    surface_glow,
    outline,
    cartoon_outline,
    surface_outline,

    fn elemSize(k: EditKind) usize {
        return switch (k) {
            .colors, .cartoon_colors, .surface_colors, .label_colors => 4,
            .repr => 1,
            .labels => 1,
            .glow, .cartoon_glow, .surface_glow, .outline, .cartoon_outline, .surface_outline => 1,
            .coords => 12,
            .numbering => @sizeOf(structure.Residue),
        };
    }
};

const Snapshot = struct { model: usize, kind: EditKind, data: []u8 };
const Delta = struct { model: usize, kind: EditKind, idx: []u32, old: []u8 };
const SelSnap = struct { model: usize, bits: std.DynamicBitSetUnmanaged };

/// What one command changed, enough to reverse it.
const UndoEntry = struct {
    text: []u8 = &.{},
    /// Non-zero for commands run inside one chat turn; `undo` pops the whole group.
    group: u32 = 0,
    snapshots: std.ArrayList(Snapshot) = .empty, // arena; only while recording
    deltas: std.ArrayList(Delta) = .empty,
    selections: std.ArrayList(SelSnap) = .empty,
    camera: ?Camera = null,
    view: ?scene_mod.ViewSettings = null,
    setting: ?struct { index: usize, old: settings_mod.Value } = null,

    fn isEmpty(e: *const UndoEntry) bool {
        return e.deltas.items.len == 0 and e.selections.items.len == 0 and e.camera == null and e.view == null and e.setting == null;
    }

    fn deinit(e: *UndoEntry, gpa: std.mem.Allocator) void {
        gpa.free(e.text);
        for (e.deltas.items) |d| {
            gpa.free(d.idx);
            gpa.free(d.old);
        }
        e.deltas.deinit(gpa);
        for (e.selections.items) |*s| s.bits.deinit(gpa);
        e.selections.deinit(gpa);
        if (e.setting) |s| if (s.old == .string) gpa.free(s.old.string);
        e.* = .{};
    }
};

/// Image export requested by `save` (docs/SPEC.md §7 画像出力).
pub const SaveRequest = struct {
    path_buf: [512]u8 = undefined,
    path_len: usize = 0,
    width: u32 = 0,
    height: u32 = 0,
    transparent: bool = false,
    supersample: u32 = 1,
    /// Trajectory frame to show for this image (`movie`); null = the current one.
    frame: ?u32 = null,
    /// Camera to render with (`movie turntable|rock|keyframes`); the view's own camera is restored after.
    camera: ?Camera = null,
    /// Index into `pending_movies` when the frame goes to a gif / apng encoder instead of a file.
    movie: ?u32 = null,

    pub fn path(r: *const SaveRequest) []const u8 {
        return r.path_buf[0..r.path_len];
    }
};

/// A `save` / `movie` an agent asked for with a bare file name while a window is open: the
/// file dialog asks the person where to put it, then runs `<verb> "<chosen path>" <extra>`.
pub const SavePrompt = struct {
    pub const Verb = enum { save, movie };
    verb: Verb,
    name_buf: [256]u8 = undefined,
    name_len: usize = 0,
    /// The rest of the statement after the file name (options), as typed.
    extra_buf: [256]u8 = undefined,
    extra_len: usize = 0,

    pub fn name(p: *const SavePrompt) []const u8 {
        return p.name_buf[0..p.name_len];
    }
    pub fn extra(p: *const SavePrompt) []const u8 {
        return p.extra_buf[0..p.extra_len];
    }
};

/// A file to open in the background (see Engine.async_open).
pub const OpenRequest = struct {
    path_buf: [1024]u8 = undefined,
    path_len: usize = 0,
    /// A statement to run in the same tab once the structure is in (the trajectory dialog
    /// queues its `open x.xtc` behind the topology's load).
    then_buf: [1024]u8 = undefined,
    then_len: usize = 0,

    pub fn path(r: *const OpenRequest) []const u8 {
        return r.path_buf[0..r.path_len];
    }

    pub fn then(r: *const OpenRequest) []const u8 {
        return r.then_buf[0..r.then_len];
    }

    pub fn setThen(r: *OpenRequest, text: []const u8) void {
        r.then_len = @min(text.len, r.then_buf.len);
        @memcpy(r.then_buf[0..r.then_len], text[0..r.then_len]);
    }
};

/// A command registered at run time (by a plugin). `run` receives the rest of the line.
pub const DynCommand = struct {
    name: []const u8,
    description: []const u8,
    ctx: ?*anyopaque,
    run: *const fn (ctx: ?*anyopaque, args: []const u8, out: *[256]u8) ?usize,
};

/// A table produced by an analysis command, shown in the analysis tab
/// (docs/SPEC.md M6). Rows carry a specifier so a click can `view` them.
/// The analyses that have a page (center tab) with parameters, a Run button and the table.
pub const AnalysisKind = enum(u8) {
    measure,
    hbonds,
    contacts,
    superpose,
    sasa,

    pub const count = 5;

    pub fn title(k: AnalysisKind) []const u8 {
        return switch (k) {
            .measure => "Measure",
            .hbonds => "Hydrogen bonds",
            .contacts => "Contacts",
            .superpose => "Align",
            .sasa => "SASA",
        };
    }

    pub fn blurb(k: AnalysisKind) []const u8 {
        return switch (k) {
            .measure => "distance, angle or dihedral between selected atoms",
            .hbonds => "hydrogen bonds in the selection, drawn as dashes",
            .contacts => "residues in contact within a cutoff of the selection",
            .superpose => "superpose one model onto another by CA atoms (RMSD)",
            .sasa => "solvent accessible surface area per residue (zsasa)",
        };
    }
};

/// One analysis page (center tab): its kind, parameters and latest table.
pub const AnalysisPage = struct {
    kind: AnalysisKind,
    results: ?*Results = null,
    /// Parameters edited on the page.
    spec: [128]u8 = @splat(0),
    measure: u8 = 0, // 0 distance, 1 angle, 2 dihedral
    cutoff: f32 = 0,
    mobile: u8 = 1,
    ref: u8 = 0,

    pub fn init(kind: AnalysisKind) AnalysisPage {
        return .{ .kind = kind, .cutoff = switch (kind) {
            .hbonds => 3.5,
            .contacts => 4.0,
            else => 0,
        } };
    }
};

pub const Results = struct {
    title: []u8 = &.{},
    /// The command line that produced the table (shown in the tab; "rerun" replays it).
    command: []u8 = &.{},
    columns: [4][]const u8 = .{ "", "", "", "" },
    ncols: u8 = 0,
    rows: std.ArrayList(Row) = .empty,

    pub const Row = struct {
        cells: [4][]u8,
        /// Specifier of what the row refers to (`view` target), may be empty.
        spec: []u8,
    };

    pub const max_rows = 2000;

    pub fn clear(r: *Results, gpa: std.mem.Allocator) void {
        gpa.free(r.title);
        r.title = &.{};
        gpa.free(r.command);
        r.command = &.{};
        for (r.rows.items) |row| {
            for (row.cells[0..r.ncols]) |cell| gpa.free(cell);
            gpa.free(row.spec);
        }
        r.rows.clearRetainingCapacity();
        r.ncols = 0;
    }

    pub fn deinit(r: *Results, gpa: std.mem.Allocator) void {
        r.clear(gpa);
        r.rows.deinit(gpa);
    }

    pub fn begin(r: *Results, gpa: std.mem.Allocator, title: []const u8, columns: []const []const u8) !void {
        r.clear(gpa);
        r.title = try gpa.dupe(u8, title);
        r.ncols = @intCast(@min(columns.len, 4));
        for (columns[0..r.ncols], 0..) |col, i| r.columns[i] = col;
    }

    /// Add a row (cells and spec are copied). Rows beyond `max_rows` are dropped.
    pub fn add(r: *Results, gpa: std.mem.Allocator, cells: []const []const u8, spec_text: []const u8) !void {
        if (r.rows.items.len >= max_rows) return;
        var row: Row = .{ .cells = .{ &.{}, &.{}, &.{}, &.{} }, .spec = try gpa.dupe(u8, spec_text) };
        errdefer gpa.free(row.spec);
        for (cells[0..@min(cells.len, r.ncols)], 0..) |cell, i| row.cells[i] = try gpa.dupe(u8, cell);
        try r.rows.append(gpa, row);
    }
};

/// The plugin manager, reached by the `plugin` command (set by the app).
pub const PluginHook = struct {
    ctx: *anyopaque,
    /// `sub` is list/load/unload/reload/approve/deny; returns an arena-owned message.
    run: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, sub: []const u8, arg: []const u8) anyerror![]const u8,
};

pub const TranscriptLine = struct {
    kind: enum { input, output, err },
    text: []const u8,
};

/// One executed statement, whatever issued it (GUI, command line, chat, MCP, plugin): the
/// session's journal, read by agents (get_log) and exported as a script (`save x.zmc`).
pub const JournalEntry = struct {
    source: log.Source,
    text: []u8,
    ok: bool,
    count: usize = 0,
    /// Reverted by a later `undo` (the export skips it; `redo` clears the flag again).
    undone: bool = false,

    /// Commands that recreate scene state when replayed. Queries, history, file output and
    /// process control are left out of exported scripts.
    pub fn replayable(text: []const u8) bool {
        const name = text[0 .. std.mem.indexOfAny(u8, text, " \t") orelse text.len];
        const skip = [_][]const u8{ "undo", "redo", "help", "save", "movie", "run", "quit", "chat", "plugin", "tab", "setting", "play", "measure" };
        for (skip) |k| if (std.mem.eql(u8, name, k)) return false;
        return true;
    }
};

/// Per-command state handed to command implementations.
pub const Context = struct {
    engine: *Engine,
    arena: std.mem.Allocator,
    source: log.Source,

    pub fn scene(ctx: *Context) *Scene {
        return ctx.engine.scene;
    }

    pub fn models(ctx: *Context) []const *Structure {
        return ctx.engine.scene.models.items;
    }

    /// Fail with a message (and optional position in the line).
    pub fn fail(ctx: *Context, pos: ?usize, comptime fmt: []const u8, args: anytype) RunError {
        ctx.engine.err_text = std.fmt.allocPrint(ctx.arena, fmt, args) catch "error";
        ctx.engine.err_pos = pos;
        return error.CommandFailed;
    }

    /// `unknown <what> 'word' — did you mean 'x'?`
    pub fn failUnknown(ctx: *Context, tok: Token, what: []const u8, suggestion: ?[]const u8) RunError {
        if (suggestion) |s| return ctx.fail(tok.pos, "unknown {s} '{s}' — did you mean '{s}'?", .{ what, tok.text, s });
        return ctx.fail(tok.pos, "unknown {s} '{s}'", .{ what, tok.text });
    }

    pub fn requireModels(ctx: *Context) RunError!void {
        if (ctx.models().len == 0) return ctx.fail(null, "no structure is open — use: open <file|PDB id>", .{});
    }

    /// Parse a specifier prefix at the cursor; null when the text does not start with one.
    pub fn parseSpec(ctx: *Context, args: *Args) RunError!?spec.Set {
        args.skipSpaces();
        var diag: spec.Diag = .{};
        const parsed = spec.parse(ctx.arena, args.line[args.i..], &diag) catch |e| switch (e) {
            error.Syntax => return ctx.fail(args.i + diag.pos, "{s}", .{diag.msg}),
            error.OutOfMemory => return error.OutOfMemory,
        };
        if (parsed.root == null) return null;
        args.i += parsed.consumed;
        return try spec.evaluate(ctx.arena, ctx.models(), parsed);
    }

    /// Target of a command: the specifier at the cursor, else the selection, else everything.
    pub fn target(ctx: *Context, args: *Args) RunError!spec.Set {
        if (try ctx.parseSpec(args)) |s| return s;
        const sel = try spec.Set.fromSelection(ctx.arena, ctx.models());
        if (!sel.isEmpty()) return sel;
        return spec.Set.initFull(ctx.arena, ctx.models());
    }

    /// Reject a leftover word; suggests a keyword when it looks like a misspelled specifier.
    pub fn rejectExtra(ctx: *Context, args: *Args) RunError!void {
        const tok = args.next() orelse return;
        return ctx.failUnknown(tok, "keyword", spec.suggestKeyword(tok.text));
    }

    // --- undo recording

    /// Record the state of a per-atom array before the command changes it.
    pub fn beginEdit(ctx: *Context, model: usize, kind: EditKind) RunError!void {
        const e = &ctx.engine.s.pending;
        if (!ctx.engine.s.recording) return;
        for (e.snapshots.items) |s| if (s.model == model and s.kind == kind) return;
        const bytes = ctx.engine.editBytes(model, kind);
        try e.snapshots.append(ctx.arena, .{ .model = model, .kind = kind, .data = try ctx.arena.dupe(u8, bytes) });
    }

    pub fn beginSelection(ctx: *Context) RunError!void {
        const eng = ctx.engine;
        if (!eng.s.recording or eng.s.pending.selections.items.len > 0) return;
        for (ctx.models(), 0..) |m, i| {
            try eng.s.pending.selections.append(eng.gpa, .{ .model = i, .bits = try m.selected.clone(eng.gpa) });
        }
    }

    pub fn beginCamera(ctx: *Context) void {
        if (!ctx.engine.s.recording or ctx.engine.s.pending.camera != null) return;
        ctx.engine.s.pending.camera = ctx.engine.scene.camera;
    }

    pub fn beginView(ctx: *Context) void {
        if (!ctx.engine.s.recording or ctx.engine.s.pending.view != null) return;
        ctx.engine.s.pending.view = ctx.engine.scene.view;
    }

    pub fn beginSetting(ctx: *Context, index: usize) RunError!void {
        if (!ctx.engine.s.recording or ctx.engine.s.pending.setting != null) return;
        var old = ctx.engine.settings.get(index);
        if (old == .string) old = .{ .string = try ctx.engine.gpa.dupe(u8, old.string) };
        ctx.engine.s.pending.setting = .{ .index = index, .old = old };
    }

    /// Successful result with a formatted message (allocated in the command arena).
    pub fn ok(ctx: *Context, count: usize, comptime fmt: []const u8, args: anytype) Result {
        return .{ .count = count, .message = std.fmt.allocPrint(ctx.arena, fmt, args) catch "" };
    }

    pub fn redraw(ctx: *Context) void {
        ctx.engine.needs_redraw = true;
    }
};

/// Everything a tab (session) owns besides its scene: undo/redo, the command transcript,
/// the analysis results and the quick-bar preset. The engine works on one at a time.
/// Trajectory playback (per session; see `play`).
pub const Playback = struct {
    playing: bool = false,
    fps: f32 = 30,
    loop: bool = true,
    interpolate: bool = false,
    /// Fractional frame position while playing.
    pos: f64 = 0,
};

/// `movie out.mp4`: after the frames are written, encode them with ffmpeg (the app does it).
pub const MovieRequest = struct {
    out_buf: [512]u8 = undefined,
    out_len: usize = 0,
    dir_buf: [512]u8 = undefined,
    dir_len: usize = 0,
    fps: u32 = 30,
    count: u32 = 0,
    format: Format = .mp4,

    pub const Format = enum { mp4, gif, apng };

    pub fn out(r: *const MovieRequest) []const u8 {
        return r.out_buf[0..r.out_len];
    }
    pub fn dir(r: *const MovieRequest) []const u8 {
        return r.dir_buf[0..r.dir_len];
    }
};

pub const SessionState = struct {
    playback: Playback = .{},
    undo_stack: std.ArrayList(UndoEntry) = .empty,
    redo_stack: std.ArrayList([]u8) = .empty,
    pending: UndoEntry = .{},
    recording: bool = false,
    preview_entry: ?UndoEntry = null,
    transcript: std.ArrayList(TranscriptLine) = .empty,
    /// Every statement run in this session (see JournalEntry), oldest first, at most 4000.
    journal: std.ArrayList(JournalEntry) = .empty,
    /// Timing of the last `open` (for the HUD/bench).
    last_timing: loader.Timing = .{},
    /// Last preset applied (quick bar highlight).
    preset: u8 = 1,
    /// Analysis pages (center tabs), in opening order; several of one kind may be open.
    pages: std.ArrayList(*AnalysisPage) = .empty,
    /// A page just opened or filled, for the UI to show (consumed by the layout).
    analysis_focus: ?usize = null,
    /// The page whose Run issued the command being executed (its table receives the result).
    run_page: ?usize = null,
    /// Bumped whenever a table is created or removed.
    results_version: u32 = 0,

    /// Current undo group for commands issued by an LLM turn (0 = none); see beginTurn/endTurn.
    turn_group: u32 = 0,
    next_group: u32 = 1,
    /// Camera path for `movie path` and `camera path play` (`camera path …`, `camera keyframe add`).
    path: std.ArrayList(camera_path.Segment) = .empty,
    /// Transition the window is playing: the shown camera moves from `start` along `segs`
    /// while `scene.camera` already holds the end state (see Engine.run).
    anim: ?LiveAnim = null,

    /// Open a new page of `kind` (another tab, even when one of that kind exists).
    pub fn openPage(self: *SessionState, gpa: std.mem.Allocator, kind: AnalysisKind) !usize {
        const p = try gpa.create(AnalysisPage);
        p.* = AnalysisPage.init(kind);
        errdefer gpa.destroy(p);
        try self.pages.append(gpa, p);
        const index = self.pages.items.len - 1;
        self.analysis_focus = index;
        self.results_version +%= 1;
        return index;
    }

    /// 1-based position of page `index` among the pages of its kind (for "Contacts (2)").
    pub fn pageOrdinal(self: *const SessionState, index: usize) usize {
        var n: usize = 0;
        for (self.pages.items[0 .. index + 1]) |p| if (p.kind == self.pages.items[index].kind) {
            n += 1;
        };
        return n;
    }

    /// Pages of `kind` currently open.
    pub fn pagesOfKind(self: *const SessionState, kind: AnalysisKind) usize {
        var n: usize = 0;
        for (self.pages.items) |p| if (p.kind == kind) {
            n += 1;
        };
        return n;
    }

    /// Start a table for `kind`: on the page whose Run issued the command, else the newest
    /// page of that kind, else a new page. Rows are added to the returned table.
    pub fn newResults(self: *SessionState, gpa: std.mem.Allocator, kind: AnalysisKind, title: []const u8, columns: []const []const u8, command: []const u8) !*Results {
        var target: ?usize = null;
        if (self.run_page) |rp| if (rp < self.pages.items.len and self.pages.items[rp].kind == kind) {
            target = rp;
        };
        if (target == null) {
            var i = self.pages.items.len;
            while (i > 0) : (i -= 1) if (self.pages.items[i - 1].kind == kind) {
                target = i - 1;
                break;
            };
        }
        const index = target orelse try self.openPage(gpa, kind);
        const r = try gpa.create(Results);
        r.* = .{};
        errdefer {
            r.deinit(gpa);
            gpa.destroy(r);
        }
        try r.begin(gpa, title, columns);
        r.command = try gpa.dupe(u8, command);
        const page = self.pages.items[index];
        if (page.results) |old| {
            old.deinit(gpa);
            gpa.destroy(old);
        }
        page.results = r;
        self.analysis_focus = index;
        self.results_version +%= 1;
        return r;
    }

    /// Close page `index` (its table is freed).
    pub fn closePage(self: *SessionState, gpa: std.mem.Allocator, index: usize) void {
        if (index >= self.pages.items.len) return;
        const p = self.pages.orderedRemove(index);
        if (p.results) |r| {
            r.deinit(gpa);
            gpa.destroy(r);
        }
        gpa.destroy(p);
        self.results_version +%= 1;
    }

    pub fn clearResults(self: *SessionState, gpa: std.mem.Allocator) void {
        while (self.pages.items.len > 0) self.closePage(gpa, self.pages.items.len - 1);
    }

    pub fn deinit(self: *SessionState, gpa: std.mem.Allocator) void {
        for (self.undo_stack.items) |*e| e.deinit(gpa);
        self.undo_stack.deinit(gpa);
        for (self.redo_stack.items) |x| gpa.free(x);
        self.redo_stack.deinit(gpa);
        if (self.preview_entry) |*p| p.deinit(gpa);
        for (self.transcript.items) |x| gpa.free(x.text);
        self.transcript.deinit(gpa);
        for (self.journal.items) |x| gpa.free(x.text);
        self.journal.deinit(gpa);
        self.pending.deinit(gpa);
        self.clearResults(gpa);
        self.pages.deinit(gpa);
        self.path.deinit(gpa);
        if (self.anim) |*a| a.segs.deinit(gpa);
        self.* = undefined;
    }
};

/// A camera move the window is playing (per session). `scene.camera` holds the logical (end)
/// camera the whole time; `tickCamera` writes the eased camera over it for display.
pub const LiveAnim = struct {
    segs: std.ArrayList(camera_path.Segment) = .empty,
    start: Camera,
    time: f32 = 0,
    /// Logical camera: where the path ends.
    end: Camera,

    pub fn total(a: *const LiveAnim) f32 {
        return camera_path.duration(a.segs.items);
    }
};

/// What a camera command asks the transition to do (set through ctx.engine.anim_hint).
pub const AnimHint = union(enum) {
    /// `turn`: rotate by this angle about the screen axis rather than along the shortest arc.
    turn: struct { axis: u2, angle: f32 },
    /// `camera path play`: play the whole stored path.
    path,
};

pub const Engine = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    scene: *Scene,
    settings: *Settings,
    registry: registry.Registry = .{ .commands = &commands.all },
    /// Where `open <PDB id>` caches downloads.
    cache_dir: []const u8 = ".",
    arena_state: std.heap.ArenaAllocator,
    /// Per-session state (undo, transcript, results, preset); the app points `s` at the active tab.
    s: *SessionState,
    /// The state used when no session is attached (headless, tests); owned by the engine.
    own: *SessionState,
    max_undo: usize = 100,
    /// Input history of the command panel (oldest first; shared by all tabs).
    history: std.ArrayList([]u8) = .empty,
    err_text: []const u8 = "",
    err_pos: ?usize = null,
    /// Set by `quit`; the app exits its loop.
    quit_requested: bool = false,
    /// Set by commands that change the picture without touching scene.dirty (camera, labels, bg).
    needs_redraw: bool = false,
    /// Set by the app while a window is open (and not in test runs): a camera command from the
    /// GUI, the command field or an agent eases the shown camera to its result (see `run`).
    animate_camera: bool = false,
    /// A camera command's hint for the transition it wants (cleared after every statement).
    anim_hint: ?AnimHint = null,
    /// Set by `open`/`close` so the app can refresh model-dependent UI.
    models_changed: bool = false,
    /// Set by `setting` so the app re-applies persistent settings.
    settings_changed: bool = false,
    /// Set by `theme reload` so the app re-applies the palette to ImGui.
    theme_changed: bool = false,
    /// Nesting depth of `run` scripts.
    script_depth: u8 = 0,
    /// Commands added by plugins (names and descriptions are owned by the registrant).
    dynamic: std.ArrayList(DynCommand) = .empty,
    plugin_hook: ?PluginHook = null,
    /// The chat tab, reached by the `chat` command (login/logout/status; set by the app).
    chat_hook: ?PluginHook = null,
    /// Tabs (sessions), reached by the `tab` command; set by the app. Switching is synchronous:
    /// after `tab new` the rest of the line runs in the new tab.
    tab_hook: ?PluginHook = null,
    /// Set by the app: called right after a statement queued saves or movies, so they are
    /// rendered with the scene as it is at that point of the line (tests leave it null and
    /// inspect the queues instead).
    flush_hook: ?struct { ctx: *anyopaque, run: *const fn (ctx: *anyopaque) void } = null,
    /// Directory of the last opened structure file (terminal tab's working directory), gpa-owned.
    last_opened_dir: ?[]u8 = null,
    /// The user's home directory (file dialog "home"), borrowed from the environment.
    home_dir: ?[]const u8 = null,
    /// Log every command result (headless runs, where there is no command tab).
    echo_results: bool = false,
    /// The command line being executed (for analysis tables, which remember what made them).
    cur_line: []const u8 = "",
    /// True while the line being run has a single statement (an `open` may then load in the background).
    single_statement: bool = true,
    /// Set by the app in interactive runs: a lone `open <file>` from the GUI or the command
    /// line is queued here and loaded on a thread (the app adds the model when it is ready).
    async_open: bool = false,
    pending_opens: std.ArrayList(OpenRequest) = .empty,
    /// Set by `save <image>`; the app renders and writes the files, then clears the list.
    pending_saves: std.ArrayList(SaveRequest) = .empty,
    /// Set by `movie x.mp4` after its frames were queued; the app encodes them.
    /// Movies queued by `movie` (encoded after their frames are rendered; several per line are fine).
    pending_movies: std.ArrayList(MovieRequest) = .empty,
    /// Set by the app while a window is open: `save` / `movie` (and render_to_file) from an
    /// agent (source .chat) with a bare file name do not write into the working directory;
    /// they are queued here and the file dialog asks the person where to save.
    prompt_saves: bool = false,
    pending_prompts: std.ArrayList(SavePrompt) = .empty,

    // --- trajectory playback

    /// Highest frame count among the models (1 for static structures).
    pub fn frameCount(self: *const Engine) usize {
        var n: usize = 1;
        for (self.scene.models.items) |m| n = @max(n, m.frameCount());
        return n;
    }

    /// Current frame (of the model with the most frames).
    pub fn currentFrame(self: *const Engine) usize {
        var best: usize = 0;
        var best_n: usize = 0;
        for (self.scene.models.items) |m| if (m.frameCount() > best_n) {
            best_n = m.frameCount();
            best = m.current_frame;
        };
        return best;
    }

    /// Show frame `frame` (clamped per model) and mark everything that follows the coordinates.
    pub fn setFrame(self: *Engine, frame: usize) void {
        for (self.scene.models.items) |m| {
            if (m.frameCount() == 0) continue;
            m.current_frame = @intCast(@min(frame, m.frameCount() - 1));
        }
        self.scene.dirty.coords = true;
        self.scene.dirty.measures = true;
        self.scene.dirty.labels = true;
        self.scene.refreshMeasures();
        self.needs_redraw = true;
    }

    /// Advance playback by `dt` seconds. Returns true while playing (the app keeps rendering).
    pub fn tickPlayback(self: *Engine, dt: f64) bool {
        const pb = &self.s.playback;
        if (!pb.playing) return false;
        const n = self.frameCount();
        if (n < 2) {
            pb.playing = false;
            return false;
        }
        const nf: f64 = @floatFromInt(n);
        pb.pos += dt * pb.fps;
        if (pb.pos >= nf) {
            if (pb.loop) {
                pb.pos = @mod(pb.pos, nf);
            } else {
                pb.pos = nf - 1;
                pb.playing = false;
            }
        }
        if (pb.pos < 0) pb.pos = 0;
        const k: usize = @intFromFloat(@floor(pb.pos));
        // stopping at the end re-applies the frame even when it is current: the stop path
        // rebuilds the cartoon at full quality and the surfaces
        if (k != self.currentFrame() or pb.interpolate or !pb.playing) self.setFrame(k);
        return true;
    }

    /// Fraction toward the next frame for interpolated playback (0 otherwise).
    pub fn playbackFraction(self: *const Engine) f32 {
        const pb = self.s.playback;
        if (!pb.playing or !pb.interpolate) return 0;
        return @floatCast(pb.pos - @floor(pb.pos));
    }

    pub fn init(gpa: std.mem.Allocator, io: std.Io, scene: *Scene, settings: *Settings) !Engine {
        const own = try gpa.create(SessionState);
        own.* = .{};
        return .{ .gpa = gpa, .io = io, .scene = scene, .settings = settings, .s = own, .own = own, .arena_state = std.heap.ArenaAllocator.init(gpa) };
    }

    /// Work on another tab's state and scene (the app calls this when the active tab changes).
    pub fn attach(self: *Engine, scene: *Scene, state: *SessionState) void {
        self.scene = scene;
        self.s = state;
    }

    pub fn deinit(self: *Engine) void {
        self.pending_opens.deinit(self.gpa);
        self.own.deinit(self.gpa);
        self.gpa.destroy(self.own);
        for (self.history.items) |h| self.gpa.free(h);
        self.history.deinit(self.gpa);
        self.pending_saves.deinit(self.gpa);
        self.pending_movies.deinit(self.gpa);
        self.pending_prompts.deinit(self.gpa);
        self.dynamic.deinit(self.gpa);
        if (self.last_opened_dir) |d| self.gpa.free(d);
        self.arena_state.deinit();
    }

    /// Should a `save` / `movie` of `file` from `source` ask the person where to save instead
    /// of writing? Only for agents, only with a window, and only when the name has no folder
    /// (a path with a folder was chosen deliberately, usually by the person).
    pub fn wantsSavePrompt(self: *const Engine, source: log.Source, file: []const u8) bool {
        if (!self.prompt_saves or source != .chat) return false;
        return std.mem.indexOfAny(u8, file, "/\\") == null;
    }

    /// Queue the question for the file dialog (see wantsSavePrompt).
    pub fn queueSavePrompt(self: *Engine, verb: SavePrompt.Verb, file: []const u8, extra: []const u8) !void {
        var p: SavePrompt = .{ .verb = verb };
        if (file.len > p.name_buf.len or extra.len > p.extra_buf.len) return error.NameTooLong;
        @memcpy(p.name_buf[0..file.len], file);
        p.name_len = file.len;
        @memcpy(p.extra_buf[0..extra.len], extra);
        p.extra_len = extra.len;
        try self.pending_prompts.append(self.gpa, p);
    }

    pub fn addDynamic(self: *Engine, cmd: DynCommand) !void {
        for (self.dynamic.items) |*d| if (std.mem.eql(u8, d.name, cmd.name)) {
            d.* = cmd;
            return;
        };
        try self.dynamic.append(self.gpa, cmd);
    }

    /// Remove every dynamic command registered with `ctx` (a plugin being unloaded).
    pub fn removeDynamic(self: *Engine, ctx: ?*anyopaque) void {
        var i: usize = 0;
        while (i < self.dynamic.items.len) {
            if (self.dynamic.items[i].ctx == ctx) _ = self.dynamic.orderedRemove(i) else i += 1;
        }
    }

    /// `help` text: the registry plus plugin commands (used by the chat prompt, MCP and the help tab).
    pub fn help(self: *Engine, w: *std.Io.Writer, name: ?[]const u8) !void {
        if (name) |n| if (self.findDynamic(n)) |d| {
            try w.print("{s} (plugin command)\n  {s}", .{ d.name, d.description });
            return;
        };
        try self.registry.help(w, name);
        if (name == null and self.dynamic.items.len > 0) {
            try w.writeAll("\nplugin commands:");
            for (self.dynamic.items) |d| try w.print("\n{s}  {s}", .{ d.name, d.description });
        }
    }

    pub fn findDynamic(self: *Engine, name: []const u8) ?*DynCommand {
        for (self.dynamic.items) |*d| if (std.mem.eql(u8, d.name, name)) return d;
        return null;
    }

    /// Forget undo/redo history (after open/close, when model indices change).
    pub fn clearHistory(self: *Engine) void {
        for (self.s.undo_stack.items) |*e| e.deinit(self.gpa);
        self.s.undo_stack.clearRetainingCapacity();
        for (self.s.redo_stack.items) |t| self.gpa.free(t);
        self.s.redo_stack.clearRetainingCapacity();
    }

    pub fn canUndo(self: *const Engine) bool {
        return self.s.undo_stack.items.len > 0;
    }

    pub fn canRedo(self: *const Engine) bool {
        return self.s.redo_stack.items.len > 0;
    }

    /// Run a line (possibly several `;`-separated commands) from `source`,
    /// logging it and recording the command-tab transcript.
    pub fn run(self: *Engine, source: log.Source, line: []const u8) Outcome {
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) return .{ .ok = true };
        log.command(source, trimmed);
        if (source == .cmd) {
            self.addTranscript(.input, trimmed);
            self.addHistory(trimmed);
        }
        var outcome: Outcome = .{ .ok = true };
        var count_it = StatementIterator{ .line = trimmed };
        var nstmts: usize = 0;
        while (count_it.next()) |st| if (std.mem.trim(u8, st.text, " \t").len > 0) {
            nstmts += 1;
        };
        self.single_statement = nstmts == 1;
        defer self.single_statement = true;
        var it = StatementIterator{ .line = trimmed };
        while (it.next()) |stmt| {
            const text = std.mem.trim(u8, stmt.text, " \t");
            if (text.len == 0) continue;
            if (std.mem.startsWith(u8, text, "run ") or std.mem.eql(u8, text, "run")) {
                const o = self.runScript(source, std.mem.trim(u8, text[3..], " \t\""));
                if (!o.ok) return o;
                outcome = o;
                continue;
            }
            // `open x.zmc`: a saved command script is replayed like `run`
            if (std.mem.startsWith(u8, text, "open ") and std.ascii.endsWithIgnoreCase(std.mem.trimEnd(u8, text, " \t\""), ".zmc")) {
                const o = self.runScript(source, std.mem.trim(u8, text[4..], " \t\""));
                if (!o.ok) return o;
                outcome = o;
                continue;
            }
            const undo_before = self.s.redo_stack.items.len;
            // commands see and change the logical camera; the shown one is put back after
            const shown: ?Camera = if (self.s.anim) |a| blk: {
                const sh = self.scene.camera;
                self.scene.camera = a.end;
                break :blk sh;
            } else null;
            const cam_before = self.scene.camera;
            const scene_before = self.scene;
            self.anim_hint = null;
            defer self.anim_hint = null;
            const res = self.execute(source, text) catch |e| {
                if (self.scene == scene_before) self.settleCamera(source, shown, cam_before);
                const msg = switch (e) {
                    error.CommandFailed => self.err_text,
                    error.OutOfMemory => "out of memory",
                };
                outcome = .{ .ok = false, .message = msg, .err_pos = if (self.err_pos) |p| p + stmt.pos else null };
                log.err("{s}", .{msg});
                if (source == .cmd) self.addTranscript(.err, msg);
                self.addJournal(source, text, false, 0);
                return outcome;
            };
            self.addJournal(source, text, true, res.count);
            self.journalUndo(text, undo_before);
            if (self.flush_hook) |h| if (self.pending_saves.items.len > 0 or self.pending_movies.items.len > 0) h.run(h.ctx);
            // a statement that switched tabs (`tab`, a session file) shows the other tab's camera
            // as it is: comparing it with the previous tab's would start a transition between them
            if (self.scene == scene_before) self.settleCamera(source, shown, cam_before);
            outcome.count = res.count;
            outcome.message = res.message;
            if (res.message.len > 0 and source == .cmd) self.addTranscript(.output, res.message);
            if (res.message.len > 0 and self.echo_results) log.info("{s}", .{res.message});
        }
        return outcome;
    }

    /// After a statement ran (and its saves were rendered with the logical camera): when the
    /// camera changed and the window animates, start or retarget the transition from the camera
    /// that is on screen; otherwise put the shown camera back so a running transition continues.
    fn settleCamera(self: *Engine, source: log.Source, shown: ?Camera, before: Camera) void {
        const after = self.scene.camera;
        const play_path = if (self.anim_hint) |h| h == .path else false;
        const changed = !std.meta.eql(after, before) or play_path;
        if (!changed) {
            if (shown) |sh| self.scene.camera = sh;
            return;
        }
        const animate = self.animate_camera and (source == .gui or source == .cmd or source == .chat);
        if (!animate) {
            self.cancelCameraAnim();
            return;
        }
        const from = shown orelse before;
        var segs: std.ArrayList(camera_path.Segment) = .empty;
        if (self.anim_hint) |hint| switch (hint) {
            .path => segs.appendSlice(self.gpa, self.s.path.items) catch {},
            // a relative turn keeps its direction and angle, but only from a resting camera
            .turn => |t| if (shown == null) {
                var seg: camera_path.Segment = .{ .duration = camera_path.turnDuration(t.angle) };
                _ = seg.addMove(.{ .turn = .{ .axis = t.axis, .angle = t.angle } });
                segs.append(self.gpa, seg) catch {};
            },
        };
        if (segs.items.len == 0) {
            segs.append(self.gpa, .{ .duration = camera_path.transitionDuration(from, after), .goal = after }) catch {
                self.cancelCameraAnim();
                return;
            };
        }
        if (self.s.anim) |*a| a.segs.deinit(self.gpa);
        self.s.anim = .{ .segs = segs, .start = from, .end = after };
        self.scene.camera = from;
        self.needs_redraw = true;
    }

    /// Advance the camera transition by `dt` seconds (the app calls this every frame); true
    /// while one is playing. The shown camera is written over `scene.camera`; the last tick
    /// leaves the logical camera there.
    pub fn tickCamera(self: *Engine, dt: f64) bool {
        const a = &(self.s.anim orelse return false);
        a.time += @floatCast(dt);
        if (a.time >= a.total()) {
            self.scene.camera = a.end;
            a.segs.deinit(self.gpa);
            self.s.anim = null;
            return true;
        }
        self.scene.camera = camera_path.sample(a.segs.items, a.start, a.time);
        return true;
    }

    /// The camera commands, saves and tools work with: the end of a running transition, else
    /// the one on screen.
    /// The app changed the camera outside a command (a background load added a model and the
    /// scene refit): `before` is the camera it started from; ease to the new one as `run` would.
    pub fn beginCameraChange(self: *Engine) Camera {
        if (self.s.anim) |a| {
            const sh = self.scene.camera;
            self.scene.camera = a.end;
            return sh;
        }
        return self.scene.camera;
    }

    pub fn endCameraChange(self: *Engine, shown_before: Camera) void {
        const shown: ?Camera = if (self.s.anim) |_| shown_before else null;
        const before = if (self.s.anim) |a| a.end else shown_before;
        self.settleCamera(.gui, shown, before);
    }

    pub fn logicalCamera(self: *const Engine) Camera {
        return if (self.s.anim) |a| a.end else self.scene.camera;
    }

    pub fn cameraAnimating(self: *const Engine) bool {
        return self.s.anim != null;
    }

    /// Stop a transition where it is (the mouse took over): the shown camera becomes the logical one.
    pub fn cancelCameraAnim(self: *Engine) void {
        if (self.s.anim) |*a| a.segs.deinit(self.gpa);
        self.s.anim = null;
    }

    /// `run <file>`: execute a script line by line (comments start with #).
    fn runScript(self: *Engine, source: log.Source, path: []const u8) Outcome {
        if (path.len == 0) return self.failOutcome(source, "usage: run <file>");
        if (self.script_depth >= 8) return self.failOutcome(source, "run: scripts nested too deeply");
        const text = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(64 << 20)) catch |e| {
            var buf: [256]u8 = undefined;
            return self.failOutcome(source, std.fmt.bufPrint(&buf, "run: cannot read '{s}': {s}", .{ path, @errorName(e) }) catch "run: cannot read file");
        };
        defer self.gpa.free(text);
        self.script_depth += 1;
        defer self.script_depth -= 1;
        var n: usize = 0;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = stripComment(raw);
            if (line.len == 0) continue;
            const o = self.run(source, line);
            if (!o.ok) return o;
            n += 1;
        }
        var buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "run {s}: {d} commands", .{ path, n }) catch "run: done";
        const arena = self.arena_state.allocator();
        const owned = arena.dupe(u8, msg) catch msg;
        if (source == .cmd) self.addTranscript(.output, owned);
        return .{ .ok = true, .count = n, .message = owned };
    }

    /// A script line without its `# comment` and surrounding blanks. A comment starts at a `#`
    /// that begins the line or follows a blank and is followed by a blank (or ends the line), so
    /// `#2` (a model) and `#ff0000` (a color) survive; quotes protect their contents.
    pub fn stripComment(raw: []const u8) []const u8 {
        var in_quote = false;
        var end = raw.len;
        for (raw, 0..) |ch, i| {
            if (ch == '"') in_quote = !in_quote;
            if (ch != '#' or in_quote) continue;
            const after_blank = i == 0 or raw[i - 1] == ' ' or raw[i - 1] == '\t';
            const before_blank = i + 1 >= raw.len or raw[i + 1] == ' ' or raw[i + 1] == '\t' or raw[i + 1] == '\r';
            if (after_blank and before_blank) {
                end = i;
                break;
            }
        }
        return std.mem.trim(u8, raw[0..end], " \t\r");
    }

    fn failOutcome(self: *Engine, source: log.Source, msg: []const u8) Outcome {
        log.err("{s}", .{msg});
        const arena = self.arena_state.allocator();
        const owned = arena.dupe(u8, msg) catch msg;
        if (source == .cmd) self.addTranscript(.err, owned);
        return .{ .ok = false, .message = owned };
    }

    pub const StatementIterator = struct {
        line: []const u8,
        i: usize = 0,

        pub fn next(it: *StatementIterator) ?struct { text: []const u8, pos: usize } {
            if (it.i > it.line.len) return null;
            const start = it.i;
            var in_quote = false;
            while (it.i < it.line.len) : (it.i += 1) {
                const ch = it.line[it.i];
                if (ch == '"') in_quote = !in_quote;
                if (ch == ';' and !in_quote) break;
            }
            const text = it.line[start..it.i];
            it.i += 1;
            return .{ .text = text, .pos = start };
        }
    };

    /// Execute exactly one command. The result message lives in the engine arena
    /// until the next call.
    pub fn execute(self: *Engine, source: log.Source, text: []const u8) RunError!Result {
        _ = self.arena_state.reset(.retain_capacity);
        const arena = self.arena_state.allocator();
        self.err_text = "";
        self.err_pos = null;
        self.cur_line = text;
        var ctx: Context = .{ .engine = self, .arena = arena, .source = source };
        var args: Args = .{ .line = text, .i = 0 };
        const name_tok = args.next() orelse return .{};
        const cmd = self.registry.find(name_tok.text) orelse {
            if (self.findDynamic(name_tok.text)) |d| {
                // plugin commands are not undoable and run outside the undo recorder
                var out: [256]u8 = @splat(0);
                const n = d.run(d.ctx, args.rest(), &out) orelse return ctx.fail(null, "{s}", .{std.mem.sliceTo(&out, 0)});
                return .{ .message = try arena.dupe(u8, out[0..n]) };
            }
            return ctx.failUnknown(name_tok, "command", self.registry.suggest(name_tok.text));
        };

        self.s.pending.deinit(self.gpa);
        self.s.recording = cmd.undoable;
        defer self.s.recording = false;

        const result = cmd.run(&ctx, &args) catch |e| {
            // roll back partial edits so a failed command leaves no trace
            self.rollbackPending();
            self.s.pending.deinit(self.gpa);
            return e;
        };
        if (cmd.undoable) {
            try self.finalizePending(text);
        } else {
            self.s.pending.deinit(self.gpa);
        }
        return result;
    }

    fn editBytes(self: *Engine, model: usize, kind: EditKind) []u8 {
        const m = self.scene.models.items[model];
        return switch (kind) {
            .colors => std.mem.sliceAsBytes(m.atom_color),
            .cartoon_colors => layerBytes(m.cartoon_color),
            .surface_colors => layerBytes(m.surface_color),
            .label_colors => layerBytes(m.label_color),
            .repr => std.mem.sliceAsBytes(m.atom_repr),
            .labels => std.mem.sliceAsBytes(m.atom_label),
            .glow => m.atom_glow,
            .cartoon_glow => m.cartoon_glow orelse layerBytes(null),
            .surface_glow => m.surface_glow orelse layerBytes(null),
            .outline => m.atom_outline,
            .cartoon_outline => m.cartoon_outline orelse layerBytes(null),
            .surface_outline => m.surface_outline orelse layerBytes(null),
            .coords => std.mem.sliceAsBytes(m.coords()),
            .numbering => std.mem.sliceAsBytes(m.residues),
        };
    }

    fn layerBytes(layer: ?[][4]u8) []u8 {
        const S = struct {
            var empty: [0]u8 = .{};
        };
        return if (layer) |l| std.mem.sliceAsBytes(l) else &S.empty;
    }

    pub fn markDirtyPublic(self: *Engine, kind: EditKind) void {
        self.markDirty(kind);
    }

    fn markDirty(self: *Engine, kind: EditKind) void {
        switch (kind) {
            .colors, .cartoon_colors, .surface_colors, .glow, .cartoon_glow, .surface_glow, .outline, .cartoon_outline, .surface_outline => self.scene.dirty.colors = true,
            .repr => self.scene.dirty.geometry = true,
            .labels, .label_colors => {
                self.scene.dirty.labels = true;
                self.needs_redraw = true;
            },
            .coords => {
                // cartoon meshes and measurements depend on the coordinates
                self.scene.dirty.geometry = true;
                self.scene.dirty.coords = true;
                self.scene.dirty.measures = true;
                self.needs_redraw = true;
            },
            .numbering => {
                self.scene.dirty.labels = true; // residue labels carry the number
                self.needs_redraw = true;
            },
        }
    }

    fn rollbackPending(self: *Engine) void {
        for (self.s.pending.snapshots.items) |s| {
            if (s.model >= self.scene.models.items.len) continue;
            @memcpy(self.editBytes(s.model, s.kind), s.data);
            self.markDirty(s.kind);
        }
        self.applyEntry(&self.s.pending);
    }

    /// Turn full snapshots into sparse deltas and push the entry on the undo stack.
    fn finalizePending(self: *Engine, text: []const u8) RunError!void {
        var e = &self.s.pending;
        for (e.snapshots.items) |s| {
            if (s.model >= self.scene.models.items.len) continue;
            const now = self.editBytes(s.model, s.kind);
            const sz = s.kind.elemSize();
            const n = now.len / sz;
            var count: usize = 0;
            for (0..n) |i| {
                if (!std.mem.eql(u8, now[i * sz .. (i + 1) * sz], s.data[i * sz .. (i + 1) * sz])) count += 1;
            }
            if (count == 0) continue;
            const idx = try self.gpa.alloc(u32, count);
            errdefer self.gpa.free(idx);
            const old = try self.gpa.alloc(u8, count * sz);
            var k: usize = 0;
            for (0..n) |i| {
                if (!std.mem.eql(u8, now[i * sz .. (i + 1) * sz], s.data[i * sz .. (i + 1) * sz])) {
                    idx[k] = @intCast(i);
                    @memcpy(old[k * sz .. (k + 1) * sz], s.data[i * sz .. (i + 1) * sz]);
                    k += 1;
                }
            }
            try e.deltas.append(self.gpa, .{ .model = s.model, .kind = s.kind, .idx = idx, .old = old });
        }
        e.snapshots = .empty;
        // drop selection snapshots that did not change
        var i: usize = 0;
        while (i < e.selections.items.len) {
            const s = &e.selections.items[i];
            if (s.model < self.scene.models.items.len and self.scene.models.items[s.model].selected.eql(s.bits)) {
                s.bits.deinit(self.gpa);
                _ = e.selections.swapRemove(i);
            } else i += 1;
        }
        if (e.camera) |c| if (std.meta.eql(c, self.scene.camera)) {
            e.camera = null;
        };
        if (e.view) |v| if (std.meta.eql(v, self.scene.view)) {
            e.view = null;
        };
        if (e.isEmpty()) {
            e.deinit(self.gpa);
            return;
        }
        e.text = try self.gpa.dupe(u8, text);
        e.group = self.s.turn_group;
        const entry = e.*;
        self.s.pending = .{};
        if (self.s.undo_stack.items.len >= self.max_undo) {
            var first = self.s.undo_stack.orderedRemove(0);
            first.deinit(self.gpa);
        }
        try self.s.undo_stack.append(self.gpa, entry);
        for (self.s.redo_stack.items) |t| self.gpa.free(t);
        self.s.redo_stack.clearRetainingCapacity();
    }

    /// Restore the state recorded in `e`.
    fn applyEntry(self: *Engine, e: *const UndoEntry) void {
        for (e.deltas.items) |d| {
            if (d.model >= self.scene.models.items.len) continue;
            const bytes = self.editBytes(d.model, d.kind);
            const sz = d.kind.elemSize();
            for (d.idx, 0..) |i, k| @memcpy(bytes[i * sz .. (i + 1) * sz], d.old[k * sz .. (k + 1) * sz]);
            self.markDirty(d.kind);
        }
        for (e.selections.items) |s| {
            if (s.model >= self.scene.models.items.len) continue;
            const m = self.scene.models.items[s.model];
            if (m.selected.capacity() < s.bits.bit_length) continue;
            m.selected.unsetAll();
            m.selected.setUnion(s.bits);
            self.scene.dirty.colors = true;
        }
        if (e.camera) |c| {
            self.scene.camera = c;
            self.needs_redraw = true;
        }
        if (e.view) |v| {
            self.scene.view = v;
            self.needs_redraw = true;
        }
        if (e.setting) |s| self.settings.setValue(s.index, s.old);
    }

    /// Start grouping subsequent commands into one undo step (an LLM turn).
    pub fn beginTurn(self: *Engine) void {
        self.s.turn_group = self.s.next_group;
        self.s.next_group +%= 1;
        if (self.s.next_group == 0) self.s.next_group = 1;
    }

    pub fn endTurn(self: *Engine) void {
        self.s.turn_group = 0;
    }

    /// Undo the last command (or the whole group of a chat turn); returns the text
    /// of the last undone command (arena) or null when nothing to undo.
    pub fn undo(self: *Engine) ?[]const u8 {
        var e = self.s.undo_stack.pop() orelse return null;
        const group = e.group;
        var count: usize = 1;
        self.applyEntry(&e);
        self.s.redo_stack.append(self.gpa, e.text) catch self.gpa.free(e.text);
        e.text = &.{};
        e.deinit(self.gpa);
        while (group != 0 and self.s.undo_stack.items.len > 0 and self.s.undo_stack.items[self.s.undo_stack.items.len - 1].group == group) {
            var g = self.s.undo_stack.pop().?;
            self.applyEntry(&g);
            // keep redo order: the first undone (last run) command must be redone last
            self.s.redo_stack.insert(self.gpa, self.s.redo_stack.items.len - count, g.text) catch self.gpa.free(g.text);
            g.text = &.{};
            g.deinit(self.gpa);
            count += 1;
        }
        const last = self.s.redo_stack.items[self.s.redo_stack.items.len - 1];
        if (count > 1) {
            const arena = self.arena_state.allocator();
            return std.fmt.allocPrint(arena, "{s} (+{d} more in the same turn)", .{ last, count - 1 }) catch last;
        }
        return last;
    }

    /// Re-run the last undone command (returns its text or null).
    pub fn redo(self: *Engine, source: log.Source) RunError!?[]const u8 {
        const text = self.s.redo_stack.pop() orelse return null;
        defer self.gpa.free(text);
        // execute() clears the redo stack on success; keep the remaining entries
        const keep = try self.gpa.dupe([]u8, self.s.redo_stack.items);
        defer self.gpa.free(keep);
        self.s.redo_stack.clearRetainingCapacity();
        // a failed replay keeps the rest of the redo history (and does not leak its strings)
        errdefer self.s.redo_stack.appendSlice(self.gpa, keep) catch for (keep) |k| self.gpa.free(k);
        _ = try self.execute(source, text);
        try self.s.redo_stack.appendSlice(self.gpa, keep);
        const arena = self.arena_state.allocator();
        return try arena.dupe(u8, text);
    }

    // --- live preview (color picker drags): run a command without logging it,
    // undo it before the next preview, and commit by running the final command normally.

    pub fn preview(self: *Engine, text: []const u8) void {
        self.cancelPreview();
        const before = self.s.undo_stack.items.len;
        _ = self.execute(.gui, text) catch return;
        // move the entry just pushed on the undo stack into the preview slot. A command that
        // pushed nothing (`frame`, or a no-op colour) must not steal the user's last edit.
        if (self.s.undo_stack.items.len > before) {
            const e = self.s.undo_stack.pop().?;
            self.s.preview_entry = e;
        }
    }

    pub fn cancelPreview(self: *Engine) void {
        if (self.s.preview_entry) |*e| {
            self.applyEntry(e);
            e.deinit(self.gpa);
            self.s.preview_entry = null;
        }
    }

    pub fn commitPreview(self: *Engine, source: log.Source, text: []const u8) Outcome {
        self.cancelPreview();
        return self.run(source, text);
    }

    // --- transcript / history

    fn addTranscript(self: *Engine, kind: @FieldType(TranscriptLine, "kind"), text: []const u8) void {
        const dup = self.gpa.dupe(u8, text) catch return;
        if (self.s.transcript.items.len >= 2000) self.gpa.free(self.s.transcript.orderedRemove(0).text);
        self.s.transcript.append(self.gpa, .{ .kind = kind, .text = dup }) catch self.gpa.free(dup);
    }

    fn addJournal(self: *Engine, source: log.Source, text: []const u8, ok: bool, count: usize) void {
        // `run <file>` journals the lines of the script, not the statement itself
        if (std.mem.startsWith(u8, text, "run ") or std.mem.eql(u8, text, "run")) return;
        const dup = self.gpa.dupe(u8, text) catch return;
        if (self.s.journal.items.len >= 4000) self.gpa.free(self.s.journal.orderedRemove(0).text);
        self.s.journal.append(self.gpa, .{ .source = source, .text = dup, .ok = ok, .count = count }) catch self.gpa.free(dup);
    }

    /// After `undo` / `redo` ran: flag (or unflag) as many journal entries as commands were
    /// reverted, newest first, so an exported script matches what is on screen.
    fn journalUndo(self: *Engine, text: []const u8, redo_before: usize) void {
        const redo_now = self.s.redo_stack.items.len;
        const items = self.s.journal.items;
        if (std.mem.startsWith(u8, text, "undo") and redo_now > redo_before) {
            var n = redo_now - redo_before;
            var i = items.len;
            while (i > 0 and n > 0) {
                i -= 1;
                const e = &items[i];
                if (!e.ok or e.undone or !JournalEntry.replayable(e.text)) continue;
                e.undone = true;
                n -= 1;
            }
        } else if (std.mem.startsWith(u8, text, "redo") and redo_before > redo_now) {
            var n = redo_before - redo_now;
            var i: usize = 0;
            // the oldest undone entries come back first
            while (i < items.len and n > 0) : (i += 1) {
                if (items[i].undone) {
                    items[i].undone = false;
                    n -= 1;
                }
            }
        }
    }

    /// The session as a script: every successful, not undone, replayable command, oldest first.
    /// Camera commands are kept too; callers may append an exact `camera …` line.
    pub fn writeScript(self: *const Engine, w: *std.Io.Writer) !usize {
        var n: usize = 0;
        for (self.s.journal.items) |e| {
            if (!e.ok or e.undone or !JournalEntry.replayable(e.text)) continue;
            try w.writeAll(e.text);
            try w.writeByte('\n');
            n += 1;
        }
        return n;
    }

    /// Add a line to the transcript from outside (e.g. completion candidates).
    pub fn note(self: *Engine, text: []const u8) void {
        self.addTranscript(.output, text);
    }

    fn addHistory(self: *Engine, text: []const u8) void {
        if (self.history.items.len > 0 and std.mem.eql(u8, self.history.items[self.history.items.len - 1], text)) return;
        const dup = self.gpa.dupe(u8, text) catch return;
        if (self.history.items.len >= 200) self.gpa.free(self.history.orderedRemove(0));
        self.history.append(self.gpa, dup) catch self.gpa.free(dup);
    }
};

// ---------------------------------------------------------------- tests

const fixtures = @import("fixtures");
const pdb = @import("../io/pdb.zig");
const bonds = @import("../core/bonds.zig");

const TestEnv = struct {
    scene: Scene,
    settings: Settings,
    engine: Engine,

    fn init(gpa: std.mem.Allocator) !*TestEnv {
        const env = try gpa.create(TestEnv);
        env.scene = Scene.init(gpa);
        env.settings = Settings.init(gpa, std.testing.io);
        env.engine = try Engine.init(gpa, std.testing.io, &env.scene, &env.settings);
        const s = try gpa.create(Structure);
        s.* = Structure.init(gpa);
        try pdb.parse(gpa, s, fixtures.crn_pdb);
        try bonds.infer(gpa, s);
        s.name = "1crn";
        _ = try env.scene.addModel(s);
        return env;
    }

    fn deinit(env: *TestEnv, gpa: std.mem.Allocator) void {
        env.engine.deinit();
        env.settings.deinit();
        env.scene.deinit();
        gpa.destroy(env);
    }

    fn run(env: *TestEnv, line: []const u8) Outcome {
        return env.engine.run(.cmd, line);
    }
};

test "trajectory: open, frame, play, movie" {
    const gpa = std.testing.allocator;
    var env = try TestEnv.init(gpa);
    defer env.deinit(gpa);
    // the 22-atom peptide as a second model, with the fixture trajectory attached by hand
    const trajectory = @import("../io/trajectory.zig");
    const s = try gpa.create(Structure);
    s.* = Structure.init(gpa);
    try pdb.parse(gpa, s, fixtures.ala2_pdb);
    try bonds.infer(gpa, s);
    s.name = "ala2";
    _ = try env.scene.addModel(s);
    var r = std.Io.Reader.fixed(fixtures.ala2_xtc);
    var t = try trajectory.read(gpa, &r, .xtc, 22);
    defer t.deinit(gpa);
    try trajectory.attach(s, &t);
    try std.testing.expectEqual(@as(usize, 501), env.engine.frameCount());

    // a distance follows the frame
    try std.testing.expect(env.run("measure distance #2:1@C #2:3@N").ok);
    const d0 = env.scene.measures.items[0].value;
    try std.testing.expect(env.run("frame 300").ok);
    try std.testing.expectEqual(@as(u32, 299), s.current_frame);
    const d1 = env.scene.measures.items[0].value;
    try std.testing.expect(d0 > 0 and d1 > 0 and @abs(d0 - d1) > 1e-3);
    try std.testing.expect(env.run("measure clear").ok);
    try std.testing.expect(env.scene.dirty.coords);
    try std.testing.expect(env.run("frame next").ok);
    try std.testing.expectEqual(@as(u32, 300), s.current_frame);
    try std.testing.expect(env.run("frame last").ok);
    try std.testing.expectEqual(@as(u32, 500), s.current_frame);
    try std.testing.expect(env.run("frame next").ok); // loops to the start
    try std.testing.expectEqual(@as(u32, 0), s.current_frame);
    try std.testing.expect(!env.run("frame 999").ok);
    try std.testing.expect(env.run("play fps 100 loop off").ok);
    try std.testing.expect(env.engine.s.playback.playing);
    _ = env.engine.tickPlayback(0.5); // 50 frames
    try std.testing.expectEqual(@as(u32, 50), s.current_frame);
    _ = env.engine.tickPlayback(10); // runs off the end without looping: stops on the last frame
    try std.testing.expect(!env.engine.s.playback.playing);
    try std.testing.expectEqual(@as(u32, 500), s.current_frame);
    try std.testing.expect(env.run("play stop").ok);
    // movie queues one save per frame
    try std.testing.expect(env.run("movie zig-out/movie-test from 1 to 9 step 4 width 64").ok);
    try std.testing.expectEqual(@as(usize, 3), env.engine.pending_saves.items.len);
    try std.testing.expectEqual(@as(?u32, 8), env.engine.pending_saves.items[2].frame);
    env.engine.pending_saves.clearRetainingCapacity();
    // camera animations: one save per output frame with its own camera; gif/apng frames go to an encoder
    try std.testing.expect(env.run("movie zig-out/turn.gif turntable 180 frames 4").ok);
    try std.testing.expectEqual(@as(usize, 4), env.engine.pending_saves.items.len);
    try std.testing.expectEqual(@as(?u32, 0), env.engine.pending_saves.items[3].movie);
    try std.testing.expect(env.engine.pending_saves.items[3].camera != null);
    try std.testing.expectEqual(@as(usize, 1), env.engine.pending_movies.items.len);
    try std.testing.expectEqual(MovieRequest.Format.gif, env.engine.pending_movies.items[0].format);
    try std.testing.expect(!env.run("movie zig-out/k.apng keyframes").ok); // needs 2 keyframes
    try std.testing.expect(env.run("camera keyframe add; turn y 90; camera keyframe add; movie zig-out/k.apng keyframes frames 3").ok);
    try std.testing.expectEqual(@as(usize, 2), env.engine.pending_movies.items.len);
    try std.testing.expectEqual(@as(?u32, 1), env.engine.pending_saves.items[6].movie);
    env.engine.pending_saves.clearRetainingCapacity();
    env.engine.pending_movies.clearRetainingCapacity();
}

test "camera path: segments chain, movie path sizes itself, keyframe is a shorthand" {
    const gpa = std.testing.allocator;
    const env = try TestEnv.init(gpa);
    defer env.deinit(gpa);
    const eng = &env.engine;
    try std.testing.expect(!env.run("movie zig-out/p.gif path").ok); // empty path
    try std.testing.expect(!env.run("camera path").ok); // nothing to do
    try std.testing.expect(env.run("camera path hold over 1").ok);
    try std.testing.expect(env.run("camera path turn y 360 zoom 2 over 4 linear").ok);
    try std.testing.expect(env.run("camera path view :1-5 move x 3 over 2").ok);
    try std.testing.expect(env.run("camera path target 1 2 3 distance 40 fov 25").ok); // default 2 s
    try std.testing.expectEqual(@as(usize, 4), eng.s.path.items.len);
    try std.testing.expectApproxEqAbs(@as(f32, 9), camera_path.duration(eng.s.path.items), 1e-5);
    try std.testing.expect(eng.s.path.items[1].ease == .linear);
    try std.testing.expectEqual(@as(u8, 2), eng.s.path.items[1].n_moves);
    const list = env.run("camera path list");
    try std.testing.expect(list.ok);
    try std.testing.expect(std.mem.indexOf(u8, list.message, "4 segment(s), 9.0 s") != null);
    try std.testing.expect(std.mem.indexOf(u8, list.message, "turn y 360.0") != null);
    // the path ends where its last absolute segment says, zoomed as asked
    const end = camera_path.endCamera(eng.s.path.items, env.scene.camera);
    try std.testing.expectApproxEqAbs(@as(f32, 40), end.distance, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 2), end.target[1], 1e-4);
    // movie path: duration × fps frames, each with its own camera; frames N overrides
    try std.testing.expect(env.run("movie zig-out/p.gif path fps 10").ok);
    try std.testing.expectEqual(@as(usize, 90), eng.pending_saves.items.len);
    try std.testing.expect(eng.pending_saves.items[0].camera != null);
    try std.testing.expectApproxEqAbs(end.distance, eng.pending_saves.items[89].camera.?.distance, 1e-4);
    eng.pending_saves.clearRetainingCapacity();
    eng.pending_movies.clearRetainingCapacity();
    try std.testing.expect(env.run("movie zig-out/p.gif path frames 5").ok);
    try std.testing.expectEqual(@as(usize, 5), eng.pending_saves.items.len);
    eng.pending_saves.clearRetainingCapacity();
    eng.pending_movies.clearRetainingCapacity();
    // play without a window: the camera jumps to the end (undoable)
    const before = env.scene.camera;
    try std.testing.expect(env.run("camera path play").ok);
    try std.testing.expectApproxEqAbs(@as(f32, 40), env.scene.camera.distance, 1e-4);
    try std.testing.expect(env.run("undo").ok);
    try std.testing.expect(std.meta.eql(before, env.scene.camera));
    try std.testing.expect(env.run("camera path clear").ok);
    try std.testing.expectEqual(@as(usize, 0), eng.s.path.items.len);
    // keyframe add: the first one is a jump (the movie starts there), later ones take 2 s
    try std.testing.expect(env.run("camera keyframe add; turn y 90; camera keyframe add").ok);
    try std.testing.expectEqual(@as(usize, 2), eng.s.path.items.len);
    try std.testing.expectApproxEqAbs(@as(f32, 0), eng.s.path.items[0].duration, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 2), eng.s.path.items[1].duration, 1e-6);
    try std.testing.expect(!env.run("camera path turn q 10").ok);
    try std.testing.expect(!env.run("camera path twist y 10").ok);
    try std.testing.expect(env.run("camera keyframe clear").ok);
    // move slides the camera along the screen axes (world x when unrotated)
    try std.testing.expect(env.run("camera rotation 0 0 0 1").ok);
    const t0 = env.scene.camera.target;
    try std.testing.expect(env.run("move x 5; move y -2").ok);
    try std.testing.expectApproxEqAbs(t0[0] + 5, env.scene.camera.target[0], 1e-4);
    try std.testing.expectApproxEqAbs(t0[1] - 2, env.scene.camera.target[1], 1e-4);
    try std.testing.expect(env.run("undo").ok);
    try std.testing.expectApproxEqAbs(t0[0] + 5, env.scene.camera.target[0], 1e-4); // one statement undone
    try std.testing.expect(!env.run("move w 5").ok);
}

test "camera commands animate the shown camera when the window asks for it" {
    const gpa = std.testing.allocator;
    const env = try TestEnv.init(gpa);
    defer env.deinit(gpa);
    const eng = &env.engine;
    eng.animate_camera = true;
    const rest = env.scene.camera;
    try std.testing.expect(eng.run(.gui, "zoom 2").ok);
    // the view has not moved yet; the logical camera has
    try std.testing.expect(std.meta.eql(rest, env.scene.camera));
    try std.testing.expectApproxEqAbs(rest.distance / 2, eng.logicalCamera().distance, 1e-4);
    try std.testing.expect(eng.cameraAnimating());
    // `camera` prints the logical camera and leaves the transition running
    const printed = eng.run(.gui, "camera");
    try std.testing.expect(printed.ok and eng.cameraAnimating());
    try std.testing.expect(std.meta.eql(rest, env.scene.camera));
    try std.testing.expect(eng.tickCamera(0.1));
    const mid = env.scene.camera.distance;
    try std.testing.expect(mid < rest.distance and mid > rest.distance / 2);
    // a second command retargets from the camera on screen; the end is the new logical camera
    try std.testing.expect(eng.run(.chat, "turn y 90").ok);
    try std.testing.expectApproxEqAbs(mid, env.scene.camera.distance, 1e-5);
    const end = eng.logicalCamera();
    try std.testing.expectApproxEqAbs(@as(f32, std.math.pi / 2.0), camera_path.rotationAngle(rest.rot, end.rot), 1e-4);
    try std.testing.expectApproxEqAbs(rest.distance / 2, end.distance, 1e-4);
    try std.testing.expect(eng.tickCamera(10));
    try std.testing.expect(!eng.cameraAnimating());
    try std.testing.expect(std.meta.eql(end, env.scene.camera));
    try std.testing.expect(!eng.tickCamera(0.1));
    // a turn from rest goes the long way round: at half time it is 180° out, not back home
    try std.testing.expect(eng.run(.cmd, "turn y 360").ok);
    const total = eng.s.anim.?.total();
    _ = eng.tickCamera(total / 2);
    try std.testing.expectApproxEqAbs(@as(f32, std.math.pi), camera_path.rotationAngle(end.rot, env.scene.camera.rot), 1e-2);
    // the mouse cancels: the shown camera becomes the camera
    const shown = env.scene.camera;
    eng.cancelCameraAnim();
    try std.testing.expect(!eng.cameraAnimating());
    try std.testing.expect(std.meta.eql(shown, eng.logicalCamera()));
    // scripts and plugins do not animate
    try std.testing.expect(eng.run(.plugin, "zoom 2").ok);
    try std.testing.expect(!eng.cameraAnimating());
    // undo eases back too
    try std.testing.expect(eng.run(.gui, "undo").ok);
    try std.testing.expect(eng.cameraAnimating());
    try std.testing.expectApproxEqAbs(shown.distance, eng.logicalCamera().distance, 1e-4);
    // `camera path play` plays the whole path from the shown camera
    eng.cancelCameraAnim();
    try std.testing.expect(eng.run(.gui, "camera path clear; camera path turn y 360 over 2 linear").ok);
    try std.testing.expect(!eng.cameraAnimating()); // building the path moves nothing
    try std.testing.expect(eng.run(.gui, "camera path play").ok);
    try std.testing.expect(eng.cameraAnimating());
    try std.testing.expectApproxEqAbs(@as(f32, 2), eng.s.anim.?.total(), 1e-6);
    _ = eng.tickCamera(0.5);
    try std.testing.expectApproxEqAbs(@as(f32, std.math.pi / 2.0), camera_path.rotationAngle(shown.rot, env.scene.camera.rot), 1e-3);
    _ = eng.tickCamera(5);
    try std.testing.expect(!eng.cameraAnimating());
    // a save in the same line renders the destination: the queue holds the logical camera's frame
    try std.testing.expect(eng.run(.gui, "zoom 2; save zig-out/anim.png").ok);
    try std.testing.expect(eng.cameraAnimating());
    eng.pending_saves.clearRetainingCapacity();
}

test "transparency sets the alpha channel, color keeps it, undo restores it" {
    const gpa = std.testing.allocator;
    var env = try TestEnv.init(gpa);
    defer env.deinit(gpa);
    const s = env.scene.models.items[0];
    // the surface layer gets the alpha (and so its own array); atoms stay opaque
    try std.testing.expect(env.run("transparency :1-3 50").ok);
    try std.testing.expectEqual(@as(u8, 128), s.surface_color.?[0][3]);
    try std.testing.expectEqual(@as(u8, 255), s.atom_color[0][3]);
    try std.testing.expect(env.run("color :1-3 red").ok);
    try std.testing.expectEqual(@as(u8, 128), s.surface_color.?[0][3]);
    try std.testing.expectEqual(@as(u8, 255), s.surface_color.?[0][0]);
    try std.testing.expectEqual(@as(u8, 255), s.atom_color[0][0]);
    try std.testing.expect(!env.run("transparency 120").ok);
    try std.testing.expect(env.run("undo; undo").ok);
    try std.testing.expectEqual(@as(u8, 255), s.surface_color.?[0][3]);
}

test "glow layers: cartoon and surface glow on their own and follow the atoms until then" {
    const gpa = std.testing.allocator;
    var env = try TestEnv.init(gpa);
    defer env.deinit(gpa);
    const s = env.scene.models.items[0];
    try std.testing.expect(env.run("glow :1-3 50").ok);
    try std.testing.expect(s.cartoon_glow == null);
    try std.testing.expectEqual(@as(u8, 128), s.layerAttr(.glow, .cartoon)[0]);
    // a layer of its own starts as a copy of the atom glow
    try std.testing.expect(env.run("glow :1 cartoon").ok);
    try std.testing.expectEqual(@as(u8, 255), s.cartoon_glow.?[0]);
    try std.testing.expectEqual(@as(u8, 128), s.cartoon_glow.?[s.residues[1].atom_start]);
    try std.testing.expectEqual(@as(u8, 128), s.atom_glow[0]);
    try std.testing.expect(env.run("glow :2 30 surface").ok);
    try std.testing.expectEqual(@as(u8, 77), s.surface_glow.?[s.residues[1].atom_start]);
    // without a layer: the atoms and every layer that glows on its own
    try std.testing.expect(env.run("glow :1-3 10").ok);
    try std.testing.expectEqual(@as(u8, 26), s.atom_glow[0]);
    try std.testing.expectEqual(@as(u8, 26), s.cartoon_glow.?[0]);
    try std.testing.expectEqual(@as(u8, 26), s.surface_glow.?[0]);
    try std.testing.expect(env.run("undo").ok);
    try std.testing.expectEqual(@as(u8, 128), s.atom_glow[0]);
    try std.testing.expectEqual(@as(u8, 255), s.cartoon_glow.?[0]);
    try std.testing.expect(!env.run("glow :1 labels").ok);
    try std.testing.expect(!env.run("glow :1 50 ribbon").ok);
    // `glow off <layer>` clears that layer only
    try std.testing.expect(env.run("glow off cartoon").ok);
    try std.testing.expectEqual(@as(u8, 0), s.cartoon_glow.?[0]);
    try std.testing.expectEqual(@as(u8, 128), s.atom_glow[0]);
    try std.testing.expect(env.run("glow off").ok);
    try std.testing.expectEqual(@as(u8, 0), s.atom_glow[0]);
    try std.testing.expectEqual(@as(u8, 0), s.surface_glow.?[0]);
    try std.testing.expect(env.run("undo").ok);
    try std.testing.expectEqual(@as(u8, 128), s.atom_glow[0]);
}

test "outline layers: per-atom silhouettes per representation, on/off and undo" {
    const gpa = std.testing.allocator;
    var env = try TestEnv.init(gpa);
    defer env.deinit(gpa);
    const s = env.scene.models.items[0];
    try std.testing.expect(env.run("outline :1-3").ok);
    try std.testing.expectEqual(@as(u8, 255), s.atom_outline[0]);
    try std.testing.expect(s.cartoon_outline == null);
    try std.testing.expectEqual(@as(u8, 255), s.layerAttr(.outline, .cartoon)[0]);
    try std.testing.expect(env.run("outline :1 off cartoon").ok);
    try std.testing.expectEqual(@as(u8, 0), s.cartoon_outline.?[0]);
    try std.testing.expectEqual(@as(u8, 255), s.cartoon_outline.?[s.residues[1].atom_start]);
    try std.testing.expectEqual(@as(u8, 255), s.atom_outline[0]);
    try std.testing.expect(env.run("outline :2 50 surface").ok);
    try std.testing.expectEqual(@as(u8, 128), s.surface_outline.?[s.residues[1].atom_start]);
    try std.testing.expect(env.run("outline :1-3 on").ok);
    try std.testing.expectEqual(@as(u8, 255), s.cartoon_outline.?[0]);
    try std.testing.expect(env.run("undo").ok);
    try std.testing.expectEqual(@as(u8, 0), s.cartoon_outline.?[0]);
    try std.testing.expect(!env.run("outline :1 labels").ok);
    try std.testing.expect(env.run("outline off").ok);
    try std.testing.expectEqual(@as(u8, 0), s.atom_outline[0]);
    try std.testing.expectEqual(@as(u8, 0), s.surface_outline.?[s.residues[1].atom_start]);
    // glow is untouched by outline edits
    try std.testing.expect(env.run("glow :1 cartoon").ok);
    try std.testing.expect(env.run("outline :1 cartoon").ok);
    try std.testing.expectEqual(@as(u8, 255), s.cartoon_glow.?[0]);
    try std.testing.expectEqual(@as(u8, 0), s.atom_glow[0]);
}

test "glow marks atoms, scales with set glow, and undoes" {
    const gpa = std.testing.allocator;
    var env = try TestEnv.init(gpa);
    defer env.deinit(gpa);
    const s = env.scene.models.items[0];
    try std.testing.expect(env.run("glow :1-3 50").ok);
    try std.testing.expectEqual(@as(u8, 128), s.atom_glow[0]);
    try std.testing.expect(env.run("glow :1-3").ok);
    try std.testing.expectEqual(@as(u8, 255), s.atom_glow[0]);
    try std.testing.expect(env.run("set glow 2").ok);
    try std.testing.expectEqual(@as(f32, 2), env.scene.view.glow_strength);
    try std.testing.expect(!env.run("glow :1 150").ok);
    try std.testing.expect(env.run("glow off").ok);
    try std.testing.expectEqual(@as(u8, 0), s.atom_glow[0]);
    try std.testing.expect(env.run("undo").ok);
    try std.testing.expectEqual(@as(u8, 255), s.atom_glow[0]);
}

test "set effect options: ao strength / radius, outline width / color, depthcue and shadows strength, ranges and undo" {
    const gpa = std.testing.allocator;
    var env = try TestEnv.init(gpa);
    defer env.deinit(gpa);
    const v = &env.scene.view;
    try std.testing.expect(env.run("set ao strength 1.5").ok);
    try std.testing.expectEqual(@as(f32, 1.5), v.ao_strength);
    try std.testing.expect(env.run("set ao radius 8").ok);
    try std.testing.expectEqual(@as(f32, 8), v.ao_radius);
    try std.testing.expect(env.run("set outline width 2").ok);
    try std.testing.expectEqual(@as(f32, 2), v.outline_width);
    try std.testing.expect(env.run("set outline color #ff0000").ok);
    try std.testing.expectEqual([3]u8{ 255, 0, 0 }, v.outline_color);
    try std.testing.expect(env.run("set depthcue strength 0.8").ok);
    try std.testing.expectEqual(@as(f32, 0.8), v.depth_cue_strength);
    try std.testing.expect(env.run("set shadows strength 0.25").ok);
    try std.testing.expectEqual(@as(f32, 0.25), v.shadow_strength);
    // on / off still works and takes no extra words; options reject bad names, ranges and colors
    try std.testing.expect(env.run("set ao on").ok);
    try std.testing.expect(v.ambient_occlusion);
    try std.testing.expect(!env.run("set ao on extra").ok);
    try std.testing.expect(!env.run("set ao foo 1").ok);
    try std.testing.expect(!env.run("set ao strength 5").ok);
    try std.testing.expect(!env.run("set outline width 0.1").ok);
    try std.testing.expect(!env.run("set outline color nope").ok);
    try std.testing.expect(!env.run("set shadows strength").ok);
    try std.testing.expectEqual(@as(f32, 0.25), v.shadow_strength);
    // each option is one undo step
    try std.testing.expect(env.run("undo").ok); // ao on
    try std.testing.expect(!v.ambient_occlusion);
    try std.testing.expect(env.run("undo").ok); // shadows strength
    try std.testing.expectEqual(@as(f32, 1), v.shadow_strength);
    try std.testing.expect(env.run("undo").ok); // depthcue strength
    try std.testing.expect(env.run("undo").ok); // outline color
    try std.testing.expectEqual([3]u8{ 10, 11, 13 }, v.outline_color);
}

test "renumber shifts a chain and undoes" {
    const gpa = std.testing.allocator;
    var env = try TestEnv.init(gpa);
    defer env.deinit(gpa);
    const s = env.scene.models.items[0];
    const first = s.residues[0].seq;
    try std.testing.expect(env.run("renumber /A +10").ok);
    try std.testing.expectEqual(first + 10, s.residues[0].seq);
    try std.testing.expect(env.run("renumber /A start 100").ok);
    try std.testing.expectEqual(@as(i32, 100), s.residues[0].seq);
    try std.testing.expect(env.run("undo").ok);
    try std.testing.expectEqual(first + 10, s.residues[0].seq);
    try std.testing.expect(env.run("undo").ok);
    try std.testing.expectEqual(first, s.residues[0].seq);
    try std.testing.expect(!env.run("renumber /A zzz").ok);
}

test "reload re-reads every source and keeps the style, selection and camera" {
    const gpa = std.testing.allocator;
    var env = try TestEnv.init(gpa);
    defer env.deinit(gpa);
    env.scene.models.items[0].source = "tests/fixtures/1crn.pdb";
    try std.testing.expect(env.run("select :1-10").ok);
    try std.testing.expect(env.run("color sel red").ok);
    try std.testing.expect(env.run("turn y 90").ok);
    const n_sel = env.scene.models.items[0].selectedCount();
    const cam = env.scene.camera;
    const old_ptr = env.scene.models.items[0];
    const o = env.run("reload");
    try std.testing.expect(o.ok);
    try std.testing.expectEqual(@as(usize, 1), env.scene.models.items.len);
    const s = env.scene.models.items[0];
    try std.testing.expect(s != old_ptr); // a fresh structure
    try std.testing.expectEqual([4]u8{ 255, 0, 0, 255 }, s.atom_color[0]);
    try std.testing.expectEqual(n_sel, s.selectedCount());
    try std.testing.expectApproxEqAbs(cam.rot.y, env.scene.camera.rot.y, 1e-6);
    try std.testing.expect(!env.run("reload extra").ok);
}

test "select, color, undo and redo" {
    const gpa = std.testing.allocator;
    var env = try TestEnv.init(gpa);
    defer env.deinit(gpa);
    const s = env.scene.models.items[0];

    var o = env.run("select :1-10");
    try std.testing.expect(o.ok);
    try std.testing.expectEqual(@as(usize, 10), spec.Set.residueCount(&(try spec.Set.fromSelection(env.engine.arena_state.allocator(), env.scene.models.items)), env.scene.models.items));
    const n_sel = s.selectedCount();
    try std.testing.expect(n_sel > 10);

    const before = s.atom_color[0];
    o = env.run("color sel red");
    try std.testing.expect(o.ok);
    try std.testing.expectEqual(n_sel, o.count);
    try std.testing.expectEqual([4]u8{ 255, 0, 0, 255 }, s.atom_color[0]);
    try std.testing.expect(env.scene.dirty.colors);

    o = env.run("undo");
    try std.testing.expect(o.ok);
    try std.testing.expectEqual(before, s.atom_color[0]);
    o = env.run("redo");
    try std.testing.expect(o.ok);
    try std.testing.expectEqual([4]u8{ 255, 0, 0, 255 }, s.atom_color[0]);

    // undo twice: color then select
    _ = env.run("undo");
    o = env.run("undo");
    try std.testing.expect(o.ok);
    try std.testing.expectEqual(@as(usize, 0), s.selectedCount());
    o = env.run("undo");
    try std.testing.expect(!o.ok); // nothing left
}

test "color layers: cartoon, surface and labels keep their own colors" {
    const gpa = std.testing.allocator;
    var env = try TestEnv.init(gpa);
    defer env.deinit(gpa);
    const s = env.scene.models.items[0];
    try std.testing.expect(s.cartoon_color == null);
    const base = s.atom_color[0];

    // a layer colored on its own gets its array; the atom colors stay
    var o = env.run("color red cartoon");
    try std.testing.expect(o.ok);
    try std.testing.expectEqual([4]u8{ 255, 0, 0, 255 }, s.cartoon_color.?[0]);
    try std.testing.expectEqual(base, s.atom_color[0]);
    try std.testing.expectEqual([4]u8{ 255, 0, 0, 255 }, s.layerColors(.cartoon)[0]);
    try std.testing.expectEqual(base, s.layerColors(.surface)[0]);

    // undo restores the previous (copied) colors
    o = env.run("undo");
    try std.testing.expect(o.ok);
    try std.testing.expectEqual(base, s.cartoon_color.?[0]);
    _ = env.run("redo");
    try std.testing.expectEqual([4]u8{ 255, 0, 0, 255 }, s.cartoon_color.?[0]);

    // without a layer: atom colors and the layers that exist, not the labels
    o = env.run("color :1 blue");
    try std.testing.expect(o.ok);
    try std.testing.expectEqual([4]u8{ 0, 0, 255, 255 }, s.atom_color[0]);
    try std.testing.expectEqual([4]u8{ 0, 0, 255, 255 }, s.cartoon_color.?[0]);
    try std.testing.expect(s.label_color == null);

    // labels: automatic until colored, `auto` goes back
    o = env.run("color :1 white labels");
    try std.testing.expect(o.ok);
    try std.testing.expectEqual([4]u8{ 255, 255, 255, 255 }, s.label_color.?[0]);
    try std.testing.expectEqual(@as(u8, structure.label_auto_alpha), s.label_color.?[s.atomCount() - 1][3]);
    try std.testing.expect(env.scene.dirty.labels);
    o = env.run("color :1 auto labels");
    try std.testing.expect(o.ok);
    try std.testing.expectEqual(@as(u8, structure.label_auto_alpha), s.label_color.?[0][3]);
    // `auto` on a mesh layer follows the atom colors again
    o = env.run("color :1 auto cartoon");
    try std.testing.expect(o.ok);
    try std.testing.expectEqual(s.atom_color[0], s.cartoon_color.?[0]);
    try std.testing.expect(!env.run("color red auto").ok);
    try std.testing.expect(!env.run("color red stick").ok);

    // transparency goes to the surface layer by default, to a named layer otherwise
    o = env.run("transparency :1 50");
    try std.testing.expect(o.ok);
    try std.testing.expectEqual(@as(u8, 128), s.surface_color.?[0][3]);
    try std.testing.expectEqual(@as(u8, 255), s.atom_color[0][3]);
    o = env.run("transparency :1 50 cartoon");
    try std.testing.expect(o.ok);
    try std.testing.expectEqual(@as(u8, 128), s.cartoon_color.?[0][3]);
    try std.testing.expect(!env.run("transparency :1 50 labels").ok);
    // #rrggbbaa sets color and alpha at once; the picker's command
    o = env.run("color :1 #00ff0080 atom");
    try std.testing.expect(o.ok);
    try std.testing.expectEqual([4]u8{ 0, 255, 0, 128 }, s.atom_color[0]);
    o = env.run("color :1 #00ff00ff atom");
    try std.testing.expect(o.ok);
    try std.testing.expectEqual(@as(u8, 255), s.atom_color[0][3]);
}

test "switching tabs does not start a camera transition" {
    const gpa = std.testing.allocator;
    var env = try TestEnv.init(gpa);
    defer env.deinit(gpa);
    env.engine.animate_camera = true;
    // a second tab: its own scene and state, swapped in by a fake tab hook
    var scene2 = Scene.init(gpa);
    defer scene2.deinit();
    var state2: SessionState = .{};
    defer state2.deinit(gpa);
    scene2.camera.distance = 123;
    const Tabs = struct {
        env: *TestEnv,
        scene2: *Scene,
        state2: *SessionState,
        fn run(ctx: *anyopaque, arena: std.mem.Allocator, sub: []const u8, arg: []const u8) anyerror![]const u8 {
            const t: *@This() = @ptrCast(@alignCast(ctx));
            if (!std.mem.eql(u8, sub, "select")) return error.NoSuchTab;
            if (std.mem.eql(u8, arg, "2")) t.env.engine.attach(t.scene2, t.state2) else t.env.engine.attach(&t.env.scene, t.env.engine.own);
            return arena.dupe(u8, "tab");
        }
    };
    var tabs: Tabs = .{ .env = env, .scene2 = &scene2, .state2 = &state2 };
    env.engine.tab_hook = .{ .ctx = &tabs, .run = Tabs.run };

    // a transition is running in tab 1
    try std.testing.expect(env.run("turn y 90").ok);
    try std.testing.expect(env.engine.s.anim != null);
    const anim_end = env.engine.s.anim.?.end;
    // tab 2 shows its own camera as it is, no transition
    try std.testing.expect(env.run("tab 2").ok);
    try std.testing.expect(env.engine.scene == &scene2);
    try std.testing.expect(env.engine.s.anim == null);
    try std.testing.expectEqual(@as(f32, 123), scene2.camera.distance);
    // back in tab 1 the earlier transition is still the one in place (not one from tab 2's camera)
    try std.testing.expect(env.run("tab 1").ok);
    try std.testing.expect(env.engine.s.anim != null);
    try std.testing.expect(std.meta.eql(anim_end, env.engine.s.anim.?.end));
    try std.testing.expect(env.engine.s.anim.?.start.distance != 123);
}

test "errors carry position and suggestions" {
    const gpa = std.testing.allocator;
    var env = try TestEnv.init(gpa);
    defer env.deinit(gpa);

    var o = env.run("colr /A red");
    try std.testing.expect(!o.ok);
    try std.testing.expect(std.mem.indexOf(u8, o.message, "did you mean 'color'") != null);

    o = env.run("select ligad");
    try std.testing.expect(!o.ok);
    try std.testing.expect(std.mem.indexOf(u8, o.message, "did you mean 'ligand'") != null);
    try std.testing.expectEqual(@as(?usize, 7), o.err_pos);

    o = env.run("color /A rde");
    try std.testing.expect(!o.ok);
    try std.testing.expect(std.mem.indexOf(u8, o.message, "did you mean 'red'") != null);

    o = env.run("color /A &");
    try std.testing.expect(!o.ok);
    try std.testing.expect(std.mem.indexOf(u8, o.message, "after '&'") != null);

    // a failing command leaves no undo entry
    try std.testing.expect(!env.engine.canUndo());
}

test "show/hide/label/set/view and multiple statements" {
    const gpa = std.testing.allocator;
    var env = try TestEnv.init(gpa);
    defer env.deinit(gpa);
    const s = env.scene.models.items[0];

    var o = env.run("show :1-5 spheres; hide :1-5 sticks");
    try std.testing.expect(o.ok);
    try std.testing.expect(s.atom_repr[0].spheres and !s.atom_repr[0].sticks);
    try std.testing.expect(s.atom_repr[s.atomCount() - 1].cartoon);
    try std.testing.expect(env.scene.dirty.geometry);

    o = env.run("label :1 atoms");
    try std.testing.expect(o.ok);
    try std.testing.expectEqual(structure.Label.atom, s.atom_label[0]);
    o = env.run("label off");
    try std.testing.expectEqual(structure.Label.none, s.atom_label[0]);

    o = env.run("set bg white");
    try std.testing.expect(o.ok);
    try std.testing.expectEqual([3]u8{ 255, 255, 255 }, env.scene.view.bg);
    _ = env.run("undo");
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, env.scene.view.bg);

    const d0 = env.scene.camera.distance;
    o = env.run("view :1");
    try std.testing.expect(o.ok);
    try std.testing.expect(env.scene.camera.distance < d0);
    o = env.run("turn y 90; zoom 2");
    try std.testing.expect(o.ok);
    _ = env.run("undo"); // zoom
    _ = env.run("undo"); // turn
    _ = env.run("undo"); // view
    try std.testing.expectApproxEqAbs(d0, env.scene.camera.distance, 1e-4);

    o = env.run("color bychain; color byhetero");
    try std.testing.expect(o.ok);
    o = env.run("color bfactor");
    try std.testing.expect(o.ok);
    try std.testing.expectEqual(s.atomCount(), o.count);

    o = env.run("setting mouse.zoom_invert on");
    try std.testing.expect(o.ok);
    try std.testing.expect(env.settings.getBool("mouse.zoom_invert"));
    _ = env.run("undo");
    try std.testing.expect(!env.settings.getBool("mouse.zoom_invert"));
    o = env.run("setting render.quality ultra");
    try std.testing.expect(!o.ok);

    o = env.run("help color");
    try std.testing.expect(o.ok);
    try std.testing.expect(std.mem.indexOf(u8, o.message, "color [spec]") != null);
}

test "label text places a free label; label off clears it" {
    const gpa = std.testing.allocator;
    const env = try TestEnv.init(gpa);
    defer env.deinit(gpa);
    _ = env.run("open 1crn.pdb");
    var o = env.run("label :1-5 text \"N-terminus\"");
    try std.testing.expect(o.ok);
    try std.testing.expectEqual(@as(usize, 1), env.scene.texts.items.len);
    try std.testing.expectEqualStrings("N-terminus", env.scene.texts.items[0].text());
    o = env.run("label :40 text C term");
    try std.testing.expect(o.ok);
    try std.testing.expectEqual(@as(usize, 2), env.scene.texts.items.len);
    try std.testing.expectEqualStrings("C term", env.scene.texts.items[1].text());
    o = env.run("label text");
    try std.testing.expect(!o.ok);
    o = env.run("label :1 off"); // a targeted off keeps the text labels
    try std.testing.expectEqual(@as(usize, 2), env.scene.texts.items.len);
    o = env.run("label off");
    try std.testing.expectEqual(@as(usize, 0), env.scene.texts.items.len);
}

test "an agent's save / movie with a bare name is handed to the file dialog" {
    const gpa = std.testing.allocator;
    const env = try TestEnv.init(gpa);
    defer env.deinit(gpa);
    _ = env.run("open 1crn.pdb");
    // without a window (prompt_saves off) the agent's save renders at once
    var o = env.engine.run(.chat, "save fig.png width 800");
    try std.testing.expect(o.ok);
    try std.testing.expectEqual(@as(usize, 1), env.engine.pending_saves.items.len);
    env.engine.pending_saves.clearRetainingCapacity();

    env.engine.prompt_saves = true;
    o = env.engine.run(.chat, "save fig.png width 800 transparent");
    try std.testing.expect(o.ok);
    try std.testing.expect(std.mem.indexOf(u8, o.message, "asking") != null);
    try std.testing.expectEqual(@as(usize, 0), env.engine.pending_saves.items.len);
    try std.testing.expectEqual(@as(usize, 1), env.engine.pending_prompts.items.len);
    const p = env.engine.pending_prompts.items[0];
    try std.testing.expectEqual(SavePrompt.Verb.save, p.verb);
    try std.testing.expectEqualStrings("fig.png", p.name());
    try std.testing.expectEqualStrings("width 800 transparent", p.extra());
    // bad options still fail before anything is asked
    o = env.engine.run(.chat, "save fig.png widht 800");
    try std.testing.expect(!o.ok);
    try std.testing.expectEqual(@as(usize, 1), env.engine.pending_prompts.items.len);
    // a path with a folder was chosen deliberately: written as asked
    o = env.engine.run(.chat, "save out/fig.png");
    try std.testing.expect(o.ok);
    try std.testing.expectEqual(@as(usize, 1), env.engine.pending_saves.items.len);
    env.engine.pending_saves.clearRetainingCapacity();
    // the person's own command and the dialog's re-run (.gui) are never asked again
    o = env.engine.run(.gui, "save \"/tmp/fig.png\" width 800 transparent");
    try std.testing.expect(o.ok);
    try std.testing.expectEqual(@as(usize, 1), env.engine.pending_saves.items.len);
    try std.testing.expectEqual(@as(u32, 800), env.engine.pending_saves.items[0].width);
    try std.testing.expect(env.engine.pending_saves.items[0].transparent);
    env.engine.pending_saves.clearRetainingCapacity();
    // movie: queued as a prompt, no frames rendered yet
    o = env.engine.run(.chat, "movie turn.gif turntable frames 12");
    try std.testing.expect(o.ok);
    try std.testing.expectEqual(@as(usize, 0), env.engine.pending_saves.items.len);
    try std.testing.expectEqual(@as(usize, 0), env.engine.pending_movies.items.len);
    try std.testing.expectEqual(@as(usize, 2), env.engine.pending_prompts.items.len);
    const m = env.engine.pending_prompts.items[1];
    try std.testing.expectEqual(SavePrompt.Verb.movie, m.verb);
    try std.testing.expectEqualStrings("turn.gif", m.name());
    try std.testing.expectEqualStrings("turntable frames 12", m.extra());
}

test "a chat turn is one undo step" {
    const gpa = std.testing.allocator;
    var env = try TestEnv.init(gpa);
    defer env.deinit(gpa);
    const s = env.scene.models.items[0];
    env.engine.beginTurn();
    _ = env.run("select :1-3");
    _ = env.run("color sel red");
    _ = env.run("show sel spheres");
    env.engine.endTurn();
    try std.testing.expectEqual(@as(usize, 3), env.engine.s.undo_stack.items.len);
    const o = env.run("undo");
    try std.testing.expect(o.ok);
    try std.testing.expect(std.mem.indexOf(u8, o.message, "+2 more") != null);
    try std.testing.expectEqual(@as(usize, 0), env.engine.s.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), s.selectedCount());
    try std.testing.expect(!s.atom_repr[0].spheres);
}

test "preview runs silently and commit logs once" {
    const gpa = std.testing.allocator;
    var env = try TestEnv.init(gpa);
    defer env.deinit(gpa);
    env.engine.preview("set bg #ff0000");
    try std.testing.expectEqual([3]u8{ 255, 0, 0 }, env.scene.view.bg);
    env.engine.preview("set bg #00ff00");
    try std.testing.expectEqual([3]u8{ 0, 255, 0 }, env.scene.view.bg);
    try std.testing.expect(!env.engine.canUndo());
    const o = env.engine.commitPreview(.gui, "set bg #0000ff");
    try std.testing.expect(o.ok);
    try std.testing.expectEqual([3]u8{ 0, 0, 255 }, env.scene.view.bg);
    try std.testing.expectEqual(@as(usize, 1), env.engine.s.undo_stack.items.len);
    env.engine.preview("set bg #ffffff");
    env.engine.cancelPreview();
    try std.testing.expectEqual([3]u8{ 0, 0, 255 }, env.scene.view.bg);
}

test "completion" {
    var buf: [32][]const u8 = undefined;
    const reg: registry.Registry = .{ .commands = &commands.all };
    const c1 = reg.complete("col", &buf);
    try std.testing.expectEqual(@as(usize, 1), c1.items.len);
    try std.testing.expectEqualStrings("color", c1.items[0]);
    const c2 = reg.complete("color lig", &buf);
    try std.testing.expectEqualStrings("ligand", c2.items[0]);
    const c3 = reg.complete("color /A by", &buf);
    try std.testing.expect(c3.items.len >= 2);
    const c4 = reg.complete("select :1; sho", &buf);
    try std.testing.expectEqualStrings("show", c4.items[0]);
}

test "script comments keep model ids and hex colors" {
    try std.testing.expectEqualStrings("align #2 #1", Engine.stripComment("align #2 #1   # RMSD\r"));
    try std.testing.expectEqualStrings("color /B #7b74f0", Engine.stripComment("color /B #7b74f0 # comment"));
    try std.testing.expectEqualStrings("", Engine.stripComment("# a whole line"));
    try std.testing.expectEqualStrings("label sel \"a # b\"", Engine.stripComment("  label sel \"a # b\" # text"));
    try std.testing.expectEqualStrings("preset 2", Engine.stripComment("preset 2 #"));
}

test "the journal records every source, honours undo and exports a script" {
    const gpa = std.testing.allocator;
    const env = try TestEnv.init(gpa);
    defer env.deinit(gpa);
    _ = env.engine.run(.gui, "color red");
    _ = env.engine.run(.chat, "color :1-5 blue; help");
    _ = env.engine.run(.cmd, "color bogus");
    _ = env.engine.run(.cmd, "undo");
    const j = env.engine.s.journal.items;
    try std.testing.expectEqual(@as(usize, 5), j.len);
    try std.testing.expectEqual(log.Source.gui, j[0].source);
    try std.testing.expect(j[0].ok and !j[0].undone);
    try std.testing.expect(j[1].undone); // "color :1-5 blue" was undone
    try std.testing.expect(!j[3].ok); // "color bogus"
    try std.testing.expectEqualStrings("undo", j[4].text);
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    const n = try env.engine.writeScript(&aw.writer);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqualStrings("color red\n", aw.written());
    _ = env.engine.run(.cmd, "redo");
    try std.testing.expect(!env.engine.s.journal.items[1].undone);
}
