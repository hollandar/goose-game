# `anim` — architecture

Skeleton/clip data, CPU pose evaluation, the GPU skinning payload,
playback, blending and the state machine.

**Design (authoritative):** [DESIGN.md §12 — animation
design](../../DESIGN.md).
**API:** [docs/api/anim.md](../api/anim.md)

## Key points

- **Pure Goose** (render consumes the output): skeleton {joint names,
  parents, IBMs} and clip {tracks: (joint, path, times, values)} load
  from glTF descriptors and are **shared across instances** (R-ANIM-6).
- **CPU evaluation**: binary keyframe search + quat slerp / linear
  interp (STEP tracks hold the lower key — glTF semantics); the same
  path feeds blending, editor preview, animation events and the GPU
  skinning payload.
- **Blending**: weighted pose composition in the CPU pose layer;
  crossfade = two clips with time-varying weights (R-ANIM-4).
- **Playback + state machine**: playback handles (speed/loop/range/
  seek), machine states with transitions, and marker events fired
  through the update path.
- The GPU side is the palette: `skeleton_palette` bakes the pose into
  the bone matrix array render's skinning pass consumes.
