// Native unit test: the Jolt build integration (M4-T1, PLAN.md, R-PHY-1).
// Plain C, no framework — a failed check aborts and ctest reports it.
// Pure CPU: no Vulkan, no display, no runtime deps — runs under every preset
// (dev/ci/asan), so it also proves the shim + pinned Jolt headers compile
// cleanly under ASan/UBSan. Wired in CMakeLists.txt (ENGINE_BUILD_TESTS).
#include "check.h"
#include "eng_jolt.h"

#include <stdio.h>

int main(void) {
    const uint64_t v     = eng_jolt_version();
    const uint64_t major = v >> 32;
    const uint64_t minor = (v >> 16) & 0xffffu;
    const uint64_t patch = v & 0xffffu;

    // R-PHY-1: the engine requires Jolt Physics 5.x — eng_jolt_version() must
    // report the major of the library engine_native built against. (The shim
    // TU static_asserts the same constant against Jolt's own JPH_VERSION_MAJOR,
    // so a pin drift fails the build before this test ever runs.)
    CHECK(major == ENG_JOLT_REQUIRED_MAJOR);

    printf("test_jolt ok (Jolt v%llu.%llu.%llu)\n",
           (unsigned long long)major, (unsigned long long)minor,
           (unsigned long long)patch);
    return 0;
}
