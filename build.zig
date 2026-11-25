//! zigmol build script.
//!
//! Targets: x86_64-linux (X11 + Wayland, Vulkan via wgpu-native) and
//! x86_64-windows (Win32, D3D12/Vulkan via wgpu-native).
//!
//! Steps:
//!   zig build            build + install zigmol
//!   zig build run        run zigmol (pass args after --)
//!   zig build test       unit tests
//!   zig build bench      benchmarks (M1+)
//!   zig build spike      GPU layer spike binaries (wgpu-native vs sokol_gfx)
//!   zig build check      compile everything without installing (used by CI)
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const os = target.result.os.tag;

    const with_demo = b.option(bool, "imgui-demo", "Compile the Dear ImGui demo window (dev aid)") orelse (optimize == .debug);

    const glfw_dep = b.dependency("glfw", .{});
    const imgui_dep = b.dependency("imgui", .{});
    const cimgui_dep = b.dependency("cimgui", .{});

    // Prebuilt wgpu-native, fetched lazily per host OS.
    const wgpu_dep: ?*std.Build.Dependency = switch (os) {
        .linux => b.lazyDependency("wgpu_native_linux_x86_64", .{}),
        .windows => b.lazyDependency("wgpu_native_windows_x86_64", .{}),
        else => {
            std.debug.print("zigmol: unsupported target OS {s} (supported: linux, windows)\n", .{@tagName(os)});
            return;
        },
    };
    // When a lazy dependency is missing, the build runner re-invokes us after fetching.
    const wgpu = wgpu_dep orelse return;

    const glfw = buildGlfw(b, target, optimize, glfw_dep);
    const imgui = buildImgui(b, target, optimize, imgui_dep, cimgui_dep, glfw_dep, wgpu, with_demo);

    // ---- translate-c module exposing GLFW + WebGPU + cimgui as `@import("c")`
    const tc = b.addTranslateC(.{
        .root_source_file = b.path("src/platform/c.h"),
        .target = target,
        .optimize = optimize,
    });
    tc.addIncludePath(glfw_dep.path("include"));
    tc.addIncludePath(wgpu.path("include"));
    tc.addIncludePath(cimgui_dep.path(""));
    tc.defineCMacro("GLFW_INCLUDE_NONE", null);
    tc.defineCMacro("CIMGUI_DEFINE_ENUMS_AND_STRUCTS", null);
    const c_mod = tc.createModule();

    // ---- build-time options visible to the program
    const opts = b.addOptions();
    opts.addOption(bool, "imgui_demo", with_demo);
    opts.addOption([]const u8, "version", "0.0.1");

    // ---- main executable
    const assets_mod = b.createModule(.{ .root_source_file = b.path("assets/assets.zig"), .target = target, .optimize = optimize });
    const fixtures_mod = b.createModule(.{ .root_source_file = b.path("tests/fixtures/fixtures.zig"), .target = target, .optimize = optimize });
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
        .imports = &.{
            .{ .name = "c", .module = c_mod },
            .{ .name = "build_options", .module = opts.createModule() },
            .{ .name = "assets", .module = assets_mod },
            .{ .name = "fixtures", .module = fixtures_mod },
        },
    });
    exe_mod.addIncludePath(cimgui_dep.path(""));
    exe_mod.addCSourceFiles(.{ .files = &.{"src/ui/imgui_io.c"}, .flags = &.{ "-std=c11", "-fno-sanitize=undefined" } });
    // SDF font atlas builder: compiles stb_truetype from the imgui package (imstb_truetype.h).
    exe_mod.addIncludePath(imgui_dep.path(""));
    exe_mod.addCSourceFiles(.{ .files = &.{"src/render/sdf_font.c"}, .flags = &.{ "-std=c11", "-fno-sanitize=undefined" } });
    exe_mod.linkLibrary(glfw);
    exe_mod.linkLibrary(imgui);
    linkWgpu(exe_mod, wgpu, os);
    linkPlatformLibs(exe_mod, os);

    // release binaries ship without debug info (SPEC §10: distribution under 25 MB)
    if (optimize == .fast or optimize == .small) exe_mod.strip = true;
    const exe = b.addExecutable(.{ .name = "zigmol", .root_module = exe_mod });
    b.installArtifact(exe);

    const run_step = b.step("run", "Run zigmol");
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    run_step.dependOn(&run_cmd.step);

    // ---- unit tests
    const test_step = b.step("test", "Run unit tests");
    const test_filter = b.option([]const u8, "test-filter", "Run only tests whose name contains this text");
    const exe_tests = b.addTest(.{ .root_module = exe_mod, .filters = if (test_filter) |f| &.{f} else &.{} });
    test_step.dependOn(&b.addRunArtifact(exe_tests).step);

    // ---- check step: compile everything without running (CI / editor)
    const check_step = b.step("check", "Compile all artifacts without installing");
    check_step.dependOn(&exe.step);

    // ---- GPU layer spike (M0): wgpu-native vs sokol_gfx minimal windows
    buildSpikes(b, target, optimize, glfw, glfw_dep, wgpu, c_mod, check_step);

    // ---- bench: open the four reference structures (SPEC §10) in --bench mode.
    // Use `zig build bench -Doptimize=ReleaseFast`; entries are fetched from RCSB into the cache on first use.
    const docs_step = b.step("docs", "Regenerate docs/commands.md from the command registry");
    const docs_run = b.addRunArtifact(exe);
    docs_run.addArgs(&.{ "--write-commands-doc", "docs/commands.md" });
    docs_run.has_side_effects = true;
    docs_step.dependOn(&docs_run.step);

    const golden_step = b.step("golden", "Render tests/golden/cases.txt headless and compare with the reference PNGs");
    const golden_run = b.addRunArtifact(exe);
    golden_run.addArgs(&.{ "--golden", "tests/golden" });
    golden_run.has_side_effects = true;
    golden_step.dependOn(&golden_run.step);
    const golden_update = b.step("golden-update", "Rewrite the golden reference PNGs from the current renderer");
    const golden_update_run = b.addRunArtifact(exe);
    golden_update_run.addArgs(&.{ "--golden", "tests/golden", "--update-golden" });
    golden_update_run.has_side_effects = true;
    golden_update.dependOn(&golden_update_run.step);

    const bench_step = b.step("bench", "Run load/render benchmarks (1crn, 4hhb, 1aon, 3j3q)");
    for ([_][]const u8{ "1crn", "4hhb", "1aon", "3j3q" }) |id| {
        const run = b.addRunArtifact(exe);
        run.addArgs(&.{ id, "--bench", "--no-libdecor" });
        run.stdio = .inherit;
        bench_step.dependOn(&run.step);
    }
}

/// Include directory with X11/Wayland/xkbcommon/GL headers so the Linux build
/// does not depend on -dev packages being installed (CI and fresh machines).
fn linuxSdkInclude(b: *std.Build) std.Build.LazyPath {
    return b.path("vendor/linux-sdk/include");
}

fn buildGlfw(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    dep: *std.Build.Dependency,
) *std.Build.Step.Compile {
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addIncludePath(dep.path("include"));

    const common = [_][]const u8{
        "context.c",        "init.c",      "input.c",         "monitor.c",
        "platform.c",       "vulkan.c",    "window.c",        "egl_context.c",
        "osmesa_context.c", "null_init.c", "null_joystick.c", "null_monitor.c",
        "null_window.c",
    };
    switch (target.result.os.tag) {
        .linux => {
            mod.addIncludePath(linuxSdkInclude(b));
            mod.addIncludePath(b.path("vendor/glfw-wayland"));
            mod.addCSourceFiles(.{
                .root = dep.path("src"),
                .files = &(common ++ [_][]const u8{
                    "posix_module.c",   "posix_poll.c",  "posix_thread.c", "posix_time.c",
                    "linux_joystick.c", "xkb_unicode.c", "x11_init.c",     "x11_monitor.c",
                    "x11_window.c",     "glx_context.c", "wl_init.c",      "wl_monitor.c",
                    "wl_window.c",
                }),
                .flags = &.{ "-std=c99", "-D_GLFW_X11", "-D_GLFW_WAYLAND", "-D_DEFAULT_SOURCE", "-fno-sanitize=undefined" },
            });
        },
        .windows => {
            mod.addCSourceFiles(.{
                .root = dep.path("src"),
                .files = &(common ++ [_][]const u8{
                    "win32_init.c",   "win32_joystick.c", "win32_module.c", "win32_monitor.c",
                    "win32_thread.c", "win32_time.c",     "win32_window.c", "wgl_context.c",
                }),
                .flags = &.{ "-std=c99", "-D_GLFW_WIN32", "-DUNICODE", "-D_UNICODE", "-fno-sanitize=undefined" },
            });
        },
        else => unreachable,
    }
    return b.addLibrary(.{ .name = "glfw", .root_module = mod, .linkage = .static });
}

fn buildImgui(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    imgui_dep: *std.Build.Dependency,
    cimgui_dep: *std.Build.Dependency,
    glfw_dep: *std.Build.Dependency,
    wgpu: *std.Build.Dependency,
    with_demo: bool,
) *std.Build.Step.Compile {
    // cimgui.cpp includes "./imgui/imgui.h", so stage imgui + cimgui into one tree.
    const stage = b.addWriteFiles();
    _ = stage.addCopyDirectory(imgui_dep.path(""), "imgui", .{ .include_extensions = &.{ ".h", ".cpp" } });
    _ = stage.addCopyFile(cimgui_dep.path("cimgui.cpp"), "cimgui.cpp");
    _ = stage.addCopyFile(cimgui_dep.path("cimgui.h"), "cimgui.h");

    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
    });
    const flags = [_][]const u8{
        "-std=c++17",
        "-fno-exceptions",
        "-fno-rtti",
        "-fno-sanitize=undefined",
        "-DIMGUI_IMPL_API=extern \"C\"",
        "-DIMGUI_IMPL_WEBGPU_BACKEND_WGPU",
        "-DIMGUI_DISABLE_OBSOLETE_FUNCTIONS",
        "-DIMGUI_DISABLE_DEFAULT_SHELL_FUNCTIONS",
    };
    mod.addIncludePath(stage.getDirectory());
    mod.addIncludePath(stage.getDirectory().path(b, "imgui"));
    mod.addIncludePath(stage.getDirectory().path(b, "imgui/backends"));
    mod.addIncludePath(glfw_dep.path("include"));
    mod.addIncludePath(wgpu.path("include"));
    if (target.result.os.tag == .linux) mod.addIncludePath(linuxSdkInclude(b));

    // imgui_demo.cpp is always compiled: without the demo it provides the empty
    // stubs that cimgui.cpp references (IMGUI_DISABLE_DEMO_WINDOWS).
    const files = [_][]const u8{
        "imgui/imgui.cpp",
        "imgui/imgui_draw.cpp",
        "imgui/imgui_tables.cpp",
        "imgui/imgui_widgets.cpp",
        "imgui/imgui_demo.cpp",
        "imgui/backends/imgui_impl_glfw.cpp",
        "imgui/backends/imgui_impl_wgpu.cpp",
        "cimgui.cpp",
    };
    const demo_flag = [_][]const u8{"-DIMGUI_DISABLE_DEMO_WINDOWS"};
    mod.addCSourceFiles(.{
        .root = stage.getDirectory(),
        .files = &files,
        .flags = if (with_demo) &flags else &(flags ++ demo_flag),
    });
    return b.addLibrary(.{ .name = "imgui", .root_module = mod, .linkage = .static });
}

fn linkWgpu(mod: *std.Build.Module, wgpu: *std.Build.Dependency, os: std.Target.Os.Tag) void {
    mod.addObjectFile(wgpu.path("lib/libwgpu_native.a"));
    // The Rust static library needs an unwinder; Zig bundles libunwind for both OSes.
    mod.linkSystemLibrary("unwind", .{});
    switch (os) {
        .linux => {
            mod.linkSystemLibrary("m", .{});
            mod.linkSystemLibrary("dl", .{});
            mod.linkSystemLibrary("pthread", .{});
        },
        .windows => {
            for ([_][]const u8{
                "ws2_32",  "userenv", "bcrypt",   "ntdll",    "d3dcompiler_47", "opengl32",
                "propsys", "ole32",   "oleaut32", "advapi32", "kernel32",       "user32",
                "gdi32",   "shell32", "uuid",
            }) |lib| mod.linkSystemLibrary(lib, .{});
        },
        else => unreachable,
    }
}

fn linkPlatformLibs(mod: *std.Build.Module, os: std.Target.Os.Tag) void {
    switch (os) {
        .linux => {
            // GLFW 3.4 loads X11/Wayland libraries at runtime (dlopen); only libc extras here.
            mod.linkSystemLibrary("m", .{});
            mod.linkSystemLibrary("dl", .{});
            mod.linkSystemLibrary("pthread", .{});
            mod.linkSystemLibrary("rt", .{});
        },
        .windows => {
            for ([_][]const u8{ "gdi32", "user32", "shell32", "ole32", "uuid", "advapi32", "kernel32" }) |lib|
                mod.linkSystemLibrary(lib, .{});
        },
        else => unreachable,
    }
}

fn buildSpikes(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    glfw: *std.Build.Step.Compile,
    glfw_dep: *std.Build.Dependency,
    wgpu: *std.Build.Dependency,
    c_mod: *std.Build.Module,
    check_step: *std.Build.Step,
) void {
    const os = target.result.os.tag;
    const spike_step = b.step("spike", "Build GPU layer spike binaries (bench/spike)");
    _ = glfw_dep;

    // --- wgpu-native spike: GLFW window + clear + present
    const wgpu_mod = b.createModule(.{
        .root_source_file = b.path("bench/spike/wgpu_spike.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "c", .module = c_mod }},
    });
    wgpu_mod.linkLibrary(glfw);
    linkWgpu(wgpu_mod, wgpu, os);
    linkPlatformLibs(wgpu_mod, os);
    const wgpu_exe = b.addExecutable(.{ .name = "spike-wgpu", .root_module = wgpu_mod });
    spike_step.dependOn(&b.addInstallArtifact(wgpu_exe, .{}).step);
    check_step.dependOn(&wgpu_exe.step);

    // --- sokol spike: sokol_app + sokol_gfx (GL on Linux, D3D11 on Windows)
    if (b.lazyDependency("sokol", .{})) |sokol_dep| {
        const sokol_tc = b.addTranslateC(.{
            .root_source_file = b.path("bench/spike/sokol.h"),
            .target = target,
            .optimize = optimize,
        });
        sokol_tc.addIncludePath(sokol_dep.path(""));
        const sokol_c = sokol_tc.createModule();

        const sokol_mod = b.createModule(.{
            .root_source_file = b.path("bench/spike/sokol_spike.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "sokol", .module = sokol_c }},
        });
        sokol_mod.addIncludePath(sokol_dep.path(""));
        switch (os) {
            .linux => {
                sokol_mod.addIncludePath(linuxSdkInclude(b));
                sokol_mod.addCSourceFiles(.{
                    .root = b.path("bench/spike"),
                    .files = &.{"sokol_impl.c"},
                    .flags = &.{ "-std=c11", "-D_GNU_SOURCE", "-DSOKOL_GLCORE", "-fno-sanitize=undefined" },
                });
                // sokol_app calls Xi/Xcursor directly (GLFW dlopens them). Spike only:
                // link the versioned shared objects so no -dev symlinks are required.
                sokol_mod.linkSystemLibrary("X11", .{});
                sokol_mod.linkSystemLibrary("GL", .{});
                sokol_mod.addObjectFile(.{ .cwd_relative = "/usr/lib/x86_64-linux-gnu/libXi.so.6" });
                sokol_mod.addObjectFile(.{ .cwd_relative = "/usr/lib/x86_64-linux-gnu/libXcursor.so.1" });
                sokol_mod.linkSystemLibrary("m", .{});
                sokol_mod.linkSystemLibrary("dl", .{});
                sokol_mod.linkSystemLibrary("pthread", .{});
            },
            .windows => {
                sokol_mod.addCSourceFiles(.{
                    .root = b.path("bench/spike"),
                    .files = &.{"sokol_impl.c"},
                    .flags = &.{ "-std=c11", "-DSOKOL_D3D11", "-fno-sanitize=undefined" },
                });
                for ([_][]const u8{ "kernel32", "user32", "shell32", "gdi32", "dxgi", "d3d11", "ole32" }) |lib|
                    sokol_mod.linkSystemLibrary(lib, .{});
            },
            else => unreachable,
        }
        const sokol_exe = b.addExecutable(.{ .name = "spike-sokol", .root_module = sokol_mod });
        spike_step.dependOn(&b.addInstallArtifact(sokol_exe, .{}).step);
        check_step.dependOn(&sokol_exe.step);
    }
}
