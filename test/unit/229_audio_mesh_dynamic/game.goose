// M9-T4 c4 unit: moving geometry invalidates ONLY the affected audio
// data (the T4 test spec's dynamic-update line) — test 229. IDENTICAL
// stdout on both backend shapes (one expected.txt) — the 224/226/227/
// 228 pattern: the phonon branch runs the move battery, the fallback
// branch the explicit refusals.
//
// The fixture: one scene, TWO meshes — a pillar at z = -3 (x in
// [-0.5, 0.5]) that blocks source SA, and a wall at z = -8 (x in
// [-4, 4]) that blocks source SB (the pillar misses SB's ray: at
// z = -3 it is at x ~= 0.82, outside the pillar). The pillar is then
// MOVED (phonon's static meshes are immutable: release + mesh_add at
// the new position + scene_commit — c4's mesh_release). The claim
// under test, on the DETERMINISTIC direct surface:
//
//   1. the moved mesh's old ray path clears (SA: occlusion 0.0 -> 1.0),
//   2. the UNTOUCHED mesh's readouts are BIT-IDENTICAL before and
//      after the move (SB: occlusion + attenuation + air absorption +
//      directivity — exact == in-process; the same values are goldens
//      at rel 1e-4 across runs),
//   3. the freed slot is reusable (re-add at the old position blocks
//      SA again),
//   4. a double release is a silent no-op (the handle is dead),
//   5. the scene keeps working (SB never flinches).
//
// The reverb energies are stochastic (228's methodology) — the
// invalidation claim is measured on the deterministic surface only.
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

// One double-sided quad appended to the fixture arrays: 4 verts + 12
// indices (228's quad — the base derives from the array's length).
fn quad(verts: f32[>..]&, tris: i32[>..]&,
        x0: f32, y0: f32, z0: f32, x1: f32, y1: f32, z1: f32,
        x2: f32, y2: f32, z2: f32, x3: f32, y3: f32, z3: f32) {
    let b: i32 = (verts.len / 3) as i32;
    verts.push(x0); verts.push(y0); verts.push(z0);
    verts.push(x1); verts.push(y1); verts.push(z1);
    verts.push(x2); verts.push(y2); verts.push(z2);
    verts.push(x3); verts.push(y3); verts.push(z3);
    // front: (0,1,2), (0,2,3); back (reversed): (2,1,0), (3,2,0)
    tris.push(b); tris.push(b + 1); tris.push(b + 2);
    tris.push(b); tris.push(b + 2); tris.push(b + 3);
    tris.push(b + 2); tris.push(b + 1); tris.push(b);
    tris.push(b + 3); tris.push(b + 2); tris.push(b);
}

// A pillar mesh at z = -3: x in [x0, x1], y in [0, 3].
fn pillar_mesh(scene: u64, x0: f32, x1: f32) -> u64 {
    var verts: f32[>..] = [];
    var tris:  i32[>..] = [];
    quad(verts, tris, x0, 0.0, -3.0, x1, 0.0, -3.0,
         x1, 3.0, -3.0, x0, 3.0, -3.0);
    var mats: f32[7] = audio::material_data(audio::Material { .. });
    var ids:  i32[4] = [0; 4];
    var m = audio::mesh_add(scene, verts, tris, mats, ids);
    check("pillar mesh_add", m != 0);
    return m;
}

// The deterministic direct readout, as a comparable struct (the
// invalidation claim is exact == in-process; the goldens below are
// the same values at rel 1e-4 across runs).
struct Direct {
    occ: f32 = 0.0,
    att: f32 = 0.0,
    ax:  f32 = 0.0,
    ay:  f32 = 0.0,
    az:  f32 = 0.0,
    dir: f32 = 0.0,
}

fn readout(sim: u64, src: u64) -> Direct {
    audio::sim_commit(sim);
    audio::sim_run_direct(sim);
    var d = audio::direct_outputs(sim, src);
    return Direct {
        occ: d.occlusion, att: d.distance_attenuation,
        ax:  d.air_absorption.x, ay: d.air_absorption.y,
        az:  d.air_absorption.z, dir: d.directivity,
    };
}

fn within(golden: f64, v: f64, rel: f64) -> bool {
    let d = v - golden;
    let a = if d < 0.0 { -d } else { d };
    let g = if golden < 0.0 { -golden } else { golden };
    return a <= g * rel;
}

// --- the goldens (recorded over 3 runs; the direct path is
// deterministic — 228's methodology) -----------------------------------------------

// SA: (0, 1.5, -5.5), 5.5 m out, att = 1/5.5 (inverse distance).
const K_SA_ATT:   f64 = 0.18181819;
const K_SA_AIR_X: f64 = 0.9989006;
const K_SA_AIR_Y: f64 = 0.99069357;
const K_SA_AIR_Z: f64 = 0.90474695;
// SB: (3, 1.5, -11), |d| = sqrt(130), att = 1/sqrt(130).
const K_SB_ATT:   f64 = 0.0877058;
const K_SB_AIR_X: f64 = 0.99772227;
const K_SB_AIR_Y: f64 = 0.98080367;
const K_SB_AIR_Z: f64 = 0.81260353;

// --- the phonon branch ----------------------------------------------------------------

fn phonon_checks() {
    var ctx = audio::init(48000, 1024);
    check("init", ctx != 0);
    var scene = audio::scene_create(ctx);
    check("scene_create", scene != 0);

    // The pillar (blocks SA) + the wall (blocks SB only).
    var pillar = pillar_mesh(scene, -0.5, 0.5);
    var verts: f32[>..] = [];
    var tris:  i32[>..] = [];
    quad(verts, tris, -4.0, 0.0, -8.0, 4.0, 0.0, -8.0,
         4.0, 3.0, -8.0, -4.0, 3.0, -8.0);
    var mats: f32[7] = audio::material_data(audio::Material { .. });
    var ids:  i32[4] = [0; 4];
    var wall = audio::mesh_add(scene, verts, tris, mats, ids);
    check("wall mesh_add", wall != 0);
    audio::scene_commit(scene);

    var sim = audio::sim_create(ctx, scene, 1);
    check("sim_create", sim != 0);
    audio::set_listener(sim, audio::Listener {
        pos: vec3<f32> { 0.0, 1.5, 0.0 }, .. });
    var sa = audio::source_create(sim);
    var sb = audio::source_create(sim);
    check("source_create", sa != 0 && sb != 0);
    audio::source_set(sim, sa, vec3<f32> { 0.0, 1.5, -5.5 });
    audio::source_set(sim, sb, vec3<f32> { 3.0, 1.5, -11.0 });

    // 1. both blocked (the pillar by A, the wall by B).
    var sa0 = readout(sim, sa);
    var sb0 = readout(sim, sb);
    check("SA blocked by pillar", sa0.occ == 0.0);
    check("SB blocked by wall", sb0.occ == 0.0);
    check("SA att golden", within(K_SA_ATT, sa0.att, 1e-4));
    check("SB att golden", within(K_SB_ATT, sb0.att, 1e-4));

    // 2. MOVE the pillar: release + re-add at x in [5, 6] + commit.
    audio::mesh_release(pillar);
    var pillar2 = pillar_mesh(scene, 5.0, 6.0);
    audio::scene_commit(scene);
    var sa1 = readout(sim, sa);
    var sb1 = readout(sim, sb);
    check("SA clears after the move", sa1.occ == 1.0);
    // The untouched mesh's data is NOT invalidated: bit-identical
    // readouts (the exact in-process claim).
    check("SB bit-identical after the move",
          sb1.occ == sb0.occ && sb1.att == sb0.att
          && sb1.ax == sb0.ax && sb1.ay == sb0.ay
          && sb1.az == sb0.az && sb1.dir == sb0.dir);
    check("SB goldens hold", within(K_SB_ATT, sb1.att, 1e-4)
          && within(K_SB_AIR_X, sb1.ax, 1e-4)
          && within(K_SB_AIR_Y, sb1.ay, 1e-4)
          && within(K_SB_AIR_Z, sb1.az, 1e-4));

    // 3. the freed slot is reusable: re-add at the old position —
    //    SA blocks again (the move pattern's second half).
    audio::mesh_release(pillar2);
    var pillar3 = pillar_mesh(scene, -0.5, 0.5);
    audio::scene_commit(scene);
    var sa2 = readout(sim, sa);
    var sb2 = readout(sim, sb);
    check("SA blocked again after re-add", sa2.occ == 0.0);
    check("SB still bit-identical",
          sb2.occ == sb0.occ && sb2.att == sb0.att
          && sb2.ax == sb0.ax && sb2.ay == sb0.ay
          && sb2.az == sb0.az && sb2.dir == sb0.dir);

    // 4. a double release is a silent no-op (the handle is dead);
    //    the pillar is gone, SA clears, SB never flinches.
    audio::mesh_release(pillar3);
    audio::mesh_release(pillar3);
    audio::scene_commit(scene);
    var sa3 = readout(sim, sa);
    var sb3 = readout(sim, sb);
    check("SA clears after release", sa3.occ == 1.0);
    check("SB goldens at the end",
          within(K_SB_ATT, sb3.att, 1e-4)
          && sb3.occ == sb0.occ);

    // Air goldens (the full air triple, SA's position).
    check("SA air golden", within(K_SA_AIR_X, sa1.ax, 1e-4)
          && within(K_SA_AIR_Y, sa1.ay, 1e-4)
          && within(K_SA_AIR_Z, sa1.az, 1e-4));

    audio::source_destroy(sim, sa);
    audio::source_destroy(sim, sb);
    // scene_destroy sweeps the scene's meshes (c4): the wall's slot
    // dies with the scene; a release on the swept handle is a silent
    // no-op (the pin for the post-destroy path).
    audio::scene_destroy(scene);
    audio::mesh_release(wall);
    audio::shutdown(ctx);
}

// The fallback branch: no phonon — every create refuses explicitly
// (R-AUDIO-13's degradation); the release of a handle that never
// existed is a silent no-op (the destroy-family convention).
fn fallback_checks() {
    check("backend id", audio::backend() == audio::BACKEND_FALLBACK);
    check("init refused", audio::init(0, 0) == 0);
    check("init status", audio::last_status() == audio::Status.NoBackend);
    check("scene refused", audio::scene_create(0) == 0);
    check("mesh refused",
          audio::mesh_add(0, [0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 1.0],
                          [0, 1, 2], [0.05, 0.03, 0.02, 0.5, 0.3, 0.2, 0.1],
                          [0]) == 0);
    check("mesh status", audio::last_status() == audio::Status.NoBackend);
    // The release never existed on this backend: silent, status
    // unchanged (the stub's shape).
    audio::mesh_release(0);
    audio::mesh_release(12345);
    check("release status unchanged",
          audio::last_status() == audio::Status.NoBackend);
    check("sim refused",
          audio::sim_create_ex(0, 0, 1, audio::SimParams { .. }) == 0);
    check("reverb refused",
          audio::reverb_create(0, 48000, 1024, 2.0, 1) == 0);
}

fn main() {
    if audio::backend() == audio::BACKEND_PHONON {
        phonon_checks();
    } else {
        fallback_checks();
    }
    print("mesh dynamic ok");
}
