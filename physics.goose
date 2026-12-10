// physics — Jolt world wrapper: rigid bodies & shapes, ECS sync, fixed
// stepping & interpolation, character controller, ray/shape casts,
// constraints, debug shapes.
// REQUIREMENTS R-PHY-*; DESIGN.md §3/§13. Stubs at M0-T2; substance
// from M4-T3.
namespace physics;

/// Module name, for import verification and diagnostics.
fn name() -> u8[:] { "physics" }
