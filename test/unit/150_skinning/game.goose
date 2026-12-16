// 150_skinning — M3-T2 (R-ANIM-2): GPU skinning end to end.
//
// The CPU half is the pose/payload ground truth: skin.glb's rig (the
// M3-T1 skeleton with identity node TRSs and identity IBMs — the bind
// pose is exact) plus the Walk clip give pose_at's per-joint TRS
// (bind at t=0, Spine (0,1,0) + Head 45 deg at t=0.5, the STEP scale
// (2,2,2) at the end, clamped outside) and skeleton_palette's 64-slot
// palette (all-identity at t=0, T(0,1,0) in slot 1 at t=0.5).
// stress64.glb pins the palette budget: a 64-joint chain fills all 64
// slots.
//
// The GPU half is the readback contract (140's harness shape):
//   1. the pbr_skin variant with the IDENTITY palette renders the
//      skin mesh BYTE-EXACTLY like the default variant renders the
//      same mesh (exact 1/0.5 weights + identity palette keep every
//      vertex-stage op exact — mesh_pbr.slang's SKINNING note);
//   2. advancing the clip to t=0.5 changes pixels (the Spine
//      translation shears the quad — diff over a threshold);
//   3. the 64-bone stress fixture renders through the full palette;
//   4. a plain (unskinned) mesh through the skin pipeline fails
//      cleanly (no crash, reason in last_error).
//
// Headless: the CPU half always runs; SKIPs before the GPU half
// without a Vulkan device (run_tests' convention).

import engine from "../../..";
import engine.anim;
import engine.assets;
import engine.render;
import engine.render_bindings; // the reflected palette/frame layout
import mat;   // look_at/perspective/mul (bare, as 140 imports it)
import vec;   // abs (palette magnitude checks)
import std;

// (embed_file paths are relative to this file's directory.)
const SKIN:   const u8[:] = embed_file("../../../test/fixtures/gltf/skin.glb");
const STRESS: const u8[:] = embed_file("../../../test/fixtures/gltf/stress64.glb");

const TIMEOUT: i64 = 1000000000;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

// f32 compare with slack (the fixture's rotation quaternions use a
// rounded sin/cos; 85_anim's tolerance).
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

// The palette's all-identity predicate: every one of the 64 slots is
// the identity matrix (16 column-major floats).
fn pal_identity(pal: f32[:]) -> bool {
    if pal.len != 1024 { return false; }
    for k in 0..64 {
        let o = k * 16;
        if pal[o] != 1.0 || pal[o + 5] != 1.0 || pal[o + 10] != 1.0
            || pal[o + 15] != 1.0 {
            return false;
        }
        for i in 0..16 {
            if i != 0 && i != 5 && i != 10 && i != 15 && pal[o + i] != 0.0 {
                return false;
            }
        }
    }
    return true;
}

// mat4 <-> float16 helpers (140's): column-major, the layout every
// block here (view/proj/world push/palette) uses.
fn mat4_f32(m: vec4<f64>[4]) -> f32[16] {
    return [m[0].x as f32, m[0].y as f32, m[0].z as f32, m[0].w as f32,
            m[1].x as f32, m[1].y as f32, m[1].z as f32, m[1].w as f32,
            m[2].x as f32, m[2].y as f32, m[2].z as f32, m[2].w as f32,
            m[3].x as f32, m[3].y as f32, m[3].z as f32, m[3].w as f32];
}

// One full frame: the pipeline draws `mesh` once, submits, waits,
// reads the swapchain image back. Returns the pixels (145's helper
// shape — one readback object reused across frames).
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
    // Every texture/sampler slot on the pipeline's fallbacks (handle 0
    // = the white/flat-normal identities, ADR-06).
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

fn main() {
    // --- CPU ground truth: skin.glb's rig + the Walk clip ---------------------
    var doc = assets::gltf_load_mem(SKIN);
    check("load skin.glb", doc.handle != 0);
    var skel = anim::skeleton_load(doc, 0);
    check("skeleton_load", skel != 0 && anim::skeleton_valid(skel));
    check("joint count", anim::skeleton_joint_count(skel) == 5);
    var clip = anim::clip_load(doc, 0, skel);
    check("clip_load", clip != 0 && anim::clip_duration(clip) == 2.0);

    // The fixture's joint nodes carry no TRS and the IBMs are identity:
    // the bind pose is exact identity everywhere.
    for j in 0..5 {
        let b = anim::skeleton_bind_trs(skel, j as i32);
        check("bind identity", b.len == 10
            && b[0] == 0.0 && b[1] == 0.0 && b[2] == 0.0
            && b[3] == 0.0 && b[4] == 0.0 && b[5] == 0.0 && b[6] == 1.0
            && b[7] == 1.0 && b[8] == 1.0 && b[9] == 1.0);
    }

    // pose_at(0): every bound track holds its first key = the bind pose.
    var pose0 = anim::pose_at(skel, clip, 0.0);
    check("pose0 size", pose0.len == 50);
    var at_bind = true;
    for j in 0..5 {
        let b = anim::skeleton_bind_trs(skel, j as i32);
        for i in 0..10 {
            if pose0[j * 10 + i] != b[i] { at_bind = false; }
        }
    }
    check("pose at 0 == bind", at_bind);

    // pose_at(0.5): Spine (joint 1) translated (0,1,0) — the clip's
    // mid key, u == 0 takes it verbatim; Head (joint 2) slerped halfway
    // to the clip's ~90 deg about Y (the quaternion carries the half
    // angle: 22.5 deg); Hip's STEP scale holds key 0.
    var pose5 = anim::pose_at(skel, clip, 0.5);
    check("pose5 size", pose5.len == 50);
    check("pose5 spine", pose5[10] == 0.0 && pose5[11] == 1.0
        && pose5[12] == 0.0
        && pose5[13] == 0.0 && pose5[14] == 0.0 && pose5[15] == 0.0
        && pose5[16] == 1.0 && pose5[17] == 1.0 && pose5[18] == 1.0
        && pose5[19] == 1.0);
    check("pose5 head", pose5[23] == 0.0 && near(pose5[24], 0.382683)
        && pose5[25] == 0.0 && near(pose5[26], 0.92388));
    check("pose5 hip", pose5[0] == 0.0 && pose5[1] == 0.0 && pose5[2] == 0.0
        && pose5[6] == 1.0 && pose5[7] == 1.0 && pose5[8] == 1.0
        && pose5[9] == 1.0);

    // Clamping: t outside [0, duration] takes the endpoint pose (bit-
    // identical — the clamp lands before any track runs).
    check("pose clamps low", pose_eq(anim::pose_at(skel, clip, -5.0), pose0));
    var pose_dur = anim::pose_at(skel, clip, 2.0);
    check("pose clamps high", pose_eq(anim::pose_at(skel, clip, 99.0), pose_dur));
    // At the end: Spine holds its last key (0,0,0); Hip's STEP scale is
    // key 1 = (2,2,2).
    check("pose2 spine", pose_dur[10] == 0.0 && pose_dur[11] == 0.0
        && pose_dur[12] == 0.0);
    check("pose2 hip scale", pose_dur[7] == 2.0 && pose_dur[8] == 2.0
        && pose_dur[9] == 2.0);

    // --- skeleton_palette: the 64-slot payload (R-ANIM-2) ----------------------
    var pal: f32[>..] = [];
    pal.resize(1024, 0.0);
    check("palette t0", anim::skeleton_palette(skel, pose0, pal));
    check("palette t0 identity", pal_identity(pal));

    // t=0.5: slot 1 (Spine) = T(0,1,0) — global x IBM, both identity
    // but the pose; slot 2 (Head) = the 45 deg rotation composed under
    // Spine's translation (the hierarchy walk — Head hangs off Spine;
    // the MATRIX carries the full angle, the pose quaternion its half;
    // signs are the convention's, magnitudes are the ground truth);
    // slot 0 (Hip) stays identity.
    check("palette t05", anim::skeleton_palette(skel, pose5, pal));
    check("palette spine", pal[16] == 1.0 && pal[21] == 1.0 && pal[26] == 1.0
        && pal[29] == 1.0 && pal[31] == 1.0
        && pal[28] == 0.0 && pal[30] == 0.0 && pal[17] == 0.0);
    // Head hangs off Spine, so its slot carries the 45 deg rotation AND
    // the Spine translation (0,1,0) the hierarchy walk composes in.
    check("palette head", pal[32 + 12] == 0.0 && pal[32 + 13] == 1.0
        && pal[32 + 14] == 0.0 && pal[32 + 15] == 1.0 && pal[32 + 5] == 1.0
        && near(abs(pal[32]), 0.7071068) && near(abs(pal[32 + 2]), 0.7071068)
        && near(abs(pal[32 + 8]), 0.7071068) && near(abs(pal[32 + 10]), 0.7071068));
    check("palette hip t05", pal[0] == 1.0 && pal[5] == 1.0 && pal[10] == 1.0
        && pal[15] == 1.0 && pal[1] == 0.0 && pal[4] == 0.0);

    // t=2 (the end): slot 0 (Hip) = scale(2,2,2) — the STEP track's
    // last key. The hierarchy walk carries that scale into Spine's
    // slot too (Spine hangs off Hip; its own track holds the identity).
    check("palette t2", anim::skeleton_palette(skel, pose_dur, pal));
    check("palette hip scale", pal[0] == 2.0 && pal[5] == 2.0 && pal[10] == 2.0
        && pal[15] == 1.0 && pal[1] == 0.0 && pal[4] == 0.0);
    check("palette spine t2 scaled", pal[16] == 2.0 && pal[21] == 2.0
        && pal[26] == 2.0 && pal[31] == 1.0 && pal[29] == 0.0
        && pal[28] == 0.0 && pal[30] == 0.0);

    // Clean errors: bad out size, short pose, invalid handles.
    var short_out: f32[>..] = [];
    short_out.resize(100, 0.0);
    check("palette bad size",
        !anim::skeleton_palette(skel, pose0, short_out)
        && contains(anim::last_error(), "palette buffer"));
    var short_pose: f32[>..] = [];
    short_pose.resize(40, 0.0);
    check("palette bad pose",
        !anim::skeleton_palette(skel, short_pose, pal)
        && contains(anim::last_error(), "pose must hold"));
    check("pose invalid skel", anim::pose_at(0, clip, 0.0).len == 0
        && contains(anim::last_error(), "invalid skeleton"));
    check("pose invalid clip", anim::pose_at(skel, 0, 0.0).len == 0
        && contains(anim::last_error(), "invalid clip"));

    // --- stress64.glb: the palette budget filled exactly ------------------------
    var sdoc = assets::gltf_load_mem(STRESS);
    check("load stress64.glb", sdoc.handle != 0);
    var sskel = anim::skeleton_load(sdoc, 0);
    check("stress skeleton", sskel != 0
        && anim::skeleton_joint_count(sskel) == 64);
    check("stress chain", anim::skeleton_parent(sskel, 0) == -1
        && anim::skeleton_parent(sskel, 1) == 0
        && anim::skeleton_parent(sskel, 63) == 62);
    var ipose: f32[>..] = [];
    ipose.resize(640, 0.0);
    for j in 0..64 {
        ipose[j * 10 + 6] = 1.0;
        ipose[j * 10 + 7] = 1.0;
        ipose[j * 10 + 8] = 1.0;
        ipose[j * 10 + 9] = 1.0;
    }
    check("stress palette", anim::skeleton_palette(sskel, ipose, pal));
    check("stress palette identity", pal_identity(pal));

    // --- the reflected layout the GPU half rides --------------------------------
    check("palette reflection",
        render_bindings::MESH_PBR_PBR_SKIN_BONE_PALETTE_BINDING == 14
        && render_bindings::MESH_PBR_PBR_SKIN_BONE_PALETTE_SIZE == 4096
        && render_bindings::MESH_PBR_PBR_SKIN_FRAME_UNIFORMS_SIZE == 192
        && render_bindings::MESH_PBR_PBR_SKIN_MATERIAL_UNIFORMS_SIZE == 64);

    // --- the GPU readback suite ---------------------------------------------------
    var d = render::init(false, "");
    if d.handle == 0 {
        assets::gltf_destroy(doc);
        assets::gltf_destroy(sdoc);
        render::shutdown(d);
        print("SKIP no Vulkan device");
        return;
    }
    var hs = render::headless_surface(d);
    var sc = render::swapchain_create(d, hs, 128, 128);
    if sc.handle == 0 || hs == 0 {
        assets::gltf_destroy(doc);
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

    // The meshes: the fixture's quad through the real asset path —
    // gltf_prim_verts/indices/skin_verts + mesh_upload_skin (JOINTS_0's
    // ubyte components arrive as plain floats), plus a PLAIN twin of
    // the same quad for the byte-exact reference render.
    let sverts = assets::gltf_prim_verts(doc, 0, 0);
    check("skin quad verts", sverts.len == 4 * assets::MESH_VERTEX_FLOATS);
    let sidx = assets::gltf_prim_indices(doc, 0, 0);
    check("skin quad indices", sidx.len == 6);
    let sskin = assets::gltf_prim_skin_verts(doc, 0, 0);
    // {joints:4, weights:4} per vertex: v0 -> Hip weight 1; v2's joints
    // (0,1) with weights (0.5, 0.5); v3 -> Spine weight 1.
    check("skin quad attrs", sskin.len == 4 * assets::MESH_SKIN_FLOATS
        && sskin[4] == 1.0            // v0 weights.x
        && sskin[17] == 1.0           // v2 joints.y (Spine)
        && sskin[20] == 0.5 && sskin[21] == 0.5  // v2 weights
        && sskin[24] == 1.0           // v3 joints.x (Spine)
        && sskin[29] == 1.0);         // v3 weights.y
    let skin_mesh = assets::mesh_upload_skin(d.handle, sverts, 4, sskin,
                                             sidx, 6);
    check("skin mesh upload", skin_mesh.handle != 0);
    check("skin mesh waited", assets::mesh_wait(skin_mesh));
    let plain_mesh = assets::mesh_upload(d.handle, sverts, 4, sidx, 6);
    check("plain twin upload", plain_mesh.handle != 0);
    check("plain twin waited", assets::mesh_wait(plain_mesh));
    let tverts = assets::gltf_prim_verts(sdoc, 0, 0);
    let tidx = assets::gltf_prim_indices(sdoc, 0, 0);
    let tskin = assets::gltf_prim_skin_verts(sdoc, 0, 0);
    check("stress quad attrs", tskin.len == 4 * assets::MESH_SKIN_FLOATS
        && tskin[4] == 1.0    // v0 -> joint 0, weight 1
        && tskin[8] == 63.0); // v1 -> joint 63 (the palette's last slot)
    let stress_mesh = assets::mesh_upload_skin(d.handle, tverts, 4, tskin,
                                               tidx, 6);
    check("stress mesh upload", stress_mesh.handle != 0);
    check("stress mesh waited", assets::mesh_wait(stress_mesh));
    assets::gltf_destroy(doc);
    assets::gltf_destroy(sdoc);

    var rp = render::render_pass_create(d, fmt, 126);
    check("render pass", rp.handle != 0);
    var pipe_def = render::mesh_pipeline(d, rp, false, false);
    check("default pipeline", pipe_def.handle != 0);
    var pipe_skin = render::mesh_pipeline_skin(d, rp);
    check("skin pipeline", pipe_skin.handle != 0);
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

    // --- camera + blocks ---------------------------------------------------------
    // The quad faces +Z; the camera looks down -Z at it; the sun is
    // behind the camera (NoL = 1 on the quad's face).
    let eye = vec3<f64> { 0.0, 0.0, 3.0 };
    let view = look_at(eye, vec3<f64> { 0.0, 0.0, 0.0 },
                       vec3<f64> { 0.0, 1.0, 0.0 });
    let proj = perspective(1.1344640137963142, (W as f64) / H, 0.1, 15.0);
    // The default variant's 48-float frame block: view[0..16],
    // proj[16..32], light_dir[32..35] (TOWARD), light_color[36..39],
    // cam_pos[40..43], fog[44..48] (density 0 = off). The pbr_skin
    // variant's frame block is the same 192 bytes.
    var frame48: f32[48] = [0.0; 48];
    let vf = mat4_f32(view);
    let pf = mat4_f32(proj);
    var k: i64 = 0;
    while k < 16 { frame48[k] = vf[k]; frame48[k + 16] = pf[k]; k += 1; }
    frame48[34] = 1.0; // light_dir = +Z
    frame48[36] = 1.0; frame48[37] = 1.0; frame48[38] = 1.0;
    frame48[42] = 3.0; // cam_pos
    // The IDENTITY world push: the palette carries world-space joint
    // transforms (glTF convention), so skinned draws never transform.
    let w_ident: f32[16] = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1];
    // Material: white albedo, metallic 0, roughness 1 (140's).
    var mat_white: f32[16] = [1.0, 1.0, 1.0, 1.0,
                              0.0, 1.0,
                              0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
                              1.0, 1.0, 0.0, 0.0];
    // The all-identity palette (the bind pose) + the empty `lights`
    // slice the no-SSBO pipelines require.
    var pal_id: f32[>..] = [];
    pal_id.resize(1024, 0.0);
    for k2 in 0..64 {
        pal_id[k2 * 16] = 1.0;
        pal_id[k2 * 16 + 5] = 1.0;
        pal_id[k2 * 16 + 10] = 1.0;
        pal_id[k2 * 16 + 15] = 1.0;
    }
    var noneF: f32[>..] = [];

    // --- 1. identity palette == the static bind render (byte-exact) ------------
    let gpu_bind = draw_frame(sc, rp, fbh, pipe_skin, skin_mesh.handle,
                              mat_white, frame48, w_ident, pal_id, rb, W, H);
    let gpu_ref = draw_frame(sc, rp, fbh, pipe_def, plain_mesh.handle,
                             mat_white, frame48, w_ident, noneF, rb, W, H);
    check("identity palette == bind render (byte-exact)",
          bytes_eq(gpu_bind, gpu_ref));

    // --- 2. advancing the clip changes pixels ------------------------------------
    // t=0.5's palette shears the quad's top edge up (Spine +1 in y):
    // the coverage band flips from background to quad over ~10% of the
    // image — 100 pixels of diff is a floor, not a target.
    var pose5b = anim::pose_at(skel, clip, 0.5);
    var pal5: f32[>..] = [];
    pal5.resize(1024, 0.0);
    check("palette for gpu", anim::skeleton_palette(skel, pose5b, pal5));
    let gpu_anim = draw_frame(sc, rp, fbh, pipe_skin, skin_mesh.handle,
                              mat_white, frame48, w_ident, pal5, rb, W, H);
    var n_diff: i64 = 0;
    var p:      i64 = 0;
    while p < W * H {
        var mx: i64 = 0;
        for c in 0..3 {
            let av: i64 = gpu_bind[p * 4 + c];
            let bv: i64 = gpu_anim[p * 4 + c];
            var dd = av - bv;
            if dd < 0 { dd = -dd; }
            if dd > mx { mx = dd; }
        }
        if mx >= 8 { n_diff += 1; }
        p += 1;
    }
    check("clip advances pixels", n_diff > 100);

    // --- 3. the 64-bone stress fixture renders -----------------------------------
    // The identity palette leaves the bind pose, but the draw exercises
    // the full 64-slot palette + the shader's index clamp (v1/v2 ride
    // slot 63). Coverage over the clear color: the quad's ~27% of the
    // image, floored at 1000 pixels.
    let gpu_stress = draw_frame(sc, rp, fbh, pipe_skin, stress_mesh.handle,
                                mat_white, frame48, w_ident, pal_id, rb, W, H);
    var n_cover: i64 = 0;
    p = 0;
    while p < W * H {
        if gpu_stress[p * 4] != 0 || gpu_stress[p * 4 + 1] != 0
            || gpu_stress[p * 4 + 2] != 0 {
            n_cover += 1;
        }
        p += 1;
    }
    check("64-bone stress renders", n_cover > 1000);

    // --- 4. a plain mesh through the skin pipeline fails cleanly -----------------
    let fidx = render::begin_frame(sc, TIMEOUT);
    check("begin_frame", fidx >= 0);
    var fb = render::Framebuffer { handle: fbh[fidx as i32], error: [] };
    render::begin_pass(sc, rp, fb, 0, 0, W as u32, H as u32,
                       0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(pipe_skin);
    var tex5:  u64[>..] = [0, 0, 0, 0, 0];
    var samp5: u64[>..] = [0, 0, 0, 0, 0];
    let bad = render::draw_mesh(sc, pipe_skin, plain_mesh.handle,
                                mat_white, frame48, tex5, samp5,
                                w_ident, pal_id);
    check("unskinned mesh rejected", bad != 0
        && contains(render::last_error(), "no skin buffer"));
    render::end_pass(sc);
    check("end_frame", render::end_frame(sc, fidx) == 0);

    print("OK skinning");
}
