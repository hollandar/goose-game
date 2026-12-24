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
