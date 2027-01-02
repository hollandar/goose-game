# PLAN — Fine-Grained Task Breakdown

Status: Draft v0.1 — 2026-12-10
Companion to: `REQUIREMENTS.md` (what/why) · `DESIGN.md` (code structure)

Task format:

> **M<x>-T<y> · Title**
> **Deps:** predecessor tasks · **Covers:** requirement IDs
> **Work:** what gets built · **Test:** how "done" is verified

Rules:

- A task is **done** when its Test criteria pass on CI (Linux preset),
  its code follows DESIGN §18 conventions, and public APIs have doc
  comments with examples.
- Tasks within a milestone may interleave; the listed deps are the
  hard edges. Milestone demos double as integration tests (§17 DESIGN).
- Spikes end with an ADR in `docs/decisions/` — a decision, not a
  maybe.
- Critical path: **M0-T1 → T2 → T4/T6 → T7 → T8 → T9** (window →
  Vulkan → swapchain → loop → first shader). Everything else can trail.

Milestone overview:

| # | Milestone | Tasks | Exit demo |
|---|---|---|---|
| M0 | Skeleton: build, window, Vulkan, loop, triangle | 11 | `00_triangle` renders; CI green |
| M1 | Look at something: assets, PBR, camera, sky, IBL | 13 | `01_scene` walkable PBR room |
| M2 | Light it: multi-light, shadows, post | 7 | `02_lit` shadowed scene |
| M3 | Bring it to life: skeletal animation | 8 | `03_anim` animated character |
| M4 | Make it solid: Jolt physics | 10 | `04_physics` crates + character |
| M5 | Make it a game: ECS, actions, scenes, sample game | 11 | `05_game` playable |
| M6 | Make it editable: ImGui editor | 16 | editor builds/plays the sample |
| M7 | Make it yours: docs, perf, CI, release | 7 | tagged v0.1 release |
| M8 | v0.2 direction, requirements closure & v1 verification | 6 | requirements matrix green; v1 scope explicit |
| M9 | Hear the world: spatial audio | 9 | `07_sponza` walkable PBR soundscape; audio CI green |
| M10 | Complete the editor workflow | 6 | author, save/reopen and play a scene in `05_game` |

---

## M0 — Skeleton (build system, window, Vulkan, frame loop, first shader)

#### M0-T1 · Native build skeleton & dependencies
- **Deps:** — · **Covers:** R-NF-6, DESIGN §6.4/§7
- **Work:** Root `CMakeLists.txt` + `CMakePresets.json` (dev/ci/asan);
  FetchContent for Vulkan-Headers, Vulkan-Loader, GLFW; object-library
  per future shim; static `engine_native` target with gc-sections;
  `engine.build` sidecar (`cmake_target`, `main_thread_only`);
  `.gitignore`; stub `eng_init/eng_shutdown` in `src/window/`.
- **Test:** `cmake --preset ci && cmake --build` succeeds from clean
  clone on CI; `goose build` of a stub example links `engine_native`
  and prints the engine version.

#### M0-T2 · Package skeleton, module map & import verification
- **Deps:** M0-T1 · **Covers:** DESIGN §2/§5.4, open item #1/#2
- **Work:** Create module files `render/scene/assets/anim/physics/
  input/camera/editor.goose` with namespace + doc-comment stubs;
  `engine.goose` entry; verify: (a) bare `import engine;` + sibling
  namespaces inside the package, (b) external root importing via
  `import engine from "../..";` and `import engine.scene;` style,
  (c) `vec` package vs stdlib `mat`/`quat` decision; record findings
  as ADR; fix layout if import semantics differ from DESIGN §2.
- **Test:** `examples/00_triangle/game.goose` runs `goose check` +
  `goose run` clean; ADR committed; DESIGN §19 items 1–2 closed.

#### M0-T3 · Test harness & CI foundations
- **Deps:** M0-T1 · **Covers:** DESIGN §17, R-NF-8
- **Work:** `tools/run_tests.py` (discover test roots, run, capture
  output/PNGs, compare); CI workflow (Linux): lavapipe (SwiftShader)
  + Xvfb setup steps, ctest wiring, artifact upload; one trivial
  passing unit test + one trivial native ctest.
- **Test:** CI runs `tools/run_tests.py` green on a PR-shaped branch;
  `xvfb-run` + `vulkaninfo --summary` succeed in the job.

#### M0-T4 · GLFW window shim (native)
- **Deps:** M0-T1 · **Covers:** R-PLAT-1..3
- **Work:** `eng_window_*`: create/destroy, title, size limits,
  vsync hint, `should_close`, `poll_events` → shim-owned event array
  (resize/close/key/mouse/scroll/cursor), framebuffer size, cursor
  capture mode. Errors via `eng_last_error()`. ASan-clean.
- **Test:** ctest under Xvfb: create → pump 10 iterations → synthetic
  resize flag observed → destroy; no leaks under ASan preset.

#### M0-T5 · `platform` layer in Goose (window + event pump)
- **Deps:** M0-T4 · **Covers:** R-PLAT-2/4/5
- **Work:** Window handle wrapper (`u64`), `Config` → shim creation,
  `pump()` draining shim events into a Goose event buffer with an
  `Event` enum (Closed/Resized/Key/Mouse/Scroll/Capture); default
  config 1280×720 per R-PLAT-5. (Lives in `engine.goose` or a
  `platform`-prefixed section of it — per M0-T2 ADR.)
- **Test:** Goose integration test (Xvfb): open window, receive
  scripted resize event, close cleanly; unit test of event decoding
  with a fake shim buffer.

#### M0-T6 · Vulkan device layer (shim + Goose wrapper)
- **Deps:** M0-T1 · **Covers:** R-REN-1, R-PLAT-4
- **Work:** `eng_vk_*`: instance (debug messenger in debug builds),
  physical device selection (+ `--vulkan-device` override, fallback
  logic), logical device, queue families, surface from GLFW window.
  Goose: `render::Device` init returning device name/queue info as
  strings/flat data; graceful failure with logged reason.
- **Test:** ctest: device init succeeds on lavapipe, returns non-empty
  name; simulated no-ICD path returns error code + message; Goose test
  asserts graceful failure branch.

#### M0-T7 · Swapchain & surface lifecycle
- **Deps:** M0-T6 · **Covers:** R-PLAT-4, R-REN-1
- **Work:** Swapchain create/recreate (extent, format preference list
  with HDR-when-available fallback to RGBA8), acquisition/release
  semaphores, resize-out-of-date handling, present.
- **Test:** Xvfb integration: scripted window resize → swapchain
  recreated, 30 frames presented, **zero validation errors**
  (messenger gate); headless offscreen variant for CI without X.

#### M0-T8 · Frame loop, sync & fixed-step accumulator
- **Deps:** M0-T7 · **Covers:** R-LOOP-1/2, R-PHY-2 (harness only)
- **Work:** Per-frame-in-flight command buffers + fence/semaphore
  sync; `engine::run()` skeleton with block callback (generic param,
  trailing sugar per DESIGN §5.1); time services (dt, frame count,
  time scale, pause); fixed-step accumulator (60 Hz default) with
  interpolation hooks (physics later plugs in); clean shutdown.
- **Test:** Unit tests (pure Goose): accumulator over dt sequences →
  exact step counts + remainder; time-scale/pause semantics;
  integration: 100-frame run, frame counter == 100, no fence stalls
  (validation clean).

#### M0-T9 · Slang build step + first shader (triangle)
- **Deps:** M0-T2, M0-T7 · **Covers:** R-REN-10, DESIGN §8.1–8.3
- **Work:** Fetch slangc release binary in tools; `build_shaders.py`:
  compile `shaders/passes/triangle.slang` → `spv/`, emit
  `reflection.json` + drift check; `gen_reflection.py` → Goose binding
  table module; minimal `eng_render_*` pipeline creation from SPIR-V +
  `embed_file` bundling; decide SPIR-V version & memory model (open
  item #9, ADR).
- **Test:** Headless offscreen render (lavapipe) → readback: center
  pixel ≠ clear color; golden-image test committed; CI regenerates
  spv and diffs (drift gate).

#### M0-T10 · Logging & config foundations
- **Deps:** M0-T1 · **Covers:** R-LOOP-4/5, R-EDIT-11 (backend)
- **Work:** Log levels + categories, file sink (os stdlib), thread-safe
  single-writer queue drained by pump; typed key/value config with
  layered sources (defaults → JSON file → CLI), CLI parsing
  (`--window-size`, `--vsync`, `--vulkan-device`, `--scene`,
  `--editor`).
- **Test:** Unit: level filtering, layering precedence, CLI override;
  integration: log file written with expected lines; config
  round-trip save/load equality.

#### M0-T11 · M0 demo: `examples/00_triangle`
- **Deps:** M0-T8, M0-T9, M0-T10 · **Covers:** milestone exit
- **Work:** Example root file: config → init → run block → shutdown;
  triangle clears to a color and renders; README run instructions.
- **Test:** CI builds + runs headless variant, golden screenshot
  uploaded; manual checklist (`docs/checklists/m0-t11-real-gpu.md`)
  signed off on a real GPU.

---

## M1 — Look at something (assets, PBR, camera, skybox, IBL)

#### M1-T1 · Geometry & math completion
- **Deps:** M0-T2 · **Covers:** DESIGN §1.4
- **Work:** Verify stdlib `math`/`mat`/`quat` against reference values;
  add engine geometry: `AABB`, `Ray`, `Plane`, `Frustum` (extract from
  mat4), sphere; viewport/rect helpers; all pure Goose.
- **Test:** Unit tests with golden values (frustum-plane extraction,
  ray-AABB slab test, quat↔mat4 round-trips) ≥ 95% branch coverage of
  new code per `--bce`/test report.

#### M1-T2 · Texture import & upload
- **Deps:** M0-T7 · **Covers:** R-ASSET-2/3
- **Work:** `eng_assets_image_load` (stb → RGBA8, sRGB flag); mipmap
  generation (shim or compute); staging ring buffer + fence upload;
  sampler creation (filter/wrap/aniso).
- **Test:** ctest: decode fixture PNGs → dimension + pixel-hash
  equality; Goose: upload 3 textures, fence signals, readback of a
  sampled texel matches source.

#### M1-T3 · glTF shim (spike: cgltf vs Goose port)
- **Deps:** M0-T1 · **Covers:** R-ASSET-1, DESIGN §11, risk §18.7
- **Work:** Spike decision (ADR); vendor cgltf; `eng_gltf_load(path)` →
  flat descriptors: primitives (attribute accessors, indices),
  materials (PBR factors + texture paths), skins (joints, IBMs),
  animations (channel paths/times/values), node tree (iterative walk
  exposed to Goose). Malformed input → error codes, never crash.
- **Test:** ctest on fixture `.glb` + `.gltf`: mesh/primitive/material/
  animation counts match ground truth; corrupt-file fuzz (10 mutated
  fixtures) → clean error returns under ASan.

#### M1-T4 · Asset registry
- **Deps:** M1-T2, M1-T3 · **Covers:** R-ASSET-4
- **Work:** `assets::Registry`: path → AssetRef {kind, index, refcount,
  content hash}; load-once semantics; typed getters (Mesh/Texture/
  Material/Animation); refcount-- → unload (manual + future
  scene-unload hook); missing-file errors propagate.
- **Test:** Unit: double-load returns identical handle; refcount
  lifecycle; unload frees GPU slot (counter); error path for missing
  file logs + returns false.

#### M1-T5 · Mesh GPU import
- **Deps:** M1-T4 · **Covers:** R-ASSET-3/5, DESIGN §11
- **Work:** Interleaved vertex buffer {pos3,nrm3,tan3,uv2} + u32 index
  buffer; staging pipeline; per-primitive GPU mesh handle; node→scene
  conversion (local transforms baked or per-node draws — decision in
  ADR); bounds computation.
- **Test:** Goose: load fixture → draw-call count == primitive count;
  buffer readback hash matches CPU-side conversion; bounds contain all
  vertices (unit).

#### M1-T6 · Material mapping & uniform layout
- **Deps:** M1-T5, M0-T9 · **Covers:** R-ASSET-7 (data side), DESIGN §6.3/§8.2
- **Work:** glTF metallic-roughness → engine `Material` (reflection-
  driven parameter block, std140-padded via generated code, texture
  slots); `.mat` sidecar load/save (JSON); default material for
  untextured prims.
- **Test:** Unit: uniform block size == expected padded size (compile-
  time assert); `.mat` round-trip equality; glTF material factors map
  1:1 (golden values).

#### M1-T7 · PBR shader (GGX)
- **Deps:** M1-T6 · **Covers:** R-REN-3
- **Work:** `mesh_pbr.slang`: Cook-Torrance GGX + energy-conserving
  diffuse, albedo/metalRough/normal/emissive/occlusion sampling,
  tangent-space normals, one directional light (M2 extends); sRGB-
  correct output into HDR target; specialization: normals on/off.
- **Test:** Golden-image: lit sphere vs reference render (perceptual
  diff < threshold); sanity: white-albedo sphere under white
  directional light ≈ albedo within tolerance at roughness 1.

#### M1-T7-R · Issue #1: PBR review remediation
- **Deps:** M1-T7 · **Covers:** R-REN-3, GitHub issue #1
  ("PBR renderer review: Vulkan sphere differs from CPU reference")
- **Work:** M1-T7's WIP (`8c997c7`) failed review; fix every finding
  before M1-T7 counts as done. Four steps, each independently
  verifiable:
  - **Step 1 — C shim correctness (issue P1s):**
    - set `sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO` on both
      `VkShaderModuleCreateInfo`s (`eng_render_pipeline_mesh`).
    - keep the `VkPushConstantRange` alive through
      `vkCreatePipelineLayout` (dangling stack pointer today).
    - **depth:** the mesh pass draws both sides with no depth test, so
      rear triangles overwrite the lit front. Framebuffers gain the
      depth image + view when the render pass has a `depth_format`
      (attachmentCount 2); `begin_pass` clears depth (1.0); both
      pipeline paths add depth state (test + write, LESS) when the
      pass has depth. Test 97 creates its pass with D32_SFLOAT.
      (Culling alone would not resolve intersecting objects — depth is
      the fix; the winding-agnostic no-cull convention stays.)
    - **frame-in-flight race:** descriptor sets + uniform-buffer slices
      are reset/reused every frame while an earlier submit may still be
      executing. Make them per-frames-in-flight (K = 2, eng_vk's slot
      via a new `eng_vk_raw_frame_slot` accessor): per-slot draw
      cursors + descriptor sets + padded uniform slices, reused only
      after the slot's fence (eng_vk's `begin_frame` already waits it).
      Pad every uniform slice to
      `minUniformBufferOffsetAlignment` (today's 64/176-byte strides
      are invalid on devices requiring more). Same treatment for the
      triangle pass's single uniform buffer (`bind_uniform` becomes
      frame-window-dependent: slot from the swapchain, error outside).
      *(Done: ctest 9/9 + run_tests.py 15/15 green; also fixed two
      latent MSVC build breaks the WIP left — `void*` pointer
      arithmetic in `draw_mesh` and the `getenv` C4996 / C4702
      `/WX` warnings.)*
  - **Step 2 — shader (issue P2s):** Schlick Fresnel multiplies the
    specular term too (`ks = F·D·V`, not constant `f0·D·V`); normals
    transform by the inverse-transpose normal matrix, not the raw
    world matrix (imported node transforms can be nonuniformly
    scaled). CPU reference mirrors both.
    *(Done: slangc pin bumped 2026.23.1 → 2026.24 — released
    2026-12-11, per-asset sha256s from GitHub's release digests;
    ADR-02 amended, findings re-verified (SPIR-V 1.5 / GLSL450
    unchanged), `render_bindings.goose` reflection byte-identical.
    2026.24 still has no `inverse()` built-in, so the normal matrix
    uses the cofactor identity `n ∝ x·(c1×c2) + y·(c2×c0) +
    z·(c0×c1)` over the world-matrix columns — mul/cross only, no
    indexing conventions. `ks = F·D·V` landed; drift gate clean;
    ctest 9/9 + run_tests.py 15/15 green with the new SPIR-V.)*
  - **Step 3 — test 97 (issue P2s):** the CPU reference ray-traces the
    SAME 32×32 mesh triangles the GPU rasterizes — same f32
    `sphere_mesh_verts/indices`, world-transformed; Möller–Trumbore
    nearest hit with a conservative bounding-sphere prefilter
    (`geometry::ray_hit_sphere`, radius = max world-vertex distance
    + ε). Rays are unprojected through the f32-rounded view·proj the
    GPU actually got, not a hand-rolled camera basis:
    `inv = inverse(mul(proj, view))`, per-pixel NDC
    `x = 2(px+.5)/W − 1`, `y = 2(py+.5)/H − 1` (Vulkan: NDC y grows
    with the framebuffer row — the old `1 − 2(py+.5)/H` was reversed),
    `z ∈ {0,1}` (ZO); `transform_point(inv, ndc)` at z=0/z=1 → ray.
    Vertex normals → world via `transpose(inverse(W3))` (matches the
    shader's cofactor inverse-transpose), interpolated with the hit's
    **3D barycentric** coords (= perspective-correct), renormalized —
    mirrors fragMain's `normalize(i.nrm)`. `shade_ggx` specular
    carries Fresnel (`ks = f·d·vis`, was `f0·d·vis`). Compare only
    interior pixels (hit + all 8 neighbors hit — silhouette/coverage
    excluded). Create the pass with `render_pass_create(d, fmt, 126)`
    (D32_SFLOAT) so Step 1's depth path is exercised. Setup failures
    print a visible `SKIP <reason>` line (exit 0) instead of the
    success text; `run_tests.py` reports a leading `SKIP` as skip
    (pass-with-note, no expected.txt compare); expected.txt keeps the
    real-run line. Temporary diagnostic prints (ppm dump, bbox scan,
    probe pixels, maxd/mean/worst) removed so stdout == expected.txt.
     *(Done 2026-12-13: reference rewritten per spec — rays unprojected
     through `inverse(mul(proj, view))` of the f32-rounded matrices the
     GPU got (NDC y = 2(py+.5)/H − 1, z ∈ {0,1}, `transform_point`);
     world-space Möller–Trumbore over the SAME f32
     `sphere_mesh_verts/indices` with a conservative bounding-sphere
     prefilter (`geometry::ray_hit_sphere`, radius = max world-vertex
     distance + 1e-3); normals via `transpose(inverse(W3))`, per-vertex
     normalized, interpolated with the hit's 3D barycentrics and
     renormalized; `shade_ggx` specular `ks = f·d·vis`; interior-only
     compare (hit + all 8 neighbors hit; max ≤ 6 / mean ≤ 1.5);
     encoding-aware via `sc.format` (UNORM + sRGB, RGBA + BGRA); pass
     created with D32_SFLOAT (126) so Step 1's depth path runs; setup
     failures print `SKIP <reason>` (exit 0) and the runner reports a
     leading SKIP as skip; all temporary diagnostics removed — stdout
     == expected.txt.)*
  - **Step 4 — verification:** rebuild SPIR-V + reflection tables;
    ctest + `tools/run_tests.py` green; zero validation errors;
    golden sphere matches the CPU reference on the interior.
    *(Done 2026-12-13 on the Linux GPU machine — llvmpipe/lavapipe,
    Vulkan 1.4.354: SPIR-V rebuild byte-identical (2026.24 pin,
    reflection unchanged); ctest 9/9 with `pbr_mesh` on its GPU
    branch (`pbr mesh: 128x128 x4 fmt=37`, gold px (214,92,80), white
    px (247,247,247)); run_tests.py 15/15 with 97 at 1.2s (no timeout
    risk — the prefilter skips the triangle loop for ~10k background
    pixels and Goose compiles); SKIP path exercised via
    `VK_ICD_FILENAMES` → no device → `SKIP no Vulkan device`, exit 0,
    runner counts it as skip; `goose format`/`check` clean; suites
    00–96 green.)*
- **Test:** `97_pbr_sphere` passes on lavapipe (CI) and the real-GPU
  sign-off machine; no Vulkan validation errors; SKIP path exercised
  (no-device machine); `goose format`/`goose check` clean; existing
  suites (00–96) stay green.
- **State (2026-12-13 — done; all four steps landed and verified on
  the Linux GPU machine):**
  - **Issue #1 root cause (found + fixed):** the mesh pass had **no
    depth attachment**, so unlit backface fragments (NoL = 0 → black)
    overwrote lit frontface fragments in a draw-order/winding-dependent
    band. Proven by fragment surgery: the interpolated normal at disk
    center was the *backface* normal; with depth on
    (`render_pass_create(d, fmt, 126)`, D32_SFLOAT) black pixels went
    3488 → 6 and rev/grid/no_normal renders became identical/correct.
    The 6 remaining black pixels are silhouette-edge pixels with
    N_z ≈ 0 — physically correct; the interior-only compare excludes
    them. Ruled out on the way: SPIR-V interpolation decorations
    (clean) and slangc versions (2026.23.1 vs 2026.24 SPIR-V
    byte-identical).
  - Test 97's CPU reference now ray-traces the same f32 mesh the GPU
    rasterizes (Step 3 spec above); the golden compare passed first
    run (interior max ≤ 6, mean ≤ 1.5) and the white-sphere sanity
    check passes (brightest interior pixel ≥ 235, encoding-agnostic).
    Runtime 1.2s — bounding-sphere prefilter + compiled Goose, no
    timeout risk against run_tests.py's 300s.
  - `tools/run_tests.py` gained the SKIP contract: a leading
    `SKIP <reason>` stdout line (exit 0) is reported as skip
    (pass-with-note, no expected.txt compare) and counted in the
    summary. Exercised on this host via `VK_ICD_FILENAMES` →
    `SKIP no Vulkan device`.
  - Verified here (llvmpipe/lavapipe, Vulkan 1.4.354, headless
    surface): ctest 9/9 (`pbr_mesh` GPU branch: fmt=37, gold
    (214,92,80), white (247,247,247)); run_tests.py 15/15;
    `goose format`/`check` clean; suites 00–96 green.
  - Windows host re-ran the suites (2026-12-13; the host is now an
    AMD RX 7800 XT + Radeon iGPU, driver 26.11.2, Vulkan SDK
    1.3.296 — no longer the Intel UHD 620). Its driver also lacks
    VK_EXT_headless_surface, so 97 + ctest pbr_mesh take the SKIP
    path there. The first real-GPU runs with the validation layer on
    exposed four engine bugs lavapipe had tolerated — fixed in
    7a60955: (1) `VkImageCreateInfo.samples` left 0 in all three
    `vkCreateImage` sites (`VK_ERROR_UNKNOWN` on AMD → 70_texture/
    90_registry GPU branches failed); (2) staging command pool missing
    `RESET_COMMAND_BUFFER_BIT` while the upload path resets its
    command buffer (UB); (3) the staging ring outlived the device
    (new `eng_render_staging_destroy`, called from `render::shutdown`);
    (4) `eng_vk_swapchain_destroy` freed the present semaphores while
    an async present could still reference them (`vkDeviceWaitIdle`
    first; ctest swapchain's validation gate). After the fixes:
    ctest 9/9 + run_tests.py green, validation layer clean on the
    upload → destroy cycle.
  - Real-GPU sign-off DONE (2026-12-13 — AMD RX 7800 XT host, driver
    26.11.2; record + notes in `docs/checklists/m0-t11-real-gpu.md`):
    demo built with cl.exe x64 + ran windowed (fmt 64), `verify_golden`
    all ok, ctest 12/12 (swapchain windowed validation delta 0), Goose
    suite 16 pass / 3 skip (no headless surface). Two bugs found +
    fixed on the way: (1) M1-T10's `eng_render_make_fallback` did
    `void*` arithmetic — an MSVC-only build break (C2036) on main
    since `bdaf481` (CI is gcc-only); (2) the first real 10-bit
    swapchain — AMD offers the preference list's preferred
    A2B10G10R10_UNORM (fmt 64) and the readback copied raw packed
    texels that `save_ppm`/`readback_read` interpreted as RGBA8
    (golden.ppm went green); the readback is now format-aware (decode
    to RGBA8 + create refuses unsupported formats), pinned by the new
    CPU-only `readback` ctest. The headless path still needs a
    lavapipe-class driver; that coverage stays CI's job.

#### M1-T8 · First-person camera (fly fallback)
- **Deps:** M1-T5, M0-T5 · **Covers:** R-CAM-1/2 (fly mode), R-INP-5
- **Work:** `camera` module: Camera component + view/projection build;
  FP controller: WASD + sprint/crouch modifiers, mouse-look with
  capture mode (cursor hide + relative deltas), sensitivity/invert/
  FOV config; fly/no-clip default (physics body swaps in at M4-T6).
- **Test:** Deterministic sim unit: key sequence + mouse deltas →
  exact position/orientation deltas; pitch clamp ±89°; capture toggle
  verified via shim flag; manual feel-check checklist.
- **State (2026-12-13 — done, lavapipe host):** `camera.goose` grew the
  Camera component (R-CAM-1: perspective/ortho projection, view/projection
  via stdlib `look_at`/`perspective`/`ortho`, main/scene/editor render
  tags) and the FP controller (R-CAM-2 fly mode: yaw-relative WASD with
  diagonal clamping, sprint ×2 / crouch ×0.4 multipliers, fly up/down,
  mouse-look with sensitivity/invert-Y and ±89° pitch clamp; capture
  toggle R-INP-5 mirrors to the window shim's cursor-mode flag —
  captured = hidden+locked (2), free = normal (0)). `FrameInput` is
  plain per-frame data — the shape M5-T4's action layer will fill; the
  controller stays pure (window 0 = no shim path) for deterministic
  tests. Tests: `test/unit/98_fp_camera` (golden orientation/projection
  columns, look deltas, clamp, capture gating, movement multipliers,
  dt guards) + `test/integration/30_fp_capture` (toggle → shim flag
  readback, GLFW-under-Xvfb and stub parity); manual half in
  `docs/checklists/m1-t8-fp-camera.md` (12-point feel checklist with a
  throwaway windowed harness — signed off 2026-12-13 on the Windows RX
  7800 XT host, all 12 checks; record + a goose-v2026.6 harness-import
  fix in the checklist). Suite 17/17 green.
  Notes: view() guards look_at's degenerate pole independently of the
  controller clamp; movement is intentionally not capture-gated (the
  action layer's contexts decide, R-INP-4).

#### M1-T9 · Skybox pass
- **Deps:** M1-T7, M1-T2 · **Covers:** R-SKY-1/2/4 (distance fog min)
- **Work:** `skybox.slang` (equirect + cubemap paths), background pass
  (depth write off, drawn first), Environment singleton (texture,
  rotation, intensity); exponential distance fog in PBR shader.
- **Test:** Readback: zenith/nadir pixels match expected gradient of
  fixture HDR within tolerance; depth buffer unchanged by sky (unit on
  depth attachment); fog darkens distant geometry (golden pair).
- **State (2026-12-13 — done, lavapipe host):** `skybox.slang` renders a
  screen-covering triangle (SV_VulkanVertexID; clip z = near so an
  accidental depth write stays observable) and reconstructs the view
  ray by unprojecting the FAR plane through the reflected inv(proj·view)
  minus cam_pos (a w = 0 trick would be degenerate for perspective —
  documented in the shader header). Equirect convention pinned
  (u = atan2(z,x)/2π + ½, v = acos(y)/π, row 0 = zenith; REPEAT u /
  CLAMP v); the cubemap path is declared + reflected but samples the
  (unbound, handle-0) cubemap slot until M1-T10's import. C side:
  `eng_render_pipeline_sky` + `eng_render_draw_sky` (depth test/write
  pinned off, one UBO + per-frame descriptor sets, white/clamp
  fallbacks at handle 0, bind guards reject sky pipelines). `sky.goose`
  holds the Environment/Fog singletons + the block packers reading the
  reflected tables. Fog: `float4` in mesh_pbr's frame block
  (rgb linear color, w density; density 0 = exact identity),
  `exp(-density·t)` transmittance lerp at fragMain's end (emissive
  fogs — documented). Test `test/unit/99_skybox` (lavapipe): three
  frames — sky-only vs the CPU bilinear twin of the
  `test/fixtures/sky_equirect.png` fixture (every pixel; orientation
  anchors pin the v convention through the engine's row-0↔ndc.−1 NDC
  layout), sky + two screen-disjoint quads vs closed-form plane-hit +
  GGX reference (proves the sky never occludes geometry — the
  depth-write-off regression), and the fog golden pair (far quad moves
  toward the fog color > 2× the near quad's, directionally).
  97_pbr_sphere's frame block grew 176 → 192 B (fog field; goldens
  unchanged at density 0). Suite 18/18 green. Notes: fixture is RGBA8
  (HDR/sRGB sky path arrives with M1-T10); the engine accepts the
  [0,1] half-depth range mat.goose's perspective produces (near → 0,
  far → 1) — irrelevant for the sky, consistent for mesh depth.

#### M1-T10 · IBL (shipped prefiltered env)
- **Deps:** M1-T9 · **Covers:** R-REN-4, R-SKY-1 (matching)
- **Work:** v1: bundled prefiltered cubemap set (mip chain) +
  approximate BRDF integration ( analytic or small LUT); specular +
  diffuse IBL terms in PBR shader; roughness→mip selection; sky and
  IBL share the same source texture.
- **Test:** Golden: rough-metal sphere reflection matches reference;
  monotonicity check: roughness 0→1 reflection sharpness decreases
  (readback variance); memory: mip set ≤ budget.
- **State (2026-12-13 — done, lavapipe host):** v1 ships the prefiltered
  cubemap + approximate BRDF integration (Lagarde/Filament env-BRDF fit,
  no LUT). `mesh_pbr.slang` grew the `pbr_ibl` variant (`-D PBR_IBL`):
  bindings 12/13 (`TextureCube env_cube` + sampler) inside the ifdef,
  frame block unchanged (192 B); specular samples the chain at
  `roughness · log2(env_w)` (GetDimensions — no separate LOD uniform),
  diffuse at the coarsest mip × albedo × (1−metallic), added before
  `color·occlusion + emissive`. Unbound slots bind the pipeline's 1×1
  BLACK cube fallback (mesh — exact identity) / white cube (sky);
  `ENG_RENDER_BIND_TEXTURE_CUBE` (kind 3) + cube/2D handle-kind
  validation on both draw paths. C: `eng_render_texture_create_cube`
  (chain level-major, 6 faces per level in Vulkan order
  +X,−X,+Y,−Y,+Z,−Z) + `is_cube` + cube-aware readback (6·lw·lh·4,
  layerCount 6) + null-slice guards (issue #2's class) on the
  create/readback paths. CPU conversion `eng_image_cube_from_equirect`
  (the pinned equirect convention = skybox's; bilinear at GPU
  texel-center; level-0 resample + per-face 2×2 box filter, truncated
  — coarse-level seams a documented v1 limitation) +
  `eng_image_cube_chain_bytes`. Goose: `mesh_pipeline(d, rp, no_normal,
  ibl)` (flags mutually exclusive), `mesh_pbr_ibl_bindings()`, skybox
  cube slot → BIND_TEXTURE_CUBE, `Texture.is_cube`, assets
  `cube_chain_bytes` / `cube_from_equirect` / `cube_upload` +
  cube-aware `texture_readback`. Tests: `test/native/test_cube.c`
  (CPU conversion golden — constant source byte-exact, validation
  contract, GPU upload/readback round-trips, cube/2D kind rejection on
  both draw paths, unbound-`pbr_ibl` identity golden) +
  `test/unit/100_ibl` (8 frames at 128×128: identity golden — unbound
  `pbr_ibl` == default byte-exact; brightening — constant-white cube,
  quad mean 79 → 215, never darkens; monotonicity — checker cube
  (32-face, 6-level chain built in-test) + metallic-white material at
  roughness 0.1/0.5/1.0, gated-interior variance 8736 > 623 > 0, on a
  light-free frame block because the direct GGX peak saturates at mid
  roughness; sky cubemap-vs-equirect — the SAME fixture through the
  sky pass's two paths, max diff 1 ≤ 16 / mean 0.13 ≤ 4 (R-SKY-1
  matching, sky-and-IBL-share-one-source); mip budget + byte-exact
  content round-trip per level; CPU preflight runs everywhere: chain
  math, constant golden, orientation golden on the ramp fixture,
  guards, reflected layout 12/13 + 192 B). The PLAN's rough-metal-
  sphere golden is replaced by the identity + brightening + sky-match
  checks (no reference renderer exists on lavapipe; the tolerance-based
  checks pin the same behaviors). Two real bugs the new goldens caught
  during development, both fixed: the cube upload's level offset missed
  the ×6 face factor (levels ≥ 1 uploaded from inside level 0's data —
  invisible to a constant chain; now pinned by the level-distinct
  readback content, mutation-verified), and the conversion's −Z face
  direction was (−sc,−tc,+1) instead of (−sc,−tc,−1) (invisible to a
  constant source; the sky compare showed max diff 162, now pinned by
  the CPU orientation golden + the sky-match check). Also fixed the
  stale `test_pbr_mesh.c` (frame block 176 → 192 B — pre-fog spec; it
  passed only via lavapipe reading zeroed padding). Suite: ctest 11/11
  + Goose 19/19 green on lavapipe. Notes: roughness→mip uses user
  samplers (VK_LOD_CLAMP_NONE — the pipeline fallback sampler's maxLod
  1.0 would starve the mapping); the sky cube path keeps implicit LOD
  (single-level cube → lod 0).

#### M1-T11 · Scene container v0 + save/load
- **Deps:** M1-T5 · **Covers:** R-ENT-1/3 (min), R-ENT-4 (v1 subset)
- **Work:** Entity arena (gen-checked u32), `Transform` + `WorldTransform`
  + `MeshRenderer` components (dense arrays), hierarchy with dirty-flag
  world-transform cascade, scene save/load (versioned binary, engine
  components only, assets by path+hash per DESIGN §10.5).
- **Test:** Unit: 3-deep hierarchy matrix correctness after reparent +
  dirty cascade; stale entity handle detected; save→load→save golden
  hash equality; version mismatch → clear error.
- **State (2026-12-13 — done):** `scene.goose` filled in (pure Goose, no
  native side): generation-checked entity arena — `(index:22 |
  generation:10)` u32 handles over slot-indexed parallel arrays, live
  generations 1..1023 so the packed 0 (`ENTITY_NONE`) can never name a
  live entity, and delete bumps the generation so stale handles fail
  `entity_valid` everywhere (R-ENT-1). Components v0: `Transform`
  (pos/rot/scale + parent handle + dirty flag), cached `WorldTransform`,
  `MeshRenderer` (1-based asset-table indices, 0 = none), slot-indexed
  per-type with a per-slot component bitmask (DESIGN §10.2; Light lands
  with M2-T1). Hierarchy = parent handle + child/sibling links; every
  world-changing write (set/reparent/remove/delete) marks the subtree
  dirty and reads (`world_transform_get` lazy, `world_update` full pass)
  recompute top-down from the first clean ancestor — explicit stacks
  only, no recursion (R-ENT-3); `transform_set` validates the parent
  (live, has Transform, no cycle/self), so the graph is always a forest.
  Scene files v1: versioned little-endian binary (std `binary` module) —
  magic "BSCN" + version, environment record, path+hash asset table
  (R-ENT-4; the scene never touches files — the game supplies
  `assets::registry_hash` when building), entity records in ascending
  slot order with explicit slot+generation restore; runtime state
  (dirty/valid flags, cached worlds, links) is never stored, so
  save→load→save is byte-identical (f64/f32 bits exact). `load` is
  strict: version ≠ 1 → `ERR_VERSION`; bad magic, truncation, trailing
  bytes, unknown component bits, dangling or cyclic parents,
  out-of-range slots/asset indices → `ERR_FORMAT`, the reason logged to
  stderr via `engine::log`, and a failed load leaves the scene empty.
  Tests: `test/unit/110_scene` — stale-handle detection incl. error
  codes on stale handles and slot-reuse generation bump; golden
  hand-computed 3-deep matrices (root T·Ry(90°) → child → scaled grand,
  with the +x→−z convention pinned separately); the stale-descendant
  regression (move root, query the deepest entity FIRST); reparent +
  cycle rejection + reparent-back; delete-orphaning children;
  save→load→verify-all→save FNV-1a-64 hash equality with an arena hole
  preserved; five hand-built bad-file error paths. Suite 20/20 green
  (ctest unchanged). Notes: linear-scan slot alloc and a free list at
  M5-T1; the cascade is O(subtree) via sibling links; no file I/O in
  scene (callers wire `os::read_file`/`write_file`); the v0 format is
  strict — typed loader diagnostics are M5-T3.

#### M1-T12 · M1 demo: `examples/01_scene`
- **Deps:** M1-T7..T11 · **Covers:** milestone exit
- **Work:** Walkable room scene (fixture glTF: floor, walls, props,
  one textured model), FP camera, skybox + IBL, scene file loaded via
  `--scene`.
- **Test:** CI headless variant renders golden screenshot; manual:
  walk the room 60s without falling through floor (later automated by
  M4 physics); FPS on reference GPU recorded (informational).
- **State (2026-12-13 — done, lavapipe host):** `examples/01_scene`
  (game.goose + config.json) is the milestone-exit demo: a walkable
  fixture room under an FP camera with skybox + IBL. `tools/
  gen_room_fixture.py` emits the room glTF — 8 nodes / 4 meshes / 5
  materials (floor, four 3 m walls, three yawed crates, a pillar, and a
  textured checker placard, the brief's one textured model) — into
  `test/fixtures/gltf/room.{gltf,bin}` + `room_tex.png`. The demo builds
  the scene straight from the glTF: one entity per node with the node
  hierarchy mirrored (depth-capped 64), local TRS decomposed by column
  norms + `quat_cast` (round-trip self-check deviation ~3e-16), then
  exercises the full scene-file path — `scene::save` → `write_file` →
  `read_file` → `scene::load` → render from the loaded scene
  (`room.scene`, gitignored, rebuilt deterministically each run). Render:
  `mesh_pipeline` (PBR_IBL) + `sky_pipeline`; env cube via
  `cube_from_equirect` uploaded UNORM (srgb off); asset table (room.gltf,
  room_tex.png, sky_equirect.png) loaded through `registry_load` first;
  the k-th mesh-renderer entity binds the k-th primitive of the pre-order
  `gltf_scene_draws` walk; one directional light (toward
  normalize(0.25,0.8,0.55), color 2.0). `engine.goose` grew `window()` +
  `headless()` accessors — headless (CI) caps at FRAME_CAP frames and
  saves golden.ppm, windowed runs uncapped for the manual walk. Golden
  gate `tools/verify_scene_golden.py` is structural (valid P6 1280x720;
  ≥64 distinct colors + mean luminance; bottom sky band at the fixture's
  B≈128 with its azimuth G ramp; warm placard checker; green north-wall
  band) and is wired into CI after the M0 triangle golden (separate
  `scene-golden` artifact). Orientation note (do not re-litigate): the
  render follows the engine's pinned Vulkan NDC convention — ndc.y=-1 is
  the framebuffer top, so the top of the screen looks BELOW the camera
  axis (verify_golden.py, 99_skybox) — hence the open-ceiling sky sits
  along the bottom edge and the placard (below the 1.7 m eye axis) lands
  slightly above center; that is correct for this convention and the
  verifier's region gates state it. UPDATE 2026-12-19 (post-M5-T1):
  SUPERSEDED — the orientation above was the bug: mat.goose's
  perspective is GL-convention (y up) while Vulkan's framebuffer is
  y down, and nothing bridged the two, so every demo rendered upside
  down (user-reported on a Windows window). camera::projection now
  negates the y components (flip_y_vulkan) so scenes render upright;
  03_anim switched from bare perspective to it; verify_scene_golden's
  sky gate moved to the top band (verify_lit_golden's zones flipped
  with it); 98_fp_camera pins the flipped columns. The bare-mat::
  perspective tests (99_skybox et al.) keep their un-flipped anchors —
  their references mirror the GPU for the matrix they pass. Suite 20/20 green; headless ~180 fps
  (informational). The manual 60 s walk + reference-GPU fps are user
  sign-off on a windowed machine — DONE 2026-12-13 on the Windows RX
  7800 XT host (record below). Notes: floor/wall shading is the v1 IBL
  path (no shadows until M2); room.scene is regenerated each run, not
  committed.
- **Sign-off record — Windows host (2026-12-13):** the manual half ran
  on the AMD RX 7800 XT machine (driver 26.11.2) at `b379362`; the
  lavapipe host that built the demo has no display session. `goose run`
  (cl.exe x64) ran the demo windowed: swapchain 1280x720 · 2 images ·
  fmt 64 — the 10-bit surface the M0-T11 readback decode fix covers —
  scene built from the glTF (8 entities · 7 meshes, TRS round-trip
  deviation 2.78e-16), saved and reloaded from `room.scene` (1014
  bytes), render off the loaded copy. Operator walked the room 96.9 s
  (13 910 frames, over the 60 s requirement) on the fly/no-clip FP
  controller and attested a clean walk: no artifacts/flicker/z-fighting,
  floor/walls/crates/pillar/placard solid from every angle, no floor
  penetration. On exit: **avg fps 143.5** on the reference GPU
  (informational; the headless lavapipe reference is ~180), clean
  `bye`. `verify_scene_golden.py` on the walked last-frame golden: all
  `ok` — 2038 distinct colors, mean luminance 117.6; sky band 100% at
  B≈128 with the 53-wide azimuth G ramp; 6269 warm placard pixels;
  77718 green north-wall pixels (the structural regions hold from a
  non-golden camera pose, as the verifier intends). Same run's gates:
  shader drift `--check` no drift; ctest 12/12 (MSVC Release); Goose
  suite 17 pass / 3 skip (no headless surface) / 0 fail, incl.
  `110_scene`. Signed off by: Adrian (operator — walk + attestation) +
  OpenCode agent run (build, gates, record).

---

## M2 — Light it (multi-light, shadows, post)

#### M2-T1 · Light components & per-view light list
- **Deps:** M1-T7 · **Covers:** R-REN-5
- **Work:** `Light` component (directional/point/spot: color,
  intensity, range, spot cones, shadow flags); frustum+range culling;
  per-view light list → storage buffer; shader loop over list with
  budget constant per permutation.
- **Test:** Unit: culling correctness on synthetic scene (inside/
  outside/out-of-range cases); over-budget lights → deterministic
  drop + log warning; draw still correct (golden).
- **State (2026-12-14 — done, lavapipe host):** Light components +
  per-view light list (R-REN-5). `scene.goose`: `Light` (kind
  directional/point/spot, linear color, intensity, range, spot cone
  half-angles, shadow flag — stored here, read by M2-T3) as
  `COMP_LIGHT` (bit 4) with the slot lifecycle hooked into
  entity-delete/clear; `light_set` validates kind, punctual range > 0
  and inner ≤ outer ≤ 90°. Scene files v2: Light payload after
  MeshRenderer in the component bit order, validated strictly on load
  (bad kind / truncation → `ERR_FORMAT`; v1 files version-rejected
  before the mask check). `light_list_build(view_proj, budget)`:
  punctual lights survive only when their range sphere overlaps the
  frustum (exact sphere test, `geometry::frustum_sphere_overlap`;
  directional lights are never culled; Light entities without a
  Transform are skipped); ordering is directional-first (stable) then
  slot order, so a budget overrun drops punctual lights before the sun
  — deterministic, with a stderr warning. Packs the reflected 136-float
  block (count f32 @0, 64 B-stride records @32: pos_dir / color /
  params / spot_dir, f64→f32 at pack time, degenerate-axis fallback).
  C side: `ENG_RENDER_BIND_STORAGE_BUFFER` (kind 4);
  `eng_render_draw_mesh` takes a trailing `lights` slice over a
  per-(slot, cursor) SSBO-aligned light pool mirroring the mat/frame
  pools; a pipeline carries at most one storage binding, and the slice
  length is validated against the block size (mismatch → `ERR_BAD_ARG`).
  Shader: new `mesh_pbr` variant `pbr_lights` (`PBR_LIGHTS` define,
  `PBR_LIGHT_BUDGET` 8, StructuredBuffer at binding 14) — fragMain
  loops `min(count, budget)`: directional = normalized toward-light
  direction, punctual = inverse-square × range-window q², spot =
  smoothstep cone. The default/ibl variants are untouched, so the
  existing goldens stay byte-identical (drift `--check` clean);
  `render.goose` grew `mesh_pipeline_lights` + the `MESH_PBR_LIGHTS_*`
  SPV embeds + `mesh_pbr_lights_bindings()`, and
  `tools/gen_reflection.py` emits storage-buffer reflection.
  Tests: `test/unit/120_lights` — part 1 (pure, runs everywhere):
  culling inside/outside/out-of-range, budget truncation determinism +
  warning, block packing; GPU half: golden 128² sphere draw lit through
  the REAL builder output (CPU twin reads the same f32 block; max ≤ 6 /
  mean ≤ 1.5), SKIPs without a device. `test/native/test_pbr_lights.c`
  — Goose-free storage-path regression: count=0 → unlit quad, count=1
  point light → lit center, both via per-frame `readback_record`.
  `110_scene` updated for v2 (Light round-trip, bad-kind/truncation/
  v1-rejection error paths). Suite 21/21, ctest 13/13. Note: debugging
  the first segfault exposed a real driver crash — `draw_mesh` had
  stored a `pBufferInfo` pointer to a block-scoped
  `VkDescriptorBufferInfo` (dead stack slot by the time
  `vkUpdateDescriptorSets` ran); `lbi` now lives at function scope
  beside `mbi`/`fbi`, with the rule pinned in a comment.

#### M2-T2 · Point & spot lighting in PBR
- **Deps:** M2-T1 · **Covers:** R-REN-5
- **Work:** Attenuation (inverse-square + range window), spot cone
  smooth edge, per-light color/intensity; combined with IBL.
- **Test:** Golden images per light type against reference; energy
  sanity: point light at 2× distance ≈ 1/4 intensity (readback
  luminance ratio within tolerance).
- **State (2026-12-14 — done, lavapipe host):** Point & spot lighting
  in PBR (R-REN-5). M2-T1's shader curve is the shipping curve —
  inverse-square × the smooth range window q², spot smoothstep cone
  (hard-edge fallback when inner ≤ outer), per-light color × intensity
  — now pinned per light type instead of only equivalence-checked.
  New `mesh_pbr` variant `pbr_lights_ibl` (`PBR_LIGHTS` + `PBR_IBL`):
  the light list drives the direct term (binding 14) and the split-sum
  IBL terms add on top (env cube 12/13, normals on) — 14 SPIR-V
  modules; `render.goose` grew the `MESH_PBR_LIGHTS_IBL_*` embeds,
  `mesh_pbr_lights_ibl_bindings()` and `mesh_pipeline_lights_ibl()`.
  The default/ibl permutations are untouched, so the existing goldens
  stay byte-identical (drift `--check` clean). Tests:
  `test/unit/130_light_types` — six 128² golden frames over one white
  quad, each against the CPU twin (ray-plane + the same GGX/
  attenuation model; 120's tolerances, max ≤ 6 / mean ≤ 1.5): a
  directional tilted −0.7 rad about X (NoL ≈ 0.76 — a −Z mixup blacks
  the quad), the native test_pbr_lights point setup, a 12/30° spot
  whose quad spans the smoothstep edge (center fully lit, corners near
  zero), and the M2-T2 combination — point light + uniform (128) env
  cube, where every prefiltered mip and the coarsest irradiance mip
  sample the same constant, making the split-sum twin analytic
  (Lagarde/Filament fit × C + C × albedo × (1 − metallic)); dropping
  either half would differ by ~0.27/0.51 linear, far past tolerance.
  Energy law: the same point light (range 20, window ≈ 1) at d = 1.5
  vs 3.0 — the center pixel's format-decoded linear luminance ratio is
  asserted ≈ 4 within [3.8, 4.2] (inverse-square + 8-bit quantization).
  SKIPs without a device. Suite 22/22, ctest 13/13.

#### M2-T3a · Directional shadows v1 (single fit-to-view map)
- **Deps:** M2-T2 · **Covers:** R-REN-6
- **Work:** Depth-only render pass + offscreen depth framebuffer
  (D32_SFLOAT); sun ortho frustum fit-to-view (single cascade, no
  splitting); depth-only pass shader; PBR `SHADOWS` specialization:
  shadow-map sampling behind a new binding, bias/slope-scale, PCF
  filtering; `Light.shadows` packed into the light record (a free
  word) and read by the shader. The infrastructure slice of M2-T3 —
  R-REN-6's "minimum one 2048² map fitting the view".
- **Test:** Golden: cube on plane shows shadow in expected screen
  region (pixel mask compare); bias sanity (no acne on the plane, no
  over-shifted contact); validation clean.
- **State (2026-12-14 — done, lavapipe host):** Directional shadows
  v1 (R-REN-6) — one fit-to-view depth map, no cascades (those are
  M2-T3b). C side: `eng_render_render_pass_create_depth` (single D32
  attachment, CLEAR load → SHADER_READ_ONLY final layout, no color),
  `eng_render_texture_create_depth` (D32_SFLOAT, DEPTH-aspect view,
  device-local memory, no staging — the pass's clear initializes it),
  `eng_render_framebuffer_create_depth` (borrows the texture's view;
  the texture must outlive it) and `eng_render_barrier_depth_read`
  (the engine's first public barrier: MEMORY_WRITE → SHADER_READ,
  SHADER_READ_ONLY → SHADER_READ_ONLY, DEPTH aspect, recorded between
  the two passes in one frame). `begin_pass` learned depth-only
  passes (color clear only when the pass has a color attachment;
  depth always clears 1.0; viewport/scissor from the pass extent).
  `ENG_RENDER_MAX_BINDINGS` 16 → 32 (the shadows variant's sampler
  rides binding 16; arrays are list-position-indexed, pools size off
  the binding list). Shaders: new `shadow_depth.slang` — stub material
  UB @0 (ADR-06's 2-UB contract) + `ShadowFrame` (shadow_vp +
  shadow_params) @1 + world push; fragment stage `void fragMain()`
  with no SV_Target (depth-only). `mesh_pbr.slang` grew the `SHADOWS`
  specialization: the frame block grows `shadow_vp` @192 +
  `shadow_params` @256 (272 B; every other variant stays 192 B, the
  goldens' pinned layout), the map + sampler ride bindings 15/16
  (unbound slot → the white 1×1 fallback = depth 1.0 = lit), and
  `shadow_visibility` does ZO NDC (no y flip — the depth pass and the
  sampler share one `shadow_fit` result), slope-scaled bias
  (`(const + slope·tan)·(1/(far−near))`, NoL floored at 0.04) and a
  3×3 PCF one texel apart (`params.x` on BOTH axes — the first cut
  read `params.xy`, i.e. the slope scale as the V texel size: the
  ±1 taps landed 60 texels away in the cleared region and every
  shadow washed out to 8/9 lit; the 140 test's mask compare caught
  it). Out-of-map/behind-far fragments are lit. New variant
  `pbr_lights_shadows` (PBR_LIGHTS + SHADOWS); the default/ibl/
  lights variants are untouched. `scene.goose`: `Light.shadows`
  packs into the light record's free `pos_dir.w` word (punctual
  lights pack false — goldens unchanged); `shadow_fit(vp, toward,
  map_size, const_bias, slope_scale)` fits one ortho cascade to the
  view (ZO depth, `params` = [texel, slope, const, 1/(far−near)]).
  `render.goose`: wrappers for the four C calls +
  `mesh_pipeline_lights_shadows` / `shadow_depth_pipeline` + the
  binding lists (the shadows list carries the 15/16 pair).
  Tests: `test/unit/140_directional_shadows` — cube (caster) on
  plane (receiver), sun toward normalize(0.4, 0.3, 1.0), 1024² map,
  golden = an ANALYTIC CPU twin: every pixel's camera ray is
  classified through the f32-rounded vp (cube hit → skip; plane hit →
  sun ray vs box → shadow/lit) and compared against the GPU's
  dark/lit mask with R = 3 px erosion/dilation margins that absorb
  the bias, the PCF reach and texel quantization: no dark pixel
  outside the dilated expected region minus the dilated cube
  silhouette (the rasterizer covers a subpixel band around the
  analytic box with the cube's black faces — acne/wrong-region
  check), every eroded shadow pixel dark (no peter-panning), two
  contact probes 0.15 m past the base edges dark, and the dark
  centroid on the sun-opposite side of the cube. Suite 23/23,
  ctest 13/13, drift `--check` clean.

#### M2-T3b · Cascaded shadow maps (CSM)
- **Deps:** M2-T3a · **Covers:** R-REN-6
- **Work:** Cascade splitting (frustum corners, geometric splits,
  per-cascade view-projection fit-to-view); 2–4 cascades within the
  2048² total budget (default 4 × 1024²); cascade select + blend band
  in the shader (no double-darkening); per-cascade matrix path;
  shadow-pass loop over cascades.
- **Test:** Cascade switch at distance doesn't double-darken
  (luminance continuity probe); goldens updated; validation clean.
- **State (2026-12-14 — done, lavapipe host):** Cascaded shadow maps
  (R-REN-6) — 4 geometric cascades in one 2048² atlas (2×2 tiles of
  1024², cascade k at tile (k%2, k/2)), one render pass + one CLEAR,
  the per-tile viewport pinned mid-pass. `scene.goose`:
  `cascade_fit(view, proj, toward, n, map_size, const_bias,
  slope_scale)` — geometric splits z_i = near·(far/near)^(i/n) between
  the camera planes, each slab grown by the blend-band half-width on
  both sides before a per-cascade `sun_ortho_fit` (unused splits stay
  1e30); `CascadeView { vps[16]; params[16]; splits[4]; count }`,
  `CASCADE_BLEND_FRAC = 0.15`. C side: `eng_render_set_viewport_scissor`
  (vkCmdSetViewport+Scissor between draws — the atlas tiles all live in
  the one depth-only pass); `draw_mesh` already takes its frame block
  per draw, so per-cascade `ShadowFrame`s needed no C change. The
  `SHADOWS` frame block grows to 132 floats / 528 B: base 48 unchanged
  + `shadow_vp[4]` @192 (stride 64) + `shadow_params[4]` @448 (stride
  16) + `shadow_splits` [z1,z2,z3,blend] @512 (every other variant
  stays 192 B — the goldens' pinned layout). `mesh_pbr.slang`:
  `shadow_visibility_cascade(c, …)` samples cascade c's tile (local uv
  clamped a texel inside the tile edge so a PCF tap never reaches a
  neighbor's tile, taps ×0.5 in atlas uv), select is by view-space
  depth `eye_z = -mul(view, p).z`, and each split's band **lerps** the
  two cascades meeting there (never multiplies — no double-darkening);
  out-of-box / behind-far fragments are lit. Tests: `140` repacked to
  the atlas / 132-float layout as the single-cascade regression (golden
  "OK directional shadows v1" unchanged); new `test/unit/141_csm` —
  4 cascades, the same analytic CPU twin plus the cascade probes: the
  shadow crosses z3 (both cascades exercised), every deep-shadow band
  pixel dark (no bright seam), and the band's mean luminance is
  continuous across z3 (|below − above| small — a hard hand-off or a
  double-darkened seam lands here). Development note: 141's first
  failing run traced to the test's own ground quad — its vertices were
  not in perimeter order, so the [0,1,2, 0,2,3] fan overlapped in the
  near wedge and left the far wedge {z < −|x|} as a rasterization
  hole (a magenta-fragMain discrimination run isolated it: the wedge
  was clear color, the cube drew fine); ordering the vertices
  perimeter-wise fixed it. Suite 24/24, ctest 13/13, drift `--check`
  clean.

#### M2-T4 · Spot & point shadows (budgeted)
- **Deps:** M2-T3b · **Covers:** R-REN-6
- **Work:** Spot: single depth map per light; point: omni/cube maps
  within a configurable casting-light budget (default: spots yes,
  points optional per R-REN-6); shadow atlas or per-light targets —
  ADR decision.
- **Test:** Golden: spot light casts cone shadow; budget exceeded →
  lowest-priority lights lose shadows + warning log; frame time
  within M2 budget on reference GPU.
- **State (2026-12-15 — done, lavapipe host):** Spot & point shadows
  (R-REN-6, ADR-12) — spots cast through tiles of a shared 2D D32 atlas
  (one perspective cone-fit per light, written through the proven
  per-tile `set_viewport_scissor` pinning); point shadows deferred to
  v1.1 (R-REN-6 marks them optional; cube maps cost six passes/light —
  ADR-12 decision 3). `scene.goose`: the cull/order walk is factored
  into a shared `light_picks(vp, budget)` (the block records and the
  shadow slots come from ONE walk, so they can never drift);
  `light_pack_rec` grows a `shadow_slot` param — the compact slot index
  rides the record's formerly-unused `spot_dir.w`, every shadow-free
  light packs 0, so 120/130's pinned bytes are unchanged; new
  `spot_shadow_pack(vp, budget, spot_budget, map_size, tiles,
  const_bias, slope_scale)` fits each shadow-casting spot's cone
  frustum (`look_at` + ZO `mat::perspective`, fovy = the full outer
  angle clamped to [1°, 178°], near 0.05 m, far = range) and returns
  the frame block's 96-float spot region + the dropped count (budget
  overrun → the lowest-priority candidates keep their light but render
  lit, and a WARN goes out via `engine::log` — the light-list
  warning's exact pattern). The `SHADOWS` frame block grows 528 → 912 B
  / 228 floats (base 48 + the 84-float cascade region + `spot_vp[4]`
  @528 + `spot_params[4]` @784 + `spot_tile[4]` @848; every other
  variant stays 192 B — the goldens' pinned layout). `mesh_pbr.slang`:
  bindings 17/18 (`spot_tex` + `spot_samp` — the engine validates equal
  texture/sampler binding counts, so the atlas carries its own sampler
  rather than reusing 16), `SPOT_SHADOW_SLOTS = 4`, and
  `shadow_visibility_spot(si, …)` — the cascade path's conventions
  verbatim (ZO, no y flip, slope-scaled bias, 3×3 PCF, taps ×tile.z in
  atlas uv, local uv clamped a texel inside the tile) plus an
  inactive-slot (`tile.z == 0` → lit) and behind-the-near-plane (clip
  w ≤ 0 → lit) guard; the punctual branch gates on `params.y > 1.5 &&
  pos_dir.w > 0.5 && 0 ≤ si < SPOT_SHADOW_SLOTS`. No C changes (the
  depth-only pass, atlas texture, viewport pinning and barrier are
  reused as-is; the frame block's growth is reflection-driven). Tests:
  140/141 repacked to the 228-float frame + 7-entry texture/sampler
  lists (goldens byte-identical — no spot lights, every spot slot
  inactive = lit); new `test/unit/142_spot_shadows` — a GPU golden: the
  spot machinery on a punctual light (512² atlas, 2×2 tiles), 141's
  analytic twin adapted with a penumbra class, the shadow sweeping
  toward the camera (the light sits on the far −z side so the cube does
  not occlude it); new `test/unit/143_spot_budget` — CPU-only: five
  shadow spots + a shadow-flagged point light, budget 4 → the fifth
  loses its slot (renders lit) and a WARN lands in the log file, the
  pack's budget clamps to the hard cap, and the fitted cone vp is sane
  (on-axis centered, past-range beyond far, behind-light clips). Suite
  26/26, ctest 13/13, drift `--check` clean. Development note: 142's
  first failing run was scene geometry, not rendering — the spot started
  on the camera's side, so the cube's shadow fell behind it (occluded);
  moving the light to the far −z side (141's trick) and rendering at
  256² (the short, grazing-angle shadow needs the pixels to survive the
  R = 3 margins) fixed it.

#### M2-T5 · HDR post chain
- **Deps:** M1-T7 · **Covers:** R-REN-7
- **Work:** RGBA16F scene target → ACES tonemap (selectable curve) →
  FXAA → present; fixed exposure v1 (adaptive = v1.1); HDR swapchain
  format path when available.
- **Test:** Readback: no clipped-blowout on bright fixture ( histogram
  probe); FXAA on/off produces measurable edge-pixel difference;
  golden tonemapped image.

#### M2-T6 · Render settings & debug cvars
- **Deps:** M2-T3a..T5 · **Covers:** R-REN-9 (partial)
- **Work:** Config-driven settings (shadow res/bias, cascade count,
  light budget, FXAA on/off, exposure mode); wireframe + bounds debug
  draw modes; stats overlay data (draw calls, triangles) exposed for
  M6 profiler.
- **Test:** Changing each cvar via config changes output/behavior
  (automated where pixel-checkable); debug modes add expected draw
  calls (counter assert).

#### M2-T7 · M2 demo: `examples/02_lit`
- **Deps:** M2-T1..T6 · **Covers:** milestone exit
- **Work:** Scene with sun + spots + (optional) points, shadows on,
  post chain on; settings exercised.
- **Test:** Golden screenshot; CI validation-clean run; manual
  checklist (shadow acne/peter-panning acceptable ranges).
- **State (2026-12-15 — done, lavapipe host):** `examples/02_lit`
  (game.goose + config.json) is the M2 milestone-exit demo: a procedural
  lighting testbed (40×40 ground + backdrop wall + three box casters —
  known geometry so the golden verifier can reason about where shadows
  fall without re-deriving a glTF). Three scene Light entities feed
  `light_list_build`: a directional **sun** (white, intensity 3, toward
  normalize(-0.35,0.62,-0.70), **4 cascaded shadows** at 1024 px tiles),
  a **spot** (warm-white, intensity 150, range 16, cone 14°/26°,
  **casts** through the 512 px 2×2-of-256 atlas, ADR-12) and a warm
  **point** fill (unshadowed — ADR-12 defers omni maps). Render:
  `mesh_pipeline_lights_shadows` (PBR_LIGHTS+SHADOWS — there is no
  three-way lights+IBL+shadows variant, so the demo carries no IBL term
  and the env-cube slot stays on the black fallback); the cascade atlas
  is always 2×2 tiles of `shadow_map_size` (`scene::cascade_fit`) and the
  spot atlas comes from `scene::spot_shadow_pack`, one draw group per
  tile/slot with per-tile viewport pinning; the frame block is the 228-
  float pbr_lights_shadows layout (view/proj/cam @0..47, cascade vp@48 /
  params@112 / splits@128, spot@132) and the light block is zero-padded
  to the shader's exact 136 floats (C rejects any other length; the loop
  bound is the header count, so the pad is never read). Post chain is
  145's shape: scene → RGBA16F offscreen → ACES tonemap (exposure 1.0,
  curve 0) → FXAA → present. The M2-T6 settings drive everything from
  the config.json `"render"` section + CLI (`--kebab-case` **after `--`**;
  goose run otherwise eats the flags), and the stats counters print every
  60 frames (the M6 profiler's data source). Headless/windowless
  adaptivity is 00/01's (FRAME_CAP 120, golden.ppm; a failed render setup
  in windowless mode is FATAL so the golden gate can't pass on a stale
  file). **Validation gate:** the demo baselines `verr0` right after
  `engine::init` — the loader forwards ICD init failures (a broken /
  GPU-less ICD, e.g. radeon on a software-only box) as ERROR-severity
  debug messages, so the count is already nonzero by then; the gate is
  the **delta** over setup + the loop (test_swapchain's pattern, found by
  M0-T9 on a llvmpipe-only box). `--validation` exits FATAL on a nonzero
  delta; where the Khronos layer is absent the messenger reports nothing,
  so it holds there too. Golden gate `tools/verify_lit_golden.py` is
  structural (valid P6 1280x720; richness; sunlit floor band; the
  cascade cast-shadow footprint as a near-black zone; the warm point pool
  R-B>30; red/blue box albedo; ACES no-blowout, max channel <255) and is
  wired into CI after the M1 scene golden (separate `lit-golden`
  artifact) plus the `--validation` re-run. Orientation note (do not
  re-litigate): pinned Vulkan NDC — ndc.y=-1 is the framebuffer top, so
  the floor band sits along the TOP of the image, the wall across the
  middle, the (absent) sky along the bottom. Verified on this host: the
  sun-only floor is exactly Hill-ACES(albedo/π·3·NoL) = (60,60,63); the
  boxes' cascade-shadow footprints read 40–58 darker with shadows on than
  off (box-3's goes to ~0 — the spot/point don't reach it); the spot pool
  + wall shadow and the point's warm floor pool are present. Suite 28/28
  goose + 13/13 ctest green, shader drift `--check` clean. The manual
  shadow-quality sign-off (acne / peter-panning / cascade-seam acceptable
  ranges + the settings knobs exercised live) is `docs/checklists/
  m2-t7-manual.md` — user sign-off on a windowed machine. **M2
  (T1..T7) complete.**

---

## M3 — Bring it to life (skeletal animation)

#### M3-T1 · Skeleton & clip import
- **Deps:** M1-T3 · **Covers:** R-ANIM-1
- **Work:** From glTF descriptors: joints (names, parent indices,
  inverse bind matrices), animation channels (node, path, times,
  values); engine `Skeleton`/`Clip` types; validation (orphan joints,
  missing IBMs → error).
- **Test:** ctest + Goose: fixture animated glTF → bone count/names/
  parent structure match ground truth; clip duration & track counts
  match; invalid fixture → clean error.
- **State (2026-12-16 — done):** `anim.goose` carries the engine
  `Skeleton`/`Clip`/`Track` types (DESIGN §12) in append-only module
  arenas on the scene.goose pattern: 1-based handles (0 = invalid),
  accessors hand out owned copies, no destroy API (shared content
  outlives a play cycle, R-ANIM-6). `skeleton_load(doc, skin)` maps
  glTF joints — names from the node names, parent indices through the
  node hierarchy (a joint whose node parent isn't a joint is a root),
  column-major IBMs — and rejects joints whose node is unreachable
  from any scene root (iterative stack walk, DESIGN §11).
  `clip_load(doc, anim, skel)` binds channels to joints by node; a
  channel targeting a non-joint node stays in the clip unbound
  (joint = -1, playback skips it); duration = max key time.
  `skeleton_build` is the canonical constructor + validator: orphan
  joints (out-of-range parent, parent cycle), missing IBMs (pool short
  of 16 floats/joint) and truncated name blobs are clean errors via
  `last_error()`. Fixtures: `tools/gen_anim_fixtures.py` →
  `test/fixtures/gltf/anim.glb` (5-bone rig Hip→{Spine→Head,
  L_Wing→L_WingTip}, one non-identity IBM, 4-channel "Walk" clip
  covering translation/rotation/scale paths, LINEAR+STEP, and an
  unbound track) plus `badrig/orphan_joint.glb` (joint node detached
  from the scene graph → engine rejection) and `badrig/short_ibm.glb`
  (IBM accessor count < joints → C-loader rejection). Test
  `test/unit/85_anim` asserts the generator's ground truth (bone
  count/names/parents/nodes/IBMs; track count/duration/per-track
  keys) + all clean-error paths + bad-handle accessors; the C-side
  descriptor ground truth was already gated by `test/native/test_gltf.c`
  (M1-T3), so no new C code was needed. Gates: 29/29 goose tests +
  13/13 ctest + shader-drift check green.

#### M3-T2 · GPU skinning
- **Deps:** M3-T1, M1-T5 · **Covers:** R-ANIM-2
- **Work:** `skinning.slang` vertex path; bone palette (≤64 bones,
  mat4 array in storage buffer/uniform per permutation); bind-pose
  path for static meshes; palette upload per animated draw.
- **Test:** Readback: skinned pose with identity palette == static
  bind-pose render (pixel equality); advancing clip changes pixels
  (diff > threshold); 64-bone stress fixture renders.
- **State (2026-12-16 — done):** C layer: `eng_render_mesh_create_skin`
  (shared create impl; the skin slice appends to the staging slot after
  the bnd edges, +8 zero-filled entries so the AABB-corner debug draws
  stay in bounds — their zero weights trip the shader's bind-pose
  pass-through), vertex_input 2 = mesh + skin attributes (binding 1:
  loc4 joints + loc5 weights, R32G32A32, stride 32; the wire twin
  mirrors it), and the draw path binds the skin VBO at binding 1 with a
  clean ENG_ERR_BAD_ARG for a plain mesh through a skin pipeline.
  Shader: the `pbr_skin` variant (SKINNING define, `vertMainSkin`
  entry) blends `bone_palette[0].bones[clamp(j, 0, 63)]` by the weights
  (SKIN_BONE_COUNT 64; the palette struct rides the binding-14 storage
  slot — the same slot draw_mesh's `lights` slice carries, and C
  validates the payload against the reflected size, so the palette IS
  the draw's SSBO payload: zero ripple to the draw API); the world push
  is IDENTITY for skinned draws — the palette carries world-space joint
  transforms (glTF convention), and wsum <= 0 vertices pass the world
  push through untouched. anim.goose: `skeleton_build` takes a `binds`
  slice (16 column-major floats/joint, empty = all-identity) stored
  decomposed as TRS (`mat_trs_decompose`); `skeleton_load` fills the
  binds from the joint nodes' local transforms; `pose_at(s, c, t)`
  evaluates a clip into joint_count·10 TRS floats (binary keyframe
  search, lerp/slerp/step, t clamped, unbound tracks + PATH_WEIGHTS
  skipped, CUBICSPLINE a clean error) — PULLED FORWARD from M3-T3
  because the "advancing clip changes pixels" test needs it (T3 keeps
  the playback wrapper, the heavy interpolation suite and
  cubicspline); `skeleton_palette(s, pose, out)` writes exactly 1024
  column-major floats (palette[k] = global[k] × IBM[k] via an iterative
  hierarchy walk; identity padding past joint_count; > 64 joints a
  clean error). assets.goose: `gltf_prim_skin_verts` (interleaved
  {joints:4, weights:4}; JOINTS_0's ubyte components arrive unnormalized
  — exactly right for indices) + `mesh_upload_skin`. render.goose:
  `mesh_pbr_skin_bindings()` + `mesh_pipeline_skin(d, rp)`
  (vertex_input 2). Fixtures: `skin.glb` (the M3-T1 rig with identity
  node TRS/IBMs + the skinned quad — exact 1/0.5 weights keep the
  identity-palette render bit-exact — reusing the Walk clip) and
  `stress64.glb` (64-joint chain, quad weighted to joints 0/63);
  `anim.glb`/`badrig` stay byte-identical so 85_anim's ground truth
  stands. Test `test/unit/150_skinning`: CPU palette ground truth
  (bind at t=0, Spine T(0,1,0) + Head 45° at t=0.5 with the hierarchy-
  carried translation/scale, STEP scale at the end, clamping, clean
  errors) + the GPU readback suite (identity palette == default-variant
  render BYTE-exact; t=0.5 palette diffs > 100 pixels; 64-bone stress
  renders; plain mesh through the skin pipeline fails cleanly).
  Deferred: shadow-pass skinning (animated casters render bind-pose
  shadows until the shadow_depth variant gains the palette) and
  scene-level skinned-draw dispatch (M3-T8); SKINNING and PBR_LIGHTS
  are never combined yet — a combined variant must move the palette off
  binding 14 (mesh_pbr.slang's header notes it). Gates: 30/30 goose
  tests + 13/13 ctest + shader-drift check green.

#### M3-T3 · Clip playback & CPU pose evaluation
- **Deps:** M3-T1 · **Covers:** R-ANIM-3, R-ANIM-7
- **Work:** `anim::pose(skeleton, clip, t, out)`: binary keyframe
  search, quat slerp/linear interp, scale lerp; play/pause/stop,
  speed, loop modes, start/end; markers → scene event queue (§5.3).
  (The evaluation core landed early as M3-T2's `pose_at` — T3 wraps it
  in the playback state machine, adds CUBICSPLINE and the heavy
  interpolation suite below.)
- **Test:** Unit (heavy): sample at t == keyframe times → exact values;
  mid-track interpolation vs hand-computed reference; loop wrap
  continuity; events fire once per marker crossing at various speeds.
- **State (2026-12-17 — done):** anim.goose: CUBICSPLINE evaluation in
  `pose_at` per glTF Appendix C.5 — per-component hermite with the
  tangents scaled by the key delta t_d, in/value/out slots per key
  (comp validation 9 translation/scale, 12 rotation), interpolated
  rotations normalized (a degenerate zero-norm blend falls back to the
  lower key); keyframe times stay bit-exact (the hold path takes the
  key's value verbatim). Latent M3-T1 bug fixed: `clip_load` recorded
  track offsets against clip-LOCAL pools while committing to the
  global g_times/g_values — the second clip loaded in a process read
  the first clip's keyframes (invisible until this task's multi-clip
  suite). Markers: no glTF standard exists, so they are engine-side —
  `clip_add_marker`/`clip_marker_count`/`clip_marker_time`/
  `clip_marker_name`, insertion-ordered, NUL-terminated names in a
  blob arena; the clip's run is copied to the arena tail on add (the
  pool is append-only and Goose forbids resizable fields in
  array-element structs; adds are author-time). Playback: 1-based
  slot handles (freed slots reused — stale handles may alias a new
  instance, documented), `playback_new/delete/valid/play/pause/stop/
  set_speed/set_loop/set_range/seek/time/state/direction/clip/
  skeleton/advance/drain_events/pose`; negative speed plays backward;
  LOOP_ONCE stops at the range end (backward it clamps at the start,
  staying playing), LOOP_WRAP wraps, LOOP_PINGPONG reflects and flips
  a `dir` heading that advance multiplies into the delta; ranges
  clamp to [0, duration]; seek fires no markers (not a traversal);
  advance is a boundary loop with a 4096 guard for absurd dt. Marker
  crossings: a segment owns (a, b] going forward / [b, a) backward, so
  each marker fires once per crossing, never at a segment's start
  point (a range-start marker never fires forward); events queue
  per-playback (marker index + time, marker-time order) in a PBEvent
  pool, drained by `playback_drain_events` — M3-T7 routes them into
  the scene bus. Fixture: `cubic.glb` (ch0 ramp x(t) = t pins the
  t_d-scaled tangent formula — dropping t_d gives x(0.5) = 0.40625;
  ch1 zero-tangent rotation degenerates to a smoothstep blend, the
  22.5°-about-Y quaternion at t=0.5); existing fixtures stay
  byte-identical. Test `test/unit/155_playback`: keyframe exactness,
  mid-track vs hand-computed references (lerp/slerp/STEP/smoothstep),
  clamps, the full state machine (speed/reverse/once/wrap/pingpong/
  range/seek/slot reuse/bad inputs), marker firing at speeds 1/2/0.5/
  -1 in time and reverse order, the seam convention, per-playback
  queues. Gates: 31/31 goose tests + 13/13 ctest + shader-drift check
  green.

#### M3-T4 · Blending & crossfade
- **Deps:** M3-T3 · **Covers:** R-ANIM-4
- **Work:** Weighted pose mix (slerp/nlerp per component); crossfade
  API (fade clip A→B over duration); additive playback stub (v1.1
  noted).
- **Test:** Unit: weight 0/0.5/1 poses match reference blends;
  crossfade at midpoint ≈ average pose (tolerance); GPU render of
  blend midpoint matches CPU pose pipeline (readback).
- **State (2026-12-17 — done):** anim.goose: `pose_mix(a, b, w)` —
  weighted pose composition in the pose_at layout (position/scale lerp
  per component, rotation slerp — the stdlib's sign-corrected slerp,
  nlerp near-parallel); w clamps to [0, 1] and the endpoints return
  the input pose BIT-exactly (no interpolate-then-round-trip); clean
  errors on mismatched lengths / a length that isn't a multiple of 10
  / non-finite w. `Crossfade` + the crossfade API (slot handles like
  playbacks, freed slots reused): `crossfade_new(skel, clipA, clipB,
  duration)` — both playheads at 0, weight 0 (fully A) ramping to 1
  (fully B); `crossfade_update(xf, dt)` advances BOTH playheads (each
  clamped into its clip's duration; negative dt plays the fade
  backward) and ramps the weight by dt/duration (duration 0 jumps);
  the clips keep advancing after the fade completes;
  `crossfade_set_weight` (direct control — the handle M3-T5's blend
  transitions ride), `crossfade_pose` (pose_mix of the two evaluated
  poses), weight/done/time/clip/skeleton/duration accessors,
  delete/valid, clean errors throughout. Crossfades do NOT fire
  markers (playbacks own that). Additive playback and layered body
  masks (R-ANIM-4's other halves) are v1.1 — noted in the module
  header, deliberately stubbed. Test `test/unit/160_blend`: pose_mix
  endpoints bit-exact + clamps + hand-computed midpoints (the fixture
  rigs share a node layout, so cubic.glb's CUBICSPLINE clip rides
  anim.glb's skeleton by node index — no new fixture; slerp
  midpoints land on exact half-angle quaternions: 45°/22.5° about Y);
  the crossfade state machine (ramp, both playheads, post-fade
  advance, clamping, reverse, set_weight, instant duration, slot
  reuse, bad handles) with the midpoint pose equal to an independent
  pose_mix BIT-exactly; the GPU readback half (150's harness): the
  crossfade-midpoint palette renders BYTE-IDENTICALLY to the
  independent-mix palette (GPU blend == CPU pose pipeline) and
  differs from BOTH endpoint renders past a pixel floor (a real
  intermediate). Gates: 32/32 goose tests + 13/13 ctest +
  shader-drift check green.

#### M3-T5 · Animation state machine
- **Deps:** M3-T4 · **Covers:** R-ANIM-5
- **Work:** Data-driven states (clip or blend) + transitions
  (conditions: normalized speed, timer, event id; blend in/out,
  immediate option); evaluation system per animated entity; editor-
  serializable definition.
- **Test:** Unit: scripted input/event sequence → state trace matches
  expected table (transition conditions, blend durations); no
  infinite-transition loops (cycle guard test).
- **State (2026-12-17 — done):** anim.goose: the machine API —
  `machine_new(skel)` (one machine per animated entity; slot handles
  with reuse), `machine_add_state(name, clip, loop_mode, speed)` (the
  state owns an internal playback; machine-LOCAL indices, copy-to-tail
  runs so interleaved construction across machines can't interleave
  their runs — the append-only marker pattern), `machine_set_entry`,
  `machine_add_transition(from, to, cond, threshold, event, blend)`
  (from -1 = ANY state; COND_ANY/TIMER/SPEED/SLOW/EVENT — the SPEED/
  SLOW pair gives hysteresis; insertion order IS the priority),
  `machine_start` (re-entrant restart), `machine_post_event(id)`
  (events live until the next update, fired or not), `machine_update
  (dt, speed)` — the per-frame evaluation: state clock + current
  playback advance, active blend advances (dropped when complete),
  then transitions evaluate in insertion order and AT MOST ONE fires
  per update (the structural cycle guard — an ANY-cycle alternates one
  step per frame instead of chaining inside one update); a blended
  transition rides an internal crossfade (both clips restart from the
  top for the fade — documented; the incoming state's playback starts
  in step with it), `machine_pose` (the blend's mix while a crossfade
  runs, else the state's playback pose — feeds skeleton_palette
  directly), the full accessor set (state name/clip/loop/speed/
  playback, transition data as plain structs — the editor-serializable
  definition M6-T15's list view reads; the graph editor is v1.1), and
  clean errors throughout. Marker events stay reachable through
  `machine_state_playback`'s drain_events (the scene bus is M3-T7).
  Test `test/unit/165_statemachine` (pure CPU): scripted speed
  sequence → exact trace [0,0,0,1,1,1,0,0] with the hysteresis
  blends' poses checked bit-exactly against independent pose_mix
  references (the firing frame, mid-blend weight 0.4, blend-complete
  in-step with the playback, return transition); COND_TIMER
  boundary-inclusive immediate transition; COND_EVENT firing +
  consumption (an event posted before its transition exists is gone);
  the ANY-cycle alternation trace (a chained implementation would not
  alternate); insertion-order priority (ANY beats a later matching
  EVENT); from = -1 any-state transitions; the marker channel (the
  state playback drains the clip's 0.25 marker; machine_delete frees
  the playbacks); restart, slot reuse, and the bad-handle/bad-input
  matrix. Gates: 33/33 goose tests + 13/13 ctest + shader-drift check
  green.

#### M3-T6 · Skeleton sharing & instancing
- **Deps:** M3-T2, M3-T3 · **Covers:** R-ANIM-6
- **Work:** One Skeleton resource shared by N SkinnedMesh entities;
  per-entity palette state; no GPU buffer duplication.
- **Test:** Load 10 instances of one rigged mesh → GPU memory counter
  shows single skeleton/mesh allocation; draw calls == 10.
- **State (2026-12-17 — done):** the architecture already carries the
  sharing contract — skeletons are CPU-only resources (zero GPU
  buffers; the per-entity palette rides each draw's binding-14
  payload) and a mesh is shared by uploading it once and drawing the
  handle N times — so T6 landed the observability + documentation the
  contract needs: `anim::skeleton_live_count()` (the live-count
  diagnostic pattern; counts RESOURCE allocations — N entities over
  one skeleton show one entry) and the instancing note on
  `skeleton_palette`: entity PLACEMENT rides the palette too (skinned
  draws ignore the world push — the palette carries the world-space
  joint transforms), so an instance transform is baked into every
  joint slot (for a translation: add x/y/z to floats 12/13/14 — exact
  for an affine P). The test caught the trap for real: ten draws with
  per-instance WORLD translations stack all instances at the origin
  (the shader never reads the world push) — 72 pixels of one central
  blob before the fix. Test `test/unit/170_instancing` (150's GPU
  harness shape): CPU half — ten machines over ONE skin.glb skeleton
  (every machine reports the shared skeleton/clip handles;
  skeleton_live_count stays 1), each advanced to its own playhead
  (dt = i * 0.1), the ten palettes differ per entity (each vs the
  bind pose; the spine translation anchors machine 5 at t=0.5's
  (0,1,0) and machine 9 on the descending leg at 0.2). GPU half —
  the skin quad uploaded ONCE (mesh_live_count 0 -> 1), one frame of
  TEN draws of the SAME mesh handle with the identity world push and
  ten placement-baked palettes: stats draw_calls == 10 / triangles
  == 20 / vertices == 60 (the per-frame draw budget is 32 per slot —
  ten fit), mesh_live_count STILL 1 (drawing allocates nothing) plus
  the honesty contrast (a second upload of the same data DOES count —
  2 slots — until destroyed), and per-instance pixel coverage (all
  ten quads rasterize at their ten screen positions); machine slot
  reuse + cleanup. Gates: 34/34 goose tests + 13/13 ctest +
  shader-drift check green.

#### M3-T7 · Animation events → gameplay hooks
- **Deps:** M3-T3, M0-T8 (event queue in scene) · **Covers:** R-ANIM-3
- **Work:** Marker events flow into scene event bus; example:
  footstep event → (placeholder) sound hook point in sample game.
- **Test:** Integration: playing a clip with markers produces exactly
  the expected event sequence on the bus (timestamps within one
  frame).
- **State (2026-12-17 — done):** the dep note named an in-scene event
  queue that did not exist yet (M0-T8 is the frame loop), so T7 landed
  the v1 bus core in scene.goose: a flat `Event` struct
  (kind/entity/tag/value — the payload slots are kind-specific), ONE
  FIFO queue (kind-tagged: per-kind FIFO is the subsequence property,
  draining one kind never touches the others), `event_emit` (unknown
  kind → ERR_BAD_ARG), `event_count`, `event_drain` /
  `event_drain_kind`, `event_clear`, and `scene::clear()` resets the
  bus with the world. Transient — never serialized. anim stays pure
  (no scene import): routing is game code (`playback_drain_events` →
  `event_emit` with the entity id — the pattern pinned in the bus docs
  and the test). M5-T7 completes the typed kind set
  (entity/physics/action/asset events) + pooling. Example:
  examples/01_scene polls the bus each frame and dispatches
  EV_ANIM_MARKER → `footstep_hook` — the placeholder sound hook
  (audio is out of v1's scope; the demo is static so the hook never
  fires there — the wiring is the example, the marker flow is the
  test's proof; the animated showcase is M3-T8's 03_anim). Test
  `test/unit/175_anim_events` (pure CPU): bus basics (emit/drain
  order, unknown-kind rejection, ENTITY_NONE attribution, drain_kind,
  clear semantics) + the spec's integration in BOTH shapes —
  skin.glb's Walk with markers heel@0.27/toe@0.71 (off the 1/60 frame
  grid on purpose, so no crossing lands on a frame boundary), raw
  playback and machine-state playback, 90 frames each: the EXACT
  sequence (heel → toe, nothing extra) with every event within one
  frame, asserted against the engine's own playhead readback
  (t_prev < m <= t_cur — the markers' (a, b] convention; no
  re-derived clock). 01_scene's golden re-verified (the render is
  unchanged). Gates: 35/35 goose tests + 13/13 ctest + shader-drift
  check green.

#### M3-T8 · M3 demo: `examples/03_anim`
- **Deps:** M3-T1..T7 · **Covers:** milestone exit
- **Work:** Animated character (idle/walk clips + state machine
  driven by movement speed), walking in place or around a loop.
- **Test:** Golden frames at t=0/mid/late animation; state machine
  trace logged and asserted in CI run; validation clean.
- **State (2026-12-17 — done):** `examples/03_anim` (game.goose +
  config.json) is the M3 milestone-exit demo. **Fixture:** the new
  `char.glb` (gen_anim_fixtures.py) — skin.glb's rig + quad + Walk
  channels VERBATIM + an "Idle" clip (node 2 Spine translation LINEAR,
  5 keys [0,0.5,1.0,1.5,2.0], values [0,0.12,0,0.12,0] — a 1 Hz breath,
  exactly zero at t=0 and every whole second). A new fixture rather
  than touching skin.glb/anim.glb (both are byte-identical ground
  truths T2 pinned); Walk stays clip index 0, Idle index 1. **The
  character walks in place** (the spec's allowed shape): the speed
  signal is scripted by frame count and the machine advances at a FIXED
  1/60 step — the render loop's real dt drives nothing but the
  informational fps — so every frame's pose is a pure function of its
  frame number and the run is byte-deterministic (verified: identical
  goldens across runs). Timeline: idle 0..59 → **idle→walk at 60**
  (COND_SPEED ≥ 0.5) → walk 60..179 → **walk→idle at 180** (COND_SLOW <
  0.25) — the hysteresis pair — with blend 0.0 (immediate switch; both
  clips hold the bind pose at t=0 and the cuts land on zeros: Idle@1.0 →
  Walk@0, Walk@2.0 → Idle@0, so both are invisible; a crossfade would
  suppress the markers anyway). **Markers:** "step" at **0.24/1.24** —
  not the quarter/half boundaries: the f32 playhead accumulates dt with
  rounding (75 steps land a hair BELOW 1.25), so a boundary-exact marker
  fired a frame late in bring-up (footstep #2 at 136, not 135); 0.01 of
  margin (>> the ~1e-7 drift) keeps the crossings at the hand-computed
  75/135 exactly. The markers ride M3-T7's wiring (playback drain →
  `scene::event_emit(EV_ANIM_MARKER, entity, ...)` → the bus →
  `footstep_hook`, the placeholder sound point). **Render:** 150's
  framing — `mesh_pipeline_skin`, the palette in draw_mesh's `lights`
  slot (binding 14, 1024 floats), identity world push, the 48-float
  frame block's fixed light (NoL = 1 on the quad's face), white albedo
  on black; the engine's pinned NDC puts the world +Y shear toward the
  frame BOTTOM (the 02_lit orientation note). **Goldens:** t0 = frame 0
  (bind), mid = frame 90 (Walk@0.5 — the bounce peak), late = frame 210
  (Idle@0.5 — the breath peak; NOT 240 — idle@1.0 is a zero crossing of
  the key layout, which bring-up caught as a 239-pixel diff instead of
  the breath shear). **CI:** run headless (windowless branch, FRAME_CAP
  270) → `tools/verify_anim_golden.py` (3 valid P6 1280x720; the quad's
  grey count in [50000, 300000] — measured 141615/159236/143636; four
  pure-black corner blocks; pairwise diffs ≥ 3000/3000/400 — measured
  17621/15600/2021, ≥ 4x headroom; the trace EXACTLY four lines: state
  cuts at 60/180, footsteps at 75/135) → `--validation` re-run (02_lit's
  verr0-delta gate) → three goldens uploaded (`anim-golden` artifact).
  Suite 35/35 goose + 13/13 ctest green, shader drift `--check` clean.
  **M3 (T1..T8) complete.**

---

## M4 — Make it solid (Jolt physics)

#### M4-T1 · Jolt build integration
- **Deps:** M0-T1 · **Covers:** R-PHY-1 (build side)
- **Work:** Add Jolt Physics (pinned tag) via submodule/FetchContent to
  CMake; static lib; compile under ASan preset; version-check macro.
- **Test:** CI builds Jolt in dev/ci/asan presets; `eng_jolt_version()`
  returns expected major.

#### M4-T2 · Jolt C shim spike (custom shim; JoltC dropped)
- **Deps:** M4-T1 · **Covers:** R-PHY-1, risk §18.1
- **Work:** Port Jolt HelloWorld through a custom `eng_jolt_*` shim on
  T1's raw-Jolt foundation; ADR decision. **Decision 2026-12-18:**
  JoltC dropped — no tags/releases (pin by SHA only), API still
  churning (breaking change Nov 2026 removed `JPH_Init`/`JPH_Shutdown`),
  sponsor-gated features; its CMake strategy (FetchContent
  `SOURCE_SUBDIR Build`) is what M4-T1 adopted. Shim surface = the
  needed list: bodies, shapes, character controller, casts,
  constraints, filters, contact notifications.
- **Test:** Spike binary simulates HelloWorld scenario via the shim;
  ADR committed with the surface table.

#### M4-T3 · Shim core: system, world, bodies, shapes
- **Deps:** M4-T2 · **Covers:** R-PHY-3, R-PHY-8
- **Work:** `eng_jolt_*`: init (system+memory+job config), world
  create/step/update, body create (static/kinematic/dynamic) with
  mass/inertia, shapes (box/capsule/sphere/convex/trimesh),
  friction/restitution, collision layers/masks + filters, opaque
  handles, user-data (entity id) round-trip.
- **Test:** ctest: gravity drop height after N steps within tolerance
  of analytic; trimesh vs box resting contact stable (no jitter over
  300 steps); **determinism: identical scenario twice → identical
  state hash**; ASan/UBSan clean.

#### M4-T4 · `physics` Goose wrapper & ECS sync
- **Deps:** M4-T3, M1-T11 · **Covers:** R-PHY-4 (basic), R-PHY-7
- **Work:** `physics::World` handle; `RigidBody` component ↔ Jolt body
  lifecycle (create/modify/destroy on component add/remove); per-step
  sync body→Transform (dynamic/kinematic) and Transform→body (edits/
  teleports); world_reset.
- **Test:** Goose integration: falling sphere's Transform.y decreases
  monotonically then rests; teleport moves body; reset clears all
  bodies (counter == 0); component removal destroys body (handle
  invalidation detected).

#### M4-T5 · Fixed-step integration & interpolation
- **Deps:** M4-T4, M0-T8 · **Covers:** R-PHY-2
- **Work:** Wire accumulator → `physics::step` at 60 Hz; render
  transform interpolation (lerp/slerp between prev/current physics
  poses); step-order determinism; slow-motion interaction (time scale
  scales game dt, physics steps scale accordingly).
- **Test:** Variable-dt render loop (simulated) → interpolated render
  positions continuous (no >1-step jumps); 600-step seeded scenario
  hash-equal across two runs (CI determinism gate).

#### M4-T6 · Character controller
- **Deps:** M4-T4 · **Covers:** R-PHY-5, R-CAM-2 (physics mode)
- **Work:** Jolt character body wrapper: capsule dims, slope limit,
  step offset, auto-step; FP camera (M1-T8) switches to physics-backed
  movement; gravity/jump/fly toggles; collision fallback (kinematic
  AABB sweep) kept for physics-less runs.
- **Test:** Sim: walk up a 30° slope (allowed) and a 45° slope
  (blocked); auto-step over a 20 cm ledge; jump arc apex matches
  ballistic estimate ±tolerance; no wall penetration under sprint
  (position probe).

#### M4-T7 · Ray & shape casts
- **Deps:** M4-T4 · **Covers:** R-PHY-6
- **Work:** Raycast/shapecast wrappers returning {hit, distance,
  normal, entity id (via user-data), fraction}; close-overlap query;
  editor/interaction query API surface.
- **Test:** Unit: casts against fixture scene hit expected entities
  (inside/outside/miss cases); hit normal matches surface; entity id
  maps back through the arena.

#### M4-T8 · Constraints & joints
- **Deps:** M4-T4 · **Covers:** R-PHY-4
- **Work:** Point-to-point + hinge (v1 minimum per R-PHY-4); create/
  destroy lifecycle tied to entities; constraint break forces
  (optional flag).
- **Test:** Constrained bodies remain attached under gravity +
  impulse (distance probe < tolerance over 300 steps); hinge rotates
  about expected axis.

#### M4-T9 · Physics debug draw
- **Deps:** M4-T4, M2-T6 (debug line pass) · **Covers:** R-EDIT-9
- **Work:** Body shape wireframes, contact points, constraint anchors
  rendered via debug_lines pass; enable/disable cvar.
- **Test:** Toggle on → draw-call/vertex counters increase; fixture
  scene golden with debug draw (CI).

#### M4-T10 · M4 demo: `examples/04_physics`
- **Deps:** M4-T1..T9 · **Covers:** milestone exit
- **Work:** Crate stack (dynamic), pushable box, hinged plank, FP
  character walking the scene; reset key.
- **Test:** CI headless: run 600 fixed steps from seed → state hash
  matches golden (determinism gate); manual checklist (stack stable,
  character can't clip crates).

---

## M5 — Make it a game (ECS polish, scenes, actions, sample game)

#### M5-T1 · Entity & hierarchy polish
- **Deps:** M1-T11 · **Covers:** R-ENT-1/3/7
- **Work:** Reparent API with world-preserving option; delete safety
  (generation bump, component teardown, physics proxy removal, event
  emission); entity names component; bulk operations.
- **Test:** Unit: reparent preserves world pose (matrix tolerance);
  deleted entity handle reuse detected (stale access errors); delete
  cascade removes components + bodies (counters).

#### M5-T2 · Game component pattern & generic-store spike
- **Deps:** M5-T1 · **Covers:** R-ENT-2/5, DESIGN §10.3, open item #6
- **Work:** Document side-table pattern; spike per-type generic stores
  (`scene::store<T>`) — does monomorphized per-instantiation state work
  soundly in Goose? ADR: upgrade or keep side tables.
- **Test:** Spike compiles + passes a two-type store test or documents
  the failure mode; ADR committed; helper docs + example updated.

#### M5-T3 · Scene serialization v1
- **Deps:** M5-T1 · **Covers:** R-ENT-4/6
- **Work:** Versioned binary format (header, asset path+hash table,
  entity records, hierarchy, Environment); prefab instantiate with
  overrides; loader diagnostics (unknown version/component → typed
  errors, not crashes).
- **Test:** Round-trip golden hash on fixture scene; prefab with
  overrides differs only in specified fields; corrupt/truncated files →
  clean errors (fuzz fixtures).

#### M5-T4 · Action system core
- **Deps:** M0-T5 · **Covers:** R-INP-1/2/7
- **Work:** Action definitions (name, axis?, contexts); raw→action
  mapping; per-frame snapshot: pressed/released/held states + axis
  values; `input::when_pressed/when_held` block helpers; single
  snapshot per frame (deterministic systems).
- **Test:** Unit: synthetic input sequences → exact action-state
  traces (tap, hold, double-tap-in-frame, axis ramp); snapshot
  consistency across two systems reading same frame.

#### M5-T5 · Rebinding & persistence
- **Deps:** M5-T4 · **Covers:** R-INP-3
- **Work:** Bind/unbind API; conflict detection; save/load
  `bindings.json` (versioned); reset-to-defaults; capture-next-input
  flow (for editor panel).
- **Test:** Unit: rebind → action fires on new key only; conflict
  rejected with message; persistence round-trip; reset restores
  defaults.

#### M5-T6 · Input contexts
- **Deps:** M5-T4 · **Covers:** R-INP-4
- **Work:** Named context stacks (base `game`; push `editor`,
  `vehicle`); top-most-active binding resolution; raw input always
  visible to editor UI.
- **Test:** Unit: same physical key → different action outcomes per
  active context; stack push/pop ordering; context switch mid-frame
  is atomic (snapshot semantics).

#### M5-T7 · Event bus completion
- **Deps:** M5-T1, M3-T7 · **Covers:** R-LOOP-3
- **Work:** Typed flat events (entity spawned/destroyed, animation
  event, physics contact, action fired, asset loaded/failed);
  per-kind FIFO queues; drain helper; pooling (no steady-state alloc).
- **Test:** Unit: emit→drain ordering per kind; interleaved kinds
  independent; spawn/destroy events fire exactly once; allocation
  counter flat over 10k events.

#### M5-T8 · Time services completion
- **Deps:** M0-T8 · **Covers:** R-LOOP-2
- **Work:** Scaled vs unscaled time; pause semantics (game time stops,
  editor/render continues); time-scale API used by play-mode slow-mo
  hook; frame counter wrap behavior documented.
- **Test:** Unit: pause/scale matrix of dt outcomes; integration:
  paused engine still renders (frame count advances, scene static).

#### M5-T9 · `engine::run` finalization & game API freeze candidate
- **Deps:** M5-T4..T8 · **Covers:** R-EXT-1/2/9 (API shape), R-LOOP-1
- **Work:** Finalize block-callback contract (frame dt, fixed-step
  hook shape if needed), subsystem init order, shutdown sequence,
  error propagation to game code; write `examples/05_game` skeleton
  against the frozen shape.
- **Test:** Skeleton game runs headless 600 frames assert-free; API
  review checklist signed (no stored function values, flat data only).

#### M5-T10 · Reload workflow spike (R-EXT-4)
- **Deps:** M5-T9 · **Covers:** R-EXT-4, risk §18.2
- **Work:** Investigate rebuilding a game package and hot-swapping the
  world without engine restart (Goose tooling limits: whole-program
  compile → likely full rebuild + process restart or world-rebuild in
  place); ADR with honest limits + recommended workflow.
- **Test:** ADR committed; if feasible: demo program reloads game code
  and continues; if not: documented fallback (fast rebuild script)
  measured (< X s iteration target).

#### M5-T11 · Sample game: `examples/05_game`
- **Deps:** M5-T1..T9, M3-T8, M4-T6 · **Covers:** R-EXT (end-to-end),
  milestone exit
- **Work:** Small playable level: FP character (physics), collectible
  pickups (game components + events), a hinge-seesaw puzzle prop,
  action-driven flashlight toggle, win state; uses saved scene +
  bindings files.
- **Test:** CI headless smoke: 600 frames, zero asserts, deterministic
  seed scenario hash; manual playtest checklist (collect all pickups,
  trigger win) signed off.

---

## M6 — Make it editable (ImGui editor)

#### M6-T1 · ImGui integration spike & viewport boot
- **Deps:** M5-T9 · **Covers:** R-EDIT-1 (min), risk §18.3
- **Work:** Decision: cimgui vs hand-rolled shim (ADR); vendor ImGui
  docking + Vulkan/GLFW backends; `eng_imgui_*` context/frame/input/
  draw-data; render ImGui pass through engine frame graph into the
  window; one dockable window on screen.
- **Test:** Headless (offscreen surface or Xvfb): readback shows ImGui
  pixels (non-background in window region); validation clean; ADR
  committed.

#### M6-T2 · Editor shell & layout persistence
- **Deps:** M6-T1 · **Covers:** R-EDIT-1/13
- **Work:** Docking layout (viewport center, hierarchy/inspector/
  browser right, console bottom, menu bar); save/restore layout per
  user config dir; editor mode entry via config `editor: true` /
  `--editor`.
- **Test:** Layout file round-trip (positions/docking state equality);
  fresh start with no layout → sane defaults.

#### M6-T3 · 3D viewport & editor camera
- **Deps:** M6-T2, M1-T8 · **Covers:** R-EDIT-2 (render/nav), R-CAM-4
- **Work:** Scene renders to HDR target → displayed as ImGui image;
  free-fly editor camera (WASD+mouse in viewport focus); grid with
  size/spacing config; "view via scene camera" toggle (multi-camera).
- **Test:** Viewport readback non-empty and matches scene render
  golden; navigation input changes view matrix (unit); camera toggle
  switches projection source.

#### M6-T4 · Selection, gizmos & picking
- **Deps:** M6-T3, M5-T1 · **Covers:** R-EDIT-2
- **Work:** Click-pick via ray vs entity bounds (M4-T7 casts for
  physics bodies); transform gizmo (translate/rotate/scale, snap
  increments, axis planes); selection outline pass; hover highlight.
- **Test:** Unit: pick ray through known screen point → expected
  entity; gizmo drag updates Transform (values match mouse delta
  math); snap quantizes; outline visible in golden.

#### M6-T5 · Hierarchy panel
- **Deps:** M6-T4 · **Covers:** R-EDIT-3
- **Work:** Tree view (names, icons), create/delete/rename, drag to
  reparent (world-preserving per M5-T1), search/filter, visibility/
  lock toggles wired to components.
- **Test:** Automated where possible: panel API calls mutate scene
  correctly (create→tree contains, reparent→parent changed); manual
  drag checklist.

#### M6-T6 · Inspector panel
- **Deps:** M6-T5 · **Covers:** R-EDIT-4
- **Work:** Typed widgets per component field (numbers drag+clamp,
  vectors, quats, colors, enums, bools, asset pickers for
  mesh/texture/animation/material, inline Name); live apply to scene;
  multi-select shared-component display.
- **Test:** Unit: widget value change → component field equals;
  clamp behavior at bounds; asset picker selection updates handle;
  multi-select renders shared values.

#### M6-T7 · Asset browser & re-import
- **Deps:** M6-T4, M1-T4 · **Covers:** R-EDIT-5, R-ASSET-6
- **Work:** Project asset tree, mesh turntable preview (offscreen
  render), texture thumbnails, drag-to-assign into inspector slots,
  dependency view (scenes/materials using asset), mtime-poll re-import
  with hash compare.
- **Test:** Modify fixture `.glb` on disk → asset hash updates and
  scene mesh changes without restart (integration test with temp
  dir); dependency list correct for fixture graph.

#### M6-T8 · Material editor (reflection-driven)
- **Deps:** M6-T6, M0-T9 (reflection tables) · **Covers:** R-EDIT-7,
  R-ASSET-7
- **Work:** Param UI generated from reflection metadata (scalars,
  vectors, colors, texture slots); live preview sphere/plane; `.mat`
  save/load; permutation/variant selector.
- **Test:** Edit albedo color → preview pixels change in expected
  direction (readback); `.mat` round-trip equality; unknown param in
  file → warning, not crash.

#### M6-T9 · Play modes
- **Deps:** M6-T5, M5-T9 · **Covers:** R-EDIT-6
- **Work:** Play (run game block against current scene), Pause, Stop
  (restore pre-play snapshot: scene, physics via reset+reload, time);
  play-mode edit policy (discard/commit prompt).
- **Test:** Integration: mutate transforms during play → Stop
  restores pre-play state hash exactly; pause freezes game time but
  render continues (frame counter advances).

#### M6-T10 · Physics debug panel
- **Deps:** M6-T9, M4-T9 · **Covers:** R-EDIT-9/10 (partial)
- **Work:** Toggle debug draw (shapes/contacts/constraints), physics
  step rate display, per-body inspector shortcut.
- **Test:** Toggle changes draw counters; golden with debug on.

#### M6-T11 · Profiler & stats overlay
- **Deps:** M2-T6, M6-T2 · **Covers:** R-EDIT-10
- **Work:** CPU timers per engine system (scene/render/physics/anim/
  input), GPU timestamp queries, draw/triangle counters, history
  graphs; overlay window + `--stats` CLI.
- **Test:** Counters match known fixture values (draw calls); overlay
  renders graphs (pixel probe); timer overhead < 1% (measure with/
  without).

#### M6-T12 · Console & log panel
- **Deps:** M6-T2, M0-T10 · **Covers:** R-EDIT-11
- **Work:** In-editor log view: levels, category filter, search,
  source locations (file:line where available), clear/copy; assertion
  capture (break into editor on assert in debug builds).
- **Test:** Emit test logs → visible with correct levels/filters;
  assert in debug build captured and displayed (integration).

#### M6-T13 · Keybinding panel
- **Deps:** M6-T5, M5-T5/T6 · **Covers:** R-EDIT-12
- **Work:** Binding list per context, capture-next-input UX, conflict
  highlighting, reset-to-defaults, save (same persistence as M5-T5).
- **Test:** Rebind via panel API → persisted file updated; conflict
  case flagged; manual capture checklist.

#### M6-T14 · Slang hot-reload spike (editor runtime)
- **Deps:** M6-T8 · **Covers:** R-EDIT-7 (live shaders), risk §18.9
- **Work:** `eng_slang_*` shim over Slang runtime (editor-only link);
  watch `shaders/passes/*.slang` mtime → recompile → pipeline swap;
  ADR: ship hot-reload or build-time-only + restart fallback.
- **Test:** If shipped: edit shader constant → preview pixels change
  without restart (integration); size budget check on editor binary;
  ADR either way.

#### M6-T15 · Animation preview panel
- **Deps:** M6-T9, M3-T3 · **Covers:** R-EDIT-8
- **Work:** Select animated entity → preview clip in viewport (or
  mini-viewport), scrub timeline, speed/loop controls, state-machine
  list view (graph editor = v1.1 per R-EDIT-8).
- **Test:** Scrub to t → pose matches `anim::pose` reference (unit on
  shared evaluation); controls affect playback state.

#### M6-T16 · Editor-out-of-game verification
- **Deps:** M6-T1..T15 · **Covers:** R-EDIT-14, DESIGN §15.5
- **Work:** Verify shipping-game build (no `import editor`) drops ImGui
  + (if shipped) Slang runtime objects: gc-sections/static-lib
  behavior, `nm` audit, size diff vs editor build; document the
  fallback (second package/repo) if it fails.
- **Test:** Game binary contains zero `eng_imgui_*`/`eng_slang_*`
  symbols (`nm | grep`); size delta recorded; ADR/note committed.

---

## M7 — Make it yours (docs, perf, CI, release)

#### M7-T1 · API documentation pass
- **Deps:** M5-T9, M6-T16 · **Covers:** R-EXT-6, R-NF-7
- **Work:** Doc comment + runnable example for every public function
  across all modules (stdlib style); `docs/api/` rendered index;
  architecture doc per subsystem (reuse DESIGN sections).
- **Test:** Doc-lint script: every public fn has a comment + example;
  examples compile (`goose check` over extracted snippets).

#### M7-T2 · Performance pass (R-NF-1)
- **Deps:** M6-T16 · **Covers:** R-NF-1/2
- **Work:** Reference-scene benchmark harness (fixed scene, fixed
  frame count, headless + windowed); profile with M6-T11 tools;
  optimize hot spots (culling, palette uploads, staging stalls);
  record results on reference GPU.
- **Test:** 60 FPS @1080p on reference hardware for the R-NF-1 scene
  (≤200 skinned chars, ≤2M tris, 8 shadow casters) — or documented
  gap with root cause; peak VRAM ≤ 2 GB measured.

#### M7-T3 · CI hardening
- **Deps:** M0-T3 · **Covers:** R-NF-3/5/8
- **Work:** ASan+UBSan job (native shims), validation-layers-clean
  gate, golden-image suite, determinism hash gate, Windows build job
  (best-effort per R-NF-5), cache for `~/.goose` + CMake deps.
- **Test:** All gates run on PRs; injected-regression branch proves
  each gate fails when it should (meta-test).

#### M7-T4 · Packaging & release
- **Deps:** M7-T1..T3 · **Covers:** R-NF-6
- **Work:** Version tag scheme; release script producing engine
  package archive + sample game; tag `v0.1`; install instructions
  (path import + git import verified from a clean machine).
- **Test:** Fresh-clone build follows README exactly (scripted where
  possible); `goose build examples/05_game` works from clean cache.

#### M7-T5 · Tutorial: "build your first game"
- **Deps:** M7-T4 · **Covers:** R-NF-7
- **Work:** Step-by-step guide using `05_game` as the companion:
  import engine, scene setup, systems, actions, packaging; companion
  branch per step.
- **Test:** Guide executed end-to-end (by a fresh reviewer or scripted
  checklist); each step's branch builds.

#### M7-T6 · Windows/macOS best-effort pass
- **Deps:** M7-T3 · **Covers:** R-NF-5
- **Work:** Build + run on Windows (VS 2022, Vulkan SDK) and macOS
  (MoltenVK acceptable); fix portability breaks; document gaps.
- **Test:** CI Windows job green; macOS manual run log committed
  (or documented blocker).

#### M7-T7 · v0.1 release checklist & retrospective
- **Deps:** all · **Covers:** milestone exit
- **Work:** Verify every R-* requirement is met, deferred, or
  explicitly descoped in REQUIREMENTS (update statuses); open items
  from DESIGN §19 all closed or carried with owners; tag + release
  notes.
- **Test:** Requirements traceability matrix (R-ID → test/demo/ADR)
  committed; release tagged.

---

## M8 — v0.2 direction (recorded 2026-12-27 at the v0.1 release — T1 DONE 2026-12-28 · T2 DONE 2026-12-29 · T3 DONE 2026-12-29 · T4 DONE 2026-12-29 · T5 DONE 2026-12-29 · T6 DONE 2026-12-29)

Recorded by the maintainer after M7-T7 as the next steps. T1 landed
2026-12-28 (ADR-13: deterministic sim math), T2 on 2026-12-29 (ADR-14:
spatial audio backend), and T3 on 2026-12-29 (R-DEMO family, §12B);
T4–T6 (contract closure, gap implementation, acceptance matrix) were
added 2026-12-29. The order within the milestone is intent, not
dependency — the requirements-definition tasks can interleave.

#### M8-T1 · Determinism-vs-golden redesign
- **Current contract (2026-12-29):** the original exact-pose hash
  proposal below is historical. ADR-13 pins math, not Jolt poses;
  04_physics hashes coarse box/plank movement and checks tolerant
  physics bounds, while 05_game hashes discrete gameplay outcomes.
- **Deps:** — · **Covers:** R-PHY-10, R-NF-4
- **Work:** Root cause proven twice now: host libm `sin`/`cos` (the
  camera.goose direction vectors) resolve through IFUNC dispatch that
  varies by CPU — four hosts, four deterministic-per-host hashes (M7-T6
  record), the M4 golden gate flipped green→red→green on functionally
  identical code (runs 51254673957 / 51943760756 / 52025276863), and
  on 2026-12-27 the same `5204eb` draw turned red twice more: the
  weekly meta-test's determinism-04 baseline (run 52062677289 — the
  injection's teeth are intact; the baseline is dirty) and the M4 gate
  on the tag-move run 52093296926 (docs-only diff). Decide the design
  in an ADR:
  (a) deterministic sim-path math — pin the hashed/rendered-path math
  so the hash is host-independent — or (b) split the contract:
  same-host determinism (CI-testable) vs cross-platform golden
  identity (pinned reference env, or per-host-class goldens).
  Implement the chosen option, re-pin the goldens, and update the
  meta-test baseline accordingly.
- **Test:** M4 gate + meta-test determinism-04 stable across runner
  draws (meta-test fast tier 9/9 on a fresh dispatch); goldens re-
  verified on all demo gates; ADR accepted.
- **State (2026-12-28 — done):** ADR-13 accepted (option (a): pin the
  sim-path transcendentals; pure-Goose math, hash quantization, and
  contract-splitting rejected). `eng_detmath` shim (sin/cos/atan2 f64 —
  3-term Cody-Waite reduction + Taylor kernels, `-ffp-contract=off`,
  zero libm references) + the `detmath.goose` module; camera.goose's
  direction/view sin/cos and 05_game's five atan2 sites switched.
  ctest test_core: ULP sweeps (≤ 3 ULP to 1e7), the 21-case C99 table
  bit-exact, the pinned sin(PI_double) bits (the lottery's root-cause
  value), NaN/inf contract, determinism self-check. Goldens: **no
  re-pin needed** — the pin reproduces the reference host's bits on
  every angle these scenes produce (`c16efdaf` / `7386618` verified
  locally); a variant-B runner now hashes `c16efdaf` instead of
  `5204eb`. The meta-test baseline reads golden_hash.txt dynamically —
  unchanged. Suite 76/76. Cross-arch (Windows/macOS) hash identity:
  expected identical, recorded at the next manual sign-off (ADR-13).

#### M8-T2 · Define requirements: spatial audio
- **Deps:** — · **Covers:** creates the R-AUD-* family; amends
  REQUIREMENTS §1 (audio leaves the v1 non-goals with a defined v0.2
  surface)
- **Work:** Audio is a v1 non-goal (REQUIREMENTS §1) with an "API must
  leave room for it" clause — this task defines what that room is.
  Evaluate ValveSoftware/steam-audio
  (https://github.com/ValveSoftware/steam-audio) as the backend
  candidate — chosen for its cross-platform support and simple API;
  verify those claims (license, platform matrix, API surface,
  integration cost into the shim model) against at least one
  alternative (e.g. OpenAL Soft + a hand-rolled HRTF path; middleware
  like FMOD/Wwise out of scope). Draft the R-AUD-* requirements:
  listener/source model, HRTF/binaural rendering, occlusion/
  obstruction, propagation geometry, the Goose API shape, performance
  budget, platform support. Take the backend ADR — a decision, not a
  maybe.
- **Test:** Requirements proposal + backend comparison committed; ADR
  accepted (or the deferral documented with the reason).
- **State (2026-12-29 — done):** steam-audio claims verified against
  upstream (ADR-14): Apache-2.0 confirmed; platform matrix confirmed
  (Windows/Linux 32+64, macOS x64+arm64 since 4.1.4, Android, iOS —
  Linux ARM64 not listed, moot for R-NF-5); v4.8.1 (2026-02-11)
  pinned; the bake surface exists in the core C API (`iplPathBaker*`,
  probe batches) — no plugin dependence. Caveats recorded with teeth:
  #581 (ARM64 bilinear HRTF phase wrap broken on NEON; open since
  2026-10, one-line fix offered, unmerged — workaround: nearest +
  spatialBlend 1, required at macOS sign-off); uneven upstream
  attention (#426 build issue closed next-day by a Valve dev, #581
  sat ~3 months); 181 MB prebuilt fetch (CI-cacheable, fetched not
  built — R-NF-6 compatible). Alternative compared per the task:
  OpenAL Soft 1.25.x (active; LGPL 2.0+ code, SADIE-II D1 HRTF
  dataset Apache-2.0, MinPHR03 custom sets; HRTF + EFX reverb +
  B-Format/UHJ output; null/wave backends for headless CI) —
  healthier dependency, but no ray-traced occlusion, no early
  reflections, no bake, no ambisonics decode: 5 of 14 drafted
  requirements rewritten and the M8-T3 Sponza pairing loses its
  headline. Decision: keep Steam Audio 4.8.1 as the spatialization
  backend + miniaudio (public domain/MIT-0, single file, WAV/FLAC/MP3
  built in) as the engine-owned device/decode layer; OpenAL Soft =
  recorded fallback stack with re-evaluation triggers. REQUIREMENTS
  amended: §2 row, §12A intro, R-AUDIO-7 scope (engine-built bake
  orchestration; M9's riskiest task with a recorded slip path),
  R-AUDIO-14 (documented record → ADR-14), new R-AUDIO-15
  (determinism boundary — audio off the hash path, ADR-13's lesson)
  and R-AUDIO-16 (≤ 2 ms/frame @ 32 sources, overrun policy,
  headless null-device testability); §18.10 left as the historical
  record per the §18.9/ADR-10 precedent. The task-text's §1 amendment
  ("audio leaves the v1 non-goals") was already applied by the
  maintainer's commit (dca9e33): §1's vision now lists spatial audio
  and the v1 non-goals no longer exclude it — no further §1 change
  from this task. Docs-only change: no suite/ctest impact; markdown
  table integrity checked on the §2 edit.

#### M8-T3 · Define requirements: walkable Sponza PBR scene
- **Deps:** — · **Covers:** new demo/scene requirements (the
  `examples/06_sponza` family); pairs with M8-T2 — first-person
  walking is the natural spatial-audio testbed
- **Work:** Define the requirements for a walkable demo scene showing
  off PBR with the Sponza glTF: asset sourcing + licensing (Crytek
  Sponza — verify the glTF variant's license and redistribution
  terms, and record them), scale/units, lighting + IBL setup, walk
  controls (the fp camera exists — R-CAM-1/2), performance target
  (R-NF-1 class), determinism/golden strategy (M8-T1's lesson applies
  directly), and the editor round-trip (scene save/load, R-ENT-4).
- **Test:** Requirements proposal committed with the asset license
  verified and recorded; scope approved or adjusted.
- **State (2026-12-29 — done):** Asset licensing verified against
  primary sources and recorded as new REQUIREMENTS §12B (Walkable
  Sponza Demo) with R-DEMO-1..9. Finding: "Sponza" is three models
  with different licensing situations — the 2002 Dabrovic original
  (never licensed; McGuire labels it CC BY-NC as his own reading), the
  2010 Meinl/Crytek rebuild (2010 "donated to the public" text vs
  Crytek's current CRYENGINE-EULA listing; third-party labels conflict),
  and the 2016 Crytek-marketplace glTF (Khronos copy labeled CRYENGINE
  Limited License; redistribution contested — Khronos issue #172, open
  since 2025-03; EULA §2.1.4 grants object-code game distribution, not
  asset-data redistribution; the Arntzen/ludicon derivatives inherit
  the lineage and ludicon ships no license file). All Crytek-lineage
  variants rejected for bundling. **Selected: Intel's 2022 Sponza**
  (commissioned from Meinl) — the only variant with a clear owner
  license (Intel's library: "Downloads are available under the Creative
  Commons Attribution license"; the package ships CC BY 4.0 text plus a
  personal/educational extra line, reading unconfirmed → §18.11), and
  the licensor ships glTF directly (3.71 GB package; base 3.75M tris).
  R-DEMO family: provenance/attribution record (CC BY 4.0 §3 +
  modification notes; downstream commercial bundling not licensed),
  build-time sha256-pinned fetch of a reduced subset re-hosted as a
  repo release asset (package never committed/CI-fetched; on-demand →
  R-NF-6 safe; PNG/JPEG ≤ 2048² per R-ASSET-2; Intel's tangent
  double-rotation + zero-intensity-light faults recorded), meters/Y-up
  scale contract, lighting/IBL + quality tiers, walk route on R-CAM-2 +
  Jolt character collision, R-NF-1-class budget with a recorded
  triangle count (base 3.75M > R-NF-1's 2M reference budget — the demo
  is not the reference scene), ADR-13-aligned determinism (checkpoint
  probes; pixel goldens only on the pinned CI driver), R-ENT-4 editor
  round trip, and the §12A audio-testbed pairing (R-DEMO-9). Closure
  edits: §17 M9 row → R-AUDIO-1..16 + R-DEMO; §18.11 added; §19
  references added; M9-T9 Covers extended (R-DEMO-1..9, R-AUDIO-1..16),
  M9-T7 Covers → R-AUDIO-1..15 and M9-T8 Covers += R-AUDIO-16 (closing
  coverage for the R-AUDIO-15/16 additions so M8-T6's traceability gate
  finds no uncovered R-IDs); Appendix A row added. Task-text
  staleness: `examples/06_sponza` → the demo is `examples/07_sponza`
  (06 is reserved for `06_audio`, M9-T7); the §1 non-goal amendment
  was already applied by the maintainer (dca9e33). Intel's full
  package not downloaded for this task (3.71 GB); subset authoring +
  sha256 pin is M9-T9 work, verified against Intel's live listing +
  pmndrs' 2026-12-11 measurements. Scope approved by the maintainer
  2026-12-29 (Intel variant + extra-line reading + re-host fetch
  strategy). Docs-only: no suite/ctest impact.

---

#### M8-T4 · Architecture, API & persistence contract closure
- **Deps:** M5-T3, M5-T9, M6-T16, M7-T1 · **Covers:**
  R-ARCH-1, R-ARCH-2, R-ARCH-3, R-ENT-5, R-ENT-6, R-ENT-7,
  R-EXT-2, R-EXT-3, R-EXT-5, R-ASSET-5, R-REN-12, R-INP-2,
  R-INP-7, R-CAM-3, R-CAM-5, R-EDIT-13, R-LOOP-5, R-LOOP-6
- **Work:** Audit the public package boundary and every subsystem import
  for the narrow-module rule; document the canonical game build and
  registered-system/component APIs; enforce flat values at engine/game
  and thread boundaries; complete prefab instantiation, safe entity
  deletion, action snapshots, camera mode/impulse hooks, layered
  configuration and CLI parsing; persist editor state per user
  directory. Add examples to any newly exposed API and record
  intentional v1 limitations in REQUIREMENTS.
- **Test:** A clean external example builds with `goose build` using only
  the public package; compile-time/API checks reject an internal-module
  import and a reference crossing a boundary; prefab and entity-delete
  tests verify generation safety and component cleanup; repeated input
  snapshots produce identical action values; config/CLI/editor-state
  round trips preserve all fields.
- **State (2026-12-29 — done):** Audit first: of the 18 covered R-IDs,
  all were already met except **R-CAM-5 (deferred — the real gap)** and
  R-CAM-3 (met\*, smooth-follow carried per its "third-person later"
  scope); prefab/deletion/snapshot/config/CLI/layout-persistence were
  delivered + tested in M5–M6 (195/196/198/199/50/213/50_editor). The
  one implementation gap closed: **R-CAM-5 shake/impulse hooks** —
  camera.goose ships the `ShakeState` envelope (`shake_new` /
  `shake_kick` / `shake_update` / `shake_offset` / `shake_angles`),
  API-only per the requirement (effects authored game-side, no camera
  mutation — offsets ride a render copy), detmath-pinned per ADR-13
  (oscillation on `detmath::sin`, geometric decay in plain arithmetic —
  detmath has no exp); `test/unit/217_camera_shake` pins envelope
  stacking, phase shape, decay, bit-identity and the render-copy
  pattern. **Boundary enforcement** (Goose has no compiler-level module
  visibility — ADR-01): new `tools/check_boundary.py`, static text
  analysis, three rejection rules — B1 internal-module imports from
  game code (`render_bindings`; `test/` exempt as the verification
  harness), B2 cross-module references to private/extern/`g_*` symbols
  (privacy imported from doc_lint — one definition), B3 flat extern
  signatures (C-3: `&` on flat types allowed — the sanctioned FFI
  out-param pattern; growable/static-capacity tails + `thread_fn`
  rejected). Audited but **not** enforced: import presence (qualified
  access resolves through the package import without a local dotted
  import — ADR-01 finding 2; `--stats` is the coupling record). Wired
  as a CI gate + three meta-test injection cases (one per rule, each
  PROVEN). **docs/arch/boundaries.md** records the public surface, the
  subsystem import graph (DAG; `editor` the one wide module by design),
  the two boundary rules, the enforcement chain, the canonical game
  build (path + git-tag), and the registered-system/component APIs
  (`engine::run` frame hook pull-model; built-in components +
  `Store<T>`/`each_with`, ADR-07). **Test hardening:** 50_logging_config
  round-trip extended to all 10 Config fields (stats + debug) + CLI
  `--stats`/`--debug`; 195 suite C adds component-cleanup-on-reuse
  (delete an entity carrying transform/name/light/rigidbody → reuse →
  `component_mask == 0`); 199 suite C adds whole-table action-snapshot
  identity. **R-EDIT-13 → met\***: layout (editor.ini) + bindings
  persist per user directory; open-scenes/selection/viewport-camera are
  app-owned runtime state — recorded as an intentional v1 limitation
  (REQUIREMENTS §18 item 12; requirement text untouched — the spec
  stays as written). Traceability: R-CAM-5 → met, R-EDIT-13 → met\*,
  counts 93 met / 5 met\* / 3 deferred / 3 descoped; R-ARCH-2 + R-EXT-5
  evidence += check_boundary. Docs: boundaries.md + index link +
  camera.md shake section; gen_api regenerated (803/803 doc_lint).
  Clean external example: the fresh-clone gate (verify_fresh_clone.py,
  anonymous clone of the v0.1 tag) + the examples build from the public
  package alone — B1 is the gate that keeps it that way.

#### M8-T5 · Runtime requirement gap implementation
- **Deps:** M8-T4, M7-T2 · **Covers:** R-PLAT-3, R-PHY-9,
  R-PHY-10, R-EXT-7, R-ASSET-8, R-REN-2, R-REN-8, R-REN-11,
  R-INP-6, R-SKY-2, R-SKY-3, R-SKY-4, R-ANIM-8
- **Work:** Add the remaining runtime contracts: future-safe
  multi-window/swapchain handles; resettable physics worlds with
  deterministic fixed-step ordering; async-capable asset API with
  synchronous v1 implementation and progress callbacks; explicit render
  graph pass/resource declarations, sky parameter controls and distance
  fog; allocator/pool ownership rules that avoid steady-state
  per-frame churn; standard gamepad mapping, deadzones, hot-plug events
  and vibration hooks. Provide the API-level camera/sky/animation
  extension points required for procedural sky and IK without claiming
  stretch or v1.1 behavior as shipped. Record R-EXT-7, R-SKY-3 and
  R-ANIM-8 as deferred v1.1 scope unless their documented stubs are
  sufficient for the release boundary.
- **Test:** Two windows can be created and destroyed through the public
  handle API even if v1 renders only the primary window; reset-and-replay
  produces identical physics hashes for 600 steps; async-shaped asset
  calls report monotonic progress and equivalent synchronous results;
  render-graph validation catches undeclared resource hazards; allocator
  counters show no frame-loop growth; scripted gamepad connect/input/
  disconnect and deadzone cases match golden snapshots; sky/fog and
  render-target tests cover parameter changes. Deferred requirements have
  an owner, rationale, and follow-up task in REQUIREMENTS.
- **State (2026-12-29 — done):** Audit first — the 13 covered R-IDs
  split: already delivered (verified + tested here): R-PHY-9/10
  world_reset, R-SKY-2 rotation + intensity, R-SKY-4 distance fog,
  R-REN-8 (pointer), R-ASSET-8 async uploads, R-REN-11 allocator
  selection, R-PLAT-3 handle API; real gaps implemented: R-SKY-2 blur,
  R-ASSET-8 progress, R-INP-6 gamepad, R-REN-2 declared graph;
  recorded deferrals: R-EXT-7, R-SKY-3, R-ANIM-8 (REQUIREMENTS
  §18.14–16 — each with owner, rationale and extension point).
  **R-INP-6 gamepad (the big gap):** backend-agnostic C device table
  (eng_window.c — 4 slots, GLFW standard-mapping layout: 6 axes LX LY
  LT RX RY RT, 15 buttons A..dpad-right) + hot-plug ring (drop-newest,
  the window-ring rule); the GLFW backend drives it from
  glfwSetJoystickCallback + a per-pump glfwGetGamepadState poll, the
  stub backend changes only through inject hooks (the
  eng_window_inject_resize precedent). Goose layer:
  EV_GAMEPAD_CONNECT/DISCONNECT kinds, Event.GamepadConnected/
  Disconnected variants, engine::pump folds the global ring into the
  window snapshot (before the quiet-frame early return); input.goose
  ships the domain API — GP_AXIS_*/GP_BTN_* constants, gamepad_state,
  gamepad_stick (radial deadzone, magnitude rescaled [dz,1]→[0,1], dz
  clamped [0, 0.99]), gamepad_axis (per-axis, triggers),
  gamepad_vibrate (pass-through seam — GLFW has no haptics API:
  accepted-and-dropped, documented). test/unit/223_gamepad golden:
  scripted connect/input/disconnect lifecycle + deadzone cases (floats
  print as ×1000 ints, exact in binary); 10_event_decode extended with
  both kinds. SRC_GAMEPAD action-binding integration = v1.1 follow-up
  (polled-state edges folded into update(); the requirement text asks
  for mapping/deadzones/vibration/hot-plug — all here).
  **R-REN-2 declared render graph:** render.goose Graph — resource
  table + ordered passes + barriers (graph_new/add_res/add_pass/
  add_barrier) + graph_validate hazard detection (GRAPH_UNDECLARED,
  GRAPH_NO_BARRIER on the last-write rule, GRAPH_BAD_BARRIER);
  engine_graph declares the recorder's pass order (shadow → opaque →
  skybox → transparent → post → UI/editor) + its two explicit barriers
  and validates GRAPH_OK; test/unit/222_render_graph pins every code +
  the engine graph. v1 does not execute the graph — the recorder keeps
  explicit barriers (the requirement's allowed branch); the runtime
  executor is the v1.1 follow-up.
  **R-ASSET-8 progress:** stepped batch API (batch_begin_paths/mem →
  batch_step → batch_progress → batch_finish/close) — monotonic
  done/total, results byte-identical to the per-item path; test 218.
  **R-PHY-9/10 reset determinism:** eng_jolt_world_reset now recreates
  the PhysicsSystem + temp allocator (Jolt-internal residue that
  survived body destruction was breaking replay) — reset-and-replay
  hash-identical for 600 steps × 3 runs; test 219; the jolt_constraints
  foreign-refusal check relocated to the empty reset world.
  **R-PLAT-3:** test 221 — two windows created/destroyed through the
  public handle API (distinct handles, per-window event independence,
  close invalidation, slot reuse); v1 renders the primary only.
  **R-REN-11:** test 220 — 60-frame loop, memory counters at zero
  bytes / zero allocations. **R-SKY-2:** the Environment.blur field
  (the third exposed control) + the 99_skybox round trip; global-bias
  consumption = §18.13 follow-up (owner render).
  Traceability: R-ASSET-8/R-REN-2/R-INP-6 → met, R-SKY-3/R-ANIM-8 →
  deferred, R-EXT-7 stays descoped (standing non-goal); counts 96 met /
  5 met* / 2 deferred / 1 descoped (the stale 84/20 mapping claim
  corrected to 102/2); ledger rows resolved + the R-SKY-2 bias-
  consumption follow-up row added. Gates: Goose suite 83/83 (218–223
  added, 10_event_decode extended); ctest 21/21; asan-glfw 21/21;
  doc_lint 826/826 (+17 fns); gen_api regenerated (15 pages);
  check_boundary clean; meta_test fast tier 12/12.

#### M8-T6 · Non-functional acceptance & traceability matrix
- **Deps:** M8-T4, M8-T5 · **Covers:** R-NF-2, R-NF-4, milestone exit
- **Work:** Extend the release checklist into a generated
  requirements-to-proof matrix: each R-ID points to an implementation
  task, test/demo, and ADR or an explicit deferred/descoped decision.
  Add GPU-memory measurement for the reference scene, deterministic
  physics replay capture, and a clean-clone acceptance run. Update
  REQUIREMENTS with the final v1 status and evidence links.
- **Test:** CI fails on an uncovered R-ID, missing proof link, or stale
  generated matrix; the reference scene stays within the 2 GB GPU budget;
  the fixed-input capture satisfies the stable physics-golden contract;
  documented clean-clone workflow completes on the supported Linux
  preset.
- **State (2026-12-29 — done):** Audit first — the M7-T7 release
  checklist was the manual audit; this task turns it into a generated,
  gated artifact. **Matrix gate:** tools/check_traceability.py —
  coverage (every R-* id defined in REQUIREMENTS has exactly one
  matrix row; no phantoms; every id is Covered by >=1 PLAN Covers:
  line; rows sit under their section heading), proof links (non-empty
  verification cells; every machine-resolvable link exists — test/unit
  dirs, examples, tools/docs/src/shaders paths, root *.goose modules,
  ADRs, REQUIREMENTS sections + §18 items, checklists, root .md docs;
  deferred/descoped rows cite their §18 record), status vocabulary
  (met/met*/deferred/descoped/planned), task tokens name real PLAN
  tasks (the task column is curated delivery history — references are
  existence-checked; PLAN coverage is gated the other way), and the
  GENERATED census block is drift-gated (--write regenerates).
  Deliberately not gated: bare commit hashes (shallow CI checkouts)
  and ctest names (need a configured build). **Matrix closure:** 25
  planned rows (§12A R-AUDIO-1..16 + §12B R-DEMO-1..9 — task pointers
  derived from PLAN Covers; the M8-T3 closure edit made them
  derivable); census 96 met / 5 met* / 2 deferred / 1 descoped / 25
  planned = 129; the gate's first run corrected two rows (R-REN-6's
  task cell — a duplicate plus a task that does not cover the id →
  M2-T3a/T3b/T4; R-EDIT-13's proof cited test/unit/50_editor, which
  never existed → editor.goose layout_path + 200_rebind); met*
  escaping normalized; R-NF-2/NF-4 rows += M8-T6 evidence. **GPU
  budget:** tools/verify_gpu_budget.py — runs the R-NF-1 reference
  scene bench (--frames=2 --warmup=0; the budget is a setup-peak
  property) and fails above 2 GiB; the engine-side device-byte counter
  is device-honest: 62.0 MiB lavapipe vs 65.0 MiB the m7-t2 hardware
  run (33x under budget; zero runtime delta). **Physics capture:**
  standing CI gate re-verified locally — demo 04 PHYS_HASH
  ad75bd185313bb5e == the then-current examples/04_physics/golden_hash.txt,
  verify_physics_golden PASS (the then-current metadata hash plus tolerant
  pose checks; the current gate hashes coarse movement outcomes).
  **Clean clone:** standing CI job "Fresh-clone
  build (R-NF-6)" + local run on this commit: PASS — 399 s of the
  600 s R-NF-6 budget, all six steps green (checklist §4).
  **Wiring:** CI steps "Traceability gate" + "GPU memory budget gate
  (R-NF-2)"; three new fast-tier meta-test cases (uncovered/proof/
  stale — all PROVEN); check_traceability joins tools/release.py's
  gates. REQUIREMENTS §17 gains the v1-status subsection (matrix
  pointer + gate citation + dated snapshot counts; spec text
  untouched). Record: docs/checklists/m8-t6-acceptance.md.

---

## M9 — Hear the world (spatial audio) — T1 DONE 2026-12-29 · T2 DONE 2026-12-30 · T3 DONE 2026-12-31 · T4 DONE 2026-12-31 · T5 DONE 2027-01-01 · T6 DONE 2027-01-01 · T7 DONE 2027-01-02 · T8 DONE 2027-01-02 · T9 DONE 2027-01-02

M9 adds a first-class engine audio subsystem. The public API is Goose and
backend-neutral; Steam Audio is the initial propagation/spatialization
backend selected through the M9 spike, while device output, decoding,
mixing, threading, and editor workflows remain engine-owned.

#### M9-T1 · Audio architecture & Steam Audio backend spike
- **Deps:** M8-T2, M8-T3 · **Covers:** R-AUDIO-1, R-AUDIO-4,
  R-AUDIO-5, R-AUDIO-6, R-AUDIO-7, R-AUDIO-8, R-AUDIO-13,
  R-AUDIO-14
- **Work:** Define the `audio` Goose module and flat source/listener/
  material/bake descriptors; inventory the Steam Audio core C API and
  required platform binaries; choose the native device/output backend;
  define callback/thread ownership, sample format, channel layouts,
  coordinate conversion, error/fallback states, and versioned baked-data
  format. Keep all Steam Audio types behind `extern "C"` handles.
- **Test:** A native spike creates/destroys the backend, renders a
  deterministic impulse through HRTF and stereo fallback paths, reports
  occlusion/reflection/reverb results for a fixture scene, and loads a
  version-matched bake. ADR records the dependency, license/platform
  decision, coordinate convention, and fallback behavior.
- **State (2026-12-29 — done):** Landed as four commits. **c1** —
  tools/fetch_audio.py: the pinned 4.8.1 release-zip fetch (sha256-
  verified; the VERSION marker is commit marker + CI cache key;
  --zip/--check/--force). The linux CI job fetches before both build
  trees; the fresh-clone and Windows jobs deliberately stay phonon-
  free so the fallback is exercised continuously. **c2** — the shim:
  src/include/eng_audio.h (flat C contract: u64 handles
  (type<<32)|slot+1 with 0 invalid, thread-local status, the 24-byte
  EAMB bake container, the occlusion convention 1 = clear recorded
  where it is consumed) + src/audio/eng_audio.c (one TU, two compile
  shapes — ENGINE_HAS_PHONON, the GLFW/eng_vk pattern; fallback =
  every create fails NO_BACKEND, renders report it, readouts
  zero-fill) + CMake wiring (full-path libphonon + an explicit rpath
  as a link LIBRARY — the Goose response file carries libraries
  only, M6-T16) + test/native/test_audio_spike.c, the task's test
  criterion: the phonon suite (fixture scene; occlusion EXACTLY
  0.0/1.0 — the raycast is binary; attenuation monotonic; IR valid
  4ch x 96000; reverb render + decode; HRTF/stereo left-source L>R
  with bit-identical fresh-instance double renders; direct-effect
  gain mapping — occluded silence, clear unity on the exact first
  frame; bake round-trip + the version gate rejecting foreign
  format/phonon/magic/truncated) and the fallback suite (explicit
  degradation, no crashes). The first ASan run caught a real shutdown
  leak (the slot sweep cleared the CTX slot before iplContextRelease
  read the handle — 48+24 bytes leaked inside phonon; fixed by
  capturing the handle pre-sweep), and a staged raw-phonon bisect
  confirmed phonon leaks nothing under these patterns and surfaced
  the wrap-after-release UAF hazard the copy-then-release bake path
  avoids. **c3** — audio.goose (namespace audio: the Status enum over
  ENG_AUDIO_STATUS_*, Listener/Material descriptors, DirectOutputs/
  ReflectionOutputs readouts, to_sim, scene/sim/source lifecycle +
  mesh_add, the three render paths + reverb render/decode, the
  versioned bake, the private Raw shim layer) + the ABI alignment
  the module forced on the shim: (ptr, count) pairs became eng_types.h
  slice structs ({ data, len } — the package convention; counts
  derive from the lengths so they can never disagree with the
  pointers), init takes scalars, no shim takes an input struct (the
  two readout structs stay out-only Raw mirrors, layout
  _Static_assert-pinned in the spike); test/unit/224_audio gates the
  module on whichever backend compiled in with IDENTICAL stdout on
  both shapes (the fallback branch verified via a clean GOOSE_HOME +
  stashed fetch — nm-confirmed phonon-free sidecar); 00_smoke's
  module sweep gains engine.audio; docs/api generated (audio.md).
  **c4** — ADR-15 (the dependency shape + the complete pinned phonon
  API surface, occlusion semantics verified against phonon's source,
  the coordinate convention, threading/ownership, sample format +
  channel layouts, the error/fallback matrix, the versioned container,
  the miniaudio decode matrix pinning M9-T2, and the module surface
  incl. the slice ABI) + this closure. Gates: doc_lint --compile
  865/865 (audio 39/39, examples compile), gen_api --check,
  check_boundary, traceability clean; ctest 22/22; ASan+UBSan+LSan
  spike clean post-refactor; run_tests.py 84/84.

#### M9-T2 · Native device, mixer & asset streaming
- **Deps:** M9-T1, M1-T2, M0-T10 · **Covers:** R-AUDIO-1,
  R-AUDIO-9, R-AUDIO-10, R-AUDIO-13
- **Work:** Implement the native audio device shim and fixed-size
  real-time mixer; add short-clip decode plus streamable music/long-form
  playback, preload/unload, loop points, bounded decode buffers,
  master/bus/source gain, mute/solo, pause, effect sends, and config
  persistence. Expose progress and errors through flat queues rather than
  calling Goose code on the audio thread.
- **Test:** Headless mixer tests verify exact sample counts, loop
  boundaries, bus gain/mute/solo, pause/resume, underrun reporting, and
  bounded allocation; fixture clips decode and stream with a stable hash;
  an invalid device falls back to a silent/null backend with an explicit
  logged error.
- **State (2026-12-30 — done):** Landed as six commits. **c1** — vendor
  miniaudio 0.11.26 verbatim as one header (sha256-pinned, public domain /
  MIT-0; dr_wav/dr_flac/dr_mp3 embedded, so this ONE file is the whole
  ADR-15 §9 decode matrix — the addendum records the deviation from the
  matrix's "separate dr_libs included before" framing and the
  vendored-not-fetched rationale: the device/mixer is core, unlike
  optional phonon) + src/audio/miniaudio_impl.c (the single
  MINIAUDIO_IMPLEMENTATION TU, warnings-off; declarations-only includes
  verified warning-clean under -Werror / MSVC /W4 /WX) +
  tools/gen_audio_fixtures.py + test/fixtures/audio/ (clip stereo 2 s +
  click mono 0.25 s @ 48 kHz, bit-perfect WAV/FLAC lossless pairs) +
  test_audio_decode (FNV-1a goldens over decoded f32; nm-verified: the
  impl TU's undefined symbols are libc + libm only — backends dlopen at
  runtime, no new link deps). **c2** — eng_mix: the fixed-size,
  allocation-free, headless-testable mixer core (master/bus/source gain
  chain, mute/solo/pause, loop points, pitch resampling, effect-send tap,
  underrun tail-cut + counter; interleaved f32; fixed pools, u64 handles
  (type<<32)|(slot+1), thread-local errors) + the 14-section gate.
  **fix** — the c1 stereo golden pinned only the clip's first half (a
  frame count passed where hash_f32 takes a float count); re-pinned to
  the full buffer (the mono click was unaffected). **c3** — eng_stream:
  clip preload (bounded 4096-frame chunk decode into one malloc'd buffer,
  feeding eng_mix_play directly) + bounded on-demand streams (decoder
  only, zero audio data held; loop points via ma_decoder_seek_to_pcm_frame
  — intro-once then region repeat; loop_end 0 = end of file), progress and
  errors as DATA (cursor/length/progress queries + thread-local error —
  never a Goose callback, the flat-exposure rule), fixed pools (16
  streams / 64 clips, FULL never grows) + the 11-section gate reproducing
  the decode goldens bit-for-bit on both paths. **c4** — eng_audio_device:
  the miniaudio playback device (stereo f32) whose data callback is the
  SINGLE caller of the internal mixer (drain commands → render → report);
  the R-AUDIO-13 degradation (no hardware → the silent null backend on a
  real-time timer thread — the mixer still advances — with a queryable
  fallback reason AND a logged "[audio]" error; eng_audio_device_init_null
  forces that backend, the R-AUDIO-16 headless hook); bounded lock-free
  SPSC command/event rings (C11 atomics, monotonic indices; commands =
  master/bus gain/mute/solo + PLAY (spec by value, request_id echoed in
  the VOICE_PLAYED event) / STOP; events = UNDERRUN / VOICE_PLAYED /
  NOTIFICATION; post-full → ERR_FULL, push-full → drop-newest + counter —
  never block, never grow); notifications latched on the backend thread
  and delivered by the data callback (the ring's single producer) +
  test_audio_device. **c5** — the integration section (a fixture clip
  played through the ring, rendered by the device, reported back through
  the event ring — the full stack in one path) + this closure + the
  ADR-15 §9 addendum. Config persistence (R-AUDIO-10's last clause): the
  native side is the mixer's full get/set surface (c2); persistence
  through the engine config system (M0-T10, Goose-side) lands with the
  module-surface task, as decided at design time. Traceability rows stay
  `planned` until each R-ID's full task set lands (the M9-T1 precedent —
  R-AUDIO-1/9/10/13 also ride M9-T3..T9). Gates: ctest 26/26;
  ASan+UBSan+LSan clean on every audio gate (detect_leaks=1 — the clip
  mallocs and miniaudio's context allocations all free);
  -Wall -Wextra -Werror clean on eng_mix/eng_stream/eng_audio_device;
  doc_lint --compile 865/865; gen_api --check 16 pages; check_boundary +
  check_traceability clean; run_tests.py 84/84 (the Goose sidecar builds
  engine_native with all three modules bundled).

#### M9-T3 · Sources, listener & 3D spatialization
- **Deps:** M9-T2, M5-T1, M5-T4, M1-T8 · **Covers:** R-AUDIO-2,
  R-AUDIO-3, R-AUDIO-4, R-AUDIO-10, R-AUDIO-11
- **Work:** Add `AudioSource` and `AudioListener` components, source
  handles, one-shot/loop control, velocity-aware Doppler, distance
  attenuation, cone/spread, active-listener selection, camera binding,
  output-mode selection, and animation/event-bus triggers. Snapshot all
  spatial state before handing it to the audio worker.
- **Test:** Golden impulse renders validate left/right localization,
  distance/cone attenuation, Doppler direction, listener switching,
  camera-relative updates, one-shot cleanup, and animation-marker
  triggering; stale entity/source handles fail safely.
- **State (2026-12-31 — done):** Landed as five commits. **c1** —
  eng_spatial core: the 32-source / 8-listener fixed pools (R-AUDIO-16's
  budget — bounded, never grows), type-tagged handles (source=4,
  listener=5), per-slot seqlock state blocks (integer `_Atomic` version,
  8-retry bounded snapshot — the device rings' proven VS2022 integer-
  atomic shape; no `_Atomic float` anywhere), bindings worker-owned by
  construction (not seqlock-protected — a main-thread bind is only safe
  while the worker is not running), the engine-owned OpenAL-shaped math
  (distance inverse-clamped with max<=0 disabling, cone smoothstep
  inner→outer→outer_gain, 2D/no-listener centered equal-power, 3D pan
  atan2 clamped ±pi/2 with L=cos/R=sin, Doppler (c−v_l·u)/(c−v_s·u) at
  c=343 clamped [0.25, 4] — applied through eng_mix_set_source_pitch,
  so bound voices have the source state owning gain+pitch), the
  EngSpatialRenderFn hook contract, the BINAURAL/STEREO/MONO output
  modes, and the eng_spatial_update worker pass. eng_mix's half:
  spatial_id in the spec, ENG_MIX_SPATIAL_MAX_BLOCK 2048, and the
  two-phase render — the pre-T3 frame loop extracted statement for
  statement (the hook==NULL path bit-identical, every existing golden
  rides it), the spatial block pass staging dry frames into bounded
  static buffers (never mallocs), gates still RUNNING the hook ("mute
  is silence, not freeze" — the HRTF/resampler state keeps advancing),
  wet added via mix_frame, the send tap carrying wet pre-master.
  test_audio_spatial: eight sections of exact engine-pan goldens.
  **c2** — device integration: ENG_AUDIO_CMD_ATTACH_SPATIAL (8),
  attach_spatial (idempotent; applies even while stopped — the command
  waits in the ring; the frame-size ceiling checked at post time),
  spatial_attached (reflects the APPLIED state, not the post), PLAY
  carrying a spatial_id bound on the audio thread (dead/foreign id ->
  silent dry, never a crash), and the data callback's worker pass
  between drain and render (snapshot -> gain/pitch sync -> finished-
  binding release -> render state). test_audio_device's ninth section.
  **c3** — the phonon binaural spatializer: a shared HRTF (one
  iplHRTFCreate, built-in dataset, ~6-20 ms, not thread-safe — audio
  worker, once per rate/frame, idempotent) + per-voice binaural effects
  (one per slot, ~11 us, lazy, reset on voice change; eng_audio tags
  9/10; the shutdown sweep releases in refcount order — effects before
  HRTF); eng_spatial_phonon the only file touching a phonon handle
  (runtime backend check, eng_audio ABI only — compiles in both
  builds); EngSpatialRenderView the phonon-free read window; the
  device's ATTACH_SPATIAL picks the hook by backend (phonon when real,
  engine-pan otherwise — NO_BACKEND leaves the exact-golden path
  registered). **c4** — the device playback surface (Goose):
  source_bind becomes 2-arg (entity, clip) with the registry's
  g_src_clip[32] (a re-bind refreshes the clip only when a non-zero one
  is given); the device section — DEVICE_BACKEND_NULL/REAL, the
  DeviceEvent enum, device lifecycle + backend + spatial attach/poll,
  clip_load/clip_free, play_clip (request tokens, 0 never issued),
  stop_voice, poll_event, trigger_marker (registry scan -> one-shot
  clip spatialized to the entry's source; the marker DRAIN stays in
  game code — the 03_anim pattern, anim stays pure). Native:
  eng_clip_load_str (a transient NUL copy of the EngStr path) +
  play_clip/stop_voice resolving the clip POSTING-side (the spec rides
  the ring by value — the samples pointer never crosses into Goose;
  dead device/clip -> ERR_BAD_ARG). The event mirror renames C's `type`
  field `kind` (a Goose reserved word; FFI marshals by ABI, not name —
  the engine.goose EngEventRaw precedent). Test 225's E-G sections
  (post-side/query-side anchors only — no sleeps, no event-content
  races; the clip frees AFTER uninit — the worker joined).
  **fix** — the nightly review #16 findings on the pushed M9-T2 code:
  voice handles carry an 8-bit slot generation (bits 24..31;
  g_source_gen outside the memset'd slot, bumped at acquisition,
  checked in get_source — a stale handle is refused instead of killing
  the recycled voice), the playback cursor is a double (a float stalls
  past 2^24 frames — ~349 s at 48 kHz — and the voice never exhausts),
  and eng_clip_free documents the buffer-outlives-the-voice contract.
  Two regression tests pin both P2s; goldens unchanged (the test
  pitches are binary-exact). **c5** — this closure + the ADR-15 §11
  addendum. Traceability rows stay `planned` until each R-ID's full
  task set lands (the M9-T1 precedent — R-AUDIO-2/3/4/10/11 all ride
  M9-T6/T7/T9 as well). Gates: doc_lint --compile 893/893 (the c4
  public fns +14, examples compile); gen_api --check 16 pages (audio.md
  regenerated); check_boundary + check_traceability clean; ctest dev
  27/27 (audio_spatial new at c1); ASan+LSan (detect_leaks=1) clean on
  all 6 audio tests (the render tests' headless Vulkan-loader leaks are
  pre-existing, not engine code); run_tests.py 85/85 (test 225); goose
  check clean on all 7 examples; ENGINE_WERROR=ON rebuild zero warnings
  (the MSVC /W4 /WX shape: integer atomics only, explicit casts).

#### M9-T4 · Geometry, materials & runtime propagation
- **Deps:** M9-T1, M9-T3, M1-T5, M5-T1, M8-T2 · **Covers:** R-AUDIO-5,
  R-AUDIO-6, R-AUDIO-13
- **Work:** Convert renderable scene geometry into audio meshes without
  exposing Vulkan objects; add audio material absorption/transmission;
  support dynamic transform/mesh updates, direct sound, occlusion,
  early reflections, late reverb, quality/path/update budgets, and
  runtime backend reinitialization.
- **Test:** Corridor, doorway, and material fixtures compare direct,
  occluded, reflected, and reverberant output against toleranced golden
  metrics; moving geometry invalidates only affected audio data; update
  budgets and backend failure remain bounded and log actionable errors.
- **State (2026-12-31 — done):** Landed as six commits. **c1** — the
  mesh lifetime contract internalized: eng_audio_mesh_add mallocs and
  copies the four input arrays into slot-owned storage (MeshObj), the
  caller may free its arrays as soon as mesh_add returns — ADR-15 §2's
  conservative contract becomes the shim's own guarantee (phonon's
  undocumented copy behavior no longer matters, R-AUDIO-1); the
  glTF-path conversion primitives (mesh_verts_of/mesh_tris_of/
  mesh_add_prim, mirroring assets' MESH_VERTEX_FLOATS); test 226.
  **c2** — the ADR-15 spike constants become budgets:
  eng_audio_sim_params (nine plain values, f32s first, padding-free
  36 B — the eng_jolt_character_params layout contract),
  eng_audio_sim_create_ex (NULL params = the defaults = sim_create's
  exact path), refuse-not-clamp ranges, the budgets re-applied every
  sim_commit; the Goose SimParams + EngAudioSimParamsRaw mirror;
  layout static_asserts + the defaults pin; test 227. **c3** — the
  T4 test spec's fixture battery: corridor, doorway, material pair,
  open field — compared against toleranced goldens across
  DIRECT/OCCLUDED/REFLECTED/REVERBERANT (test 228). The golden
  methodology (recorded in 228's header): direct readouts + IR dims
  are DETERMINISTIC (bit-identical across runs) → exact (occlusion
  binary per ADR-15 §3) or rel 1e-4; reverb energies are STOCHASTIC
  (phonon Monte Carlo, no seed API — verified in phonon.h) → default
  budget variance ±90%, the HIGH budget (2000 rays / 16 diffuse —
  c2's params, end-to-end demo) converges ±2–9% → ±50% bands +
  ORDERING assertions as the backstop. The doorway fixture needed the
  room-behind-doorway shape: an isolated wall has no
  source→wall→listener path (reverb exactly at the floor); the opening
  gates real leakage (the sealed control collapses to the floor).
  **c4** — dynamic updates: eng_audio_mesh_release (detach via
  phonon's documented Remove-before-Release order, phonon release,
  free the slot-owned copies, clear the slot; a second release is a
  silent no-op — the destroy-family convention); scene_destroy sweeps
  referencing mesh slots FIRST (the reused-handle wrong-scene hole
  closed); phonon's static meshes are immutable, so the move pattern
  is release + mesh_add + scene_commit — only the released mesh's
  data is invalidated (test 229: an untouched mesh's occ/att/air/dir
  readouts are BIT-IDENTICAL across another mesh's move — measured on
  the deterministic surface; the reverb energies are stochastic,
  228's methodology). **c5** — budgets + runtime backend
  reinitialization: the MINIMUM budget (every count at its validation
  floor: 0.5 s / order 0 / 1 ray / 0 diffuse / 1 occlusion sample / 1
  source / batch 1 / 0 bounces) still occludes (the binary raycast is
  budget-independent) and reports the floor dimensions; the lifecycle
  IS the reinit path (shutdown + init, NO state surviving — a
  sample-rate change is a reinit, the readout's ir_size follows the
  new rate) and it is SEQUENTIAL, a phonon CONSTRAINT verified under
  LSan (concurrent init leaks 72 B of process-global state, sequential
  is clean) — 8 sequential cycles reproduce the goldens, LSan is the
  no-carry-over pin; the log sink: eng_audio_init wires phonon's
  logCallback to a filtered stderr forwarder (WARNING/ERROR only,
  [steam-audio] prefix — R-AUDIO-13's "explicit error", the human
  half; the status channel is the programmatic half; the c1 deferral
  closed). Test 230. **c6** — this closure + the ADR-15 addendum.
  Traceability rows stay `planned` until each R-ID's full task set
  lands (the M9-T1/T3 precedent — R-AUDIO-5/6 also ride M9-T6/T7/T9;
  R-AUDIO-13 rides M9-T7/T8/T9). Gates: doc_lint --compile 898/898
  (examples compile); gen_api --check 16 pages (audio.md regenerated);
  check_boundary + check_traceability clean (129 R-IDs, 25 planned);
  ctest dev 27/27; ASan+LSan (detect_leaks=1) clean on all 6 audio
  tests (the reinit battery executes under it); run_tests.py 90/90
  (tests 226–230); goose check clean on all 7 examples and on
  226–230; 226–230 passed on both shapes (the fallback shape via a
  clean GOOSE_HOME with the fetch stashed); ENGINE_WERROR=ON (-Wall
  -Wextra -Werror) zero warnings.

#### M9-T5 · Ambisonics & baked propagation pipeline
- **Deps:** M9-T4, M1-T3, M1-T4, M7-T4 · **Covers:** R-AUDIO-7,
  R-AUDIO-8, R-AUDIO-9, R-AUDIO-14
- **Work:** Add ambisonic asset metadata, channel-order/normalization
  conversion, listener rotation and HRTF decoding; implement a CLI/editor
  bake command with scene/material/settings hashes, versioned outputs,
  relocation support, cancellation, progress, and stale-bake detection.
  Combine baked static propagation with dynamic source/listener
  occlusion at runtime.
- **Test:** First- and higher-order ambisonic fixtures rotate with the
  listener and decode to expected channel hashes; bake/reload is
  reproducible, detects changed geometry/settings, rejects incompatible
  versions, and produces equivalent results from a relocated project.
- **State (2027-01-01 — done):** Landed as six commits. **c1** — the
  ambisonic format layer: ENG_AUDIO_AMBISONIC_{N3D,SN3D,FUMA} (phonon's
  IPLAmbisonicsType mirror — N3D is the engine's native format, SN3D/
  AmbiX the baked-asset interchange, FUMA the B-format) +
  eng_audio_ambisonic_convert (planar in/out at the SAME channel count —
  all three schemes are (order+1)² at a given order; num_channels a
  perfect square in [1, 25], MAX_ORDER 4; refuse-not-clamp). Two shape
  fixes surfaced: PlaneStore 8 → 25 planes (the old store overflowed for
  order ≥ 2 reverb renders — latent since T1) and sim_params_init moved
  above the ENGINE_HAS_PHONON ifdef (the fallback-shape binaries link
  it). Test 231. **c2** — the decode rotation: reverb_decode_ex
  (orientation = 9 floats [right, up, ahead] — the listener's basis;
  the sound field WORLD-fixed), the decode ceiling
  ENG_AUDIO_DECODE_MAX_ORDER 3 / 16 planes (phonon 4.8.1's
  AmbisonicsDecodeEffect stack-overflows at order 4 — verified with
  order 1/2/3 clean; the shim REFUSES order-4 decode buffers while
  reverb_create keeps 0..4 — the IR/render path is proven at order 4,
  M9-T8's output needs it), and the old 8-channel cap (which contradicted
  reverb_create's range — order 2 = 9 planes was refused) raised to 16.
  Three phonon 4.8.1 frame-guard classes, all refuse-not-crash:
  reverb_create refuses frame_size < 1024 (the convolution reflection
  effect SEGVs below the engine's standard frame); reverb_render/
  decode(_ex) refuse num_samples < frame_size (the reflection effect
  over-reads; the decode effect SEGVs when created with frame ≤ 512).
  **c3** — bake orchestration + container v2: probe_batch_generate
  (uniform-floor grid over an AABB; deterministic for a fixed scene +
  params; the probe RADIUS is phonon's internal rule = the grid
  spacing), both bakers behind padding-free params structs (reflections
  64 B / pathing 24 B — the sim_params contract) with refuse-not-clamp
  ranges (DYNAMIC refused for reflections — probe-pair data is
  meaningless there; num_threads 0 = 1, the deterministic default);
  progress sinks into the batch slot (finish pinned 1.0), idle cancel
  benign. The phonon 4.8.1 bakers BLOCK the caller's thread and return
  VOID — a phonon-side rejection surfaces only through the log sink, so
  the shim verifies the layer's data size after the call (INIT_FAILED
  when no data came out). Container v2: VERSION 2, has_hash_block, the
  24-byte hash block [scene, material, settings] (FNV-1a 64 — the
  assets file_hash parity); v1 blobs fall to the format gate —
  VERSION_MISMATCH forces the re-bake BY DESIGN (the 224 version-gate
  constants ride the bump: the foreign revision byte is now 3). **c4** —
  the bake commands on the Goose side: 11 public functions (probe_
  generate, bake_reflections/bake_pathing with the padding-free params
  mirrors + BakeVariation enum, bake_progress/bake_cancel, the hash
  triple bake_hash_{scene,materials,settings} + bake_save_hashes/
  bake_hashes/bake_is_stale). bake_hash_scene hashes scene::save();
  probe placement is deliberately NOT hashed (positions serialize into
  the payload — a placement change is a re-bake, not staleness);
  staleness is any PROVIDED-hash disagreement (0 = not provided, never
  participates; an unloaded batch is never stale). Test 224 +40 checks
  (both shapes); docs/api 75 → 86 functions. **c5** — the runtime
  combination: the design probe (raw phonon, no shim) found the crash —
  a batch from iplProbeBatchLoad attached to a simulator SEGFAULTS
  inside iplSimulatorRunReflections unless the batch is committed first
  (fresh batches never crash; the caller's probe_add/commit finalizes
  them) — so bake_load now commits the loaded batch before handing it
  out. The runtime semantics, characterized: attaching never changes
  reflections_outputs (the sim's own params govern the IR dimensions);
  the direct path is pure raycasting — the occlusion goldens hold
  EXACTLY (0.0 blocked / 1.0 clear) with the batch attached; each
  run_reflections produces ONE consumable IR generation (render once per
  run); at fixture scale the baked layer has no measurable energy
  effect (phonon 4.8.1 exposes no per-source "requires baked data"
  opt-in — consumption is internal; repeat runs drift smoothly through
  the attach), so R-AUDIO-7's "may combine" lands as mechanism +
  coexistence + exact dynamics — what the spike + 224 pin (ASan-clean).
  Also characterized: iplProbeBatchSave into a fixed-buffer-wrapped
  serialized object crashes — the engine never does it (bake_save_ex
  saves into an EMPTY object, phonon allocates, then copies out). **c6**
  — this closure + the ADR-15 addenda (§8's container-v2/load-lifecycle
  addendum, §13's pipeline contract). Traceability rows stay `planned`
  until each R-ID's full task set lands (R-AUDIO-7/8/9/14 all also ride
  M9-T6/T7/T8/T9 — the M9-T4 precedent). Gates: doc_lint --compile
  912/912 (examples compile); gen_api --check 16 pages (audio.md
  regenerated); check_boundary + check_traceability clean (129 R-IDs);
  ctest dev 27/27; ASan+LSan (detect_leaks=1) clean on all 6 audio
  tests; run_tests.py 91/91 on BOTH shapes (the fallback shape via a
  clean GOOSE_HOME with the fetch stashed); goose check clean on 231 +
  224 + audio.goose; ENGINE_WERROR=ON (-Wall -Wextra -Werror) zero
  warnings.

#### M9-T6 · Editor audio authoring & diagnostics
- **Deps:** M9-T3, M9-T4, M9-T5, M6-T6, M6-T7, M6-T12 · **Covers:**
  R-AUDIO-2, R-AUDIO-3, R-AUDIO-5, R-AUDIO-6, R-AUDIO-7,
  R-AUDIO-10, R-AUDIO-12, R-AUDIO-14
- **Work:** Add source/listener inspectors, audio-material fields,
  bus/mixer controls, preview playback, propagation path/occlusion/
  reflection/reverb debug overlays, bake settings/progress/errors,
  stale-data warnings, backend/device status, and persisted editor
  audio settings.
- **Test:** Editor fixture changes update live source/material/bus state;
  preview does not leak handles; debug overlays match backend counters;
  bake cancellation and stale-data warnings are visible; shipping-game
  builds exclude editor-only audio diagnostics.
- **State (2027-01-01 — done):** Landed as six commits. **c1** — the
  mixer control surface: five flat scalar command-ring write wrappers
  (set_master_gain/mute, set_bus_gain/mute/solo — the play_clip pattern,
  the bus range rule delegated to post_command so it lives in ONE
  place) + the Goose mixer section: MixerState as ONE batched
  mixer_state(dev) read (the panel redraws every frame; dead handles
  read all-zero), device_mixer (the raw handle), device_commands_applied
  (the liveness poll). The underrun reset deliberately unbound (no ring
  path; the read-modify-write races the audio thread's plain-u32
  increment); per-source mixer writes stay out (a bound voice's
  gain/pitch are owned by the source state — the inspector's path writes
  them). Test 224 + test_audio_device. **c2** — the inspector audio
  sections: the entity-scoped Audio section (the full R-AUDIO-2 surface
  — position/velocity/cone/distances/gain/pitch/2D/enabled; NOT
  mask-gated — the binding is registry state, the entity-keyed
  R-AUDIO-2 contract), the scene-global Listener section (pos/vel
  editable, orientation READ-ONLY — the camera binding owns it,
  R-AUDIO-3), the Audio Material section (the seven phonon bands into
  insp_audio_mat, seeded to Material's drywall-ish defaults — the
  default<T>() literal + the post-literal assignment), and the four
  insp_apply_* write-backs (the tested contract). **c3** — the audio
  panel: PANEL_AUDIO (floating, hidden by default, View-menu checkbox)
  owning a lazy SILENT device (device_init_silent — never steals the
  game's device; a device-less host degrades to the null backend
  exactly like the game, R-AUDIO-13); the device status readouts
  (state/sample rate/period/frames rendered/commands applied/events
  dropped — eng_audio_device_fallback_reason deliberately unbound: a
  const char* return has no Goose extern shape, and the reason is
  logged at init); the mixer section through c1's wrappers; the
  persisted settings sidecar ($XDG_CONFIG_HOME/<game>/audio.json —
  strict shape both ways, collect-then-apply, version gate). Test 88.
  **c4** — the preview playback: the ring-driven machine (IDLE →
  POSTED → PLAYING → STOPPING → IDLE — VoicePlayed pairs the token,
  voice_active is the retirement gate, the stop-while-posted intent
  queues) + the clip picker; clip handles carry NO generation
  (eng_stream's make_handle), so the leak-freeness proof is clip-pool
  exhaustion (the bounded 64 slots survive 70 alternating load swaps —
  test 89) + the manual checklist for the audible half
  (docs/checklists/m9-t6-preview.md). **c5** — the debug overlays +
  bake management: the counter cache (aud_dbg_refresh mirrors the
  backend counters every visible frame — frames a snapshot ≤ the live
  read, the rest exact between posts — the "debug overlays match
  backend counters" surface) + the phonon sim diagnostics (lazy ctx +
  EMPTY scene + sim + debug source — empty by design: the editor holds
  no bakeable geometry, meshes are asset-table indices and resolving
  them is the game's build-time job; occlusion/attenuation/reflections
  readouts at an editable source; phonon-only, a fallback build
  degrades to a status line); the bake container management
  (load/save/cancel/ensure — NO in-editor bake execution: the bakers
  block the caller + return void and Goose has no threads, so a cancel
  lands on an idle context — the idle-Ok is the recorded surface; the
  save buffer sizes from the loaded container + 4096, byte-identical
  re-save, doubling ladder, refuse rather than truncate); the
  staleness warning (the refresh gated on a loaded batch; the triple =
  the scene serialization + the inspector's material + the settings
  form — the form IS the settings); the settings form + the
  probe/progress/hash readouts. Test 90 (both shapes; the STALE row's
  draw path pinned by the pixel probe). **c6** — this closure + the
  ADR-14 addendum (the M9 verification: the caveat catalog with
  workarounds, the trigger status, the shipping-exclusion nm audit) +
  ADR-15 §14 (the editor surface's contract). Traceability rows stay
  `planned` until each R-ID's full task set lands (R-AUDIO-2/3/5/6/7/
  10/12/14 all also ride M9-T7/T8/T9 — the M9-T4 precedent). Gates:
  doc_lint --compile 948/948 (+8 public fns); gen_api --check 16 pages
  (editor.md/index.md regenerated); check_boundary +
  check_traceability clean (129 R-IDs, 25 planned); ctest dev 27/27
  (ENGINE_WERROR=ON); ASan+LSan (detect_leaks=1) clean on all 6 audio
  tests; run_tests.py 95/95 + the fallback shape's audio tests 12/12
  (steamaudio stashed, clean GOOSE_HOME, restored + rebuilt); goose
  check clean on editor.goose + 90; the nm audit (four goose builds —
  the shipping 00/03/04 all-zero on eng_audio_/editor-panel/eng_imgui_
  symbols, editor_05 carrying 94 eng_audio_ + 7 panel + 76 eng_imgui_).

#### M9-T7 · Audio demo & integration hardening
- **Deps:** M9-T2..T6, M3-T7, M4-T7, M6-T16 · **Covers:** R-AUDIO-1..15
- **Work:** Add `examples/06_audio`: moving listener, positional
  one-shots, looping ambience, occlusion through walls, material-driven
  reflections/reverb, ambisonic bed, baked room propagation, gamepad
  volume controls, and a debug toggle. Add public API docs and a
  deterministic headless audio trace.
- **Test:** Demo runs with the real backend and null/stereo fallback;
  headless trace verifies event ordering, resource lifetime, fallback,
  and bake selection; ASan/UBSan and native warning-as-error builds pass.
- **State (2027-01-02 — done):** Landed as six commits. **c1** — the
  audible core: the silent-device demo skeleton (device_init_silent —
  the null backend on a device-less host, the R-AUDIO-13 degradation
  line), the positional one-shot (E) + the looping ambience bed (L),
  the moving listener (the FP controller's camera IS the sim listener —
  `sim_listener_of` derives the basis from camera::forward, right =
  the horizontal cross with world-up, no roll), the gamepad + keyboard
  master volume (PageUp/Down the keyboard mirror), and the debug
  toggle. FRAME_CAP 601 / SUMMARY_FRAME 600 (04_physics's convention)
  with the headless-scripted REVERB_FRAME/BED_FRAME twins of the R/N
  keys. **c2** — the room + CPU propagation + the shared-context seam:
  the box room (floor + two-sided partition), the scene/sim on the
  SHARED attach context (`eng_spatial_phonon_ctx` C + `spatial_context()`
  Goose — a second `audio::init()` would violate the one-context
  contract; the discriminator is `spatial_context() != 0`, NOT the
  attach flag, which lands in both shapes), the per-frame CPU
  propagation (occlusion/attenuation/distance on the game thread —
  ADR-15 §5), the R-AUDIO-15 audible trick (`eff = 0.1 + 0.9*occ` —
  walls muffle, they do not mute; no low-pass; phonon's distance
  curve NOT applied — double-attenuation), the bake round-trip
  (generate → bake → save → load → add_baked, headless-calibrated
  budgets), and the reverb drive (reflections render + tone render +
  decode — the R key's scripted twin). **c3** — the ambisonic N3D bed
  (R-AUDIO-8): synthetic order-1 N3D (the engine's native format —
  ACN 0=W/1=Y/2=Z/3=X; phase-continuous 440 Hz emitter on X + a small
  W omni, deterministic — no RNG), the dedicated rev_bed decode handle
  on the shared ctx, the per-frame listener-basis decode (the
  cumulative L/R energy is the rotation readout), the N3D↔SN3D
  round-trip (the format layer), the N key's scripted twin. **c4** —
  `test/integration/91_audio_trace`: the deterministic headless trace
  (five parts — device + the seam, propagation over the shared ctx,
  the bake selection, the bed rotation, the event ordering + the
  resource lifetimes). CPU-only end to end (silent device +
  main-thread sim) → NO SKIP: both backend shapes print IDENTICAL
  stdout against one expected.txt (224's contract); the
  shape-dependent assertions live in check(). The bake selection
  asserts behaviorally (no "using baked" flag exists — the direct
  goldens hold EXACTLY with the bake attached, occlusion exact, the
  reflections shape unchanged, bake_is_stale false with matching
  hashes; the coexistence goldens ARE the contract). The bed rotation
  pins the MEASURED behavior (the empirical matrix: the demo field at
  identity reads dom=r ~1.45 — the demo's headless readout exactly —
  the camera's 270-degree yaw flips it to dom=l ~1.56; the 180-degree
  basis keeps the weak r — the earlier "180" shorthand was wrong and
  the commit records the correction; a broadband pattern inverts the
  sine's ordering — the sine is the pinned carrier; W-only stays even
  ~1.006 — the HRTF symmetry anchor). No decode-reset API added (the
  conservative choice — fresh handles, 231's single-Apply semantics).
  **c5** — the docs: docs/arch/audio.md (the arch page — the design
  links point at ADR-14/15; DESIGN.md carries no dedicated audio
  section, recorded) + the index row + the CI step (the headless run
  + the AUDIO_SUMMARY grep gate — the deterministic fields only;
  rev_rms/frames not pinned, stochastic). **c6** — this closure: the
  ADR-15 §15 (the T7 contracts — the shared-context seam, the teardown
  discipline, the audibility choices, the bed-rotation correction, the
  bake-selection contract, the shape-independent trace, the CI gate) +
  PLAN State + the manual checklist for the audible half
  (docs/checklists/m9-t7-audio-demo.md). Traceability rows stay
  `planned` until each R-ID's full task set lands (R-AUDIO-1..15 all
  also ride M9-T8/T9 — the M9-T4 precedent; the flip is T9's closure).
  Gates: goose check clean on 06_audio + 91_audio_trace; the trace
  double-run byte-identical; run_tests 96/96 (phonon shape) + the
  fallback shape's 91_audio_trace 1/1 (steamaudio stashed, clean
  GOOSE_HOME fresh configure, restored + re-verified); ctest dev
  27/27 (ENGINE_WERROR=ON, warning-free); ASan+LSan (detect_leaks=1)
  clean on all 6 audio tests; doc_lint --compile 949/949; gen_api
  --check 16 pages up to date; check_boundary + check_traceability
  clean (129 R-IDs, 25 planned); the CI greps verified against the
  local run log.

#### M9-T8 · Spatial-audio performance, portability & release gate
- **Deps:** M9-T7, M7-T2, M7-T3, M7-T6 · **Covers:** R-AUDIO-9,
  R-AUDIO-13, R-AUDIO-14, R-AUDIO-16, R-NF-3, R-NF-5, R-NF-6,
  R-NF-7, R-NF-8, milestone exit
- **Work:** Benchmark source counts, HRTF/propagation quality tiers,
  bake-vs-runtime costs, streaming memory, callback latency, and
  worker queue depth on Linux; document Windows/macOS behavior and
  unsupported backend features; add CI fixtures for null, stereo, and
  Steam Audio paths where available.
- **Test:** Reference audio scene meets the documented callback-latency,
  CPU, memory, and source-count budgets without audio-thread allocation;
  CI catches underruns, leaks, stale bake data, ABI/version mismatch, and
  missing documentation; release notes include backend/license/platform
  requirements and the fallback matrix.
- **State (2027-01-02 — done):** Landed as six commits. **c1** — the
  bench harness (`tools/bench/bench_audio.goose`): standalone audio
  (the 91_audio_trace pattern — no engine::init), both backend shapes
  via `audio::spatial_context()`; parts A source-count scaling + the
  HRTF budget verdict, B propagation tiers, C bake-vs-runtime, E
  worker queue depth, F callback latency, G device end-to-end.
  Streaming memory deliberately NOT here (eng_stream is C-only, out
  of the harness's reach) — it rides the results doc as a computable
  bound. **c2** — the results doc (`docs/perf/m9-t8.md`): the
  representative run (R-AUDIO-16 budget MET, ~9x headroom — 32-voice
  HRTF sum 0.216 ms vs 2.0 ms; e2e underruns=0 at N=32), streaming
  memory as a bound, and the audio-thread allocation audit at three
  layers (structural grep / test_bounded_pool runtime / ASan+LSan
  gate; the --wrap=malloc test considered and rejected). **c3** —
  portability: the Windows DLL placement (POST_BUILD copy beside
  every test executable — MSVC has no rpath; WIN32-guarded,
  per-config genex; the smoke test caught the `if(TARGET)` bare-var
  deref bug), the fetch tool's Windows PATH hint, and
  docs/arch/audio.md's "Portability & deployment" (the per-platform
  table, the unsupported ARM paths, the fallback-shape behavior).
  The windows CI job stays fallback-only (the 181 MB fetch is the
  cost deferred; phonon is opt-in). **c4** — the CI fixtures: the
  fresh-clone job's step 3c (the Linux fallback-shape audio gate —
  the clone carries no steamaudio, so its dev build IS the fallback
  shape; verified 6/6 locally via the stash recipe before wiring,
  and end-to-end via a full verify_fresh_clone.py run — 437 s, inside
  R-NF-6's 600 s budget) + the bench smoke step (structure-gated, no
  timing golden — the m7-t2 pattern; positive + negative paths
  verified) + docs/arch/audio.md's "CI coverage" table (the "where
  available" record: the five detection items → where each is gated;
  the real-hardware branch is the one path CI cannot take — manual
  sign-off). **c5** — the release notes
  (`docs/release-notes-v0.2.md`): the backend/license/platform
  requirements + the fallback matrix (the test criterion), the M8 +
  M9 delta since v0.1, prepared at the gate and completed at T9's
  closure (the Sponza section + the version bump + the tag ride that
  closure — the release act). **c6** — this closure: the ADR-15 §16
  (the T8 contracts for T9 + the release) + the two stale ADR
  forward-references corrected (the windows-job status ×2, the
  reverb-order-4 parenthetical) + PLAN State. No separate manual
  checklist (unlike T7's): T8's manual residue — the real-hardware
  device branch, the Windows opt-in phonon path, the macOS sign-off —
  is already recorded in the arch doc's coverage table + the release
  notes, and macos_signoff.sh is the macOS gate. Traceability rows
  stay `planned` until each R-ID's full task set lands (R-AUDIO-9/
  13/14/16 all also ride M9-T9 — the M9-T4 precedent; the flip is
  T9's closure).
  Gates: ctest dev 27/27 (ENGINE_WERROR=ON, warning-free; the dev +
  asan + release + ci presets all reconfigure with the WIN32 block
  inert on Linux); ASan+LSan (detect_leaks=1) clean on all 6 audio
  tests; run_tests.py 96/96 (phonon shape); doc_lint --compile
  949/949; gen_api --check 16 pages up to date (no API change);
  check_boundary + check_traceability clean (129 R-IDs, 25 planned);
  the DLL-placement mechanism smoke-tested end-to-end (fake-DLL dir +
  guard override; copies exactly the present DLLs, skips the absent);
  the fallback-shape audio suite 6/6 (stash recipe) + restored;
  verify_fresh_clone.py full run green incl. step 3c; the bench smoke
  verified locally (positive + negative); ci.yml valid YAML.

#### M9-T9 · Walkable Sponza PBR & spatial-audio showcase
- **Deps:** M9-T8, M1-T5, M1-T7, M1-T8, M2-T1..T6, M4-T6 ·
  **Covers:** R-ASSET-1, R-ASSET-3, R-ASSET-5, R-REN-3, R-REN-4,
  R-REN-5, R-REN-6, R-REN-7, R-REN-8, R-REN-9, R-CAM-1, R-CAM-2,
  R-AUDIO-1..16, R-DEMO-1..9
- **Work:** Import a redistributable Sponza glTF scene with recorded
  provenance/license, authored PBR materials, environment lighting,
  directional/point/spot lighting, shadows, tonemapping, and distance
  fog. Add a walkable first-person route with physics collision and
  spawn points. Author a soundscape with ambient beds, localized
  architectural one-shots, reverberation zones, material-aware
  occlusion through walls and columns, reflected corridors, and listener
  movement tied to the camera. Include quality-tier configuration,
  audio fallback, and editor propagation/debug overlays.
- **Test:** Add `examples/07_sponza`; it builds and runs headless/offscreen
  for renderer and asset checks, and windowed for the manual showcase.
  Golden probes verify PBR material/IBL/tonemap output, shadow presence,
  fog behavior, and camera collision at fixed route checkpoints.
  Audio trace fixtures verify source placement, listener movement,
  occlusion/reverb transitions, soundscape event ordering, and null/
  stereo/Steam Audio fallback. A real-GPU checklist records frame time,
  audio callback latency, memory, and asset license evidence.
- **State (2027-01-02 — done):** Landed as six commits. **c1** — the
  asset pipeline: `tools/fetch_sponza.py` authors the 629 MB subset
  (72 textures × 2 tiers + the geometry bin + provenance) against
  Intel's published package (sha256-pinned; the glTF entry verified
  verbatim), with the manifest + `--check` + the release-asset zip
  candidate. **c2** — the demo scene: `render::mesh_pipeline_lights_ibl_shadows`,
  the recorded light rig (sun + seven `KHR_lights_punctual` lamps at
  the glTF's own positions), two quality tiers (lo = 1k textures +
  `light_budget 4` — the "dropped 4 light(s)" WARN is by design), and
  the engine-cap raises the scene's shape needs (meshes 512, textures
  128, images 256, draw sets 2048). **c3** — walkability: the human-
  band collider bake (89 prims, the conservative cross² < 1e-8
  degenerate filter), `physics::body_create_trimesh`, the character at
  spawn with step_up 0.4, goldens re-baselined. **c4** — the soundscape
  (§12A's integration testbed): the entrance bed + the occluded source
  (per-tick occlusion-scaled gain, floor 0.15), the two one-shots, the
  three reverb-zone drives (CPU-side — AudioSourceState has no reverb
  send), the 11-prim acoustic scene; found + fixed the per-triangle
  `mat_indices` contract bug (demo + audio.goose docstrings).
  **c5** — the test increment: the teleport-based checkpoint probes
  (input-free, deterministic by construction; bands dual-copied demo +
  verifier), `tools/verify_sponza_run.py` + `verify_sponza_golden.py`
  (both negative-tested), the CI fetch step (cache + the publish guard
  — skip-with-warning while the release asset is unpublished), and the
  determinism proof (golden byte-identical, probes + occ series
  identical across two end-to-end runs). **c6** — the closure: the 25
  planned traceability rows flip (three met* carries recorded per row),
  ADR-15 §17, the release notes' Sponza section, and the real-GPU
  checklist (`docs/checklists/m9-t9-real-gpu.md`). **M9 complete —
  M0..M9 have exited.**

---

## M10 — Complete the editor workflow

**Status:** Planned. Acceptance and scope are specified in REQUIREMENTS
§14, "M10 editor workflow acceptance". Build on the existing shell,
scene serialization, browser and play state machine rather than creating
a second editor. `examples/05_game` is the integration and exit-demo
target; reusable editor behavior belongs in the engine package. Existing
M6 capabilities remain supported. No M10 task is complete until its
tests and the end-to-end workflow pass.

#### M10-T1 · Scene document lifecycle
- **Deps:** M5-T3, M6-T2 · **Covers:** R-ENT-4, R-EDIT-1
- **Work:** Wire New/Open/Save/Save As to the versioned scene format;
  track active path and dirty state across all authoring mutations. Add
  save/discard/cancel on replacement and close, transactional file
  writes and non-destructive load failure, and actionable error UI.
  Resolve and report missing assets without dropping serialized references.
- **Test:** File round-trip through a fresh process preserves supported
  scene data; save-as updates the active path. Exercise dirty prompts,
  cancel, malformed/missing input, missing asset and write failure;
  failed open does not replace the document, and failed save preserves
  the dirty state and any prior destination.

#### M10-T2 · Model library and viewport placement
- **Deps:** M10-T1, M1-T4, M6-T7 · **Covers:** R-ASSET-1, R-ASSET-4,
  R-ASSET-5, R-EDIT-2, R-EDIT-5
- **Work:** Extend the browser/import pipeline to instantiate supported
  glTF/GLB models, resolve mesh/material resources for scene rendering,
  and place independent instances by viewport drop or explicit action.
  Document hit testing and fallback placement, resource ownership and
  supported model features; surface import failures without partial
  entities. Persist path-based references, not runtime GPU handles.
- **Test:** Import a fixture with mesh and material, place two instances,
  modify one independently, save/restart/reopen and verify both render
  and retain their transforms and asset bindings. Invalid and missing
  models report errors without partial placement; exercise resource
  cleanup and repeated placement.

#### M10-T3 · ECS hierarchy and component authoring
- **Deps:** M10-T1, M6-T5, M6-T6 · **Covers:** R-ENT-3, R-ENT-4,
  R-ENT-7, R-EDIT-3, R-EDIT-4
- **Work:** Complete hierarchy creation, selection, rename, deletion,
  reparent/unparent, visibility and locking, and inspector add/edit/
  remove for serialized engine component types. Preserve world
  transforms on reparent, reject cycles and stale handles, clean up
  selection and runtime proxies on deletion, and identify unsupported
  game-defined components explicitly.
- **Test:** Exercise create/edit/reparent/unparent/delete and component
  changes including cycle/stale-handle rejection, world transform,
  selection/proxy cleanup and dirty tracking; save/reopen verifies the
  hierarchy and supported components.

#### M10-T4 · Window play and return
- **Deps:** M10-T1, M6-T9, M5-T9 · **Covers:** R-EDIT-6, R-PHY-9,
  R-INP-2, R-INP-7
- **Work:** Add a same-window game presentation that hides editor UI and
  overlays, transfers input and runs the compiled game's logic/physics
  on the authored scene. The configurable stop-play action defaults to
  Escape and restores the pre-play scene, dirty state, runtime world,
  editor presentation and input without quitting. Preserve existing
  in-editor pause/stop and commit/discard behavior. Surface transition
  and restore failures.
- **Test:** Drive play, game mutation, stop key and return; assert game
  time/physics run, editor UI/input are suppressed during play, the
  pre-play scene and dirty state return, and the editor is interactive.
  Repeat cycles, cover paused and failed transitions, and confirm the
  non-editor game path and existing play-mode tests still work.

#### M10-T5 · Runnable editor integration
- **Deps:** M10-T2, M10-T3, M10-T4 · **Covers:** R-ENT-4, R-EDIT-2,
  R-EDIT-3, R-EDIT-4, R-EDIT-5, R-EDIT-6
- **Work:** Integrate the workflow in `examples/05_game` without relying
  on hard-coded entity handles or a fixed render list for loaded and
  placed entities. Ensure scene replacement and play transitions rebuild
  app-owned game, rendering and physics state from the active scene.
  Document startup, supported assets/components, controls and limitations.
- **Test:** Automated integration covers create, place, save, fresh-process
  reopen, play and stop; checks scene identity and rendered model evidence.
  A windowed checklist verifies visible placement, hierarchy manipulation,
  fullscreen-in-window play, input routing and return to the editor.

#### M10-T6 · Editor completion gate
- **Deps:** M10-T5 · **Covers:** R-ENT-4, R-EDIT-1, R-EDIT-2, R-EDIT-3,
  R-EDIT-4, R-EDIT-5, R-EDIT-6, R-EDIT-14
- **Work:** Run the M10 acceptance workflow and relevant existing editor,
  scene, asset, physics and shipping-exclusion regression checks. Update
  API, architecture and user documentation and record actual evidence
  and any remaining limitations without marking unverified work complete.
- **Test:** M10 task tests and interactive checklist pass; editor and
  shipping-game builds retain their expected behavior and exclusion;
  traceability checks remain green.

---

---

## Appendix A — Requirement → Task Traceability (summary)

| Requirements section | Tasks |
|---|---|
| §4 Platform/window | M0-T4, M0-T5, M0-T7 |
| §5 Entities/scene | M1-T11, M5-T1..T3, M10-T1/T3/T5/T6 |
| §6 Physics | M4-T1..T10 |
| §7 Extension model | M0-T2, M5-T9, M5-T10, M7-T1/T5 |
| §8 Assets | M1-T2..T6, M6-T7/T8, M10-T2 |
| §9 Renderer | M0-T6..T9, M1-T7/T7-R/T9/T10, M2-T1..T6, M6-T11 |
| §10 Input/actions | M0-T5, M5-T4..T6, M6-T13 |
| §11 Camera | M1-T8, M4-T6, M6-T3 |
| §12 Skybox | M1-T9/T10 |
| §12A Spatial audio | M9-T1..T9 |
| §12B Walkable Sponza demo | M8-T3, M9-T9 |
| §13 Animation | M3-T1..T8, M6-T15 |
| §14 Editor | M6-T1..T16, M10-T1..T6 |
| §15 Game loop/services | M0-T8/T10, M5-T7..T9 |
| §16 Non-functional | M0-T3, M4-T3/T5, M5-T7, M6-T16, M7-T1..T6, M8-T3 |
| Cross-cutting closure | M8-T1..T6 |

## Appendix B — Spike/ADR register

| ADR | Task | Decision needed |
|---|---|---|
| ADR-01 | M0-T2 | Module import semantics & layout confirmation; `vec` vs stdlib math |
| ADR-02 | M0-T9 | SPIR-V version & Vulkan memory model |
| ADR-03 | M1-T3 | cgltf shim vs Goose glTF port |
| ADR-04 | M1-T5 | glTF node → draw strategy (bake vs per-node) |
| ADR-05 | M1-T6 | Material data layout & the .mat sidecar schema |
| ADR-06 | M4-T2 | Custom `eng_jolt_*` shim over raw Jolt v5.7.0 — JoltC rejected (no tags, churning API, both repos); HelloWorld spike ported through the shim, surface table in `docs/decisions/ADR-06-joltc-vs-custom-jolt-c-shim.md` |
| ADR-07 | M5-T2 | Generic per-type component stores vs side tables |
| ADR-08 | M5-T10 | Game reload workflow feasibility |
| ADR-09 | M6-T1 | cimgui vs hand-rolled ImGui shim |
| ADR-10 | M6-T14 | Slang runtime hot-reload ship/no-ship |
| ADR-11 | M6-T16 | Editor native exclusion mechanism verification |
| ADR-12 | M2-T4 | Spot & point shadow strategy — spot = shared 2D atlas tiles (per-light targets / cube maps rejected); point shadows deferred to v1.1 |
| ADR-13 | M8-T1 | Deterministic sim math — pin the 05_game gameplay-hash transcendentals (sin/cos/atan2 f64) in a new `eng_detmath` shim; 04_physics uses stable metadata and tolerant pose checks |
| ADR-14 | M8-T2 | Spatial audio backend — Steam Audio 4.8.1 verified (Apache-2.0, platform matrix, core-API bake surface, ARM64 HRTF caveat + workaround) and kept as the v0.2 spatialization backend; miniaudio (PD/MIT-0) as the engine-owned device/decode layer; OpenAL Soft recorded as the fallback stack with re-evaluation triggers |
| ADR-15 | M9-T1 | Audio spike validation — pin the exact phonon API surface, miniaudio decode matrix, coordinate convention, and fallback matrix; builds on the ADR-14 backend decision (M8-T2) |
