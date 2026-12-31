// Audio backend shim (M9-T1): flat C ABI over Steam Audio (phonon) 4.8.1.
// R-AUDIO-1/4/5/6/7/8/13/14, DESIGN.md §6.2: every phonon type stays
// behind this boundary — Goose code never sees an IPL* type (the
// "extern C handles" rule of R-AUDIO-1). Handles are opaque u64s, 0 is
// invalid everywhere, exactly like the eng_jolt_* surface.
//
// Two build shapes, one API (the GLFW optional-backend pattern):
//   * ENGINE_HAS_PHONON=1 (CMake links the fetched libphonon —
//     tools/fetch_audio.py, ADR-14): the real Steam Audio backend.
//   * otherwise: the explicit fallback — every create call fails with
//     ENG_AUDIO_STATUS_NO_BACKEND, renders report the same status. This
//     is the degradation R-AUDIO-13 requires ("degrade to direct/stereo
//     output with an explicit error when device, backend, bake, or
//     resource initialization fails"): programs linking engine_native
//     still build and run everywhere (fresh-clone job, machines without
//     the fetch), they just get no spatialization.
//
// Threading (ADR-15): this API is synchronous and single-caller. The
// engine's audio module owns the worker thread and the flat queues
// (engine.build is main_thread_only, so Goose never calls in from an
// audio callback); phonon context/simulator creation is expensive and
// not thread-safe, so it happens once, on that worker, at init.
//
// Sample format (ADR-15): 32-bit float, DEINTERLEAVED planar
// (IPLAudioBuffer{numChannels, numSamples, data[ch]}). Render calls take
// a mono input and write N output channels as N contiguous planes of
// `num_samples` floats: out = [ch0 samples..., ch1 samples..., ...].
//
// Coordinates (ADR-15): the engine and phonon share one convention —
// right-handed, +x right, +y up, forward -z (camera.goose). Conversion
// is width (f64->f32) plus the column-major (engine, ADR-04) to
// row-major (IPLMatrix4x4) transpose; this shim takes plain f32 triples
// so the Goose module owns that conversion.
//
// Example — the M9-T1 spike scenario (fixture room, wall between):
//   uint64_t ctx = eng_audio_init(48000, 1024);   // 0 = default
//   uint64_t scene = eng_audio_scene_create(ctx);
//   uint64_t wall = eng_audio_mesh_add(scene,
//       (EngF32Slice){ verts, 24 }, (EngI32Slice){ tris, 18 },
//       (EngF32Slice){ mats, 7 }, (EngI32Slice){ mat_ids, 6 });
//   eng_audio_scene_commit(scene);
//   uint64_t sim = eng_audio_sim_create(ctx, scene, 1);
//   uint64_t src = eng_audio_source_create(sim);
//   eng_audio_sim_set_listener(sim,
//       (EngF32Slice){ right, 3 }, (EngF32Slice){ up, 3 },
//       (EngF32Slice){ ahead, 3 }, (EngF32Slice){ listener_pos, 3 });
//   eng_audio_source_set(sim, src, (EngF32Slice){ source_pos, 3 });
//   eng_audio_sim_commit(sim);
//   eng_audio_sim_run_direct(sim);
//   EngAudioDirectOutputs out;
//   eng_audio_source_get_direct(sim, src, &out);   // out.occlusion etc.
//   uint64_t fx = eng_audio_effects_create(ctx, 48000, 1024);
//   float lr[2 * 1024];
//   eng_audio_render_binaural(fx, (EngF32Slice){ direction, 3 }, 1.0f,
//                             (EngF32Slice){ impulse, 1024 },
//                             (EngF32SliceMut){ lr, 2 * 1024 });  // HRTF
//   eng_audio_render_stereo(fx, ...);              // stereo fallback path
//   eng_audio_effects_destroy(fx);
//   eng_audio_shutdown(ctx);
#ifndef ENG_AUDIO_H
#define ENG_AUDIO_H

#include <stdint.h>

#include "eng_types.h"

#ifdef __cplusplus
extern "C" {
#endif

// --- Backend selection -------------------------------------------------------

// Which backend this build compiled (eng_audio_backend()).
#define ENG_AUDIO_BACKEND_FALLBACK 0u  // no phonon: explicit degradation
#define ENG_AUDIO_BACKEND_PHONON   1u  // Steam Audio (ADR-14)

// Status codes for calls that can fail (eng_audio_last_error()). Handle-
// returning calls ALSO return 0 on failure — the status says why.
enum {
    ENG_AUDIO_STATUS_OK              = 0,
    ENG_AUDIO_STATUS_NO_BACKEND      = 1,  // built without phonon (fallback)
    ENG_AUDIO_STATUS_INIT_FAILED     = 2,  // context/effect creation failed
    ENG_AUDIO_STATUS_INVALID_ARG     = 3,  // bad parameter (NULL, size, ...)
    ENG_AUDIO_STATUS_INVALID_HANDLE  = 4,  // 0 / wrong-type / stale handle
    ENG_AUDIO_STATUS_VERSION_MISMATCH = 5, // bake container version gate
    ENG_AUDIO_STATUS_BUFFER_TOO_SMALL = 6, // caller buffer too small
};

// Packed phonon version this shim was compiled against
// (major<<16 | minor<<8 | patch; 0 in the fallback build). The version
// handshake itself is phonon's: iplContextCreate fails when the linked
// library does not implement STEAMAUDIO_VERSION.
uint64_t eng_audio_version(void);

// Which backend compiled in (ENG_AUDIO_BACKEND_*).
uint64_t eng_audio_backend(void);

// Status of the most recent failed call on THIS thread (thread-local:
// the audio worker and the main thread never share a status).
uint64_t eng_audio_last_error(void);

// --- Lifecycle ----------------------------------------------------------------

// Create the backend context (the phonon version handshake happens
// here). sampling_rate Hz (default 48000 — R-AUDIO-16's budget rate) and
// frame_size samples per processing block (default 1024); 0 = default
// (scalars, not a params struct — the package's flat-ABI convention:
// no shim takes an input struct). Returns a context handle, 0 on failure
// (see eng_audio_last_error).
//
// The lifecycle IS the runtime reinit path (M9-T4 c5): eng_audio_shutdown
// + eng_audio_init recreates the backend with NO state surviving (a
// sample-rate change is a reinit). It is SEQUENTIAL — phonon keeps
// process-global state that leaks if a second context is created while
// one is alive (verified under LSan), so run ONE context at a time
// (shutdown the old before init'ing the new). Backend WARNING/ERROR
// messages reach stderr via a filtered log sink (R-AUDIO-13's "explicit
// error", the human half); eng_audio_last_error is the programmatic half.
uint64_t eng_audio_init(int32_t sampling_rate, int32_t frame_size);

// Tear down the context and every object still alive in it. Safe to call
// with 0 / after a failed init.
void eng_audio_shutdown(uint64_t ctx);

// --- Scene + geometry (R-AUDIO-5) ---------------------------------------------

// Create an empty static scene (phonon's built-in ray tracer).
uint64_t eng_audio_scene_create(uint64_t ctx);

// Add one triangle mesh. Slices (the package's { data, len } marshaling —
// eng_types.h); the counts come from the lengths, so they can never
// disagree with the pointers:
//   verts       num_verts * 3 floats  (x, y, z; len % 3 == 0)
//   tris        num_tris  * 3 int32   (vertex indices, CCW winding —
//                                      phonon's convention, same as the
//                                      engine's front faces)
//   materials   num_mats  * 7 floats  (absorption[3], scattering,
//                                      transmission[3] — IPLMaterial's
//                                      layout, 500 Hz/1 kHz/2 kHz bands)
//   mat_indices num_tris  * 1 int32   (material index per triangle)
// Returns a mesh handle, 0 on failure. The shim copies the arrays
// into slot-owned storage (M9-T4): the caller may free its arrays as
// soon as mesh_add returns; the copies live until the mesh is
// released (eng_audio_mesh_release, scene_destroy, or the shutdown
// sweep).
uint64_t eng_audio_mesh_add(uint64_t scene,
                            EngF32Slice verts, EngI32Slice tris,
                            EngF32Slice materials, EngI32Slice mat_indices);

// Release one mesh (M9-T4 c4): it stops affecting propagation, and
// its slot-owned array copies are freed. The handle is dead afterwards
// (a second release is a silent no-op — the destroy-family
// convention). Phonon's static meshes are immutable, so MOVING
// geometry is release + mesh_add at the new position + scene_commit:
// only the released mesh's data is invalidated — the scene's other
// meshes keep their handles, their copies, and their propagation
// contribution (test 229 pins the bit-identical readouts of an
// untouched mesh across another mesh's move). A mesh whose scene was
// already destroyed is swept by scene_destroy itself, so this is only
// ever called on meshes of a live scene (a dead handle is a no-op
// either way). Commit after releasing, like after mesh_add.
void eng_audio_mesh_release(uint64_t mesh);

// Commit pending mesh changes (required after mesh_add or
// mesh_release before simulating).
void eng_audio_scene_commit(uint64_t scene);

// Destroy the scene and every mesh in it (their slots are freed —
// handles die with the scene; a later mesh_release on them is a
// silent no-op).
void eng_audio_scene_destroy(uint64_t scene);

// --- Simulation (R-AUDIO-5/6/15) ------------------------------------------------

// Simulation params (M9-T4 c2): the ADR-15 spike constants became
// parameters. Reordered padding-free like eng_jolt_character_params so
// a Goose struct mirror is layout-identical (pinned by
// test_audio_spike's static_asserts). Every field is a plain value — no
// sentinels: the defaults below are what eng_audio_sim_params_init
// writes, and sim_create_ex REFUSES anything out of range (no silent
// clamping).
typedef struct eng_audio_sim_params {
    float   max_duration;              // offset 0:  IR window length (s, > 0)
    float   irradiance_min_distance;   // 4:         irradiance probe min distance (m, >= 0)
    int32_t max_order;                 // 8:         max Ambisonics order (>= 0; IR channels = (order+1)^2)
    int32_t max_num_sources;           // 12:        max simultaneous reflected sources (>= 1; R-AUDIO-16 budget)
    int32_t max_num_rays;              // 16:        max reflection rays per sim (>= 1)
    int32_t num_diffuse_samples;       // 20:        diffuse reflection samples (>= 0)
    int32_t max_num_occlusion_samples; // 24:        volumetric-occlusion sample max (>= 1)
    int32_t ray_batch_size;            // 28:        rays per trace batch (>= 1)
    int32_t num_bounces;               // 32:        reflection bounces (>= 0)
} eng_audio_sim_params; // size 36, no padding anywhere

// Fill `p` with the ADR-15 spike defaults: 2 s window, order 1,
// 32 sources, 100 rays, 8 diffuse samples, 16 occlusion samples,
// 32-ray batches, 8 bounces, 1 m irradiance distance — byte-for-byte
// what the pre-M9-T4 hardcoded simulator ran.
//
//   eng_audio_sim_params p;
//   eng_audio_sim_params_init(&p);
void eng_audio_sim_params_init(eng_audio_sim_params *p);

// Create a simulator over a scene with the DEFAULT params
// (eng_audio_sim_params_init's values). num_threads: ray-tracing
// threads (0 = 1). The default is 1: propagation readouts must be
// deterministic for a fixed binary + scene + query order (R-AUDIO-15);
// multi-threaded tracing is per-ray deterministic too, but the golden
// gate wants the cheap guarantee.
uint64_t eng_audio_sim_create(uint64_t ctx, uint64_t scene, int32_t num_threads);

// Create a simulator over a scene with explicit params. `params` NULL =
// the defaults (sim_create's shape). Returns a sim handle, or 0 on any
// refusal (bad handles, out-of-range params — see eng_audio_sim_params'
// per-field rules; phonon's own rejections surface as INIT_FAILED).
// The params are kept for the sim's lifetime and drive every commit's
// shared/per-source inputs (rays, bounces, duration, order, occlusion
// samples) — they are budgets, not one-shot settings.
//
//   eng_audio_sim_params p;
//   eng_audio_sim_params_init(&p);
//   p.max_duration = 1.0f;  // cheaper, shorter reverb tails
//   uint64_t sim = eng_audio_sim_create_ex(ctx, scene, 1, &p);
uint64_t eng_audio_sim_create_ex(uint64_t ctx, uint64_t scene,
                                 int32_t num_threads,
                                 const eng_audio_sim_params *params);

// Create a source (direct + reflections simulation flags).
uint64_t eng_audio_source_create(uint64_t sim);
void eng_audio_source_destroy(uint64_t sim, uint64_t src);

// Listener coordinate space: right/up/ahead are unit triples (each a
// 3-float slice), pos is the origin. Identity basis = the engine's
// camera axes at yaw 0 (camera.goose: forward -z, up +y, right +x).
void eng_audio_sim_set_listener(uint64_t sim,
                                EngF32Slice right, EngF32Slice up,
                                EngF32Slice ahead, EngF32Slice pos);

// Source position (point source, identity orientation — cones/directivity
// land with M9-T3's source component). pos: a 3-float slice.
void eng_audio_source_set(uint64_t sim, uint64_t src, EngF32Slice pos);

// Commit pending listener/source changes (required before running).
void eng_audio_sim_commit(uint64_t sim);

// Run the direct simulation (distance attenuation, air absorption,
// directivity, occlusion) for all sources. Synchronous — the audio
// worker owns this call (ADR-15); phonon's own docs warn it must not run
// on the audio processing thread when occlusion is enabled, which is
// exactly why the engine module snapshots state onto a worker.
void eng_audio_sim_run_direct(uint64_t sim);

// Run the reflections simulation (generates the reverb IR). Same
// ownership rules as run_direct.
void eng_audio_sim_run_reflections(uint64_t sim);

// Direct-simulation readout for one source. occlusion follows phonon's
// convention: a factor in [0, 1] where 1 = NOT occluded and 0 = fully
// occluded (the spike asserts the wall/no-wall ordering; the exact gain
// mapping is M9-T3's golden-render concern). distance_attenuation is a
// linear gain in [0, 1]; air_absorption is per-band [3]; directivity is
// the pattern gain at the listener.
typedef struct {
    float occlusion;
    float distance_attenuation;
    float air_absorption[3];
    float directivity;
} EngAudioDirectOutputs;

void eng_audio_source_get_direct(uint64_t sim, uint64_t src,
                                 EngAudioDirectOutputs* out);

// Reflections readout for one source: the simulation's impulse response
// handle (opaque to callers — only the reverb renderer below consumes
// it) and whether it is valid. num_channels/ir_size describe the IR the
// simulator's params produce: (max_order+1)^2 channels,
// max_duration * sampling_rate samples (M9-T4 c2 — the defaults are
// order 1 / 2 s -> 4 channels).
typedef struct {
    int valid;          // 1 when the simulation produced an IR
    int num_channels;   // (order+1)^2
    int ir_size;        // duration * sampling_rate
} EngAudioReflectionOutputs;

void eng_audio_source_get_reflections(uint64_t sim, uint64_t src,
                                      EngAudioReflectionOutputs* out);

// --- Effects: direct / stereo / HRTF (R-AUDIO-4/6) --------------------------------

// Direct-effect apply flags (R-AUDIO-6): which of the gains the direct
// path applies (the gains themselves are the render_direct scalars below —
// read off the simulation or set explicitly).
#define ENG_AUDIO_DIRECT_APPLY_DISTANCEATTENUATION  1u
#define ENG_AUDIO_DIRECT_APPLY_AIRABSORPTION        2u
#define ENG_AUDIO_DIRECT_APPLY_DIRECTIVITY          4u
#define ENG_AUDIO_DIRECT_APPLY_OCCLUSION            8u
#define ENG_AUDIO_DIRECT_APPLY_ALL \
    (ENG_AUDIO_DIRECT_APPLY_DISTANCEATTENUATION | ENG_AUDIO_DIRECT_APPLY_AIRABSORPTION | \
     ENG_AUDIO_DIRECT_APPLY_DIRECTIVITY | ENG_AUDIO_DIRECT_APPLY_OCCLUSION)

// Create the effect bundle: direct (1-channel) + panning (stereo) +
// binaural (HRTF, phonon's built-in dataset). sampling_rate/frame_size
// must match the context's. The HRTF load is the expensive part (and is
// NOT thread-safe — ADR-15): it happens here, once, on the audio worker.
uint64_t eng_audio_effects_create(uint64_t ctx, int32_t sampling_rate,
                                  int32_t frame_size);
void eng_audio_effects_destroy(uint64_t effects);

// Render paths. Input `in`: num_samples mono floats. Output `out`:
// deinterleaved planar f32 — stereo/binaural write 2 planes (L then R) of
// num_samples floats (out.len == 2 * in.len); direct writes 1 plane
// (out.len == in.len). The counts come from the slice lengths, so they
// can never disagree with the pointers. Returns ENG_AUDIO_STATUS_OK or an
// error (buffers are the caller's; the shim never allocates).
//
// render_direct gains (R-AUDIO-6): distance_attenuation / directivity /
// occlusion are linear gains in [0, 1]; air_absorption is a 3-float slice
// (per-band [3], 500 Hz/1 kHz/2 kHz); flags selects which of them apply
// (ENG_AUDIO_DIRECT_APPLY_*).
//
// direction (panning + binaural): a 3-float slice — the unit vector
// pointing from the LISTENER towards the source (phonon's convention; the
// module converts source - listener positions into it). spatial_blend:
// binaural only, 0 = dry input, 1 = fully spatialized (panning ignores
// it — the panning effect has no blend).
uint64_t eng_audio_render_direct(uint64_t effects,
                                 float distance_attenuation,
                                 EngF32Slice air_absorption,
                                 float directivity, float occlusion,
                                 uint32_t flags,
                                 EngF32Slice in, EngF32SliceMut out);
uint64_t eng_audio_render_stereo(uint64_t effects,
                                 EngF32Slice direction,
                                 float spatial_blend,
                                 EngF32Slice in, EngF32SliceMut out);
uint64_t eng_audio_render_binaural(uint64_t effects,
                                   EngF32Slice direction,
                                   float spatial_blend,
                                   EngF32Slice in, EngF32SliceMut out);

// --- Per-source binaural: shared HRTF + one effect per voice (M9-T3 c3) --------------

// The effects bundle above owns ONE HRTF + ONE binaural effect — fine for
// the spike's single-voice renders, wrong for the spatial path: every
// voice needs its OWN binaural effect (the convolution state is
// per-instance — "per-voice effect instances mandatory"), while the HRTF
// itself (~6-20 ms to create, NOT thread-safe — ADR-15 §5) is created ONCE
// and shared. This is that surface: the device shim's spatial attach
// creates the shared HRTF on the audio worker (once), and eng_spatial_
// phonon (the phonon HRTF render hook) creates one binaural effect per
// eng_spatial source lazily (~11 us each against the shared HRTF).
//
// Handle tags: 9 = HRTF, 10 = BINAURAL (the eng_audio slice of the
// engine's handle tag space — distinct from eng_spatial's 4/5 and the
// device's 3, so a foreign handle never resolves here).

// Create the shared HRTF: phonon's built-in dataset, no normalization,
// volume 1.0 (the same settings as the effects bundle — the spike's
// goldens pin this configuration). sampling_rate/frame_size match the
// context's (IPLAudioSettings). Call on the audio worker, once (the
// creation is expensive and not thread-safe). Returns the handle, 0 on
// failure. Destroy with eng_audio_hrtf_destroy AFTER every binaural
// effect created from it (the refcount order).
uint64_t eng_audio_hrtf_create(uint64_t ctx, int32_t sampling_rate,
                               int32_t frame_size);
void eng_audio_hrtf_destroy(uint64_t hrtf);

// Create ONE per-voice binaural effect against the shared HRTF (~11 us —
// cheap enough to create lazily on first use, on the worker).
// sampling_rate/frame_size must match the HRTF's; frame_size is the
// render block size eng_audio_binaural_render enforces (phonon's
// overlap-add convolution hard-requires numSamples == frameSize — a
// partial block is INVALID_ARG, the caller buffers partial tails itself,
// which is the render hook's job). Returns the handle, 0 on failure.
uint64_t eng_audio_binaural_create(uint64_t ctx, int32_t sampling_rate,
                                   int32_t frame_size, uint64_t hrtf);
void eng_audio_binaural_destroy(uint64_t fx);

// Clear the effect's internal convolution state (and any pending tail):
// a voice's effect reused by the next voice must not bleed the previous
// voice's state into it. The spatial hook calls this when it sees a new
// voice on a source (the render state carries the voice handle).
void eng_audio_binaural_reset(uint64_t fx);

// Render ONE block: `in` is exactly frame_size mono samples (1 plane —
// the spatial hook downmixes its dry block to mono before calling);
// `out` is 2 planes of frame_size floats (L then R, the planar
// convention above). direction: the unit vector pointing from the
// LISTENER towards the source (phonon's convention — eng_spatial's
// render state computes it in exactly this shape). spatial_blend is
// clamped to [0, 1]. Returns ENG_AUDIO_STATUS_OK or an error (bad
// handle / wrong buffer sizes / bad direction length).
uint64_t eng_audio_binaural_render(uint64_t fx, EngF32Slice direction,
                                   float spatial_blend, EngF32Slice in,
                                   EngF32SliceMut out);

// --- Reflections -> reverb rendering (R-AUDIO-6/8) -------------------------------

// Create the reverb renderer: a convolution reflection effect + an
// Ambisonics decode effect (order-1 IR -> 4 channels -> stereo, binaural
// via the same HRTF convention as the binaural path). duration/order MUST
// match the simulator's max_duration/max_order params (M9-T4 c2 — the
// defaults are 2 s / order 1, ADR-15). frame_size MUST be >= 1024, the
// engine's standard processing frame (M9-T5 c2): phonon 4.8.1's
// convolution reflection effect SEGVs below ~640 (verified: it crashes
// at 512 and under), and render/decode enforce the frame they were
// created with (num_samples >= frame_size — partial blocks are
// INVALID_ARG, the same shape as the binaural path's).
uint64_t eng_audio_reverb_create(uint64_t ctx, int32_t sampling_rate,
                                 int32_t frame_size,
                                 float duration, int32_t order);
void eng_audio_reverb_destroy(uint64_t reverb);

// Render one source's reflections output (the simulation IR) against a
// mono input: in is num_samples mono floats; out is (order+1)^2
// Ambisonics planes of num_samples floats (the channel count is the
// reverb handle's own — out.len must equal it times in.len).
// num_samples MUST be >= the reverb's frame_size (M9-T5 c2: phonon
// 4.8.1's reflection effect over-reads smaller buffers — INVALID_ARG
// otherwise).
uint64_t eng_audio_reverb_render(uint64_t reverb, uint64_t sim, uint64_t src,
                                 EngF32Slice in, EngF32SliceMut out);

// Decode Ambisonics -> stereo (binaural decode through the HRTF).
// in_amb is num_amb planes of num_samples floats (num_amb = the reverb
// handle's (order+1)^2; the DECODE ceiling is ENG_AUDIO_DECODE_MAX_ORDER
// = 3 / 16 planes — phonon 4.8.1 crashes at order 4, refused with
// INVALID_ARG; M9-T5 c2 raised the old 8-channel cap that contradicted
// reverb_create's order range); out is 2 planes (L then R) of
// num_samples — num_samples derives from out.len / 2, so no count can
// disagree. num_samples MUST be >= the reverb's frame_size (M9-T5 c2:
// phonon 4.8.1's decode effect over-writes smaller buffers — INVALID_ARG
// otherwise).
//
// The identity-orientation decode: the sound field stays fixed around
// the head. reverb_decode_ex takes the listener's reference orientation
// (world-fixed field) — the engine's render path uses that one.
uint64_t eng_audio_reverb_decode(uint64_t reverb,
                                 EngF32Slice in_amb, EngF32SliceMut out);

// Decode with the listener's reference orientation (M9-T5 c2, R-AUDIO-8/9):
// orientation is 9 floats laid out [right(3), up(3), ahead(3)] — the
// listener's basis as unit vectors (the same contract set_listener
// documents; the caller owns normalization). The sound field is
// WORLD-fixed: rotating the basis rotates the decoded stereo with it.
// Everything else matches reverb_decode.
uint64_t eng_audio_reverb_decode_ex(uint64_t reverb,
                                    EngF32Slice in_amb, EngF32SliceMut out,
                                    EngF32Slice orientation);

// --- Ambisonic formats (R-AUDIO-8, M9-T5) -----------------------------------------

// Channel ordering + normalization schemes for Ambisonic buffers. The
// values mirror phonon's IPLAmbisonicsType (the shim range-checks
// anyway; identical numerics keep the mapping trivial). N3D is
// phonon's native format (ACN + orthonormal SH) — keep anything that
// stays inside the engine in N3D (phonon.h's performance note);
// SN3D is AmbiX, the usual interchange format for baked Ambisonic
// assets; FUMA is B-format.
#define ENG_AUDIO_AMBISONIC_N3D  0
#define ENG_AUDIO_AMBISONIC_SN3D 1
#define ENG_AUDIO_AMBISONIC_FUMA 2

// The supported Ambisonic order ceiling: order 4 -> (4+1)^2 = 25 planes
// (the same range reverb_create and sim_create_ex validate).
#define ENG_AUDIO_AMBISONIC_MAX_ORDER 4

// The BINAURAL DECODE ceiling: order 3 (16 planes). phonon 4.8.1's
// AmbisonicsDecodeEffect crashes at order 4 (infinite recursion ->
// stack overflow inside libphonon, verified with order 1/2/3 decodes
// clean and order 4 crashing regardless of orientation), while the
// reflection/render path handles order 4 fine. The shim REFUSES
// order-4 decode buffers (INVALID_ARG) instead of crashing;
// reverb_create keeps its 0..4 range (the IR/render path is proven at
// order 4 — M9-T8's ambisonic output will need it).
#define ENG_AUDIO_DECODE_MAX_ORDER 3
#define ENG_AUDIO_DECODE_MAX_PLANES 16

// Convert one Ambisonic buffer between formats (R-AUDIO-8: "channel
// order and normalization conversion"). in/out are planar with the SAME
// channel count — all three schemes use (order+1)^2 channels at a given
// order — and num_channels must be a perfect square in [1, 25] (order
// 0..4). num_samples = in.len / num_channels; in.len must equal out.len.
// ctx: the backend context (phonon's conversion needs one). Returns
// ENG_AUDIO_STATUS_OK or an error status.
int32_t eng_audio_ambisonic_convert(uint64_t ctx, int32_t format_in,
                                    int32_t format_out, int32_t num_channels,
                                    EngF32Slice in, EngF32SliceMut out);

// --- Versioned baked data (R-AUDIO-7) --------------------------------------------

// The engine's bake container (ADR-15): a 24-byte header in front of a
// hash block + phonon's serialized-object payload. The version gate is
// the point — a blob baked by a different phonon or a different
// container revision is rejected with ENG_AUDIO_STATUS_VERSION_MISMATCH
// instead of being misread.
//
// Container v2 (M9-T5 c3) adds the hash block: three FNV-1a 64 hashes
// (the engine's established hash — assets' file_hash/image_hash parity)
// in fixed order [scene, material, settings], 24 bytes, no padding,
// between the header and the phonon payload. Stale-bake detection
// (M9-T5 c4) compares the current scene/material/settings hashes to
// the loaded block; a stored 0 means "not provided" (FNV-1a never
// yields 0 over real data). v1 blobs (no block) are rejected with
// VERSION_MISMATCH — the gate forces the re-bake, by design.
#define ENG_AUDIO_BAKE_MAGIC   0x45414D42u  // 'EAMB'
#define ENG_AUDIO_BAKE_VERSION 2u
#define ENG_AUDIO_BAKE_HASH_BLOCK_SIZE 24u  // 3 x u64, fixed order

typedef struct {
    uint32_t magic;           // ENG_AUDIO_BAKE_MAGIC
    uint32_t format_version;  // ENG_AUDIO_BAKE_VERSION
    uint32_t phonon_version;  // STEAMAUDIO_VERSION at bake time
    uint32_t has_hash_block;  // v2: always 1 (load refuses anything else)
    uint64_t payload_size;    // bytes following the header (block + payload)
} EngAudioBakeHeader;         // 24 bytes, no padding on any target ABI

// Probe-batch lifecycle (the bake unit): create, add probes (sphere
// centers) or generate them from the scene, commit, then save/load
// through the container above.
uint64_t eng_audio_probe_batch_create(uint64_t ctx);
void eng_audio_probe_batch_add_probe(uint64_t batch,
                                     EngF32Slice center, float radius);
void eng_audio_probe_batch_commit(uint64_t batch);
uint64_t eng_audio_probe_batch_num_probes(uint64_t batch);
void eng_audio_probe_batch_destroy(uint64_t batch);

// Generate probes from the scene into the batch (M9-T5 c3): phonon's
// uniform-floor grid over the [bounds_min, bounds_max] volume (each a
// 3-float slice; per-axis min <= max is required — an inverted axis is
// INVALID_ARG), spacing meters between neighbors, height meters above
// the floor. Generation APPENDS to the batch's probes; commit still
// required before baking/saving. spacing <= 0 or height < 0: INVALID_ARG
// (refuse, never clamp). Returns the generated probe count (the grid is
// deterministic for a fixed scene + params), 0 on failure — the status
// mirrors via eng_audio_last_error (INVALID_HANDLE / INVALID_ARG /
// INIT_FAILED when the grid comes out empty).
uint64_t eng_audio_probe_batch_generate(uint64_t batch, uint64_t scene,
                                        EngF32Slice bounds_min,
                                        EngF32Slice bounds_max,
                                        float spacing, float height);

// --- Bake orchestration (R-AUDIO-7, M9-T5) ---------------------------------------

// The baked-data layer variation: how source/listener positions depend
// on the probe position (mirrors phonon's IPLBakedDataVariation).
// REVERB: listener-position-dependent reverb — the runtime bake for
// static scene propagation. STATICSOURCE / STATICLISTENER: a fixed
// endpoint sphere (the params' endpoint field). DYNAMIC: probe pairs —
// pathing only (the pathing bake bakes DYNAMIC; the reflections bake
// refuses it).
#define ENG_AUDIO_BAKE_VARIATION_REVERB         0
#define ENG_AUDIO_BAKE_VARIATION_STATICSOURCE   1
#define ENG_AUDIO_BAKE_VARIATION_STATICLISTENER 2
#define ENG_AUDIO_BAKE_VARIATION_DYNAMIC        3

// Reflections bake flags (mirror phonon's IPLReflectionsBakeFlags):
// bake convolution IRs / parametric reverb. The engine's render path
// consumes convolution (the reverb renderer); parametric is available
// for future hybrid rendering.
#define ENG_AUDIO_BAKE_FLAGS_CONVOLUTION (1u << 0)
#define ENG_AUDIO_BAKE_FLAGS_PARAMETRIC  (1u << 1)
#define ENG_AUDIO_BAKE_FLAGS_ALL         0x3u

// Reflections bake params (M9-T5 c3): the fixed layout of phonon's
// IPLReflectionsBakeParams the engine bakes with — padding-free like
// eng_audio_sim_params (pinned by static_assert; the Goose mirror lands
// with the bake commands). eng_audio_reflections_bake_params_init
// writes the engine's starting point (the editor bakes tune per
// project); the bake REFUSES anything out of range (no clamping):
//
//   simulated_duration > 0; saved_duration > 0 and <= simulated;
//   irradiance_min_distance >= 0; order 0..4; num_rays >= 1;
//   num_diffuse_samples >= 0; num_bounces >= 0; ray_batch_size >= 1;
//   bake_batch_size >= 1; num_threads >= 0 (0 = 1 — the deterministic
//   default; R-AUDIO-15's reproducibility); variation REVERB/
//   STATICSOURCE/STATICLISTENER (DYNAMIC refused — probe-pair
//   reflections are meaningless); endpoint radius > 0 for
//   STATICSOURCE/STATICLISTENER (ignored otherwise); bake_flags a
//   nonzero subset of ENG_AUDIO_BAKE_FLAGS_ALL.
typedef struct eng_audio_reflections_bake_params {
    float   simulated_duration;      // 0:  simulated IR window length (s, > 0)
    float   saved_duration;          // 4:  saved IR window length (s, > 0, <= simulated)
    float   irradiance_min_distance; // 8:  irradiance probe min distance (m, >= 0)
    float   endpoint[4];             // 12: endpoint sphere center(3) + radius(1) —
                                     //     STATICSOURCE/STATICLISTENER only
    int32_t order;                   // 28: IR Ambisonics order (0..4)
    int32_t num_rays;                // 32: rays per probe (>= 1)
    int32_t num_diffuse_samples;     // 36: diffuse samples (>= 0)
    int32_t num_bounces;             // 40: bounces (>= 0)
    int32_t ray_batch_size;          // 44: rays per trace batch (>= 1)
    int32_t bake_batch_size;         // 48: probes baked simultaneously (>= 1)
    int32_t num_threads;             // 52: bake threads (>= 0; 0 = 1)
    int32_t variation;               // 56: layer variation (ENG_AUDIO_BAKE_VARIATION_*)
    uint32_t bake_flags;             // 60: ENG_AUDIO_BAKE_FLAGS_* (nonzero subset)
} eng_audio_reflections_bake_params; // size 64, no padding anywhere

// Fill `p` with the engine's bake starting point: 2 s simulated/saved
// window (matching the sim's default max_duration — baked IRs must fit
// the runtime reverb window), order 1, 32 rays, 4 diffuse samples, 4
// bounces, 32-ray batches, 4-probe bake batches, 1 thread, REVERB
// variation, convolution flags, 1 m irradiance distance, zero endpoint.
void eng_audio_reflections_bake_params_init(eng_audio_reflections_bake_params *p);

// Pathing bake params (M9-T5 c3): phonon's IPLPathBakeParams subset the
// engine bakes with (the variation is DYNAMIC — fixed, not a param).
// Padding-free like the above. Refuse-not-clamp: radius > 0, threshold
// in [0, 1], vis_range > 0, path_range > 0, num_samples >= 1,
// num_threads >= 0 (0 = 1). vis_range/path_range bound the bake at the
// scene's scale (phonon: pairs beyond vis_range are not mutually
// visible; paths beyond path_range do not exist) — the editor sets them
// per project; the defaults suit a small interior.
typedef struct eng_audio_path_bake_params {
    float   radius;        // 0:  probe sphere radius (m, > 0)
    float   threshold;     // 4:  unoccluded-ray fraction threshold ([0, 1])
    float   vis_range;     // 8:  max pair distance for visibility (m, > 0)
    float   path_range;    // 12: max path length (m, > 0)
    int32_t num_samples;   // 16: point samples per probe (>= 1)
    int32_t num_threads;   // 20: bake threads (>= 0; 0 = 1)
} eng_audio_path_bake_params; // size 24, no padding anywhere

void eng_audio_path_bake_params_init(eng_audio_path_bake_params *p);

// Bake one layer into a committed batch (M9-T5 c3). Synchronous: the
// bake runs on the caller's thread (phonon's bakers block; "only one
// bake in progress at a time"). phonon's bake calls return void — a
// phonon-side rejection surfaces through the [steam-audio] log sink —
// so the shim verifies the layer's data size after the call and reports
// INIT_FAILED when no data came out. params NULL = the init defaults.
// Progress: phonon's callback sinks into the batch slot; read the last
// reported value with eng_audio_bake_progress (1.0 when the bake
// finished). Cancel from another thread: eng_audio_bake_cancel.
// Returns ENG_AUDIO_STATUS_OK, or an error status: INVALID_HANDLE /
// INVALID_ARG (the refusals above) / INIT_FAILED (phonon produced no
// layer data — its bake calls return void, so the shim verifies the
// layer's size after the call; phonon's own message lands in the
// [steam-audio] log sink).
uint64_t eng_audio_bake_reflections(uint64_t batch, uint64_t scene,
                                    const eng_audio_reflections_bake_params *params);
uint64_t eng_audio_bake_pathing(uint64_t batch, uint64_t scene,
                                const eng_audio_path_bake_params *params);

// The last progress value (0..1) phonon's callback reported for this
// batch's most recent bake (0 before any bake; a bad handle reports
// INVALID_HANDLE and 0.0). Best-effort under a concurrent bake: the
// callback writes on phonon's thread, the read is the poller's (the
// engine's single-caller contract covers the ordering).
float eng_audio_bake_progress(uint64_t batch);

// Cancel a running bake on this context (both data types; phonon's
// per-context cancel — the engine bakes one layer at a time per
// context). Cancelling an idle context is a benign no-op (OK), never
// an error. Returns ENG_AUDIO_STATUS_OK, or INVALID_HANDLE on a bad
// handle.
uint64_t eng_audio_bake_cancel(uint64_t ctx);

// Serialize the batch into a versioned container (no hash block — the
// zero-hash convenience, eng_audio_bake_save_ex's shape). Writes the
// header + hash block + payload into out (out.len must be at least the
// total, else ENG_AUDIO_STATUS_BUFFER_TOO_SMALL); returns bytes written
// or 0.
uint64_t eng_audio_bake_save(uint64_t batch, EngU8Slice out);

// Serialize with the stale-detection hash block (M9-T5 c4): the three
// FNV-1a 64 hashes in fixed order [scene, material, settings] (0 = not
// provided). Otherwise identical to eng_audio_bake_save.
uint64_t eng_audio_bake_save_ex(uint64_t batch, uint64_t hash_scene,
                                uint64_t hash_material,
                                uint64_t hash_settings, EngU8Slice out);

// Load a version-matched bake: magic + format + phonon version must all
// match (and v2's hash block must be present + fit), then the payload
// becomes a probe batch handle (0 on failure — the status distinguishes
// VERSION_MISMATCH from a corrupt payload).
uint64_t eng_audio_bake_load(uint64_t ctx, EngU8ConstSlice data);

// A loaded batch's hash block (zero-filled when the batch was not
// loaded from a container, or a hash was not provided). Fixed order:
// scene, material, settings. Bad handle: INVALID_HANDLE, zeros.
void eng_audio_bake_get_hashes(uint64_t batch, uint64_t *out_scene,
                               uint64_t *out_material, uint64_t *out_settings);

// Attach a loaded batch's baked layers to a simulator (reverb / static
// source / pathing data — R-AUDIO-7's "runtime may combine baked results
// with dynamic occlusion").
void eng_audio_sim_add_baked(uint64_t sim, uint64_t batch);

#ifdef __cplusplus
}
#endif

#endif // ENG_AUDIO_H
