// Minimal always-on check macro for native tests (M0-T3).
// Deliberately not <assert.h>: Release presets define NDEBUG, which would
// compile checks out and make tests vacuous.
#ifndef ENG_TEST_CHECK_H
#define ENG_TEST_CHECK_H

#include <stdio.h>
#include <stdlib.h>

#define CHECK(cond)                                                              \
    do {                                                                         \
        if (!(cond)) {                                                            \
            fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond);       \
            abort();                                                              \
        }                                                                         \
    } while (0)

#endif // ENG_TEST_CHECK_H