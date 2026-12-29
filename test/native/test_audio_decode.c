// M9-T2 decode-matrix gate (ADR-15 §9, R-AUDIO-9): the vendored miniaudio
// header decodes the committed audio fixtures headless, deterministically,
// with stable hashes — and its null backend opens with no real device
// (R-AUDIO-16's headless testability). This is the vendor step's proof; the
// mixer/device/stream shims (M9-T2 c2..c4) build on exactly this path.
//
// Pure CPU + the null backend: runs under every preset (dev/ci/asan) with no
// audio hardware, no display, and no phonon fetch.
#include "check.h"

#include <math.h>
#include <stdio.h>
#include <string.h>

#include "miniaudio.h"

#ifndef ENG_AUDIO_FIXTURE_DIR
#define ENG_AUDIO_FIXTURE_DIR "test/fixtures/audio"
#endif

// --- stable hash (FNV-1a over the decoded f32 bytes) --------------------------
// Pins the exact decoded samples: any change to the fixture bytes, the
// miniaudio pin (0.11.26), or its s16->f32 conversion moves this value.
// `n` is the FLOAT COUNT (frames x channels) — call sites must pass the
// whole buffer, or the golden silently covers only its prefix.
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

// Decoded-clip goldens (pinned by this test; regenerate only by re-pinning —
// see tools/gen_audio_fixtures.py for the fixture recipe).
//
// 2026-12-30 re-pin (M9-T2 c3): the clip hash used to be computed over 96000
// FLOATS — half the stereo buffer — because the call site passed the frame
// count where hash_f32 takes a float count. The mono click was unaffected
// (frames == floats). GOLDEN_CLIP_HASH now pins the FULL 192000-float buffer,
// as its "pins the exact decoded samples" comment always promised;
// GOLDEN_CLICK_HASH is unchanged (same samples, same whole-buffer coverage).
#define GOLDEN_CLIP_HASH  0x206970f723b37ffdULL  // clip.wav / clip.flac (stereo, full)
#define GOLDEN_CLICK_HASH 0x1c039d3787036797ULL  // click.wav / click.flac (mono)

// --- decode one file to planar-free interleaved f32 ---------------------------
// Returns the frame count, or (size_t)-1 on failure. Channels/rate reported
// out. Decodes to ma_format_f32 at the file's native channel count/rate.
static size_t decode_to_f32(const char* path, float* out, size_t max_frames,
                            ma_uint32* out_channels, ma_uint32* out_rate)
{
    ma_decoder_config cfg = ma_decoder_config_init(ma_format_f32, 0, 0);
    ma_decoder dec;
    ma_result r = ma_decoder_init_file(path, &cfg, &dec);
    if (r != MA_SUCCESS) {
        fprintf(stderr, "FAIL: ma_decoder_init_file(%s): %s\n", path,
                ma_result_description(r));
        return (size_t)-1;
    }
    ma_uint64 got = 0;
    r = ma_decoder_read_pcm_frames(&dec, out, max_frames, &got);
    if (r != MA_SUCCESS && r != MA_AT_END) {
        fprintf(stderr, "FAIL: ma_decoder_read_pcm_frames(%s): %s\n", path,
                ma_result_description(r));
        ma_decoder_uninit(&dec);
        return (size_t)-1;
    }
    if (out_channels) *out_channels = dec.outputChannels;
    if (out_rate) *out_rate = dec.outputSampleRate;
    ma_decoder_uninit(&dec);
    return (size_t)got;
}

static void fixture_path(char* buf, size_t cap, const char* name)
{
    snprintf(buf, cap, "%s/%s", ENG_AUDIO_FIXTURE_DIR, name);
}

int main(void)
{
    char path[512];

    // 1) The null backend opens + runs headless (R-AUDIO-16): no real device
    //    is required for the engine's decode/mixer path to be testable.
    {
        ma_device_config dc = ma_device_config_init(ma_device_type_playback);
        dc.playback.format = ma_format_f32;
        dc.playback.channels = 2;
        dc.sampleRate = 48000;
        const ma_backend backends[1] = { ma_backend_null };
        ma_device dev;
        ma_result r = ma_device_init_ex(backends, 1, NULL, &dc, &dev);
        CHECK(r == MA_SUCCESS);
        r = ma_device_start(&dev);
        CHECK(r == MA_SUCCESS);
        ma_device_uninit(&dev);
    }

    // 2) clip: stereo 2.0 s. WAV and FLAC are a bit-perfect lossless pair
    //    (the FLAC was encoded from the WAV's exact int16 — gen tool), so
    //    their decoded f32 must be identical, deterministic, and hash-stable.
    static float clip_a[96000 * 2], clip_b[96000 * 2], clip_c[96000 * 2];
    ma_uint32 ch = 0, rate = 0;

    fixture_path(path, sizeof(path), "clip.wav");
    size_t na = decode_to_f32(path, clip_a, 96000 * 2, &ch, &rate);
    CHECK(na == 96000);
    CHECK(ch == 2);
    CHECK(rate == 48000);

    fixture_path(path, sizeof(path), "clip.flac");
    size_t nb = decode_to_f32(path, clip_b, 96000 * 2, &ch, &rate);
    CHECK(nb == na);
    CHECK(ch == 2);
    CHECK(rate == 48000);

    // FLAC losslessness: the compressed fixture decodes to the WAV's samples.
    CHECK(memcmp(clip_a, clip_b, na * sizeof(float)) == 0);

    // Determinism: a second WAV decode is bit-identical.
    fixture_path(path, sizeof(path), "clip.wav");
    size_t nc = decode_to_f32(path, clip_c, 96000 * 2, &ch, &rate);
    CHECK(nc == na);
    CHECK(memcmp(clip_a, clip_c, na * sizeof(float)) == 0);

    // Full buffer: frames x channels floats (ch is 2 here — the clip's
    // channel count from the last decode above).
    unsigned long long clip_hash = hash_f32(clip_a, na * ch);
    printf("clip   hash=%016llx (%zu frames, %u ch, %u Hz)\n",
           clip_hash, na, ch, rate);
    CHECK(clip_hash == GOLDEN_CLIP_HASH);

    // 3) click: mono 0.25 s one-shot. Same lossless-pair + hash checks.
    static float click_a[12000], click_b[12000];
    fixture_path(path, sizeof(path), "click.wav");
    size_t ka = decode_to_f32(path, click_a, 12000, &ch, &rate);
    CHECK(ka == 12000);
    CHECK(ch == 1);
    CHECK(rate == 48000);

    fixture_path(path, sizeof(path), "click.flac");
    size_t kb = decode_to_f32(path, click_b, 12000, &ch, &rate);
    CHECK(kb == ka);
    CHECK(ch == 1);
    CHECK(memcmp(click_a, click_b, ka * sizeof(float)) == 0);

    // Full buffer: frames x channels floats (ch is 1 here — mono, so this
    // is the same whole-buffer hash as before the re-pin).
    unsigned long long click_hash = hash_f32(click_a, ka * ch);
    printf("click  hash=%016llx (%zu frames, %u ch, %u Hz)\n",
           click_hash, ka, ch, rate);
    CHECK(click_hash == GOLDEN_CLICK_HASH);

    printf("PASS audio_decode\n");
    return 0;
}
