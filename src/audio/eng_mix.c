// Fixed-size real-time mixer (M9-T2) — see eng_mix.h for the full contract.
//
// Pure, synchronous, allocation-free: mixer contexts and voices live in
// static pools of compile-time bounds, a voice references a caller-owned
// sample buffer, and the render path never mallocs, never blocks, and never
// calls into a device or a Goose callback. That is what makes the whole
// mixing graph headless-testable to the exact sample (R-AUDIO-16) and safe
// to drive from a real-time audio callback (R-AUDIO-13).
//
// Handle convention mirrors eng_audio.c: opaque u64s, (type << 32) |
// (slot + 1), 0 invalid. Mixers and voices are separate fixed tables; the
// type tag keeps a voice handle from ever resolving as a mixer.
// VOICE handles additionally carry an 8-bit slot generation in bits
// 24..31 (the slot keeps the low 24 bits — ENG_MIX_MAX_SOURCES is far
// below 2^24): a recycled slot issues a fresh generation, so a stale
// handle never resolves to the new voice that now occupies the slot (a
// stale eng_mix_stop is refused instead of killing the new voice — the
// nightly review's P2-1). Mixer handles keep the plain shape (gen 0).
#include "eng_mix.h"

#include <math.h>
#include <stdio.h>
#include <string.h>

// --- Error reporting (thread-local: the mixer runs on the audio worker) --------

static _Thread_local char g_mix_last_error[256];

static void set_error(const char* msg)
{
    snprintf(g_mix_last_error, sizeof(g_mix_last_error), "%s", msg ? msg : "");
}

const char* eng_mix_last_error(void)
{
    return g_mix_last_error;
}

// --- Fixed pools + handles ------------------------------------------------------

#define MIX_T_MIXER  1
#define MIX_T_SOURCE 2

typedef struct {
    float gain;
    uint8_t mute;
    uint8_t solo;
} MixBus;

typedef struct {
    int32_t  in_use;
    int32_t  sample_rate;
    int32_t  channels;       // output channel count (interleaved f32)
    float    master_gain;
    uint8_t  master_mute;
    MixBus   buses[ENG_MIX_MAX_BUSES];  // [0] = master
    uint32_t underruns;
    // Spatializer (M9-T3): NULL hook = the plain frame path (spatial voices
    // render dry); set = the two-phase render (frame pass + block pass).
    EngMixSpatialHook spatial_hook;
    void*    spatial_user;
    uint32_t spatial_block;  // hook block granularity (frames)
} MixMixer;

typedef struct {
    int32_t  in_use;
    int32_t  mixer_slot;     // index into g_mixers this voice belongs to
    // Caller-owned sample reference (the mixer never copies or frees it).
    const float* samples;
    uint32_t frames;
    uint32_t channels;
    // Playback state.
    double   pos;            // cursor, in source frames (fractional under
                             // pitch; DOUBLE so the cursor never stalls on a
                             // long clip — a float loses integer precision
                             // past 2^24 frames (~349 s at 48 kHz), the
                             // nightly review's P2-2)
    float    gain;
    float    pitch;
    uint8_t  bus;
    uint8_t  mute;
    uint8_t  pause;
    uint8_t  loop;
    uint8_t  finished;       // ran past the buffer (underrun) or stopped
    uint32_t loop_start;
    uint32_t loop_end;
    float    send;           // effect-send level 0..1
    uint64_t spatial_id;     // opaque spatializer id (0 = non-spatial voice)
} MixSource;

static MixMixer g_mixers[ENG_MIX_MAX_MIXERS];
static MixSource g_sources[ENG_MIX_MAX_SOURCES];

// Per-slot voice generations (handle validation — see the header
// comment). Kept OUTSIDE MixSource because eng_mix_play memsets the
// slot on acquisition; bumped (8-bit wrap) at every acquisition, so
// the generation changes exactly when the slot's occupant changes.
// The 8-bit wrap is a documented heuristic: a stale handle would have
// to be held across 256 reuses of the SAME slot to alias — a
// pathological window (the handle dies with the voice in every normal
// flow).
static uint32_t g_source_gen[ENG_MIX_MAX_SOURCES];

static uint64_t make_handle(int32_t type, uint32_t slot)
{
    return ((uint64_t)type << 32) | (uint64_t)(slot + 1);
}

// Voice handle: (MIX_T_SOURCE << 32) | (gen8 << 24) | (slot + 1).
static uint64_t make_source_handle(int32_t slot, uint32_t gen)
{
    return ((uint64_t)MIX_T_SOURCE << 32) |
           ((uint64_t)(gen & 0xFFu) << 24) |
           (uint64_t)(slot + 1);
}

// Resolve a handle to its slot, validating type + liveness (eng_audio's
// slot_get, per-table).
static MixMixer* get_mixer(uint64_t handle)
{
    uint32_t slot = (uint32_t)(handle & 0xFFFFFFFFu);
    if (slot == 0 || slot > (uint32_t)ENG_MIX_MAX_MIXERS)
        return NULL;
    if ((int32_t)(handle >> 32) != MIX_T_MIXER)
        return NULL;
    MixMixer* m = &g_mixers[slot - 1];
    return m->in_use ? m : NULL;
}

static MixSource* get_source(uint64_t handle)
{
    uint32_t slot = (uint32_t)(handle & 0xFFFFFFu);  // gen owns bits 24..31
    if (slot == 0 || slot > (uint32_t)ENG_MIX_MAX_SOURCES)
        return NULL;
    if ((int32_t)(handle >> 32) != MIX_T_SOURCE)
        return NULL;
    // Generation check: a handle from a previous life of this slot
    // (recycled after stop/shutdown/full-pool reclamation) never
    // resolves — the slot now belongs to a different voice.
    if ((uint32_t)((handle >> 24) & 0xFFu) != g_source_gen[slot - 1])
        return NULL;
    MixSource* s = &g_sources[slot - 1];
    return s->in_use ? s : NULL;
}

// Resolve a voice handle, validating it belongs to `mixer`.
static MixSource* get_source_of(uint64_t mixer, uint64_t source)
{
    MixMixer* m = get_mixer(mixer);
    if (!m)
        return NULL;
    MixSource* s = get_source(source);
    if (!s || s->mixer_slot != (int32_t)((uint32_t)(mixer & 0xFFFFFFFFu) - 1))
        return NULL;
    return s;
}

// --- Lifecycle -------------------------------------------------------------------

uint64_t eng_mix_init(int32_t sample_rate, int32_t channels)
{
    // 0 = "use the default" (the eng_audio_init convention); a negative
    // rate/channel count is a caller bug, not a default request — reject it.
    if (sample_rate < 0 || channels < 0) {
        set_error("eng_mix_init: negative sample rate or channel count");
        return 0;
    }
    int32_t sr = sample_rate > 0 ? sample_rate : 48000;
    int32_t ch = channels > 0 ? channels : 2;
    if (ch < 1 || ch > ENG_MIX_MAX_CHANNELS) {
        set_error("eng_mix_init: channel count out of range");
        return 0;
    }
    int32_t slot = -1;
    for (int32_t i = 0; i < ENG_MIX_MAX_MIXERS; i++) {
        if (!g_mixers[i].in_use) {
            slot = i;
            break;
        }
    }
    if (slot < 0) {
        set_error("eng_mix_init: mixer pool full");
        return 0;
    }
    MixMixer* m = &g_mixers[slot];
    memset(m, 0, sizeof(*m));
    m->in_use = 1;
    m->sample_rate = sr;
    m->channels = ch;
    m->master_gain = 1.0f;
    for (int32_t i = 0; i < ENG_MIX_MAX_BUSES; i++) {
        m->buses[i].gain = 1.0f;  // unity by default; bus 0 is the master
    }
    m->underruns = 0;
    return make_handle(MIX_T_MIXER, (uint32_t)slot);
}

void eng_mix_shutdown(uint64_t mixer)
{
    if (mixer == 0)
        return;
    uint32_t slot = (uint32_t)(mixer & 0xFFFFFFFFu);
    if (slot == 0 || slot > (uint32_t)ENG_MIX_MAX_MIXERS)
        return;
    if ((int32_t)(mixer >> 32) != MIX_T_MIXER)
        return;
    if (!g_mixers[slot - 1].in_use)
        return;
    g_mixers[slot - 1].in_use = 0;
    // Release every voice in this mixer so its slots are reusable.
    for (int32_t i = 0; i < ENG_MIX_MAX_SOURCES; i++) {
        if (g_sources[i].in_use && g_sources[i].mixer_slot == (int32_t)slot - 1)
            g_sources[i].in_use = 0;
    }
}

int32_t eng_mix_channels(uint64_t mixer)
{
    MixMixer* m = get_mixer(mixer);
    return m ? m->channels : 0;
}

// --- Voices ----------------------------------------------------------------------

uint64_t eng_mix_play(uint64_t mixer, const eng_mix_source_spec* spec)
{
    MixMixer* m = get_mixer(mixer);
    if (!m) {
        set_error("eng_mix_play: bad mixer handle");
        return 0;
    }
    if (!spec) {
        set_error("eng_mix_play: null spec");
        return 0;
    }
    if (!spec->samples) {
        set_error("eng_mix_play: null sample buffer");
        return 0;
    }
    if (spec->frames == 0) {
        set_error("eng_mix_play: zero-frame source");
        return 0;
    }
    if (spec->channels < 1 || spec->channels > ENG_MIX_MAX_CHANNELS) {
        set_error("eng_mix_play: channel count out of range");
        return 0;
    }
    if (spec->bus >= ENG_MIX_MAX_BUSES) {
        set_error("eng_mix_play: bus index out of range");
        return 0;
    }
    const float pitch = spec->pitch > 0.0f ? spec->pitch : 1.0f;
    const float gain = spec->gain < 0.0f ? 0.0f : spec->gain;
    float send = spec->send;
    if (send < 0.0f)
        send = 0.0f;
    if (send > 1.0f)
        send = 1.0f;
    uint8_t loop = spec->loop ? 1 : 0;
    uint32_t loop_start = spec->loop_start;
    uint32_t loop_end = spec->loop_end;
    if (loop) {
        if (loop_end == 0)
            loop_end = spec->frames;  // 0 = loop to the end of the buffer
        if (loop_start >= loop_end || loop_end > spec->frames) {
            set_error("eng_mix_play: invalid loop points "
                      "(need 0 <= loop_start < loop_end <= frames)");
            return 0;
        }
    }

    // Find a free voice slot; recycle a finished one if the pool is full
    // (bounded: the pool never grows, so this is the only reclamation path).
    int32_t slot = -1;
    for (int32_t i = 0; i < ENG_MIX_MAX_SOURCES; i++) {
        if (!g_sources[i].in_use) {
            slot = i;
            break;
        }
    }
    if (slot < 0) {
        for (int32_t i = 0; i < ENG_MIX_MAX_SOURCES; i++) {
            if (g_sources[i].in_use && g_sources[i].finished) {
                g_sources[i].in_use = 0;
                slot = i;
                break;
            }
        }
    }
    if (slot < 0) {
        set_error("eng_mix_play: voice pool full (ENG_MIX_MAX_SOURCES)");
        return 0;
    }

    // Fresh generation for this slot: every handle from a previous
    // life of it stops resolving (get_source's gen check).
    g_source_gen[slot] = (g_source_gen[slot] + 1u) & 0xFFu;

    MixSource* s = &g_sources[slot];
    memset(s, 0, sizeof(*s));
    s->in_use = 1;
    s->mixer_slot = (int32_t)((uint32_t)(mixer & 0xFFFFFFFFu) - 1);
    s->samples = spec->samples;
    s->frames = spec->frames;
    s->channels = spec->channels;
    s->pos = loop ? (double)loop_start : 0.0;
    s->gain = gain;
    s->pitch = pitch;
    s->bus = (uint8_t)spec->bus;
    s->loop = loop;
    s->loop_start = loop ? loop_start : 0;
    s->loop_end = loop ? loop_end : spec->frames;
    s->send = send;
    s->spatial_id = spec->spatial_id;  // carried opaquely to the spatial hook
    return make_source_handle(slot, g_source_gen[slot]);
}

int32_t eng_mix_stop(uint64_t mixer, uint64_t source)
{
    MixSource* s = get_source_of(mixer, source);
    if (!s) {
        set_error("eng_mix_stop: bad voice handle");
        return ENG_MIX_ERR_BAD_ARG;
    }
    s->in_use = 0;
    return ENG_MIX_OK;
}

int32_t eng_mix_source_active(uint64_t mixer, uint64_t source)
{
    MixSource* s = get_source_of(mixer, source);
    if (!s) {
        set_error("eng_mix_source_active: bad voice handle");
        return ENG_MIX_ERR_BAD_ARG;
    }
    return s->finished ? 0 : 1;
}

uint32_t eng_mix_active_sources(uint64_t mixer)
{
    MixMixer* m = get_mixer(mixer);
    if (!m)
        return 0;
    int32_t mslot = (int32_t)((uint32_t)(mixer & 0xFFFFFFFFu) - 1);
    uint32_t n = 0;
    for (int32_t i = 0; i < ENG_MIX_MAX_SOURCES; i++) {
        if (g_sources[i].in_use && g_sources[i].mixer_slot == mslot &&
            !g_sources[i].finished)
            n++;
    }
    return n;
}

uint32_t eng_mix_underruns(uint64_t mixer)
{
    MixMixer* m = get_mixer(mixer);
    return m ? m->underruns : 0;
}

int32_t eng_mix_reset_underruns(uint64_t mixer)
{
    MixMixer* m = get_mixer(mixer);
    if (!m) {
        set_error("eng_mix_reset_underruns: bad mixer handle");
        return ENG_MIX_ERR_BAD_ARG;
    }
    m->underruns = 0;
    return ENG_MIX_OK;
}

// --- Mixing helpers ----------------------------------------------------------------

// Add one source frame (src, c_src interleaved) into the output accumulator
// acc (c_out wide) scaled by gain, mapping channel layouts: mono is centered
// to every output channel, a multi-channel source into a mono output is
// averaged down, matched counts pass through, and anything else maps the
// leading min(c_src, c_out) channels (best effort; the common mono/stereo
// cases above are exact).
static void mix_frame(float* acc, uint32_t c_out, const float* src,
                      uint32_t c_src, float gain)
{
    if (c_src == 1) {
        const float v = src[0] * gain;
        for (uint32_t c = 0; c < c_out; c++)
            acc[c] += v;
    } else if (c_out == 1) {
        float sum = 0.0f;
        for (uint32_t s = 0; s < c_src; s++)
            sum += src[s];
        acc[0] += (sum / (float)c_src) * gain;
    } else if (c_src == c_out) {
        for (uint32_t c = 0; c < c_out; c++)
            acc[c] += src[c] * gain;
    } else {
        const uint32_t n = c_src < c_out ? c_src : c_out;
        for (uint32_t c = 0; c < n; c++)
            acc[c] += src[c] * gain;
    }
}

// Read one linearly-interpolated source frame at fractional position `pos`
// into out[0..channels-1]. Returns 1 on success; 0 when the voice is
// exhausted (not looping and pos has reached the end of the buffer). For a
// looping voice, pos is wrapped into [loop_start, loop_end) and the
// interpolation straddles the loop boundary.
static int32_t read_frame(const float* samples, uint32_t frames,
                          uint32_t channels, double pos, int32_t loop,
                          uint32_t loop_start, uint32_t loop_end, float* out)
{
    if (loop) {
        const double span = (double)(loop_end - loop_start);
        if (span <= 0.0)
            return 0;
        if (pos < (double)loop_start)
            pos = (double)loop_start;
        if (pos >= (double)loop_end)
            pos = (double)loop_start + fmod(pos - (double)loop_start, span);
    } else {
        if (pos < 0.0)
            pos = 0.0;
        if (pos >= (double)frames)
            return 0;  // exhausted -> underrun
    }
    uint32_t i0 = (uint32_t)pos;
    const float frac = (float)(pos - (double)i0);
    uint32_t i1 = i0 + 1;
    if (loop) {
        if (i0 >= loop_end)
            i0 = loop_start;
        if (i1 >= loop_end)
            i1 = loop_start;
    } else if (i1 >= frames) {
        i1 = frames - 1;  // clamp at the last frame
    }
    const float* a = samples + (size_t)i0 * channels;
    const float* b = samples + (size_t)i1 * channels;
    if (frac <= 0.0f) {
        for (uint32_t c = 0; c < channels; c++)
            out[c] = a[c];
    } else {
        for (uint32_t c = 0; c < channels; c++)
            out[c] = a[c] + (b[c] - a[c]) * frac;
    }
    return 1;
}

// --- Render ------------------------------------------------------------------------

// Static staging for the spatial block pass (M9-T3): bounded by the
// registered block size (<= ENG_MIX_SPATIAL_MAX_BLOCK) — never grows, never
// mallocs (R-AUDIO-16). The dry block is staged per voice per block; the wet
// block is the hook's stereo (or mono) output.
static float g_spatial_dry[ENG_MIX_SPATIAL_MAX_BLOCK * ENG_MIX_MAX_CHANNELS];
static float g_spatial_wet[ENG_MIX_SPATIAL_MAX_BLOCK * 2];

// Phase 1 of a render: the exact frame path (the pre-M9-T3 loop, statement
// for statement). With skip_spatial, voices carrying a spatial_id are left
// to the block pass (their cursors are owned there); otherwise they render
// dry like any voice — the no-hook degradation, and the path every pre-M9-T3
// golden exercises (skip_spatial = 0 changes nothing: bit-identical).
static void render_frame_pass(MixMixer* m, int32_t mslot, float* out,
                              uint32_t frame_count, float* send_out,
                              uint32_t ch, int32_t any_solo,
                              int32_t skip_spatial)
{
    for (uint32_t f = 0; f < frame_count; f++) {
        float acc[ENG_MIX_MAX_CHANNELS];
        float send_acc[ENG_MIX_MAX_CHANNELS];
        memset(acc, 0, sizeof(float) * ch);
        if (send_out)
            memset(send_acc, 0, sizeof(float) * ch);

        for (int32_t i = 0; i < ENG_MIX_MAX_SOURCES; i++) {
            MixSource* s = &g_sources[i];
            if (!s->in_use || s->mixer_slot != mslot || s->finished)
                continue;
            if (skip_spatial && s->spatial_id != 0)
                continue;  // spatial voice: the block pass owns its cursor
            if (s->pause)
                continue;  // paused: cursor frozen, contributes nothing

            float src_buf[ENG_MIX_MAX_CHANNELS];
            if (!read_frame(s->samples, s->frames, s->channels, s->pos,
                            (int32_t)s->loop, s->loop_start, s->loop_end,
                            src_buf)) {
                // Ran past the buffer: tail-cut to silence (R-AUDIO-16's
                // drop/tail-cut overrun policy — never block), report once.
                s->finished = 1;
                m->underruns++;
                continue;
            }
            // Advance the cursor (a mute keeps playback running; only pause
            // freezes). Wrap a looping cursor so it stays bounded.
            s->pos += s->pitch;
            if (s->loop) {
                const double span = (double)(s->loop_end - s->loop_start);
                if (span > 0.0 && s->pos >= (double)s->loop_end)
                    s->pos = (double)s->loop_start +
                              fmod(s->pos - (double)s->loop_start, span);
            }

            // Gate: source mute, master mute, bus mute, solo.
            if (s->mute)
                continue;
            if (m->master_mute)
                continue;  // master mute silences the mix (and the sends)
            const uint32_t b = s->bus;
            float bus_gain;
            if (b == 0) {
                bus_gain = 1.0f;  // master stage is applied at the output
            } else {
                if (m->buses[b].mute)
                    continue;
                if (any_solo && !m->buses[b].solo)
                    continue;  // soloed out
                bus_gain = m->buses[b].gain;
            }

            // Audible: accumulate the pre-master contribution, and the send
            // tap (the same contribution scaled by the send level).
            const float g = s->gain * bus_gain;
            mix_frame(acc, ch, src_buf, s->channels, g);
            if (send_out && s->send > 0.0f)
                mix_frame(send_acc, ch, src_buf, s->channels, g * s->send);
        }

        // Write the frame: master gain (0 when muted) on the dry path, the
        // send tap untouched by the master stage.
        const float mg = m->master_mute ? 0.0f : m->master_gain;
        float* dst = out + (size_t)f * ch;
        for (uint32_t c = 0; c < ch; c++)
            dst[c] = acc[c] * mg;
        if (send_out) {
            float* sdst = send_out + (size_t)f * ch;
            for (uint32_t c = 0; c < ch; c++)
                sdst[c] = send_acc[c];
        }
    }
}

// Phase 2 of a render (spatializer registered): the BLOCK pass. Each spatial
// voice is advanced in chunks of the registered block size, its dry frames
// staged, and the hook called once per chunk; the wet contribution is added
// on top of phase 1's output (which fully wrote `out`). Master gain applies
// per contribution; the send tap carries the wet signal (the spatialized
// contribution, pre-master, scaled by the send level — the same routing the
// frame pass gives the dry signal).
//
// Gating: the hook runs for every live, non-paused spatial voice (its HRTF /
// resampler state keeps advancing — "mute is silence, not a freeze", the
// same promise the frame pass makes for cursors); mute / master mute / bus
// mute / solo gate the CONTRIBUTION, exactly as in the frame pass. A voice
// exhausted mid-chunk contributes silence for the rest of it (tail-cut,
// reported once) — the chunk is simply shorter, which the hook contract
// allows (the last block of a render may be partial).
static void render_spatial_pass(MixMixer* m, int32_t mslot, float* out,
                                uint32_t frame_count, float* send_out,
                                uint32_t ch, int32_t any_solo)
{
    const uint32_t block = m->spatial_block;

    for (uint32_t cs = 0; cs < frame_count; cs += block) {
        const uint32_t clen =
            frame_count - cs < block ? frame_count - cs : block;
        for (int32_t i = 0; i < ENG_MIX_MAX_SOURCES; i++) {
            MixSource* s = &g_sources[i];
            if (!s->in_use || s->mixer_slot != mslot || s->finished)
                continue;
            if (s->spatial_id == 0)
                continue;  // non-spatial: phase 1 owns it
            if (s->pause)
                continue;  // paused: cursor frozen, hook state frozen

            // Stage this chunk's dry frames, advancing the cursor per frame
            // (identical math to the frame pass, including the loop wrap).
            uint32_t valid = 0;
            for (uint32_t k = 0; k < clen; k++) {
                float fb[ENG_MIX_MAX_CHANNELS];
                if (!read_frame(s->samples, s->frames, s->channels, s->pos,
                                (int32_t)s->loop, s->loop_start, s->loop_end,
                                fb)) {
                    s->finished = 1;
                    m->underruns++;
                    break;
                }
                s->pos += s->pitch;
                if (s->loop) {
                    const double span = (double)(s->loop_end - s->loop_start);
                    if (span > 0.0 && s->pos >= (double)s->loop_end)
                        s->pos = (double)s->loop_start +
                                  fmod(s->pos - (double)s->loop_start, span);
                }
                float* dst = g_spatial_dry + (size_t)valid * s->channels;
                for (uint32_t c = 0; c < s->channels; c++)
                    dst[c] = fb[c];
                valid++;
            }
            if (valid == 0)
                continue;  // exhausted at the chunk start

            // Gate (same order + meaning as the frame pass): the hook still
            // runs (its state keeps advancing), but a gated voice contributes
            // nothing to the output or the send.
            int32_t audible = 1;
            float bus_gain = 1.0f;
            if (s->mute || m->master_mute) {
                audible = 0;
            } else {
                const uint32_t b = s->bus;
                if (b != 0) {
                    if (m->buses[b].mute || (any_solo && !m->buses[b].solo))
                        audible = 0;
                    else
                        bus_gain = m->buses[b].gain;
                }
            }

            const uint32_t wet_ch =
                m->spatial_hook(m->spatial_user, s->spatial_id, g_spatial_dry,
                                s->channels, valid, g_spatial_wet, valid * 2);
            if (!audible || wet_ch == 0 || wet_ch > 2)
                continue;  // silence (or a hook contract violation)

            // Add the wet block on top of phase 1's output (master gain per
            // contribution), and the send tap (the wet signal, pre-master).
            const float g = s->gain * bus_gain * m->master_gain;
            if (g != 0.0f) {
                for (uint32_t k = 0; k < valid; k++)
                    mix_frame(out + (size_t)(cs + k) * ch, ch,
                              g_spatial_wet + (size_t)k * wet_ch, wet_ch, g);
            }
            if (send_out && s->send > 0.0f) {
                const float gs = s->gain * bus_gain * s->send;
                for (uint32_t k = 0; k < valid; k++)
                    mix_frame(send_out + (size_t)(cs + k) * ch, ch,
                              g_spatial_wet + (size_t)k * wet_ch, wet_ch, gs);
            }
        }
    }
}

int32_t eng_mix_render(uint64_t mixer, float* out, uint32_t frame_count,
                       float* send_out)
{
    MixMixer* m = get_mixer(mixer);
    if (!m) {
        set_error("eng_mix_render: bad mixer handle");
        return ENG_MIX_ERR_BAD_ARG;
    }
    if (frame_count > 0 && !out) {
        set_error("eng_mix_render: null output buffer");
        return ENG_MIX_ERR_BAD_ARG;
    }
    if (frame_count == 0)
        return ENG_MIX_OK;

    const int32_t mslot = (int32_t)((uint32_t)(mixer & 0xFFFFFFFFu) - 1);
    const uint32_t ch = (uint32_t)m->channels;

    // Solo is constant across a render (state changes are serialized by the
    // caller, never made mid-render): precompute whether any sub-bus is soloed.
    int32_t any_solo = 0;
    for (uint32_t b = 1; b < ENG_MIX_MAX_BUSES; b++) {
        if (m->buses[b].solo) {
            any_solo = 1;
            break;
        }
    }

    if (m->spatial_hook) {
        // Two-phase spatial render: the exact frame pass for non-spatial
        // voices, then the block pass for spatial ones.
        render_frame_pass(m, mslot, out, frame_count, send_out, ch, any_solo,
                          1);
        render_spatial_pass(m, mslot, out, frame_count, send_out, ch,
                            any_solo);
        return ENG_MIX_OK;
    }
    // No spatializer: the plain frame pass — spatial voices render dry (the
    // explicit degradation R-AUDIO-4 names).
    render_frame_pass(m, mslot, out, frame_count, send_out, ch, any_solo, 0);
    return ENG_MIX_OK;
}

// --- Spatializer registration -----------------------------------------------------------

int32_t eng_mix_set_spatializer(uint64_t mixer, EngMixSpatialHook hook,
                                void* user, uint32_t block_size)
{
    MixMixer* m = get_mixer(mixer);
    if (!m) {
        set_error("eng_mix_set_spatializer: bad mixer handle");
        return ENG_MIX_ERR_BAD_ARG;
    }
    if (hook) {
        if (block_size == 0 || block_size > ENG_MIX_SPATIAL_MAX_BLOCK) {
            set_error("eng_mix_set_spatializer: block size out of range "
                      "(1..ENG_MIX_SPATIAL_MAX_BLOCK)");
            return ENG_MIX_ERR_BAD_ARG;
        }
        m->spatial_hook = hook;
        m->spatial_user = user;
        m->spatial_block = block_size;
    } else {
        m->spatial_hook = NULL;
        m->spatial_user = NULL;
        m->spatial_block = 0;
    }
    return ENG_MIX_OK;
}

EngMixSpatialHook eng_mix_get_spatializer(uint64_t mixer, void** user_out,
                                          uint32_t* block_size_out)
{
    MixMixer* m = get_mixer(mixer);
    if (!m)
        return NULL;
    if (user_out)
        *user_out = m->spatial_user;
    if (block_size_out)
        *block_size_out = m->spatial_block;
    return m->spatial_hook;
}

// --- Per-source control -------------------------------------------------------------

// Validate a voice handle (setters) or a voice handle + out pointer
// (getters); both bind `s` and return ENG_ERR_BAD_ARG on failure.
#define MIX_SRC_SET(mixer, source)                                              \
    MixSource* s = get_source_of((mixer), (source));                            \
    if (!s) {                                                                   \
        set_error("eng_mix: bad voice handle");                                 \
        return ENG_MIX_ERR_BAD_ARG;                                             \
    }

#define MIX_SRC_GET(mixer, source, out_ptr)                                     \
    MixSource* s = get_source_of((mixer), (source));                            \
    if (!s || !(out_ptr)) {                                                     \
        set_error("eng_mix: bad voice handle or null out");                     \
        return ENG_MIX_ERR_BAD_ARG;                                             \
    }

int32_t eng_mix_set_source_gain(uint64_t mixer, uint64_t source, float gain)
{
    MIX_SRC_SET(mixer, source)
    s->gain = gain < 0.0f ? 0.0f : gain;
    return ENG_MIX_OK;
}

int32_t eng_mix_get_source_gain(uint64_t mixer, uint64_t source, float* out)
{
    MIX_SRC_GET(mixer, source, out)
    *out = s->gain;
    return ENG_MIX_OK;
}

int32_t eng_mix_set_source_pitch(uint64_t mixer, uint64_t source, float pitch)
{
    MIX_SRC_SET(mixer, source)
    s->pitch = pitch > 0.0f ? pitch : 1.0f;
    return ENG_MIX_OK;
}

int32_t eng_mix_get_source_pitch(uint64_t mixer, uint64_t source, float* out)
{
    MIX_SRC_GET(mixer, source, out)
    *out = s->pitch;
    return ENG_MIX_OK;
}

int32_t eng_mix_set_source_mute(uint64_t mixer, uint64_t source, int32_t muted)
{
    MIX_SRC_SET(mixer, source)
    s->mute = muted ? 1 : 0;
    return ENG_MIX_OK;
}

int32_t eng_mix_get_source_mute(uint64_t mixer, uint64_t source, int32_t* out)
{
    MIX_SRC_GET(mixer, source, out)
    *out = (int32_t)s->mute;
    return ENG_MIX_OK;
}

int32_t eng_mix_set_source_pause(uint64_t mixer, uint64_t source, int32_t paused)
{
    MIX_SRC_SET(mixer, source)
    s->pause = paused ? 1 : 0;
    return ENG_MIX_OK;
}

int32_t eng_mix_get_source_pause(uint64_t mixer, uint64_t source, int32_t* out)
{
    MIX_SRC_GET(mixer, source, out)
    *out = (int32_t)s->pause;
    return ENG_MIX_OK;
}

int32_t eng_mix_set_source_send(uint64_t mixer, uint64_t source, float send)
{
    MIX_SRC_SET(mixer, source)
    s->send = send < 0.0f ? 0.0f : (send > 1.0f ? 1.0f : send);
    return ENG_MIX_OK;
}

int32_t eng_mix_get_source_send(uint64_t mixer, uint64_t source, float* out)
{
    MIX_SRC_GET(mixer, source, out)
    *out = s->send;
    return ENG_MIX_OK;
}

int32_t eng_mix_set_source_bus(uint64_t mixer, uint64_t source, uint32_t bus)
{
    if (bus >= ENG_MIX_MAX_BUSES) {
        set_error("eng_mix_set_source_bus: bus index out of range");
        return ENG_MIX_ERR_BAD_ARG;
    }
    MixSource* s = get_source_of(mixer, source);
    if (!s) {
        set_error("eng_mix: bad voice handle");
        return ENG_MIX_ERR_BAD_ARG;
    }
    s->bus = (uint8_t)bus;
    return ENG_MIX_OK;
}

int32_t eng_mix_get_source_bus(uint64_t mixer, uint64_t source, uint32_t* out)
{
    MixSource* s = get_source_of(mixer, source);
    if (!s || !out) {
        set_error("eng_mix_get_source_bus: bad voice handle or null out");
        return ENG_MIX_ERR_BAD_ARG;
    }
    *out = s->bus;
    return ENG_MIX_OK;
}

int32_t eng_mix_set_source_loop(uint64_t mixer, uint64_t source, int32_t loop,
                                uint32_t loop_start, uint32_t loop_end)
{
    MixSource* s = get_source_of(mixer, source);
    if (!s) {
        set_error("eng_mix_set_source_loop: bad voice handle");
        return ENG_MIX_ERR_BAD_ARG;
    }
    if (loop) {
        if (loop_end == 0)
            loop_end = s->frames;
        if (loop_start >= loop_end || loop_end > s->frames) {
            set_error("eng_mix_set_source_loop: invalid loop points");
            return ENG_MIX_ERR_BAD_ARG;
        }
        s->loop = 1;
        s->loop_start = loop_start;
        s->loop_end = loop_end;
        // Keep the cursor inside the new loop region.
        if (s->pos < (double)loop_start || s->pos >= (double)loop_end)
            s->pos = (double)loop_start;
    } else {
        s->loop = 0;
        s->loop_start = 0;
        s->loop_end = s->frames;
    }
    return ENG_MIX_OK;
}

int32_t eng_mix_get_source_loop(uint64_t mixer, uint64_t source, int32_t* loop,
                                uint32_t* loop_start, uint32_t* loop_end)
{
    MixSource* s = get_source_of(mixer, source);
    if (!s || !loop || !loop_start || !loop_end) {
        set_error("eng_mix_get_source_loop: bad voice handle or null out");
        return ENG_MIX_ERR_BAD_ARG;
    }
    *loop = (int32_t)s->loop;
    *loop_start = s->loop_start;
    *loop_end = s->loop_end;
    return ENG_MIX_OK;
}

// --- Bus / master control -----------------------------------------------------------

static MixMixer* check_mixer(uint64_t mixer, const char* who)
{
    MixMixer* m = get_mixer(mixer);
    if (!m)
        set_error(who);
    return m;
}

int32_t eng_mix_set_master_gain(uint64_t mixer, float gain)
{
    MixMixer* m = check_mixer(mixer, "eng_mix_set_master_gain: bad mixer");
    if (!m)
        return ENG_MIX_ERR_BAD_ARG;
    m->master_gain = gain < 0.0f ? 0.0f : gain;
    return ENG_MIX_OK;
}

int32_t eng_mix_get_master_gain(uint64_t mixer, float* out)
{
    MixMixer* m = check_mixer(mixer, "eng_mix_get_master_gain: bad mixer");
    if (!m || !out)
        return ENG_MIX_ERR_BAD_ARG;
    *out = m->master_gain;
    return ENG_MIX_OK;
}

int32_t eng_mix_set_master_mute(uint64_t mixer, int32_t muted)
{
    MixMixer* m = check_mixer(mixer, "eng_mix_set_master_mute: bad mixer");
    if (!m)
        return ENG_MIX_ERR_BAD_ARG;
    m->master_mute = muted ? 1 : 0;
    return ENG_MIX_OK;
}

int32_t eng_mix_get_master_mute(uint64_t mixer, int32_t* out)
{
    MixMixer* m = check_mixer(mixer, "eng_mix_get_master_mute: bad mixer");
    if (!m || !out)
        return ENG_MIX_ERR_BAD_ARG;
    *out = (int32_t)m->master_mute;
    return ENG_MIX_OK;
}

static MixBus* check_bus(uint64_t mixer, uint32_t bus)
{
    MixMixer* m = get_mixer(mixer);
    if (!m || bus >= ENG_MIX_MAX_BUSES)
        return NULL;
    return &m->buses[bus];
}

int32_t eng_mix_set_bus_gain(uint64_t mixer, uint32_t bus, float gain)
{
    MixBus* b = check_bus(mixer, bus);
    if (!b) {
        set_error("eng_mix_set_bus_gain: bad mixer or bus");
        return ENG_MIX_ERR_BAD_ARG;
    }
    b->gain = gain < 0.0f ? 0.0f : gain;
    return ENG_MIX_OK;
}

int32_t eng_mix_get_bus_gain(uint64_t mixer, uint32_t bus, float* out)
{
    MixBus* b = check_bus(mixer, bus);
    if (!b || !out) {
        set_error("eng_mix_get_bus_gain: bad mixer or bus");
        return ENG_MIX_ERR_BAD_ARG;
    }
    *out = b->gain;
    return ENG_MIX_OK;
}

int32_t eng_mix_set_bus_mute(uint64_t mixer, uint32_t bus, int32_t muted)
{
    MixBus* b = check_bus(mixer, bus);
    if (!b) {
        set_error("eng_mix_set_bus_mute: bad mixer or bus");
        return ENG_MIX_ERR_BAD_ARG;
    }
    b->mute = muted ? 1 : 0;
    return ENG_MIX_OK;
}

int32_t eng_mix_get_bus_mute(uint64_t mixer, uint32_t bus, int32_t* out)
{
    MixBus* b = check_bus(mixer, bus);
    if (!b || !out) {
        set_error("eng_mix_get_bus_mute: bad mixer or bus");
        return ENG_MIX_ERR_BAD_ARG;
    }
    *out = (int32_t)b->mute;
    return ENG_MIX_OK;
}

int32_t eng_mix_set_bus_solo(uint64_t mixer, uint32_t bus, int32_t solo)
{
    // Solo is meaningful only on sub-buses; bus 0 is the master.
    if (bus == 0) {
        set_error("eng_mix_set_bus_solo: bus 0 is the master (no solo)");
        return ENG_MIX_ERR_BAD_ARG;
    }
    MixBus* b = check_bus(mixer, bus);
    if (!b) {
        set_error("eng_mix_set_bus_solo: bad mixer or bus");
        return ENG_MIX_ERR_BAD_ARG;
    }
    b->solo = solo ? 1 : 0;
    return ENG_MIX_OK;
}

int32_t eng_mix_get_bus_solo(uint64_t mixer, uint32_t bus, int32_t* out)
{
    MixBus* b = check_bus(mixer, bus);
    if (!b || !out) {
        set_error("eng_mix_get_bus_solo: bad mixer or bus");
        return ENG_MIX_ERR_BAD_ARG;
    }
    *out = (int32_t)b->solo;
    return ENG_MIX_OK;
}