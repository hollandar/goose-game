// Engine window/lifecycle shim — M0-T1 stubs + error reporting.
// The GLFW window itself lives in eng_window_glfw.c (compiled only when
// ENGINE_BUILD_GLFW is on; see CMakeLists.txt). See eng_window.h.
#include "eng_window.h"

#include <stdio.h>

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