//! Application: owns window, GPU, UI, scene and renderer; runs the main loop.
//! Rendering is event driven: a frame is produced only after input, a resize,
//! or an explicit request (SPEC §5 "描画は変化があったときだけ行う").
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const log = @import("log.zig");
const window_mod = @import("platform/window.zig");
const sysinfo = @import("platform/sysinfo.zig");
const Window = window_mod.Window;
const gpu_mod = @import("render/gpu.zig");
const Gpu = gpu_mod.Gpu;
const MolRenderer = @import("render/mol_renderer.zig").MolRenderer;
const RenderRect = @import("render/mol_renderer.zig").Rect;
const Ui = @import("ui/imgui.zig").Ui;
const layout = @import("ui/layout.zig");
const theme = @import("ui/theme.zig");
const scene_mod = @import("core/scene.zig");
const Scene = scene_mod.Scene;
const structure = @import("core/structure.zig");
const loader = @import("io/loader.zig");
const math = @import("render/math.zig");

pub const Options = struct {
    file: ?[]const u8 = null,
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
    cache_dir: []const u8 = ".",
    /// Test hook: pick the atom at this view-relative logical pixel on frame 2 and log it.
    pick_test: ?[2]f32 = null,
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
    scene: Scene,
    state: layout.State = .{},
    frame_count: u64 = 0,
    /// Frames still owed after an input event (ImGui needs one extra frame to settle hover state).
    pending_frames: u32 = 3,
    last_frame_time: f64 = 0,
    fps: f32 = 0,
    rss_kb: ?u64 = null,
    rss_checked_at: f64 = -10,
    /// Process uptime when the first frame was presented (startup time; Linux only).
    first_frame_uptime_ms: ?f64 = null,
    first_frame_time: f64 = 0,
    load_timing: loader.Timing = .{},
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
            .scene = Scene.init(gpa),
        };
        log.global = &self.log;
        log.info("zigmol {s} started", .{build_options.version});

        self.window = try Window.init(.{ .width = opts.width, .height = opts.height, .platform = opts.platform, .libdecor = opts.libdecor });
        errdefer self.window.deinit();

        self.gpu = try Gpu.init(&self.window, .{ .vsync = opts.vsync and !opts.bench });
        errdefer self.gpu.deinit();

        self.renderer = try MolRenderer.init(gpa, &self.gpu);
        errdefer self.renderer.deinit();

        self.window.installCallbacks(); // before ImGui, which chains to these
        const scale = self.window.contentScale();
        self.ui = try Ui.init(&self.window, &self.gpu, scale);
        errdefer self.ui.deinit();

        if (opts.file) |f| self.open(f) catch |e| log.err("open {s}: {s}", .{ f, @errorName(e) });
        return self;
    }

    pub fn deinit(self: *App) void {
        self.ui.deinit();
        self.renderer.deinit();
        self.scene.deinit();
        self.gpu.deinit();
        self.window.deinit();
        for (self.state.transcript.items) |l| self.gpa.free(l.text);
        self.state.transcript.deinit(self.gpa);
        log.global = null;
        self.log.deinit();
        self.gpa.destroy(self);
    }

    /// Open a file or PDB id as model #1 (replacing the current models until M2 adds `open` semantics).
    pub fn open(self: *App, spec: []const u8) !void {
        self.load_started_at = Window.time();
        var timing: loader.Timing = .{};
        const s = try loader.open(self.gpa, self.io, spec, self.opts.cache_dir, &timing);
        self.load_timing = timing;
        self.scene.closeAll();
        const repr = self.opts.repr orelse scene_mod.defaultReprFor(s.atomCount());
        try self.scene.addModel(s, repr);
        log.info("open {s}: {d} atoms, {d} residues, {d} chains, {d} bonds, {d} frame(s) — read {d:.0} ms, parse {d:.0} ms, bonds {d:.0} ms", .{
            spec, s.atomCount(), s.residues.len, s.chains.len, s.bonds.len, s.frames.len, timing.read_ms, timing.parse_ms, timing.bonds_ms,
        });
        self.pending_frames = @max(self.pending_frames, 2);
    }

    /// Event-driven loop: a frame is rendered only after input/resize/expose
    /// (plus one settle frame for ImGui hover state) or on a 1 s heartbeat that
    /// refreshes the status HUD. `--frames N` and `--bench` render continuously.
    pub fn run(self: *App) !void {
        defer if (self.opts.frames != 0 or self.opts.bench) self.printMetrics();
        const continuous = self.opts.frames != 0 or self.opts.bench;
        var last_heartbeat = Window.time();
        while (!self.window.shouldClose()) {
            if (self.pending_frames > 0 or continuous) {
                Window.pollEvents();
            } else {
                Window.waitEvents(1.0);
            }
            if (self.window.dirty) {
                self.window.dirty = false;
                self.pending_frames = @max(self.pending_frames, 2);
            }
            const now = Window.time();
            if (now - last_heartbeat >= 1.0) {
                last_heartbeat = now;
                self.pending_frames = @max(self.pending_frames, 1);
            }
            if (self.pending_frames == 0 and !continuous) continue;
            if (self.opts.screenshot != null and self.frame_count + 1 == self.screenshotFrame()) self.gpu.capture_next = true;
            if (self.opts.bench) self.scene.camera.orbit(6, 2); // keep the GPU busy with a rotating view
            try self.frame();
            const limit: u64 = if (self.opts.frames != 0) self.opts.frames else if (self.opts.bench) 300 else 0;
            if (limit != 0 and self.frame_count >= limit) break;
        }
    }

    /// Upload scene changes to the renderer.
    fn syncRenderer(self: *App) !void {
        const d = &self.scene.dirty;
        if (d.models or d.geometry) {
            while (self.renderer.models.items.len > self.scene.models.items.len) self.renderer.removeModel(self.renderer.models.items.len - 1);
            const t0 = Window.time();
            for (self.scene.models.items, 0..) |m, i| try self.renderer.uploadModel(i, m);
            self.upload_ms = (Window.time() - t0) * 1000;
            d.models = false;
            d.geometry = false;
            d.colors = true;
            d.coords = false;
        }
        if (d.colors) {
            for (self.scene.models.items, 0..) |_, i| {
                const cols = try self.scene.displayColors(self.gpa, i);
                defer self.gpa.free(cols);
                self.renderer.updateColors(i, cols);
            }
            d.colors = false;
        }
        if (d.coords) {
            for (self.scene.models.items, 0..) |m, i| self.renderer.updatePositions(i, m.coords());
            d.coords = false;
        }
    }

    fn handleViewInput(self: *App, ctx: *const layout.Context, fb_scale: f32) void {
        const vin = ctx.view_input;
        const cam = &self.scene.camera;
        var changed = false;
        if (vin.drag_left) |d| {
            if (vin.shift) cam.pan(d.x, d.y, ctx.view_rect.h) else cam.orbit(d.x, d.y);
            changed = true;
        }
        if (vin.drag_middle) |d| {
            cam.pan(d.x, d.y, ctx.view_rect.h);
            changed = true;
        }
        if (vin.drag_right) |d| {
            cam.zoom(std.math.pow(f32, 1.01, d.y));
            changed = true;
        }
        if (vin.wheel != 0) {
            cam.zoom(std.math.pow(f32, 0.9, vin.wheel));
            changed = true;
        }
        if (vin.click orelse vin.double_click) |p| {
            if (self.scene.models.items.len > 0) {
                const rect = self.viewRectPx(ctx, fb_scale);
                const px: u32 = @intFromFloat(@max(0, p.x * fb_scale));
                const py: u32 = @intFromFloat(@max(0, p.y * fb_scale));
                const hit = self.renderer.pick(cam, rect, rect.x + px, rect.y + py) catch |e| blk: {
                    log.err("pick failed: {s}", .{@errorName(e)});
                    break :blk null;
                };
                const m = self.scene.models.items[0];
                var cb: [96]u8 = undefined;
                if (vin.double_click != null) {
                    if (hit) |atom| {
                        const pos = m.atomPos(atom);
                        cam.target = .{ pos[0], pos[1], pos[2] };
                        log.command(.gui, std.fmt.bufPrint(&cb, "view @@{d}", .{atom}) catch "view");
                    }
                } else if (hit) |atom| {
                    if (self.opts.pick_test != null) log.info("pick test: atom {d} {s}", .{ atom, m.atomName(atom) });
                    self.scene.clickSelect(0, atom, vin.ctrl);
                    const res = m.residueOfAtom(atom);
                    const ch = m.chainOfAtom(atom);
                    log.command(.gui, std.fmt.bufPrint(&cb, "select {s}/{s}:{d}@{s}", .{ if (vin.ctrl) "add " else "", ch.name(), res.seq, m.atomName(atom) }) catch "select");
                } else if (self.opts.pick_test != null and hit == null) {
                    log.info("pick test: nothing", .{});
                } else if (!vin.ctrl and self.scene.selectedCount() > 0) {
                    self.scene.clearSelection();
                    log.command(.gui, "select clear");
                }
            }
            changed = true;
        }
        if (changed) self.pending_frames = @max(self.pending_frames, 2);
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
        const now = Window.time();
        const dt = now - self.last_frame_time;
        self.last_frame_time = now;
        if (dt > 0 and dt < 1) self.fps = self.fps * 0.9 + @as(f32, @floatCast(1.0 / dt)) * 0.1;
        if (now - self.rss_checked_at > 1.0) {
            self.rss_checked_at = now;
            self.rss_kb = sysinfo.rssKb(self.io);
        }

        const size = self.window.framebufferSize();
        if (size[0] == 0 or size[1] == 0) return; // minimized
        if (size[0] != self.gpu.width or size[1] != self.gpu.height) self.gpu.configure(size[0], size[1]);
        self.ui.setScale(self.window.contentScale());

        try self.syncRenderer();

        const frame_opt = try self.gpu.beginFrame();
        const fr = frame_opt orelse return;

        // --- UI layout first: it yields the 3D view rectangle and the mouse input in it.
        self.ui.newFrame();
        const model: ?*structure.Structure = if (self.scene.models.items.len > 0) self.scene.models.items[0] else null;
        var ctx: layout.Context = .{
            .gpa = self.gpa,
            .state = &self.state,
            .log = &self.log,
            .font_ui = self.ui.font_ui,
            .font_mono = self.ui.font_mono,
            .scale = self.ui.scale,
            .backend_name = self.gpu.backendName(),
            .adapter_name = self.gpu.adapterName(),
            .fps = self.fps,
            .rss_kb = self.rss_kb,
            .model_name = if (model) |m| m.name else null,
            .atom_count = self.scene.atomCount(),
            .sel_count = self.scene.selectedCount(),
            .chain_count = if (model) |m| m.chains.len else 0,
            .residue_count = if (model) |m| m.residues.len else 0,
            .repr_name = if (model) |m| reprName(m) else "",
        };
        layout.draw(&ctx);
        if (self.opts.pick_test) |pt| {
            if (self.frame_count == 2) ctx.view_input.click = .{ .x = pt[0], .y = pt[1] };
        }

        // --- input → camera / selection (framebuffer px per logical px)
        const fb_scale = @as(f32, @floatFromInt(self.gpu.width)) / @max(ctx.view_rect.w + self.state.panel_w, 1);
        self.handleViewInput(&ctx, fb_scale);
        try self.syncRenderer();

        // --- scene pass
        const bg = self.state.bg;
        const scene_pass = self.gpu.beginScenePass(fr, .{ .r = toLinear(bg.r), .g = toLinear(bg.g), .b = toLinear(bg.b) });
        self.renderer.draw(scene_pass, &self.scene.camera, self.viewRectPx(&ctx, fb_scale));
        self.gpu.endPass(scene_pass);

        // --- UI pass
        const ui_pass = self.gpu.beginUiPass(fr);
        self.ui.render(ui_pass);
        self.gpu.endPass(ui_pass);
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
        std.debug.print(
            "{{\"app\":\"zigmol\",\"file\":\"{s}\",\"atoms\":{d},\"bonds\":{d},\"backend\":\"{s}\",\"adapter\":\"{s}\",\"startup_ms\":{?d:.1},\"read_ms\":{d:.1},\"parse_ms\":{d:.1},\"bonds_ms\":{d:.1},\"upload_ms\":{d:.1},\"open_to_frame_ms\":{d:.1},\"rss_kb\":{?d},\"frames\":{d},\"avg_frame_ms\":{d:.3},\"fps\":{d:.1}}}\n",
            .{
                if (model) |m| m.name else "",
                if (model) |m| m.atomCount() else 0,
                if (model) |m| m.bonds.len else 0,
                self.gpu.backendName(),
                self.gpu.adapterName(),
                self.first_frame_uptime_ms,
                self.load_timing.read_ms,
                self.load_timing.parse_ms,
                self.load_timing.bonds_ms,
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

fn reprName(m: *const structure.Structure) []const u8 {
    if (m.atomCount() == 0) return "";
    const r = m.atom_repr[0];
    if (r.spheres) return "spheres";
    if (r.ballstick) return "ballstick";
    if (r.sticks) return "sticks";
    if (r.lines) return "lines";
    if (r.cartoon) return "cartoon";
    return "hidden";
}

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
fn toLinear(v: u8) f64 {
    return @as(f64, @floatFromInt(v)) / 255.0;
}
