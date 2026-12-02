/* Custom window frame on Windows.
 *
 * The window keeps the standard styles (WS_CAPTION | WS_THICKFRAME | ...), so it behaves like
 * every other window: Aero Snap, Win+arrow, the drop shadow, the system menu, minimize /
 * maximize animations, the taskbar preview. What changes: WM_NCCALCSIZE hands the whole
 * window to the client area (no OS title bar), and WM_NCHITTEST tells Windows that our
 * header strip is the caption and the outer 6 px are the resize borders, so moving and
 * resizing are done by the OS itself. GLFW's window procedure is subclassed for that.
 */
#include <windows.h>
#include <windowsx.h>
#include <dwmapi.h>
#include <imm.h>
#include <string.h>

static WNDPROC g_prev = NULL;
static HWND g_hwnd = NULL;
static int g_custom = 0;                 /* 1: our own header, no OS title bar */
static int g_cap_x0 = 0, g_cap_x1 = 0;   /* the drag strip of the header, client px */
static int g_cap_h = 0;
static int g_border = 6;                 /* resize band, client px */

static int frame_x(HWND h) {
    UINT dpi = GetDpiForWindow(h);
    return GetSystemMetricsForDpi(SM_CXFRAME, dpi) + GetSystemMetricsForDpi(SM_CXPADDEDBORDER, dpi);
}
static int frame_y(HWND h) {
    UINT dpi = GetDpiForWindow(h);
    return GetSystemMetricsForDpi(SM_CYFRAME, dpi) + GetSystemMetricsForDpi(SM_CXPADDEDBORDER, dpi);
}

static LRESULT CALLBACK zm_proc(HWND h, UINT msg, WPARAM wp, LPARAM lp) {
    if (g_custom) {
        switch (msg) {
        case WM_NCCALCSIZE:
            if (wp) {
                NCCALCSIZE_PARAMS* p = (NCCALCSIZE_PARAMS*)lp;
                if (IsZoomed(h)) {
                    /* a maximized window is placed frame-width outside the screen: pull it in */
                    int fx = frame_x(h), fy = frame_y(h);
                    p->rgrc[0].left += fx;
                    p->rgrc[0].top += fy;
                    p->rgrc[0].right -= fx;
                    p->rgrc[0].bottom -= fy;
                }
                return 0; /* the whole window is client area */
            }
            break;
        case WM_NCHITTEST: {
            POINT pt = { GET_X_LPARAM(lp), GET_Y_LPARAM(lp) };
            RECT rc;
            ScreenToClient(h, &pt);
            GetClientRect(h, &rc);
            if (!IsZoomed(h)) {
                int b = g_border;
                int l = pt.x < b, r = pt.x >= rc.right - b, t = pt.y < b, bo = pt.y >= rc.bottom - b;
                if (t && l) return HTTOPLEFT;
                if (t && r) return HTTOPRIGHT;
                if (bo && l) return HTBOTTOMLEFT;
                if (bo && r) return HTBOTTOMRIGHT;
                if (l) return HTLEFT;
                if (r) return HTRIGHT;
                if (t) return HTTOP;
                if (bo) return HTBOTTOM;
            }
            if (pt.y < g_cap_h && pt.x >= g_cap_x0 && pt.x < g_cap_x1) return HTCAPTION;
            return HTCLIENT;
        }
        default:
            break;
        }
    }
    return CallWindowProcW(g_prev, h, msg, wp, lp);
}

static void refresh_frame(HWND h) {
    SetWindowPos(h, NULL, 0, 0, 0, 0, SWP_FRAMECHANGED | SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
}

/* Subclass the window; `custom` 1 removes the OS title bar. Returns 1 on success. */
int zm_win32_frame_install(void* hwnd, int custom) {
    HWND h = (HWND)hwnd;
    if (!h) return 0;
    g_hwnd = h;
    g_custom = custom;
    g_prev = (WNDPROC)SetWindowLongPtrW(h, GWLP_WNDPROC, (LONG_PTR)zm_proc);
    if (!g_prev) return 0;
    MARGINS m = { 0, 0, 1, 0 }; /* a 1 px top margin keeps the DWM shadow with an empty frame */
    DwmExtendFrameIntoClientArea(h, &m);
    refresh_frame(h);
    return 1;
}

void zm_win32_frame_set_custom(int custom) {
    if (!g_hwnd || custom == g_custom) return;
    g_custom = custom;
    refresh_frame(g_hwnd);
}

int zm_win32_frame_custom(void) { return g_custom; }

/* The window's DPI scale (1.25 at 125 %), straight from Windows: GLFW's monitor-based value
 * has come back 1.0 on some machines. */
float zm_win32_dpi_scale(void* hwnd) {
    HWND h = (HWND)hwnd;
    UINT dpi = h ? GetDpiForWindow(h) : 0;
    if (dpi == 0) dpi = GetDpiForSystem();
    return dpi > 0 ? (float)dpi / 96.0f : 1.0f;
}

/* Settings > Accessibility > Text size (100-225 %), which Win32 apps apply themselves. */
float zm_win32_text_scale(void) {
    DWORD value = 100;
    DWORD size = sizeof(value);
    if (RegGetValueW(HKEY_CURRENT_USER, L"SOFTWARE\\Microsoft\\Accessibility", L"TextScaleFactor", RRF_RT_REG_DWORD, NULL, &value, &size) != ERROR_SUCCESS) return 1.0f;
    if (value < 100 || value > 300) return 1.0f;
    return (float)value / 100.0f;
}

/* Where the header's drag strip is this frame (client px), and the resize band width. */
void zm_win32_frame_set_caption(int x0, int x1, int h, int border) {
    g_cap_x0 = x0;
    g_cap_x1 = x1;
    g_cap_h = h;
    g_border = border > 0 ? border : 6;
}

/* Put the IME's composition (and candidate) window at the text caret: GLFW's Win32 backend
 * never positions it, so Japanese input otherwise composes in a floating box at the screen
 * corner and only lands in the field on commit. `x, y` are client px of the caret's top-left,
 * `line_h` the field's line height (the candidate list opens below it). */
void zm_win32_ime_position(void* hwnd, int x, int y, int line_h) {
    HWND h = (HWND)hwnd;
    if (!h) return;
    HIMC imc = ImmGetContext(h);
    if (!imc) return;
    COMPOSITIONFORM cf;
    memset(&cf, 0, sizeof cf);
    cf.dwStyle = CFS_POINT;
    cf.ptCurrentPos.x = x;
    cf.ptCurrentPos.y = y;
    ImmSetCompositionWindow(imc, &cf);
    CANDIDATEFORM cand;
    memset(&cand, 0, sizeof cand);
    cand.dwIndex = 0;
    cand.dwStyle = CFS_CANDIDATEPOS;
    cand.ptCurrentPos.x = x;
    cand.ptCurrentPos.y = y + line_h;
    ImmSetCandidateWindow(imc, &cand);
    ImmReleaseContext(h, imc);
}
