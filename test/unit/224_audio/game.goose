// M9-T1 unit: the audio module's surface + degradation contract
// (R-AUDIO-1/4/5/6/7/13, ADR-15). The native spike (test/native/
// test_audio_spike.c) is phonon's numerical gate; this proves the GOOSE
// surface above it — slice marshaling, descriptor flattening, Raw
// mirror readouts, status-enum mapping — on whichever backend compiled
// in. Backend-conditional assertions, IDENTICAL stdout on both shapes
// (one expected.txt):
//   A. pure surface: name, material flattening, to_sim, apply flags.
//   B. phonon: the spike's fixture through the module — binary
//      occlusion (wall 0.0 / clear 1.0, exact), attenuation
//      monotonicity, the IR shape (4ch x 96000), reverb render +
//      decode, fresh-instance gain exactness (occluded -> silence,
//      clear -> unity first sample), L > R panning with bit-identical
//      double renders, and the bake round-trip + version gate.
//   C. fallback (no phonon: fresh clone, machines that never ran
//      tools/fetch_audio.py): every create refused (0), every render
//      NoBackend, readouts zero-filled — R-AUDIO-13's explicit
//      degradation; nothing crashes.
//
// Pure CPU + headless: no device, no display. Deterministic stdout vs.
// expected.txt (tools/run_tests.py).
import engine from "../../..";
import engine.audio;
import vec;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

// Mean-square energy of `num` samples starting at `off` (the spike's
// plane_energy, f64 accumulation).
fn energy_at(buf: const f32[:], off: i64, num: i64) -> f64 {
    var sum: f64 = 0.0;
    var i: i64 = 0;
    while i < num {
        let s = buf[off + i] as f64;
        sum += s * s;
        i += 1;
    }
    return sum / num;
}

fn slices_eq(a: const f32[:], b: const f32[:]) -> bool {
    if a.len != b.len { return false; }
    var i: i64 = 0;
    while i < a.len {
        if a[i] != b[i] { return false; }
        i += 1;
    }
    return true;
}

// The spike's fixture, verbatim: floor quad (y = 0, [-10, 10]^2) +
// two-sided wall at z = -2.5 between the listener (origin, identity
// basis — the Listener defaults) and the source at (0, 1.5, -5).
// Raycast occlusion is binary in phonon, so the occlusion asserts
// below are exact, not tolerance-based.
fn add_fixture(scene: u64) -> u64 {
    var verts: f32[24] = [
        -10.0, 0.0, -10.0,  10.0, 0.0, -10.0,  10.0, 0.0, 10.0,  -10.0, 0.0, 10.0,
        -3.0, 0.0, -2.5,  3.0, 0.0, -2.5,  3.0, 3.0, -2.5,  -3.0, 3.0, -2.5,
    ];
    var tris: i32[18] = [
        0, 1, 2,  0, 2, 3,     // floor (CCW seen from above, +y)
        4, 5, 6,  4, 6, 7,     // wall front (+z, toward the listener)
        6, 5, 4,  7, 6, 4,     // wall back (-z)
    ];
    var ids: i32[6] = [0, 0, 0, 0, 0, 0];
    return audio::mesh_add(scene, verts, tris,
                           audio::material_data(audio::Material { .. }), ids);
}

// The phonon branch: the spike's M9-T1 scenario through the module.
fn phonon_checks() {
    check("version", audio::version() == 0x00040801);
    var ctx = audio::init(48000, 1024);
    check("init", ctx != 0);
    check("status ok after init", audio::last_status() == audio::Status.Ok);

    // Invalid handles are safe no-ops (the eng_jolt_* rule).
    check("scene_create(0) refused", audio::scene_create(0) == 0);
    check("invalid-handle status",
          audio::last_status() == audio::Status.InvalidHandle);

    var scene = audio::scene_create(ctx);
    check("scene_create", scene != 0);
    var mesh = add_fixture(scene);
    check("mesh_add", mesh != 0);
    audio::scene_commit(scene);

    var sim = audio::sim_create(ctx, scene, 1);
    check("sim_create", sim != 0);
    var src = audio::source_create(sim);
    check("source_create", src != 0);
    audio::set_listener(sim, audio::Listener {
        pos: vec3<f32> { 0.0, 1.5, 0.0 }, .. });

    // Occlusion: the wall in the path -> exactly 0.0 (fully occluded;
    // 1 = clear, phonon's convention — ADR-15 §3).
    audio::source_set(sim, src, vec3<f32> { 0.0, 1.5, -5.0 });
    audio::sim_commit(sim);
    audio::sim_run_direct(sim);
    var blocked = audio::direct_outputs(sim, src);
    check("occlusion blocked == 0.0", blocked.occlusion == 0.0);
    check("attenuation in (0, 1]",
          blocked.distance_attenuation > 0.0
              && blocked.distance_attenuation <= 1.0);

    // No geometry in the path -> exactly 1.0 (clear).
    audio::source_set(sim, src, vec3<f32> { 0.0, 1.5, 5.0 });
    audio::sim_commit(sim);
    audio::sim_run_direct(sim);
    check("occlusion clear == 1.0",
          audio::direct_outputs(sim, src).occlusion == 1.0);

    // Distance attenuation is monotonic (2 m closer than 8 m).
    audio::source_set(sim, src, vec3<f32> { 2.0, 1.5, 0.0 });
    audio::sim_commit(sim);
    audio::sim_run_direct(sim);
    var near_d = audio::direct_outputs(sim, src).distance_attenuation;
    audio::source_set(sim, src, vec3<f32> { 8.0, 1.5, 0.0 });
    audio::sim_commit(sim);
    audio::sim_run_direct(sim);
    var far_d = audio::direct_outputs(sim, src).distance_attenuation;
    check("attenuation monotonic", near_d > far_d);

    // Reflections: the IR's shape (order 1 -> 4 channels, 2 s -> 96000).
    audio::source_set(sim, src, vec3<f32> { 0.0, 1.5, -5.0 });
    audio::sim_commit(sim);
    audio::sim_run_reflections(sim);
    var refl = audio::reflections_outputs(sim, src);
    check("reflections valid", refl.valid);
    check("reflections 4 channels", refl.num_channels == 4);
    check("reflections ir_size", refl.ir_size == 96000);

    // Reverb: impulse -> 4 Ambisonics planes -> stereo. (Energy > 0
    // also rules out NaN/inf: a NaN fails every comparison.)
    var rev = audio::reverb_create(ctx, 48000, 1024, 2.0, 1);
    check("reverb_create", rev != 0);
    var impulse: f32[1024] = [0.0; 1024];
    impulse[0] = 1.0;
    var amb: f32[4096] = [0.0; 4096];
    check("reverb_render",
          audio::reverb_render(rev, sim, src, impulse, amb)
              == audio::Status.Ok);
    check("reverb amb energy", energy_at(amb, 0, 4096) > 0.0);
    var stereo: f32[2048] = [0.0; 2048];
    check("reverb_decode",
          audio::reverb_decode(rev, amb, stereo) == audio::Status.Ok);
    audio::reverb_destroy(rev);

    // Deterministic impulse renders: source to the LEFT (-x). Fresh
    // bundles per render — bit-identity is proven across instances
    // (R-AUDIO-15's reproducibility for gameplay readouts).
    var fxa = audio::effects_create(ctx, 48000, 1024);
    var fxb = audio::effects_create(ctx, 48000, 1024);
    check("effects_create", fxa != 0 && fxb != 0);
    var hra: f32[2048] = [0.0; 2048];
    var hrb: f32[2048] = [0.0; 2048];
    check("binaural a",
          audio::render_binaural(fxa, vec3<f32> { -1.0, 0.0, 0.0 }, 1.0,
                                 impulse, hra) == audio::Status.Ok);
    check("binaural b",
          audio::render_binaural(fxb, vec3<f32> { -1.0, 0.0, 0.0 }, 1.0,
                                 impulse, hrb) == audio::Status.Ok);
    check("binaural bit-identical", slices_eq(hra, hrb));
    check("binaural L > R",
          energy_at(hra, 0, 1024) > energy_at(hra, 1024, 1024));

    var sta: f32[2048] = [0.0; 2048];
    var stb: f32[2048] = [0.0; 2048];
    check("stereo a",
          audio::render_stereo(fxa, vec3<f32> { -1.0, 0.0, 0.0 }, 1.0,
                               impulse, sta) == audio::Status.Ok);
    check("stereo b",
          audio::render_stereo(fxb, vec3<f32> { -1.0, 0.0, 0.0 }, 1.0,
                               impulse, stb) == audio::Status.Ok);
    check("stereo bit-identical", slices_eq(sta, stb));
    check("stereo L > R",
          energy_at(sta, 0, 1024) > energy_at(sta, 1024, 1024));

    // Direct gain path (R-AUDIO-6): the bundle's direct effect is
    // untouched by the panning/binaural renders above (separate effect
    // in the bundle), so the first apply scales exactly: occluded ->
    // silence, clear -> unity pass-through on sample 0.
    var d1: f32[1024] = [0.0; 1024];
    check("direct occluded",
          audio::render_direct(fxa, 1.0, vec3<f32> { 1.0, 1.0, 1.0 }, 1.0,
                               0.0, audio::DIRECT_APPLY_OCCLUSION,
                               impulse, d1) == audio::Status.Ok);
    check("direct occluded silence", energy_at(d1, 0, 1024) == 0.0);
    var d2: f32[1024] = [0.0; 1024];
    check("direct clear",
          audio::render_direct(fxb, 1.0, vec3<f32> { 1.0, 1.0, 1.0 }, 1.0,
                               1.0, audio::DIRECT_APPLY_OCCLUSION,
                               impulse, d2) == audio::Status.Ok);
    check("direct clear unity", d2[0] == 1.0);
    audio::effects_destroy(fxa);
    audio::effects_destroy(fxb);

    // Versioned bake: round-trip + the version gate (R-AUDIO-7).
    var batch = audio::probe_batch_create(ctx);
    check("probe_batch_create", batch != 0);
    audio::probe_add(batch, vec3<f32> { 0.0, 1.5, 0.0 }, 0.5);
    audio::probe_add(batch, vec3<f32> { 3.0, 1.5, 0.0 }, 0.5);
    audio::probe_add(batch, vec3<f32> { -3.0, 1.5, 0.0 }, 0.5);
    audio::probe_commit(batch);
    check("probe count 3", audio::probe_count(batch) == 3);
    var blob: u8[1024] = [0; 1024];
    var n = audio::bake_save(batch, blob);
    check("bake_save > header", n > 24);
    var batch2 = audio::bake_load(ctx, blob);
    check("bake_load", batch2 != 0);
    check("bake round-trip", audio::probe_count(batch2) == 3);
    audio::sim_add_baked(sim, batch2);
    // Foreign container revision -> VERSION_MISMATCH, never misread
    // (little-endian: format_version is the u32 at offset 4; the
    // engine's current revision is 2 — M9-T5 c3's hash-block container).
    blob[4] = 3;
    check("bake_load foreign format", audio::bake_load(ctx, blob) == 0);
    check("bake status mismatch",
          audio::last_status() == audio::Status.VersionMismatch);
    blob[4] = 2;
    check("bake_load restored", audio::bake_load(ctx, blob) != 0);
    audio::probe_destroy(batch);
    audio::probe_destroy(batch2);
    audio::scene_destroy(scene);
    audio::shutdown(ctx);
}

// The fallback branch: no phonon compiled in — the explicit
// degradation R-AUDIO-13 requires. Every create refused, every render
// NoBackend, readouts zero-filled; nothing crashes.
fn fallback_checks() {
    check("backend id", audio::backend() == audio::BACKEND_FALLBACK);
    check("fallback version 0", audio::version() == 0);
    check("init refused", audio::init(0, 0) == 0);
    check("init status", audio::last_status() == audio::Status.NoBackend);
    check("init explicit refused", audio::init(48000, 1024) == 0);
    check("scene refused", audio::scene_create(0) == 0);
    check("sim refused", audio::sim_create(0, 0, 1) == 0);
    check("effects refused", audio::effects_create(0, 48000, 1024) == 0);
    check("reverb refused",
          audio::reverb_create(0, 48000, 1024, 2.0, 1) == 0);
    check("batch refused", audio::probe_batch_create(0) == 0);

    var impulse: f32[16] = [0.0; 16];
    impulse[0] = 1.0;
    var out: f32[32] = [0.0; 32];
    check("render_direct NoBackend",
          audio::render_direct(1, 1.0, vec3<f32> { 1.0, 1.0, 1.0 }, 1.0,
                               1.0, audio::DIRECT_APPLY_ALL, impulse, out)
              == audio::Status.NoBackend);
    check("render_stereo NoBackend",
          audio::render_stereo(1, vec3<f32> { 1.0, 0.0, 0.0 }, 1.0,
                               impulse, out) == audio::Status.NoBackend);
    check("render_binaural NoBackend",
          audio::render_binaural(1, vec3<f32> { 1.0, 0.0, 0.0 }, 1.0,
                                 impulse, out) == audio::Status.NoBackend);
    check("direct readout zero-filled",
          audio::direct_outputs(1, 1).occlusion == 0.0);
    check("readout status", audio::last_status() == audio::Status.NoBackend);
    check("reflections readout zero-filled",
          !audio::reflections_outputs(1, 1).valid);
    var blob: u8[64] = [0; 64];
    check("bake_save refused", audio::bake_save(1, blob) == 0);
    check("bake_load refused", audio::bake_load(1, blob) == 0);
}

fn main() {
    // A. the pure surface — identical on every backend.
    print("name ", audio::name());
    var mats: f32[7] = audio::material_data(audio::Material { .. });
    check("material_data layout",
          mats[0] == 0.05 && mats[1] == 0.03 && mats[2] == 0.02
              && mats[3] == 0.5
              && mats[4] == 0.3 && mats[5] == 0.2 && mats[6] == 0.1);
    var p = audio::to_sim(vec3<f64> { 1.5, -2.25, 3.0 });
    check("to_sim f64 -> f32", p.x == 1.5 && p.y == -2.25 && p.z == 3.0);
    print("apply ", audio::DIRECT_APPLY_ALL);
    check("apply flags", audio::DIRECT_APPLY_ALL == 15);

    // B/C. the backend contract — assertions differ, stdout does not.
    if audio::backend() == audio::BACKEND_PHONON {
        phonon_checks();
    } else {
        fallback_checks();
    }
    print("audio ok");
}