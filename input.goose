// input — raw event drain from the window shim, action definitions &
// per-frame state snapshots, bindings with rebinding + persistence,
// contexts, mouse capture modes, gamepad normalization.
// REQUIREMENTS R-INP-*; DESIGN.md §3/§14. Stubs at M0-T2; substance
// from M5-T4 (raw plumbing exists from M0-T5).
namespace input;

/// Module name, for import verification and diagnostics.
fn name() -> u8[:] { "input" }
