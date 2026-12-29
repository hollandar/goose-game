// Deterministic math shim — ADR-13 (M8-T1, PLAN.md).
//
// Pinned sin/cos/atan2 (f64) for the simulation path. The 04_physics
// and 05_game gates hash coarse movement and discrete gameplay outcomes,
// respectively, and check physics poses with tolerances. The pin does
// not guarantee identical physics trajectories. The stdlib's sin/cos resolve to host
// libm, whose IFUNC dispatch varies by CPU — sin(PI) is not
// bit-identically zero across libm implementations, and the ~1e-16 wish-
// velocity difference amplifies through contact/friction dynamics into a
// divergent trajectory (the c16efdaf/5204eb lottery; M7-T6 record,
// ADR-13). These implementations are fixed scalar algorithms — a
// three-term Cody-Waite reduction + Taylor kernels — compiled with
// pinned FP semantics (-ffp-contract=off, no fast-math, baseline ISA):
// scalar IEEE-754 correctly-rounded ops are bit-identical across hosts.
//
// NO libm — not even isnan/isinf/fabs/copysign. The NaN/inf/sign-bit
// tests are explicit comparisons and a memcpy bit cast, so the "no host
// libm on the sim path" property is auditable at a glance (the file
// references nothing outside its own code). Do not add fast-math to
// this target, ever — it would silently re-open the lottery.
//
// Accuracy envelope (measured vs glibc 2.43, ADR-13; ctest-verified in
// test/native/test_core.c):
//   * sin/cos: <= 2 ULP vs the host libm for |x| <= 1e5 rad, <= 3 ULP
//     for |x| <= 1e7. The engine's domain — camera yaw/pitch, director
//     angles — is |x| < 1e4, three orders of magnitude inside.
//   * atan2: <= 3 ULP measured (the ctest envelope allows <= 4 for
//     host-libm variance).
//   * Beyond the envelope the output stays deterministic (fixed
//     algorithm, no host input) but is no longer contractually accurate:
//     the Cody-Waite products lose exactness past |k| >= 2^24 and the
//     kernels' output is no longer bounded by [-1, 1]. Unreachable in
//     practice; the int64 quotient guard returns NaN past |x| ~ 1.4e19.
//
// Conventions: DESIGN.md §6.2 — eng_ prefix, flat C types only.
#ifndef ENG_DETMATH_H
#define ENG_DETMATH_H

// Pinned sine (x in radians). Contract:
//   * NaN in -> NaN out (payload preserved); +-inf in -> NaN out
//     (C99-consistent);
//   * +-0 preserved (sin(-0) = -0);
//   * |x| <= 1e5: <= 2 ULP vs the host libm (<= 3 ULP to 1e7);
//   * beyond the envelope: deterministic, not contractually accurate
//     (see above); |x| >= ~1.4e19 -> NaN (the int64 quotient is no
//     longer representable).
double eng_detmath_sin(double x);

// Pinned cosine — same contract as eng_detmath_sin (cos(+-0) = 1).
double eng_detmath_cos(double x);

// Pinned atan2(y, x). Full C99 special-case table (signed zeros,
// infinities, quadrants, NaN propagation) — verified exact in
// test/native/test_core.c; <= 3 ULP vs the host libm elsewhere
// (measured; ctest envelope <= 4).
double eng_detmath_atan2(double y, double x);

#endif // ENG_DETMATH_H
