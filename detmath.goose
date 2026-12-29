// detmath — deterministic math for the simulation path (M8-T1, ADR-13).
//
// The 05_game gameplay gate hashes discrete simulation outcomes bit-exactly,
// so every transcendental feeding that gate must produce the same bits on
// every host. The 04_physics gate hashes stable run metadata and validates
// dynamic poses with tolerant bounds. The stdlib's sin/cos/atan2
// resolve to host libm, whose IFUNC dispatch varies by CPU — the
// c16efdaf/5204eb lottery (M7-T6 record; ADR-13 has the full diagnosis).
// These wrappers bind the eng_detmath shim: fixed scalar algorithms
// (3-term Cody-Waite reduction + Taylor kernels) compiled with pinned FP
// semantics (-ffp-contract=off, no fast-math), so the bits are
// host-identical by construction for the gameplay hash path.
//
// Accuracy vs the host libm: <= 2 ULP for |x| <= 1e5 rad, <= 3 ULP to
// 1e7 (sin/cos); <= 3 ULP (atan2) — ctest-verified, ADR-13. The
// engine's angle domain is |x| < 1e4, three orders of magnitude inside.
// Non-hash paths (sky, editor, render debug) may keep the stdlib; the
// structural image goldens absorb their ULP variance (R-NF-4).
//
// The extern bindings below are the raw shim layer — private by
// convention (doc_lint's rule); the typed wrappers are the API.
namespace detmath;

extern fn eng_detmath_sin(x: f64) -> f64 = "eng_detmath_sin";
extern fn eng_detmath_cos(x: f64) -> f64 = "eng_detmath_cos";
extern fn eng_detmath_atan2(y: f64, x: f64) -> f64 = "eng_detmath_atan2";

/// Module name, for import verification and diagnostics.
/// Example:
///     let n = detmath::name();
fn name() -> u8[:] { "detmath" }

/// Pinned deterministic sine (x in radians) — the same bits on every
/// host (ADR-13). Contract: NaN in -> NaN out; +-inf in -> NaN out;
/// +-0 preserved (sin(-0) = -0); <= 2 ULP vs the host libm for
/// |x| <= 1e5, <= 3 ULP to 1e7. Use for anything feeding a hash
/// (camera directions, director angles); the stdlib's sin is for
/// render-only paths.
/// Example:
///     var s = detmath::sin(0.0);   // 0.0 — the same bits on every host
fn sin(x: f64) -> f64 {
    return eng_detmath_sin(x);
}

/// Pinned deterministic cosine — same contract as detmath::sin
/// (cos(+-0) = 1).
/// Example:
///     var c = detmath::cos(0.0);   // 1.0
fn cos(x: f64) -> f64 {
    return eng_detmath_cos(x);
}

/// Pinned deterministic atan2(y, x) — the full C99 special-case table
/// (signed zeros, infinities, quadrants, NaN propagation), <= 3 ULP vs
/// the host libm elsewhere (ctest-verified).
/// Example:
///     var a = detmath::atan2(1.0, 1.0);   // ~0.7853981633974483 (pi/4)
fn atan2(y: f64, x: f64) -> f64 {
    return eng_detmath_atan2(y, x);
}
