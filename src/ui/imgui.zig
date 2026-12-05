//! Dear ImGui lifetime: context, fonts, theme, and the GLFW + WebGPU backends.
const std = @import("std");
const c = @import("c");
const theme = @import("theme.zig");
const io_shim = @import("io_shim.zig");
const widgets = @import("widgets.zig");
const log = @import("../log.zig");
const Window = @import("../platform/window.zig").Window;
const Gpu = @import("../render/gpu.zig").Gpu;

// Backend entry points are compiled with IMGUI_IMPL_API=extern "C" (build.zig),
// so they are plain C symbols. ImGui_ImplWGPU_InitInfo is a standard-layout C++
// struct; mirrored here field for field.
extern fn ImGui_ImplGlfw_InitForOther(window: ?*c.GLFWwindow, install_callbacks: bool) bool;
extern fn ImGui_ImplGlfw_NewFrame() void;
extern fn ImGui_ImplGlfw_Shutdown() void;

pub const WgpuInitInfo = extern struct {
    device: c.WGPUDevice,
    num_frames_in_flight: c_int = 3,
    render_target_format: c.WGPUTextureFormat,
    depth_stencil_format: c.WGPUTextureFormat = c.WGPUTextureFormat_Undefined,
    multisample: c.WGPUMultisampleState = .{ .nextInChain = null, .count = 1, .mask = 0xFFFF_FFFF, .alphaToCoverageEnabled = 0 },
};
extern fn ImGui_ImplWGPU_Init(info: *WgpuInitInfo) bool;
extern fn ImGui_ImplWGPU_NewFrame() void;
extern fn ImGui_ImplWGPU_RenderDrawData(draw_data: [*c]c.ImDrawData, pass: c.WGPURenderPassEncoder) void;
extern fn ImGui_ImplWGPU_Shutdown() void;

const assets = @import("assets");
const bundled_ui_ttf = assets.font_noto_jp;
const bundled_mono_ttf = assets.font_jetbrains_mono;
const icon_otf = assets.font_material_icons;

pub const Error = error{ ImGuiContext, GlfwBackend, WgpuBackend };

/// System fonts with CJK glyphs, merged after the bundled Noto Sans JP subset (JIS X 0208) as
/// the fallback for what it lacks: Chinese and Korean, kanji outside JIS level 1-2 (髙, 﨑, …).
const cjk_candidates = if (@import("builtin").os.tag == .windows) [_][:0]const u8{
    "C:\\Windows\\Fonts\\YuGothM.ttc",
    "C:\\Windows\\Fonts\\meiryo.ttc",
    "C:\\Windows\\Fonts\\msgothic.ttc",
} else [_][:0]const u8{
    "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
    "/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc",
    "/usr/share/fonts/opentype/noto/NotoSansCJKjp-Regular.otf",
    "/usr/share/fonts/truetype/noto/NotoSansCJK-Regular.ttc",
    "/usr/share/fonts/OTF/NotoSansCJK-Regular.ttc",
    "/usr/share/fonts/truetype/fonts-japanese-gothic.ttf",
    "/usr/share/fonts/opentype/ipafont-gothic/ipag.ttf",
    "/usr/share/fonts/truetype/vlgothic/VL-Gothic-Regular.ttf",
    "/System/Library/Fonts/ヒラギノ角ゴシック W4.ttc",
};

/// Set from the environment (ZIGMOL_NO_CJK) before the UI starts; skips the system CJK fallback
/// (the bundled Japanese subset stays, so screenshots look the same on every machine).
pub var disable_cjk: bool = false;

fn findCjkFont() ?[:0]const u8 {
    if (disable_cjk) return null;
    for (cjk_candidates) |path| {
        std.Io.Dir.cwd().access(std.Options.debug_io, path, .{}) catch continue;
        return path;
    }
    return null;
}

/// The CJK font file (10-20 MB) is memory-mapped instead of read: only the pages
/// stb_truetype touches count toward RSS. Mapped once, shared by both merges.
var cjk_map: ?[]align(std.heap.page_size_min) u8 = null;

fn mapCjkFont(path: [:0]const u8) ?[]const u8 {
    if (cjk_map) |m| return m;
    if (@import("builtin").os.tag != .linux) {
        const data = std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, path, std.heap.page_allocator, .limited(64 << 20)) catch return null;
        cjk_map = @alignCast(data);
        return data;
    }
    const io = std.Options.debug_io;
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    const st = file.stat(io) catch return null;
    const mapped = std.posix.mmap(null, @intCast(st.size), .{ .READ = true }, .{ .TYPE = .PRIVATE }, file.handle, 0) catch return null;
    cjk_map = mapped;
    return mapped;
}

fn mergeFont(fonts: [*c]c.ImFontAtlas, path: [:0]const u8) void {
    const data = mapCjkFont(path) orelse return;
    mergeData(fonts, data);
}

fn mergeData(fonts: [*c]c.ImFontAtlas, data: []const u8) void {
    const cfg = c.ImFontConfig_ImFontConfig();
    cfg.*.MergeMode = true;
    cfg.*.FontDataOwnedByAtlas = false;
    _ = c.ImFontAtlas_AddFontFromMemoryTTF(fonts, @ptrCast(@constCast(data.ptr)), @intCast(data.len), 0, cfg, null);
}

pub const Ui = struct {
    ctx: *c.ImGuiContext,
    font_ui: [*c]c.ImFont,
    font_mono: [*c]c.ImFont,
    scale: f32,

    pub fn init(window: *const Window, gpu: *const Gpu, scale: f32) Error!Ui {
        const ctx = c.igCreateContext(null) orelse return error.ImGuiContext;
        errdefer c.igDestroyContext(ctx);

        io_shim.zm_io_configure();

        // Fonts: Noto Sans JP (Latin + Japanese) for UI text, JetBrains Mono for sequence/command/
        // log/terminal with the Japanese glyphs of the UI font merged in. Data is embedded in the
        // binary; the atlas must not try to free it.
        const cfg = c.ImFontConfig_ImFontConfig();
        cfg.*.FontDataOwnedByAtlas = false;
        const fonts = io_shim.zm_io_fonts();
        // the theme may name font files (fonts.ui / fonts.mono); they are read before this point
        const ui_ttf = theme.font_ui_data orelse bundled_ui_ttf;
        const mono_ttf = theme.font_mono_data orelse bundled_mono_ttf;
        // a system CJK font, when there is one, follows for the characters outside the subset
        const font_ui = c.ImFontAtlas_AddFontFromMemoryTTF(fonts, @ptrCast(@constCast(ui_ttf.ptr)), @intCast(ui_ttf.len), 0, cfg, null);
        if (font_ui == null) return error.ImGuiContext;
        const cjk = findCjkFont();
        if (cjk) |path| mergeFont(fonts, path);
        const font_mono = c.ImFontAtlas_AddFontFromMemoryTTF(fonts, @ptrCast(@constCast(mono_ttf.ptr)), @intCast(mono_ttf.len), 0, cfg, null);
        if (font_mono == null) return error.ImGuiContext;
        mergeData(fonts, ui_ttf);
        if (cjk) |path| {
            mergeFont(fonts, path);
            log.info("ui: Noto Sans JP + JetBrains Mono; other CJK glyphs from {s}", .{path});
        } else {
            log.info("ui: Noto Sans JP + JetBrains Mono (no system CJK font for other scripts)", .{});
        }
        // the icons: Material Icons Two Tone, drawn as text by widgets.icon at any size
        const font_icon = c.ImFontAtlas_AddFontFromMemoryTTF(fonts, @ptrCast(@constCast(icon_otf.ptr)), @intCast(icon_otf.len), 0, cfg, null);
        if (font_icon == null) return error.ImGuiContext;
        widgets.icon_font_ptr = font_icon;
        io_shim.zm_io_set_font_default(font_ui);

        const style = c.igGetStyle();
        theme.apply(style);
        style.*.FontSizeBase = theme.font_ui;
        applyScale(scale);

        if (!ImGui_ImplGlfw_InitForOther(window.handle, true)) return error.GlfwBackend;
        errdefer ImGui_ImplGlfw_Shutdown();
        io_shim.zm_io_install_ime(); // after the backend: it must not be replaced

        var info: WgpuInitInfo = .{ .device = gpu.device, .render_target_format = gpu.format };
        if (!ImGui_ImplWGPU_Init(&info)) return error.WgpuBackend;

        return .{ .ctx = ctx, .font_ui = font_ui, .font_mono = font_mono, .scale = scale };
    }

    pub fn deinit(self: *Ui) void {
        ImGui_ImplWGPU_Shutdown();
        ImGui_ImplGlfw_Shutdown();
        c.igDestroyContext(self.ctx);
        self.* = undefined;
    }

    pub fn setScale(self: *Ui, scale: f32) void {
        if (scale == self.scale) return;
        self.scale = scale;
        applyScale(scale);
    }

    /// Re-apply the palette to ImGui's own style (after theme.setTheme).
    pub fn applyTheme(self: *Ui) void {
        theme.apply(c.igGetStyle());
        applyScale(self.scale);
    }

    /// Style values are in framebuffer pixels: scale the few that are not pushed per window (tooltips).
    fn applyScale(scale: f32) void {
        const style = c.igGetStyle();
        style.*.FontScaleDpi = scale;
        style.*.WindowPadding = .{ .x = 10 * scale, .y = 7 * scale };
        style.*.WindowRounding = theme.tooltip_rounding * scale; // tooltips; other windows push 0
        style.*.HoverDelayNormal = 0.5; // icon tooltips appear after half a second
        style.*.HoverDelayShort = 0.15;
    }

    /// Backend part of the frame start (reads the real mouse / keyboard into ImGui's queue).
    pub fn newFrameBackend(_: *Ui) void {
        ImGui_ImplWGPU_NewFrame();
        ImGui_ImplGlfw_NewFrame();
    }

    /// ImGui part of the frame start; events queued after `newFrameBackend` (test hooks) win.
    pub fn newFrame(_: *Ui) void {
        c.igNewFrame();
    }

    pub fn render(_: *Ui, pass: c.WGPURenderPassEncoder) void {
        c.igRender();
        ImGui_ImplWGPU_RenderDrawData(c.igGetDrawData(), pass);
    }

    /// True when ImGui wants the mouse (hovering a panel); the 3D view ignores it then.
    pub fn wantsMouse(_: *const Ui) bool {
        return io_shim.zm_io_want_capture_mouse();
    }
};
