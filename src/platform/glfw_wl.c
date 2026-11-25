/* Compositor-driven window move / resize on Wayland for the undecorated window.
 * GLFW 3.4 has no public API for xdg_toplevel.move / resize, so this is compiled
 * inside the GLFW library (same internal headers, pinned version) and reaches
 * the toplevel through GLFW's own window struct. No-op on other platforms. */
#include "internal.h"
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
#else
int zm_glfw_wl_move(GLFWwindow* handle) { (void)handle; return 0; }
int zm_glfw_wl_resize(GLFWwindow* handle, int edges) { (void)handle; (void)edges; return 0; }
#endif
