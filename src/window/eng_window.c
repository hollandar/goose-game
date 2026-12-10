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