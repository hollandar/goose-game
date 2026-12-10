// anim — skeletons & clips (from glTF), CPU pose evaluation, blending &
// crossfade, GPU skinning payload, playback, state machine, animation
// events.
// REQUIREMENTS R-ANIM-*; DESIGN.md §3/§12. Stubs at M0-T2; substance
// from M3-T1.
namespace anim;

/// Module name, for import verification and diagnostics.
fn name() -> u8[:] { "anim" }
