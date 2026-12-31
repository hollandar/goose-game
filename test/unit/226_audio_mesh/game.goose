// M9-T4 unit: the mesh-conversion surface (audio.goose's mesh_verts_of
// / mesh_tris_of / mesh_add_prim — M9-T4 c1, R-AUDIO-5): pure
// arithmetic (deinterleave + index conversion + single-material
// assembly) asserted on every backend; the ADD path's success — the
// converted mesh actually OCCLUDES, the point of the conversion — rides
// the phonon branch, the refusal rides the fallback branch. IDENTICAL
// stdout on both shapes (one expected.txt) — the 224 pattern.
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

// The phonon branch: the converted mesh occludes. The spike's wall
// quad (double-sided, z = -2.5) in the INTERLEAVED glTF layout — the
// conversion reads positions only, so nrm/tan/uv are filler.
fn phonon_checks() {
    var ctx = audio::init(48000, 1024);
    check("init", ctx != 0);
    var scene = audio::scene_create(ctx);
    check("scene_create", scene != 0);

    var verts: f32[48] = [
        -3.0, 0.0, -2.5,  0.0, 0.0, 1.0,  1.0, 0.0, 0.0,  0.0, 0.0, 0.0,
         3.0, 0.0, -2.5,  0.0, 0.0, 1.0,  1.0, 0.0, 0.0,  1.0, 0.0, 0.0,
         3.0, 3.0, -2.5,  0.0, 0.0, 1.0,  1.0, 0.0, 0.0,  1.0, 1.0, 0.0,
        -3.0, 3.0, -2.5,  0.0, 0.0, 1.0,  1.0, 0.0, 0.0,  0.0, 1.0, 0.0,
    ];
    // Double-sided: the front pair (CCW from +z) + the reversed back.
    var idx: u32[12] = [0, 1, 2, 0, 2, 3,  2, 1, 0, 3, 2, 0];
    var mats: f32[7] = audio::material_data(audio::Material { .. });
    var mesh = audio::mesh_add_prim(scene, verts, idx, mats);
    check("mesh_add_prim", mesh != 0);
    audio::scene_commit(scene);

    var sim = audio::sim_create(ctx, scene, 1);
    check("sim_create", sim != 0);
    var src = audio::source_create(sim);
    check("source_create", src != 0);
    audio::set_listener(sim, audio::Listener {
        pos: vec3<f32> { 0.0, 1.5, 0.0 }, .. });

    // Raycast occlusion is binary (ADR-15 §3): the wall in the path is
    // exactly 0.0, no geometry is exactly 1.0.
    audio::source_set(sim, src, vec3<f32> { 0.0, 1.5, -5.0 });
    audio::sim_commit(sim);
    audio::sim_run_direct(sim);
    check("occlusion blocked == 0.0",
          audio::direct_outputs(sim, src).occlusion == 0.0);
    audio::source_set(sim, src, vec3<f32> { 0.0, 1.5, 5.0 });
    audio::sim_commit(sim);
    audio::sim_run_direct(sim);
    check("occlusion clear == 1.0",
          audio::direct_outputs(sim, src).occlusion == 1.0);

    audio::source_destroy(sim, src);
    audio::scene_destroy(scene);
    audio::shutdown(ctx);
}

// The fallback branch: no phonon — the add path refuses explicitly
// (R-AUDIO-13's degradation), the pure arithmetic above still ran.
fn fallback_checks() {
    check("backend id", audio::backend() == audio::BACKEND_FALLBACK);
    check("init refused", audio::init(0, 0) == 0);
    check("init status", audio::last_status() == audio::Status.NoBackend);
    var verts: f32[48] = [0.0; 48];
    var idx: u32[6] = [0, 1, 2, 0, 2, 3];
    var mats: f32[7] = audio::material_data(audio::Material { .. });
    check("add_prim refused (no backend)",
          audio::mesh_add_prim(0, verts, idx, mats) == 0);
    check("add refused status",
          audio::last_status() == audio::Status.NoBackend);
}

fn main() {
    // A. the pure arithmetic — identical on every backend.
    var iv: f32[24] = [
        1.0, 2.0, 3.0,  4.0, 5.0, 6.0,  7.0, 8.0, 9.0,  10.0, 11.0, 12.0,
        13.0, 14.0, 15.0,  16.0, 17.0, 18.0,  19.0, 20.0, 21.0,  22.0, 23.0, 24.0,
    ];
    var pos = audio::mesh_verts_of(iv);
    check("deinterleave len", pos.len == 6);
    check("deinterleave values",
          pos[0] == 1.0 && pos[1] == 2.0 && pos[2] == 3.0
              && pos[3] == 13.0 && pos[4] == 14.0 && pos[5] == 15.0);
    var iv13: f32[13] = [
        1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0, 9.0, 10.0, 11.0, 12.0, 13.0,
    ];
    check("deinterleave refusal (len % 12)",
          audio::mesh_verts_of(iv13).len == 0);
    var ev: f32[>..] = [];
    check("deinterleave empty refusal", audio::mesh_verts_of(ev).len == 0);

    var idx6: u32[6] = [0, 1, 2, 0, 2, 3];
    var tris = audio::mesh_tris_of(idx6);
    check("index convert len", tris.len == 6);
    check("index convert values",
          tris[0] == 0 && tris[1] == 1 && tris[2] == 2
              && tris[3] == 0 && tris[4] == 2 && tris[5] == 3);
    var big: u32[3] = [0, 2147483648, 2];
    check("index refusal (> i32 max)", audio::mesh_tris_of(big).len == 0);
    var ei: u32[>..] = [];
    check("index empty refusal", audio::mesh_tris_of(ei).len == 0);

    // mesh_add_prim's shape gates — every backend, before any backend
    // call (the dead-scene case reaches the shim and refuses there).
    var mats: f32[7] = audio::material_data(audio::Material { .. });
    var mats6: f32[6] = [0.05, 0.03, 0.02, 0.5, 0.3, 0.2];
    check("add_prim: material len != 7",
          audio::mesh_add_prim(0, iv, idx6, mats6) == 0);
    check("add_prim: empty verts",
          audio::mesh_add_prim(0, ev, idx6, mats) == 0);
    check("add_prim: empty idx",
          audio::mesh_add_prim(0, iv, ei, mats) == 0);
    var idx5: u32[5] = [0, 1, 2, 0, 2];
    check("add_prim: idx len % 3",
          audio::mesh_add_prim(0, iv, idx5, mats) == 0);
    check("add_prim: dead scene",
          audio::mesh_add_prim(0, iv, idx6, mats) == 0);

    // B. the backend contract — assertions differ, stdout does not.
    if audio::backend() == audio::BACKEND_PHONON {
        phonon_checks();
    } else {
        fallback_checks();
    }
    print("mesh ok");
}
