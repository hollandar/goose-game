# DESIGN — Code Structure & Architecture

Status: Draft v0.1 — 2026-12-10
Companion to: `REQUIREMENTS.md` (what we build) · `PLAN.md` (in what order)

This document defines the proposed code structure for the engine and the
design decisions behind it. It is grounded in verified Goose behavior
(package layout of the shipped `gfx` package, `docs/packages.md`, the
installed v2026.6 stdlib) — items that still need verification are
collected in §19.

---

## 1. Guiding Principles

1. **Goose-first.** All engine logic (ECS, scene graph, actions, animation
   state machines, asset registry, editor panels) is written in Goose.
   Native C/C++ exists *only* at the boundary: GLFW, Vulkan object
   management, Jolt, ImGui, glTF parsing, image decoding, Slang runtime.
2. **Thin, boring shims.** Shims expose flat C: opaque handles (`u64`),
   error codes, POD structs, byte slices. No C++ types cross (Constraint
   C-1). No logic lives in shims beyond translation.
3. **Flat data at every boundary** (Constraint C-3). Anything crossing
   into C, or that must be serializable, is plain data. This matches
   Goose's inline memory model and the ECS choice in REQUIREMENTS §5.
4. **Reuse the stdlib.** `math`, `mat`, `quat`, `json`, `binary`,
   `dictionary`, `slot_pool`, `slice_pool`, `os`, `exception` already
   exist. The engine adds only what is missing (geometry: AABB/Ray/Plane/
   Frustum; engine handles; timing).
5. **The editor is a mode, not a second program.** It shares the runtime
   renderer (R-REN-12) and is linked in only when its symbols are
   referenced (§15.5).
6. **Compile-time composition** (Constraint C-2). Games are Goose
   programs importing the engine package; there is no runtime plugin
   system. Callbacks use Goose's trailing-block sugar — function values
   cannot be stored, so the API is shaped around blocks and generic
   parameters (§5).
7. **Testable at every layer.** Pure-Goose logic is unit-testable
   directly; native shims get ctest; the whole engine runs headless on
   lavapipe (SwiftShader) in CI (§17).

---

## 2. Repository Layout

The repo root **is** the engine package root (a Goose package is a
directory; modules are flat files beside the entry, exactly like the
shipped `gfx` package with its `gfx.goose` / `audio.goose` / `ui.goose`).

```
game/                              # repo root == engine package "engine"
├── engine.goose                   # entry module: namespace engine
│                                  #   init/run/config/version/frame hooks
├── engine.build                   # sidecar:
│                                  #   cmake_target = "engine_native";
│                                  #   main_thread_only = true;
├── CMakeLists.txt                 # native build: fetched deps + shims
│                                  #   → static lib engine_native
├── CMakePresets.json              # dev / ci / asan / release presets
│
├── render.goose                   # namespace render  — Vulkan device,
│                                  #   swapchain, frame graph, passes,
│                                  #   materials, pipeline cache, debug draw
├── scene.goose                    # namespace scene   — entities, hierarchy,
│                                  #   built-in components, world transforms,
│                                  #   scene serialization
├── assets.goose                   # namespace assets  — registry, glTF &
│                                  #   texture import, material assets
├── anim.goose                     # namespace anim    — skeletons, clips,
│                                  #   playback, blending, state machine
├── physics.goose                  # namespace physics — Jolt world, bodies,
│                                  #   character controller, casts
├── input.goose                    # namespace input   — event queue, actions,
│                                  #   bindings, contexts, persistence
├── editor.goose                   # namespace editor  — ImGui editor shell,
│                                  #   panels, viewport, play modes
│                                  #   (imported only by editor roots)
│
├── src/                           # native shim sources (see §6)
│   ├── include/eng_*.h            # public C headers of every shim
│   ├── window/                    # eng_window_*   (GLFW wrapper)
│   ├── vulkan/                    # eng_vk_*       (instance/device/swapchain/
│   │                              #   command buffers; Vulkan C API is C, but
│   │                              #   Goose has no pointers → shim required)
│   ├── render/                    # eng_render_*   (pipelines, pass plumbing)
│   ├── assets/                    # eng_assets_*   (cgltf + stb wrappers)
│   ├── physics/eng_jolt_*.cpp     # extern "C" over Jolt Physics
│   ├── editor/eng_imgui_*.cpp     # extern "C" over ImGui (editor builds)
│   └── slang/eng_slang_*.cpp      # editor-only hot-reload runtime (§8.4)
│
├── shaders/                       # Slang sources (see §8)
│   ├── lib/                       # common.slang, pbr.slang, skinning.slang,
│   │                              #   ibl.slang, shadows.slang (includes)
│   ├── passes/                    # triangle, mesh_pbr, shadow_depth,
│   │                              #   skybox, post_tonemap, post_fxaa,
│   │                              #   debug_lines, imgui (editor)
│   └── spv/                       # generated SPIR-V (gitignored; embedded)
│
├── tools/
│   ├── build_shaders.py           # slangc → shaders/spv/*.spv +
│   │                              #   reflection JSON (runs before goose build)
│   ├── gen_reflection.py          # reflection JSON → Goose binding tables
│   └── run_tests.py               # test runner (mirrors gfx's test runners)
│
├── test/                          # each subdir holds root-file programs,
│   ├── unit/                      #   fixtures and a python runner script
│   ├── native/                    # ctest C/C++ tests for the shims
│   ├── integration/               # headless Vulkan (lavapipe) + Xvfb runs
│   └── fixtures/                  # sample .glb/.png/.hdr scenes & assets
│
├── examples/                      # demo programs (root files inside the
│   ├── 00_triangle/               #   package; declare it by path:
│   │                              #   `import engine from "../..";`)
│   ├── 01_scene/                  #   00 triangle · 01 PBR scene · 02 lights
│   ├── 03_anim/  04_physics/      #   · 03 animation · 04 physics
│   └── 05_game/                   #   05 sample game (M5-T11)
│
├── docs/                          # API docs, design notes, decision records
│   └── decisions/                 # ADR-style records (spike outcomes)
├── REQUIREMENTS.md
├── DESIGN.md  ·  PLAN.md
└── .gitignore / .gitmodules       # spv/, build/, ~/.goose artifacts
```

Layout rules verified against `docs/packages.md` and the `gfx` package:

- **One package per root.** The engine is a single package; examples and
  tests live inside it as root files, declaring it by relative path
  (`import engine from "../..";`) and importing siblings as
  `engine.<module>`. External games import it by path or git ref (§5.4).
- **Flat module files at the package root**, each declaring its own
  top-level namespace (`namespace render;` …), following the
  `gfx`/`audio`/`ui` precedent. Dotted namespaces are not allowed in
  Goose (verified), so sub-namespacing is out; module prefixes in file
  and symbol names carry the structure instead.
- **Native code in `src/`**, built by the root `CMakeLists.txt`, exposed
  through the sidecar's `cmake_target = "engine_native"` — the same
  mechanism `gfx.build` uses for `goose_gfx_package`.
- **Shaders in `shaders/`**, compiled to `shaders/spv/` by
  `tools/build_shaders.py`, then embedded into programs with
  `embed_file()` (§8.3).

---

## 3. Module Map & Requirement Coverage

| Module (namespace) | Responsibility | Key native deps | Requirements |
|---|---|---|---|
| `engine` (engine.goose) | Config, init/shutdown, `run()` frame loop, time services, logging facade, version | window shim | R-LOOP-*, R-PLAT-4/5, R-NF-6 |
| `render` | Vulkan device/queues, swapchain, frame graph, passes (shadow/opaque/sky/post/debug), materials, pipeline cache, GPU stats | vulkan/render shims | R-REN-* |
| `scene` | Entity arena (generations), built-in components, transform hierarchy, world-transform system, scene serialize/load, prefab instantiate | — (pure Goose) | R-ENT-* |
| `assets` | Asset registry (path → handle, refcount), glTF import, texture import, material assets (`.mat`), watch/re-import, staging upload | assets shim (cgltf, stb) | R-ASSET-* |
| `anim` | Skeleton/clip data, CPU pose evaluation, GPU skinning payload, playback, blending, state machine, animation events | — (pure Goose; render consumes) | R-ANIM-* |
| `physics` | Jolt world wrapper, body/shape lifecycle, ECS sync, character controller, ray/shape casts, constraints, debug shapes | physics shim (Jolt) | R-PHY-* |
| `input` | Raw event queue drain, action definitions/state, bindings + rebinding + persistence, contexts, mouse capture modes, gamepad | window shim events | R-INP-* |
| `camera` | Perspective/ortho camera components, first-person controller (physics-backed or fallback), editor fly camera, multi-camera render tags | physics (optional) | R-CAM-* |
| `editor` | Editor shell, docking layout, 3D viewport, hierarchy/inspector/asset-browser/material/animation panels, gizmos, picking, play modes, profiler, console, keybinding UI | editor shim (ImGui), slang shim (opt) | R-EDIT-*, R-EDIT-14 |

Skybox lives in `render` (pass + `assets` texture source; §10.4). The
first-person camera lives in `camera` and *uses* `physics` when available
(fallback: kinematic AABB sweep, R-CAM-2).

---

## 4. The `engine` Entry Module

Public surface (sketch; signatures evolve in implementation):

```goose
namespace engine;

struct Config {
    title: u8[>..], width: i32, height: i32,
    vsync: bool, validation: bool, vulkan_device: u8[>..],
    scene: u8[>..],           // scene file to load, "" = empty
    editor: bool,             // start in editor mode
}

fn default_config() -> Config;
fn init(cfg: Config) -> bool;          // window, Vulkan, subsystems; false + log on failure
fn shutdown();
fn version() -> u8[:];

// The frame loop. The game's block is called once per rendered frame with
// the frame delta; the engine owns fixed-step physics ticking (physics::step
// at 60 Hz with accumulator) *before* the block runs, and interpolation of
// render transforms after. Time-scale and pause are engine state the block
// may query/modify.
fn run() { dt => { ... } };           // §7.6 trailing-block sugar; see §5.1

fn time_scale() -> f64;  fn set_time_scale(f64);
fn pause();              fn unpause();   fn is_paused() -> bool;
fn frame_count() -> u64; fn request_close();   // stop the run at an exact frame
fn unscaled_dt() -> f64;                 // editor/render clock (R-LOOP-2)
fn scaled_dt(raw: f64) -> f64;           // the frame dt rule (testable)
fn interp_alpha() -> f64;                   // fixed-step interpolation hook (§13)

// Fixed-step accumulator (R-PHY-2 harness; M4 physics plugs into run()):
struct Accumulator { carry: f64, step: f64, steps: u64 }
fn acc_new(step_hz: f64) -> Accumulator;
fn acc_advance(a: Accumulator&, dt: f64) -> i32; // whole steps carried by dt
fn acc_alpha(a: Accumulator&) -> f64;            // carry / step, in [0, 1)

fn log(msg: u8[:]);                 // INFO, category "engine" (facade)
fn log_at(level: i32, category: u8[:], msg: u8[:], cat_mask: i64);
fn log_set_level(i32); fn log_level() -> i32;
fn log_set_category_mask(i64); fn log_category_mask() -> i64;
fn log_add_file_sink(path: u8[:]) -> bool; fn log_remove_file_sink();
// Levels LOG_DEBUG/INFO/WARN/ERROR; categories are an i64 bitmask
// (LOG_CAT_DEFAULT/GFX/PHYSICS/ALL). Sinks are DATA, not callbacks —
// Goose v1 function values cannot be stored (§7.6), so the file sink is
// a path in a global and M6's editor console reads messages through it.
// PLAN's "thread-safe single-writer queue drained by pump" is deferred to
// M4 (the first threading consumer); direct append-per-line is crash-safe
// (R-LOOP-4) and the engine is main-thread-only today (engine.build).

// Layered config (R-LOOP-5/6): defaults -> JSON file -> CLI.
fn load_config_file(cfg: Config&, path: u8[:]) -> bool;
fn save_config_file(cfg: Config&, path: u8[:]) -> bool;  // round-trips load
fn config_apply_args(cfg: Config&, args: const (const u8[:])[:]) -> i64;
// CLI flags: --title, --window-size=WxH, --vsync/--no-vsync,
// --validation/--no-validation, --vulkan-device, --scene, --editor,
// --log-level. Unknown flags/positionals are ignored (R-LOOP-6).
```

`run()` is generic over the block parameter — function values are
compile-time entities in Goose and **cannot be stored**, so the engine
takes callbacks as generic parameters at the single entry point instead
of a registration API (§5.1). Everything else (systems, event handling)
is driven from inside the block by calling module functions directly.

**M0-T8 implementation notes.** The block sugar is Goose §7.6's real
form — `run() { dt => { ... } }` (or the implicit-`it` form) — not the
`frame(dt) { ... }` spelling idealized above; §5.1/§5.2 were updated to
match (verified against goose v2026.6). Per frame `run()` does:
monotonic dt (`eng_now_ns`, CLOCK_MONOTONIC) clamped to 0.25 s
(spiral-of-death guard) → scale/pause → pump events → resize check
(framebuffer edge detection → swapchain recreate) → fixed-step
accumulator → `render::begin_frame` (acquire) → the block →
interpolation alpha → `render::end_frame` (submit + present). Without a
swapchain — no Vulkan runtime, or surface/swapchain failure — the loop
is **window-only**: identical timing and logic semantics, no
acquire/present, so games and tests run the same everywhere (the
graceful-degradation pattern of §9). `frame_count()` is 1-based inside
the block; `request_close()` stops the run at an exact count. `closed`
is a per-run stop flag: `run()` resets it on entry (a genuinely closed
window is re-closed by the first pump via the backend's should_close),
so several run() calls per session work — tests rely on this.

**M5-T8 time-services completion (R-LOOP-2).** Three clocks, one rule:
game time is the block's dt — `scaled_dt(raw)` = `raw * time_scale`,
exactly 0 while paused (the single rule `run()` applies per frame,
exported so the pause/scale matrix is testable without a window; the
fixed-step accumulator consumes the same value); unscaled time is
`unscaled_dt()` — the clamped raw delta, no scale, no pause, the
editor/render clock that keeps advancing while game time is frozen or
slowed; and the frame counter counts every delivered frame, paused or
not. `set_time_scale` is the slow-motion knob play mode's hook (M6)
and the time-scale slider drive; negative scales clamp to 0. The
frame counter is a wrapping u64 (Goose wraps: `u64::MAX + 1 == 0`) —
~10 billion years at 60 fps and session-scoped, so wrap is
theoretical; documented as such. Cumulative clocks are deliberately
not engine state: games accumulate the dt they are given (saveable
state; the engine's would not be). Covered by test/unit/203_time.

**M5-T9 contract finalization (R-LOOP-1, R-EXT-1/2/5).** The
block-callback contract is frozen: `run() { dt => ... }` with dt =
scaled game time (exactly 0 while paused), 1-based `frame_count()`,
`request_close()` for exact stops — and the fixed-step hook is a PULL
(`last_fixed_steps()`/`fixed_alpha()` at the top of the block; Goose
stores no function values, so there is no fixed-step registration and
the engine never imports physics). Init order is frozen: stale-state
close → window → `eng_init` → `render::init` → surface (window's,
else headless) → swapchain; `shutdown()` reverses it (swapchain →
surface → device/instance → window → backend) and resets ALL module
state, so init()/run() cycles cleanly. Error propagation is data:
`init`'s bool is the all-or-nothing answer (false = exit), every
partial failure degrades with a log (window-only/headless — the game
probes `headless()`/`swapchain()` to adapt), and post-init failures
are i32 codes + `last_error` strings. The checklist in §5.5 signs the
boundary; `examples/05_game` is the skeleton written against it.

---

## 5. Public API & Extension Model

### 5.1 Callback model: blocks, not registrations

Goose forbids storing function values. Consequences for the API:

- **One entry point**: `engine::run() { dt => { ... } }` — Goose §7.6's
  trailing-block sugar (named block param `dt`, or the implicit `it`);
  the earlier `frame(dt) { ... }` sketch was an idealization that does
  not parse. The game's per-frame logic lives in this block; it calls
  into `scene`, `input`, `physics`, `render` freely.
- **Per-entity iteration** uses generic functions with blocks, compiling
  to direct loops (Goose stdlib style):

```goose
scene::each_with<MeshRenderer>(world) { e, mr => { ... } };
input::when_pressed("fire") { shoot(); };
```

- **No observer/callback registries.** Cross-module communication is a
  polled **event queue** of flat structs (§5.3), not callbacks.

### 5.2 A game program

```goose
// game.goose — the game's root file
import engine from "github.com/you/engine@v1";
import engine.scene;      // sibling modules of the package
import engine.physics;
import engine.input;
import std;

struct Pickup { value: i32, collected: bool }   // game component (§10.3)

fn main() {
    let cfg = engine::default_config();
    cfg.title = "My Game";
    cfg.scene = "assets/level.glb";
    guard engine::init(cfg) else { return; }

    engine::run() { dt => {
        input::pump();                       // drain GLFW events → actions
        pickups_update(dt);                  // plain Goose system over the Pickup store (§10.3)
        // physics stepped + transforms interpolated by the engine before this block
    } };
    engine::shutdown();
}
```

**Reload workflow (ADR-08, M5-T10).** Game CODE cannot hot-swap in a
running process — Goose compiles the whole program and function values
are compile-time entities — so code iteration is a process restart:
`tools/iterate.sh <game.goose>` wraps `goose run` (the fastest
measured loop: 0.7–1.6 s end to end; target < 2 s, met). The WORLD
does hot-swap in process — scene save/load + physics reset/reload +
`input::load_bindings` + the time resets are shipped and tested; that
is the editor Play/Stop foundation (M6-T2). Limits and measurements
live in `docs/decisions/ADR-08-game-reload-workflow.md`.

### 5.3 Events

A typed, flat event bus (R-LOOP-3, shipped M3-T7 core + M5-T7
completion): `scene::Event { kind, entity, tag, value }` — flat,
copyable, payload slots kind-specific — pushed into ONE bounded FIFO
queue (`EVENT_MAX` slots, capacity chosen at construction). Per-kind
FIFO is the subsequence property: kinds are tagged in one queue, so
draining one kind never touches the others (emit order is the ground
truth). Game code polls once per frame — the array forms
(`event_drain` / `event_drain_kind`) copy for convenience; the
steady-state forms (`event_each` / `event_each_kind`) run a block per
event IN PLACE and consume, so the bus never reallocates in the steady
state (`event_capacity` is the observable proof — flat over 10k
events; a full queue rejects emits with `ERR_CAPACITY`, it drops,
never crashes). Emitters per family: scene emits entity
spawned/destroyed itself (exactly once per transition — a scene load
announces every entity); everything else is routed by game code from
the subsystem's pull path (anim markers from `playback_drain_events`,
physics contacts from `contact_get`, action edges from `when_pressed`,
asset failures from the load paths) — a subsystem emits directly only
when it already depends on `scene`. Events are transient: never
serialized, dropped by `scene::clear()`.

### 5.4 Distribution

- **In-repo** (examples/tests): `import engine from "../..";` (or the
  relative path from the file to the package root) plus
  `import engine.<module>;` for siblings — bare `import engine;` only
  resolves beside the importing file or in stdlib, not from subdirs
  (ADR-01).
- **External games**: `import engine from "../engine";` (path, live edit)
  or `import engine from "github.com/you/engine@v1";` (git, pinned tag).
  Only the root file declares sources; dependencies stay flat and pinned.
- **Engine releases** are git tags (`v<major>.<minor>`, tracked in
  `eng_core.h`; patch releases move the tag — Goose's package model
  allows moving tags, reproducibility pins a commit); `tools/release.py`
  gates + packages the engine and sample-game archives (M7-T4). The
  native part builds once per C compiler under `~/.goose/build`
  automatically (cmake_target sidecar).

### 5.5 API freeze checklist (M5-T9 — the freeze candidate)

The engine↔game boundary, reviewed against R-EXT-1/2/5/6 and
R-LOOP-1 (M5-T9; M7 signs the freeze outright):

- [x] **No stored function values** — Goose blocks are generic
      parameters expanded at the call site (§7.6); no engine API
      stores, returns or registers a callback. Extension = game code
      calling module functions from inside `run()`'s block.
- [x] **Flat data only** (R-EXT-5, C-3) — every boundary value is an
      array/struct/slice of scalars; no references cross into native
      code or `thread_fn` queues; handles (u32/u64) are the identity
      that survives frames.
- [x] **One entry point** — `engine::run() { dt => ... }` owns the
      loop; subsystems are PULLED from the block (no hidden threads,
      no engine→game calls). The fixed-step hook is a pull too:
      `last_fixed_steps()`/`fixed_alpha()` at the top of the block,
      `physics::tick` wired by game code (the engine never imports
      physics).
- [x] **Layering, no cycles** — engine imports {scene, render,
      assets, anim, input, physics, camera, editor}; input/assets/anim
      are leaves (no scene import — game code routes their events);
      nothing imports a game.
- [x] **Errors are data** — i32 codes (`ERR_*`) + `last_error`
      strings; `init` returns bool and logs; `run()` stops cleanly on
      device loss. Nothing throws, nothing panics across a boundary.
- [x] **Time is explicit** (R-LOOP-2) — the block gets scaled game
      dt; `unscaled_dt()` is the editor/render clock; `frame_count()`
      counts every delivered frame (wrap documented).
- [x] **Documented like stdlib** (R-EXT-6) — every public function
      carries a doc comment + example; `goose check` enforces the
      zero-warning gate over every example.

Reviewed & signed: M5-T9 (2026-12-19) — checklist verified against
the shipped surface; `examples/05_game` is the skeleton written
against this shape (M5-T11 grows it into the sample game).

---

## 6. Native Layer Design

### 6.1 Shim inventory

| Shim | Language | Wraps | Exposes (sketch) |
|---|---|---|---|
| `eng_window_*` | C | GLFW 3.5.1 (or headless stub) | create/destroy/should_close/poll/size/title/vsync/cursor-capture; **event queue**: `eng_window_poll_events(win, out: EngEventSlice) -> n` (C fills `out.data` up to `out.len`, physics-package slice pattern) |
| `eng_vk_*` | C | Vulkan loader + headers (loader link optional) | instance (+ debug messenger), physical device selection (`--vulkan-device` substring override, type-preference fallback), logical device, queue families; window + headless surfaces and swapchain lifecycle (create/recreate, acquire/present semaphores, out-of-date) from M0-T7; command buffers + real sync M0-T8 |
| `eng_render_*` | C | (thin) | pipeline layout/pso creation helpers, debug-line geometry upload, GPU timestamp queries |
| `eng_assets_*` | C | cgltf (vendored), stb_image (vendored) | `eng_gltf_load(path) -> eng_gltf_meshes[], eng_gltf_anims[], ...` flat descriptors; `eng_image_load(path) -> {rgba8, w, h}` |
| `eng_jolt_*` | C++ (`extern "C"`) | Jolt Physics 5.x | opaque handles, system/memory, body & shape create, step, character controller, casts, constraints (§13) |
| `eng_imgui_*` | C++ (`extern "C"`) | Dear ImGui + Vulkan/GLFW backends | context, frame, input feed, draw-data export; editor only |
| `eng_slang_*` | C++ (`extern "C"`) | Slang runtime (optional, editor) | compile `.slang` source → SPIR-V + reflection JSON in-process |
| `eng_detmath_*` | C | (none — pure algorithm) | pinned sin/cos/atan2 (f64) for the sim path: 3-term Cody-Waite reduction + Taylor kernels, `-ffp-contract=off`, zero libm references — host-independent golden hashes by construction (ADR-13, M8-T1) |

All shims are compiled into **one static library `engine_native`** via
the root CMakeLists (sidecar: `cmake_target = "engine_native"`).
Per-shim object files + `-ffunction-sections -Wl,--gc-sections` keep
unreferenced editor/native code out of shipping games (§15.5).

The window shim has **two mutually exclusive backends** (M0-T5):
`eng_window_glfw.c` (real GLFW, compiled when the GLFW library target
exists) and `eng_window_stub.c` (headless: in-memory windows, same
1-based table handles, same 512-slot drop-newest event ring, same
per-kind field meanings, `eng_window_inject_resize` still queues a
RESIZE). The stub keeps every program linking — and the Goose event
tests running with identical expected output — on machines without
X11/Wayland; CI exercises the real backend under Xvfb.

The Vulkan shim uses the same machine-independence idea (M0-T6): the
*loader* (`libvulkan`) is an **optional link** — CMake `find_library`s
it and defines `ENGINE_HAS_VULKAN` when present; without it
`eng_vk.c`'s entry points take graceful no-loader paths
(`ENG_ERR_NO_VULKAN` + a message via `eng_last_error`), so programs and
tests link and run on machines with no Vulkan runtime (dev boxes) and
CI exercises the real paths under lavapipe. Headers always come from
the pinned Vulkan-Headers fetch (`Vulkan::Headers`). Cross-boundary
slice types (`EngStr` for Goose `const u8[:]`, `EngU8Slice` for
`u8[:]`, the physics error_into copy pattern) live in the shared
`eng_types.h`.

### 6.2 C API conventions

- **Prefix** `eng_` + subsystem: `eng_vk_device_create`, `eng_jolt_body_add`.
- **Opaque handles are `u64`** (index into a shim-side table, or tagged
  pointer). Goose stores them as `u64`; never dereferenced in Goose.
- **Errors**: functions return `i32` (0 = ok, negative = error class);
  `eng_last_error() -> const char*` for messages. Goose wrappers turn
  these into `bool` / trailing-bool returns per stdlib idiom.
- **Data crossing**: flat C structs (`typedef struct { float px, py, pz; }
  eng_vec3;`) and slices (`const u8* data, u64 len` — Goose slices arrive
  as `{data, len}` natively). **Never** declare a Goose struct as a C
  layout: Goose structs are *packed*, not naturally aligned, and C
  uniform blocks are std140 (§6.3).
- **No C→Goose callbacks.** Backend callbacks live in the shim and push
  into a fixed event array the shim owns; Goose drains it once per frame
  (`engine::pump()` decodes the raw events into an `engine::Event`
  snapshot, M0-T5; `input::pump()` layers action state on top, §14).
  Same pattern for any future async source. This also keeps everything
  `main_thread_only` (sidecar flag, like `gfx.build`).
- **Builders**: where a shim appends text/bytes into a Goose growable
  string, use the runtime's `gs_rref`/`gs_bld_append` from `goose.h`
  (documented in packages.md) — the only sanctioned way C writes into
  Goose-owned buffers.

### 6.3 Struct layout rules (hard-won, from gfx docs)

1. Goose structs pushed as Vulkan uniform buffers must be **manually
   padded to std140** (vec3/vec4 members start on 16-byte boundaries;
   block size rounds up to 16). The reflection generator (§8.2) emits
   these paddings automatically from Slang layouts — hand-written
   uniform structs are forbidden.
2. Shims use their **own** C structs for cross-boundary data; Goose-side
   mirrors are declared with matching field order and explicit `pad`
   fields where needed (spec §3.2).
3. Bulk binary data (vertices, indices, images, SPIR-V) crosses as
   `{data, len}` byte slices — no struct layout involved.

### 6.4 Dependencies (CMake FetchContent, pinned tags)

| Dep | Version | Used by | Notes |
|---|---|---|---|
| GLFW | 3.5.1 (tag) | window | vendored via FetchContent; without X11/Wayland headers the headless window stub stands in (§6.1) |
| Vulkan-Headers + vulkan-loader | latest release | vulkan/render | loader dynamic on Linux, static-ish elsewhere |
| Jolt Physics | v5.7.0 (tag) | physics | FetchContent via Jolt's own `Build/` CMake (`SOURCE_SUBDIR Build`); static; IPO/install/compute backends off; MIT |
| Dear ImGui | docking branch tag | editor | + our Vulkan/GLFW backend wiring |
| cgltf | latest release | assets | single-header glTF parser, MIT |
| stb_image | latest | assets | single-header, public domain |
| Slang | release tag | tools + editor runtime | build-time `slangc` binary; runtime lib editor-only |

Vendoring policy: single-header libs vendored directly under
`src/vendor/`; larger libs fetched by CMake at configure time (pinned
commits/tags in CMakeLists). Nothing downloaded at *program* runtime
except Goose's own package cache.

---

## 7. Build System

```
cmake --preset dev            # configure + build native (deps cached)
python tools/build_shaders.py # slangc → shaders/spv + reflection JSON
goose build examples/01_scene/scene.goose && ./...
```

- **CMakePresets**: `dev` (Release, native deps), `ci` (+ lavapipe, Xvfb
  checks), `asan` (shims with -fsanitize=address,undefined), `release`.
- **Sidecar**: `engine.build` → `cmake_target = "engine_native";
  main_thread_only = true;`. Goose configures/builds the native lib once
  per C compiler under `~/.goose/build` and links it statically into
  every program importing the engine — no manual steps for game authors.
- **Shader step ordering**: `build_shaders.py` must run before
  `goose build` (embed_file reads at compile time). A thin
  `tools/goose_build.py` wrapper enforces order for examples/tests; CI
  calls both. (Alternative considered: CMake custom target invoking
  goose — rejected; keeps Goose's cache semantics intact.)
- **Test runner**: `python tools/run_tests.py` discovers `test/**` root
  files, runs `goose run`/`goose build` per suite, ctest for native,
  collects golden-image results (§17).

---

## 8. Shader Pipeline (Slang)

### 8.1 Authoring

Shaders live in `shaders/` as Slang (HLSL 2020 dialect), organized as:

- `lib/*.slang` — shared includes: `common.slang` (camera/uniform
  structs, BRDF functions), `pbr.slang` (metallic-roughness core),
  `shadows.slang`, `skinning.slang`, `ibl.slang`.
- `passes/*.slang` — entry points: `mesh_pbr` (vert+frag),
  `shadow_depth`, `skybox`, `post_tonemap`, `post_fxaa`, `debug_lines`,
  `imgui` (editor).

Material feature permutations (normals on/off, skinning, IBL, shadow
receiving) are **Slang generics + specialization arguments**, not
`#ifdef` chains (R-REN-10): one source, many specialized SPIR-V
variants generated at build time.

### 8.2 Build-time compilation & reflection

`tools/build_shaders.py`:

1. Runs `slangc` (release binary, fetched like other deps) on each
   `passes/*.slang` → `shaders/spv/<pass>__<variant>.spv`.
2. Runs Slang reflection per variant → `shaders/reflection.json`:
   descriptor sets/bindings, push-constant ranges, **material parameter
   metadata** (names, types, defaults, texture slots).
3. `tools/gen_reflection.py` turns that JSON into a Goose module
   (`render`'s generated binding tables + std140-padded uniform struct
   definitions) checked into the repo, regenerated by CI drift check.

Runtime code never parses GLSL/Slang; it consumes SPIR-V + the generated
tables. Material `.mat` files store parameter values keyed by the
reflection names (R-ASSET-7) — schema and bindings stay in sync
automatically.

### 8.3 Shipping shaders

`embed_file("spv/mesh_pbr__pbr_normal_shadows.spv")` in `render.goose`
bundles SPIR-V into the program's static data (the mechanism gfx uses
for its GLSL). Shipped games need no shader files on disk — and no
shader toolchain either: `shaders/spv/` is committed (generated;
deterministic under the pinned slangc) and byte-verified by the
`build_shaders.py --check` drift gate, so a git-imported engine
package compiles exactly as fetched (M7-T4; ADR-02 amendment). Only
`reflection.json` remains a gitignored build artifact (dev-only input
to `gen_reflection.py`); CI regenerates and diffs both.

### 8.4 Editor hot-reload (optional, M6 spike)

The editor-only `eng_slang_*` shim links the Slang runtime library
(editor builds only, gated by static-lib symbol pulling, §15.5): load
`.slang` source → compile → SPIR-V in-process → new pipeline. Fallback
if the spike fails (risk §18.9 in REQUIREMENTS): editor restart on
shader change; build-time path is unaffected.

---

## 9. Renderer Design (`render`)

**Device layer (M0-T6, `render.goose`):** `render::init(validation,
device_pref) -> VkDevice` wraps the `eng_vk_*` shim — instance (Khronos
validation layer + debug messenger when asked, graceful when absent),
physical device selection (substring override for `--vulkan-device`,
discrete→integrated→virtual→cpu fallback otherwise) and logical device
with graphics + compute queue families. Failures are **graceful**: the
returned `VkDevice` has `handle == 0` and `error` holding the reason
(also logged to stderr); games check the handle, they don't trap.
Device name/info come back as a fixed `name: u8[256]` buffer +
`name_len` (Goose structs allow exactly one resizable field, last).

**Surface + swapchain (M0-T7, `render.goose`):** `surface_from_window`
(GLFW build only — `window_surface_supported()` gates it; the window must
exist *before* `init` so GLFW's required instance extensions are enabled)
and `headless_surface` (VK_EXT_headless_surface, CI's offscreen variant)
feed `swapchain_create(d, surface, w, h) -> Swapchain` — same graceful
conventions (handle 0 + `error`). Extent clamped to the surface's
capabilities; format preference 10-bit HDR → RGBA8 with sRGB preferred;
MAILBOX present mode, FIFO fallback; one acquire/present semaphore pair
per swapchain. The standalone frame cycle is acquire → **empty**
`vkQueueSubmit` (consumes the acquire signal, signals the present
semaphore; commandBufferCount 0 is legal) → `vkQueuePresentKHR`.
**Frame sync (M0-T8):** the frame loop uses the frames-in-flight pair
instead — K = 2 slots, each an acquire/present semaphore pair + fence.
`begin_frame` picks the next slot, waits its fence when that slot still
has unwaited GPU work (gating the CPU at most K frames ahead), and
acquires; `end_frame` submits the frame's work (an **empty submit until
M0-T9** records command buffers here), signals the fence and presents.
Everything rides the single graphics queue, so queue order keeps the
binary semaphores' signal/consume pairing intact across K-frame reuse.
`recreate` waits the device idle before retiring the old swapchain;
destroy waits pending fences. Call-order violations (begin without end,
end without begin, bad image index) are clean `ERR_BAD_ARG`s. Out-of-date
anywhere in the cycle returns `ERR_OUT_OF_DATE` (-7) →
`recreate(sc, w, h)` (old swapchain handed to `vkCreateSwapchainKHR`,
destroy-first fallback for drivers that refuse the handover). Teardown
order: swapchain → surface → device → instance (instance destroy cascades
regardless).

Frame graph (R-REN-2), single-threaded command recording:

```
shadow passes (directional CSM, spot/point within budget)
  → depth (optional prepass)
  → opaque PBR + IBL + skybox (sky first, depth-test-equal)
  → transparent (sorted, additive/alpha blend)
  → debug lines / editor gizmos / ImGui draw data
  → post: tonemap (ACES) → FXAA → present
```

- **Targets**: HDR `RGBA16F` scene color + depth24; resolve/tonemap to
  swapchain (HDR swapchain format when available).
- **Frame graph**: a small declarative pass list with declared
  input/output images and explicit barriers (v1: fixed order, table in
  `render.goose`; a general DAG renderer is a v2 option — the pass
  struct is shaped so a graph can replace it without API churn).
- **Light list**: per-view culled lists (frustum + range) uploaded as a
  storage buffer; shader loops over the list (directional unrolled
  first). Light budget constants per permutation.
- **Materials**: `render::Material` = reflection-driven parameter block
  + texture set (albedo, metalRough, normal, emissive, occlusion) +
  permutation id. Uniform blocks padded to std140 by generated code.
- **Pipeline cache**: persisted per (driver, variant set) under the
  user cache dir; validation layers on in debug presets.
- **GPU stats**: timestamp queries + draw counters feeding the profiler
  overlay (R-EDIT-10).

---

## 10. Scene, ECS & Data Design (`scene`, `assets`)

### 10.1 Entities

`Entity = u32` packed as `(index:22 | generation:10)` (generation checked
on every access; stale handles are detectable errors, R-ENT-1). Arena of
free lists in a `slot_pool`-style structure.

### 10.2 Built-in components (engine-owned, fixed-size)

| Component | Fields (abridged) | System |
|---|---|---|
| `Transform` | pos, rot(quat), scale (local) + parent, dirty flags | world-transform cascade |
| `WorldTransform` | cached mat4 (computed) | — |
| `MeshRenderer` | mesh handle, material handle(s), cast/receive shadows, bounds | render cull+draw |
| `SkinnedMesh` | skeleton handle, mesh, bone palette slot | anim+render |
| `AnimationPlayer` | clip list, state machine id, playback flags | anim systems |
| `Light` | kind, color, intensity, range, spot angles, shadow flags | light list build |
| `Camera` | fov/near/far, ortho, flags (main/scene/editor) | render views |
| `RigidBody` | body handle, mass, shape kind, friction/restitution, layer/mask | physics sync |
| `CharacterController` | handle, capsule dims, slope/step params | physics+camera |
| `Name` | `u8[..64]` inline small string | editor/hierarchy |
| `Editor` | visible, locked (editor-only flags) | hierarchy panel (M6-T5) |

Storage: **dense per-component-type arrays** (SoA-friendly, fixed-size
elements — satisfies the Goose "variable-size arrays can't be indexed"
constraint) with entity-indexed handles; sparse sets only where iteration
density demands (decided per profile in M5).

### 10.3 Game-owned components

Game code defines its own plain structs and attaches them to entities
through **generic component stores** — the M5-T2 spike resolved to
*upgrade* (ADR-07): monomorphized per-instantiation state is sound in
Goose, including across module boundaries. One caller-owned
`scene::Store<T>` per component type (Goose shares module globals across
instantiations, so a hidden per-type registry is impossible — ADR-07 S2):

```goose
struct Pickup { value: i64 = 0, collected: bool = false }   // the game's type
var pickups = scene::store_new<Pickup>();                   // caller-owned value
scene::store_set(pickups, entity, Pickup { value: 10 });    // generation-validated
let p, ok = scene::store_get(pickups, entity);              // (default, false) if stale
scene::each_with(pickups) { e, p => { p.collected = true; } };  // live-only walk, val&
```

Stores reuse the arena's generation scheme, so delete safety (R-ENT-1/7)
and slot-reuse immunity carry over for free: a deleted entity's entries
go stale (unreachable), `each_with` / `store_count` skip them, and
reclamation is lazy (slot overwrite or `store_clear`). `each_with`'s
callback takes `(handle, val&)` — the value is a reference, mutated in
place. Hand-rolled side tables (`Pickup[>..]` parallel to an entity list,
or `dictionary<u32, Pickup>`) remain a valid lower-level fallback; the
store is the documented pattern. (The `scene::each_with<MeshRenderer>(world)`
line in the §5.1 sketch is idealized *engine-component* iteration — a
separate future helper; the shipped `each_with` takes a component store.)

### 10.4 Skybox & environment

Skybox = `assets`-managed equirect/cubemap texture rendered by the
`skybox` pass with the same mip chain as IBL (R-SKY-1); parameters
(rotation, intensity, reflection blur) live in an engine `Environment`
singleton component. Procedural sky = v1.1 stretch (R-SKY-3).

### 10.5 Serialization

Scenes save as a **versioned binary** (std `binary` module): header
(magic, version, asset-path table), entity records (id, generation,
component bitmask, payloads — Transform, MeshRenderer, Light,
RigidBody, Name), hierarchy, `Environment`. Assets are referenced by
**path + content hash**, never handles. `parse_scene` is the one strict
reader, shared by `load` and prefabs: corruption yields typed
diagnostics (ERR_VERSION / ERR_FORMAT naming the section — never a
crash, never a half-loaded scene). **Prefabs (R-ENT-6)**:
`prefab_instantiate` copies a saved fragment into the live scene —
fresh handles, hierarchy and asset references remapped (the asset table
dedups by path), root placement + name overrides; deeper overrides are
instantiate-then-edit through the normal API. Game-component payloads
do not serialize (no callbacks, §5.1): v1 scenes store engine components
only — the M5-T2 spike (ADR-07) confirmed stores are runtime-only — and
game state saves via the game's own file I/O inside its frame block
(documented limitation).

---

## 11. Asset Pipeline (`assets`)

- **Registry**: `dictionary<u8[:] path, AssetRef>`; `AssetRef` =
  {kind, index, refcount, content hash}. Load → refcount++, same path →
  same handle (R-ASSET-4). Unload at refcount 0 (manual + scene-unload).
- **glTF import**: `eng_assets_*` shim (cgltf) parses `.gltf/.glb` into
  flat C descriptors → Goose structs: mesh attribute arrays (vec3 pos/nrm/
  tangent, uv), indices (u32), primitives, materials (PBR factors +
  texture refs), skins (joints, IBMs), animations (paths, keyframes).
  Recursive glTF node trees are walked **iteratively** with an explicit
  stack (Goose recursion limits, REQUIREMENTS risk §18.5).
- **Vertex format**: interleaved `{pos:3f, nrm:3f, tan:3f, uv:2f}` = 44 B;
  u32 indices; morph targets v1.1 (R-ASSET-1 says "if feasible").
- **Textures**: stb → RGBA8 (+ sRGB flag for albedo), mip chain via
  generator shim or compute pass; upload through staging ring buffer +
  fence (R-ASSET-3). KTX2 deferred (risk §18.8).
- **Materials**: `.mat` sidecar files (JSON via std `json`): reflection
  parameter values + texture slot assignments (R-ASSET-7).
- **Watch/re-import**: poll mtimes of the asset dir each editor frame
  (inotify behind a shim is the v1.1 upgrade) → reload + hash-compare →
  hot-swap GPU resources (R-ASSET-6).

---

## 12. Animation Design (`anim`)

- **Data**: `Skeleton` {joint names, parent indices, IBMs}, `Clip`
  {tracks: (joint, path-type, times[], values[])}, loaded from glTF
  descriptors; shared across instances (R-ANIM-6).
- **CPU evaluation**: `anim::pose(skeleton, clip, t, out: Mat4[])` —
  keyframe search (binary), quat slerp / linear interp; used for
  blending, editor preview, animation events, and as the input to GPU
  skinning. Pure Goose → heavily unit-tested.
- **Blending**: weighted pose composition (nlerp/slerp mixes) in the
  CPU pose layer; crossfade = two clips with time-varying weights
  (R-ANIM-4).
- **GPU skinning**: final bone matrix palette (≤64 bones → 64×48 B or
  4×4 mat4 array in a storage buffer/uniform per R-REN-10 permutation);
  `skinning.slang` transforms vertices in the vertex stage.
- **State machine**: data-driven (states = clips or blends, transitions =
  conditions over {normalized speed, timer, event ids} with blend
  in/out); evaluated per animated entity per frame; editable in editor
  (R-EDIT-8). Events/markers push into the scene event queue (§5.3).

---

## 13. Physics Design (`physics`)

- **Shim model** (Jolt is C++; REQUIREMENTS §6, risk §18.1): `eng_jolt_*`
  with opaque `u64` handles for System/Memory/World/Body/Shape/
  Controller/Constraint. Startup: `eng_jolt_init()` creates the Jolt
  system + job system (Jolt's own internal threads — allowed; Goose
  threads are not involved).
- **Ownership**: the shim owns Jolt objects; Goose owns *mirrors*
  (transforms, user-data → entity id). `user data = entity id` bridges
  contacts/casts back to the ECS (R-PHY-6/7).
- **Sync**: after each fixed step, body transforms → `Transform`
  component (dynamic/kinematic); scene → body for teleports/edits.
  Render interpolation happens in `engine::run` between steps (R-PHY-2).
- **Character controller**: Jolt's `CharacterBody` wrapper; the FP camera
  reads the controller's transform; fallback kinematic controller (pure
  Goose AABB sweep) when physics is absent (R-CAM-2).
- **Determinism** (R-PHY-10/R-NF-4): fixed step order, no wall-clock
  inside Jolt, single job-scheduler config; CI harness hashes body state
  after N steps from a seeded scenario (M4-T3/T5).
- **Reset**: `physics::world_reset()` destroys all bodies (editor Stop,
  level restart, R-PHY-9).

---

## 14. Input Design (`input`)

- **Drain** (shipped M0-T5/M5-T4): the raw drain is `engine::pump()` —
  the shim's poll, each raw event decoded into the `engine::Event`
  enum, the snapshot on the `engine::Window`. `input::pump(w)` folds
  that snapshot into the action layer's edge latches and accumulators;
  `input::update()` computes the ONE per-frame action snapshot
  (R-INP-7) and consumes the latches (they are frame-scoped). Tests
  drive `input::feed(ev)` with synthetic events — no window needed.
- **Actions** (shipped M5-T4): the table is built at startup —
  `action_define(name, axis?)` returns a 1-based handle; `bind(handle,
  src, code, mods)` maps action → raw input (key / mouse button /
  cursor-delta / scroll + a required-modifier mask, subset rule).
  Per-frame state (R-INP-2): `pressed` / `released` (edges latched per
  source between updates — a tap in one frame reports both; key repeat
  is not a press), `held` (the PHYSICAL state — modifier-independent,
  so continuous systems never stutter), `value` (digital sources: 1.0
  while held; `axis` actions add the per-frame cursor/scroll
  accumulation — the shim reports absolute cursor positions, the
  module computes the deltas, `cursor_reset()` re-baselines across
  capture switches). Modifiers gate the EDGES only. Queries:
  `action_state(name)` plus the `when_pressed(name) { … }` /
  `when_held(name) { … }` block helpers — §5.1's sketch, shipped.
- **Rebinding & persistence** (shipped M5-T5): `bind_default`
  registers a game default (active AND remembered);
  `reset_to_defaults()` restores the pristine set. One raw input maps
  to ONE action per context resolution — binding an in-use input to
  another action with OVERLAPPING contexts is `ERR_CONFLICT` with a
  logged message naming both, so the rebind flow (what the editor
  panel drives) is unbind-then-bind; actions with DISJOINT contexts
  may share one input (mapping sets — the contexts bullet).
  `save_bindings`/`load_bindings` persist the ACTIVE set as versioned,
  human-readable JSON (actions by name; atomic write; unknown-action
  and malformed rows are skipped, a wrong version rejects the file —
  the scene-v4 policy; a missing file is a no-op); load REPLACES the
  active set, the defaults table survives, so reset still works.
  `bindings_path(game)` resolves `$XDG_CONFIG_HOME`/`$HOME/.config`.
  Capture-next-input: `capture_arm()` swallows the next key/mouse
  press (it does not fire its action) for `capture_take()` — the
  release of a captured press still passes through (documented
  artifact).
- **Contexts** (shipped M5-T6): a stack seeded with the base `game`
  (`context_push`/`pop`/`top`/`depth`; the base is never popped; depth
  8). `update` scatters only the bindings whose action is active in
  the TOP context — an action with NO contexts is active everywhere
  (the "global" rule); otherwise the top must be one of the action's
  contexts (`action_add_context`). Inactive contributes nothing (no
  edges, no held, no value), and the gate is read in `update` — a
  mid-frame switch takes effect with the NEXT snapshot, so the frame
  in flight is undisturbed (R-INP-7). Mapping sets: the same physical
  key bound to two actions with disjoint contexts is not a conflict
  (they can never both be active); overlapping (or context-free) sets
  are. Raw input stays visible to editor UI: events/Char pass through
  untouched, capture is not gated, context-free actions fire in every
  context.
- **Mouse capture** (R-INP-5, M5-T9): an action toggles GLFW cursor
  capture via the window shim; captured mode feeds look deltas.
- **Gamepad** (R-INP-6): GLFW joystick events normalized into the same
  feed/update path; standard mapping + deadzone config.

---

## 15. Editor Design (`editor`)

### 15.1 Integration

ImGui (docking branch) + its Vulkan & GLFW backends behind `eng_imgui_*`
(C shim; cimgui-vs-hand-rolled decided by M6-T1 spike, risk §18.3).
The editor renders **through the engine's frame graph**: ImGui draw data
becomes a pass after transparents (R-REN-12, R-EDIT-14).

### 15.2 Structure

```
editor.goose
├── shell        — windows/docking layout, menu bar, persistence (R-EDIT-1/13)
├── viewport     — 3D view: scene render → ImGui image, free-fly camera,
│                  grid, gizmos, picking (R-EDIT-2)
├── hierarchy    — entity tree, CRUD, reparent, filter (R-EDIT-3)
├── inspector    — typed widgets from component metadata, live apply (R-EDIT-4)
├── browser      — asset tree, previews, re-import, dependencies (R-EDIT-5)
├── materials    — reflection-driven param UI, preview sphere, .mat I/O (R-EDIT-7)
├── animview     — clip preview, scrubbing, state-machine list (R-EDIT-8)
├── playmode     — Play/Pause/Stop, state snapshot/restore (R-EDIT-6)
├── profconsole  — stats overlay, GPU timings, log console (R-EDIT-10/11)
└── keys         — binding capture UI (R-EDIT-12)
```

### 15.3 Viewport

The scene renders once into the HDR target (shared with the game view);
the viewport displays it as an ImGui image with overlay gizmo geometry
drawn by the `debug_lines` pass. Editor camera = free-fly (no-clip) by
default; "select camera entity" switches to a scene camera (R-CAM-4
multi-camera support).

### 15.4 Play modes

Play: snapshot engine state (scene, physics world hash, time) → run the
game block; Stop: restore snapshot, `physics::world_reset()`. Editor
edits during play are marked dirty and discarded/committed per user
choice (R-EDIT-6).

### 15.5 Keeping the editor out of shipping games

Goose whole-program compilation means `editor.goose` code is only
compiled into programs that import it. The native side: ImGui/shim
objects live in separate CMake object libraries inside `engine_native`
— separate archive members, so a game that never references
`eng_imgui_*` never pulls them (static-archive semantics; the
load-bearing layer — `--gc-sections` only trims unreferenced functions
inside pulled objects, and goose's link line does not carry the flag).
M6-T16 verified binary size + `nm` output: zero editor-native symbols
in every shipping build, a few KB of inert render-bridge stubs riding
along — ADR-11. (If the mechanism ever fails: split the editor native
into a second package/repo — the documented fallback, ADR-11's option
2.)

---

## 16. Threading & Performance Model

- **v1: single-threaded main loop.** Window, input, rendering, ECS,
  animation, and the Goose side of physics run on the main thread
  (`main_thread_only = true` in the sidecar, like `gfx`).
- **Jolt's internal job threads** are the only native concurrency
  (its scheduler; deterministic config enforced).
- **Goose `thread_fn` workers** (separate programs, typed queues) are
  *not* used for engine internals — engine state is not shareable by
  design. They remain available to games for offloading pure computation
  (e.g., procedural generation) with flat values in/out.
- **Async loading**: v1 synchronous behind an async-shaped API
  (R-ASSET-8); staging ring + fence keeps GPU upload off the critical
  path. Real async I/O is a v2 candidate (native thread in the assets
  shim + polled completion queue — same no-callback pattern).
- **Steady state**: no per-frame allocations beyond pooled growth
  (R-REN-11); frame-scope arenas for transient render data.

---

## 17. Testing Architecture

| Layer | Tooling | Examples |
|---|---|---|
| Pure-Goose units | `goose run test/unit/*.goose` + asserts | math vs golden values, accumulator, ECS ops, action state traces, pose sampling, scene round-trip, binding persistence |
| Native shim units | ctest (CMake) | window lifecycle (Xvfb), Jolt gravity drop + determinism hash, glTF parse of fixtures, image decode hashes |
| Headless Vulkan | lavapipe (SwiftShader) in CI | offscreen render → readback → pixel/golden comparisons: triangle visible, skybox gradient, shadow presence, skinning changes pixels |
| Windowed/integration | Xvfb + scripted input | resize → swapchain recreate, play-mode snapshot/restore, editor smoke (panels open, viewport non-empty) |
| Determinism | CI harness | seeded scenario, 600 fixed steps, state hash equality across runs |
| Golden images | perceptual diff (python, SSIM-ish) | M1–M3 demo screenshots with tolerance thresholds |
| Validation | Vulkan validation layers, `-Werror`, ASan/UBSan presets | zero-error gates on CI |

Runner: `tools/run_tests.py` (mirrors `gfx`'s `run_window_test.py`
pattern: build, run, capture PNG/readback, compare). Milestone demos
double as integration tests. Windowed Goose tests (`test/integration/
10_window`) run under Xvfb in CI against the real GLFW backend, and
against the headless stub backend on display-less machines — same
expected output either way (§6.1).

---

## 18. Conventions

- **Style**: follow the Goose stdlib/samples — `snake_case` functions,
  `PascalCase` structs/enums, `UPPER_CASE` constants, doc comments on
  every public function with a runnable example (R-NF-7, R-EXT-6).
- **Namespaces**: one per module file, short and lowercase
  (`render`, `scene`, …) following the `gfx`/`audio`/`ui` precedent;
  C symbols prefixed `eng_`; Slang entries `camelCase` with explicit
  `[shader("...")]`-style registration via build tooling.
- **Files**: modules flat at package root (§2); shims grouped under
  `src/<subsystem>/`; one CMake object library per shim.
- **Handles**: `u64` opaque (native), `u32` packed gen-index (entities),
  typed indices for assets (`AssetRef`).
- **Errors**: `bool`/trailing-bool returns at the Goose layer; assert +
  log for invariant violations; no panics across the C boundary.
- **Decisions**: every spike outcome gets an ADR in `docs/decisions/`.

---

## 19. Open Items & Verification Queue

| # | Item | Resolved by |
|---|---|---|
| 1 | ~~External import of sibling modules (`import engine.scene;`) and bare-namespace visibility inside the package~~ — **closed by ADR-01**: bare imports resolve only beside the importing file + stdlib; subdirectory roots declare the package by path (`import engine from "../..";`) then import siblings as `engine.<module>` | M0-T2 ✓ |
| 2 | ~~`vec` package (gfx depends on it) vs stdlib `mat`/`quat`~~ — **closed by ADR-01**: `vec` is stdlib (materialized offline), engine uses stdlib `vec`/`mat`/`quat`/`math` exclusively | M0-T2 ✓ |
| 3 | Engine's public name (working name: package `engine`, namespaces as listed) — rename touches entry file + import lines only — **carried (M7-T7, 2026-12-27):** still `engine` at v0.1; a rename is cheap but is a breaking import-line change for anyone who has pinned the git form | owner: maintainer · before v0.2 |
| 4 | ~~cimgui vs hand-rolled ImGui shim~~ — **closed by ADR-09**: hand-rolled shim (option 1), vendoring Dear ImGui at the pinned v1.93.1-docking tag | M6-T1 ✓ |
| 5 | ~~cgltf shim vs porting a minimal glTF parser to Goose~~ — **closed by ADR-03**: vendor cgltf (sha256-pinned) behind `eng_gltf.c`; loads flatten into engine-owned arrays | M1-T3 ✓ |
| 6 | ~~Per-type generic component stores (upgrade path for §10.3)~~ — **closed by ADR-07**: generic stores are the upgrade — caller-owned `scene::Store<T>` + `each_with`, generation-validated against the arena; side tables remain the fallback | M5-T2 ✓ |
| 7 | ~~Slang runtime hot-reload shim feasibility & size~~ — **closed by ADR-10**: the requirement's fallback branch is in effect for v1 (build-time recompile + editor restart; the live-preview promise is material parameters via M6-T8); live shader-source recompile scoped for v1.1 by the spike's measurements | M6-T14 ✓ |
| 8 | ~~JoltC vs custom Jolt shim coverage~~ — **closed by ADR-06**: custom `eng_jolt_*` shim over raw Jolt v5.7.0; JoltC dropped (no tags, churning API, both repos); HelloWorld spike ported through the shim (`jolt_spike` ctest), surface table in the ADR | M4-T2 ✓ |
| 9 | ~~SPIR-V target version & Vulkan memory model (GLSL450 default vs Vulkan MM opt-in)~~ — **closed by ADR-02**: slangc default (SPIR-V 1.5, `Logical GLSL450`) is valid Vulkan and the only option (no CLI switch exists); pinned via sha256-pinned slangc release + `--check` drift gate | M0-T9 ✓ |
| 10 | Sparse-set vs dense-only ECS storage per component density — **carried (M7-T7, 2026-12-27):** no density problem observed at v0.1 scene scales; ADR-07's generic stores keep both paths open | owner: engine · trigger = profiling when scene scale demands it |
