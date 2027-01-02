# `audio` — architecture

The audio subsystem: the playback device + mixer (miniaudio over an
internal stereo bus), the spatializer hook (HRTF voice rendering), the
propagation simulation (occlusion/attenuation/reflections), the reverb
+ ambisonic decode surface, and the probe bake pipeline.

**Design (authoritative):** [ADR-14 — spatial audio
backend](../decisions/ADR-14-spatial-audio-backend.md), [ADR-15 —
audio architecture](../decisions/ADR-15-audio-architecture.md). DESIGN.md
carries no dedicated audio section (M9 designed audio through the ADRs +
PLAN; the shim follows §6.2's C API conventions).
**API:** [docs/api/audio.md](../api/audio.md)

## Key points

- **Two layers, one module**: the device layer (command ring → worker
  thread → mixer → output; `DeviceEvent` polling) and the spatial layer
  (phonon 4.8.1 behind a flat C ABI — `src/include/eng_audio.h`). The
  device degrades to the silent null backend with no hardware
  (R-AUDIO-13); the spatial layer degrades to an explicit `NoBackend`
  refusal when phonon did not compile in (R-AUDIO-16, the fresh-clone
  shape). Both degradations run the same program — the demo and the
  trace test print identical stdout on both build shapes.
- **The one-context contract** (ADR-15): the phonon context is created
  exactly once — on the audio worker, by `device_spatial_attach` (the
  HRTF is the one expensive, non-thread-safe call) — and SHARED by the
  HRTF playback path and the scene/sim/bake/reverb surface. Games read
  the attached context with `spatial_context()` (0 = fallback shape)
  instead of initing a second one; they never shut the shared context
  down (it dies at process exit; `device_uninit` does not touch it).
- **Threading** (ADR-15 §5): the worker renders the bound spatial
  voices (HRTF + Doppler + occlusion-scaled gain); the propagation sim
  (`sim_run_direct`/`sim_run_reflections`) runs on the GAME thread —
  phonon's rule with occlusion enabled; bakes, reverb renders and
  ambisonic decodes are game-thread calls too (there is no sample-push
  API into the device).
- **The bake pipeline** (R-AUDIO-7): probe grid over the scene →
  synchronous reflection bake → the versioned container with the
  scene/material/settings hash triple → `bake_load` (relocation-safe) →
  `sim_add_baked`. The attach combines the baked field with dynamic
  raytracing; the direct path stays pure raycasting, so its goldens are
  exact with a bake attached (ADR-15 §13).
- **Ambisonics** (R-AUDIO-8, ADR-15 §13): N3D is the engine's native
  format, SN3D the interchange scheme (the round-trip agrees at order
  1); order-1 beds decode to stereo through `reverb_decode_ex` against
  the listener's basis, so a world-fixed field rotates with the
  listener. The binaural decode's ceiling is order 3 (16 planes).
- **Lifetimes**: clips are engine-owned buffers — they must outlive
  every voice playing them (the contract is documented, not enforced);
  `device_uninit` joins the worker (no callback runs after it returns);
  spatial sources die with `source_release` or the device.

## Portability & deployment (M9-T8)

The spatial backend is an **opt-in fetch** (R-NF-6): `tools/fetch_audio.py`
extracts the pinned Steam Audio 4.8.1 prebuilt (sha256-verified, never
built from source) into the gitignored `tools/steamaudio/`. Without the
fetch the shim compiles its explicit fallback and every program builds and
runs anyway. The authoritative backend record — version, license, platform
matrix, known correctness caveats with workarounds, upstream-health
re-evaluation triggers — is **ADR-14** (R-AUDIO-14); the runtime fallback
matrix is **ADR-15 §7**. The per-platform story:

| Platform | Default shape | Phonon shape |
|---|---|---|
| Linux x86-64 (primary, R-NF-5) | fallback — the fresh-clone CI job builds this | `python3 tools/fetch_audio.py` + rebuild; the Linux CI job fetches (the phonon shape is the CI default). Deployment: libphonon.so is found via the `-Wl,-rpath` that rides `engine_native`'s link libraries — the one mechanism that reaches both the CMake-built tests and the Goose sidecar's response-file link |
| Windows x64 (best effort) | fallback — the windows CI job builds this (no fetch) | same fetch; `phonon.lib` links, but MSVC has no rpath: `phonon.dll` must be beside each executable. CMake-built tests get it automatically (POST_BUILD copy, CMakeLists.txt); Goose-built programs need `tools/steamaudio/lib/windows-x64` on PATH (or the DLLs beside the sidecar) — `fetch_audio.py` prints the hint on extraction |
| macOS (best effort, no CI job) | fallback | same fetch (`lib/osx`: `libphonon.dylib` + `phonon.bundle` — the built-in HRTF dataset lives in the bundle, so the pair must stay together); the rpath branch covers APPLE. Apple Silicon carries the #581 HRTF phase caveat + nearest-neighbour workaround (ADR-14); `tools/macos_signoff.sh` is the manual gate (M7-T6's script, render-focused) |

**Unsupported / degraded:** Linux ARM64 and Windows ARM have no pinned
upstream build — `fetch_audio.py` fails by name (moot for R-NF-5, whose
matrix is x86-64 Linux primary + Windows/macOS best effort). In the
fallback shape every phonon-surface create returns `NoBackend`
(the `#else` block of `eng_audio.c`), the device registers the engine-pan
hook instead of the HRTF one (R-AUDIO-4's degradation), and the device is
the silent null backend when no hardware exists (R-AUDIO-13 — this host
and CI both run it). **Both shapes run the same program with identical
stdout** (the demo and the trace test pin it); the bench harness runs on
both too (the phonon parts report skipped on the fallback shape —
`docs/perf/m9-t8.md`).