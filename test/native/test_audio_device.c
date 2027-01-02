// Native audio device gate (M9-T2 c4): the device shim's contract, to the
// letter of the M9-T2 test criterion — "an invalid device falls back to a
// silent/null backend with an explicit logged error" — plus the flat-queue
// thread boundary (R-AUDIO-13): bounded command/event rings, lock-free SPSC,
// drop-never-block overrun policy, and the device's single-caller mixer.
//
// Determinism: every device here is the FORCED null backend
// (eng_audio_device_init_null, the R-AUDIO-16 headless hook), so the whole
// gate runs identically on a machine with sound hardware and on headless
// CI. The one machine-dependent path — the default init's automatic
// fallback — is covered by test_default_init, which asserts the contract
// both ways (REAL: no reason; NULL: explicit reason) and passes either way.
// The last two sections wire the integration paths: section 8 the FULL M9-T2
// stack (a fixture clip played through the command ring on the device,
// rendered by the internal mixer, reported back through the event ring);
// section 9 the M9-T3 c2 spatial attach (the eng_spatial hook registers on
// the internal mixer through the command ring, the worker's spatial pass
// runs, a PLAY with a spatial_id binds its voice, the control surface syncs
// the voice gain, the voice-end releases the binding — all on the forced
// null backend, all observed through the flat queues and read-only queries).
//
// Waits are clock()-deadline bounded spins (no platform headers: the
// Windows job builds every native test under MSVC /W4 /WX even though it
// only runs `core` there). The null backend delivers on a real-time timer
// thread (~21 ms per 1024-frame period at 48 kHz), so the waits complete
// in tens of ms in practice and fail loudly (never hang) if a callback
// never fires.
#include "check.h"

#include <math.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

#include "eng_audio.h"
#include "eng_audio_device.h"
#include "eng_mix.h"
#include "eng_spatial.h"
#include "eng_spatial_phonon.h"
#include "eng_stream.h"

// --- bounded-wait helper (clock() spin; portable C, MSVC-clean) -------------------

#define WAIT_TIMEOUT_S 5.0

static double wait_elapsed(const clock_t* start)
{
    return (double)(clock() - *start) / (double)CLOCKS_PER_SEC;
}

// Spin until `done` returns non-zero or the deadline passes. Returns 1 if
// the condition came true in time, 0 if it timed out (the caller CHECKs).
static int wait_until(int (*done)(void*), void* arg, const clock_t* start)
{
    while (wait_elapsed(start) < WAIT_TIMEOUT_S) {
        if (done(arg))
            return 1;
    }
    return done(arg) ? 1 : 0;
}

// --- per-test wait predicates -------------------------------------------------------

typedef struct {
    uint64_t dev;
    uint64_t target_frames;
    uint64_t target_applied;
} FramesWait;

static int frames_done(void* arg)
{
    FramesWait* w = (FramesWait*)arg;
    return eng_audio_device_frames_rendered(w->dev) >= w->target_frames;
}

typedef struct {
    uint64_t dev;
    uint64_t target;
} AppliedWait;

static int applied_done(void* arg)
{
    AppliedWait* w = (AppliedWait*)arg;
    return eng_audio_device_commands_applied(w->dev) >= w->target;
}

// --- 1. invalid handles fail clean, everywhere ---------------------------------------

static void test_invalid_handles(void)
{
    // 0 and foreign-tag handles resolve nowhere (the (3 << 32) tag keeps a
    // mixer/stream/clip handle from ever landing in this table).
    CHECK(eng_audio_device_backend(0) == 0);
    CHECK(eng_audio_device_state(0) == 0);
    CHECK(eng_audio_device_mixer(0) == 0);
    CHECK(eng_audio_device_sample_rate(0) == 0);
    CHECK(eng_audio_device_channels(0) == 0);
    CHECK(eng_audio_device_frame_size(0) == 0);
    CHECK(eng_audio_device_frames_rendered(0) == 0);
    CHECK(eng_audio_device_commands_applied(0) == 0);
    CHECK(eng_audio_device_events_dropped(0) == 0);
    CHECK(strcmp(eng_audio_device_fallback_reason(0), "") == 0);

    // A mixer handle (tag 1) or a stream/clip handle (tags 1/2) is NOT a
    // device: the type tag rejects it.
    uint64_t mixer = eng_mix_init(0, 0);
    CHECK(mixer != 0);
    CHECK(eng_audio_device_backend(mixer) == 0);
    CHECK(eng_audio_device_state(mixer) == 0);
    eng_mix_shutdown(mixer);

    // Every entry point rejects dead handles with a message, and uninit is
    // silent-idempotent.
    CHECK(eng_audio_device_start(0) == ENG_AUDIO_DEVICE_ERR_BAD_ARG);
    CHECK(strlen(eng_audio_device_last_error()) > 0);
    CHECK(eng_audio_device_stop(0) == ENG_AUDIO_DEVICE_ERR_BAD_ARG);
    CHECK(eng_audio_device_post_command(0, NULL) == ENG_AUDIO_DEVICE_ERR_BAD_ARG);
    EngAudioDeviceEvent e;
    CHECK(eng_audio_device_poll_event(0, &e) == ENG_AUDIO_DEVICE_ERR_BAD_ARG);
    eng_audio_device_uninit(0);  // safe, silent
    eng_audio_device_uninit(mixer);  // foreign tag: safe, silent

    printf("  invalid handles fail clean ok\n");
}

// --- 2. the forced null backend: the silent fallback, end to end ----------------------

static void test_null_device_lifecycle(void)
{
    uint64_t dev = eng_audio_device_init_null(0, 0);
    CHECK(dev != 0);  // the null backend always works
    if (dev == 0) {
        printf("  init_null failed: %s\n", eng_audio_device_last_error());
        CHECK(dev != 0);
    }

    // The degradation is explicit and queryable (R-AUDIO-13's "explicit
    // error"; the stderr log rides with it in the implementation).
    CHECK(eng_audio_device_backend(dev) == ENG_AUDIO_DEVICE_BACKEND_NULL);
    CHECK(strcmp(eng_audio_device_fallback_reason(dev),
                 "silent null backend selected explicitly (R-AUDIO-16)") == 0);

    // Geometry: 0/0 defaulted to stereo f32 @ 48 kHz / 1024-frame periods.
    CHECK(eng_audio_device_sample_rate(dev) == 48000);
    CHECK(eng_audio_device_channels(dev) == 2);
    CHECK(eng_audio_device_frame_size(dev) == 1024);
    CHECK(eng_audio_device_state(dev) == ENG_AUDIO_DEVICE_STATE_STOPPED);

    // The internal mixer exists and matches the device format.
    uint64_t mixer = eng_audio_device_mixer(dev);
    CHECK(mixer != 0);
    CHECK(eng_mix_channels(mixer) == 2);

    // Start -> the timer thread delivers: frames_rendered advances and is
    // monotonic. (This is the "silent/null backend" actually running.)
    CHECK(eng_audio_device_start(dev) == ENG_AUDIO_DEVICE_OK);
    CHECK(eng_audio_device_start(dev) == ENG_AUDIO_DEVICE_OK);  // idempotent
    CHECK(eng_audio_device_state(dev) == ENG_AUDIO_DEVICE_STATE_RUNNING);
    FramesWait w = {dev, 1024, 0};
    clock_t t0 = clock();
    CHECK(wait_until(frames_done, &w, &t0) == 1);  // never hangs: bounded
    uint64_t f1 = eng_audio_device_frames_rendered(dev);
    CHECK(f1 >= 1024);
    CHECK(eng_audio_device_frames_rendered(dev) >= f1);  // monotonic
    CHECK(eng_audio_device_stop(dev) == ENG_AUDIO_DEVICE_OK);
    CHECK(eng_audio_device_stop(dev) == ENG_AUDIO_DEVICE_OK);  // idempotent
    CHECK(eng_audio_device_state(dev) == ENG_AUDIO_DEVICE_STATE_STOPPED);

    // Uninit tears the whole thing down: the mixer handle is dead, the slot
    // is reusable, queries go quiet.
    eng_audio_device_uninit(dev);
    CHECK(eng_mix_channels(mixer) == 0);
    CHECK(eng_audio_device_backend(dev) == 0);
    CHECK(strcmp(eng_audio_device_fallback_reason(dev), "") == 0);
    eng_audio_device_uninit(dev);  // idempotent

    printf("  null-backend lifecycle ok\n");
}

// --- 3. the default init: real hardware or automatic fallback, contract both ways ------

static void test_default_init(void)
{
    uint64_t dev = eng_audio_device_init(0, 0);
    CHECK(dev != 0);  // the chain ends at the null backend: it always succeeds

    int32_t backend = eng_audio_device_backend(dev);
    CHECK(backend == ENG_AUDIO_DEVICE_BACKEND_REAL ||
          backend == ENG_AUDIO_DEVICE_BACKEND_NULL);
    if (backend == ENG_AUDIO_DEVICE_BACKEND_NULL) {
        // Headless (CI, no sound card): the automatic fallback engaged and
        // is explicit — this is the M9-T2 criterion on the default path.
        CHECK(strlen(eng_audio_device_fallback_reason(dev)) > 0);
    } else {
        // Real hardware: no degradation, no reason.
        CHECK(strcmp(eng_audio_device_fallback_reason(dev), "") == 0);
    }

    CHECK(eng_audio_device_start(dev) == ENG_AUDIO_DEVICE_OK);
    CHECK(eng_audio_device_stop(dev) == ENG_AUDIO_DEVICE_OK);
    eng_audio_device_uninit(dev);

    printf("  default init (backend=%s) ok\n",
           backend == ENG_AUDIO_DEVICE_BACKEND_REAL ? "real" : "null");
}

// --- 4. the command ring: bounded, applied by the audio thread, never blocks -----------

static void test_command_ring(void)
{
    uint64_t dev = eng_audio_device_init_null(0, 0);
    CHECK(dev != 0);

    EngAudioDeviceCommand c;
    memset(&c, 0, sizeof(c));
    c.type = ENG_AUDIO_CMD_SET_BUS_GAIN;
    c.bus = 1;

    // Fill the ring exactly (64), then the 65th fails FULL — bounded, never
    // grows, never blocks (R-AUDIO-16's overrun policy: the caller decides).
    for (uint32_t i = 0; i < ENG_AUDIO_DEVICE_CMD_CAP; i++) {
        c.gain = 0.5f + (float)i * 0.001f;  // the LAST one (i=63) is the marker
        CHECK(eng_audio_device_post_command(dev, &c) == ENG_AUDIO_DEVICE_OK);
    }
    CHECK(eng_audio_device_post_command(dev, &c) == ENG_AUDIO_DEVICE_ERR_FULL);
    CHECK(strlen(eng_audio_device_last_error()) > 0);

    // Bad inputs fail at post (validation at the source — the audio thread
    // swallows eng_mix results, so post is where bugs get caught).
    c.type = ENG_AUDIO_CMD_SET_BUS_GAIN;
    c.bus = 0;  // bus 0 is the master; bus commands want 1..7
    CHECK(eng_audio_device_post_command(dev, &c) == ENG_AUDIO_DEVICE_ERR_BAD_ARG);
    c.bus = ENG_MIX_MAX_BUSES;  // out of range
    CHECK(eng_audio_device_post_command(dev, &c) == ENG_AUDIO_DEVICE_ERR_BAD_ARG);
    c.type = 999;  // unknown
    CHECK(eng_audio_device_post_command(dev, &c) == ENG_AUDIO_DEVICE_ERR_BAD_ARG);
    c.type = ENG_AUDIO_CMD_SET_MASTER_GAIN;
    CHECK(eng_audio_device_post_command(dev, NULL) == ENG_AUDIO_DEVICE_ERR_BAD_ARG);

    // Commands posted while stopped are retained; the first callback after
    // start drains them all (bounded latency: one period).
    CHECK(eng_audio_device_start(dev) == ENG_AUDIO_DEVICE_OK);
    AppliedWait aw = {dev, ENG_AUDIO_DEVICE_CMD_CAP};
    clock_t t0 = clock();
    CHECK(wait_until(applied_done, &aw, &t0) == 1);
    CHECK(eng_audio_device_commands_applied(dev) == ENG_AUDIO_DEVICE_CMD_CAP);
    CHECK(eng_audio_device_stop(dev) == ENG_AUDIO_DEVICE_OK);

    // The applied state is visible in the mixer: bus 1 carries the LAST
    // posted gain (0.5 + 63*0.001 = 0.563). Single-word read of data no
    // command is writing anymore — convergent by construction.
    uint64_t mixer = eng_audio_device_mixer(dev);
    float g = 0.0f;
    CHECK(eng_mix_get_bus_gain(mixer, 1, &g) == ENG_MIX_OK);
    CHECK(g > 0.562f && g < 0.564f);

    eng_audio_device_uninit(dev);
    printf("  command ring (bounded + applied) ok\n");
}

// --- 5. PLAY -> VOICE_PLAYED -> UNDERRUN -> STOP: the flat event path ------------------

static void test_events_play_underrun_stop(void)
{
    uint64_t dev = eng_audio_device_init_null(0, 0);
    CHECK(dev != 0);

    // A 10-frame mono voice: it starts on the first callback after its PLAY
    // command applies and runs past its buffer within that same callback
    // (~0.2 ms of audio) — the mixer tails it to silence and counts the
    // underrun, which the callback reports as an event.
    static float pcm[10];
    for (int i = 0; i < 10; i++)
        pcm[i] = (float)i / 16.0f;  // non-trivial content (silence would
                                     // prove nothing about the voice)

    EngAudioDeviceCommand c;
    memset(&c, 0, sizeof(c));
    c.type = ENG_AUDIO_CMD_PLAY;
    c.request_id = 42;
    c.spec.samples = pcm;
    c.spec.frames = 10;
    c.spec.channels = 1;
    c.spec.gain = 1.0f;
    c.spec.pitch = 1.0f;
    CHECK(eng_audio_device_post_command(dev, &c) == ENG_AUDIO_DEVICE_OK);

    CHECK(eng_audio_device_start(dev) == ENG_AUDIO_DEVICE_OK);

    // The main thread learns the voice handle through the event ring — no
    // shared memory, no callback into gameplay (ADR-15 §5).
    EngAudioDeviceEvent e;
    int saw_played = 0, saw_underrun = 0;
    uint64_t voice = 0;
    clock_t t0 = clock();
    while (wait_elapsed(&t0) < WAIT_TIMEOUT_S && !(saw_played && saw_underrun)) {
        if (eng_audio_device_poll_event(dev, &e) == 1) {
            if (e.type == ENG_AUDIO_DEVICE_EVENT_VOICE_PLAYED) {
                CHECK(e.a == 42);           // the request tag, echoed
                CHECK(e.b != 0);            // a real voice handle
                voice = e.b;
                saw_played = 1;
            } else if (e.type == ENG_AUDIO_DEVICE_EVENT_UNDERRUN) {
                CHECK(e.value >= 1);        // cumulative count
                saw_underrun = 1;
            }
            // NOTIFICATION events (backend-dependent) are tolerated here.
        }
    }
    CHECK(saw_played == 1);
    CHECK(saw_underrun == 1);
    CHECK(voice != 0);

    // STOP through the ring: the voice dies on the audio thread.
    uint64_t applied_before = eng_audio_device_commands_applied(dev);
    c.type = ENG_AUDIO_CMD_STOP;
    c.source = voice;
    CHECK(eng_audio_device_post_command(dev, &c) == ENG_AUDIO_DEVICE_OK);
    AppliedWait aw = {dev, applied_before + 1};
    clock_t t1 = clock();
    CHECK(wait_until(applied_done, &aw, &t1) == 1);

    CHECK(eng_audio_device_stop(dev) == ENG_AUDIO_DEVICE_OK);
    // After the stop, the voice is gone from the mixer: either finished
    // (0 — it ran past its buffer during the first period) or its slot was
    // freed by the STOP command (BAD_ARG). Either way, not playing.
    int32_t act = eng_mix_source_active(eng_audio_device_mixer(dev), voice);
    CHECK(act == 0 || act == ENG_MIX_ERR_BAD_ARG);
    eng_audio_device_uninit(dev);

    printf("  PLAY/VOICE_PLAYED/UNDERRUN/STOP events ok\n");
}

// --- 6. the event ring's drop policy: full ring drops the newest, counts it -------------

static void test_event_ring_overflow(void)
{
    uint64_t dev = eng_audio_device_init_null(0, 0);
    CHECK(dev != 0);

    // 64 one-shot voices: their 64 VOICE_PLAYED events fill the ring
    // exactly; the callback's UNDERRUN event (all 64 voices run past their
    // 10-frame buffers inside the first period) and any latched device
    // notification then hit a full ring and are DROPPED with a count — the
    // audio thread never blocks on a slow poller (R-AUDIO-16).
    static float pcm[10];
    EngAudioDeviceCommand c;
    memset(&c, 0, sizeof(c));
    c.type = ENG_AUDIO_CMD_PLAY;
    c.spec.samples = pcm;
    c.spec.frames = 10;
    c.spec.channels = 1;
    c.spec.gain = 0.0f;  // silent: the content is irrelevant, the churn is not
    c.spec.pitch = 1.0f;
    for (uint32_t i = 0; i < ENG_AUDIO_DEVICE_CMD_CAP; i++) {
        c.request_id = i;
        CHECK(eng_audio_device_post_command(dev, &c) == ENG_AUDIO_DEVICE_OK);
    }

    CHECK(eng_audio_device_start(dev) == ENG_AUDIO_DEVICE_OK);
    // Let a couple of full periods pass: every voice has run out by the end
    // of the first callback, so all the churn is done by then.
    FramesWait w = {dev, 2 * 1024, 0};
    clock_t t0 = clock();
    CHECK(wait_until(frames_done, &w, &t0) == 1);
    CHECK(eng_audio_device_stop(dev) == ENG_AUDIO_DEVICE_OK);

    // Drain: exactly CAP events (the ring's capacity), all VOICE_PLAYED
    // (they were pushed first, filling the ring before anything else), all
    // with distinct voice handles.
    int drained = 0;
    EngAudioDeviceEvent e;
    uint64_t seen[ENG_AUDIO_DEVICE_EVT_CAP];
    memset(seen, 0, sizeof(seen));
    while (eng_audio_device_poll_event(dev, &e) == 1) {
        CHECK(drained < ENG_AUDIO_DEVICE_EVT_CAP);
        CHECK(e.type == ENG_AUDIO_DEVICE_EVENT_VOICE_PLAYED);
        size_t slot_idx = (size_t)(e.b & (uint64_t)(ENG_AUDIO_DEVICE_EVT_CAP - 1));
        CHECK(seen[slot_idx] == 0);  // distinct-ish
        seen[slot_idx] = 1;
        drained++;
    }
    CHECK(drained == ENG_AUDIO_DEVICE_EVT_CAP);

    // The UNDERRUN event (and possibly a STARTED notification) were dropped:
    // 64 PLAYED + 1 UNDERRUN (+0..1 notification) generated, CAP delivered.
    uint64_t dropped = eng_audio_device_events_dropped(dev);
    CHECK(dropped >= 1 && dropped <= 2);

    eng_audio_device_uninit(dev);
    printf("  event ring drop policy ok\n");
}

// --- 7. master/bus mute + solo through the ring (the R-AUDIO-10 control surface) -------

static void test_mixer_control_commands(void)
{
    uint64_t dev = eng_audio_device_init_null(0, 0);
    CHECK(dev != 0);
    uint64_t mixer = eng_audio_device_mixer(dev);

    EngAudioDeviceCommand c;
    memset(&c, 0, sizeof(c));

    // Master mute + bus 2 solo + bus 3 gain, posted while stopped.
    c.type = ENG_AUDIO_CMD_SET_MASTER_MUTE;
    c.flag = 1;
    CHECK(eng_audio_device_post_command(dev, &c) == ENG_AUDIO_DEVICE_OK);
    c.type = ENG_AUDIO_CMD_SET_BUS_SOLO;
    c.bus = 2;
    c.flag = 1;
    CHECK(eng_audio_device_post_command(dev, &c) == ENG_AUDIO_DEVICE_OK);
    c.type = ENG_AUDIO_CMD_SET_BUS_GAIN;
    c.bus = 3;
    c.gain = 0.25f;
    CHECK(eng_audio_device_post_command(dev, &c) == ENG_AUDIO_DEVICE_OK);

    CHECK(eng_audio_device_start(dev) == ENG_AUDIO_DEVICE_OK);
    AppliedWait aw = {dev, 3};
    clock_t t0 = clock();
    CHECK(wait_until(applied_done, &aw, &t0) == 1);
    CHECK(eng_audio_device_stop(dev) == ENG_AUDIO_DEVICE_OK);

    // All three landed (single-threaded reads after the stop).
    int32_t m = 0;
    CHECK(eng_mix_get_master_mute(mixer, &m) == ENG_MIX_OK);
    CHECK(m == 1);
    int32_t solo = 0;
    CHECK(eng_mix_get_bus_solo(mixer, 2, &solo) == ENG_MIX_OK);
    CHECK(solo == 1);
    float g = 0.0f;
    CHECK(eng_mix_get_bus_gain(mixer, 3, &g) == ENG_MIX_OK);
    CHECK(g == 0.25f);

    eng_audio_device_uninit(dev);
    printf("  master/bus control commands ok\n");
}

// --- 8. integration: a fixture clip through the device, end to end ----------------------

static void test_clip_through_device(void)
{
    // The whole M9-T2 stack in one path: file on disk -> eng_clip_load's
    // decode (c1/c3) -> PLAY through the command ring (c4) -> the device's
    // audio thread renders the voice (the c2 mixer, on the c4 device) ->
    // the voice consumes its whole 12000-frame buffer and the underrun
    // event reports it. Sample-level correctness is pinned by the decode/
    // stream goldens (test_audio_stream); what this section proves is the
    // WIRING: a clip handle's samples reach a real device-rendered voice.
    uint64_t dev = eng_audio_device_init_null(0, 0);
    CHECK(dev != 0);

    const char* path = ENG_AUDIO_FIXTURE_DIR "/click.wav";
    uint64_t clip = eng_clip_load(path, 0, 0);  // 0/0 = the file's own format
    if (clip == 0) {
        printf("  clip load failed: %s\n", eng_stream_last_error());
    }
    CHECK(clip != 0);

    // click.wav: mono 0.25 s @ 48 kHz (the c1 fixture recipe).
    CHECK(eng_clip_frames(clip) == 12000);
    CHECK(eng_clip_channels(clip) == 1);
    CHECK(eng_clip_sample_rate(clip) == 48000);
    const float* smp = eng_clip_samples(clip);
    CHECK(smp != NULL);

    // A bad path fails clean with a message (c3 covers this to the letter;
    // here it is the wiring's error path).
    CHECK(eng_clip_load(ENG_AUDIO_FIXTURE_DIR "/no_such_file.wav", 0, 0) == 0);
    CHECK(strlen(eng_stream_last_error()) > 0);

    EngAudioDeviceCommand c;
    memset(&c, 0, sizeof(c));
    c.type = ENG_AUDIO_CMD_PLAY;
    c.request_id = 7;
    c.spec.samples = smp;  // the clip owns the buffer until eng_clip_free
    c.spec.frames = (uint32_t)eng_clip_frames(clip);
    c.spec.channels = eng_clip_channels(clip);
    c.spec.gain = 1.0f;
    c.spec.pitch = 1.0f;
    CHECK(eng_audio_device_post_command(dev, &c) == ENG_AUDIO_DEVICE_OK);

    CHECK(eng_audio_device_start(dev) == ENG_AUDIO_DEVICE_OK);

    // VOICE_PLAYED, then — after the voice has consumed all 12000 frames
    // (~250 ms of real time on the null backend's timer thread) —
    // UNDERRUN: the clip's samples flowed through the mixer to the device
    // and ran out. Both events arrive through the flat queue; no callback
    // into the test's "game" code on the audio thread.
    EngAudioDeviceEvent e;
    int saw_played = 0, saw_underrun = 0;
    clock_t t0 = clock();
    while (wait_elapsed(&t0) < WAIT_TIMEOUT_S && !(saw_played && saw_underrun)) {
        if (eng_audio_device_poll_event(dev, &e) == 1) {
            if (e.type == ENG_AUDIO_DEVICE_EVENT_VOICE_PLAYED) {
                CHECK(e.a == 7);  // the request tag, echoed
                CHECK(e.b != 0);
                saw_played = 1;
            } else if (e.type == ENG_AUDIO_DEVICE_EVENT_UNDERRUN) {
                CHECK(e.value == 1);  // the first (and only) voice ran out
                saw_underrun = 1;
            }
        }
    }
    CHECK(saw_played == 1);
    CHECK(saw_underrun == 1);

    CHECK(eng_audio_device_stop(dev) == ENG_AUDIO_DEVICE_OK);
    CHECK(eng_clip_free(clip) == ENG_STREAM_OK);  // the clip's one malloc, freed
    eng_audio_device_uninit(dev);

    printf("  clip -> device end-to-end ok\n");
}

// --- 9. spatial attach + the worker's spatial pass (M9-T3 c2) ---------------------------

typedef struct {
    uint64_t dev;
} AttachedWait;

static int attached_done(void* arg)
{
    AttachedWait* w = (AttachedWait*)arg;
    return eng_audio_device_spatial_attached(w->dev) == 1;
}

typedef struct {
    uint64_t src;
} BoundWait;

static int bound_done(void* arg)
{
    BoundWait* w = (BoundWait*)arg;
    return eng_spatial_source_bound(w->src) == 1;
}

typedef struct {
    uint64_t mixer;
    uint64_t voice;
    float target;
} GainWait;

// The control-surface proof: the worker's eng_spatial_update syncs the voice
// gain from the source state every pass. A single-word read of a float the
// worker may be writing — the device header's sanctioned read-only-inspection
// shape (converges; no tearing on any target platform).
static int gain_done(void* arg)
{
    GainWait* w = (GainWait*)arg;
    float g = 0.0f;
    return eng_mix_get_source_gain(w->mixer, w->voice, &g) == ENG_MIX_OK &&
           fabsf(g - w->target) < 1e-4f;
}

typedef struct {
    uint64_t mixer;
    uint64_t voice;
} ActiveWait;

static int active_done(void* arg)
{
    ActiveWait* w = (ActiveWait*)arg;
    return eng_mix_source_active(w->mixer, w->voice) == 0;
}

typedef struct {
    uint64_t src;
} UnboundWait;

static int unbound_done(void* arg)
{
    UnboundWait* w = (UnboundWait*)arg;
    return eng_spatial_source_bound(w->src) == 0;
}

static void test_spatial_attach(void)
{
    // --- validation (no worker involved) ---
    CHECK(eng_audio_device_attach_spatial(0) == ENG_AUDIO_DEVICE_ERR_BAD_ARG);
    CHECK(eng_audio_device_spatial_attached(0) == 0);

    // A frame size past the hook's ceiling: init accepts it (any positive
    // frame size), the attach rejects it clean with a message.
    uint64_t big =
        eng_audio_device_init_null(48000, ENG_MIX_SPATIAL_MAX_BLOCK + 1);
    CHECK(big != 0);
    CHECK(eng_audio_device_attach_spatial(big) == ENG_AUDIO_DEVICE_ERR_BAD_ARG);
    CHECK(strlen(eng_audio_device_last_error()) > 0);
    CHECK(eng_audio_device_spatial_attached(big) == 0);
    eng_audio_device_uninit(big);

    // --- the main device: attach BEFORE start (the command waits in the
    // ring), then start; the first callback applies it ---
    uint64_t dev = eng_audio_device_init_null(48000, 1024);
    CHECK(dev != 0);
    CHECK(eng_audio_device_attach_spatial(dev) == ENG_AUDIO_DEVICE_OK);
    CHECK(eng_audio_device_attach_spatial(dev) == ENG_AUDIO_DEVICE_OK);  // idempotent
    CHECK(eng_audio_device_spatial_attached(dev) == 0);  // posted, not applied

    // The spatial state: a listener at the origin facing -z with +y up, and
    // a 3D source to its right (the pan/direction math is pinned exactly in
    // test_audio_spatial; here it only has to EXIST for the binding).
    eng_spatial_reset();
    uint64_t lis = eng_spatial_listener_create();
    CHECK(lis != 0);
    EngSpatialListenerState ls;
    memset(&ls, 0, sizeof(ls));
    ls.forward[2] = -1.0f;
    ls.up[1] = 1.0f;
    CHECK(eng_spatial_listener_set(lis, &ls) == ENG_SPATIAL_OK);
    CHECK(eng_spatial_set_active_listener(lis) == ENG_SPATIAL_OK);

    uint64_t src = eng_spatial_source_create();
    CHECK(src != 0);
    EngSpatialSourceState st;
    memset(&st, 0, sizeof(st));
    st.gain = 1.0f;
    st.pitch = 1.0f;
    st.mode = ENG_SPATIAL_MODE_3D;
    st.enabled = 1;
    st.pos[0] = 5.0f;  // the listener's right
    CHECK(eng_spatial_source_set(src, &st) == ENG_SPATIAL_OK);

    CHECK(eng_audio_device_start(dev) == ENG_AUDIO_DEVICE_OK);

    clock_t t0 = clock();
    AttachedWait aw = { dev };
    CHECK(wait_until(attached_done, &aw, &t0) == 1);

    // The hook registered on the internal mixer, block = the frame size (the
    // device path always feeds full blocks). Read-only query from the main
    // thread — the device header's inspection contract.
    uint64_t mixer = eng_audio_device_mixer(dev);
    uint32_t bs = 0;
    CHECK(eng_mix_get_spatializer(mixer, NULL, &bs) != NULL);
    CHECK(bs == 1024);

    // M9-T3 c3: with the phonon backend the attach seam created the shared
    // HRTF (eng_spatial_phonon); without it the engine-pan hook registered
    // and the phonon module stays detached (R-AUDIO-4 — both paths valid).
    if (eng_audio_backend() == ENG_AUDIO_BACKEND_PHONON)
        CHECK(eng_spatial_phonon_attached() == 1);
    else
        CHECK(eng_spatial_phonon_attached() == 0);

    // --- PLAY with a spatial_id: the audio thread binds the voice ---
    enum { N = 2048 };  // two device periods
    static float pcm[N];
    for (int i = 0; i < N; i++)
        pcm[i] = (float)(i % 32) / 32.0f - 0.5f;

    EngAudioDeviceCommand c;
    memset(&c, 0, sizeof(c));
    c.type = ENG_AUDIO_CMD_PLAY;
    c.request_id = 100;
    c.spec.samples = pcm;
    c.spec.frames = N;
    c.spec.channels = 1;
    c.spec.gain = 0.5f;  // the spec gain — the first update overwrites it
    c.spec.pitch = 1.0f; // with the source state's (1.0): the proof below
    c.spec.spatial_id = src;
    CHECK(eng_audio_device_post_command(dev, &c) == ENG_AUDIO_DEVICE_OK);

    // VOICE_PLAYED -> the voice handle (through the flat queue, as always).
    EngAudioDeviceEvent e;
    uint64_t voice = 0;
    int saw_played = 0;
    clock_t t1 = clock();
    while (wait_elapsed(&t1) < WAIT_TIMEOUT_S && !saw_played) {
        if (eng_audio_device_poll_event(dev, &e) == 1 &&
            e.type == ENG_AUDIO_DEVICE_EVENT_VOICE_PLAYED && e.a == 100) {
            voice = e.b;
            saw_played = 1;
        }
    }
    CHECK(saw_played == 1);
    CHECK(voice != 0);

    // The worker bound the voice to the source (PLAY's spatial_id wiring).
    clock_t t2 = clock();
    BoundWait bw = { src };
    CHECK(wait_until(bound_done, &bw, &t2) == 1);
    CHECK(eng_spatial_source_bound(src) == 1);

    // --- the control surface: the worker's update overwrote the spec gain
    // (0.5) with the source state's gain (1.0) — proof the spatial pass ran
    // on the audio thread ---
    clock_t t3 = clock();
    GainWait gw = { mixer, voice, 1.0f };
    CHECK(wait_until(gain_done, &gw, &t3) == 1);
    float g = 0.0f;
    CHECK(eng_mix_get_source_gain(mixer, voice, &g) == ENG_MIX_OK);
    CHECK(fabsf(g - 1.0f) < 1e-4f);

    // --- voice-end release (one-shot cleanup): the voice consumes its 2048
    // frames (two periods), goes finished, and the worker's next update
    // releases the binding ---
    clock_t t4 = clock();
    ActiveWait xw = { mixer, voice };
    CHECK(wait_until(active_done, &xw, &t4) == 1);
    clock_t t5 = clock();
    UnboundWait uw = { src };
    CHECK(wait_until(unbound_done, &uw, &t5) == 1);
    CHECK(eng_spatial_source_bound(src) == 0);

    // --- a dead spatial_id: the voice plays DRY (the result-swallowing
    // convention), no crash, no binding ---
    uint64_t dead = ((uint64_t)9 << 32) | 999u;  // an eng_spatial slot that
                                                 // never resolves (tag 9)
    c.request_id = 101;
    c.spec.frames = 1024;
    c.spec.gain = 1.0f;
    c.spec.spatial_id = dead;
    CHECK(eng_audio_device_post_command(dev, &c) == ENG_AUDIO_DEVICE_OK);
    saw_played = 0;
    clock_t t6 = clock();
    while (wait_elapsed(&t6) < WAIT_TIMEOUT_S && !saw_played) {
        if (eng_audio_device_poll_event(dev, &e) == 1 &&
            e.type == ENG_AUDIO_DEVICE_EVENT_VOICE_PLAYED && e.a == 101)
            saw_played = 1;
    }
    CHECK(saw_played == 1);  // the voice played despite the dead spatial_id

    // Exercise slot reuse while the audio worker is taking snapshots.
    uint64_t target_frames = eng_audio_device_frames_rendered(dev) + 2048;
    clock_t reuse_start = clock();
    int reuse_count = 0;
    while (eng_audio_device_frames_rendered(dev) < target_frames &&
           wait_elapsed(&reuse_start) < WAIT_TIMEOUT_S) {
        uint64_t a = eng_spatial_source_create();
        uint64_t l = eng_spatial_listener_create();
        CHECK(a != 0 && l != 0);
        CHECK(eng_spatial_source_set(a, &st) == ENG_SPATIAL_OK);
        CHECK(eng_spatial_listener_set(l, &ls) == ENG_SPATIAL_OK);
        CHECK(eng_spatial_set_active_listener(l) == ENG_SPATIAL_OK);
        eng_spatial_source_destroy(a);
        eng_spatial_listener_destroy(l);
        uint64_t b = eng_spatial_source_create();
        uint64_t next = eng_spatial_listener_create();
        CHECK(b != 0 && b != a && next != 0 && next != l);
        CHECK(eng_spatial_source_bound(b) == 0);
        eng_spatial_source_destroy(a);
        eng_spatial_listener_destroy(l);
        CHECK(eng_spatial_source_get(b, &st) == ENG_SPATIAL_OK);
        CHECK(eng_spatial_listener_get(next, &ls) == ENG_SPATIAL_OK);
        eng_spatial_source_destroy(b);
        eng_spatial_listener_destroy(next);
        reuse_count++;
    }
    CHECK(reuse_count > 0);
    CHECK(eng_audio_device_frames_rendered(dev) >= target_frames);
    CHECK(eng_spatial_set_active_listener(lis) == ENG_SPATIAL_OK);

    // --- attach WHILE RUNNING: a second device, started first; the attach
    // lands on a later callback (command ordering through the ring) ---
    uint64_t dev2 = eng_audio_device_init_null(48000, 1024);
    CHECK(dev2 != 0);
    CHECK(eng_audio_device_start(dev2) == ENG_AUDIO_DEVICE_OK);
    FramesWait fw = { dev2, 1 };
    clock_t t7 = clock();
    CHECK(wait_until(frames_done, &fw, &t7) == 1);  // the worker is running
    CHECK(eng_audio_device_attach_spatial(dev2) == ENG_AUDIO_DEVICE_OK);
    clock_t t8 = clock();
    AttachedWait aw2 = { dev2 };
    CHECK(wait_until(attached_done, &aw2, &t8) == 1);

    eng_audio_device_stop(dev);
    eng_audio_device_uninit(dev);
    eng_audio_device_stop(dev2);
    eng_audio_device_uninit(dev2);
    // M9-T3 c3: tear the phonon spatializer down after the workers joined
    // (the attach created a phonon context + shared HRTF on the worker; the
    // LSan gate would otherwise flag them at exit). Idempotent: a no-op on
    // the engine-pan path.
    eng_spatial_phonon_detach();
    eng_spatial_reset();  // after the threads joined: no concurrent update

    printf("  spatial attach + worker pass ok\n");
}

// --- 10. mixer control wrappers (M9-T6): the flat scalar write path ----------------------

static void test_mixer_control_wrappers(void)
{
    uint64_t dev = eng_audio_device_init_null(0, 0);
    CHECK(dev != 0);
    uint64_t mixer = eng_audio_device_mixer(dev);

    // Bad bus / dead device fail AT POST TIME (post_command owns the bus
    // rule — the wrappers delegate; the ring never swallows a bad index).
    CHECK(eng_audio_device_set_bus_gain(dev, 0, 0.5f)
              == ENG_AUDIO_DEVICE_ERR_BAD_ARG);
    CHECK(eng_audio_device_set_bus_solo(dev, ENG_MIX_MAX_BUSES, 1)
              == ENG_AUDIO_DEVICE_ERR_BAD_ARG);
    CHECK(eng_audio_device_set_master_gain(0, 0.5f)
              == ENG_AUDIO_DEVICE_ERR_BAD_ARG);
    CHECK(eng_audio_device_set_bus_mute(0, 1, 1)
              == ENG_AUDIO_DEVICE_ERR_BAD_ARG);

    // The five writes post clean (bus 0 refused above — the master is the
    // master functions' job).
    CHECK(eng_audio_device_set_master_gain(dev, 0.5f)
              == ENG_AUDIO_DEVICE_OK);
    CHECK(eng_audio_device_set_master_mute(dev, 1) == ENG_AUDIO_DEVICE_OK);
    CHECK(eng_audio_device_set_bus_gain(dev, 3, 0.25f)
              == ENG_AUDIO_DEVICE_OK);
    CHECK(eng_audio_device_set_bus_mute(dev, 5, 1) == ENG_AUDIO_DEVICE_OK);
    CHECK(eng_audio_device_set_bus_solo(dev, 2, 1) == ENG_AUDIO_DEVICE_OK);

    CHECK(eng_audio_device_start(dev) == ENG_AUDIO_DEVICE_OK);
    AppliedWait aw = {dev, 5};
    clock_t t0 = clock();
    CHECK(wait_until(applied_done, &aw, &t0) == 1);
    CHECK(eng_audio_device_stop(dev) == ENG_AUDIO_DEVICE_OK);

    // All five landed (single-threaded reads after the stop).
    float g = 0.0f;
    CHECK(eng_mix_get_master_gain(mixer, &g) == ENG_MIX_OK);
    CHECK(g == 0.5f);
    int32_t m = 0;
    CHECK(eng_mix_get_master_mute(mixer, &m) == ENG_MIX_OK);
    CHECK(m == 1);
    CHECK(eng_mix_get_bus_gain(mixer, 3, &g) == ENG_MIX_OK);
    CHECK(g == 0.25f);
    CHECK(eng_mix_get_bus_mute(mixer, 5, &m) == ENG_MIX_OK);
    CHECK(m == 1);
    int32_t solo = 0;
    CHECK(eng_mix_get_bus_solo(mixer, 2, &solo) == ENG_MIX_OK);
    CHECK(solo == 1);

    eng_audio_device_uninit(dev);
    printf("  mixer control wrappers ok\n");
}

// --- 11. PCM push: bounded lanes drained by the device clock -----------------------------

static int pcm_drained(void* arg)
{
    uint64_t dev = *(uint64_t*)arg;
    return eng_audio_device_pcm_queued(dev, 0) == 0;
}

static void test_pcm_push(void)
{
    static float block[2 * ENG_AUDIO_DEVICE_PCM_CAP];
    uint64_t dev = eng_audio_device_init_null(0, 0);
    CHECK(dev != 0);

    EngF32Slice s = {block, 2048};
    EngF32Slice odd = {block, 3};
    CHECK(eng_audio_device_push_pcm(0, 0, s) == ENG_AUDIO_DEVICE_ERR_BAD_ARG);
    CHECK(eng_audio_device_push_pcm(dev, ENG_AUDIO_DEVICE_PCM_LANES, s)
              == ENG_AUDIO_DEVICE_ERR_BAD_ARG);
    CHECK(eng_audio_device_push_pcm(dev, 0, odd)
              == ENG_AUDIO_DEVICE_ERR_BAD_ARG);

    // A stopped device holds what it is given; lanes are independent and a
    // block that does not fit is refused whole.
    CHECK(eng_audio_device_push_pcm(dev, 0, s) == ENG_AUDIO_DEVICE_OK);
    EngF32Slice all = {block, 2 * ENG_AUDIO_DEVICE_PCM_CAP};
    CHECK(eng_audio_device_push_pcm(dev, 0, all) == ENG_AUDIO_DEVICE_ERR_FULL);
    CHECK(eng_audio_device_pcm_queued(dev, 0) == 1024);
    CHECK(eng_audio_device_pcm_queued(dev, 1) == 0);

    CHECK(eng_audio_device_start(dev) == ENG_AUDIO_DEVICE_OK);
    clock_t t0 = clock();
    CHECK(wait_until(pcm_drained, &dev, &t0) == 1);

    eng_audio_device_uninit(dev);
    CHECK(eng_audio_device_pcm_queued(dev, 0) == 0);
    printf("  pcm push ok\n");
}

int main(void)
{
    printf("audio_device\n");
    test_invalid_handles();
    test_null_device_lifecycle();
    test_default_init();
    test_command_ring();
    test_events_play_underrun_stop();
    test_event_ring_overflow();
    test_mixer_control_commands();
    test_clip_through_device();
    test_spatial_attach();
    test_mixer_control_wrappers();
    test_pcm_push();
    printf("PASS audio_device\n");
    return 0;
}
