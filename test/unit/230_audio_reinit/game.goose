// M9-T4 c5 unit: runtime backend reinit + bounded budgets (the T4 test
// spec's "update budgets and backend failure remain bounded and log
// actionable errors") — test 230. IDENTICAL stdout on both backend
// shapes (one expected.txt) — the 224/226/227/228/229 pattern: the
// phonon branch runs the reinit/battery, the fallback branch the
// explicit refusals.
//
// The lifecycle IS the runtime reinit path (M9-T4 c5): shutdown + init
// recreates the backend with NO state surviving. It is SEQUENTIAL —
// phonon keeps process-global state that leaks if a second context is
// created while one is alive (verified under LSan: concurrent leaks
// 72 B, sequential is clean), so the engine runs ONE context at a
// time, and so does this test. Pinned here, through the Goose surface:
//
//   1. a reinit cycle: init -> fixture -> occlusion goldens -> shutdown,
//      then init AGAIN -> the SAME fixture -> the SAME goldens (the
//      state fully reset, nothing carried over),
//   2. a rate-change reinit: init(44100) feeds 44100 to the sim — the
//      reflections readout's ir_size follows the NEW rate,
//   3. the MINIMUM budget (every SimParams count at its validation
//      floor): occlusion still works and the readout reports the floor
//      dimensions — bounded work, valid output.
//
// The occlusion values are binary + deterministic (228/229's surface);
// the reverb energies are stochastic (228's methodology) and stay out.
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

// --- fixture helpers --------------------------------------------------------------

// A wall quad (x in [-3, 3], y in [0, 3], z = -2.5) added to `scene`,
// double-sided (the 226/228/229 shape). Returns the mesh handle.
fn wall_mesh(scene: u64) -> u64 {
    var verts: f32[>..] = [];
    var tris:  i32[>..] = [];
    let b: i32 = 0;
    verts.push(-3.0); verts.push(0.0); verts.push(-2.5);
    verts.push(3.0); verts.push(0.0); verts.push(-2.5);
    verts.push(3.0); verts.push(3.0); verts.push(-2.5);
    verts.push(-3.0); verts.push(3.0); verts.push(-2.5);
    tris.push(b); tris.push(b + 1); tris.push(b + 2);
    tris.push(b); tris.push(b + 2); tris.push(b + 3);
    tris.push(b + 2); tris.push(b + 1); tris.push(b);
    tris.push(b + 3); tris.push(b + 2); tris.push(b);
    var mats: f32[7] = audio::material_data(audio::Material { .. });
    var ids:  i32[4] = [0; 4];
    var m = audio::mesh_add(scene, verts, tris, mats, ids);
    check("wall mesh_add", m != 0);
    return m;
}

// The occlusion goldens for the wall fixture: a source behind the wall
// is blocked (0.0), one behind the listener is clear (1.0). Binary +
// deterministic. Returns true when both hold.
fn occlusion_goldens(ctx: u64, scene: u64) -> bool {
    var sim = audio::sim_create(ctx, scene, 1);
    if sim == 0 { return false; }
    var src = audio::source_create(sim);
    if src == 0 { return false; }
    audio::set_listener(sim, audio::Listener {
        pos: vec3<f32> { 0.0, 1.5, 0.0 }, .. });
    audio::source_set(sim, src, vec3<f32> { 0.0, 1.5, -5.0 });
    audio::sim_commit(sim);
    audio::sim_run_direct(sim);
    var blocked = audio::direct_outputs(sim, src).occlusion;
    audio::source_set(sim, src, vec3<f32> { 0.0, 1.5, 5.0 });
    audio::sim_commit(sim);
    audio::sim_run_direct(sim);
    var clear = audio::direct_outputs(sim, src).occlusion;
    audio::source_destroy(sim, src);
    return blocked == 0.0 && clear == 1.0;
}

// --- the phonon branch ----------------------------------------------------------------

fn phonon_checks() {
    // 1. The reinit cycle: init -> fixture -> goldens -> shutdown, then
    //    init AGAIN -> the SAME goldens (the state fully reset). Two
    //    cycles; a carry-over would flip one.
    for cycle in 0..2 {
        var ctx = audio::init(48000, 1024);
        check("reinit: init", ctx != 0);
        var scene = audio::scene_create(ctx);
        check("reinit: scene_create", scene != 0);
        var wall = wall_mesh(scene);
        audio::scene_commit(scene);
        check("reinit: occlusion goldens (cycle)", occlusion_goldens(ctx, scene));
        audio::scene_destroy(scene);  // sweeps the wall (c4)
        audio::shutdown(ctx);         // the reinit boundary
    }

    // 2. The rate-change reinit: a new context at 44100 feeds 44100 to
    //    the sim — the readout's ir_size follows the NEW rate
    //    (ceil(2.0 s * 44100) = 88200; the default order 1 -> 4 ch).
    var ctx2 = audio::init(44100, 1024);
    check("rate: init", ctx2 != 0);
    var scene2 = audio::scene_create(ctx2);
    check("rate: scene_create", scene2 != 0);
    var wall2 = wall_mesh(scene2);
    audio::scene_commit(scene2);
    var sim2 = audio::sim_create(ctx2, scene2, 1);
    check("rate: sim_create", sim2 != 0);
    var src2 = audio::source_create(sim2);
    check("rate: source_create", src2 != 0);
    audio::set_listener(sim2, audio::Listener {
        pos: vec3<f32> { 0.0, 1.5, 0.0 }, .. });
    audio::source_set(sim2, src2, vec3<f32> { 0.0, 1.5, -5.0 });
    audio::sim_commit(sim2);
    audio::sim_run_direct(sim2);
    audio::sim_run_reflections(sim2);
    var ro = audio::reflections_outputs(sim2, src2);
    check("rate: ir_size follows the new rate", ro.ir_size == 88200);
    check("rate: order-1 channels", ro.num_channels == 4);
    audio::source_destroy(sim2, src2);
    audio::scene_destroy(scene2);
    audio::shutdown(ctx2);

    // 3. The MINIMUM budget: every SimParams count at its validation
    //    floor (0.5 s, order 0, 1 ray, 0 diffuse, 1 occlusion sample,
    //    1 source, batch 1, 0 bounces). The binary raycast occlusion is
    //    budget-independent; the readout reports the floor dimensions
    //    ((0+1)^2 = 1 channel, ceil(0.5 s * 48000) = 24000).
    var ctx3 = audio::init(48000, 1024);
    check("min: init", ctx3 != 0);
    var scene3 = audio::scene_create(ctx3);
    check("min: scene_create", scene3 != 0);
    var wall3 = wall_mesh(scene3);
    audio::scene_commit(scene3);
    var sim3 = audio::sim_create_ex(ctx3, scene3, 1, audio::SimParams {
        max_duration:              0.5,
        irradiance_min_distance:   0.0,
        max_order:                 0,
        max_num_sources:           1,
        max_num_rays:              1,
        num_diffuse_samples:       0,
        max_num_occlusion_samples: 1,
        ray_batch_size:            1,
        num_bounces:               0,
    });
    check("min: sim_create_ex", sim3 != 0);
    var src3 = audio::source_create(sim3);
    check("min: source_create", src3 != 0);
    audio::set_listener(sim3, audio::Listener {
        pos: vec3<f32> { 0.0, 1.5, 0.0 }, .. });
    audio::source_set(sim3, src3, vec3<f32> { 0.0, 1.5, -5.0 });
    audio::sim_commit(sim3);
    audio::sim_run_direct(sim3);
    check("min: occlusion still blocked",
          audio::direct_outputs(sim3, src3).occlusion == 0.0);
    audio::source_set(sim3, src3, vec3<f32> { 0.0, 1.5, 5.0 });
    audio::sim_commit(sim3);
    audio::sim_run_direct(sim3);
    check("min: occlusion still clear",
          audio::direct_outputs(sim3, src3).occlusion == 1.0);
    audio::sim_run_reflections(sim3);
    var ro3 = audio::reflections_outputs(sim3, src3);
    check("min: floor channels", ro3.num_channels == 1);
    check("min: floor ir_size", ro3.ir_size == 24000);
    audio::source_destroy(sim3, src3);
    audio::scene_destroy(scene3);
    audio::shutdown(ctx3);
}

// The fallback branch: no phonon — every create refuses explicitly
// (R-AUDIO-13's degradation). The reinit cycle is still SAFE (init
// refuses, shutdown is a no-op, repeat); the release/budget surfaces
// never exist.
fn fallback_checks() {
    check("backend id", audio::backend() == audio::BACKEND_FALLBACK);
    // The reinit cycle on the fallback: init refuses every time,
    // shutdown(0) is a no-op — the cycle is safe, never a crash.
    for cycle in 0..2 {
        var ctx = audio::init(48000, 1024);
        check("fallback: init refused", ctx == 0);
        check("fallback: init status",
              audio::last_status() == audio::Status.NoBackend);
        audio::shutdown(ctx);  // shutdown(0): the no-op
    }
    check("scene refused", audio::scene_create(0) == 0);
    check("mesh refused",
          audio::mesh_add(0, [0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 1.0],
                          [0, 1, 2], [0.05, 0.03, 0.02, 0.5, 0.3, 0.2, 0.1],
                          [0]) == 0);
    check("sim refused",
          audio::sim_create_ex(0, 0, 1, audio::SimParams { .. }) == 0);
    check("reverb refused",
          audio::reverb_create(0, 48000, 1024, 2.0, 1) == 0);
    check("final status", audio::last_status() == audio::Status.NoBackend);
}

fn main() {
    if audio::backend() == audio::BACKEND_PHONON {
        phonon_checks();
    } else {
        fallback_checks();
    }
    print("reinit ok");
}
