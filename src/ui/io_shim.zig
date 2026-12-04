//! Zig side of src/ui/imgui_io.c (ImGuiIO field access).
const c = @import("c");

pub extern fn zm_io_configure() void;
pub extern fn zm_io_fonts() [*c]c.ImFontAtlas;
pub extern fn zm_io_install_ime() void;
pub extern fn zm_io_ime_data(x: *f32, y: *f32, line_h: *f32) bool;
pub extern fn zm_io_set_font_default(font: [*c]c.ImFont) void;
pub extern fn zm_io_want_capture_mouse() bool;
pub extern fn zm_io_want_capture_keyboard() bool;
pub extern fn zm_io_want_text_input() bool;
pub extern fn zm_io_clear_input() void;
pub extern fn zm_io_framerate() f32;
pub extern fn zm_io_mouse_delta(dx: *f32, dy: *f32) void;
pub extern fn zm_io_mouse_pos(x: *f32, y: *f32) void;
pub extern fn zm_io_mouse_wheel() f32;
pub extern fn zm_io_add_mouse_pos(x: f32, y: f32) void;
pub extern fn zm_io_add_mouse_button(button: c_int, down: bool) void;
pub extern fn zm_io_key_ctrl() bool;
pub extern fn zm_io_key_shift() bool;
pub extern fn zm_io_key_alt() bool;
pub extern fn zm_io_take_chars(out: [*]c_uint, cap: c_int) c_int;

pub fn mouseDelta() c.ImVec2 {
    var d: c.ImVec2 = .{ .x = 0, .y = 0 };
    zm_io_mouse_delta(&d.x, &d.y);
    return d;
}

pub fn mousePos() c.ImVec2 {
    var p: c.ImVec2 = .{ .x = 0, .y = 0 };
    zm_io_mouse_pos(&p.x, &p.y);
    return p;
}

pub const InputCb = *const fn (user: ?*anyopaque, event_flag: c_int, event_key: c_int, data: ?*anyopaque) callconv(.c) c_int;
pub extern fn zm_input_text(label: [*:0]const u8, hint: [*:0]const u8, buf: [*]u8, size: usize, flags: c_int, cb: InputCb, user: ?*anyopaque) bool;
pub extern fn zm_input_text_multiline(label: [*:0]const u8, buf: [*]u8, size: usize, w: f32, h: f32, flags: c_int) bool;
pub extern fn zm_itcd_replace(data: ?*anyopaque, text: [*]const u8, len: c_int) void;
pub extern fn zm_itcd_buf(data: ?*anyopaque, len: *c_int) [*]const u8;

pub fn inputBuf(data: ?*anyopaque) []const u8 {
    var len: c_int = 0;
    const p = zm_itcd_buf(data, &len);
    return p[0..@intCast(len)];
}
