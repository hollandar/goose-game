// camera — camera components (perspective/ortho, render tags),
// first-person controller (physics-backed via Jolt character controller,
// kinematic fallback), editor fly camera, multi-camera views.
// REQUIREMENTS R-CAM-*; DESIGN.md §3. Stubs at M0-T2; substance from
// M1-T8.
namespace camera;

/// Module name, for import verification and diagnostics.
fn name() -> u8[:] { "camera" }
