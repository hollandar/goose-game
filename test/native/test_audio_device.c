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
// The last section wires the FULL M9-T2 stack together: a fixture clip
// (c1/c3) played through the command ring on the device (c4), rendered by
// the internal mixer (c2), reported back through the event ring.
//
// Waits are clock()-deadline bounded spins (no platform headers: the
// Windows job builds every native test under MSVC /W4 /WX even though it
// only runs `core` there). The null backend delivers on a real-time timer
// thread (~21 ms per 1024-frame period at 48 kHz), so the waits complete
// in tens of ms in practice and fail loudly (never hang) if a callback
// never fires.
#include "check.h"

#include <stdio.h>
#include <string.h>
#include <time.h>

#include "eng_audio_device.h"
#include "eng_mix.h"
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
    CHECK(strlen(eng_audio_device_fallback_reason(dev)) > 0);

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
    printf("PASS audio_device\n");
    return 0;
}
