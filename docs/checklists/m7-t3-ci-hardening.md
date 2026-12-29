# M7-T3 · CI hardening — record

M7-T3's work items, what was already in place, and the verification this
task ran. The centerpiece is the **meta-test** (`tools/meta_test.py` +
`.github/workflows/meta-test.yml`): it injects known regressions and
proves each CI gate fails on them — the PLAN's "injected-regression
branch proves each gate fails when it should", done against the working
tree instead of a standing branch (same proof, nothing to keep in sync).

## What was already in place (M0–M7-T2)

M7-T3's work list overlaps heavily with gates the milestone demos
already shipped; this task verified them and added the meta-test on top:

| Work item | State before M7-T3 |
|---|---|
| ASan+UBSan job (native shims) | existed (linux job, GLFW on, Xvfb, leak detection + `tools/lsan-suppressions.txt`) — but UBSan was **print-only** (see below) |
| validation-layers-clean gate | existed (`--validation` runs of 02_lit/03_anim/04_physics/05_game, FATAL-on-error + ICD-noise baseline) |
| golden-image suite | existed (00–05 demos + `tools/verify_*_golden.py` structural verifiers) |
| determinism hash gate | existed (`PHYS_HASH` 04_physics, `SAMPLE_HASH` 05_game vs committed `golden_hash.txt`) |
| all gates run on PRs | existed (`on: pull_request:` — no branch filter) |

## What M7-T3 adds

### 1. Caches (linux + windows + meta-test jobs)

| Cache | Path | Key | Invalidated by |
|---|---|---|---|
| Goose toolchain | `~/.local/goose` | `goose-toolchain-v1-<os>-x64-<GOOSE_VERSION>` | Goose version bump |
| Goose build cache | `~/.goose` | `goose-build-v1-<os>-<GOOSE_VERSION>-<hash>` | any change to `*.goose`, `engine.build`, `CMakeLists.txt`, `src/**`, `shaders/passes/*.slang`, `tools/build_shaders.py` |
| slangc (pinned fetch) | `tools/slang/` | `slangc-v1-<SLANG_VERSION>-<os>-<arch>` | slangc version bump (read from `build_shaders.py`) |
| CMake FetchContent deps | `build/ci/_deps`, `build/asan-glfw/_deps` (windows: `build\win\_deps`) | `cmake-deps-v1-<os>-<hash(CMakeLists.txt)>` | `CMakeLists.txt` change (dep URLs/versions live there) |

The `~/.goose` key covers everything the sidecar/program builds consume;
Goose's own entries are content-hashed (`prog/game-<hash>`,
`pkg/local/<hash>`), so a stale restore can only miss, never misfire —
the source-hash key is a second safety net, not the only guard.

### 2. UBSan now gates (R-NF-3)

The linux ASan step ran with `UBSAN_OPTIONS=print_stacktrace=1` — UBSan's
default is print-and-continue, so the job **could not fail on UB**; the
"UBSan job" was informational. Added `halt_on_error=1` (the first UB
aborts the test → ctest fails). Verified against the full 21-test suite
on a clean tree before committing: **21/21 pass with halt on** (no
latent UB). The meta-test's `ubsan-overflow` case proves the gate now
has teeth.

### 3. Windows build job (best-effort, R-NF-5)

New `windows` job in `ci.yml`: Goose (windows-x64 zip, sha256-verified)
→ shader build → `goose check` over every example → MSVC x64 configure +
build (`/W4 /WX`) → `ctest -R ^core$` (the pure-C shim test needs no
Vulkan runtime). `continue-on-error: true` — R-NF-5 rates Windows
best-effort until **M7-T6's** dedicated pass makes it green and drops
the flag; a red here is a portability finding, not a merge blocker.
The MSVC paths it exercises (`/Gy`, `/WX`, the `vulkan-1.lib` loader
candidate) already exist in `CMakeLists.txt`; this job is their first
CI run.

### 4. The meta-test

`tools/meta_test.py` — per case: **baseline** (the gate's exact CI
command must pass on the clean tree; a red baseline proves nothing),
then **inject** a known regression, re-run, assert non-zero exit,
then **restore** (in-memory snapshots, byte-for-byte; plus a rebuild
for the gates that compile the tree). The script fails if the final
`git status --porcelain` differs from the start — no dirt may be left.

`.github/workflows/meta-test.yml` runs both tiers **weekly (Sun
05:23 UTC) + on dispatch**, not per-PR: the job mutates the working
tree while gates run (it always restores, but a PR shouldn't depend on
that). The gates themselves run on every PR via `ci.yml` — that half of
the test criterion was already true.

## Gate → injection coverage

| Gate (CI step) | Meta-test case | Injected regression |
|---|---|---|
| Shader drift gate | `shader-drift` | corrupt a binding-table value in `render_bindings.goose` |
| Doc-lint gate | `doc-lint` | strip `camera::name()`'s `///` block |
| API docs drift gate | `api-drift` | perturb a generated `docs/api/` page |
| goose check (examples) | `goose-check` | string→i64 type error in `01_scene` |
| Goose test suite | `goose-suite` | remove `set_time_scale`'s negative clamp (203_time catches it) |
| ctest (native units) | `ctest-core` | `eng_version()` returns patch+1 (parenthesized so it compiles under `-Werror` — the gate must fail at the *test*, not the build) |
| M0 golden (00_triangle) | `golden-00` | clear color → red (top-corner check rejects) |
| M4 physics outcomes (04_physics) | `determinism-04` | suppress box impulse (the outcome gate fails) |
| ASan job | `asan-heap-oob` | 1-byte heap overflow past a `malloc(4)` in `eng_version()` |
| ASan/UBSan job | `ubsan-overflow` | signed overflow through a volatile (needs `halt_on_error=1`) |

**Not injectable, by design:** the validation-layers-clean gate. Any
product regression that trips a Vulkan validation layer is UB-adjacent
(misuse of handles/buffers the engine's graceful-zero-handle convention
deliberately prevents), so there is no safe injection that yields a
validation error instead of a crash. Its teeth are the demos'
FATAL-on-error contract plus the ICD-noise baseline.

## How to run it

```
python3 tools/meta_test.py                  # fast tier (8 cases)
python3 tools/meta_test.py --tier all       # + sanitizer tier (2 cases)
python3 tools/meta_test.py --only golden-00 # one case
python3 tools/meta_test.py --list
```

Prereqs mirror the CI jobs: `goose` on PATH, a Vulkan runtime
(llvmpipe/lavapipe — the golden cases render; run **without** any
`LD_LIBRARY_PATH` override), python3 + cmake (the script configures and
builds `build/ci` / `build/asan-meta` on demand). Exit 0 only when
every selected case is PROVEN.

## Results (local verification, Ryzen 5 5600 / Mesa 26.2.4)

- **10/10 cases PROVEN** (fast 8 + sanitizers 2), tree clean after each
  run (`git status` unchanged — the script's own end check).
- Direct sanitizer evidence (beyond the cases' exit codes):
  - ASan injection: `ERROR: AddressSanitizer: heap-buffer-overflow ...
    in eng_version` (eng_core.c:9), test aborts.
  - UBSan injection: `runtime error: signed integer overflow:
    2147483647 + 1 cannot be represented in type 'int'`, halts.
- Full ASan suite (21/21) passes with `halt_on_error=1` on the clean
  tree — the CI flag change is safe (no latent UB).
- **The meta-test earned its keep on day one**: the `api-drift`
  baseline came up RED on the clean tree — M7-T2 (`a6916ff`) had added
  `render::memory_stats`, `render::mesh_pipeline_lights_ibl_shadows`
  and `anim::pose_at_into` without regenerating `docs/api/`, so the CI
  drift gate was red on main. Fixed by regeneration in `3fa0b0e`.

## Carried forward

- **M7-T6** owns making the Windows job green (and dropping
  `continue-on-error`); this task only proves the job exists and runs.
- The meta-test's cadence is weekly + dispatch; if a gate is added to
  `ci.yml` later, add its injection case here (the script's docstring
  lists the coverage contract).