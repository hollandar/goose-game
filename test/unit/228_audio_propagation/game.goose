// M9-T4 c3 unit: the propagation fixtures + golden metrics (R-AUDIO-5/6)
// — the corridor, doorway, and material fixtures of the T4 test spec,
// comparing DIRECT, OCCLUDED, REFLECTED, and REVERBERANT output against
// goldens. IDENTICAL stdout on both backend shapes (one expected.txt) —
// the 224/226/227 pattern: the phonon branch runs the fixture battery,
// the fallback branch the explicit refusals.
//
// GOLDEN METHODOLOGY (recorded over 3 runs of this file's fixtures):
//
// - The DIRECT readouts (occlusion, distance_attenuation, air
//   absorption, directivity) and the IR dimensions are DETERMINISTIC —
//   bit-identical across runs (phonon's direct path is fixed-arithmetic
//   raycasting, no randomness). Asserted exactly (occlusion is binary:
//   ADR-15 §3) or at rel 1e-4 (f32 values, tolerance for cross-platform
//   SIMD drift).
//
// - The REVERBERANT energies are STOCHASTIC: phonon's reflection
//   simulation is Monte Carlo ray tracing with an internal PRNG and NO
//   seed API (phonon.h exposes none — verified). Run-to-run variance at
//   the DEFAULT budget (100 rays) measured ±90% — useless for goldens.
//   At the HIGH budget (2000 rays, 16 diffuse samples — M9-T4 c2's
//   quality parameters, this file's end-to-end demonstration) the
//   Monte Carlo converges: ±2-9% over 3 recorded runs. The band goldens
//   below are ±50% around the recorded midpoints — ~6x the worst
//   observed variance, room for cross-platform SIMD drift.
//
// - The ORDERING assertions are the backstop: if some platform drifts
//   beyond the bands, the physics orderings (corridor >> open field,
//   doorway-open > doorway-off-axis, doorway > sealed, reflective >
//   absorber — margins 1.5x to 13 orders of magnitude) still hold and
//   still catch regressions.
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

// --- metric helpers ----------------------------------------------------------------

// Mean-square energy (224's helper, f64 accumulation).
fn energy_at(buf: const f32[:], off: i64, num: i64) -> f64 {
    var sum: f64 = 0.0;
    var i:   i64 = 0;
    while i < num {
        let s = buf[off + i] as f64;
        sum += s * s;
        i += 1;
    }
    return sum / num;
}

// Energy across ALL planes of a reverb render (order 1 -> 4 x 1024).
fn amb_energy(amb: const f32[:]) -> f64 {
    return energy_at(amb, 0, amb.len);
}

// |v - golden| <= golden * rel (the tolerance-band helper; energies span
// orders of magnitude, so the tolerance is relative).
fn within(golden: f64, v: f64, rel: f64) -> bool {
    let d = v - golden;
    let a = if d < 0.0 { -d } else { d };
    let g = if golden < 0.0 { -golden } else { golden };
    return a <= g * rel;
}

// One fixture's full readout: the direct pass (occlusion/attenuation/
// air/directivity), the IR dimensions, and the reverb render's energies
// (impulse -> 4 ambisonics planes -> stereo decode).
struct Metrics {
    occ:        f32       = 0.0,
    att:        f32       = 0.0,
    air:        vec3<f32> = vec3<f32> { 0.0, 0.0, 0.0 },
    dir:        f32       = 0.0,
    refl_valid: bool      = false,
    refl_ch:    i32       = 0,
    refl_ir:    i32       = 0,
    amb:        f64       = 0.0,
    stereo:     f64       = 0.0,
}

// The HIGH-quality budget (M9-T4 c2's params): the Monte Carlo
// converges — see the golden methodology above.
fn measure(ctx: u64, scene: u64, src_pos: vec3<f32>) -> Metrics {
    var sim = audio::sim_create_ex(ctx, scene, 1,
                  audio::SimParams {
                      max_num_rays: 2000, num_diffuse_samples: 16, .. });
    if sim == 0 { check("sim_create_ex", false); return Metrics { .. }; }
    var src = audio::source_create(sim);
    if src == 0 { check("source_create", false); return Metrics { .. }; }
    audio::set_listener(sim, audio::Listener {
        pos: vec3<f32> { 0.0, 1.5, 0.0 }, .. });
    audio::source_set(sim, src, src_pos);
    audio::sim_commit(sim);
    audio::sim_run_direct(sim);
    var d = audio::direct_outputs(sim, src);
    audio::sim_run_reflections(sim);
    var refl = audio::reflections_outputs(sim, src);
    var m = Metrics {
        occ:     d.occlusion, att: d.distance_attenuation, air: d.air_absorption,
        dir:     d.directivity, refl_valid: refl.valid,
        refl_ch: refl.num_channels, refl_ir: refl.ir_size,
    };
    var rev = audio::reverb_create(ctx, 48000, 1024, 2.0, 1);
    if rev == 0 { check("reverb_create", false); return m; }
    var impulse: f32[1024] = [0.0; 1024];
    impulse[0] = 1.0;
    var amb: f32[4096] = [0.0; 4096];
    if audio::reverb_render(rev, sim, src, impulse, amb)
            != audio::Status.Ok {
        check("reverb_render", false);
    } else {
        var stereo: f32[2048] = [0.0; 2048];
        if audio::reverb_decode(rev, amb, stereo) != audio::Status.Ok {
            check("reverb_decode", false);
        } else {
            m.amb = amb_energy(amb);
            m.stereo = energy_at(stereo, 0, 2048);
        }
    }
    audio::reverb_destroy(rev);
    audio::source_destroy(sim, src);
    return m;
}

// --- fixture builders --------------------------------------------------------------
// Double-sided quads: mesh_add takes plain position triples (no
// normals); each quad is 4 verts + 12 indices (2 front CCW + 2 reversed
// back — the 226 wall's shape). The vertex base is derived from the
// array's current length, so callers never track offsets.

fn quad(verts: f32[>..]&, tris: i32[>..]&,
        x0: f32, y0: f32, z0: f32, x1: f32, y1: f32, z1: f32,
        x2: f32, y2: f32, z2: f32, x3: f32, y3: f32, z3: f32) {
    let b: i32 = (verts.len / 3) as i32;
    verts.push(x0); verts.push(y0); verts.push(z0);
    verts.push(x1); verts.push(y1); verts.push(z1);
    verts.push(x2); verts.push(y2); verts.push(z2);
    verts.push(x3); verts.push(y3); verts.push(z3);
    // front: (0,1,2), (0,2,3)
    tris.push(b); tris.push(b + 1); tris.push(b + 2);
    tris.push(b); tris.push(b + 2); tris.push(b + 3);
    // back (reversed): (2,1,0), (3,2,0)
    tris.push(b + 2); tris.push(b + 1); tris.push(b);
    tris.push(b + 3); tris.push(b + 2); tris.push(b);
}

fn ids_for(tris: const i32[:]) -> i32[>..] {
    var ids: i32[>..] = [];
    var i:   i64      = 0;
    let ntri = tris.len / 3;
    while i < ntri {
        ids.push(0);
        i += 1;
    }
    return ids;
}

// The corridor: floor + two side walls along z, x = +/-1.5, z in
// [-10, 2], height 3. Listener (0, 1.5, 0), source (0, 1.5, -6) —
// down the corridor, clear line of sight, strong side-wall reflections.
fn corridor_scene(ctx: u64, mat: audio::Material) -> u64 {
    var scene = audio::scene_create(ctx);
    var verts: f32[>..] = [];
    var tris:  i32[>..] = [];
    quad(verts, tris, -1.5, 0.0, -10.0, 1.5, 0.0, -10.0,
         1.5, 0.0, 2.0, -1.5, 0.0, 2.0);                        // floor
    quad(verts, tris, -1.5, 0.0, -10.0, -1.5, 3.0, -10.0,
         -1.5, 3.0, 2.0, -1.5, 0.0, 2.0);                       // left wall
    quad(verts, tris, 1.5, 0.0, -10.0, 1.5, 3.0, -10.0,
         1.5, 3.0, 2.0, 1.5, 0.0, 2.0);                         // right wall
    var mats: f32[7] = audio::material_data(mat);
    var ids = ids_for(tris);
    if audio::mesh_add(scene, verts, tris, mats, ids) == 0 {
        check("corridor mesh_add", false);
    }
    audio::scene_commit(scene);
    return scene;
}

// The doorway: a wall at z = -3 (x in [-4, 4], y in [0, 3]) with an
// opening x in [-0.5, 0.5], y in [0, 2], plus the ROOM behind it
// (floor z in [-8, -3], back wall z = -8) — the listener at (0, 1.5, 0)
// is outside, the source inside. The opening is the only coupling:
// rays leave the listener, pass through it, bounce off the room, and
// come back — so the reverb energy measures how much leaks through the
// doorway. `sealed` fills the opening (the control: the same room with
// no doorway — the reverb must collapse to the numerical floor).
fn doorway_scene(ctx: u64, sealed: bool) -> u64 {
    var scene = audio::scene_create(ctx);
    var verts: f32[>..] = [];
    var tris:  i32[>..] = [];
    quad(verts, tris, -4.0, 0.0, -3.0, -0.5, 0.0, -3.0,
         -0.5, 3.0, -3.0, -4.0, 3.0, -3.0);                     // left segment
    quad(verts, tris, 0.5, 0.0, -3.0, 4.0, 0.0, -3.0,
         4.0, 3.0, -3.0, 0.5, 3.0, -3.0);                       // right segment
    quad(verts, tris, -0.5, 2.0, -3.0, 0.5, 2.0, -3.0,
         0.5, 3.0, -3.0, -0.5, 3.0, -3.0);                      // header
    if sealed {
        quad(verts, tris, -0.5, 0.0, -3.0, 0.5, 0.0, -3.0,
             0.5, 2.0, -3.0, -0.5, 2.0, -3.0);                  // opening filled
    }
    quad(verts, tris, -4.0, 0.0, -8.0, 4.0, 0.0, -8.0,
         4.0, 0.0, -3.0, -4.0, 0.0, -3.0);                      // room floor
    quad(verts, tris, -4.0, 0.0, -8.0, -4.0, 3.0, -8.0,
         4.0, 3.0, -8.0, 4.0, 0.0, -8.0);                       // back wall
    var mats: f32[7] = audio::material_data(audio::Material { .. });
    var ids = ids_for(tris);
    if audio::mesh_add(scene, verts, tris, mats, ids) == 0 {
        check("doorway mesh_add", false);
    }
    audio::scene_commit(scene);
    return scene;
}

// --- the golden constants (3-run recorded midpoints; see the header) ---------------

// Deterministic direct readouts (bit-identical across runs; rel 1e-4
// for cross-platform f32 drift).
const K_CORR_ATT:    f64 = 0.16666667; // 1/6: source 6 m down the corridor
const K_CORR_AIR_X:  f64 = 0.9988007;  // air absorption @ 6 m
const K_CORR_AIR_Y:  f64 = 0.98985183;
const K_CORR_AIR_Z:  f64 = 0.8965511;
const K_DOORON_ATT:  f64 = 0.18181819; // 1/5.5: on-axis through the opening
const K_DOOROFF_ATT: f64 = 0.17087154; // 1/sqrt(2^2 + 5.5^2): off-axis
// Stochastic reverb energies (HIGH budget; ±50% bands).
const K_CORR_AMB:       f64 = 1.16e-05; // recorded 1.145-1.188e-05 (±2%)
const K_CORR_STEREO:    f64 = 1.56e-05; // recorded 1.529-1.579e-05
const K_DOORON_AMB:     f64 = 3.4e-06;  // recorded 3.13-3.70e-06 (±8%)
const K_DOORON_STEREO:  f64 = 1.72e-06; // recorded 1.66-1.78e-06
const K_DOOROFF_AMB:    f64 = 1.3e-06;  // recorded 1.18-1.40e-06 (±9%)
const K_DOOROFF_STEREO: f64 = 4.6e-07;  // recorded 4.41-4.82e-07
const K_ABS_AMB:        f64 = 7.3e-07;  // recorded 6.95-7.64e-07 (±5%)
const K_ABS_STEREO:     f64 = 1.38e-06; // recorded 1.33-1.44e-06
// The no-geometry numerical floor (open field / sealed room): the
// convolution of an empty IR — stable across runs and fixtures.
const K_FLOOR: f64 = 1e-15;

// --- the phonon branch ----------------------------------------------------------------

fn phonon_checks() {
    var ctx = audio::init(48000, 1024);
    check("init", ctx != 0);

    // A. the corridor: clear line of sight down a reflective channel.
    var corr = corridor_scene(ctx, audio::Material { .. });
    var mc = measure(ctx, corr, vec3<f32> { 0.0, 1.5, -6.0 });
    check("corridor: occlusion clear == 1.0", mc.occ == 1.0);
    check("corridor: att golden", within(K_CORR_ATT, mc.att, 1e-4));
    check("corridor: air golden x",
          within(K_CORR_AIR_X, mc.air.x, 1e-4));
    check("corridor: air golden y",
          within(K_CORR_AIR_Y, mc.air.y, 1e-4));
    check("corridor: air golden z",
          within(K_CORR_AIR_Z, mc.air.z, 1e-4));
    check("corridor: directivity omni == 1.0", mc.dir == 1.0);
    check("corridor: IR valid", mc.refl_valid);
    check("corridor: IR channels == 4", mc.refl_ch == 4);
    check("corridor: ir_size == 96000", mc.refl_ir == 96000);
    check("corridor: amb band", within(K_CORR_AMB, mc.amb, 0.5));
    check("corridor: stereo band", within(K_CORR_STEREO, mc.stereo, 0.5));

    // B. the open-field control: no geometry — the reflection-free
    // reference. Direct readouts match the corridor's (the direct pass
    // ignores geometry beyond occlusion, which is clear here); the
    // reverb sits at the numerical floor.
    var open = audio::scene_create(ctx);
    check("open: scene_create", open != 0);
    audio::scene_commit(open);
    var mo = measure(ctx, open, vec3<f32> { 0.0, 1.5, -6.0 });
    check("open: occlusion clear == 1.0", mo.occ == 1.0);
    check("open: att golden", within(K_CORR_ATT, mo.att, 1e-4));
    check("open: amb at floor", mo.amb < K_FLOOR);
    check("open: stereo at floor", mo.stereo < K_FLOOR);
    // The corridor's reflections are real: 6+ orders above the floor.
    check("corridor amb >> open floor", mc.amb > mo.amb * 1e6);

    // C. the doorway: on-axis through the opening (clear) vs off-axis
    // through the wall segment (occluded); the sealed control collapses
    // the reverb to the floor — the doorway gates it.
    var door = doorway_scene(ctx, false);
    var mdon = measure(ctx, door, vec3<f32> { 0.0, 1.5, -5.5 });
    check("door-on: occlusion clear == 1.0", mdon.occ == 1.0);
    check("door-on: att golden", within(K_DOORON_ATT, mdon.att, 1e-4));
    check("door-on: amb band", within(K_DOORON_AMB, mdon.amb, 0.5));
    check("door-on: stereo band", within(K_DOORON_STEREO, mdon.stereo, 0.5));
    var mdo = measure(ctx, door, vec3<f32> { 2.0, 1.5, -5.5 });
    check("door-off: occlusion blocked == 0.0", mdo.occ == 0.0);
    check("door-off: att golden",
          within(K_DOOROFF_ATT, mdo.att, 1e-4));
    check("door-off: amb band", within(K_DOOROFF_AMB, mdo.amb, 0.5));
    check("door-off: stereo band", within(K_DOOROFF_STEREO, mdo.stereo, 0.5));
    var sealed = doorway_scene(ctx, true);
    var ms = measure(ctx, sealed, vec3<f32> { 0.0, 1.5, -5.5 });
    check("door-seal: occlusion blocked == 0.0", ms.occ == 0.0);
    check("door-seal: amb at floor", ms.amb < K_FLOOR);
    check("door-seal: stereo at floor", ms.stereo < K_FLOOR);
    // The doorway gates the reverb: open >> sealed, and the on-axis
    // source couples harder than the off-axis one (recorded >= 2.2x;
    // the 1.5x assertion keeps margin against the ±8% variance).
    check("door-on amb >> sealed floor", mdon.amb > ms.amb * 1e6);
    check("door-on amb > door-off amb", mdon.amb > mdo.amb * 1.5);
    // Even off-axis, the opening leaks diffuse energy above the floor.
    check("door-off amb > floor", mdo.amb > K_FLOOR);

    // D. the material fixture: the corridor with a strongly absorbing
    // material (absorption 0.9/0.85/0.8, no transmission) vs the
    // default drywall-ish one — the absorber kills the reverb
    // (recorded 15.7x; the 3x assertion keeps margin).
    var absorber = audio::Material {
        absorption:   vec3<f32> { 0.9, 0.85, 0.8 },
        scattering:   0.2,
        transmission: vec3<f32> { 0.0, 0.0, 0.0 },
    };
    var corr_abs = corridor_scene(ctx, absorber);
    var ma = measure(ctx, corr_abs, vec3<f32> { 0.0, 1.5, -6.0 });
    check("corridor-abs: occlusion clear == 1.0", ma.occ == 1.0);
    check("corridor-abs: att golden",
          within(K_CORR_ATT, ma.att, 1e-4));
    check("corridor-abs: amb band", within(K_ABS_AMB, ma.amb, 0.5));
    check("corridor-abs: stereo band", within(K_ABS_STEREO, ma.stereo, 0.5));
    check("reflective corridor amb > absorber amb",
          mc.amb > ma.amb * 3.0);

    audio::scene_destroy(corr);
    audio::scene_destroy(corr_abs);
    audio::scene_destroy(door);
    audio::scene_destroy(sealed);
    audio::scene_destroy(open);
    audio::shutdown(ctx);
}

// The fallback branch: no phonon — every create refuses explicitly
// (R-AUDIO-13's degradation); the fixtures never build.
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
    check("sim refused",
          audio::sim_create_ex(0, 0, 1, audio::SimParams { .. }) == 0);
    check("sim status", audio::last_status() == audio::Status.NoBackend);
    check("reverb refused",
          audio::reverb_create(0, 48000, 1024, 2.0, 1) == 0);
    check("reverb status", audio::last_status() == audio::Status.NoBackend);
}

fn main() {
    if audio::backend() == audio::BACKEND_PHONON {
        phonon_checks();
    } else {
        fallback_checks();
    }
    print("propagation ok");
}
