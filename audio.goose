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
//
// What M9-T3 adds (the spatial core surface, R-AUDIO-2/3/4, ADR-15):
//   * the source registry — source_bind/for/release over scene entities
//     (the registry owns the entity/generation validation the native
//     handles don't carry; a dead entity's source is swept, so cached
//     handles die with their entity);
//   * the AudioSourceState descriptor + source_set/source_get (the
//     private mirror pads the 68-byte native struct's u8 tail — Goose
//     structs are PACKED, DESIGN §6.2);
//   * the listener surface — listener_create/destroy, the active-listener
//     selection, listener_set/get_transform, and listener_bind_camera
//     (the camera's yaw/pitch axes become the listener basis, the
//     listener's velocity is preserved);
//   * the output-mode enum — Binaural (phonon HRTF with the engine-pan
//     fallback) or Stereo (always the engine pan).
namespace audio;

import vec;     // vec3 (descriptors, coordinate helpers)
import scene;   // entity_valid — the registry's generation validation (R-AUDIO-2);
                // save() — the scene image the bake's scene hash covers (R-AUDIO-7)
import camera;  // Camera + forward/right — listener_bind_camera's basis (R-AUDIO-3)
import binary;  // little-endian writes — the bake settings hash's field encoding (R-AUDIO-7)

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
    scattering:   f32       = 0.5,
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
    occlusion:            f32       = 0.0,
    distance_attenuation: f32       = 0.0,
    air_absorption:       vec3<f32> = vec3<f32> { 0.0, 0.0, 0.0 },
    directivity:          f32       = 0.0,
}

/// One source's reflections readout: valid when the simulation produced
/// an IR; num_channels = (order+1)^2 (order 1 -> 4); ir_size =
/// duration * sampling_rate samples.
struct ReflectionOutputs {
    valid:        bool = false,
    num_channels: i32  = 0,
    ir_size:      i32  = 0,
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
///
/// The lifecycle IS the runtime reinit path (M9-T4 c5): shutdown + init
/// recreates the backend with NO state surviving (every scene/mesh/sim/
/// source died with the old context) — a sample-rate change is a reinit.
/// It is SEQUENTIAL: phonon keeps process-global state that leaks if a
/// second context is created while one is alive, so the engine runs ONE
/// context at a time (shutdown the old one before init'ing the new).
/// Backend WARNING/ERROR messages reach stderr (the shim's log sink —
/// R-AUDIO-13's "explicit error", the human half; the status channel
/// last_status() is the programmatic half).
/// Example:
///     var ctx = audio::init(0, 0);      // 48 kHz / 1024 defaults
///     audio::shutdown(ctx);
fn init(sampling_rate: i32, frame_size: i32) -> u64 {
    return eng_audio_init(sampling_rate, frame_size);
}

/// Tear down the context and every object still alive in it. Safe with
/// 0 / after a failed init. The reinit path's first half (M9-T4 c5):
/// after this, init() recreates the backend clean (see init's note —
/// sequential, one context at a time).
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
/// Returns a mesh handle, 0 on failure. The shim copies the arrays
/// into slot-owned storage (M9-T4): the caller may free its arrays as
/// soon as mesh_add returns; the copies live until the mesh is
/// released (mesh_release, scene_destroy, or shutdown).
/// Example:
///     var ctx = audio::init(0, 0);
///     var scene = audio::scene_create(ctx);
///     var verts: f32[12] = [-1, 0, -1,  1, 0, -1,  1, 0, 1,  -1, 0, 1];
///     var tris: i32[6] = [0, 1, 2,  0, 2, 3];
///     var mats: f32[7] = audio::material_data(audio::Material { .. });
///     var ids: i32[2] = [0, 0];   // ONE material index per triangle
///     var mesh = audio::mesh_add(scene, verts, tris, mats, ids);
///     audio::mesh_release(mesh);
///     audio::scene_destroy(scene);
///     audio::shutdown(ctx);
fn mesh_add(scene: u64, verts: const f32[:], tris: const i32[:],
            materials: const f32[:], mat_indices: const i32[:]) -> u64 {
    return eng_audio_mesh_add(scene, verts, tris, materials, mat_indices);
}

/// Release one mesh: it stops affecting propagation, and the shim's
/// copy of its arrays is freed (M9-T4 c4). The handle is dead
/// afterwards — a second release is a silent no-op (the destroy-
/// family convention). Phonon's static meshes are immutable, so
/// MOVING geometry is release + mesh_add at the new position +
/// scene_commit: only the released mesh's data is invalidated — the
/// scene's other meshes keep their handles, their copies, and their
/// propagation contribution (test 229 pins the bit-identical
/// readouts of an untouched mesh across another mesh's move).
/// Meshes die with their scene too (scene_destroy sweeps them);
/// releasing a swept handle is a silent no-op. Commit after
/// releasing, like after mesh_add.
/// Example:
///     var ctx = audio::init(0, 0);
///     var scene = audio::scene_create(ctx);
///     var verts: f32[12] = [-1, 0, -1,  1, 0, -1,  1, 0, 1,  -1, 0, 1];
///     var tris: i32[6] = [0, 1, 2,  0, 2, 3];
///     var mats: f32[7] = audio::material_data(audio::Material { .. });
///     var ids: i32[2] = [0, 0];   // ONE material index per triangle
///     var mesh = audio::mesh_add(scene, verts, tris, mats, ids);
///     // ... the door slides: replace the mesh ...
///     audio::mesh_release(mesh);
///     mesh = audio::mesh_add(scene, verts, tris, mats, ids);
///     audio::scene_commit(scene);
///     audio::scene_destroy(scene);
///     audio::shutdown(ctx);
fn mesh_release(mesh: u64) {
    eng_audio_mesh_release(mesh);
}

/// Floats per interleaved vertex of the engine's GPU mesh layout
/// ({pos:3, nrm:3, tan:4, uv:2} — mirrors assets.goose's
/// MESH_VERTEX_FLOATS; audio does not import assets, so the layout is
/// mirrored here).
const MESH_INTERLEAVE_FLOATS: i64 = 12;

/// Deinterleave the engine's GPU mesh vertex layout into the position
/// triples mesh_add wants: {pos:3, nrm:3, tan:4, uv:2} interleaved ->
/// positions only (3 floats per vertex, the first slot of each).
/// Returns empty on a shape mismatch (len zero or not a multiple of
/// MESH_INTERLEAVE_FLOATS).
/// Example:
///     // the glTF path hands you interleaved verts directly:
///     //   var verts = assets::gltf_prim_verts(doc, 0, 0);
///     var verts: f32[24] = [
///         1.0, 0.0, 0.0,  0.0, 1.0, 0.0,  0.0, 0.0, 0.0,  0.0, 0.0, 0.0,
///         0.0, 0.0, 1.0,  0.0, 0.0, 0.0,  0.0, 0.0, 0.0,  1.0, 1.0, 0.0,
///     ];
///     var pos = audio::mesh_verts_of(verts);   // 6 floats: two positions
fn mesh_verts_of(verts: const f32[:]) -> f32[>..] {
    var out: f32[>..] = [];
    if verts.len <= 0 || verts.len % MESH_INTERLEAVE_FLOATS != 0 {
        return out;
    }
    let n = verts.len / MESH_INTERLEAVE_FLOATS;
    var v: i64 = 0;
    while v < n {
        let o = v * MESH_INTERLEAVE_FLOATS;
        out.push(verts[o]);
        out.push(verts[o + 1]);
        out.push(verts[o + 2]);
        v += 1;
    }
    return out;
}

/// Convert GPU mesh indices (u32, the engine's index layout) to the
/// i32 mesh_add wants. Returns empty when any index exceeds the i32
/// range (a vertex count that large is a broken asset, not a mesh) or
/// the input is empty.
/// Example:
///     //   var idx = assets::gltf_prim_indices(doc, 0, 0);
///     var idx: u32[6] = [0, 1, 2, 0, 2, 3];
///     var tris = audio::mesh_tris_of(idx);   // same length, i32
fn mesh_tris_of(idx: const u32[:]) -> i32[>..] {
    var out: i32[>..] = [];
    if idx.len <= 0 {
        return out;
    }
    var i: i64 = 0;
    while i < idx.len {
        let v = idx[i] as i64;
        if v > 2147483647 {
            var empty: i32[>..] = [];
            return empty;
        }
        out.push(idx[i] as i32);
        i += 1;
    }
    return out;
}

/// Single-material convenience over mesh_add — the glTF primitive
/// path: deinterleave `verts` (mesh_verts_of), convert `idx`
/// (mesh_tris_of), and give `mat` (ONE 7-float material block,
/// material_data()'s layout) as the mesh's only material with every
/// triangle's material index 0. Multi-material meshes: assemble the
/// arrays yourself and call mesh_add. Returns 0 on any shape mismatch
/// (or the backend's refusal).
/// Example:
///     var ctx = audio::init(0, 0);
///     var scene = audio::scene_create(ctx);
///     var verts: f32[48] = [
///         -3.0, 0.0, -2.5,  0.0, 0.0, 1.0,  1.0, 0.0, 0.0,  0.0, 0.0, 0.0,
///          3.0, 0.0, -2.5,  0.0, 0.0, 1.0,  1.0, 0.0, 0.0,  1.0, 0.0, 0.0,
///          3.0, 3.0, -2.5,  0.0, 0.0, 1.0,  1.0, 0.0, 0.0,  1.0, 1.0, 0.0,
///         -3.0, 3.0, -2.5,  0.0, 0.0, 1.0,  1.0, 0.0, 0.0,  0.0, 1.0, 0.0,
///     ];
///     var idx: u32[6] = [0, 1, 2, 0, 2, 3];
///     var mats: f32[7] = audio::material_data(audio::Material { .. });
///     var mesh = audio::mesh_add_prim(scene, verts, idx, mats);
///     audio::scene_destroy(scene);
///     audio::shutdown(ctx);
fn mesh_add_prim(scene: u64, verts: const f32[:], idx: const u32[:],
                 mat: const f32[:]) -> u64 {
    if mat.len != 7 {
        return 0;
    }
    let pos = mesh_verts_of(verts);
    if pos.len <= 0 {
        return 0;
    }
    let tris = mesh_tris_of(idx);
    if tris.len <= 0 || tris.len % 3 != 0 {
        return 0;
    }
    var ids: i32[>..] = [];
    var i:   i64      = 0;
    let ntri = tris.len / 3;  // one material index PER TRIANGLE
    while i < ntri {
        ids.push(0);
        i += 1;
    }
    return mesh_add(scene, pos, tris, mat, ids);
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

/// Create a simulator over a scene with the DEFAULT simulation params
/// (SimParams { .. }'s values — the ADR-15 spike constants). num_threads:
/// ray-tracing threads (0 = 1; the spike uses 1 — propagation readouts
/// must be deterministic for a fixed binary + scene + query order,
/// R-AUDIO-15). For explicit budgets use sim_create_ex.
/// Example:
///     var ctx = audio::init(0, 0);
///     var scene = audio::scene_create(ctx);
///     var sim = audio::sim_create(ctx, scene, 1);
fn sim_create(ctx: u64, scene: u64, num_threads: i32) -> u64 {
    return eng_audio_sim_create(ctx, scene, num_threads);
}

/// The simulator's quality/path budgets (M9-T4 c2): the ADR-15 spike
/// constants became parameters. The defaults are the pre-M9-T4
/// hardcoded values (2 s window, order 1, 32 sources, 100 rays, 8
/// diffuse samples, 16 occlusion samples, 32-ray batches, 8 bounces,
/// 1 m irradiance distance) — sim_create is exactly
/// sim_create_ex(.., SimParams { .. }). The shim REFUSES out-of-range
/// values (max_duration <= 0, max_order outside 0..4, the counts <= 0,
/// the distances < 0 — no silent clamping) and keeps them for the
/// sim's lifetime: every commit re-applies them as the ray budget.
/// Example:
///     var sim = audio::sim_create_ex(ctx, scene, 1,
///                 audio::SimParams { max_duration: 1.0, .. });
struct SimParams {
    max_duration:              f32 = 2.0,   // IR window (s, > 0)
    irradiance_min_distance:   f32 = 1.0,   // irradiance probe distance (m, >= 0)
    max_order:                 i32 = 1,     // Ambisonics order (0..4; channels = (order+1)^2)
    max_num_sources:           i32 = 32,    // simultaneous reflected sources (>= 1)
    max_num_rays:              i32 = 100,   // reflection rays per sim (>= 1)
    num_diffuse_samples:       i32 = 8,     // diffuse samples (>= 0)
    max_num_occlusion_samples: i32 = 16,    // volumetric occlusion max (>= 1)
    ray_batch_size:            i32 = 32,    // rays per trace batch (>= 1)
    num_bounces:               i32 = 8,     // reflection bounces (>= 0)
}

/// Create a simulator over a scene with explicit simulation params.
/// Returns the sim handle, or 0 on refusal (bad handles — InvalidHandle;
/// out-of-range params — InvalidArg; the backend's own rejections —
/// InitFailed). The params drive every commit (rays, bounces, duration,
/// order, occlusion samples) for the sim's lifetime.
/// Example:
///     var ctx = audio::init(0, 0);
///     var scene = audio::scene_create(ctx);
///     // cheaper: a 1 s window, order 0, fewer rays
///     var sim = audio::sim_create_ex(ctx, scene, 1,
///                 audio::SimParams {
///                     max_duration: 1.0, max_order: 0, max_num_rays: 32,
///                     .. });
///     audio::scene_destroy(scene);
///     audio::shutdown(ctx);  // frees the sim's slot
fn sim_create_ex(ctx: u64, scene: u64, num_threads: i32, p: SimParams) -> u64 {
    var raw = EngAudioSimParamsRaw {
        max_duration:              p.max_duration,
        irradiance_min_distance:   p.irradiance_min_distance,
        max_order:                 p.max_order,
        max_num_sources:           p.max_num_sources,
        max_num_rays:              p.max_num_rays,
        num_diffuse_samples:       p.num_diffuse_samples,
        max_num_occlusion_samples: p.max_num_occlusion_samples,
        ray_batch_size:            p.ray_batch_size,
        num_bounces:               p.num_bounces,
    };
    return eng_audio_sim_create_ex(ctx, scene, num_threads, raw);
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
const DIRECT_APPLY_ALL:                 u32 = DIRECT_APPLY_DISTANCEATTENUATION |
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
                 occlusion:      f32, flags: u32,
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
/// 2.0 s / order 1 — ADR-15). frame_size MUST be >= 1024 (the engine's
/// standard processing frame — phonon 4.8.1's convolution reflection
/// crashes below it; reverb_render/reverb_decode then enforce it:
/// num_samples >= frame_size, InvalidArg otherwise).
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
/// it to reverb_decode). num_samples must be >= the reverb's frame_size
/// (phonon 4.8.1's reflection effect over-reads smaller buffers —
/// InvalidArg otherwise).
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
/// num_samples must be >= the reverb's frame_size (phonon 4.8.1's
/// decode effect over-writes smaller buffers — InvalidArg otherwise).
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

/// Decode Ambisonics -> stereo with the listener's reference orientation
/// (M9-T5 c2, R-AUDIO-8/9): orientation is 9 floats laid out
/// [right(3), up(3), ahead(3)] — the listener's basis as unit vectors
/// (the same contract set_listener documents; the caller owns
/// normalization). The sound field is WORLD-fixed: rotating the basis
/// rotates the decoded stereo with it (reverb_decode is the identity /
/// head-fixed case). in_amb is the reverb handle's (order+1)^2 planes,
/// up to the binaural-decode ceiling of 16 (order 3 — phonon 4.8.1's
/// decode effect crashes at order 4, so order-4 buffers are refused
/// with InvalidArg rather than crashing). num_samples must be >= the
/// reverb's frame_size (InvalidArg otherwise — the same phonon
/// over-write class reverb_decode documents).
/// Example:
///     var ctx = audio::init(0, 0);
///     var rev = audio::reverb_create(ctx, 48000, 1024, 2.0, 1);
///     var amb: f32[4096] = [0.0; 4096];
///     var out: f32[2048] = [0.0; 2048];
///     var orient: f32[9] = [1.0, 0.0, 0.0,  0.0, 1.0, 0.0,  0.0, 0.0, -1.0];
///     var st = audio::reverb_decode_ex(rev, amb, out, orient);
fn reverb_decode_ex(rev: u64, input_amb: const f32[:], output: f32[:],
                    orientation: const f32[:]) -> Status {
    return status_of(eng_audio_reverb_decode_ex(rev, input_amb, output,
                                                orientation));
}

// --- Ambisonic formats (R-AUDIO-8, M9-T5) ------------------------------------------------

/// The channel ordering / normalization scheme of an Ambisonic buffer
/// (mirrors the C side's ENG_AUDIO_AMBISONIC_* — phonon's
/// IPLAmbisonicsType). N3D is phonon's native format (ACN + orthonormal
/// spherical harmonics) — keep anything that stays inside the engine
/// N3D; SN3D (AmbiX) is the usual interchange format for baked
/// Ambisonic assets; FUMA is B-format. All three schemes use
/// (order+1)^2 channels at a given order.
enum AmbisonicFormat {
    N3D,
    SN3D,
    FUMA,
}

/// The channel count of an order-N Ambisonic buffer: (N+1)^2. Returns 0
/// for orders outside the supported [0, 4] range (the shim's ceiling —
/// the same range reverb_create / sim_create_ex validate).
/// Example:
///     let n = audio::ambisonic_channels(1);   // 4
fn ambisonic_channels(order: i32) -> i32 {
    if order < 0 || order > 4 { return 0; }
    return (order + 1) * (order + 1);
}

/// Convert one Ambisonic buffer between formats (R-AUDIO-8: channel
/// order and normalization conversion). input/output are planar with
/// the SAME channel count — num_channels must be a perfect square in
/// [1, 25] (order 0..4) and output must be input's length. NoBackend
/// in the fallback build.
/// Example:
///     var ctx = audio::init(0, 0);
///     var amb: f32[4096] = [0.0; 4096];   // order 1: 4 ch * 1024 samples
///     var out: f32[4096] = [0.0; 4096];
///     var st = audio::ambisonic_convert(ctx, audio::AmbisonicFormat.SN3D,
///                                       audio::AmbisonicFormat.N3D, 4,
///                                       amb, out);
fn ambisonic_convert(ctx: u64, format_in: AmbisonicFormat,
                     format_out: AmbisonicFormat, num_channels: i32,
                     input: const f32[:], output: f32[:]) -> Status {
    var fi: i32 = 0;
    if format_in == AmbisonicFormat.SN3D { fi = 1; }
    if format_in == AmbisonicFormat.FUMA { fi = 2; }
    var fo: i32 = 0;
    if format_out == AmbisonicFormat.SN3D { fo = 1; }
    if format_out == AmbisonicFormat.FUMA { fo = 2; }
    return status_of(eng_audio_ambisonic_convert(ctx, fi, fo, num_channels,
                                                 input, output) as u64);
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

/// Serialize a batch into the engine's versioned container: a 24-byte
/// header (magic/format/phonon version/hash-block flag/payload size),
/// the 24-byte hash block (zeroes — use bake_save_hashes to provide
/// them), and phonon's serialized payload. out must hold the total;
/// returns the bytes written, 0 on failure (BufferTooSmall / handle
/// errors).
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
/// never misread; R-AUDIO-7's "versioned, relocatable data"; a v1 blob
/// predates the hash block and is rejected the same way — the gate
/// forces the re-bake). The hash block rides along: read it back with
/// bake_hashes. Returns a probe batch handle, 0 on failure.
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

/// Attach a probe batch's baked layers to a simulator (the attach is
/// committed immediately): the sim's reflection runs may then combine
/// the baked field with dynamic raytracing — R-AUDIO-7's "runtime may
/// combine baked results with dynamic occlusion and moving
/// sources/listeners". The dynamic direct path is pure raycasting: the
/// attachment never changes its goldens. A batch carrying no baked
/// layers attaches cleanly and changes nothing at runtime. bake_load
/// commits the loaded batch, so a round-tripped batch is ready to
/// attach as-is (phonon 4.8.1 segfaults the reflection run otherwise —
/// the engine's bake_load owns that commit).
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

// --- Bake commands (R-AUDIO-7, M9-T5 c4) ------------------------------------------

/// The baked-data layer variation: how source/listener positions depend
/// on the probe position. Reverb is the runtime bake for static scene
/// propagation; the Static* variations bake one fixed endpoint against
/// the probe field; Dynamic is probe-pair data (pathing only — the
/// reflections bake refuses it).
enum BakeVariation {
    Reverb,
    StaticSource,
    StaticListener,
    Dynamic,
}

// private: the variation's wire code (phonon's enum order — the shim
// maps the engine's constants through an explicit table).
fn bake_variation_code(v: BakeVariation) -> i32 {
    if v == BakeVariation.StaticSource { return 1; }
    if v == BakeVariation.StaticListener { return 2; }
    if v == BakeVariation.Dynamic { return 3; }
    return 0;
}

const BAKE_FLAG_CONVOLUTION: u32 = 1;  // convolution IRs (the render path)
const BAKE_FLAG_PARAMETRIC: u32 = 2;   // parametric reverb
const BAKE_FLAG_ALL: u32 = 3;          // the nonzero subset the shim accepts

/// The reflections bake's budget + layer settings. The shim REFUSES
/// out-of-range values (no silent clamping): simulated_duration > 0,
/// saved_duration > 0 and <= simulated, irradiance_min_distance >= 0,
/// order 0..4, num_rays >= 1, num_diffuse_samples >= 0, num_bounces >= 0,
/// ray_batch_size >= 1, bake_batch_size >= 1, num_threads >= 0 (0 = 1,
/// the deterministic default); the Static* variations need endpoint_radius
/// > 0; bake_flags a nonzero subset of BAKE_FLAG_ALL. The defaults are
/// the engine's starting point (2 s windows — baked IRs must fit the
/// runtime reverb window — order 1, 32 rays, 4 diffuse samples, 4
/// bounces); the editor bakes tune per project.
/// Example:
///     var st = audio::bake_reflections(batch, scene,
///                  audio::ReflectionsBakeParams {
///                      simulated_duration: 1.0, saved_duration: 0.5,
///                      .. });
struct ReflectionsBakeParams {
    simulated_duration:      f32       = 2.0,   // simulated IR window (s, > 0)
    saved_duration:          f32       = 2.0,   // saved IR window (s, > 0, <= simulated)
    irradiance_min_distance: f32       = 1.0,   // irradiance probe distance (m, >= 0)
    endpoint_center:         f32[3]    = [0.0; 3],  // Static* endpoint sphere center
    endpoint_radius:         f32       = 0.0,   // Static* endpoint radius (> 0 for them)
    order:                   i32       = 1,     // IR Ambisonics order (0..4)
    num_rays:                i32       = 32,    // rays per probe (>= 1)
    num_diffuse_samples:     i32       = 4,     // diffuse samples (>= 0)
    num_bounces:             i32       = 4,     // bounces (>= 0)
    ray_batch_size:          i32       = 32,    // rays per trace batch (>= 1)
    bake_batch_size:         i32       = 4,     // probes baked simultaneously (>= 1)
    num_threads:             i32       = 1,     // bake threads (>= 0; 0 = 1)
    variation:               BakeVariation = BakeVariation.Reverb,
    bake_flags:              u32       = BAKE_FLAG_CONVOLUTION,
}

/// The pathing bake's settings (the variation is fixed Dynamic — probe
/// pairs, not a param). Refuse-not-clamp: radius > 0, threshold in
/// [0, 1], vis_range > 0, path_range > 0, num_samples >= 1, num_threads
/// >= 0 (0 = 1). The ranges bound the bake at the scene's scale (pairs
/// beyond vis_range are not mutually visible; paths beyond path_range do
/// not exist) — the defaults suit a small interior.
/// Example:
///     var st = audio::bake_pathing(batch, scene,
///                  audio::PathBakeParams { vis_range: 20.0, .. });
struct PathBakeParams {
    radius:      f32 = 0.5,    // probe sphere radius (m, > 0)
    threshold:   f32 = 0.5,    // unoccluded-ray fraction threshold ([0, 1])
    vis_range:   f32 = 10.0,   // max pair distance for visibility (m, > 0)
    path_range:  f32 = 10.0,   // max path length (m, > 0)
    num_samples: i32 = 2,      // point samples per probe (>= 1)
    num_threads: i32 = 1,      // bake threads (>= 0; 0 = 1)
}

/// Generate probes from the scene into a committed-able batch:
/// phonon's uniform-floor grid over the [bounds_min, bounds_max] volume
/// (per-axis min <= max required), spacing meters between neighbors,
/// height meters above the floor. Generation appends; commit still
/// required before baking/saving. The grid is deterministic for a fixed
/// scene + params. Returns the probe count (0 on failure: InvalidHandle
/// / InvalidArg / InitFailed when the grid comes out empty).
/// Example:
///     var ctx = audio::init(0, 0);
///     var scene = audio::scene_create(ctx);
///     var batch = audio::probe_batch_create(ctx);
///     var n = audio::probe_generate(batch, scene,
///                     vec3<f32> { -8.0, 0.0, -8.0 },
///                     vec3<f32> { 8.0, 4.0, 8.0 }, 4.0, 1.5);
///     audio::probe_commit(batch);
fn probe_generate(batch: u64, scene: u64, bounds_min: vec3<f32>, bounds_max: vec3<f32>,
                  spacing: f32, height: f32) -> u64 {
    var mn: f32[3] = [bounds_min.x, bounds_min.y, bounds_min.z];
    var mx: f32[3] = [bounds_max.x, bounds_max.y, bounds_max.z];
    return eng_audio_probe_batch_generate(batch, scene, mn, mx, spacing, height);
}

/// Bake one reflections layer into a committed batch (synchronous; the
/// bake blocks the caller's thread — phonon's bakers return void, so a
/// phonon-side rejection surfaces through the shim's layer verification
/// as InitFailed). Returns Ok or the refusal's status (InvalidArg for
/// the ranges above, InvalidHandle, NoBackend in the fallback build).
/// Example:
///     var ctx = audio::init(0, 0);
///     var scene = audio::scene_create(ctx);
///     var batch = audio::probe_batch_create(ctx);
///     audio::probe_add(batch, vec3<f32> { 0.0, 1.5, 0.0 }, 0.5);
///     audio::probe_commit(batch);
///     var st = audio::bake_reflections(batch, scene,
///                  audio::ReflectionsBakeParams { num_rays: 64, .. });
///     if st == audio::Status.Ok { /* progress reads 1.0 */ }
fn bake_reflections(batch: u64, scene: u64, p: ReflectionsBakeParams) -> Status {
    var raw = EngAudioReflectionsBakeParamsRaw {
        simulated_duration:      p.simulated_duration,
        saved_duration:          p.saved_duration,
        irradiance_min_distance: p.irradiance_min_distance,
        endpoint:                [p.endpoint_center[0], p.endpoint_center[1],
                                 p.endpoint_center[2], p.endpoint_radius],
        order:                   p.order,
        num_rays:                p.num_rays,
        num_diffuse_samples:     p.num_diffuse_samples,
        num_bounces:             p.num_bounces,
        ray_batch_size:          p.ray_batch_size,
        bake_batch_size:         p.bake_batch_size,
        num_threads:             p.num_threads,
        variation:               bake_variation_code(p.variation),
        bake_flags:              p.bake_flags,
    };
    return status_of(eng_audio_bake_reflections(batch, scene, raw));
}

/// Bake one pathing layer (probe-pair visibility — the Dynamic
/// variation, fixed) into a committed batch. Same synchronous contract
/// and refusal shape as bake_reflections.
/// Example:
///     var ctx = audio::init(0, 0);
///     var scene = audio::scene_create(ctx);
///     var batch = audio::probe_batch_create(ctx);
///     audio::probe_add(batch, vec3<f32> { 0.0, 1.5, 0.0 }, 0.5);
///     audio::probe_commit(batch);
///     var st = audio::bake_pathing(batch, scene,
///                  audio::PathBakeParams { num_samples: 4, .. });
fn bake_pathing(batch: u64, scene: u64, p: PathBakeParams) -> Status {
    var raw = EngAudioPathBakeParamsRaw {
        radius:      p.radius,
        threshold:   p.threshold,
        vis_range:   p.vis_range,
        path_range:  p.path_range,
        num_samples: p.num_samples,
        num_threads: p.num_threads,
    };
    return status_of(eng_audio_bake_pathing(batch, scene, raw));
}

/// The last progress value (0..1) the batch's most recent bake reported
/// (0 before any bake, 1.0 when it finished; a bad handle reports
/// InvalidHandle and 0). The bake blocks the caller's thread, so a
/// progress poller is normally another thread.
/// Example:
///     var ctx = audio::init(0, 0);
///     var batch = audio::probe_batch_create(ctx);
///     var pr = audio::bake_progress(batch);   // 1.0 after a finished bake
fn bake_progress(batch: u64) -> f32 {
    return eng_audio_bake_progress(batch);
}

/// Cancel a running bake on the context (phonon's per-context cancel —
/// both data types; the engine bakes one layer at a time per context, so
/// whichever bake is running is the one that responds). Cancelling an
/// idle context is a benign no-op (Ok). Bad handle: InvalidHandle.
/// Example:
///     var ctx = audio::init(0, 0);
///     audio::bake_cancel(ctx);   // from the thread owning the bake's UI
fn bake_cancel(ctx: u64) -> Status {
    return status_of(eng_audio_bake_cancel(ctx));
}

/// The hash triple baked into the container (R-AUDIO-7's stale-bake
/// detection): scene (the scene image — transforms, mesh references,
/// asset table), material (the acoustic material data), settings (the
/// bake params). 0 = not provided (FNV-1a never yields 0 over real
/// data), and a zero never participates in the staleness comparison.
struct BakeHashes {
    scene:    u64 = 0,
    material: u64 = 0,
    settings: u64 = 0,
}

/// The scene hash: FNV-1a 64 over the scene image (scene::save()). Any
/// change to the scene's transforms, references, or asset table makes a
/// previous bake stale.
/// Example:
///     let hs = audio::bake_hash_scene();
fn bake_hash_scene() -> u64 {
    var img: u8[>..] = scene::save();
    return fnv1a64(img);
}

/// The materials hash: FNV-1a 64 over the acoustic material data (the
/// 7-floats-per-material arrays mesh_add consumes — absorption[3],
/// scattering, transmission[3]).
/// Example:
///     var kMat: f32[7] = [0.1, 0.1, 0.1, 0.05, 0.0, 0.0, 0.0];
///     let hm = audio::bake_hash_materials(kMat);
fn bake_hash_materials(materials: const f32[:]) -> u64 {
    var buf: u8[>..] = [];
    for i in 0..materials.len {
        binary::write_f32le(buf, materials[i]);
    }
    return fnv1a64(buf);
}

/// The settings hash: FNV-1a 64 over the bake params (both structs,
/// field order, little-endian — deterministic and ABI-independent).
/// Probe placement (bounds/spacing/height) is a batch-construction
/// input, not part of this hash: the probe positions serialize into the
/// payload, so a placement change means a re-bake, not a staleness flag.
/// Example:
///     var refl = audio::ReflectionsBakeParams {};
///     var path = audio::PathBakeParams {};
///     let hset = audio::bake_hash_settings(refl, path);
fn bake_hash_settings(refl: ReflectionsBakeParams, path: PathBakeParams) -> u64 {
    var buf: u8[>..] = [];
    binary::write_f32le(buf, refl.simulated_duration);
    binary::write_f32le(buf, refl.saved_duration);
    binary::write_f32le(buf, refl.irradiance_min_distance);
    for i in 0..3 {
        binary::write_f32le(buf, refl.endpoint_center[i]);
    }
    binary::write_f32le(buf, refl.endpoint_radius);
    binary::write_i32le(buf, refl.order);
    binary::write_i32le(buf, refl.num_rays);
    binary::write_i32le(buf, refl.num_diffuse_samples);
    binary::write_i32le(buf, refl.num_bounces);
    binary::write_i32le(buf, refl.ray_batch_size);
    binary::write_i32le(buf, refl.bake_batch_size);
    binary::write_i32le(buf, refl.num_threads);
    binary::write_i32le(buf, bake_variation_code(refl.variation));
    binary::write_u32le(buf, refl.bake_flags);
    binary::write_f32le(buf, path.radius);
    binary::write_f32le(buf, path.threshold);
    binary::write_f32le(buf, path.vis_range);
    binary::write_f32le(buf, path.path_range);
    binary::write_i32le(buf, path.num_samples);
    binary::write_i32le(buf, path.num_threads);
    return fnv1a64(buf);
}

/// Save a batch with its hash triple — the bake commands' save path
/// (the same container as bake_save; the triple rides in the hash
/// block). Returns the bytes written, 0 on failure.
/// Example:
///     var ctx = audio::init(0, 0);
///     var batch = audio::probe_batch_create(ctx);
///     audio::probe_add(batch, vec3<f32> { 0.0, 1.5, 0.0 }, 0.5);
///     audio::probe_commit(batch);
///     var blob: u8[4096] = [0; 4096];
///     var kMat: f32[7] = [0.1, 0.1, 0.1, 0.05, 0.0, 0.0, 0.0];
///     var refl = audio::ReflectionsBakeParams {};
///     var path = audio::PathBakeParams {};
///     var h = audio::BakeHashes {
///         scene: audio::bake_hash_scene(),
///         material: audio::bake_hash_materials(kMat),
///         settings: audio::bake_hash_settings(refl, path),
///     };
///     var n = audio::bake_save_hashes(batch, h, blob);
fn bake_save_hashes(batch: u64, hashes: BakeHashes, out: u8[:]) -> u64 {
    return eng_audio_bake_save_ex(batch, hashes.scene, hashes.material,
                                  hashes.settings, out);
}

/// A loaded batch's hash block. Zeros when the batch was not loaded
/// from a container (or a hash was not provided); a bad handle reports
/// InvalidHandle and zeros.
/// Example:
///     var ctx = audio::init(0, 0);
///     var batch = audio::probe_batch_create(ctx);
///     let h = audio::bake_hashes(batch);   // the container's triple
fn bake_hashes(batch: u64) -> BakeHashes {
    var s: u64 = 0;
    var m: u64 = 0;
    var t: u64 = 0;
    eng_audio_bake_get_hashes(batch, s, m, t);
    return BakeHashes { scene: s, material: m, settings: t };
}

/// Stale-bake detection (R-AUDIO-7): true when any hash BOTH the
/// container and the current state provide disagrees. A 0 hash is
/// "not provided" and never participates. A bad handle reads zeros
/// (InvalidHandle) and reports false — the freshness of a nonexistent
/// bake is the caller's handle problem, not a stale verdict.
/// Example:
///     var ctx = audio::init(0, 0);
///     var batch = audio::probe_batch_create(ctx);
///     var current = audio::BakeHashes { scene: audio::bake_hash_scene(), .. };
///     if audio::bake_is_stale(batch, current) { /* re-bake */ }
fn bake_is_stale(batch: u64, current: BakeHashes) -> bool {
    let h = bake_hashes(batch);
    if h.scene != 0 && current.scene != 0 && h.scene != current.scene {
        return true;
    }
    if h.material != 0 && current.material != 0
            && h.material != current.material {
        return true;
    }
    if h.settings != 0 && current.settings != 0
            && h.settings != current.settings {
        return true;
    }
    return false;
}

// private: FNV-1a 64 over bytes — the engine's established hash (the
// assets file_hash/image_hash parity; C's eng_assets_hash).
fn fnv1a64(data: const u8[:]) -> u64 {
    var h: u64 = 0xcbf29ce484222325;
    for i in 0..data.len {
        h = h ^ data[i];
        h = h * 1099511628211;
    }
    return h;
}

// --- Spatial sources, listener & output (M9-T3, R-AUDIO-2/3/4) -------------------

// Source spatialization modes (the ENG_SPATIAL_MODE_* pair): 3D is the
// full treatment (distance attenuation, cone, Doppler, pan/binaural);
// 2D is centered — no attenuation, Doppler, or pan.
/// The 3D spatialization mode — distance, cone, Doppler and pan/binaural
/// all apply (the default; also what an out-of-range mode value
/// sanitizes to).
const MODE_3D: i32 = 0;
/// The 2D spatialization mode — centered: no attenuation, Doppler, or
/// pan (the source simply plays at its gain/pitch).
const MODE_2D: i32 = 1;

/// How the spatializer renders a bound voice (the ENG_SPATIAL_OUTPUT_*
/// pair). Binaural wants phonon's HRTF and falls back to the engine's
/// equal-power pan when no backend is present (R-AUDIO-4's graceful
/// degradation); Stereo is always the engine pan. (Multichannel/
/// ambisonic output is M9-T8's surface.)
enum OutputMode {
    Binaural,
    Stereo,
}

/// One source's spatial state — the engine-side mirror of the native
/// EngSpatialSourceState (R-AUDIO-2's AudioSource component surface).
/// The defaults ARE a fresh native source: enabled, 3D, at the origin,
/// omni, unity gain/pitch, attenuation off (max_distance 0 = full gain
/// until the game sets it). Positions/velocities are meters (f32 — the
/// spatial core's space; the camera/scene f64 space converts through
/// listener_bind_camera or an `as f32` at the call site). Angles are
/// radians; the cone is omni while inner/outer_angle are 0. gain <= 0
/// or enabled = false mutes the source. source_set full-replaces every
/// field (the native contract) and sanitizes out-of-domain values into
/// the documented range on write.
struct AudioSourceState {
    pos:          vec3<f32> = vec3<f32> { 0.0, 0.0, 0.0 },  // world position
    vel:          vec3<f32> = vec3<f32> { 0.0, 0.0, 0.0 },  // velocity (m/s, source Doppler)
    fwd:          vec3<f32> = vec3<f32> { 0.0, 0.0, 0.0 },  // cone axis; zero-length = omni
    gain:         f32       = 1.0, // playback gain (< 0 sanitizes to 0)
    pitch:        f32       = 1.0, // base pitch (<= 0 sanitizes to 1.0; Doppler scales it)
    inner_angle:  f32       = 0.0, // cone: <= this angle from fwd = full gain
    outer_angle:  f32       = 0.0, // cone: >= this angle = outer_gain (clamped >= inner)
    outer_gain:   f32       = 0.0, // cone gain beyond outer_angle (clamped 0..1)
    min_distance: f32       = 1.0, // <= this: full gain (no attenuation)
    max_distance: f32       = 0.0, // >= this: silence; 0 = attenuation off
    mode:         i32       = MODE_3D, // MODE_3D / MODE_2D (other values sanitize to 3D)
    enabled:      bool      = true, // false = silent (contributes nothing)
}

/// Create a listener handle (the native pool is 8; 0 = pool full). A
/// listener only affects spatialization once it is the active listener
/// (listener_set_active). A fresh listener sits at the origin looking
/// down -z with +y up — the camera's yaw-0 axes.
/// Example:
///     let l = audio::listener_create();
///     audio::listener_set_active(l);
fn listener_create() -> u64 {
    return eng_spatial_listener_create();
}

/// Destroy a listener (idempotent). If it was the active listener, the
/// active selection clears — sources then render centered/silent (there
/// is no reference point).
/// Example:
///     let l = audio::listener_create();
///     audio::listener_destroy(l);
fn listener_destroy(l: u64) {
    eng_spatial_listener_destroy(l);
}

/// Point the active listener at `l` — every source is spatialized
/// against it from now on. false = dead handle.
/// Example:
///     let l = audio::listener_create();
///     audio::listener_set_active(l);
///     audio::listener_destroy(l);
fn listener_set_active(l: u64) -> bool {
    return eng_spatial_set_active_listener(l) == 0;
}

/// Clear the active-listener selection (sources render centered and
/// silent). Always succeeds.
/// Example:
///     audio::listener_clear_active();
fn listener_clear_active() {
    eng_spatial_clear_active_listener();
}

/// The active listener handle (0 = none selected).
/// Example:
///     let l = audio::active_listener();
fn active_listener() -> u64 {
    return eng_spatial_active_listener();
}

/// Set a listener's transform: world position, orientation basis
/// (forward + up, orthonormal — the camera's axes are the defaults;
/// listener_bind_camera derives them from yaw/pitch), and velocity
/// (m/s, for listener Doppler). false = dead listener.
/// Example:
///     let l = audio::listener_create();
///     audio::listener_set_transform(l,
///         vec3<f32> { 0.0, 1.6, 0.0 },
///         vec3<f32> { 0.0, 0.0, -1.0 },
///         vec3<f32> { 0.0, 1.0, 0.0 },
///         vec3<f32> { 0.0, 0.0, 0.0 });
///     audio::listener_destroy(l);
fn listener_set_transform(l: u64, pos: vec3<f32>, fwd: vec3<f32>,
                          up: vec3<f32>, vel: vec3<f32>) -> bool {
    var raw = EngSpatialListenerRaw { .. };
    raw.pos[0] = pos.x;
    raw.pos[1] = pos.y;
    raw.pos[2] = pos.z;
    raw.forward[0] = fwd.x;
    raw.forward[1] = fwd.y;
    raw.forward[2] = fwd.z;
    raw.up[0] = up.x;
    raw.up[1] = up.y;
    raw.up[2] = up.z;
    raw.vel[0] = vel.x;
    raw.vel[1] = vel.y;
    raw.vel[2] = vel.z;
    return eng_spatial_listener_set(l, raw) == 0;
}

/// Read a listener's transform: { pos, forward, up, vel } (the native
/// struct's field order). A dead listener reads zero-filled.
/// Example:
///     let l = audio::listener_create();
///     let t = audio::listener_get_transform(l);
///     // t[0] = pos, t[1] = forward, t[2] = up, t[3] = vel
///     audio::listener_destroy(l);
fn listener_get_transform(l: u64) -> vec3<f32>[4] {
    var raw = EngSpatialListenerRaw { .. };
    eng_spatial_listener_get(l, raw);
    var out: vec3<f32>[4] = [
        vec3<f32> { raw.pos[0], raw.pos[1], raw.pos[2] },
        vec3<f32> { raw.forward[0], raw.forward[1], raw.forward[2] },
        vec3<f32> { raw.up[0], raw.up[1], raw.up[2] },
        vec3<f32> { raw.vel[0], raw.vel[1], raw.vel[2] },
    ];
    return out;
}

/// Bind the listener to a camera: pos/forward/up are patched from the
/// camera's transform (forward from yaw/pitch, up = right x forward —
/// the camera's right-handed axes, ADR-15 §4); the listener's velocity
/// is PRESERVED (patch semantics — a moving camera keeps its motion,
/// the game sets velocity through listener_set_transform). f64 camera
/// space converts to the f32 spatial core here. false = dead listener.
/// Example:
///     let l = audio::listener_create();
///     var cam = camera::camera_new();
///     audio::listener_bind_camera(l, cam);
///     audio::listener_destroy(l);
fn listener_bind_camera(l: u64, cam: camera::Camera) -> bool {
    let f = camera::forward(cam);
    let r = camera::right(cam);
    let u = cross3(r, f);
    let t = listener_get_transform(l);
    return listener_set_transform(l, to_f32(cam.pos), to_f32(f), to_f32(u),
                                  t[3]);
}

/// Bind `entity` to a spatial source, returning its handle (0 = invalid
/// entity, or the 32-source pool is full — ENG_SPATIAL_MAX_SOURCES).
/// `clip` is the entry's default clip for trigger_marker (0 = none):
/// a fresh bind stores it as-is; re-binding a live entity returns the
/// same handle and refreshes the clip ONLY when a non-zero one is
/// given (0 = unspecified — the existing clip survives, so a generic
/// re-bind path can't silently forget it). The registry owns the
/// entity/generation validation the native handles don't carry
/// (eng_spatial.h): a source lives exactly as long as its entity —
/// when the entity dies, every registry entry point sweeps the source
/// away, so a cached handle dies with it. Handle VALUES are opaque and
/// may be re-issued after slot recycling (the native handles carry no
/// generation) — never cache a handle across an entity's lifetime;
/// re-resolve with source_for(entity).
/// Example:
///     var e = scene::entity_new();
///     let h = audio::source_bind(e, 0);
fn source_bind(entity: u32, clip: u64) -> u64 {
    registry_sweep();
    if !scene::entity_valid(entity) { return 0; }
    for i in 0..32 {
        if g_src_handle[i] != 0 && g_src_entity[i] == entity {
            if clip != 0 { g_src_clip[i] = clip; }
            return g_src_handle[i];
        }
    }
    for i in 0..32 {
        if g_src_handle[i] == 0 {
            let h = eng_spatial_source_create();
            if h == 0 { return 0; }
            g_src_entity[i] = entity;
            g_src_handle[i] = h;
            g_src_clip[i] = clip;
            return h;
        }
    }
    return 0;
}

/// The source handle bound to `entity` (0 = none, unbound, or the
/// entity died — fails safe: a dead entity's source is destroyed, so a
/// stale handle can never resolve to a live source).
/// Example:
///     var entity = scene::entity_new();
///     audio::source_bind(entity, 0);
///     let h = audio::source_for(entity);
fn source_for(entity: u32) -> u64 {
    registry_sweep();
    if !scene::entity_valid(entity) { return 0; }
    for i in 0..32 {
        if g_src_handle[i] != 0 && g_src_entity[i] == entity {
            return g_src_handle[i];
        }
    }
    return 0;
}

/// Release `entity`'s source — destroys the native source and the
/// registry entry (any voice binding goes with it). false = nothing to
/// release (never bound, already released, or the entity died — death
/// already swept the entry).
/// Example:
///     var entity = scene::entity_new();
///     audio::source_bind(entity, 0);
///     audio::source_release(entity);
fn source_release(entity: u32) -> bool {
    registry_sweep();
    for i in 0..32 {
        if g_src_handle[i] != 0 && g_src_entity[i] == entity {
            eng_spatial_source_destroy(g_src_handle[i]);
            g_src_handle[i] = 0;
            g_src_entity[i] = 0;
            g_src_clip[i] = 0;
            return true;
        }
    }
    return false;
}

/// Full-replace a bound source's state (the native contract: every
/// field is written; the native side sanitizes out-of-domain values —
/// pitch <= 0 -> 1.0, gain < 0 -> 0, cone angles clamped, distance
/// range ordered). For a voice bound to this source the state IS the
/// control surface (the worker syncs the voice's gain + Doppler pitch
/// from it every pass). false = the handle is not in the registry (dead
/// entity, foreign handle, or 0). Overload of the sim-surface
/// source_set(sim, src, pos) — arity-separated, engine.goose's log()
/// pattern.
/// Example:
///     var e = scene::entity_new();
///     let h = audio::source_bind(e, 0);
///     var s = audio::AudioSourceState { .. };
///     s.pos = vec3<f32> { 0.0, 1.0, -2.0 };
///     audio::source_set(h, s);
fn source_set(h: u64, s: AudioSourceState) -> bool {
    registry_sweep();
    if !source_owned(h) { return false; }
    var raw = source_raw_of(s);
    return eng_spatial_source_set(h, raw) == 0;
}

/// Read a source's state. A handle not in the registry reads
/// zero-filled — the safe readout (gain 0, disabled: silent).
/// Example:
///     var e = scene::entity_new();
///     let h = audio::source_bind(e, 0);
///     let s = audio::source_get(h);
fn source_get(h: u64) -> AudioSourceState {
    var raw = EngSpatialSourceRaw { .. };
    registry_sweep();
    if source_owned(h) {
        eng_spatial_source_get(h, raw);
    }
    return source_of_raw(raw);
}

/// Set the spatializer output mode (global; the render path reads it
/// per voice). See OutputMode.
/// Example:
///     audio::set_output_mode(audio::OutputMode.Stereo);
fn set_output_mode(m: OutputMode) {
    var code: i32 = 0;
    if m == OutputMode.Stereo { code = 1; }
    eng_spatial_set_output_mode(code);
}

/// The current output mode (the default is Binaural — phonon's HRTF
/// when present, the engine pan otherwise).
/// Example:
///     if audio::output_mode() == audio::OutputMode.Stereo { print("pan only"); }
fn output_mode() -> OutputMode {
    if eng_spatial_output_mode() == 1 { return OutputMode.Stereo; }
    return OutputMode.Binaural;
}

// === Device playback (M9-T3 c4) =================================================

// device_backend()'s values (ENG_AUDIO_DEVICE_BACKEND_* in
// eng_audio_device.h — the device_ prefix keeps them apart from the
// phonon-sim BACKEND_FALLBACK/BACKEND_PHONON above).
const DEVICE_BACKEND_NULL: i32 = 0;  // the silent null backend (degraded)
const DEVICE_BACKEND_REAL: i32 = 1;  // a real platform output device

// device_state()'s values (ENG_AUDIO_DEVICE_STATE_* in
// eng_audio_device.h).
const DEVICE_STATE_STOPPED: i32 = 0;  // initialized, not delivering
const DEVICE_STATE_RUNNING: i32 = 1;  // the data callback is firing

/// One polled device event, decoded from the worker's flat ring (the
/// raw type/value/a/b never reach the game — poll_event decodes).
enum DeviceEvent {
    None,                                     // the queue is empty
    VoicePlayed { request: u64, voice: u64 }, // a PLAY applied: the
    // request token + the voice
    Underrun { count: u32 },                  // a voice ran past its buffer
    // (cumulative count)
    Notification { code: u32 },               // a device notification
    // (started/stopped/... — the
    // miniaudio types, renumbered)
}

/// Create the playback device: an internal stereo f32 mixer plus a
/// miniaudio device over it. sample_rate 0 = 48000, frame_size 0 =
/// 1024; a negative value is refused (handle 0). With no audio
/// hardware the device degrades to the silent null backend rather than
/// failing (R-AUDIO-13) — check device_backend() to tell which. The
/// worker thread starts on device_start, not here.
/// Example:
///     let dev = audio::device_init(0, 0);
fn device_init(sample_rate: i32, frame_size: i32) -> u64 {
    return eng_audio_device_init(sample_rate, frame_size);
}

/// Create a device forced onto the silent null backend: deterministic,
/// no hardware, no audible output (the R-AUDIO-13 degradation path as
/// an explicit choice — tests and headless CI use this). Same
/// rate/frame_size conventions as device_init.
/// Example:
///     let dev = audio::device_init_silent(0, 0);
fn device_init_silent(sample_rate: i32, frame_size: i32) -> u64 {
    return eng_audio_device_init_null(sample_rate, frame_size);
}

/// Start delivery (idempotent — starting a running device is OK).
/// false = dead handle or the backend refused to start.
/// Example:
///     let dev = audio::device_init_silent(0, 0);
///     audio::device_start(dev);
fn device_start(dev: u64) -> bool {
    return eng_audio_device_start(dev) == 0;
}

/// Stop delivery (idempotent). Commands posted while stopped queue in
/// the ring; the worker applies them on the next callback after a
/// start. false = dead handle or the backend refused to stop.
/// Example:
///     let dev = audio::device_init_silent(0, 0);
///     audio::device_start(dev);
///     audio::device_stop(dev);
///     audio::device_uninit(dev);
fn device_stop(dev: u64) -> bool {
    return eng_audio_device_stop(dev) == 0;
}

/// Destroy the device: joins the audio worker (after it returns, no
/// callback runs again), then shuts the mixer down — every voice and
/// spatial binding dies with it. Idempotent for dead handles. Clips
/// stay valid (they are engine state, not device state) — free them
/// once no voice can reference them any more.
/// Example:
///     let dev = audio::device_init_silent(0, 0);
///     audio::device_uninit(dev);
fn device_uninit(dev: u64) {
    eng_audio_device_uninit(dev);
}

/// The device's backend: DEVICE_BACKEND_REAL or DEVICE_BACKEND_NULL
/// (0 = dead handle — neither).
/// Example:
///     let dev = audio::device_init_silent(0, 0);
///     if audio::device_backend(dev) == audio::DEVICE_BACKEND_NULL { print("silent"); }
fn device_backend(dev: u64) -> i32 {
    return eng_audio_device_backend(dev);
}

/// The device's state: DEVICE_STATE_RUNNING or DEVICE_STATE_STOPPED
/// (0 = dead handle). The panel/diagnostics readout's live/run flag.
/// Example:
///     let dev = audio::device_init_silent(0, 0);
///     audio::device_start(dev);
///     if audio::device_state(dev) == audio::DEVICE_STATE_RUNNING { print("live"); }
fn device_state(dev: u64) -> i32 {
    return eng_audio_device_state(dev);
}

/// The device's sample rate in Hz (0 = dead handle).
/// Example:
///     let dev = audio::device_init_silent(0, 0);
///     let sr = audio::device_sample_rate(dev);
fn device_sample_rate(dev: u64) -> i32 {
    return eng_audio_device_sample_rate(dev);
}

/// The device's channel count — always 2 (the engine's output is
/// stereo f32; R-AUDIO-13's degraded shape IS the stereo shape).
/// Example:
///     let dev = audio::device_init_silent(0, 0);
///     let ch = audio::device_channels(dev);
fn device_channels(dev: u64) -> i32 {
    return eng_audio_device_channels(dev);
}

/// The device's period size in frames — the data callback's quantum
/// (0 = dead handle). The mixer's apply latency is one period.
/// Example:
///     let dev = audio::device_init_silent(0, 0);
///     let fs = audio::device_frame_size(dev);
fn device_frame_size(dev: u64) -> i32 {
    return eng_audio_device_frame_size(dev);
}

/// Frames the data callback has delivered since init (atomic; monotonic
/// while the device lives — the liveness signal for tests and
/// diagnostics, the applied-counter's sibling).
/// Example:
///     let dev = audio::device_init_silent(0, 0);
///     let n = audio::device_frames_rendered(dev);
fn device_frames_rendered(dev: u64) -> u64 {
    return eng_audio_device_frames_rendered(dev);
}

/// Events dropped because the event ring was full (atomic — the
/// R-AUDIO-16 drop policy made visible; a non-zero count means the
/// game outpaced the device's event drain).
/// Example:
///     let dev = audio::device_init_silent(0, 0);
///     let d = audio::device_events_dropped(dev);
fn device_events_dropped(dev: u64) -> u64 {
    return eng_audio_device_events_dropped(dev);
}

/// Attach the spatializer hook to the device's worker (M9-T3 c2): from
/// the next callback on, PLAYs carrying a spatial_id bind to that
/// eng_spatial source, and each bound source's state drives its
/// voice's gain + Doppler pitch (the control surface). false = dead
/// handle, or the device's period exceeds the hook's block limit
/// (ENG_MIX_SPATIAL_MAX_BLOCK — the attach fails at the source rather
/// than posting a command the worker would swallow).
/// Example:
///     let dev = audio::device_init_silent(0, 0);
///     audio::device_spatial_attach(dev);
fn device_spatial_attach(dev: u64) -> bool {
    return eng_audio_device_attach_spatial(dev) == 0;
}

/// Whether the worker has APPLIED the spatial attach (a posted but
/// not-yet-applied attach reads false until the next callback — poll
/// from the main thread; it's atomic).
/// Example:
///     let dev = audio::device_init_silent(0, 0);
///     if audio::device_spatial_attached(dev) { print("hooked"); }
fn device_spatial_attached(dev: u64) -> bool {
    return eng_audio_device_spatial_attached(dev) != 0;
}

/// The phonon context the device's spatial attach created (M9-T7 c2) — the
/// handle the propagation surface (scene_create / sim_create / bake /
/// reverb_create) must be built on when the device is spatially attached.
/// phonon runs ONE context at a time (process-global state leaks with two
/// concurrent ones — ADR-15), and the attach owns the only one an attached
/// device has, so a game that wants BOTH the HRTF playback path AND
/// propagation shares this handle instead of calling init() a second time.
/// 0 = no phonon context to share: never attached, the attach has not
/// landed yet (poll device_spatial_attached first), or no phonon backend
/// (the engine-pan hook) — degrade to the audible core alone. The handle
/// belongs to the device: stop using it before device_uninit, and there is
/// no sim_destroy (sim dies with the context) — process exit reclaims it.
/// Example:
///     let dev = audio::device_init_silent(0, 0);
///     audio::device_start(dev);
///     audio::device_spatial_attach(dev);
///     // wait for device_spatial_attached(dev), then:
///     let ctx = audio::spatial_context();
///     if ctx != 0 {
///         let scene = audio::scene_create(ctx);
///     }
fn spatial_context() -> u64 {
    return eng_spatial_phonon_ctx();
}

/// Preload a clip: decode the whole file to interleaved f32 and return
/// a clip handle (0 = bad/empty path, undecodable file, empty file, or
/// the clip pool is full). channels/sample_rate are the OUTPUT format:
/// 0 = the file's own, non-zero = convert to that channel count /
/// rate. The decoded buffer is engine-owned and stays valid until
/// clip_free — hold it longer than any voice playing it (play_clip
/// resolves the buffer on the posting side; the worker reads it on the
/// audio thread).
/// Example:
///     let clip = audio::clip_load("assets/hit.wav", 0, 0);
fn clip_load(path: const u8[:], channels: u32, sample_rate: u32) -> u64 {
    return eng_clip_load_str(path, channels, sample_rate);
}

/// Free a preloaded clip's decoded buffer (false = dead/foreign
/// handle). Keep the clip until every queued play has been applied and
/// every resulting voice has finished or had its stop applied, or
/// until every device referencing it has been uninitialized. Posting
/// a stop or receiving VoicePlayed is not enough. device_stop retains
/// queued plays and voices for restart. This lifetime is not checked.
/// Example:
///     let clip = audio::clip_load("assets/hit.wav", 0, 0);
///     audio::clip_free(clip);
fn clip_free(clip: u64) -> bool {
    return eng_clip_free(clip) == 0;
}

/// Post a PLAY for a preloaded clip; returns a request TOKEN (0 = the
/// post failed — dead device, dead/empty clip, or the command ring is
/// full; the token is never 0). The VOICE_PLAYED event echoes the
/// token in `request` and the started voice handle in `voice`, so the
/// game learns which voice began without shared memory. `looping`
/// loops the whole clip; `spatial_id` is a source_bind handle (0 = a
/// plain non-spatial voice; the worker binds it when the spatial pass
/// is attached). gain/pitch pass through the mixer's sanitization
/// (gain < 0 -> 0, pitch <= 0 -> 1.0) — for a spatial voice the
/// SOURCE's state is the control surface: the worker syncs the bound
/// voice's gain + Doppler pitch from it every pass.
/// Example:
///     let dev = audio::device_init_silent(0, 0);
///     let clip = audio::clip_load("assets/hit.wav", 0, 0);
///     let tok = audio::play_clip(dev, clip, 1.0, 1.0, false, 0);
fn play_clip(dev: u64, clip: u64, gain: f32, pitch: f32,
             looping: bool, spatial_id: u64) -> u64 {
    g_request += 1;  // token 0 is never issued (0 = post failed)
    var loop_i32: i32 = 0;
    if looping { loop_i32 = 1; }
    if eng_audio_device_play_clip(dev, g_request, clip, gain, pitch,
                                  loop_i32, spatial_id) != 0 {
        return 0;
    }
    return g_request;
}

/// Post a STOP for a voice handle (a DeviceEvent.VoicePlayed's
/// `voice`): the worker stops it on the audio thread, and its spatial
/// binding releases with it (the worker's one-shot cleanup). A
/// foreign/dead voice is swallowed there (the result-swallowing
/// convention) — the post itself is what this reports. false = dead
/// device or the ring is full.
/// Example:
///     let dev = audio::device_init_silent(0, 0);
///     audio::device_start(dev);
///     let clip = audio::clip_load("assets/hit.wav", 0, 0);
///     let tok = audio::play_clip(dev, clip, 1.0, 1.0, false, 0);
///     match audio::poll_event(dev) {
///         VoicePlayed ev => { if ev.request == tok { audio::stop_voice(dev, ev.voice); } },
///         _ => {},
///     }
///     audio::device_uninit(dev);
///     audio::clip_free(clip);
fn stop_voice(dev: u64, voice: u64) -> bool {
    return eng_audio_device_stop_voice(dev, voice) == 0;
}

/// Queue game-produced PCM (a decoded Ambisonic bed, a reverb tail) on
/// one of the device's 2 lanes. `stereo` is planar, all L then all R
/// (reverb_decode_ex's output), at the device rate, and is copied. A
/// lane plays its blocks back to back; lanes sum over the mix under the
/// master gain (no bus, no spatialization). false = refused whole (dead
/// device, bad lane/length, or no room).
/// Example:
///     let dev = audio::device_init_silent(0, 0);
///     var decoded: f32[2048] = [0.0; 2048];
///     if audio::device_pcm_queued(dev, 0) < 4096 {
///         audio::device_push_pcm(dev, 0, decoded);
///     }
///     audio::device_uninit(dev);
fn device_push_pcm(dev: u64, lane: u32, stereo: const f32[:]) -> bool {
    return eng_audio_device_push_pcm(dev, lane, stereo) == 0;
}

/// Frames queued on a PCM lane and not yet played — pace a continuous
/// source with it so it follows the device clock, not the frame rate.
/// Example:
///     let dev = audio::device_init_silent(0, 0);
///     let queued = audio::device_pcm_queued(dev, 0);
///     audio::device_uninit(dev);
fn device_pcm_queued(dev: u64, lane: u32) -> i32 {
    return eng_audio_device_pcm_queued(dev, lane);
}

/// Whether a voice is still being rendered (the clip-free gate): 1 =
/// active, 0 = finished naturally (ran past its buffer), negative =
/// the handle no longer resolves (stopped, recycled, or dead —
/// eng_mix_source_active's bad-arg). The mix pass guards finished/
/// stopped voices out BEFORE reading their samples, so a voice that
/// answers <= 0 will never touch its clip's buffer again: the clip may
/// be freed (the eng_mix contract — "the buffer must outlive every
/// voice playing it"). A stale 1 is harmless (re-poll next frame); a
/// stale 0 cannot exist (the flag is set only after the last read).
/// Cross-thread like the device's other readouts: the mix pass
/// publishes finished/in_use on the audio thread.
/// Example:
///     let dev = audio::device_init_silent(0, 0);
///     audio::device_start(dev);
///     let clip = audio::clip_load("assets/hit.wav", 0, 0);
///     let tok = audio::play_clip(dev, clip, 1.0, 1.0, false, 0);
///     match audio::poll_event(dev) {
///         VoicePlayed ev => {
///             if ev.request == tok && audio::voice_active(dev, ev.voice) <= 0 {
///                 audio::clip_free(clip);
///             }
///         },
///         _ => {},
///     }
///     audio::device_uninit(dev);
///     audio::clip_free(clip);  // safe even if already freed
fn voice_active(dev: u64, voice: u64) -> i32 {
    return eng_mix_source_active(device_mixer(dev), voice);
}

/// Poll ONE event from the worker (main thread only — the event ring's
/// single consumer): DeviceEvent.None when the queue is empty or the
/// handle is dead. Never waits, never blocks — call it once per frame
/// after the game's pump; the ring drops newest under overflow, so a
/// slow drainer loses events by design (bounded queues, R-AUDIO-13).
/// Example:
///     let dev = audio::device_init_silent(0, 0);
///     let ev = audio::poll_event(dev);   // None until the worker pushes
///     audio::device_uninit(dev);
fn poll_event(dev: u64) -> DeviceEvent {
    var raw = EngDeviceEventRaw { .. };
    if eng_audio_device_poll_event(dev, raw) != 1 { return DeviceEvent.None; }
    return device_event_of(raw);
}

/// Fire an entity's animation marker on the audio side: play the
/// registry entry's clip as a one-shot through `dev`, spatialized to
/// that entry's source (the source's state is the bound voice's
/// control surface). The marker DRAIN stays in game code — the
/// 03_anim pattern: scene::event_drain_kind(EV_ANIM_MARKER) ->
/// audio::trigger_marker per event (anim stays pure; audio never
/// reads the scene event queue). false = no registry entry for the
/// entity, the entry has no clip, the entity or device is dead, or
/// the post failed.
/// Example:
///     let dev = audio::device_init_silent(0, 0);
///     let clip = audio::clip_load("assets/hit.wav", 0, 0);
///     var e = scene::entity_new();
///     audio::source_bind(e, clip);
///     audio::trigger_marker(dev, e);
fn trigger_marker(dev: u64, entity: u32) -> bool {
    registry_sweep();
    if !scene::entity_valid(entity) { return false; }
    for i in 0..32 {
        if g_src_handle[i] != 0 && g_src_entity[i] == entity {
            if g_src_clip[i] == 0 { return false; }
            return play_clip(dev, g_src_clip[i], 1.0, 1.0, false,
                             g_src_handle[i]) != 0;
        }
    }
    return false;
}

// === Mixer control (M9-T6) =================================================

/// One device mixer's control surface (R-AUDIO-10's editor view):
/// master + the sub-buses (1..7) + the two counters. A batch read —
/// the individual fields may straddle a command apply (the device's
/// read-only-inspection note is the contract); a dead handle reads
/// all-zero. The `bus_*` arrays index by bus (index 0 is unused — bus 0
/// is the master, whose state rides the dedicated fields).
struct MixerState {
    master_gain:    f32     = 0.0,
    master_mute:    bool    = false,
    bus_gain:       f32[8]  = [0.0; 8],
    bus_mute:       bool[8] = [false; 8],
    bus_solo:       bool[8] = [false; 8],
    active_sources: u32     = 0,
    underruns:      u32     = 0,
}

/// Read the device's mixer control surface. Writes go through the
/// device_set_* fns below (the command ring — eng_audio_device.h's
/// threading note: the mixer is read-only from outside the audio
/// thread).
/// Example:
///     let dev = audio::device_init_silent(0, 0);
///     let st = audio::mixer_state(dev);
///     print("master ", st.master_gain);
fn mixer_state(dev: u64) -> MixerState {
    var st = MixerState { .. };
    let mixer = eng_audio_device_mixer(dev);
    if mixer == 0 { return st; }
    var g: f32 = 0.0;
    var v: i32 = 0;
    if eng_mix_get_master_gain(mixer, g) == 0 { st.master_gain = g; }
    if eng_mix_get_master_mute(mixer, v) == 0 { st.master_mute = v != 0; }
    for i in 1..8 {
        g = 0.0;
        if eng_mix_get_bus_gain(mixer, i as u32, g) == 0 {
            st.bus_gain[i] = g;
        }
        v = 0;
        if eng_mix_get_bus_mute(mixer, i as u32, v) == 0 {
            st.bus_mute[i] = v != 0;
        }
        v = 0;
        if eng_mix_get_bus_solo(mixer, i as u32, v) == 0 {
            st.bus_solo[i] = v != 0;
        }
    }
    st.active_sources = eng_mix_active_sources(mixer);
    st.underruns = eng_mix_underruns(mixer);
    return st;
}

/// Post a master-gain write (the command ring; applied on the audio
/// thread's next callback — post while stopped and it waits for the
/// first one). Gain semantics are eng_mix's (negative clamps to 0).
/// false = dead handle or the ring is full (retry or drop; never
/// blocks). The readback: mixer_state.
/// Example:
///     let dev = audio::device_init_silent(0, 0);
///     audio::device_set_master_gain(dev, 0.5);
fn device_set_master_gain(dev: u64, gain: f32) -> bool {
    return eng_audio_device_set_master_gain(dev, gain) == 0;
}

/// Post a master-mute write. Same statuses as device_set_master_gain.
/// Example:
///     let dev = audio::device_init_silent(0, 0);
///     audio::device_set_master_mute(dev, true);
fn device_set_master_mute(dev: u64, muted: bool) -> bool {
    let v: i32 = if muted { 1 } else { 0 };
    return eng_audio_device_set_master_mute(dev, v) == 0;
}

/// Post a sub-bus gain write (bus 1..7; bus 0 is the master — the
/// master functions' job — and any other index fails at post time).
/// Same statuses as device_set_master_gain.
/// Example:
///     let dev = audio::device_init_silent(0, 0);
///     audio::device_set_bus_gain(dev, 2, 0.25);
fn device_set_bus_gain(dev: u64, bus: u32, gain: f32) -> bool {
    return eng_audio_device_set_bus_gain(dev, bus, gain) == 0;
}

/// Post a sub-bus mute write (bus 1..7). Same statuses as
/// device_set_master_gain.
/// Example:
///     let dev = audio::device_init_silent(0, 0);
///     audio::device_set_bus_mute(dev, 2, false);
fn device_set_bus_mute(dev: u64, bus: u32, muted: bool) -> bool {
    let v: i32 = if muted { 1 } else { 0 };
    return eng_audio_device_set_bus_mute(dev, bus, v) == 0;
}

/// Post a sub-bus solo write (bus 1..7 — solo does not apply to the
/// master). Solo semantics are eng_mix's: while any sub-bus is soloed,
/// every non-soloed sub-bus is silenced. Same statuses as
/// device_set_master_gain.
/// Example:
///     let dev = audio::device_init_silent(0, 0);
///     audio::device_set_bus_solo(dev, 2, true);
fn device_set_bus_solo(dev: u64, bus: u32, solo: bool) -> bool {
    let v: i32 = if solo { 1 } else { 0 };
    return eng_audio_device_set_bus_solo(dev, bus, v) == 0;
}

/// The device's internal mixer handle (0 = dead handle). READ-ONLY
/// inspection per eng_audio_device.h's threading note — mixer_state
/// batches the panel-facing reads; the raw handle is for advanced
/// per-source inspection (eng_mix's get surface takes it).
/// Example:
///     let dev = audio::device_init_silent(0, 0);
///     let m = audio::device_mixer(dev);
fn device_mixer(dev: u64) -> u64 {
    return eng_audio_device_mixer(dev);
}

/// Commands the audio thread has APPLIED since init (atomic — poll it
/// to learn when a posted write landed: post, spin until this advances,
/// then read the surface back; the device's liveness signal for tests
/// and diagnostics).
/// Example:
///     let dev = audio::device_init_silent(0, 0);
///     let n = audio::device_commands_applied(dev);
fn device_commands_applied(dev: u64) -> u64 {
    return eng_audio_device_commands_applied(dev);
}

// === Raw shim layer (private) ==================================================

// Mirrors C's EngAudioDirectOutputs field-for-field, padding-free
// (6 floats, 24 bytes — all f32).
struct EngAudioDirectRaw {
    occlusion:            f32    = 0.0,
    distance_attenuation: f32    = 0.0,
    air_absorption:       f32[3] = [0.0; 3],
    directivity:          f32    = 0.0,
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

// private: the layout mirror of eng_audio_sim_params (eng_audio.h) —
// nine plain values, f32s first, padding-free 36 bytes (the shim
// _Static_asserts the size; test_audio_spike pins the layout). The
// defaults match eng_audio_sim_params_init's, and so does the public
// SimParams below.
struct EngAudioSimParamsRaw {
    max_duration:              f32 = 2.0,   // s (> 0)
    irradiance_min_distance:   f32 = 1.0,   // m (>= 0)
    max_order:                 i32 = 1,     // (>= 0, <= 4)
    max_num_sources:           i32 = 32,    // (>= 1)
    max_num_rays:              i32 = 100,   // (>= 1)
    num_diffuse_samples:       i32 = 8,     // (>= 0)
    max_num_occlusion_samples: i32 = 16,    // (>= 1)
    ray_batch_size:            i32 = 32,    // (>= 1)
    num_bounces:               i32 = 8,     // (>= 0)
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
extern fn eng_audio_mesh_release(mesh: u64) = "eng_audio_mesh_release";
extern fn eng_audio_scene_commit(scene: u64) = "eng_audio_scene_commit";
extern fn eng_audio_scene_destroy(scene: u64) = "eng_audio_scene_destroy";
extern fn eng_audio_sim_create(ctx: u64, scene: u64, num_threads: i32) -> u64
    = "eng_audio_sim_create";
extern fn eng_audio_sim_create_ex(ctx: u64, scene: u64, num_threads: i32,
                                  params: const EngAudioSimParamsRaw&) -> u64
    = "eng_audio_sim_create_ex";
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
                                  directivity:    f32, occlusion: f32,
                                  flags:          u32, input: const f32[:],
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
extern fn eng_audio_reverb_decode_ex(rev: u64, input_amb: const f32[:],
                                     output: f32[:], orientation: const f32[:]) -> u64
    = "eng_audio_reverb_decode_ex";
extern fn eng_audio_ambisonic_convert(ctx: u64, format_in: i32,
                                      format_out: i32, num_channels: i32,
                                      input: const f32[:], output: f32[:]) -> i32
    = "eng_audio_ambisonic_convert";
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

// Mirrors C's eng_audio_reflections_bake_params (eng_audio.h): 7 f32 +
// endpoint[4] + 8 i32 + u32 — 64 bytes, padding-free (the shim
// _Static_asserts the size; test_audio_spike pins every offset). The
// defaults match eng_audio_reflections_bake_params_init.
struct EngAudioReflectionsBakeParamsRaw {
    simulated_duration:      f32    = 2.0,   // s (> 0)
    saved_duration:          f32    = 2.0,   // s (> 0, <= simulated)
    irradiance_min_distance: f32    = 1.0,   // m (>= 0)
    endpoint:                f32[4] = [0.0; 4],  // center(3) + radius —
                                                 // Static* only (radius > 0)
    order:                   i32    = 1,     // (0..4)
    num_rays:                i32    = 32,    // (>= 1)
    num_diffuse_samples:     i32    = 4,     // (>= 0)
    num_bounces:             i32    = 4,     // (>= 0)
    ray_batch_size:          i32    = 32,    // (>= 1)
    bake_batch_size:         i32    = 4,     // (>= 1)
    num_threads:             i32    = 1,     // (>= 0; 0 = 1)
    variation:               i32    = 0,     // ENG_AUDIO_BAKE_VARIATION_*
    bake_flags:              u32    = 1,     // ENG_AUDIO_BAKE_FLAGS_* (nonzero)
}

// Mirrors C's eng_audio_path_bake_params (eng_audio.h): 4 f32 + 2 i32 —
// 24 bytes, padding-free. The defaults match
// eng_audio_path_bake_params_init.
struct EngAudioPathBakeParamsRaw {
    radius:      f32 = 0.5,    // m (> 0)
    threshold:   f32 = 0.5,    // ([0, 1])
    vis_range:   f32 = 10.0,   // m (> 0)
    path_range:  f32 = 10.0,   // m (> 0)
    num_samples: i32 = 2,      // (>= 1)
    num_threads: i32 = 1,      // (>= 0; 0 = 1)
}

extern fn eng_audio_probe_batch_generate(batch: u64, scene: u64,
                                         bounds_min: const f32[:],
                                         bounds_max: const f32[:],
                                         spacing: f32, height: f32) -> u64
    = "eng_audio_probe_batch_generate";
extern fn eng_audio_bake_reflections(batch: u64, scene: u64,
                                     params: const EngAudioReflectionsBakeParamsRaw&) -> u64
    = "eng_audio_bake_reflections";
extern fn eng_audio_bake_pathing(batch: u64, scene: u64,
                                 params: const EngAudioPathBakeParamsRaw&) -> u64
    = "eng_audio_bake_pathing";
extern fn eng_audio_bake_progress(batch: u64) -> f32
    = "eng_audio_bake_progress";
extern fn eng_audio_bake_cancel(ctx: u64) -> u64
    = "eng_audio_bake_cancel";
extern fn eng_audio_bake_save_ex(batch: u64, hash_scene: u64,
                                 hash_material: u64, hash_settings: u64,
                                 out: u8[:]) -> u64
    = "eng_audio_bake_save_ex";
extern fn eng_audio_bake_get_hashes(batch: u64, out_scene: u64&,
                                    out_material: u64&,
                                    out_settings: u64&)
    = "eng_audio_bake_get_hashes";
// === Spatial core plumbing (private) ============================================

// Mirrors C's EngSpatialListenerState: 4 x vec3 f32, 48 bytes,
// padding-free (eng_spatial.h).
struct EngSpatialListenerRaw {
    pos:     f32[3] = [0.0; 3],
    forward: f32[3] = [0.0; 3],
    up:      f32[3] = [0.0; 3],
    vel:     f32[3] = [0.0; 3],
}

// Mirrors C's EngSpatialSourceState: 16 f32 + the u8 mode/enabled tail.
// C's struct is 68 bytes (alignment-4 trailing pad after the u8 pair,
// and eng_spatial_source_get copies the WHOLE struct), while Goose
// structs are PACKED (DESIGN §6.2) — so the mirror carries the two pad
// bytes explicitly; a 66-byte mirror would overflow C's write by 2.
// test/unit/225_audio_spatial proves the packing empirically (the
// mode/enabled u8 round-trip).
struct EngSpatialSourceRaw {
    pos:          f32[3] = [0.0; 3],
    vel:          f32[3] = [0.0; 3],
    fwd:          f32[3] = [0.0; 3],
    gain:         f32    = 0.0,
    pitch:        f32    = 0.0,
    inner_angle:  f32    = 0.0,
    outer_angle:  f32    = 0.0,
    outer_gain:   f32    = 0.0,
    min_distance: f32    = 0.0,
    max_distance: f32    = 0.0,
    mode:         u8     = 0,
    enabled:      u8     = 0,
    pad0:         u8     = 0, // C trailing pad — the mirror must be 68 bytes
    pad1:         u8     = 0,
}

// The registry: parallel fixed arrays (the scene arena's shape, DESIGN
// §10.2), capped at ENG_SPATIAL_MAX_SOURCES = 32 — the native pool size
// (an entry is occupied when its handle is nonzero; entity 0 = none).
// g_src_clip carries the entry's default clip for trigger_marker (0 =
// none). Every public registry entry point sweeps dead entities FIRST
// (registry_sweep), so the registry never holds a stale one: the sweep
// IS the generation validation the native handles lack (eng_spatial.h —
// "the Goose-side registry owns entity/generation validation,
// R-AUDIO-2").
var g_src_entity: u32[32] = [0; 32];
var g_src_handle: u64[32] = [0; 32];
var g_src_clip:   u64[32] = [0; 32];

// private: destroy + clear every entry whose entity died. After it,
// every entry's entity is live and every dead entity's source is gone —
// a cached handle dies with its entity (source_owned then refuses it).
fn registry_sweep() {
    for i in 0..32 {
        if g_src_handle[i] != 0 && !scene::entity_valid(g_src_entity[i]) {
            eng_spatial_source_destroy(g_src_handle[i]);
            g_src_handle[i] = 0;
            g_src_entity[i] = 0;
            g_src_clip[i] = 0;
        }
    }
}

// private: registry membership — the handle must belong to a live
// entry (dead-entity entries are already swept; foreign handles never
// resolve).
fn source_owned(h: u64) -> bool {
    if h == 0 { return false; }
    for i in 0..32 {
        if g_src_handle[i] == h { return true; }
    }
    return false;
}

// private: AudioSourceState -> the native mirror (the u8 fields go
// through explicit branches — no bool/int casts across the boundary).
fn source_raw_of(s: AudioSourceState) -> EngSpatialSourceRaw {
    var r = EngSpatialSourceRaw { .. };
    r.pos[0] = s.pos.x;
    r.pos[1] = s.pos.y;
    r.pos[2] = s.pos.z;
    r.vel[0] = s.vel.x;
    r.vel[1] = s.vel.y;
    r.vel[2] = s.vel.z;
    r.fwd[0] = s.fwd.x;
    r.fwd[1] = s.fwd.y;
    r.fwd[2] = s.fwd.z;
    r.gain = s.gain;
    r.pitch = s.pitch;
    r.inner_angle = s.inner_angle;
    r.outer_angle = s.outer_angle;
    r.outer_gain = s.outer_gain;
    r.min_distance = s.min_distance;
    r.max_distance = s.max_distance;
    r.mode = 0;
    if s.mode == MODE_2D { r.mode = 1; }
    r.enabled = 0;
    if s.enabled { r.enabled = 1; }
    return r;
}

// private: the native mirror -> AudioSourceState (a zeroed mirror —
// the not-in-registry readout — yields the zero-filled safe state).
fn source_of_raw(r: EngSpatialSourceRaw) -> AudioSourceState {
    var s = AudioSourceState { .. };
    s.pos = vec3<f32> { r.pos[0], r.pos[1], r.pos[2] };
    s.vel = vec3<f32> { r.vel[0], r.vel[1], r.vel[2] };
    s.fwd = vec3<f32> { r.fwd[0], r.fwd[1], r.fwd[2] };
    s.gain = r.gain;
    s.pitch = r.pitch;
    s.inner_angle = r.inner_angle;
    s.outer_angle = r.outer_angle;
    s.outer_gain = r.outer_gain;
    s.min_distance = r.min_distance;
    s.max_distance = r.max_distance;
    s.mode = MODE_3D;
    if r.mode != 0 { s.mode = MODE_2D; }
    s.enabled = r.enabled != 0;
    return s;
}

// private: the cross product (the stdlib has none — ADR-15 §4's
// right-handed basis needs exactly one: up = right x forward).
fn cross3(a: vec3<f64>, b: vec3<f64>) -> vec3<f64> {
    return vec3<f64> {
        a.y * b.z - a.z * b.y,
        a.z * b.x - a.x * b.z,
        a.x * b.y - a.y * b.x,
    };
}

// private: the engine's f64 scene/camera space into the spatial core's
// f32 state (the same cast to_sim does for phonon's sim space — kept
// separate so the spatial core never reads as "phonon's space").
fn to_f32(v: vec3<f64>) -> vec3<f32> {
    return vec3<f32> { v.x as f32, v.y as f32, v.z as f32 };
}

extern fn eng_spatial_listener_create() -> u64 = "eng_spatial_listener_create";
extern fn eng_spatial_listener_destroy(listener: u64)
    = "eng_spatial_listener_destroy";
extern fn eng_spatial_listener_set(listener: u64,
                                   state: const EngSpatialListenerRaw&) -> i32
    = "eng_spatial_listener_set";
extern fn eng_spatial_listener_get(listener: u64,
                                   out: EngSpatialListenerRaw&) -> i32
    = "eng_spatial_listener_get";
extern fn eng_spatial_set_active_listener(listener: u64) -> i32
    = "eng_spatial_set_active_listener";
extern fn eng_spatial_clear_active_listener() = "eng_spatial_clear_active_listener";
extern fn eng_spatial_active_listener() -> u64 = "eng_spatial_active_listener";
extern fn eng_spatial_source_create() -> u64 = "eng_spatial_source_create";
extern fn eng_spatial_source_destroy(source: u64)
    = "eng_spatial_source_destroy";
extern fn eng_spatial_source_set(source: u64,
                                 state: const EngSpatialSourceRaw&) -> i32
    = "eng_spatial_source_set";
extern fn eng_spatial_source_get(source: u64,
                                 out: EngSpatialSourceRaw&) -> i32
    = "eng_spatial_source_get";
extern fn eng_spatial_set_output_mode(mode: i32) = "eng_spatial_set_output_mode";
extern fn eng_spatial_output_mode() -> i32 = "eng_spatial_output_mode";

// === Device playback plumbing (private) =========================================

// Mirrors C's eng_audio_device_event: 2 x u32 + 2 x u64 = 24 bytes,
// padding-free. C's first field is named `type` — a Goose reserved
// word — so the mirror renames it `kind` (FFI marshals by ABI/field
// position, not by name; engine.goose's EngEventRaw does the same for
// the shim's window event).
struct EngDeviceEventRaw {
    kind:  u32 = 0,
    value: u32 = 0,
    a:     u64 = 0,
    b:     u64 = 0,
}

// private: ENG_AUDIO_DEVICE_EVENT_* (eng_audio_device.h) — the decoded
// DeviceEvent hides these from the game.
const EVT_UNDERRUN:     u32 = 1;
const EVT_VOICE_PLAYED: u32 = 2;
const EVT_NOTIFICATION: u32 = 3;

// private: play_clip's request-token counter (VOICE_PLAYED echoes the
// token in `a`; the game correlates play -> voice without shared
// memory). Incremented BEFORE each post, so a failed post consumes its
// token — 0 is never issued (0 = post failed).
var g_request: u64 = 0;

// private: the raw ring event -> DeviceEvent (an unknown type reads as
// None — the decode never invents a variant).
fn device_event_of(raw: EngDeviceEventRaw) -> DeviceEvent {
    match raw.kind {
        EVT_VOICE_PLAYED =>
            DeviceEvent.VoicePlayed { request: raw.a, voice: raw.b },
        EVT_UNDERRUN => DeviceEvent.Underrun { count: raw.value },
        EVT_NOTIFICATION => DeviceEvent.Notification { code: raw.value },
        _ => DeviceEvent.None,
    }
}

extern fn eng_audio_device_init(sample_rate: i32, frame_size: i32) -> u64
    = "eng_audio_device_init";
extern fn eng_audio_device_init_null(sample_rate: i32, frame_size: i32) -> u64
    = "eng_audio_device_init_null";
extern fn eng_audio_device_start(dev: u64) -> i32 = "eng_audio_device_start";
extern fn eng_audio_device_stop(dev: u64) -> i32 = "eng_audio_device_stop";
extern fn eng_audio_device_uninit(dev: u64) = "eng_audio_device_uninit";
extern fn eng_audio_device_backend(dev: u64) -> i32
    = "eng_audio_device_backend";
// The status readout (M9-T6's panel): state + geometry + the two
// monotonic counters. eng_audio_device_fallback_reason is deliberately
// NOT bound — a const char* return has no Goose extern shape (std's os
// module uses out-params; no engine extern returns a string); the
// reason is logged at init (R-AUDIO-13's explicit error) and the panel
// shows the degraded state via device_backend.
extern fn eng_audio_device_state(dev: u64) -> i32
    = "eng_audio_device_state";
extern fn eng_audio_device_sample_rate(dev: u64) -> i32
    = "eng_audio_device_sample_rate";
extern fn eng_audio_device_channels(dev: u64) -> i32
    = "eng_audio_device_channels";
extern fn eng_audio_device_frame_size(dev: u64) -> i32
    = "eng_audio_device_frame_size";
extern fn eng_audio_device_frames_rendered(dev: u64) -> u64
    = "eng_audio_device_frames_rendered";
extern fn eng_audio_device_events_dropped(dev: u64) -> u64
    = "eng_audio_device_events_dropped";
extern fn eng_audio_device_attach_spatial(dev: u64) -> i32
    = "eng_audio_device_attach_spatial";
extern fn eng_audio_device_spatial_attached(dev: u64) -> i32
    = "eng_audio_device_spatial_attached";
extern fn eng_spatial_phonon_ctx() -> u64 = "eng_spatial_phonon_ctx";
extern fn eng_audio_device_play_clip(dev: u64, request: u64, clip: u64,
                                     gain: f32, pitch: f32, looping: i32,
                                     spatial: u64) -> i32
    = "eng_audio_device_play_clip";
extern fn eng_audio_device_stop_voice(dev: u64, voice: u64) -> i32
    = "eng_audio_device_stop_voice";
extern fn eng_audio_device_push_pcm(dev: u64, lane: u32,
                                     stereo: const f32[:]) -> i32
    = "eng_audio_device_push_pcm";
extern fn eng_audio_device_pcm_queued(dev: u64, lane: u32) -> i32
    = "eng_audio_device_pcm_queued";
extern fn eng_audio_device_poll_event(dev: u64,
                                      out: EngDeviceEventRaw&) -> i32
    = "eng_audio_device_poll_event";
// Mixer control (M9-T6): the flat scalar write wrappers (the bus range
// rule lives in post_command — the ring never swallows a bad index) +
// the read-only inspection surface (eng_audio_device.h's threading
// note: the mixer handle is for reads; writes ride the ring).
extern fn eng_audio_device_set_master_gain(dev: u64, gain: f32) -> i32
    = "eng_audio_device_set_master_gain";
extern fn eng_audio_device_set_master_mute(dev: u64, muted: i32) -> i32
    = "eng_audio_device_set_master_mute";
extern fn eng_audio_device_set_bus_gain(dev: u64, bus: u32, gain: f32) -> i32
    = "eng_audio_device_set_bus_gain";
extern fn eng_audio_device_set_bus_mute(dev: u64, bus: u32, muted: i32) -> i32
    = "eng_audio_device_set_bus_mute";
extern fn eng_audio_device_set_bus_solo(dev: u64, bus: u32, solo: i32) -> i32
    = "eng_audio_device_set_bus_solo";
extern fn eng_audio_device_mixer(dev: u64) -> u64 = "eng_audio_device_mixer";
extern fn eng_audio_device_commands_applied(dev: u64) -> u64
    = "eng_audio_device_commands_applied";
// eng_mix's read surface on the device's internal mixer (ENG_MIX_OK 0;
// the counters are the mixer's own — single-word reads converge per the
// device's threading note). The underrun RESET is deliberately not
// bound: it has no command-ring path and its read-modify-write races
// the audio thread's increment (the monotonic event count covers the
// display use).
extern fn eng_mix_get_master_gain(mixer: u64, out: f32&) -> i32
    = "eng_mix_get_master_gain";
extern fn eng_mix_get_master_mute(mixer: u64, out: i32&) -> i32
    = "eng_mix_get_master_mute";
extern fn eng_mix_get_bus_gain(mixer: u64, bus: u32, out: f32&) -> i32
    = "eng_mix_get_bus_gain";
extern fn eng_mix_get_bus_mute(mixer: u64, bus: u32, out: i32&) -> i32
    = "eng_mix_get_bus_mute";
extern fn eng_mix_get_bus_solo(mixer: u64, bus: u32, out: i32&) -> i32
    = "eng_mix_get_bus_solo";
extern fn eng_mix_active_sources(mixer: u64) -> u32 = "eng_mix_active_sources";
// The clip-free gate (M9-T6 c4): 1 active / 0 finished / negative bad-arg.
extern fn eng_mix_source_active(mixer: u64, source: u64) -> i32
    = "eng_mix_source_active";
extern fn eng_mix_underruns(mixer: u64) -> u32 = "eng_mix_underruns";
extern fn eng_clip_load_str(path: const u8[:], channels: u32,
                            sample_rate: u32) -> u64 = "eng_clip_load_str";
extern fn eng_clip_free(clip: u64) -> i32 = "eng_clip_free";
