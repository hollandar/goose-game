# `camera` — architecture

Perspective/ortho camera components, the first-person controller
(physics-backed or fallback), the editor fly camera and multi-camera
render tags.

**Design (authoritative):** [DESIGN.md §3 — module
map](../../DESIGN.md) (the `camera` row), [§10.2 — built-in
components](../../DESIGN.md).
**API:** [docs/api/camera.md](../api/camera.md)

## Key points

- **Thin, pure-Goose module**: cameras are view/projection math plus
  controller state over scene transforms — no shim, no native state.
- **First-person controller** uses `physics` when available; the
  fallback is a kinematic AABB sweep (R-CAM-2) so the camera works
  without a physics world.
- **Editor fly camera**: free-fly navigation; the viewport can switch to
  viewing via the scene camera entity without disturbing either
  camera's state (R-CAM-4).
- `view`/`projection`/`view_projection` produce the `vec4<f64>[4]`
  matrices render and the editor viewport consume; multi-camera scenes
  tag which camera a pass renders with.

## Camera shake (R-CAM-5)

The requirement asks for shake/impulse *hooks* — API-only, effects
authored in game code — so `camera` ships the envelope mechanism and
nothing more: no built-in effects, no camera mutation.

- **`ShakeState`** is the envelope: time, positional amplitude (m),
  rotational amplitude (rad), frequency (Hz), decay rate. One state per
  shake source; games layer sources game-side (sum the offsets).
- **`shake_kick`** is the impulse hook: amplitudes stack as a max (a
  weaker kick never shrinks an active shake; a stronger one raises the
  bound and restarts the clock), freq/decay always take the kick's
  values. To replace rather than stack, reset the state first.
- **`shake_update`** advances one frame: the clock moves by dt and both
  amplitudes shrink by (1 − decay·dt), floored at 0 — a geometric decay,
  plain arithmetic only.
- **`shake_offset` / `shake_angles`** read the envelope: a three-phase
  rotating circle per axis (no axis-aligned stutter), angles phase-shifted
  a sixth of a turn from position so the two never peak in lockstep.
- **Determinism (ADR-13):** the oscillation runs on `detmath::sin` — the
  pinned kernels, host-identical bits — and the decay is plain
  arithmetic (no exp), so a kick/update sequence is bit-reproducible
  everywhere. `test/unit/217_camera_shake` pins it.
- **Application pattern:** offsets go on a *render copy* of the camera,
  never the base — the offsets are per-frame deltas, accumulating them
  into the base would drift:

  ```goose
  var rcam = base;                            // the render copy
  rcam.pos = rcam.pos + camera::shake_offset(shake);
  let a = camera::shake_angles(shake);        // (yaw, pitch, roll)
  rcam.yaw = rcam.yaw + a.x;
  rcam.pitch = rcam.pitch + a.y;
  ```
