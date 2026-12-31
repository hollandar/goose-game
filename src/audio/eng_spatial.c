// Sources, listener & 3D spatialization (M9-T3) — see eng_spatial.h for the
// full contract.
//
// Pure, synchronous, allocation-free: the source/listener pools are static
// arrays of compile-time bounds, the math is plain f32 on a worker-local
// snapshot, and no path mallocs, blocks, or touches a device or a phonon
// handle directly. That is what makes the spatialization headless-testable
// to the exact sample (the engine-pan fallback is an EXACT golden, R-AUDIO-4)
// and safe to drive from a real-time audio callback (R-AUDIO-13).
//
// Thread boundary (R-AUDIO-13's "flat snapshots at thread boundaries"):
//   * `state` (the transform / cone / gain / pitch block) is written by the
//     MAIN thread under a per-slot seqlock (an _Atomic uint32_t version + plain
//     fields — the VS2022-proven integer-atomic shape the device rings use;
//     no _Atomic float). The audio worker's eng_spatial_update() snapshots
//     every live slot under version validation into a worker-local buffer;
//     the render hook reads ONLY that buffer, so a torn or mid-write read
//     retries (bounded), never corrupts.
//   * `in_use` (slot liveness) is written by the main thread (create/destroy)
//     and read by the worker — an _Atomic int32_t so the worker never sees a
//     torn liveness flag. A destroy concurrent with an in-flight worker pass
//     is benign: the slot re-validates on the next pass (at worst one frame
//     of stale render state).
//   * Bindings (bound/mixer/voice) are WORKER-owned while the slot is LIVE:
//     the device's command path creates them (apply_command runs on the
//     audio worker) and eng_spatial_update() releases finished ones. The
//     main thread NEVER writes a live slot's binding (destroy only flips
//     in_use — a main-thread write racing the worker's bind/unbind would be
//     a data race, nightly #17). A FREE slot's binding is dead data the
//     worker never reads (update's in_use gate runs before the snapshot),
//     so create owns its initialisation: a fresh occupant starts unbound
//     even when the previous one was destroyed while bound. A main-thread
//     bind is only safe when the worker is not running (headless tests /
//     before the device starts).
//   * g_snap / g_render are worker-only (update writes, the hook reads — the
//     same thread). g_active_listener and g_output_mode cross the boundary as
//     atomics (main writes, worker reads).
#include "eng_spatial.h"

#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>

#include "eng_mix.h"

// --- Error reporting (thread-local: the worker pass runs on the audio thread) ----

static _Thread_local char g_spatial_last_error[256];

static void set_error(const char* msg)
{
    snprintf(g_spatial_last_error, sizeof(g_spatial_last_error), "%s",
             msg ? msg : "");
}

const char* eng_spatial_last_error(void)
{
    return g_spatial_last_error;
}

// --- Handle convention -----------------------------------------------------------

#define SPATIAL_T_SOURCE   4  // source handles (device=3, mix=1/2, stream=1/2)
#define SPATIAL_T_LISTENER 5  // listener handles

// Per-slot generations (handle validation — nightly #17, the eng_mix
// g_source_gen shape): kept OUTSIDE the pools because create initialises
// slot fields (and eng_spatial_reset memsets the pools); bumped (8-bit
// wrap) at every create, so the generation changes exactly when the
// slot's occupant changes. _Atomic because create writes (main thread)
// while bind_voice/update read (audio worker) CONCURRENTLY — eng_mix's
// plain array is safe only because eng_mix is single-caller by contract;
// eng_spatial is explicitly concurrent (R-AUDIO-13).
static _Atomic uint32_t g_source_gen[ENG_SPATIAL_MAX_SOURCES];
static _Atomic uint32_t g_listener_gen[ENG_SPATIAL_MAX_LISTENERS];

// Source/listener handle: (type << 32) | (gen8 << 24) | (slot + 1) — the
// eng_mix voice-handle shape (nightly #16/#17): the generation owns bits
// 24..31, so a handle from a previous life of a recycled slot never
// resolves. The 8-bit wrap is the same documented heuristic as eng_mix: a
// stale handle would have to outlive 256 reuses of the SAME slot to alias
// (a pathological window — the handle dies with the source in every
// normal flow).
static uint64_t make_handle(int32_t type, uint32_t slot, uint32_t gen)
{
    return ((uint64_t)type << 32) | ((uint64_t)(gen & 0xFFu) << 24) |
           (uint64_t)(slot + 1);
}

// Equal-power center (L = R = cos/sin(pi/4)): the same total power as mono at
// full scale on one channel, and the exact center of the pan curve below.
#define CENTER_GAIN 0.70710678f

// --- Pools ------------------------------------------------------------------------

typedef struct {
    _Atomic int32_t in_use;
    _Atomic uint32_t version;    // seqlock (covers `state`)
    EngSpatialSourceState state; // main thread writes, worker reads
    // Binding (worker-thread only — the device command path + update()):
    int32_t  bound;
    uint64_t mixer;
    uint64_t voice;
} SpatialSource;

typedef struct {
    _Atomic int32_t in_use;
    _Atomic uint32_t version;    // seqlock (covers `state`)
    EngSpatialListenerState state; // main thread writes, worker reads
} SpatialListener;

static SpatialSource g_sources[ENG_SPATIAL_MAX_SOURCES];
static SpatialListener g_listeners[ENG_SPATIAL_MAX_LISTENERS];
static _Atomic uint64_t g_active_listener;       // handle, 0 = none
static _Atomic int32_t g_output_mode = ENG_SPATIAL_OUTPUT_BINAURAL;

// Resolve a source handle to its slot (validating type + liveness +
// generation).
static SpatialSource* get_source(uint64_t handle)
{
    uint32_t slot = (uint32_t)(handle & 0xFFFFFFu);  // gen owns bits 24..31
    if (slot == 0 || slot > (uint32_t)ENG_SPATIAL_MAX_SOURCES)
        return NULL;
    if ((int32_t)(handle >> 32) != SPATIAL_T_SOURCE)
        return NULL;
    // Liveness FIRST (acquire): a slot that reads in_use == 1 has passed
    // create's release store, so the generation load below is the CURRENT
    // occupant's (create's gen store is sequenced before its in_use
    // release; the acquire pairs with it).
    if (!atomic_load_explicit(&g_sources[slot - 1].in_use,
                              memory_order_acquire))
        return NULL;
    // Generation check (the eng_mix get_source shape, nightly #17): a
    // handle from a previous life of this slot never resolves — the slot
    // now belongs to a different occupant, so a stale handle can never
    // reach source_set/bind_voice/a second destroy.
    if ((uint32_t)((handle >> 24) & 0xFFu)
            != atomic_load_explicit(&g_source_gen[slot - 1],
                                    memory_order_relaxed))
        return NULL;
    return &g_sources[slot - 1];
}

static SpatialListener* get_listener(uint64_t handle)
{
    uint32_t slot = (uint32_t)(handle & 0xFFFFFFu);  // gen owns bits 24..31
    if (slot == 0 || slot > (uint32_t)ENG_SPATIAL_MAX_LISTENERS)
        return NULL;
    if ((int32_t)(handle >> 32) != SPATIAL_T_LISTENER)
        return NULL;
    // Liveness first (acquire), then generation — the get_source shape
    // (nightly #17).
    if (!atomic_load_explicit(&g_listeners[slot - 1].in_use,
                              memory_order_acquire))
        return NULL;
    if ((uint32_t)((handle >> 24) & 0xFFu)
            != atomic_load_explicit(&g_listener_gen[slot - 1],
                                    memory_order_relaxed))
        return NULL;
    return &g_listeners[slot - 1];
}

// --- Seqlock helpers (single writer = main thread; reader = audio worker) --------

static void src_write_begin(SpatialSource* s)
{
    atomic_fetch_add_explicit(&s->version, 1, memory_order_relaxed);  // -> odd
}
static void src_write_end(SpatialSource* s)
{
    atomic_fetch_add_explicit(&s->version, 1, memory_order_release);  // -> even
}
static void lis_write_begin(SpatialListener* l)
{
    atomic_fetch_add_explicit(&l->version, 1, memory_order_relaxed);
}
static void lis_write_end(SpatialListener* l)
{
    atomic_fetch_add_explicit(&l->version, 1, memory_order_release);
}

// Snapshot one source slot under version validation. The `state` block is
// main-thread-written and version-checked; bound/mixer/voice are worker-owned
// (stable while the worker runs, so copied as-is). Returns 1 on a consistent
// copy, 0 if the slot stayed in flux past the retry budget (the caller then
// treats it as inactive — bounded, never corrupt).
#define SPATIAL_SNAP_RETRIES 8

static int32_t snap_source(const SpatialSource* s,
                           EngSpatialSourceState* out_state,
                           int32_t* out_bound, uint64_t* out_mixer,
                           uint64_t* out_voice)
{
    for (int32_t attempt = 0; attempt < SPATIAL_SNAP_RETRIES; attempt++) {
        uint32_t v1 = atomic_load_explicit(&s->version, memory_order_acquire);
        if (v1 & 1u)
            continue;  // a write is in flight; retry
        *out_state = s->state;
        *out_bound = s->bound;
        *out_mixer = s->mixer;
        *out_voice = s->voice;
        uint32_t v2 = atomic_load_explicit(&s->version, memory_order_acquire);
        if (v1 == v2)
            return 1;  // consistent
    }
    return 0;  // still in flux: treat as inactive this pass
}

static int32_t snap_listener(const SpatialListener* l,
                             EngSpatialListenerState* out)
{
    for (int32_t attempt = 0; attempt < SPATIAL_SNAP_RETRIES; attempt++) {
        uint32_t v1 = atomic_load_explicit(&l->version, memory_order_acquire);
        if (v1 & 1u)
            continue;
        *out = l->state;
        uint32_t v2 = atomic_load_explicit(&l->version, memory_order_acquire);
        if (v1 == v2)
            return 1;
    }
    return 0;
}

// --- Worker-local snapshot + render state (audio thread only) ----------------------

typedef struct {
    int32_t in_use;
    EngSpatialSourceState state;
    int32_t bound;
    uint64_t mixer;
    uint64_t voice;
} SnapSource;

typedef struct {
    int32_t has_listener;
    EngSpatialListenerState listener;
    SnapSource sources[ENG_SPATIAL_MAX_SOURCES];
} EngSpatialSnapshot;

static EngSpatialSnapshot g_snap;  // worker-local (single audio thread)

// Per-source render state the hook reads (computed by eng_spatial_update;
// EngSpatialRenderView in eng_spatial.h — the phonon HRTF hook reads it
// through eng_spatial_render_view, M9-T3 c3).
static EngSpatialRenderView g_render[ENG_SPATIAL_MAX_SOURCES];

// --- Spatial math (pure, deterministic; the engine-pan goldens pin these) --------

static float vec_len3(const float* v)
{
    return sqrtf(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
}

// OpenAL-style inverse-clamped distance attenuation. max_distance <= 0
// disables attenuation (full gain everywhere — the fresh-source default).
static float dist_atten(float d, float min_d, float max_d)
{
    if (max_d <= 0.0f)
        return 1.0f;
    if (d <= min_d)
        return 1.0f;
    if (d >= max_d)
        return 0.0f;
    return min_d / d;
}

// Cone gain: smoothstep interpolation from inner->outer angle to outer_gain.
// Omni (full gain) when the cone axis is zero-length or both angles are 0.
static float cone_gain(const float* fwd, const float* to_listener,
                       float inner, float outer, float outer_gain)
{
    float fl = vec_len3(fwd);
    if (fl < 1e-6f || (inner <= 0.0f && outer <= 0.0f))
        return 1.0f;  // omni
    if (outer <= inner)
        outer = inner + 1e-4f;  // degenerate cone -> a hard edge
    float f[3] = { fwd[0] / fl, fwd[1] / fl, fwd[2] / fl };
    float tl = vec_len3(to_listener);
    if (tl < 1e-6f)
        return 1.0f;  // coincident: no meaningful angle
    float dot = (f[0] * to_listener[0] + f[1] * to_listener[1] +
                 f[2] * to_listener[2]) / tl;
    if (dot > 1.0f)
        dot = 1.0f;
    if (dot < -1.0f)
        dot = -1.0f;
    float angle = acosf(dot);
    if (angle <= inner)
        return 1.0f;
    if (angle >= outer)
        return outer_gain;
    float t = (angle - inner) / (outer - inner);
    float s = t * t * (3.0f - 2.0f * t);  // smoothstep
    return 1.0f + (outer_gain - 1.0f) * s;
}

// Doppler factor = (c - v_l.u) / (c - v_s.u), u the source->listener unit
// vector, clamped [0.25, 4]. Coincident positions -> 1.0 (no shift).
static float doppler_factor(const float* spos, const float* svel,
                            const float* lpos, const float* lvel)
{
    float u[3] = { lpos[0] - spos[0], lpos[1] - spos[1], lpos[2] - spos[2] };
    float ul = vec_len3(u);
    if (ul < 1e-6f)
        return 1.0f;
    u[0] /= ul;
    u[1] /= ul;
    u[2] /= ul;
    float vs = svel[0] * u[0] + svel[1] * u[1] + svel[2] * u[2];
    float vl = lvel[0] * u[0] + lvel[1] * u[1] + lvel[2] * u[2];
    const float c = ENG_SPATIAL_SPEED_OF_SOUND;
    float denom = c - vs;
    if (denom < 1.0f)
        denom = 1.0f;  // guard a source at/above Mach 1 toward the listener
    float factor = (c - vl) / denom;
    if (factor < 0.25f)
        factor = 0.25f;
    if (factor > 4.0f)
        factor = 4.0f;
    return factor;
}

// Equal-power stereo pan from the listener-space direction d (listener ->
// source, world). phi = atan2(d.right, d.forward) clamped to the front
// hemisphere; theta = (p+1) * pi/4; L = cos, R = sin. right = cross(fwd, up).
static void pan_gains(const float* d, const float* forward, const float* up,
                      float* out_l, float* out_r)
{
    float right[3] = {
        forward[1] * up[2] - forward[2] * up[1],
        forward[2] * up[0] - forward[0] * up[2],
        forward[0] * up[1] - forward[1] * up[0],
    };
    float df = d[0] * forward[0] + d[1] * forward[1] + d[2] * forward[2];
    float dr = d[0] * right[0] + d[1] * right[1] + d[2] * right[2];
    const float HALF_PI = 1.5707963267948966f;
    const float QUARTER_PI = 0.7853981633974483f;
    float phi = atan2f(dr, df);
    if (phi > HALF_PI)
        phi = HALF_PI;  // behind-listener clamps to the nearest side
    if (phi < -HALF_PI)
        phi = -HALF_PI;
    float p = phi / HALF_PI;             // -1 (left) .. +1 (right)
    float theta = (p + 1.0f) * QUARTER_PI;
    *out_l = cosf(theta);
    *out_r = sinf(theta);
}

// --- Lifecycle: listeners ----------------------------------------------------------

uint64_t eng_spatial_listener_create(void)
{
    int32_t slot = -1;
    for (int32_t i = 0; i < ENG_SPATIAL_MAX_LISTENERS; i++) {
        if (!atomic_load_explicit(&g_listeners[i].in_use,
                                  memory_order_relaxed)) {
            slot = i;
            break;
        }
    }
    if (slot < 0) {
        set_error("eng_spatial_listener_create: pool full");
        return 0;
    }
    SpatialListener* l = &g_listeners[slot];
    // Fresh generation for this slot: every handle from a previous life
    // of it stops resolving (get_listener's gen check — nightly #17).
    const uint32_t gen =
        (atomic_load_explicit(&g_listener_gen[slot], memory_order_relaxed)
             + 1u) & 0xFFu;
    atomic_store_explicit(&g_listener_gen[slot], gen, memory_order_relaxed);
    memset(&l->state, 0, sizeof(l->state));  // state only — never the atomics
    // At the origin looking down -z with +y up (the camera's yaw-0 axes).
    l->state.forward[2] = -1.0f;
    l->state.up[1] = 1.0f;
    atomic_init(&l->version, 0);
    // in_use = 1 (release) AFTER the state is fully written + the gen
    // stored, so a worker that acquires in_use == 1 sees a complete,
    // consistent slot (the gen store included).
    atomic_store_explicit(&l->in_use, 1, memory_order_release);
    return make_handle(SPATIAL_T_LISTENER, (uint32_t)slot, gen);
}

void eng_spatial_listener_destroy(uint64_t listener)
{
    uint32_t slot = (uint32_t)(listener & 0xFFFFFFu);  // gen owns bits 24..31
    if (slot == 0 || slot > (uint32_t)ENG_SPATIAL_MAX_LISTENERS)
        return;
    if ((int32_t)(listener >> 32) != SPATIAL_T_LISTENER)
        return;
    SpatialListener* l = &g_listeners[slot - 1];
    if (!atomic_load_explicit(&l->in_use, memory_order_relaxed))
        return;
    // Generation check (nightly #17): a stale handle's slot may belong to
    // a DIFFERENT live listener — a stale destroy must not kill it. And
    // because the handle carries the generation, the active-listener
    // comparison below then also fails to match: a stale destroy never
    // clears the new occupant's selection (exactly right).
    if ((uint32_t)((listener >> 24) & 0xFFu)
            != atomic_load_explicit(&g_listener_gen[slot - 1],
                                    memory_order_relaxed))
        return;
    lis_write_begin(l);
    atomic_store_explicit(&l->in_use, 0, memory_order_relaxed);
    lis_write_end(l);
    uint64_t active = atomic_load_explicit(&g_active_listener,
                                           memory_order_relaxed);
    if (active == listener)
        atomic_store_explicit(&g_active_listener, 0, memory_order_release);
}

int32_t eng_spatial_listener_set(uint64_t listener,
                                 const EngSpatialListenerState* state)
{
    SpatialListener* l = get_listener(listener);
    if (!l || !state) {
        set_error("eng_spatial_listener_set: bad handle or null state");
        return ENG_SPATIAL_ERR_BAD_ARG;
    }
    lis_write_begin(l);
    l->state = *state;
    lis_write_end(l);
    return ENG_SPATIAL_OK;
}

int32_t eng_spatial_listener_get(uint64_t listener,
                                 EngSpatialListenerState* out)
{
    SpatialListener* l = get_listener(listener);
    if (!l || !out) {
        set_error("eng_spatial_listener_get: bad handle or null out");
        return ENG_SPATIAL_ERR_BAD_ARG;
    }
    *out = l->state;
    return ENG_SPATIAL_OK;
}

int32_t eng_spatial_set_active_listener(uint64_t listener)
{
    if (!get_listener(listener)) {
        set_error("eng_spatial_set_active_listener: bad handle");
        return ENG_SPATIAL_ERR_BAD_ARG;
    }
    atomic_store_explicit(&g_active_listener, listener, memory_order_release);
    return ENG_SPATIAL_OK;
}

void eng_spatial_clear_active_listener(void)
{
    atomic_store_explicit(&g_active_listener, 0, memory_order_release);
}

uint64_t eng_spatial_active_listener(void)
{
    return atomic_load_explicit(&g_active_listener, memory_order_acquire);
}

// --- Lifecycle: sources --------------------------------------------------------------

uint64_t eng_spatial_source_create(void)
{
    int32_t slot = -1;
    for (int32_t i = 0; i < ENG_SPATIAL_MAX_SOURCES; i++) {
        if (!atomic_load_explicit(&g_sources[i].in_use,
                                  memory_order_relaxed)) {
            slot = i;
            break;
        }
    }
    if (slot < 0) {
        set_error("eng_spatial_source_create: pool full");
        return 0;
    }
    SpatialSource* s = &g_sources[slot];
    // Fresh generation for this slot: every handle from a previous life
    // of it stops resolving (get_source's gen check — nightly #17).
    const uint32_t gen =
        (atomic_load_explicit(&g_source_gen[slot], memory_order_relaxed)
             + 1u) & 0xFFu;
    atomic_store_explicit(&g_source_gen[slot], gen, memory_order_relaxed);
    // Initialise the slot's fields INDIVIDUALLY — never a whole-slot
    // memset (nightly #17): in_use/version are atomics, and a plain
    // memset would reset them non-atomically while the worker may be
    // loading in_use. The slot is FREE here (in_use == 0 — that is why
    // it was picked), and the worker never reads a free slot's fields
    // (update's in_use gate runs before the snapshot), so these plain
    // writes race with nothing.
    // The binding (bound/mixer/voice) is worker-owned while the slot is
    // live; a free slot's binding is dead data the worker never reads,
    // and create owns it here — a fresh occupant starts unbound even
    // when the previous one was destroyed while bound (destroy no
    // longer writes it: a main-thread write racing the worker's
    // bind/unbind would be a data race).
    s->bound = 0;
    s->mixer = 0;
    s->voice = 0;
    memset(&s->state, 0, sizeof(s->state));  // state only — never the atomics
    // Fresh defaults: enabled, 3D, at the origin, omni, unity gain/pitch,
    // attenuation OFF (full gain until the game sets max_distance).
    s->state.gain = 1.0f;
    s->state.pitch = 1.0f;
    s->state.mode = ENG_SPATIAL_MODE_3D;
    s->state.enabled = 1;
    s->state.min_distance = 1.0f;
    s->state.max_distance = 0.0f;  // 0 = attenuation disabled
    atomic_init(&s->version, 0);
    // in_use = 1 (release) AFTER the state + binding + generation are
    // fully written, so a worker that acquires in_use == 1 sees a
    // complete, consistent slot — the gen store above included (the
    // acquire pairs with this release).
    atomic_store_explicit(&s->in_use, 1, memory_order_release);
    return make_handle(SPATIAL_T_SOURCE, (uint32_t)slot, gen);
}

void eng_spatial_source_destroy(uint64_t source)
{
    uint32_t slot = (uint32_t)(source & 0xFFFFFFu);  // gen owns bits 24..31
    if (slot == 0 || slot > (uint32_t)ENG_SPATIAL_MAX_SOURCES)
        return;
    if ((int32_t)(source >> 32) != SPATIAL_T_SOURCE)
        return;
    SpatialSource* s = &g_sources[slot - 1];
    if (!atomic_load_explicit(&s->in_use, memory_order_relaxed))
        return;
    // Generation check (nightly #17): a stale handle's slot may belong
    // to a DIFFERENT live source — destroying through the stale handle
    // would kill it. Stale handles are silent no-ops (the destroy-family
    // convention).
    if ((uint32_t)((source >> 24) & 0xFFu)
            != atomic_load_explicit(&g_source_gen[slot - 1],
                                    memory_order_relaxed))
        return;
    // ONLY the liveness flag flips (inside the seqlock so a snapshot in
    // flight validates). The binding is NOT touched (nightly #17):
    // bound/mixer/voice are worker-owned while the slot is live, and a
    // main-thread write racing the worker's bind/unbind is a data race.
    // The stale binding on the free slot is dead data — the worker never
    // reads a free slot's fields, and the next create overwrites them
    // before in_use goes back to 1.
    src_write_begin(s);
    atomic_store_explicit(&s->in_use, 0, memory_order_relaxed);
    src_write_end(s);
}

int32_t eng_spatial_source_set(uint64_t source,
                               const EngSpatialSourceState* state)
{
    SpatialSource* s = get_source(source);
    if (!s || !state) {
        set_error("eng_spatial_source_set: bad handle or null state");
        return ENG_SPATIAL_ERR_BAD_ARG;
    }
    EngSpatialSourceState v = *state;
    // Sanitize into the documented domain.
    if (v.pitch <= 0.0f)
        v.pitch = 1.0f;
    if (v.gain < 0.0f)
        v.gain = 0.0f;
    if (v.inner_angle < 0.0f)
        v.inner_angle = 0.0f;
    if (v.outer_angle < v.inner_angle)
        v.outer_angle = v.inner_angle;
    if (v.outer_gain < 0.0f)
        v.outer_gain = 0.0f;
    if (v.outer_gain > 1.0f)
        v.outer_gain = 1.0f;
    if (v.min_distance < 0.0f)
        v.min_distance = 0.0f;
    // max_distance <= 0 means "attenuation off"; otherwise keep it strictly
    // above min_distance so the range is never zero-width.
    if (v.max_distance > 0.0f && v.max_distance <= v.min_distance)
        v.max_distance = v.min_distance + 1e-3f;
    v.mode = v.mode == ENG_SPATIAL_MODE_2D ? ENG_SPATIAL_MODE_2D
                                           : ENG_SPATIAL_MODE_3D;
    src_write_begin(s);
    s->state = v;
    src_write_end(s);
    return ENG_SPATIAL_OK;
}

int32_t eng_spatial_source_get(uint64_t source, EngSpatialSourceState* out)
{
    SpatialSource* s = get_source(source);
    if (!s || !out) {
        set_error("eng_spatial_source_get: bad handle or null out");
        return ENG_SPATIAL_ERR_BAD_ARG;
    }
    *out = s->state;
    return ENG_SPATIAL_OK;
}

// --- Output mode -----------------------------------------------------------------------

void eng_spatial_set_output_mode(int32_t mode)
{
    atomic_store_explicit(&g_output_mode,
                          mode == ENG_SPATIAL_OUTPUT_STEREO
                              ? ENG_SPATIAL_OUTPUT_STEREO
                              : ENG_SPATIAL_OUTPUT_BINAURAL,
                          memory_order_release);
}

int32_t eng_spatial_output_mode(void)
{
    return atomic_load_explicit(&g_output_mode, memory_order_acquire);
}

// --- Voice binding ----------------------------------------------------------------------

int32_t eng_spatial_bind_voice(uint64_t source, uint64_t mixer,
                               uint64_t voice)
{
    SpatialSource* s = get_source(source);
    if (!s || mixer == 0 || voice == 0) {
        set_error("eng_spatial_bind_voice: bad source/mixer/voice");
        return ENG_SPATIAL_ERR_BAD_ARG;
    }
    // Worker-thread state: the device command path is the only writer in a
    // running engine (headless tests are single-threaded).
    s->bound = 1;
    s->mixer = mixer;
    s->voice = voice;
    return ENG_SPATIAL_OK;
}

void eng_spatial_unbind_voice(uint64_t source)
{
    SpatialSource* s = get_source(source);
    if (!s)
        return;
    s->bound = 0;
    s->mixer = 0;
    s->voice = 0;
}

int32_t eng_spatial_source_bound(uint64_t source)
{
    SpatialSource* s = get_source(source);
    return (s && s->bound) ? 1 : 0;
}

// --- The per-frame worker pass ------------------------------------------------------------

uint32_t eng_spatial_update(uint64_t mixer)
{
    (void)mixer;  // bindings carry their own mixer; the param documents intent

    // 1. Snapshot the active listener (if any).
    memset(&g_snap, 0, sizeof(g_snap));
    uint64_t active = atomic_load_explicit(&g_active_listener,
                                           memory_order_acquire);
    SpatialListener* al = active ? get_listener(active) : NULL;
    if (al) {
        EngSpatialListenerState ls;
        if (snap_listener(al, &ls)) {
            g_snap.has_listener = 1;
            g_snap.listener = ls;
        }
    }

    // 2. Snapshot every live source + its binding; drop bindings whose voice
    //    has finished (one-shot cleanup); sync gain/pitch + render state.
    uint32_t active_binds = 0;
    for (int32_t i = 0; i < ENG_SPATIAL_MAX_SOURCES; i++) {
        SpatialSource* s = &g_sources[i];
        EngSpatialRenderView* r = &g_render[i];
        r->active = 0;
        r->unbound = 0;
        r->voice = 0;
        if (!atomic_load_explicit(&s->in_use, memory_order_acquire))
            continue;
        SnapSource* snap = &g_snap.sources[i];
        if (!snap_source(s, &snap->state, &snap->bound, &snap->mixer,
                         &snap->voice)) {
            continue;  // in flux past the retry budget: treat as inactive
        }
        snap->in_use = 1;
        if (!snap->bound) {
            r->unbound = 1;  // exists but no voice: the hook passes it through
            continue;
        }
        // One-shot cleanup: a finished (or stopped/dead) voice releases the
        // binding. Only an explicit eng_mix live (1) counts as live.
        if (eng_mix_source_active(snap->mixer, snap->voice) != 1) {
            s->bound = 0;  // worker-thread write: safe here
            s->mixer = 0;
            s->voice = 0;
            continue;
        }
        active_binds++;

        const EngSpatialSourceState* st = &snap->state;
        // Sync the voice gain from the source state (the component is the
        // control surface); a disabled source is silent (gain 0).
        const float vg = st->enabled ? st->gain : 0.0f;
        eng_mix_set_source_gain(snap->mixer, snap->voice, vg);
        if (vg <= 0.0f)
            continue;  // silent: no render state (the hook also returns 0)

        float factor = 1.0f;  // Doppler (1 = no shift: 2D / no listener)
        if (st->mode == ENG_SPATIAL_MODE_3D && g_snap.has_listener) {
            // 3D against the active listener.
            const EngSpatialListenerState* L = &g_snap.listener;
            float d[3] = { st->pos[0] - L->pos[0], st->pos[1] - L->pos[1],
                           st->pos[2] - L->pos[2] };  // listener -> source
            float dist = vec_len3(d);

            float atten = dist_atten(dist, st->min_distance, st->max_distance);
            float to_listener[3] = { -d[0], -d[1], -d[2] };  // source -> listener
            float cone = cone_gain(st->fwd, to_listener, st->inner_angle,
                                   st->outer_angle, st->outer_gain);
            r->gain = atten * cone;

            factor = doppler_factor(st->pos, st->vel, L->pos, L->vel);

            if (dist > 1e-6f) {
                float du[3] = { d[0] / dist, d[1] / dist, d[2] / dist };
                pan_gains(du, L->forward, L->up, &r->pan_l, &r->pan_r);
                float right[3] = {
                    L->forward[1] * L->up[2] - L->forward[2] * L->up[1],
                    L->forward[2] * L->up[0] - L->forward[0] * L->up[2],
                    L->forward[0] * L->up[1] - L->forward[1] * L->up[0],
                };
                // phonon convention (verified against api_geometry.cpp):
                // (d.right, d.up, -(d.forward)); z+ is behind the listener.
                r->direction[0] = du[0] * right[0] + du[1] * right[1] +
                                  du[2] * right[2];
                r->direction[1] = du[0] * L->up[0] + du[1] * L->up[1] +
                                  du[2] * L->up[2];
                r->direction[2] = -(du[0] * L->forward[0] +
                                    du[1] * L->forward[1] +
                                    du[2] * L->forward[2]);
            } else {
                // Coincident: centered.
                r->pan_l = CENTER_GAIN;
                r->pan_r = CENTER_GAIN;
                r->direction[0] = r->direction[1] = r->direction[2] = 0.0f;
            }
        } else {
            // 2D (or no listener): centered, full gain, no Doppler.
            r->gain = 1.0f;
            r->pan_l = CENTER_GAIN;
            r->pan_r = CENTER_GAIN;
            r->direction[0] = r->direction[1] = r->direction[2] = 0.0f;
        }

        // Doppler-shift the voice pitch from the source's base pitch.
        eng_mix_set_source_pitch(snap->mixer, snap->voice, st->pitch * factor);
        r->active = 1;
        // The bound voice handle: the phonon HRTF hook resets its per-voice
        // binaural effect when this changes (a new voice on the same source).
        r->voice = snap->voice;
    }
    return active_binds;
}

// --- The render hook (engine-pan fallback; the phonon HRTF path layers on
// eng_audio through eng_spatial_phonon, M9-T3 c3) ------------------------------------

static uint32_t spatial_render_hook(void* user, uint64_t spatial_id,
                                    const float* dry, uint32_t dry_channels,
                                    uint32_t frame_count, float* wet,
                                    uint32_t wet_capacity)
{
    (void)user;
    if (frame_count == 0 || dry_channels == 0 ||
        wet_capacity < frame_count * 2u)
        return 0;
    uint32_t slot = (uint32_t)(spatial_id & 0xFFFFFFu);  // gen owns bits 24..31
    if (slot == 0 || slot > (uint32_t)ENG_SPATIAL_MAX_SOURCES)
        return 0;
    // Generation check (nightly #17): the voice may carry a handle from a
    // PREVIOUS life of this slot (source destroyed, slot recycled) —
    // spatializing it with the new occupant's render state would be wrong,
    // so a generation mismatch is silence (the same dead-handle policy the
    // phonon hook reaches through render_view's gen check).
    if ((uint32_t)((spatial_id >> 24) & 0xFFu)
            != atomic_load_explicit(&g_source_gen[slot - 1],
                                    memory_order_relaxed))
        return 0;
    const EngSpatialRenderView* r = &g_render[slot - 1];
    float gl, gr;
    if (r->unbound) {
        // Live source, never bound (no voice bound yet): graceful centered
        // passthrough (the audio content is still valid; only the spatial
        // info is missing). A DESTROYED source is silence instead: update()
        // zeroes the free slot's render entry (r->active = 0), so the
        // branch below returns 0 — the policy the phonon hook documents for
        // a dead spatial_id (eng_spatial_phonon.c).
        gl = CENTER_GAIN;
        gr = CENTER_GAIN;
    } else {
        if (!r->active || r->gain <= 0.0f)
            return 0;  // silent (disabled, finished, or fully attenuated)
        gl = r->pan_l * r->gain;
        gr = r->pan_r * r->gain;
    }
    for (uint32_t f = 0; f < frame_count; f++) {
        // Downmix the dry block frame to mono (spatial point sources are
        // mono/stereo; stereo is averaged — the HRTF path handles true
        // stereo in c3).
        const float* src = dry + (size_t)f * dry_channels;
        float m = 0.0f;
        for (uint32_t c = 0; c < dry_channels; c++)
            m += src[c];
        m /= (float)dry_channels;
        wet[(size_t)f * 2] = m * gl;
        wet[(size_t)f * 2 + 1] = m * gr;
    }
    return 2;
}

EngSpatialRenderFn eng_spatial_render_hook(void)
{
    return spatial_render_hook;
}

int32_t eng_spatial_render_view(uint64_t source, EngSpatialRenderView* out)
{
    if (!out) {
        set_error("eng_spatial_render_view: null out pointer");
        return ENG_SPATIAL_ERR_BAD_ARG;
    }
    SpatialSource* s = get_source(source);
    if (!s) {
        set_error("eng_spatial_render_view: invalid source handle");
        return ENG_SPATIAL_ERR_BAD_ARG;
    }
    // Worker-local read (the phonon hook runs on the same thread as the
    // update that filled g_render — no lock, no copy boundary). get_source
    // above validated type + liveness + generation (nightly #17), so the
    // slot belongs to the handle's current occupant.
    uint32_t slot = (uint32_t)(source & 0xFFFFFFu);  // gen owns bits 24..31
    *out = g_render[slot - 1];
    return ENG_SPATIAL_OK;
}

// --- Reset ----------------------------------------------------------------------------

void eng_spatial_reset(void)
{
    // The generation arrays are deliberately NOT zeroed: they are monotonic
    // per-slot counters, and zeroing them would let a pre-reset handle
    // alias onto the new occupant of a recycled slot (the generation would
    // wrap back to the stale handle's value). Pre-reset handles die through
    // in_use (every slot is freed here), not through the generations.
    memset(g_sources, 0, sizeof(g_sources));
    memset(g_listeners, 0, sizeof(g_listeners));
    memset(&g_snap, 0, sizeof(g_snap));
    memset(g_render, 0, sizeof(g_render));
    atomic_store_explicit(&g_active_listener, 0, memory_order_release);
    atomic_store_explicit(&g_output_mode, ENG_SPATIAL_OUTPUT_BINAURAL,
                          memory_order_release);
}
