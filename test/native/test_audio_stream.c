// M9-T2 stream/clip gate: the decode + streaming layer (eng_stream.h)
// verified headless to the exact sample. This is the M9-T2 "fixture clips
// decode and stream with a stable hash" criterion — the preload (clip) and
// on-demand (stream) paths must reproduce the c1 decode goldens
// bit-for-bit — plus loop boundaries (intro-once + region wrap, chunked
// across many wraps), bounded reads (exact counts, sentinel, partial EOF,
// AT_END), progress queries, preload/unload lifecycle, the fixed pools'
// bounded FULL behavior, and invalid/cross-family handle safety.
//
// Pure CPU + the vendored miniaudio decoders: no device, no thread, no
// phonon, no display (R-AUDIO-16 headless testability); runs under every
// preset (dev/ci/asan).
#include "check.h"

#include <stdio.h>
#include <string.h>

#include "eng_mix.h"
#include "eng_stream.h"

#ifndef ENG_AUDIO_FIXTURE_DIR
#define ENG_AUDIO_FIXTURE_DIR "test/fixtures/audio"
#endif

// --- helpers ---------------------------------------------------------------------

// Stable hash (FNV-1a over the decoded f32 bytes) — same as
// test_audio_decode.c; pins the exact decoded samples.
static unsigned long long hash_f32(const float* p, size_t n)
{
    unsigned long long h = 1469598103934665603ULL;
    const unsigned char* b = (const unsigned char*)p;
    for (size_t i = 0; i < n * sizeof(float); i++) {
        h ^= b[i];
        h *= 1099511628211ULL;
    }
    return h;
}

// Decoded-clip goldens — the SAME pinned constants as test_audio_decode.c
// (clip.wav/clip.flac stereo 2 s, click.wav/click.flac mono 0.25 s @ 48
// kHz; the clip golden is the 2026-12-30 full-buffer re-pin). The
// clip/stream paths must reproduce them bit-for-bit over the WHOLE buffer
// (hash_f32 takes a float count: frames x channels).
#define GOLDEN_CLIP_HASH  0x206970f723b37ffdULL
#define GOLDEN_CLICK_HASH 0x1c039d3787036797ULL

static void fixture_path(char* buf, size_t cap, const char* name)
{
    snprintf(buf, cap, "%s/%s", ENG_AUDIO_FIXTURE_DIR, name);
}

// --- clips: preload + golden hashes ------------------------------------------------

static void test_clip_load_golden(void)
{
    char path[512];

    fixture_path(path, sizeof(path), "clip.wav");
    uint64_t clip = eng_clip_load(path, 0, 0);
    CHECK(clip != 0);
    CHECK(eng_clip_frames(clip) == 96000);
    CHECK(eng_clip_channels(clip) == 2);
    CHECK(eng_clip_sample_rate(clip) == 48000);
    const float* smp = eng_clip_samples(clip);
    CHECK(smp != NULL);
    // The preload path reproduces the c1 one-shot decode golden exactly.
    CHECK(hash_f32(smp, (size_t)96000 * 2) == GOLDEN_CLIP_HASH);
    CHECK(eng_clip_free(clip) == ENG_STREAM_OK);
    // Dead handle: everything reports dead.
    CHECK(eng_clip_samples(clip) == NULL);
    CHECK(eng_clip_frames(clip) == 0);
    CHECK(eng_clip_channels(clip) == 0);
    CHECK(eng_clip_sample_rate(clip) == 0);
    CHECK(eng_clip_free(clip) == ENG_STREAM_ERR_BAD_ARG);

    // FLAC preloads to the same samples (lossless pair, preload path).
    fixture_path(path, sizeof(path), "click.flac");
    clip = eng_clip_load(path, 0, 0);
    CHECK(clip != 0);
    CHECK(eng_clip_frames(clip) == 12000);
    CHECK(eng_clip_channels(clip) == 1);
    CHECK(eng_clip_sample_rate(clip) == 48000);
    CHECK(hash_f32(eng_clip_samples(clip), 12000) == GOLDEN_CLICK_HASH);
    CHECK(eng_clip_free(clip) == ENG_STREAM_OK);
}

// The clip's buffer feeds a mixer voice directly (the samples-pointer
// contract): a mono click over a stereo mixer is centered, and gain 1 /
// pitch 1 is a bit copy (eng_mix's exactness).
static void test_clip_feeds_mixer(void)
{
    char path[512];
    fixture_path(path, sizeof(path), "click.wav");
    uint64_t clip = eng_clip_load(path, 0, 0);
    CHECK(clip != 0);

    uint64_t mix = eng_mix_init(48000, 2);
    CHECK(mix != 0);
    eng_mix_source_spec spec;
    memset(&spec, 0, sizeof(spec));
    spec.samples = eng_clip_samples(clip);
    spec.frames = (uint32_t)eng_clip_frames(clip);
    spec.channels = eng_clip_channels(clip);
    spec.gain = 1.0f;
    spec.pitch = 1.0f;
    spec.bus = 0;
    uint64_t voice = eng_mix_play(mix, &spec);
    CHECK(voice != 0);

    static float out[12000 * 2];
    CHECK(eng_mix_render(mix, out, 12000, NULL) == ENG_MIX_OK);
    const float* click = eng_clip_samples(clip);
    for (int f = 0; f < 12000; f++) {
        CHECK(out[f * 2] == click[f]);
        CHECK(out[f * 2 + 1] == click[f]);
    }
    CHECK(eng_mix_stop(mix, voice) == ENG_MIX_OK);
    eng_mix_shutdown(mix);
    CHECK(eng_clip_free(clip) == ENG_STREAM_OK);
}

// --- streams: format, golden hashes, bounded reads -----------------------------------

static void test_stream_format(void)
{
    char path[512];
    fixture_path(path, sizeof(path), "clip.wav");
    uint64_t st = eng_stream_open(path, 0, 0);
    CHECK(st != 0);
    CHECK(eng_stream_channels(st) == 2);
    CHECK(eng_stream_sample_rate(st) == 48000);
    CHECK(eng_stream_length(st) == 96000);
    CHECK(eng_stream_cursor(st) == 0);
    CHECK(eng_stream_progress(st) == 0.0f);
    CHECK(eng_stream_close(st) == ENG_STREAM_OK);
}

static void test_stream_golden(void)
{
    char path[512];
    static float buf[96000 * 2];

    // Stream clip.wav in 1000-frame chunks: the streamed samples must be
    // bit-identical to the one-shot decode (the c1 golden).
    fixture_path(path, sizeof(path), "clip.wav");
    uint64_t st = eng_stream_open(path, 0, 0);
    CHECK(st != 0);
    uint32_t got_total = 0;
    while (got_total < 96000) {
        uint32_t got = 0;
        int32_t r = eng_stream_read(st, buf + (size_t)got_total * 2, 1000, &got);
        CHECK(r == ENG_STREAM_OK);
        CHECK(got == 1000);
        got_total += got;
    }
    CHECK(got_total == 96000);
    CHECK(hash_f32(buf, (size_t)96000 * 2) == GOLDEN_CLIP_HASH);
    // One more read: exhausted, zero frames.
    uint32_t got = 12345;
    CHECK(eng_stream_read(st, buf, 100, &got) == ENG_STREAM_AT_END);
    CHECK(got == 0);
    CHECK(eng_stream_close(st) == ENG_STREAM_OK);

    // FLAC streams to the same samples (lossless pair, stream path).
    fixture_path(path, sizeof(path), "clip.flac");
    st = eng_stream_open(path, 0, 0);
    CHECK(st != 0);
    got_total = 0;
    while (got_total < 96000) {
        uint32_t got = 0;
        CHECK(eng_stream_read(st, buf + (size_t)got_total * 2, 1000, &got)
              == ENG_STREAM_OK);
        got_total += got;
    }
    CHECK(hash_f32(buf, (size_t)96000 * 2) == GOLDEN_CLIP_HASH);
    CHECK(eng_stream_close(st) == ENG_STREAM_OK);
}

static void test_stream_bounded_reads(void)
{
    char path[512];
    fixture_path(path, sizeof(path), "click.wav");

    // Exact bounded counts + sentinel: a 7-frame read writes exactly 7
    // frames and never touches the frame after.
    static float buf[64];
    float sentinel;
    memset(&sentinel, 0x7F, sizeof(sentinel));  // 0x7F7F7F7F ~ 6.7e12: not a sample
    memset(buf, 0x7F, sizeof(buf));
    uint64_t st = eng_stream_open(path, 0, 0);
    CHECK(st != 0);
    CHECK(eng_stream_channels(st) == 1);
    uint32_t got = 999;
    CHECK(eng_stream_read(st, buf, 7, &got) == ENG_STREAM_OK);
    CHECK(got == 7);
    CHECK(eng_stream_cursor(st) == 7);
    CHECK(buf[7] == sentinel);

    // max_frames == 0 is a documented no-op: OK, zero frames, cursor unmoved.
    got = 999;
    CHECK(eng_stream_read(st, buf, 0, &got) == ENG_STREAM_OK);
    CHECK(got == 0);
    CHECK(eng_stream_cursor(st) == 7);
    CHECK(eng_stream_close(st) == ENG_STREAM_OK);

    // Partial read at the end: 11999 frames, then 1 frame (the stream ends
    // mid-request), then AT_END with zero.
    static float big[12000];
    uint64_t st2 = eng_stream_open(path, 0, 0);
    CHECK(st2 != 0);
    got = 0;
    CHECK(eng_stream_read(st2, big, 11999, &got) == ENG_STREAM_OK);
    CHECK(got == 11999);
    got = 0;
    CHECK(eng_stream_read(st2, big, 100, &got) == ENG_STREAM_OK);
    CHECK(got == 1);
    got = 999;
    CHECK(eng_stream_read(st2, big, 100, &got) == ENG_STREAM_AT_END);
    CHECK(got == 0);
    CHECK(eng_stream_close(st2) == ENG_STREAM_OK);
}

// --- streams: loop boundaries ----------------------------------------------------------

static void test_stream_loop(void)
{
    char path[512];
    fixture_path(path, sizeof(path), "click.wav");

    // Reference: the whole file, one read (keeps the test on the stream path).
    static float orig[12000];
    uint64_t ref = eng_stream_open(path, 0, 0);
    CHECK(ref != 0);
    uint32_t got = 0;
    CHECK(eng_stream_read(ref, orig, 12000, &got) == ENG_STREAM_OK);
    CHECK(got == 12000);
    CHECK(eng_stream_close(ref) == ENG_STREAM_OK);

    // Full-region loop: out[f] == orig[f % 4000], wrapping inside one read
    // and across reads.
    uint64_t st = eng_stream_open(path, 0, 0);
    CHECK(st != 0);
    CHECK(eng_stream_set_loop(st, 0, 4000) == ENG_STREAM_OK);
    uint64_t ls = 999, le = 999;
    CHECK(eng_stream_get_loop(st, &ls, &le) == ENG_STREAM_OK);
    CHECK(ls == 0 && le == 4000);
    static float out[12000];  // big enough for the whole-file loop read below
    got = 0;
    CHECK(eng_stream_read(st, out, 10000, &got) == ENG_STREAM_OK);
    CHECK(got == 10000);
    for (int f = 0; f < 10000; f++)
        CHECK(out[f] == orig[f % 4000]);
    CHECK(eng_stream_cursor(st) < 4000);  // wrapped inside the region

    // Offset region + intro: set_loop(2000, 6000) — the intro [0, 2000)
    // plays once, then the region repeats. Chunked reads (997 = prime)
    // force many wraps across read boundaries, each still exact.
    CHECK(eng_stream_close(st) == ENG_STREAM_OK);
    st = eng_stream_open(path, 0, 0);
    CHECK(st != 0);
    CHECK(eng_stream_set_loop(st, 2000, 6000) == ENG_STREAM_OK);
    int f_out = 0;
    while (f_out < 9970) {
        uint32_t want = (uint32_t)(9970 - f_out);
        if (want > 997)
            want = 997;
        uint32_t g = 0;
        CHECK(eng_stream_read(st, out + f_out, want, &g) == ENG_STREAM_OK);
        CHECK(g == want);
        for (uint32_t i = 0; i < g; i++) {
            int f = f_out + (int)i;
            float expect = f < 2000 ? orig[f] : orig[2000 + ((f - 2000) % 4000)];
            CHECK(out[f] == expect);
        }
        f_out += (int)g;
    }
    CHECK(eng_stream_cursor(st) >= 2000 && eng_stream_cursor(st) < 6000);

    // loop_end == 0 means "the end of the file": loop the whole click and
    // never report AT_END.
    CHECK(eng_stream_close(st) == ENG_STREAM_OK);
    st = eng_stream_open(path, 0, 0);
    CHECK(st != 0);
    CHECK(eng_stream_set_loop(st, 0, 0) == ENG_STREAM_OK);
    CHECK(eng_stream_get_loop(st, &ls, &le) == ENG_STREAM_OK);
    CHECK(ls == 0 && le == 12000);
    got = 0;
    CHECK(eng_stream_read(st, out, 12000, &got) == ENG_STREAM_OK);
    CHECK(got == 12000);
    for (int f = 0; f < 12000; f++)
        CHECK(out[f] == orig[f]);  // first pass: the file itself
    got = 0;
    CHECK(eng_stream_read(st, out, 5000, &got) == ENG_STREAM_OK);  // wrapped
    CHECK(got == 5000);
    for (int f = 0; f < 5000; f++)
        CHECK(out[f] == orig[f]);

    // Clearing the loop: reads run to EOF, then AT_END (clear does not move
    // the cursor — it is at 5000 after the wrapped read above).
    CHECK(eng_stream_clear_loop(st) == ENG_STREAM_OK);
    got = 0;
    CHECK(eng_stream_read(st, out, 7000, &got) == ENG_STREAM_OK);
    CHECK(got == 7000);  // exactly to EOF
    got = 999;
    CHECK(eng_stream_read(st, out, 100, &got) == ENG_STREAM_AT_END);
    CHECK(got == 0);
    CHECK(eng_stream_close(st) == ENG_STREAM_OK);
}

static void test_stream_loop_validation(void)
{
    char path[512];
    fixture_path(path, sizeof(path), "clip.wav");
    uint64_t st = eng_stream_open(path, 0, 0);
    CHECK(st != 0);
    CHECK(eng_stream_set_loop(st, 5000, 3000) == ENG_STREAM_ERR_BAD_ARG);  // start >= end
    CHECK(eng_stream_set_loop(st, 0, 96001) == ENG_STREAM_ERR_BAD_ARG);    // end > length
    CHECK(eng_stream_set_loop(st, 96000, 0) == ENG_STREAM_ERR_BAD_ARG);    // end->length, start >= end
    CHECK(eng_stream_set_loop(st, 48000, 96000) == ENG_STREAM_OK);
    uint64_t ls = 999, le = 999;
    CHECK(eng_stream_get_loop(st, &ls, &le) == ENG_STREAM_OK);
    CHECK(ls == 48000 && le == 96000);
    CHECK(eng_stream_clear_loop(st) == ENG_STREAM_OK);
    CHECK(eng_stream_get_loop(st, &ls, &le) == ENG_STREAM_OK);
    CHECK(ls == 0 && le == 0);  // no loop set -> (0, 0)
    CHECK(eng_stream_close(st) == ENG_STREAM_OK);
}

// --- streams: progress ------------------------------------------------------------------

static void test_stream_progress(void)
{
    char path[512];
    fixture_path(path, sizeof(path), "clip.wav");
    uint64_t st = eng_stream_open(path, 0, 0);
    CHECK(st != 0);
    static float buf[48000 * 2];
    uint32_t got = 0;
    CHECK(eng_stream_read(st, buf, 48000, &got) == ENG_STREAM_OK);
    CHECK(got == 48000);
    CHECK(eng_stream_cursor(st) == 48000);
    CHECK(eng_stream_progress(st) > 0.4999f && eng_stream_progress(st) < 0.5001f);

    // Looping: progress is relative to the region. The cursor sits exactly
    // on loop_end, so progress clamps to 1 until the next read wraps.
    CHECK(eng_stream_set_loop(st, 0, 48000) == ENG_STREAM_OK);
    CHECK(eng_stream_progress(st) > 0.9999f);
    got = 0;
    CHECK(eng_stream_read(st, buf, 24000, &got) == ENG_STREAM_OK);
    CHECK(eng_stream_cursor(st) == 24000);  // wrapped to the region start
    CHECK(eng_stream_progress(st) > 0.4999f && eng_stream_progress(st) < 0.5001f);
    CHECK(eng_stream_close(st) == ENG_STREAM_OK);
}

// --- lifecycle + pools + invalid handles ---------------------------------------------------

static void test_stream_lifecycle(void)
{
    char path[512];
    fixture_path(path, sizeof(path), "click.wav");

    // Open -> read -> close -> reopen: the lifecycle is clean and the slot
    // is reused with a fresh decoder (cursor back at the start).
    uint64_t st = eng_stream_open(path, 0, 0);
    CHECK(st != 0);
    static float buf[12000];
    uint32_t got = 0;
    CHECK(eng_stream_read(st, buf, 100, &got) == ENG_STREAM_OK);
    CHECK(got == 100);
    CHECK(eng_stream_close(st) == ENG_STREAM_OK);
    CHECK(eng_stream_close(st) == ENG_STREAM_ERR_BAD_ARG);  // dead
    uint64_t st2 = eng_stream_open(path, 0, 0);
    CHECK(st2 != 0);
    CHECK(eng_stream_cursor(st2) == 0);  // fresh decoder: back at the start
    got = 0;
    CHECK(eng_stream_read(st2, buf, 100, &got) == ENG_STREAM_OK);
    CHECK(got == 100);
    CHECK(eng_stream_cursor(st2) == 100);
    CHECK(eng_stream_close(st2) == ENG_STREAM_OK);

    // Bad paths / nulls fail clean, with a message.
    CHECK(eng_stream_open("no_such_file.wav", 0, 0) == 0);
    CHECK(strlen(eng_stream_last_error()) > 0);
    CHECK(eng_stream_open(NULL, 0, 0) == 0);
    CHECK(strlen(eng_stream_last_error()) > 0);
    CHECK(eng_clip_load("no_such_file.wav", 0, 0) == 0);
    CHECK(strlen(eng_stream_last_error()) > 0);
    CHECK(eng_clip_load(NULL, 0, 0) == 0);
    CHECK(strlen(eng_stream_last_error()) > 0);
}

static void test_bounded_pools(void)
{
    char path_clip[512], path_click[512];
    fixture_path(path_clip, sizeof(path_clip), "clip.wav");
    fixture_path(path_click, sizeof(path_click), "click.wav");

    // Stream pool: ENG_STREAM_MAX_STREAMS opens OK, the next fails clean
    // (FULL, never a grow), and closing one frees its slot for reuse.
    uint64_t sts[ENG_STREAM_MAX_STREAMS];
    for (int i = 0; i < ENG_STREAM_MAX_STREAMS; i++) {
        sts[i] = eng_stream_open(path_clip, 0, 0);
        CHECK(sts[i] != 0);
    }
    CHECK(eng_stream_open(path_clip, 0, 0) == 0);
    CHECK(strstr(eng_stream_last_error(), "full") != NULL);
    CHECK(eng_stream_close(sts[2]) == ENG_STREAM_OK);
    uint64_t reused = eng_stream_open(path_clip, 0, 0);
    CHECK(reused != 0);
    CHECK(eng_stream_close(reused) == ENG_STREAM_OK);
    for (int i = 0; i < ENG_STREAM_MAX_STREAMS; i++) {
        if (i != 2)
            CHECK(eng_stream_close(sts[i]) == ENG_STREAM_OK);
    }

    // Clip pool: same bounded contract for preloads.
    uint64_t clips[ENG_STREAM_MAX_CLIPS];
    for (int i = 0; i < ENG_STREAM_MAX_CLIPS; i++) {
        clips[i] = eng_clip_load(path_click, 0, 0);
        CHECK(clips[i] != 0);
    }
    CHECK(eng_clip_load(path_click, 0, 0) == 0);
    CHECK(strstr(eng_stream_last_error(), "full") != NULL);
    CHECK(eng_clip_free(clips[5]) == ENG_STREAM_OK);
    uint64_t reused_clip = eng_clip_load(path_click, 0, 0);
    CHECK(reused_clip != 0);
    CHECK(eng_clip_free(reused_clip) == ENG_STREAM_OK);
    for (int i = 0; i < ENG_STREAM_MAX_CLIPS; i++) {
        if (i != 5)
            CHECK(eng_clip_free(clips[i]) == ENG_STREAM_OK);
    }
}

static void test_invalid(void)
{
    char path[512];
    fixture_path(path, sizeof(path), "click.wav");

    // Zero handles are invalid everywhere; getters report 0/NULL silently.
    CHECK(eng_stream_read(0, NULL, 10, NULL) == ENG_STREAM_ERR_BAD_ARG);
    CHECK(eng_stream_close(0) == ENG_STREAM_ERR_BAD_ARG);
    CHECK(eng_stream_set_loop(0, 0, 100) == ENG_STREAM_ERR_BAD_ARG);
    CHECK(eng_stream_clear_loop(0) == ENG_STREAM_ERR_BAD_ARG);
    CHECK(eng_stream_get_loop(0, NULL, NULL) == ENG_STREAM_ERR_BAD_ARG);
    CHECK(eng_stream_length(0) == 0);
    CHECK(eng_stream_cursor(0) == 0);
    CHECK(eng_stream_progress(0) == 0.0f);
    CHECK(eng_stream_channels(0) == 0);
    CHECK(eng_stream_sample_rate(0) == 0);
    CHECK(eng_clip_free(0) == ENG_STREAM_ERR_BAD_ARG);
    CHECK(eng_clip_samples(0) == NULL);
    CHECK(eng_clip_frames(0) == 0);
    CHECK(eng_clip_channels(0) == 0);
    CHECK(eng_clip_sample_rate(0) == 0);

    // Cross-family handles are rejected (the type tags keep them apart).
    uint64_t st = eng_stream_open(path, 0, 0);
    CHECK(st != 0);
    uint64_t clip = eng_clip_load(path, 0, 0);
    CHECK(clip != 0);
    CHECK(eng_stream_read(clip, NULL, 10, NULL) == ENG_STREAM_ERR_BAD_ARG);
    CHECK(eng_stream_close(clip) == ENG_STREAM_ERR_BAD_ARG);
    CHECK(eng_stream_length(clip) == 0);
    CHECK(eng_clip_free(st) == ENG_STREAM_ERR_BAD_ARG);
    CHECK(eng_clip_samples(st) == NULL);
    CHECK(eng_clip_frames(st) == 0);

    // Null output buffer on a live stream: BAD_ARG, frames_read zeroed.
    uint32_t got = 7;
    CHECK(eng_stream_read(st, NULL, 10, &got) == ENG_STREAM_ERR_BAD_ARG);
    CHECK(got == 0);

    CHECK(eng_stream_close(st) == ENG_STREAM_OK);
    CHECK(eng_clip_free(clip) == ENG_STREAM_OK);
}

int main(void)
{
    test_clip_load_golden();
    printf("  clip preload + golden hashes ok\n");
    test_clip_feeds_mixer();
    printf("  clip feeds the mixer ok\n");
    test_stream_format();
    printf("  stream format/length ok\n");
    test_stream_golden();
    printf("  streamed samples match the decode goldens ok\n");
    test_stream_bounded_reads();
    printf("  bounded reads + partial EOF + AT_END ok\n");
    test_stream_loop();
    printf("  loop boundaries (intro-once, region wrap, chunked) ok\n");
    test_stream_loop_validation();
    printf("  loop validation + get/clear ok\n");
    test_stream_progress();
    printf("  progress queries ok\n");
    test_stream_lifecycle();
    printf("  preload/unload lifecycle + bad paths ok\n");
    test_bounded_pools();
    printf("  bounded pools (FULL + slot reuse) ok\n");
    test_invalid();
    printf("  invalid + cross-family handles ok\n");
    printf("PASS audio_stream\n");
    return 0;
}
