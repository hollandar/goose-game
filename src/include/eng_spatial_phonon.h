// Phonon HRTF spatializer hook (M9-T3 c3) — the binaural render path that
// layers on eng_audio (the phonon shim) and eng_spatial (the pure spatial
// core), registered in place of the engine-pan hook when the backend is
// real. This is the only place in the spatial stack that may touch a phonon
// handle: eng_spatial stays backend-free (its contract), and the device's
// ATTACH_SPATIAL seam picks the hook at attach time:
//
//   eng_audio_backend() == ENG_AUDIO_BACKEND_PHONON
//     -> eng_spatial_phonon_attach(rate, frame_size) (audio worker, once):
//        creates the phonon context + the SHARED HRTF, then the phonon
//        render hook registers on the mixer. Every bound voice is
//        spatialized through its own binaural effect (created lazily, ~11
//        us each against the shared HRTF) — phonon's overlap-add
//        convolution hard-requires numSamples == frameSize, so the hook
//        zero-pads partial tails up to a block (eng_spatial.h's hook
//        contract) and emits only the real frames.
//   otherwise
//     -> the engine-pan hook (eng_spatial_render_hook): R-AUDIO-4's
//        graceful degradation, the exact-golden path.
//
// Output mode: BINAURAL renders through the HRTF; STEREO delegates to the
// engine-pan hook (equal-power pan — eng_spatial_output_mode is the knob).
//
// Threading: attach runs on the audio worker (the device's command path —
// iplHRTFCreate is expensive and NOT thread-safe, ADR-15 §5); the hook runs
// on the same worker inside eng_mix_render and reads only worker-local
// state (eng_spatial's render view + this module's per-slot effects).
// detach is for engine shutdown / test teardown after the worker has joined
// (main thread). One instance per process (the audio worker is a singleton,
// ADR-15); a second attach with a different rate/frame size fails.
//
// What it is NOT: it does not own the source/listener state (eng_spatial
// does), does not mix (eng_mix does — the hook's wet is added on top of the
// phase-1 output), and does not decide the fallback (the device seam does).
#ifndef ENG_SPATIAL_PHONON_H
#define ENG_SPATIAL_PHONON_H

#include <stdint.h>

#include "eng_spatial.h"  // EngSpatialRenderFn (the hook signature)

#ifdef __cplusplus
extern "C" {
#endif

// --- Status -------------------------------------------------------------------

#define ENG_SPATIAL_PHONON_OK         0   // attached (or already attached)
#define ENG_SPATIAL_PHONON_NO_BACKEND (-2) // no phonon backend: caller must
                                           // fall back to the engine-pan hook
                                           // (R-AUDIO-4)
#define ENG_SPATIAL_PHONON_ERR        (-3) // attach failed (pool/context/HRTF
                                           // creation) or a mismatched
                                           // re-attach

// Detail message for the most recent failed call on this thread ("" if the
// last call succeeded). Thread-local; never NULL.
const char* eng_spatial_phonon_last_error(void);

// --- Lifecycle --------------------------------------------------------------------

// Attach the phonon spatializer (audio worker, once per process). Creates
// the phonon context (eng_audio_init) + the shared HRTF (eng_audio_hrtf_
// create — ~6-20 ms, the one expensive call; ADR-15 §5 puts it here, on the
// worker). sample_rate/frame_size must match the device's (frame_size is
// the HRTF block size == the hook's registered block; the device validates
// the ceiling at attach-post time). Idempotent for the same rate/frame;
// ENG_SPATIAL_PHONON_NO_BACKEND when eng_audio_backend() is not PHONON
// (the caller then registers the engine-pan hook — R-AUDIO-4);
// ENG_SPATIAL_PHONON_ERR on a creation failure or a mismatched re-attach.
int32_t eng_spatial_phonon_attach(int32_t sample_rate, int32_t frame_size);

// Detach: destroy every per-voice binaural effect, the shared HRTF, and the
// phonon context (refcount order: effects before the HRTF). Idempotent;
// engine shutdown / test teardown AFTER the audio worker has joined (the
// per-slot state is worker-owned). Main thread.
void eng_spatial_phonon_detach(void);

// 1 if attached (the phonon spatializer is live), else 0.
int32_t eng_spatial_phonon_attached(void);

// The eng_audio context handle the attach created (0 = never attached /
// detached / no phonon backend). This publishes the context so a game can
// SHARE it with the propagation surface (scene / sim / bake / reverb)
// instead of calling eng_audio_init a second time — phonon keeps
// process-global state that leaks with two concurrent contexts (72 B under
// LSan; ADR-15's one-context contract), and the device's attach owns the
// only one a spatially-attached device may have. Thread boundary: the
// worker writes (attach/detach); any thread may read (atomic, acquire).
// Objects built on the handle outlive the reader only while the attach
// does — detach (or device teardown) ends them; there is no sim_destroy
// (sim dies with the context), so a sharing game simply stops using the
// handle and lets process exit reclaim it.
uint64_t eng_spatial_phonon_ctx(void);

// --- The render hook ------------------------------------------------------------------

// The phonon HRTF hook — register with eng_mix_set_spatializer (block size =
// the attach's frame_size). Same EngSpatialRenderFn signature as the
// engine-pan hook (assignment-compatible, eng_spatial.h pins it). Per bound
// voice it: resets its per-slot binaural effect when the view's voice
// changes (a new voice on the same source), lazily creates the effect on
// first use, downmixes the dry block to mono, renders through the HRTF
// (zero-padding partial tails per the eng_spatial.h contract), scales by
// the render-view gain (distance x cone — eng_mix applies the voice gain on
// top), and returns stereo. Unbound sources pass through centered
// (equal-power); inactive/silent sources return 0. Output mode STEREO
// delegates to eng_spatial_render_hook. Returns 0 if not attached (the
// caller must not have registered it — defense in depth).
EngSpatialRenderFn eng_spatial_phonon_render_hook(void);

#ifdef __cplusplus
}  // extern "C"
#endif

#endif  // ENG_SPATIAL_PHONON_H
