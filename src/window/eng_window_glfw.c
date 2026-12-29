// GLFW window shim — M0-T4 (PLAN.md; R-PLAT-1..3, DESIGN.md §6.1/§6.2).
//
// Compiled only when ENGINE_BUILD_GLFW is ON (CMakeLists.txt): the GLFW
// *headers* are required; the GLFW *library* is linked only when it could
// be built (needs X11/Wayland dev headers on Linux).
//
// Design rules honored here:
//   * opaque u64 handles = 1-based index into a fixed table (0 = invalid);
//   * i32 returns, ENG_OK = 0, negative = error class; messages via
//     eng__set_last_error / eng_last_error;
//   * no C->Goose callbacks: GLFW callbacks push into a per-window ring
//     buffer; eng_window_poll_events drains it once per frame;
//   * main-thread only (engine.build: main_thread_only = true): no locks.
#ifdef ENGINE_HAS_GLFW

#include "eng_window.h"

#include <GLFW/glfw3.h>

#include <string.h>

#define ENG_WINDOW_MAX    8     // R-PLAT-3: multi-window is future work
#define ENG_EVENT_RING    512   // events per window; full ring drops newest

typedef struct EngWindow {
    GLFWwindow* win;
    int32_t     used;
    EngEvent    ring[ENG_EVENT_RING];
    uint32_t    head;           // next slot to drain from
    uint32_t    count;          // events currently queued
    int32_t     vsync;          // desired swap interval (applied on swap)
    int32_t     cursor_mode;    // 0 normal, 1 hidden, 2 hidden+locked
} EngWindow;

static EngWindow g_windows[ENG_WINDOW_MAX];
static int g_glfw_ready = 0;
static int g_hw_gamepad[ENG_GAMEPAD_MAX]; // slot last seen on real hardware

// --- internals -----------------------------------------------------------------

static EngWindow* eng_window_find(uint64_t handle) {
    if (handle == 0 || handle > ENG_WINDOW_MAX) return NULL;
    EngWindow* w = &g_windows[handle - 1];
    return w->used ? w : NULL;
}

static void eng_window_push(EngWindow* w, EngEventKind kind,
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

// GLFW callbacks — all just queue events (no reentrancy, no allocation).

static void cb_close(GLFWwindow* win) {
    EngWindow* w = glfwGetWindowUserPointer(win);
    eng_window_push(w, ENG_EVENT_CLOSE, 0, 0, 0, 0.0f, 0.0f);
}

static void cb_fbsize(GLFWwindow* win, int width, int height) {
    EngWindow* w = glfwGetWindowUserPointer(win);
    eng_window_push(w, ENG_EVENT_RESIZE, 0, 0, 0, (float)width, (float)height);
}

static void cb_key(GLFWwindow* win, int key, int scancode, int action, int mods) {
    (void)scancode; // v1 bindings use key codes; scancodes can join later
    EngWindow* w = glfwGetWindowUserPointer(win);
    eng_window_push(w, ENG_EVENT_KEY, (uint32_t)key, (uint32_t)action,
                    (uint32_t)mods, 0.0f, 0.0f);
}

static void cb_char(GLFWwindow* win, unsigned int codepoint) {
    EngWindow* w = glfwGetWindowUserPointer(win);
    eng_window_push(w, ENG_EVENT_CHAR, codepoint, 0, 0, 0.0f, 0.0f);
}

static void cb_button(GLFWwindow* win, int button, int action, int mods) {
    EngWindow* w = glfwGetWindowUserPointer(win);
    eng_window_push(w, ENG_EVENT_MOUSE_BUTTON, (uint32_t)button,
                    (uint32_t)action, (uint32_t)mods, 0.0f, 0.0f);
}

static void cb_cursor(GLFWwindow* win, double x, double y) {
    EngWindow* w = glfwGetWindowUserPointer(win);
    eng_window_push(w, ENG_EVENT_CURSOR, 0, 0, 0, (float)x, (float)y);
}

static void cb_scroll(GLFWwindow* win, double dx, double dy) {
    EngWindow* w = glfwGetWindowUserPointer(win);
    eng_window_push(w, ENG_EVENT_SCROLL, 0, 0, 0, (float)dx, (float)dy);
}

// Gamepad hot-plug (R-INP-6): GLFW's joystick callback is global (not
// per-window) and fires inside glfwPollEvents. Forward the transition to
// the shared device table, which queues the hot-plug event; out-of-range
// jids are dropped there (only ENG_GAMEPAD_MAX slots exist).
static void cb_joystick(int jid, int event) {
    int connected = event == GLFW_CONNECTED ? 1 : 0;
    if (jid >= 0 && jid < ENG_GAMEPAD_MAX) g_hw_gamepad[jid] = connected;
    eng__gamepad_hotplug(jid, connected);
}

static int eng_glfw_cursor_for(int32_t mode) {
    switch (mode) {
        case 0:  return GLFW_CURSOR_NORMAL;
        case 1:  return GLFW_CURSOR_HIDDEN;
        case 2:  return GLFW_CURSOR_DISABLED; // hidden + locked (FPS look)
        default: return -1;
    }
}

// --- public API ------------------------------------------------------------------

uint64_t eng_window_create(int32_t width, int32_t height, EngStr title) {
    if (!g_glfw_ready) {
#ifdef ENGINE_GLFW_LOADER
        // Reuse the linked loader. GLFW's dylib search can miss Homebrew.
        glfwInitVulkanLoader(vkGetInstanceProcAddr);
#endif
        if (!glfwInit()) {
            eng__set_last_error("glfwInit failed (no display / no GLFW backends?)");
            return 0;
        }
        glfwSetJoystickCallback(cb_joystick); // gamepad hot-plug (R-INP-6)
        g_glfw_ready = 1;
    }

    int slot = -1;
    for (int i = 0; i < ENG_WINDOW_MAX; i++) {
        if (!g_windows[i].used) { slot = i; break; }
    }
    if (slot < 0) {
        eng__set_last_error("window table full (ENG_WINDOW_MAX)");
        return 0;
    }

    if (width <= 0 || height <= 0) { width = 1280, height = 720; } // R-PLAT-5

    // The title arrives as a { data, len } slice (Goose `const u8[:]`);
    // GLFW wants a NUL-terminated char*, so copy into a bounded buffer.
    char title_buf[256];
    const char* title_cstr = "engine";
    if (title.data && title.len > 0) {
        int64_t n = title.len < 255 ? title.len : 255;
        memcpy(title_buf, title.data, (size_t)n);
        title_buf[n] = '\0';
        title_cstr = title_buf;
    }

    // Vulkan-only engine (DESIGN.md §2): no OpenGL context. GLFW_NO_API is
    // also what glfwCreateWindowSurface requires of the window (M0-T7);
    // hints apply at glfwCreateWindow, so setting per call is harmless.
    glfwWindowHint(GLFW_CLIENT_API, GLFW_NO_API);

    GLFWwindow* win = glfwCreateWindow(width, height, title_cstr, NULL, NULL);
    if (!win) {
        eng__set_last_error("glfwCreateWindow failed");
        return 0;
    }

    EngWindow* w = &g_windows[slot];
    w->win = win;
    w->used = 1;
    w->head = w->count = 0;
    w->vsync = 0;
    w->cursor_mode = 0;

    glfwSetWindowUserPointer(win, w);
    glfwSetWindowCloseCallback(win, cb_close);
    glfwSetFramebufferSizeCallback(win, cb_fbsize);
    glfwSetKeyCallback(win, cb_key);
    glfwSetCharCallback(win, cb_char);
    glfwSetMouseButtonCallback(win, cb_button);
    glfwSetCursorPosCallback(win, cb_cursor);
    glfwSetScrollCallback(win, cb_scroll);

    return (uint64_t)(slot + 1);
}

void eng_window_destroy(uint64_t handle) {
    EngWindow* w = eng_window_find(handle);
    if (!w) return; // invalid or already destroyed: safe no-op
    glfwDestroyWindow(w->win);
    w->win = NULL;
    w->used = 0;
    w->head = w->count = 0;
}

void eng_window_term(void) {
    for (int i = 0; i < ENG_WINDOW_MAX; i++) {
        if (g_windows[i].used) eng_window_destroy((uint64_t)(i + 1));
    }
    if (g_glfw_ready) {
        glfwTerminate();
        g_glfw_ready = 0;
    }
}

int32_t eng_window_poll_events(uint64_t handle, EngEventSlice out) {
    EngWindow* w = eng_window_find(handle);
    if (!w || !out.data) return ENG_ERR_BAD_ARG;

    glfwPollEvents(); // pump first: callbacks may queue more events

    // Gamepad poll (R-INP-6): refresh the shared table from GLFW's standard
    // mapping (glfwGetGamepadState — the Xbox-style layout) for every
    // present joystick, and reconcile presence from glfwJoystickPresent
    // (the joystick callback is the primary source; this is the safety net
    // for a missed one). Only slots seen on real hardware are disconnected
    // here, so injected devices survive the poll. Idempotent per frame;
    // multi-window pumps it once per window, harmlessly.
    for (int slot = 0; slot < ENG_GAMEPAD_MAX; slot++) {
        if (glfwJoystickPresent(slot)) {
            GLFWgamepadstate st;
            if (glfwGetGamepadState(slot, &st)) {
                for (int a = 0; a < ENG_GAMEPAD_AXES; a++) {
                    eng__gamepad_set_axis(slot, a, st.axes[a]);
                }
                for (int b = 0; b < ENG_GAMEPAD_BUTTONS; b++) {
                    eng__gamepad_set_button(slot, b, st.buttons[b]);
                }
            }
            eng__gamepad_hotplug(slot, 1);
            g_hw_gamepad[slot] = 1;
        } else if (g_hw_gamepad[slot]) {
            eng__gamepad_hotplug(slot, 0);
            g_hw_gamepad[slot] = 0;
        }
    }

    // Drain as many queued events as fit in the caller's slice (physics
    // package's *_events_into pattern: copy min(count, len), return count).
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
    EngWindow* w = eng_window_find(handle);
    if (!w) return ENG_ERR_BAD_ARG;
    return glfwWindowShouldClose(w->win) ? 1 : 0;
}

int32_t eng_window_framebuffer_size(uint64_t handle, int32_t* w, int32_t* h) {
    EngWindow* win = eng_window_find(handle);
    if (!win || !w || !h) return ENG_ERR_BAD_ARG;
    glfwGetFramebufferSize(win->win, w, h);
    return ENG_OK;
}

int32_t eng_window_size(uint64_t handle, int32_t* w, int32_t* h) {
    EngWindow* win = eng_window_find(handle);
    if (!win || !w || !h) return ENG_ERR_BAD_ARG;
    glfwGetWindowSize(win->win, w, h);
    return ENG_OK;
}

int32_t eng_window_resize(uint64_t handle, int32_t width, int32_t height) {
    // M0-T7: scripted resizes for the swapchain test (and games resizing
    // their window). The size change surfaces through GLFW's framebuffer-
    // size callback -> RESIZE event, exactly like a user drag.
    EngWindow* win = eng_window_find(handle);
    if (!win) return ENG_ERR_BAD_ARG;
    glfwSetWindowSize(win->win, width, height);
    return ENG_OK;
}

void* eng_window_native(uint64_t handle) {
    // The GLFWwindow* behind a handle, for the Vulkan shim's surface
    // creation (eng_vk_surface_create). NULL for an invalid handle.
    EngWindow* win = eng_window_find(handle);
    return win ? (void*)win->win : NULL;
}

void eng_window_set_title(uint64_t handle, const char* title) {
    EngWindow* w = eng_window_find(handle);
    if (w && title) glfwSetWindowTitle(w->win, title);
}

void eng_window_set_size_limits(uint64_t handle,
                                int32_t min_w, int32_t min_h,
                                int32_t max_w, int32_t max_h) {
    EngWindow* w = eng_window_find(handle);
    if (!w) return;
    // Our -1 = "no limit" matches GLFW_DONT_CARE exactly.
    glfwSetWindowSizeLimits(w->win, min_w, min_h, max_w, max_h);
}

int32_t eng_window_set_vsync(uint64_t handle, int32_t on) {
    EngWindow* w = eng_window_find(handle);
    if (!w) return ENG_ERR_BAD_ARG;
    w->vsync = on ? 1 : 0;
    // No context exists until M0-T7; apply now if one somehow is current.
    if (glfwGetCurrentContext() == w->win) glfwSwapInterval(w->vsync);
    return ENG_OK;
}

int32_t eng_window_get_vsync(uint64_t handle) {
    EngWindow* w = eng_window_find(handle);
    if (!w) return ENG_ERR_BAD_ARG;
    return w->vsync;
}

int32_t eng_window_set_cursor_mode(uint64_t handle, int32_t mode) {
    EngWindow* w = eng_window_find(handle);
    if (!w) return ENG_ERR_BAD_ARG;
    int g = eng_glfw_cursor_for(mode);
    if (g < 0) return ENG_ERR_BAD_ARG;
    glfwSetInputMode(w->win, GLFW_CURSOR, g);
    w->cursor_mode = mode;
    return ENG_OK;
}

int32_t eng_window_get_cursor_mode(uint64_t handle) {
    EngWindow* w = eng_window_find(handle);
    if (!w) return ENG_ERR_BAD_ARG;
    return w->cursor_mode;
}

void eng_window_inject_resize(uint64_t handle, int32_t width, int32_t height) {
    EngWindow* w = eng_window_find(handle);
    if (w) eng_window_push(w, ENG_EVENT_RESIZE, 0, 0, 0,
                           (float)width, (float)height);
}

#endif // ENGINE_HAS_GLFW
