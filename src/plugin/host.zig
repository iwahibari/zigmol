//! Host API v1 exposed to WASM plugins (docs/SPEC.md §9), import module "zigmol".
//! Every native runs on the plugin's worker thread and hops to the main thread
//! through the bridge for anything that touches the scene, so a plugin never
//! races the renderer and never blocks it for long.
const std = @import("std");
const c = @import("c");
const runtime = @import("runtime.zig");
const manifest = @import("manifest.zig");
const Permission = manifest.Permission;
const log = @import("../log.zig");
const structure = @import("../core/structure.zig");

pub const api_version: u32 = 1;

/// Levels for zm_log.
pub const LogLevel = enum(i32) { info = 0, warn = 1, err = 2 };

/// Atom info fields for zm_read_atom_info.
pub const Field = enum(i32) {
    element = 0, // u8 per atom
    residue_index = 1, // u32 per atom
    chain_index = 2, // u32 per atom
    bfactor = 3, // f32 per atom
    residue_seq = 4, // i32 per atom
    hetero = 5, // u8 per atom
    atom_name = 6, // [4]u8 per atom
    residue_name = 7, // [6]u8 per atom
    secondary_structure = 8, // u8 per atom (0 none, 1 helix, 2 strand)
};

pub const Geometry = enum(i32) { lines = 0, spheres = 1, triangles = 2 };

pub const Widget = union(enum) {
    label: []u8,
    button: struct { id: i32, label: []u8 },
    slider: struct { id: i32, label: []u8, min: f32, max: f32, value: f32 },
    table: []u8,

    pub fn deinit(w: *Widget, gpa: std.mem.Allocator) void {
        switch (w.*) {
            .label => |t| gpa.free(t),
            .button => |b| gpa.free(b.label),
            .slider => |s| gpa.free(s.label),
            .table => |t| gpa.free(t),
        }
    }
};

/// Plugin geometry drawn by the renderer (kinds packed as flat f32 lists).
pub const GeometryBatch = struct {
    kind: Geometry,
    data: []f32,
    color: u32,
};

/// What natives need from the host. Implemented by plugin/manager.zig; the
/// callbacks run on the main thread (the manager hops there via the bridge).
pub const HostVTable = struct {
    log: *const fn (plugin: *anyopaque, level: LogLevel, msg: []const u8) void,
    register_command: *const fn (plugin: *anyopaque, name: []const u8, desc: []const u8) i32,
    atom_count: *const fn (plugin: *anyopaque) usize,
    residue_count: *const fn (plugin: *anyopaque) usize,
    read_coords: *const fn (plugin: *anyopaque, out: []f32) usize,
    read_atom_info: *const fn (plugin: *anyopaque, field: Field, out: []u8) usize,
    read_selection: *const fn (plugin: *anyopaque, out: []u8) usize,
    write_colors: *const fn (plugin: *anyopaque, rgba: []const u32) usize,
    write_selection: *const fn (plugin: *anyopaque, flags: []const u8) usize,
    run_command: *const fn (plugin: *anyopaque, cmd: []const u8) i32,
    add_geometry: *const fn (plugin: *anyopaque, kind: Geometry, data: []const f32, color: u32) i32,
    clear_geometry: *const fn (plugin: *anyopaque) void,
    panel_clear: *const fn (plugin: *anyopaque) void,
    panel_add: *const fn (plugin: *anyopaque, widget: Widget) void,
    has_permission: *const fn (plugin: *anyopaque, p: Permission) bool,
};

/// Per-instance user data (set as WAMR custom data): the plugin and its host callbacks.
pub const Binding = struct {
    plugin: *anyopaque,
    vt: *const HostVTable,
    gpa: std.mem.Allocator,
};

fn binding(exec_env: c.wasm_exec_env_t) ?*Binding {
    const ud = runtime.userData(exec_env) orelse return null;
    return @ptrCast(@alignCast(ud));
}

fn need(b: *Binding, p: Permission, what: []const u8) bool {
    if (b.vt.has_permission(b.plugin, p)) return true;
    var buf: [128]u8 = undefined;
    b.vt.log(b.plugin, .err, std.fmt.bufPrint(&buf, "{s} needs permission '{s}' (declare it in plugin.toml)", .{ what, @tagName(p) }) catch "permission denied");
    return false;
}

/// A 4-byte-aligned `*~` buffer viewed as T (whole elements only).
fn words(comptime T: type, ptr: ?[*]u8, cap_bytes: u32) ?[]T {
    const buf = bytes(ptr, cap_bytes) orelse return null;
    if (buf.len == 0) return &.{};
    if (@intFromPtr(buf.ptr) % @alignOf(T) != 0) return null;
    const n = buf.len / @sizeOf(T);
    return @as([*]T, @ptrCast(@alignCast(buf.ptr)))[0..n];
}

/// `*~` arguments arrive as native pointers that WAMR already bounds-checked.
fn bytes(ptr: ?[*]u8, len: u32) ?[]u8 {
    if (len == 0) return &.{};
    return (ptr orelse return null)[0..len];
}

// ---------------------------------------------------------------- natives

fn zm_log(exec_env: c.wasm_exec_env_t, level: i32, msg: ?[*]u8, len: u32) callconv(.c) void {
    const b = binding(exec_env) orelse return;
    const text = bytes(msg, len) orelse return;
    b.vt.log(b.plugin, std.enums.fromInt(LogLevel, level) orelse .info, text);
}

fn zm_register_command(exec_env: c.wasm_exec_env_t, name: ?[*]u8, nlen: u32, desc: ?[*]u8, dlen: u32) callconv(.c) i32 {
    const b = binding(exec_env) orelse return -1;
    const n = bytes(name, nlen) orelse return -1;
    const d = bytes(desc, dlen) orelse return -1;
    return b.vt.register_command(b.plugin, n, d);
}

fn zm_api_version(_: c.wasm_exec_env_t) callconv(.c) i32 {
    return @intCast(api_version);
}

fn zm_atom_count(exec_env: c.wasm_exec_env_t) callconv(.c) i32 {
    const b = binding(exec_env) orelse return -1;
    if (!need(b, .read_atoms, "zm_atom_count")) return -1;
    return @intCast(@min(b.vt.atom_count(b.plugin), std.math.maxInt(i32)));
}

fn zm_residue_count(exec_env: c.wasm_exec_env_t) callconv(.c) i32 {
    const b = binding(exec_env) orelse return -1;
    if (!need(b, .read_atoms, "zm_residue_count")) return -1;
    return @intCast(@min(b.vt.residue_count(b.plugin), std.math.maxInt(i32)));
}

fn zm_read_coords(exec_env: c.wasm_exec_env_t, out: ?[*]u8, cap_bytes: u32) callconv(.c) i32 {
    const b = binding(exec_env) orelse return -1;
    if (!need(b, .read_atoms, "zm_read_coords")) return -1;
    const floats = words(f32, out, cap_bytes) orelse return -1;
    return @intCast(b.vt.read_coords(b.plugin, floats));
}

fn zm_read_atom_info(exec_env: c.wasm_exec_env_t, field: i32, out: ?[*]u8, cap_bytes: u32) callconv(.c) i32 {
    const b = binding(exec_env) orelse return -1;
    if (!need(b, .read_atoms, "zm_read_atom_info")) return -1;
    const f = std.enums.fromInt(Field, field) orelse return -1;
    const buf = bytes(out, cap_bytes) orelse return -1;
    return @intCast(b.vt.read_atom_info(b.plugin, f, buf));
}

fn zm_read_selection(exec_env: c.wasm_exec_env_t, out: ?[*]u8, cap_bytes: u32) callconv(.c) i32 {
    const b = binding(exec_env) orelse return -1;
    if (!need(b, .read_atoms, "zm_read_selection")) return -1;
    const buf = bytes(out, cap_bytes) orelse return -1;
    return @intCast(b.vt.read_selection(b.plugin, buf));
}

fn zm_write_colors(exec_env: c.wasm_exec_env_t, rgba: ?[*]u8, cap_bytes: u32) callconv(.c) i32 {
    const b = binding(exec_env) orelse return -1;
    if (!need(b, .write_colors, "zm_write_colors")) return -1;
    const colors = words(u32, rgba, cap_bytes) orelse return -1;
    return @intCast(b.vt.write_colors(b.plugin, colors));
}

fn zm_write_selection(exec_env: c.wasm_exec_env_t, flags: ?[*]u8, cap_bytes: u32) callconv(.c) i32 {
    const b = binding(exec_env) orelse return -1;
    if (!need(b, .write_selection, "zm_write_selection")) return -1;
    const buf = bytes(flags, cap_bytes) orelse return -1;
    return @intCast(b.vt.write_selection(b.plugin, buf));
}

fn zm_run_command(exec_env: c.wasm_exec_env_t, cmd: ?[*]u8, len: u32) callconv(.c) i32 {
    const b = binding(exec_env) orelse return -1;
    if (!need(b, .run_command, "zm_run_command")) return -1;
    const text = bytes(cmd, len) orelse return -1;
    return b.vt.run_command(b.plugin, text);
}

fn zm_add_geometry(exec_env: c.wasm_exec_env_t, kind: i32, data: ?[*]u8, cap_bytes: u32, color: u32) callconv(.c) i32 {
    const b = binding(exec_env) orelse return -1;
    if (!need(b, .add_geometry, "zm_add_geometry")) return -1;
    const k = std.enums.fromInt(Geometry, kind) orelse return -1;
    const floats = words(f32, data, cap_bytes) orelse return -1;
    return b.vt.add_geometry(b.plugin, k, floats, color);
}

fn zm_clear_geometry(exec_env: c.wasm_exec_env_t) callconv(.c) void {
    const b = binding(exec_env) orelse return;
    if (!need(b, .add_geometry, "zm_clear_geometry")) return;
    b.vt.clear_geometry(b.plugin);
}

fn zm_panel_clear(exec_env: c.wasm_exec_env_t) callconv(.c) void {
    const b = binding(exec_env) orelse return;
    if (!need(b, .panel, "zm_panel_clear")) return;
    b.vt.panel_clear(b.plugin);
}

fn zm_panel_label(exec_env: c.wasm_exec_env_t, text: ?[*]u8, len: u32) callconv(.c) void {
    const b = binding(exec_env) orelse return;
    if (!need(b, .panel, "zm_panel_label")) return;
    const t = bytes(text, len) orelse return;
    const owned = b.gpa.dupe(u8, t) catch return;
    b.vt.panel_add(b.plugin, .{ .label = owned });
}

fn zm_panel_button(exec_env: c.wasm_exec_env_t, id: i32, text: ?[*]u8, len: u32) callconv(.c) void {
    const b = binding(exec_env) orelse return;
    if (!need(b, .panel, "zm_panel_button")) return;
    const t = bytes(text, len) orelse return;
    const owned = b.gpa.dupe(u8, t) catch return;
    b.vt.panel_add(b.plugin, .{ .button = .{ .id = id, .label = owned } });
}

fn zm_panel_slider(exec_env: c.wasm_exec_env_t, id: i32, text: ?[*]u8, len: u32, min: f32, max: f32, value: f32) callconv(.c) void {
    const b = binding(exec_env) orelse return;
    if (!need(b, .panel, "zm_panel_slider")) return;
    const t = bytes(text, len) orelse return;
    const owned = b.gpa.dupe(u8, t) catch return;
    b.vt.panel_add(b.plugin, .{ .slider = .{ .id = id, .label = owned, .min = min, .max = max, .value = value } });
}

fn zm_panel_table(exec_env: c.wasm_exec_env_t, text: ?[*]u8, len: u32) callconv(.c) void {
    const b = binding(exec_env) orelse return;
    if (!need(b, .panel, "zm_panel_table")) return;
    const t = bytes(text, len) orelse return;
    const owned = b.gpa.dupe(u8, t) catch return;
    b.vt.panel_add(b.plugin, .{ .table = owned });
}

/// Symbol table handed to WAMR once (must live forever).
pub var natives = [_]c.NativeSymbol{
    .{ .symbol = "zm_log", .func_ptr = @ptrCast(@constCast(&zm_log)), .signature = "(i*~)", .attachment = null },
    .{ .symbol = "zm_register_command", .func_ptr = @ptrCast(@constCast(&zm_register_command)), .signature = "(*~*~)i", .attachment = null },
    .{ .symbol = "zm_api_version", .func_ptr = @ptrCast(@constCast(&zm_api_version)), .signature = "()i", .attachment = null },
    .{ .symbol = "zm_atom_count", .func_ptr = @ptrCast(@constCast(&zm_atom_count)), .signature = "()i", .attachment = null },
    .{ .symbol = "zm_residue_count", .func_ptr = @ptrCast(@constCast(&zm_residue_count)), .signature = "()i", .attachment = null },
    .{ .symbol = "zm_read_coords", .func_ptr = @ptrCast(@constCast(&zm_read_coords)), .signature = "(*~)i", .attachment = null },
    .{ .symbol = "zm_read_atom_info", .func_ptr = @ptrCast(@constCast(&zm_read_atom_info)), .signature = "(i*~)i", .attachment = null },
    .{ .symbol = "zm_read_selection", .func_ptr = @ptrCast(@constCast(&zm_read_selection)), .signature = "(*~)i", .attachment = null },
    .{ .symbol = "zm_write_colors", .func_ptr = @ptrCast(@constCast(&zm_write_colors)), .signature = "(*~)i", .attachment = null },
    .{ .symbol = "zm_write_selection", .func_ptr = @ptrCast(@constCast(&zm_write_selection)), .signature = "(*~)i", .attachment = null },
    .{ .symbol = "zm_run_command", .func_ptr = @ptrCast(@constCast(&zm_run_command)), .signature = "(*~)i", .attachment = null },
    .{ .symbol = "zm_add_geometry", .func_ptr = @ptrCast(@constCast(&zm_add_geometry)), .signature = "(i*~i)i", .attachment = null },
    .{ .symbol = "zm_clear_geometry", .func_ptr = @ptrCast(@constCast(&zm_clear_geometry)), .signature = "()", .attachment = null },
    .{ .symbol = "zm_panel_clear", .func_ptr = @ptrCast(@constCast(&zm_panel_clear)), .signature = "()", .attachment = null },
    .{ .symbol = "zm_panel_label", .func_ptr = @ptrCast(@constCast(&zm_panel_label)), .signature = "(*~)", .attachment = null },
    .{ .symbol = "zm_panel_button", .func_ptr = @ptrCast(@constCast(&zm_panel_button)), .signature = "(i*~)", .attachment = null },
    .{ .symbol = "zm_panel_slider", .func_ptr = @ptrCast(@constCast(&zm_panel_slider)), .signature = "(i*~fff)", .attachment = null },
    .{ .symbol = "zm_panel_table", .func_ptr = @ptrCast(@constCast(&zm_panel_table)), .signature = "(*~)", .attachment = null },
};
