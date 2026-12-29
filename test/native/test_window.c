// Window shim test (M0-T4, PLAN.md): create → pump 10 iterations →
// synthetic resize observed through the event queue → destroy; bad handles
// are errors, not crashes.
//
// Registered by CMake only when the GLFW library is built; CI runs it
// under Xvfb, and again under ASan (detect_leaks=1) — "no leaks under the
// ASan preset" is part of the task's test criteria.
#include "check.h"
#include "eng_window.h"

#define GLFW_INCLUDE_NONE
#include <GLFW/glfw3.h>

#include <string.h>

// Build an EngStr (the { data, len } slice Goose's `const u8[:]` arrives as)
// from a C string literal, for the create call below.
static EngStr engstr(const char* s) {
    EngStr r;
    r.data = s;
    r.len = (int64_t)strlen(s);
    return r;
}

int main(void) {
    // --- create (M0-T1 stubs aside, this is the first real GLFW use) ---
    uint64_t win = eng_window_create(320, 240, engstr("engine window test"));
    CHECK(win != 0);
    if (win == 0) {
        fprintf(stderr, "create error: %s\n", eng_last_error());
        return 1;
    }

    CHECK(eng_window_should_close(win) == 0);

    // --- pump 10 iterations: poll must be stable with an empty queue ---
    // The Goose-facing slice pattern: a { data, len } buffer C fills up to
    // len and returns how many it drained (physics *_events_into shape).
    EngEvent evs[64];
    EngEventSlice out = { .data = evs, .len = 64 };
    for (int i = 0; i < 10; i++) {
        int32_t n = eng_window_poll_events(win, out);
        CHECK(n >= 0);
    }

    // Exercise the real callback with an absent slot, including a missed
    // disconnect and the distinction between hardware and injected devices.
    int slot = -1;
    for (int i = 0; i < ENG_GAMEPAD_MAX; i++) {
        if (!glfwJoystickPresent(i)) { slot = i; break; }
    }
    if (slot >= 0) {
        GLFWjoystickfun callback = glfwSetJoystickCallback(NULL);
        CHECK(callback != NULL);
        glfwSetJoystickCallback(callback);
        callback(-1, GLFW_CONNECTED);
        callback(ENG_GAMEPAD_MAX, GLFW_CONNECTED);
        callback(slot, GLFW_CONNECTED);
        CHECK(eng_gamepad_present(slot) == 1);
        CHECK(eng_window_poll_events(win, out) >= 0);
        CHECK(eng_gamepad_present(slot) == 0);

        callback(slot, GLFW_CONNECTED);
        callback(slot, GLFW_DISCONNECTED);
        eng_gamepad_inject_connect(slot);
        CHECK(eng_window_poll_events(win, out) >= 0);
        CHECK(eng_gamepad_present(slot) == 1);
        eng_gamepad_inject_disconnect(slot);
    }

    // --- synthetic resize through the same path as the GLFW callback ---
    eng_window_inject_resize(win, 640, 480);
    int32_t n = eng_window_poll_events(win, out);
    CHECK(n == 1);
    CHECK(evs[0].kind == ENG_EVENT_RESIZE);
    CHECK(evs[0].x == 640.0f);
    CHECK(evs[0].y == 480.0f);

    // --- state round-trips ---
    eng_window_set_title(win, "renamed");
    eng_window_set_size_limits(win, 100, 100, -1, -1); // -1 = no limit
    CHECK(eng_window_set_cursor_mode(win, 2) == ENG_OK); // hidden + locked
    CHECK(eng_window_get_cursor_mode(win) == 2);
    CHECK(eng_window_set_cursor_mode(win, 7) == ENG_ERR_BAD_ARG);
    CHECK(eng_window_set_cursor_mode(win, 0) == ENG_OK);
    CHECK(eng_window_set_vsync(win, 1) == ENG_OK);
    CHECK(eng_window_get_vsync(win) == 1);
    CHECK(eng_window_set_vsync(win, 0) == ENG_OK);

    int32_t fw = 0, fh = 0, ww = 0, wh = 0;
    CHECK(eng_window_framebuffer_size(win, &fw, &fh) == ENG_OK);
    CHECK(fw >= 1 && fh >= 1);
    CHECK(eng_window_size(win, &ww, &wh) == ENG_OK);
    CHECK(ww >= 1 && wh >= 1);

    // --- bad handles / null buffer are errors, not crashes ---
    EngEventSlice null_out = { .data = NULL, .len = 64 };
    CHECK(eng_window_poll_events(9999, out) == ENG_ERR_BAD_ARG);
    CHECK(eng_window_should_close(9999) == ENG_ERR_BAD_ARG);
    CHECK(eng_window_poll_events(0, out) == ENG_ERR_BAD_ARG);
    CHECK(eng_window_poll_events(win, null_out) == ENG_ERR_BAD_ARG);

    // --- a second window gets a different handle; destroys are clean ---
    uint64_t win2 = eng_window_create(64, 64, engstr("second"));
    CHECK(win2 != 0 && win2 != win);
    eng_window_destroy(win2);
    eng_window_destroy(win);
    eng_window_destroy(win); // double destroy: safe no-op
    CHECK(eng_window_should_close(win) == ENG_ERR_BAD_ARG);

    eng_window_term(); // GLFW teardown so ASan sees a clean exit
    printf("test_window ok\n");
    return 0;
}