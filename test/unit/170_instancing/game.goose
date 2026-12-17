// 170_instancing — M3-T6 (R-ANIM-6): skeleton sharing & instancing.
//
// The sharing contract, end to end: ONE skeleton resource (CPU-only —
// skeletons never own GPU buffers; the per-entity palette rides each
// draw's binding-14 payload) and ONE mesh GPU allocation shared by TEN
// animated entities, each with its own palette state (its own machine
// at its own playhead), drawn TEN times in one frame.
//
// CPU half: ten machines over one skin.glb skeleton — every machine
// reports the shared skeleton/clip handles (skeleton_live_count stays
// 1), each advances to its own time (dt = i * 0.1), and the ten
// palettes differ per entity (each vs the bind pose; the spine
// translation anchors machine 5 at t=0.5's (0,1,0) and machine 9 on
// the clip's descending leg).
//
// GPU half (150's harness shape): the skin quad uploaded ONCE
// (mesh_live_count 0 -> 1), one frame of ten draws — same mesh
// handle, identity world push (skinned draws ignore it), ten palettes
// each carrying its entity's playhead AND placement (the instance
// translation baked into every joint slot) — then:
//   - stats: draw_calls == 10, triangles == 20, vertices == 60 (the
//     per-frame draw budget is 32 per slot — ten fit);
//   - mesh_live_count STILL 1 (drawing allocates nothing) and a second
//     upload DOES count (2) until destroyed — the counter is honest,
//     the sharing contract is what keeps it at one;
//   - per-instance pixel coverage: every instance's screen window
//     holds quad pixels (the instances sit at distinct screen x).
//
// Headless: the CPU half always runs; SKIPs before the GPU half
// without a Vulkan device (run_tests' convention).

import engine from "../../..";
import engine.anim;
import engine.assets;
import engine.render;
import mat;   // look_at/perspective/mat4_f32's inputs (150's shape)
import std;

// (embed_file paths are relative to this file's directory.)
const SKIN: const u8[:] = embed_file("../../../test/fixtures/gltf/skin.glb");

const TIMEOUT: i64 = 1000000000;
const N:       i64 = 10; // the instance count (the spec's ten)

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

fn near(a: f32, b: f32) -> bool {
    let d = a - b;
    if d < 0.0 { return -d < 1e-6; }
    return d < 1e-6;
}

// The palettes differ: at least one float of the 1024-slot payload.
fn pal_differs(a: f32[:], b: f32[:]) -> bool {
    if a.len != b.len || a.len != 1024 { return false; }
    for i in 0..1024 {
        if a[i] != b[i] { return true; }
    }
    return false;
}

// mat4 <-> float16 (150's): column-major, the layout the world push
// and the palette use.
fn mat4_f32(m: vec4<f64>[4]) -> f32[16] {
    return [m[0].x as f32, m[0].y as f32, m[0].z as f32, m[0].w as f32,
            m[1].x as f32, m[1].y as f32, m[1].z as f32, m[1].w as f32,
            m[2].x as f32, m[2].y as f32, m[2].z as f32, m[2].w as f32,
            m[3].x as f32, m[3].y as f32, m[3].z as f32, m[3].w as f32];
}

fn main() {
    // --- CPU half: one skeleton, ten machines, ten palette states ------
    var doc = assets::gltf_load_mem(SKIN);
    check("load skin.glb", doc.handle != 0);
    var skel = anim::skeleton_load(doc, 0);
    check("skeleton", skel != 0 && anim::skeleton_valid(skel));
    check("one skeleton allocation", anim::skeleton_live_count() == 1);
    var clip = anim::clip_load(doc, 0, skel);
    check("clip", clip != 0 && anim::clip_duration(clip) == 2.0);

    // Ten animated entities over the ONE skeleton: every machine
    // reports the shared handles; the skeleton count never grows.
    var ms: u32[10] = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
    for i in 0..10 {
        var m = anim::machine_new(skel);
        check("machine new", m != 0);
        var s0 = anim::machine_add_state(m, "walk", clip,
                                         anim::LOOP_WRAP, 1.0);
        check("state", s0 == 0);
        check("entry", anim::machine_set_entry(m, s0));
        check("start", anim::machine_start(m));
        check("shared skeleton", anim::machine_skeleton(m) == skel);
        check("shared clip", anim::machine_state_clip(m, 0) == clip);
        ms[i] = m;
    }
    check("ten machines, one skeleton", anim::skeleton_live_count() == 1);

    // Per-entity palette state: each machine advances to its own time
    // (a single update of dt = i * 0.1; the state's playback speed is
    // 1.0), so the ten palettes are ten distinct animation states.
    var pal: f32[>..] = [];
    pal.resize(1024, 0.0);
    var pal_bind: f32[>..] = [];
    pal_bind.resize(1024, 0.0);
    for i in 0..10 {
        check("update", anim::machine_update(ms[i], i * 0.1, 1.0));
        check("own playhead",
            near(anim::machine_state_time(ms[i]), i * 0.1));
        check("palette",
            anim::skeleton_palette(skel, anim::machine_pose(ms[i]), pal));
        if i == 0 {
            // The bind pose (t=0): the reference every other palette
            // must differ from.
            for k in 0..1024 { pal_bind[k] = pal[k]; }
        } else {
            check("palette differs per entity", pal_differs(pal, pal_bind));
        }
    }
    // The playheads are the clip's own times (150's ground truth):
    // machine 5 (t=0.5) holds the Spine's (0,1,0) key — palette slot
    // 1's translation y (float 29) is 1.0; machine 9 (t=0.9) is on the
    // descending leg at 0.2.
    anim::skeleton_palette(skel, anim::machine_pose(ms[5]), pal);
    check("machine 5 at t=0.5", pal[29] == 1.0);
    anim::skeleton_palette(skel, anim::machine_pose(ms[9]), pal);
    check("machine 9 at t=0.9", near(pal[29], 0.2));

    // --- GPU half: one mesh allocation, ten draws, ten draw calls ------
    var d = render::init(false, "");
    if d.handle == 0 {
        assets::gltf_destroy(doc);
        render::shutdown(d);
        print("SKIP no Vulkan device");
        return;
    }
    var hs = render::headless_surface(d);
    var sc = render::swapchain_create(d, hs, 128, 128);
    if sc.handle == 0 || hs == 0 {
        assets::gltf_destroy(doc);
        render::surface_destroy(hs);
        render::shutdown(d);
        print("SKIP no headless surface");
        return;
    }
    let info = render::info(sc);
    let W = info.width as i64;
    let H = info.height as i64;
    let fmt = info.format;

    // The skin quad uploaded ONCE (150's asset path): the sharing
    // contract is what keeps this at one allocation — the counter
    // counts EVERY upload, shared or not.
    check("mesh live baseline", assets::mesh_live_count() == 0);
    let sverts = assets::gltf_prim_verts(doc, 0, 0);
    check("skin quad verts", sverts.len == 4 * assets::MESH_VERTEX_FLOATS);
    let sidx = assets::gltf_prim_indices(doc, 0, 0);
    check("skin quad indices", sidx.len == 6);
    let sskin = assets::gltf_prim_skin_verts(doc, 0, 0);
    check("skin quad attrs", sskin.len == 4 * assets::MESH_SKIN_FLOATS);
    let mesh = assets::mesh_upload_skin(d.handle, sverts, 4, sskin,
                                        sidx, 6);
    check("skin mesh upload", mesh.handle != 0);
    check("skin mesh waited", assets::mesh_wait(mesh));
    check("single mesh allocation", assets::mesh_live_count() == 1);
    assets::gltf_destroy(doc);

    var rp = render::render_pass_create(d, fmt, 126);
    check("render pass", rp.handle != 0);
    var pipe = render::mesh_pipeline_skin(d, rp);
    check("skin pipeline", pipe.handle != 0);
    let rb = render::readback_create(d, sc, info.width, info.height);
    check("readback", rb.handle != 0);

    // Framebuffers for the swapchain images begin_frame hands back.
    var fbh: u64[>..] = [];
    var i:   i32      = 0;
    while i < info.image_count {
        var fb = render::framebuffer_create(d, rp, sc, i);
        if fb.handle != 0 { fbh.push(fb.handle); }
        i = i + 1;
    }
    check("framebuffers", fbh.len == info.image_count);

    // --- camera + blocks --------------------------------------------------
    // The quad faces +Z at the origin, 2x2 units; the camera looks
    // down -Z from z=25 (far enough for the ten-wide instance row:
    // x -13.5..+13.5); the sun is behind the camera (NoL = 1).
    let eye = vec3<f64> { 0.0, 0.0, 25.0 };
    let view = look_at(eye, vec3<f64> { 0.0, 0.0, 0.0 },
                       vec3<f64> { 0.0, 1.0, 0.0 });
    let proj = perspective(1.1344640137963142, (W as f64) / H, 0.1, 60.0);
    // The pbr_skin variant's 48-float frame block (150's): view, proj,
    // light_dir (TOWARD), light_color, cam_pos, fog (off).
    var frame48: f32[48] = [0.0; 48];
    let vf = mat4_f32(view);
    let pf = mat4_f32(proj);
    var k: i64 = 0;
    while k < 16 { frame48[k] = vf[k]; frame48[k + 16] = pf[k]; k += 1; }
    frame48[34] = 1.0; // light_dir = +Z
    frame48[36] = 1.0; frame48[37] = 1.0; frame48[38] = 1.0;
    frame48[42] = 25.0; // cam_pos
    // Material: white albedo, metallic 0, roughness 1 (150's).
    var mat_white: f32[16] = [1.0, 1.0, 1.0, 1.0,
                              0.0, 1.0,
                              0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
                              1.0, 1.0, 0.0, 0.0];

    // --- the frame: ten draws of ONE mesh handle ---------------------------
    // Each draw carries its entity's palette (rebuilt from that
    // machine's own pose) with the entity's placement baked into it:
    // skinned draws ignore the world push (the palette carries the
    // world-space joint transforms — 150's contract), so the instance
    // translation rides the palette: T x P only shifts each slot's
    // translation column (float 12 of every 16-float slot) for an
    // affine P. The mesh handle is the same for all ten draws — the
    // GPU buffers are shared, the palette state is not.
    let w_ident: f32[16] = [1, 0, 0, 0,
                            0, 1, 0, 0,
                            0, 0, 1, 0,
                            0, 0, 0, 1];
    render::stats_reset();
    let fidx = render::begin_frame(sc, TIMEOUT);
    check("begin_frame", fidx >= 0);
    var fb = render::Framebuffer { handle: fbh[fidx as i32], error: [] };
    render::begin_pass(sc, rp, fb, 0, 0, W as u32, H as u32,
                       0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(pipe);
    var tex5:  u64[>..] = [0, 0, 0, 0, 0];
    var samp5: u64[>..] = [0, 0, 0, 0, 0];
    for j in 0..10 {
        check("entity palette",
            anim::skeleton_palette(skel, anim::machine_pose(ms[j]), pal));
        // Bake the placement (x_j, 0, 0), x_j = (j - 4.5)*3, into
        // every joint slot's translation column.
        let xj = (j - 4.5) * 3.0;
        for s in 0..64 { pal[s * 16 + 12] += xj; }
        check("instance draw",
            render::draw_mesh(sc, pipe, mesh.handle, mat_white, frame48,
                              tex5, samp5, w_ident, pal) == 0);
    }
    render::end_pass(sc);
    render::readback_record(rb, sc, fidx as i32);
    check("end_frame", render::end_frame(sc, fidx) == 0);
    check("wait_idle", render::wait_idle(sc, TIMEOUT) == 0);
    var gpu: u8[>..] = [];
    gpu.resize(W * H * 4, 0);
    let got = render::readback_read(rb, gpu);
    check("readback size", got == W * H * 4);

    // The frame stats: exactly ten recorded draws (2 triangles and 6
    // index-count vertices each — the quad's geometry, ten times).
    var st = render::RenderStats { draw_calls: 0, triangles: 0,
                                   vertices: 0 };
    render::stats_get(st);
    check("ten draw calls", st.draw_calls == 10);
    check("twenty triangles", st.triangles == 20);
    check("sixty vertices", st.vertices == 60);

    // Drawing allocated nothing: still one mesh slot, still one
    // skeleton.
    check("draws allocate no mesh", assets::mesh_live_count() == 1);
    check("draws allocate no skeleton", anim::skeleton_live_count() == 1);

    // The counter is honest: a SECOND upload of the same data does
    // allocate (2 slots) — the sharing contract, not the counter, is
    // what keeps the count at one.
    let mesh2 = assets::mesh_upload_skin(d.handle, sverts, 4, sskin,
                                         sidx, 6);
    check("second upload", mesh2.handle != 0);
    check("second allocation counted", assets::mesh_live_count() == 2);
    assets::mesh_destroy(mesh2);
    check("destroy returns to one", assets::mesh_live_count() == 1);

    // --- per-instance coverage: all ten rendered, at ten positions -----
    // Instance j sits at world x = (j - 4.5)*3; the screen x of a
    // point at (x, y, 0) from this camera is 64 + K*x with
    // K = 64 / tan(fov/2) / 25 = 4.0184 (tan(0.5672320) = 0.637070).
    // The quad spans y -1..+2 (the clip shears the top edge up to
    // +1) -> screen y ~56..68; the window is generous (y 40..88,
    // x +-7 px) and the floor (10 px) far below the ~64-px quad.
    let kv = 64.0 / 0.637070 / 25.0;
    for j in 0..10 {
        let cx = (64.0 + kv * (j - 4.5) * 3.0) as i64;
        var n_cover: i64 = 0;
        var y:       i64 = 40;
        while y < 88 {
            var x: i64 = cx - 7;
            while x < cx + 8 {
                if x >= 0 && x < W {
                    let o = (y * W + x) * 4;
                    if gpu[o] != 0 || gpu[o + 1] != 0
                        || gpu[o + 2] != 0 {
                        n_cover += 1;
                    }
                }
                x += 1;
            }
            y += 1;
        }
        check("instance renders", n_cover > 10);
    }

    // Cleanup: machine slots reuse (the ten entities' handles go back
    // to the pool), the shared mesh frees, the skeleton/clip resources
    // live on (append-only arenas — no delete API in v1).
    anim::machine_delete(ms[0]);
    var mr = anim::machine_new(skel);
    check("machine slot reuse", mr == ms[0]);
    anim::machine_delete(mr);
    for j in 1..10 {
        check("machine delete", anim::machine_delete(ms[j]));
    }
    assets::mesh_destroy(mesh);
    check("mesh freed", assets::mesh_live_count() == 0);

    print("instancing ok");
}
