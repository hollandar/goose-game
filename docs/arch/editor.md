# `editor` — architecture

The editor shell, docking layout, 3D viewport, the hierarchy/inspector/
asset-browser/material/animation panels, gizmos, picking, play modes,
profiler, console and the keybinding UI.

**Design (authoritative):** [DESIGN.md §15 — editor
design](../../DESIGN.md) (integration §15.1, structure §15.2, viewport
§15.3, play modes §15.4, exclusion §15.5).
**API:** [docs/api/editor.md](../api/editor.md)

This page is the implementation map — where each DESIGN §15.2 structure
piece actually lives and the wiring patterns a new panel/field follows.
Function names, not line numbers (those drift).

## Key points

- **ImGui behind a shim**: the docking branch + its Vulkan & GLFW
  backends ride `eng_imgui_*` (the `imgui` module is that backend's
  surface); the editor never links ImGui directly.
- **`editor.goose` declares zero `extern fn`** — every C call goes
  through `imgui.goose` wrappers. The C boundary is one file thick.
- **No C-side editor state module**: all editor state is Goose-side —
  the `Shell` struct (panel state) + module globals (`g_play_state`,
  `g_browser_files`, …). `src/editor/` contains only the shim.
- **Draws through the engine's frame graph**: ImGui draw data becomes a
  pass after transparents (R-REN-12, R-EDIT-14) — the editor is a
  consumer of `render`, not a second renderer.
- **The viewport** renders the scene offscreen (HDR → tonemap → LDR)
  and lands it as a texture in the panel; picking/gizmos map mouse →
  viewport pixels (`screen_ray`, `pick_mouse`, `world_to_px`).
- **Play modes** (§15.4): stop/play/pause with an "unsaved edits"
  prompt; play state gates which panels are live.
- **Out of shipping games** (§15.5): the editor is excluded from game
  binaries by archive-member granularity, not a preprocessor flag —
  the symbol-level exclusion audit is M6-T16 (`nm` + size diff;
  M7-T6 is the cross-platform best-effort pass).
- **App-driven**: the engine never auto-runs the editor. A game
  imports `engine.editor` and drives `shell_new/init/frame` itself,
  gated on `Config.editor` (the `--editor` CLI flag) — `examples/
  05_game/game.goose` is the canonical integration.
- Keybinding UI + persistence ride `input`'s bindings layer (M6-T13);
  the console/stats bars read `engine`'s log + `profiler`'s counters.

## File map

| File | Role |
|---|---|
| `editor.goose` | the whole editor, sectioned by `// ===` banners: panel identity constants → layout persistence → the shell → play modes → viewport camera/GPU → picking → gizmo (+ meshes) → selection (+ multi-select) → hierarchy → inspector → browser → materials → physics panel → stats → console → keybinds → animation preview |
| `imgui.goose` | the `eng_imgui_*` extern block + typed wrappers (the editor's only C surface) |
| `src/editor/eng_imgui.cpp` | the C shim over vendored Dear ImGui (context table, frame lifecycle, input feed, widgets, dock builders, ini, draw-data export) |
| `src/include/eng_imgui.h` | the shim's public header (`extern "C"` guarded — unguarded symbols come out C++-mangled and the Goose link fails) |
| `vendor/imgui/` | verbatim upstream copy (README pins the rules); no upstream backend compiled — input rides the engine's event ring, rendering rides the frame graph (ADR-09) |

The banner ↔ panel correspondence matches DESIGN.md §15.2's tree:
`shell`, `viewport`, `hierarchy`, `inspector`, `browser`, `materials`,
`animview`, `playmode`, `profconsole`, `keys` — plus the physics debug
panel (M6-T10), which §15.2 folds under profconsole.

## Shell lifecycle

- **`Shell`** carries every panel's state: one `show_*` visibility flag
  per panel (i32 — `imgui::checkbox`'s storage), per-panel buffers and
  handles, and the viewport image rect (`vp_x/y/w/h` — the root's
  mouse→pixel mapping reads it). Hard constraint: the struct's one
  resizable field (`layout: u8[>..]`) rides **last**; new fields go
  above it.
- **`shell_new`** → all-visible defaults, `default_pending`, one warm-up
  frame. **`shell_init(s, ctx, path)`** loads the layout ini (absent
  file = keep defaults). **`shell_frame`** wraps `shell_frame_once`
  with the warm-up loop (ImGui's first-frame restore glitch — the ini
  carries SizeRefs, not live rects) and the break-into-editor ack
  (`engine::console_broke`/`console_ack_break`).
- **Frame order** (`shell_frame_once`): menu bar → panels → play prompt
  → viewport.
- **`draw_menu_bar`** holds the View menu's visibility checkboxes;
  **`draw_panels`** is the visibility dispatch — each panel is
  `if show != 0 { begin → draw → end }`. A hidden panel is **not
  submitted at all** (ImGui round-trips hidden state as "absent" in
  the ini — the hidden-cycle tests assert this per panel).
- **Layout persistence** (R-EDIT-13): `layout_path(app)` →
  `$XDG_CONFIG_HOME/<app>/editor.ini` (HOME fallback); `layout_save/
  load` round-trip window geometry + `[Docking][Data]`. `build_default_layout`
  builds the dockspace: viewport center, console strip bottom
  (`CONSOLE_FRAC`), right column (`PANELS_FRAC`) split hier/inspector/
  browser/materials/physics by the `*_FRAC` fractions.

## Inspector pattern (M6-T6)

There is **no component-type registry** — `draw_inspector` is a
hardcoded `mask & scene::COMP_*` → `insp_section_*` chain, with
`insp_section_environment` as the scene-global (non-entity) section
and the multi-select shared-component note above it.

- **Selection**: `insp_primary(sel)` is the stale-fall-through primary;
  `insp_shared_mask(sel)` ANDs `scene::component_mask` over the primary
  + extras and masks with `COMP_ALL` — so a new component type gets
  multi-select narrowing for free.
- **Section template** (e.g. `insp_section_rigid_body`):
  `collapsing_header` early-return → component `get` → local mutable
  copy → widgets setting `changed` → **one** apply at the end through
  an `insp_apply_*` helper (clamp + `play_mark_edit()` on success).
- **Adding a component type** is a `scene.goose` edit first: a new
  `COMP_*` bit (next free: 64), `COMP_ALL`, the get/set/remove trio,
  and a serialization slot + format-version bump (unknown bits are
  rejected on load). The editor then adds one mask branch.

## Persistence — three independent mechanisms

1. **Engine config JSON** (`engine.goose`): `Config` (title/window/
   vsync/validation/scene/editor/stats/debug), layered defaults → file
   → CLI. Feature settings do **not** extend `Config` — the precedent
   is `render.goose`'s own `Settings` layer (`settings_set/get/load/
   apply_args`) reading the **same** `config.json` under its own
   `"render"` section. A new feature's settings layer should mirror
   that.
2. **ImGui ini** (layout only — window geometry + dock tree; not app
   settings).
3. **Per-feature sidecars**: keybinds ride `input::bindings_path`
   (same XDG/HOME convention) with editor-side `kb_save/kb_reset`;
   materials save to a `.mat` path field (`MAT_PATH_DEFAULT`, seeded
   in `shell_init`). Status-text convention: `MAT_ST_*`/`KB_ST_*`
   constants + a `Shell.*_status` field + a status-text block in the
   panel.

## Preview & playback lifecycle

- **Panel-owned handles live in `Shell`** (`anim_pb`, `*_preview_tex`).
  The create/destroy pairing precedent is `anim_rebuild`:
  delete-old-then-create with validity guards, zeroing the field on
  every bail-out — the shape "preview does not leak handles" tests.
- **Root-owned offscreen chains** serve visual previews: the material
  and animation panels each get a second `ViewportGpu` chain created
  by the root, rendered per-frame gated on `shell.show_X != 0`, with
  the **else branch zeroing the texture field** (the panel skips the
  image when 0). Teardown mirrors creation.
- **Play mode** (`play_begin/pause/resume/apply_stop` + the unsaved-
  edits prompt): any editor mutation of live state calls
  `play_mark_edit()`.

## Debug overlays & counters

- **The cvar pattern** (physics, M4-T9): module-global `g_debug_draw`
  bool + `debug_draw_set/enabled`; the root calls the draw fn
  **unconditionally every frame** and the cvar is the only gate.
  Geometry rides `render::draw_mesh_ex` with `DRAW_LINES` — persistent
  unit meshes, no per-frame mesh churn (mind
  `ENG_RENDER_MAX_DRAW_SETS`).
- **The editor side** (`draw_physics`): frame-local `i32` mirror →
  checkbox → unconditional write-back. The overlay geometry itself is
  drawn by the root (gizmo/outline/`transform_overlay`); the shell
  only publishes the viewport image rect + `vp_clicked`.
- **Floating-window precedent**: Stats is a floating window, not a dock
  node (the right column's stack leaves docked panels degenerate);
  `show_stats` defaults hidden, raised by `--stats`.
- **Counter sources**: `render::stats_get` → `profiler::record` →
  `draw_stats`; the audio device forwards the mixer's underrun count
  as a `DeviceEvent` (the diagnostics counters' source).

## Shipping exclusion (§15.5)

There is **no `ENGINE_EDITOR`-style preprocessor define**. The
mechanism is archive-member granularity: `eng_imgui` is an object
library in the `engine_native` archive, `-ffunction-sections
-fdata-sections` + `--gc-sections` drop unreferenced objects, and a
shipping game simply does not `import editor` (Goose whole-program
compilation). The load-bearing caveat (ADR-11, CMakeLists comment):
Goose's link response file carries the target's link **LIBRARIES**,
not its link options, so the flag reaches CMake-built tests but not
goose-built programs — exclusion for goose-built games rests on
archive-member granularity alone. Verification is M6-T16 (`nm` audit +
size diff); the documented fallback is a second package/repo.

**Implication for new features**: editor-only code must live in
`editor.goose` (or behind symbols a game never references). Public
functions added to a module a shipping game imports (e.g. `audio`)
land in every build.

## Test shapes

- **Headless by design**: the editor is pure ImGui — tests run CPU-only
  (no window, no Vulkan). Unit tests 204–213 use pure Goose + CPU-only
  ImGui; integration tests 50–87 cover dock/ini round-trips, panels,
  gizmos, browser, previews, console, keybinds.
- **Deterministic stdout vs `expected.txt`**; device-dependent tests
  carry the SKIP-first-line convention (`tools/run_tests.py`).
- **Hidden-panel cycles** need their own ImGui context per cycle
  (50_editor's per-panel assertion shape).
- What CI cannot cover (the actually-audible preview, the actually-
  visible overlay) rides a manual checklist — precedent:
  `docs/checklists/m6-t15-anim-preview.md`.

## Wiring status (as of M9-T5)

`editor.goose` imports no audio module — the audio authoring/diagnostics
surface (M9-T6) is greenfield on the editor side. Two known gaps it
will close: (1) the mixer has a full native `eng_mix_*` surface
(bus/master gain, mute/solo, per-source gain/pitch/mute/pause,
underruns) but **zero Goose bindings**; (2) audio diagnostics have no
editor panel, inspector section, or persistence sidecar yet. A new
panel follows the parallel edits below.

### Adding a panel — the parallel edits

1. `PANEL_<NAME>` constant (panel identity section).
2. `show_<name>` + state fields in `Shell` (**above** `frame`).
3. `shell_new()` literal (mirrors field order).
4. View-menu checkbox in `draw_menu_bar`.
5. Dispatch block in `draw_panels`.
6. Default dock layout: a `*_FRAC` split + `dock_builder_dock_window`
   in `build_default_layout` (or floating-window treatment, Stats
   precedent).
7. The `draw_<name>` content fn (`// private:` — doc_lint exempts it).
8. Persistence: seeded path buffer in `shell_init` + save/load fns
   (sidecar precedent), and `play_mark_edit()` on live-state writes.