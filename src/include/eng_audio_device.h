// Native audio device (M9-T2 c4): the engine-owned miniaudio playback
// device and the single audio-worker boundary (R-AUDIO-13, ADR-15 §5).
//
// What lives here (and what deliberately does not):
//   * The DEVICE — a miniaudio playback device (stereo f32) created over
//     the vendored miniaudio (c1). The device's data callback runs on
//     miniaudio's audio thread and is the SINGLE caller of the internal
//     eng_mix mixer: it drains the command ring, renders N frames into the
//     device buffer, and reports underruns/notifications as flat events.
//     Nothing else ever touches the mixer's render path.
//   * The MIXER it owns — created with the device's rate (stereo), exposed
//     read-only via eng_audio_device_mixer(). All mixer WRITES from outside
//     the audio thread go through the command ring (eng_mix is synchronous
//     and single-caller — eng_mix.h's threading note is the contract this
//     module implements).
//   * The FLAT QUEUES (R-AUDIO-13's "bounded queues and flat snapshots at
//     thread boundaries"): a bounded command ring (gameplay/main thread ->
//     audio thread) and a bounded event ring (audio thread -> main). Both
//     carry POD structs — no pointers into Goose state, no callbacks into
//     Goose on the audio thread, ever (ADR-15 §5). Progress and errors are
//     DATA the main thread polls, not signals.
//   * SPATIALIZATION (M9-T3 c2): eng_audio_device_attach_spatial() posts the
//     command that registers eng_spatial's engine-pan hook on the internal
//     mixer (block = the device's frame size) and turns on the worker's
//     spatial pass — eng_spatial_update runs on the audio thread before each
//     render (the seqlock snapshot of the main-thread-written spatial state,
//     the gain/pitch control-surface sync, the voice-end release). A PLAY
//     whose spec carries a spatial_id binds its voice to that source on the
//     audio thread. Without the attach, spatial voices render dry (R-AUDIO-4's
//     explicit degradation); the phonon HRTF hook (c3) replaces the engine-pan
//     hook at this same seam.
//   * The DEGRADATION (R-AUDIO-13): eng_audio_device_init() tries the
//     platform backends in miniaudio's priority order; when no playback
//     device exists (headless CI, a machine with no sound card, an invalid
//     device), miniaudio falls through to its NULL backend — a silent
//     device on a real-time timer thread. The engine keeps running (the
//     mixer still advances, streams still report progress, underruns still
//     count) with an explicit fallback reason (eng_audio_device_
//     fallback_reason()) and a logged error on stderr. eng_audio_device_
//     init_null() forces that silent backend directly — the headless
//     testability hook R-AUDIO-16 names ("testable headless via a null
//     playback device").
//
// Overrun policy (R-AUDIO-16: "drop or tail-cut, never block"):
//   * Command ring full at post time  -> ENG_AUDIO_DEVICE_ERR_FULL (the
//     caller retries or drops — the choice is the caller's, the queue
//     never blocks and never grows).
//   * Event ring full at push time    -> the NEWEST event is dropped and
//     eng_audio_device_events_dropped() counts it (a poller that falls
//     behind misses events; the audio thread never waits).
//   * A voice that cannot keep up is tail-cut to silence by the mixer
//     (eng_mix's underrun) and reported here as an event.
//
// Notifications: miniaudio fires its device-notification callback on a
// backend thread (device started/stopped/rerouted/interrupted), which is
// NOT necessarily the data-callback thread — so the callback only LATCHES
// the code (last-write-wins, atomic) and the data callback delivers it as
// an event on the ring's single producer thread. Notifications that arrive
// while the device is stopped are latched and delivered on the next start
// (or dropped at uninit). Best-effort diagnostics, not a reliability
// channel.
//
// Handles: opaque u64s, (3 << 32) | (slot + 1), 0 invalid — the eng_mix/
// eng_stream convention (the distinct type tag keeps a device handle from
// ever resolving as a mixer, source, stream, or clip). Fixed pool of
// ENG_AUDIO_DEVICE_MAX devices; one per process is the normal case.
//
// Threading summary:
//   * eng_audio_device_post_command: call from ONE designated thread
//     (the engine's main/gameplay thread) — single producer.
//   * eng_audio_device_poll_event: call from the main thread — single
//     consumer.
//   * Everything else is a query; the counters are atomic, the rest is
//     main-thread state. eng_audio_device_mixer() is for READ-ONLY
//     inspection (config persistence reads, tests): its values may race a
//     command mid-apply, but a single-word read of data no command is
//     writing anymore converges. Writes go through commands.
//
// Example — the headless shape (also how a game runs):
//   uint64_t dev = eng_audio_device_init(0, 0);        // 48 kHz / 1024
//   eng_audio_device_start(dev);
//   EngAudioDeviceCommand c = {0};
//   c.type = ENG_AUDIO_CMD_PLAY; c.request_id = 7;
//   c.spec.samples = click_pcm; c.spec.frames = 12000;
//   c.spec.channels = 1; c.spec.gain = 1.0f; c.spec.pitch = 1.0f;
//   eng_audio_device_post_command(dev, &c);
//   EngAudioDeviceEvent e;
//   while (eng_audio_device_poll_event(dev, &e)) { ... }  // VOICE_PLAYED,
//                                                          // UNDERRUN, ...
//   eng_audio_device_stop(dev);
//   eng_audio_device_uninit(dev);
#ifndef ENG_AUDIO_DEVICE_H
#define ENG_AUDIO_DEVICE_H

#include <stdint.h>

#include "eng_mix.h"
#include "eng_types.h"

#ifdef __cplusplus
extern "C" {
#endif

// --- Limits --------------------------------------------------------------------

#define ENG_AUDIO_DEVICE_MAX     4   // concurrent device handles
#define ENG_AUDIO_DEVICE_CMD_CAP 64  // command ring capacity (power of two)
#define ENG_AUDIO_DEVICE_EVT_CAP 64  // event ring capacity (power of two)
#define ENG_AUDIO_DEVICE_PCM_LANES 2       // independent PCM queues, summed
#define ENG_AUDIO_DEVICE_PCM_CAP   131072  // frames per lane (power of two,
                                           // ~2.7 s at 48 kHz)

// --- Backend / state / status ---------------------------------------------------

// Which backend the device got (eng_audio_device_backend()).
#define ENG_AUDIO_DEVICE_BACKEND_REAL 1  // a real platform output device
#define ENG_AUDIO_DEVICE_BACKEND_NULL 0  // the silent null backend (degraded)

// Device state (eng_audio_device_state()).
#define ENG_AUDIO_DEVICE_STATE_STOPPED 0  // initialized, not delivering
#define ENG_AUDIO_DEVICE_STATE_RUNNING 1  // the data callback is firing

// Statuses (eng_audio_device_last_error() says why). Handle-returning calls
// ALSO return 0 on failure.
#define ENG_AUDIO_DEVICE_OK           0
#define ENG_AUDIO_DEVICE_ERR_BAD_ARG (-2)  // bad handle, null pointer, bad param
#define ENG_AUDIO_DEVICE_ERR_FULL    (-3)  // a bounded ring/pool is exhausted
#define ENG_AUDIO_DEVICE_ERR_INIT    (-4)  // device/mixer init or start failed

// Detail message for the most recent failed call on THIS thread ("" if the
// last call succeeded). Thread-local, like eng_mix_last_error /
// eng_stream_last_error; never NULL.
const char* eng_audio_device_last_error(void);

// --- Commands (main thread -> audio thread) --------------------------------------

// Command types (eng_audio_device_post_command). All fields of the command
// struct are flat POD; PLAY's spec is copied BY VALUE into the ring (the
// samples pointer inside it follows eng_mix's contract: the buffer must
// outlive the voice — engine-owned clip PCM or a caller-owned buffer).
#define ENG_AUDIO_CMD_SET_MASTER_GAIN 1  // gain
#define ENG_AUDIO_CMD_SET_MASTER_MUTE 2  // flag (0/1)
#define ENG_AUDIO_CMD_SET_BUS_GAIN    3  // bus, gain
#define ENG_AUDIO_CMD_SET_BUS_MUTE    4  // bus, flag
#define ENG_AUDIO_CMD_SET_BUS_SOLO    5  // bus, flag
#define ENG_AUDIO_CMD_PLAY            6  // spec (by value), request_id echoed
#define ENG_AUDIO_CMD_STOP            7  // source (voice handle)
#define ENG_AUDIO_CMD_ATTACH_SPATIAL  8  // register eng_spatial's hook on the
                                         // internal mixer (block = frame size)
                                         // + enable the worker's spatial pass
                                         // (eng_audio_device_attach_spatial)

typedef struct eng_audio_device_command {
    uint32_t type;            // ENG_AUDIO_CMD_*
    uint32_t bus;             // bus index (bus commands; 0 = master for gains)
    uint64_t source;          // voice handle (ENG_AUDIO_CMD_STOP)
    float    gain;            // gain value (gain commands)
    int32_t  flag;            // 0/1 (mute/solo commands)
    uint64_t request_id;      // PLAY: caller tag, echoed in the VOICE_PLAYED
                              // event so the main thread learns the voice
                              // handle without sharing memory
    eng_mix_source_spec spec; // PLAY: the voice spec (copied by value)
} EngAudioDeviceCommand;

// --- Events (audio thread -> main thread) ----------------------------------------

// Event types (eng_audio_device_poll_event).
#define ENG_AUDIO_DEVICE_EVENT_UNDERRUN     1  // a voice ran past its buffer;
                                               // value = the mixer's cumulative
                                               // underrun count at detection
#define ENG_AUDIO_DEVICE_EVENT_VOICE_PLAYED 2  // a PLAY command applied;
                                               // a = request_id, b = voice handle
#define ENG_AUDIO_DEVICE_EVENT_NOTIFICATION 3  // a miniaudio device
                                               // notification; value = one of
                                               // the ENG_AUDIO_DEVICE_
                                               // NOTIFICATION_* codes below

// Notification codes (the miniaudio types, re-numbered so the header stays
// miniaudio-free).
#define ENG_AUDIO_DEVICE_NOTIFICATION_STARTED            1
#define ENG_AUDIO_DEVICE_NOTIFICATION_STOPPED            2
#define ENG_AUDIO_DEVICE_NOTIFICATION_REROUTED           3
#define ENG_AUDIO_DEVICE_NOTIFICATION_INTERRUPTION_BEGAN 4
#define ENG_AUDIO_DEVICE_NOTIFICATION_INTERRUPTION_ENDED 5
#define ENG_AUDIO_DEVICE_NOTIFICATION_UNLOCKED           6

typedef struct eng_audio_device_event {
    uint32_t type;   // ENG_AUDIO_DEVICE_EVENT_*
    uint32_t value;  // per-type (see above)
    uint64_t a;      // per-type
    uint64_t b;      // per-type
} EngAudioDeviceEvent;

// --- Lifecycle --------------------------------------------------------------------

// Create the device: an internal stereo f32 mixer at `sample_rate` Hz (0 =
// 48000) with `frame_size`-frame periods (0 = 1024), and a miniaudio
// playback device over it. Negative rate/frame_size is BAD_ARG. Returns a
// device handle, or 0 on failure (pool full, mixer init failed, or the
// backend could not init at all — eng_audio_device_last_error). When no
// playback hardware exists, the device comes up on the silent null backend
// (see the header comment): the handle is still valid, backend() says
// NULL, fallback_reason() says why, and the error is logged to stderr.
uint64_t eng_audio_device_init(int32_t sample_rate, int32_t frame_size);

// Same, but FORCING the silent null backend (miniaudio's ma_backend_null,
// which always works): the headless test/CI hook R-AUDIO-16 names. The
// fallback reason is always set and logged.
uint64_t eng_audio_device_init_null(int32_t sample_rate, int32_t frame_size);

// Tear down: stop if running, uninit the miniaudio device (joins its
// thread), shut the internal mixer down, free the slot. Commands still
// queued are DISCARDED (never applied — the mixer is going away). Safe on
// 0 / an already-dead handle.
void eng_audio_device_uninit(uint64_t dev);

// Start/stop delivery. Idempotent (start while running / stop while
// stopped is OK). The data callback fires only while RUNNING.
int32_t eng_audio_device_start(uint64_t dev);
int32_t eng_audio_device_stop(uint64_t dev);

// --- Queries ------------------------------------------------------------------------

// ENG_AUDIO_DEVICE_BACKEND_REAL / _NULL (0 for a dead handle).
int32_t eng_audio_device_backend(uint64_t dev);

// ENG_AUDIO_DEVICE_STATE_RUNNING / _STOPPED (0 for a dead handle).
int32_t eng_audio_device_state(uint64_t dev);

// The device's internal mixer handle (0 for a dead handle). READ-ONLY from
// outside the audio thread (the header's threading note): writes go through
// eng_audio_device_post_command.
uint64_t eng_audio_device_mixer(uint64_t dev);

// Device geometry (0 for a dead handle).
int32_t eng_audio_device_sample_rate(uint64_t dev);
int32_t eng_audio_device_channels(uint64_t dev);    // always 2 (stereo f32)
int32_t eng_audio_device_frame_size(uint64_t dev);  // period size in frames

// Total frames the data callback has delivered since init (atomic; 0 for a
// dead handle). Monotonic while the device lives — the liveness signal for
// tests and diagnostics.
uint64_t eng_audio_device_frames_rendered(uint64_t dev);

// Commands applied by the audio thread since init (atomic).
uint64_t eng_audio_device_commands_applied(uint64_t dev);

// Events dropped because the event ring was full (atomic — the R-AUDIO-16
// drop policy made visible).
uint64_t eng_audio_device_events_dropped(uint64_t dev);

// The degradation reason when backend() == NULL ("" otherwise): a static
// string owned by the device, valid until uninit. This is the "explicit
// error" R-AUDIO-13 requires of a device-init failure.
const char* eng_audio_device_fallback_reason(uint64_t dev);

// --- Spatialization (M9-T3 c2) ----------------------------------------------------------

// Attach eng_spatial to this device: posts ENG_AUDIO_CMD_ATTACH_SPATIAL, which
// the audio thread applies on its next data callback — eng_spatial's
// engine-pan hook registers on the internal mixer (block size = the device's
// frame size; the device frame size is the hook's block size, so the device
// path always feeds full blocks) and the worker's spatial pass turns on:
// eng_spatial_update runs before each render (snapshot + control-surface
// sync + voice-end release), and PLAY commands whose spec carries a
// spatial_id bind their voice to that source. Idempotent; applies even while
// the device is stopped (the command waits in the ring for the first
// callback). ERR_BAD_ARG for a dead handle, or when the device's frame size
// exceeds the hook's block limit (ENG_MIX_SPATIAL_MAX_BLOCK — init accepts
// any positive frame size; the attach is where the hook's ceiling applies).
//
// The attach is the device-level switch for spatialization (R-AUDIO-4): a
// device that never attached renders spatial voices DRY (centered, like any
// voice) — the explicit degradation. The phonon HRTF path (c3) replaces the
// hook at this same seam; everything above it (the command, the worker pass,
// the bindings) is unchanged.
int32_t eng_audio_device_attach_spatial(uint64_t dev);

// 1 once the audio thread has APPLIED the attach (0 before, or for a dead
// handle). Atomic — safe to poll from the main thread; reflects the applied
// state, not the post (a posted-but-unapplied attach reads 0 until the next
// data callback).
int32_t eng_audio_device_spatial_attached(uint64_t dev);

// --- Playback convenience (M9-T3 c4) ---------------------------------------------

// Post a PLAY for a PRELOADED clip (eng_clip_load): the clip's samples /
// frames / channels are resolved HERE (main thread — the clip table is
// main-thread state; the worker never touches eng_stream) and the spec is
// copied by value into the command ring, so the samples pointer never
// crosses into Goose. The worker plays from the engine-owned clip PCM —
// eng_mix's contract applies: keep the clip until all queued plays have
// been applied and their voices have ended or had STOP applied, or until
// every device referencing it is uninitialized. A stopped device retains
// queued plays and voices for restart; a VOICE_PLAYED event or a posted
// STOP alone does not make freeing the clip safe. See eng_clip_free.
// loop != 0 loops the whole clip; spatial_id is an eng_spatial source
// handle (0 = a plain non-spatial voice — the worker binds it on the audio
// thread when the spatial pass is attached, M9-T3 c2). request_id is the
// caller's tag, echoed in the VOICE_PLAYED event (a = request_id,
// b = voice handle). gain/pitch pass through to the mixer's sanitization
// (gain < 0 -> 0, pitch <= 0 -> 1.0). ENG_AUDIO_DEVICE_OK, ERR_BAD_ARG
// (dead device, or a dead/empty clip handle), or ERR_FULL (the ring is
// full — the caller retries or drops; this never blocks).
int32_t eng_audio_device_play_clip(uint64_t dev, uint64_t request_id,
                                   uint64_t clip, float gain, float pitch,
                                   int32_t loop, uint64_t spatial_id);

// Post a STOP for a voice handle (the VOICE_PLAYED event's `b`), stopping
// that voice on the audio thread — its spatial binding releases with it
// (the worker's one-shot cleanup). Same statuses as
// eng_audio_device_post_command. Named stop_voice to keep it apart from
// eng_audio_device_stop(), which stops the whole device's DELIVERY.
int32_t eng_audio_device_stop_voice(uint64_t dev, uint64_t voice);

// --- PCM push (game-synthesized audio) -----------------------------------------------

// Queue a block of stereo audio for playback — the path for PCM the game
// produces itself (a decoded Ambisonic bed, a reverb tail). `stereo` is
// PLANAR, len/2 L samples then len/2 R samples (reverb_decode_ex's output
// layout), at the device's sample rate, and is COPIED before returning.
// Each lane plays its blocks back to back; lanes sum with each other and
// with the mixer output. Master gain/mute apply; buses and spatialization
// do not. An empty lane is silence. All-or-nothing: ENG_AUDIO_DEVICE_OK,
// ERR_BAD_ARG (dead handle / bad lane / empty or odd len), ERR_FULL (no
// room for the whole block; never blocks), or ERR_INIT (out of memory).
// Single-producer per lane.
int32_t eng_audio_device_push_pcm(uint64_t dev, uint32_t lane,
                                  EngF32Slice stereo);

// Frames queued on `lane` and not yet played (0 for a dead handle / bad
// lane) — poll it to pace a continuous source against the device clock.
int32_t eng_audio_device_pcm_queued(uint64_t dev, uint32_t lane);

// --- Mixer control (M9-T6) -----------------------------------------------------------

// Master/bus level writes ride the command ring (the header's threading
// note — the mixer is read-only from outside the audio thread): these
// build and post the ENG_AUDIO_CMD_SET_MASTER_*/SET_BUS_* commands, which
// the audio thread applies on the next data callback. Post while stopped
// and they wait in the ring for the first callback. Gain/mute/solo
// semantics are eng_mix's (eng_mix.h's bus / master control section); the
// eng_mix results are swallowed on the audio thread, so validate before
// posting. Bus index: 0 is the master (the master functions' job) —
// sub-buses are 1..ENG_MIX_MAX_BUSES-1, and a bad index is ERR_BAD_ARG at
// post time (post_command validates; the ring never swallows).
// ENG_AUDIO_DEVICE_OK, ERR_BAD_ARG (dead handle / bad bus), or ERR_FULL
// (the ring is full — retry or drop; this never blocks).
int32_t eng_audio_device_set_master_gain(uint64_t dev, float gain);
int32_t eng_audio_device_set_master_mute(uint64_t dev, int32_t muted);
int32_t eng_audio_device_set_bus_gain(uint64_t dev, uint32_t bus, float gain);
int32_t eng_audio_device_set_bus_mute(uint64_t dev, uint32_t bus,
                                      int32_t muted);
int32_t eng_audio_device_set_bus_solo(uint64_t dev, uint32_t bus,
                                      int32_t solo);

// --- Flat queues ---------------------------------------------------------------------

// Post one command for the audio thread to apply on its next data callback
// (bounded latency: one period). ENG_AUDIO_DEVICE_OK, ERR_BAD_ARG (dead
// handle / null cmd / unknown type), or ERR_FULL (the ring is full — the
// caller retries or drops; this never blocks). Single-producer: one
// designated thread posts (the header's threading note).
int32_t eng_audio_device_post_command(uint64_t dev,
                                      const EngAudioDeviceCommand* cmd);

// Poll one event (main thread). Returns 1 and fills `out` when an event is
// available, 0 when the ring is empty, ENG_AUDIO_DEVICE_ERR_BAD_ARG for a
// dead handle / null out. Dropped events (ring was full at push time) are
// gone — events_dropped() counts them.
int32_t eng_audio_device_poll_event(uint64_t dev, EngAudioDeviceEvent* out);

#ifdef __cplusplus
}  // extern "C"
#endif

#endif  // ENG_AUDIO_DEVICE_H
