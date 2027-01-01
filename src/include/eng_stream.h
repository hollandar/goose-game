// Clip decode + asset streaming (M9-T2): the engine-owned decode layer
// behind R-AUDIO-1/9 and ADR-15 §9 — the "short-clip decode" and the
// "streamable music/long-form playback, preload/unload, loop points,
// bounded decode buffers" halves of M9-T2, built directly on the vendored
// miniaudio header (c1). Two handle families share one module and one
// error state:
//
//   * CLIPS — short one-shots (SFX). eng_clip_load() PRELOADS: it decodes
//     the whole file to interleaved f32 in bounded chunks and hands the
//     buffer to eng_mix_play() (a mixer voice references the clip's
//     samples; the clip owns them until eng_clip_free()). This is the
//     decode-to-memory path for assets that always play start to finish.
//   * STREAMS — long-form assets (music, ambience). eng_stream_open()
//     keeps only a decoder; eng_stream_read() pulls bounded chunks ON
//     DEMAND, so memory stays flat no matter how long the file is. Loop
//     points wrap the cursor with a decoder seek: an intro region before
//     loop_start plays once, then [loop_start, loop_end) repeats.
//
// What is NOT here, by design:
//   * No device, no thread, no callbacks. This layer is synchronous and
//     pure: progress and errors are DATA (cursor/progress queries plus a
//     thread-local error string), never a callback into Goose — the flat
//     half of M9-T2's "expose progress and errors through flat queues
//     rather than calling Goose code on the audio thread". The audio
//     worker and its flat event queue (stream ended, decode error, device
//     lost) land in c4's device shim, which drives this layer and eng_mix
//     from that worker.
//   * No resampling policy of its own: eng_stream_open/eng_clip_load take
//     an output channel count + sample rate where 0 = "the file's own"
//     (the ma_decoder_config convention); conversion is miniaudio's job,
//     and length/cursor/progress are all reported in OUTPUT frames
//     (resampling-aware), so a 44.1 kHz file streamed at 48 kHz reports
//     48 kHz frames consistently.
//
// Sample format: INTERLEAVED 32-bit float in [-1, 1] — the layout eng_mix
// consumes and miniaudio decodes to natively (ma_format_f32).
//
// Memory model: FIXED POOLS (ENG_STREAM_MAX_STREAMS streams,
// ENG_STREAM_MAX_CLIPS clips; overflowing is a clean ENG_STREAM_ERR_FULL,
// never a grow). A clip owns exactly one malloc'd sample buffer for its
// lifetime; a stream owns no audio data at all (decoder-internal buffers
// only). eng_stream_read never decodes more than the caller asked for —
// the caller's buffer is the bound (R-AUDIO-16's bounded-decode-buffers).
//
// Handles: opaque u64s (0 invalid everywhere), the eng_mix/eng_audio
// convention — (type << 32) | (slot + 1). Streams and clips are separate
// tables and the type tag keeps a clip handle from ever resolving as a
// stream (cross-family handles are ENG_STREAM_ERR_BAD_ARG).
//
// Threading: synchronous and single-caller, exactly like eng_mix.h — the
// device worker (c4) owns the thread and serializes access; nothing here
// takes a lock. eng_stream_last_error is thread-local, so a worker thread
// and the main thread never clobber each other's diagnostics.
//
// Example — the headless test shape (also how a game streams music):
//   uint64_t music = eng_stream_open("theme.flac", 2, 48000); // stereo 48 kHz
//   eng_stream_set_loop(music, 0, 480000);                     // loop 10 s
//   float buf[2 * 1024];
//   uint32_t got;
//   while (eng_stream_read(music, buf, 1024, &got) == ENG_STREAM_OK)
//       ...;                          // c4's worker feeds this to eng_mix
//   eng_stream_close(music);
#ifndef ENG_STREAM_H
#define ENG_STREAM_H

#include <stdint.h>

#include "eng_types.h"  // EngStr — eng_clip_load_str's Goose path slice

#ifdef __cplusplus
extern "C" {
#endif

// --- Limits (fixed pools — the bounded-allocation contract) -------------------

#define ENG_STREAM_MAX_STREAMS 16  // concurrent long-form decode handles
#define ENG_STREAM_MAX_CLIPS   64  // concurrent preloaded clips

// --- Status -------------------------------------------------------------------

#define ENG_STREAM_OK          0
#define ENG_STREAM_AT_END      1   // exhausted, no loop: 0 frames read
#define ENG_STREAM_ERR_BAD_ARG (-2) // bad handle, null pointer, bad loop points
#define ENG_STREAM_ERR_FULL    (-3) // pool exhausted (bounded: never grows)
#define ENG_STREAM_ERR_IO      (-4) // decode/read/seek failure (see last_error)

// Detail message for the most recent failed call on this thread ("" if the
// last call succeeded). Thread-local, like eng_mix_last_error; never NULL.
const char* eng_stream_last_error(void);

// --- Clips (short one-shots: preload the whole file, play from memory) --------

// Preload `path`: decode the entire file to interleaved f32 and return a
// clip handle, or 0 on failure (bad path, undecodable file, empty file, a
// decode that stops short of the header's length, pool full — see
// eng_stream_last_error). channels/sample_rate are the OUTPUT format: 0 =
// the file's own (the ma_decoder_config convention), non-zero = convert to
// that channel count / rate. The returned buffer stays valid and unchanged
// until eng_clip_free().
uint64_t eng_clip_load(const char* path, uint32_t channels, uint32_t sample_rate);

// eng_clip_load for a Goose `const u8[:]` path: EngStr is { data, len }
// (NOT NUL-terminated), while ma_decoder_init_file takes a char* path —
// this copies the slice into a bounded NUL-terminated buffer and delegates.
// Identical semantics otherwise (channels/sample_rate 0 = the file's own);
// 0 on failure (null/empty path, allocation failure, or whatever
// eng_clip_load reports — see eng_stream_last_error). The copy is
// transient (main-thread asset loading; the clip pool's bounded-allocation
// contract is about the decoded buffers, which eng_clip_load owns).
uint64_t eng_clip_load_str(EngStr path, uint32_t channels, uint32_t sample_rate);

// Unload a clip and free its sample buffer. ENG_STREAM_OK, or
// ENG_STREAM_ERR_BAD_ARG for a dead handle (or a stream handle — the type
// tags keep the families apart).
//
// LIFETIME (the eng_mix contract — a voice references the raw sample
// buffer; the mixer never copies it): the buffer must outlive every
// voice referencing it. eng_audio_device_play_clip resolves the buffer
// on the POSTING side, but the worker reads it later, on the audio
// thread — so keep the buffer alive until all queued PLAYs have been
// applied and every resulting voice has finished or had its STOP applied.
// Posting STOP or receiving VOICE_PLAYED alone is not sufficient. Device
// stop only suspends delivery: queued PLAYs and voices survive a restart.
// Alternatively, uninitialize every device referencing the clip before
// freeing it. The caller must enforce this; eng_clip_free does not check.
int32_t eng_clip_free(uint64_t clip);

// The clip's interleaved-f32 samples (frames * channels floats) — pass
// straight into an eng_mix_source_spec (samples/frames/channels). NULL for
// a dead handle. The pointer is valid until eng_clip_free().
const float* eng_clip_samples(uint64_t clip);

// Frames / channels / sample rate of a live clip (0 for a dead handle).
uint64_t eng_clip_frames(uint64_t clip);
uint32_t eng_clip_channels(uint64_t clip);
uint32_t eng_clip_sample_rate(uint64_t clip);

// --- Streams (long-form: decode on demand, bounded memory) ---------------------

// Open `path` for streaming: keeps only a decoder (no audio data held),
// decoding to interleaved f32. Returns a stream handle, or 0 on failure
// (bad path, undecodable file, length not determinable, pool full — see
// eng_stream_last_error). As with clips, channels/sample_rate are the
// OUTPUT format (0 = the file's own); length/cursor/progress are all in
// OUTPUT frames, so an open at a different rate reports resampled frame
// counts consistently.
uint64_t eng_stream_open(const char* path, uint32_t channels, uint32_t sample_rate);

// Close/unload a stream and release its decoder. ENG_STREAM_OK, or
// ENG_STREAM_ERR_BAD_ARG for a dead handle (or a clip handle).
int32_t eng_stream_close(uint64_t stream);

// Pull up to `max_frames` interleaved-f32 frames into `out` (which must
// hold max_frames * eng_stream_channels(stream) floats) and report how
// many were read. Bounded: never decodes more than max_frames, never
// allocates.
//
//   ENG_STREAM_OK      — read >= 1 frames (or 0 when max_frames == 0, a
//                        no-op). A read that lands exactly on the end (or
//                        runs short of it, no loop set) still reports OK
//                        with the frames it got; the NEXT read reports
//                        AT_END.
//   ENG_STREAM_AT_END  — the stream is exhausted and no loop will restart
//                        it: *frames_read == 0. A looping stream returns
//                        this only if its decode stalls or the loop is
//                        cleared.
//   negative           — error (*frames_read == 0): bad handle, null out,
//                        or a decode/read/seek failure (see last_error).
//
// With a loop set, playback wraps inside [loop_start, loop_end): an intro
// region before loop_start plays once, then the region repeats (the wrap
// is a decoder seek — for formats without a seek table this re-decodes
// from the start, which is O(file) per wrap; short clips and formats with
// seek tables wrap cheaply).
int32_t eng_stream_read(uint64_t stream, float* out, uint32_t max_frames,
                        uint32_t* frames_read);

// Loop points, in frames of the stream's OUTPUT format. loop_end == 0
// means "the end of the file". Rejected (ENG_STREAM_ERR_BAD_ARG): a
// loop_end beyond the length, or loop_start >= loop_end. The cursor is
// not moved — a cursor past loop_end wraps at the next read; a cursor
// before loop_start plays the intro once. get_loop reports the region
// (0, 0 when no loop is set).
int32_t eng_stream_set_loop(uint64_t stream, uint64_t loop_start, uint64_t loop_end);
int32_t eng_stream_clear_loop(uint64_t stream);
int32_t eng_stream_get_loop(uint64_t stream, uint64_t* loop_start, uint64_t* loop_end);

// Progress — the flat (data-only) exposure M9-T2 asks for: queryable
// state, never a callback. length is total output frames; cursor is the
// current position (inside the loop region once looping); progress is the
// fraction of the active region played, clamped to [0, 1] (0 for a dead
// handle or an empty stream).
uint64_t eng_stream_length(uint64_t stream);
uint64_t eng_stream_cursor(uint64_t stream);
float    eng_stream_progress(uint64_t stream);

// Output channel count / sample rate of a live stream (0 for a dead handle).
uint32_t eng_stream_channels(uint64_t stream);
uint32_t eng_stream_sample_rate(uint64_t stream);

#ifdef __cplusplus
}  // extern "C"
#endif

#endif  // ENG_STREAM_H
