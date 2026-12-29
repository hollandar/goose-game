# Requirements traceability — v0.1

**Milestone:** M8-T5 (PLAN.md) · **Date:** 2026-12-29 · **Scope:** every
`R-*` requirement in REQUIREMENTS.md (104 ids) → the task that delivered
it → the verification that proves it → its v0.1 status.

**Where statuses live.** REQUIREMENTS.md is the adopted spec and stays as
written; this matrix is the single source of truth for per-requirement
disposition (the M7-T7 "update statuses" item). Vocabulary:

- **met** — delivered and verified (96 of 104)
- **met\*** — delivered on the requirement's stated terms, with a scoped
  sub-item explicitly carried (5)
- **deferred** — not delivered in v1; owner + trigger recorded below (2)
- **descoped** — explicitly out of v1 scope per the requirement text (1)

The task column is derived from PLAN.md's **Covers:** lines (every id is
accounted for: 102 mapped directly, 2 structural/pointer rows dispositioned here
with evidence from the code/tests/ADRs — none orphaned). Cross-references: DESIGN §19 (open
items) is closed out in DESIGN.md itself; the milestone records live in
docs/checklists/.

## The matrix

### §3 Architecture overview

| R-ID | Task | Verification (test / demo / ADR / record) | Status |
|---|---|---|---|
| R-ARCH-1 | M0-T2 | Repo structure: `engine.goose` package entry + `engine.build` sidecar + CMake native tree (`src/`, `CMakeLists.txt`); ADR-01; `goose check`/`goose build` run on every CI job | met |
| R-ARCH-2 | M0-T2, M7-T1, M8-T4 | Per-subsystem modules (engine/render/scene/physics/assets/anim/input/camera/sky/editor), each a narrow API; doc_lint's public/private contract enforces the boundary (794/794, CI gate); M8-T4: tools/check_boundary.py (B1 internal-import / B2 cross-module-privacy / B3 flat-extern) + docs/arch/boundaries.md (import graph + audit), CI gate | met |
| R-ARCH-3 | M0-T8 | Engine owns window/swapchain/timing; game code drives `update` per frame through the engine loop (engine.goose frame path, M0-T8); examples/05_game + tutorial demonstrate the contract | met |

### §4 Platform & window layer

| R-ID | Task | Verification (test / demo / ADR / record) | Status |
|---|---|---|---|
| R-PLAT-1 | M0-T4 | ctest `window`; test/unit/10_event_decode; engine.goose window API (size/resize/title/fullscreen/close) | met |
| R-PLAT-2 | M0-T4, M0-T5 | ctest `window` (event decode); test/unit/10_event_decode; input.goose feed path | met |
| R-PLAT-3 | M0-T4, M8-T5 | v1 scope as written: one game window + editor viewports rendered into it (editor.goose); M8-T5 future-safety verified: test/unit/221_two_windows creates/destroys two windows through the public handle API (distinct handles, per-window event-queue independence via inject_resize, close invalidates the handle, slot reusable); v1 renders the primary only | met |
| R-PLAT-4 | M0-T5, M0-T6, M0-T7 | ctest `swapchain`; test/unit/30_swapchain; swapchain recreation on resize/focus loss (engine.goose recreate_swapchain, ERR_OUT_DATE path); vsync toggle (LOOP-6 CLI) | met |
| R-PLAT-5 | M0-T5 | engine.goose defaults: 1280×720, resizable, vsync on, validation layers in debug; test/unit/50_logging_config | met |

### §5 Entity framework & scene

| R-ID | Task | Verification (test / demo / ADR / record) | Status |
|---|---|---|---|
| R-ENT-1 | M1-T11, M5-T1 | ADR-07 (generation-validated stores, stale handles detectable); test/unit/197_store, 198_serialization | met |
| R-ENT-2 | M5-T2 | ADR-07 generic stores; the required component set ships in scene.goose (Transform/WorldTransform/MeshRenderer/SkinnedMesh/Animation/Light/Camera/RigidBody/CharacterController/Script-tag); test/unit/197_store | met |
| R-ENT-3 | M1-T11, M5-T1 | scene.goose hierarchy (Transform.parent + dirty-flag world-transform cascade); set_parent with world-preserving bake (M5-T1); test/unit/110_scene | met |
| R-ENT-4 | M1-T11, M5-T3 | scene.goose save/load (flat, versioned format; ids + components + hierarchy + asset refs by path); test/unit/198_serialization; examples/01_scene room.scene | met |
| R-ENT-5 | M5-T2 | scene.goose ECS API (query, add/remove, iterate); exercised end-to-end by examples/05_game and the editor | met |
| R-ENT-6 | M5-T3 | scene.goose prefab_instantiate (saved fragment + overrides); test/unit/195_scene_polish | met |
| R-ENT-7 | M5-T1 | scene.goose entity_delete (generation bump invalidates handles); physics-proxy teardown; test/unit/196_physics_delete | met |

### §6 Physics (Jolt)

| R-ID | Task | Verification (test / demo / ADR / record) | Status |
|---|---|---|---|
| R-PHY-1 | M4-T1, M4-T2 | ctest jolt/jolt_core/jolt_world; test/unit/180_physics; ADR-06 (custom shim over Jolt v5.7.0) | met |
| R-PHY-2 | M0-T8, M4-T5 | M0-T8 harness + M4-T5 fixed-step sync; test/unit/40_accumulator, 185_physics_interp; demo 04_physics 600-step gauntlet | met |
| R-PHY-3 | M4-T3 | ctest jolt_casts; test/unit/192_physics_casts | met |
| R-PHY-4 | M4-T4, M4-T8 | ctest jolt_constraints; test/unit/193_physics_constraints | met |
| R-PHY-5 | M4-T6 | ctest jolt_character; test/unit/190_physics_character; demo 04_physics CharacterVirtual | met |
| R-PHY-6 | M4-T7 | test/unit/191_physics_camera; camera fp_bind_physics (camera.goose) | met |
| R-PHY-7 | M4-T4 | ctest jolt_debug; test/unit/194_physics_debug_draw | met |
| R-PHY-8 | M4-T3 | ctest jolt_world; test/unit/180_physics (world lifecycle, M4-T3 harness) | met |
| R-PHY-9 | M4-T4, M8-T5 | physics.goose world_reset (M4-T4, b05ae8d) — editor stop/level-restart path; M8-T5: eng_jolt_world_reset recreates the PhysicsSystem + temp allocator (Jolt-internal residue that survived body destruction is purged), reset-and-replay hash-identical for 600 steps × 3 runs (test/unit/219_physics_reset_replay) | met |
| R-PHY-10 | M8-T1, M8-T5 | Cross-host golden identity is now pinned by design (ADR-13): the sim path's transcendentals (camera.goose sin/cos, 05_game atan2) go through eng_detmath — fixed scalar algorithms, -ffp-contract=off, zero libm references — closing the libm IFUNC lottery (M7-T6 record) at the root. ctest test_core: ULP envelope vs host libm, 21-case C99 table bit-exact, pinned sin(PI) bits (the root-cause value); goldens verified on the reference host (the pin reproduces the committed bits — no re-pin). M8-T5: determinism now holds through the reset path too — reset-and-replay hash-identical for 600 steps × 3 runs (test/unit/219_physics_reset_replay; eng_jolt_world_reset recreates the PhysicsSystem + temp allocator). Cross-arch (macOS/Windows) hash identity expected identical; recorded at the next manual sign-off | met* |

### §7 Extension language (Goose as the game layer)

| R-ID | Task | Verification (test / demo / ADR / record) | Status |
|---|---|---|---|
| R-EXT-1 | M5-T9 | M5-T9; Goose import model — path and git forms both documented (README) and CI-tested (fresh-clone gate) | met |
| R-EXT-2 | M5-T9 | M5-T9; the engine ships as a Goose package importable by path (tutorial) and by git tag (README, fresh-clone gate green) | met |
| R-EXT-3 | M5-T1..T3, M5-T5/T6 | ECS systems as functions over stores (scene.goose each_with, ADR-07); examples/05_game systems + tutorial steps 3–4; no inheritance needed | met |
| R-EXT-4 | M5-T10 | M5-T10; editor exclusion via the import mechanism itself — ADR-11 verified shipping builds drop ImGui/Slang objects (nm audit + size diff) | met |
| R-EXT-5 | structural (all tasks), M8-T4 | Structural: every engine↔game boundary is a flat `extern fn` (flat values only across all module signatures); goose check + doc_lint gates; DESIGN constraint C-3; M8-T4: check_boundary B3 enforces the flat-signature rule repo-wide (`&` on flat types allowed — the sanctioned FFI out-param pattern; growable/static-capacity tails + thread_fn rejected) | met |
| R-EXT-6 | M7-T1 | M7-T1: generated docs/api/ index (gen_api) + per-module doc comments with examples; TUTORIAL.md | met |
| R-EXT-7 | M8-T5 | Explicitly not planned for v1 (requirement text); REQUIREMENTS §18.14 (M8-T5) records the standing non-goal — Goose whole-program compilation (ADR-01) rules out runtime game-code loading; revisit trigger unchanged (hot-reload limits proving painful → data-driven behavior-tree/component-graph alternative) | descoped |

### §8 Assets & model loading

| R-ID | Task | Verification (test / demo / ADR / record) | Status |
|---|---|---|---|
| R-ASSET-1 | M1-T3 | ctest gltf; test/unit/80_gltf; ADR-03 (cgltf shim) + ADR-04 (node/draw strategy) | met |
| R-ASSET-2 | M1-T2 | ctest assets; test/unit/70_texture; embed_file asset path (committed SPIR-V precedent, M7-T4) | met |
| R-ASSET-3 | M1-T2, M1-T5 | test/unit/90_registry; assets.goose registry + decode chain | met |
| R-ASSET-4 | M1-T4 | ctest mesh; test/unit/95_mesh; geometry.goose | met |
| R-ASSET-5 | M1-T5 | test/unit/90_registry, 95_mesh (M1-T5 registry/chain integration) | met |
| R-ASSET-6 | M6-T7 | test/unit/96_material; ADR-05 (material data + mat schema); editor material panel (test/unit/210) | met |
| R-ASSET-7 | M1-T6 | test/unit/85_anim; tools/gen_anim_fixtures.py; demo 03_anim | met |
| R-ASSET-8 | M1-T2..T6, M6-T7, M8-T5 | Async-capable design holds — uploads are async (staging ring + fence; mesh_wait/texture_wait, assets.goose) behind a synchronous-callable interface; M8-T5: progress reporting shipped — stepped batch API (batch_begin_paths/batch_begin_mem → batch_step → batch_progress → batch_finish/batch_close): begin records the work, each step processes one unit (decode → async upload issue), done/total advance monotonically; test/unit/218_asset_batch pins monotonic progress + byte-identical results vs the per-item image_load_mem + texture_upload path | met |

### §9 Renderer (Vulkan)

| R-ID | Task | Verification (test / demo / ADR / record) | Status |
|---|---|---|---|
| R-REN-1 | M0-T6, M0-T7 | ctest render/readback; demo 00_triangle; test/unit/20_render_device | met |
| R-REN-2 | M0-T6..T9, M1-T7, M2-T1..T6, M8-T5 | Explicit pass ordering + explicit barriers in the engine frame path; M8-T5: declared render graph shipped — render.goose Graph (resource table + ordered passes + barriers: graph_new/add_res/add_pass/add_barrier) + graph_validate hazard detection (GRAPH_UNDECLARED undeclared resource, GRAPH_NO_BARRIER read-after-write with no barrier after the last write, GRAPH_BAD_BARRIER unknown names); engine_graph declares the recorder's order (shadow → opaque → skybox → transparent → post → UI/editor) + its two explicit barriers, validates GRAPH_OK; test/unit/222_render_graph pins every code + the engine graph. Runtime graph execution (barriers inferred from the declaration at exec time) = v1.1 follow-up; the recorder keeps explicit barriers (the requirement's "or explicit barriers" branch) | met |
| R-REN-3 | M1-T7, M1-T7-R | test/unit/97_pbr_sphere (GGX); M1-T7-R closed every issue #1 review finding | met |
| R-REN-4 | M1-T10 | test/unit/120_lights, 130_light_types (M1-T10) | met |
| R-REN-5 | M2-T1, M2-T2 | test/unit/140_directional_shadows, 141_csm (M2-T1/T2) | met |
| R-REN-6 | M2-T2, M2-T2, M2-T4 | test/unit/142_spot_shadows, 143_spot_budget; ADR-12 (spot shadow atlas) | met |
| R-REN-7 | M2-T5 | test/unit/144_post_tonemap (M2-T5) | met |
| R-REN-8 | → §12 | Pointer row — skybox is §12; met via R-SKY-1/2/4 below (M8-T5 completed R-SKY-2's three controls: rotation/intensity/blur) | met |
| R-REN-9 | M2-T6 | test/unit/145_render_settings (M2-T6) | met |
| R-REN-10 | M0-T9 | test/unit/30_swapchain; ctest swapchain; swapchain generation counter (engine.goose) | met |
| R-REN-11 | M0-T6, M7-T2 (measured), M8-T5 | Device-local/host-visible selection per usage (src/render/eng_render.c); zero per-frame steady-state churn MEASURED (docs/perf/m7-t2.md) + now suite-gated: test/unit/220_render_mem_loop runs a 60-frame loop with the memory counters at zero bytes / zero allocations. M6-T11 memory-estimate follow-up on the backlog is measurement polish, not a requirement gap | met |
| R-REN-12 | M0-T6..T9, M6-T16 | One engine frame path for game and editor; the editor adds gizmo/overlay passes only (editor.goose); ADR-11 verifies the shipping-build exclusion | met |

### §10 Input & bindable actions

| R-ID | Task | Verification (test / demo / ADR / record) | Status |
|---|---|---|---|
| R-INP-1 | M5-T4 | test/unit/199_actions; input.goose action system (M5-T4) | met |
| R-INP-2 | M5-T4 | test/unit/199_actions, 202_events (M5-T4) | met |
| R-INP-3 | M5-T5 | test/unit/200_rebind; bind_default/reset_to_defaults; ERR_CONFLICT rebinding flow (M5-T5) | met |
| R-INP-4 | M5-T6 | test/unit/199_actions, 201_context (M5-T6) | met |
| R-INP-5 | M1-T8 | camera.goose mouse capture (eng_window_set/get_cursor_mode); test/unit/98_fp_camera (M1-T8) | met |
| R-INP-6 | M8-T5 | All four clauses shipped: standard mapping (GLFW glfwGetGamepadState Xbox-style layout — input.goose GP_AXIS_*/GP_BTN_* + GamepadState), deadzones (gamepad_stick radial + gamepad_axis per-axis, dz clamped [0, 0.99], magnitude rescaled [dz,1]→[0,1]), vibration hooks (gamepad_vibrate pass-through seam — GLFW has no haptics API: accepted-and-dropped, documented; backend-agnostic), hot-plug events (Event.GamepadConnected/GamepadDisconnected folded into engine::pump; C device table in eng_window.c shared by both backends; GLFW joystick callback + per-pump standard-mapping poll). test/unit/223_gamepad golden: scripted connect/input/disconnect lifecycle + deadzone cases; 10_event_decode extended with both kinds. SRC_GAMEPAD action-binding integration (polled-state edges folded into update()) = v1.1 follow-up — the requirement text asks for mapping/deadzones/vibration/hot-plug | met |
| R-INP-7 | M5-T4 | test/unit/199_actions (M5-T4) | met |

### §11 Camera & first-person controller

| R-ID | Task | Verification (test / demo / ADR / record) | Status |
|---|---|---|---|
| R-CAM-1 | M1-T8 | camera.goose first-person fly controller; test/unit/98_fp_camera; checklist m1-t8-fp-camera | met |
| R-CAM-2 | M1-T8, M4-T6 | fp_bind_physics (gravity/jump/collide flight); test/unit/190_physics_character, 191_physics_camera; demo 04_physics | met |
| R-CAM-3 | M1-T8, M4-T6 | Fly/no-clip is the default movement mode; gravity/jump toggles live in the physics-bound controller (camera.goose header, M1-T8/M4-T6). Smooth-follow modes carried — requirement scopes them 'for third-person later' | met\* |
| R-CAM-4 | M6-T3 | test/unit/204_editor_camera; editor orbit/free camera (M6-T3) | met |
| R-CAM-5 | M8-T4 | camera.goose ShakeState envelope — shake_new/kick/update/offset/angles: API-only hooks (the requirement asked for API-only, effects authored game-side), detmath-pinned per ADR-13; test/unit/217_camera_shake (envelope stacking / phase shape / decay / bit-identity / render-copy application); docs/arch/camera.md | met |

### §12 Skybox & atmosphere

| R-ID | Task | Verification (test / demo / ADR / record) | Status |
|---|---|---|---|
| R-SKY-1 | M1-T9, M1-T10 | ctest sky; test/unit/99_skybox, 100_ibl; demo 02_lit | met |
| R-SKY-2 | M1-T9, M8-T5 | Three controls exposed: rotation (yaw/pitch/roll — the sky_block rotation columns), intensity/exposure, blur (M8-T5: the Environment.blur field — the environment-level reflection-blur control point; test/unit/99_skybox pins the round trip through the singleton + the default); per-surface blur ships via the IBL chain (material roughness selects a mip on the prefiltered cube, R-REN-5); consuming the global value as a render-side IBL mip-bias uniform = v1.1 follow-up (REQUIREMENTS §18.13, owner render). test/unit/100_ibl: IBL from the sky fixture (tools/gen_sky_fixture.py) | met |
| R-SKY-3 | M8-T5 | Stretch item — procedural sky / runtime IBL generation not in v1 (sky is fixture/file-sourced); REQUIREMENTS §18.15 (M8-T5) records the v1.1 deferral with owner + extension point: sky::set_environment is the single consumer of sky parameters (the skybox pass draws it, the IBL chain samples it), so a runtime-generated sky only needs to produce an Environment (texture + rotation + intensity) and optionally drive the sun direction — the day/night-cycle hook is the same seam. No v1 code claims this | deferred |
| R-SKY-4 | M1-T9, M8-T5 | test/unit/99_skybox — exponential distance fog (the requirement's v1 minimum): frames A/B/C verify the color + density parameter changes per pixel (density-0 reference; 0.06 checked against the per-pixel lerp(fog, shade, exp(-density*t)) reference + the fog golden pair — far quads move toward the fog color); sky.goose fog API (fog_new/set_fog/pack_fog → mesh_pbr frame slot 44, fog_frame_index). Height fog + sky-tied color are stretch above the v1 minimum (sky.goose header); M8-T5 audit confirmed the fog parameter coverage | met |

### §13 Animation

| R-ID | Task | Verification (test / demo / ADR / record) | Status |
|---|---|---|---|
| R-ANIM-1 | M3-T1 | test/unit/85_anim; tools/gen_anim_fixtures.py; demo 03_anim | met |
| R-ANIM-2 | M3-T2 | test/unit/150_skinning | met |
| R-ANIM-3 | M3-T3, M3-T7 | test/unit/155_playback, 160_blend | met |
| R-ANIM-4 | M3-T4 | test/unit/165_statemachine | met |
| R-ANIM-5 | M3-T5 | test/unit/175_anim_events | met |
| R-ANIM-6 | M3-T6 | test/unit/216_pose_mem; demo 03_anim | met |
| R-ANIM-7 | M3-T3 | test/unit/155_playback (M3-T3) | met |
| R-ANIM-8 | M8-T5 | v1 out-of-scope per the requirement text ("may be stubbed"); REQUIREMENTS §18.16 (M8-T5) records the v1.1 deferral with owner + the documented stub: the anim.goose header note — the extension point is the existing pose/bone API (pose_at's output, skeleton_palette's joint matrices, applied after clip evaluation and before skinning); two-bone IK for feet/arms is the expected first step. No constraint solver or dedicated API ships in v1 | deferred |

### §14 Editor (ImGui)

| R-ID | Task | Verification (test / demo / ADR / record) | Status |
|---|---|---|---|
| R-EDIT-1 | M6-T1, M6-T2 | ADR-09 (binding choice, M6-T1 spike); editor.goose module; goose check on editor import | met |
| R-EDIT-2 | M6-T3, M6-T4 | test/unit/204_editor_camera (M6-T3/T4) | met |
| R-EDIT-3 | M6-T5 | test/unit/207_editor_hierarchy (M6-T5) | met |
| R-EDIT-4 | M6-T6 | test/unit/208_editor_inspector (M6-T6) | met |
| R-EDIT-5 | M6-T7 | test/unit/210_material_editor (M6-T7) | met |
| R-EDIT-6 | M6-T9 | test/unit/209_editor_browser (M6-T9) | met |
| R-EDIT-7 | M6-T8, M6-T14 | Delivered on the requirement's own fallback branch (ADR-10, M6-T14 spike): shader-source edits recompile via the build-time path + editor restart; the live-preview promise is material parameters (M6-T8 uniform-driven preview). Live shader-source recompile carried to v1.1, scoped by ADR-10 | met\* |
| R-EDIT-8 | M6-T15 | test/unit/214_anim_preview; checklist m6-t15-anim-preview | met |
| R-EDIT-9 | M4-T9, M6-T10 | test/unit/194_physics_debug_draw; editor physics debug view (M4-T9/M6-T10) | met |
| R-EDIT-10 | M6-T10, M6-T11 | test/unit/211_profiler (M6-T10/T11) | met |
| R-EDIT-11 | M0-T10, M6-T12 | test/unit/212_console; engine.goose console panel (M0-T10 backend, M6-T12) | met |
| R-EDIT-12 | M6-T13 | test/unit/213_keybinds; checklist m6-t13-keybinds | met |
| R-EDIT-13 | M6-T2, M8-T4 | Layout persists via editor.ini + bindings via the bindings file, both in the per-user config directory (test/unit/50_editor, 200_rebind); M8-T4 audit: open-scenes/selection/viewport-camera are app-owned runtime state (the game app owns the scene world + camera; selection = session-scoped handles) — carried as an intentional v1 limitation (REQUIREMENTS §18 item 12) | met\* |
| R-EDIT-14 | M6-T16 | ADR-11 (exclusion mechanism verified: nm audit + size diff across four builds); shipping games drop ImGui/Slang objects; cimgui-vs-hand-rolled decided by ADR-09 | met |

### §15 Game loop & engine services

| R-ID | Task | Verification (test / demo / ADR / record) | Status |
|---|---|---|---|
| R-LOOP-1 | M0-T8, M5-T9 | test/unit/40_accumulator; fixed-step accumulator (M0-T8) | met |
| R-LOOP-2 | M0-T8, M5-T8 | ctest render/readback; frame pacing + presentation (M0-T8/M5-T8) | met |
| R-LOOP-3 | M5-T7 | test/unit/203_time (M5-T7) | met |
| R-LOOP-4 | M0-T10 | engine.goose config layering (M0-T10); test/unit/50_logging_config | met |
| R-LOOP-5 | M0-T10 | engine.goose logging (M0-T10); test/unit/50_logging_config, 212_console | met |
| R-LOOP-6 | M0-T10 | engine.goose config_apply_arg: --title/--window-size/--vsync/--validation/--vulkan-device/--scene/--editor (M0-T10, 222309b); the CI headless runs and demos use these flags | met |

### §16 Non-functional requirements

| R-ID | Task | Verification (test / demo / ADR / record) | Status |
|---|---|---|---|
| R-NF-1 | M7-T2 | docs/perf/m7-t2.md: worst p95 4.227 ms vs the 16.667 ms budget (3.9× headroom) on the reference scene. Caveat recorded per the task's documented-gap rule: measured on an R9700 (above the ~RTX 3060 target class; no 3060-class hardware on hand) | met |
| R-NF-2 | M7-T2 | docs/perf/m7-t2.md: peak device memory 65.0 MiB vs the 2 GB ceiling; per-frame churn measured zero | met |
| R-NF-3 | M7-T3 | CI ASan/UBSan window-test job (ci.yml; UBSan halt_on_error=1); shim builds -Wall -Werror; validation-clean steps on every demo gate; Goose's memory safety is the language guarantee (no unsafe in engine code) | met |
| R-NF-4 | M8-T1 (with R-PHY-10) | Landed with R-PHY-10 (ADR-13) — the sim path's transcendentals are pinned via eng_detmath, so golden identity is host-independent by construction on the hashed path; the structural image goldens continue to absorb render-side ULP variance per the GPU caveat | met* |
| R-NF-5 | M7-T3, M7-T6 | CI windows job green (MSVC, blocking) + linux primary; macOS manual sign-off recorded (docs/checklists/m7-t6-windows-macos.md — Apple M5, MoltenVK 1.4.2) | met |
| R-NF-6 | M0-T1, M7-T4 | Fresh-clone CI job green: README walkthrough + git-import gate (anonymous clone of the v0.1 tag); tools/verify_fresh_clone.py; committed SPIR-V so git import compiles as-is (M7-T4) | met |
| R-NF-7 | M7-T1, M7-T5 | doc_lint --compile gate 794/794 + gen_api --check drift gate (CI); docs/api/ generated index; docs/arch/ subsystem pages; TUTORIAL.md + five companion branches (verify_tutorial 5/5) | met |
| R-NF-8 | M0-T3, M7-T3 | ctest 21/21 + Goose suite 76/76 (ECS/math/serialization/registry/actions unit tests) + golden verifies for demos 00–05 + 600-step physics smoke (demo 04) + headless render (ctest render/readback) | met |

## Carried, deferred, descoped — the v0.1 ledger

| Item | Disposition | Owner / trigger |
|---|---|---|
| R-PHY-10 + R-NF-4 (cross-host deterministic golden) | **resolved 2026-12-28 — PLAN M8-T1 (ADR-13)**: sim-path transcendentals pinned via eng_detmath (3-term Cody-Waite + Taylor kernels, -ffp-contract=off, zero libm); the libm IFUNC lottery is closed at the root; goldens verified on the reference host (the pin reproduces the committed bits — no re-pin); cross-arch identity expected, recorded at the next manual sign-off | engine · **done (M8-T1)** |
| R-INP-6 (gamepad) | **resolved 2026-12-29 — PLAN M8-T5**: standard mapping + deadzones + vibration hooks + hot-plug events all shipped (backend-agnostic C device table in eng_window.c; GLFW standard-mapping poll + joystick callback; Event.GamepadConnected/Disconnected; input.goose gamepad_state/stick/axis/vibrate); test/unit/223_gamepad golden + 10_event_decode extended | engine · **done (M8-T5)**; SRC_GAMEPAD action-binding integration = v1.1 (polled-state edges folded into update()) |
| R-CAM-5 (camera shake API surface) | **resolved 2026-12-29 — PLAN M8-T4**: ShakeState envelope shipped (shake_new/kick/update/offset/angles — API-only per the requirement, effects authored game-side; detmath-pinned per ADR-13); test/unit/217_camera_shake | engine · **done (M8-T4)** |
| R-ASSET-8 (progress reporting) | **resolved 2026-12-29 — PLAN M8-T5**: stepped batch API (batch_begin_paths/mem → batch_step → batch_progress → batch_finish/close) — monotonic done/total, results byte-identical to the per-item path; test/unit/218_asset_batch | engine · **done (M8-T5)** |
| R-CAM-3 (smooth follow) | **met\*** — fly/no-clip + gravity/jump delivered; smooth follow scoped "for third-person later" | engine · when third-person lands |
| R-REN-2 (render-graph abstraction) | **met — declared I/O shipped M8-T5**: Graph resource table + ordered passes + barriers + graph_validate hazard detection (GRAPH_UNDECLARED / NO_BARRIER / BAD_BARRIER); engine_graph validates the recorder's order + barriers (test/unit/222_render_graph). The runtime executor (barriers inferred from the declaration at exec time) stays the improvement branch — the recorder keeps explicit barriers (the requirement's allowed branch) | engine · executor = v1.1 improvement |
| R-EDIT-7 (live shader recompile) | **met\*** — delivered via the requirement's fallback branch (ADR-10: build-time recompile + editor restart; material-parameter live preview via M6-T8); live shader-source recompile scoped for v1.1 by the spike | engine · v1.1, path scoped in ADR-10 |
| R-EDIT-13 (editor session-state persistence) | **met\*** — layout (editor.ini) + bindings persist per user directory (M8-T4 audit); open-scenes/selection/viewport-camera are app-owned runtime state, not shell state — carried as an intentional v1 limitation (REQUIREMENTS §18 item 12); a session-restore feature belongs to the app consuming the shell | engine · v1.1 candidate, app-side |
| R-ANIM-8 (IK) | **deferred v1.1 — recorded M8-T5** (§18.16): the documented stub is anim.goose's header note (extension point: the pose/bone API, after clip evaluation, before skinning); two-bone IK for feet/arms is the expected first step | engine · v1.1 |
| R-EXT-7 (interpreted logic layer) | **descoped** — explicitly not planned; recorded as the standing non-goal M8-T5 (§18.14 — ADR-01 whole-program compilation rules out runtime game-code loading); revisit if hot-reload limits prove painful | — |
| R-SKY-3 (procedural sky / runtime IBL) | **deferred v1.1 — recorded M8-T5** (§18.15): stretch scope; extension point = the Environment-production seam (sky::set_environment is the single consumer) + the sun-direction hook for a day/night cycle | render · v1.1 |
| R-SKY-2 (global blur-bias consumption) | **follow-up recorded M8-T5** (§18.13): the Environment.blur parameter is exposed + round-trip tested (99_skybox); per-surface blur ships via the IBL roughness→mip chain (R-REN-5); consuming the global environment-level value as a render-side IBL mip-bias uniform = v1.1 | render · v1.1 |

Backlog items that are *measurement polish, not requirement gaps* (tracked
separately, not statuses here): M6-T11 memory estimate, D16→D32 sweep, the
shutdown-cascade SIGABRT issue, issue #3 diagnosis.

## DESIGN §19 cross-check

All ten §19 open items are closed or carried with an owner in DESIGN.md
(updated by this task): items 1/2/6/8/9 were already struck through by
ADR-01/07/06/02; items 4/5/7 are struck through here by ADR-09/03/10
(resolved at their spike tasks but never marked); item 3 (public name) and
item 10 (ECS storage density) carry with owners — see DESIGN §19.

