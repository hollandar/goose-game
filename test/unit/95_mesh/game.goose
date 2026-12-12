// M1-T5 unit: mesh GPU import (R-ASSET-3/5, ADR-04). The CPU half runs
// everywhere (boxy.glb embedded, no cwd dependency): interleaved vertex
// goldens (missing attrs -> zeros, TEXCOORD first 2 comps), index
// passthrough, mesh-local bounds contain every vertex, and the scene
// walk (draw count == primitive-instance count, world transforms,
// material/skin/node refs). The GPU half (upload -> wait -> readback ==
// CPU conversion bytes) runs only where a device exists (lavapipe on
// CI, llvmpipe locally, real GPUs on sign-off machines) with 70_texture's
// parity pattern: failures exit(1) with a FAIL line (stdout mismatch =>
// caught), machines without a device skip the branch and print the same
// expected.txt.
import engine from "../../..";
import engine.render;
import engine.assets;
import engine.geometry;
import std;

// (embed_file paths are relative to this file's directory.)
const BOXY: const u8[:] = embed_file("../../../test/fixtures/gltf/boxy.glb");

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

fn eqf(a: f32[:], b: f32[:]) -> bool {
    if a.len != b.len { return false; }
    for i in 0..a.len {
        if a[i] != b[i] { return false; }
    }
    return true;
}

fn equ(a: u32[:], b: u32[:]) -> bool {
    if a.len != b.len { return false; }
    for i in 0..a.len {
        if a[i] != b[i] { return false; }
    }
    return true;
}

// f32 compare with slack (transform goldens go through mat's mul; the
// fixture's values are exact in binary, but compiler reordering should
// not fail a test).
fn near(a: f32, b: f32) -> bool {
    let d = a - b;
    if d < 0.0 { return -d < 1e-6; }
    return d < 1e-6;
}

fn near16(a: f32[16], b: f32[16]) -> bool {
    var ok = true;
    for i in 0..16 {
        ok = ok && near(a[i], b[i]);
    }
    return ok;
}

// A bare handle wrapped as a GpuMesh (wait/destroy/readback take the
// struct; the walk only carries the handle). Counts from the fixture's
// ground truth.
fn mesh_of(h: u64, vc: i64, ic: i64) -> assets::GpuMesh {
    var m = default<assets::GpuMesh>();
    m.handle = h;
    m.vert_count = vc;
    m.index_count = ic;
    return m;
}

fn main() {
    var doc = assets::gltf_load_mem(BOXY);
    check("load", doc.handle != 0);

    // --- CPU conversion: TriMesh (mesh 0, prim 0) ----------------------------
    // Ground truth (tools/gen_gltf_fixtures.py): POSITION (0,0,0)(1,0,0)
    // (0,1,0), NORMAL (0,0,1)x3, TEXCOORD_0 (0,0)(1,0)(0,1), u16 idx
    // [0,1,2], no TANGENT -> tan slots + handedness w zero.
    var tv = assets::gltf_prim_verts(doc, 0, 0);
    check("cpu: tri vert count", tv.len == 36);
    var tok = tv.len == 36
        && tv[0] == 0.0 && tv[1] == 0.0 && tv[2] == 0.0     // v0 pos
        && tv[3] == 0.0 && tv[4] == 0.0 && tv[5] == 1.0     // v0 nrm
        && tv[6] == 0.0 && tv[7] == 0.0 && tv[8] == 0.0     // v0 tan absent
        && tv[9] == 0.0 && tv[10] == 0.0 && tv[11] == 0.0   // v0 w + uv
        && tv[12] == 1.0 && tv[13] == 0.0 && tv[14] == 0.0  // v1 pos
        && tv[15] == 0.0 && tv[16] == 0.0 && tv[17] == 1.0  // v1 nrm
        && tv[22] == 1.0 && tv[23] == 0.0                   // v1 uv
        && tv[24] == 0.0 && tv[25] == 1.0 && tv[26] == 0.0  // v2 pos
        && tv[27] == 0.0 && tv[28] == 0.0 && tv[29] == 1.0  // v2 nrm
        && tv[34] == 0.0 && tv[35] == 1.0;                  // v2 uv
    check("cpu: tri interleaved golden", tok);
    var ti = assets::gltf_prim_indices(doc, 0, 0);
    check("cpu: tri indices", ti.len == 3
        && ti[0] == 0 && ti[1] == 1 && ti[2] == 2);

    // Bounds: mesh-local box [0,1]x[0,1]x{0}; every vertex inside.
    var tb = assets::mesh_bounds_of(tv);
    var bok = tb.min.x == 0.0 && tb.min.y == 0.0 && tb.min.z == 0.0
        && tb.max.x == 1.0 && tb.max.y == 1.0 && tb.max.z == 0.0;
    var v = 0;
    while v < 3 {
        let p = vec3<f64> { tv[v * 12], tv[v * 12 + 1], tv[v * 12 + 2] };
        bok = bok && geometry::aabb_contains_point(tb, p);
        v += 1;
    }
    check("cpu: tri bounds contain vertices", bok);

    // --- CPU conversion: QuadMesh (mesh 1, prim 0) ----------------------------
    // POSITION unit square z=0, TEXCOORD_0 (0,0)(2,0)(2,2)(0,2), no
    // NORMAL (-> zeros), no TANGENT, u16 idx [0,1,2,2,3,0].
    var qv = assets::gltf_prim_verts(doc, 1, 0);
    check("cpu: quad vert count", qv.len == 48);
    var qok = qv.len == 48
        && qv[0] == 0.0 && qv[1] == 0.0 && qv[2] == 0.0     // v0 pos
        && qv[3] == 0.0 && qv[4] == 0.0 && qv[5] == 0.0     // v0 nrm absent
        && qv[6] == 0.0 && qv[7] == 0.0 && qv[8] == 0.0     // v0 tan absent
        && qv[9] == 0.0 && qv[10] == 0.0 && qv[11] == 0.0   // v0 w + uv
        && qv[12] == 1.0 && qv[13] == 0.0 && qv[14] == 0.0  // v1 pos
        && qv[22] == 2.0 && qv[23] == 0.0                   // v1 uv
        && qv[24] == 1.0 && qv[25] == 1.0                   // v2 pos xy
        && qv[34] == 2.0 && qv[35] == 2.0                   // v2 uv
        && qv[36] == 0.0 && qv[37] == 1.0                   // v3 pos y
        && qv[46] == 0.0 && qv[47] == 2.0;                  // v3 uv
    check("cpu: quad interleaved golden", qok);
    var qi = assets::gltf_prim_indices(doc, 1, 0);
    check("cpu: quad indices", qi.len == 6
        && qi[0] == 0 && qi[1] == 1 && qi[2] == 2
        && qi[3] == 2 && qi[4] == 3 && qi[5] == 0);
    var qb = assets::mesh_bounds_of(qv);
    var qbok = qb.min.x == 0.0 && qb.max.x == 1.0
        && qb.min.y == 0.0 && qb.max.y == 1.0
        && qb.min.z == 0.0 && qb.max.z == 0.0;
    var q = 0;
    while q < 4 {
        let p = vec3<f64> { qv[q * 12], qv[q * 12 + 1], qv[q * 12 + 2] };
        qbok = qbok && geometry::aabb_contains_point(qb, p);
        q += 1;
    }
    check("cpu: quad bounds contain vertices", qbok);

    // --- CPU scene walk (ADR-04) ----------------------------------------------
    // Device 0: uploads fail (handle 0, logged to stderr), but the walk
    // invariants hold — one draw per primitive instance, refs and world
    // transforms correct.
    var cd = assets::gltf_scene_draws(doc, 0, 0);
    check("cpu: draw count == prim instances", cd.len == 2);
    check("cpu: draw refs", cd.len == 2
        && cd[0].mesh == 0 && cd[1].mesh == 0        // no device: no upload
        && cd[0].material == 0 && cd[1].material == 1
        && cd[0].node == 1 && cd[1].node == 2
        && cd[0].skin == -1 && cd[1].skin == 0);
    // World transforms: Root T(1,2,3); TriNode identity -> T; QuadNode
    // S(2,2,2) -> T*S. Column-major flat (std mat layout).
    var t0: f32[16] = [1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0,
                       0.0, 0.0, 1.0, 0.0, 1.0, 2.0, 3.0, 1.0];
    var t1: f32[16] = [2.0, 0.0, 0.0, 0.0, 0.0, 2.0, 0.0, 0.0,
                       0.0, 0.0, 2.0, 0.0, 1.0, 2.0, 3.0, 1.0];
    check("cpu: tri world = T(1,2,3)", near16(cd[0].transform, t0));
    check("cpu: quad world = T*S", near16(cd[1].transform, t1));

    // --- graceful failures (everywhere) ---------------------------------------
    check("cpu: verts of bad doc empty",
          assets::gltf_prim_verts(assets::GltfDoc { 0 }, 0, 0).len == 0);
    check("gpu-free: upload without device fails",
          assets::gltf_prim_to_gpu(doc, 0, 0, 0).handle == 0);
    check("gpu-free: wait on 0 false", !assets::mesh_wait(mesh_of(0, 3, 3)));
    check("gpu-free: readback of 0 empty",
          assets::mesh_readback_verts(mesh_of(0, 3, 3)).len == 0);
    check("gpu-free: bad scene empty",
          assets::gltf_scene_draws(doc, 99, 0).len == 0);
    var empty: f32[>..] = [];
    var eb = assets::mesh_bounds_of(empty);
    check("gpu-free: empty bounds degenerate at origin",
          eb.min.x == 0.0 && eb.max.x == 0.0
          && eb.min.y == 0.0 && eb.max.y == 0.0);

    // --- GPU upload (only where a device exists) -------------------------------
    var d = render::init(false, "");
    if d.handle != 0 {
        var m1 = assets::gltf_prim_to_gpu(doc, 0, 0, d.handle);
        var m2 = assets::gltf_prim_to_gpu(doc, 1, 0, d.handle);
        check("gpu: uploads", m1.handle != 0 && m2.handle != 0
              && m1.handle != m2.handle);
        check("gpu: counts", m1.vert_count == 3 && m1.index_count == 3
              && m2.vert_count == 4 && m2.index_count == 6
              && !m1.error && !m2.error);
        check("gpu: bounds match cpu",
              m1.bounds.min.x == tb.min.x && m1.bounds.max.x == tb.max.x
              && m2.bounds.min.y == qb.min.y && m2.bounds.max.y == qb.max.y);
        // Fences signal: the staging-ring upload completed.
        check("gpu: wait", assets::mesh_wait(m1) && assets::mesh_wait(m2));
        check("gpu: fence done", assets::mesh_fence_done(m1)
              && assets::mesh_fence_done(m2));
        // Readback == the CPU conversion bytes (R-ASSET-3's whole point:
        // bytes survive the GPU round trip).
        check("gpu: tri readback == cpu verts",
              eqf(assets::mesh_readback_verts(m1), tv));
        check("gpu: tri readback == cpu indices",
              equ(assets::mesh_readback_indices(m1), ti));
        check("gpu: quad readback == cpu verts",
              eqf(assets::mesh_readback_verts(m2), qv));
        check("gpu: quad readback == cpu indices",
              equ(assets::mesh_readback_indices(m2), qi));
        check("gpu: live count 2", assets::mesh_live_count() == 2);
        assets::mesh_destroy(m1);
        assets::mesh_destroy(m2);
        check("gpu: live count 0", assets::mesh_live_count() == 0);

        // Scene walk with a real device: one upload per (mesh, prim),
        // handles live; wait them before teardown.
        var gd = assets::gltf_scene_draws(doc, 0, d.handle);
        check("gpu: scene draws", gd.len == 2 && gd[0].mesh != 0
              && gd[1].mesh != 0 && gd[0].mesh != gd[1].mesh);
        check("gpu: scene live count", assets::mesh_live_count() == 2);
        check("gpu: scene waits",
              assets::mesh_wait(mesh_of(gd[0].mesh, 3, 3))
              && assets::mesh_wait(mesh_of(gd[1].mesh, 4, 6)));
        assets::mesh_destroy(mesh_of(gd[0].mesh, 3, 3));
        assets::mesh_destroy(mesh_of(gd[1].mesh, 4, 6));
        check("gpu: scene cleaned", assets::mesh_live_count() == 0);
        render::shutdown(d);
    }

    assets::gltf_destroy(doc);
    print("mesh ok");
}
