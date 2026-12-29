# Engine — a 3D game engine in Goose

A memory-safe 3D game engine written in the [Goose programming
language](https://aardappel.github.io/goose/), rendering through **Vulkan**,
with **Slang** shaders, **Jolt** physics and a built-in **Dear ImGui**
editor. Goose is also the game/extension language: games are Goose
programs that import this engine as a package.

**Status:** early development (milestone M0 — see `PLAN.md`). Currently:
build skeleton, package sidecar, the window/event platform layer (real
GLFW backend or headless stub — DESIGN.md §6.1), the Vulkan device layer
(optional loader link, graceful without one), window + headless surfaces
and the swapchain lifecycle (create/recreate, acquire/present, resize →
recreate), the frame loop (`engine::run()` with its per-frame block,
time services, fixed-step accumulator, frames-in-flight sync), the Slang
shader build step (pinned `slangc` → SPIR-V + reflection tables with a
CI drift gate) and the triangle render pass (pipeline from SPIR-V,
uniform buffer, golden-screenshot readback), logging & typed config
(layers: defaults → JSON file → CLI), and the M0 demo
(`examples/00_triangle`) that renders the triangle and saves its last
frame as `golden.ppm`.

| Document | What's in it |
|---|---|
| [`TUTORIAL.md`](TUTORIAL.md) | "Build your first game" — step-by-step guide, companion branch per step (`tutorial/step-1`…`step-5`) |
| [`REQUIREMENTS.md`](REQUIREMENTS.md) | What the engine must do (features, NFRs, milestones M0–M7) |
| [`DESIGN.md`](DESIGN.md) | Code structure, module map, native shim design, API model |
| [`PLAN.md`](PLAN.md) | Fine-grained task breakdown with test criteria |
| [`docs/traceability.md`](docs/traceability.md) | Requirements traceability matrix — every R-ID → task → verification → status (v0.1 dispositions + planned M9 rows; gate-checked by `tools/check_traceability.py`) |

---

## Prerequisites

| Tool | Version | Notes |
|---|---|---|
| [Goose](https://github.com/aardappel/goose) | v2026.6+ | See install below |
| CMake | ≥ 3.27 | Builds the native layer |
| C/C++ compiler | gcc 11+ / clang 14+ / MSVC 2022 | C11 + C++20; `goose toolchain` shows what Goose picks |
| git | any recent | FetchContent + package cache |
| Python 3 | ≥ 3.10 | Tooling & test runners (from M0-T3) |
| X11 or Wayland dev headers | — | **Linux only, for GLFW**: `libx11-dev` (or `libwayland-dev` + `libxkbcommon-dev`). Without them the GLFW fetch is skipped with a warning and the headless window stub stands in (same API, in-memory windows); everything else still builds |

### Installing Goose

Prebuilt compilers are on the
[releases page](https://github.com/aardappel/goose/releases) (Linux x64,
Windows x64, macOS). Unpack and put the directory on your PATH — the
compiler finds its stdlib and runtime beside itself:

```bash
tar -xzf goose-v2026.6-linux-x64.tar.gz
# e.g. keep the tree together and symlink the binary:
mv goose-v2026.6-linux-x64 ~/.local/goose
ln -s ~/.local/goose/goose ~/.local/bin/goose
goose --version    # goose v2026.6
```

On macOS: `brew install goose-lang`. Goose keeps everything it builds
(cached packages, native parts, program objects) under `~/.goose`
(`GOOSE_HOME` moves it); deleting that directory loses nothing a build
cannot recreate.

---

## Build

### 1. Native layer (optional standalone build)

The native shims (`src/`, one object library per subsystem, bundled into
the static lib `engine_native`) build with plain CMake:

```bash
cmake --preset dev            # configure (fetches Vulkan headers; GLFW if headers present)
cmake --build --preset dev    # → build/dev/libengine_native.a
```

Presets: `dev` (RelWithDebInfo), `ci` (Release, all deps), `asan`
(Debug + AddressSanitizer/UBSan).

You normally don't need this step by hand — `goose build` configures and
builds the native part for you through the package sidecar
(`engine.build` → `cmake_target = "engine_native"`), cached per C
compiler under `~/.goose/build`.

### 2. Build & run an example

```bash
goose run examples/00_triangle/game.goose
# engine v0.1.0 · M0 demo: triangle
# INFO   engine: headless surface — offscreen rendering (no window surface)
# swapchain: 1280x720 · 4 images · fmt 37
# frames: 120 · sim time: 0.05...
# golden screenshot: golden.ppm (1280x720)
# bye
```

The demo runs the full lifecycle — config → `engine::init` → a 120-frame
run block that renders the triangle pass → `engine::shutdown` — and saves
the last frame as `golden.ppm` (a P6 PPM in the working directory: red
triangle on the dark-blue clear color). Rendering adapts to the machine:
windowed with a real display + Vulkan surface, offscreen via
`VK_EXT_headless_surface` otherwise (display-less CI, the headless window
stub), and window-only (loop without rendering) when there is no Vulkan
runtime at all. Any of the demo's settings can be overridden on the CLI:

```bash
goose run examples/00_triangle/game.goose -- --window-size=640x360 --vsync
```

`tools/verify_golden.py` checks a saved golden (the same structural gate
CI runs); the real-GPU sign-off procedure lives in
[`docs/checklists/m0-t11-real-gpu.md`](docs/checklists/m0-t11-real-gpu.md).

`goose run` compiles in-process (no separate C compiler needed); the
SPIR-V is committed (`shaders/spv/`, byte-verified by the drift gate),
so a fresh checkout runs as-is — after editing a `shaders/passes/*.slang`
source, regenerate with `python3 tools/build_shaders.py` (fetches the
pinned `slangc`). `goose build` compiles the whole program to C, builds
the package's native part with CMake, and links an executable beside
the root file. Useful variants:

```bash
goose build examples/00_triangle/game.goose && ./examples/00_triangle/game
goose check engine.goose                          # typecheck only
goose toolchain                                   # which C compiler builds will use
goose build --dry-run examples/00_triangle/game.goose   # print commands instead
```

Select a different C compiler with `--cc clang`, `GOOSE_CC`, or
`cc = "clang";` in `~/.goose/config`.

---

## Tests

Two layers, both wired into CI (`.github/workflows/ci.yml`). Rendering
tests consume the committed SPIR-V (`shaders/spv/`); after shader-source
edits, `python3 tools/build_shaders.py` regenerates it (fetches the
pinned `slangc`, compiles `shaders/passes/*.slang`, regenerates
`render_bindings.goose`). CI re-runs it with `--check` as a drift gate
so the committed binding tables AND the committed SPIR-V can never fall
behind the shader sources.

**Native shim units** run under ctest, from any preset:

```bash
cmake --preset ci && cmake --build --preset ci
ctest --test-dir build/ci --output-on-failure
```

The `vk` / `vk_no_icd` tests (M0-T6) hard-assert when a physical device
is present (lavapipe on CI) and skip gracefully without one, so ctest is
green on machines with no Vulkan runtime too. The `swapchain` test
(M0-T7/T8) drives the full lifecycle — headless offscreen variant wherever
`VK_EXT_headless_surface` exists, plus a windowed variant under `xvfb-run`
(create → 30 presented frames → resize → recreate → a fresh swapchain's
100-frame `begin_frame`/`end_frame` loop exercising the frames-in-flight
fence cadence → call-order guards → zero validation errors) — and skips
gracefully on machines without a runtime or display.

**Goose-side tests** live under `test/unit/` and `test/integration/`, one
directory per test holding a `game.goose` root file plus an optional
`expected.txt` (exact stdout to compare) and `*.png` screenshots. Run them
with the harness, which archives logs and PNGs under `build/test-results/`:

```bash
python3 tools/run_tests.py          # run all
python3 tools/run_tests.py -v       # echo each test's stdout
python3 tools/run_tests.py --filter scene   # subset by name
python3 tools/run_tests.py --list   # list discovered tests
```

The windowed integration tests (`test/integration/10_window`,
`test/integration/20_run`) run against the headless stub backend on
display-less machines and against the real GLFW backend under a virtual
display — same expected output either way. `20_run` is the M0-T8 frame
loop: a 100-frame run with frame counter == 100, pause/zero-scale dt
freeze and shutdown reset, asserted identically with or without Vulkan
(window-only mode). CI uses Xvfb + lavapipe for everything windowed:

```bash
xvfb-run -a python3 tools/run_tests.py
```

---

## Using the engine from your own game

New here? Start with the [tutorial](TUTORIAL.md) — it builds a small
game step by step (companion branch per step) and points at the examples
for everything it leaves out.

A game is a Goose program whose root file declares the engine package:

```goose
import engine from "github.com/hollandar/goose-game@v0.1";  // git, pinned tag
import engine.scene;                               // sibling modules (ADR-01)

fn main() {
    guard engine::init(engine::default_config()) else { return; }
    engine::run() { dt => {                        // once per frame (§7.6 sugar)
        // game logic here; engine::frame_count() is 1-based,
        // engine::request_close() stops the run
    } };
    engine::shutdown();
}
```

The first build fetches/builds the engine's native part automatically
(needs git, CMake and a C compiler — and a Vulkan runtime for
rendering; without one the engine degrades gracefully). Only root
files declare package sources; dependencies stay flat and pinned
(`docs/packages.md` in the Goose distribution covers this in full).
The fetched package compiles as-is: the SPIR-V it embeds is committed
(ADR-02 amendment), so a game needs no shader toolchain of its own.

**Path import** (live editing, or no git involved): extract
`goose-engine-v0.1.tar.gz` from the [release](#releases) — or clone
this repo — so the package directory sits beside your game, and
declare it by path instead:

```goose
import engine from "../engine";   // a directory, used in place — nothing is copied
```

**Sample game**: `goose-sample-game-v0.1.tar.gz` is self-contained —
the engine package beside `examples/05_game/`, import pre-wired.
Extract it and, from inside the archive's directory (the game's asset
paths are relative to it):

```bash
goose run examples/05_game/game.goose
```

### Releases

The engine is versioned by git tag. `src/include/eng_core.h` carries
`ENGINE_VERSION_MAJOR/MINOR/PATCH` — the source of truth;
`engine::version()` reports the same bytes. The release tag is
`v<major>.<minor>` (e.g. `v0.1`): an annotated tag tracking the minor
line; patch releases move the tag, and reproducible builds pin a
commit (Goose's package model: tags may move). Cutting a release:

```bash
python3 tools/release.py    # gates + dist/ archives + SHA256SUMS + the exact tag commands
git tag -a v0.1 -m "engine v0.1.0" && git push origin main v0.1
```

`tools/release.py` never tags or pushes by itself — the printed
commands are the release. Users who need byte-reproducible builds pin
the commit the tag points at: `import engine from
"github.com/hollandar/goose-game@<commit>";`.

---

## Repository layout

```
engine.goose / engine.build   the package entry module + native sidecar
CMakeLists.txt / CMakePresets.json   native build (shims → engine_native)
src/                          native shim sources (eng_* C/C++, DESIGN.md §6)
shaders/                      Slang sources + committed SPIR-V (M0-T9 onward)
tools/                        build/test scripts (M0-T3 onward)
examples/                     demo programs, each a root file
test/                         unit / native / integration tests (M0-T3 onward)
docs/                         API docs & decision records (ADRs)
```

Module map (`engine`, `render`, `scene`, `assets`, `anim`, `physics`,
`input`, `camera`, `editor`) and the rationale behind every structural
choice: **DESIGN.md**.

---

## Development workflow

```bash
# after changing native code
cmake --build --preset dev

# after changing Goose code or the sidecar
goose build examples/00_triangle/game.goose && ./examples/00_triangle/game

# sanitizer check (native shims)
cmake --preset asan && cmake --build --preset asan
```

- Every task in `PLAN.md` lists its test criteria; the harness and CI
  landed with M0-T3 and tests grow from there.
- Spike outcomes are recorded as ADRs in `docs/decisions/`.
- Code style: Goose stdlib conventions (`snake_case` functions,
  `PascalCase` structs, `eng_` C prefix) — DESIGN.md §18.

## License

**MITNC-1.1** ("MIT + No Capture") — see [LICENSE](LICENSE): MIT-style
terms for everyone except *Excluded Parties* — entities that train
general-purpose AI models on public third-party works while imposing
asymmetric research restrictions or VIP capability gating (the
Section 2(a) trigger Anthropic/Claude falls under) — with all rights
reserved against them, including an EU Art. 4(3) text-and-data-mining
opt-out. Source-available, **not** OSI open source. License text from
[the-shop/mitnc](https://github.com/the-shop/mitnc). Vendored/fetched
dependencies keep their own permissive licenses (ImGui and Jolt MIT,
GLFW zlib, stb public domain); this license governs the project's own
work.
