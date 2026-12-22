// M6-T8 integration: the material preview's readback criterion
// (R-EDIT-7's headline test). The plan's criterion: "edit albedo color
// -> preview pixels change in expected direction (readback)".
//
// The two materials are edited through the editor's param table (the
// same indices the panel's widgets write — mat_param(0..2)), drawn on
// the editor's preview sphere (mat_preview_mesh_new) through the real
// mesh path + mat_preview_draw (the root's preview draw call), and
// read back per frame (97_pbr_sphere's swapchain + readback pattern):
//   * A: albedo (0.9, 0.15, 0.1) — the sphere's body must be red-
//     dominant (sum red > 2x sum blue over the bright pixels);
//   * B: albedo (0.1, 0.15, 0.9) — blue-dominant;
//   * direction: at the same pixels, A's red must fall and B's blue
//     must rise versus the other material (the mean channel deltas
//     over the sphere mask clear a threshold — sRGB-encoding-aware:
//     the monotone transfer keeps the direction, the threshold allows
//     for the encode's compression).
// Both materials share metallic 0 / roughness 0.45 + the frame block's
// light, so the only difference is the albedo the edit sets.
//
// Channel order is format-aware (the readback is raw bytes in the
// swapchain's channel order; G rides byte 1 in both RGBA and BGRA).
// Device-dependent: no Vulkan -> the leading "SKIP" line (the runner's
// contract, M1-T7-R). lavapipe on CI, llvmpipe locally.
import engine from "../../..";
import engine.render;
import engine.assets;
import engine.editor;
import mat;   // look_at/perspective/mat4_f32 — the frame block
import vec;   // vec3
import math;  // PI (the light color)
import std;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

// FOV = 50 degrees (97's constant — the unit sphere at distance 3
// spans ~39 degrees, comfortably inside).
const FOV: f64 = 0.8726646259971648;

// VkFormat values (vulkan_core.h) — the formats the swapchain
// preference can hand back (97's set; the readback byte order depends
// on it).
const FMT_R8G8B8A8_UNORM: i32 = 37;
const FMT_R8G8B8A8_SRGB:  i32 = 43;
const FMT_B8G8R8A8_UNORM: i32 = 44;
const FMT_B8G8R8A8_SRGB:  i32 = 50;

// Column-major mat4 (mat.goose: m[i] = column i) -> 16 floats in the
// order std140/Slang expect (97's helper — the test stays
// self-contained).
fn mat4_f32(m: vec4<f64>[4]) -> f32[16] {
    return [m[0].x as f32, m[0].y as f32, m[0].z as f32, m[0].w as f32,
            m[1].x as f32, m[1].y as f32, m[1].z as f32, m[1].w as f32,
            m[2].x as f32, m[2].y as f32, m[2].z as f32, m[2].w as f32,
            m[3].x as f32, m[3].y as f32, m[3].z as f32, m[3].w as f32];
}

/// One preview frame + readback: draw `mm` on the sphere through the
/// real mesh path, record + wait, read into `out`. Negative on a
/// stage failure; the byte count on success.
fn preview_frame(sc: render::Swapchain&, rp: render::RenderPass&,
                 fbh: u64[:], pipe: render::Pipeline&,
                 rb:  render::Readback&, sphere: u64,
                 mm:  assets::Material&, frame: const f32[:],
                 idw: const f32[:], w: i32, h: i32,
                 out: u8[:]) -> i32 {
    let fidx = render::begin_frame(sc, 1000000000);
    if fidx < 0 { return -1; }
    var fb = render::Framebuffer { handle: fbh[fidx as i32], error: [] };
    render::begin_pass(sc, rp, fb, 0, 0, w as u32, h as u32,
                       0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(pipe);
    if editor::mat_preview_draw(sc, pipe, sphere, mm, frame, idw,
                                []) != 0 {
        return -2;
    }
    render::end_pass(sc);
    render::readback_record(rb, sc, fidx as i32);
    if render::end_frame(sc, fidx) != 0 { return -3; }
    if render::wait_idle(sc, 1000000000) != 0 { return -4; }
    return render::readback_read(rb, out);
}

fn main() {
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

    var rp = render::render_pass_create(d, fmt, 126); // D32 depth
    check("render pass", rp.handle != 0);
    var pipe = render::mesh_pipeline(d, rp, false, false);
    check("mesh pipeline", pipe.handle != 0);
    var rb = render::readback_create(d, sc, info.width, info.height);
    check("readback", rb.handle != 0);
    var fbh: u64[>..] = [];
    var i:   i32      = 0;
    while i < info.image_count {
        var fb = render::framebuffer_create(d, rp, sc, i);
        if fb.handle != 0 { fbh.push(fb.handle); }
        i = i + 1;
    }
    check("framebuffers", fbh.len == info.image_count);

    // The preview sphere — the editor's builder (the root's preview
    // chain draws the same mesh).
    var sphere = editor::mat_preview_mesh_new(d.handle);
    check("preview sphere", sphere.handle != 0);

    // The API guard: a zero pipeline is a bad arg (draw_mesh's
    // contract — the wrapper propagates it).
    var pipe0 = render::Pipeline { handle: 0, uniform_size: 0, error: [] };
    var mat0 = assets::material_default();
    var frame0: f32[48] = [0.0; 48];
    var idw: f32[16] = [1.0, 0.0, 0.0, 0.0,
                        0.0, 1.0, 0.0, 0.0,
                        0.0, 0.0, 1.0, 0.0,
                        0.0, 0.0, 0.0, 1.0];
    check("bad pipe", editor::mat_preview_draw(sc, pipe0, sphere.handle,
          mat0, frame0, idw, []) != 0);

    // Frame block (97's layout): view@0, proj@16, light_dir@32
    // (toward the light), light_color@36 (PI-scaled white), cam_pos@40.
    let eye = vec3<f64> { 0.0, 0.0, 3.0 };
    let view = look_at(eye, vec3<f64> { 0.0, 0.0, 0.0 },
                       vec3<f64> { 0.0, 1.0, 0.0 });
    let proj = perspective(FOV, (W as f64) / H, 0.1, 100.0);
    var frame: f32[48] = [0.0; 48];
    let vf = mat4_f32(view);
    let pf = mat4_f32(proj);
    var k: i64 = 0;
    while k < 16 { frame[k] = vf[k]; frame[k + 16] = pf[k]; k += 1; }
    frame[32] = 0.0; frame[33] = 0.0; frame[34] = 1.0;
    frame[36] = PI; frame[37] = PI; frame[38] = PI;
    frame[40] = 0.0; frame[41] = 0.0; frame[42] = 3.0;

    // The two materials — the albedo edited through the param table's
    // indices (the panel's widgets write the same slots), metallic 0,
    // roughness 0.45 shared.
    let pb = editor::mat_param(0); // Base Color
    let pm = editor::mat_param(1); // Metallic
    let pr = editor::mat_param(2); // Roughness
    var mat_a = assets::material_default();
    mat_a.params[pb.idx] = 0.9;
    mat_a.params[pb.idx + 1] = 0.15;
    mat_a.params[pb.idx + 2] = 0.1;
    mat_a.params[pm.idx] = 0.0;
    mat_a.params[pr.idx] = 0.45;
    var mat_b = mat_a;
    mat_b.params[pb.idx] = 0.1;
    mat_b.params[pb.idx + 1] = 0.15;
    mat_b.params[pb.idx + 2] = 0.9;

    // One draw per frame: A then B, each read back.
    var px_a: u8[>..] = [];
    var px_b: u8[>..] = [];
    px_a.resize(W * H * 4, 0);
    px_b.resize(W * H * 4, 0);
    let got_a = preview_frame(sc, rp, fbh, pipe, rb, sphere.handle,
                              mat_a, frame, idw, info.width, info.height,
                              px_a);
    check("frame A", got_a == W * H * 4);
    let got_b = preview_frame(sc, rp, fbh, pipe, rb, sphere.handle,
                              mat_b, frame, idw, info.width, info.height,
                              px_b);
    check("frame B", got_b == W * H * 4);

    // --- the direction check ------------------------------------------------
    // The channel byte offsets (format-aware; G rides byte 1 in both
    // RGBA and BGRA).
    var r_off: i64 = 0;
    var b_off: i64 = 2;
    if fmt == FMT_B8G8R8A8_UNORM || fmt == FMT_B8G8R8A8_SRGB {
        r_off = 2;
        b_off = 0;
    }
    // The sphere mask: A's bright body (the background is black; the
    // silhouette's grazing pixels fall below the threshold).
    var n:    i64 = 0;
    var sa_r: i64 = 0;
    var sa_b: i64 = 0;
    var sb_r: i64 = 0;
    var sb_b: i64 = 0;
    var d_r:  i64 = 0;  // sum(A.r - B.r) over the mask
    var d_b:  i64 = 0;  // sum(B.b - A.b) over the mask
    var p:    i64 = 0;
    while p < W * H {
        let o = p * 4;
        let ar: i64 = px_a[o + r_off];
        let ag: i64 = px_a[o + 1];
        let ab: i64 = px_a[o + b_off];
        var bright = false;
        if ar > 60 || ag > 60 || ab > 60 { bright = true; }
        if bright {
            n += 1;
            sa_r += ar;
            sa_b += ab;
            sb_r += px_b[o + r_off];
            sb_b += px_b[o + b_off];
            d_r += ar - px_b[o + r_off];
            d_b += px_b[o + b_off] - ab;
        }
        p += 1;
    }
    check("sphere: pixel count", n > 500);
    check("A: red dominates", sa_r > 2 * sa_b);
    check("B: blue dominates", sb_b > 2 * sb_r);
    // The edit's direction: A's red falls where B's blue rises (the
    // mean over the mask clears the threshold under both UNORM and
    // sRGB encodings — the monotone transfer keeps the direction).
    check("direction: red falls", d_r > 30 * n);
    check("direction: blue rises", d_b > 30 * n);

    // --- teardown ------------------------------------------------------------
    render::readback_destroy(rb);
    render::pipeline_destroy(pipe);
    render::render_pass_destroy(rp);
    assets::mesh_destroy(sphere);
    render::swapchain_destroy(sc);
    render::surface_destroy(hs);
    render::shutdown(d);
    print("mat preview ok");
}
