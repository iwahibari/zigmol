//! Application: owns window, GPU, UI, scene, settings and the command engine;
//! runs the main loop. Rendering is event driven: a frame is produced only after
//! input, a resize, a command, or an explicit request (SPEC §5 "描画は変化があったときだけ行う").
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const log = @import("log.zig");
const window_mod = @import("platform/window.zig");
const sysinfo = @import("platform/sysinfo.zig");
const settings_mod = @import("platform/settings.zig");
const Settings = settings_mod.Settings;
const Window = window_mod.Window;
const gpu_mod = @import("render/gpu.zig");
const Gpu = gpu_mod.Gpu;
const MolRenderer = @import("render/mol_renderer.zig").MolRenderer;
const mol_renderer_mod = @import("render/mol_renderer.zig");
const RenderRect = @import("render/mol_renderer.zig").Rect;
const Post = @import("render/post.zig").Post;
const Labels = @import("render/labels.zig").Labels;
const post_mod = @import("render/post.zig");
const Ui = @import("ui/imgui.zig").Ui;
const layout = @import("ui/layout.zig");
const io_shim = @import("ui/io_shim.zig");
const theme = @import("ui/theme.zig");
const theme_file = @import("ui/theme_file.zig");
const sdf_font = @import("render/sdf_font.zig");
const scene_mod = @import("core/scene.zig");
const Scene = scene_mod.Scene;
const structure = @import("core/structure.zig");
const loader = @import("io/loader.zig");
const bonds_mod = @import("core/bonds.zig");
const math = @import("render/math.zig");
const geometry = @import("render/geometry.zig");
const Engine = @import("cmd/engine.zig").Engine;
const SessionState = @import("cmd/engine.zig").SessionState;
const Bridge = @import("agent/bridge.zig").Bridge;
const PluginManager = @import("plugin/manager.zig").Manager;
const overlay_mod = @import("render/overlay.zig");
const labels_mod = @import("render/labels.zig");
const surface_mod = @import("render/surface.zig");
const SurfaceJobs = @import("render/surface_jobs.zig").Jobs;
const CartoonJobs = @import("render/cartoon_jobs.zig").Jobs;
const cartoon_mod = @import("render/cartoon.zig");
const schemes_mod = @import("core/schemes.zig");
const terminal_mod = @import("terminal/terminal.zig");
const Terminal = terminal_mod.Terminal;
const elements = @import("core/elements.zig");
const tools = @import("agent/tools.zig");
const Chat = @import("agent/chat.zig").Chat;
const ipc = @import("platform/ipc.zig");
const mcp = @import("agent/mcp.zig");
const engine_mod = @import("cmd/engine.zig");
const gif_mod = @import("io/gif.zig");
const apng_mod = @import("io/apng.zig");
const SaveRequest = @import("cmd/engine.zig").SaveRequest;
const spec = @import("cmd/spec.zig");
const png = @import("io/png.zig");

pub const max_more_files = 15;

pub const Options = struct {
    file: ?[]const u8 = null,
    /// Further files on the command line: opened into the same tab after `file`.
    more_files: [max_more_files][]const u8 = undefined,
    more_files_len: usize = 0,
    platform: window_mod.Platform = .any,
    /// Exit after this many rendered frames (CI smoke tests, spikes). 0 = run until closed.
    frames: u32 = 0,
    /// Write the last rendered frame (or frame 3 when running interactively) as a PPM file.
    screenshot: ?[]const u8 = null,
    vsync: bool = true,
    width: u32 = 1280,
    height: u32 = 800,
    libdecor: bool = true,
    /// Initial representation (null = default by size).
    repr: ?structure.Repr = null,
    /// Benchmark mode: open the file, rotate for 300 frames without vsync, print JSON.
    bench: bool = false,
    /// `--bench-frames N`: synthesize N trajectory frames for the opened model and play them (bench).
    bench_frames: u32 = 0,
    cache_dir: []const u8 = ".",
    /// Config directory holding setting.json (null = in-memory settings).
    config_dir: ?[]const u8 = null,
    /// Process environment (API keys, socket path).
    environ: ?*const std.process.Environ.Map = null,
    /// Listen for `zigmol mcp` on this socket path (null = off).
    socket_path: ?[]const u8 = null,
    /// Test hook: send this chat message after startup, wait for the turn, print the transcript, exit.
    ask: ?[]const u8 = null,
    /// Extra plugin directories (each holding <name>/plugin.toml); loaded with permissions pre-approved.
    plugin_dirs: [8][]const u8 = undefined,
    plugin_dir_count: usize = 0,
    /// ZIGMOL_DEBUG_WINDOW: log the window-control capabilities at startup.
    debug_window: bool = false,
    /// WAMR log verbosity (ZIGMOL_PLUGIN_LOG=warning|verbose).
    plugin_log: @import("plugin/runtime.zig").LogLevel = .err,
    /// Test hook: pick the atom at this view-relative logical pixel on frame 2 and log it.
    pick_test: ?[2]f32 = null,
    /// Test hook: left-drag from (x0,y0) to (x1,y1) in logical px over frames 3-23, then log the dock widths.
    drag_test: ?[4]f32 = null,
    /// Commands to run after the file is opened (`;`-separated).
    cmd: ?[]const u8 = null,
    /// Test hook: initial UI state (lower tab name, "settings" or "picker") for screenshots.
    ui: ?[]const u8 = null,
    /// No window: render `--render <file>` / golden tests offscreen and exit.
    headless: bool = false,
    /// Headless: write the view to this image file (size from --size) and exit.
    render: ?[]const u8 = null,
    /// `--script <file|->`: commands one per line (`#` comments), run after the file opens; `-` = stdin.
    script: ?[]const u8 = null,
    /// `--json`: headless runs print one JSON line per statement on stdout.
    json: bool = false,
    /// `--strict`: stop running --cmd / --script statements at the first failure.
    strict: bool = false,
    /// Headless figure runs (--render, --headless, mcp --headless): start from the publication look
    /// (white background, outline, AO, shadows) instead of the interactive defaults.
    figure_defaults: bool = false,
};

const SurfaceState = struct { hash: u64, gen: u32, pending: bool };

/// One tab: its own scene, undo / transcript / results, and the GPU buffers of its models.
/// The active session's buffers are checked out into the renderer and label pass; the others
/// keep theirs here, so switching tabs uploads nothing.
pub const max_tabs = 32;

/// Drawn as a ribbon only (clicks and hover then refer to the residue).
fn cartoonOnly(r: structure.Repr) bool {
    return r.cartoon and !r.sticks and !r.spheres and !r.ballstick and !r.lines and !r.surface;
}

fn residueSelected(m: *const structure.Structure, r: *const structure.Residue) bool {
    for (r.atom_start..r.atom_start + r.atom_count) |i| if (m.selected.isSet(i)) return true;
    return false;
}

/// A structure being read on a thread for a session (`open` from the GUI / command line).
pub const LoadJob = struct {
    path: []u8,
    /// Statement to run in this tab once the structure is added (the trajectory dialog's
    /// `open x.xtc` after its topology), see Engine.OpenRequest.then.
    then: ?[]u8 = null,
    thread: ?std.Thread = null,
    /// The structure is parsed (shown from here on); for a big structure its bonds may still be
    /// in the making (`done` false), see loader.defer_bonds_from.
    ready: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    result: ?*structure.Structure = null,
    err: ?anyerror = null,
    timing: loader.Timing = .{},
    progress: loader.Progress = .{},
    /// Snapshot the worker owns while inferring bonds after `ready`.
    deferred: loader.DeferredBonds = .{},
    /// Bonds inferred after `ready` (gpa), to be moved into the shown structure.
    bonds: ?[]structure.Bond = null,
    /// Set by collectLoads: the structure was handed to this scene (pointer only, for the bonds).
    shown: ?*structure.Structure = null,
    deferred_atoms: usize = 0,

    fn run(j: *LoadJob, gpa: std.mem.Allocator, io: std.Io, cache_dir: []const u8) void {
        j.result = loader.openDeferring(gpa, io, j.path, cache_dir, &j.timing, &j.progress, &j.deferred) catch |e| blk: {
            j.err = e;
            break :blk null;
        };
        j.ready.store(true, .release);
        if (j.deferred.pending) {
            const t0 = loader.nowMs(io);
            j.bonds = bonds_mod.inferFrom(gpa, j.deferred.coords, j.deferred.elements, j.deferred.existing, null) catch null;
            j.timing.bonds_ms = loader.nowMs(io) - t0;
            j.deferred.deinit(gpa);
        }
        j.done.store(true, .release);
    }
};

pub const Session = struct {
    scene: Scene,
    state: SessionState = .{},
    /// Files loading in the background for this tab.
    loads: std.ArrayList(*LoadJob) = .empty,
    render_models: std.ArrayList(mol_renderer_mod.Model) = .empty,
    label_models: std.ArrayList(labels_mod.ModelLabels) = .empty,
    free_labels: labels_mod.ModelLabels = .{},
    labels_scale: f32 = 0,
    /// Title set with `tab rename` (owned); null = the first model's name.
    title: ?[]u8 = null,

    fn releaseGpu(s: *Session, gpa: std.mem.Allocator) void {
        for (s.render_models.items) |*m| {
            m.releaseSurface();
            m.release();
        }
        s.render_models.deinit(gpa);
        for (s.label_models.items) |*m| m.release();
        s.label_models.deinit(gpa);
        s.free_labels.release();
    }

    /// Tab title: the renamed title, else the first model's name (plus a count), or "untitled".
    pub fn info(s: *const Session) layout.TabInfo {
        const n = s.scene.models.items.len;
        const name = s.title orelse if (n > 0) s.scene.models.items[0].name else "untitled";
        if (s.loads.items.len > 0) {
            const j = s.loads.items[0];
            return .{ .name = name, .models = n, .loading = std.fs.path.basename(j.path), .progress = j.progress.fraction(), .stage = j.progress.stageName() };
        }
        return .{ .name = name, .models = n };
    }
};

pub const App = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    opts: Options,
    log: log.Log,
    window: Window,
    gpu: Gpu,
    ui: Ui,
    renderer: MolRenderer,
    post: Post,
    labels: Labels,
    /// Tabs; `scene` and the engine point at `sessions[active]`.
    sessions: std.ArrayList(*Session) = .empty,
    /// Closed tabs, destroyed after the frame (the layout of the closing frame still reads them).
    closed_sessions: std.ArrayList(*Session) = .empty,
    active: usize = 0,
    scene: *Scene,
    /// Per-frame tab strip data for the layout (names borrowed from the structures).
    tab_infos: [max_tabs]layout.TabInfo = undefined,
    /// IME composition text of this frame (Wayland).
    preedit_buf: [512]u8 = undefined,
    /// What is under the pointer in the 3D view (tooltip), and where it was last picked.
    hover_buf: [96]u8 = undefined,
    hover_len: usize = 0,
    hover_pick_pos: ?[2]f32 = null,
    settings: Settings,
    engine: Engine,
    bridge: Bridge,
    chat: Chat,
    plugins: PluginManager,
    surface_jobs: SurfaceJobs,
    /// Cartoon rebuilds during trajectory playback (one per structure in flight).
    cartoon_jobs: CartoonJobs,
    /// Playback cartoon builds allowed in flight per structure (cores minus the main thread and
    /// the GPU driver), and the last applied result per structure so an older one never
    /// overwrites a newer one.
    cartoon_parallel: usize = 1,
    cartoon_applied: std.AutoHashMapUnmanaged(usize, u64) = .empty,
    /// Playback diagnostics: cartoon rebuilds applied and their build time (logged at stop).
    play_cartoon_n: u32 = 0,
    play_cartoon_ms: f64 = 0,
    play_frames: u32 = 0,
    was_playing: bool = false,
    /// Created the first time the terminal tab is opened (docs/SPEC.md §5).
    terminal: ?*Terminal = null,
    /// Cached window state (querying GLFW each frame costs an X11 round trip).
    window_decorated: bool = false,
    window_maximized: bool = false,
    window_state_checked_at: f64 = 0,
    /// Per structure (keyed by pointer): hash of the surfaced atoms + coords and the build generation.
    surface_state: std.AutoHashMapUnmanaged(usize, SurfaceState) = .empty,
    /// Interpolated coordinates during playback (reused; no per-frame allocation once sized).
    lerp_buf: std.ArrayList(f32) = .empty,
    /// Cached scene bounding sphere for the shadow frustum (see sceneBounds).
    scene_bounds: ?struct { scene: usize, center: math.Vec3, radius: f32 } = null,
    /// Loads whose tab was closed while the thread was still parsing; reaped when they finish.
    orphan_loads: std.ArrayList(*LoadJob) = .empty,
    /// Anchors of the manual (non-compositor) window move / resize: the new geometry is derived
    /// from the cursor's screen position relative to the press, never from per-frame deltas.
    drag_anchor: ?struct { cursor: [2]f64, pos: [2]i32 } = null,
    resize_anchor: ?struct { cursor: [2]f64, pos: [2]i32, size: [2]i32 } = null,
    ipc_server: ?*ipc.Server = null,
    /// Startup commands (--cmd / --script) that failed; headless runs exit 1 when nonzero.
    failed_commands: u32 = 0,
    /// Empty environment used when the caller passed none.
    empty_env: std.process.Environ.Map,
    state: layout.State = .{},
    headless: bool = false,
    /// Size of the 3D view in pixels as of the last frame (aspect for `save` without height).
    view_x: u32 = 0,
    view_y: u32 = 0,
    view_w: u32 = 0,
    view_h: u32 = 0,
    /// UI scale the label quads were built for.
    labels_scale: f32 = 0,
    /// render.label_size (px): applied to labels.style when the renderer syncs.
    label_px: f32 = 18,
    /// renderImage sets this to the supersampling factor so labels are rebuilt at image scale.
    scale_mul: f32 = 1,
    ask_shot: bool = false,
    frame_count: u64 = 0,
    /// A frame is being drawn (the resize hook must not re-enter).
    in_frame: bool = false,
    /// A native file dialog was up last frame (focus comes back to the window when it closes).
    dialog_was_up: bool = false,
    /// Frames still owed after an input event (ImGui needs one extra frame to settle hover state).
    pending_frames: u32 = 3,
    last_frame_time: f64 = 0,
    fps: f32 = 0,
    rss_kb: ?u64 = null,
    rss_checked_at: f64 = -10,
    settings_generation: u32 = 0,
    /// Process uptime when the first frame was presented (startup time; Linux only).
    first_frame_uptime_ms: ?f64 = null,
    first_frame_time: f64 = 0,
    upload_ms: f64 = 0,
    load_to_first_frame_ms: f64 = 0,
    load_started_at: f64 = 0,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, opts: Options) !*App {
        const self = try gpa.create(App);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .opts = opts,
            .log = log.Log.init(gpa),
            .window = undefined,
            .gpu = undefined,
            .ui = undefined,
            .renderer = undefined,
            .post = undefined,
            .labels = undefined,
            .scene = undefined,
            .settings = Settings.init(gpa, io),
            .engine = undefined,
            .bridge = undefined,
            .chat = undefined,
            .plugins = undefined,
            .surface_jobs = SurfaceJobs.init(gpa, io),
            .cartoon_jobs = CartoonJobs.init(gpa, io),
            .cartoon_parallel = cartoonParallel(opts.environ),
            .empty_env = std.process.Environ.Map.init(gpa),
        };
        log.global = &self.log;
        log.info("zigmol {s} started", .{build_options.version});

        // custom theme files are valid values of appearance.theme: list them before the settings load
        settings_mod.extra_choices = theme_file.extraChoices;
        if (opts.config_dir) |dir| {
            var tb: [std.fs.max_path_bytes]u8 = undefined;
            theme_file.scan(io, std.fmt.bufPrint(&tb, "{s}{c}themes", .{ dir, std.fs.path.sep }) catch null);
            self.settings.attach(dir) catch |e| log.err("settings: {s}", .{@errorName(e)});
        }
        const first = try self.createSession();
        try self.sessions.append(gpa, first);
        self.scene = &first.scene;
        self.engine = try Engine.init(gpa, io, self.scene, &self.settings);
        self.engine.attach(self.scene, &first.state);
        self.engine.tab_hook = .{ .ctx = self, .run = tabHookRun };
        self.engine.flush_hook = .{ .ctx = self, .run = flushHookRun };
        self.engine.cache_dir = opts.cache_dir;
        self.engine.echo_results = opts.headless;
        if (opts.environ) |env| self.engine.home_dir = env.get("HOME") orelse env.get("USERPROFILE");
        self.bridge = Bridge.init(gpa, io);
        if (!opts.headless) self.bridge.wake = Window.postEmptyEvent;
        self.chat = Chat.init(gpa, io, &self.bridge, &self.settings, opts.environ orelse &self.empty_env);
        self.chat.socket_path = if (self.settings.getBool("agent.mcp_enabled")) opts.socket_path else null;
        self.chat.probeKey();
        self.engine.chat_hook = .{ .ctx = &self.chat, .run = Chat.hookRun };
        self.state.file_dialog.env = opts.environ;
        self.state.file_dialog.prefer_native = std.mem.eql(u8, self.settings.getKey("files.dialog").?.choice, "native");
        self.plugins = PluginManager.init(gpa, io, &self.bridge, &self.engine, &self.settings, opts.plugin_log);
        self.engine.plugin_hook = .{ .ctx = &self.plugins, .run = PluginManager.hookRun };
        self.applySettings(true);
        sdf_font.font_data = theme.font_ui_data orelse sdf_font.font_data; // the 3D label atlas uses the theme's UI font too

        self.headless = opts.headless;
        if (opts.headless) {
            self.gpu = try Gpu.initHeadless();
        } else {
            // libdecor (its GTK plugin: fontconfig scan, icon themes, sandboxed loaders) costs ~180 ms
            // of a 440 ms start; it is only needed for OS decorations, which are off by default
            const decorated = self.settings.getBool("window.decorations");
            self.window = try Window.init(.{ .width = opts.width, .height = opts.height, .platform = opts.platform, .libdecor = opts.libdecor and decorated, .decorated = decorated });
            self.gpu = try Gpu.init(&self.window, .{ .vsync = opts.vsync and !opts.bench });
            self.state.file_dialog.owner = self.window.dialogOwner();
        }
        errdefer self.gpu.deinit();
        errdefer if (!opts.headless) self.window.deinit();

        const t_pipes = loader.nowMs(io);
        self.renderer = try MolRenderer.init(gpa, &self.gpu);
        errdefer self.renderer.deinit();
        if (opts.bench) self.renderer.defer_cartoon_from = std.math.maxInt(usize); // keep load-to-frame comparable
        const t_post = loader.nowMs(io);
        self.post = try Post.init(gpa, &self.gpu);
        errdefer self.post.deinit();
        const t_labels = loader.nowMs(io);
        self.labels = try Labels.init(gpa, &self.gpu, if (opts.headless) 1.0 else self.uiScale());
        errdefer self.labels.deinit();
        log.info("gpu: pipelines in {d:.0} ms (molecules {d:.0}, post {d:.0}, labels {d:.0})", .{ loader.nowMs(io) - t_pipes, t_post - t_pipes, t_labels - t_post, loader.nowMs(io) - t_labels });

        if (!opts.headless) {
            self.window.installCallbacks(); // before ImGui, which chains to these
            self.window.resize_hook = .{ .ctx = self, .run = resizeHookRun };
            const scale = self.window.contentScale();
            const wsz = self.window.size();
            const fbs = self.window.framebufferSize();
            log.info("window: content scale {d:.2} (ui_scale setting {d:.2}), window {d}x{d}, framebuffer {d}x{d}", .{ scale, self.settings.getFloat("appearance.ui_scale"), wsz[0], wsz[1], fbs[0], fbs[1] });
            self.ui = try Ui.init(&self.window, &self.gpu, scale);
        }
        errdefer if (!opts.headless) self.ui.deinit();

        // plugins: ~/.config/zigmol/plugins/* (asks for permissions) and --plugin-dir (pre-approved, for scripts/CI)
        if (opts.config_dir) |dir| {
            var pb: [std.fs.max_path_bytes]u8 = undefined;
            if (std.fmt.bufPrint(&pb, "{s}{c}plugins", .{ dir, std.fs.path.sep })) |pdir| self.plugins.scanHome(pdir) else |_| {}
        }
        for (opts.plugin_dirs[0..opts.plugin_dir_count]) |dir| self.plugins.scan(dir, true);
        // let plugins register their commands before the startup command runs (init is milliseconds)
        _ = self.plugins.waitIdle(if (opts.headless) 30_000 else 5_000);

        // a lone `open` loads in the background (not in headless / bench runs)
        self.engine.async_open = !opts.headless and !opts.bench;
        // with a window, an agent's `save x.png` / `movie x.gif` asks where to put the file
        self.engine.prompt_saves = !opts.headless and !opts.bench;
        if (opts.file) |first_file| {
            if (!opts.headless) self.load_started_at = Window.time();
            var k: usize = 0;
            while (k <= opts.more_files_len) : (k += 1) {
                const f = if (k == 0) first_file else opts.more_files[k - 1];
                // interactive start: the window comes up at once and the file loads behind a progress
                // bar; test hooks (frames, screenshot, commands) need the model before the first frame
                const background = self.engine.async_open and opts.frames == 0 and opts.cmd == null and opts.screenshot == null and f.len < 1024;
                if (background) {
                    var req: @import("cmd/engine.zig").OpenRequest = .{};
                    @memcpy(req.path_buf[0..f.len], f);
                    req.path_len = f.len;
                    self.engine.pending_opens.append(self.gpa, req) catch {};
                    log.command(.cmd, f);
                } else {
                    self.engine.async_open = false;
                    var cb: [1024]u8 = undefined;
                    _ = self.engine.run(.cmd, std.fmt.bufPrint(&cb, "open \"{s}\"", .{f}) catch "open");
                    self.engine.async_open = !opts.headless and !opts.bench;
                }
            }
        }
        if (opts.cmd) |line| self.runStartupLine(line);
        if (opts.script) |path| if (!(opts.strict and self.failed_commands > 0)) self.runScriptFile(path) catch |e| {
            log.err("--script {s}: {s}", .{ path, @errorName(e) });
            self.failed_commands += 1;
        };
        if (opts.bench_frames > 1) self.synthesizeFrames(opts.bench_frames) catch |e| log.err("bench frames: {s}", .{@errorName(e)});
        if (opts.headless) _ = self.plugins.waitIdle(120_000);
        if (!opts.headless and self.settings.getBool("agent.mcp_enabled")) {
            if (opts.socket_path) |path| {
                self.ipc_server = ipc.Server.start(gpa, io, &self.bridge, path) catch |e| blk: {
                    log.err("mcp: cannot listen on {s}: {s}", .{ path, @errorName(e) });
                    break :blk null;
                };
            }
        }
        if (opts.ask) |q| {
            var aw: std.Io.Writer.Allocating = .init(gpa);
            defer aw.deinit();
            self.engine.help(&aw.writer, null) catch {};
            self.state.right_open = true;
            self.chat.send(q, aw.written()) catch |e| log.err("chat: {s}", .{@errorName(e)});
        }
        // camera commands ease the view in interactive runs (not in screenshot / transcript tests)
        self.engine.animate_camera = !opts.headless and opts.frames == 0 and opts.ask == null and !opts.bench;
        if (!opts.headless and Window.isWayland()) {
            const ok = self.window.imeInit(opts.debug_window);
            log.info("ime: wayland text-input v3 {s}", .{if (ok) "connected" else "not offered by the compositor (Japanese input needs --platform x11)"});
        }
        if (!opts.headless and opts.debug_window) {
            // ZIGMOL_DEBUG_WINDOW: report whether compositor-driven move/resize is wired (no pointer grab: harmless)
            log.info("window: platform {s}, decorated {}, native move {s}", .{ Window.platformName(), self.window.isDecorated(), if (self.window.beginNativeMove()) "available" else "unavailable" });
        }
        if (opts.ui) |ui| {
            _ = self.state.selectUi(ui);
            if (std.mem.eql(u8, ui, "open")) self.state.file_dialog.showBuiltin(.open, self.engine.last_opened_dir); // screenshots use the in-app browser
            if (std.mem.eql(u8, ui, "open-native")) self.state.file_dialog.show(gpa, io, .open, self.engine.last_opened_dir); // tests: the OS dialog (or the fallback)
            if (std.mem.eql(u8, ui, "open-traj")) self.state.file_dialog.prefer_native = false; // File > Open trajectory… (Browse… uses the in-app browser)
            if (std.mem.eql(u8, ui, "open-traj")) self.state.traj_dialog.show(layout.currentSource(self.scene));
            if (std.mem.eql(u8, ui, "picker")) self.state.picker.show("Background", "set bg ", self.scene.view.bg, .{ .x = 820, .y = 110 });
            if (std.mem.eql(u8, ui, "tabs")) _ = self.engine.run(.gui, "tab new; open tests/fixtures/5f2b.cif; tab 1"); // screenshots: two tabs
        }
        return self;
    }

    pub fn deinit(self: *App) void {
        self.chat.cancel();
        // a chat worker or an IPC connection may be blocked waiting for the main thread (a tool
        // call): serve them until they are done, then join the IPC threads
        if (self.ipc_server) |srv| srv.beginStop();
        while (self.chat.isBusy() or (self.ipc_server != null and self.ipc_server.?.connections.load(.acquire) > 0)) {
            _ = self.bridge.drain(self.toolHost());
            std.Thread.yield() catch {};
        }
        if (self.ipc_server) |srv| srv.stop();
        self.chat.deinit();
        self.plugins.deinit();
        self.surface_jobs.deinit();
        self.cartoon_jobs.deinit();
        self.cartoon_applied.deinit(self.gpa);
        if (self.terminal) |t| t.deinit();
        self.state.file_dialog.deinit(self.gpa);
        self.state.seq.scratch.deinit(self.gpa);
        self.bridge.deinit();
        self.empty_env.deinit();
        if (!self.headless) self.ui.deinit();
        self.storeActive();
        self.reapSessions();
        self.closed_sessions.deinit(self.gpa);
        for (self.sessions.items) |s| self.destroySession(s);
        self.sessions.deinit(self.gpa);
        self.surface_state.deinit(self.gpa);
        for (self.orphan_loads.items) |j| self.destroyLoad(j); // joins: a parse cannot be cancelled
        self.orphan_loads.deinit(self.gpa);
        self.lerp_buf.deinit(self.gpa);
        self.labels.deinit();
        self.post.deinit();
        self.renderer.deinit();
        self.engine.deinit();
        self.settings.deinit();
        theme_file.deinit(self.gpa);
        self.gpu.deinit();
        if (!self.headless) self.window.deinit();
        log.global = null;
        self.log.deinit();
        self.gpa.destroy(self);
    }

    /// Push persistent settings into the live state (startup and after changes).
    /// `--ask`: dump the chat transcript as text (one line per entry, prefixed by role).
    fn printChatTranscript(self: *App) void {
        self.chat.mutex.lockUncancelable(self.io);
        defer self.chat.mutex.unlock(self.io);
        for (self.chat.entries.items) |e| std.debug.print("[{s}] {s}\n", .{ @tagName(e.role), e.text.items });
    }

    /// Tool execution context for the bridge (chat worker and MCP connections).
    fn toolHost(self: *App) tools.Host {
        return .{ .engine = &self.engine, .scene = self.scene, .capture_ctx = self, .capture = captureForTools, .render_file = renderFileForTools, .framing = framingForTools, .tabs = tabsForTools, .source = .chat };
    }

    /// check_framing: the id buffer of the view as drawn now, with the matrices that placed it.
    fn framingForTools(ctx: ?*anyopaque, gpa: std.mem.Allocator) anyerror!tools.PickFrame {
        const self: *App = @ptrCast(@alignCast(ctx));
        const cam_shown = self.scene.camera;
        defer self.scene.camera = cam_shown;
        self.scene.camera = self.engine.logicalCamera();
        try self.syncRenderer();
        self.waitSurfaces();
        self.waitCartoons();
        // the window's framebuffer with the 3D view inside it; headless: the --size image
        const size = if (self.headless) self.resolveImageSize(0, 0) else [2]u32{ self.gpu.width, self.gpu.height };
        const rect: RenderRect = if (self.view_w > 0 and !self.headless)
            .{ .x = self.view_x, .y = self.view_y, .w = self.view_w, .h = self.view_h }
        else
            .{ .x = 0, .y = 0, .w = size[0], .h = size[1] };
        const cam = &self.scene.camera;
        const picked = try self.renderer.pickAll(gpa, cam, rect, size[0], size[1]);
        return .{
            .ids = picked.ids,
            .width = picked.width,
            .height = picked.height,
            .rect = .{ rect.x, rect.y, rect.w, rect.h },
            .view = cam.viewMatrix(),
            .proj = cam.projMatrix(@as(f32, @floatFromInt(@max(rect.w, 1))) / @as(f32, @floatFromInt(@max(rect.h, 1)))),
        };
    }

    fn renderFileForTools(ctx: ?*anyopaque, path: []const u8, w: u32, h: u32, transparent: bool, supersample: u32) anyerror!void {
        const self: *App = @ptrCast(@alignCast(ctx));
        var req: SaveRequest = .{ .width = w, .height = h, .transparent = transparent, .supersample = supersample };
        if (path.len > req.path_buf.len) return error.NameTooLong;
        @memcpy(req.path_buf[0..path.len], path);
        req.path_len = path.len;
        const cam_shown = self.scene.camera;
        defer self.scene.camera = cam_shown;
        self.scene.camera = self.engine.logicalCamera();
        try self.saveImage(req);
    }

    fn tabsForTools(ctx: ?*anyopaque, js: *std.json.Stringify) anyerror!void {
        const self: *App = @ptrCast(@alignCast(ctx));
        for (self.sessions.items, 0..) |s, i| {
            const info = s.info();
            try js.beginObject();
            try js.objectField("index");
            try js.write(i + 1);
            try js.objectField("name");
            try js.write(info.name);
            try js.objectField("models");
            try js.write(info.models);
            try js.objectField("active");
            try js.write(i == self.active);
            if (info.loading) |l| {
                try js.objectField("loading");
                try js.write(l);
            }
            try js.endObject();
        }
    }

    /// `zigmol mcp --headless`: serve the MCP tools in this process (no window; commands run
    /// synchronously on this thread, images come from the offscreen renderer).
    pub fn serveMcp(self: *App) !void {
        try mcp.serveWith(self.gpa, self.io, .{ .ctx = self, .call = mcpCallInProcess });
    }

    fn mcpCallInProcess(ctx: ?*anyopaque, gpa: std.mem.Allocator, tool: []const u8, args_json: []const u8) anyerror!ipc.Response {
        const self: *App = @ptrCast(@alignCast(ctx));
        self.flushSaves();
        var result = try tools.call(self.toolHost(), gpa, tool, args_json);
        defer result.deinit(gpa);
        self.flushSaves();
        return .{ .ok = !result.is_error, .text = try gpa.dupe(u8, result.json) };
    }

    fn captureForTools(ctx: ?*anyopaque, gpa: std.mem.Allocator, w: u32, h: u32) anyerror!png.Image {
        const self: *App = @ptrCast(@alignCast(ctx));
        const cam_shown = self.scene.camera;
        defer self.scene.camera = cam_shown;
        self.scene.camera = self.engine.logicalCamera();
        const img = try self.renderImage(w, h, false, 1);
        _ = gpa;
        return .{ .width = img.width, .height = img.height, .rgba = img.rgba };
    }

    /// After the theme (or its file) changed: ImGui's style, and the selection tint of every tab.
    fn themeChanged(self: *App, startup: bool) void {
        // at startup the ImGui context does not exist yet; Ui.init applies the palette itself
        if (!self.headless and !startup) self.ui.applyTheme();
        for (self.sessions.items) |s| s.scene.dirty.colors = true;
        self.pending_frames = @max(self.pending_frames, 2);
    }

    fn applySettings(self: *App, startup: bool) void {
        const st = &self.settings;
        if (startup or st.generation != self.settings_generation) {
            const theme_name = st.getKey("appearance.theme").?.choice;
            if (startup or !std.mem.eql(u8, theme_name, theme_file.currentName())) {
                var db: [std.fs.max_path_bytes]u8 = undefined;
                var err_buf: [512]u8 = @splat(0);
                const had_fonts = theme_file.current.fonts.uiPath().len > 0 or theme_file.current.fonts.monoPath().len > 0;
                theme_file.select(self.gpa, self.io, theme_name, theme_file.themesDir(&db, st.path), &err_buf) catch {
                    log.err("{s}", .{std.mem.sliceTo(&err_buf, 0)});
                };
                const has_fonts = theme_file.current.fonts.uiPath().len > 0 or theme_file.current.fonts.monoPath().len > 0;
                if (!startup and (had_fonts or has_fonts)) log.info("theme: font files take effect at the next start", .{});
                self.themeChanged(startup);
            }
            // render.background seeds the session background; `set bg` can still override it
            for (self.sessions.items) |s| self.applyViewSettings(&s.scene, startup);
            self.state.file_dialog.prefer_native = std.mem.eql(u8, st.getKey("files.dialog").?.choice, "native");
            const pal = st.getKey("render.palette").?.choice;
            schemes_mod.palette = if (std.mem.eql(u8, pal, "okabe-ito")) .okabe_ito else if (std.mem.eql(u8, pal, "tol")) .tol else .default;
            self.label_px = @floatFromInt(st.getKey("render.label_size").?.integer);
            if (!self.headless and !startup and self.window.isDecorated() != st.getBool("window.decorations")) self.window.setDecorated(st.getBool("window.decorations"));
            self.settings_generation = st.generation;
            if (!startup) self.chat.resetKey();
            self.pending_frames = @max(self.pending_frames, 2);
        }
    }

    /// Persistent render settings into one session's view (`set` can still override them).
    fn applyViewSettings(self: *App, scene: *Scene, force_bg: bool) void {
        const st = &self.settings;
        const bg = st.getColor("render.background");
        if (force_bg or !std.mem.eql(u8, &bg, &scene.view.bg)) scene.view.bg = bg;
        scene.view.quality = std.meta.stringToEnum(scene_mod.Quality, st.getKey("render.quality").?.choice) orelse .high;
        if (self.opts.figure_defaults and force_bg) {
            // headless figure runs: the publication look (commands in --cmd / --script still override it)
            scene.view.bg = .{ 255, 255, 255 };
            scene.view.outline = true;
            scene.view.ambient_occlusion = true;
            scene.view.shadows = true;
            scene.view.quality = .high;
        }
    }

    // ---------------------------------------------------------------- tabs (sessions)

    fn createSession(self: *App) !*Session {
        const s = try self.gpa.create(Session);
        s.* = .{ .scene = Scene.init(self.gpa) };
        s.scene.default_repr = self.opts.repr;
        self.applyViewSettings(&s.scene, true);
        return s;
    }

    fn destroySession(self: *App, s: *Session) void {
        // a thread still parsing keeps its job; it is reaped (and its result dropped) later
        for (s.loads.items) |j| {
            if (j.done.load(.acquire)) self.destroyLoad(j) else self.orphan_loads.append(self.gpa, j) catch self.destroyLoad(j);
        }
        s.loads.deinit(self.gpa);
        for (s.scene.models.items) |m| _ = self.surface_state.remove(@intFromPtr(m));
        s.releaseGpu(self.gpa);
        s.state.deinit(self.gpa);
        s.scene.deinit();
        if (s.title) |t| self.gpa.free(t);
        self.gpa.destroy(s);
    }

    /// Park the active session's GPU buffers back in its struct (before switching or exiting).
    fn storeActive(self: *App) void {
        const s = self.sessions.items[self.active];
        s.render_models = self.renderer.models;
        s.label_models = self.labels.models;
        s.free_labels = self.labels.free;
        s.labels_scale = self.labels_scale;
        self.renderer.models = .empty;
        self.labels.models = .empty;
        self.labels.free = .{};
    }

    /// Make `idx` the active session: check out its GPU buffers and point the engine at it.
    fn loadSession(self: *App, idx: usize) void {
        const s = self.sessions.items[idx];
        self.renderer.models = s.render_models;
        self.labels.models = s.label_models;
        self.labels.free = s.free_labels;
        self.labels_scale = s.labels_scale;
        s.render_models = .empty;
        s.label_models = .empty;
        s.free_labels = .{};
        self.active = idx;
        self.scene = &s.scene;
        self.engine.attach(&s.scene, &s.state);
        self.scene.dirty.measures = true;
        self.engine.needs_redraw = true;
        self.engine.models_changed = true;
        self.pending_frames = @max(self.pending_frames, 2);
    }

    fn switchSession(self: *App, idx: usize) void {
        if (idx == self.active) return;
        self.storeActive();
        self.loadSession(idx);
    }

    /// `tab` command (engine hook): new / select n / close [n]. Synchronous, so the rest of the
    /// command line runs in the chosen tab.
    fn tabHookRun(ctx: *anyopaque, arena: std.mem.Allocator, sub: []const u8, arg: []const u8) anyerror![]const u8 {
        const self: *App = @ptrCast(@alignCast(ctx));
        const n = self.sessions.items.len;
        if (std.mem.eql(u8, sub, "new")) {
            if (n >= max_tabs) return error.TooManyTabs;
            const s = try self.createSession();
            try self.sessions.append(self.gpa, s);
            self.switchSession(n);
            return std.fmt.allocPrint(arena, "tab {d}: new", .{n + 1});
        }
        if (std.mem.eql(u8, sub, "select")) {
            const idx = (std.fmt.parseInt(usize, arg, 10) catch 0);
            if (idx < 1 or idx > n) return error.NoSuchTab;
            self.switchSession(idx - 1);
            return std.fmt.allocPrint(arena, "tab {d}: {s}", .{ idx, self.sessions.items[idx - 1].info().name });
        }
        if (std.mem.eql(u8, sub, "close")) {
            const one_based = if (arg.len > 0) (std.fmt.parseInt(usize, arg, 10) catch 0) else self.active + 1;
            if (one_based < 1 or one_based > n) return error.NoSuchTab;
            const idx = one_based - 1;
            if (idx == self.active) {
                self.storeActive();
                const s = self.sessions.orderedRemove(idx);
                try self.closed_sessions.append(self.gpa, s);
                if (self.sessions.items.len == 0) try self.sessions.append(self.gpa, try self.createSession());
                self.loadSession(@min(idx, self.sessions.items.len - 1));
            } else {
                const s = self.sessions.orderedRemove(idx);
                try self.closed_sessions.append(self.gpa, s);
                if (idx < self.active) self.active -= 1;
            }
            self.pending_frames = @max(self.pending_frames, 2);
            return std.fmt.allocPrint(arena, "tab {d}: closed", .{idx + 1});
        }
        if (std.mem.eql(u8, sub, "rename")) { // arg = "<n> <name>", n = 0 for the current tab
            const sp = std.mem.indexOfScalar(u8, arg, ' ') orelse arg.len;
            const which = std.fmt.parseInt(usize, arg[0..sp], 10) catch 0;
            const name = std.mem.trim(u8, arg[@min(sp + 1, arg.len)..], " ");
            if (which > n) return error.NoSuchTab;
            const idx = if (which == 0) self.active else which - 1;
            const s = self.sessions.items[idx];
            if (s.title) |t| self.gpa.free(t);
            s.title = if (name.len > 0) try self.gpa.dupe(u8, name) else null;
            self.pending_frames = @max(self.pending_frames, 2);
            return std.fmt.allocPrint(arena, "tab {d}: {s}", .{ idx + 1, s.info().name });
        }
        return error.UnknownSubcommand;
    }

    /// Free the tabs closed during this frame (called once the frame no longer touches them).
    fn reapSessions(self: *App) void {
        for (self.closed_sessions.items) |s| self.destroySession(s);
        self.closed_sessions.clearRetainingCapacity();
    }

    /// Session owning the structure at `key` (pointer), with its model index.
    fn sessionOfStructure(self: *App, key: usize) ?struct { sess: *Session, idx: usize, model: usize } {
        for (self.sessions.items, 0..) |s, si| {
            for (s.scene.models.items, 0..) |m, mi| if (@intFromPtr(m) == key) return .{ .sess = s, .idx = si, .model = mi };
        }
        return null;
    }

    /// Headless entry: run `--cmd`, render the view at --size and write `--render`.
    fn destroyLoad(self: *App, j: *LoadJob) void {
        if (j.thread) |t| t.join();
        if (j.result) |r| {
            r.deinit();
            self.gpa.destroy(r);
        }
        if (j.bonds) |b| self.gpa.free(b);
        if (j.then) |th| self.gpa.free(th);
        self.gpa.free(j.path);
        self.gpa.destroy(j);
    }

    /// Start a thread for every `open` the engine queued (they belong to the active tab).
    fn startLoads(self: *App) void {
        const e = &self.engine;
        if (e.pending_opens.items.len == 0) return;
        const sess = self.sessions.items[self.active];
        for (e.pending_opens.items) |req| {
            const j = self.gpa.create(LoadJob) catch continue;
            j.* = .{ .path = self.gpa.dupe(u8, req.path()) catch {
                self.gpa.destroy(j);
                continue;
            } };
            if (req.then().len > 0) j.then = self.gpa.dupe(u8, req.then()) catch null;
            sess.loads.append(self.gpa, j) catch {
                self.gpa.free(j.path);
                self.gpa.destroy(j);
                continue;
            };
            j.thread = std.Thread.spawn(.{}, LoadJob.run, .{ j, self.gpa, self.io, e.cache_dir }) catch |err| {
                log.err("cannot open '{s}': {s}", .{ j.path, @errorName(err) });
                _ = sess.loads.pop();
                self.gpa.free(j.path);
                self.gpa.destroy(j);
                continue;
            };
        }
        e.pending_opens.clearRetainingCapacity();
    }

    /// Add the structures whose threads finished (the same steps `open` takes synchronously).
    fn collectLoads(self: *App) void {
        var any_pending = false;
        for (self.sessions.items, 0..) |sess, si| {
            var i: usize = 0;
            while (i < sess.loads.items.len) {
                const j = sess.loads.items[i];
                const done = j.done.load(.acquire);
                if (!done and (!j.ready.load(.acquire) or j.shown != null)) {
                    any_pending = true;
                    i += 1;
                    continue;
                }
                if (done) {
                    _ = sess.loads.orderedRemove(i);
                    if (j.thread) |t| t.join();
                    j.thread = null;
                } else i += 1; // ready: show it now, the bonds follow when `done`
                if (j.shown) |st| {
                    // phase 2 of a deferred load: the bonds arrive for a structure already on screen
                    j.shown = null;
                    if (j.bonds) |b| {
                        j.bonds = null;
                        defer self.gpa.free(b);
                        const scene = if (si == self.active) self.scene else &sess.scene;
                        for (scene.models.items, 0..) |m, mi| if (m == st and m.atomCount() == j.deferred_atoms) {
                            st.bonds = st.allocator().dupe(structure.Bond, b) catch &.{};
                            scene.dirty.geometry = true;
                            if (si == self.active) {
                                self.engine.s.last_timing.bonds_ms = j.timing.bonds_ms;
                                self.engine.needs_redraw = true;
                            }
                            log.info("#{d} {s}: {d} bonds (inferred in the background, {d:.0} ms)", .{ mi + 1, st.name, st.bonds.len, j.timing.bonds_ms });
                            break;
                        };
                    }
                    self.destroyLoad(j);
                    continue;
                }
                if (j.result) |st| {
                    j.result = null;
                    if (!done) {
                        j.shown = st;
                        j.deferred_atoms = st.atomCount();
                    }
                    const active = si == self.active;
                    const scene = if (active) self.scene else &sess.scene;
                    const cam_shown = if (active) self.engine.beginCameraChange() else scene.camera;
                    const index = scene.addModel(st) catch |err| {
                        log.err("cannot add model: {s}", .{@errorName(err)});
                        st.deinit();
                        self.gpa.destroy(st);
                        self.destroyLoad(j);
                        continue;
                    };
                    if (done) log.info("open {s}: read {d:.0} ms, parse {d:.0} ms, bonds {d:.0} ms", .{ j.path, j.timing.read_ms, j.timing.parse_ms, j.timing.bonds_ms }) else log.info("open {s}: read {d:.0} ms, parse {d:.0} ms; bonds are being inferred in the background", .{ j.path, j.timing.read_ms, j.timing.parse_ms });
                    log.info("#{d} {s}: {d} atoms, {d} residues, {d} chains, {d} bonds, {d} frame(s)", .{ index + 1, st.name, st.atomCount(), st.residues.len, st.chains.len, st.bonds.len, st.frameCount() });
                    if (active) {
                        const e = &self.engine;
                        e.s.last_timing = j.timing;
                        if (std.fs.path.dirname(st.source)) |dir| {
                            if (e.last_opened_dir) |d| self.gpa.free(d);
                            e.last_opened_dir = self.gpa.dupe(u8, dir) catch null;
                        }
                        const startup = e.settings.getKey("startup.preset").?.integer;
                        if (startup > 1 and startup <= 4 and self.scene.models.items.len == 1) {
                            var pb: [16]u8 = undefined;
                            _ = e.execute(.gui, std.fmt.bufPrint(&pb, "preset {d}", .{startup}) catch "preset 1") catch {};
                        }
                        e.clearHistory();
                        e.models_changed = true;
                        e.needs_redraw = true;
                        e.endCameraChange(cam_shown);
                        if (j.then) |th| {
                            j.then = null;
                            defer self.gpa.free(th);
                            _ = e.run(.gui, th);
                        }
                    } else {
                        sess.scene.dirty.models = true;
                        if (j.then) |th| log.warn("'{s}' not run: the tab of {s} is not active", .{ th, st.name });
                    }
                } else {
                    log.err("cannot open '{s}': {s}", .{ j.path, @errorName(j.err orelse error.Unknown) });
                }
                if (done) self.destroyLoad(j); // else the job lives on until its bonds arrive
            }
        }
        var k: usize = 0;
        while (k < self.orphan_loads.items.len) {
            const j = self.orphan_loads.items[k];
            if (!j.done.load(.acquire)) {
                any_pending = true;
                k += 1;
                continue;
            }
            _ = self.orphan_loads.orderedRemove(k);
            self.destroyLoad(j);
        }
        if (any_pending) self.pending_frames = @max(self.pending_frames, 1);
    }

    /// `--bench-frames N`: give every model N frames (a slow breathing motion around the file's
    /// coordinates) and start 60 fps playback, so `--bench` measures trajectory playback.
    fn synthesizeFrames(self: *App, n: u32) !void {
        for (self.scene.models.items) |m| {
            m.detachTrajectory();
            const a = m.allocator();
            const base = m.frames[0];
            const frames = try a.alloc([]f32, n);
            frames[0] = base;
            for (1..n) |k| {
                const f = try a.alloc(f32, base.len);
                const phase: f32 = 2 * std.math.pi * @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(n));
                for (f, base, 0..) |*o, v, i| o.* = v + 0.5 * @sin(phase + @as(f32, @floatFromInt(i % 97)) * 0.1);
                frames[k] = f;
            }
            m.frames = frames;
            m.current_frame = 0;
        }
        _ = self.engine.run(.cmd, "play fps 60");
        log.info("bench: {d} synthetic frames per model, playing", .{n});
    }

    /// Write every image requested by `save` / `movie` commands (movie frames switch the
    /// trajectory frame first and restore it afterwards), then encode a pending movie.
    /// Engine hook: `save` / `movie` render as soon as their statement ran, so later commands
    /// in the same line (the next shot's colors, a caption) do not leak into them.
    fn flushHookRun(ctx: *anyopaque) void {
        const self: *App = @ptrCast(@alignCast(ctx));
        self.flushSaves();
    }

    fn flushSaves(self: *App) void {
        if (self.engine.pending_saves.items.len == 0 and self.engine.pending_movies.items.len == 0) return;
        const restore = self.engine.currentFrame();
        // files show where the camera is going, not the frame of a transition in flight
        const cam_shown = self.scene.camera;
        defer self.scene.camera = cam_shown;
        self.scene.camera = self.engine.logicalCamera();
        const cam_restore = self.scene.camera;
        var switched = false;
        var cam_switched = false;
        // one encoder per queued gif / apng movie, created with its first frame
        var encs: [8]?MovieEncoder = @splat(null);
        defer for (&encs) |*e| if (e.*) |*w| w.deinit();
        const total = self.engine.pending_saves.items.len;
        for (self.engine.pending_saves.items, 0..) |req, done| {
            if (total > 1) mcp.progress(done, total);
            if (req.frame) |f| {
                self.engine.setFrame(f);
                self.syncRenderer() catch |err| log.err("movie: {s}", .{@errorName(err)});
                self.waitSurfaces();
                switched = true;
            }
            if (req.camera) |c| {
                self.scene.camera = c;
                cam_switched = true;
            }
            if (req.movie) |mi| {
                if (mi >= encs.len or mi >= self.engine.pending_movies.items.len) continue;
                const mr = self.engine.pending_movies.items[mi];
                self.encodeFrame(mr, req, &encs[mi]) catch |err| log.err("movie {s}: {s}", .{ mr.out(), @errorName(err) });
            } else {
                self.saveImage(req) catch |err| log.err("save {s}: {s}", .{ req.path(), @errorName(err) });
            }
        }
        self.engine.pending_saves.clearRetainingCapacity();
        if (switched) {
            self.engine.setFrame(restore);
            self.syncRenderer() catch {};
        }
        if (cam_switched) {
            self.scene.camera = cam_restore;
            self.pending_frames = @max(self.pending_frames, 1);
        }
        for (self.engine.pending_movies.items, 0..) |mr, mi| {
            if (mi < encs.len and encs[mi] != null) {
                self.finishMovie(mr, &encs[mi].?) catch |err| log.err("movie {s}: {s}", .{ mr.out(), @errorName(err) });
            } else if (mr.format == .mp4) {
                self.encodeMovie(mr) catch |err| log.err("movie {s}: {s} (is ffmpeg installed? the frames are in {s})", .{ mr.out(), @errorName(err), mr.dir() });
            } else {
                log.err("movie {s}: no frames were rendered (more than 8 movies in one line?)", .{mr.out()});
            }
        }
        self.engine.pending_movies.clearRetainingCapacity();
    }

    /// Animated images are built in this process: GIF (256 colors per frame) or APNG (lossless).
    const MovieEncoder = union(enum) {
        gif: gif_mod.Writer,
        apng: apng_mod.Writer,

        fn addFrame(self: *MovieEncoder, rgba: []const u8) !void {
            switch (self.*) {
                inline else => |*w| try w.addFrame(rgba),
            }
        }
        fn finish(self: *MovieEncoder) ![]u8 {
            return switch (self.*) {
                inline else => |*w| w.finish(),
            };
        }
        fn deinit(self: *MovieEncoder) void {
            switch (self.*) {
                inline else => |*w| w.deinit(),
            }
        }
    };

    fn encodeFrame(self: *App, mr: engine_mod.MovieRequest, req: SaveRequest, enc: *?MovieEncoder) !void {
        const size = self.resolveImageSize(req.width, req.height);
        var img = try self.renderImage(size[0], size[1], false, @max(req.supersample, 1));
        defer img.deinit(self.gpa);
        if (enc.* == null) enc.* = switch (mr.format) {
            .gif => .{ .gif = try gif_mod.Writer.init(self.gpa, img.width, img.height, mr.fps) },
            else => .{ .apng = try apng_mod.Writer.init(self.gpa, img.width, img.height, mr.fps) },
        };
        try enc.*.?.addFrame(img.rgba);
    }

    fn finishMovie(self: *App, mr: engine_mod.MovieRequest, enc: *MovieEncoder) !void {
        const bytes = try enc.finish();
        defer self.gpa.free(bytes);
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = mr.out(), .data = bytes });
        log.info("movie: wrote {s} ({d} frames, {d} fps, {d} KB)", .{ mr.out(), mr.count, mr.fps, bytes.len / 1024 });
        self.engine.note(std.fmt.bufPrint(&req_note_buf, "wrote {s} ({d} frames)", .{ mr.out(), mr.count }) catch "movie written");
    }

    /// Image size from a request: 0 means "the view's size" (or its aspect for the other side).
    fn resolveImageSize(self: *const App, w_in: u32, h_in: u32) [2]u32 {
        var w = w_in;
        var h = h_in;
        const vw: u32 = if (self.view_w > 0) self.view_w else self.opts.width;
        const vh: u32 = if (self.view_h > 0) self.view_h else self.opts.height;
        if (w == 0 and h == 0) {
            w = vw;
            h = vh;
        } else if (w == 0) {
            w = @max(1, @as(u32, @intFromFloat(@as(f32, @floatFromInt(h)) * @as(f32, @floatFromInt(vw)) / @as(f32, @floatFromInt(vh)))));
        } else if (h == 0) {
            h = @max(1, @as(u32, @intFromFloat(@as(f32, @floatFromInt(w)) * @as(f32, @floatFromInt(vh)) / @as(f32, @floatFromInt(vw)))));
        }
        return .{ w, h };
    }

    /// `movie x.mp4`: ffmpeg over the numbered frames (H.264, yuv420p so every player opens it).
    fn encodeMovie(self: *App, mr: @import("cmd/engine.zig").MovieRequest) !void {
        var fps_buf: [16]u8 = undefined;
        var pat_buf: [600]u8 = undefined;
        const fps = try std.fmt.bufPrint(&fps_buf, "{d}", .{mr.fps});
        const pattern = try std.fmt.bufPrint(&pat_buf, "{s}/frame_%04d.png", .{mr.dir()});
        const argv = [_][]const u8{ "ffmpeg", "-y", "-loglevel", "error", "-framerate", fps, "-i", pattern, "-c:v", "libx264", "-pix_fmt", "yuv420p", "-vf", "pad=ceil(iw/2)*2:ceil(ih/2)*2", mr.out() };
        const res = try std.process.run(self.gpa, self.io, .{ .argv = &argv, .stdout_limit = .limited(1 << 16), .stderr_limit = .limited(1 << 16) });
        defer self.gpa.free(res.stdout);
        defer self.gpa.free(res.stderr);
        if (!res.term.success()) {
            log.err("ffmpeg: {s}", .{std.mem.trim(u8, res.stderr, " \n")});
            return error.FfmpegFailed;
        }
        log.info("movie: wrote {s} ({d} frames, {d} fps)", .{ mr.out(), mr.count, mr.fps });
    }

    pub fn runHeadless(self: *App) !void {
        self.flushSaves();
        if (self.opts.render) |path| {
            // figures: supersample x2 unless the size is already large
            const ss: u32 = if (self.opts.width * self.opts.height <= 2048 * 2048) 2 else 1;
            var req: SaveRequest = .{ .width = self.opts.width, .height = self.opts.height, .supersample = ss };
            @memcpy(req.path_buf[0..path.len], path);
            req.path_len = path.len;
            try self.saveImage(req);
        }
        if (self.failed_commands > 0) return error.CommandFailed;
    }

    /// Run a startup command line statement by statement so `--json` can report each one
    /// and a failure is counted without stopping the rest (the exit status reports it).
    fn runStartupLine(self: *App, line: []const u8) void {
        if (!self.opts.json) {
            const o = self.engine.run(.cmd, line);
            if (!o.ok) self.failed_commands += 1;
            return;
        }
        var it = Engine.StatementIterator{ .line = line };
        while (it.next()) |st| {
            const text = std.mem.trim(u8, st.text, " \t\r\n");
            if (text.len == 0) continue;
            if (self.opts.strict and self.failed_commands > 0) return;
            const o = self.engine.run(.cmd, text);
            if (!o.ok) self.failed_commands += 1;
            self.printJsonOutcome(text, o);
        }
    }

    fn printJsonOutcome(self: *App, text: []const u8, o: engine_mod.Outcome) void {
        var buf: [4096]u8 = undefined;
        var w = std.Io.File.stdout().writer(self.io, &buf);
        var js: std.json.Stringify = .{ .writer = &w.interface };
        js.beginObject() catch return;
        js.objectField("command") catch return;
        js.write(text) catch return;
        js.objectField("ok") catch return;
        js.write(o.ok) catch return;
        js.objectField("count") catch return;
        js.write(o.count) catch return;
        js.objectField("message") catch return;
        js.write(o.message) catch return;
        js.endObject() catch return;
        w.interface.writeByte('\n') catch return;
        w.interface.flush() catch return;
    }

    /// `--script`: one statement per line, `#` comments; `-` reads standard input.
    fn runScriptFile(self: *App, path: []const u8) !void {
        const text = if (std.mem.eql(u8, path, "-")) blk: {
            var rbuf: [64 * 1024]u8 = undefined;
            var reader = std.Io.File.stdin().readerStreaming(self.io, &rbuf);
            break :blk try reader.interface.allocRemaining(self.gpa, .limited(64 << 20));
        } else try std.Io.Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(64 << 20));
        defer self.gpa.free(text);
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = Engine.stripComment(raw);
            if (line.len == 0) continue;
            if (self.opts.strict and self.failed_commands > 0) return;
            self.runStartupLine(line);
        }
    }

    /// Render the scene offscreen and write it (png/ppm) per the request.
    pub fn saveImage(self: *App, req: SaveRequest) !void {
        const size = self.resolveImageSize(req.width, req.height);
        const w = size[0];
        const h = size[1];
        var img = try self.renderImage(w, h, req.transparent, @max(req.supersample, 1));
        defer img.deinit(self.gpa);
        const path = req.path();
        if (std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".ppm")) {
            try writePpm(self.io, self.gpa, path, img);
        } else {
            try png.writeFile(self.io, self.gpa, path, .{ .width = img.width, .height = img.height, .rgba = img.rgba });
        }
        log.info("saved {s} ({d}x{d}{s}{s})", .{ path, img.width, img.height, if (req.transparent) ", transparent" else "", if (req.supersample > 1) ", supersampled" else "" });
        self.engine.note(std.fmt.bufPrint(&req_note_buf, "saved {s} ({d}x{d})", .{ path, img.width, img.height }) catch "saved");
    }

    var req_note_buf: [600]u8 = undefined;

    /// Offscreen render of the current view at `w`×`h` (times `ss` supersampling),
    /// tiled so any size works within the GPU's texture limits.
    pub fn renderImage(self: *App, w: u32, h: u32, transparent: bool, ss: u32) !gpu_mod.Image {
        // labels are built in pixels: a supersampled image needs them ss times larger (the
        // next syncRenderer rebuilds them for the window again)
        self.scale_mul = @floatFromInt(@max(ss, 1));
        defer self.scale_mul = 1;
        try self.syncRenderer();
        self.waitSurfaces();
        self.waitCartoons();
        const rw = w * ss;
        const rh = h * ss;
        const tile: u32 = 4096;
        const full = try self.gpa.alloc(u8, @as(usize, rw) * @as(usize, rh) * 4);
        errdefer self.gpa.free(full);
        const bg = self.scene.view.bg;
        const bgf = [4]f32{ toLinear(bg[0]), toLinear(bg[1]), toLinear(bg[2]), if (transparent) 0 else 1 };
        const cam = &self.scene.camera;
        const proj_full = cam.projMatrix(@as(f32, @floatFromInt(rw)) / @as(f32, @floatFromInt(rh)));
        self.applyLighting();
        var ty: u32 = 0;
        while (ty < rh) : (ty += tile) {
            var tx: u32 = 0;
            while (tx < rw) : (tx += tile) {
                const tw = @min(tile, rw - tx);
                const th = @min(tile, rh - ty);
                // sub-frustum of this tile: map its NDC rectangle onto [-1, 1]
                const x0 = -1.0 + 2.0 * @as(f32, @floatFromInt(tx)) / @as(f32, @floatFromInt(rw));
                const x1 = -1.0 + 2.0 * @as(f32, @floatFromInt(tx + tw)) / @as(f32, @floatFromInt(rw));
                const y1 = 1.0 - 2.0 * @as(f32, @floatFromInt(ty)) / @as(f32, @floatFromInt(rh));
                const y0 = 1.0 - 2.0 * @as(f32, @floatFromInt(ty + th)) / @as(f32, @floatFromInt(rh));
                const sx = 2.0 / (x1 - x0);
                const sy = 2.0 / (y1 - y0);
                var m = math.identity;
                m[0] = sx;
                m[5] = sy;
                m[12] = -(x0 + x1) / 2 * sx;
                m[13] = -(y0 + y1) / 2 * sy;
                const proj = math.mul(m, proj_full);
                try self.post.ensure(tw, th);
                const fr = (try self.gpu.beginCaptureFrameSized(tw, th, post_mod.color_format)) orelse return error.SurfaceTexture;
                const shadow = self.drawShadowMap(fr.encoder);
                const geo = self.post.beginGeometryPass(fr.encoder, bgf);
                self.renderer.drawProj(geo, cam, .{ .x = 0, .y = 0, .w = tw, .h = th }, proj);
                self.gpu.endPass(geo);
                var params = self.postParams(.{ .x = 0, .y = 0, .w = tw, .h = th }, bgf);
                params.proj = proj;
                params.shadow = shadow;
                self.post.process(fr.encoder, params);
                // the HUD (legend, scale bar) is drawn when the image is one tile (up to 4096 px a side)
                const one_tile = rw <= tile and rh <= tile;
                const hud = if (one_tile) self.hudFor(rh, @as(f32, @floatFromInt(ss))) else Labels.Hud{};
                if (self.labels.anyLabels() or self.renderer.anyTransparent() or hud.legend != null or hud.px_per_angstrom > 0) {
                    const overlay = self.post.beginOverlayPass(fr.encoder);
                    self.renderer.drawTransparent(overlay, .{ .x = 0, .y = 0, .w = tw, .h = th });
                    if (self.labels.anyLabels()) self.labels.draw(overlay, cam, proj, tw, th, .{ bgf[0], bgf[1], bgf[2] });
                    if (one_tile) self.labels.drawHud(overlay, tw, th, .{ bgf[0], bgf[1], bgf[2] }, @as(f32, @floatFromInt(ss)) * @max(1.0, @as(f32, @floatFromInt(h)) / 800.0), hud);
                    self.gpu.endPass(overlay);
                }
                self.post.present(fr.encoder, fr.view, false, .{ .x = 0, .y = 0, .w = tw, .h = th }, .{ bgf[0], bgf[1], bgf[2], bgf[3] });
                self.gpu.endFrame(fr);
                var part = try self.gpu.readCapture(self.gpa, fr);
                defer part.deinit(self.gpa);
                const tw_us: usize = tw;
                const rw_us: usize = rw;
                for (0..th) |row| {
                    const src = part.rgba[row * tw_us * 4 ..][0 .. tw_us * 4];
                    const dst = full[((@as(usize, ty) + row) * rw_us + tx) * 4 ..][0 .. tw_us * 4];
                    @memcpy(dst, src);
                }
            }
        }
        if (ss == 1) return .{ .width = rw, .height = rh, .rgba = full };
        // box downsample
        defer self.gpa.free(full);
        const out = try self.gpa.alloc(u8, @as(usize, w) * @as(usize, h) * 4);
        const n: u32 = ss * ss;
        const rw_us: usize = rw;
        for (0..h) |y| for (0..w) |x| for (0..4) |ch| {
            var sum: u32 = 0;
            for (0..ss) |dy| for (0..ss) |dx| {
                sum += full[((y * ss + dy) * rw_us + (x * ss + dx)) * 4 + ch];
            };
            out[(y * @as(usize, w) + x) * 4 + ch] = @intCast((sum + n / 2) / n);
        };
        return .{ .width = w, .height = h, .rgba = out };
    }

    fn uiScale(self: *App) f32 {
        return self.window.contentScale() * @as(f32, @floatCast(self.settings.getFloat("appearance.ui_scale")));
    }

    /// Event-driven loop: a frame is rendered only after input/resize/expose
    /// (plus one settle frame for ImGui hover state) or on a 1 s heartbeat that
    /// refreshes the status HUD and polls setting.json. `--frames N` and `--bench` render continuously.
    pub fn run(self: *App) !void {
        defer if (self.opts.frames != 0 or self.opts.bench) self.printMetrics();
        const continuous = self.opts.frames != 0 or self.opts.bench;
        var last_heartbeat = Window.time();
        while (!self.window.shouldClose()) {
            if (self.pending_frames > 0 or continuous) {
                Window.pollEvents();
            } else {
                Window.waitEvents(if (self.chat.isBusy()) 0.1 else 1.0);
            }
            if (self.window.dirty) {
                self.window.dirty = false;
                self.pending_frames = @max(self.pending_frames, 2);
            }
            const now = Window.time();
            if (now - last_heartbeat >= 1.0) {
                last_heartbeat = now;
                self.pending_frames = @max(self.pending_frames, 1);
                if (self.settings.poll()) self.applySettings(false);
                // a custom theme file edited on disk shows up as it is saved; new files join the list
                if (theme_file.poll(self.gpa, self.io)) self.themeChanged(false);
                var tb: [std.fs.max_path_bytes]u8 = undefined;
                theme_file.scan(self.io, theme_file.themesDir(&tb, self.settings.path));
            }
            self.chat.poll();
            if (self.terminal) |t| if (t.poll() catch false) {
                self.pending_frames = @max(self.pending_frames, 2);
            };
            if (!self.plugins.idle() or self.surface_jobs.pending() or self.cartoon_jobs.pending()) self.pending_frames = @max(self.pending_frames, 1);
            if (self.bridge.pending()) {
                _ = self.bridge.drain(self.toolHost());
                self.pending_frames = @max(self.pending_frames, 2);
            }
            if (self.chat.isBusy()) self.pending_frames = @max(self.pending_frames, 1);
            if (self.opts.ask != null and !self.chat.isBusy() and self.chat.turns > 0 and self.chat.worker == null) {
                // one more frame (with the screenshot, if requested) so the transcript is visible, then exit
                if (self.opts.screenshot != null and !self.ask_shot) {
                    self.ask_shot = true;
                    self.gpu.capture_next = true;
                    try self.frame();
                    continue;
                }
                self.printChatTranscript();
                break;
            }
            if (self.engine.quit_requested) self.window.requestClose();
            if (self.pending_frames == 0 and !continuous) continue;
            if (self.opts.screenshot != null and self.frame_count + 1 == self.screenshotFrame()) self.gpu.capture_next = true;
            if (self.opts.bench) self.scene.camera.orbit(6, 2); // keep the GPU busy with a rotating view
            try self.frame();
            const limit: u64 = if (self.opts.frames != 0) self.opts.frames else if (self.opts.bench) 300 else 0;
            if (limit != 0 and self.frame_count >= limit) break;
        }
    }

    /// Framebuffer-size callback: draw a frame at the new size right away (Windows resizes and
    /// moves in a modal loop, see Window.resize_hook). Not while a frame is already running
    /// (a resize the frame itself asked for) and not before the first frame.
    fn resizeHookRun(ctx: *anyopaque) void {
        const self: *App = @ptrCast(@alignCast(ctx));
        if (self.in_frame or self.frame_count == 0 or self.headless) return;
        const fb = self.window.framebufferSize();
        if (fb[0] == 0 or fb[1] == 0) return;
        self.frame() catch |e| log.err("frame during resize: {s}", .{@errorName(e)});
    }

    /// Upload scene changes to the renderer.
    fn syncRenderer(self: *App) !void {
        const d = &self.scene.dirty;
        const v = self.scene.view;
        if (d.models or d.geometry or d.coords) self.scene_bounds = null;
        const base: @import("render/cartoon.zig").Options = .{};
        self.renderer.cartoon_opts = .{
            .xsection = v.cartoon_xsection,
            .helix_width = base.helix_width * v.cartoon_width,
            .strand_width = base.strand_width * v.cartoon_width,
            .arrow_width = base.arrow_width * v.cartoon_width,
            .thickness = base.thickness * v.cartoon_thickness,
            .pipe_radius = base.pipe_radius * v.cartoon_pipe,
            .trace = v.cartoon_trace,
        };
        const gaps_dirty = d.models or d.geometry or d.colors or d.coords;
        if (d.models or d.geometry) {
            while (self.renderer.models.items.len > self.scene.models.items.len) self.renderer.removeModel(self.renderer.models.items.len - 1);
            const t0 = Window.time();
            for (self.scene.models.items, 0..) |m, i| {
                try self.renderer.uploadModel(i, m);
                // large structures: the cartoon (seconds on the biggest files) comes from a worker
                if (self.renderer.cartoonDeferred(i) and !self.cartoon_jobs.inflight(@intFromPtr(m))) {
                    const opts = cartoon_mod.Options.fromView(self.scene.view, m.residues.len);
                    self.cartoon_jobs.submit(@intFromPtr(m), m.current_frame, m, m.coords(), opts) catch |e| log.err("cartoon job: {s}", .{@errorName(e)});
                }
            }
            self.upload_ms = (Window.time() - t0) * 1000;
            d.models = false;
            d.geometry = false;
            d.colors = true;
            d.coords = false;
            d.labels = true;
            try self.requestSurfaces();
        }
        self.collectSurfaces();
        if (d.colors) {
            for (self.scene.models.items, 0..) |m, i| {
                const cols = try self.scene.displayColors(self.gpa, i, .atom);
                defer self.gpa.free(cols);
                const cartoon_cols: ?[][4]u8 = if (m.cartoon_color != null) try self.scene.displayColors(self.gpa, i, .cartoon) else null;
                defer if (cartoon_cols) |cc| self.gpa.free(cc);
                const surface_cols: ?[][4]u8 = if (m.surface_color != null) try self.scene.displayColors(self.gpa, i, .surface) else null;
                defer if (surface_cols) |sc| self.gpa.free(sc);
                self.renderer.updateColors(i, cols, cartoon_cols, surface_cols);
                try self.renderer.updateEffects(i, m);
                try self.renderer.updateSelectionLines(i, m); // selection changes arrive as color changes
            }
            d.colors = false;
        }
        self.collectCartoons();
        if (d.coords) {
            const frac = self.engine.playbackFraction();
            const playing = self.engine.s.playback.playing;
            for (self.scene.models.items, 0..) |m, i| {
                var coords: []const f32 = m.coords();
                if (frac > 0 and m.frameCount() > 1) {
                    // interpolated playback: blend toward the next frame in a scratch buffer
                    const a = m.frameCoords(m.current_frame);
                    const b = m.frameCoords((m.current_frame + 1) % m.frameCount());
                    try self.lerp_buf.resize(self.gpa, a.len);
                    for (self.lerp_buf.items, a, b) |*o, x, y| o.* = x + (y - x) * frac;
                    coords = self.lerp_buf.items;
                }
                // playing: positions now, the cartoon from a worker a frame or two later
                try self.renderer.updateCoords(i, m, coords, !playing);
                if (playing and self.cartoon_jobs.inflightCount(@intFromPtr(m)) < self.cartoon_parallel and hasCartoon(m)) {
                    var opts = cartoon_mod.Options.fromView(self.scene.view, m.residues.len);
                    const n = m.residues.len;
                    // playback quality: coarser than the still image so a build fits in a frame
                    const samples: u32 = if (n > 5000) 3 else if (n > 1500) 4 else if (n > 500) 6 else 8;
                    const ring: u32 = if (n > 5000) 8 else if (n > 1500) 10 else if (n > 500) 12 else 16;
                    opts.samples = @min(opts.samples, samples);
                    opts.ring = @min(opts.ring, ring);
                    // the interpolated positions, so the cartoon moves between frames like the atoms
                    self.cartoon_jobs.submit(@intFromPtr(m), m.current_frame, m, coords, opts) catch |e| log.err("cartoon job: {s}", .{@errorName(e)});
                }
            }
            d.coords = false;
            // surfaces follow the frame once playback is over (rebuilding every frame would never catch up)
            if (!self.engine.s.playback.playing) try self.requestSurfaces();
        }
        if (gaps_dirty) try self.syncGaps();
        if (self.labels.style.px_height != self.label_px) {
            // render.label_size changed: every tab's labels are rebuilt at the new size
            self.labels.style.px_height = self.label_px;
            for (self.sessions.items) |se| se.scene.dirty.labels = true;
            d.labels = true;
        }
        if (d.labels or self.labels_scale != self.currentScale()) {
            while (self.labels.models.items.len > self.scene.models.items.len) self.labels.removeModel(self.labels.models.items.len - 1);
            self.labels_scale = self.currentScale();
            for (self.scene.models.items, 0..) |m, i| try self.labels.rebuild(i, m, self.labels_scale);
            d.labels = false;
        }
        if (self.plugins.geometry_dirty) {
            self.plugins.geometry_dirty = false;
            var mesh: overlay_mod.Mesh = .{};
            defer mesh.deinit(self.gpa);
            const Ctx = struct { gpa: std.mem.Allocator, mesh: *overlay_mod.Mesh };
            self.plugins.eachGeometry(Ctx{ .gpa = self.gpa, .mesh = &mesh }, struct {
                fn f(ctx: Ctx, g: @import("plugin/host.zig").GeometryBatch) void {
                    overlay_mod.addBatch(ctx.gpa, ctx.mesh, @fromBackingInt(@intCast(@backingInt(g.kind))), g.data, g.color) catch {};
                }
            }.f);
            self.renderer.setExtra(0, mesh.vertices.items, mesh.indices.items);
        }
        if (d.measures or (self.scene.measures.items.len > 0 and self.labels_scale != self.currentScale())) {
            d.measures = false;
            try self.syncMeasures();
        }
    }

    /// Window controls of the undecorated window (menu bar buttons, title drag, edge resize).
    fn applyWindowControls(self: *App, ctx: *const layout.Context) void {
        switch (ctx.window_cmd) {
            .none => {},
            .iconify => self.window.iconify(),
            .maximize => self.window.toggleMaximize(),
            .close => self.window.requestClose(),
        }
        if (ctx.window_cmd != .none) self.window_state_checked_at = 0;
        if (ctx.window_drag == null and !ctx.window_drag_start) self.drag_anchor = null;
        if (ctx.window_resize == null and ctx.window_resize_start == null) self.resize_anchor = null;
        if (ctx.window_drag == null and ctx.window_resize == null and ctx.window_drag_start == false and ctx.window_resize_start == null) return;
        const ws = self.window.size();
        if (ctx.window_drag_start) {
            // dragging the header of a maximized window restores it and moves it (as other apps do);
            // Wayland compositors do that themselves inside xdg_toplevel.move
            if (self.window_maximized and !Window.isWayland()) {
                self.window.restore();
                self.window_maximized = false;
                self.window_state_checked_at = 0;
            }
            if (self.window.beginNativeMove()) {
                self.state.title_drag = false; // the compositor / OS owns the drag from here
                return;
            }
            self.drag_anchor = .{ .cursor = self.window.cursorScreenPos(), .pos = self.window.pos() };
        }
        if (ctx.window_resize_start) |edges| {
            if (self.window.beginNativeResize(edges)) {
                self.state.resize_edges = 0;
                return;
            }
            self.resize_anchor = .{ .cursor = self.window.cursorScreenPos(), .pos = self.window.pos(), .size = ws };
        }
        if (ctx.window_drag != null) if (self.drag_anchor) |a| {
            const cur = self.window.cursorScreenPos();
            self.window.setPos(a.pos[0] + @as(i32, @intFromFloat(cur[0] - a.cursor[0])), a.pos[1] + @as(i32, @intFromFloat(cur[1] - a.cursor[1])));
        };
        if (ctx.window_resize) |r| if (self.resize_anchor) |a| {
            const cur = self.window.cursorScreenPos();
            const dx: i32 = @intFromFloat(cur[0] - a.cursor[0]);
            const dy: i32 = @intFromFloat(cur[1] - a.cursor[1]);
            var nw = a.size[0];
            var nh = a.size[1];
            var nx = a.pos[0];
            var ny = a.pos[1];
            if (r.edges & 2 != 0) nw += dx;
            if (r.edges & 8 != 0) nh += dy;
            if (r.edges & 1 != 0) {
                nw -= dx;
                nx += dx;
            }
            if (r.edges & 4 != 0) {
                nh -= dy;
                ny += dy;
            }
            // the minimum size must not drift the anchored edge
            if (nw < 320) {
                if (r.edges & 1 != 0) nx -= 320 - nw;
                nw = 320;
            }
            if (nh < 240) {
                if (r.edges & 4 != 0) ny -= 240 - nh;
                nh = 240;
            }
            const p = self.window.pos();
            if (nw != ws[0] or nh != ws[1]) self.window.setSize(nw, nh);
            if (nx != p[0] or ny != p[1]) self.window.setPos(nx, ny);
            self.pending_frames = @max(self.pending_frames, 2);
        };
    }

    /// Shell from setting terminal.shell, else the OS default; cwd = folder of the last opened file, else HOME.
    fn startTerminal(self: *App) void {
        const environ = self.opts.environ orelse &self.empty_env;
        var shell_buf: [512]u8 = undefined;
        const setting = (self.settings.getKey("terminal.shell") orelse settings_mod.Value{ .string = "" }).string;
        const shell = if (setting.len > 0) setting else terminal_mod.defaultShell(&shell_buf, environ);
        const cwd: []const u8 = self.engine.last_opened_dir orelse (environ.get("HOME") orelse environ.get("USERPROFILE") orelse ".");
        const t = Terminal.init(self.gpa, self.io, shell, cwd) catch |e| {
            log.err("terminal: {s}", .{@errorName(e)});
            return;
        };
        t.start(environ, Window.postEmptyEvent) catch |e| {
            log.err("terminal: cannot start {s}: {s}", .{ shell, @errorName(e) });
            t.deinit();
            return;
        };
        log.info("terminal: {s} in {s}", .{ shell, cwd });
        self.terminal = t;
    }

    /// Restart the shell after it exited (Enter in the terminal tab).
    pub fn restartTerminal(self: *App) void {
        if (self.terminal) |t| {
            t.deinit();
            self.terminal = null;
        }
        self.startTerminal();
    }

    /// Start background surface builds for models whose surfaced atoms or coordinates changed.
    fn requestSurfaces(self: *App) !void {
        // forget structures that are gone
        var it = self.surface_state.keyIterator();
        var stale: std.ArrayList(usize) = .empty;
        defer stale.deinit(self.gpa);
        while (it.next()) |key| {
            if (self.sessionOfStructure(key.*) == null) try stale.append(self.gpa, key.*);
        }
        for (stale.items) |k| _ = self.surface_state.remove(k);

        for (self.scene.models.items, 0..) |m, mi| {
            var hasher = std.hash.Wyhash.init(0);
            var count: usize = 0;
            for (m.atom_repr, 0..) |r, i| if (r.surface) {
                hasher.update(std.mem.asBytes(&@as(u32, @intCast(i))));
                count += 1;
            };
            const key = @intFromPtr(m);
            if (count == 0) {
                _ = self.surface_state.fetchRemove(key);
                if (self.renderer.hasSurface(mi)) try self.renderer.setSurface(mi, key, &.{}, &.{});
                continue;
            }
            hasher.update(std.mem.sliceAsBytes(m.coords()));
            const hash = hasher.final();
            const gop = try self.surface_state.getOrPut(self.gpa, key);
            if (gop.found_existing and gop.value_ptr.hash == hash) continue;
            const gen: u32 = if (gop.found_existing) gop.value_ptr.gen +% 1 else 1;
            gop.value_ptr.* = .{ .hash = hash, .gen = gen, .pending = true };
            const pos = try self.gpa.alloc([3]f32, count);
            defer self.gpa.free(pos);
            const radius = try self.gpa.alloc(f32, count);
            defer self.gpa.free(radius);
            const atoms = try self.gpa.alloc(u32, count);
            defer self.gpa.free(atoms);
            var k: usize = 0;
            for (m.atom_repr, 0..) |r, i| if (r.surface) {
                pos[k] = m.atomPos(i);
                radius[k] = elements.vdwRadius(m.atom_element[i]);
                atoms[k] = @intCast(i);
                k += 1;
            };
            const params = surface_mod.Params.forAtomCount(count);
            try self.surface_jobs.submit(key, gen, pos, radius, atoms, params);
            log.info("surface: building for #{d} ({d} atoms, grid {d:.2} Å)", .{ mi + 1, count, params.spacing });
        }
    }

    /// Cores minus the main thread and the driver, at most 6; ZIGMOL_CARTOON_JOBS=N overrides (diagnostics).
    fn cartoonParallel(environ: ?*const std.process.Environ.Map) usize {
        if (environ) |e| if (e.get("ZIGMOL_CARTOON_JOBS")) |v| if (std.fmt.parseInt(usize, v, 10) catch null) |n| return @max(1, @min(16, n));
        return @max(1, @min(6, (std.Thread.getCpuCount() catch 2) -| 2));
    }

    /// Playback diagnostics: how many cartoon rebuilds reached the screen per displayed frame.
    fn notePlayback(self: *App) void {
        const playing = self.engine.s.playback.playing;
        if (playing) {
            if (!self.was_playing) {
                self.play_cartoon_n = 0;
                self.play_cartoon_ms = 0;
                self.play_frames = 0;
            }
            self.play_frames += 1;
            if (self.opts.debug_window and self.play_frames % 120 == 0) self.logPlayback();
        } else if (self.was_playing and self.play_cartoon_n > 0) {
            self.logPlayback();
        }
        self.was_playing = playing;
    }

    fn logPlayback(self: *App) void {
        if (self.play_cartoon_n == 0) return;
        log.info("playback: {d} frames drawn, cartoon rebuilt {d} times (avg {d:.1} ms per build, {d} in flight)", .{ self.play_frames, self.play_cartoon_n, self.play_cartoon_ms / @as(f64, @floatFromInt(self.play_cartoon_n)), self.cartoon_parallel });
    }

    fn hasCartoon(m: *const structure.Structure) bool {
        for (m.atom_repr) |r| if (r.cartoon) return true;
        return false;
    }

    /// Upload finished cartoon builds (playback only; a result after the stop is dropped, the
    /// synchronous full-quality rebuild has already replaced it).
    fn collectCartoons(self: *App) void {
        while (self.cartoon_jobs.poll()) |done| {
            var mesh = done.mesh;
            defer mesh.deinit(self.gpa);
            if (done.failed) continue;
            const owner = self.sessionOfStructure(done.key) orelse continue;
            if (owner.idx != self.active) {
                // the tab is not showing: rebuild when it comes back
                owner.sess.scene.dirty.geometry = true;
                continue;
            }
            const m = owner.sess.scene.models.items[owner.model];
            const deferred = self.renderer.cartoonDeferred(owner.model);
            if (!self.engine.s.playback.playing and !(deferred and done.gen == m.current_frame)) continue;
            // several playback builds run at once: never let an older one replace a newer one
            const applied = self.cartoon_applied.get(done.key) orelse 0;
            if (done.seq < applied) continue;
            self.cartoon_applied.put(self.gpa, done.key, done.seq) catch {};
            self.renderer.setCartoonMesh(owner.model, mesh.vertices.items, mesh.indices.items) catch |e| log.err("cartoon: upload failed: {s}", .{@errorName(e)});
            if (deferred) log.info("cartoon: #{d} built on a worker in {d:.0} ms", .{ owner.model + 1, done.ms });
            if (self.engine.s.playback.playing) {
                self.play_cartoon_n += 1;
                self.play_cartoon_ms += done.ms;
            }
            self.pending_frames = @max(self.pending_frames, 1);
        }
    }

    /// Block until deferred cartoons are in (image export, headless runs).
    fn waitCartoons(self: *App) void {
        while (self.cartoon_jobs.pending()) {
            std.Io.Timeout.sleep(.{ .duration = .{ .raw = .fromMilliseconds(2), .clock = .awake } }, self.io) catch {};
        }
        self.collectCartoons();
    }

    /// Upload finished surface builds that are still current.
    fn collectSurfaces(self: *App) void {
        while (self.surface_jobs.poll()) |done| {
            var mesh = done.mesh;
            defer mesh.deinit(self.gpa);
            const st = self.surface_state.getPtr(done.key) orelse continue;
            if (st.gen != done.gen) continue;
            st.pending = false;
            const owner = self.sessionOfStructure(done.key) orelse continue;
            const mi = owner.model;
            if (done.failed) {
                log.err("surface: build failed for #{d}", .{mi + 1});
                continue;
            }
            const other = owner.idx != self.active;
            if (other) std.mem.swap(std.ArrayList(mol_renderer_mod.Model), &self.renderer.models, &owner.sess.render_models);
            self.renderer.setSurface(mi, done.key, mesh.vertices.items, mesh.indices.items) catch |e| log.err("surface: upload failed: {s}", .{@errorName(e)});
            if (other) std.mem.swap(std.ArrayList(mol_renderer_mod.Model), &self.renderer.models, &owner.sess.render_models);
            log.info("surface: #{d} {d} vertices, {d} triangles in {d:.0} ms", .{ mi + 1, mesh.vertices.items.len, mesh.indices.items.len / 3, done.ms });
            self.pending_frames = @max(self.pending_frames, 2);
        }
    }

    /// Block until no surface build is pending (image export, headless runs).
    fn waitSurfaces(self: *App) void {
        while (self.surface_jobs.pending()) {
            std.Io.Timeout.sleep(.{ .duration = .{ .raw = .fromMilliseconds(2), .clock = .awake } }, self.io) catch {};
        }
        self.collectSurfaces();
    }

    /// Dashed connectors across chain breaks (overlay slot 2).
    fn syncGaps(self: *App) !void {
        var mesh: overlay_mod.Mesh = .{};
        defer mesh.deinit(self.gpa);
        try overlay_mod.addGaps(self.gpa, &mesh, self.scene);
        self.renderer.setExtra(2, mesh.vertices.items, mesh.indices.items);
    }

    /// Dashes and value labels for the scene's measurements (overlay slot 1).
    fn syncMeasures(self: *App) !void {
        var mesh: overlay_mod.Mesh = .{};
        defer mesh.deinit(self.gpa);
        var texts: std.ArrayList(labels_mod.Labels.FreeLabel) = .empty;
        defer texts.deinit(self.gpa);
        var text_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer text_arena.deinit();
        try overlay_mod.addMeasures(self.gpa, &mesh, &texts, text_arena.allocator(), self.scene);
        self.renderer.setExtra(1, mesh.vertices.items, mesh.indices.items);
        try self.labels.setFree(texts.items, self.currentScale());
    }

    /// Label / HUD scale: the UI scale, times the supersampling factor while renderImage runs.
    fn currentScale(self: *App) f32 {
        return (if (self.headless) 1.0 else self.ui.scale) * self.scale_mul;
    }

    /// React to engine side effects after any command ran this frame.
    fn pollEngine(self: *App) void {
        const e = &self.engine;
        if (e.needs_redraw or e.models_changed or e.settings_changed or self.scene.dirty.colors or self.scene.dirty.geometry or self.scene.dirty.models) {
            self.pending_frames = @max(self.pending_frames, 2);
        }
        self.plugins.poll();
        if (self.plugins.changed or self.plugins.geometry_dirty) {
            self.plugins.changed = false;
            self.pending_frames = @max(self.pending_frames, 2);
        }
        e.needs_redraw = false;
        if (e.models_changed) {
            e.models_changed = false;
            self.state.seq = .{ .scratch = self.state.seq.scratch }; // the work lists are reused
        }
        if (e.settings_changed) {
            e.settings_changed = false;
            self.applySettings(false);
        }
        if (e.theme_changed) {
            e.theme_changed = false;
            self.themeChanged(false);
        }
        if (e.pending_saves.items.len > 0 or e.pending_movies.items.len > 0) {
            self.flushSaves();
            self.pending_frames = @max(self.pending_frames, 2);
        }
    }

    fn handleViewInput(self: *App, ctx: *const layout.Context, fb_scale: f32) void {
        const vin = ctx.view_input;
        const cam = &self.scene.camera;
        var changed = false;
        const invert: f32 = if (self.settings.getBool("mouse.zoom_invert")) -1 else 1;
        if (vin.drag_left) |d| {
            if (vin.shift) cam.pan(d.x, d.y, ctx.view_rect.h) else cam.orbit(d.x, d.y);
            changed = true;
        }
        if (vin.drag_middle) |d| {
            cam.pan(d.x, d.y, ctx.view_rect.h);
            changed = true;
        }
        if (vin.drag_right) |d| {
            cam.zoom(std.math.pow(f32, 1.01, d.y * invert));
            changed = true;
        }
        if (vin.wheel != 0) {
            cam.zoom(std.math.pow(f32, 0.9, vin.wheel * invert));
            changed = true;
        }
        if (vin.click orelse vin.double_click) |p| {
            if (self.scene.models.items.len > 0) {
                const rect = self.viewRectPx(ctx, fb_scale);
                const px: u32 = @intFromFloat(@max(0, p.x * fb_scale));
                const py: u32 = @intFromFloat(@max(0, p.y * fb_scale));
                const hit_id = self.renderer.pick(cam, rect, rect.x + px, rect.y + py) catch |e| blk: {
                    log.err("pick failed: {s}", .{@errorName(e)});
                    break :blk null;
                };
                const hit = if (hit_id) |id| self.scene.locateAtom(id) else null;
                var sb: [96]u8 = undefined;
                var cb: [128]u8 = undefined;
                if (vin.double_click != null) {
                    if (hit) |h| {
                        const m = self.scene.models.items[h.model];
                        _ = self.engine.run(.gui, std.fmt.bufPrint(&cb, "view center {s}", .{spec.atomSpec(&sb, h.model, m, h.atom)}) catch "view");
                    }
                } else if (hit) |h| {
                    const m = self.scene.models.items[h.model];
                    if (self.opts.pick_test != null) log.info("pick test: model {d} atom {d} {s}", .{ h.model, h.atom, m.atomName(h.atom) });
                    // on a ribbon the hit is the residue's CA: select the whole residue
                    const by_residue = cartoonOnly(m.atom_repr[h.atom]);
                    const ri = m.atom_residue[h.atom];
                    const r = &m.residues[ri];
                    const was = if (by_residue) residueSelected(m, r) else m.selected.isSet(h.atom);
                    const count: usize = if (by_residue) r.atom_count else 1;
                    const verb: []const u8 = if (vin.ctrl and was) "select subtract" else if (vin.ctrl) "select add" else if (was and self.scene.selectedCount() == count) "select clear" else "select";
                    const target = if (by_residue) spec.residueSpec(&sb, h.model, m, ri) else spec.atomSpec(&sb, h.model, m, h.atom);
                    _ = self.engine.run(.gui, if (std.mem.eql(u8, verb, "select clear")) verb else std.fmt.bufPrint(&cb, "{s} {s}", .{ verb, target }) catch "select");
                } else if (self.opts.pick_test != null) {
                    log.info("pick test: nothing", .{});
                } else if (!vin.ctrl and self.scene.selectedCount() > 0) {
                    _ = self.engine.run(.gui, "select clear");
                }
            }
            changed = true;
        }
        if (changed) {
            self.engine.cancelCameraAnim(); // the mouse took over: the view stays where it is
            self.pending_frames = @max(self.pending_frames, 2);
        }
    }

    /// Hover in the 3D view: pick what is under the pointer (once per pointer move) and describe it.
    fn updateHover(self: *App, ctx: *const layout.Context, fb_scale: f32) void {
        const vin = ctx.view_input;
        const p = vin.hover_pos orelse {
            self.hover_len = 0;
            self.hover_pick_pos = null;
            return;
        };
        if (self.scene.models.items.len == 0) {
            self.hover_len = 0;
            return;
        }
        if (self.hover_pick_pos) |last| if (@abs(last[0] - p.x) < 1 and @abs(last[1] - p.y) < 1) return;
        self.hover_pick_pos = .{ p.x, p.y };
        const cam = &self.scene.camera;
        const rect = self.viewRectPx(ctx, fb_scale);
        const px: u32 = @intFromFloat(@max(0, p.x * fb_scale));
        const py: u32 = @intFromFloat(@max(0, p.y * fb_scale));
        const hit_id = self.renderer.pick(cam, rect, rect.x + px, rect.y + py) catch null;
        const hit = if (hit_id) |id| self.scene.locateAtom(id) else null;
        const h = hit orelse {
            if (self.hover_len != 0) self.pending_frames = @max(self.pending_frames, 2);
            self.hover_len = 0;
            return;
        };
        const m = self.scene.models.items[h.model];
        const r = m.residueOfAtom(h.atom);
        const chain = m.chains[r.chain].name();
        const ins: []const u8 = if (r.ins_code != 0) &[_]u8{r.ins_code} else "";
        const ss: []const u8 = switch (r.ss_code) {
            'H' => " · α helix",
            'G' => " · 3₁₀ helix",
            'I' => " · π helix",
            'E' => " · strand",
            'B' => " · bridge",
            'T' => " · turn",
            'S' => " · bend",
            else => "",
        };
        const text = if (cartoonOnly(m.atom_repr[h.atom]))
            std.fmt.bufPrint(&self.hover_buf, "{s} {d}{s} /{s}{s}", .{ r.compId(), r.seq, ins, chain, ss })
        else
            std.fmt.bufPrint(&self.hover_buf, "{s} {d}{s} /{s} · {s}{s}", .{ r.compId(), r.seq, ins, chain, m.atomName(h.atom), ss });
        self.hover_len = if (text) |s| s.len else |_| 0;
        self.pending_frames = @max(self.pending_frames, 2);
    }

    /// `--drag`: synthetic left-button drag through ImGui's input queue (ImGui px = logical px × UI scale).
    fn injectDrag(self: *App, d: [4]f32) void {
        const s = self.ui.scale;
        const f = self.frame_count;
        if (f < 3) return;
        const step = f - 3; // 0: move there, 1: press, 2..19: move, 20: release, 21: report; the pointer then stays
        const k: f32 = @min(1, @as(f32, @floatFromInt(step -| 2)) / 17.0);
        const x = (d[0] + (d[2] - d[0]) * k) * s;
        const y = (d[1] + (d[3] - d[1]) * k) * s;
        io_shim.zm_io_add_mouse_pos(x, y); // every frame: the real pointer must not take over
        if (step == 1) io_shim.zm_io_add_mouse_button(0, true);
        if (step == 20) io_shim.zm_io_add_mouse_button(0, false);
        if (step == 21) log.info("drag test: left dock {d:.0} px, right dock {d:.0} px", .{ self.state.left_w, self.state.right_w });
    }

    fn tabInfos(self: *App) []const layout.TabInfo {
        for (self.sessions.items, 0..) |s, i| self.tab_infos[i] = s.info();
        return self.tab_infos[0..self.sessions.items.len];
    }

    fn viewRectPx(self: *App, ctx: *const layout.Context, fb_scale: f32) RenderRect {
        const r = ctx.view_rect;
        const x: u32 = @intFromFloat(@max(r.x * fb_scale, 0));
        const y: u32 = @intFromFloat(@max(r.y * fb_scale, 0));
        const w: u32 = @intFromFloat(@max(r.w * fb_scale, 1));
        const h: u32 = @intFromFloat(@max(r.h * fb_scale, 1));
        const cx = @min(x, self.gpu.width);
        const cy = @min(y, self.gpu.height);
        return .{ .x = cx, .y = cy, .w = @min(w, self.gpu.width - cx), .h = @min(h, self.gpu.height - cy) };
    }

    fn frame(self: *App) !void {
        self.in_frame = true;
        defer self.in_frame = false;
        const now = Window.time();
        const dt = now - self.last_frame_time;
        self.last_frame_time = now;
        if (dt > 0 and dt < 1) self.fps = self.fps * 0.9 + @as(f32, @floatCast(1.0 / dt)) * 0.1;
        if (self.engine.tickPlayback(if (dt > 0 and dt < 1) dt else 1.0 / 60.0)) self.pending_frames = @max(self.pending_frames, 2);
        self.notePlayback();
        if (self.engine.tickCamera(if (dt > 0 and dt < 1) dt else 1.0 / 60.0)) self.pending_frames = @max(self.pending_frames, 2);
        self.startLoads();
        self.collectLoads();
        if (now - self.rss_checked_at > 1.0) {
            self.rss_checked_at = now;
            self.rss_kb = sysinfo.rssKb(self.io);
        }

        const size = self.window.framebufferSize();
        if (size[0] == 0 or size[1] == 0) { // minimized: do not spin the run loop
            if (self.pending_frames > 0) self.pending_frames -= 1;
            return;
        }
        if (size[0] != self.gpu.width or size[1] != self.gpu.height) {
            self.gpu.configure(size[0], size[1]);
            self.window_state_checked_at = 0; // a resize may be a (un)maximize
        }
        if (now - self.window_state_checked_at > 0.5) {
            self.window_state_checked_at = now;
            self.window_decorated = self.window.isDecorated();
            self.window_maximized = self.window.isMaximized();
        }
        self.ui.setScale(self.uiScale());

        try self.syncRenderer();

        const frame_opt = try self.gpu.beginFrame();
        const fr = frame_opt orelse {
            if (self.pending_frames > 0) self.pending_frames -= 1;
            return;
        };

        // the terminal panel starts its shell the first time it is shown
        if (self.state.terminalShown() and self.terminal == null) self.startTerminal();

        // --- IME: tell the compositor whether a text field is active and where its caret is
        if (Window.isWayland()) {
            var ix: f32 = 0;
            var iy: f32 = 0;
            var ih: f32 = 0;
            const visible = io_shim.zm_io_ime_data(&ix, &iy, &ih);
            const fb = self.window.framebufferSize();
            const ws = self.window.size();
            const kx: f32 = if (fb[0] > 0) @as(f32, @floatFromInt(ws[0])) / @as(f32, @floatFromInt(fb[0])) else 1;
            const ky: f32 = if (fb[1] > 0) @as(f32, @floatFromInt(ws[1])) / @as(f32, @floatFromInt(fb[1])) else 1;
            self.window.imeUpdate(visible and io_shim.zm_io_want_text_input(), @intFromFloat(ix * kx), @intFromFloat(iy * ky), 1, @intFromFloat(@max(ih * ky, 1)));
            if (self.opts.debug_window and self.frame_count % 30 == 5) log.info("ime: frame {d} visible {} want_text {} at {d:.0},{d:.0}", .{ self.frame_count, visible, io_shim.zm_io_want_text_input(), ix * kx, iy * ky });
        } else if (builtin.os.tag == .windows) {
            // the composition window follows the caret (ImGui px = client px on Windows)
            var ix: f32 = 0;
            var iy: f32 = 0;
            var ih: f32 = 0;
            if (io_shim.zm_io_ime_data(&ix, &iy, &ih) and io_shim.zm_io_want_text_input()) {
                self.window.imePositionWin32(@intFromFloat(ix), @intFromFloat(iy), @intFromFloat(@max(ih, 1)));
            }
        }

        // A native file dialog is modal: until it closes nothing reaches the UI or the 3D view
        // (Windows disables the window itself and flashes the dialog on a click; on Linux the
        // events are dropped here). Focus returns to the window once the dialog is gone.
        const dialog_up = self.state.file_dialog.nativeBusy();
        if (dialog_up) io_shim.zm_io_clear_input();
        if (self.dialog_was_up and !dialog_up) self.window.focus();
        self.dialog_was_up = dialog_up;

        // --- UI layout first: it yields the 3D view rectangle and the mouse input in it.
        self.ui.newFrameBackend();
        if (self.opts.drag_test) |d| self.injectDrag(d); // after the backend so the synthetic mouse wins
        self.ui.newFrame();
        var ctx: layout.Context = .{
            .gpa = self.gpa,
            .environ = self.opts.environ orelse &self.empty_env,
            .state = &self.state,
            .log = &self.log,
            .engine = &self.engine,
            .scene = self.scene,
            .tabs = self.tabInfos(),
            .active_tab = self.active,
            .ime_preedit = self.window.imePreedit(&self.preedit_buf),
            .hover_text = self.hover_buf[0..self.hover_len],
            .settings = &self.settings,
            .font_ui = self.ui.font_ui,
            .font_mono = self.ui.font_mono,
            .scale = self.ui.scale,
            .backend_name = self.gpu.backendName(),
            .adapter_name = self.gpu.adapterName(),
            .rss_kb = self.rss_kb,
            .chat = &self.chat,
            .plugins = &self.plugins,
            .terminal = self.terminal,
            .decorated = self.window_decorated,
            .maximized = self.window_maximized,
            .mcp_connections = if (self.ipc_server) |srv| srv.connections.load(.monotonic) else null,
        };
        layout.draw(&ctx);
        if (ctx.caption) |cp| self.window.setCaption(@intFromFloat(cp.x0), @intFromFloat(cp.x1), @intFromFloat(cp.h), @intFromFloat(6 * ctx.scale)) else self.window.setCaption(0, 0, 0, @intFromFloat(6 * ctx.scale));
        self.applyWindowControls(&ctx);
        if (ctx.restart_terminal) self.restartTerminal();
        if (ctx.keep_awake) self.pending_frames = @max(self.pending_frames, 1);
        if (ctx.terminal_input) |line| {
            // a command line for the shell: show the terminal panel and type it there
            _ = self.state.selectUi("terminal");
            if (self.terminal == null or !self.terminal.?.running()) self.restartTerminal();
            if (self.terminal) |t| {
                t.write(line);
                t.write("\n");
                self.state.terminal_focus = true;
            }
        }
        if (self.opts.pick_test) |pt| {
            if (self.frame_count == 2) ctx.view_input.click = .{ .x = pt[0], .y = pt[1] };
        }

        // --- input → camera / selection (framebuffer px per logical px)
        const fb_scale = @as(f32, @floatFromInt(self.gpu.width)) / ctx.logical_w;
        self.handleViewInput(&ctx, fb_scale);
        self.updateHover(&ctx, fb_scale);
        self.pollEngine();
        try self.syncRenderer();

        // --- scene: geometry into the G-buffer, post passes, present into the view rect
        const bg = self.scene.view.bg;
        const bgf = [4]f32{ toLinear(bg[0]), toLinear(bg[1]), toLinear(bg[2]), 1 };
        const rect = self.viewRectPx(&ctx, fb_scale);
        self.view_x = rect.x;
        self.view_y = rect.y;
        self.view_w = rect.w;
        self.view_h = rect.h;
        try self.post.ensure(rect.w, rect.h);
        self.applyLighting();
        const shadow = self.drawShadowMap(fr.encoder);
        const geo_pass = self.post.beginGeometryPass(fr.encoder, bgf);
        self.renderer.draw(geo_pass, &self.scene.camera, .{ .x = 0, .y = 0, .w = rect.w, .h = rect.h });
        self.gpu.endPass(geo_pass);
        var pp = self.postParams(rect, bgf);
        pp.shadow = shadow;
        self.post.process(fr.encoder, pp);
        const hud = self.hudFor(rect.h, 1);
        if (self.labels.anyLabels() or self.renderer.anyTransparent() or hud.legend != null or hud.px_per_angstrom > 0) {
            const overlay = self.post.beginOverlayPass(fr.encoder);
            self.renderer.drawTransparent(overlay, .{ .x = 0, .y = 0, .w = rect.w, .h = rect.h });
            if (self.labels.anyLabels()) self.labels.draw(overlay, &self.scene.camera, pp.proj, rect.w, rect.h, .{ bgf[0], bgf[1], bgf[2] });
            self.labels.drawHud(overlay, rect.w, rect.h, .{ bgf[0], bgf[1], bgf[2] }, self.currentScale(), hud);
            self.gpu.endPass(overlay);
        }
        self.post.present(fr.encoder, fr.view, true, .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h }, .{ bgf[0], bgf[1], bgf[2], 1 });

        // --- UI pass
        const ui_pass = self.gpu.beginUiPass(fr);
        self.ui.render(ui_pass);
        self.gpu.endPass(ui_pass);
        self.reapSessions();
        self.gpu.endFrame(fr);
        if (fr.capture != null) self.saveScreenshot(fr) catch |e| log.err("screenshot failed: {s}", .{@errorName(e)});

        if (self.frame_count == 0) {
            self.first_frame_uptime_ms = sysinfo.processUptimeMs(self.io);
            self.first_frame_time = Window.time();
            if (self.load_started_at > 0) self.load_to_first_frame_ms = (self.first_frame_time - self.load_started_at) * 1000;
        }
        self.frame_count += 1;
        if (self.pending_frames > 0) self.pending_frames -= 1;
    }

    /// Bounding sphere of the open models, cached until the geometry or coordinates change
    /// (walking every atom each frame would cost milliseconds on the largest structures).
    fn sceneBounds(self: *App) struct { center: math.Vec3, radius: f32 } {
        if (self.scene_bounds) |b| if (b.scene == @intFromPtr(self.scene)) return .{ .center = b.center, .radius = b.radius };
        const b = self.scene.boundingSphere();
        self.scene_bounds = .{ .scene = @intFromPtr(self.scene), .center = b.center, .radius = b.radius };
        return .{ .center = b.center, .radius = b.radius };
    }

    /// Render the shadow map for this frame when shadows are on; returns the view -> light
    /// clip matrix for the composite pass.
    fn drawShadowMap(self: *App, encoder: anytype) ?math.Mat4 {
        const v = self.scene.view;
        if (!v.shadows or v.quality == .low or self.scene.models.items.len == 0) return null;
        const size: u32 = if (v.quality == .high) 2048 else 1024;
        const target = self.post.ensureShadow(size) catch |e| {
            log.err("shadow map: {s}", .{@errorName(e)});
            return null;
        };
        const b = self.sceneBounds();
        return self.renderer.drawShadow(encoder, &self.scene.camera, b.center, b.radius, target, size);
    }

    fn applyLighting(self: *App) void {
        switch (self.scene.view.lighting) {
            // ambient is a fraction of linear light (0.12 linear ≈ 0.39 sRGB)
            .full => {
                self.renderer.style.ambient = 0.12;
                self.renderer.style.specular = 0.15;
            },
            .soft => {
                self.renderer.style.ambient = 0.28;
                self.renderer.style.specular = 0.06;
            },
            .flat => {
                self.renderer.style.ambient = 0.6;
                self.renderer.style.specular = 0.0;
            },
        }
    }

    /// Legend / scale bar for the current view; `view_h` is the full image height in pixels and
    /// `ss` the supersampling factor (pixels per Å follow the camera at its target).
    fn hudFor(self: *App, view_h: u32, ss: f32) Labels.Hud {
        const v = self.scene.view;
        var hud: Labels.Hud = .{};
        if (v.legend) hud.legend = self.scene.legend;
        if (v.scale_bar and self.scene.models.items.len > 0) {
            const cam = &self.scene.camera;
            const half_h = cam.distance * @tan(cam.fov_y / 2);
            hud.px_per_angstrom = @as(f32, @floatFromInt(view_h)) / (2 * half_h) / ss;
        }
        return hud;
    }

    /// Post-processing parameters from the session view settings and the quality level.
    fn postParams(self: *App, rect: RenderRect, bg: [4]f32) post_mod.Params {
        const v = self.scene.view;
        const cam = &self.scene.camera;
        const aspect = @as(f32, @floatFromInt(@max(rect.w, 1))) / @as(f32, @floatFromInt(@max(rect.h, 1)));
        const hq = v.quality != .low;
        return .{
            .proj = cam.projMatrix(aspect),
            .near = cam.near(),
            .far = cam.far(),
            .ortho = cam.ortho,
            .bg = bg,
            .ao = v.ambient_occlusion and hq,
            .ao_samples = if (v.quality == .high) 16 else 8,
            .ao_radius = v.ao_radius,
            .ao_strength = v.ao_strength,
            .outline = v.outline,
            .outline_width = v.outline_width,
            .outline_color = v.outline_color,
            .depth_cue = if (v.depth_cue) v.depth_cue_strength else 0,
            .shadow_strength = v.shadow_strength,
            .fxaa = hq,
            .light_dir = geometry.Style.light_dir,
            .ambient = self.renderer.style.ambient,
            .glow = if (self.renderer.anyGlow() and hq) v.glow_strength else 0,
        };
    }

    fn screenshotFrame(self: *const App) u64 {
        return if (self.opts.frames != 0) self.opts.frames else 3;
    }

    fn saveScreenshot(self: *App, fr: anytype) !void {
        const path = self.opts.screenshot orelse return;
        var img = try self.gpu.readCapture(self.gpa, fr);
        defer img.deinit(self.gpa);
        try writePpm(self.io, self.gpa, path, img);
        log.info("screenshot: {s} ({d}x{d})", .{ path, img.width, img.height });
    }

    /// One JSON line with startup/load/memory numbers (used by `zig build bench` and docs).
    fn printMetrics(self: *App) void {
        const elapsed = Window.time() - self.first_frame_time;
        const avg_ms = if (self.frame_count > 1) elapsed * 1000.0 / @as(f64, @floatFromInt(self.frame_count - 1)) else 0;
        const model: ?*structure.Structure = if (self.scene.models.items.len > 0) self.scene.models.items[0] else null;
        const t = self.engine.s.last_timing;
        std.debug.print(
            "{{\"app\":\"zigmol\",\"file\":\"{s}\",\"playback_frames\":{d},\"repr\":\"{s}\",\"atoms\":{d},\"bonds\":{d},\"backend\":\"{s}\",\"adapter\":\"{s}\",\"startup_ms\":{?d:.1},\"read_ms\":{d:.1},\"parse_ms\":{d:.1},\"bonds_ms\":{d:.1},\"upload_ms\":{d:.1},\"open_to_frame_ms\":{d:.1},\"rss_kb\":{?d},\"frames\":{d},\"avg_frame_ms\":{d:.3},\"fps\":{d:.1}}}\n",
            .{
                if (model) |m| m.name else "",
                self.opts.bench_frames,
                if (self.opts.repr != null) "lines" else "default",
                if (model) |m| m.atomCount() else 0,
                if (model) |m| m.bonds.len else 0,
                self.gpu.backendName(),
                self.gpu.adapterName(),
                self.first_frame_uptime_ms,
                t.read_ms,
                t.parse_ms,
                t.bonds_ms,
                self.upload_ms,
                self.load_to_first_frame_ms,
                sysinfo.rssKb(self.io),
                self.frame_count,
                avg_ms,
                if (avg_ms > 0) 1000.0 / avg_ms else 0,
            },
        );
    }
};

/// Binary PPM (P6) writer: no dependencies, readable by any image tool.
pub fn writePpm(io: std.Io, gpa: std.mem.Allocator, path: []const u8, img: gpu_mod.Image) !void {
    const header = try std.fmt.allocPrint(gpa, "P6\n{d} {d}\n255\n", .{ img.width, img.height });
    defer gpa.free(header);
    const rgb = try gpa.alloc(u8, @as(usize, img.width) * img.height * 3);
    defer gpa.free(rgb);
    var i: usize = 0;
    var o: usize = 0;
    while (i < img.rgba.len) : (i += 4) {
        rgb[o] = img.rgba[i];
        rgb[o + 1] = img.rgba[i + 1];
        rgb[o + 2] = img.rgba[i + 2];
        o += 3;
    }
    var file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var wbuf: [4096]u8 = undefined;
    var writer = file.writer(io, &wbuf);
    try writer.interface.writeAll(header);
    try writer.interface.writeAll(rgb);
    try writer.interface.flush();
}

/// The swapchain format is non-sRGB (ImGui draws display-referred colors), so the
/// clear color is written as-is; kept as a function so a linear pipeline can switch later.
fn toLinear(v: u8) f32 {
    return @as(f32, @floatFromInt(v)) / 255.0;
}
