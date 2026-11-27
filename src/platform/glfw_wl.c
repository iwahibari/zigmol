/* Compositor-driven window move / resize on Wayland for the undecorated window.
 * GLFW 3.4 has no public API for xdg_toplevel.move / resize, so this is compiled
 * inside the GLFW library (same internal headers, pinned version) and reaches
 * the toplevel through GLFW's own window struct. No-op on other platforms. */
#include "internal.h"
#include <stdio.h>
#ifdef _GLFW_WAYLAND
#include "xdg-shell-client-protocol.h"
#endif

#ifdef _GLFW_WAYLAND
/* GLFW loads only the libdecor entry points it needs; move/resize are resolved here from the same module. */
typedef void (*zm_pfn_libdecor_frame_move)(struct libdecor_frame*, struct wl_seat*, uint32_t);
typedef void (*zm_pfn_libdecor_frame_resize)(struct libdecor_frame*, struct wl_seat*, uint32_t, int);

static int zm_wl_ready(_GLFWwindow* window) {
    return _glfw.platform.platformID == GLFW_PLATFORM_WAYLAND && _glfw.wl.seat != NULL && window != NULL;
}

int zm_glfw_wl_move(GLFWwindow* handle) {
    _GLFWwindow* window = (_GLFWwindow*)handle;
    if (!zm_wl_ready(window)) return 0;
    if (window->wl.libdecor.frame && _glfw.wl.libdecor.handle) {
        zm_pfn_libdecor_frame_move fn = (zm_pfn_libdecor_frame_move)_glfwPlatformGetModuleSymbol(_glfw.wl.libdecor.handle, "libdecor_frame_move");
        if (!fn) return 0;
        fn(window->wl.libdecor.frame, _glfw.wl.seat, _glfw.wl.serial);
        return 1;
    }
    if (window->wl.xdg.toplevel) {
        xdg_toplevel_move(window->wl.xdg.toplevel, _glfw.wl.seat, _glfw.wl.serial);
        return 1;
    }
    return 0;
}

/* edges: xdg_toplevel_resize_edge values (top 1, bottom 2, left 4, right 8; libdecor uses the same numbers). */
int zm_glfw_wl_resize(GLFWwindow* handle, int edges) {
    _GLFWwindow* window = (_GLFWwindow*)handle;
    if (!zm_wl_ready(window)) return 0;
    if (window->wl.libdecor.frame && _glfw.wl.libdecor.handle) {
        zm_pfn_libdecor_frame_resize fn = (zm_pfn_libdecor_frame_resize)_glfwPlatformGetModuleSymbol(_glfw.wl.libdecor.handle, "libdecor_frame_resize");
        if (!fn) return 0;
        fn(window->wl.libdecor.frame, _glfw.wl.seat, _glfw.wl.serial, edges);
        return 1;
    }
    if (window->wl.xdg.toplevel) {
        xdg_toplevel_resize(window->wl.xdg.toplevel, _glfw.wl.seat, _glfw.wl.serial, (uint32_t)edges);
        return 1;
    }
    return 0;
}
/* ---- Text input (IME) through zwp_text_input_v3 --------------------------------------
 * GLFW 3.4 has no IME support on Wayland, so Japanese (ibus / fcitx) cannot be typed at all.
 * The protocol is small; its interface tables are written here by hand (no wayland-scanner
 * at build time) in the same layout wayland-scanner generates. Committed text is fed to
 * GLFW's char callback (and so to ImGui); the preedit text is kept for the UI to draw.
 *
 * The tables follow text-input-unstable-v3.xml from wayland-protocols (MIT license):
 *   Copyright © 2012, 2013 Intel Corporation
 *   Copyright © 2015, 2016 Jan Arne Petersen
 *   Copyright © 2017, 2018 Red Hat, Inc.
 *   Copyright © 2018       Purism SPC
 * Permission is hereby granted, free of charge, to any person obtaining a copy of this
 * software and associated documentation files (the "Software"), to deal in the Software
 * without restriction, subject to the condition that the above copyright notice and this
 * permission notice (including the next paragraph) appear in all copies or substantial
 * portions of the Software. THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND. */
#include <string.h>

extern const struct wl_interface zm_text_input_v3_interface;
extern const struct wl_interface zm_text_input_manager_v3_interface;

static const struct wl_interface* zm_ti_types[] = {
    NULL, NULL, NULL, NULL,                            /* plain arguments (up to 4) */
    &zm_text_input_v3_interface, &wl_seat_interface,  /* get_text_input: new_id, seat */
    &wl_surface_interface,                            /* enter / leave: surface */
};
static const struct wl_message zm_ti_requests[] = {
    { "destroy", "", zm_ti_types + 0 },
    { "enable", "", zm_ti_types + 0 },
    { "disable", "", zm_ti_types + 0 },
    { "set_surrounding_text", "sii", zm_ti_types + 0 },
    { "set_text_change_cause", "u", zm_ti_types + 0 },
    { "set_content_type", "uu", zm_ti_types + 0 },
    { "set_cursor_rectangle", "iiii", zm_ti_types + 0 },
    { "commit", "", zm_ti_types + 0 },
};
static const struct wl_message zm_ti_events[] = {
    { "enter", "o", zm_ti_types + 6 },
    { "leave", "o", zm_ti_types + 6 },
    { "preedit_string", "?sii", zm_ti_types + 0 },
    { "commit_string", "?s", zm_ti_types + 0 },
    { "delete_surrounding_text", "uu", zm_ti_types + 0 },
    { "done", "u", zm_ti_types + 0 },
};
__attribute__((visibility("hidden"))) const struct wl_interface zm_text_input_v3_interface = {
    "zwp_text_input_v3", 1, 8, zm_ti_requests, 6, zm_ti_events,
};
static const struct wl_message zm_tim_requests[] = {
    { "destroy", "", zm_ti_types + 0 },
    { "get_text_input", "no", zm_ti_types + 4 },
};
__attribute__((visibility("hidden"))) const struct wl_interface zm_text_input_manager_v3_interface = {
    "zwp_text_input_manager_v3", 1, 2, zm_tim_requests, 0, NULL,
};

enum { ZM_TI_ENABLE = 1, ZM_TI_DISABLE = 2, ZM_TI_SET_CONTENT_TYPE = 5, ZM_TI_SET_CURSOR_RECT = 6, ZM_TI_COMMIT = 7, ZM_TIM_GET_TEXT_INPUT = 1 };
#define ZM_PREEDIT_CAP 512

static struct {
    struct wl_registry* registry;
    struct wl_proxy* manager;
    struct wl_proxy* text_input;
    int focused;          /* text_input.enter received for one of our surfaces */
    int enabled;          /* last state sent to the compositor */
    int want;             /* the UI has a text field active */
    int rect[4];
    int rect_sent[4];
    char preedit[ZM_PREEDIT_CAP];
    char pending_preedit[ZM_PREEDIT_CAP];
    char pending_commit[ZM_PREEDIT_CAP];
    int have_commit;
    int log;              /* ZIGMOL_DEBUG_WINDOW: report the protocol traffic */
} zm_ime;

static void zm_ime_log(const char* what) {
    if (zm_ime.log) fprintf(stderr, "info: ime: %s\n", what);
}

static void zm_ti_send_state(void) {
    struct wl_proxy* ti = zm_ime.text_input;
    if (!ti || !zm_ime.focused) return;
    uint32_t ver = wl_proxy_get_version(ti);
    int want = zm_ime.want;
    int rect_changed = memcmp(zm_ime.rect, zm_ime.rect_sent, sizeof zm_ime.rect) != 0;
    if (want == zm_ime.enabled && !(want && rect_changed)) return;
    if (want) {
        if (!zm_ime.enabled) {
            wl_proxy_marshal_flags(ti, ZM_TI_ENABLE, NULL, ver, 0);
            wl_proxy_marshal_flags(ti, ZM_TI_SET_CONTENT_TYPE, NULL, ver, 0, (uint32_t)0, (uint32_t)0);
        }
        wl_proxy_marshal_flags(ti, ZM_TI_SET_CURSOR_RECT, NULL, ver, 0, zm_ime.rect[0], zm_ime.rect[1], zm_ime.rect[2], zm_ime.rect[3]);
        memcpy(zm_ime.rect_sent, zm_ime.rect, sizeof zm_ime.rect);
    } else {
        wl_proxy_marshal_flags(ti, ZM_TI_DISABLE, NULL, ver, 0);
    }
    wl_proxy_marshal_flags(ti, ZM_TI_COMMIT, NULL, ver, 0);
    zm_ime.enabled = want;
    zm_ime_log(want ? "enabled" : "disabled");
}

static void zm_ti_enter(void* data, struct wl_proxy* ti, struct wl_surface* surface) {
    (void)data; (void)ti;
    if (!surface || wl_proxy_get_tag((struct wl_proxy*)surface) != &_glfw.wl.tag) return;
    zm_ime.focused = 1;
    zm_ime.enabled = 0; /* the compositor resets to disabled on enter */
    memset(zm_ime.rect_sent, -1, sizeof zm_ime.rect_sent);
    zm_ime_log("enter");
    zm_ti_send_state();
}

static void zm_ti_leave(void* data, struct wl_proxy* ti, struct wl_surface* surface) {
    (void)data; (void)ti; (void)surface;
    zm_ime.focused = 0;
    zm_ime.enabled = 0;
    zm_ime.preedit[0] = 0;
    zm_ime_log("leave");
}

static void zm_copy(char* dst, const char* src) {
    if (!src) { dst[0] = 0; return; }
    strncpy(dst, src, ZM_PREEDIT_CAP - 1);
    dst[ZM_PREEDIT_CAP - 1] = 0;
}

static void zm_ti_preedit(void* data, struct wl_proxy* ti, const char* text, int32_t cursor_begin, int32_t cursor_end) {
    (void)data; (void)ti; (void)cursor_begin; (void)cursor_end;
    zm_copy(zm_ime.pending_preedit, text);
}

static void zm_ti_commit(void* data, struct wl_proxy* ti, const char* text) {
    (void)data; (void)ti;
    zm_copy(zm_ime.pending_commit, text);
    zm_ime.have_commit = 1;
}

static void zm_ti_delete(void* data, struct wl_proxy* ti, uint32_t before, uint32_t after) {
    (void)data; (void)ti; (void)before; (void)after; /* not used by Japanese IMEs; the field has no surrounding text anyway */
}

/* Feed a UTF-8 string to GLFW's char callback (one codepoint at a time). */
static void zm_input_utf8(const char* s) {
    _GLFWwindow* window = _glfw.wl.keyboardFocus;
    if (!window) return;
    const unsigned char* p = (const unsigned char*)s;
    while (*p) {
        uint32_t cp;
        int n;
        if (*p < 0x80) { cp = *p; n = 1; }
        else if ((*p & 0xe0) == 0xc0) { cp = *p & 0x1f; n = 2; }
        else if ((*p & 0xf0) == 0xe0) { cp = *p & 0x0f; n = 3; }
        else if ((*p & 0xf8) == 0xf0) { cp = *p & 0x07; n = 4; }
        else { p++; continue; }
        for (int i = 1; i < n; i++) {
            if ((p[i] & 0xc0) != 0x80) { n = 0; break; }
            cp = (cp << 6) | (p[i] & 0x3f);
        }
        if (n == 0) { p++; continue; }
        if (cp >= 32 && cp != 127) _glfwInputChar(window, cp, 0, GLFW_TRUE);
        p += n;
    }
}

static void zm_ti_done(void* data, struct wl_proxy* ti, uint32_t serial) {
    (void)data; (void)ti; (void)serial;
    if (zm_ime.have_commit) {
        zm_input_utf8(zm_ime.pending_commit);
        zm_ime.have_commit = 0;
        zm_ime.pending_commit[0] = 0;
        zm_ime_log("commit");
    }
    memcpy(zm_ime.preedit, zm_ime.pending_preedit, ZM_PREEDIT_CAP);
    _glfwInputWindowDamage(_glfw.wl.keyboardFocus ? _glfw.wl.keyboardFocus : _glfw.windowListHead); /* redraw with the new preedit */
}

static const struct {
    void (*enter)(void*, struct wl_proxy*, struct wl_surface*);
    void (*leave)(void*, struct wl_proxy*, struct wl_surface*);
    void (*preedit_string)(void*, struct wl_proxy*, const char*, int32_t, int32_t);
    void (*commit_string)(void*, struct wl_proxy*, const char*);
    void (*delete_surrounding_text)(void*, struct wl_proxy*, uint32_t, uint32_t);
    void (*done)(void*, struct wl_proxy*, uint32_t);
} zm_ti_listener = { zm_ti_enter, zm_ti_leave, zm_ti_preedit, zm_ti_commit, zm_ti_delete, zm_ti_done };

static void zm_registry_global(void* data, struct wl_registry* registry, uint32_t name, const char* interface, uint32_t version) {
    (void)data; (void)version;
    if (!zm_ime.manager && strcmp(interface, "zwp_text_input_manager_v3") == 0)
        zm_ime.manager = (struct wl_proxy*)wl_registry_bind(registry, name, &zm_text_input_manager_v3_interface, 1);
}
static void zm_registry_remove(void* data, struct wl_registry* registry, uint32_t name) { (void)data; (void)registry; (void)name; }
static const struct wl_registry_listener zm_registry_listener = { zm_registry_global, zm_registry_remove };

/* Bind the text-input manager (a second registry: GLFW's own has its listener) and create the
 * seat's text input. Returns 1 when the compositor offers the protocol. */
int zm_glfw_wl_ime_init(GLFWwindow* handle, int debug_log) {
    _GLFWwindow* window = (_GLFWwindow*)handle;
    if (!zm_wl_ready(window) || zm_ime.text_input) return zm_ime.text_input != NULL;
    zm_ime.log = debug_log;
    zm_ime.registry = wl_display_get_registry(_glfw.wl.display);
    if (!zm_ime.registry) return 0;
    wl_registry_add_listener(zm_ime.registry, &zm_registry_listener, NULL);
    wl_display_roundtrip(_glfw.wl.display);
    if (!zm_ime.manager) return 0;
    zm_ime.text_input = wl_proxy_marshal_flags(zm_ime.manager, ZM_TIM_GET_TEXT_INPUT, &zm_text_input_v3_interface, wl_proxy_get_version(zm_ime.manager), 0, NULL, _glfw.wl.seat);
    if (!zm_ime.text_input) return 0;
    wl_proxy_add_listener(zm_ime.text_input, (void (**)(void))&zm_ti_listener, NULL);
    memset(zm_ime.rect_sent, -1, sizeof zm_ime.rect_sent);
    return 1;
}

/* The UI tells whether a text field is active and where its caret is (surface-local px). */
void zm_glfw_wl_ime_update(int want, int x, int y, int w, int h) {
    if (!zm_ime.text_input) return;
    zm_ime.want = want ? 1 : 0;
    if (want) {
        zm_ime.rect[0] = x; zm_ime.rect[1] = y; zm_ime.rect[2] = w; zm_ime.rect[3] = h;
    }
    zm_ti_send_state();
    if (!want) zm_ime.preedit[0] = 0;
}

/* Current preedit (composition) text; returns its length. */
int zm_glfw_wl_ime_preedit(char* buf, int cap) {
    int n = (int)strlen(zm_ime.preedit);
    if (n > cap - 1) n = cap - 1;
    memcpy(buf, zm_ime.preedit, (size_t)n);
    buf[n] = 0;
    return n;
}
#else
int zm_glfw_wl_move(GLFWwindow* handle) { (void)handle; return 0; }
int zm_glfw_wl_resize(GLFWwindow* handle, int edges) { (void)handle; (void)edges; return 0; }
int zm_glfw_wl_ime_init(GLFWwindow* handle, int debug_log) { (void)handle; (void)debug_log; return 0; }
void zm_glfw_wl_ime_update(int want, int x, int y, int w, int h) { (void)want; (void)x; (void)y; (void)w; (void)h; }
int zm_glfw_wl_ime_preedit(char* buf, int cap) { (void)cap; buf[0] = 0; return 0; }
#endif
