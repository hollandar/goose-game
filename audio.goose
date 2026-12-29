// audio — the engine's audio surface (M9-T1): a thin typed shell over
// the native audio shim (src/include/eng_audio.h) — Steam Audio
// (phonon) 4.8.1 behind a flat C ABI, with an explicit no-backend
// fallback (R-AUDIO-1/13, ADR-14/15, DESIGN.md §6.2).
//
// What landed with the M9-T1 spike:
//   * backend lifecycle: init/shutdown, the version + backend queries,
//     and the typed Status enum over the shim's status codes;
//   * static scenes: mesh_add (verts/tris/materials/mat_indices as
//     slices — the { data, len } marshaling of eng_types.h), commit,
//     destroy; the Material descriptor + material_data() flatten to
//     phonon's 7-float-per-material layout (absorption[3], scattering,
//     transmission[3] — 500 Hz/1 kHz/2 kHz bands);
//   * simulation: sim/source handles, the Listener descriptor (basis +
//     position), source positions, direct + reflections runs, and the
//     typed DirectOutputs/ReflectionOutputs readouts. Occlusion is
//     phonon's convention: 1 = clear, 0 = fully occluded (ADR-15 §3 —
//     the spike's exact 0.0/1.0 asserts are the executable record);
//   * rendering: the direct-effect gain path (R-AUDIO-6), stereo
//     panning, and the binaural HRTF path — the two deterministic
//     impulse renders the spike proves (bit-identical across fresh
//     effect instances, R-AUDIO-15) — plus reverb render (the
//     reflections IR convolved with the input) and its Ambisonics
//     decode (R-AUDIO-8);
//   * versioned bakes: probe batches, save/load through the 24-byte
//     version-gated container (R-AUDIO-7), and sim_add_baked to
//     attach a loaded batch to a simulator;
//   * coordinate helpers: to_sim — the engine's f64 scene/camera space
//     into phonon's f32 simulation space (ADR-15 §10).
//
// Threading (ADR-15): the shim is synchronous and single-caller — the
// engine's audio module (M9-T2) owns the worker thread that runs the
// sim/render calls. Everything here is safe to call from whatever
// thread owns the audio graph; nothing here spawns or locks.
//
// Degradation (R-AUDIO-13): without phonon (fresh clone, the Windows
// job until M9-T8, machines that never ran tools/fetch_audio.py),
// every create returns 0 and every render reports Status.NoBackend —
// programs build and run everywhere, they just get no spatialization.
// test/unit/224_audio asserts both backend shapes.
namespace audio;

import vec;  // vec3 (descriptors, coordinate helpers)

/// The module name ("audio" — the sibling-module convention).
/// Example:
///     let n = audio::name();   // "audio"
fn name() -> u8[:] { "audio" }

// --- Backend + status ----------------------------------------------------------

// Which backend this build compiled (eng_audio_backend()).
const BACKEND_FALLBACK: u64 = 0;  // no phonon: explicit degradation
const BACKEND_PHONON:   u64 = 1;  // Steam Audio (ADR-14)

/// The shim's status codes as a typed enum (mirrors
/// ENG_AUDIO_STATUS_* in eng_audio.h). Handle-returning calls ALSO
/// return 0 on failure — last_status() says why.
enum Status {
    Ok,
    NoBackend,       // built without phonon (the fallback)
    InitFailed,      // context/effect creation failed
    InvalidArg,      // bad parameter (size, shape, ...)
    InvalidHandle,   // 0 / wrong-type / stale handle
    VersionMismatch, // bake container version gate (R-AUDIO-7)
    BufferTooSmall,  // caller buffer too small
}

// --- Descriptors ----------------------------------------------------------------

/// The listener's coordinate space: right/up/ahead are unit basis
/// vectors and pos the origin — the engine's camera axes (camera.goose:
/// right +x, up +y, forward -z, identity at yaw 0) are the defaults.
/// f32: phonon's simulation space; convert scene/camera f64 through
/// to_sim().
struct Listener {
    right: vec3<f32> = vec3<f32> { 1.0, 0.0, 0.0 },
    up:    vec3<f32> = vec3<f32> { 0.0, 1.0, 0.0 },
    ahead: vec3<f32> = vec3<f32> { 0.0, 0.0, -1.0 },
    pos:   vec3<f32> = vec3<f32> { 0.0, 0.0, 0.0 },
}

/// One acoustic material — phonon's IPLMaterial layout: absorption per
/// band (500 Hz / 1 kHz / 2 kHz), scattering, transmission per band.
/// The defaults are the spike fixture's drywall-ish values.
struct Material {
    absorption:   vec3<f32> = vec3<f32> { 0.05, 0.03, 0.02 },
    scattering:   f32 = 0.5,
    transmission: vec3<f32> = vec3<f32> { 0.3, 0.2, 0.1 },
}

/// Flatten a Material into mesh_add's per-material slice layout
/// (7 floats: absorption.x, absorption.y, absorption.z, scattering,
/// transmission.x, transmission.y, transmission.z).
/// Example:
///     var mats: f32[7] = audio::material_data(audio::Material { .. });
fn material_data(m: Material) -> f32[7] {
    [m.absorption.x, m.absorption.y, m.absorption.z,
     m.scattering,
     m.transmission.x, m.transmission.y, m.transmission.z]
}

/// One source's direct-simulation readout (the direct pass's gains).
/// occlusion: 1 = clear, 0 = fully occluded (phonon's convention —
/// ADR-15 §3); distance_attenuation: linear gain in [0, 1];
/// air_absorption: per-band [3]; directivity: the pattern gain at the
/// listener.
struct DirectOutputs {
    occlusion:            f32 = 0.0,
    distance_attenuation: f32 = 0.0,
    air_absorption:       vec3<f32> = vec3<f32> { 0.0, 0.0, 0.0 },
    directivity:          f32 = 0.0,
}

/// One source's reflections readout: valid when the simulation produced
/// an IR; num_channels = (order+1)^2 (order 1 -> 4); ir_size =
/// duration * sampling_rate samples.
struct ReflectionOutputs {
    valid:        bool = false,
    num_channels: i32 = 0,
    ir_size:      i32 = 0,
}

// --- Coordinate helpers -----------------------------------------------------------

/// The engine's f64 scene/camera space into phonon's f32 simulation
/// space (ADR-15 §10) — Transform.pos / camera axes in, listener/source
/// coordinates out.
/// Example:
///     let p = audio::to_sim(vec3<f64> { 0.0, 1.5, -2.0 });
fn to_sim(v: vec3<f64>) -> vec3<f32> {
    vec3<f32> { v.x as f32, v.y as f32, v.z as f32 }
}

// --- Lifecycle ----------------------------------------------------------------------

/// The packed phonon version this build links (major<<16 | minor<<8 |
/// patch; 0 in the fallback build). The version handshake itself is
/// phonon's: init fails when the linked library does not implement the
/// pinned STEAMAUDIO_VERSION (tools/fetch_audio.py's pin).
/// Example:
///     let v = audio::version();   // 4.8.1 -> 0x00040801; 0 = fallback
fn version() -> u64 {
    return eng_audio_version();
}

/// Which backend compiled in: BACKEND_FALLBACK or BACKEND_PHONON.
/// Example:
///     if audio::backend() == audio::BACKEND_PHONON { /* spatialized */ }
fn backend() -> u64 {
    return eng_audio_backend();
}

/// The status of the most recent failed call on THIS thread (the shim's
/// status is thread-local — the audio worker and the main thread never
/// share one).
/// Example:
///     var ctx = audio::init(0, 0);
///     audio::scene_create(0);                    // invalid handle
///     if audio::last_status() == audio::Status.InvalidHandle {
///         print("refused");
///     }
///     audio::shutdown(ctx);
fn last_status() -> Status {
    return status_of(eng_audio_last_error());
}

/// Create the backend context (the phonon version handshake happens
/// here). sampling_rate Hz and frame_size samples per processing block;
/// 0 = the defaults (48000 / 1024 — R-AUDIO-16's budget rate). Returns
/// a context handle, 0 on failure (last_status() says why).
/// Example:
///     var ctx = audio::init(0, 0);      // 48 kHz / 1024 defaults
///     audio::shutdown(ctx);
fn init(sampling_rate: i32, frame_size: i32) -> u64 {
    return eng_audio_init(sampling_rate, frame_size);
}

/// Tear down the context and every object still alive in it. Safe with
/// 0 / after a failed init.
/// Example:
///     var ctx = audio::init(0, 0);
///     audio::shutdown(ctx);
fn shutdown(ctx: u64) {
    eng_audio_shutdown(ctx);
}

// --- Scene + geometry (R-AUDIO-5) ---------------------------------------------------

/// Create an empty static scene (phonon's built-in ray tracer).
/// Example:
///     var ctx = audio::init(0, 0);
///     var scene = audio::scene_create(ctx);
///     audio::scene_destroy(scene);
///     audio::shutdown(ctx);
fn scene_create(ctx: u64) -> u64 {
    return eng_audio_scene_create(ctx);
}

/// Add one triangle mesh. Slices (the { data, len } marshaling —
/// eng_types.h); the counts come from the lengths, so they can never
/// disagree with the pointers:
///   verts       num_verts * 3 floats  (x, y, z; len % 3 == 0)
///   tris        num_tris  * 3 int32   (vertex indices, CCW winding —
///                                      phonon's convention)
///   materials   num_mats  * 7 floats  (material_data()'s layout)
///   mat_indices num_tris  * 1 int32   (material index per triangle)
/// Returns a mesh handle, 0 on failure. phonon does not document
/// copying the arrays: they must stay valid until the mesh is destroyed
/// (fixed arrays and module-owned storage satisfy this; M9-T4's scene
/// sync keeps the copies).
/// Example:
///     var ctx = audio::init(0, 0);
///     var scene = audio::scene_create(ctx);
///     var verts: f32[12] = [-1, 0, -1,  1, 0, -1,  1, 0, 1,  -1, 0, 1];
///     var tris: i32[6] = [0, 1, 2,  0, 2, 3];
///     var mats: f32[7] = audio::material_data(audio::Material { .. });
///     var ids: i32[6] = [0, 0, 0, 0, 0, 0];
///     var mesh = audio::mesh_add(scene, verts, tris, mats, ids);
///     audio::scene_destroy(scene);
///     audio::shutdown(ctx);
fn mesh_add(scene: u64, verts: const f32[:], tris: const i32[:],
            materials: const f32[:], mat_indices: const i32[:]) -> u64 {
    return eng_audio_mesh_add(scene, verts, tris, materials, mat_indices);
}

/// Commit pending mesh changes (required after mesh_add before
/// simulating).
/// Example:
///     var ctx = audio::init(0, 0);
///     var scene = audio::scene_create(ctx);
///     // after mesh_add(...):
///     audio::scene_commit(scene);
fn scene_commit(scene: u64) {
    eng_audio_scene_commit(scene);
}

/// Destroy a scene (and the meshes created in it).
/// Example:
///     var ctx = audio::init(0, 0);
///     var scene = audio::scene_create(ctx);
///     audio::scene_destroy(scene);
fn scene_destroy(scene: u64) {
    eng_audio_scene_destroy(scene);
}

// --- Simulation (R-AUDIO-5/6/15) ------------------------------------------------------

/// Create a simulator over a scene. num_threads: ray-tracing threads
/// (0 = 1; the spike uses 1 — propagation readouts must be
/// deterministic for a fixed binary + scene + query order, R-AUDIO-15).
/// Example:
///     var ctx = audio::init(0, 0);
///     var scene = audio::scene_create(ctx);
///     var sim = audio::sim_create(ctx, scene, 1);
fn sim_create(ctx: u64, scene: u64, num_threads: i32) -> u64 {
    return eng_audio_sim_create(ctx, scene, num_threads);
}

/// Create a source in a simulator (direct + reflections flags).
/// Example:
///     var ctx = audio::init(0, 0);
///     var scene = audio::scene_create(ctx);
///     var sim = audio::sim_create(ctx, scene, 1);
///     var src = audio::source_create(sim);
fn source_create(sim: u64) -> u64 {
    return eng_audio_source_create(sim);
}

/// Destroy a source.
/// Example:
///     var ctx = audio::init(0, 0);
///     var scene = audio::scene_create(ctx);
///     var sim = audio::sim_create(ctx, scene, 1);
///     var src = audio::source_create(sim);
///     audio::source_destroy(sim, src);
fn source_destroy(sim: u64, src: u64) {
    eng_audio_source_destroy(sim, src);
}

/// Set the listener's basis + position (the Listener descriptor — the
/// camera axes at yaw 0 are the defaults).
/// Example:
///     var ctx = audio::init(0, 0);
///     var scene = audio::scene_create(ctx);
///     var sim = audio::sim_create(ctx, scene, 1);
///     audio::set_listener(sim, audio::Listener {
///         pos: vec3<f32> { 0.0, 1.5, 0.0 }, ..
///     });
fn set_listener(sim: u64, l: Listener) {
    var r: f32[3] = [l.right.x, l.right.y, l.right.z];
    var u: f32[3] = [l.up.x, l.up.y, l.up.z];
    var a: f32[3] = [l.ahead.x, l.ahead.y, l.ahead.z];
    var p: f32[3] = [l.pos.x, l.pos.y, l.pos.z];
    eng_audio_sim_set_listener(sim, r, u, a, p);
}

/// Set a source's position (point source — orientation cones and gain
/// land with M9-T3's source component).
/// Example:
///     var ctx = audio::init(0, 0);
///     var scene = audio::scene_create(ctx);
///     var sim = audio::sim_create(ctx, scene, 1);
///     var src = audio::source_create(sim);
///     audio::source_set(sim, src, vec3<f32> { 2.0, 1.5, 0.0 });
fn source_set(sim: u64, src: u64, pos: vec3<f32>) {
    var p: f32[3] = [pos.x, pos.y, pos.z];
    eng_audio_source_set(sim, src, p);
}

/// Commit pending listener/source changes (required before running).
/// Example:
///     var ctx = audio::init(0, 0);
///     var scene = audio::scene_create(ctx);
///     var sim = audio::sim_create(ctx, scene, 1);
///     audio::sim_commit(sim);
fn sim_commit(sim: u64) {
    eng_audio_sim_commit(sim);
}

/// Run the direct simulation (distance attenuation, air absorption,
/// directivity, occlusion) for all sources. Synchronous — the audio
/// worker owns this call (ADR-15); phonon's own docs warn it must not
/// run on the audio processing thread when occlusion is enabled.
/// Example:
///     var ctx = audio::init(0, 0);
///     var scene = audio::scene_create(ctx);
///     var sim = audio::sim_create(ctx, scene, 1);
///     audio::sim_run_direct(sim);
fn sim_run_direct(sim: u64) {
    eng_audio_sim_run_direct(sim);
}

/// Run the reflections simulation (generates the reverb IR). Same
/// ownership rules as sim_run_direct.
/// Example:
///     var ctx = audio::init(0, 0);
///     var scene = audio::scene_create(ctx);
///     var sim = audio::sim_create(ctx, scene, 1);
///     audio::sim_run_reflections(sim);
fn sim_run_reflections(sim: u64) {
    eng_audio_sim_run_reflections(sim);
}

/// One source's direct-simulation readout (zeros + NoBackend on a
/// failed/absent backend — last_status() says why).
/// Example:
///     var ctx = audio::init(0, 0);
///     var scene = audio::scene_create(ctx);
///     var sim = audio::sim_create(ctx, scene, 1);
///     var src = audio::source_create(sim);
///     var d = audio::direct_outputs(sim, src);
///     if d.occlusion == 0.0 { /* fully occluded */ }
fn direct_outputs(sim: u64, src: u64) -> DirectOutputs {
    var raw = EngAudioDirectRaw { .. };
    eng_audio_source_get_direct(sim, src, raw);
    var o = DirectOutputs { .. };
    o.occlusion = raw.occlusion;
    o.distance_attenuation = raw.distance_attenuation;
    o.air_absorption = vec3<f32> { raw.air_absorption[0],
                                   raw.air_absorption[1],
                                   raw.air_absorption[2] };
    o.directivity = raw.directivity;
    return o;
}

/// One source's reflections readout (the IR's shape; the handle itself
/// stays inside the shim — reverb_render consumes it).
/// Example:
///     var ctx = audio::init(0, 0);
///     var scene = audio::scene_create(ctx);
///     var sim = audio::sim_create(ctx, scene, 1);
///     var src = audio::source_create(sim);
///     var r = audio::reflections_outputs(sim, src);
///     if r.valid { /* r.num_channels == 4 for order 1 */ }
fn reflections_outputs(sim: u64, src: u64) -> ReflectionOutputs {
    var raw = EngAudioReflectionRaw { .. };
    eng_audio_source_get_reflections(sim, src, raw);
    var o = ReflectionOutputs { .. };
    o.valid = raw.valid != 0;
    o.num_channels = raw.num_channels;
    o.ir_size = raw.ir_size;
    return o;
}

// --- Effects: direct / stereo / HRTF (R-AUDIO-4/6) ------------------------------------

// Which of the direct path's gains to apply (ENG_AUDIO_DIRECT_APPLY_*
// in eng_audio.h — the bitmask render_direct takes).
const DIRECT_APPLY_DISTANCEATTENUATION: u32 = 1;
const DIRECT_APPLY_AIRABSORPTION:       u32 = 2;
const DIRECT_APPLY_DIRECTIVITY:         u32 = 4;
const DIRECT_APPLY_OCCLUSION:           u32 = 8;
const DIRECT_APPLY_ALL: u32 = DIRECT_APPLY_DISTANCEATTENUATION |
                              DIRECT_APPLY_AIRABSORPTION |
                              DIRECT_APPLY_DIRECTIVITY |
                              DIRECT_APPLY_OCCLUSION;

/// Create the effect bundle: direct (1-channel) + panning (stereo) +
/// binaural (HRTF, phonon's built-in dataset). sampling_rate/frame_size
/// must match the context's. The HRTF load is the expensive part (and
/// is NOT thread-safe — ADR-15): it happens here, once, on the audio
/// worker.
/// Example:
///     var ctx = audio::init(0, 0);
///     var fx = audio::effects_create(ctx, 48000, 1024);
///     audio::effects_destroy(fx);
///     audio::shutdown(ctx);
fn effects_create(ctx: u64, sampling_rate: i32, frame_size: i32) -> u64 {
    return eng_audio_effects_create(ctx, sampling_rate, frame_size);
}

/// Destroy an effect bundle.
/// Example:
///     var ctx = audio::init(0, 0);
///     var fx = audio::effects_create(ctx, 48000, 1024);
///     audio::effects_destroy(fx);
fn effects_destroy(fx: u64) {
    eng_audio_effects_destroy(fx);
}

/// The direct-effect path (R-AUDIO-6): scale the input by the gains —
/// distance_attenuation / directivity / occlusion are linear gains in
/// [0, 1], air_absorption is the per-band triple, flags selects which
/// apply (DIRECT_APPLY_*). input: num_samples mono floats; output:
/// num_samples floats (the caller's buffer — resize first, the shim
/// never allocates).
/// Example:
///     var ctx = audio::init(0, 0);
///     var fx = audio::effects_create(ctx, 48000, 1024);
///     var input: f32[1024] = [0.0; 1024];
///     var output: f32[1024] = [0.0; 1024];
///     var st = audio::render_direct(fx, 1.0, vec3<f32> { 1, 1, 1 },
///                                   1.0, 1.0, audio::DIRECT_APPLY_ALL,
///                                   input, output);
///     audio::effects_destroy(fx);
///     audio::shutdown(ctx);
fn render_direct(fx: u64, distance_attenuation: f32,
                 air_absorption: vec3<f32>, directivity: f32,
                 occlusion: f32, flags: u32,
                 input: const f32[:], output: f32[:]) -> Status {
    var air: f32[3] = [air_absorption.x, air_absorption.y,
                       air_absorption.z];
    return status_of(eng_audio_render_direct(fx, distance_attenuation,
                                             air, directivity, occlusion,
                                             flags, input, output));
}

/// The stereo panning path (R-AUDIO-4): direction is the unit vector
/// from the LISTENER towards the source in the listener's space (the
/// module converts source - listener positions into it); spatial_blend
/// is ignored (panning has no blend). input: num_samples mono floats;
/// output: 2 * num_samples deinterleaved planar floats (L plane then
/// R plane — resize first).
/// Example:
///     var ctx = audio::init(0, 0);
///     var fx = audio::effects_create(ctx, 48000, 1024);
///     var input: f32[1024] = [0.0; 1024];
///     var output: f32[2048] = [0.0; 2048];
///     var st = audio::render_stereo(fx, vec3<f32> { 1.0, 0.0, 0.0 },
///                                   1.0, input, output);
///     audio::effects_destroy(fx);
///     audio::shutdown(ctx);
fn render_stereo(fx: u64, direction: vec3<f32>, spatial_blend: f32,
                 input: const f32[:], output: f32[:]) -> Status {
    var d: f32[3] = [direction.x, direction.y, direction.z];
    return status_of(eng_audio_render_stereo(fx, d, spatial_blend,
                                             input, output));
}

/// The binaural HRTF path (R-AUDIO-4): as render_stereo, plus
/// spatial_blend (0 = dry input, 1 = fully spatialized) through
/// phonon's built-in HRTF dataset. output: 2 * num_samples planar
/// floats (L then R).
/// Example:
///     var ctx = audio::init(0, 0);
///     var fx = audio::effects_create(ctx, 48000, 1024);
///     var input: f32[1024] = [0.0; 1024];
///     var output: f32[2048] = [0.0; 2048];
///     var st = audio::render_binaural(fx, vec3<f32> { -1.0, 0.0, 0.0 },
///                                     1.0, input, output);
///     audio::effects_destroy(fx);
///     audio::shutdown(ctx);
fn render_binaural(fx: u64, direction: vec3<f32>, spatial_blend: f32,
                   input: const f32[:], output: f32[:]) -> Status {
    var d: f32[3] = [direction.x, direction.y, direction.z];
    return status_of(eng_audio_render_binaural(fx, d, spatial_blend,
                                               input, output));
}

// --- Reflections -> reverb rendering (R-AUDIO-6/8) -------------------------------------

/// Create the reverb renderer: a convolution reflection effect + an
/// Ambisonics decode effect (order-N IR -> (N+1)^2 channels -> stereo,
/// binaural through the same HRTF convention as render_binaural).
/// duration/order MUST match the simulator's (the spike's constants:
/// 2.0 s / order 1 — ADR-15).
/// Example:
///     var ctx = audio::init(0, 0);
///     var rev = audio::reverb_create(ctx, 48000, 1024, 2.0, 1);
///     audio::reverb_destroy(rev);
///     audio::shutdown(ctx);
fn reverb_create(ctx: u64, sampling_rate: i32, frame_size: i32,
                 duration: f32, order: i32) -> u64 {
    return eng_audio_reverb_create(ctx, sampling_rate, frame_size,
                                   duration, order);
}

/// Destroy a reverb renderer.
/// Example:
///     var ctx = audio::init(0, 0);
///     var rev = audio::reverb_create(ctx, 48000, 1024, 2.0, 1);
///     audio::reverb_destroy(rev);
fn reverb_destroy(rev: u64) {
    eng_audio_reverb_destroy(rev);
}

/// Render one source's reflections output (the simulation IR) against
/// a mono input: input is num_samples mono floats; output is
/// (order+1)^2 Ambisonics planes of num_samples floats (planar — feed
/// it to reverb_decode).
/// Example:
///     var ctx = audio::init(0, 0);
///     var scene = audio::scene_create(ctx);
///     var sim = audio::sim_create(ctx, scene, 1);
///     var src = audio::source_create(sim);
///     var rev = audio::reverb_create(ctx, 48000, 1024, 2.0, 1);
///     var input: f32[1024] = [0.0; 1024];
///     var amb: f32[4096] = [0.0; 4096];
///     var st = audio::reverb_render(rev, sim, src, input, amb);
fn reverb_render(rev: u64, sim: u64, src: u64,
                 input: const f32[:], output: f32[:]) -> Status {
    return status_of(eng_audio_reverb_render(rev, sim, src,
                                             input, output));
}

/// Decode Ambisonics -> stereo (binaural decode through the HRTF):
/// input_amb is num_amb planes of num_samples floats (the reverb
/// handle's (order+1)^2); output is 2 * num_samples planar floats.
/// Example:
///     var ctx = audio::init(0, 0);
///     var rev = audio::reverb_create(ctx, 48000, 1024, 2.0, 1);
///     var amb: f32[4096] = [0.0; 4096];
///     var out: f32[2048] = [0.0; 2048];
///     var st = audio::reverb_decode(rev, amb, out);
fn reverb_decode(rev: u64, input_amb: const f32[:],
                 output: f32[:]) -> Status {
    return status_of(eng_audio_reverb_decode(rev, input_amb, output));
}

// --- Versioned baked data (R-AUDIO-7) ---------------------------------------------------

/// Create a probe batch (the bake unit): add spheres, commit, then
/// save/load through the versioned container.
/// Example:
///     var ctx = audio::init(0, 0);
///     var batch = audio::probe_batch_create(ctx);
///     audio::probe_destroy(batch);
///     audio::shutdown(ctx);
fn probe_batch_create(ctx: u64) -> u64 {
    return eng_audio_probe_batch_create(ctx);
}

/// Add one probe sphere (center + radius) to a batch.
/// Example:
///     var ctx = audio::init(0, 0);
///     var batch = audio::probe_batch_create(ctx);
///     audio::probe_add(batch, vec3<f32> { 0.0, 1.5, 0.0 }, 0.5);
fn probe_add(batch: u64, center: vec3<f32>, radius: f32) {
    var c: f32[3] = [center.x, center.y, center.z];
    eng_audio_probe_batch_add_probe(batch, c, radius);
}

/// Commit a batch's probes (required before saving).
/// Example:
///     var ctx = audio::init(0, 0);
///     var batch = audio::probe_batch_create(ctx);
///     audio::probe_commit(batch);
fn probe_commit(batch: u64) {
    eng_audio_probe_batch_commit(batch);
}

/// The batch's probe count.
/// Example:
///     var ctx = audio::init(0, 0);
///     var batch = audio::probe_batch_create(ctx);
///     if audio::probe_count(batch) == 0 { /* none added yet */ }
fn probe_count(batch: u64) -> u64 {
    return eng_audio_probe_batch_num_probes(batch);
}

/// Destroy a probe batch.
/// Example:
///     var ctx = audio::init(0, 0);
///     var batch = audio::probe_batch_create(ctx);
///     audio::probe_destroy(batch);
fn probe_destroy(batch: u64) {
    eng_audio_probe_batch_destroy(batch);
}

/// Serialize a batch into the engine's versioned container (a 24-byte
/// header — magic/format/phonon version/payload size — in front of
/// phonon's serialized payload). out must hold at least 24 + payload
/// bytes; returns the bytes written, 0 on failure (BufferTooSmall /
/// handle errors).
/// Example:
///     var ctx = audio::init(0, 0);
///     var batch = audio::probe_batch_create(ctx);
///     var blob: u8[4096] = [0; 4096];
///     var n = audio::bake_save(batch, blob);
fn bake_save(batch: u64, out: u8[:]) -> u64 {
    return eng_audio_bake_save(batch, out);
}

/// Load a version-matched bake: magic + container format + phonon
/// version must ALL match, or the blob is rejected (VersionMismatch —
/// never misread; R-AUDIO-7's "versioned, relocatable data"). Returns
/// a probe batch handle, 0 on failure.
/// Example:
///     var ctx = audio::init(0, 0);
///     var batch = audio::probe_batch_create(ctx);
///     audio::probe_add(batch, vec3<f32> { 0.0, 1.5, 0.0 }, 0.5);
///     audio::probe_commit(batch);
///     var blob: u8[4096] = [0; 4096];
///     audio::bake_save(batch, blob);
///     var batch2 = audio::bake_load(ctx, blob);
fn bake_load(ctx: u64, data: const u8[:]) -> u64 {
    return eng_audio_bake_load(ctx, data);
}

/// Attach a loaded batch's baked layers to a simulator (the runtime may
/// combine baked results with dynamic occlusion — R-AUDIO-7; the layer
/// wiring itself is M9-T5's, the handle path is proven by the spike).
/// Example:
///     var ctx = audio::init(0, 0);
///     var scene = audio::scene_create(ctx);
///     var sim = audio::sim_create(ctx, scene, 1);
///     var batch = audio::probe_batch_create(ctx);
///     var blob: u8[4096] = [0; 4096];
///     audio::bake_save(batch, blob);
///     var batch2 = audio::bake_load(ctx, blob);
///     audio::sim_add_baked(sim, batch2);
fn sim_add_baked(sim: u64, batch: u64) {
    eng_audio_sim_add_baked(sim, batch);
}

// === Raw shim layer (private) ==================================================

// Mirrors C's EngAudioDirectOutputs field-for-field, padding-free
// (6 floats, 24 bytes — all f32).
struct EngAudioDirectRaw {
    occlusion:            f32     = 0.0,
    distance_attenuation: f32     = 0.0,
    air_absorption:       f32[3] = [0.0; 3],
    directivity:          f32     = 0.0,
}

// Mirrors C's EngAudioReflectionOutputs (3 ints, 12 bytes).
struct EngAudioReflectionRaw {
    valid:        i32 = 0,
    num_channels: i32 = 0,
    ir_size:      i32 = 0,
}

// private: ENG_AUDIO_STATUS_* codes (eng_audio.h's anonymous enum —
// Goose sees the C ABI, not the enum names) -> Status.
fn status_of(code: u64) -> Status {
    if code == 1 { return Status.NoBackend; }
    if code == 2 { return Status.InitFailed; }
    if code == 3 { return Status.InvalidArg; }
    if code == 4 { return Status.InvalidHandle; }
    if code == 5 { return Status.VersionMismatch; }
    if code == 6 { return Status.BufferTooSmall; }
    return Status.Ok;
}

extern fn eng_audio_version() -> u64 = "eng_audio_version";
extern fn eng_audio_backend() -> u64 = "eng_audio_backend";
extern fn eng_audio_last_error() -> u64 = "eng_audio_last_error";
extern fn eng_audio_init(sampling_rate: i32, frame_size: i32) -> u64
    = "eng_audio_init";
extern fn eng_audio_shutdown(ctx: u64) = "eng_audio_shutdown";
extern fn eng_audio_scene_create(ctx: u64) -> u64 = "eng_audio_scene_create";
extern fn eng_audio_mesh_add(scene: u64, verts: const f32[:],
                             tris: const i32[:], materials: const f32[:],
                             mat_indices: const i32[:]) -> u64
    = "eng_audio_mesh_add";
extern fn eng_audio_scene_commit(scene: u64) = "eng_audio_scene_commit";
extern fn eng_audio_scene_destroy(scene: u64) = "eng_audio_scene_destroy";
extern fn eng_audio_sim_create(ctx: u64, scene: u64, num_threads: i32) -> u64
    = "eng_audio_sim_create";
extern fn eng_audio_source_create(sim: u64) -> u64 = "eng_audio_source_create";
extern fn eng_audio_source_destroy(sim: u64, src: u64)
    = "eng_audio_source_destroy";
extern fn eng_audio_sim_set_listener(sim: u64, right: const f32[:],
                                     up: const f32[:], ahead: const f32[:],
                                     pos: const f32[:])
    = "eng_audio_sim_set_listener";
extern fn eng_audio_source_set(sim: u64, src: u64, pos: const f32[:])
    = "eng_audio_source_set";
extern fn eng_audio_sim_commit(sim: u64) = "eng_audio_sim_commit";
extern fn eng_audio_sim_run_direct(sim: u64) = "eng_audio_sim_run_direct";
extern fn eng_audio_sim_run_reflections(sim: u64)
    = "eng_audio_sim_run_reflections";
extern fn eng_audio_source_get_direct(sim: u64, src: u64,
                                      out: EngAudioDirectRaw&)
    = "eng_audio_source_get_direct";
extern fn eng_audio_source_get_reflections(sim: u64, src: u64,
                                           out: EngAudioReflectionRaw&)
    = "eng_audio_source_get_reflections";
extern fn eng_audio_effects_create(ctx: u64, sampling_rate: i32,
                                   frame_size: i32) -> u64
    = "eng_audio_effects_create";
extern fn eng_audio_effects_destroy(fx: u64) = "eng_audio_effects_destroy";
extern fn eng_audio_render_direct(fx: u64, distance_attenuation: f32,
                                  air_absorption: const f32[:],
                                  directivity: f32, occlusion: f32,
                                  flags: u32, input: const f32[:],
                                  output: f32[:]) -> u64
    = "eng_audio_render_direct";
extern fn eng_audio_render_stereo(fx: u64, direction: const f32[:],
                                  spatial_blend: f32, input: const f32[:],
                                  output: f32[:]) -> u64
    = "eng_audio_render_stereo";
extern fn eng_audio_render_binaural(fx: u64, direction: const f32[:],
                                    spatial_blend: f32, input: const f32[:],
                                    output: f32[:]) -> u64
    = "eng_audio_render_binaural";
extern fn eng_audio_reverb_create(ctx: u64, sampling_rate: i32,
                                  frame_size: i32, duration: f32,
                                  order: i32) -> u64
    = "eng_audio_reverb_create";
extern fn eng_audio_reverb_destroy(rev: u64) = "eng_audio_reverb_destroy";
extern fn eng_audio_reverb_render(rev: u64, sim: u64, src: u64,
                                  input: const f32[:], output: f32[:])
    -> u64
    = "eng_audio_reverb_render";
extern fn eng_audio_reverb_decode(rev: u64, input_amb: const f32[:],
                                  output: f32[:]) -> u64
    = "eng_audio_reverb_decode";
extern fn eng_audio_probe_batch_create(ctx: u64) -> u64
    = "eng_audio_probe_batch_create";
extern fn eng_audio_probe_batch_add_probe(batch: u64, center: const f32[:],
                                          radius: f32)
    = "eng_audio_probe_batch_add_probe";
extern fn eng_audio_probe_batch_commit(batch: u64)
    = "eng_audio_probe_batch_commit";
extern fn eng_audio_probe_batch_num_probes(batch: u64) -> u64
    = "eng_audio_probe_batch_num_probes";
extern fn eng_audio_probe_batch_destroy(batch: u64)
    = "eng_audio_probe_batch_destroy";
extern fn eng_audio_bake_save(batch: u64, out: u8[:]) -> u64
    = "eng_audio_bake_save";
extern fn eng_audio_bake_load(ctx: u64, data: const u8[:]) -> u64
    = "eng_audio_bake_load";
extern fn eng_audio_sim_add_baked(sim: u64, batch: u64)
    = "eng_audio_sim_add_baked";