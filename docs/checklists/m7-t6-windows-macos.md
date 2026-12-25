# M7-T6 · Windows/macOS best-effort pass — record

M7-T6's work items and verification (PLAN.md's M7-T6; covers R-NF-5:
Linux primary, Windows 10+ best effort, macOS best effort with MoltenVK
acceptable). Two verification halves:

1. **CI** — the `windows` job (MSVC build + `goose check`) going green,
   and dropping its `continue-on-error` (M7-T3 handed that over:
   "M7-T6 owns making the Windows job green").
2. **Manual sign-offs** on real hardware — the m0-t11 pattern: things CI
   cannot prove (a real MSVC *link* of the Jolt consumers, goose
   build+run of the physics games on a real GPU/driver, the ADR-11
   deferred MSVC-half audit, the windowed render path). The scripted
   runners are new task artifacts: `tools/win_signoff.ps1` and
   `tools/macos_signoff.sh` — each tees a full log to `build/` for the
   record commit.

**Reference commit:** `25159d5` (the portability-fix commit below) or
later.

## CI findings + fixes (runs at `223da74` / `bc40c77`, 2026-12-24)

Three independent reds on main, diagnosed from the job logs (the repo is
private; the logs were fetched through the API), all fixed in `25159d5`:

| Finding | Symptom | Fix |
|---|---|---|
| Jolt CRT mismatch | 6 `test_jolt*` targets: 840× LNK2038 (`RuntimeLibrary` /MT vs /MD) + 48× LNK2005 (libcpmt vs msvcprt) + 6× LNK1169 | `CMakeLists.txt`: force `USE_STATIC_MSVC_RUNTIME_LIBRARY=OFF` before FetchContent (Jolt defaults it ON; OFF → Jolt inherits the project's /MD) |
| No-loader test links | `test_render` (16) + `test_swapchain` (5): unresolved `vk*` + `eng_vk_raw_*` — the Windows CI runner has no Vulkan SDK, and the raw accessors have no no-loader stubs | both tests built only when `ENGINE_VULKAN_LIB` was found — the established GLFW/window-test conditional-build pattern; loader-present paths stay covered by the linux job |
| MSVC C2099 ×3 | `static const float rot[4] = { …, s, s }` with a const-float `s` — C's static initializers take literal constants (gcc accepts the const-variable form as an extension; MSVC rejects) | `test_jolt_world.c` / `test_jolt_character.c`: literals inlined |

Plus one CI-flake fix found on the same runs: `211_profiler` Part C (the
<1% profiler-overhead criterion) went red on the shared CI VM while green
everywhere — sequential measurement phases bias the delta with
frequency/thermal drift, and the fixed per-pair clock cost sits close to
1% of a 50k-op denominator. Fixed keeping the criterion and its
detection teeth: 250k ops/frame + three INTERLEAVED rounds, min per
phase (`test/unit/211_profiler/game.goose`). Local: 3/3 stable, suite
76/76.

**CI observation log** (fill in as runs land):

| Run | Commit | windows job | linux job | Notes |
|---|---|---|---|---|
| _(pending)_ | `25159d5` | | | first run with the fixes |

**M4 determinism hash — open observation.** Run 51689387915 (`223da74`,
cold caches) died at the M4 gate: `FAIL hash mismatch: run 5204eb4903a7c01e
!= golden c16efdaf94546ce6` — same code, same gcc 15.2.0, same glibc
family, identical render pixel counts, but a different physics hash than
local. Not cache poisoning (fully cold run), not Jolt drift (pinned
v5.7.0), and 05_game's physics hash passed cold on the fresh-clone job.
The latest suspect is thread-count-dependent behavior: the shim leaves
`num_job_threads` at -1 (Jolt auto-detects `hardware_concurrency - 1` —
11 local vs ~3 on CI runners), and Jolt's own contract (Docs/
Architecture.md) only guarantees determinism for the *same binary*;
cross-environment determinism needs `CROSS_PLATFORM_DETERMINISTIC=ON`
(~8% slower) and still leaves listener-callback order non-deterministic
(the 04 demo's contacts are print-only, so that exposure shouldn't reach
the hash). The `211_profiler` fix unblocked the suite, so the next run
re-reaches the M4 gate: if the hash matches, it was a one-off; if it
diverges again, the `CROSS_PLATFORM_DETERMINISTIC` pin is the next
experiment (it would move the local golden — re-pin only with the
milestone owner's sign-off).

**`continue-on-error` on the windows job**: dropped in the record commit
that follows the first green windows run (run ID recorded above). Until
then it stays (M7-T3's arrangement: a red there is a portability finding,
not a merge blocker).

## Windows manual sign-off

What CI cannot prove: the MSVC link of the Jolt consumers (the
/MT-vs-/MD fix has never been through a real link), goose build+run of
the physics games on a real GPU, the ADR-11 deferred MSVC-half audit
(`/Gy` + `/OPT:REF` symbol counts, shipping vs editor builds), and the
windowed render path on a real driver.

### Prerequisites

| What | Notes |
|---|---|
| Windows 10+ x64 | |
| VS 2022/18, "Desktop development with C++" | provides `cl.exe` + CMake; the script enters an **amd64** dev shell itself (the m0-t11 gotcha: the default `Enter-VsDevShell` is x86, which fails against the x64 `vulkan-1.lib`) |
| Vulkan SDK | loader + `vulkan-1.lib`; without it the engine takes its no-loader path (render tests skip, demos run window-only) and the sign-off is degraded — the script says so |
| Goose v2026.6+ | windows-x64 tarball from the releases page, on PATH |
| git, Python ≥ 3.10, CMake ≥ 3.27 | |

### Run

```
powershell -ExecutionPolicy Bypass -File tools\win_signoff.ps1
```

The script never stops at the first failure — it enumerates every
finding and transcribes everything to `build\m7t6-windows-signoff.log`.
Steps: environment → shaders (+drift gate) → cmake/ctest (full, MSVC) →
`goose check` (all examples) → Goose suite → ADR-11 audit (4 binaries,
`dumpbin` symbol counts + the `SAMPLE_HASH 738661818bf5e46f` pin) →
demos (`00_triangle` self-terminating; `04_physics` / `05_game` watched
for their hash lines then stopped — windowed runs are uncapped by
design, the kill is expected).

### Visual check (the human part, while the windows are open)

- [ ] `00_triangle`: red upright triangle (apex top-center) on
      dark-blue, ~50% coverage, no corruption/flicker (m0-t11's shape)
- [ ] `04_physics`: the crate stack + pushable box + hinged plank +
      character animate; no Z-fighting, no NaN explosions, no black
      frames
- [ ] `05_game`: the sample level renders (lit scene, pickups, seesaw);
      the scripted scenario collects all three pickups (the `win:` line)
- [ ] No console errors beyond the documented skips

### Sign-off record (fill in, commit back)

| Field | Value |
|---|---|
| Date | |
| OS build | |
| GPU / driver version | |
| Goose version | |
| MSVC (`cl.exe`) / CMake version | |
| Vulkan SDK version | |
| Script result | (attach `build\m7t6-windows-signoff.log`) |
| ctest | (x/y pass, z skip — list the skips) |
| Goose suite | (x pass / y skip / 0 fail — list the skips) |
| ADR-11 audit | (ship_00/03/04 imgui counts must be 0; editor_05 > 0; sizes; SAMPLE_HASH pin) |
| Visual check | |
| Notes / findings | |
| Signed off by | |

## macOS manual sign-off

R-NF-5 accepts Metal via MoltenVK. The ADR-11 audit is **not** re-run
here (it is MSVC-specific — `/Gy` + `/OPT:REF`; the Linux numbers live
in ADR-11's consequences).

### Prerequisites

| What | Notes |
|---|---|
| macOS (Apple Silicon or Intel) | run from a logged-in GUI session, **not** SSH — the windowed tests need a window server |
| Xcode Command Line Tools | `xcode-select --install` |
| Homebrew: `molten-vk` + `vulkan-loader` | the Metal-backed ICD + the loader; the script sets `CMAKE_PREFIX_PATH` (Homebrew's lib dir is not a default CMake search prefix on Apple Silicon) and pins `VK_ICD_FILENAMES`/`VK_DRIVER_FILES` for deterministic ICD discovery. Without them the GPU steps degrade to the no-loader path — the compile-portability half still runs |
| Goose v2026.6+ | macos-arm64 or macos-x64 tarball from the releases page, on PATH |
| git, Python ≥ 3.10, CMake ≥ 3.27 | |

### Run

```
./tools/macos_signoff.sh
```

Same contract as the Windows script: enumerates findings, never stops at
the first failure, tees to `build/m7t6-macos-signoff.log`. Expected
differences from Linux CI: **no `VK_EXT_headless_surface` under
MoltenVK** (the render/swapchain headless variants skip gracefully —
record the skip list, m0-t11 precedent); the windowed tests open real
windows during the Goose suite; clang (`-Wall -Wextra -Werror`) may
surface warnings gcc never saw — a clang-only warning is a portability
finding to record, not a script failure.

### Sign-off record (fill in, commit back)

| Field | Value |
|---|---|
| Date | |
| macOS version / arch | |
| GPU / Metal | |
| Goose version | |
| clang / CMake version | |
| MoltenVK / loader version | |
| Script result | (attach `build/m7t6-macos-signoff.log`) |
| ctest | (x/y pass, z skip — list the skips) |
| Goose suite | (x pass / y skip / 0 fail — list the skips) |
| Demo runs | (00_triangle / 04_physics / 05_game: hash lines + golden verifies) |
| Notes / findings | |
| Signed off by | |

## Documented gaps / open items

- **Fresh-clone git-import gate stays red** while the repo is private
  (maintainer decision, 2026-12-25 — see M7-T5's record). The tutorial
  teaches the path-import form; the git form is documented for when the
  repo goes public. Not an M7-T6 finding.
- **M4 hash CI divergence** — open observation above; resolved or
  escalated by the next CI runs after `25159d5`.
- **`continue-on-error` on the windows job** — dropped in the record
  commit following the first green run.
- **The sign-off runs themselves** — pending; the tables above are the
  deliverable. A gap found by either run is recorded there and fixed as
  a follow-up commit (the m0-t11 pattern: the sign-offs found real bugs
  CI could not see).
