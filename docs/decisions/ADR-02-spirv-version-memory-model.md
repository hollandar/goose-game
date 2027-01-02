# ADR-02: SPIR-V target version & Vulkan memory model

Status: **Accepted** — 2026-12-10 (task M0-T9)
Context: DESIGN.md §19 open item 9 — which SPIR-V version and Vulkan
memory model the engine's shader pipeline targets. slangc's output
defaults had to be pinned before `tools/build_shaders.py` and the
first pass (`shaders/passes/triangle.slang`) could be committed with a
drift gate.

## Findings (verified, slangc v2026.23.1)

1. **Default output is SPIR-V 1.5, `OpMemoryModel Logical GLSL450`.**
   Evidence: `-target spirv-asm` on `shaders/passes/triangle.slang`
   reports `; Version: 1.5` / `OpMemoryModel Logical GLSL450`; the
   same holds for the M0-T8-era probe shader.
2. **There is no CLI switch for either knob.** `slangc -h` (main,
   Experimental, Internal, Downstream categories) contains no
   memory-model or SPIR-V-version flag. `-emit-spirv-directly` (the
   default path) and `-emit-spirv-via-glsl` (glslang backend) both
   emit GLSL450 — the glslang path emits SPIR-V 1.3, the direct path
   1.5, same memory model. (Evidence: help-category greps; compiling
   the probe through both backends and disassembling.)
3. **GLSL450 is valid Vulkan.** The Vulkan spec accepts `Logical
   GLSL450` as a legal memory model for Vulkan SPIR-V (it is what
   glslang itself ships by default for Vulkan targets), and spirv-val
   accepts it under `--target-env vulkan1.x`. Vulkan MM
   (`OpMemoryModel Logical Vulkan`) is only *required* when using
   `VK_KHR_vulkan_memory_model` or certain cooperative-matrix features,
   none of which the engine uses at M0.

## Decision

- **Standard: slangc's default — SPIR-V 1.5, `Logical GLSL450`** —
  pinned to the fetched slangc release (v2026.23.1, sha256-pinned in
  `tools/build_shaders.py`). No compiler flags to chase memory model or
  SPIR-V version; none exist.
- **Drift gate**: `tools/build_shaders.py --check` recompiles every
  pass, re-runs reflection, and re-generates the Goose binding-table
  module (`render_bindings.goose`); CI fails if the regenerated module
  differs from the committed one. (`spv/` + `reflection.json` are
  gitignored build artifacts — DESIGN §8.3 — so the committed Goose
  module is the diffable baseline; a slangc version bump is an
  explicit, reviewable change: update pin + commit regenerated
  module.)
- **Revisit triggers**: adopting `VK_KHR_vulkan_memory_model`,
  cooperative matrices, or any feature whose SPIR-V requires Vulkan MM;
  or a driver/validator that rejects GLSL450 for our target env. Until
  then, the question is settled by what the toolchain produces — no
  hand-rolled SPIR-V patching.

## Consequences

- `eng_render_*` pipeline creation consumes SPIR-V 1.5 blobs as-is; no
  pre-processing step.
- `tools/build_shaders.py` must stay deterministic (same slangc + same
  source ⇒ byte-identical Goose module) for the drift gate to work;
  any nondeterminism found is fixed in the tool, not worked around.
- DESIGN.md §19 item 9 closed.

## Amendment (2026-12-12, M1-T7-R)

Pinned release bumped **v2026.23.1 → v2026.24** (per-asset sha256
updated in `tools/build_shaders.py`; `render_bindings.goose`
regenerated — reflection output byte-identical apart from the version
header). Findings re-verified against 2026.24: defaults unchanged
(SPIR-V 1.5, `Logical GLSL450`). The decision and its revisit
triggers are untouched; 2026.24 adds a `determinant()` built-in but
still has no `inverse()` (mesh_pbr's normal matrix computes the
inverse-transpose via the cofactor identity — see
`shaders/passes/mesh_pbr.slang`).

## Amendment 2 (2026-12-25, M7-T4)

**Decision change: `shaders/spv/` is now committed** (was gitignored;
28 modules / 204 KB).

Why: M7-T4 makes the engine importable by git (`import engine from
"github.com/hollandar/goose-game@v0.1";`). Goose fetches the repo at
the tag and compiles it as-is — `render.goose`'s `embed_file` calls
read `shaders/spv/*.spv` at *consumer* compile time, so a gitignored
`spv/` makes every git-imported package fail to compile. Consumers
have no `build_shaders.py` step: that is this repo's dev flow, not
part of Goose's package build (the sidecar only builds the C target).

Safety of committing generated binaries here:

- **Deterministic**: slangc is sha256-pinned; verified byte-identical
  across full rebuilds (2026-12-25).
- **Gate strengthened**: `build_shaders.py --check` now byte-verifies
  every committed `.spv` against the regeneration — and fails on stale
  extras — on top of the `render_bindings.goose` diff. This closes a
  real gap: before, a `.slang` edit that left the binding tables
  unchanged passed the gate while the committed tree (and any
  git-imported build) silently carried the old SPIR-V.
- **Reviewability preserved**: `render_bindings.goose` remains the
  human-diffable surface; the `.spv` bytes are machine-verified. A
  slangc bump is one reviewable commit (regenerated modules + gate
  green), exactly as the original decision intended.

`shaders/reflection.json` stays gitignored: it is a dev-only input to
`tools/gen_reflection.py`, never consumed by a game build. The SPIR-V
version / memory-model decision above is untouched.

## Amendment 3 (2027-01-02): instance API version

SPIR-V 1.5 is only valid from Vulkan 1.2, so `eng_vk` requests a 1.2
instance (capped to the loader's version). A 1.0 request made every
`vkCreateShaderModule` fail validation (VUID 08737 / 08742).