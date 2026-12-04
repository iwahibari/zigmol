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

/* ImGui reports where the text caret is (for IME candidate windows); the app forwards it. */
static ImGuiPlatformImeData zm_ime_data;
// ImGui's own handler (on Windows it keeps the IME context associated while a text field is
// focused and moves the composition window to the caret); ours records the caret for the
// Wayland preedit and then chains to it.
static void (*zm_prev_ime_fn)(ImGuiContext* ctx, ImGuiViewport* viewport, ImGuiPlatformImeData* data) = NULL;
static void zm_set_ime_data(ImGuiContext* ctx, ImGuiViewport* viewport, ImGuiPlatformImeData* data) {
    (void)ctx; (void)viewport;
    zm_ime_data = *data;
    if (zm_prev_ime_fn) zm_prev_ime_fn(ctx, viewport, data);
}
void zm_io_install_ime(void) {
    ImGuiPlatformIO* pio = igGetPlatformIO_Nil();
    if (pio->Platform_SetImeDataFn != zm_set_ime_data) zm_prev_ime_fn = pio->Platform_SetImeDataFn;
    pio->Platform_SetImeDataFn = zm_set_ime_data;
}
bool zm_io_ime_data(float* x, float* y, float* line_h) {
    *x = zm_ime_data.InputPos.x;
    *y = zm_ime_data.InputPos.y;
    *line_h = zm_ime_data.InputLineHeight;
    return zm_ime_data.WantVisible;
}

ImFontAtlas* zm_io_fonts(void) { return igGetIO_Nil()->Fonts; }
void zm_io_set_font_default(ImFont* font) { igGetIO_Nil()->FontDefault = font; }
bool zm_io_want_capture_mouse(void) { return igGetIO_Nil()->WantCaptureMouse; }
// Drop the input of this frame and release every key / button (a modal dialog has the input).
void zm_io_clear_input(void) {
    ImGuiIO* io = igGetIO_Nil();
    ImGuiIO_ClearEventsQueue(io);
    ImGuiIO_ClearInputKeys(io);
    ImGuiIO_ClearInputMouse(io);
}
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
/* Test hooks (--drag): synthetic mouse events in ImGui coordinates. */
void zm_io_add_mouse_pos(float x, float y) { ImGuiIO_AddMousePosEvent(igGetIO_Nil(), x, y); }
void zm_io_add_mouse_button(int button, bool down) { ImGuiIO_AddMouseButtonEvent(igGetIO_Nil(), button, down); }
bool zm_io_key_ctrl(void) { return igGetIO_Nil()->KeyCtrl; }
bool zm_io_key_shift(void) { return igGetIO_Nil()->KeyShift; }
bool zm_io_key_alt(void) { return igGetIO_Nil()->KeyAlt; }
/* Move queued text input (from the char callback) into `out`, clearing the queue (terminal tab). */
int zm_io_take_chars(unsigned int* out, int cap) {
    ImGuiIO* io = igGetIO_Nil();
    int n = io->InputQueueCharacters.Size;
    if (n > cap) n = cap;
    for (int i = 0; i < n; i++) out[i] = (unsigned int)io->InputQueueCharacters.Data[i];
    io->InputQueueCharacters.Size = 0;
    return n;
}

/* --- InputText with history/completion callbacks.
 * ImGuiInputTextCallbackData also embeds ImGuiContext*, so the callback is
 * trampolined here and Zig only sees an opaque pointer plus accessors. */
typedef int (*zm_input_cb)(void* user, int event_flag, int event_key, void* data);
struct zm_input_ud { zm_input_cb cb; void* user; };
static int zm_input_trampoline(ImGuiInputTextCallbackData* d) {
    struct zm_input_ud* ud = (struct zm_input_ud*)d->UserData;
    return ud->cb(ud->user, d->EventFlag, d->EventKey, d);
}
bool zm_input_text(const char* label, const char* hint, char* buf, size_t size, int flags, zm_input_cb cb, void* user) {
    struct zm_input_ud ud = { cb, user };
    return igInputTextWithHint(label, hint, buf, size, flags, zm_input_trampoline, &ud);
}
bool zm_input_text_multiline(const char* label, char* buf, size_t size, float w, float h, int flags) {
    ImVec2 sz = { w, h };
    return igInputTextMultiline(label, buf, size, sz, flags, NULL, NULL);
}
/* Replace the whole edit buffer with `text` and put the cursor at the end. */
void zm_itcd_replace(void* data, const char* text, int len) {
    ImGuiInputTextCallbackData* d = (ImGuiInputTextCallbackData*)data;
    ImGuiInputTextCallbackData_DeleteChars(d, 0, d->BufTextLen);
    ImGuiInputTextCallbackData_InsertChars(d, 0, text, text + len);
    d->CursorPos = d->SelectionStart = d->SelectionEnd = d->BufTextLen;
}
const char* zm_itcd_buf(void* data, int* len) {
    ImGuiInputTextCallbackData* d = (ImGuiInputTextCallbackData*)data;
    *len = d->BufTextLen;
    return d->Buf;
}
