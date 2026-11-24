//! Zig side of src/ui/imgui_io.c (ImGuiIO field access).
const c = @import("c");

pub extern fn zm_io_configure() void;
pub extern fn zm_io_fonts() [*c]c.ImFontAtlas;
pub extern fn zm_io_set_font_default(font: [*c]c.ImFont) void;
pub extern fn zm_io_want_capture_mouse() bool;
pub extern fn zm_io_want_capture_keyboard() bool;
pub extern fn zm_io_want_text_input() bool;
pub extern fn zm_io_framerate() f32;
pub extern fn zm_io_mouse_delta(dx: *f32, dy: *f32) void;
pub extern fn zm_io_mouse_pos(x: *f32, y: *f32) void;
pub extern fn zm_io_mouse_wheel() f32;
pub extern fn zm_io_key_ctrl() bool;
pub extern fn zm_io_key_shift() bool;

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
