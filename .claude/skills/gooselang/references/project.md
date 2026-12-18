# Engine project conventions (this repo)

Repo root = the Goose package root. Read alongside `SKILL.md`; the
language itself is covered by the installed docs (see `docs-map.md`).
Architecture lives in `DESIGN.md` (§-numbered; code comments cite it),
tasks in `PLAN.md` (M0-T8 style IDs), requirements in `REQUIREMENTS.md`
(R-* IDs), settled decisions in `docs/decisions/` (ADRs).

## Contents

- [Repo layout](#repo-layout)
- [Modules & imports](#modules--imports)
- [Native sidecar & FFI patterns](#native-sidecar--ffi-patterns)
- [Error & handle conventions](#error--handle-conventions)
- [Tests](#tests)
- [Build & CI](#build--ci)
- [Code style](#code-style)

## Repo layout

```
*.goose                 # one module per file at the root: engine, render,
                        #   scene, assets, anim, physics, input, camera, editor
engine.build            # native sidecar manifest (CMake project)
CMakeLists.txt          # the cmake_target's project; builds src/ shims
src/core src/vk src/window   # C shims; src/include/ = their headers
test/unit/<nn_name>/    # Goose unit tests: game.goose (+ expected.txt)
test/integration/<nn>/  # Goose integration tests, same shape
test/native/*.c         # C unit tests, run by ctest
examples/<nn_name>/     # demo root files (game.goose)
tools/run_tests.py      # Goose test runner
docs/decisions/         # ADRs
build/{dev,ci,asan}/    # CMake build dirs (gitignored)
```

## Modules & imports

- One top-level namespace per file: `namespace engine;` etc. Dotted
  namespaces (`namespace a.b;`) are rejected by the compiler.
- Bare imports (`import render;`) resolve only beside the root file and in
  the stdlib dir — they work from root-level files, NOT from
  examples/tests in subdirectories (ADR-01).
- Subdirectory root files declare the package by relative path, then
  import siblings through it:

  ```goose
  import engine from "../..";   // examples/00_triangle/game.goose
  import engine.scene;
  ```

- Module state = top-level `var`s, reset by `shutdown()` so init/run cycles
  can repeat (tests do several). Globals initialize in declaration order —
  declare dependencies first.

## Native sidecar & FFI patterns

`engine.build`:

```
cmake_target = "engine_native";
main_thread_only = true;
```

The CMake project bundles every shim (GLFW, Vulkan, …); `goose build`
compiles it under `~/.goose/build` and links it statically. Engine calls
(window, Vulkan submission, physics stepping) are main-thread only.

FFI conventions (see `render.goose` / `engine.goose` for full examples):

1. **Declaration**: mirror the C symbol exactly.

   ```goose
   extern fn eng_vk_swapchain_acquire(swapchain: u64, timeout_ns: i64) -> i64
       = "eng_vk_swapchain_acquire";
   ```

2. **Handles are `u64`; 0 = invalid.** Every wrapper tolerates a zero
   handle and returns an error code instead of crashing.

3. **Struct mirroring**: Goose structs that cross the boundary carry fixed
   fields only (no pointers, no resizable tails) and must match the C
   layout field-for-field — see `EngEventRaw` ↔ C `EngEvent` in
   `engine.goose`. Out-params use `&`:
   `extern fn eng_vk_device_info(device: u64, out: VkDeviceInfo&) -> i32`.
   Fixed inline arrays mirror C arrays: `name: [0; 256]`. **Array field
   types must be fixed `T[k]`, never static-capacity `T[..k]`** — the
   latter stores a length-metadata byte ahead of the elements (reference
   ch. 5), shifting every later field and corrupting the mirror (M4-T4:
   `inertia: f32[..3]` made `friction` arrive as `0x333333BF`; the gate
   is the `JoltBodyParamsRaw` friction/restitution round-trip in
   `test/unit/180_physics`). Goose structs are packed with no padding,
   so a padding-free C layout mirrors exactly.

4. **Arrays cross as slices**: `T[:]` arrives at C as `{data, len}`; C
   fills up to `len` and returns how many it produced (the event-pump
   pattern: `eng_window_poll_events(handle, buf: EngEventRaw[:]) -> i32`).

5. **Typed wrappers over raw handles**: `Window`, `render::VkDevice`,
   `render::Swapchain` structs wrap the `u64` handle plus decoded state and
   an `error: []` tail; the raw `extern fn` stays private to the module and
   the public API is typed Goose functions with doc comments.

6. **Validation gate**: Vulkan paths are tested with the validation layer
   on and a zero-validation-error messenger check (`render::init(cfg.validation, …)`).

## Error & handle conventions

- Negative error codes as `const i32` at module scope:
  `ERR_BAD_ARG = -2`, `ERR_OUT_OF_DATE = -7`, `ERR_VK_CALL = -8`
  (mirrors Vulkan's `VkResult` where it makes sense). Success is 0 or a
  non-negative value (C side calls 0 `ENG_OK`; the Goose modules only name
  the failure codes).
- Graceful degradation over hard failure: no ICD/loader → window-only
  mode (frame loop still runs); no surface/swapchain → same. Only
  window-creation failure fails `init()`.
- Diagnostics go to **stderr** (`write_stderr`), keeping test stdout
  comparable against `expected.txt`. A log facade lands in M0-T10 and
  replaces the current `log()` helper.
- `guard … else` for early returns; `match` for exhaustive dispatch on
  enums; never panic — return an error code and log.

## Tests

Goose suites (this runner is the Goose side; ctest covers `test/native/`):

```
python3 tools/run_tests.py            # all
python3 tools/run_tests.py --filter 40_accumulator
python3 tools/run_tests.py --list
```

- Discovery: `test/*/*/game.goose`. Each runs via `goose run`, exit status
  must be 0, stdout compared to `expected.txt` when present (exact match),
  logs + PNGs archived under `build/test-results/<suite>/`. 300 s timeout
  (windowed tests run under Xvfb in CI).
- Suite shape: a `check(name, ok)` helper that prints `FAIL <name>` and
  `exit(1)`; a final `print("<suite> ok")` line that lands in
  `expected.txt`. Keep stdout deterministic — no timings, no frame counts
  that depend on the display.
- Pure logic → unit test with no window (e.g. `10_event_decode` feeds the
  decoder a fake buffer; `40_accumulator` tests math only). Loop behavior
  → integration test (`20_run`: 100-frame run, counters, validation clean).
- Float determinism: prefer binary-exact rates (64/16 Hz — `1/hz` exact as
  a double) or bounds checks; see `40_accumulator`'s header comment.
- Native C tests: `cmake --build build/ci && ctest --test-dir build/ci`
  (core, vk, vk_no_icd, swapchain). Headless: the window stub backend and
  lavapipe make everything runnable without a GPU or X.

## Build & CI

- Fast inner loop: `goose check <file>` (no execution), then
  `goose run <file>`.
- Examples: `goose build examples/<nn>/<root>.goose` produces an
  executable; the sidecar compiles automatically.
- `goose format` every touched `.goose` file before committing; CI
  regenerates and diffs derived artifacts (shader spv drift gate lands
  with M0-T9).
- Build dirs: `build/dev` (daily), `build/ci` (clean, used by CI +
  ctest), `build/asan` (sanitizers). CMake presets in `CMakePresets.json`.

## Code style

- Comments explain **why**, cite the design section / task / requirement
  (`// M0-T8 (DESIGN §4)`), and record verified facts ("verified against
  goose v2026.6"). Match the surrounding file's voice.
- Public API functions get `///` doc comments, usually with an `/// Example:`
  block (the LSP and docs tooling consume these).
- Constants: `SCREAMING_SNAKE` at module scope (`MAX_FRAME_DT`,
  `DEFAULT_FIXED_STEP_HZ`); module state: `g_` prefix; types: `PascalCase`;
  functions: `snake_case`.
- New settled decisions get an ADR in `docs/decisions/` (ADR-01 is the
  template: status, context, verified findings with evidence, decisions).
- Tasks come from `PLAN.md`; when a task completes, its commit message
  starts `M0-T8: <title>` and the body summarizes work per side (C /
  Goose) — follow that format.
