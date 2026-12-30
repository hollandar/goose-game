// Clip decode + asset streaming (M9-T2) — see eng_stream.h for the full
// contract.
//
// Built directly on the vendored miniaudio header (c1): a ma_decoder with
// ma_format_f32 output, bounded decode-on-demand reads, and
// ma_decoder_seek_to_pcm_frame for the loop wraps. Pure + synchronous:
// fixed pools, one malloc per clip (its sample buffer, freed by
// eng_clip_free), thread-local errors, no device, no thread, no callbacks —
// progress and errors are data (R-AUDIO-13/16's flat-exposure rule).
//
// Handle convention mirrors eng_mix.c: opaque u64s, (type << 32) |
// (slot + 1), 0 invalid. Streams and clips are separate fixed tables; the
// type tag keeps a clip handle from ever resolving as a stream.
#include "eng_stream.h"

#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "miniaudio.h"

// --- Error reporting (thread-local: a stream is read on the audio worker) ------

static _Thread_local char g_stream_last_error[256];

static void set_error(const char* msg)
{
    snprintf(g_stream_last_error, sizeof(g_stream_last_error), "%s", msg ? msg : "");
}

const char* eng_stream_last_error(void)
{
    return g_stream_last_error;
}

// --- Fixed pools + handles ------------------------------------------------------

#define STREAM_T_STREAM 1
#define STREAM_T_CLIP   2

typedef struct {
    int32_t  in_use;
    ma_decoder dec;          // miniaudio decoder (f32 output, native-or-converted)
    uint32_t channels;       // output channels (dec.outputChannels at open)
    uint32_t sample_rate;    // output rate (dec.outputSampleRate at open)
    uint64_t length;         // total frames, in OUTPUT frames (resampling-aware)
    uint64_t cursor;         // current read position, output frames
    int32_t  looping;
    uint64_t loop_start;
    uint64_t loop_end;
} StreamSlot;

typedef struct {
    int32_t  in_use;
    float*   samples;        // interleaved f32, frames*channels — owned by the clip
    uint64_t frames;
    uint32_t channels;
    uint32_t sample_rate;
} ClipSlot;

static StreamSlot g_streams[ENG_STREAM_MAX_STREAMS];
static ClipSlot   g_clips[ENG_STREAM_MAX_CLIPS];

static uint64_t make_handle(int32_t type, uint32_t slot)
{
    return ((uint64_t)type << 32) | (uint64_t)(slot + 1);
}

// Resolve a handle to its slot, validating type + liveness (eng_mix's
// get_mixer/get_source, per-table).
static StreamSlot* get_stream(uint64_t handle)
{
    uint32_t slot = (uint32_t)(handle & 0xFFFFFFFFu);
    if (slot == 0 || slot > (uint32_t)ENG_STREAM_MAX_STREAMS)
        return NULL;
    if ((int32_t)(handle >> 32) != STREAM_T_STREAM)
        return NULL;
    StreamSlot* s = &g_streams[slot - 1];
    return s->in_use ? s : NULL;
}

static ClipSlot* get_clip(uint64_t handle)
{
    uint32_t slot = (uint32_t)(handle & 0xFFFFFFFFu);
    if (slot == 0 || slot > (uint32_t)ENG_STREAM_MAX_CLIPS)
        return NULL;
    if ((int32_t)(handle >> 32) != STREAM_T_CLIP)
        return NULL;
    ClipSlot* c = &g_clips[slot - 1];
    return c->in_use ? c : NULL;
}

// --- Clips (preload the whole file; bounded-chunk decode into one buffer) ------

uint64_t eng_clip_load(const char* path, uint32_t channels, uint32_t sample_rate)
{
    if (!path) {
        set_error("eng_clip_load: null path");
        return 0;
    }
    int32_t slot = -1;
    for (int32_t i = 0; i < ENG_STREAM_MAX_CLIPS; i++) {
        if (!g_clips[i].in_use) {
            slot = i;
            break;
        }
    }
    if (slot < 0) {
        set_error("eng_clip_load: clip pool full");
        return 0;
    }

    ma_decoder_config cfg = ma_decoder_config_init(ma_format_f32, channels, sample_rate);
    ma_decoder dec;
    ma_result r = ma_decoder_init_file(path, &cfg, &dec);
    if (r != MA_SUCCESS) {
        snprintf(g_stream_last_error, sizeof(g_stream_last_error),
                 "eng_clip_load: %s: %s", path, ma_result_description(r));
        return 0;
    }
    ma_uint64 length = 0;
    r = ma_decoder_get_length_in_pcm_frames(&dec, &length);
    if (r != MA_SUCCESS) {
        snprintf(g_stream_last_error, sizeof(g_stream_last_error),
                 "eng_clip_load: %s: length unknown: %s", path,
                 ma_result_description(r));
        ma_decoder_uninit(&dec);
        return 0;
    }
    const uint32_t ch = dec.outputChannels;
    const uint32_t sr = dec.outputSampleRate;

    // Overflow guard: frames * channels * sizeof(float) must fit size_t
    // (a corrupt header could claim an absurd length). An empty clip is a
    // caller bug worth failing loudly on — there is nothing to preload.
    if (length == 0 || ch == 0 ||
        length > (uint64_t)SIZE_MAX / ((uint64_t)ch * sizeof(float))) {
        snprintf(g_stream_last_error, sizeof(g_stream_last_error),
                 "eng_clip_load: %s: empty or too large to preload", path);
        ma_decoder_uninit(&dec);
        return 0;
    }
    size_t bytes = (size_t)(length * (uint64_t)ch * sizeof(float));
    float* buf = (float*)malloc(bytes);
    if (!buf) {
        ma_decoder_uninit(&dec);
        set_error("eng_clip_load: out of memory");
        return 0;
    }

    // Bounded-chunk decode (the "bounded decode buffers" contract): never
    // more than CHUNK frames per step, into the clip's own buffer.
    // (ma_uint64 for anything handed to miniaudio by pointer: on Linux
    // uint64_t is `unsigned long` while ma_uint64 is `unsigned long long` —
    // same size, different type, not pointer-interchangeable.)
    const uint64_t chunk = 4096;
    uint64_t done = 0;
    while (done < length) {
        ma_uint64 want = length - done;
        if (want > chunk)
            want = chunk;
        ma_uint64 got = 0;
        r = ma_decoder_read_pcm_frames(&dec, buf + (size_t)(done * ch), want, &got);
        if (r != MA_SUCCESS && r != MA_AT_END) {
            snprintf(g_stream_last_error, sizeof(g_stream_last_error),
                     "eng_clip_load: %s: decode failed: %s", path,
                     ma_result_description(r));
            free(buf);
            ma_decoder_uninit(&dec);
            return 0;
        }
        if (got == 0)
            break;
        done += got;
    }
    ma_decoder_uninit(&dec);
    if (done != length) {
        // A short decode means the header's length lied (corrupt file): a
        // preload API fails loudly rather than hand back a truncated clip.
        // (The decode matrix — WAV/FLAC via dr_libs — is exact.)
        free(buf);
        snprintf(g_stream_last_error, sizeof(g_stream_last_error),
                 "eng_clip_load: %s: decode stopped short "
                 "(%" PRIu64 " of %" PRIu64 " frames)",
                 path, (uint64_t)done, (uint64_t)length);
        return 0;
    }

    ClipSlot* c = &g_clips[slot];
    memset(c, 0, sizeof(*c));
    c->in_use = 1;
    c->samples = buf;
    c->frames = length;
    c->channels = ch;
    c->sample_rate = sr;
    return make_handle(STREAM_T_CLIP, (uint32_t)slot);
}

uint64_t eng_clip_load_str(EngStr path, uint32_t channels, uint32_t sample_rate)
{
    // Goose's `const u8[:]` marshals to { data, len } — no NUL terminator
    // (DESIGN §6.2), while ma_decoder_init_file needs a char* path. Copy
    // into a transient NUL-terminated buffer (no length cap: the allocation
    // is bounded by the caller's own slice and freed before returning;
    // eng_clip_load's malloc'd decode buffer is the pool's real allocation).
    if (path.data == NULL || path.len <= 0) {
        set_error("eng_clip_load_str: null or empty path");
        return 0;
    }
    char* buf = (char*)malloc((size_t)path.len + 1);
    if (buf == NULL) {
        set_error("eng_clip_load_str: out of memory");
        return 0;
    }
    memcpy(buf, path.data, (size_t)path.len);
    buf[path.len] = '\0';
    uint64_t clip = eng_clip_load(buf, channels, sample_rate);
    free(buf);
    return clip;
}

int32_t eng_clip_free(uint64_t clip)
{
    ClipSlot* c = get_clip(clip);
    if (!c) {
        set_error("eng_clip_free: invalid clip handle");
        return ENG_STREAM_ERR_BAD_ARG;
    }
    free(c->samples);
    memset(c, 0, sizeof(*c));
    return ENG_STREAM_OK;
}

const float* eng_clip_samples(uint64_t clip)
{
    ClipSlot* c = get_clip(clip);
    return c ? c->samples : NULL;
}

uint64_t eng_clip_frames(uint64_t clip)
{
    ClipSlot* c = get_clip(clip);
    return c ? c->frames : 0;
}

uint32_t eng_clip_channels(uint64_t clip)
{
    ClipSlot* c = get_clip(clip);
    return c ? c->channels : 0;
}

uint32_t eng_clip_sample_rate(uint64_t clip)
{
    ClipSlot* c = get_clip(clip);
    return c ? c->sample_rate : 0;
}

// --- Streams (decode on demand; no audio data held) -----------------------------

uint64_t eng_stream_open(const char* path, uint32_t channels, uint32_t sample_rate)
{
    if (!path) {
        set_error("eng_stream_open: null path");
        return 0;
    }
    int32_t slot = -1;
    for (int32_t i = 0; i < ENG_STREAM_MAX_STREAMS; i++) {
        if (!g_streams[i].in_use) {
            slot = i;
            break;
        }
    }
    if (slot < 0) {
        set_error("eng_stream_open: stream pool full");
        return 0;
    }

    // Init the decoder IN PLACE in its slot (no struct copies of a decoder:
    // ma_decoder owns backend + converter state). A failed/partial init is
    // uninit-safe (ma_decoder_uninit is NULL-guarded; ma_data_source_uninit
    // is a no-op placeholder), so every failure path below cleans up and
    // zeroes the slot before reporting.
    StreamSlot* s = &g_streams[slot];
    memset(s, 0, sizeof(*s));
    ma_decoder_config cfg = ma_decoder_config_init(ma_format_f32, channels, sample_rate);
    ma_result r = ma_decoder_init_file(path, &cfg, &s->dec);
    if (r != MA_SUCCESS) {
        snprintf(g_stream_last_error, sizeof(g_stream_last_error),
                 "eng_stream_open: %s: %s", path, ma_result_description(r));
        ma_decoder_uninit(&s->dec);
        memset(s, 0, sizeof(*s));
        return 0;
    }
    ma_uint64 length = 0;
    r = ma_decoder_get_length_in_pcm_frames(&s->dec, &length);
    if (r != MA_SUCCESS) {
        snprintf(g_stream_last_error, sizeof(g_stream_last_error),
                 "eng_stream_open: %s: length unknown: %s", path,
                 ma_result_description(r));
        ma_decoder_uninit(&s->dec);
        memset(s, 0, sizeof(*s));
        return 0;
    }
    s->channels = s->dec.outputChannels;
    s->sample_rate = s->dec.outputSampleRate;
    s->length = length;
    s->in_use = 1;
    return make_handle(STREAM_T_STREAM, (uint32_t)slot);
}

int32_t eng_stream_close(uint64_t stream)
{
    StreamSlot* s = get_stream(stream);
    if (!s) {
        set_error("eng_stream_close: invalid stream handle");
        return ENG_STREAM_ERR_BAD_ARG;
    }
    ma_decoder_uninit(&s->dec);
    memset(s, 0, sizeof(*s));
    return ENG_STREAM_OK;
}

int32_t eng_stream_read(uint64_t stream, float* out, uint32_t max_frames,
                        uint32_t* frames_read)
{
    StreamSlot* s = get_stream(stream);
    if (!s) {
        set_error("eng_stream_read: invalid stream handle");
        return ENG_STREAM_ERR_BAD_ARG;
    }
    if (frames_read)
        *frames_read = 0;
    if (max_frames == 0)
        return ENG_STREAM_OK;  // no-op read (documented)
    if (!out) {
        set_error("eng_stream_read: null output buffer");
        return ENG_STREAM_ERR_BAD_ARG;
    }

    const uint32_t ch = s->channels;
    uint32_t got_total = 0;
    float* dst = out;

    while (got_total < max_frames) {
        if (s->looping && s->cursor >= s->loop_end) {
            // Wrap: seek back to the loop start. (A backward seek re-decodes
            // from the nearest seek point / the start for formats without a
            // seek table — correct, and cheap at fixture scale.)
            ma_result r = ma_decoder_seek_to_pcm_frame(&s->dec, s->loop_start);
            if (r != MA_SUCCESS) {
                snprintf(g_stream_last_error, sizeof(g_stream_last_error),
                         "eng_stream_read: seek to loop start failed: %s",
                         ma_result_description(r));
                return ENG_STREAM_ERR_IO;
            }
            s->cursor = s->loop_start;
            continue;  // recompute the limit; loop_start < loop_end (validated)
        }
        const uint64_t limit = s->looping ? s->loop_end : s->length;
        if (s->cursor >= limit)
            break;  // end of stream (no loop) — AT_END below
        ma_uint64 want = limit - s->cursor;
        if (want > (ma_uint64)(max_frames - got_total))
            want = (ma_uint64)(max_frames - got_total);
        ma_uint64 got = 0;  // ma_uint64: miniaudio takes it by pointer (see above)
        ma_result r = ma_decoder_read_pcm_frames(&s->dec, dst, want, &got);
        if (r != MA_SUCCESS && r != MA_AT_END) {
            snprintf(g_stream_last_error, sizeof(g_stream_last_error),
                     "eng_stream_read: decode failed: %s",
                     ma_result_description(r));
            return ENG_STREAM_ERR_IO;
        }
        if (got == 0) {
            if (s->looping) {
                // The decoder stalled INSIDE the loop region: the data does
                // not reach loop_end (corrupt tail). Report, never spin.
                snprintf(g_stream_last_error, sizeof(g_stream_last_error),
                         "eng_stream_read: decode stalled inside the loop region");
                return ENG_STREAM_ERR_IO;
            }
            break;  // clean EOF (non-looping)
        }
        s->cursor += got;
        dst += (size_t)(got * ch);
        got_total += (uint32_t)got;
        if (got < want) {
            if (s->looping && s->cursor < s->loop_end) {
                snprintf(g_stream_last_error, sizeof(g_stream_last_error),
                         "eng_stream_read: decode stopped short of the loop region");
                return ENG_STREAM_ERR_IO;
            }
            break;  // hit the end (or the loop boundary) mid-request: partial
                    // read; the next call reports AT_END (or wraps, looping)
        }
    }

    if (frames_read)
        *frames_read = got_total;
    return got_total > 0 ? ENG_STREAM_OK : ENG_STREAM_AT_END;
}

int32_t eng_stream_set_loop(uint64_t stream, uint64_t loop_start, uint64_t loop_end)
{
    StreamSlot* s = get_stream(stream);
    if (!s) {
        set_error("eng_stream_set_loop: invalid stream handle");
        return ENG_STREAM_ERR_BAD_ARG;
    }
    if (loop_end == 0)
        loop_end = s->length;  // 0 = "the end of the file"
    if (loop_end > s->length || loop_start >= loop_end) {
        set_error("eng_stream_set_loop: loop points out of range");
        return ENG_STREAM_ERR_BAD_ARG;
    }
    s->looping = 1;
    s->loop_start = loop_start;
    s->loop_end = loop_end;
    return ENG_STREAM_OK;
}

int32_t eng_stream_clear_loop(uint64_t stream)
{
    StreamSlot* s = get_stream(stream);
    if (!s) {
        set_error("eng_stream_clear_loop: invalid stream handle");
        return ENG_STREAM_ERR_BAD_ARG;
    }
    s->looping = 0;
    return ENG_STREAM_OK;
}

int32_t eng_stream_get_loop(uint64_t stream, uint64_t* loop_start, uint64_t* loop_end)
{
    StreamSlot* s = get_stream(stream);
    if (!s) {
        set_error("eng_stream_get_loop: invalid stream handle");
        return ENG_STREAM_ERR_BAD_ARG;
    }
    if (loop_start)
        *loop_start = s->looping ? s->loop_start : 0;
    if (loop_end)
        *loop_end = s->looping ? s->loop_end : 0;
    return ENG_STREAM_OK;
}

uint64_t eng_stream_length(uint64_t stream)
{
    StreamSlot* s = get_stream(stream);
    return s ? s->length : 0;
}

uint64_t eng_stream_cursor(uint64_t stream)
{
    StreamSlot* s = get_stream(stream);
    return s ? s->cursor : 0;
}

float eng_stream_progress(uint64_t stream)
{
    StreamSlot* s = get_stream(stream);
    if (!s)
        return 0.0f;
    const uint64_t beg = s->looping ? s->loop_start : 0;
    const uint64_t end = s->looping ? s->loop_end : s->length;
    if (end <= beg)
        return 0.0f;
    // A cursor before loop_start (intro not yet played) reports 0; a cursor
    // past the region clamps to 1 (defensive — the read loop wraps first).
    uint64_t pos = s->cursor >= beg ? s->cursor - beg : 0;
    if (pos > end - beg)
        pos = end - beg;
    return (float)((double)pos / (double)(end - beg));
}

uint32_t eng_stream_channels(uint64_t stream)
{
    StreamSlot* s = get_stream(stream);
    return s ? s->channels : 0;
}

uint32_t eng_stream_sample_rate(uint64_t stream)
{
    StreamSlot* s = get_stream(stream);
    return s ? s->sample_rate : 0;
}
