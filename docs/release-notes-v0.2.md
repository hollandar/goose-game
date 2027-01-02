# Goose engine v0.2.0 — release notes

**Prepared:** 2027-01-02 (M9-T8, the release gate) · **Completed:**
2027-01-02 (M9-T9 closure — the final task; the one remaining release
act is listed at the end) ·
**License:** MITNC-1.1 (MIT + No Capture) ·
**Source of truth for the version:** `src/include/eng_core.h`
(`ENGINE_VERSION_*`), reported by `engine::version()`.

v0.2 is the **spatial-audio release**: the engine can hear the world —
and the showcase that proves it is a walkable Intel Sponza with a full
soundscape (`examples/07_sponza`). It also carries the M8 "v0.2
direction" work — the gamepad, camera shake, and contract-hardening
gaps closed since v0.1. One hundred and twenty-nine requirements are
tracked (104 at v0.1 + the 25 §12A/§12B audio/demo additions — all
delivered; the three met* carries are release-act / host-sign-off
items); the full matrix (R-ID → task → verification → status) is
[`docs/traceability.md`](traceability.md).

## What's new since v0.1

### Spatial audio (M9 — "Hear the world")

- **Backend (M9-T1):** Steam Audio 4.8.1 (Valve's phonon) — the
  spatialization engine — behind an `extern "C"` shim. Optional: a
  pinned prebuilt fetch (`tools/fetch_audio.py`, sha256-pinned 181 MB
  zip); without it the engine compiles an explicit fallback and every
  program still builds and runs. The authoritative backend record —
  version, license, platform matrix, correctness caveats with
  workarounds, upstream-health re-evaluation triggers — is
  [`ADR-14`](decisions/ADR-14-spatial-audio-backend.md); the shim
  contract, conventions, and fallback matrix are
  [`ADR-15`](decisions/ADR-15-audio-architecture.md).
- **Device, mixer & streaming (M9-T2):** miniaudio 0.11.26 (public
  domain / MIT-0, vendored single header — sha256-pinned, committed
  not fetched: the device/mixer is core) for device output and asset
  decoding (WAV/FLAC/MP3 — one header with dr_wav/dr_flac/dr_mp3
  embedded; the decode matrix is ADR-15 §9);
  the audio device with its command/event rings (bounded, never blocks
  the game thread), the mixer (master + bus mute/solo/volume), and
  bounded streaming pools.
- **Spatialization (M9-T3):** HRTF binaural rendering and a stereo
  path through phonon's processor; source/listener surfaces with
  orientation and gain; occlusion, distance attenuation, and air
  absorption readouts; engine-pan fallback when no backend exists
  (R-AUDIO-4's degradation, goldens-pinned).
- **Geometry, materials & runtime propagation (M9-T4):** scene meshes
  into the propagation sim, material-driven reflections/reverb,
  runtime occlusion raycasts (blocked/clear goldens), listener-moved
  propagation.
- **Ambisonics & baked propagation (M9-T5):** ambisonic beds, the
  probe-batch bake pipeline, and the versioned bake container — magic +
  container format + baking phonon version must all match, anything
  else is rejected, never misread (R-AUDIO-7); stale-data detection.
- **Editor authoring & diagnostics (M9-T6):** the audio panel, source
  editing, propagation debug overlays, and the bake controls in the
  ImGui editor (compiles out of shipping games, like the rest).
- **Demo & hardening (M9-T7):** `examples/06_audio` — moving listener,
  positional one-shots, looping ambience, occlusion through walls,
  material-driven reverb, the ambisonic bed, a baked room, gamepad
  volume — runs headless for CI; `test/integration/91_audio_trace`
  pins the deterministic headless contract (both build shapes print
  identical stdout).
- **Performance & the release gate (M9-T8, this milestone):** the
  R-AUDIO-16 CPU budget **MET with ~9x headroom** (32-voice HRTF render
  sum 0.216 ms vs the 2.0 ms budget, 48 kHz —
  [`docs/perf/m9-t8.md`](perf/m9-t8.md)); device end-to-end runs with
  zero underruns at N=32; no audio-thread allocation, proven at three
  layers (structural grep, the bounded-pool runtime test, the
  ASan+LSan gate). The bench harness
  (`tools/bench/bench_audio.goose`) measures source-count scaling,
  propagation tiers, bake-vs-runtime, worker queue depth, callback
  latency, and device end-to-end.
- **Walkable Sponza showcase (M9-T9 — the final task):**
  `examples/07_sponza` — the §12A integration testbed and the §12B
  showcase. The redistributable Intel 2022 Sponza (CC BY 4.0, provenance
  recorded per §12B; the subset is authored by a sha256-pinned script
  and fetched on-demand, never committed), the full PBR + IBL + shadow
  + tonemap + fog stack in two quality tiers, a walkable first-person
  route (Jolt character over baked band colliders), and the complete
  soundscape: ambient bed, localized one-shots, three reverberation
  zones, material-aware occlusion through the colonnade (phonon's
  binary raycast, the transition pinned exactly in CI), and the
  listener tied to the camera. The test story: teleport-based
  checkpoint probes, two CI verifiers (run log + structural golden —
  both negative-tested), and a determinism proof (the golden is
  byte-identical across runs with the audio block in — the audio half
  has zero render impact, R-AUDIO-15). The real-GPU sign-off
  checklist: [`docs/checklists/m9-t9-real-gpu.md`](checklists/m9-t9-real-gpu.md).

### M8 direction work (since v0.1)

- **Gamepad support** (R-INP-6) — the v0.1 limitation is closed: a C
  device table, GLFW mapping poll, and the Goose domain API.
- **Camera shake/impulse hooks** (R-CAM-5) — the v0.1 limitation is
  closed.
- **Stepped batch asset loading** (R-ASSET-8) with progress, so big
  loads never stall a frame.
- **World reset determinism** (R-PHY-9/10) — physics reset recreates
  the world identically.
- **Declared render graph** (R-REN-2) and **sky blur** (R-SKY-2).
- **Two-window handle API** (R-PLAT-3).
- **Deterministic sim math** (ADR-13) — the determinism-vs-golden
  redesign recorded at v0.1.
- **Contract closure (M8-T4/T6):** the boundary gate
  (`tools/check_boundary.py`), the requirements-to-proof gate
  (`tools/check_traceability.py`), the acceptance matrix, and the GPU
  memory budget gate (62.0 MiB reference-scene peak vs the 2 GB
  budget).

## Backend, license & platform requirements

The audio stack adds two third-party components on top of the v0.1
stack (Jolt MIT, GLFW, Vulkan SDK, Dear ImGui zlib, slangc
MIT-licensed):

| Component | Version | License | How it ships |
|---|---|---|---|
| Steam Audio (phonon) | 4.8.1 (pinned) | Apache-2.0 (core distribution — verified) | **Optional fetch**: `python3 tools/fetch_audio.py` (sha256-pinned 181 MB prebuilt zip; CMake auto-detects it) |
| miniaudio | 0.11.26 (pinned) | Public domain / MIT-0 | Vendored single header (sha256-pinned) |

The engine depends **only on phonon's core C API** — no Steam Audio
editor plugins, no proprietary middleware (R-AUDIO-14). The engine's
own license (MITNC-1.1) is unchanged; Apache-2.0 code is compatible
and stays a separate, optional component.

| Platform | Audio status |
|---|---|
| Linux x86-64 | **Primary** — CI fetches phonon and gates the full audio suite (phonon shape); the fresh-clone job gates the fallback shape |
| Windows x64 | Best effort — CI gates the fallback shape; phonon is an opt-in fetch, after which CMake places phonon.dll beside every test executable automatically (Goose-built programs need the DLL dir on PATH or the DLLs beside the sidecar) |
| macOS | Best effort — opt-in fetch; `libphonon.dylib` and `phonon.bundle` must stay paired (the built-in HRTF dataset lives in the bundle); **Apple Silicon caveat**: upstream #581 breaks bilinear HRTF interpolation (use `IPL_HRTFINTERPOLATION_NEAREST` + `spatialBlend = 1` — the workaround is ADR-14's record); manual sign-off gate (`tools/macos_signoff.sh`) |
| Linux ARM64 / Windows ARM | Not supported — no pinned upstream build exists; the fetch fails by name (moot for R-NF-5's matrix) |

The full platform record, including the per-platform build shapes and
the unsupported-path behavior, is
[`docs/arch/audio.md`](arch/audio.md)'s "Portability & deployment".

## Fallback matrix

Audio degrades explicitly, never silently-magically — every row is
tested (the fallback shape runs the same programs with identical
stdout; ADR-15 §7):

| Condition | Behavior |
|---|---|
| No phonon at build time (the fetch was never run) | Every create returns `NO_BACKEND` with the status queryable; the program runs with silent audio (R-AUDIO-13's explicit error); spatialization degrades to engine pan (R-AUDIO-4) |
| Context/effect/HRTF creation fails at runtime | Slot released, handle 0; the module falls back to the stereo path |
| No audio hardware | The silent null device runs (timer-driven, ~48 kHz) — the CI runners and this dev host both run it |
| Bake container mismatch (magic / format / phonon version) | `VERSION_MISMATCH` — rejected, never misread (R-AUDIO-7) |
| Output buffer too small | `BUFFER_TOO_SMALL` — the save reports the required size instead of truncating |

## Verification (the M9-T8 release gate)

- **Budgets** ([`docs/perf/m9-t8.md`](perf/m9-t8.md)): R-AUDIO-16 CPU
  budget MET (~9x headroom); device end-to-end underruns=0 at N=32;
  streaming memory as a computable bound (no RSS claims); the
  audio-thread allocation audit at three layers.
- **Tests:** ctest 27/27 (ENGINE_WERROR=ON, warning-free) · ASan+LSan
  (`detect_leaks=1`) clean on all 6 audio tests · Goose suite 96/96 ·
  doc_lint 949/949 public functions documented + exemplified ·
  boundary + traceability gates clean (129 R-IDs).
- **CI fixtures** (the PLAN's "null, stereo, and Steam Audio paths
  where available" — the coverage table is
  [`docs/arch/audio.md`](arch/audio.md)'s "CI coverage"): underruns
  (the device/mix tests' event paths), leaks (the ASan job), stale
  bake data (the demo gate's `stale=no` + the bake round-trip),
  ABI/version mismatch (the spike's `EXPECTED_PHONON_VERSION` pin +
  the bake header's phonon version), missing documentation (the
  doc_lint step), the bench harness smoke (structure-gated, no timing
  golden), and the fallback-shape audio suite on a clean Linux machine
  (fresh-clone step 3c) and on Windows (the `audio_spatial` gate).
- The one path CI cannot take is the real-audio-hardware branch
  (runners have no sound devices) — it is documented as manual
  sign-off where a device exists.
- **Closure-time state (M9-T9):** the full suite re-ran green at
  closure — doc_lint 954/954 (c4's `mesh_add`/`mesh_release`
  docstring fix + PR #23's documentation examples), ctest 27/27, Goose
  suite 96/96, ASan+LSan clean on all 6 audio tests, boundary +
  traceability gates clean (129 R-IDs, 0 planned), and the demo's two
  verifiers joined the CI gates (c5).

## Closure & the remaining release act (maintainer)

**M9-T9 · Walkable Sponza PBR & spatial-audio showcase is DONE**
(2027-01-02) — the last task of the plan (M0..M9, all milestones
exited). It landed the last open requirement family (R-DEMO-1..9) and
flipped all 25 §12A/§12B rows from planned to delivered in
[`docs/traceability.md`](traceability.md) (three met* carries — the
release-asset re-host, the GPU-memory numbers, the editor-UI pass — are
release-act / host-sign-off items recorded per row and in
[`docs/checklists/m9-t9-real-gpu.md`](checklists/m9-t9-real-gpu.md)).
This document is completed at that closure.

**The version bump is done:** `ENGINE_VERSION_*` in
`src/include/eng_core.h` is 0.2.0 (the source of truth
`engine::version()` reports), and the annotated tag **v0.2** sits on
the release commit (v0.1's precedent — the tag sits on the release
commit; Goose's package model: tags may move, pin a commit for
byte-reproducible builds).

The one remaining act is the **Sponza release asset** (checklist step
8): author → upload `tools/sponza/sponza-subset.zip` as a release
asset of the repo (the zip the fetch script already builds), then set
`ASSET_URL` + `ASSET_SHA256` in `tools/fetch_sponza.py` — the CI
cache key rotates automatically (it keys on the fetch tool), and the
publish guard's skip-with-warning branch in
`.github/workflows/ci.yml` becomes unreachable (drop its else). Until
then the demo's CI steps skip with a warning — never red. The real-GPU
sign-off (frame time, GPU memory, real-device callback latency, the
editor round trip) rides the checklist — records accumulate per host,
CI's lavapipe path cannot measure them.