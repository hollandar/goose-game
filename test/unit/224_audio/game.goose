// M9-T1 unit: the audio module's surface + degradation contract
// (R-AUDIO-1/4/5/6/7/13, ADR-15). The native spike (test/native/
// test_audio_spike.c) is phonon's numerical gate; this proves the GOOSE
// surface above it — slice marshaling, descriptor flattening, Raw
// mirror readouts, status-enum mapping — on whichever backend compiled
// in. Backend-conditional assertions, IDENTICAL stdout on both shapes
// (one expected.txt):
//   A. pure surface: name, material flattening, to_sim, apply flags,
//      the bake-command hashes (deterministic + sensitive, pure Goose).
//   B. phonon: the spike's fixture through the module — binary
//      occlusion (wall 0.0 / clear 1.0, exact), attenuation
//      monotonicity, the IR shape (4ch x 96000), reverb render +
//      decode, fresh-instance gain exactness (occluded -> silence,
//      clear -> unity first sample), L > R panning with bit-identical
//      double renders, the bake round-trip + version gate, the
//      bake commands: probe generation, both bakers, progress, the
//      hash triple's round-trip, stale-bake detection, and the runtime
//      combination (baked attached: dynamic occlusion exact, IR +
//      render valid).
//   C. fallback (no phonon: fresh clone, machines that never ran
//      tools/fetch_audio.py): every create refused (0), every render
//      NoBackend, readouts zero-filled — R-AUDIO-13's explicit
//      degradation; nothing crashes.
//
// Pure CPU + headless: no device, no display. Deterministic stdout vs.
// expected.txt (tools/run_tests.py).
import engine from "../../..";
import engine.audio;
import engine.scene;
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

fn bytes_eq(a: const u8[:], b: const u8[:], n: i64) -> bool {
    if a.len < n || b.len < n { return false; }
    var i: i64 = 0;
    while i < n {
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

    // M9-T5 c4: the bake commands over the module surface (R-AUDIO-7):
    // probe generation from the scene, both bakers (the spike's small
    // budgets — the full refusal batteries live in the C spike),
    // progress, the hash triple's round-trip, and stale detection.
    var gbatch = audio::probe_batch_create(ctx);
    check("probe_batch_create (generate)", gbatch != 0);
    var gen = audio::probe_generate(gbatch, scene,
                                    vec3<f32> { -4.0, 0.0, -4.0 },
                                    vec3<f32> { 4.0, 3.0, 4.0 }, 4.0, 1.5);
    check("probe_generate", gen > 0);
    check("generate count", audio::probe_count(gbatch) == gen);
    // Generation refusals ride the surface too (the C spike pins the
    // full battery): an inverted axis is InvalidArg, never clamped.
    check("generate inverted refused",
          audio::probe_generate(gbatch, scene,
                                vec3<f32> { 4.0, 0.0, 4.0 },
                                vec3<f32> { -4.0, 0.0, -4.0 }, 4.0, 1.5) == 0);
    check("generate status", audio::last_status() == audio::Status.InvalidArg);
    audio::probe_commit(gbatch);
    // Reproducibility at the module level: the same grid into a second
    // batch generates the same count (the C spike pins determinism).
    var gbatch2 = audio::probe_batch_create(ctx);
    check("generate reproducible",
          audio::probe_generate(gbatch2, scene,
                                vec3<f32> { -4.0, 0.0, -4.0 },
                                vec3<f32> { 4.0, 3.0, 4.0 }, 4.0, 1.5) == gen);

    // The bakers (synchronous; small budgets keep the test fast under
    // every preset — the spike's calibration).
    var refl_p = audio::ReflectionsBakeParams {
        simulated_duration: 0.5, saved_duration: 0.25,
        num_rays: 16, num_diffuse_samples: 0, num_bounces: 1,
        bake_batch_size: 2, .. };
    check("bake_reflections",
          audio::bake_reflections(gbatch, scene, refl_p) == audio::Status.Ok);
    check("bake progress pinned", audio::bake_progress(gbatch) == 1.0);
    var path_p = audio::PathBakeParams { .. };
    check("bake_pathing",
          audio::bake_pathing(gbatch, scene, path_p) == audio::Status.Ok);
    // Refusals (InvalidArg, never clamped): zero rays, the Dynamic
    // variation on reflections, zero pathing radius.
    var bad = refl_p;
    bad.num_rays = 0;
    check("bake refuses zero rays",
          audio::bake_reflections(gbatch, scene, bad) == audio::Status.InvalidArg);
    bad = refl_p;
    bad.variation = audio::BakeVariation.Dynamic;
    check("bake refuses dynamic reflections",
          audio::bake_reflections(gbatch, scene, bad) == audio::Status.InvalidArg);
    var badp = path_p;
    badp.radius = 0.0;
    check("pathing refuses zero radius",
          audio::bake_pathing(gbatch, scene, badp) == audio::Status.InvalidArg);
    // Cancelling an idle bake is a benign no-op.
    check("bake_cancel idle", audio::bake_cancel(ctx) == audio::Status.Ok);

    // The hash triple (R-AUDIO-7's stale-bake detection): it rides the
    // container, loads back exact, and any provided-hash disagreement
    // flags staleness — a zero never participates.
    var hmat: f32[7] = audio::material_data(audio::Material { .. });
    var hs = audio::BakeHashes {
        scene: audio::bake_hash_scene(),
        material: audio::bake_hash_materials(hmat),
        settings: audio::bake_hash_settings(refl_p, path_p),
    };
    var hblob: u8[32768] = [0; 32768];
    var hn = audio::bake_save_hashes(gbatch, hs, hblob);
    check("bake_save_hashes", hn > 48);
    // Relocation equivalence: the same state re-saved produces the
    // IDENTICAL bytes — the container carries no paths or timestamps, so
    // a relocated project with identical state loads identical data (and
    // a different state is caught by the hash block, below).
    var hblob2: u8[32768] = [0; 32768];
    var hn2 = audio::bake_save_hashes(gbatch, hs, hblob2);
    check("save deterministic", hn == hn2 && bytes_eq(hblob, hblob2, hn as i64));
    var hbatch = audio::bake_load(ctx, hblob);
    check("bake_load hashes", hbatch != 0);
    let hr = audio::bake_hashes(hbatch);
    check("hash round-trip exact",
          hr.scene == hs.scene && hr.material == hs.material
              && hr.settings == hs.settings);
    check("fresh not stale", !audio::bake_is_stale(hbatch, hs));
    var stale = hs;
    stale.scene = hs.scene + 1;
    check("scene change flags stale", audio::bake_is_stale(hbatch, stale));
    var stale2 = hs;
    stale2.settings = hs.settings + 1;
    check("settings change flags stale", audio::bake_is_stale(hbatch, stale2));
    check("zeros never stale",
          !audio::bake_is_stale(hbatch, audio::BakeHashes { .. }));
    // A batch that never rode a container carries zeros: never stale.
    check("unloaded batch never stale", !audio::bake_is_stale(gbatch, hs));

    // M9-T5 c5: the runtime combination (R-AUDIO-7) — baked static
    // propagation attached to the sim (batch2, attached above), dynamic
    // occlusion still exact, moving sources/listeners unaffected. The
    // probe facts this section rides on: the direct path is pure
    // raycasting (the baked field never touches it), and each
    // run_reflections produces ONE consumable IR generation (a re-render
    // of the same generation delivers silence — render once per run).
    audio::source_set(sim, src, vec3<f32> { 0.0, 1.5, -5.0 });
    audio::sim_commit(sim);
    audio::sim_run_direct(sim);
    check("occlusion blocked (baked attached)",
          audio::direct_outputs(sim, src).occlusion == 0.0);
    audio::source_set(sim, src, vec3<f32> { 0.0, 1.5, 5.0 });
    audio::sim_commit(sim);
    audio::sim_run_direct(sim);
    check("occlusion clear (baked attached)",
          audio::direct_outputs(sim, src).occlusion == 1.0);
    // Moving the listener: the readout stays valid (the occlusion
    // golden depends on the geometry; the move itself is a smoke).
    audio::set_listener(sim, audio::Listener {
        pos: vec3<f32> { 2.0, 1.5, 0.0 }, .. });
    audio::sim_commit(sim);
    audio::sim_run_direct(sim);
    var moved = audio::direct_outputs(sim, src);
    check("listener move readout valid",
          moved.occlusion >= 0.0 && moved.occlusion <= 1.0);
    // The reflections path with the baked batch attached: the sim still
    // produces an IR (its own params govern the dimensions — the baked
    // layer never changes the readout), and the render consumes it.
    audio::set_listener(sim, audio::Listener {
        pos: vec3<f32> { 0.0, 1.5, 0.0 }, .. });
    audio::source_set(sim, src, vec3<f32> { 0.0, 1.5, -5.0 });
    audio::sim_commit(sim);
    audio::sim_run_reflections(sim);
    var rro = audio::reflections_outputs(sim, src);
    check("reflections valid (baked attached)", rro.valid);
    check("reflections dims unchanged",
          rro.num_channels == 4 && rro.ir_size == 96000);
    var rev2 = audio::reverb_create(ctx, 48000, 1024, 2.0, 1);
    check("reverb_create (runtime)", rev2 != 0);
    var impulse2: f32[1024] = [0.0; 1024];
    impulse2[0] = 1.0;
    var amb2: f32[4096] = [0.0; 4096];
    check("reverb_render (baked attached)",
          audio::reverb_render(rev2, sim, src, impulse2, amb2)
              == audio::Status.Ok);
    check("reverb energy > 0 (baked attached)",
          energy_at(amb2, 0, 4096) > 0.0);
    audio::reverb_destroy(rev2);

    audio::probe_destroy(gbatch);
    audio::probe_destroy(gbatch2);
    audio::probe_destroy(hbatch);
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
    // M9-T5 c4: the bake command surface degrades explicitly too.
    check("generate refused",
          audio::probe_generate(1, 1, vec3<f32> { -1.0, 0.0, -1.0 },
                                vec3<f32> { 1.0, 1.0, 1.0 }, 1.0, 1.0) == 0);
    check("generate status", audio::last_status() == audio::Status.NoBackend);
    check("bake_reflections NoBackend",
          audio::bake_reflections(1, 1, audio::ReflectionsBakeParams { .. })
              == audio::Status.NoBackend);
    check("bake_pathing NoBackend",
          audio::bake_pathing(1, 1, audio::PathBakeParams { .. })
              == audio::Status.NoBackend);
    check("progress zero", audio::bake_progress(1) == 0.0);
    check("cancel NoBackend", audio::bake_cancel(1) == audio::Status.NoBackend);
    check("bake_save_hashes refused",
          audio::bake_save_hashes(1, audio::BakeHashes { .. }, blob) == 0);
    let hf = audio::bake_hashes(1);
    check("hashes zero-filled",
          hf.scene == 0 && hf.material == 0 && hf.settings == 0);
    check("hashes status", audio::last_status() == audio::Status.NoBackend);
    check("stale never on refused batch",
          !audio::bake_is_stale(1, audio::BakeHashes { scene: 7, .. }));
}

// M9-T6 c1: the mixer control surface (R-AUDIO-10's editor view) —
// device-level and backend-independent, so it runs identically on both
// shapes. The null device makes the timing bounded: the writes ride the
// command ring, the applied counter gates the readback, and the bad bus
// fails at post time (the ring never swallows it).
fn mixer_checks() {
    let dev = audio::device_init_silent(0, 0);
    check("mixer: null device", dev != 0);
    // Defaults: unity master, nothing muted/soloed, no activity yet.
    var st = audio::mixer_state(dev);
    check("mixer: defaults",
          st.master_gain == 1.0 && !st.master_mute
              && st.active_sources == 0 && st.underruns == 0);
    // Bad bus / dead device fail at post time.
    check("mixer: bus 0 refused", !audio::device_set_bus_gain(dev, 0, 0.5));
    check("mixer: bus 8 refused", !audio::device_set_bus_solo(dev, 8, true));
    check("mixer: dead device refused",
          !audio::device_set_master_gain(0, 0.5));
    check("mixer: dead device read zero",
          audio::mixer_state(0).master_gain == 0.0);
    // The five writes post clean...
    let n0 = audio::device_commands_applied(dev);
    check("mixer: writes post",
          audio::device_set_master_gain(dev, 0.5)
              && audio::device_set_master_mute(dev, true)
              && audio::device_set_bus_gain(dev, 3, 0.25)
              && audio::device_set_bus_mute(dev, 5, true)
              && audio::device_set_bus_solo(dev, 2, true));
    audio::device_start(dev);
    // ...wait for the audio thread to apply them (bounded spin — the
    // null backend's first period is ~21 ms; the bound is a backstop).
    var waited: i32 = 0;
    while audio::device_commands_applied(dev) - n0 < 5 && waited < 4000000 {
        waited = waited + 1;
    }
    check("mixer: commands applied",
          audio::device_commands_applied(dev) - n0 >= 5);
    audio::device_stop(dev);
    // ...and all five land (the batch read after the stop).
    st = audio::mixer_state(dev);
    check("mixer: master landed", st.master_gain == 0.5 && st.master_mute);
    check("mixer: buses landed",
          st.bus_gain[3] == 0.25 && st.bus_mute[5] && st.bus_solo[2]
              && !st.bus_solo[3]);
    audio::device_uninit(dev);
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

    // The bake-command hashes (M9-T5 c4, R-AUDIO-7): pure Goose, so
    // they run identically on both shapes — deterministic, and sensitive
    // to every input they claim to cover.
    var refl_a = audio::ReflectionsBakeParams { .. };
    var path_a = audio::PathBakeParams { .. };
    check("settings hash deterministic",
          audio::bake_hash_settings(refl_a, path_a)
              == audio::bake_hash_settings(audio::ReflectionsBakeParams { .. },
                                           audio::PathBakeParams { .. }));
    var refl_b = refl_a;
    refl_b.num_rays = refl_a.num_rays + 1;
    check("settings hash sensitive",
          audio::bake_hash_settings(refl_a, path_a)
              != audio::bake_hash_settings(refl_b, path_a));
    var mats_a: f32[7] = [0.05, 0.03, 0.02, 0.5, 0.3, 0.2, 0.1];
    var mats_b: f32[7] = [0.05, 0.03, 0.02, 0.5, 0.3, 0.2, 0.2];
    check("materials hash deterministic + sensitive",
          audio::bake_hash_materials(mats_a)
              == audio::bake_hash_materials(mats_a)
              && audio::bake_hash_materials(mats_a)
                  != audio::bake_hash_materials(mats_b));
    var sh1 = audio::bake_hash_scene();
    check("scene hash deterministic", sh1 == audio::bake_hash_scene());
    // The scene image covers the registry: a spawned entity changes it,
    // the delete restores it byte-for-byte (save() skips free slots).
    var ent = scene::entity_new();
    check("scene entity created", ent != scene::ENTITY_NONE);
    check("scene hash sensitive to entities", sh1 != audio::bake_hash_scene());
    scene::entity_delete(ent);
    check("scene hash restored", sh1 == audio::bake_hash_scene());

    // B/C. the backend contract — assertions differ, stdout does not.
    // The mixer surface (M9-T6 c1) sits between them: device-level,
    // backend-independent, identical on both shapes.
    mixer_checks();
    if audio::backend() == audio::BACKEND_PHONON {
        phonon_checks();
    } else {
        fallback_checks();
    }
    print("audio ok");
}