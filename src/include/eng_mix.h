// Fixed-size real-time mixer (M9-T2): the engine-owned, backend-neutral
// mixing core behind R-AUDIO-1/10 and ADR-15. This is the PURE core — a
// synchronous, allocation-free, headless-testable module that renders N
// interleaved-f32 frames from a fixed pool of voices. The native audio
// device (eng_audio_device, M9-T2 c4) owns the miniaudio backend + the
// audio worker thread and drives this mixer from that worker; nothing here
// touches a device, a thread, or a Goose callback, so the whole mixing
// graph is verifiable headless (R-AUDIO-16) and unit-testable to the exact
// sample.
//
// What it models (R-AUDIO-10's mixer surface):
//   * master / bus / per-source gain — three gain stages, multiplied along
//     the path source -> bus -> master. Bus 0 is the master bus; buses
//     1..ENG_MIX_MAX_BUSES-1 are the sub-buses (these are also the "user
//     volume categories" R-AUDIO-10 names: a game maps Music/SFX/UI to
//     buses and persists each bus's level).
//   * mute / solo / pause — per-source mute + pause, per-bus mute + solo.
//     Solo is a bus property with the standard mixer meaning: if any
//     sub-bus is soloed, every non-soloed sub-bus is silenced. Mute keeps
//     playback running (the voice cursor advances) — it is silence, not a
//     freeze; pause freezes the cursor. Master mute silences the whole
//     mix (output and sends) but, like every mute, does not stop the
//     voices.
//   * effect sends — each source has a send level; the mixer accumulates
//     every audible source's pre-master contribution (source x bus gain)
//     scaled by its send level into an optional send buffer the caller
//     passes to eng_mix_render(). The effect itself (reverb/occlusion,
//     M9-T4) consumes that buffer later; the mixer only provides the
//     routing tap. Pass send_out = NULL to skip the send pass entirely
//     (zero cost).
//   * looping + loop points — a voice loops inside [loop_start, loop_end)
//     when its loop flag is set; otherwise it plays to the end of its
//     buffer and then reports an underrun (see below).
//   * pitch — a per-source playback rate applied by linear-interpolation
//     resampling of the source buffer (1.0 = normal, 2.0 = one octave up /
//     twice as fast).
//
// Sample format: INTERLEAVED 32-bit float in [-1, 1] — miniaudio's native
// ma_format_f32 layout. (ADR-15 §6's planar convention is scoped to the
// phonon spatialization shim, eng_audio.h, whose IPLAudioBuffer is
// deinterleaved; the device layer converts once at the boundary.) Sources
// may be mono or stereo (or any channel count up to ENG_MIX_MAX_CHANNELS);
// the mixer up-mixes mono to the output (centered) and down-mixes to mono
// (averaged) so a mono click can play over stereo music.
//
// Memory model: FIXED SIZE, ZERO ALLOCATION. Mixer contexts, voices, and
// buses live in static pools of compile-time bounds; a voice references a
// sample buffer the CALLER owns (the mixer never copies or frees audio
// data), so the render path allocates nothing and the pools cannot grow —
// overflowing the voice pool is a clean ENG_MIX_ERR_FULL, never a malloc.
// This is the "bounded allocation" the M9-T2 test criterion asks for, and
// it is what makes the module safe to call from a real-time audio callback.
//
// Handles: opaque u64s (0 invalid everywhere), the eng_jolt_*/eng_audio_*
// convention. A voice handle is valid until it is stopped, the mixer is
// shut down, or the (full) pool recycles it — a finished one-shot keeps its
// slot (queryable via eng_mix_source_active) until stopped, and the pool
// recycles finished slots lazily when a new play finds it full. A voice
// handle carries a 32-bit slot generation: a recycled slot issues a fresh
// one, so a stale handle is refused (BAD_ARG) instead of resolving to the
// new voice that now occupies the slot. A slot is retired when its
// generation is exhausted rather than reissuing an old handle.
//
// Threading: synchronous and single-caller, exactly like eng_audio.h — the
// engine's audio module owns the worker thread and the flat queues
// (R-AUDIO-13); this mixer is the pure body that worker calls. State
// get/set from another thread is the caller's to serialize (the device
// layer snapshots via flat queues); nothing here takes a lock.
//
// Example — the headless test shape (also how a game plays a clip):
//   uint64_t mix = eng_mix_init(48000, 2);            // stereo @ 48 kHz
//   eng_mix_source_spec s = {0};
//   s.samples = click_pcm; s.frames = 12000; s.channels = 1;
//   s.gain = 1.0f; s.pitch = 1.0f; s.bus = 1;         // bus 1 = "SFX"
//   uint64_t v = eng_mix_play(mix, &s);
//   float out[2 * 1024];
//   eng_mix_render(mix, out, 1024, NULL);             // 1024 stereo frames
//   eng_mix_set_bus_gain(mix, 1, 0.5f);               // duck the SFX bus
//   eng_mix_stop(mix, v);
//   eng_mix_shutdown(mix);
#ifndef ENG_MIX_H
#define ENG_MIX_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// --- Limits (fixed pools — the bounded-allocation contract) -------------------

#define ENG_MIX_MAX_MIXERS    4   // concurrent mixer contexts (tests + 1 device)
#define ENG_MIX_MAX_SOURCES   64  // concurrent voices across all mixers
#define ENG_MIX_MAX_BUSES     8   // bus 0 = master, 1..7 = sub-buses
#define ENG_MIX_MAX_CHANNELS  8   // max channels on a source or the output

// --- Status -------------------------------------------------------------------

#define ENG_MIX_OK          0
#define ENG_MIX_ERR_BAD_ARG (-2)  // bad handle, null pointer, or out-of-range value
#define ENG_MIX_ERR_FULL    (-3)  // voice pool exhausted (bounded: never grows)

// Detail message for the most recent failed call on this thread ("" if the
// last call succeeded). Thread-local, like eng_audio_last_error /
// eng_window's; never NULL.
const char* eng_mix_last_error(void);

// --- Source description (passed by value to eng_mix_play) ---------------------

// One voice's initial state. The mixer COPIES this into its slot and keeps
// only the `samples` POINTER — the caller must keep that buffer alive (and
// unchanged) for as long as the voice plays. A zero-initialized spec is
// silent and safe: gain 0 = silence, pitch <= 0 defaults to 1.0, loop_end 0
// defaults to `frames`. Set gain (e.g. 1.0f) and pitch (1.0f) explicitly for
// audible normal-rate playback.
typedef struct eng_mix_source_spec {
    const float* samples;    // interleaved f32 PCM in [-1,1]; caller-owned
    uint32_t     frames;     // frames in `samples` (samples has frames*channels floats)
    uint32_t     channels;   // 1 = mono, 2 = stereo, ... (<= ENG_MIX_MAX_CHANNELS)
    float        gain;       // per-source gain (0 = silent, < 0 clamped to 0)
    float        pitch;      // playback rate (<= 0 treated as 1.0)
    uint8_t      bus;        // destination bus (0 = master, 1..ENG_MIX_MAX_BUSES-1)
    uint8_t      loop;       // 1 = loop inside [loop_start, loop_end)
    uint32_t     loop_start; // loop start frame (0 when not looping)
    uint32_t     loop_end;   // loop end frame (0 = `frames` when not looping)
    float        send;       // effect-send level 0..1 (0 = no send)
    uint64_t     spatial_id; // opaque spatializer id (an eng_spatial source
                             // handle); 0 = a plain non-spatial voice. The
                             // mixer carries it opaquely and hands it to the
                             // registered spatial hook (eng_mix_set_spatializer);
                             // with no hook registered the voice renders dry.
} eng_mix_source_spec;

// --- Lifecycle ----------------------------------------------------------------

// Create a mixer context rendering `channels`-channel interleaved f32 at
// `sample_rate` Hz. Returns an opaque u64 handle, or 0 on failure (bad
// rate/channel count, or the mixer pool is full — see eng_mix_last_error).
// A zero rate defaults to 48000 and a zero channel count to 2 (the
// eng_audio_init convention), so eng_mix_init(0, 0) is a sane stereo 48 kHz
// mixer.
uint64_t eng_mix_init(int32_t sample_rate, int32_t channels);

// Tear down a mixer context and release every voice and bus in it. The
// handle is invalid afterwards. Idempotent for an already-dead handle.
void eng_mix_shutdown(uint64_t mixer);

// Output channel count of a live mixer (0 for a bad handle).
int32_t eng_mix_channels(uint64_t mixer);

// --- Rendering ----------------------------------------------------------------

// Render `frame_count` interleaved-f32 frames into `out` (which must hold
// frame_count * eng_mix_channels(mixer) floats) and return ENG_OK, or a
// negative status for a bad handle / null out. This is the synchronous,
// allocation-free core call: it advances every non-paused voice by one
// output frame's worth of source samples (x pitch), applies the
// source x bus x master gain chain with mute/solo gating, wraps looping
// voices at their loop points, flags voices that run past their buffer
// (underrun), and writes the result. `send_out`, when non-NULL, must hold
// frame_count * channels floats and receives the summed pre-master send
// signal (see the effect-sends note above); pass NULL to skip it.
//
// Exact sample counts: exactly frame_count * channels floats are written,
// and a voice that runs out mid-block contributes silence for the rest of
// the block (its underrun is counted once). The render path never blocks
// and never allocates (R-AUDIO-16's overrun policy: drop/tail-cut, never
// block) — a voice that cannot keep up is simply silent, never a stall.
int32_t eng_mix_render(uint64_t mixer, float* out, uint32_t frame_count,
                       float* send_out);

// --- Spatializer hook (M9-T3) --------------------------------------------------------
//
// A spatializer turns the voices a game tagged with `spatial_id` (see
// eng_mix_source_spec) into positioned audio. eng_spatial (M9-T3) provides
// the engine-owned one; the hook signature here is what the mixer calls, so
// any backend (the engine pan, a phonon HRTF, a game's own) can plug in.
//
// Hook contract — BLOCK-BASED, called once per spatial voice per render
// block (NOT per frame; phonon's binaural convolution hard-requires whole
// blocks — see ADR-15's M9-T3 addendum):
//   * `dry` is frame_count * dry_channels interleaved f32 (the voice's own
//     channel count); `wet` receives frame_count * wet_ch interleaved floats
//     (capacity wet_capacity = frame_count * 2). Return wet_ch: 2 = stereo,
//     1 = mono, 0 = silence (anything else is treated as silence).
//   * `frame_count` is <= the registered block size; the LAST block of a
//     render whose frame_count is not a multiple of the block size is
//     partial. An engine-pan hook handles any frame_count; an HRTF hook that
//     requires exact blocks must buffer the partial tail itself.
//   * The hook runs on the audio worker, inside eng_mix_render: never block,
//     never allocate, never call back into the mixer.
//
// Rendering with a hook registered is TWO-PHASE: non-spatial voices take the
// exact frame path above (bit-identical to no-hook renders), and spatial
// voices are staged into blocks and routed through the hook, their wet
// contribution added on top (master/bus gain applied per contribution; the
// send tap carries the wet signal). With NO hook registered, spatial voices
// render dry like any other voice — the explicit degradation R-AUDIO-4 names.

#define ENG_MIX_SPATIAL_MAX_BLOCK 2048  // staging bound (blocks never grow)

typedef uint32_t (*EngMixSpatialHook)(void* user, uint64_t spatial_id,
                                      const float* dry, uint32_t dry_channels,
                                      uint32_t frame_count, float* wet,
                                      uint32_t wet_capacity);

// Register (or, with hook = NULL, clear) the spatializer for `mixer`.
// block_size is the hook's block granularity: 1..ENG_MIX_SPATIAL_MAX_BLOCK
// (the phonon frame size when the HRTF path is active). ENG_OK, or
// ENG_ERR_BAD_ARG for a dead mixer / out-of-range block size with a hook.
int32_t eng_mix_set_spatializer(uint64_t mixer, EngMixSpatialHook hook,
                                void* user, uint32_t block_size);

// The registered hook (NULL if none); optionally reports its user data and
// block size. 0/NULL for a dead mixer.
EngMixSpatialHook eng_mix_get_spatializer(uint64_t mixer, void** user_out,
                                          uint32_t* block_size_out);

// --- Voices -------------------------------------------------------------------

// Start a voice from `spec` on `mixer`, returning its u64 handle, or 0 on
// failure (bad mixer/spec, or the voice pool is full — finished voices are
// recycled first, then ENG_MIX_ERR_FULL is reported if it is still full).
// The voice begins at frame 0 (or loop_start when looping) and plays until
// stopped, shut down, or (when not looping) its buffer ends.
uint64_t eng_mix_play(uint64_t mixer, const eng_mix_source_spec* spec);

// Stop a voice and free its slot. ENG_OK, or ENG_ERR_BAD_ARG for a dead
// handle. Idempotent.
int32_t eng_mix_stop(uint64_t mixer, uint64_t source);

// 1 if the voice is live (in its slot and not finished), 0 if it has ended
// or been stopped; ENG_ERR_BAD_ARG for a handle that was never valid. A
// voice that ran past its buffer (underrun) reports 0 here.
int32_t eng_mix_source_active(uint64_t mixer, uint64_t source);

// Voices currently playing on `mixer` (in-slot and not finished). 0 for a
// bad mixer.
uint32_t eng_mix_active_sources(uint64_t mixer);

// Cumulative underrun count for `mixer`: the number of times a non-looping
// voice ran past the end of its buffer during renders. 0 for a bad mixer.
// This is the M9-T2 "underrun reporting" signal — a game or the device can
// poll it (and reset it via eng_mix_reset_underruns) to notice voices that
// could not keep up.
uint32_t eng_mix_underruns(uint64_t mixer);

// Clear a mixer's underrun counter. ENG_OK, or ENG_ERR_BAD_ARG.
int32_t eng_mix_reset_underruns(uint64_t mixer);

// --- Per-source control (set/get; the get side is the config-persistence
// --- surface M9-T2 c5 writes through the engine config system) ---------------

int32_t eng_mix_set_source_gain(uint64_t mixer, uint64_t source, float gain);
int32_t eng_mix_get_source_gain(uint64_t mixer, uint64_t source, float* out);

int32_t eng_mix_set_source_pitch(uint64_t mixer, uint64_t source, float pitch);
int32_t eng_mix_get_source_pitch(uint64_t mixer, uint64_t source, float* out);

int32_t eng_mix_set_source_mute(uint64_t mixer, uint64_t source, int32_t muted);
int32_t eng_mix_get_source_mute(uint64_t mixer, uint64_t source, int32_t* out);

int32_t eng_mix_set_source_pause(uint64_t mixer, uint64_t source, int32_t paused);
int32_t eng_mix_get_source_pause(uint64_t mixer, uint64_t source, int32_t* out);

int32_t eng_mix_set_source_send(uint64_t mixer, uint64_t source, float send);
int32_t eng_mix_get_source_send(uint64_t mixer, uint64_t source, float* out);

int32_t eng_mix_set_source_bus(uint64_t mixer, uint64_t source, uint32_t bus);
int32_t eng_mix_get_source_bus(uint64_t mixer, uint64_t source, uint32_t* out);

int32_t eng_mix_set_source_loop(uint64_t mixer, uint64_t source, int32_t loop,
                                uint32_t loop_start, uint32_t loop_end);
int32_t eng_mix_get_source_loop(uint64_t mixer, uint64_t source,
                                int32_t* loop, uint32_t* loop_start,
                                uint32_t* loop_end);

// --- Bus / master control -----------------------------------------------------
// Bus 0 is the master (gain + mute; solo does not apply). Buses
// 1..ENG_MIX_MAX_BUSES-1 are sub-buses (gain + mute + solo). A bad bus
// index is ENG_ERR_BAD_ARG everywhere.

int32_t eng_mix_set_master_gain(uint64_t mixer, float gain);
int32_t eng_mix_get_master_gain(uint64_t mixer, float* out);
int32_t eng_mix_set_master_mute(uint64_t mixer, int32_t muted);
int32_t eng_mix_get_master_mute(uint64_t mixer, int32_t* out);

int32_t eng_mix_set_bus_gain(uint64_t mixer, uint32_t bus, float gain);
int32_t eng_mix_get_bus_gain(uint64_t mixer, uint32_t bus, float* out);
int32_t eng_mix_set_bus_mute(uint64_t mixer, uint32_t bus, int32_t muted);
int32_t eng_mix_get_bus_mute(uint64_t mixer, uint32_t bus, int32_t* out);
int32_t eng_mix_set_bus_solo(uint64_t mixer, uint32_t bus, int32_t solo);
int32_t eng_mix_get_bus_solo(uint64_t mixer, uint32_t bus, int32_t* out);

#ifdef __cplusplus
}  // extern "C"
#endif

#endif  // ENG_MIX_H