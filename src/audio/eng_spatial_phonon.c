// Phonon HRTF spatializer hook (M9-T3 c3) — see eng_spatial_phonon.h for the
// full contract.
//
// The binaural render path over the eng_audio shim: a phonon context + ONE
// shared HRTF (created on the audio worker at attach — iplHRTFCreate is
// ~6-20 ms and not thread-safe, ADR-15 §5) + one binaural effect per
// eng_spatial source slot (created lazily, ~11 us each, reset when the slot
// takes a new voice). The hook reads eng_spatial's render view (direction /
// gain / voice — worker-local, same thread as the render), downmixes the
// dry block to mono, renders through phonon's overlap-add convolution (which
// hard-requires numSamples == frameSize — partial tails are zero-padded up
// to a block and the frames past frame_count are dropped; the voice is
// ending, and the engine-pan path has no tail at all), scales by the render
// view's distance x cone gain (eng_mix applies the voice gain on top), and
// returns stereo.
//
// This is the ONLY file in the spatial stack that may touch a phonon handle
// — eng_spatial stays the backend-free pure core, and the device's
// ATTACH_SPATIAL seam picks this hook vs. the engine-pan hook by
// eng_audio_backend(). Compiles in BOTH builds (no ENGINE_HAS_PHONON here:
// every phonon call goes through the eng_audio C ABI, whose fallback stubs
// return ENG_AUDIO_STATUS_NO_BACKEND — but attach() never gets that far
// because it checks eng_audio_backend() first and returns
// ENG_SPATIAL_PHONON_NO_BACKEND, so the caller registers the engine-pan
// hook instead — R-AUDIO-4's degradation).
//
// Thread boundary: attach / the hook run on the audio worker (the device's
// command path / the data callback); detach runs after the worker joined
// (engine shutdown / test teardown). All module state is worker-local —
// no locks (the single-audio-worker model, ADR-15 §5) — with ONE documented
// exception: g_ctx is _Atomic, because eng_spatial_phonon_ctx() publishes it
// to the game thread (M9-T7 c2: the demo shares the attached phonon context
// with the propagation sim — the one-context contract, ADR-15, forbids a
// second eng_audio_init while this one is alive). The worker remains the
// only writer; the reader pairs with the device's spatial_attached
// release/acquire flag, and the load here is acquire for the standalone
// reader that never checks the flag.
#include "eng_spatial_phonon.h"

#include <stdatomic.h>
#include <stdio.h>
#include <string.h>

#include "eng_audio.h"
#include "eng_mix.h"  // ENG_MIX_SPATIAL_MAX_BLOCK (the scratch bound)
#include "eng_spatial.h"

// --- Error reporting (thread-local: attach runs on the audio worker) ----------------

static _Thread_local char g_phonon_last_error[256];

static void set_error(const char* msg)
{
    snprintf(g_phonon_last_error, sizeof(g_phonon_last_error), "%s",
             msg ? msg : "");
}

const char* eng_spatial_phonon_last_error(void)
{
    return g_phonon_last_error;
}

// Equal-power center (the eng_spatial.c constant — duplicated here because
// that one is module-static; the unbound passthrough must match the
// engine-pan hook's exactly).
#define PHONON_CENTER_GAIN 0.70710678f

// --- Module state (worker-local; attach/detach are the only writers — g_ctx
// is the documented cross-thread exception, read via eng_spatial_phonon_ctx)

static int32_t g_attached;
static int32_t g_sample_rate;
static int32_t g_frame_size;   // == the HRTF block == the registered block
// eng_audio context handle — _Atomic: the worker writes (attach/detach),
// the game thread reads via eng_spatial_phonon_ctx() (see the header
// comment's thread-boundary note).
static _Atomic uint64_t g_ctx;
static uint64_t g_hrtf;        // the shared HRTF handle

// Per-source-slot effect state (indexed slot - 1, ENG_SPATIAL_MAX_SOURCES):
// the lazily created binaural effect + the voice it was last reset for.
static uint64_t g_fx[ENG_SPATIAL_MAX_SOURCES];
static uint64_t g_voice[ENG_SPATIAL_MAX_SOURCES];
static uint64_t g_source[ENG_SPATIAL_MAX_SOURCES];

// Render scratch (worker-local, hook-only): the mono downmix + the stereo
// render target. Bounded by ENG_MIX_SPATIAL_MAX_BLOCK (attach validates the
// frame size against it), so the statics never overflow.
static float g_mono[ENG_MIX_SPATIAL_MAX_BLOCK];
static float g_stereo[ENG_MIX_SPATIAL_MAX_BLOCK * 2];

// --- Lifecycle -----------------------------------------------------------------------

int32_t eng_spatial_phonon_attach(int32_t sample_rate, int32_t frame_size)
{
    if (g_attached) {
        // Idempotent for the same rate/frame (the device's attach is
        // idempotent per device; two devices may share one spatializer).
        if (sample_rate == g_sample_rate && frame_size == g_frame_size)
            return ENG_SPATIAL_PHONON_OK;
        set_error("eng_spatial_phonon_attach: mismatched re-attach "
                  "(already attached at a different rate/frame size)");
        return ENG_SPATIAL_PHONON_ERR;
    }
    if (eng_audio_backend() != ENG_AUDIO_BACKEND_PHONON) {
        set_error("eng_spatial_phonon_attach: no phonon backend "
                  "(caller must fall back to the engine-pan hook, R-AUDIO-4)");
        return ENG_SPATIAL_PHONON_NO_BACKEND;
    }
    if (sample_rate <= 0 || frame_size <= 0 ||
        frame_size > ENG_MIX_SPATIAL_MAX_BLOCK) {
        set_error("eng_spatial_phonon_attach: bad sample rate or frame size");
        return ENG_SPATIAL_PHONON_ERR;
    }

    // The context + the shared HRTF — both on the audio worker (this runs
    // from the device's command path). iplHRTFCreate is the one expensive
    // call (~6-20 ms, once per process); everything after it is cheap.
    // The release store publishes the handle to eng_spatial_phonon_ctx()'s
    // acquire load (the device sets spatial_attached AFTER this returns —
    // the flag pair is the primary handoff; the atomic makes the standalone
    // read well-formed too).
    const uint64_t ctx = eng_audio_init(sample_rate, frame_size);
    atomic_store_explicit(&g_ctx, ctx, memory_order_release);
    if (ctx == 0) {
        set_error("eng_spatial_phonon_attach: eng_audio_init failed");
        return ENG_SPATIAL_PHONON_ERR;
    }
    g_hrtf = eng_audio_hrtf_create(ctx, sample_rate, frame_size);
    if (g_hrtf == 0) {
        eng_audio_shutdown(ctx);
        atomic_store_explicit(&g_ctx, 0, memory_order_release);
        set_error("eng_spatial_phonon_attach: shared HRTF creation failed");
        return ENG_SPATIAL_PHONON_ERR;
    }

    g_sample_rate = sample_rate;
    g_frame_size = frame_size;
    g_attached = 1;
    set_error("");
    return ENG_SPATIAL_PHONON_OK;
}

void eng_spatial_phonon_detach(void)
{
    if (!g_attached)
        return;  // idempotent
    // Refcount order: every per-voice effect before the shared HRTF, the
    // HRTF before the context (eng_audio.h's destroy contracts).
    for (int32_t i = 0; i < ENG_SPATIAL_MAX_SOURCES; i++) {
        if (g_fx[i] != 0) {
            eng_audio_binaural_destroy(g_fx[i]);
            g_fx[i] = 0;
            g_voice[i] = 0;
            g_source[i] = 0;
        }
    }
    eng_audio_hrtf_destroy(g_hrtf);
    g_hrtf = 0;
    eng_audio_shutdown(atomic_load_explicit(&g_ctx, memory_order_relaxed));
    atomic_store_explicit(&g_ctx, 0, memory_order_release);
    g_sample_rate = 0;
    g_frame_size = 0;
    g_attached = 0;
}

int32_t eng_spatial_phonon_attached(void)
{
    return g_attached;
}

uint64_t eng_spatial_phonon_ctx(void)
{
    // Acquire: pairs with attach's release store (the device's
    // spatial_attached flag is the primary handoff; this stands alone for
    // a reader that never checks the flag). 0 = never attached / detached
    // / no phonon backend — callers needing the propagation surface must
    // treat 0 as "no context" (the demo degrades to audible-core only).
    return atomic_load_explicit(&g_ctx, memory_order_acquire);
}

// --- The render hook -------------------------------------------------------------------

static uint32_t phonon_render_hook(void* user, uint64_t spatial_id,
                                   const float* dry, uint32_t dry_channels,
                                   uint32_t frame_count, float* wet,
                                   uint32_t wet_capacity)
{
    (void)user;
    if (!g_attached)
        return 0;  // defense in depth: the caller must not have registered us
    if (frame_count == 0 || dry_channels == 0 ||
        wet_capacity < frame_count * 2u)
        return 0;

    // STEREO output mode: the engine's equal-power pan (the same hook the
    // fallback path registers — delegation, not duplication).
    if (eng_spatial_output_mode() == ENG_SPATIAL_OUTPUT_STEREO) {
        const EngSpatialRenderFn pan = eng_spatial_render_hook();
        return pan(user, spatial_id, dry, dry_channels, frame_count, wet,
                   wet_capacity);
    }

    EngSpatialRenderView v;
    if (eng_spatial_render_view(spatial_id, &v) != ENG_SPATIAL_OK)
        return 0;  // dead/foreign spatial_id: silence (the engine-pan hook
                    // bounds-checks the same way)

    if (v.unbound) {
        // Graceful centered passthrough — identical to the engine-pan hook
        // (the audio content is still valid; only the spatial info is gone).
        for (uint32_t f = 0; f < frame_count; f++) {
            const float* src = dry + (size_t)f * dry_channels;
            float m = 0.0f;
            for (uint32_t c = 0; c < dry_channels; c++)
                m += src[c];
            m /= (float)dry_channels;
            wet[(size_t)f * 2] = m * PHONON_CENTER_GAIN;
            wet[(size_t)f * 2 + 1] = m * PHONON_CENTER_GAIN;
        }
        return 2;
    }

    if (!v.active || v.gain <= 0.0f)
        return 0;  // silent (disabled, finished, or fully attenuated)

    // The slot is valid (render_view resolved type, liveness and generation).
    const uint32_t idx = (uint32_t)(spatial_id & 0xFFFFFFu) - 1u;

    // Per-voice effect lifecycle: a new voice on this slot (the view's voice
    // changed) resets the effect's convolution state; the first use creates
    // it (~11 us against the shared HRTF). A creation failure is silence for
    // this block (R-AUDIO-16's drop policy: never block, never crash).
    if (g_fx[idx] == 0 || g_voice[idx] != v.voice ||
        g_source[idx] != spatial_id) {
        if (g_fx[idx] == 0) {
            // Worker-local read of the atomic (the worker is the only
            // writer — relaxed is enough for the same-thread case).
            g_fx[idx] = eng_audio_binaural_create(
                atomic_load_explicit(&g_ctx, memory_order_relaxed),
                g_sample_rate, g_frame_size, g_hrtf);
            if (g_fx[idx] == 0)
                return 0;
        } else {
            eng_audio_binaural_reset(g_fx[idx]);
        }
        g_voice[idx] = v.voice;
        g_source[idx] = spatial_id;
    }

    // Direction: the render view's listener-space vector (phonon convention
    // (d.right, d.up, -d.forward), z+ behind the listener). Zero (coincident
    // position / 2D mode — no meaningful direction) renders front-center.
    float dir[3];
    if (v.direction[0] == 0.0f && v.direction[1] == 0.0f &&
        v.direction[2] == 0.0f) {
        dir[0] = 0.0f;
        dir[1] = 0.0f;
        dir[2] = -1.0f;
    } else {
        dir[0] = v.direction[0];
        dir[1] = v.direction[1];
        dir[2] = v.direction[2];
    }

    // Render in exact blocks (phonon's overlap-add hard requirement):
    // downmix the dry chunk to mono, zero-pad a partial tail up to the
    // block, render, then emit only the real frames scaled by the render
    // view's gain. The convolution tail past the block boundary is dropped
    // (eng_spatial.h's hook contract — the voice is ending).
    const uint32_t fs = (uint32_t)g_frame_size;
    uint32_t done = 0;
    while (done < frame_count) {
        const uint32_t clen =
            frame_count - done < fs ? frame_count - done : fs;
        for (uint32_t k = 0; k < clen; k++) {
            const float* src = dry + (size_t)(done + k) * dry_channels;
            float m = 0.0f;
            for (uint32_t c = 0; c < dry_channels; c++)
                m += src[c];
            g_mono[k] = m / (float)dry_channels;
        }
        for (uint32_t k = clen; k < fs; k++)
            g_mono[k] = 0.0f;  // pad the partial tail to a full block

        const uint64_t st = eng_audio_binaural_render(
            g_fx[idx], (EngF32Slice){ dir, 3 }, 1.0f,
            (EngF32Slice){ g_mono, (int64_t)fs },
            (EngF32SliceMut){ g_stereo, (int64_t)fs * 2 });
        if (st != ENG_AUDIO_STATUS_OK)
            return 0;  // shim error: silence this block (drop policy)

        // The shim renders PLANAR (L plane, then R plane — eng_audio.h's
        // convention); the hook's wet is interleaved.
        for (uint32_t k = 0; k < clen; k++) {
            wet[(size_t)(done + k) * 2] = g_stereo[k] * v.gain;
            wet[(size_t)(done + k) * 2 + 1] = g_stereo[fs + k] * v.gain;
        }
        done += clen;
    }
    return 2;
}

EngSpatialRenderFn eng_spatial_phonon_render_hook(void)
{
    return phonon_render_hook;
}
