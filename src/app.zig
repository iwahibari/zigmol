//! Application: owns window, GPU, UI and (from M1) the scene. Runs the main loop.
//! Rendering is event driven: a frame is produced only after input, a resize,
//! or an explicit request (SPEC §5 "描画は変化があったときだけ行う").
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const log = @import("log.zig");
const window_mod = @import("platform/window.zig");
const sysinfo = @import("platform/sysinfo.zig");
const Window = window_mod.Window;
const Gpu = @import("render/gpu.zig").Gpu;
const Ui = @import("ui/imgui.zig").Ui;
const layout = @import("ui/layout.zig");
const theme = @import("ui/theme.zig");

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
};

pub const App = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    opts: Options,
    log: log.Log,
    window: Window,
    gpu: Gpu,
    ui: Ui,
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
    main_start_time: f64 = 0,
    first_frame_time: f64 = 0,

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
        };
        log.global = &self.log;
        log.info("zigmol {s} started", .{build_options.version});

        self.window = try Window.init(.{ .width = opts.width, .height = opts.height, .platform = opts.platform, .libdecor = opts.libdecor });
        errdefer self.window.deinit();

        self.gpu = try Gpu.init(&self.window, .{ .vsync = opts.vsync });
        errdefer self.gpu.deinit();

        self.window.installCallbacks(); // before ImGui, which chains to these
        const scale = self.window.contentScale();
        self.ui = try Ui.init(&self.window, &self.gpu, scale);
        errdefer self.ui.deinit();

        if (opts.file) |f| log.warn("open {s}: file loading arrives in M1", .{f});
        return self;
    }

    pub fn deinit(self: *App) void {
        self.ui.deinit();
        self.gpu.deinit();
        self.window.deinit();
        for (self.state.transcript.items) |l| self.gpa.free(l.text);
        self.state.transcript.deinit(self.gpa);
        log.global = null;
        self.log.deinit();
        self.gpa.destroy(self);
    }

    /// Event-driven loop: a frame is rendered only after input/resize/expose
    /// (plus one settle frame for ImGui hover state) or on a 1 s heartbeat that
    /// refreshes the status HUD. `--frames N` renders continuously for tests.
    pub fn run(self: *App) !void {
        defer if (self.opts.frames != 0) self.printMetrics();
        const continuous = self.opts.frames != 0;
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
            try self.frame();
            if (continuous and self.frame_count >= self.opts.frames) break;
        }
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

        const bg = self.state.bg;
        const frame_opt = try self.gpu.beginFrame(.{
            .r = srgbToLinear(bg.r),
            .g = srgbToLinear(bg.g),
            .b = srgbToLinear(bg.b),
        });
        const fr = frame_opt orelse return;

        self.ui.newFrame();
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
            .model_name = null,
            .atom_count = 0,
            .sel_count = 0,
        };
        layout.draw(&ctx);
        self.ui.render(fr.pass);
        self.gpu.endFrame(fr);
        if (fr.capture != null) self.saveScreenshot(fr) catch |e| log.err("screenshot failed: {s}", .{@errorName(e)});

        if (self.frame_count == 0) {
            self.first_frame_uptime_ms = sysinfo.processUptimeMs(self.io);
            self.first_frame_time = Window.time();
        }
        self.frame_count += 1;
        if (self.pending_frames > 0) self.pending_frames -= 1;
    }

    /// One JSON line with startup/memory numbers (used by CI and docs/spike-gpu.md).
    fn printMetrics(self: *App) void {
        const elapsed = Window.time() - self.first_frame_time;
        const avg_ms = if (self.frame_count > 1) elapsed * 1000.0 / @as(f64, @floatFromInt(self.frame_count - 1)) else 0;
        std.debug.print(
            "{{\"app\":\"zigmol\",\"backend\":\"{s}\",\"startup_ms\":{?d:.1},\"rss_kb\":{?d},\"frames\":{d},\"avg_frame_ms\":{d:.3}}}\n",
            .{ self.gpu.backendName(), self.first_frame_uptime_ms, sysinfo.rssKb(self.io), self.frame_count, avg_ms },
        );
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
};

/// Binary PPM (P6) writer: no dependencies, readable by any image tool.
pub fn writePpm(io: std.Io, gpa: std.mem.Allocator, path: []const u8, img: @import("render/gpu.zig").Image) !void {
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
fn srgbToLinear(v: u8) f64 {
    return @as(f64, @floatFromInt(v)) / 255.0;
}
