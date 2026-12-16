// M3-T4 unit: blending & crossfade (R-ANIM-4).
//
// CPU half — pose_mix and the crossfade state machine over two clips
// that share a rig: anim.glb's Walk (LINEAR/STEP) and cubic.glb's
// CUBICSPLINE channels, bound to ONE skeleton by node index (both
// fixtures are built from the same rig template — node 2 "Spine" =
// joint 1, node 3 "Head" = joint 2 — so the cubic clip rides the
// anim skeleton cleanly). Covers:
//   - pose_mix endpoints are BIT-EXACT (w <= 0 copies a, w >= 1
//     copies b); w clamps; midpoints match hand-computed references —
//     position/scale lerp and rotation slerp to exact half-angle
//     quaternions (identity mixed halfway to the fixture's ~90deg Y
//     key is the 45deg-Y quaternion; halfway again, 22.5deg);
//   - the crossfade: weight ramp over duration, both playheads advance
//     (clamped per clip), the mixed pose equals an independent
//     pose_mix of the two evaluated poses BIT-EXACTLY, endpoints land
//     on each clip's pose bit-exactly, playheads keep advancing after
//     the fade completes, negative dt plays the fade backward,
//     set_weight direct control, duration 0 jumps, slot reuse, and
//     clean errors for bad handles/inputs.
//
// GPU half — the readback contract (150's harness shape): the
// crossfade midpoint's palette renders BYTE-IDENTICALLY to the
// palette of an independent pose_mix(poseA, poseB, 0.5) — the GPU
// blend midpoint matches the CPU pose pipeline — and differs from
// BOTH endpoint renders by a pixel-count floor (the blend is a real
// intermediate, not a snap to an endpoint).
//
// Headless: the CPU half always runs; SKIPs before the GPU half
// without a Vulkan device (run_tests' convention).

import engine from "../../..";
import engine.anim;
import engine.assets;
import engine.render;
import mat;   // look_at/perspective (bare, as 140/150 import it)
import math;  // NAN/INF (the bad-input checks)
import std;

// (embed_file paths are relative to this file's directory.)
const ANIM:  const u8[:] = embed_file("../../../test/fixtures/gltf/anim.glb");
const CUBIC: const u8[:] = embed_file("../../../test/fixtures/gltf/cubic.glb");
const SKIN:  const u8[:] = embed_file("../../../test/fixtures/gltf/skin.glb");

const TIMEOUT: i64 = 1000000000;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

// f32 compare with slack (the fixtures' rotation quaternions carry a
// rounded sin/cos 45; 85/150's tolerance).
fn near(a: f32, b: f32) -> bool {
    let d = a - b;
    if d < 0.0 { return -d < 1e-6; }
    return d < 1e-6;
}

fn contains(hay: const u8[:], needle: const u8[:]) -> bool {
    if needle.len > hay.len { return false; }
    for i in 0..hay.len - needle.len + 1 {
        var hit = true;
        for k in 0..needle.len {
            if hay[i + k] != needle[k] { hit = false; break; }
        }
        if hit { return true; }
    }
    return false;
}

fn bytes_eq(a: const u8[:], b: const u8[:]) -> bool {
    if a.len != b.len { return false; }
    for i in 0..a.len {
        if a[i] != b[i] { return false; }
    }
    return true;
}

fn pose_eq(a: f32[:], b: f32[:]) -> bool {
    if a.len != b.len { return false; }
    for i in 0..a.len {
        if a[i] != b[i] { return false; }
    }
    return true;
}

fn near3(a: f32[:], at: i64, x: f32, y: f32, z: f32) -> bool {
    return near(a[at], x) && near(a[at + 1], y) && near(a[at + 2], z);
}

// Walk pose slots (all-identity bind): joint j occupies pose[j*10..].
const J_HIP:   i64 = 0;
const J_SPINE: i64 = 1;
const J_HEAD:  i64 = 2;

// Half-angle ground truths (hand-computed, independent of the
// engine's slerp): slerp(identity, ~90deg-Y, 0.5) is 45deg about Y,
// and slerp(identity, 45deg-Y, 0.5) is 22.5deg about Y. A rotation of
// theta about Y is (0, sin(theta/2), 0, cos(theta/2)).
const Q45_Y: f32 = 0.3826834;  // sin(22.5deg)
const Q45_W: f32 = 0.9238795;  // cos(22.5deg)
const Q22_Y: f32 = 0.1950903;  // sin(11.25deg)
const Q22_W: f32 = 0.9807853;  // cos(11.25deg)

// mat4 <-> float16 helpers (140/150's): column-major.
fn mat4_f32(m: vec4<f64>[4]) -> f32[16] {
    return [m[0].x as f32, m[0].y as f32, m[0].z as f32, m[0].w as f32,
            m[1].x as f32, m[1].y as f32, m[1].z as f32, m[1].w as f32,
            m[2].x as f32, m[2].y as f32, m[2].z as f32, m[2].w as f32,
            m[3].x as f32, m[3].y as f32, m[3].z as f32, m[3].w as f32];
}

// One full frame: draw `mesh` once through `pipe` with the `lights`
// slice as the palette/payload, read the swapchain image back
// (150's helper shape).
fn draw_frame(sc: render::Swapchain&, rp: render::RenderPass&,
              fbh:    const u64[:], pipe: render::Pipeline&, mesh: u64,
              matblk: const f32[:], frameb: const f32[:],
              world:  const f32[:], lights: const f32[:],
              rb: render::Readback&, W: i64, H: i64) -> u8[>..] {
    let fidx = render::begin_frame(sc, TIMEOUT);
    check("begin_frame", fidx >= 0);
    var fb = render::Framebuffer { handle: fbh[fidx as i32], error: [] };
    render::begin_pass(sc, rp, fb, 0, 0, W as u32, H as u32,
                       0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(pipe);
    var tex5:  u64[>..] = [0, 0, 0, 0, 0];
    var samp5: u64[>..] = [0, 0, 0, 0, 0];
    let r = render::draw_mesh(sc, pipe, mesh, matblk, frameb,
                              tex5, samp5, world, lights);
    check("draw_mesh", r == 0);
    render::end_pass(sc);
    render::readback_record(rb, sc, fidx as i32);
    check("end_frame", render::end_frame(sc, fidx) == 0);
    check("wait_idle", render::wait_idle(sc, TIMEOUT) == 0);
    var gpu: u8[>..] = [];
    gpu.resize(W * H * 4, 0);
    let got = render::readback_read(rb, gpu);
    check("readback size", got == W * H * 4);
    return gpu;
}

// Pixels where the two frames differ by >= 8 on any channel (150's
// diff metric).
fn diff_count(a: const u8[:], b: const u8[:]) -> i64 {
    var n: i64 = 0;
    var p: i64 = 0;
    while p < a.len / 4 {
        var mx: i64 = 0;
        for c in 0..3 {
            let av: i64 = a[p * 4 + c];
            let bv: i64 = b[p * 4 + c];
            var dd = av - bv;
            if dd < 0 { dd = -dd; }
            if dd > mx { mx = dd; }
        }
        if mx >= 8 { n += 1; }
        p += 1;
    }
    return n;
}

fn main() {
    // --- fixtures: Walk + Cubic on ONE skeleton (shared rig template) ----------
    var doc = assets::gltf_load_mem(ANIM);
    check("load anim.glb", doc.handle != 0);
    var skel = anim::skeleton_load(doc, 0);
    check("skeleton", skel != 0 && anim::skeleton_joint_count(skel) == 5);
    var clip_a = anim::clip_load(doc, 0, skel);
    check("clip A (Walk)", clip_a != 0 && anim::clip_duration(clip_a) == 2.0);
    var cdoc = assets::gltf_load_mem(CUBIC);
    check("load cubic.glb", cdoc.handle != 0);
    // The cubic clip rides the ANIM skeleton: clip_load binds channels
    // by node index, and both fixtures share the rig layout (node 2 =
    // Spine = joint 1, node 3 = Head = joint 2).
    var clip_b = anim::clip_load(cdoc, 0, skel);
    check("clip B (Cubic)", clip_b != 0 && anim::clip_duration(clip_b) == 2.0);
    var bt0 = anim::clip_track(clip_b, 0);
    var bt1 = anim::clip_track(clip_b, 1);
    check("clip B binding",
        bt0.joint == J_SPINE && bt0.path == assets::PATH_TRANSLATION
        && bt0.interp == assets::INTERP_CUBICSPLINE
        && bt1.joint == J_HEAD && bt1.path == assets::PATH_ROTATION
        && bt1.interp == assets::INTERP_CUBICSPLINE);

    // --- pose_mix ----------------------------------------------------------------
    var p0 = anim::pose_at(skel, clip_a, 0.0);   // the bind pose
    var p05 = anim::pose_at(skel, clip_a, 0.5);  // Spine (0,1,0), Head 45deg Y
    var p2 = anim::pose_at(skel, clip_a, 2.0);   // Head ~90deg Y, Hip scale 2

    // Endpoints are bit-exact copies (no interpolate-then-round-trip).
    check("mix w=0 exact", pose_eq(anim::pose_mix(p0, p2, 0.0), p0));
    check("mix w=1 exact", pose_eq(anim::pose_mix(p0, p2, 1.0), p2));
    // Weight clamps into [0, 1].
    check("mix clamp low", pose_eq(anim::pose_mix(p0, p2, -1.0), p0));
    check("mix clamp high", pose_eq(anim::pose_mix(p0, p2, 2.0), p2));

    // Midpoint vs hand-computed references. Spine (0,0,0)+(0,1,0) lerps
    // to (0, 0.5, 0) exactly; Head slerps identity -> 45deg-Y halfway
    // to 22.5deg-Y; Hip scale holds 1.
    var m = anim::pose_mix(p0, p05, 0.5);
    check("mix mid spine", near3(m, J_SPINE * 10, 0.0, 0.5, 0.0));
    check("mix mid head 22.5",
        near(m[J_HEAD * 10 + 3], 0.0)
        && near(m[J_HEAD * 10 + 4], Q22_Y)
        && near(m[J_HEAD * 10 + 5], 0.0)
        && near(m[J_HEAD * 10 + 6], Q22_W));
    check("mix mid hip scale", near3(m, J_HIP * 10 + 7, 1.0, 1.0, 1.0));

    // Bind -> end halfway: Hip scale 1 -> 2 lerps to 1.5; Head
    // identity -> ~90deg-Y slerps halfway to 45deg-Y.
    m = anim::pose_mix(p0, p2, 0.5);
    check("mix mid2 hip scale", near3(m, J_HIP * 10 + 7, 1.5, 1.5, 1.5));
    check("mix mid2 head 45",
        near(m[J_HEAD * 10 + 4], Q45_Y) && near(m[J_HEAD * 10 + 6], Q45_W));
    check("mix mid2 spine home", near3(m, J_SPINE * 10, 0.0, 0.0, 0.0));

    // Clean errors: mismatched lengths, non-multiple-of-10, non-finite w.
    var short: f32[>..] = [];
    short.resize(45, 0.0); // != 50 (mismatch) and not a multiple of 10
    check("mix length mismatch", anim::pose_mix(p0, short, 0.5).len == 0
        && contains(anim::last_error(), "lengths differ"));
    check("mix length mod 10", anim::pose_mix(short, short, 0.5).len == 0
        && contains(anim::last_error(), "multiple of 10"));
    check("mix NaN weight", anim::pose_mix(p0, p0, NAN).len == 0
        && contains(anim::last_error(), "finite"));
    check("mix INF weight", anim::pose_mix(p0, p0, INF).len == 0);

    // --- crossfade ---------------------------------------------------------------
    var xf = anim::crossfade_new(skel, clip_a, clip_b, 1.0);
    check("xf new", xf != 0 && anim::crossfade_valid(xf)
        && anim::crossfade_weight(xf) == 0.0
        && anim::crossfade_time(xf, 0) == 0.0
        && anim::crossfade_time(xf, 1) == 0.0
        && !anim::crossfade_done(xf)
        && anim::crossfade_clip(xf, 0) == clip_a
        && anim::crossfade_clip(xf, 1) == clip_b
        && anim::crossfade_skeleton(xf) == skel
        && anim::crossfade_duration(xf) == 1.0);
    // Weight 0: the pose is clip A's, bit-exactly.
    check("xf w0 pose", pose_eq(anim::crossfade_pose(xf), p0));

    // Halfway: weight 0.5, both playheads at 0.5; the pose equals an
    // INDEPENDENT pose_mix of the two evaluated poses bit-exactly.
    check("xf update", anim::crossfade_update(xf, 0.5));
    check("xf half state", near(anim::crossfade_weight(xf), 0.5)
        && near(anim::crossfade_time(xf, 0), 0.5)
        && near(anim::crossfade_time(xf, 1), 0.5)
        && !anim::crossfade_done(xf));
    var ref = anim::pose_mix(anim::pose_at(skel, clip_a, 0.5),
                             anim::pose_at(skel, clip_b, 0.5), 0.5);
    check("xf half pose == independent mix", pose_eq(anim::crossfade_pose(xf), ref));
    // Hand-computed midpoint: Spine (0,1,0) + cubic ramp (0.5,0,0)
    // lerp to (0.25, 0.5, 0).
    var xp = anim::crossfade_pose(xf);
    check("xf half spine", near3(xp, J_SPINE * 10, 0.25, 0.5, 0.0));

    // Complete: weight 1, the pose is clip B's bit-exactly; the
    // playheads keep advancing (clamped per clip).
    check("xf finish", anim::crossfade_update(xf, 0.5)
        && anim::crossfade_weight(xf) == 1.0 && anim::crossfade_done(xf));
    check("xf w1 pose", pose_eq(anim::crossfade_pose(xf),
                                anim::pose_at(skel, clip_b, 1.0)));
    anim::crossfade_update(xf, 0.5);
    check("xf post-fade advances", near(anim::crossfade_time(xf, 0), 1.5)
        && near(anim::crossfade_time(xf, 1), 1.5)
        && anim::crossfade_done(xf));

    // Clamping: a huge dt lands both playheads at their clips' ends;
    // a huge negative dt back to the starts, weight back to 0.
    var xf2 = anim::crossfade_new(skel, clip_a, clip_b, 0.5);
    anim::crossfade_update(xf2, 10.0);
    check("xf clamp high", anim::crossfade_time(xf2, 0) == 2.0
        && anim::crossfade_time(xf2, 1) == 2.0
        && anim::crossfade_weight(xf2) == 1.0);
    anim::crossfade_update(xf2, -10.0);
    check("xf clamp low", anim::crossfade_time(xf2, 0) == 0.0
        && anim::crossfade_time(xf2, 1) == 0.0
        && anim::crossfade_weight(xf2) == 0.0);

    // set_weight: direct control (clamped; NaN rejected).
    check("xf set_weight", anim::crossfade_set_weight(xf2, 0.25)
        && near(anim::crossfade_weight(xf2), 0.25));
    anim::crossfade_set_weight(xf2, 5.0);
    check("xf set_weight clamp high", anim::crossfade_weight(xf2) == 1.0);
    anim::crossfade_set_weight(xf2, -1.0);
    check("xf set_weight clamp low", anim::crossfade_weight(xf2) == 0.0);
    check("xf set_weight NaN", !anim::crossfade_set_weight(xf2, NAN));

    // Reverse fade: positive then negative dt walks the weight back.
    var xf4 = anim::crossfade_new(skel, clip_a, clip_b, 1.0);
    anim::crossfade_update(xf4, 0.5);
    anim::crossfade_update(xf4, -0.25);
    check("xf reverse", near(anim::crossfade_weight(xf4), 0.25)
        && near(anim::crossfade_time(xf4, 0), 0.25));

    // Duration 0: the first non-negative update jumps to B.
    var xf3 = anim::crossfade_new(skel, clip_a, clip_b, 0.0);
    check("xf instant", anim::crossfade_update(xf3, 0.1)
        && anim::crossfade_weight(xf3) == 1.0
        && pose_eq(anim::crossfade_pose(xf3),
                   anim::pose_at(skel, clip_b, 0.1)));

    // Bad construction.
    check("xf bad skel", anim::crossfade_new(0, clip_a, clip_b, 1.0) == 0
        && contains(anim::last_error(), "invalid skeleton"));
    check("xf bad clip a", anim::crossfade_new(skel, 0, clip_b, 1.0) == 0
        && contains(anim::last_error(), "invalid clip"));
    check("xf bad clip b", anim::crossfade_new(skel, clip_a, 0, 1.0) == 0
        && contains(anim::last_error(), "invalid clip"));
    check("xf bad duration", anim::crossfade_new(skel, clip_a, clip_b, -1.0) == 0
        && contains(anim::last_error(), "duration"));
    check("xf NaN duration", anim::crossfade_new(skel, clip_a, clip_b, NAN) == 0);

    // Invalid handles.
    check("xf invalid accessors", !anim::crossfade_valid(0)
        && anim::crossfade_weight(0) == -1.0
        && anim::crossfade_time(0, 0) == -1.0
        && anim::crossfade_time(xf, 5) == -1.0
        && anim::crossfade_clip(0, 0) == 0
        && anim::crossfade_clip(xf, -1) == 0
        && anim::crossfade_skeleton(0) == 0
        && anim::crossfade_duration(0) == 0.0
        && !anim::crossfade_done(0)
        && !anim::crossfade_update(0, 0.1)
        && !anim::crossfade_set_weight(0, 0.5)
        && !anim::crossfade_delete(0)
        && anim::crossfade_pose(0).len == 0);
    check("xf update NaN dt", !anim::crossfade_update(xf, NAN)
        && contains(anim::last_error(), "finite"));
    check("xf set_weight INF", !anim::crossfade_set_weight(xf, INF));

    // Delete + slot reuse.
    check("xf delete", anim::crossfade_delete(xf3)
        && !anim::crossfade_valid(xf3)
        && !anim::crossfade_delete(xf3));
    var xf5 = anim::crossfade_new(skel, clip_a, clip_b, 1.0);
    check("xf slot reuse", xf5 == xf3);
    anim::crossfade_delete(xf5);
    anim::crossfade_delete(xf2);
    anim::crossfade_delete(xf4);
    anim::crossfade_delete(xf);

    // --- the GPU readback suite ---------------------------------------------------
    var sdoc = assets::gltf_load_mem(SKIN);
    check("load skin.glb", sdoc.handle != 0);
    var sskel = anim::skeleton_load(sdoc, 0);
    check("skin skeleton", sskel != 0);
    var swalk = anim::clip_load(sdoc, 0, sskel);
    check("skin clip", swalk != 0);
    // The cubic clip on the skin skeleton too (same rig template).
    var scubic = anim::clip_load(cdoc, 0, sskel);
    check("skin cubic clip", scubic != 0);

    var d = render::init(false, "");
    if d.handle == 0 {
        assets::gltf_destroy(doc);
        assets::gltf_destroy(cdoc);
        assets::gltf_destroy(sdoc);
        render::shutdown(d);
        print("SKIP no Vulkan device");
        return;
    }
    var hs = render::headless_surface(d);
    var sc = render::swapchain_create(d, hs, 128, 128);
    if sc.handle == 0 || hs == 0 {
        assets::gltf_destroy(doc);
        assets::gltf_destroy(cdoc);
        assets::gltf_destroy(sdoc);
        render::surface_destroy(hs);
        render::shutdown(d);
        print("SKIP no headless surface");
        return;
    }
    let info = render::info(sc);
    let W = info.width as i64;
    let H = info.height as i64;
    let fmt = info.format;

    // The fixture's skinned quad (150's asset path).
    let sverts = assets::gltf_prim_verts(sdoc, 0, 0);
    let sidx = assets::gltf_prim_indices(sdoc, 0, 0);
    let sskin = assets::gltf_prim_skin_verts(sdoc, 0, 0);
    check("skin quad", sverts.len == 4 * assets::MESH_VERTEX_FLOATS
        && sidx.len == 6 && sskin.len == 4 * assets::MESH_SKIN_FLOATS);
    let skin_mesh = assets::mesh_upload_skin(d.handle, sverts, 4, sskin,
                                             sidx, 6);
    check("skin mesh upload", skin_mesh.handle != 0);
    check("skin mesh waited", assets::mesh_wait(skin_mesh));
    assets::gltf_destroy(doc);
    assets::gltf_destroy(cdoc);
    assets::gltf_destroy(sdoc);

    var rp = render::render_pass_create(d, fmt, 126);
    check("render pass", rp.handle != 0);
    var pipe_skin = render::mesh_pipeline_skin(d, rp);
    check("skin pipeline", pipe_skin.handle != 0);
    let rb = render::readback_create(d, sc, info.width, info.height);
    check("readback", rb.handle != 0);
    var fbh: u64[>..] = [];
    var i:   i32      = 0;
    while i < info.image_count {
        var fb = render::framebuffer_create(d, rp, sc, i);
        if fb.handle != 0 { fbh.push(fb.handle); }
        i = i + 1;
    }
    check("framebuffers", fbh.len == info.image_count);

    // Camera + blocks (150's): the quad faces +Z, camera looks down
    // -Z, sun behind the camera; IDENTITY world push (the palette
    // carries world-space joint transforms).
    let eye = vec3<f64> { 0.0, 0.0, 3.0 };
    let view = look_at(eye, vec3<f64> { 0.0, 0.0, 0.0 },
                       vec3<f64> { 0.0, 1.0, 0.0 });
    let proj = perspective(1.1344640137963142, (W as f64) / H, 0.1, 15.0);
    var frame48: f32[48] = [0.0; 48];
    let vf = mat4_f32(view);
    let pf = mat4_f32(proj);
    var k: i64 = 0;
    while k < 16 { frame48[k] = vf[k]; frame48[k + 16] = pf[k]; k += 1; }
    frame48[34] = 1.0; // light_dir = +Z
    frame48[36] = 1.0; frame48[37] = 1.0; frame48[38] = 1.0;
    frame48[42] = 3.0; // cam_pos
    let w_ident: f32[16] = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1];
    var mat_white: f32[16] = [1.0, 1.0, 1.0, 1.0,
                              0.0, 1.0,
                              0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
                              1.0, 1.0, 0.0, 0.0];

    // The three palettes: clip A at t=0.5, clip B at t=0.5, and the
    // blend midpoint two ways — the crossfade object and an
    // independent pose_mix of the same two evaluated poses.
    var pose_a5 = anim::pose_at(sskel, swalk, 0.5);
    var pose_b5 = anim::pose_at(sskel, scubic, 0.5);
    var pal_a: f32[>..] = [];
    pal_a.resize(1024, 0.0);
    check("palette A", anim::skeleton_palette(sskel, pose_a5, pal_a));
    var pal_b: f32[>..] = [];
    pal_b.resize(1024, 0.0);
    check("palette B", anim::skeleton_palette(sskel, pose_b5, pal_b));
    var xg = anim::crossfade_new(sskel, swalk, scubic, 1.0);
    anim::crossfade_update(xg, 0.5); // weight 0.5, both times 0.5
    var pal_x: f32[>..] = [];
    pal_x.resize(1024, 0.0);
    check("palette xf", anim::skeleton_palette(sskel,
        anim::crossfade_pose(xg), pal_x));
    var pal_m: f32[>..] = [];
    pal_m.resize(1024, 0.0);
    check("palette mix", anim::skeleton_palette(sskel,
        anim::pose_mix(pose_a5, pose_b5, 0.5), pal_m));

    let gpu_a = draw_frame(sc, rp, fbh, pipe_skin, skin_mesh.handle,
                           mat_white, frame48, w_ident, pal_a, rb, W, H);
    let gpu_b = draw_frame(sc, rp, fbh, pipe_skin, skin_mesh.handle,
                           mat_white, frame48, w_ident, pal_b, rb, W, H);
    let gpu_x = draw_frame(sc, rp, fbh, pipe_skin, skin_mesh.handle,
                           mat_white, frame48, w_ident, pal_x, rb, W, H);
    let gpu_m = draw_frame(sc, rp, fbh, pipe_skin, skin_mesh.handle,
                           mat_white, frame48, w_ident, pal_m, rb, W, H);

    // The GPU blend midpoint matches the CPU pose pipeline byte-exactly
    // (the crossfade object and the independent mix feed identical
    // palettes).
    check("GPU blend == CPU mix (byte-exact)", bytes_eq(gpu_x, gpu_m));
    // ...and is a REAL intermediate: it differs from both endpoint
    // renders by a pixel floor (the midpoint shears the quad between
    // Walk's (0,1,0) Spine and Cubic's (0.5,0,0)).
    check("blend differs from A", diff_count(gpu_x, gpu_a) > 100);
    check("blend differs from B", diff_count(gpu_x, gpu_b) > 100);

    anim::crossfade_delete(xg);
    print("blend ok");
}
