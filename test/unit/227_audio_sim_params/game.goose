// M9-T4 c2 unit: the simulation params surface (audio.goose's
// SimParams / sim_create_ex — R-AUDIO-5/6). Three layers: the pure
// defaults pin (the struct literal's field values ARE the ADR-15
// spike constants — backend-independent), the phonon branch's proof
// that the defaults reproduce the occlusion/IR-dimension goldens and
// that custom budgets are honored and refusals bounded, and the
// fallback branch's explicit NoBackend refusal. IDENTICAL stdout on
// both shapes (one expected.txt) — the 224/226 pattern.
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

// The phonon branch: defaults reproduce the goldens end-to-end (the
// wall fixture from 226), custom budgets flow to the readout's
// dimensions, refusals are bounded.
fn phonon_checks() {
    var ctx = audio::init(48000, 1024);
    check("init", ctx != 0);
    var scene = audio::scene_create(ctx);
    check("scene_create", scene != 0);

    // The 226 fixture: the double-sided wall quad at z = -2.5, in the
    // interleaved layout mesh_add_prim consumes.
    var verts: f32[48] = [
        -3.0, 0.0, -2.5,  0.0, 0.0, 1.0,  1.0, 0.0, 0.0,  0.0, 0.0, 0.0,
         3.0, 0.0, -2.5,  0.0, 0.0, 1.0,  1.0, 0.0, 0.0,  1.0, 0.0, 0.0,
         3.0, 3.0, -2.5,  0.0, 0.0, 1.0,  1.0, 0.0, 0.0,  1.0, 1.0, 0.0,
        -3.0, 3.0, -2.5,  0.0, 0.0, 1.0,  1.0, 0.0, 0.0,  0.0, 1.0, 0.0,
    ];
    var idx: u32[12] = [0, 1, 2, 0, 2, 3,  2, 1, 0, 3, 2, 0];
    var mats: f32[7] = audio::material_data(audio::Material { .. });
    var mesh = audio::mesh_add_prim(scene, verts, idx, mats);
    check("mesh_add_prim", mesh != 0);
    audio::scene_commit(scene);

    // A. the DEFAULT params: sim_create_ex(.., SimParams { .. }) is
    // sim_create's exact path — the occlusion goldens (binary raycast:
    // exactly 0.0 blocked, exactly 1.0 clear) and the IR dimensions
    // ((order+1)^2 = 4 channels, 2.0 s * 48000 = 96000 samples) must
    // reproduce the pre-parameterization simulator byte-for-byte.
    var sim_d = audio::sim_create_ex(ctx, scene, 1, audio::SimParams { .. });
    check("sim_create_ex defaults", sim_d != 0);
    var src_d = audio::source_create(sim_d);
    check("source_create", src_d != 0);
    audio::set_listener(sim_d, audio::Listener {
        pos: vec3<f32> { 0.0, 1.5, 0.0 }, .. });

    audio::source_set(sim_d, src_d, vec3<f32> { 0.0, 1.5, -5.0 });
    audio::sim_commit(sim_d);
    audio::sim_run_direct(sim_d);
    check("defaults: occlusion blocked == 0.0",
          audio::direct_outputs(sim_d, src_d).occlusion == 0.0);
    audio::source_set(sim_d, src_d, vec3<f32> { 0.0, 1.5, 5.0 });
    audio::sim_commit(sim_d);
    audio::sim_run_direct(sim_d);
    check("defaults: occlusion clear == 1.0",
          audio::direct_outputs(sim_d, src_d).occlusion == 1.0);
    var rd = audio::reflections_outputs(sim_d, src_d);
    check("defaults: IR channels == 4", rd.num_channels == 4);
    check("defaults: ir_size == 96000", rd.ir_size == 96000);

    // B. CUSTOM budgets: a 1 s window, order 0, fewer rays. The binary
    // raycast occlusion is IR-budget-independent (still exactly 0.0),
    // and the readout's dimensions follow the custom params
    // ((0+1)^2 = 1 channel, 1.0 s * 48000 = 48000 samples).
    var sim_c = audio::sim_create_ex(ctx, scene, 1,
                  audio::SimParams {
                      max_duration: 1.0, max_order: 0,
                      max_num_rays: 32, num_bounces: 4, .. });
    check("sim_create_ex custom", sim_c != 0);
    var src_c = audio::source_create(sim_c);
    check("custom source_create", src_c != 0);
    audio::set_listener(sim_c, audio::Listener {
        pos: vec3<f32> { 0.0, 1.5, 0.0 }, .. });
    audio::source_set(sim_c, src_c, vec3<f32> { 0.0, 1.5, -5.0 });
    audio::sim_commit(sim_c);
    audio::sim_run_direct(sim_c);
    check("custom: occlusion blocked == 0.0",
          audio::direct_outputs(sim_c, src_c).occlusion == 0.0);
    var rc = audio::reflections_outputs(sim_c, src_c);
    check("custom: IR channels == 1", rc.num_channels == 1);
    check("custom: ir_size == 48000", rc.ir_size == 48000);

    // C. refusals (the shim refuses, never clamps): each out-of-range
    // field -> 0 + InvalidArg.
    check("refuse: max_duration <= 0",
          audio::sim_create_ex(ctx, scene, 1,
                audio::SimParams { max_duration: -1.0, .. }) == 0);
    check("refuse status: duration",
          audio::last_status() == audio::Status.InvalidArg);
    check("refuse: max_order > 4",
          audio::sim_create_ex(ctx, scene, 1,
                audio::SimParams { max_order: 5, .. }) == 0);
    check("refuse status: order",
          audio::last_status() == audio::Status.InvalidArg);
    check("refuse: max_num_rays == 0",
          audio::sim_create_ex(ctx, scene, 1,
                audio::SimParams { max_num_rays: 0, .. }) == 0);
    check("refuse status: rays",
          audio::last_status() == audio::Status.InvalidArg);
    check("refuse: num_bounces < 0",
          audio::sim_create_ex(ctx, scene, 1,
                audio::SimParams { num_bounces: -1, .. }) == 0);
    check("refuse status: bounces",
          audio::last_status() == audio::Status.InvalidArg);
    check("refuse: dead ctx",
          audio::sim_create_ex(0, 0, 1, audio::SimParams { .. }) == 0);
    check("refuse status: dead ctx",
          audio::last_status() == audio::Status.InvalidHandle);

    audio::source_destroy(sim_d, src_d);
    audio::source_destroy(sim_c, src_c);
    audio::scene_destroy(scene);
    audio::shutdown(ctx);
}

// The fallback branch: no phonon — every create refuses explicitly
// (R-AUDIO-13's degradation).
fn fallback_checks() {
    check("backend id", audio::backend() == audio::BACKEND_FALLBACK);
    check("init refused", audio::init(0, 0) == 0);
    check("init status", audio::last_status() == audio::Status.NoBackend);
    check("sim_create_ex refused (no backend)",
          audio::sim_create_ex(0, 0, 1, audio::SimParams { .. }) == 0);
    check("sim_create_ex refused status",
          audio::last_status() == audio::Status.NoBackend);
    check("sim_create refused (no backend)",
          audio::sim_create(0, 0, 1) == 0);
}

fn main() {
    // A. the pure defaults pin — backend-independent: the struct
    // literal's field values ARE the ADR-15 spike constants (the C
    // side's eng_audio_sim_params_init is pinned by test_audio_spike's
    // main; these pin the Goose mirror's defaults to match).
    var p = audio::SimParams { .. };
    check("default max_duration == 2.0", p.max_duration == 2.0);
    check("default irradiance_min_distance == 1.0",
          p.irradiance_min_distance == 1.0);
    check("default max_order == 1", p.max_order == 1);
    check("default max_num_sources == 32", p.max_num_sources == 32);
    check("default max_num_rays == 100", p.max_num_rays == 100);
    check("default num_diffuse_samples == 8", p.num_diffuse_samples == 8);
    check("default max_num_occlusion_samples == 16",
          p.max_num_occlusion_samples == 16);
    check("default ray_batch_size == 32", p.ray_batch_size == 32);
    check("default num_bounces == 8", p.num_bounces == 8);

    // B. the backend contract — assertions differ, stdout does not.
    if audio::backend() == audio::BACKEND_PHONON {
        phonon_checks();
    } else {
        fallback_checks();
    }
    print("params ok");
}
