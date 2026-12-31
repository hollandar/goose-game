// Sources, listener & 3D spatialization (M9-T3): the engine-owned spatial
// state + the deterministic spatialization math behind R-AUDIO-2/3/4 and
// ADR-15. This is the PURE core — a fixed-pool, allocation-free, headless-
// testable module that mirrors what a game's AudioSource/AudioListener
// components say and turns it into per-voice spatialization (distance
// attenuation, cone, Doppler, equal-power stereo pan / HRTF binaural). Like
// eng_mix, it is the body a device's audio worker drives; nothing here owns
// a device, a thread, or a phonon handle directly (the phonon HRTF path
// layers on eng_audio through eng_spatial_phonon, M9-T3 c3 — this module
// stays the pure, backend-free core either way).
//
// What it models:
//   * LISTENERS (R-AUDIO-3) — a small pool of listener transforms
//     (position + orientation basis + velocity) with an ACTIVE-listener
//     selection: the game points one listener at the active camera (or an
//     explicit transform) and every source is spatialized against it.
//   * SOURCES (R-AUDIO-2) — a fixed pool (ENG_SPATIAL_MAX_SOURCES = 32,
//     R-AUDIO-16's budget) of source transforms: position, velocity, cone
//     axis, gain/pitch, inner/outer cone + outer gain, min/max distance,
//     and a 3D/2D spatialization mode. A source is BOUND to a mixer voice
//     (eng_spatial_bind_voice) when its clip plays; for a bound voice the
//     source state is the control surface (the worker syncs the voice's gain
//     and Doppler-scaled pitch from it every pass), and the binding is
//     released when the voice finishes (one-shot cleanup) or is stopped.
//   * THE SPATIAL MATH (R-AUDIO-4, engine-owned, deterministic) —
//       - distance attenuation: OpenAL-style inverse-clamped
//         (d <= min -> 1, d >= max -> 0, else min/d);
//       - cone: smoothstep interpolation inner->outer angle to outer_gain
//         (omni when the cone angles are zero);
//       - Doppler: factor = (c - v_l.u) / (c - v_s.u) with u the
//         source->listener unit vector, c = 343 m/s, clamped [0.25, 4] —
//         applied to the voice pitch by the worker pass;
//       - pan: equal-power stereo from the listener-space horizontal angle
//         (behind-listener clamped to the nearest side);
//       - 2D mode: centered, no attenuation / Doppler / pan.
//     The math is pure f32 on the snapshot, so the fallback (engine-pan)
//     path is an EXACT golden (the M9-T2 FNV/exact-sample precedent) and the
//     phonon HRTF path is asserted on L/R energy ORDERING only (ADR-15 §3 —
//     phonon picks its SIMD per CPU; R-AUDIO-15 keeps audio off the
//     golden-hash path).
//
// Threading (R-AUDIO-13's "flat snapshots at thread boundaries"): the
// main/gameplay thread WRITES source + listener state (…_set); the audio
// worker READS it through a seqlock. Each slot carries a plain-field state
// block plus an _Atomic uint32_t version (odd = a write is in flight). The
// worker's eng_spatial_update() snapshots every live slot under version
// validation into a worker-local buffer; the render hook reads ONLY that
// snapshot, so a torn or mid-write read retries, never corrupts. Integer
// atomics only (no _Atomic float — the VS2022-proven shape the device rings
// use); the fields are plain f32/u32, and the version check makes any
// interleaved write harmless.
//
// Handles: opaque u64s, (type << 32) | (gen8 << 24) | (slot + 1), 0 invalid
// — the eng_mix voice-handle convention (nightly #16/#17). Source = tag 4,
// listener = tag 5 (mixers/voices = 1/2, streams/clips = 1/2, devices = 3),
// so a foreign handle can never resolve here. The 8-bit generation owns
// bits 24..31 and is bumped at every create, so a handle from a previous
// life of a recycled slot never resolves: every entry point (the handle
// resolvers, both destroys, the render hook) validates it. A stale handle
// would have to outlive 256 reuses of the SAME slot to alias — the same
// documented heuristic as eng_mix's voice handles. (The Goose-side registry
// owns entity/generation validation for the game-facing APIs, R-AUDIO-2;
// this is the C-side backstop for the worker paths that never cross it —
// the render hook receives raw spatial_ids from the mix.)
//
// Example — the headless shape (also how a game plays a spatial one-shot):
//   uint64_t lis = eng_spatial_listener_create();
//   EngSpatialListenerState l = {0};
//   l.pos[2] = 5.0f;  l.forward[2] = -1.0f;  l.up[1] = 1.0f;  // at origin, looking -z
//   eng_spatial_listener_set(lis, &l);
//   eng_spatial_set_active_listener(lis);
//   uint64_t src = eng_spatial_source_create();
//   EngSpatialSourceState s = {0};
//   s.pos[0] = -2.0f;  s.min_distance = 1.0f;  s.max_distance = 20.0f;
//   eng_spatial_source_set(src, &s);
//   // ... play the clip on a mixer (spec.spatial_id = src), then bind:
//   eng_spatial_bind_voice(src, mixer, voice);
//   // per frame, on the audio worker, before eng_mix_render:
//   eng_spatial_update(mixer);   // snapshot + Doppler -> voice pitch
//   // ... eng_mix_render calls the registered hook, which reads the
//   //     snapshot and spatializes each bound voice's dry block.
#ifndef ENG_SPATIAL_H
#define ENG_SPATIAL_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// --- Limits (fixed pools — the bounded-allocation contract) -------------------

#define ENG_SPATIAL_MAX_SOURCES   32  // R-AUDIO-16's concurrent-source budget
#define ENG_SPATIAL_MAX_LISTENERS 8   // listener pool (one is active)

// Speed of sound used by the Doppler model (m/s, dry air ~20 C). A constant
// so the goldens are exact and backend-independent.
#define ENG_SPATIAL_SPEED_OF_SOUND 343.0f

// --- Status -------------------------------------------------------------------

#define ENG_SPATIAL_OK          0
#define ENG_SPATIAL_ERR_BAD_ARG (-2)  // bad handle, null pointer, out-of-range value
#define ENG_SPATIAL_ERR_FULL    (-3)  // a bounded pool is exhausted (never grows)

// Detail message for the most recent failed call on this thread ("" if the
// last call succeeded). Thread-local, like eng_mix_last_error; never NULL.
const char* eng_spatial_last_error(void);

// --- Spatialization mode (R-AUDIO-2) -------------------------------------------

#define ENG_SPATIAL_MODE_3D 0  // full 3D: distance, cone, Doppler, pan/binaural
#define ENG_SPATIAL_MODE_2D 1  // centered: no attenuation, Doppler, or pan

// --- Output mode (R-AUDIO-3) ----------------------------------------------------
// How the spatializer renders a bound voice. BINAURAL wants phonon's HRTF
// and falls back to the engine's equal-power pan when the backend cannot
// provide it (R-AUDIO-4's graceful degradation); STEREO is always the engine
// pan. (Multichannel/ambisonic output is M9-T8's surface.)
#define ENG_SPATIAL_OUTPUT_BINAURAL 0
#define ENG_SPATIAL_OUTPUT_STEREO   1

// --- Listener state --------------------------------------------------------------

// One listener's transform. `forward`/`up` form the orientation basis (the
// caller passes them orthonormal — camera.goose derives them from yaw/pitch;
// `right` is derived as cross(forward, up), right-handed per ADR-15 §4).
// All meters / unit vectors / m/s. Zero-initialized = at the origin looking
// down -z with +y up (the camera's yaw-0 axes).
typedef struct eng_spatial_listener_state {
    float pos[3];      // world position
    float forward[3];  // unit vector the listener faces
    float up[3];       // unit vector up (orthogonal to forward)
    float vel[3];      // velocity (m/s), for listener Doppler
} EngSpatialListenerState;

// --- Source state -----------------------------------------------------------------

// One source's spatial state (the native mirror of the AudioSource
// component, R-AUDIO-2). Playback state (looping, pause) lives on the mixer
// voice, not here; `gain`/`pitch` are the voice's playback gain/base pitch
// the worker reads back for Doppler. Angles are radians.
typedef struct eng_spatial_source_state {
    float pos[3];           // world position
    float vel[3];           // velocity (m/s), for source Doppler
    float fwd[3];           // cone axis (orientation); zero-length = omni
    float gain;             // playback gain (the voice gain; <= 0 = silent)
    float pitch;            // base pitch (Doppler scales this; <= 0 = 1.0)
    float inner_angle;      // cone: <= this angle from fwd = full gain
    float outer_angle;      // cone: >= this angle = outer_gain
    float outer_gain;       // cone gain beyond outer_angle (0..1)
    float min_distance;     // <= this: full gain (no attenuation)
    float max_distance;     // >= this: silence
    uint8_t mode;           // ENG_SPATIAL_MODE_3D / _2D
    uint8_t enabled;        // 0 = silent (a disabled source contributes nothing)
} EngSpatialSourceState;

// --- Lifecycle ---------------------------------------------------------------------

// Create a listener, returning its u64 handle, or 0 on failure (pool full —
// see eng_spatial_last_error). A listener is only used once it is the active
// listener (eng_spatial_set_active_listener).
uint64_t eng_spatial_listener_create(void);

// Destroy a listener. If it was the active listener, the active selection
// clears (no listener -> sources render centered/silent). Idempotent for an
// already-dead handle; a stale handle from a previous life of a recycled
// slot is a silent no-op (it never kills the new occupant, and never
// clears its active selection).
void eng_spatial_listener_destroy(uint64_t listener);

// Set a listener's state (main thread). ENG_OK, or ENG_ERR_BAD_ARG for a
// dead handle / null state.
int32_t eng_spatial_listener_set(uint64_t listener,
                                 const EngSpatialListenerState* state);

// Read a listener's current state (main thread; the live value, not a
// snapshot). ENG_OK, or ENG_ERR_BAD_ARG.
int32_t eng_spatial_listener_get(uint64_t listener,
                                 EngSpatialListenerState* out);

// Point the active listener at `listener` (main thread). ENG_OK, or
// ENG_ERR_BAD_ARG for a dead handle. 0 clears the selection (pass the value
// returned by listener_create on failure — use eng_spatial_clear_active_
// listener to clear explicitly).
int32_t eng_spatial_set_active_listener(uint64_t listener);

// Clear the active-listener selection (sources then render centered and
// silent — there is no reference point). ENG_OK always.
void eng_spatial_clear_active_listener(void);

// The active listener handle (0 if none).
uint64_t eng_spatial_active_listener(void);

// --- Sources -------------------------------------------------------------------------

// Create a source, returning its u64 handle, or 0 on failure (pool full).
// A new source is enabled, 3D, at the origin, omni, with a 1..1 default
// distance range (full gain everywhere) — set the rest with …_source_set.
uint64_t eng_spatial_source_create(void);

// Destroy a source (frees the slot; any binding it held becomes dead data —
// the slot's next occupant starts unbound). Idempotent; a stale handle from
// a previous life of a recycled slot is a silent no-op (it never destroys
// the slot's new occupant).
void eng_spatial_source_destroy(uint64_t source);

// Set a source's state (main thread). ENG_OK, or ENG_ERR_BAD_ARG for a dead
// handle / null state. Values are sanitized: pitch <= 0 -> 1.0, gain < 0 ->
// 0, outer_angle < inner_angle -> swapped, max_distance <= min_distance ->
// max = min + epsilon (a zero-width range would be all-or-nothing).
int32_t eng_spatial_source_set(uint64_t source,
                               const EngSpatialSourceState* state);

// Read a source's current state (main thread). ENG_OK, or ENG_ERR_BAD_ARG.
int32_t eng_spatial_source_get(uint64_t source,
                               EngSpatialSourceState* out);

// --- Output mode -----------------------------------------------------------------------

// Set the spatializer output mode (global; main thread). BINAURAL wants
// phonon's HRTF and falls back to the engine pan when no backend is present
// (R-AUDIO-4); STEREO is always the engine pan. Default BINAURAL.
void eng_spatial_set_output_mode(int32_t mode);
int32_t eng_spatial_output_mode(void);

// --- Voice binding ---------------------------------------------------------------------

// Bind source `source` to mixer voice `voice` (playing on `mixer`). The
// worker pass then Doppler-shifts `voice` (pitch = source-state pitch x
// factor, gain = source-state gain — for a BOUND voice the source state is
// the control surface, so do not set the voice's gain/pitch directly) and
// the render hook spatializes it. The `spatial_id` carried in the play spec
// (and passed to the hook) is the SOURCE HANDLE — eng_mix carries it
// opaquely. ENG_OK, or ENG_ERR_BAD_ARG (stale/dead source / null voice).
// Re-binding a source replaces its previous binding.
int32_t eng_spatial_bind_voice(uint64_t source, uint64_t mixer,
                               uint64_t voice);

// Release a source's binding (e.g. the voice was stopped). Idempotent.
void eng_spatial_unbind_voice(uint64_t source);

// 1 if `source` currently has a binding, else 0.
int32_t eng_spatial_source_bound(uint64_t source);

// --- Per-frame worker pass (audio thread) ----------------------------------------------

// Snapshot every live source + the active listener under seqlock validation
// into the worker-local buffer, drop bindings whose voice has finished
// (one-shot cleanup), sync each bound voice's gain + pitch from the source
// state (pitch = state pitch x the Doppler factor — the source state is the
// control surface for bound voices), and precompute each source's render
// state (pan gains, distance x cone gain, listener-space direction) that the
// render hook reads. Call ONCE per render on the audio thread, BEFORE
// eng_mix_render. Never blocks, never allocates. Returns the number of
// bindings still active after the pass.
uint32_t eng_spatial_update(uint64_t mixer);

// --- The render hook (registered with eng_mix_set_spatializer) --------------------------

// The block-based spatialization hook. eng_mix calls it once per spatial
// voice per render block: `dry` is frame_count * dry_channels interleaved
// f32 (the voice's own channel count), and the hook writes frame_count *
// wet_ch interleaved floats into `wet` (capacity wet_capacity = frame_count
// * 2), returning wet_ch (2 = stereo, 1 = mono, 0 = silence; anything else
// is treated as silence). `spatial_id` is the source handle. The hook reads
// ONLY the worker-local snapshot (taken by eng_spatial_update), so it is
// safe on the audio thread. frame_count is <= the registered block size;
// the LAST block of a render whose frame_count is not a multiple of the
// block size is partial (a voice that ends mid-block also produces one) —
// an engine-pan hook handles any frame_count (this one does), an HRTF hook
// whose convolution requires exact blocks (phonon) zero-pads the partial
// tail up to a block, renders, and emits only the first frame_count frames
// (the convolution tail past the block boundary is dropped — the voice is
// ending, and the engine-pan path has no tail at all). Register with
// eng_mix_set_spatializer together with the block size (the phonon frame
// size when the HRTF path is active).
typedef uint32_t (*EngSpatialRenderFn)(void* user, uint64_t spatial_id,
                                       const float* dry, uint32_t dry_channels,
                                       uint32_t frame_count, float* wet,
                                       uint32_t wet_capacity);

// The module's hook (user data unused — the hook reads the worker-local
// snapshot). Register it with eng_mix_set_spatializer.
EngSpatialRenderFn eng_spatial_render_hook(void);

// --- The render view (the phonon HRTF hook's window on the snapshot) ----------------

// One source's render state as eng_spatial_update computed it this pass —
// the engine-pan hook reads it in-module; this is the read-only window the
// phonon HRTF hook (eng_spatial_phonon, M9-T3 c3) takes through. AUDIO
// THREAD ONLY, same thread as the render hook (g_render is worker-local;
// there is no lock and none is needed — the hook runs inside the very
// eng_mix_render call whose eng_spatial_update produced this state).
typedef struct eng_spatial_render_view {
    int32_t active;        // bound + voice live + enabled + gain > 0
    int32_t unbound;       // source exists but holds no binding (passthrough)
    float   gain;          // distance x cone (the voice carries gain/pitch)
    float   pan_l, pan_r;  // equal-power stereo gains (engine-pan path)
    float   direction[3];  // listener->source unit vector, listener space,
                           // phonon convention (d.right, d.up, -d.forward):
                           // z+ is behind the listener. Zero = coincident /
                           // 2D (no meaningful direction).
    uint64_t voice;        // the bound voice handle (0 = none) — the phonon
                           // hook resets its per-voice effect on a change.
} EngSpatialRenderView;

// Copy the render view of source `source` (the handle eng_mix carries as
// spatial_id). ENG_OK, or ENG_SPATIAL_ERR_BAD_ARG for a dead/foreign handle
// (a dead source's slot is cleared by update, so a live-but-inactive source
// reads active = 0 / unbound = 0 — the hook treats that as silence).
int32_t eng_spatial_render_view(uint64_t source, EngSpatialRenderView* out);

// --- Test / isolation --------------------------------------------------------------------

// Reset every pool, binding, the active listener, and the output mode to
// their fresh state. For tests and engine shutdown; a game never calls this
// mid-session.
void eng_spatial_reset(void);

#ifdef __cplusplus
}  // extern "C"
#endif

#endif  // ENG_SPATIAL_H
