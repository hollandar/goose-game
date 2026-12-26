// Engine core shim — M0-T1 skeleton + M0-T8 time services. See eng_core.h.
#include "eng_core.h"

#include <time.h>

#if defined(_WIN32)
// M7-T6 Windows sign-off: eng_now_ns needs sub-millisecond resolution —
// QueryPerformanceCounter is the platform's monotonic clock (GLFW uses
// the same source). MSVC's <time.h> lacks CLOCK_MONOTONIC, so without
// this the clock() fallback quantized dt to ~1ms and the profiler's
// sub-ms physics EMA read 0 (211_profiler "A physics EMA positive").
#include <windows.h>
#endif

uint64_t eng_version(void) {
    return ((uint64_t)ENGINE_VERSION_MAJOR << 32) |
           ((uint64_t)ENGINE_VERSION_MINOR << 16) |
           ((uint64_t)ENGINE_VERSION_PATCH);
}

// Monotonic nanosecond clock (M0-T8). CLOCK_MONOTONIC is the right source
// for frame deltas (never runs backwards, ignores wall-clock steps). The
// POSIX path is what CI (Linux) uses; the clock() fallback keeps the shim
// compiling on platforms without clock_gettime (its resolution is coarse,
// which only affects dt smoothness, never correctness of the loop).
uint64_t eng_now_ns(void) {
#if defined(CLOCK_MONOTONIC)
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) == 0) {
        return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
    }
    // Fall through to the portable path if clock_gettime is unavailable.
#endif
#if defined(_WIN32)
    // M7-T6 Windows sign-off: QPC before the clock() fallback (see the
    // include note above). The frequency is constant per boot; the
    // static init is idempotent if two threads race the first call.
    static double qpc_ns_per_tick = 0.0;
    LARGE_INTEGER t, f;
    if (qpc_ns_per_tick == 0.0 && QueryPerformanceFrequency(&f) &&
            f.QuadPart > 0) {
        qpc_ns_per_tick = 1.0e9 / (double)f.QuadPart;
    }
    if (qpc_ns_per_tick > 0.0 && QueryPerformanceCounter(&t)) {
        return (uint64_t)((double)t.QuadPart * qpc_ns_per_tick);
    }
    // Fall through to the portable path if QPC is unavailable.
#endif
    return (uint64_t)((double)clock() * (1.0e9 / (double)CLOCKS_PER_SEC));
}
