// M9-T3 spatial gate: the engine-owned spatial state (eng_spatial) + the
// eng_mix block hook, verified headless to the exact sample on the engine-pan
// fallback (R-AUDIO-4's graceful path), plus (M9-T3 c3) the phonon HRTF path
// asserted on L/R energy ORDERING only — the ADR-15 §3 golden convention
// (phonon picks its SIMD per CPU, so its samples are not portable-exact;
// R-AUDIO-15 keeps audio off the golden-hash path). The two paths branch on
// eng_audio_backend() like test_audio_spike does. This is the M9-T3
// "headless spatialization tests" criterion: listener/source pools +
// lifecycles, the seqlock-snapshotted state, distance + cone attenuation,
// Doppler (applied to the voice pitch), equal-power pan L/R ordering, 2D
// mode, bind/voice-end release, the two-phase render (spatial + non-spatial
// voices together, chunked + partial blocks), the no-hook dry degradation,
// and the phonon HRTF hook (attach/idempotence, L/R ordering, voice-change
// reset, partial tails, STEREO delegation, silence gates). Pure CPU + the
// pure mixer/spatial cores + the fetched phonon backend: no device, no
// thread, no display (R-AUDIO-16 headless).
//
// Sample buffers are deterministic synthetic patterns (pat(i)); every expected
// output is computed in-test and compared with a small epsilon — the engine-pan
// math is exact f32 (gain 1 / center is a near-exact copy), and the epsilon
// only absorbs the transcendental rounding (acosf/cosf/sinf/atan2f) on the
// pan/cone cases.
#include "check.h"

#include <math.h>
#include <stdio.h>
#include <string.h>

#include "eng_audio.h"
#include "eng_mix.h"
#include "eng_spatial.h"
#include "eng_spatial_phonon.h"

// --- helpers ---------------------------------------------------------------------

// Deterministic per-frame pattern in [-0.5, 0.46875], exactly representable
// (powers of two), distinct per frame index mod 32 (the test_audio_mix pat).
static float pat(int i)
{
    return (float)(i % 32) / 32.0f - 0.5f;
}

static int feq(float a, float b)
{
    float d = a - b;
    return (d < 0.0f ? -d : d) < 1e-4f;
}

static void fill_mono(float* buf, int n)
{
    for (int i = 0; i < n; i++)
        buf[i] = pat(i);
}

// Energy of ONE channel of an interleaved stereo buffer, frames
// [start, start + count) (the phonon path's ordering metric — the spike's
// plane_energy is for the shim's PLANAR renders; eng_mix's output is
// interleaved). ADR-15 §3: ordering only.
static double ch_energy(const float* interleaved, int64_t start,
                        int64_t count, int ch)
{
    double e = 0.0;
    for (int64_t i = 0; i < count; i++) {
        const double s = interleaved[(start + i) * 2 + ch];
        e += s * s;
    }
    return e;
}

// A listener at the origin looking down -z with +y up (camera.goose yaw-0
// axes): right = cross(forward, up) = +x, so +x is the listener's right.
static void mk_listener(EngSpatialListenerState* l)
{
    memset(l, 0, sizeof(*l));
    l->forward[2] = -1.0f;
    l->up[1] = 1.0f;
}

// A fresh-source-mirror state: enabled, 3D, unity gain/pitch, omni, no
// attenuation (max_distance 0), 1..1 default distance range.
static void mk_source(EngSpatialSourceState* s)
{
    memset(s, 0, sizeof(*s));
    s->gain = 1.0f;
    s->pitch = 1.0f;
    s->mode = ENG_SPATIAL_MODE_3D;
    s->enabled = 1;
    s->min_distance = 1.0f;
    s->max_distance = 0.0f;
}

static void mk_spec(eng_mix_source_spec* s, const float* pcm, uint32_t frames,
                    uint32_t channels, float gain, uint64_t spatial_id)
{
    memset(s, 0, sizeof(*s));
    s->samples = pcm;
    s->frames = frames;
    s->channels = channels;
    s->gain = gain;
    s->pitch = 1.0f;
    s->spatial_id = spatial_id;
}

// The equal-power center gain (cos/sin pi/4) the hook uses for centered cases.
#define CENTER 0.70710678f

// --- lifecycle ---------------------------------------------------------------------

static void test_lifecycle(void)
{
    eng_spatial_reset();

    // listener defaults: origin, facing -z, +y up
    uint64_t lis = eng_spatial_listener_create();
    CHECK(lis != 0);
    EngSpatialListenerState l;
    CHECK(eng_spatial_listener_get(lis, &l) == ENG_SPATIAL_OK);
    CHECK(l.pos[0] == 0.0f && l.pos[1] == 0.0f && l.pos[2] == 0.0f);
    CHECK(l.forward[0] == 0.0f && l.forward[1] == 0.0f && l.forward[2] == -1.0f);
    CHECK(l.up[0] == 0.0f && l.up[1] == 1.0f && l.up[2] == 0.0f);

    // set/get round-trip
    l.pos[0] = 3.0f;
    l.vel[2] = -1.0f;
    CHECK(eng_spatial_listener_set(lis, &l) == ENG_SPATIAL_OK);
    EngSpatialListenerState l2;
    CHECK(eng_spatial_listener_get(lis, &l2) == ENG_SPATIAL_OK);
    CHECK(l2.pos[0] == 3.0f && l2.vel[2] == -1.0f);

    // active-listener selection
    CHECK(eng_spatial_set_active_listener(lis) == ENG_SPATIAL_OK);
    CHECK(eng_spatial_active_listener() == lis);
    eng_spatial_clear_active_listener();
    CHECK(eng_spatial_active_listener() == 0);
    // destroying the active listener clears the selection
    eng_spatial_set_active_listener(lis);
    eng_spatial_listener_destroy(lis);
    CHECK(eng_spatial_active_listener() == 0);
    CHECK(eng_spatial_listener_get(lis, &l) == ENG_SPATIAL_ERR_BAD_ARG);
    eng_spatial_listener_destroy(lis);  // idempotent

    // source defaults: enabled, 3D, unity gain/pitch, 1..1, attenuation off
    uint64_t src = eng_spatial_source_create();
    CHECK(src != 0);
    EngSpatialSourceState s;
    CHECK(eng_spatial_source_get(src, &s) == ENG_SPATIAL_OK);
    CHECK(s.gain == 1.0f && s.pitch == 1.0f);
    CHECK(s.mode == ENG_SPATIAL_MODE_3D && s.enabled == 1);
    CHECK(s.min_distance == 1.0f && s.max_distance == 0.0f);

    // sanitization: pitch<=0 -> 1, gain<0 -> 0, outer<inner swap,
    // outer_gain clamp, min<0 -> 0
    mk_source(&s);
    s.pitch = -2.0f;
    s.gain = -1.0f;
    s.inner_angle = 1.0f;
    s.outer_angle = 0.5f;
    s.outer_gain = 2.0f;
    s.min_distance = -1.0f;
    CHECK(eng_spatial_source_set(src, &s) == ENG_SPATIAL_OK);
    EngSpatialSourceState s2;
    CHECK(eng_spatial_source_get(src, &s2) == ENG_SPATIAL_OK);
    CHECK(s2.pitch == 1.0f);
    CHECK(s2.gain == 0.0f);
    CHECK(s2.outer_angle == s2.inner_angle);  // swapped up to inner
    CHECK(s2.outer_gain == 1.0f);             // clamped
    CHECK(s2.min_distance == 0.0f);

    // pool bounds: 32 sources, 8 listeners, then full -> 0 (bounded, never grows)
    eng_spatial_reset();
    uint64_t srcs[ENG_SPATIAL_MAX_SOURCES];
    for (int i = 0; i < ENG_SPATIAL_MAX_SOURCES; i++) {
        srcs[i] = eng_spatial_source_create();
        CHECK(srcs[i] != 0);
    }
    CHECK(eng_spatial_source_create() == 0);
    uint64_t liss[ENG_SPATIAL_MAX_LISTENERS];
    for (int i = 0; i < ENG_SPATIAL_MAX_LISTENERS; i++) {
        liss[i] = eng_spatial_listener_create();
        CHECK(liss[i] != 0);
    }
    CHECK(eng_spatial_listener_create() == 0);
    // destroying one frees its slot for reuse
    eng_spatial_source_destroy(srcs[0]);
    CHECK(eng_spatial_source_create() != 0);

    eng_spatial_reset();
}

// --- bind / unbind ------------------------------------------------------------------

static void test_bind(void)
{
    eng_spatial_reset();
    uint64_t m = eng_mix_init(48000, 2);
    CHECK(m != 0);
    enum { N = 8 };
    static float pcm[N];
    fill_mono(pcm, N);
    uint64_t src = eng_spatial_source_create();
    eng_mix_source_spec spec;
    mk_spec(&spec, pcm, N, 1, 1.0f, src);
    uint64_t v = eng_mix_play(m, &spec);
    CHECK(v != 0);

    CHECK(eng_spatial_source_bound(src) == 0);
    CHECK(eng_spatial_bind_voice(src, m, v) == ENG_SPATIAL_OK);
    CHECK(eng_spatial_source_bound(src) == 1);
    // re-binding replaces the previous binding (idempotent here)
    CHECK(eng_spatial_bind_voice(src, m, v) == ENG_SPATIAL_OK);
    CHECK(eng_spatial_source_bound(src) == 1);

    // bad args: dead source, zero mixer/voice, foreign tag
    CHECK(eng_spatial_bind_voice(0, m, v) == ENG_SPATIAL_ERR_BAD_ARG);
    uint64_t oob = ((uint64_t)4 << 32) | (uint64_t)(ENG_SPATIAL_MAX_SOURCES + 1);
    CHECK(eng_spatial_bind_voice(oob, m, v) == ENG_SPATIAL_ERR_BAD_ARG);
    CHECK(eng_spatial_bind_voice(src, 0, v) == ENG_SPATIAL_ERR_BAD_ARG);
    CHECK(eng_spatial_bind_voice(src, m, 0) == ENG_SPATIAL_ERR_BAD_ARG);
    // a mixer handle never resolves as a source (tag mismatch)
    CHECK(eng_spatial_bind_voice(m, m, v) == ENG_SPATIAL_ERR_BAD_ARG);

    eng_spatial_unbind_voice(src);
    CHECK(eng_spatial_source_bound(src) == 0);
    eng_spatial_unbind_voice(src);  // idempotent
    CHECK(eng_spatial_source_bound(src) == 0);

    eng_mix_shutdown(m);
    eng_spatial_reset();
}

// --- distance / cone / pan (hook unit, exact gamma on the engine-pan path) ---------

static void test_distance_cone_pan(void)
{
    eng_spatial_reset();
    uint64_t m = eng_mix_init(48000, 2);
    uint64_t lis = eng_spatial_listener_create();
    EngSpatialListenerState ls;
    mk_listener(&ls);
    eng_spatial_listener_set(lis, &ls);
    eng_spatial_set_active_listener(lis);

    enum { N = 16 };
    static float pcm[N];
    fill_mono(pcm, N);
    uint64_t src = eng_spatial_source_create();
    eng_mix_source_spec spec;
    mk_spec(&spec, pcm, N, 1, 1.0f, src);
    uint64_t v = eng_mix_play(m, &spec);
    CHECK(eng_spatial_bind_voice(src, m, v) == ENG_SPATIAL_OK);

    EngSpatialRenderFn hook = eng_spatial_render_hook();
    EngSpatialSourceState st;
    static float wet[N * 2];

    // -- distance: source dead front (0,0,-5), min 1 max 20 -> atten 1/5 = 0.2,
    //    pan center (the source is on the listener's forward axis).
    mk_source(&st);
    st.pos[2] = -5.0f;
    st.min_distance = 1.0f;
    st.max_distance = 20.0f;
    eng_spatial_source_set(src, &st);
    eng_spatial_update(m);
    CHECK(hook(NULL, src, pcm, 1, N, wet, N * 2) == 2);
    for (int f = 0; f < N; f++) {
        float expect = pat(f) * 0.2f * CENTER;
        CHECK(feq(wet[f * 2], expect));
        CHECK(feq(wet[f * 2 + 1], expect));
    }

    // d <= min -> full gain
    st.pos[2] = -0.5f;
    eng_spatial_source_set(src, &st);
    eng_spatial_update(m);
    CHECK(hook(NULL, src, pcm, 1, N, wet, N * 2) == 2);
    for (int f = 0; f < N; f++)
        CHECK(feq(wet[f * 2], pat(f) * CENTER));  // L == R == center

    // d >= max -> silence (hook returns 0)
    st.pos[2] = -25.0f;
    eng_spatial_source_set(src, &st);
    eng_spatial_update(m);
    CHECK(hook(NULL, src, pcm, 1, N, wet, N * 2) == 0);

    // -- cone (no attenuation, so gain == cone): source front, listener-space
    //    pan stays center, isolating the cone term.
    st.pos[2] = -5.0f;
    st.max_distance = 0.0f;  // attenuation off
    st.inner_angle = 0.0f;
    st.outer_angle = 1.5707963f;  // pi/2
    st.outer_gain = 0.0f;

    // on-axis (cone points at the listener, +z from the source): full gain
    st.fwd[0] = 0.0f;
    st.fwd[1] = 0.0f;
    st.fwd[2] = 1.0f;
    eng_spatial_source_set(src, &st);
    eng_spatial_update(m);
    CHECK(hook(NULL, src, pcm, 1, N, wet, N * 2) == 2);
    for (int f = 0; f < N; f++)
        CHECK(feq(wet[f * 2], pat(f) * CENTER));

    // fully off-axis (cone points away): angle pi >= outer -> outer_gain 0 -> silent
    st.fwd[2] = -1.0f;
    eng_spatial_source_set(src, &st);
    eng_spatial_update(m);
    CHECK(hook(NULL, src, pcm, 1, N, wet, N * 2) == 0);

    // 45 degrees between inner (0) and outer (pi/2): smoothstep(0.5) = 0.5,
    // outer_gain 0 -> gain 0.5
    st.fwd[0] = CENTER;
    st.fwd[1] = 0.0f;
    st.fwd[2] = CENTER;
    eng_spatial_source_set(src, &st);
    eng_spatial_update(m);
    CHECK(hook(NULL, src, pcm, 1, N, wet, N * 2) == 2);
    for (int f = 0; f < N; f++)
        CHECK(feq(wet[f * 2], pat(f) * 0.5f * CENTER));

    // -- pan (omni cone, no attenuation): right / left / front / behind.
    st.fwd[0] = st.fwd[1] = st.fwd[2] = 0.0f;  // omni
    st.outer_gain = 1.0f;

    // right (+x): phi = +pi/2 -> L ~ 0, R ~ 1
    st.pos[0] = 5.0f;
    st.pos[1] = 0.0f;
    st.pos[2] = 0.0f;
    eng_spatial_source_set(src, &st);
    eng_spatial_update(m);
    CHECK(hook(NULL, src, pcm, 1, N, wet, N * 2) == 2);
    for (int f = 0; f < N; f++) {
        CHECK(feq(wet[f * 2], 0.0f));
        CHECK(feq(wet[f * 2 + 1], pat(f)));
    }

    // left (-x): phi = -pi/2 -> L ~ 1, R ~ 0
    st.pos[0] = -5.0f;
    eng_spatial_source_set(src, &st);
    eng_spatial_update(m);
    CHECK(hook(NULL, src, pcm, 1, N, wet, N * 2) == 2);
    for (int f = 0; f < N; f++) {
        CHECK(feq(wet[f * 2], pat(f)));
        CHECK(feq(wet[f * 2 + 1], 0.0f));
    }

    // front (0,0,-5): center
    st.pos[0] = 0.0f;
    st.pos[2] = -5.0f;
    eng_spatial_source_set(src, &st);
    eng_spatial_update(m);
    CHECK(hook(NULL, src, pcm, 1, N, wet, N * 2) == 2);
    for (int f = 0; f < N; f++) {
        CHECK(feq(wet[f * 2], pat(f) * CENTER));
        CHECK(feq(wet[f * 2 + 1], pat(f) * CENTER));
    }

    // behind (0,0,+5): clamps to the nearest side (right here)
    st.pos[2] = 5.0f;
    eng_spatial_source_set(src, &st);
    eng_spatial_update(m);
    CHECK(hook(NULL, src, pcm, 1, N, wet, N * 2) == 2);
    for (int f = 0; f < N; f++) {
        CHECK(feq(wet[f * 2], 0.0f));
        CHECK(feq(wet[f * 2 + 1], pat(f)));
    }

    eng_mix_shutdown(m);
    eng_spatial_reset();
}

// --- Doppler (pitch lands on the voice via eng_mix_set_source_pitch) ---------------

static void test_doppler(void)
{
    eng_spatial_reset();
    uint64_t m = eng_mix_init(48000, 2);
    uint64_t lis = eng_spatial_listener_create();
    EngSpatialListenerState ls;
    mk_listener(&ls);
    eng_spatial_listener_set(lis, &ls);
    eng_spatial_set_active_listener(lis);

    enum { N = 8 };
    static float pcm[N];
    fill_mono(pcm, N);
    uint64_t src = eng_spatial_source_create();
    eng_mix_source_spec spec;
    mk_spec(&spec, pcm, N, 1, 1.0f, src);
    uint64_t v = eng_mix_play(m, &spec);
    CHECK(eng_spatial_bind_voice(src, m, v) == ENG_SPATIAL_OK);

    EngSpatialSourceState st;
    float pitch;
    const float c = ENG_SPATIAL_SPEED_OF_SOUND;  // 343

    // approaching: source (-10,0,0) vel (+100,0,0) -> u = +x, vs = 100,
    // factor = (343 - 0) / (343 - 100) = 343/243 (pitch up)
    mk_source(&st);
    st.pos[0] = -10.0f;
    st.vel[0] = 100.0f;
    st.pitch = 1.0f;
    eng_spatial_source_set(src, &st);
    eng_spatial_update(m);
    CHECK(eng_mix_get_source_pitch(m, v, &pitch) == ENG_MIX_OK);
    CHECK(fabsf(pitch - c / (c - 100.0f)) < 1e-3f);

    // receding: vel (-100,0,0) -> vs = -100, factor = 343/443 (pitch down)
    st.vel[0] = -100.0f;
    eng_spatial_source_set(src, &st);
    eng_spatial_update(m);
    CHECK(eng_mix_get_source_pitch(m, v, &pitch) == ENG_MIX_OK);
    CHECK(fabsf(pitch - c / (c + 100.0f)) < 1e-3f);

    // listener moving toward the source: source (10,0,0) static, listener
    // vel (+50,0,0). u = source->listener = -x; vl = 50*(-1) = -50;
    // factor = (343 + 50) / 343 (pitch up — the listener closes in)
    st.pos[0] = 10.0f;
    st.vel[0] = 0.0f;
    eng_spatial_source_set(src, &st);
    ls.vel[0] = 50.0f;
    eng_spatial_listener_set(lis, &ls);
    eng_spatial_update(m);
    CHECK(eng_mix_get_source_pitch(m, v, &pitch) == ENG_MIX_OK);
    CHECK(fabsf(pitch - (c + 50.0f) / c) < 1e-3f);
    ls.vel[0] = 0.0f;
    eng_spatial_listener_set(lis, &ls);

    // clamp: supersonic approach -> factor clamped to 4
    st.pos[0] = -10.0f;
    st.vel[0] = 1000.0f;
    st.pitch = 1.0f;
    eng_spatial_source_set(src, &st);
    eng_spatial_update(m);
    CHECK(eng_mix_get_source_pitch(m, v, &pitch) == ENG_MIX_OK);
    CHECK(fabsf(pitch - 4.0f) < 1e-3f);

    // base pitch scales the shift: pitch 2.0 approaching at 100 -> 2 * 343/243
    st.vel[0] = 100.0f;
    st.pitch = 2.0f;
    eng_spatial_source_set(src, &st);
    eng_spatial_update(m);
    CHECK(eng_mix_get_source_pitch(m, v, &pitch) == ENG_MIX_OK);
    CHECK(fabsf(pitch - 2.0f * c / (c - 100.0f)) < 2e-3f);

    // 2D mode: no Doppler (pitch = base)
    st.mode = ENG_SPATIAL_MODE_2D;
    st.pitch = 1.5f;
    eng_spatial_source_set(src, &st);
    eng_spatial_update(m);
    CHECK(eng_mix_get_source_pitch(m, v, &pitch) == ENG_MIX_OK);
    CHECK(fabsf(pitch - 1.5f) < 1e-4f);

    // no active listener: no Doppler (pitch = base), 3D mode
    eng_spatial_clear_active_listener();
    st.mode = ENG_SPATIAL_MODE_3D;
    st.pitch = 1.25f;
    eng_spatial_source_set(src, &st);
    eng_spatial_update(m);
    CHECK(eng_mix_get_source_pitch(m, v, &pitch) == ENG_MIX_OK);
    CHECK(fabsf(pitch - 1.25f) < 1e-4f);

    eng_mix_shutdown(m);
    eng_spatial_reset();
}

// --- two-phase render: spatial + non-spatial voices together ------------------------

static void test_render_two_phase(void)
{
    eng_spatial_reset();
    uint64_t m = eng_mix_init(48000, 2);
    // block 8 -> a 16-frame render is two full chunks.
    CHECK(eng_mix_set_spatializer(m, eng_spatial_render_hook(), NULL, 8) ==
          ENG_MIX_OK);
    uint32_t bs = 0;
    CHECK(eng_mix_get_spatializer(m, NULL, &bs) != NULL);
    CHECK(bs == 8);

    uint64_t lis = eng_spatial_listener_create();
    EngSpatialListenerState ls;
    mk_listener(&ls);
    eng_spatial_listener_set(lis, &ls);
    eng_spatial_set_active_listener(lis);

    enum { N = 16 };
    static float pcm[N];
    fill_mono(pcm, N);
    EngSpatialSourceState st;

    // spatial voice: source to the RIGHT (5,0,0), omni, no attenuation ->
    // pan right (L ~ 0, R ~ 1), voice gain 1.
    uint64_t src = eng_spatial_source_create();
    mk_source(&st);
    st.pos[0] = 5.0f;
    eng_spatial_source_set(src, &st);
    eng_mix_source_spec spec;
    mk_spec(&spec, pcm, N, 1, 1.0f, src);
    uint64_t v = eng_mix_play(m, &spec);
    CHECK(v != 0);
    CHECK(eng_spatial_bind_voice(src, m, v) == ENG_SPATIAL_OK);

    // non-spatial voice: same pattern, centered by the mixer (L = R = pat).
    eng_mix_source_spec spec2;
    mk_spec(&spec2, pcm, N, 1, 1.0f, 0);
    uint64_t v2 = eng_mix_play(m, &spec2);
    CHECK(v2 != 0);

    CHECK(eng_spatial_update(m) == 1);  // one active binding
    static float out[(N + 8) * 2];  // over-allocated: verify exact sample count
    for (int i = 0; i < (N + 8) * 2; i++)
        out[i] = -999.0f;
    CHECK(eng_mix_render(m, out, N, NULL) == ENG_MIX_OK);
    for (int f = 0; f < N; f++) {
        // L: non-spatial center (pat) + spatial right (~0)  ~ pat
        CHECK(feq(out[f * 2], pat(f)));
        // R: non-spatial center (pat) + spatial right (pat) ~ 2*pat
        CHECK(feq(out[f * 2 + 1], 2.0f * pat(f)));
    }
    // exact sample count: nothing past the rendered region touched
    for (int i = N * 2; i < (N + 8) * 2; i++)
        CHECK(out[i] == -999.0f);

    // partial last block: block 8, a 12-frame render = 8 + a partial 4; the
    // 4-frame tail still routes through the hook (engine-pan handles any count).
    uint64_t m6 = eng_mix_init(48000, 2);
    eng_mix_set_spatializer(m6, eng_spatial_render_hook(), NULL, 8);
    uint64_t src6 = eng_spatial_source_create();
    mk_source(&st);
    st.pos[0] = 5.0f;
    eng_spatial_source_set(src6, &st);
    eng_mix_source_spec spec6;
    mk_spec(&spec6, pcm, 12, 1, 1.0f, src6);
    uint64_t v6 = eng_mix_play(m6, &spec6);
    CHECK(eng_spatial_bind_voice(src6, m6, v6) == ENG_SPATIAL_OK);
    eng_spatial_update(m6);
    static float out6[12 * 2];
    CHECK(eng_mix_render(m6, out6, 12, NULL) == ENG_MIX_OK);
    for (int f = 0; f < 12; f++) {
        CHECK(feq(out6[f * 2], 0.0f));        // right-panned: L ~ 0
        CHECK(feq(out6[f * 2 + 1], pat(f)));  // R ~ pat (full 12 frames)
    }
    eng_mix_shutdown(m6);

    // send tap: the wet (spatialized) signal, pre-master, scaled by send.
    uint64_t m3 = eng_mix_init(48000, 2);
    eng_mix_set_spatializer(m3, eng_spatial_render_hook(), NULL, 8);
    uint64_t src3 = eng_spatial_source_create();
    mk_source(&st);
    st.pos[0] = 5.0f;
    eng_spatial_source_set(src3, &st);
    eng_mix_source_spec spec3;
    mk_spec(&spec3, pcm, N, 1, 1.0f, src3);
    spec3.send = 0.5f;
    uint64_t v3 = eng_mix_play(m3, &spec3);
    CHECK(eng_spatial_bind_voice(src3, m3, v3) == ENG_SPATIAL_OK);
    eng_spatial_update(m3);
    static float out3[N * 2], send3[N * 2];
    CHECK(eng_mix_render(m3, out3, N, send3) == ENG_MIX_OK);
    for (int f = 0; f < N; f++) {
        // out: wet * gain(1) * master(1) -> L ~ 0, R ~ pat
        CHECK(feq(out3[f * 2], 0.0f));
        CHECK(feq(out3[f * 2 + 1], pat(f)));
        // send: wet * gain(1) * bus(1) * send(0.5), pre-master
        CHECK(feq(send3[f * 2], 0.0f));
        CHECK(feq(send3[f * 2 + 1], pat(f) * 0.5f));
    }
    eng_mix_shutdown(m3);

    // stereo downmix: L = pat, R = 0 -> mono = pat/2 -> pan right -> R = pat/2
    uint64_t m4 = eng_mix_init(48000, 2);
    eng_mix_set_spatializer(m4, eng_spatial_render_hook(), NULL, 8);
    uint64_t src4 = eng_spatial_source_create();
    mk_source(&st);
    st.pos[0] = 5.0f;
    eng_spatial_source_set(src4, &st);
    static float st_pcm[N * 2];
    for (int f = 0; f < N; f++) {
        st_pcm[f * 2] = pat(f);
        st_pcm[f * 2 + 1] = 0.0f;
    }
    eng_mix_source_spec spec4;
    mk_spec(&spec4, st_pcm, N, 2, 1.0f, src4);
    uint64_t v4 = eng_mix_play(m4, &spec4);
    CHECK(eng_spatial_bind_voice(src4, m4, v4) == ENG_SPATIAL_OK);
    eng_spatial_update(m4);
    static float out4[N * 2];
    CHECK(eng_mix_render(m4, out4, N, NULL) == ENG_MIX_OK);
    for (int f = 0; f < N; f++) {
        CHECK(feq(out4[f * 2], 0.0f));
        CHECK(feq(out4[f * 2 + 1], pat(f) * 0.5f));
    }
    eng_mix_shutdown(m4);

    // no-hook degradation: a mixer with NO spatializer renders the spatial
    // voice dry (centered like any voice) — the explicit R-AUDIO-4 fallback.
    uint64_t m5 = eng_mix_init(48000, 2);
    eng_mix_source_spec spec5;
    mk_spec(&spec5, pcm, N, 1, 1.0f, src);  // spatial_id set, no hook
    uint64_t v5 = eng_mix_play(m5, &spec5);
    CHECK(v5 != 0);
    static float out5[N * 2];
    CHECK(eng_mix_render(m5, out5, N, NULL) == ENG_MIX_OK);
    for (int f = 0; f < N; f++) {
        CHECK(feq(out5[f * 2], pat(f)));
        CHECK(feq(out5[f * 2 + 1], pat(f)));
    }
    eng_mix_shutdown(m5);

    eng_mix_shutdown(m);
    eng_spatial_reset();
}

// --- voice-end release + underrun tail ------------------------------------------------

static void test_voice_end_release(void)
{
    eng_spatial_reset();
    uint64_t m = eng_mix_init(48000, 2);
    eng_mix_set_spatializer(m, eng_spatial_render_hook(), NULL, 8);
    uint64_t lis = eng_spatial_listener_create();
    EngSpatialListenerState ls;
    mk_listener(&ls);
    eng_spatial_listener_set(lis, &ls);
    eng_spatial_set_active_listener(lis);

    enum { N = 4 };  // a short voice that ends mid-render
    static float pcm[N];
    fill_mono(pcm, N);
    uint64_t src = eng_spatial_source_create();
    EngSpatialSourceState st;
    mk_source(&st);
    st.pos[0] = 5.0f;  // right
    eng_spatial_source_set(src, &st);
    eng_mix_source_spec spec;
    mk_spec(&spec, pcm, N, 1, 1.0f, src);
    uint64_t v = eng_mix_play(m, &spec);
    CHECK(eng_spatial_bind_voice(src, m, v) == ENG_SPATIAL_OK);
    CHECK(eng_spatial_source_bound(src) == 1);

    eng_spatial_update(m);
    enum { R = 8 };
    static float out[R * 2];
    CHECK(eng_mix_render(m, out, R, NULL) == ENG_MIX_OK);
    // frames 0..3 carry the right-panned voice; 4..7 are silent (tail-cut)
    for (int f = 0; f < N; f++) {
        CHECK(feq(out[f * 2 + 1], pat(f)));
    }
    for (int f = N; f < R; f++) {
        CHECK(out[f * 2] == 0.0f && out[f * 2 + 1] == 0.0f);
    }
    CHECK(eng_mix_source_active(m, v) == 0);       // finished
    CHECK(eng_mix_underruns(m) == 1);              // reported once
    eng_spatial_update(m);                         // releases the binding
    CHECK(eng_spatial_source_bound(src) == 0);
    CHECK(eng_spatial_update(m) == 0);             // no active bindings left

    eng_mix_shutdown(m);
    eng_spatial_reset();
}

// --- disabled source (silent) + unbound passthrough ----------------------------------

static void test_disabled_and_unbound(void)
{
    eng_spatial_reset();
    uint64_t m = eng_mix_init(48000, 2);
    eng_mix_set_spatializer(m, eng_spatial_render_hook(), NULL, 8);
    uint64_t lis = eng_spatial_listener_create();
    EngSpatialListenerState ls;
    mk_listener(&ls);
    eng_spatial_listener_set(lis, &ls);
    eng_spatial_set_active_listener(lis);

    enum { N = 8 };
    static float pcm[N];
    fill_mono(pcm, N);

    // disabled + bound: silent (the worker zeroes the voice gain and the hook
    // returns 0)
    uint64_t src = eng_spatial_source_create();
    EngSpatialSourceState st;
    mk_source(&st);
    st.pos[0] = 5.0f;
    st.enabled = 0;
    eng_spatial_source_set(src, &st);
    eng_mix_source_spec spec;
    mk_spec(&spec, pcm, N, 1, 1.0f, src);
    uint64_t v = eng_mix_play(m, &spec);
    CHECK(eng_spatial_bind_voice(src, m, v) == ENG_SPATIAL_OK);
    eng_spatial_update(m);
    static float out[N * 2];
    CHECK(eng_mix_render(m, out, N, NULL) == ENG_MIX_OK);
    for (int i = 0; i < N * 2; i++)
        CHECK(out[i] == 0.0f);

    // unbound (spatial_id set, never bound): graceful centered passthrough
    uint64_t src2 = eng_spatial_source_create();  // no bind
    eng_mix_source_spec spec2;
    mk_spec(&spec2, pcm, N, 1, 1.0f, src2);
    uint64_t v2 = eng_mix_play(m, &spec2);
    CHECK(v2 != 0);
    CHECK(eng_spatial_source_bound(src2) == 0);
    eng_spatial_update(m);
    static float out2[N * 2];
    CHECK(eng_mix_render(m, out2, N, NULL) == ENG_MIX_OK);
    for (int f = 0; f < N; f++) {
        CHECK(feq(out2[f * 2], pat(f) * CENTER));
        CHECK(feq(out2[f * 2 + 1], pat(f) * CENTER));
    }

    eng_mix_shutdown(m);
    eng_spatial_reset();
}

// --- output mode, spatializer registration, invalid handles, reset -------------------

static void test_misc(void)
{
    eng_spatial_reset();

    // output mode: default BINAURAL, set/get, invalid -> BINAURAL
    CHECK(eng_spatial_output_mode() == ENG_SPATIAL_OUTPUT_BINAURAL);
    eng_spatial_set_output_mode(ENG_SPATIAL_OUTPUT_STEREO);
    CHECK(eng_spatial_output_mode() == ENG_SPATIAL_OUTPUT_STEREO);
    eng_spatial_set_output_mode(999);
    CHECK(eng_spatial_output_mode() == ENG_SPATIAL_OUTPUT_BINAURAL);

    // invalid handles
    EngSpatialListenerState ls;
    EngSpatialSourceState st;
    CHECK(eng_spatial_listener_set(0, &ls) == ENG_SPATIAL_ERR_BAD_ARG);
    CHECK(eng_spatial_listener_set(0, NULL) == ENG_SPATIAL_ERR_BAD_ARG);
    CHECK(eng_spatial_listener_get(0, &ls) == ENG_SPATIAL_ERR_BAD_ARG);
    CHECK(eng_spatial_source_set(0, &st) == ENG_SPATIAL_ERR_BAD_ARG);
    CHECK(eng_spatial_source_set(0, NULL) == ENG_SPATIAL_ERR_BAD_ARG);
    CHECK(eng_spatial_source_get(0, &st) == ENG_SPATIAL_ERR_BAD_ARG);
    // a wrong-type handle (tag 99) never resolves
    uint64_t wrong = ((uint64_t)99 << 32) | 1;
    CHECK(eng_spatial_source_get(wrong, &st) == ENG_SPATIAL_ERR_BAD_ARG);
    CHECK(eng_spatial_listener_get(wrong, &ls) == ENG_SPATIAL_ERR_BAD_ARG);
    CHECK(eng_spatial_set_active_listener(wrong) == ENG_SPATIAL_ERR_BAD_ARG);

    // spatializer registration validation
    uint64_t m = eng_mix_init(48000, 2);
    CHECK(eng_mix_set_spatializer(m, eng_spatial_render_hook(), NULL, 0) ==
          ENG_MIX_ERR_BAD_ARG);
    CHECK(eng_mix_set_spatializer(m, eng_spatial_render_hook(), NULL,
                                  ENG_MIX_SPATIAL_MAX_BLOCK + 1) ==
          ENG_MIX_ERR_BAD_ARG);
    CHECK(eng_mix_set_spatializer(0, eng_spatial_render_hook(), NULL, 8) ==
          ENG_MIX_ERR_BAD_ARG);
    CHECK(eng_mix_set_spatializer(m, eng_spatial_render_hook(), NULL, 8) ==
          ENG_MIX_OK);
    CHECK(eng_mix_get_spatializer(m, NULL, NULL) != NULL);
    // clearing (NULL hook) drops back to the plain frame path
    CHECK(eng_mix_set_spatializer(m, NULL, NULL, 0) == ENG_MIX_OK);
    CHECK(eng_mix_get_spatializer(m, NULL, NULL) == NULL);
    CHECK(eng_mix_get_spatializer(0, NULL, NULL) == NULL);

    // reset clears pools, the active listener, and the output mode
    uint64_t lis = eng_spatial_listener_create();
    eng_spatial_set_active_listener(lis);
    uint64_t src = eng_spatial_source_create();
    CHECK(eng_spatial_source_bound(src) == 0);
    eng_spatial_set_output_mode(ENG_SPATIAL_OUTPUT_STEREO);
    eng_spatial_reset();
    CHECK(eng_spatial_active_listener() == 0);
    CHECK(eng_spatial_source_bound(src) == 0);  // slot cleared -> dead handle
    CHECK(eng_spatial_output_mode() == ENG_SPATIAL_OUTPUT_BINAURAL);

    eng_mix_shutdown(m);
}

// --- handle generations (nightly #17): stale handles never resolve ---------------

static void test_handle_generations(void)
{
    eng_spatial_reset();
    uint64_t m = eng_mix_init(48000, 2);
    eng_mix_set_spatializer(m, eng_spatial_render_hook(), NULL, 8);
    uint64_t lis = eng_spatial_listener_create();
    EngSpatialListenerState ls;
    mk_listener(&ls);
    eng_spatial_listener_set(lis, &ls);
    eng_spatial_set_active_listener(lis);

    // --- listeners: a destroyed handle stops resolving; a recycled slot
    // hands the new occupant a DIFFERENT handle (the generation bits) ---
    uint64_t la = eng_spatial_listener_create();
    CHECK(la != 0);
    CHECK(eng_spatial_set_active_listener(la) == ENG_SPATIAL_OK);
    eng_spatial_listener_destroy(la);
    CHECK(eng_spatial_active_listener() == 0);  // the destroy cleared it
    for (int i = 0; i < 255; i++) {
        uint64_t l = eng_spatial_listener_create();
        CHECK(l != 0 && l != la);
        CHECK((l & 0xFFFFFFu) == (la & 0xFFFFFFu));
        eng_spatial_listener_destroy(l);
    }
    uint64_t lb = eng_spatial_listener_create();
    CHECK(lb != 0);
    CHECK(lb != la);                                   // generation differs
    CHECK((lb & 0xFFFFFFu) == (la & 0xFFFFFFu));      // same slot, new life
    CHECK(eng_spatial_set_active_listener(lb) == ENG_SPATIAL_OK);
    CHECK(eng_spatial_active_listener() == lb);
    // A stale handle is a no-op everywhere: it cannot kill the new occupant
    // or clear its selection, and it never resolves to state.
    eng_spatial_listener_destroy(la);
    CHECK(eng_spatial_active_listener() == lb);
    CHECK(eng_spatial_listener_set(la, &ls) == ENG_SPATIAL_ERR_BAD_ARG);
    EngSpatialListenerState lget;
    CHECK(eng_spatial_listener_get(la, &lget) == ENG_SPATIAL_ERR_BAD_ARG);
    CHECK(eng_spatial_set_active_listener(la) == ENG_SPATIAL_ERR_BAD_ARG);
    CHECK(eng_spatial_active_listener() == lb);
    CHECK(eng_spatial_listener_get(lb, &lget) == ENG_SPATIAL_OK);
    CHECK(lget.forward[2] == -1.0f);  // the new occupant's own state is intact
    // Keep lb active to exercise the listener snapshot with high generation bits.

    // --- sources: the same lifecycle shape (the review's P2-1) ---
    uint64_t a = eng_spatial_source_create();
    CHECK(a != 0);
    EngSpatialSourceState st;
    mk_source(&st);
    CHECK(eng_spatial_source_set(a, &st) == ENG_SPATIAL_OK);
    eng_spatial_source_destroy(a);
    CHECK(eng_spatial_source_get(a, &st) == ENG_SPATIAL_ERR_BAD_ARG);
    CHECK(eng_spatial_source_set(a, &st) == ENG_SPATIAL_ERR_BAD_ARG);
    CHECK(eng_spatial_bind_voice(a, m, 1) == ENG_SPATIAL_ERR_BAD_ARG);
    eng_spatial_source_destroy(a);  // idempotent

    for (int i = 0; i < 255; i++) {
        uint64_t s = eng_spatial_source_create();
        CHECK(s != 0 && s != a);
        CHECK((s & 0xFFFFFFu) == (a & 0xFFFFFFu));
        eng_spatial_source_destroy(s);
    }
    uint64_t b = eng_spatial_source_create();
    CHECK(b != 0);
    CHECK(b != a);                               // generation differs
    CHECK((b & 0xFFFFFFu) == (a & 0xFFFFFFu));  // same slot, new life
    // A stale destroy is a no-op (the new occupant survives), and the new
    // occupant starts clean: unbound even though the previous one was
    // destroyed while... (here it was not bound — the binding-side half of
    // the P2-2 fix is asserted below with a bound previous occupant).
    eng_spatial_source_destroy(a);
    CHECK(eng_spatial_source_get(b, &st) == ENG_SPATIAL_OK);
    CHECK(eng_spatial_bind_voice(a, m, 1) == ENG_SPATIAL_ERR_BAD_ARG);
    CHECK(st.enabled == 1 && st.gain == 1.0f && st.pitch == 1.0f);
    CHECK(eng_spatial_source_bound(b) == 0);
    EngSpatialRenderView rv;
    CHECK(eng_spatial_render_view(a, &rv) == ENG_SPATIAL_ERR_BAD_ARG);

    // --- the hook: a voice carrying a stale handle goes SILENT — it must
    // not be spatialized with the new occupant's render state ---
    enum { N = 8 };
    static float pcm[N];
    fill_mono(pcm, N);

    // b live + right-panned: its voice is audible (the control).
    st.pos[0] = 5.0f;
    CHECK(eng_spatial_source_set(b, &st) == ENG_SPATIAL_OK);
    eng_mix_source_spec spec_b;
    mk_spec(&spec_b, pcm, N, 1, 1.0f, b);
    uint64_t vb = eng_mix_play(m, &spec_b);
    CHECK(vb != 0);
    CHECK(eng_spatial_bind_voice(b, m, vb) == ENG_SPATIAL_OK);
    eng_spatial_update(m);
    static float out[N * 2];
    CHECK(eng_mix_render(m, out, N, NULL) == ENG_MIX_OK);
    for (int f = 0; f < N; f++) {
        CHECK(feq(out[f * 2], 0.0f));       // right-panned: L ~ 0
        CHECK(feq(out[f * 2 + 1], pat(f)));  // R ~ pat (full gain)
    }
    eng_mix_stop(m, vb);
    eng_spatial_listener_destroy(lb);
    CHECK(eng_spatial_active_listener() == 0);
    CHECK(eng_spatial_set_active_listener(lis) == ENG_SPATIAL_OK);

    // The stale voice (spatial_id = a, the slot's previous life): the hook's
    // generation check silences it — without the check the slot would alias
    // onto b's render state and the stale voice would be spatialized by it.
    eng_mix_source_spec spec_a;
    mk_spec(&spec_a, pcm, N, 1, 1.0f, a);
    uint64_t vs = eng_mix_play(m, &spec_a);
    CHECK(vs != 0);
    eng_spatial_update(m);
    memset(out, 0, sizeof(out));
    CHECK(eng_mix_render(m, out, N, NULL) == ENG_MIX_OK);
    for (int i = 0; i < N * 2; i++)
        CHECK(out[i] == 0.0f);  // the stale voice contributes nothing

    // --- a DESTROYED source's voice is silence (the review's P3): update()
    // zeroes the free slot's render entry, so the hook returns 0 — the same
    // dead-handle policy the phonon hook documents ---
    uint64_t c = eng_spatial_source_create();
    CHECK(c != 0);
    eng_mix_source_spec spec_c;
    mk_spec(&spec_c, pcm, N, 1, 1.0f, c);
    uint64_t vc = eng_mix_play(m, &spec_c);
    CHECK(vc != 0);
    CHECK(eng_spatial_bind_voice(c, m, vc) == ENG_SPATIAL_OK);
    eng_spatial_source_destroy(c);  // the voice keeps playing; the source is gone
    eng_spatial_update(m);
    memset(out, 0, sizeof(out));
    CHECK(eng_mix_render(m, out, N, NULL) == ENG_MIX_OK);
    for (int i = 0; i < N * 2; i++)
        CHECK(out[i] == 0.0f);

    // --- a bound source recycled without an intervening worker update ---
    uint64_t d = eng_spatial_source_create();
    CHECK(d != 0);
    CHECK((d & 0xFFFFFFu) == (c & 0xFFFFFFu));  // same slot as the bound c
    CHECK(eng_spatial_source_bound(d) == 0);
    st.pos[0] = 5.0f;  // mk_source defaults + right
    CHECK(eng_spatial_source_set(d, &st) == ENG_SPATIAL_OK);
    eng_mix_source_spec spec_d;
    mk_spec(&spec_d, pcm, N, 1, 1.0f, d);
    uint64_t vd = eng_mix_play(m, &spec_d);
    CHECK(eng_spatial_bind_voice(d, m, vd) == ENG_SPATIAL_OK);
    eng_spatial_unbind_voice(c);  // stale unbind must not affect d
    CHECK(eng_spatial_source_bound(d) == 1);
    eng_spatial_update(m);
    memset(out, 0, sizeof(out));
    CHECK(eng_mix_render(m, out, N, NULL) == ENG_MIX_OK);
    for (int f = 0; f < N; f++) {
        CHECK(feq(out[f * 2], 0.0f));
        CHECK(feq(out[f * 2 + 1], pat(f)));
    }

    // Recycle again before update: neither the old render snapshot nor its
    // binding belongs to the new occupant, even when the voice is reused.
    eng_spatial_source_destroy(d);
    uint64_t e = eng_spatial_source_create();
    CHECK(e != d);
    CHECK((e & 0xFFFFFFu) == (d & 0xFFFFFFu));
    CHECK(eng_spatial_source_bound(e) == 0);
    CHECK(eng_spatial_render_view(e, &rv) == ENG_SPATIAL_OK);
    CHECK(rv.active == 0 && rv.unbound == 0);
    float dry = 1.0f, wet[2];
    EngSpatialRenderFn hook = eng_spatial_render_hook();
    CHECK(hook(NULL, e, &dry, 1, 1, wet, 2) == 0);
    CHECK(hook(NULL, (e & 0xFFFFFFFFu) | ((uint64_t)5 << 32),
               &dry, 1, 1, wet, 2) == 0);
    CHECK(eng_spatial_bind_voice(e, m, vd) == ENG_SPATIAL_OK);
    CHECK(eng_spatial_update(m) == 1);
    CHECK(eng_spatial_source_bound(e) == 1);
    CHECK(eng_spatial_render_view(e, &rv) == ENG_SPATIAL_OK);
    CHECK(rv.active == 1 && rv.voice == vd);

    eng_mix_shutdown(m);
    eng_spatial_reset();
}

// --- the phonon HRTF path (M9-T3 c3): L/R energy ORDERING only (ADR-15 §3) ------------

static void test_phonon_binaural(void)
{
    if (eng_audio_backend() != ENG_AUDIO_BACKEND_PHONON) {
        // The engine-pan sections above are the exact goldens of the
        // degradation path (R-AUDIO-4); nothing phonon-shaped to assert.
        printf("  phonon binaural: skipped (no backend — the exact "
               "engine-pan goldens above cover the fallback)\n");
        return;
    }

    // --- attach: idempotent, mismatched re-attach fails, then the mixer ---
    CHECK(eng_spatial_phonon_attach(48000, 1024) == ENG_SPATIAL_PHONON_OK);
    CHECK(eng_spatial_phonon_attach(48000, 1024) == ENG_SPATIAL_PHONON_OK);
    CHECK(eng_spatial_phonon_attached() == 1);
    CHECK(eng_spatial_phonon_attach(44100, 1024) == ENG_SPATIAL_PHONON_ERR);
    CHECK(eng_spatial_phonon_attach(48000, 2049) == ENG_SPATIAL_PHONON_ERR);

    eng_spatial_reset();
    uint64_t m = eng_mix_init(48000, 2);
    CHECK(eng_mix_set_spatializer(m, eng_spatial_phonon_render_hook(), NULL,
                                  1024) == ENG_MIX_OK);

    // A listener at the origin looking down -z with +y up (mk_listener):
    // +x is the listener's right, -x the left, -z the front.
    uint64_t lis = eng_spatial_listener_create();
    EngSpatialListenerState ls;
    mk_listener(&ls);
    eng_spatial_listener_set(lis, &ls);
    eng_spatial_set_active_listener(lis);

    enum { N = 1024 };
    static float pcm[N];
    fill_mono(pcm, N);
    EngSpatialSourceState st;

    // --- a source to the LEFT (-5,0,0): left-ear dominance (HRTF ILD) ---
    uint64_t src = eng_spatial_source_create();
    mk_source(&st);
    st.pos[0] = -5.0f;
    eng_spatial_source_set(src, &st);
    eng_mix_source_spec spec;
    mk_spec(&spec, pcm, N, 1, 1.0f, src);
    uint64_t v = eng_mix_play(m, &spec);
    CHECK(v != 0);
    CHECK(eng_spatial_bind_voice(src, m, v) == ENG_SPATIAL_OK);
    CHECK(eng_spatial_update(m) == 1);  // one active binding
    static float out[N * 2];
    CHECK(eng_mix_render(m, out, N, NULL) == ENG_MIX_OK);
    double e_l = ch_energy(out, 0, N, 0);
    double e_r = ch_energy(out, 0, N, 1);
    CHECK(e_l > 0.0);              // the voice rendered at all
    CHECK(e_l > e_r);              // left-ear dominance (the ILD)
    // The HRTF path is NOT bit-exact across renders of the same state? It
    // is deterministic per instance state — but the ordering is the
    // portable assertion (ADR-15 §3); no sample goldens here.

    // --- the same source moved RIGHT: the ordering flips (direction sign) -
    // A NEW voice on the same slot exercises the hook's voice-change reset
    // (the previous voice's convolution state must not bleed through).
    eng_mix_stop(m, v);
    st.pos[0] = 5.0f;
    eng_spatial_source_set(src, &st);
    eng_mix_source_spec spec2;
    mk_spec(&spec2, pcm, N, 1, 1.0f, src);
    uint64_t v2 = eng_mix_play(m, &spec2);
    CHECK(v2 != 0);
    CHECK(eng_spatial_bind_voice(src, m, v2) == ENG_SPATIAL_OK);
    eng_spatial_update(m);
    memset(out, 0, sizeof(out));
    CHECK(eng_mix_render(m, out, N, NULL) == ENG_MIX_OK);
    e_l = ch_energy(out, 0, N, 0);
    e_r = ch_energy(out, 0, N, 1);
    CHECK(e_r > 0.0);
    CHECK(e_r > e_l);              // right-ear dominance now

    // --- a stereo dry block (L = pat, R = 0) downmixes to the HRTF path --
    static float st_pcm[N * 2];
    for (int f = 0; f < N; f++) {
        st_pcm[f * 2] = pat(f);
        st_pcm[f * 2 + 1] = 0.0f;
    }
    eng_mix_stop(m, v2);
    st.pos[0] = -5.0f;  // back to the left
    eng_spatial_source_set(src, &st);
    eng_mix_source_spec spec3;
    mk_spec(&spec3, st_pcm, N, 2, 1.0f, src);
    uint64_t v3 = eng_mix_play(m, &spec3);
    CHECK(v3 != 0);
    CHECK(eng_spatial_bind_voice(src, m, v3) == ENG_SPATIAL_OK);
    eng_spatial_update(m);
    memset(out, 0, sizeof(out));
    CHECK(eng_mix_render(m, out, N, NULL) == ENG_MIX_OK);
    CHECK(ch_energy(out, 0, N, 0) > ch_energy(out, 0, N, 1));

    // --- a PARTIAL tail: 1536 frames = one full block + a partial 512; the
    // hook zero-pads the partial up to the block (phonon's exact-block
    // requirement) and emits only the real frames — ordering survives.
    eng_mix_stop(m, v3);
    static float pcm2[N + 512];
    fill_mono(pcm2, N + 512);
    st.pos[0] = -5.0f;
    eng_spatial_source_set(src, &st);
    eng_mix_source_spec spec4;
    mk_spec(&spec4, pcm2, N + 512, 1, 1.0f, src);
    uint64_t v4 = eng_mix_play(m, &spec4);
    CHECK(v4 != 0);
    CHECK(eng_spatial_bind_voice(src, m, v4) == ENG_SPATIAL_OK);
    eng_spatial_update(m);
    static float out2[(N + 512) * 2];
    memset(out2, 0, sizeof(out2));
    CHECK(eng_mix_render(m, out2, N + 512, NULL) == ENG_MIX_OK);
    CHECK(ch_energy(out2, 0, N + 512, 0) > ch_energy(out2, 0, N + 512, 1));
    // The partial block's frames are real audio (not a dropped tail): the
    // last 512 frames carry energy.
    CHECK(ch_energy(out2, N, 512, 0) > 0.0);

    // --- the silence gates: beyond max_distance (gain 0) and disabled ---
    eng_mix_stop(m, v4);
    st.pos[0] = -5.0f;
    st.max_distance = 2.0f;  // 5m away: fully attenuated -> hook returns 0
    eng_spatial_source_set(src, &st);
    eng_mix_source_spec spec5;
    mk_spec(&spec5, pcm, N, 1, 1.0f, src);
    uint64_t v5 = eng_mix_play(m, &spec5);
    CHECK(eng_spatial_bind_voice(src, m, v5) == ENG_SPATIAL_OK);
    eng_spatial_update(m);
    memset(out, 0, sizeof(out));
    CHECK(eng_mix_render(m, out, N, NULL) == ENG_MIX_OK);
    for (int i = 0; i < N * 2; i++)
        CHECK(out[i] == 0.0f);    // silent: the hook returned 0

    st.max_distance = 0.0f;       // attenuation off again
    st.enabled = 0;               // disabled: silent
    eng_spatial_source_set(src, &st);
    eng_mix_source_spec spec6;
    mk_spec(&spec6, pcm, N, 1, 1.0f, src);
    uint64_t v6 = eng_mix_play(m, &spec6);
    CHECK(eng_spatial_bind_voice(src, m, v6) == ENG_SPATIAL_OK);
    eng_spatial_update(m);
    memset(out, 0, sizeof(out));
    CHECK(eng_mix_render(m, out, N, NULL) == ENG_MIX_OK);
    for (int i = 0; i < N * 2; i++)
        CHECK(out[i] == 0.0f);

    // --- unbound: the centered passthrough is pure arithmetic (the same
    // equal-power center as the engine-pan hook) — exact, not ordering ---
    st.enabled = 1;
    eng_spatial_source_set(src, &st);
    uint64_t src_un = eng_spatial_source_create();  // never bound
    eng_mix_source_spec spec7;
    mk_spec(&spec7, pcm, N, 1, 1.0f, src_un);
    uint64_t v7 = eng_mix_play(m, &spec7);
    CHECK(v7 != 0);
    eng_spatial_update(m);
    memset(out, 0, sizeof(out));
    CHECK(eng_mix_render(m, out, N, NULL) == ENG_MIX_OK);
    for (int f = 0; f < N; f++) {
        CHECK(feq(out[f * 2], pat(f) * CENTER));
        CHECK(feq(out[f * 2 + 1], pat(f) * CENTER));
    }

    // --- a dead spatial_id: the hook bounds-checks like the engine-pan one
    // (silence, no crash — the c2 result-swallowing convention) ---
    uint64_t dead = ((uint64_t)9 << 32) | 999u;
    eng_mix_source_spec spec8;
    mk_spec(&spec8, pcm, N, 1, 1.0f, dead);
    uint64_t v8 = eng_mix_play(m, &spec8);
    CHECK(v8 != 0);
    eng_spatial_update(m);
    memset(out, 0, sizeof(out));
    CHECK(eng_mix_render(m, out, N, NULL) == ENG_MIX_OK);
    for (int i = 0; i < N * 2; i++)
        CHECK(out[i] == 0.0f);

    // --- STEREO output mode: the hook delegates to the engine-pan hook —
    // the exact golden path even with phonon attached ---
    eng_spatial_set_output_mode(ENG_SPATIAL_OUTPUT_STEREO);
    eng_mix_stop(m, v7);
    eng_mix_stop(m, v8);
    st.pos[0] = 5.0f;  // right again
    eng_spatial_source_set(src, &st);
    eng_mix_source_spec spec9;
    mk_spec(&spec9, pcm, N, 1, 1.0f, src);
    uint64_t v9 = eng_mix_play(m, &spec9);
    CHECK(eng_spatial_bind_voice(src, m, v9) == ENG_SPATIAL_OK);
    eng_spatial_update(m);
    memset(out, 0, sizeof(out));
    CHECK(eng_mix_render(m, out, N, NULL) == ENG_MIX_OK);
    for (int f = 0; f < N; f++) {
        CHECK(feq(out[f * 2], 0.0f));        // right-panned: L ~ 0
        CHECK(feq(out[f * 2 + 1], pat(f)));  // R ~ pat (full gain)
    }
    eng_spatial_set_output_mode(ENG_SPATIAL_OUTPUT_BINAURAL);

    eng_mix_shutdown(m);
    // Tear down after the last render: the phonon context + shared HRTF go
    // away (the LSan gate would otherwise flag them at exit).
    eng_spatial_phonon_detach();
    CHECK(eng_spatial_phonon_attached() == 0);
    eng_spatial_reset();

    printf("  phonon binaural (L/R ordering + gates + delegation) ok\n");
}

int main(void)
{
    test_lifecycle();
    printf("  lifecycle + pools + sanitization ok\n");
    test_bind();
    printf("  bind/unbind ok\n");
    test_distance_cone_pan();
    printf("  distance + cone + pan (exact) ok\n");
    test_doppler();
    printf("  Doppler (voice pitch) ok\n");
    test_render_two_phase();
    printf("  two-phase render + chunking + degradation ok\n");
    test_voice_end_release();
    printf("  voice-end release + underrun tail ok\n");
    test_disabled_and_unbound();
    printf("  disabled + unbound passthrough ok\n");
    test_misc();
    printf("  output mode + registration + invalid + reset ok\n");
    test_handle_generations();
    printf("  handle generations + stale-handle refusal ok\n");
    test_phonon_binaural();  // prints its own line (skips without phonon)
    printf("PASS audio_spatial\n");
    return 0;
}
