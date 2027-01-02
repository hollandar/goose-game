// Native audio device (M9-T2 c4) — see eng_audio_device.h for the full
// contract.
//
// The miniaudio playback device + the internal eng_mix mixer + the two
// bounded flat rings (command: main -> audio, event: audio -> main). The
// data callback is the single caller of the mixer (eng_mix.h's threading
// contract); the notification callback only latches a code (it fires on a
// backend thread, not the data thread) and the data callback delivers it.
//
// Rings are lock-free single-producer/single-consumer (C11 atomics,
// monotonic indices, power-of-two masks): the audio path takes no lock and
// never blocks (R-AUDIO-16's "never block the render thread"). Full rings
// fail cleanly — ERR_FULL at post, drop-newest at push — they never grow.
//
// Handle convention mirrors eng_mix.c / eng_stream.c: opaque u64s,
// (type << 32) | (slot + 1), 0 invalid; the device tag is 3 (distinct from
// the mixers' 1/2 and the stream module's 1/2, so a foreign handle can
// never resolve here).
#include "eng_audio_device.h"

#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "eng_audio.h"
#include "eng_spatial.h"
#include "eng_spatial_phonon.h"
#include "eng_stream.h"
#include "miniaudio.h"

// --- Error reporting (thread-local, eng_mix/eng_stream precedent) ---------------

static _Thread_local char g_device_last_error[256];

static void set_error(const char* msg)
{
    snprintf(g_device_last_error, sizeof(g_device_last_error), "%s", msg ? msg : "");
}

const char* eng_audio_device_last_error(void)
{
    return g_device_last_error;
}

// --- Device slots ------------------------------------------------------------------

#define DEVICE_T_DEVICE 3  // handle type tag (see eng_mix.c's 1/2, eng_stream's 1/2)

#define DEVICE_CHANNELS 2  // stereo f32 output (the device's fixed format)

static const char* const FALLBACK_NULL_MSG =
    "no playback device available; running on the silent null backend "
    "(R-AUDIO-13 degradation)";
static const char* const FORCED_NULL_MSG =
    "silent null backend selected explicitly (R-AUDIO-16)";

// One pushed-PCM lane (SPSC, interleaved stereo). `buf` is allocated by the
// first push, before the head publish that lets the audio thread read it.
typedef struct {
    float* buf;
    _Atomic uint32_t head;  // next write frame (main thread)
    _Atomic uint32_t tail;  // next read frame (audio thread)
} PcmLane;

typedef struct {
    int32_t in_use;
    ma_device dev;                 // miniaudio device (owned context inside)
    uint64_t mixer;                // internal eng_mix handle
    int32_t backend;               // ENG_AUDIO_DEVICE_BACKEND_*
    int32_t state;                 // ENG_AUDIO_DEVICE_STATE_*
    int32_t sample_rate;
    int32_t frame_size;
    const char* fallback_reason;   // "" when backend == REAL (static strings)

    _Atomic uint64_t frames_rendered;   // total frames the callback delivered
    _Atomic uint64_t commands_applied;  // total commands the callback applied
    _Atomic uint64_t events_dropped;    // events lost to a full event ring
    _Atomic uint32_t notif_latch;       // 0 = none, else ENG_AUDIO_DEVICE_
                                        // NOTIFICATION_* (backend thread ->
                                        // data thread handoff, last wins)

    // Command ring (main thread posts, audio thread drains): monotonic
    // indices, SPSC, power-of-two mask.
    _Atomic uint32_t cmd_head;  // next write slot
    _Atomic uint32_t cmd_tail;  // next read slot
    EngAudioDeviceCommand cmd_ring[ENG_AUDIO_DEVICE_CMD_CAP];

    // Event ring (audio thread pushes, main thread polls): same shape.
    _Atomic uint32_t evt_head;
    _Atomic uint32_t evt_tail;
    EngAudioDeviceEvent evt_ring[ENG_AUDIO_DEVICE_EVT_CAP];

    uint32_t underrun_seen;  // last cumulative underrun count observed
                             // (audio-thread-only — no atomic needed)

    // Spatial attach state (M9-T3 c2): the audio thread sets it when it
    // applies ENG_AUDIO_CMD_ATTACH_SPATIAL and reads it every data callback
    // (the worker's spatial pass gate); the main thread may poll it via
    // eng_audio_device_spatial_attached — hence the atomic (the same
    // single-word-read shape the counters above use).
    _Atomic int32_t spatial_attached;

    PcmLane pcm[ENG_AUDIO_DEVICE_PCM_LANES];
} DeviceSlot;

static DeviceSlot g_devices[ENG_AUDIO_DEVICE_MAX];

static uint64_t make_handle(uint32_t slot)
{
    return ((uint64_t)DEVICE_T_DEVICE << 32) | (uint64_t)(slot + 1);
}

// Resolve a handle to its slot, validating type + liveness (eng_stream's
// get_stream/get_clip, per-table).
static DeviceSlot* get_device(uint64_t handle)
{
    uint32_t slot = (uint32_t)(handle & 0xFFFFFFFFu);
    if (slot == 0 || slot > (uint32_t)ENG_AUDIO_DEVICE_MAX)
        return NULL;
    if ((int32_t)(handle >> 32) != DEVICE_T_DEVICE)
        return NULL;
    DeviceSlot* d = &g_devices[slot - 1];
    return d->in_use ? d : NULL;
}

// --- Flat ring primitives (SPSC, lock-free) ----------------------------------------
//
// Producers store the slot then release-publish the head index; consumers
// acquire-load the head before reading a slot. The full check (head - tail
// == CAP, monotonic u32 wraparound-safe) guarantees a producer never
// overwrites an unread slot. One producer + one consumer per ring, by
// construction (the notification latch keeps the event ring's producer
// single).

// Try to push one event (audio thread). Full ring: drop the newest + count
// it (R-AUDIO-16's drop policy — never block, never grow).
static void push_event(DeviceSlot* d, uint32_t type, uint32_t value,
                       uint64_t a, uint64_t b)
{
    uint32_t h = atomic_load_explicit(&d->evt_head, memory_order_relaxed);
    uint32_t t = atomic_load_explicit(&d->evt_tail, memory_order_acquire);
    if (h - t == (uint32_t)ENG_AUDIO_DEVICE_EVT_CAP) {
        atomic_fetch_add_explicit(&d->events_dropped, 1, memory_order_relaxed);
        return;
    }
    EngAudioDeviceEvent* e = &d->evt_ring[h & (ENG_AUDIO_DEVICE_EVT_CAP - 1)];
    e->type = type;
    e->value = value;
    e->a = a;
    e->b = b;
    atomic_store_explicit(&d->evt_head, h + 1, memory_order_release);
}

// --- Command application (audio thread only) ---------------------------------------

// Apply one command to the internal mixer. eng_mix results are swallowed:
// the audio thread has nowhere to report them (that is what the flat event
// queue is for), and post_command already validated what it can. Unknown
// types cannot reach here (post validates).
static void apply_command(DeviceSlot* d, const EngAudioDeviceCommand* c)
{
    switch (c->type) {
    case ENG_AUDIO_CMD_SET_MASTER_GAIN:
        eng_mix_set_master_gain(d->mixer, c->gain);
        break;
    case ENG_AUDIO_CMD_SET_MASTER_MUTE:
        eng_mix_set_master_mute(d->mixer, c->flag);
        break;
    case ENG_AUDIO_CMD_SET_BUS_GAIN:
        eng_mix_set_bus_gain(d->mixer, c->bus, c->gain);
        break;
    case ENG_AUDIO_CMD_SET_BUS_MUTE:
        eng_mix_set_bus_mute(d->mixer, c->bus, c->flag);
        break;
    case ENG_AUDIO_CMD_SET_BUS_SOLO:
        eng_mix_set_bus_solo(d->mixer, c->bus, c->flag);
        break;
    case ENG_AUDIO_CMD_PLAY: {
        uint64_t voice = eng_mix_play(d->mixer, &c->spec);
        if (voice != 0) {
            // Spatial binding (M9-T3 c2): a spec carrying a spatial_id wires
            // the voice to that eng_spatial source. This runs on the audio
            // thread, so the binding write is worker-owned (eng_spatial's
            // threading model). A dead/foreign spatial_id fails the bind
            // silently (the result-swallowing convention above): the voice
            // plays DRY — the R-AUDIO-4 degradation — and never crashes.
            if (c->spec.spatial_id != 0)
                eng_spatial_bind_voice(c->spec.spatial_id, d->mixer, voice);
            push_event(d, ENG_AUDIO_DEVICE_EVENT_VOICE_PLAYED, 0,
                       c->request_id, voice);
        }
        break;
    }
    case ENG_AUDIO_CMD_STOP:
        eng_mix_stop(d->mixer, c->source);
        break;
    case ENG_AUDIO_CMD_ATTACH_SPATIAL: {
        // Pick the spatializer hook at this seam (M9-T3 c3): the phonon HRTF
        // hook when the backend is real (eng_spatial_phonon_attach creates
        // the phonon context + the shared HRTF HERE, on the audio worker —
        // iplHRTFCreate is expensive and not thread-safe, ADR-15 §5), and
        // eng_spatial's engine-pan hook otherwise (R-AUDIO-4's degradation —
        // a NO_BACKEND attach leaves the engine-pan path registered). Then
        // register it on the internal mixer and turn on the worker's spatial
        // pass. The block size is the device's frame size (== the HRTF block
        // the device path always feeds full blocks; the frame size was
        // validated against the hook's ceiling at attach-post time).
        // EngSpatialRenderFn and EngMixSpatialHook are identical signatures
        // (assignment-compatible in C, no cast — eng_spatial.h pins it). The
        // flag is set only if the registration took (attach-post time already
        // validated the frame size; this is defense in depth for a directly
        // posted command — the flag never claims an attach that did not land).
        EngSpatialRenderFn hook = eng_spatial_render_hook();
        if (eng_audio_backend() == ENG_AUDIO_BACKEND_PHONON &&
            eng_spatial_phonon_attach(d->sample_rate, d->frame_size) ==
                ENG_SPATIAL_PHONON_OK) {
            hook = eng_spatial_phonon_render_hook();
        }
        if (eng_mix_set_spatializer(d->mixer, hook, NULL,
                                    (uint32_t)d->frame_size) == ENG_MIX_OK)
            atomic_store_explicit(&d->spatial_attached, 1,
                                  memory_order_release);
        break;
    }
    default:
        break;  // unreachable: post_command validates the type
    }
}

// Drain every queued command (bounded: the ring cannot hold more than
// ENG_AUDIO_DEVICE_CMD_CAP, each application is O(1) mixer work).
static void drain_commands(DeviceSlot* d)
{
    uint32_t t = atomic_load_explicit(&d->cmd_tail, memory_order_relaxed);
    uint32_t h = atomic_load_explicit(&d->cmd_head, memory_order_acquire);
    if (t == h)
        return;
    uint32_t applied = 0;
    while (t != h) {
        apply_command(d, &d->cmd_ring[t & (ENG_AUDIO_DEVICE_CMD_CAP - 1)]);
        t++;
        applied++;
    }
    atomic_store_explicit(&d->cmd_tail, t, memory_order_release);
    atomic_fetch_add_explicit(&d->commands_applied, applied, memory_order_relaxed);
}

// Add the queued PCM lanes on top of the mixer output (audio thread), under
// the master gain/mute. Queued frames are consumed even while muted.
static void mix_pcm(DeviceSlot* d, float* out, uint32_t frames)
{
    float gain = 1.0f;
    int32_t muted = 0;
    eng_mix_get_master_gain(d->mixer, &gain);
    eng_mix_get_master_mute(d->mixer, &muted);
    if (muted)
        gain = 0.0f;
    for (int i = 0; i < ENG_AUDIO_DEVICE_PCM_LANES; i++) {
        PcmLane* l = &d->pcm[i];
        uint32_t t = atomic_load_explicit(&l->tail, memory_order_relaxed);
        uint32_t h = atomic_load_explicit(&l->head, memory_order_acquire);
        uint32_t n = h - t < frames ? h - t : frames;
        for (uint32_t f = 0; f < n; f++) {
            const float* in =
                &l->buf[2 * ((t + f) & (ENG_AUDIO_DEVICE_PCM_CAP - 1))];
            for (int c = 0; c < 2; c++) {
                float v = out[2 * f + c] + gain * in[c];
                out[2 * f + c] = v > 1.0f ? 1.0f : v < -1.0f ? -1.0f : v;
            }
        }
        atomic_store_explicit(&l->tail, t + n, memory_order_release);
    }
}

// --- miniaudio callbacks (audio thread / backend thread) ---------------------------

// The data callback: miniaudio's audio thread. Single caller of the mixer —
// drain commands, render, report. Never blocks, never allocates.
static void eng_audio_device_data_cb(ma_device* pDevice, void* pOutput,
                                     const void* pInput, ma_uint32 frameCount)
{
    DeviceSlot* d = (DeviceSlot*)pDevice->pUserData;
    (void)pInput;
    if (d == NULL)
        return;

    drain_commands(d);

    // The worker's spatial pass (M9-T3 c2): after the commands drained (a
    // PLAY may have bound a voice this very callback), before the render —
    // so this block renders against the freshest spatial state. eng_spatial_
    // update snapshots the main-thread-written state under the seqlock, syncs
    // each bound voice's gain/pitch from its source state (the control
    // surface), releases bindings whose voice has finished (one-shot
    // cleanup), and computes the hook's render state. The hook itself is
    // called per spatial voice inside eng_mix_render's two-phase render.
    if (atomic_load_explicit(&d->spatial_attached, memory_order_acquire))
        eng_spatial_update(d->mixer);

    // Render the internal mixer into the device buffer (interleaved f32,
    // frameCount * DEVICE_CHANNELS floats). send_out stays NULL until the
    // effect chain lands (M9-T4).
    eng_mix_render(d->mixer, (float*)pOutput, frameCount, NULL);
    mix_pcm(d, (float*)pOutput, frameCount);

    // Underrun reporting as a flat event: the mixer counts voices that ran
    // past their buffer; any increase since the last callback becomes one
    // event carrying the cumulative count.
    uint32_t u = eng_mix_underruns(d->mixer);
    if (u != d->underrun_seen) {
        d->underrun_seen = u;
        push_event(d, ENG_AUDIO_DEVICE_EVENT_UNDERRUN, u, 0, 0);
    }

    // Deliver a latched device notification (set by the notification
    // callback on a backend thread — this is the ring's single producer).
    uint32_t n = atomic_exchange_explicit(&d->notif_latch, 0,
                                          memory_order_acq_rel);
    if (n != 0) {
        push_event(d, ENG_AUDIO_DEVICE_EVENT_NOTIFICATION, n, 0, 0);
    }

    atomic_fetch_add_explicit(&d->frames_rendered, frameCount,
                              memory_order_relaxed);
}

// The notification callback: fires on a miniaudio BACKEND thread (device
// started/stopped/rerouted/interrupted), which is not the data thread — so
// it only latches the code (last-write-wins) and the data callback delivers
// it as an event. Notifications while stopped are latched for the next
// start (or dropped at uninit): best-effort diagnostics, by design.
static void eng_audio_device_notification_cb(const ma_device_notification* pNotification)
{
    if (pNotification == NULL || pNotification->pDevice == NULL)
        return;
    DeviceSlot* d = (DeviceSlot*)pNotification->pDevice->pUserData;
    if (d == NULL || !d->in_use)
        return;

    uint32_t code;
    switch (pNotification->type) {
    case ma_device_notification_type_started:            code = ENG_AUDIO_DEVICE_NOTIFICATION_STARTED; break;
    case ma_device_notification_type_stopped:            code = ENG_AUDIO_DEVICE_NOTIFICATION_STOPPED; break;
    case ma_device_notification_type_rerouted:           code = ENG_AUDIO_DEVICE_NOTIFICATION_REROUTED; break;
    case ma_device_notification_type_interruption_began: code = ENG_AUDIO_DEVICE_NOTIFICATION_INTERRUPTION_BEGAN; break;
    case ma_device_notification_type_interruption_ended: code = ENG_AUDIO_DEVICE_NOTIFICATION_INTERRUPTION_ENDED; break;
    case ma_device_notification_type_unlocked:           code = ENG_AUDIO_DEVICE_NOTIFICATION_UNLOCKED; break;
    default:                                             return;  // unknown: nothing to report
    }
    atomic_store_explicit(&d->notif_latch, code, memory_order_release);
}

// --- Lifecycle ------------------------------------------------------------------------

static void reset_slot(DeviceSlot* d)
{
    d->in_use = 0;
    d->mixer = 0;
    d->backend = ENG_AUDIO_DEVICE_BACKEND_NULL;
    d->state = ENG_AUDIO_DEVICE_STATE_STOPPED;
    d->sample_rate = 0;
    d->frame_size = 0;
    d->fallback_reason = NULL;
    d->underrun_seen = 0;
    atomic_store_explicit(&d->spatial_attached, 0, memory_order_relaxed);
    atomic_store_explicit(&d->frames_rendered, 0, memory_order_relaxed);
    atomic_store_explicit(&d->commands_applied, 0, memory_order_relaxed);
    atomic_store_explicit(&d->events_dropped, 0, memory_order_relaxed);
    atomic_store_explicit(&d->notif_latch, 0, memory_order_relaxed);
    atomic_store_explicit(&d->cmd_head, 0, memory_order_relaxed);
    atomic_store_explicit(&d->cmd_tail, 0, memory_order_relaxed);
    atomic_store_explicit(&d->evt_head, 0, memory_order_relaxed);
    atomic_store_explicit(&d->evt_tail, 0, memory_order_relaxed);
    for (int i = 0; i < ENG_AUDIO_DEVICE_PCM_LANES; i++) {
        d->pcm[i].buf = NULL;
        atomic_store_explicit(&d->pcm[i].head, 0, memory_order_relaxed);
        atomic_store_explicit(&d->pcm[i].tail, 0, memory_order_relaxed);
    }
}

static uint64_t device_init_impl(int32_t sample_rate, int32_t frame_size,
                                 int force_null)
{
    if (sample_rate < 0 || frame_size < 0) {
        set_error("eng_audio_device: negative sample_rate or frame_size");
        return 0;
    }
    int32_t rate = (sample_rate == 0) ? 48000 : sample_rate;
    int32_t frames = (frame_size == 0) ? 1024 : frame_size;

    int32_t slot = -1;
    for (int32_t i = 0; i < ENG_AUDIO_DEVICE_MAX; i++) {
        if (!g_devices[i].in_use) {
            slot = i;
            break;
        }
    }
    if (slot < 0) {
        set_error("eng_audio_device: device pool full");
        return 0;
    }
    DeviceSlot* d = &g_devices[slot];
    memset(d, 0, sizeof(*d));  // atomics included: all-zero is their init state

    // The internal mixer: stereo f32 at the device rate (the device's fixed
    // format — eng_mix renders exactly what the callback writes).
    d->mixer = eng_mix_init(rate, DEVICE_CHANNELS);
    if (d->mixer == 0) {
        snprintf(g_device_last_error, sizeof(g_device_last_error),
                 "eng_audio_device: mixer init failed: %s",
                 eng_mix_last_error());
        return 0;
    }
    d->sample_rate = rate;
    d->frame_size = frames;
    d->state = ENG_AUDIO_DEVICE_STATE_STOPPED;
    d->fallback_reason = "";

    ma_device_config cfg = ma_device_config_init(ma_device_type_playback);
    cfg.sampleRate = (ma_uint32)rate;
    cfg.periodSizeInFrames = (ma_uint32)frames;
    cfg.dataCallback = eng_audio_device_data_cb;
    cfg.notificationCallback = eng_audio_device_notification_cb;
    cfg.pUserData = d;
    cfg.playback.format = ma_format_f32;
    cfg.playback.channels = DEVICE_CHANNELS;

    ma_result r;
    if (force_null) {
        // The R-AUDIO-16 headless hook: the null backend only (it always
        // works — a timer thread delivering silence).
        ma_backend only_null = ma_backend_null;
        r = ma_device_init_ex(&only_null, 1, NULL, &cfg, &d->dev);
    } else {
        // The default chain: miniaudio's backend priority order with the
        // null backend last, so "no hardware" degrades to silence instead
        // of failing (R-AUDIO-13).
        r = ma_device_init_ex(NULL, 0, NULL, &cfg, &d->dev);
    }
    if (r != MA_SUCCESS) {
        snprintf(g_device_last_error, sizeof(g_device_last_error),
                 "eng_audio_device: device init failed: %s",
                 ma_result_description(r));
        eng_mix_shutdown(d->mixer);
        d->mixer = 0;
        return 0;
    }

    d->in_use = 1;
    // Which backend won: the context knows (ma_device_init_ex iterates
    // backends until one initializes; the context carries the winner).
    d->backend = (d->dev.pContext->backend == ma_backend_null)
                     ? ENG_AUDIO_DEVICE_BACKEND_NULL
                     : ENG_AUDIO_DEVICE_BACKEND_REAL;
    if (d->backend == ENG_AUDIO_DEVICE_BACKEND_NULL) {
        // The explicit degradation R-AUDIO-13 requires: a queryable reason
        // AND a logged error. The device still runs (timer-driven silence):
        // the mixer advances, streams report progress, underruns count.
        d->fallback_reason = force_null ? FORCED_NULL_MSG : FALLBACK_NULL_MSG;
        fprintf(stderr, "[audio] %s\n", d->fallback_reason);
    }
    return make_handle((uint32_t)slot);
}

uint64_t eng_audio_device_init(int32_t sample_rate, int32_t frame_size)
{
    return device_init_impl(sample_rate, frame_size, 0);
}

uint64_t eng_audio_device_init_null(int32_t sample_rate, int32_t frame_size)
{
    return device_init_impl(sample_rate, frame_size, 1);
}

void eng_audio_device_uninit(uint64_t dev)
{
    DeviceSlot* d = get_device(dev);
    if (d == NULL)
        return;  // idempotent for dead handles, silent

    if (d->state == ENG_AUDIO_DEVICE_STATE_RUNNING) {
        ma_device_stop(&d->dev);
        d->state = ENG_AUDIO_DEVICE_STATE_STOPPED;
    }
    // Joins the audio thread (the null backend is synchronous at the device
    // layer): after this returns, no callback runs again — safe to shut the
    // mixer down.
    ma_device_uninit(&d->dev);
    eng_mix_shutdown(d->mixer);
    for (int i = 0; i < ENG_AUDIO_DEVICE_PCM_LANES; i++)
        free(d->pcm[i].buf);
    reset_slot(d);
}

int32_t eng_audio_device_start(uint64_t dev)
{
    DeviceSlot* d = get_device(dev);
    if (d == NULL) {
        set_error("eng_audio_device_start: invalid device handle");
        return ENG_AUDIO_DEVICE_ERR_BAD_ARG;
    }
    if (d->state == ENG_AUDIO_DEVICE_STATE_RUNNING)
        return ENG_AUDIO_DEVICE_OK;  // idempotent

    ma_result r = ma_device_start(&d->dev);
    if (r != MA_SUCCESS) {
        snprintf(g_device_last_error, sizeof(g_device_last_error),
                 "eng_audio_device_start: %s", ma_result_description(r));
        return ENG_AUDIO_DEVICE_ERR_INIT;
    }
    d->state = ENG_AUDIO_DEVICE_STATE_RUNNING;
    set_error("");
    return ENG_AUDIO_DEVICE_OK;
}

int32_t eng_audio_device_stop(uint64_t dev)
{
    DeviceSlot* d = get_device(dev);
    if (d == NULL) {
        set_error("eng_audio_device_stop: invalid device handle");
        return ENG_AUDIO_DEVICE_ERR_BAD_ARG;
    }
    if (d->state == ENG_AUDIO_DEVICE_STATE_STOPPED)
        return ENG_AUDIO_DEVICE_OK;  // idempotent

    ma_result r = ma_device_stop(&d->dev);
    d->state = ENG_AUDIO_DEVICE_STATE_STOPPED;  // intent recorded either way
    if (r != MA_SUCCESS) {
        snprintf(g_device_last_error, sizeof(g_device_last_error),
                 "eng_audio_device_stop: %s", ma_result_description(r));
        return ENG_AUDIO_DEVICE_ERR_INIT;
    }
    set_error("");
    return ENG_AUDIO_DEVICE_OK;
}

// --- Queries ------------------------------------------------------------------------

int32_t eng_audio_device_backend(uint64_t dev)
{
    DeviceSlot* d = get_device(dev);
    return d ? d->backend : 0;  // 0 = neither REAL nor NULL: dead handle
}

int32_t eng_audio_device_state(uint64_t dev)
{
    DeviceSlot* d = get_device(dev);
    return d ? d->state : 0;
}

uint64_t eng_audio_device_mixer(uint64_t dev)
{
    DeviceSlot* d = get_device(dev);
    return d ? d->mixer : 0;
}

int32_t eng_audio_device_sample_rate(uint64_t dev)
{
    DeviceSlot* d = get_device(dev);
    return d ? d->sample_rate : 0;
}

int32_t eng_audio_device_channels(uint64_t dev)
{
    DeviceSlot* d = get_device(dev);
    return d ? DEVICE_CHANNELS : 0;
}

int32_t eng_audio_device_frame_size(uint64_t dev)
{
    DeviceSlot* d = get_device(dev);
    return d ? d->frame_size : 0;
}

uint64_t eng_audio_device_frames_rendered(uint64_t dev)
{
    DeviceSlot* d = get_device(dev);
    return d ? atomic_load_explicit(&d->frames_rendered, memory_order_relaxed) : 0;
}

uint64_t eng_audio_device_commands_applied(uint64_t dev)
{
    DeviceSlot* d = get_device(dev);
    return d ? atomic_load_explicit(&d->commands_applied, memory_order_relaxed) : 0;
}

uint64_t eng_audio_device_events_dropped(uint64_t dev)
{
    DeviceSlot* d = get_device(dev);
    return d ? atomic_load_explicit(&d->events_dropped, memory_order_relaxed) : 0;
}

const char* eng_audio_device_fallback_reason(uint64_t dev)
{
    DeviceSlot* d = get_device(dev);
    return (d && d->fallback_reason) ? d->fallback_reason : "";
}

// --- Spatialization (M9-T3 c2) ---------------------------------------------------------

int32_t eng_audio_device_attach_spatial(uint64_t dev)
{
    DeviceSlot* d = get_device(dev);
    if (d == NULL) {
        set_error("eng_audio_device_attach_spatial: invalid device handle");
        return ENG_AUDIO_DEVICE_ERR_BAD_ARG;
    }
    // The hook's block ceiling applies HERE (init accepts any positive frame
    // size): a device period larger than the block limit could never feed the
    // hook, so the attach fails clean at the source rather than posting a
    // command the audio thread would have to reject (and swallow).
    if (d->frame_size > ENG_MIX_SPATIAL_MAX_BLOCK) {
        snprintf(g_device_last_error, sizeof(g_device_last_error),
                 "eng_audio_device_attach_spatial: device frame size %d "
                 "exceeds the spatial hook block limit (%d)",
                 d->frame_size, ENG_MIX_SPATIAL_MAX_BLOCK);
        return ENG_AUDIO_DEVICE_ERR_BAD_ARG;
    }
    EngAudioDeviceCommand c;
    memset(&c, 0, sizeof(c));
    c.type = ENG_AUDIO_CMD_ATTACH_SPATIAL;
    return eng_audio_device_post_command(dev, &c);
}

int32_t eng_audio_device_spatial_attached(uint64_t dev)
{
    DeviceSlot* d = get_device(dev);
    if (d == NULL)
        return 0;
    return atomic_load_explicit(&d->spatial_attached, memory_order_acquire)
               ? 1
               : 0;
}

// --- Playback convenience (M9-T3 c4) ---------------------------------------------

int32_t eng_audio_device_play_clip(uint64_t dev, uint64_t request_id,
                                   uint64_t clip, float gain, float pitch,
                                   int32_t loop, uint64_t spatial_id)
{
    DeviceSlot* d = get_device(dev);
    if (d == NULL) {
        set_error("eng_audio_device_play_clip: invalid device handle");
        return ENG_AUDIO_DEVICE_ERR_BAD_ARG;
    }
    // Resolve the clip HERE (main thread): the clip table is main-thread
    // state (the worker never touches eng_stream — this is the first
    // eng_stream wiring in this module, and it stays on the posting side),
    // and the samples pointer must never cross into Goose. The spec rides
    // the ring BY VALUE; the worker plays from the engine-owned clip PCM
    // (eng_mix's contract: the buffer outlives the voice — the clip owns
    // it until eng_clip_free).
    const float* samples = eng_clip_samples(clip);
    uint64_t frames = eng_clip_frames(clip);
    uint32_t channels = eng_clip_channels(clip);
    if (samples == NULL || frames == 0 || channels == 0) {
        set_error("eng_audio_device_play_clip: dead or empty clip handle");
        return ENG_AUDIO_DEVICE_ERR_BAD_ARG;
    }
    EngAudioDeviceCommand c;
    memset(&c, 0, sizeof(c));
    c.type = ENG_AUDIO_CMD_PLAY;
    c.request_id = request_id;
    c.spec.samples = samples;
    c.spec.frames = (uint32_t)frames;
    c.spec.channels = channels;
    c.spec.gain = gain;
    c.spec.pitch = pitch;
    c.spec.loop = (uint8_t)(loop != 0);  // any non-zero loops the whole clip
    c.spec.spatial_id = spatial_id;
    return eng_audio_device_post_command(dev, &c);
}

int32_t eng_audio_device_stop_voice(uint64_t dev, uint64_t voice)
{
    DeviceSlot* d = get_device(dev);
    if (d == NULL) {
        set_error("eng_audio_device_stop_voice: invalid device handle");
        return ENG_AUDIO_DEVICE_ERR_BAD_ARG;
    }
    EngAudioDeviceCommand c;
    memset(&c, 0, sizeof(c));
    c.type = ENG_AUDIO_CMD_STOP;
    c.source = voice;
    return eng_audio_device_post_command(dev, &c);
}

// --- PCM push ------------------------------------------------------------------------

int32_t eng_audio_device_push_pcm(uint64_t dev, uint32_t lane,
                                  EngF32Slice stereo)
{
    DeviceSlot* d = get_device(dev);
    if (d == NULL || lane >= ENG_AUDIO_DEVICE_PCM_LANES ||
        stereo.data == NULL || stereo.len <= 0 || stereo.len % 2 != 0) {
        set_error("eng_audio_device_push_pcm: bad device, lane, or block");
        return ENG_AUDIO_DEVICE_ERR_BAD_ARG;
    }
    PcmLane* l = &d->pcm[lane];
    uint32_t h = atomic_load_explicit(&l->head, memory_order_relaxed);
    uint32_t t = atomic_load_explicit(&l->tail, memory_order_acquire);
    int64_t frames = stereo.len / 2;
    if (frames > (int64_t)(ENG_AUDIO_DEVICE_PCM_CAP - (h - t))) {
        set_error("eng_audio_device_push_pcm: lane full");
        return ENG_AUDIO_DEVICE_ERR_FULL;
    }
    if (l->buf == NULL) {
        l->buf = (float*)malloc(sizeof(float) * 2 * ENG_AUDIO_DEVICE_PCM_CAP);
        if (l->buf == NULL) {
            set_error("eng_audio_device_push_pcm: out of memory");
            return ENG_AUDIO_DEVICE_ERR_INIT;
        }
    }
    for (int64_t f = 0; f < frames; f++) {
        float* o = &l->buf[2 * ((h + (uint32_t)f) &
                                (ENG_AUDIO_DEVICE_PCM_CAP - 1))];
        o[0] = stereo.data[f];
        o[1] = stereo.data[frames + f];
    }
    atomic_store_explicit(&l->head, h + (uint32_t)frames, memory_order_release);
    return ENG_AUDIO_DEVICE_OK;
}

int32_t eng_audio_device_pcm_queued(uint64_t dev, uint32_t lane)
{
    DeviceSlot* d = get_device(dev);
    if (d == NULL || lane >= ENG_AUDIO_DEVICE_PCM_LANES)
        return 0;
    return (int32_t)(
        atomic_load_explicit(&d->pcm[lane].head, memory_order_relaxed) -
        atomic_load_explicit(&d->pcm[lane].tail, memory_order_acquire));
}

// --- Mixer control convenience (M9-T6) ----------------------------------------------

// Master/bus level writes ride the command ring (the header's threading
// note — the mixer is read-only from outside the audio thread): each
// wrapper builds and posts its ENG_AUDIO_CMD_SET_* command; the audio
// thread applies it on the next data callback. The bus range rule lives
// in ONE place — post_command's validation (a bad bus is ERR_BAD_ARG at
// post time, never swallowed by the ring) — so the bus wrappers only add
// the device-handle check and let post_command own the index rule.
int32_t eng_audio_device_set_master_gain(uint64_t dev, float gain)
{
    DeviceSlot* d = get_device(dev);
    if (d == NULL) {
        set_error("eng_audio_device_set_master_gain: invalid device handle");
        return ENG_AUDIO_DEVICE_ERR_BAD_ARG;
    }
    EngAudioDeviceCommand c;
    memset(&c, 0, sizeof(c));
    c.type = ENG_AUDIO_CMD_SET_MASTER_GAIN;
    c.gain = gain;
    return eng_audio_device_post_command(dev, &c);
}

int32_t eng_audio_device_set_master_mute(uint64_t dev, int32_t muted)
{
    DeviceSlot* d = get_device(dev);
    if (d == NULL) {
        set_error("eng_audio_device_set_master_mute: invalid device handle");
        return ENG_AUDIO_DEVICE_ERR_BAD_ARG;
    }
    EngAudioDeviceCommand c;
    memset(&c, 0, sizeof(c));
    c.type = ENG_AUDIO_CMD_SET_MASTER_MUTE;
    c.flag = muted;
    return eng_audio_device_post_command(dev, &c);
}

int32_t eng_audio_device_set_bus_gain(uint64_t dev, uint32_t bus, float gain)
{
    DeviceSlot* d = get_device(dev);
    if (d == NULL) {
        set_error("eng_audio_device_set_bus_gain: invalid device handle");
        return ENG_AUDIO_DEVICE_ERR_BAD_ARG;
    }
    EngAudioDeviceCommand c;
    memset(&c, 0, sizeof(c));
    c.type = ENG_AUDIO_CMD_SET_BUS_GAIN;
    c.bus = bus;
    c.gain = gain;
    return eng_audio_device_post_command(dev, &c);
}

int32_t eng_audio_device_set_bus_mute(uint64_t dev, uint32_t bus,
                                      int32_t muted)
{
    DeviceSlot* d = get_device(dev);
    if (d == NULL) {
        set_error("eng_audio_device_set_bus_mute: invalid device handle");
        return ENG_AUDIO_DEVICE_ERR_BAD_ARG;
    }
    EngAudioDeviceCommand c;
    memset(&c, 0, sizeof(c));
    c.type = ENG_AUDIO_CMD_SET_BUS_MUTE;
    c.bus = bus;
    c.flag = muted;
    return eng_audio_device_post_command(dev, &c);
}

int32_t eng_audio_device_set_bus_solo(uint64_t dev, uint32_t bus,
                                      int32_t solo)
{
    DeviceSlot* d = get_device(dev);
    if (d == NULL) {
        set_error("eng_audio_device_set_bus_solo: invalid device handle");
        return ENG_AUDIO_DEVICE_ERR_BAD_ARG;
    }
    EngAudioDeviceCommand c;
    memset(&c, 0, sizeof(c));
    c.type = ENG_AUDIO_CMD_SET_BUS_SOLO;
    c.bus = bus;
    c.flag = solo;
    return eng_audio_device_post_command(dev, &c);
}

// --- Flat queues ---------------------------------------------------------------------

int32_t eng_audio_device_post_command(uint64_t dev,
                                      const EngAudioDeviceCommand* cmd)
{
    DeviceSlot* d = get_device(dev);
    if (d == NULL) {
        set_error("eng_audio_device_post_command: invalid device handle");
        return ENG_AUDIO_DEVICE_ERR_BAD_ARG;
    }
    if (cmd == NULL) {
        set_error("eng_audio_device_post_command: null command");
        return ENG_AUDIO_DEVICE_ERR_BAD_ARG;
    }
    // Validate what validation can be done here (the audio thread swallows
    // eng_mix results — catching caller bugs at the source is the flat ABI's
    // price, and the price is worth it).
    switch (cmd->type) {
    case ENG_AUDIO_CMD_SET_MASTER_GAIN:
    case ENG_AUDIO_CMD_SET_MASTER_MUTE:
    case ENG_AUDIO_CMD_PLAY:
    case ENG_AUDIO_CMD_STOP:
    case ENG_AUDIO_CMD_ATTACH_SPATIAL:
        break;
    case ENG_AUDIO_CMD_SET_BUS_GAIN:
    case ENG_AUDIO_CMD_SET_BUS_MUTE:
    case ENG_AUDIO_CMD_SET_BUS_SOLO:
        if (cmd->bus == 0 || cmd->bus >= ENG_MIX_MAX_BUSES) {
            set_error("eng_audio_device_post_command: bus out of range (1..7)");
            return ENG_AUDIO_DEVICE_ERR_BAD_ARG;
        }
        break;
    default:
        set_error("eng_audio_device_post_command: unknown command type");
        return ENG_AUDIO_DEVICE_ERR_BAD_ARG;
    }

    uint32_t h = atomic_load_explicit(&d->cmd_head, memory_order_relaxed);
    uint32_t t = atomic_load_explicit(&d->cmd_tail, memory_order_acquire);
    if (h - t == (uint32_t)ENG_AUDIO_DEVICE_CMD_CAP) {
        set_error("eng_audio_device_post_command: command ring full");
        return ENG_AUDIO_DEVICE_ERR_FULL;  // never blocks: the caller decides
    }
    d->cmd_ring[h & (ENG_AUDIO_DEVICE_CMD_CAP - 1)] = *cmd;
    atomic_store_explicit(&d->cmd_head, h + 1, memory_order_release);
    set_error("");
    return ENG_AUDIO_DEVICE_OK;
}

int32_t eng_audio_device_poll_event(uint64_t dev, EngAudioDeviceEvent* out)
{
    DeviceSlot* d = get_device(dev);
    if (d == NULL) {
        set_error("eng_audio_device_poll_event: invalid device handle");
        return ENG_AUDIO_DEVICE_ERR_BAD_ARG;
    }
    if (out == NULL) {
        set_error("eng_audio_device_poll_event: null out");
        return ENG_AUDIO_DEVICE_ERR_BAD_ARG;
    }
    uint32_t t = atomic_load_explicit(&d->evt_tail, memory_order_relaxed);
    uint32_t h = atomic_load_explicit(&d->evt_head, memory_order_acquire);
    if (t == h)
        return 0;  // empty
    *out = d->evt_ring[t & (ENG_AUDIO_DEVICE_EVT_CAP - 1)];
    atomic_store_explicit(&d->evt_tail, t + 1, memory_order_release);
    return 1;
}
