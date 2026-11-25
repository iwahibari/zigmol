//! zigmol plugin SDK for Zig (host API v1, docs/SPEC.md §9).
//! Build your plugin for wasm32-freestanding and export `zm_init`, `zm_run`
//! and (optionally) `zm_event`; see plugins/hello/main.zig.
const std = @import("std");

pub const api_version: i32 = 1;

// ---- raw imports (module "zigmol")
pub extern "zigmol" fn zm_log(level: i32, msg: [*]const u8, len: i32) void;
pub extern "zigmol" fn zm_register_command(name: [*]const u8, nlen: i32, desc: [*]const u8, dlen: i32) i32;
pub extern "zigmol" fn zm_api_version() i32;
pub extern "zigmol" fn zm_atom_count() i32;
pub extern "zigmol" fn zm_residue_count() i32;
pub extern "zigmol" fn zm_read_coords(out: [*]f32, cap_bytes: i32) i32;
pub extern "zigmol" fn zm_read_atom_info(field: i32, out: [*]u8, cap_bytes: i32) i32;
pub extern "zigmol" fn zm_read_selection(out: [*]u8, cap_bytes: i32) i32;
pub extern "zigmol" fn zm_write_colors(rgba: [*]const u32, cap_bytes: i32) i32;
pub extern "zigmol" fn zm_write_selection(flags: [*]const u8, cap_bytes: i32) i32;
pub extern "zigmol" fn zm_run_command(cmd: [*]const u8, len: i32) i32;
pub extern "zigmol" fn zm_add_geometry(kind: i32, data: [*]const f32, cap_bytes: i32, color: u32) i32;
pub extern "zigmol" fn zm_clear_geometry() void;
pub extern "zigmol" fn zm_panel_clear() void;
pub extern "zigmol" fn zm_panel_label(text: [*]const u8, len: i32) void;
pub extern "zigmol" fn zm_panel_button(id: i32, label: [*]const u8, len: i32) void;
pub extern "zigmol" fn zm_panel_slider(id: i32, label: [*]const u8, len: i32, min: f32, max: f32, value: f32) void;
pub extern "zigmol" fn zm_panel_table(text: [*]const u8, len: i32) void;

pub const Level = enum(i32) { info = 0, warn = 1, err = 2 };
pub const Field = enum(i32) { element = 0, residue_index = 1, chain_index = 2, bfactor = 3, residue_seq = 4, hetero = 5, atom_name = 6, residue_name = 7, secondary_structure = 8 };
pub const Geometry = enum(i32) { lines = 0, spheres = 1, triangles = 2 };

// ---- helpers
pub fn log(msg: []const u8) void {
    zm_log(@intFromEnum(Level.info), msg.ptr, @intCast(msg.len));
}
pub fn warn(msg: []const u8) void {
    zm_log(@intFromEnum(Level.warn), msg.ptr, @intCast(msg.len));
}
pub fn logf(buf: []u8, comptime fmt: []const u8, args: anytype) void {
    const s = std.fmt.bufPrint(buf, fmt, args) catch return;
    log(s);
}
/// Register a command; returns its index (passed back to zm_run).
pub fn registerCommand(name: []const u8, desc: []const u8) i32 {
    return zm_register_command(name.ptr, @intCast(name.len), desc.ptr, @intCast(desc.len));
}
pub fn atomCount() usize {
    const n = zm_atom_count();
    return if (n < 0) 0 else @intCast(n);
}
pub fn residueCount() usize {
    const n = zm_residue_count();
    return if (n < 0) 0 else @intCast(n);
}
/// Fills `out` with x,y,z per atom; returns the number of atoms copied.
pub fn readCoords(out: []f32) usize {
    const n = zm_read_coords(out.ptr, @intCast(out.len * 4));
    return if (n < 0) 0 else @intCast(n);
}
pub fn readAtomInfo(field: Field, out: []u8) usize {
    const n = zm_read_atom_info(@intFromEnum(field), out.ptr, @intCast(out.len));
    return if (n < 0) 0 else @intCast(n);
}
pub fn readSelection(out: []u8) usize {
    const n = zm_read_selection(out.ptr, @intCast(out.len));
    return if (n < 0) 0 else @intCast(n);
}
/// Colors as 0xAABBGGRR (little-endian RGBA bytes).
pub fn writeColors(colors: []const u32) usize {
    const n = zm_write_colors(colors.ptr, @intCast(colors.len * 4));
    return if (n < 0) 0 else @intCast(n);
}
pub fn writeSelection(flags: []const u8) usize {
    const n = zm_write_selection(flags.ptr, @intCast(flags.len));
    return if (n < 0) 0 else @intCast(n);
}
/// Run a zigmol command; returns the affected atom count or -1 on error.
pub fn runCommand(cmd: []const u8) i32 {
    return zm_run_command(cmd.ptr, @intCast(cmd.len));
}
pub fn addGeometry(kind: Geometry, data: []const f32, color: u32) i32 {
    return zm_add_geometry(@intFromEnum(kind), data.ptr, @intCast(data.len * 4), color);
}
pub fn clearGeometry() void {
    zm_clear_geometry();
}
pub fn panelClear() void {
    zm_panel_clear();
}
pub fn panelLabel(text: []const u8) void {
    zm_panel_label(text.ptr, @intCast(text.len));
}
pub fn panelButton(id: i32, label: []const u8) void {
    zm_panel_button(id, label.ptr, @intCast(label.len));
}
pub fn panelSlider(id: i32, label: []const u8, min: f32, max: f32, value: f32) void {
    zm_panel_slider(id, label.ptr, @intCast(label.len), min, max, value);
}
/// Rows separated by '\n', cells by '\t'.
pub fn panelTable(text: []const u8) void {
    zm_panel_table(text.ptr, @intCast(text.len));
}
pub fn rgba(r: u8, g: u8, b: u8) u32 {
    return @as(u32, r) | (@as(u32, g) << 8) | (@as(u32, b) << 16) | (@as(u32, 255) << 24);
}

/// A simple bump allocator over static memory (wasm32-freestanding has no libc).
pub fn bumpAllocator(comptime size: usize) std.mem.Allocator {
    const S = struct {
        var buf: [size]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&buf);
    };
    return S.fba.allocator();
}
