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