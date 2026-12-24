# `editor` — architecture

The editor shell, docking layout, 3D viewport, the hierarchy/inspector/
asset-browser/material/animation panels, gizmos, picking, play modes,
profiler, console and the keybinding UI.

**Design (authoritative):** [DESIGN.md §15 — editor
design](../../DESIGN.md) (integration §15.1, structure §15.2, viewport
§15.3, play modes §15.4, exclusion §15.5).
**API:** [docs/api/editor.md](../api/editor.md)

## Key points

- **ImGui behind a shim**: the docking branch + its Vulkan & GLFW
  backends ride `eng_imgui_*` (the `imgui` module is that backend's
  surface); the editor never links ImGui directly.
- **Draws through the engine's frame graph**: ImGui draw data becomes a
  pass after transparents (R-REN-12, R-EDIT-14) — the editor is a
  consumer of `render`, not a second renderer.
- **The viewport** renders the scene offscreen (HDR → tonemap → LDR)
  and lands it as a texture in the panel; picking/gizmos map mouse →
  viewport pixels (`screen_ray`, `pick_mouse`, `world_to_px`).
- **Play modes** (§15.4): stop/play/pause with an "unsaved edits"
  prompt; play state gates which panels are live.
- **Out of shipping games** (§15.5): the editor is excluded from game
  binaries — the symbol-level exclusion audit is M7-T6's Windows pass.
- Keybinding UI + persistence ride `input`'s bindings layer (M6-T13);
  the console/stats bars read `engine`'s log + `profiler`'s counters.
