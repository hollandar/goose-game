// M7-T2 unit: the 'pbr_lights_ibl_shadows' variant (R-NF-1) — the
// R-NF-1 reference scene's full permutation in ONE pipeline:
// PBR_LIGHTS + PBR_IBL + SHADOWS. Two pinned behaviors, in the order
// the frames run:
//
//   * IDENTITY (the headline golden): the combined pipeline with every
//     slot unbound (zero light count, no env cube, no shadow maps)
//     reproduces the DEFAULT pipeline's pixels byte-for-byte — the
//     1x1 BLACK cube fallback is zero IBL radiance, the light loop
//     iterates zero times (so the shadow sampling — which lives inside
//     the loop — never runs), and the rest is the same SPIR-V modulo
//     the #ifdef blocks. This is the composition contract: the three
//     defines stack without cross-talk when nothing is bound.
//   * BOUND IBL CHANGES PIXELS: a constant-WHITE cube bound at the env
//     slot (12/13) adds positive radiance to the dielectric quad —
//     every quad pixel brightens, the background (clear color) does
//     not move.
//
// Plus the CPU-only preflight (runs everywhere, GPU or not): the
// reflected binding layout of the new variant (env cube 12/13, light
// list 14, shadow atlas 15/16, spot atlas 17/18, the 912-byte SHADOWS
// frame block) and the memory counters' zero state before init.
//
// The GPU half skips with the 99/97 pattern (leading "SKIP <reason>"
// line, exit 0, expected.txt not compared); on a working device the run
// prints exactly the expected.txt line.
import engine from "../../..";
import engine.render;
import engine.assets;
import mat;
import std;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

// FOV = 50 degrees (97/99/100's); the frame-loop timeout.
const FOV:     f64 = 0.8726646259971648;
const TIMEOUT: i64 = 1000000000;

// VkFormat values (vulkan_core.h) — the swapchain preference's possible
// formats (99's set; anything else fails loudly).
const FMT_R8G8B8A8_UNORM: i32 = 37;
const FMT_R8G8B8A8_SRGB:  i32 = 43;
const FMT_B8G8R8A8_UNORM: i32 = 44;
const FMT_B8G8R8A8_SRGB:  i32 = 50;

fn mat4_f32(m: vec4<f64>[4]) -> f32[16] {
    return [m[0].x as f32, m[0].y as f32, m[0].z as f32, m[0].w as f32,
            m[1].x as f32, m[1].y as f32, m[1].z as f32, m[1].w as f32,
            m[2].x as f32, m[2].y as f32, m[2].z as f32, m[2].w as f32,
            m[3].x as f32, m[3].y as f32, m[3].z as f32, m[3].w as f32];
}

// The mesh_pbr frame block (99's layout: view@0, proj@16, light_dir@32,
// light_color@36, cam_pos@40, fog@44 = off) — 100_ibl's base_frame.
fn base_frame(vf: const f32[:], pf: const f32[:]) -> f32[48] {
    var frame: f32[48] = [0.0; 48];
    var k:     i64     = 0;
    while k < 16 { frame[k] = vf[k]; frame[k + 16] = pf[k]; k += 1; }
    frame[32] = 0.0; frame[33] = 0.0; frame[34] = 1.0; // light_dir
    frame[36] = 0.0; frame[37] = 0.0; frame[38] = 0.0; // light_color off
    frame[40] = 0.0; frame[41] = 0.0; frame[42] = 3.0; // cam_pos
    return frame;
}

// One unit quad in the engine's 48-byte interleaved format
// {pos3, nrm3, tan4, uv2} (99/100's): corners (+/-1, +/-1, 0), normal
// +z, tangent +x, zero UVs (all texture slots bind handle 0 — the
// fallbacks are identities under glTF multiplication).
fn quad_mesh_verts() -> f32[>..] {
    var out: f32[>..] = [];
    out.resize(4 * assets::MESH_VERTEX_FLOATS, 0.0);
    let cx: f32[8] = [-1.0, -1.0, 1.0, -1.0, 1.0, 1.0, -1.0, 1.0];
    var v: i64 = 0;
    while v < 4 {
        let o = v * assets::MESH_VERTEX_FLOATS;
        out[o] = cx[2 * v];
        out[o + 1] = cx[2 * v + 1];
        out[o + 2] = 0.0;
        out[o + 3] = 0.0; out[o + 4] = 0.0; out[o + 5] = 1.0;
        out[o + 6] = 1.0; out[o + 7] = 0.0; out[o + 8] = 0.0; out[o + 9] = 1.0;
        v += 1;
    }
    return out;
}

// Mean luminance (encoded bytes) over the whole frame — the quad is
// the only drawn geometry, so the whole-frame mean tracks it.
fn frame_mean(px: const u8[:], w: i64, h: i64) -> f64 {
    var s: f64 = 0.0;
    var i: i64 = 0;
    while i < w * h {
        let o = i * 4;
        let c0 = px[o] as f64;
        let c1 = px[o + 1] as f64;
        let c2 = px[o + 2] as f64;
        s = s + (c0 + c1 + c2) / 3.0;
        i += 1;
    }
    return s / (w * h);
}

fn main() {
    // --- CPU-only preflight (runs everywhere, GPU or not) -----------------
    // The reflected layout of the new variant (the single source of
    // truth is the shader; pin the slots the wrappers consume): the
    // IBL cube's tex/sampler at 12/13 (M1-T10's slots), the light list
    // at 14, the sun's cascade atlas at 15/16 and the spot atlas at
    // 17/18 (M2-T3/T4's), the SHADOWS layout's 912-byte frame block.
    check("variant env cube binding 12",
          render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_ENV_CUBE_BINDING
          == 12);
    check("variant env cube samp binding 13",
          render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_ENV_CUBE_SAMP_BINDING
          == 13);
    check("variant light list binding 14",
          render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_LIGHT_LIST_BINDING
          == 14);
    check("variant shadow tex/samp 15/16",
          render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_SHADOW_TEX_BINDING
          == 15
          && render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_SHADOW_SAMP_BINDING
          == 16);
    check("variant spot tex/samp 17/18",
          render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_SPOT_TEX_BINDING
          == 17
          && render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_SPOT_SAMP_BINDING
          == 18);
    check("variant frame block 912 B",
          render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_FRAME_UNIFORMS_SIZE
          == 912);
    check("variant material block 64 B",
          render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_MATERIAL_UNIFORMS_SIZE
          == 64);
    // The memory counters (M7-T2, R-NF-2) sit at zero before init: no
    // device, no allocations (the no-Vulkan path reports zeros; even on
    // a Vulkan host nothing has allocated yet).
    var ms0 = render::MemoryStats { bytes: 0, allocations: 0 };
    render::memory_stats(ms0);
    check("memory stats zero before init",
          ms0.bytes == 0 && ms0.allocations == 0);

    // --- GPU setup (SKIP contract: no device -> visible SKIP, exit 0) -----
    var d = render::init(false, "");
    if d.handle == 0 {
        render::shutdown(d);
        print("SKIP no Vulkan device");
        return;
    }
    var hs = render::headless_surface(d);
    var sc = render::swapchain_create(d, hs, 128, 128);
    if sc.handle == 0 || hs == 0 {
        render::surface_destroy(hs);
        render::shutdown(d);
        print("SKIP no headless surface");
        return;
    }
    let info = render::info(sc);
    let W = info.width as i64;
    let H = info.height as i64;
    let fmt = info.format;
    check("swapchain format supported",
          fmt == FMT_R8G8B8A8_UNORM || fmt == FMT_R8G8B8A8_SRGB
          || fmt == FMT_B8G8R8A8_UNORM || fmt == FMT_B8G8R8A8_SRGB);

    // D32_SFLOAT depth pass (97/99/100's).
    var rp = render::render_pass_create(d, fmt, 126);
    check("render pass", rp.handle != 0);
    var mpipe = render::mesh_pipeline(d, rp, false, false);
    check("mesh pipeline", mpipe.handle != 0);
    // The headline: the combined variant's pipeline CREATES on a real
    // driver — the 19-binding descriptor set layout (0..18) and the
    // composed SPIR-V compile.
    var xpipe = render::mesh_pipeline_lights_ibl_shadows(d, rp);
    check("lights_ibl_shadows pipeline", xpipe.handle != 0);

    // The brightening source: a constant-white cube (8 faces, full
    // chain — every mip is white, so every roughness adds the same;
    // 100_ibl's).
    var chain_white: u8[>..] = [];
    chain_white.resize(2040, 0);
    var wi: i64 = 0;
    while wi < chain_white.len { chain_white[wi] = 255; wi += 1; }
    let cube_white = assets::cube_upload(d.handle, chain_white, 8, 4, false);
    check("white cube upload", cube_white.handle != 0);
    check("white cube waited", assets::texture_wait(cube_white));
    let samp_cube = assets::sampler_create(d.handle, assets::FILTER_LINEAR,
                                           assets::FILTER_LINEAR,
                                           assets::WRAP_CLAMP_TO_EDGE,
                                           assets::WRAP_CLAMP_TO_EDGE, 1);
    check("cube sampler", samp_cube != 0);

    // The quad + framebuffers (99's pattern). The readback table holds
    // only ENG_RENDER_MAX_RB (4) slots, so the three frames run in one
    // batch (create -> render -> read back -> destroy).
    var qverts = quad_mesh_verts();
    var qidx: u32[6] = [0, 1, 2, 0, 2, 3];
    let qmesh = assets::mesh_upload(d.handle, qverts, 4, qidx, 6);
    check("quad mesh upload", qmesh.handle != 0);
    check("quad mesh waited", assets::mesh_wait(qmesh));

    var fbh: u64[>..] = [];
    var i:   i32      = 0;
    while i < info.image_count {
        var fb = render::framebuffer_create(d, rp, sc, i);
        if fb.handle != 0 { fbh.push(fb.handle); }
        i = i + 1;
    }
    check("framebuffers", fbh.len == info.image_count);

    // --- camera + materials + frame blocks ---------------------------------
    let eye = vec3<f64> { 0.0, 0.0, 3.0 };
    let view = look_at(eye, vec3<f64> { 0.0, 0.0, 0.0 },
                       vec3<f64> { 0.0, 1.0, 0.0 });
    let proj = perspective(FOV, (W as f64) / H, 0.1, 100.0);
    let vf = mat4_f32(view);
    let pf = mat4_f32(proj);
    let world: f32[16] = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1];

    // The dielectric quad (100_ibl's mat_b: albedo 0.5, rough 0.45).
    var mat_b: f32[16] = [0.5, 0.5, 0.5, 1.0,
                          0.0, 0.45,
                          0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
                          1.0, 1.0, 0.0, 0.0];
    // The frames: the default pipeline's block is 192 B (48 floats);
    // the combined variant's is the SHADOWS layout's 912 B (228
    // floats) — the shared 48-float prefix verbatim, the cascade/spot
    // tail zeroed (the light loop never runs with count 0, so the tail
    // is unread; the identity golden pins that).
    let frame48 = base_frame(vf, pf);
    var frame228: f32[228] = [0.0; 228];
    var k: i64 = 0;
    while k < 48 { frame228[k] = frame48[k]; k += 1; }
    // The zero light list: 544 B = 136 floats, count 0 at offset 0.
    var lights0: f32[136] = [0.0; 136];

    // Handle lists: the default pipeline takes 5 (tex, samp) pairs, the
    // combined variant 8 (the env cube, shadow map and spot atlas
    // appended). 0 = the pipeline fallback.
    var tex5:   u64[>..] = [0, 0, 0, 0, 0];
    var samp5:  u64[>..] = [0, 0, 0, 0, 0];
    var tex8z:  u64[>..] = [0, 0, 0, 0, 0, 0, 0, 0];
    var samp8z: u64[>..] = [0, 0, 0, 0, 0, 0, 0, 0];
    var tex8w:  u64[>..] = [0, 0, 0, 0, 0, cube_white.handle, 0, 0];
    var samp8c: u64[>..] = [0, 0, 0, 0, 0, samp_cube, 0, 0];

    var rbA = render::readback_create(d, sc, info.width, info.height);
    var rbB = render::readback_create(d, sc, info.width, info.height);
    var rbC = render::readback_create(d, sc, info.width, info.height);
    check("readbacks", rbA.handle != 0 && rbB.handle != 0 && rbC.handle != 0);

    // --- frame A: the default pipeline, quad, all slots unbound -----------
    let fa = render::begin_frame(sc, TIMEOUT);
    check("A begin_frame", fa >= 0);
    var fbA = render::Framebuffer { handle: fbh[fa as i32], error: [] };
    render::begin_pass(sc, rp, fbA, 0, 0, info.width as u32,
                       info.height as u32, 0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(mpipe);
    check("A draw", render::draw_mesh(sc, mpipe, qmesh.handle,
          mat_b, frame48, tex5, samp5, world, []) == 0);
    render::end_pass(sc);
    render::readback_record(rbA, sc, fa as i32);
    check("A end_frame", render::end_frame(sc, fa) == 0);
    check("A wait_idle", render::wait_idle(sc, TIMEOUT) == 0);

    // --- frame B: the combined variant, everything unbound -> identity ----
    let fb_idx = render::begin_frame(sc, TIMEOUT);
    check("B begin_frame", fb_idx >= 0);
    var fbB = render::Framebuffer { handle: fbh[fb_idx as i32], error: [] };
    render::begin_pass(sc, rp, fbB, 0, 0, info.width as u32,
                       info.height as u32, 0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(xpipe);
    check("B draw", render::draw_mesh(sc, xpipe, qmesh.handle,
          mat_b, frame228, tex8z, samp8z, world, lights0) == 0);
    render::end_pass(sc);
    render::readback_record(rbB, sc, fb_idx as i32);
    check("B end_frame", render::end_frame(sc, fb_idx) == 0);
    check("B wait_idle", render::wait_idle(sc, TIMEOUT) == 0);

    // --- frame C: the combined variant, the white cube bound --------------
    let fc = render::begin_frame(sc, TIMEOUT);
    check("C begin_frame", fc >= 0);
    var fbC = render::Framebuffer { handle: fbh[fc as i32], error: [] };
    render::begin_pass(sc, rp, fbC, 0, 0, info.width as u32,
                       info.height as u32, 0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(xpipe);
    check("C draw", render::draw_mesh(sc, xpipe, qmesh.handle,
          mat_b, frame228, tex8w, samp8c, world, lights0) == 0);
    render::end_pass(sc);
    render::readback_record(rbC, sc, fc as i32);
    check("C end_frame", render::end_frame(sc, fc) == 0);
    check("C wait_idle", render::wait_idle(sc, TIMEOUT) == 0);

    var gpuA: u8[>..] = [];
    gpuA.resize(W * H * 4, 0);
    var gpuB: u8[>..] = [];
    gpuB.resize(W * H * 4, 0);
    var gpuC: u8[>..] = [];
    gpuC.resize(W * H * 4, 0);
    check("A readback size", render::readback_read(rbA, gpuA) == W * H * 4);
    check("B readback size", render::readback_read(rbB, gpuB) == W * H * 4);
    check("C readback size", render::readback_read(rbC, gpuC) == W * H * 4);

    // --- the goldens -------------------------------------------------------
    // IDENTITY: the combined variant with nothing bound == the default
    // pipeline, byte-for-byte (zero IBL radiance + zero lights + the
    // shadow sampling never reached).
    var same = true;
    var j: i64 = 0;
    while j < W * H * 4 {
        if gpuA[j] != gpuB[j] { same = false; }
        j += 1;
    }
    check("identity: combined-unbound == default pipeline", same);

    // BOUND IBL BRIGHTENS: the white cube adds positive radiance to
    // the quad (every differing pixel is brighter; the background —
    // the clear color — does not move). The quad covers a few thousand
    // of the 16384 pixels at this FOV/distance; >500 differing pixels
    // is the conservative floor, and NO pixel may get darker.
    var diff = 0;
    var darker = 0;
    j = 0;
    while j < W * H {
        let o = j * 4;
        // Per-channel widening (100_ibl's pattern): a u8 sum would wrap.
        let sb = gpuB[o] as i64 + gpuB[o + 1] + gpuB[o + 2];
        let sc2 = gpuC[o] as i64 + gpuC[o + 1] + gpuC[o + 2];
        if sb != sc2 {
            diff += 1;
            if sc2 < sb { darker += 1; }
        }
        j += 1;
    }
    check("bound IBL changes pixels", diff > 500);
    check("bound IBL only brightens", darker == 0);
    check("bound IBL raises the mean",
          frame_mean(gpuC, W, H) > frame_mean(gpuB, W, H));

    // The memory counters moved (R-NF-2's reader sees this test's
    // device memory: pipelines, pools, the cube, the framebuffers).
    var ms1 = render::MemoryStats { bytes: 0, allocations: 0 };
    render::memory_stats(ms1);
    check("memory stats nonzero after render",
          ms1.bytes > 0 && ms1.allocations > 0);

    // --- teardown: render objects first, then the engine ------------------
    var i2: i64 = 0;
    while i2 < fbh.len {
        var fb2 = render::Framebuffer { handle: fbh[i2], error: [] };
        render::framebuffer_destroy(fb2);
        i2 += 1;
    }
    render::pipeline_destroy(mpipe);
    render::pipeline_destroy(xpipe);
    render::readback_destroy(rbA);
    render::readback_destroy(rbB);
    render::readback_destroy(rbC);
    render::render_pass_destroy(rp);
    assets::mesh_destroy(qmesh);
    assets::texture_destroy(cube_white);
    assets::sampler_destroy(samp_cube);
    render::swapchain_destroy(sc);
    render::surface_destroy(hs);
    render::shutdown(d);

    print("lights_ibl_shadows ok");
}
