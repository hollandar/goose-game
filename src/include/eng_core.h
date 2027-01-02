// Engine core shim: version + engine-wide constants.
// M0-T1 skeleton (PLAN.md); real subsystem lifecycle grows per milestone.
// Conventions: DESIGN.md §6.2 — eng_ prefix, flat C types only.
#ifndef ENG_CORE_H
#define ENG_CORE_H

#include <stdint.h>

#define ENGINE_VERSION_MAJOR 0
#define ENGINE_VERSION_MINOR 2
#define ENGINE_VERSION_PATCH 0

// Packed engine version: major<<32 | minor<<16 | patch.
uint64_t eng_version(void);

// Monotonic clock in nanoseconds (M0-T8 time services). Suitable for
// frame-delta timing: never goes backwards, unaffected by wall-clock
// changes. POSIX CLOCK_MONOTONIC where available; a portable fallback
// (clock()) otherwise. Returned as u64 so Goose can do f64 dt math on it.
uint64_t eng_now_ns(void);

#endif // ENG_CORE_H
