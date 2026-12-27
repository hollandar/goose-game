// Native unit test: the core shim (M0-T3) + the deterministic math shim
// (M8-T1, ADR-13). Plain C, no framework — a failed check aborts and
// ctest reports it. Wired in CMakeLists.txt (ENGINE_BUILD_TESTS); runs
// under every preset (dev/ci/asan), so it also exercises the ASan/UBSan
// build of the shims.
//
// The detmath tests compare against the HOST libm — this test file may
// use libm; the shim itself must not (eng_detmath.c references none).
// The ULP envelope is measured in the ADR-13 record (glibc 2.43: sin/cos
// <= 2 ULP to 1e5, <= 3 to 1e7; atan2 <= 3). The pinned-value checks
// (sin(PI) bits, cos(PI) == -1) and the C99 special-case table are the
// regression net for the c16efdaf/5204eb lottery: those bits are now
// host-identical by construction.
#include "check.h"
#include "eng_core.h"
#include "eng_detmath.h"

#include <math.h> // host libm: the accuracy reference (test-only!)
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static int is_nan(double d) { return d != d; }

// Bit distance between two doubles (the prototype's ulp_diff): equal -> 0;
// a sign flip is a failure sentinel (1<<62), except where both magnitudes
// are negligible — a ~1e-16 result near a zero crossing carries no
// meaningful sign, and libm variants may disagree on it.
static long ulp_diff(double a, double b) {
    if (a == b) {
        return 0;
    }
    int64_t ba, bb;
    memcpy(&ba, &a, 8);
    memcpy(&bb, &b, 8);
    if ((ba < 0) != (bb < 0)) {
        double ma = a < 0 ? -a : a;
        double mb = b < 0 ? -b : b;
        if (ma < 1e-14 && mb < 1e-14) {
            return 0;
        }
        return 1L << 62;
    }
    return ba > bb ? (long)(ba - bb) : (long)(bb - ba);
}

int main(void) {
    const uint64_t packed =
        ((uint64_t)ENGINE_VERSION_MAJOR << 32) |
        ((uint64_t)ENGINE_VERSION_MINOR << 16) |
        (uint64_t)ENGINE_VERSION_PATCH;
    // eng_version() must agree with the header macros (packing scheme
    // major<<32 | minor<<16 | patch — DESIGN.md §6.2).
    CHECK(eng_version() == packed);

    // --- sin/cos: ULP envelope vs the host libm ----------------------------
    // Grids mirror the validated prototype sweep; the assert is the robust
    // <= 3 (measured <= 2 to 1e5, <= 3 to 1e7 — ADR-13; the margin covers
    // host-libm variance).
    const double PI = 3.141592653589793;
    long ms = 0, mc = 0;
    double worst_sx = 0, worst_cx = 0;
    for (int64_t i = -12567; i <= 12567; i++) { // [-2pi, 2pi], 5e-4 grid
        const double x = (double)i * 0.0005;
        long d = ulp_diff(eng_detmath_sin(x), sin(x));
        if (d > ms) { ms = d; worst_sx = x; }
        d = ulp_diff(eng_detmath_cos(x), cos(x));
        if (d > mc) { mc = d; worst_cx = x; }
    }
    for (int64_t i = -1000; i <= 1000; i++) { // [-1e6, 1e6], 1e3 grid
        const double x = (double)i * 1000.0;
        long d = ulp_diff(eng_detmath_sin(x), sin(x));
        if (d > ms) { ms = d; worst_sx = x; }
        d = ulp_diff(eng_detmath_cos(x), cos(x));
        if (d > mc) { mc = d; worst_cx = x; }
    }
    for (int64_t i = -10; i <= 10; i++) { // [-1e6, 1e6], 1e5 grid
        const double x = (double)i * 100000.0;
        long d = ulp_diff(eng_detmath_sin(x), sin(x));
        if (d > ms) { ms = d; worst_sx = x; }
        d = ulp_diff(eng_detmath_cos(x), cos(x));
        if (d > mc) { mc = d; worst_cx = x; }
    }
    const double edges[] = {
        1e6, -1e6, 16777216.0, -16777216.0, 8388608.0, 1e7, -1e7,
        PI, -PI, 6.283185307179586, -6.283185307179586,
        1.5707963267948966, -1.5707963267948966,
        0.0, -0.0, 1e-300, -1e-300, 5e-324, -5e-324,
    };
    for (size_t i = 0; i < sizeof(edges) / sizeof(edges[0]); i++) {
        const double x = edges[i];
        long d = ulp_diff(eng_detmath_sin(x), sin(x));
        if (d > ms) { ms = d; worst_sx = x; }
        d = ulp_diff(eng_detmath_cos(x), cos(x));
        if (d > mc) { mc = d; worst_cx = x; }
    }
    if (ms > 3) {
        printf("detmath sin: max %ld ULP at x=%.17g\n", ms, worst_sx);
    }
    if (mc > 3) {
        printf("detmath cos: max %ld ULP at x=%.17g\n", mc, worst_cx);
    }
    CHECK(ms <= 3);
    CHECK(mc <= 3);

    // --- pinned values: the lottery regression net -------------------------
    // sin(PI_double): the c16efdaf/5204eb root cause was libm variants
    // disagreeing on these bits (~1e-16 wish-velocity difference,
    // amplified over 370 frames of contact dynamics). Pinned: identical
    // on every host by construction. NOTE this is the correctly-rounded
    // sin(PI_d) — PI_d != pi, so the value is ~1.22e-16, NOT zero.
    CHECK(eng_detmath_sin(PI) == 1.2246467991473532e-16);
    CHECK(eng_detmath_cos(PI) == -1.0);
    // Signed zeros: sin(-0) = -0, cos(+-0) = 1.
    CHECK(eng_detmath_sin(0.0) == 0.0);
    CHECK(!signbit(eng_detmath_sin(0.0)));
    CHECK(signbit(eng_detmath_sin(-0.0)));
    CHECK(eng_detmath_cos(0.0) == 1.0);
    CHECK(eng_detmath_cos(-0.0) == 1.0);

    // --- NaN/inf contract (C99-consistent) ----------------------------------
    CHECK(is_nan(eng_detmath_sin(NAN)));
    CHECK(is_nan(eng_detmath_cos(NAN)));
    CHECK(is_nan(eng_detmath_sin(INFINITY)));
    CHECK(is_nan(eng_detmath_sin(-INFINITY)));
    CHECK(is_nan(eng_detmath_cos(INFINITY)));
    CHECK(is_nan(eng_detmath_cos(-INFINITY)));
    // Past the int64 quotient guard (|x| >= ~1.4e19): NaN, per contract.
    CHECK(is_nan(eng_detmath_sin(1.5e19)));
    CHECK(is_nan(eng_detmath_cos(-1.5e19)));

    // --- determinism self-check ---------------------------------------------
    // The sim-path contract is "same bits, every host, every run": within
    // one process that means a pure function — no hidden state, no host
    // libm — so same input -> identical bits. (Cross-host identity is the
    // golden-hash gates' job; cross-runner identity is CI's.)
    for (int64_t i = -1000; i <= 1000; i++) {
        const double x = (double)i * 0.001;
        const double s1 = eng_detmath_sin(x), s2 = eng_detmath_sin(x);
        const double c1 = eng_detmath_cos(x), c2 = eng_detmath_cos(x);
        int64_t b1, b2;
        memcpy(&b1, &s1, 8); memcpy(&b2, &s2, 8);
        CHECK(b1 == b2);
        memcpy(&b1, &c1, 8); memcpy(&b2, &c2, 8);
        CHECK(b1 == b2);
    }

    // --- atan2: ULP envelope ------------------------------------------------
    // Deterministic LCG pairs (no rand() — reproducible across runs and
    // hosts), mirroring the prototype's random sweep. Measured <= 3 ULP
    // vs glibc 2.43; the assert allows <= 4 for host-libm variance.
    long ma = 0;
    double worst_ay = 0, worst_ax = 0;
    uint64_t st = 0x243F6A8885A308D3ull; // fixed seed (pi digits)
    for (int n = 0; n < 25000; n++) {
        st = st * 6364136223846793005ull + 1442695040888963407ull;
        const double y =
            (double)(int64_t)(st >> 11) * (20.0 / 9007199254740992.0) - 10.0;
        st = st * 6364136223846793005ull + 1442695040888963407ull;
        const double xx =
            (double)(int64_t)(st >> 11) * (20.0 / 9007199254740992.0) - 10.0;
        const long d = ulp_diff(eng_detmath_atan2(y, xx), atan2(y, xx));
        if (d > ma) { ma = d; worst_ay = y; worst_ax = xx; }
    }
    for (int n = 0; n < 5000; n++) { // wide-magnitude band, +-1e6
        st = st * 6364136223846793005ull + 1442695040888963407ull;
        const double y =
            (double)(int64_t)(st >> 11) * (2e6 / 9007199254740992.0) - 1e6;
        st = st * 6364136223846793005ull + 1442695040888963407ull;
        const double xx =
            (double)(int64_t)(st >> 11) * (2e6 / 9007199254740992.0) - 1e6;
        const long d = ulp_diff(eng_detmath_atan2(y, xx), atan2(y, xx));
        if (d > ma) { ma = d; worst_ay = y; worst_ax = xx; }
    }
    // Extreme-ratio pairs (overflow to inf inside the reduction).
    const double er[][2] = {
        {1e300, 1}, {1, 1e-300}, {1e-300, 1e300}, {-1e300, 1}, {1, -1e300},
        {5e-324, 1}, {1, 5e-324}, {5e-324, -1},
    };
    for (size_t i = 0; i < sizeof(er) / sizeof(er[0]); i++) {
        const long d =
            ulp_diff(eng_detmath_atan2(er[i][0], er[i][1]),
                     atan2(er[i][0], er[i][1]));
        if (d > ma) { ma = d; worst_ay = er[i][0]; worst_ax = er[i][1]; }
    }
    if (ma > 4) {
        printf("detmath atan2: max %ld ULP at (y=%.17g, x=%.17g)\n",
               ma, worst_ay, worst_ax);
    }
    CHECK(ma <= 4);

    // --- atan2: the C99 special-case table (bit-exact) ----------------------
    struct { double y, x, want; } cases[] = {
        { 0.0,   1.0,      0.0 },                  // atan2(+0,+1)  = +0
        {-0.0,   1.0,     -0.0 },                  // atan2(-0,+1)  = -0
        { 0.0,  -1.0,      PI },                   // atan2(+0,-1)  = +pi
        {-0.0,  -1.0,     -PI },                   // atan2(-0,-1)  = -pi
        { 1.0,   0.0,      1.5707963267948966 },   // atan2(+1,+0)  = +pi/2
        {-1.0,  -0.0,     -1.5707963267948966 },   // atan2(-1,-0)  = -pi/2
        { 0.0,   0.0,      0.0 },                  // atan2(+0,+0)  = +0
        {-0.0,   0.0,     -0.0 },                  // atan2(-0,+0)  = -0
        { 0.0,  -0.0,      PI },                   // atan2(+0,-0)  = +pi
        {-0.0,  -0.0,     -PI },                   // atan2(-0,-0)  = -pi
        { 1.0,   INFINITY,  0.0 },                 // atan2(+1,+inf)  = +0
        {-1.0,   INFINITY, -0.0 },                 // atan2(-1,+inf)  = -0
        { 1.0,  -INFINITY,  PI },                  // atan2(+1,-inf)  = +pi
        {-1.0,  -INFINITY, -PI },                  // atan2(-1,-inf)  = -pi
        { INFINITY,  1.0,      1.5707963267948966 }, // atan2(+inf,+1)  = +pi/2
        { INFINITY, -1.0,     1.5707963267948966 }, // atan2(+inf,-1)  = +pi/2
        {-INFINITY,  1.0,     -1.5707963267948966}, // atan2(-inf,+1)  = -pi/2
        { INFINITY,  INFINITY, 0.7853981633974483 }, // atan2(+inf,+inf) = +pi/4
        { INFINITY, -INFINITY, 2.356194490192345 },  // atan2(+inf,-inf) = +3pi/4
        {-INFINITY, -INFINITY, -2.356194490192345},  // atan2(-inf,-inf) = -3pi/4
        {-INFINITY,  INFINITY, -0.7853981633974483}, // atan2(-inf,+inf) = -pi/4
    };
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        const double got = eng_detmath_atan2(cases[i].y, cases[i].x);
        CHECK(got == cases[i].want);
        if (cases[i].want == 0.0) {
            // == conflates +-0; the sign bit is the contract.
            CHECK(signbit(got) == signbit(cases[i].want));
        }
    }
    // NaN propagation (either argument NaN -> NaN, C99).
    CHECK(is_nan(eng_detmath_atan2(NAN, 1.0)));
    CHECK(is_nan(eng_detmath_atan2(1.0, NAN)));
    CHECK(is_nan(eng_detmath_atan2(NAN, NAN)));
    CHECK(is_nan(eng_detmath_atan2(NAN, INFINITY)));

    printf("test_core ok (engine v%u.%u.%u + detmath)\n",
           ENGINE_VERSION_MAJOR, ENGINE_VERSION_MINOR, ENGINE_VERSION_PATCH);
    return 0;
}
