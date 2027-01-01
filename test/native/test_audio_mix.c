// M9-T2 mixer gate: the fixed-size real-time mixer (eng_mix.h) verified
// headless to the exact sample. This is the M9-T2 "headless mixer tests"
// criterion — exact sample counts, loop boundaries, bus gain/mute/solo,
// pause/resume, underrun reporting, and bounded allocation — plus the gain
// chain, pitch, effect sends, channel mapping, and the config-persistence
// get/set surface. Pure CPU + the pure mixer core: no device, no thread, no
// phonon, no display (R-AUDIO-16 headless testability).
//
// Sample buffers are deterministic synthetic patterns (pat(i)), so every
// expected output is computed in-test and compared with a small epsilon —
// the mixer's render path is exact (gain 1 / pitch 1 is a bit copy), and the
// epsilon only absorbs float rounding on the scaled cases.
#include "check.h"

#include <stdio.h>
#include <string.h>

#include "eng_mix.h"

// --- helpers ---------------------------------------------------------------------

// Deterministic per-frame pattern in [-0.5, 0.46875], exactly representable
// (powers of two), distinct per frame index mod 32.
static float pat(int i)
{
    return (float)(i % 32) / 32.0f - 0.5f;
}

static int feq(float a, float b)
{
    float d = a - b;
    return (d < 0.0f ? -d : d) < 1e-5f;
}

static void fill_mono(float* buf, int n)
{
    for (int i = 0; i < n; i++)
        buf[i] = pat(i);
}

static eng_mix_source_spec mk_spec(const float* samples, uint32_t frames,
                                   uint32_t channels, float gain, uint8_t bus)
{
    eng_mix_source_spec s;
    memset(&s, 0, sizeof(s));
    s.samples = samples;
    s.frames = frames;
    s.channels = channels;
    s.gain = gain;
    s.pitch = 1.0f;
    s.bus = bus;
    s.send = 0.0f;
    return s;
}

// Convenience: play a by-value spec (eng_mix_play takes a pointer).
static uint64_t play(uint64_t m, eng_mix_source_spec s)
{
    return eng_mix_play(m, &s);
}

// --- lifecycle ---------------------------------------------------------------------

static void test_init_channels(void)
{
    uint64_t m = eng_mix_init(48000, 2);
    CHECK(m != 0);
    CHECK(eng_mix_channels(m) == 2);
    // zero rate / zero channels -> sane stereo 48k default (eng_audio_init rule)
    uint64_t m2 = eng_mix_init(0, 0);
    CHECK(m2 != 0);
    CHECK(eng_mix_channels(m2) == 2);
    // out-of-range channel count rejected
    CHECK(eng_mix_init(48000, ENG_MIX_MAX_CHANNELS + 1) == 0);
    CHECK(eng_mix_init(48000, 0 - 5) == 0);  // negative
    eng_mix_shutdown(m);
    eng_mix_shutdown(m2);
    // idempotent for a dead handle
    eng_mix_shutdown(m);
}

// --- passthrough + exact sample count ----------------------------------------------

static void test_passthrough_and_count(void)
{
    uint64_t m = eng_mix_init(48000, 2);
    CHECK(m != 0);
    enum { N = 16 };
    static float src[N];
    fill_mono(src, N);
    uint64_t v = play(m, mk_spec(src, N, 1, 1.0f, 0));
    CHECK(v != 0);

    // Sentinel the whole out buffer, render N frames, verify exactly N*2
    // floats written and nothing past them touched (exact sample count).
    enum { OUT_N = N + 8 };
    static float out[OUT_N * 2];
    for (int i = 0; i < OUT_N * 2; i++)
        out[i] = -999.0f;
    CHECK(eng_mix_render(m, out, N, NULL) == ENG_MIX_OK);

    for (int f = 0; f < N; f++) {
        // mono source centered to both stereo channels at unity gain
        CHECK(feq(out[f * 2 + 0], pat(f)));
        CHECK(feq(out[f * 2 + 1], pat(f)));
    }
    // untouched sentinel past the rendered region
    for (int i = N * 2; i < OUT_N * 2; i++)
        CHECK(out[i] == -999.0f);

    eng_mix_shutdown(m);
}

// --- gain: source / bus / master / chain --------------------------------------------

static void test_gain(void)
{
    uint64_t m = eng_mix_init(48000, 2);
    enum { N = 8 };
    static float src[N];
    fill_mono(src, N);
    static float out[N * 2];

    // source gain 0.5, bus 1, master 1.0 -> out = src * 0.5
    uint64_t v = play(m, mk_spec(src, N, 1, 0.5f, 1));
    CHECK(v != 0);
    CHECK(eng_mix_render(m, out, N, NULL) == ENG_MIX_OK);
    for (int f = 0; f < N; f++)
        CHECK(feq(out[f * 2], pat(f) * 0.5f));
    CHECK(eng_mix_stop(m, v) == ENG_MIX_OK);  // free the voice for the next case

    // gain chain: source 0.5 x bus(1) 0.5 x master 0.5 = 0.125 (fresh voice,
    // cursor at 0 — the previous one played to its end)
    CHECK(eng_mix_set_bus_gain(m, 1, 0.5f) == ENG_MIX_OK);
    CHECK(eng_mix_set_master_gain(m, 0.5f) == ENG_MIX_OK);
    uint64_t v2 = play(m, mk_spec(src, N, 1, 0.5f, 1));
    CHECK(v2 != 0);
    CHECK(eng_mix_render(m, out, N, NULL) == ENG_MIX_OK);
    for (int f = 0; f < N; f++)
        CHECK(feq(out[f * 2], pat(f) * 0.125f));

    // master gain getter round-trip
    float g = 0.0f;
    CHECK(eng_mix_get_master_gain(m, &g) == ENG_MIX_OK);
    CHECK(feq(g, 0.5f));

    eng_mix_shutdown(m);
}

// --- mute: source / bus / master (mute keeps playback running) ----------------------

static void test_mute(void)
{
    uint64_t m = eng_mix_init(48000, 2);
    enum { N = 12 };
    static float src[N];
    fill_mono(src, N);
    static float out[N * 2];

    // source on bus 1
    uint64_t v = play(m, mk_spec(src, N, 1, 1.0f, 1));
    CHECK(v != 0);

    // source mute silences but the cursor keeps advancing: mute for frames
    // 0..3, unmute, frames 4..7 must be src[4..7] (not src[0..3]).
    CHECK(eng_mix_set_source_mute(m, v, 1) == ENG_MIX_OK);
    CHECK(eng_mix_render(m, out, 4, NULL) == ENG_MIX_OK);
    for (int f = 0; f < 4; f++)
        CHECK(out[f * 2] == 0.0f);
    CHECK(eng_mix_set_source_mute(m, v, 0) == ENG_MIX_OK);
    CHECK(eng_mix_render(m, out, 4, NULL) == ENG_MIX_OK);
    for (int f = 0; f < 4; f++)
        CHECK(feq(out[f * 2], pat(f + 4)));

    // bus mute silences the whole bus
    CHECK(eng_mix_set_bus_mute(m, 1, 1) == ENG_MIX_OK);
    CHECK(eng_mix_render(m, out, 2, NULL) == ENG_MIX_OK);
    CHECK(out[0] == 0.0f && out[1] == 0.0f);
    CHECK(eng_mix_set_bus_mute(m, 1, 0) == ENG_MIX_OK);

    // master mute silences everything (and the sends), cursor still advances
    CHECK(eng_mix_set_master_mute(m, 1) == ENG_MIX_OK);
    CHECK(eng_mix_render(m, out, 2, NULL) == ENG_MIX_OK);
    CHECK(out[0] == 0.0f);
    int mm = -1;
    CHECK(eng_mix_get_master_mute(m, &mm) == ENG_MIX_OK);
    CHECK(mm == 1);
    CHECK(eng_mix_set_master_mute(m, 0) == ENG_MIX_OK);

    eng_mix_shutdown(m);
}

// --- solo: a soloed sub-bus silences the others --------------------------------------

static void test_solo(void)
{
    uint64_t m = eng_mix_init(48000, 2);
    // Constant, distinct levels over a buffer longer than the three 4-frame
    // renders below (12 frames), so the voices never run out and the expected
    // levels hold regardless of cursor position.
    enum { N = 4, SRC = 16 };
    static float a[SRC], b[SRC];
    for (int i = 0; i < SRC; i++) {
        a[i] = 0.2f;
        b[i] = 0.3f;
    }
    static float out[N * 2];
    uint64_t va = play(m, mk_spec(a, SRC, 1, 1.0f, 1));  // bus 1
    uint64_t vb = play(m, mk_spec(b, SRC, 1, 1.0f, 2));  // bus 2
    CHECK(va != 0 && vb != 0);

    // both audible: out = a + b = 0.5
    CHECK(eng_mix_render(m, out, N, NULL) == ENG_MIX_OK);
    for (int f = 0; f < N; f++)
        CHECK(feq(out[f * 2], 0.5f));

    // solo bus 1 -> bus 2 silenced, out = a = 0.2
    CHECK(eng_mix_set_bus_solo(m, 1, 1) == ENG_MIX_OK);
    CHECK(eng_mix_render(m, out, N, NULL) == ENG_MIX_OK);
    for (int f = 0; f < N; f++)
        CHECK(feq(out[f * 2], 0.2f));

    // unsolo -> both again
    CHECK(eng_mix_set_bus_solo(m, 1, 0) == ENG_MIX_OK);
    CHECK(eng_mix_render(m, out, N, NULL) == ENG_MIX_OK);
    for (int f = 0; f < N; f++)
        CHECK(feq(out[f * 2], 0.5f));

    // bus 0 (master) cannot be soloed
    CHECK(eng_mix_set_bus_solo(m, 0, 1) == ENG_MIX_ERR_BAD_ARG);

    int solo = -1;
    CHECK(eng_mix_get_bus_solo(m, 2, &solo) == ENG_MIX_OK);
    CHECK(solo == 0);

    eng_mix_shutdown(m);
}

// --- pause / resume: pause freezes the cursor ----------------------------------------

static void test_pause_resume(void)
{
    uint64_t m = eng_mix_init(48000, 2);
    enum { N = 15 };
    static float src[N];
    fill_mono(src, N);
    static float out[N * 2];
    uint64_t v = play(m, mk_spec(src, N, 1, 1.0f, 0));
    CHECK(v != 0);

    // frames 0..4 play (cursor -> 5)
    CHECK(eng_mix_render(m, out, 5, NULL) == ENG_MIX_OK);
    for (int f = 0; f < 5; f++)
        CHECK(feq(out[f * 2], pat(f)));

    // pause: frames 5..9 silent, cursor frozen at 5
    CHECK(eng_mix_set_source_pause(m, v, 1) == ENG_MIX_OK);
    int p = -1;
    CHECK(eng_mix_get_source_pause(m, v, &p) == ENG_MIX_OK);
    CHECK(p == 1);
    CHECK(eng_mix_render(m, out, 5, NULL) == ENG_MIX_OK);
    for (int f = 0; f < 5; f++)
        CHECK(out[f * 2] == 0.0f);

    // resume: frames 10..14 continue from src[5..9] (cursor was frozen at 5)
    CHECK(eng_mix_set_source_pause(m, v, 0) == ENG_MIX_OK);
    CHECK(eng_mix_render(m, out, 5, NULL) == ENG_MIX_OK);
    for (int f = 0; f < 5; f++)
        CHECK(feq(out[f * 2], pat(f + 5)));

    eng_mix_shutdown(m);
}

// --- loop boundaries ------------------------------------------------------------------

static void test_loop(void)
{
    uint64_t m = eng_mix_init(48000, 2);
    enum { N = 16 };
    static float src[N];
    fill_mono(src, N);
    static float out[10 * 2];

    // loop_start=0, loop_end=4: out[f] = src[f % 4]
    eng_mix_source_spec s = mk_spec(src, N, 1, 1.0f, 0);
    s.loop = 1;
    s.loop_start = 0;
    s.loop_end = 4;
    uint64_t v = eng_mix_play(m, &s);
    CHECK(v != 0);
    CHECK(eng_mix_render(m, out, 10, NULL) == ENG_MIX_OK);
    for (int f = 0; f < 10; f++)
        CHECK(feq(out[f * 2], pat(f % 4)));

    // invalid loop points rejected
    eng_mix_source_spec bad = mk_spec(src, N, 1, 1.0f, 0);
    bad.loop = 1;
    bad.loop_start = 8;
    bad.loop_end = 4;  // start >= end
    CHECK(eng_mix_play(m, &bad) == 0);

    // set_source_loop at runtime + getter round-trip
    CHECK(eng_mix_set_source_loop(m, v, 1, 2, 6) == ENG_MIX_OK);
    int loop = -1;
    uint32_t ls = 0, le = 0;
    CHECK(eng_mix_get_source_loop(m, v, &loop, &ls, &le) == ENG_MIX_OK);
    CHECK(loop == 1 && ls == 2 && le == 6);

    eng_mix_shutdown(m);
}

// --- underrun reporting ----------------------------------------------------------------

static void test_underrun(void)
{
    uint64_t m = eng_mix_init(48000, 2);
    enum { SRC = 10, RENDER = 15 };
    static float src[SRC];
    fill_mono(src, SRC);
    static float out[RENDER * 2];
    uint64_t v = play(m, mk_spec(src, SRC, 1, 1.0f, 0));
    CHECK(v != 0);

    CHECK(eng_mix_underruns(m) == 0);
    CHECK(eng_mix_render(m, out, RENDER, NULL) == ENG_MIX_OK);

    // frames 0..9 play, frames 10..14 are silent (tail-cut, never block)
    for (int f = 0; f < SRC; f++)
        CHECK(feq(out[f * 2], pat(f)));
    for (int f = SRC; f < RENDER; f++)
        CHECK(out[f * 2] == 0.0f);

    // exactly one underrun, and the voice is no longer active
    CHECK(eng_mix_underruns(m) == 1);
    CHECK(eng_mix_source_active(m, v) == 0);
    CHECK(eng_mix_active_sources(m) == 0);

    // reset works
    CHECK(eng_mix_reset_underruns(m) == ENG_MIX_OK);
    CHECK(eng_mix_underruns(m) == 0);

    eng_mix_shutdown(m);
}

// --- bounded allocation: the voice pool never grows ------------------------------------

static void test_bounded_pool(void)
{
    uint64_t m = eng_mix_init(48000, 2);
    CHECK(m != 0);
    static float buf[16];
    fill_mono(buf, 16);

    // Fill the pool to exactly ENG_MIX_MAX_SOURCES; every play succeeds.
    uint64_t handles[ENG_MIX_MAX_SOURCES];
    for (int i = 0; i < ENG_MIX_MAX_SOURCES; i++) {
        handles[i] = play(m, mk_spec(buf, 16, 1, 1.0f, 0));
        CHECK(handles[i] != 0);
    }
    CHECK(eng_mix_active_sources(m) == (uint32_t)ENG_MIX_MAX_SOURCES);

    // One more: the pool is full (nothing finished to recycle) -> clean
    // failure, never an allocation.
    CHECK(play(m, mk_spec(buf, 16, 1, 1.0f, 0)) == 0);
    CHECK(strstr(eng_mix_last_error(), "full") != NULL);

    // Stopping one voice frees its slot for a new play (bounded reuse).
    CHECK(eng_mix_stop(m, handles[0]) == ENG_MIX_OK);
    CHECK(play(m, mk_spec(buf, 16, 1, 1.0f, 0)) != 0);

    eng_mix_shutdown(m);
}

// --- pitch: cursor advances by `pitch` source frames per output frame ------------------

static void test_pitch(void)
{
    uint64_t m = eng_mix_init(48000, 2);
    enum { N = 8 };
    static float src[32];
    fill_mono(src, 32);
    static float out[N * 2];
    eng_mix_source_spec s = mk_spec(src, 32, 1, 1.0f, 0);
    s.pitch = 2.0f;  // twice as fast: out[f] = src[2f]
    uint64_t v = eng_mix_play(m, &s);
    CHECK(v != 0);
    CHECK(eng_mix_render(m, out, N, NULL) == ENG_MIX_OK);
    for (int f = 0; f < N; f++)
        CHECK(feq(out[f * 2], pat(2 * f)));

    float p = 0.0f;
    CHECK(eng_mix_get_source_pitch(m, v, &p) == ENG_MIX_OK);
    CHECK(feq(p, 2.0f));
    // pitch <= 0 clamps to 1.0 (never a stall / divide-by-zero)
    CHECK(eng_mix_set_source_pitch(m, v, 0.0f) == ENG_MIX_OK);
    CHECK(eng_mix_get_source_pitch(m, v, &p) == ENG_MIX_OK);
    CHECK(feq(p, 1.0f));

    eng_mix_shutdown(m);
}

// --- effect sends: the pre-master send tap ------------------------------------------------

static void test_send(void)
{
    uint64_t m = eng_mix_init(48000, 2);
    enum { N = 5 };
    static float src[N];
    fill_mono(src, N);
    static float out[N * 2], send_out[N * 2];
    eng_mix_source_spec s = mk_spec(src, N, 1, 1.0f, 0);
    s.send = 0.5f;
    uint64_t v = eng_mix_play(m, &s);
    CHECK(v != 0);
    CHECK(eng_mix_render(m, out, N, send_out) == ENG_MIX_OK);
    for (int f = 0; f < N; f++) {
        // dry: src x 1.0 (source) x 1.0 (master bus) x 1.0 (master)
        CHECK(feq(out[f * 2], pat(f)));
        // send: the same pre-master contribution x send level 0.5
        CHECK(feq(send_out[f * 2], pat(f) * 0.5f));
    }
    float send = 0.0f;
    CHECK(eng_mix_get_source_send(m, v, &send) == ENG_MIX_OK);
    CHECK(feq(send, 0.5f));
    // send clamped to [0,1]
    CHECK(eng_mix_set_source_send(m, v, 2.0f) == ENG_MIX_OK);
    CHECK(eng_mix_get_source_send(m, v, &send) == ENG_MIX_OK);
    CHECK(feq(send, 1.0f));

    eng_mix_shutdown(m);
}

// --- channel mapping: stereo source down-mixed to a mono output --------------------------

static void test_channel_map_stereo_mono(void)
{
    uint64_t m = eng_mix_init(48000, 1);  // mono output
    CHECK(eng_mix_channels(m) == 1);
    enum { N = 4 };
    static float src[N * 2];  // interleaved stereo
    for (int i = 0; i < N; i++) {
        src[i * 2 + 0] = 0.2f;  // L
        src[i * 2 + 1] = 0.6f;  // R
    }
    static float out[N];
    uint64_t v = play(m, mk_spec(src, N, 2, 1.0f, 0));
    CHECK(v != 0);
    CHECK(eng_mix_render(m, out, N, NULL) == ENG_MIX_OK);
    for (int f = 0; f < N; f++)
        CHECK(feq(out[f], 0.4f));  // (0.2 + 0.6) / 2

    eng_mix_shutdown(m);
}

// --- config-persistence surface: every knob round-trips through get/set ------------------

static void test_state_roundtrip(void)
{
    uint64_t m = eng_mix_init(48000, 2);
    enum { N = 4 };
    static float src[N];
    fill_mono(src, N);
    uint64_t v = play(m, mk_spec(src, N, 1, 1.0f, 1));
    CHECK(v != 0);

    CHECK(eng_mix_set_source_gain(m, v, 0.7f) == ENG_MIX_OK);
    CHECK(eng_mix_set_source_pitch(m, v, 1.3f) == ENG_MIX_OK);
    CHECK(eng_mix_set_source_mute(m, v, 1) == ENG_MIX_OK);
    CHECK(eng_mix_set_source_pause(m, v, 1) == ENG_MIX_OK);
    CHECK(eng_mix_set_source_send(m, v, 0.4f) == ENG_MIX_OK);
    CHECK(eng_mix_set_source_bus(m, v, 3) == ENG_MIX_OK);
    CHECK(eng_mix_set_bus_gain(m, 2, 0.6f) == ENG_MIX_OK);
    CHECK(eng_mix_set_bus_mute(m, 2, 1) == ENG_MIX_OK);
    CHECK(eng_mix_set_master_gain(m, 0.9f) == ENG_MIX_OK);

    float f = 0.0f;
    int32_t i32 = 0;
    uint32_t u32 = 0;
    CHECK(eng_mix_get_source_gain(m, v, &f) == ENG_MIX_OK && feq(f, 0.7f));
    CHECK(eng_mix_get_source_pitch(m, v, &f) == ENG_MIX_OK && feq(f, 1.3f));
    CHECK(eng_mix_get_source_mute(m, v, &i32) == ENG_MIX_OK && i32 == 1);
    CHECK(eng_mix_get_source_pause(m, v, &i32) == ENG_MIX_OK && i32 == 1);
    CHECK(eng_mix_get_source_send(m, v, &f) == ENG_MIX_OK && feq(f, 0.4f));
    CHECK(eng_mix_get_source_bus(m, v, &u32) == ENG_MIX_OK && u32 == 3);
    CHECK(eng_mix_get_bus_gain(m, 2, &f) == ENG_MIX_OK && feq(f, 0.6f));
    CHECK(eng_mix_get_bus_mute(m, 2, &i32) == ENG_MIX_OK && i32 == 1);
    CHECK(eng_mix_get_master_gain(m, &f) == ENG_MIX_OK && feq(f, 0.9f));

    eng_mix_shutdown(m);
}

// --- stale voice handles never resolve to a recycled slot (nightly review P2-1) ---------

static void test_stale_voice_handle(void)
{
    uint64_t m = eng_mix_init(48000, 2);
    enum { N = 4 };
    static float src[N];
    fill_mono(src, N);
    static float out[16];

    uint64_t v1 = play(m, mk_spec(src, N, 1, 1.0f, 0));
    CHECK(v1 != 0);
    // v1 runs past its 4-frame buffer and finishes (the slot is kept).
    CHECK(eng_mix_render(m, out, 8, NULL) == ENG_MIX_OK);
    CHECK(eng_mix_source_active(m, v1) == 0);

    // Stop v1: the slot frees. The next play reuses it (the first free
    // slot of a fresh mixer is deterministic: slot 0).
    CHECK(eng_mix_stop(m, v1) == ENG_MIX_OK);
    uint64_t v2 = play(m, mk_spec(src, N, 1, 1.0f, 0));
    CHECK(v2 != 0);
    CHECK(v2 != v1);  // same slot, fresh generation -> a distinct handle

    // The stale v1 handle must be REFUSED — it must never resolve to
    // v2 (before the generation counter, stop(v1) killed v2: the
    // slot-reuse window the nightly review flagged).
    CHECK(eng_mix_stop(m, v1) == ENG_MIX_ERR_BAD_ARG);
    CHECK(eng_mix_source_active(m, v2) == 1);  // v2 untouched
    CHECK(eng_mix_stop(m, v2) == ENG_MIX_OK);

    // Reuse the same slot beyond the previous 8-bit generation wrap.
    for (int i = 0; i < 256; i++) {
        uint64_t v = play(m, mk_spec(src, N, 1, 1.0f, 0));
        CHECK(v != 0 && v != v1);
        CHECK(eng_mix_stop(m, v1) == ENG_MIX_ERR_BAD_ARG);
        CHECK(eng_mix_source_active(m, v1) == ENG_MIX_ERR_BAD_ARG);
        CHECK(eng_mix_source_active(m, v) == 1);
        CHECK(eng_mix_stop(m, v) == ENG_MIX_OK);
    }
    eng_mix_shutdown(m);
}

// --- a long-clip cursor never stalls (nightly review P2-2) ------------------------------
// A float cursor loses integer precision past 2^24 frames (~349 s at
// 48 kHz): pos + 1.0f stops advancing and the voice never exhausts. The
// double cursor exhausts exactly. Pinned with a clip just past the
// 2^24 threshold — 16777217 frames, calloc'd (zero-filled; the CONTENT
// is irrelevant, only the cursor arithmetic is under test).

static void test_long_clip_cursor(void)
{
    const uint32_t FRAMES = (1u << 24) + 1u;  // one past the stall point
    float* src = (float*)calloc(FRAMES, sizeof(float));
    CHECK(src != NULL);
    if (src == NULL) return;

    uint64_t m = eng_mix_init(48000, 2);
    CHECK(m != 0);
    uint64_t v = play(m, mk_spec(src, FRAMES, 1, 1.0f, 0));
    CHECK(v != 0);

    // Render the whole clip in bounded chunks (the cursor crosses 2^24 —
    // the old float cursor stalled HERE and the voice never finished).
    static float out[4096 * 2];
    const uint64_t TOTAL = (uint64_t)FRAMES + 8u;
    uint64_t done = 0;
    int finished = 0;
    while (done < TOTAL) {
        uint64_t left = TOTAL - done;
        uint32_t chunk = left < 4096u ? (uint32_t)left : 4096u;
        if (eng_mix_render(m, out, chunk, NULL) != ENG_MIX_OK) break;
        done += chunk;
        if (eng_mix_source_active(m, v) == 0) { finished = 1; break; }
    }
    CHECK(finished);                    // exhaustion reached, not stalled
    CHECK(eng_mix_underruns(m) == 1);   // exactly one exhaustion report
    eng_mix_shutdown(m);
    free(src);
}

// --- invalid handles / args fail safely ---------------------------------------------------

static void test_invalid(void)
{
    uint64_t m = eng_mix_init(48000, 2);
    CHECK(m != 0);
    static float src[4];
    fill_mono(src, 4);
    uint64_t v = play(m, mk_spec(src, 4, 1, 1.0f, 0));
    CHECK(v != 0);
    static float out[8];

    CHECK(eng_mix_render(0, out, 4, NULL) == ENG_MIX_ERR_BAD_ARG);
    CHECK(eng_mix_render(m + 0x100000000ull, out, 4, NULL) == ENG_MIX_ERR_BAD_ARG);
    CHECK(eng_mix_render(m, NULL, 4, NULL) == ENG_MIX_ERR_BAD_ARG);  // null out
    CHECK(eng_mix_render(m, out, 0, NULL) == ENG_MIX_OK);            // 0 frames ok
    CHECK(eng_mix_stop(0, 0) == ENG_MIX_ERR_BAD_ARG);
    CHECK(eng_mix_stop(m, v + 0x100000000ull) == ENG_MIX_ERR_BAD_ARG);  // bad source
    CHECK(eng_mix_stop(v, v) == ENG_MIX_ERR_BAD_ARG);                   // source as mixer
    CHECK(eng_mix_set_source_gain(0, v, 1.0f) == ENG_MIX_ERR_BAD_ARG);
    CHECK(eng_mix_set_source_bus(m, v, ENG_MIX_MAX_BUSES) == ENG_MIX_ERR_BAD_ARG);
    CHECK(eng_mix_set_bus_gain(m, ENG_MIX_MAX_BUSES, 1.0f) == ENG_MIX_ERR_BAD_ARG);
    CHECK(eng_mix_source_active(0, v) == ENG_MIX_ERR_BAD_ARG);
    CHECK(eng_mix_channels(0) == 0);
    CHECK(eng_mix_underruns(0) == 0);
    CHECK(eng_mix_active_sources(0) == 0);
    // a voice handle is rejected on a different mixer
    uint64_t m2 = eng_mix_init(48000, 2);
    CHECK(eng_mix_stop(m2, v) == ENG_MIX_ERR_BAD_ARG);

    eng_mix_shutdown(m);
    eng_mix_shutdown(m2);
}

int main(void)
{
    test_init_channels();
    printf("  init/channels ok\n");
    test_passthrough_and_count();
    printf("  passthrough + exact sample count ok\n");
    test_gain();
    printf("  gain chain ok\n");
    test_mute();
    printf("  mute (source/bus/master, cursor keeps running) ok\n");
    test_solo();
    printf("  solo ok\n");
    test_pause_resume();
    printf("  pause/resume (cursor freezes) ok\n");
    test_loop();
    printf("  loop boundaries ok\n");
    test_underrun();
    printf("  underrun reporting ok\n");
    test_bounded_pool();
    printf("  bounded allocation ok\n");
    test_pitch();
    printf("  pitch ok\n");
    test_send();
    printf("  effect sends ok\n");
    test_channel_map_stereo_mono();
    printf("  channel mapping ok\n");
    test_state_roundtrip();
    printf("  config state round-trip ok\n");
    test_stale_voice_handle();
    printf("  stale voice handles ok\n");
    test_long_clip_cursor();
    printf("  long-clip cursor ok\n");
    test_invalid();
    printf("  invalid handles ok\n");
    printf("PASS audio_mix\n");
    return 0;
}