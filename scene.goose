// scene — entity arena (generation-checked ids), built-in components
// (Transform, MeshRenderer, Light, Camera, RigidBody, ...), transform
// hierarchy & world-transform system, scene serialization, prefab
// instantiation, event bus.
// REQUIREMENTS R-ENT-*, R-LOOP-3; DESIGN.md §3/§10. Stubs at M0-T2;
// substance from M1-T11.
namespace scene;

/// Module name, for import verification and diagnostics.
fn name() -> u8[:] { "scene" }
