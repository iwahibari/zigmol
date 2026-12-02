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
    const wamr_dep = b.dependency("wamr", .{});
    const cimgui_dep = b.dependency("cimgui", .{});
    // zsasa (MIT): solvent accessible surface area, used by `measure sasa`
    const zsasa_dep = b.dependency("zsasa", .{ .target = target, .optimize = optimize });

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
    tc.addIncludePath(wamr_dep.path("core/iwasm/include"));
    tc.defineCMacro("GLFW_INCLUDE_NONE", null);
    tc.defineCMacro("CIMGUI_DEFINE_ENUMS_AND_STRUCTS", null);
    const c_mod = tc.createModule();

    // ---- build-time options visible to the program
    const opts = b.addOptions();
    opts.addOption(bool, "imgui_demo", with_demo);
    opts.addOption([]const u8, "version", "0.5.6"); // keep in step with build.zig.zon (packaging/release.sh reads that)

    // ---- main executable
    const assets_mod = b.createModule(.{ .root_source_file = b.path("assets/assets.zig"), .target = target, .optimize = optimize });
    const fixtures_mod = b.createModule(.{ .root_source_file = b.path("tests/fixtures/fixtures.zig"), .target = target, .optimize = optimize });
    // AGENTS.md is embedded (chat system prompt, MCP instructions); @embedFile cannot leave the
    // module root, so stage it next to a one-line module.
    const agents_stage = b.addWriteFiles();
    _ = agents_stage.addCopyFile(b.path("AGENTS.md"), "AGENTS.md");
    const agents_root = agents_stage.add("agents_doc.zig", "pub const text = @embedFile(\"AGENTS.md\");\n");
    const agents_mod = b.createModule(.{ .root_source_file = agents_root, .target = target, .optimize = optimize });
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
            .{ .name = "agents_doc", .module = agents_mod },
            .{ .name = "zsasa", .module = zsasa_dep.module("zsasa") },
        },
    });
    exe_mod.addIncludePath(cimgui_dep.path(""));
    exe_mod.addCSourceFiles(.{ .files = &.{"src/ui/imgui_io.c"}, .flags = &.{ "-std=c11", "-fno-sanitize=undefined" } });
    // SDF font atlas builder: compiles stb_truetype from the imgui package (imstb_truetype.h).
    exe_mod.addIncludePath(imgui_dep.path(""));
    exe_mod.addCSourceFiles(.{ .files = &.{"src/render/sdf_font.c"}, .flags = &.{ "-std=c11", "-fno-sanitize=undefined" } });
    exe_mod.linkLibrary(glfw);
    exe_mod.linkLibrary(imgui);
    exe_mod.linkLibrary(buildWamr(b, target, optimize, wamr_dep));
    linkWgpu(exe_mod, wgpu, os);
    linkPlatformLibs(exe_mod, os);

    // release binaries ship without debug info (SPEC §10: distribution under 25 MB)
    if (optimize == .fast or optimize == .small) exe_mod.strip = true;
    const exe = b.addExecutable(.{ .name = "zigmol", .root_module = exe_mod, .win32_manifest = if (os == .windows) b.path("assets/icons/zigmol.manifest") else null });
    if (os == .windows) {
        // a GUI app (no console window; main attaches to the parent's console for CLI use) with the icon
        exe.subsystem = .windows;
        exe_mod.addWin32ResourceFile(.{ .file = b.path("assets/icons/zigmol.rc") });
    }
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

    const desktop_step = b.step("desktop", "Linux: install the desktop entry and icons for this build into ~/.local/share");
    const desktop_run = b.addRunArtifact(exe);
    desktop_run.addArgs(&.{"--install-desktop"});
    desktop_run.has_side_effects = true;
    desktop_run.stdio = .inherit;
    desktop_step.dependOn(&desktop_run.step);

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

    // ---- sample WASM plugins (zig build plugins → zig-out/plugins/<name>/)
    const plugins_step = b.step("plugins", "Build the sample WASM plugins into zig-out/plugins");
    const wasm_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });
    const sdk_mod = b.createModule(.{ .root_source_file = b.path("sdk/zig/zigmol.zig"), .target = wasm_target, .optimize = .small });
    for ([_][]const u8{ "hello", "contact-map" }) |name| {
        const pmod = b.createModule(.{
            .root_source_file = b.path(b.fmt("plugins/{s}/main.zig", .{name})),
            .target = wasm_target,
            .optimize = .small,
            .imports = &.{.{ .name = "zigmol", .module = sdk_mod }},
        });
        const wasm = b.addExecutable(.{ .name = "plugin", .root_module = pmod });
        wasm.entry = .disabled;
        wasm.rdynamic = true;
        const install_wasm = b.addInstallFile(wasm.getEmittedBin(), b.fmt("plugins/{s}/plugin.wasm", .{name}));
        const install_toml = b.addInstallFile(b.path(b.fmt("plugins/{s}/plugin.toml", .{name})), b.fmt("plugins/{s}/plugin.toml", .{name}));
        plugins_step.dependOn(&install_wasm.step);
        plugins_step.dependOn(&install_toml.step);
    }

    const bench_step = b.step("bench", "Run load/render benchmarks (1crn, 4hhb, 1aon, 3j3q; 1aon trajectory playback)");
    for ([_][]const u8{ "1crn", "4hhb", "1aon", "3j3q" }) |id| {
        const run = b.addRunArtifact(exe);
        run.addArgs(&.{ id, "--bench", "--no-libdecor" });
        run.stdio = .inherit;
        bench_step.dependOn(&run.step);
    }
    // trajectory playback (M7): 100 synthetic frames of 1aon (58k atoms), default style and lines
    for ([_][]const []const u8{ &.{ "1aon", "--bench", "--bench-frames", "100", "--no-libdecor" }, &.{ "1aon", "--bench", "--bench-frames", "100", "--repr", "lines", "--no-libdecor" } }) |argv| {
        const run = b.addRunArtifact(exe);
        run.addArgs(argv);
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
            // zigmol's compositor move/resize helper uses GLFW's internal headers (pinned 3.4)
            mod.addIncludePath(dep.path("src"));
            mod.addCSourceFiles(.{
                .files = &.{"src/platform/glfw_wl.c"},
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
            // zigmol's custom frame (OS-driven move/resize, snap, shadow without an OS title bar)
            mod.addCSourceFiles(.{
                .files = &.{"src/platform/win32_frame.c"},
                .flags = &.{ "-std=c11", "-DUNICODE", "-D_UNICODE", "-fno-sanitize=undefined" },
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

/// WAMR (wasm-micro-runtime) as a static library: classic interpreter, builtin libc,
/// no WASI/AOT/JIT, software bounds checks (no signal handlers), instruction metering
/// so a plugin that loops forever is stopped (SPEC §9).
fn buildWamr(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize, dep: *std.Build.Dependency) *std.Build.Step.Compile {
    const os = target.result.os.tag;
    const mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .link_libcpp = os == .windows });
    const lib = b.addLibrary(.{ .name = "iwasm", .root_module = mod, .linkage = .static });
    var flags: std.ArrayList([]const u8) = .empty;
    flags.appendSlice(b.allocator, &.{
        "-std=gnu99",
        "-fno-sanitize=undefined",
        "-DWASM_ENABLE_INTERP=1",
        "-DWASM_ENABLE_FAST_INTERP=0",
        "-DWASM_ENABLE_LIBC_BUILTIN=1",
        "-DWASM_ENABLE_BULK_MEMORY=1",
        "-DWASM_ENABLE_REF_TYPES=1",
        "-DWASM_DISABLE_HW_BOUND_CHECK=1",
        "-DWASM_ENABLE_INSTRUCTION_METERING=1",
        "-DWASM_ENABLE_SIMD=0",
        "-DWASM_ENABLE_AOT=0",
        "-DBH_MALLOC=wasm_runtime_malloc",
        "-DBH_FREE=wasm_runtime_free",
        "-DWASM_HAVE_MREMAP=0",
    }) catch @panic("oom");
    switch (os) {
        .linux => flags.appendSlice(b.allocator, &.{ "-DBH_PLATFORM_LINUX", "-D_GNU_SOURCE" }) catch @panic("oom"),
        .windows => flags.appendSlice(b.allocator, &.{ "-DBH_PLATFORM_WINDOWS", "-DHAVE_STRUCT_TIMESPEC", "-D_WINSOCK_DEPRECATED_NO_WARNINGS" }) catch @panic("oom"),
        else => unreachable,
    }
    inline for (.{ "core/iwasm/include", "core/shared/utils", "core/shared/utils/uncommon", "core/shared/platform/include", "core/shared/mem-alloc", "core/iwasm/common", "core/iwasm/interpreter", "core/iwasm/libraries/libc-builtin" }) |inc| mod.addIncludePath(dep.path(inc));
    mod.addIncludePath(dep.path(if (os == .windows) "core/shared/platform/windows" else "core/shared/platform/linux"));
    const common = [_][]const u8{
        "core/iwasm/common/wasm_application.c",
        "core/iwasm/common/wasm_blocking_op.c",
        "core/iwasm/common/wasm_c_api.c",
        "core/iwasm/common/wasm_exec_env.c",
        "core/iwasm/common/wasm_loader_common.c",
        "core/iwasm/common/wasm_memory.c",
        "core/iwasm/common/wasm_native.c",
        "core/iwasm/common/wasm_runtime_common.c",
        "core/iwasm/common/wasm_shared_memory.c",
        "core/iwasm/interpreter/wasm_interp_classic.c",
        "core/iwasm/interpreter/wasm_loader.c",
        "core/iwasm/interpreter/wasm_runtime.c",
        "core/iwasm/libraries/libc-builtin/libc_builtin_wrapper.c",
        "core/shared/mem-alloc/mem_alloc.c",
        "core/shared/mem-alloc/ems/ems_alloc.c",
        "core/shared/mem-alloc/ems/ems_gc.c",
        "core/shared/mem-alloc/ems/ems_hmu.c",
        "core/shared/mem-alloc/ems/ems_kfc.c",
        "core/shared/utils/bh_assert.c",
        "core/shared/utils/bh_bitmap.c",
        "core/shared/utils/bh_common.c",
        "core/shared/utils/bh_hashmap.c",
        "core/shared/utils/bh_leb128.c",
        "core/shared/utils/bh_list.c",
        "core/shared/utils/bh_log.c",
        "core/shared/utils/bh_queue.c",
        "core/shared/utils/bh_vector.c",
        "core/shared/utils/runtime_timer.c",
        "core/shared/platform/common/memory/mremap.c",
    };
    const linux_src = [_][]const u8{
        "core/shared/platform/linux/platform_init.c",
        "core/shared/platform/common/posix/posix_blocking_op.c",
        "core/shared/platform/common/posix/posix_malloc.c",
        "core/shared/platform/common/posix/posix_memmap.c",
        "core/shared/platform/common/posix/posix_sleep.c",
        "core/shared/platform/common/posix/posix_thread.c",
        "core/shared/platform/common/posix/posix_time.c",
    };
    const windows_src = [_][]const u8{
        "core/shared/platform/windows/platform_init.c",
        "core/shared/platform/windows/win_clock.c",
        "core/shared/platform/windows/win_malloc.c",
        "core/shared/platform/windows/win_memmap.c",
        "core/shared/platform/windows/win_socket.c",
        "core/shared/platform/windows/win_thread.c",
        "core/shared/platform/windows/win_time.c",
        "core/shared/platform/windows/win_util.c",
    };
    mod.addCSourceFiles(.{ .root = dep.path(""), .files = &common, .flags = flags.items });
    // native-call trampoline: the generic C version truncates pointers on 64-bit, so use the assembly one
    const arch = target.result.cpu.arch;
    const invoke: []const u8 = switch (arch) {
        .x86_64 => if (os == .windows) "core/iwasm/common/arch/invokeNative_mingw_x64.s" else "core/iwasm/common/arch/invokeNative_em64.s",
        .aarch64 => "core/iwasm/common/arch/invokeNative_aarch64.s",
        .x86 => "core/iwasm/common/arch/invokeNative_ia32.s",
        else => @panic("zigmol: unsupported CPU architecture for WAMR"),
    };
    mod.addAssemblyFile(dep.path(invoke));
    switch (os) {
        .linux => mod.addCSourceFiles(.{ .root = dep.path(""), .files = &linux_src, .flags = flags.items }),
        .windows => {
            mod.addCSourceFiles(.{ .root = dep.path(""), .files = &windows_src, .flags = flags.items });
            var cxx: std.ArrayList([]const u8) = .empty;
            cxx.appendSlice(b.allocator, flags.items[1..]) catch @panic("oom");
            cxx.append(b.allocator, "-std=c++17") catch @panic("oom");
            mod.addCSourceFiles(.{ .root = dep.path(""), .files = &.{"core/shared/platform/windows/win_atomic.cpp"}, .flags = cxx.items });
        },
        else => unreachable,
    }
    return lib;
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
            mod.linkSystemLibrary("comdlg32", .{}); // native file dialog
            mod.linkSystemLibrary("dwmapi", .{}); // custom frame keeps the DWM shadow
            mod.linkSystemLibrary("advapi32", .{}); // registry: accessibility text scale
            mod.linkSystemLibrary("imm32", .{}); // IME composition window at the caret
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
