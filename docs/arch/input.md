# `input` — architecture

The raw event drain, action definitions/state, bindings + rebinding +
persistence, contexts, mouse capture modes and gamepad.

**Design (authoritative):** [DESIGN.md §14 — input
design](../../DESIGN.md).
**API:** [docs/api/input.md](../api/input.md)

## Key points

- **Drain → fold → snapshot**: `engine::pump()` decodes the shim's raw
  events into `engine::Event`s on the `Window` snapshot; `input::pump(w)`
  folds that snapshot into the action layer's edge latches and
  accumulators; `input::update()` computes the ONE per-frame action
  snapshot (R-INP-7) and consumes the frame-scoped latches.
- **Actions are a startup-built table**: `action_define(name, axis?)`
  returns a 1-based handle; `bind(handle, src, code, mods)` maps action
  → raw input. Contexts scope which actions are live.
- **Bindings persist** to `bindings.json` (per-profile); the editor's
  keybinding UI (M6-T13) rebinds and saves through this layer.
- **Tests need no window**: `input::feed(ev)` drives synthetic events
  through the same fold path.
- Mouse capture modes (the FP camera's mouse-look) and gamepad state
  ride the same snapshot.
