// Native unit test: the core shim (M0-T3, PLAN.md).
// Plain C, no framework — a failed check aborts and ctest reports it.
// NOTE: deliberately not <assert.h>: Release presets define NDEBUG, which
// would compile the checks out and make the test vacuous.
// Wired in CMakeLists.txt (ENGINE_BUILD_TESTS); runs under every preset
// (dev/ci/asan), so it also exercises the ASan/UBSan build of the shims.
#include "eng_core.h"

#include <stdio.h>
#include <stdlib.h>

#define CHECK(cond)                                                             \
    do {                                                                          \
        if (!(cond)) {                                                           \
            fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond);      \
            abort();                                                              \
        }                                                                         \
    } while (0)

int main(void) {
    const uint64_t packed =
        ((uint64_t)ENGINE_VERSION_MAJOR << 32) |
        ((uint64_t)ENGINE_VERSION_MINOR << 16) |
        (uint64_t)ENGINE_VERSION_PATCH;
    // eng_version() must agree with the header macros (packing scheme
    // major<<32 | minor<<16 | patch — DESIGN.md §6.2).
    CHECK(eng_version() == packed);
    printf("test_core ok (engine v%u.%u.%u)\n",
           ENGINE_VERSION_MAJOR, ENGINE_VERSION_MINOR, ENGINE_VERSION_PATCH);
    return 0;
}