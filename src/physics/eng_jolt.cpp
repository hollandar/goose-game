// Jolt physics shim — M4-T1 build-integration slice (PLAN.md, R-PHY-1).
//
// R-PHY-1 requires Jolt Physics 5.x behind a C shim. This TU is the version
// probe: it proves the pinned Jolt headers compile into engine_native and
// exposes the built library's version to the C side (ctest `jolt`). The full
// shim core (system/world/body/shape/step, character controller, casts,
// constraints) lands in M4-T2/T3.
//
// Jolt's headers arrive through Jolt's own PUBLIC include dir (the repo
// root, plain -I — not -isystem). v5.7.0 is warning-clean under
// -Wall -Wextra -Werror, so the ENGINE_WERROR gate (ENGINE_SHIM_OBJECTS)
// passes today. If a future pin bump makes Jolt's headers noisy, move this
// probe into its own TU compiled warnings-off — the stb_impl/cgltf_impl
// pattern — rather than loosening the gate for shim code.
#include "eng_jolt.h"

#include <Jolt/Jolt.h>

// Version-check macro (R-PHY-1: "Jolt Physics 5.x"). If the pinned tag ever
// drifts off the 5.x line, fail the build here — not silently at runtime.
static_assert(JPH_VERSION_MAJOR == ENG_JOLT_REQUIRED_MAJOR,
              "R-PHY-1: the engine requires Jolt Physics 5.x. If this pin is "
              "ever bumped, update ENG_JOLT_REQUIRED_MAJOR (and "
              "PLAN/REQUIREMENTS) deliberately.");

// Packed Jolt version of the library engine_native built, using the engine's
// major<<32 | minor<<16 | patch scheme (matches eng_version()). Reads the
// JPH_VERSION_* macros from the pinned headers, so it reports what was really
// compiled against. References no Jolt symbols — a compile-time probe.
extern "C" uint64_t eng_jolt_version(void) {
    return ((uint64_t)JPH_VERSION_MAJOR << 32) |
           ((uint64_t)JPH_VERSION_MINOR << 16) |
           (uint64_t)JPH_VERSION_PATCH;
}
