/* Accessors for ImGuiIO fields. translate-c cannot express ImGuiIO in Zig
 * (its ImGuiContext* field translates to an indexable pointer to an opaque
 * type), so the few fields zigmol needs are reached through these C functions. */
#define CIMGUI_DEFINE_ENUMS_AND_STRUCTS
#include "cimgui.h"
#include <stddef.h>

void zm_io_configure(void) {
    ImGuiIO* io = igGetIO_Nil();
    io->IniFilename = NULL; /* layout is fixed by the mock; nothing to persist */
    io->LogFilename = NULL;
    io->ConfigFlags |= ImGuiConfigFlags_NavEnableKeyboard;
    io->ConfigInputTextCursorBlink = false; /* redraw only on change (SPEC §5) */
    io->ConfigWindowsMoveFromTitleBarOnly = true;
}

ImFontAtlas* zm_io_fonts(void) { return igGetIO_Nil()->Fonts; }
void zm_io_set_font_default(ImFont* font) { igGetIO_Nil()->FontDefault = font; }
bool zm_io_want_capture_mouse(void) { return igGetIO_Nil()->WantCaptureMouse; }
bool zm_io_want_capture_keyboard(void) { return igGetIO_Nil()->WantCaptureKeyboard; }
bool zm_io_want_text_input(void) { return igGetIO_Nil()->WantTextInput; }
float zm_io_framerate(void) { return igGetIO_Nil()->Framerate; }
void zm_io_mouse_delta(float* dx, float* dy) {
    ImGuiIO* io = igGetIO_Nil();
    *dx = io->MouseDelta.x;
    *dy = io->MouseDelta.y;
}
void zm_io_mouse_pos(float* x, float* y) {
    ImGuiIO* io = igGetIO_Nil();
    *x = io->MousePos.x;
    *y = io->MousePos.y;
}
float zm_io_mouse_wheel(void) { return igGetIO_Nil()->MouseWheel; }
bool zm_io_key_ctrl(void) { return igGetIO_Nil()->KeyCtrl; }
bool zm_io_key_shift(void) { return igGetIO_Nil()->KeyShift; }
