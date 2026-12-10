// Engine core shim — M0-T1 skeleton + M0-T8 time services. See eng_core.h.
#include "eng_core.h"

#include <time.h>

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
    return (uint64_t)((double)clock() * (1.0e9 / (double)CLOCKS_PER_SEC));
}
