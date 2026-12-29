// Engine window/lifecycle shim — M0-T1 stubs + error reporting.
// The window backend itself lives in eng_window_glfw.c (real GLFW) or
// eng_window_stub.c (headless), exactly one of which CMake compiles
// alongside this file; see CMakeLists.txt. See eng_window.h.
#include "eng_window.h"

#include <stdio.h>
#include <string.h>

bool eng_init(void) {
    return true;
}

void eng_shutdown(void) {
    // Nothing to tear down yet.
}

// --- Error reporting (DESIGN.md §6.2) -----------------------------------------

static char g_last_error[256];

void eng__set_last_error(const char* msg) {
    snprintf(g_last_error, sizeof(g_last_error), "%s", msg ? msg : "");
}

const char* eng_last_error(void) {
    return g_last_error;
}

int64_t eng_last_error_into(EngU8Slice out) {
    if (!out.data) return 0;
    size_t full = strlen(g_last_error);
    size_t n = full < (size_t)out.len ? full : (size_t)out.len;
    if (n > 0) memcpy(out.data, g_last_error, n);
    return (int64_t)full;
}
// --- Gamepads (M8-T5, R-INP-6) ---------------------------------------------------
//
// The backend-agnostic device table + hot-plug ring (eng_window.h). The
// GLFW backend drives eng__gamepad_hotplug from its joystick callback and
// eng__gamepad_set_* from its per-pump glfwGetGamepadState poll; the stub
// backend has no hardware, so the table changes only through the inject
// hooks. Ring rule mirrors the window rings: fixed capacity, drop newest.

#define ENG_GP_RING 512   // same size + drop-newest rule as the window rings

static EngGamepadState g_gamepads[ENG_GAMEPAD_MAX]; // zero = absent, neutral
static EngEvent g_gp_ring[ENG_GP_RING];
static int32_t g_gp_head = 0;  // next slot to drain from
static int32_t g_gp_count = 0; // events currently queued

static void gp_push(const EngEvent* e) {
    if (g_gp_count == ENG_GP_RING) return; // ring full: drop newest (documented)
    g_gp_ring[(g_gp_head + g_gp_count) % ENG_GP_RING] = *e;
    g_gp_count++;
}

void eng__gamepad_hotplug(int32_t slot, int32_t present) {
    if (slot < 0 || slot >= ENG_GAMEPAD_MAX) return;
    EngGamepadState* g = &g_gamepads[slot];
    if (present && !g->present) {
        g->present = 1;
        EngEvent e;
        e.kind = ENG_EVENT_GAMEPAD_CONNECT;
        e.code = (uint32_t)slot;
        e.action = 0; e.mods = 0; e.x = 0.0f; e.y = 0.0f;
        gp_push(&e);
    } else if (!present && g->present) {
        g->present = 0;
        // A re-connect starts neutral: clear the polled state.
        memset(g->axes, 0, sizeof(g->axes));
        memset(g->buttons, 0, sizeof(g->buttons));
        EngEvent e;
        e.kind = ENG_EVENT_GAMEPAD_DISCONNECT;
        e.code = (uint32_t)slot;
        e.action = 0; e.mods = 0; e.x = 0.0f; e.y = 0.0f;
        gp_push(&e);
    }
    // Unchanged presence queues nothing — hot-plug events are transitions.
}

void eng__gamepad_set_axis(int32_t slot, int32_t axis, float value) {
    if (slot < 0 || slot >= ENG_GAMEPAD_MAX) return;
    if (axis < 0 || axis >= ENG_GAMEPAD_AXES) return;
    g_gamepads[slot].axes[axis] = value;
}

void eng__gamepad_set_button(int32_t slot, int32_t button, int32_t pressed) {
    if (slot < 0 || slot >= ENG_GAMEPAD_MAX) return;
    if (button < 0 || button >= ENG_GAMEPAD_BUTTONS) return;
    g_gamepads[slot].buttons[button] = pressed ? 1 : 0;
}

int32_t eng_gamepad_present(int32_t slot) {
    if (slot < 0 || slot >= ENG_GAMEPAD_MAX) return ENG_ERR_BAD_ARG;
    return g_gamepads[slot].present;
}

int32_t eng_gamepad_state(int32_t slot, EngGamepadState* out) {
    if (slot < 0 || slot >= ENG_GAMEPAD_MAX || !out) return ENG_ERR_BAD_ARG;
    *out = g_gamepads[slot];
    return ENG_OK;
}

int32_t eng_gamepad_poll_events(EngEventSlice out) {
    if (!out.data) return ENG_ERR_BAD_ARG;
    int32_t n = 0;
    while (n < out.len && g_gp_count > 0) {
        out.data[n] = g_gp_ring[g_gp_head];
        g_gp_head = (g_gp_head + 1) % ENG_GP_RING;
        g_gp_count--;
        n++;
    }
    return n;
}

int32_t eng_gamepad_vibrate(int32_t slot, float weak, float strong) {
    if (slot < 0 || slot >= ENG_GAMEPAD_MAX) return ENG_ERR_BAD_ARG;
    if (!g_gamepads[slot].present) return ENG_ERR_BAD_ARG;
    // Pass-through hook (R-INP-6): GLFW has no haptics API — the request
    // is accepted and dropped. A haptics-capable backend plugs in here.
    (void)weak; (void)strong;
    return ENG_OK;
}

void eng_gamepad_inject_connect(int32_t slot) {
    eng__gamepad_hotplug(slot, 1);
}

void eng_gamepad_inject_disconnect(int32_t slot) {
    eng__gamepad_hotplug(slot, 0);
}

void eng_gamepad_inject_axis(int32_t slot, int32_t axis, float value) {
    eng__gamepad_set_axis(slot, axis, value);
}

void eng_gamepad_inject_button(int32_t slot, int32_t button, int32_t pressed) {
    eng__gamepad_set_button(slot, button, pressed);
}
