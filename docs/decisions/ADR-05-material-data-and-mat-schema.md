# ADR-05: material data layout & the .mat sidecar schema

Status: **Accepted** — 2026-12-12 (task M1-T6)
Context: R-ASSET-7 (a material asset shall be authorable in the editor
and saved as a sidecar file: PBR parameters, texture slots, tiling/
offset, shader variant selection; the `.mat` schema and the binding
layout shall be **derived from the Slang reflection** so parameters and
textures stay in sync automatically), DESIGN §6.3 rule 1 (uniform
structs are padded to std140 by generated code — hand-written uniform
structs are forbidden), §8.2 (reflection emits material parameter
metadata; `.mat` files store parameter values keyed by the reflection
names), §11 (`.mat` sidecars are JSON via std `json`; glTF import
yields PBR factors + texture refs), PLAN M1-T6 (glTF metallic-roughness
→ engine `Material`, reflection-driven parameter block, texture slots,
`.mat` load/save, default material for untextured prims, compile-time
assert on the block size).

## Decisions

1. **The block layout is reflected from a declaration-only pass.**
   `shaders/passes/material.slang` declares `PbrUniforms` + a
   `ConstantBuffer` with no entry point; `build_shaders.py` gained a
   `reflect_only` pass type that runs slangc `-no-codegen` (a
   declaration-only source has nothing to compile — slangc rejects the
   empty module with E57004 — the reflection JSON is the whole
   product). `gen_reflection.py` emits the layout tables into
   `render_bindings.goose` (`MATERIAL_DEFAULT_UNIFORMS_*`); the CI
   drift gate covers the pass like any other. Reflected layout:
   `base_color` float4 @0, `metal_rough` float2 @16, `emissive` float3
   @32, `tiling` float2 @48, `offset` float2 @56 — a 64-byte std140
   block, no waste. Texture bindings are engine-side slots, not shader
   declarations yet: the reflected sampler set arrives with M1-T7's
   PBR pass.

2. **The Material data type lives in assets.goose.** DESIGN §9 lists
   materials under `render`, but M1-T6 is R-ASSET-7's *data* side: the
   glTF mapping, the `.mat` I/O and the default material are asset
   concerns and sit next to the glTF import that produces them.
   `render.goose` consumes the flat `f32[16]` block as the PBR uniform
   in M1-T7 (a slice, no struct dependency); a render-side facade can
   be added there then if the editor needs one.

3. **Flat f32[16] mirror + const-assert layout gate.** `Material.params`
   is a flat float block written/read at float indices derived from the
   reflected byte offsets (`MAT_F_* = OFFSET / 4`) — no hand-computed
   padding, no struct-offset arithmetic (DESIGN §6.3). `mat_check_layout()`
   carries `const assert`s pinning the absolute layout (64-byte block;
   offsets 0/16/32/48/56); if `material.slang` changes and the tables
   are regenerated, the build fails at specialization time instead of
   corrupting uploads silently. That is PLAN M1-T6's "compile-time
   assert" test (`test/unit/96_material` calls the gate).

4. **`.mat` schema: reflection names as keys, strict load.**

   ```json
   {
     "params":   { "base_color": [1, 0, 0, 1], "metal_rough": [0, 0.5],
                   "emissive": [0, 0, 0], "tiling": [1, 1], "offset": [0, 0] },
     "textures": { "base_color": -1, "metal_rough": -1, "normal": -1,
                   "occlusion": -1, "emissive": -1 },
     "variant": 0
   }
   ```

   Parameter keys are the Slang field names (DESIGN §8.2's "keyed by
   the reflection names"); texture-slot keys mirror the engine's slots.
   Slot values are **glTF image indices**: a `.mat` sidecar describes
   the model it ships with, so indices refer to that `.glb`'s images
   (path-based assignment belongs to the M6 editor, which owns asset
   paths). Load is **strict** — every field required, arrays exactly
   their component counts, integers in i32 range; any violation returns
   the default material + false + a logged reason (a half-loaded
   material is worse than a failed one). Save is deterministic (fixed
   key order, Goose's round-trip float text): save → load → save is
   byte-stable, which the unit test checks.

5. **glTF mapping is 1:1; the default material = glTF defaults.** The
   existing shim accessors (`eng_gltf_material_pbr`'s 9 floats,
   `eng_gltf_material_tex`'s packed `(slot << 32) | image` entries) feed
   the block and slots unchanged; tiling/offset stay identity because
   the shim does not read KHR_texture_transform (v1.1 revisit).
   `material_default()` holds the glTF defaults for a missing
   `pbrMetallicRoughness` (base (1,1,1,1), metallic 1, roughness 1,
   emissive 0) — the material for `SceneDraw.material == -1`
   (untextured prims, PLAN M1-T6).

## Consequences

- No C changes: `eng_gltf` already exposed the material API (M1-T3) and
  assets.goose already carried the externs + wrappers; M1-T6 is
  pipeline + Goose only.
- `build_shaders.py` / `gen_reflection.py` gained the reflection-only
  pass type; `shaders/reflection.json` + `render_bindings.goose` were
  regenerated and committed (drift gate green).
- The generated field constants carry the generator's
  pass_variant_param_field naming (`MATERIAL_DEFAULT_MATERIAL_BASE_COLOR_OFFSET`):
  verbose, unambiguous — left as is rather than churning the naming
  scheme for one pass.
- M1-T7 uploads `Material.params` as the PBR uniform block and resolves
  texture slots through the registry; the M6 editor generates the
  material UI and `.mat` authoring from the same tables.
