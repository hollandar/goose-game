// Headless window backend — M0-T5 (PLAN.md; R-PLAT-1..5).
//
// Compiled instead of eng_window_glfw.c when the GLFW library could not be
// built (no X11/Wayland dev headers on Linux; see CMakeLists.txt). It
// implements the exact same window API and event semantics — 1-based table
// handles, the 512-slot drop-newest ring, identical per-kind field
// meanings — minus the display: windows are in-memory tokens.
//
// Why a full stub instead of returning errors everywhere: programs (and
// the Goose test suite) must link and run on any machine, so the
// queue->drain round trip stays testable headless via
// eng_window_inject_resize. CI runs the real GLFW backend under Xvfb;
// this keeps local dev environment-independent.
#include "eng_window.h"

#include <stdio.h>
#include <string.h>

#define ENG_WINDOW_MAX    8     // R-PLAT-3: same as the GLFW backend
#define ENG_EVENT_RING    512   // same ring size + drop-newest rule

typedef struct EngStubWindow {
    int32_t  used;
    int32_t  width, height;     // framebuffer size (what size() reports)
    int32_t  vsync;
    int32_t  cursor_mode;       // 0 normal, 1 hidden, 2 hidden+locked
    char     title[256];
    EngEvent ring[ENG_EVENT_RING];
    uint32_t head;              // next slot to drain from
    uint32_t count;             // events currently queued
} EngStubWindow;

static EngStubWindow g_windows[ENG_WINDOW_MAX];

// --- internals (mirror eng_window_glfw.c) --------------------------------------

static EngStubWindow* eng_window_find(uint64_t handle) {
    if (handle == 0 || handle > ENG_WINDOW_MAX) return NULL;
    EngStubWindow* w = &g_windows[handle - 1];
    return w->used ? w : NULL;
}

static void eng_window_push(EngStubWindow* w, EngEventKind kind,
                            uint32_t code, uint32_t action, uint32_t mods,
                            float x, float y) {
    if (w->count == ENG_EVENT_RING) return; // ring full: drop newest (documented)
    uint32_t slot = (w->head + w->count) % ENG_EVENT_RING;
    w->ring[slot].kind   = kind;
    w->ring[slot].code   = code;
    w->ring[slot].action = action;
    w->ring[slot].mods   = mods;
    w->ring[slot].x      = x;
    w->ring[slot].y      = y;
    w->count++;
}

// --- public API ------------------------------------------------------------------

uint64_t eng_window_create(int32_t width, int32_t height, EngStr title) {
    int slot = -1;
    for (int i = 0; i < ENG_WINDOW_MAX; i++) {
        if (!g_windows[i].used) { slot = i; break; }
    }
    if (slot < 0) {
        eng__set_last_error("window table full (ENG_WINDOW_MAX)");
        return 0;
    }

    EngStubWindow* w = &g_windows[slot];
    memset(w, 0, sizeof(*w));
    w->used = 1;
    if (width <= 0 || height <= 0) { width = 1280, height = 720; } // R-PLAT-5
    w->width = width;
    w->height = height;
    w->vsync = 1; // matches the GLFW backend's default (glfwDefaultWindowHints)

    if (title.data && title.len > 0) {
        int64_t n = title.len < 255 ? title.len : 255;
        memcpy(w->title, title.data, (size_t)n);
        w->title[n] = '\0';
    } else {
        snprintf(w->title, sizeof(w->title), "engine");
    }

    return (uint64_t)(slot + 1); // 1-based: 0 stays invalid
}

void eng_window_destroy(uint64_t handle) {
    EngStubWindow* w = eng_window_find(handle);
    if (w) memset(w, 0, sizeof(*w)); // invalid/double-destroy: safe no-op
}

void eng_window_term(void) {
    // Nothing to terminate headless; keeps teardown symmetric with GLFW.
}

int32_t eng_window_poll_events(uint64_t handle, EngEventSlice out) {
    EngStubWindow* w = eng_window_find(handle);
    if (!w || !out.data) return ENG_ERR_BAD_ARG;

    int32_t n = 0;
    while (n < out.len && w->count > 0) {
        out.data[n] = w->ring[w->head];
        w->head = (w->head + 1) % ENG_EVENT_RING;
        w->count--;
        n++;
    }
    return n;
}

int32_t eng_window_should_close(uint64_t handle) {
    EngStubWindow* w = eng_window_find(handle);
    return w ? 0 : ENG_ERR_BAD_ARG; // headless windows are never asked to close
}

int32_t eng_window_framebuffer_size(uint64_t handle, int32_t* w, int32_t* h) {
    EngStubWindow* win = eng_window_find(handle);
    if (!win || !w || !h) return ENG_ERR_BAD_ARG;
    *w = win->width;
    *h = win->height;
    return ENG_OK;
}

int32_t eng_window_size(uint64_t handle, int32_t* w, int32_t* h) {
    // Headless: screen-space size equals the framebuffer size.
    return eng_window_framebuffer_size(handle, w, h);
}

int32_t eng_window_resize(uint64_t handle, int32_t width, int32_t height) {
    // Headless: same semantics as inject_resize — update the stored size
    // and queue a RESIZE event (the GLFW backend's glfwSetWindowSize path
    // surfaces through the framebuffer-size callback instead).
    EngStubWindow* w = eng_window_find(handle);
    if (!w) return ENG_ERR_BAD_ARG;
    w->width = width;
    w->height = height;
    eng_window_push(w, ENG_EVENT_RESIZE, 0, 0, 0, (float)width, (float)height);
    return ENG_OK;
}

void* eng_window_native(uint64_t handle) {
    // No native window in the headless backend (eng_vk_surface_create
    // reports this gracefully; window surfaces need the GLFW build).
    (void)handle;
    return NULL;
}

void eng_window_set_title(uint64_t handle, const char* title) {
    EngStubWindow* w = eng_window_find(handle);
    if (w && title) {
        snprintf(w->title, sizeof(w->title), "%s", title);
    }
}

void eng_window_set_size_limits(uint64_t handle,
                                int32_t min_w, int32_t min_h,
                                int32_t max_w, int32_t max_h) {
    (void)handle; (void)min_w; (void)min_h; (void)max_w; (void)max_h;
    // Nothing to constrain headless.
}

int32_t eng_window_set_vsync(uint64_t handle, int32_t on) {
    EngStubWindow* w = eng_window_find(handle);
    if (!w) return ENG_ERR_BAD_ARG;
    w->vsync = on ? 1 : 0;
    return ENG_OK;
}

int32_t eng_window_get_vsync(uint64_t handle) {
    EngStubWindow* w = eng_window_find(handle);
    return w ? w->vsync : ENG_ERR_BAD_ARG;
}

int32_t eng_window_set_cursor_mode(uint64_t handle, int32_t mode) {
    EngStubWindow* w = eng_window_find(handle);
    if (!w) return ENG_ERR_BAD_ARG;
    if (mode < 0 || mode > 2) return ENG_ERR_BAD_ARG; // same validation as GLFW
    w->cursor_mode = mode;
    return ENG_OK;
}

int32_t eng_window_get_cursor_mode(uint64_t handle) {
    EngStubWindow* w = eng_window_find(handle);
    return w ? w->cursor_mode : ENG_ERR_BAD_ARG;
}

void eng_window_inject_resize(uint64_t handle, int32_t width, int32_t height) {
    EngStubWindow* w = eng_window_find(handle);
    if (!w) return;
    w->width = width;
    w->height = height;
    eng_window_push(w, ENG_EVENT_RESIZE, 0, 0, 0, (float)width, (float)height);
}
