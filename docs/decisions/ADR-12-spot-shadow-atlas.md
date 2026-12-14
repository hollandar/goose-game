# ADR-12: spot & point shadow strategy (atlas tiles vs per-light targets)

Status: **Accepted** — 2026-12-15 (task M2-T4)

(Note: PLAN.md's ADR register reserved the "ADR-05" row for this
decision, but ADR-05 is already taken — the material-data/.mat-schema
ADR from M1-T6 — and 06..11 are reserved for M4/M5/M6 tasks. This
decision therefore lands as ADR-12; the register row is corrected in
the same commit.)

Context: R-REN-6 ("point/spot shadows via cube/omni maps for a
configurable light budget (v1: point shadows optional, spot shadows
expected)"), PLAN M2-T4 ("Spot: single depth map per light; point:
omni/cube maps within a configurable casting-light budget; shadow
atlas or per-light targets — ADR decision"), and the M2-T3a/b
infrastructure: the depth-only pass (`shadow_depth.slang`, stub
material UB + `ShadowFrame`), the D32 depth texture/framebuffer/
barrier family, `eng_render_set_viewport_scissor` (the CSM atlas's
per-tile viewport pinning), and the `pbr_lights_shadows` variant's
SHADOWS frame block (cascade data at 528 B).

Engine constraints that shape the options:

- `eng_render_draw_mesh` binds **one handle per texture binding** and
  allows **at most one storage buffer per mesh pipeline** — a growing
  set of per-light shadow textures would need C-side changes (dynamic
  binding lists / descriptor arrays), and a second storage buffer for
  per-light shadow data is rejected by the pipeline spec parser.
- Vulkan has **no per-draw layer targeting**: a point light's cube map
  would mean six render passes (or six framebuffers) per point light
  per frame, plus face selection in the shader.
- The frame block's reflected size is the single source of truth for
  `draw_mesh`'s size check — growing the SHADOWS variant's block is
  reflection-driven and touches no C code.
- The light record's `spot_dir.w` word is unused (shader comment:
  "unused. Zero for directional/point") — a free per-light word.

## Options

1. **Per-light 2D depth textures, one binding each.** The textbook
   layout: light k's map at binding 15+k. Rejected: the binding list
   is fixed at pipeline creation (a budget of 4 needs bindings for 4
   maps whether or not 4 lights exist), `draw_mesh`'s handle list
   grows per light, and the C pipeline spec would need a variable
   texture-count path. Maximum flexibility, maximum engine surgery.
2. **Per-light cube maps (omni) for point lights, 2D maps for spots.**
   The full R-REN-6 shape. Rejected for v1: six passes/framebuffers
   per point light per frame is the most expensive option here, and
   R-REN-6 explicitly marks point shadows OPTIONAL in v1 ("spot
   shadows expected"). Deferred to v1.1 (see decision 3).
3. **One shared 2D atlas, one tile per light (chosen for spots).** A
   single D32 texture subdivided into square tiles; each shadow-casting
   spot gets a tile written through the existing per-draw
   viewport/scissor pinning (exactly the CSM atlas mechanism, proven
   by test 141). Per-light projection + sampling data rides the
   SHADOWS frame block, indexed by a compact slot; the light record's
   free `spot_dir.w` word carries the slot index. No C changes; two bindings (17/18: the atlas tex/sampler pair — the engine validates equal texture/sampler binding counts at pipeline creation).

## Decisions

1. **Spot shadows: shared 2D atlas with one perspective-fit tile per
   light** (option 3). The fit is the spot's cone frustum:
   `look_at` from the light along its world -Z pointing direction,
   `mat::perspective` (ZO — the sampler's convention) with fovy = the
   FULL outer cone angle (clamped to [1°, 178°] — `light_set` admits
   outer_deg up to 90, where the projection would degenerate), near
   0.05 m, far = the light's range. Square tiles on a square atlas;
   the tile grid layout (columns, tile edge, atlas-uv origin) is
   packed by the CPU per slot, so the shader is grid-agnostic. The
   depth pass writes each tile through `eng_render_set_viewport_scissor`
   between draws — the same one-pass/one-clear/per-tile-viewport
   structure as the CSM atlas, with the light's own `ShadowFrame`
   (vp + params) per draw group. The atlas gets its own texture
   (binding 17) + sampler (binding 18) pair: the engine pairs every
   texture binding with a sampler binding (equal counts are validated
   at pipeline creation), and the state matches binding 16's
   (NEAREST + CLAMP).
2. **Per-light data rides the SHADOWS frame block, indexed by a
   compact slot** — `spot_vp[4]` (world -> clip, ZO) + `spot_params[4]`
   (`[1/tile_edge, slope_scale, const_bias, 1/(far-near)]` — the
   cascade quad's convention) + `spot_tile[4]` (`[u0, v0, atlas-uv
   edge, unused]`; edge 0 = inactive = lit). The block grows 528 ->
   912 B (SHADOWS variants only; every other variant keeps 192 — the
   goldens' pinned layout). The slot index lives in the light record's
   `spot_dir.w` (0..3 assigned, -1 = none), so slots stay COMPACT:
   four shadow-casting spots get four tiles regardless of where
   non-shadow lights sit in the list, and the shader's array bound is
   the guard (`si >= 0 && si < SPOT_SHADOW_SLOTS`). Budget overrun ->
   the lowest-priority candidates (later in light-list order:
   directional-first, then ascending slot) keep their light but lose
   the shadow (slot unassigned / tile inactive -> lit) and the builder
   logs a WARN via `engine::log` — the light-list over-budget
   warning's exact pattern (stdout stays deterministic for
   expected.txt; the file sink carries the line for tests).
   `SPOT_SHADOW_SLOTS = 4` is the hard cap (frame-block arrays); the
   configurable budget is the pack call's parameter, clamped to it.
3. **Point shadows are DEFERRED to v1.1.** R-REN-6 marks them
   optional in v1; the cube-map cost (decision 2's rejection) is not
   justified until a scene needs omni casters. `Light.shadows` on a
   point light is stored and packed (the flag rides `pos_dir.w` like
   everywhere) but the shader's shadow gate is spot-only
   (`params.y > 1.5`), and `spot_shadow_pack` never assigns point
   candidates a slot — a point light with the flag simply renders
   unshadowed. v1.1 will revisit with the option-2 analysis (six
   passes vs. an atlas-per-face layout) once M2's frame-time budget
   is measured.
4. **Priority = light-list order** (directional first, then punctual
   in ascending slot order); first-come slots, deterministic, no
   camera-distance ranking in v1. Documented as the budget's
   "lowest-priority lights lose shadows" semantics.

## Consequences

- `mesh_pbr.slang` (SHADOWS only): bindings 17/18 (`spot_tex` +
  `spot_samp`), frame-block spot
  arrays, `shadow_visibility_spot(si, ...)` — the cascade path's
  conventions verbatim (ZO depth, no y flip, slope-scaled bias, 3x3
  PCF a texel apart, local uv clamped a texel inside the tile so a
  tap never reaches a neighbor), plus the `sc.w <= 0` behind-the-
  near-plane guard and the `tile.z == 0` inactive guard (lit).
- `scene.goose`: the light-list walk is factored into a shared
  `light_picks` (block packing and slot assignment can never drift —
  test 120 pins the block bytes); `light_pack_rec` grows a
  `shadow_slot` parameter (writes `spot_dir.w`; zero for every
  light without the flag, so 120/130's pinned bytes are unchanged);
  new `spot_shadow_pack(vp, budget, spot_budget, map_size, tiles,
  const_bias, slope_scale)` returns the frame block's 96-float spot
  region (splice at float 132) + the dropped count.
- `render.goose`: the shadows variant's binding list gains binding
  17; tests 140/141 grow their frame blob (132 -> 228 floats, zero
  tail) and texture list (6 -> 7 entries) — both render IDENTICALLY
  (no spot lights; goldens byte-identical).
- No C changes: the depth pass, atlas texture, viewport pinning and
  barrier are reused as-is; the frame block's growth is
  reflection-driven.
- Cost: one 1024²-class D32 atlas (2x2 tiles of 512² at the defaults)
  + one render pass per frame when any spot casts; the budget caps
  the pass's draw groups at 4.
