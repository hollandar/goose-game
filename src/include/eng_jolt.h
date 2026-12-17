// Jolt physics shim (M4-T1): version probe over the pinned Jolt Physics build.
// R-PHY-1: the engine requires Jolt Physics 5.x behind a C shim; the shim TU
// static_asserts the built headers against ENG_JOLT_REQUIRED_MAJOR, so a pin
// drift fails the build, not runtime. Flat C ABI (DESIGN.md §6.2) — Goose code
// never sees C++ types. The full physics API (system/world/body/shape/step/
// casts/constraints/character) lands with M4-T2/T3; this header grows with it.
#ifndef ENG_JOLT_H
#define ENG_JOLT_H

#include <stdint.h>

// C ABI on both sides: this header is included from C (tests, Goose's
// generated glue) and from the C++ shim TU (src/physics/eng_jolt.cpp),
// which implements it with extern "C" linkage. First shim header with a
// C++ consumer — the guard is the convention the rest follow as they grow.
#ifdef __cplusplus
extern "C" {
#endif

// Major line of Jolt Physics the engine builds against (R-PHY-1). Lives in the
// header so the ctest and the shim's static_assert check the same constant —
// bumping the pin is a deliberate, build-visible change.
#define ENG_JOLT_REQUIRED_MAJOR 5

// Packed Jolt version of the library engine_native actually built:
// major<<32 | minor<<16 | patch (same scheme as eng_version()). Read from
// Jolt's JPH_VERSION_* macros, so it reports the truth about the pinned build
// rather than a hardcoded guess.
uint64_t eng_jolt_version(void);

#ifdef __cplusplus
}
#endif

#endif // ENG_JOLT_H
