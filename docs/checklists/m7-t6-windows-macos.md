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
| 51746193838 | `ccc16c3` | ✓ green | ✗ M4 hash `5204eb` | the `211_profiler` fix landed; M4 diverged — root-caused below |
| 51943760756 | `37add8f` | ✓ green | ✗ API-docs drift | the R-ASSET-6 doc edits shipped without the `docs/api/` regen; fixed in `d4c71a2`. M4 not reached (job died at the drift gate, which runs first) |
| 52021114201 | `ece0bee` | ✓ green | ✗ doc-lint (step 13) | the macOS commit's 7 new examples didn't compile under `doc_lint --compile`; fixed in `0ec160f`. M4 not reached (job died at the doc-lint gate, which runs before the build). Windows green on the render fixes — with the windows job's `continue-on-error` now dropped, that green carries over to the merge |
| 52025276863 | `e84832d` | ✓ green | ✓ green | the first run where every live gate passed at once (Dec 23's success predates the git-import gate going live with the v0.1 tag). M4 passed — the runner printed `c16efdaf` == golden (the runner lottery flipped back; update below). Fresh-clone: red at attempt 1 (private repo — the gate's anonymous clone 404s) → repo made public → re-run green |

_(no CI run is recorded for `25159d5` — the two portability/sign-off-kit
commits pushed together, so only the tip `ccc16c3` ran.)_

**M4 determinism hash — root-caused 2026-12-26, deferred (owner call).**
The CI `04_physics` PHYS_HASH diverges from the local golden
(`5204eb4903a7c01e` on CI vs `c16efdaf94546ce6` local) — reproduced
across two CI runs (51689387915 @ `223da74`, 51746193838 @ `ccc16c3`).

The earlier *thread-count* suspect is **ruled out**: a temporary
`GOOSE_JOLT_NUM_THREADS` override (sidecar rebuilt in place, the override
string confirmed in `libengine_native.a`) yields the golden hash at 1, 3,
and 11 job threads alike. The real cause is **platform-dependent
floating-point math in the camera direction path**, proven end to end:

- `camera.goose` builds the move directions from `sin(yaw)` / `cos(yaw)`
  (`forward = (-sin·cp, …, -cos·cp)`, `right = (cos, 0, -sin)`), and the
  04 script drives *continuous* yaw (the turn at frames 165–180, the
  settle at 451–480).
- Those `sin`/`cos` resolve to glibc libm, where `sin`/`cos`/`sincos` are
  **IFUNC** symbols (confirmed: `readelf --dyn-syms libm.so.6`) —
  dispatched at load time by CPUID to SSE2/SSE4/AVX/FMA/EVEX variants
  that differ by ulps. A 1-ulp velocity difference compounds over the
  600-step gauntlet into a different hash.
- Three hosts, three *deterministic-per-host* hashes — the signature of
  platform math, not a bug: local Linux/gcc/Zen 3 `c16efdaf…` (golden),
  CI Linux/gcc/other-CPU `5204eb…`, Windows/MSVC/UCRT `5e04f6dd…`
  (Windows sign-off finding 8 — UCRT is a different libm entirely).
- Consistency check: `05_game` steers with `atan2`/`sqrt` (correctly
  rounded / hardware — CPU-independent), which is why its SAMPLE_HASH
  stays stable on CI (the original observation recorded it passing cold
  on the fresh-clone job) while 04_physics diverges. Jolt's own sim path
  uses no libm transcendentals, so the divergence is entirely the
  Goose-side camera math, not the solver.

**Why the planned `CROSS_PLATFORM_DETERMINISTIC=ON` will *not* fix it:**
that flag only adds `-ffp-contract=off` to *Jolt's* compile; the
divergence originates in the Goose-side `sin`/`cos` that feed velocity
*into* Jolt, so Jolt would be bit-perfect on already-different inputs
(and at baseline ISA — no FMA instructions emitted — the flag is a no-op
anyway). The ci.yml M4-step comment "x86-64 baseline → machine-independent"
is wrong: baseline fixes *our* instructions, not libm's runtime dispatch.

**Disposition:** deferred. The golden hashes are environment-specific by
nature; making the gate cross-platform-stable is a design decision —
deterministic sim-path math, or splitting "same-host determinism
(testable on CI)" from "cross-platform golden identity (only meaningful
in a pinned reference env)". Logged as a backlog item; **not an M7-T6
criterion** (M7-T6 = Windows job green + macOS log). The M4 gate's
signal is runner-dependent (update below) until that redesign lands.

**Update 2026-12-27 — the gate is a runner lottery.** Run 52025276863
(`e84832d`) passed M4: the CI runner printed `PHYS_HASH
c16efdaf94546ce6` == golden. The functional code is identical across
all four M4-reaching runs — the only diffs in `camera.goose` /
`physics.goose` since `105864c` are `f66c4d3`'s doc-comment examples
and `// private:` markers (verified comment-only; `examples/04_physics/`,
`src/physics/`, `src/jolt/` and `golden_hash.txt` untouched) — so the
sequence green (`105864c`, Dec 23) → red `5204eb` (`223da74`,
`ccc16c3`, Dec 24–25) → green (`e84832d`, Dec 27) is entirely the
runner pool: at least two libm IFUNC variants are in play, and the gate
passes or fails on which machine GitHub schedules. Direct evidence for
the deferral: a golden-identity gate with a runner-dependent signal is
not a reliable gate. The ci.yml M4-step comment that claimed
machine-independence is corrected accordingly.

**`continue-on-error` on the windows job**: dropped in this record
commit — the windows job is green (51746193838 @ `ccc16c3`, re-confirmed
51943760756 @ `37add8f`; observation log above). A red there is now a
merge blocker (M7-T3's hand-off: "M7-T6 owns making the Windows job
green").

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
pwsh -ExecutionPolicy Bypass -File tools\win_signoff.ps1
```

Requires **PowerShell 7** (`pwsh`) — Windows PowerShell 5.1 fails to parse
the script (UTF-8 without BOM; the em-dashes mangle). Found the hard way
on the 2026-12-26 run.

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
| Date | 2026-12-26 |
| OS build | Windows 11 Pro, build 26200.9278 |
| GPU / driver version | AMD Radeon RX 7800 XT — 32.0.32031.5009 (discrete); AMD Radeon(TM) Graphics — 32.0.21045.35002 (integrated) |
| Goose version | v2026.6 (runtime 7dae532b125a) |
| MSVC (`cl.exe`) / CMake version | MSVC 14.52.37025 (VS 2026 v18.12.2, amd64 dev shell) / CMake 4.4.0 |
| Vulkan SDK version | 1.3.296.0 |
| Script result | 3 FAILING STEPS, all golden/hash observations (editor_05 pin, 04_physics hash, 05_game hash + red-pixel probe — findings 7–9); every build/type-check/suite step PASS. Log: `build\m7t6-windows-signoff.log` |
| ctest | 21/21 pass, 0 skip |
| Goose suite | 51 pass / 0 fail / 25 skip, 76 total — all 25 skips are headless-surface render tests, expected on a real driver (m0-t11 precedent): integration 40_imgui, 60_viewport, 70_gizmo, 81_mat_preview, 83_physics_debug, 84_stats_overlay, 85_console, 86_keybinds, 87_anim_panel; unit 97_pbr_sphere, 99_skybox, 100_ibl, 120_lights, 130_light_types, 140_directional_shadows, 141_csm, 142_spot_shadows, 144_post_tonemap, 145_render_settings, 150_skinning, 160_blend, 170_instancing, 194_physics_debug_draw, 215_lights_ibl_shadows, 216_pose_mem |
| ADR-11 audit | ship_00/03/04: imgui=0, slang=0 ✓. editor_05: imgui=0 — **symbol table blind** (`/Gy` + `/OPT:REF` strip even the editor build's symbols); the "> 0" criterion is unmeasurable as scripted, size delta is the only evidence: editor 3,271,680 B vs ship avg 1,233,579 B (finding 11). SAMPLE_HASH pin: editor_05 run printed `ec940a200cb83eda` ≠ pin `738661818bf5e46f` — real-time drift, not a strip regression (finding 7) |
| Visual check | 00_triangle ✓ (golden verified, no corruption); 04_physics ✓ animates, no Z-fighting/explosions; 05_game — **artifacts found** (dark quad across the pedestal, see-through wall/floor corners, pose-dependent) → root-caused to the depth-format bug (finding 5), fixed 127→126, re-run confirmed clean by the tester |
| Notes / findings | Findings 1–11 below; fixes committed with this record |
| Signed off by | _(milestone owner)_ |

### Findings from the 2026-12-26 Windows run

The run found six real defects (the m0-t11 pattern: sign-offs catch what
CI cannot) and five observations. Fixes 1–6 are committed alongside this
record; observations 7–11 are recorded, not re-pinned (re-pin policy:
milestone owner).

**Fixes:**

1. **Swapchain ctest crash (0xc0000409)** — `test_swapchain` tripped its
   zero-validation-error gate: VUID-vkCmdWriteTimestamp-None-00830 (the
   query pool was never reset between timestamp writes) → `__fastfail`.
   Fix: `vkCmdResetQueryPool` before each timestamp write
   (`src/vk/eng_vk.c`). ctest 21/21 after.
2. **`eng_now_ns` int64 overflow** — the Windows FILETIME→ns path
   multiplied raw ticks ×100 *before* subtracting the 1601→1970 epoch
   offset; raw ticks ×100 overflows int64 and wraps negative, so the
   profiler clock went haywire (211_profiler red). Fix: subtract
   116444736000000000 first, then ×100 (`src/core/eng_core.c`, QPC
   branch).
3. **SKIP-first-line contract, tests 84–87** — stats_overlay / console /
   keybinds / anim_panel exited non-zero without the SKIP first line on
   hosts without `VK_EXT_headless_surface`, so they counted as failures.
   Fixed to the `run_tests.py` contract (first line `SKIP …` + exit 0).
   Suite went 49 pass / 6 fail → 51 / 0.
4. **80_browser: ReFS drops mtime updates** — the browser watch flaked
   on this dev drive (D: is ReFS). Repro with plain .NET/Win32 writes
   (no Goose/engine code): a write→read→write sequence drops
   LastWriteTime on roughly half of writes, permanently (≥2 s observed;
   the freeze is per-write-event — the next write refreshes it); file
   **size** updates are always synchronous; `SetFileTime` un-freezes;
   NTFS showed 0/6 freezes. Fix: the watch tracks **(mtime, size)** —
   `eng_fs_mtime` gained sub-second precision (GetFileAttributesExW) and
   a new `eng_fs_size` (`src/assets/eng_assets.c`, `eng_assets.h`,
   `assets.goose` extern + wrapper), `BrowserWatch.size`, and the poll
   predicate became "mtime **or** size changed" (`editor.goose`, R-ASSET-6
   doc updated). 8/8 passes on ReFS. Remaining hole: a same-size rewrite
   with a dropped mtime is caught only at the *next* write — documented
   at the R-ASSET-6 site.
5. **05_game depth attachment was S8_UINT, not D32** — the render pass
   was created with depth format `127` (`VK_FORMAT_S8_UINT`,
   stencil-only) while the comment directly above the call site specifies
   D32, and *every* other call site in the repo passes `126`
   (`VK_FORMAT_D32_SFLOAT`). Worse: `eng_render_depth_aspects()` maps 127
   to `default:` → `ASPECT_DEPTH`, invalid for S8_UINT — so on the AMD
   driver the depth test was undefined and fragments resolved in
   submission order: draw-order overdraw that looked like "seeing inside
   the cubes" (dark quad across the pedestal, see-through wall/floor
   corners), varying with camera pose. Fix: `127`→`126`
   (`examples/05_game/game.goose`). Verified: `--validation` run shows
   zero depth/stencil/framebuffer VUIDs; tester confirmed the demo clean.
   `SAMPLE_HASH` covers sim state only (`state_hash(world, plank, marble,
   ch, score, flash)` — no pixels), so no pin moves. Analysis doc:
   `INSIDE_ISSUE.md` (kept out of the commit; fold in if desired).
6. **`win_signoff.ps1` requires pwsh 7** — Windows PowerShell 5.1 fails
   to parse it (UTF-8 without BOM; em-dashes mangle). The Run section
   above now says `pwsh`.

**Observations (recorded, not acted on):**

7. **05_game / editor_05 SAMPLE_HASH is not reproducible windowed** —
   three distinct hashes across three runs on the *same* host
   (`bb219f0c…`, `dfb40349…`, `e332f28a…`; win at frame 557/558/558;
   editor_05 printed `ec940a200cb83eda`). Windowed runs pace the sim in
   real time (frame-pacing drift); the pin `738661818bf5e46f` is the
   Linux headless golden (deterministic 1 step/frame). The ADR-11 pin
   check cannot pass windowed on any host — the hash check needs a
   headless run or a windowed-only annotation (owner call).
8. **04_physics PHYS_HASH platform delta** — `5e04f6dd3347abf4` is
   deterministic on this host (identical across reruns) but ≠ golden
   `c16efdaf94546ce6` (Linux/gcc): the known MSVC-vs-GCC float
   difference, same family as the M4 open observation above.
   `contacts=0 pts=0` is expected (Jolt sleeps settled pairs).
9. **05_game red-pixel probe is pose-dependent windowed** —
   `verify_sample_golden.py` gate 3 (pedestal/post red pixels ≥ 100) saw
   6–7 px on this host. At frame 600 the scripted director has ended
   (`HASH_FRAME = 600`) and the first-person camera pose depends on
   real-time pacing, so the pedestal is frequently out of frame. Not a
   render bug (post-fix frames are clean); the probe assumes the Linux
   headless pose. Same owner call as 7.
10. **`--validation` run: 5 pre-existing VUID classes, none
    depth-related** — SPIR-V versioning ×3 (`pCode-08737` ×2,
    `pCode-08742`: slangc emits SPIR-V 1.5 under Vulkan 1.0 semantics)
    plus fence lifecycle ×2 (`vkQueueSubmit-fence-00063`,
    `vkResetFences-pFences-01123`). The game's shutdown validation gate
    would fail on these; follow-up candidates (shader target version,
    fence reset ordering) — separate from M7-T6.
11. **ADR-11 audit: symbol table blind** — `dumpbin` shows 0 imgui
    symbols even in the editor build (`/Gy` + `/OPT:REF` strip them), so
    the "editor_05 > 0" criterion is unmeasurable as scripted; the size
    delta (editor 3.27 MB vs ship avg 1.23 MB) is the only evidence.
    The audit needs a `/OPT:NOREF` build or a size-delta criterion —
    follow-up.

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

The script records all stages in `build/m7t6-macos-signoff.log`.
Check actual device discovery and the skip list on each host. MoltenVK
1.4.2 exposed headless surfaces on this machine. The windowed tests
require a logged-in desktop session.

### Sign-off record · 2026-12-27

**Manual QA closed with automated findings outstanding.** Adrian Holland
confirmed the final gameplay, stability and editor retests. The run used
the changes in this commit on top of `37add8f`. The script prints the
base commit because it ran before the changes were committed.

| Field | Value |
|---|---|
| Date | 2026-12-27 AEDT |
| macOS version / arch | 27.2.1 (26B131), arm64 |
| GPU / Metal | Apple M5 via MoltenVK |
| Goose version | v2026.6 (runtime `7dae532b125a`) |
| Clang / CMake version | Apple Clang 21.0.0 / CMake 4.5.2 |
| MoltenVK / loader version | 1.4.2 / 1.4.370.0 |
| Build | Shader regeneration and drift check, native build and all seven example type checks passed |
| Signed off by | Adrian Holland, manual Mac QA |

#### Manual coverage

- [Sample game](m5-t11-sample-game.md#sign-off-record) gameplay and
  window stability passed after the resize fix. The sample rebuilds
  framebuffers and readback storage when swapchain images change.
- Editor testing covered startup, Retina text and pointer alignment,
  panel clicks, selection, drag release, Escape cancellation and rotation.
  The final retest covered local rotation axes and ring sizing near and
  far from the object. The scripted Z rotation preserved position and scale.
- Display density is read at editor startup. Mixed-density monitor
  switching was not verified.

#### Automated findings

The [sign-off log](macos-2026-12-27/signoff.txt) records exit code 1
with four failing stages. The local repository path is abbreviated.

| Stage | Result |
|---|---|
| CTest | 20 passed, 1 failed, 0 skipped. The cube test found different pixels for the default and unbound IBL pipelines. |
| Goose | 64 passed, 12 failed, 0 skipped. Both the Inspector and gizmo math unit tests passed. |
| Triangle | 120 frames, 2560×1440 screenshot verified |
| [Physics frame](macos-2026-12-27/physics.ppm.gz) | Image and log checks passed. `PHYS_HASH e6985e79380bf136` differed from `c16efdaf94546ce6`. |
| [Sample frame](macos-2026-12-27/sample.ppm.gz) | Image and log checks passed. All three pickups collected. `SAMPLE_HASH e9cc72f7360e8bd3` differed from `738661818bf5e46f`. |

The two captures are gzip-compressed PPM files. The sample uses elapsed
time for windowed simulation and a fixed step per frame in headless runs.
The reference hashes remain unchanged.

The failing Goose tests and their first failed assertions follow.

| Test | Assertion |
|---|---|
| `test/integration/70_gizmo` | hover changes pixels |
| `test/integration/81_mat_preview` | A: red dominates |
| `test/unit/100_ibl` | F end_frame |
| `test/unit/130_light_types` | spot: golden max channel diff <= 6 |
| `test/unit/144_post_tonemap` | linear clamp: blowout exists (255 pixels) |
| `test/unit/145_render_settings` | bounds: notch lights up (box crosses empty space) |
| `test/unit/150_skinning` | clip advances pixels |
| `test/unit/160_blend` | GPU blend == CPU mix (byte-exact) |
| `test/unit/211_profiler` | C overhead under 1% |
| `test/unit/215_lights_ibl_shadows` | bound IBL changes pixels |
| `test/unit/97_pbr_sphere` | golden: max channel diff <= 6 |
| `test/unit/99_skybox` | A: max channel diff <= 6 |

## Documented gaps / open items

- **Fresh-clone git-import gate — resolved 2026-12-27.** It stayed red
  while the repo was private (maintainer decision, 2026-12-25 — see
  M7-T5's record): the gate's anonymous `git clone` of the git-import
  form (`github.com/hollandar/goose-game@v0.1`) fails for outsiders.
  The maintainer made the repo public; the re-run (52025276863,
  attempt 2) is green. The tutorial still teaches the path-import form;
  the git form is now fetchable by anyone.
- **M4 hash CI divergence — root-caused, deferred (owner call,
  2026-12-26).** Platform-dependent libm `sin`/`cos` (glibc IFUNC on
  Linux, UCRT on Windows) in the `camera.goose` direction path; the golden
  hashes are environment-specific by nature. The `CROSS_PLATFORM_DETERMINISTIC`
  experiment does **not** fix it (wrong layer — Jolt-internal, vs the
  Goose-side math that feeds Jolt). Backlog item: the determinism-vs-golden
  redesign (deterministic sim-path math, or split same-host determinism
  from cross-platform golden identity). Full diagnosis in the observation
  section above. Not an M7-T6 criterion; the gate's signal is
  runner-dependent (2026-12-27 update in the observation section) until
  that lands.
- **`continue-on-error` on the windows job** — dropped in this record
  commit (windows job green: 51746193838 @ `ccc16c3`, 51943760756 @
  `37add8f`).
- **API-docs drift gate (red at `37add8f`)** — fixed in `d4c71a2`:
  `docs/api/` regenerated for the R-ASSET-6 `file_size` / browser-watch
  doc additions the Windows sign-off fixes shipped without the regen.
- **The sign-off runs themselves** — Windows done 2026-12-26 (record +
  findings 1–11 above; six defects found and fixed, the m0-t11 pattern);
  macOS manual run closed 2026-12-27 with the findings above (manual
  QA passed; the four automated stages are recorded, not re-pinned).
  Follow-ups the Windows run opened, none of them M7-T6 blockers:
  headless-vs-windowed golden hash/probe policy (findings 7, 9 — owner
  call), `--validation` VUID cleanup (finding 10), ADR-11 audit method
  (finding 11).
