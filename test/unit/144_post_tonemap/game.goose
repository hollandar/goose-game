// 144_post_tonemap — M2-T5 (R-REN-7): the HDR post chain.
//
// DESIGN §8.1's chain, end to end: the scene renders into an OFFSCREEN
// RGBA16F target (render_pass_create_offscreen + texture_create_color,
// finalLayout SHADER_READ_ONLY — not present-ready), the tonemap pass
// samples it through barrier_color_read and writes a linear RGBA8 LDR
// target (exposure + the selectable curve: 0 ACES / 1 Reinhard /
// 2 linear clamp), barrier_color_read again, and the FXAA pass writes
// the swapchain. Both post passes ride the sky pipeline shape
// (eng_render_pipeline_sky / eng_render_draw_sky via render.goose's
// post_tonemap_pipeline / post_fxaa_pipeline / draw_post).
//
// Fixture: 4 emissive vertical strips (mesh_pbr pbr_lights, ZERO lights
// -> the output is the emissive EXACTLY — no ambient, occlusion fallback
// 1.0, fog density 0) with gray HDR values 0.25 / 1 / 2 / 4 — below the
// ACES fit's clip point (aces(4) ~ 0.91), so the ACES frame has no 255
// bytes while the linear-clamp frame blows the >= 1 strips out to 255
// (the no-blowout histogram probe's contrast: the same scene, the only
// difference is the curve). The strips double as the FXAA edge fixture
// (their corners are the staircase corners the console-preset FXAA
// smooths — taps run ALONG an edge, so straight axis-aligned runs are
// untouched; corners are where the blend lands).
//
// Checks (readback-based, analytic goldens — no PPM files):
//   * ACES frame: every strip's center pixel matches the analytic Hill
//     fit (gray in -> gray out: the fit's matrices are white-preserving,
//     so the 3-channel path reduces to the per-channel rational fit +
//     saturate), gray (R == G == B), STRICTLY monotonic across the
//     strips (the robust golden), and no RGB channel anywhere reaches
//     255 (no blowout).
//   * Reinhard frame: same golden treatment (x / (1 + x)) — proves the
//     curve is actually selectable, not hardcoded.
//   * Linear-clamp frame: the blowout probe — 255 pixels EXIST (the
//     >= 1 strips clip), strips 1-3 are exactly 255, strip 0 passes
//     0.25 through, background stays 0.
//   * FXAA on/off pair (same ACES tonemap, enabled 0 vs 1): the frames
//     differ ONLY inside the 3x3-membership-straddle band (flat regions
//     byte-identical — the passthrough's exactness), and they DO differ
//     (the corners actually smooth).
//
// sRGB: the LDR target stays linear (UNORM); the swapchain format (one
// of the 4 RGBA8/BGRA8 UNORM/sRGB lavapipe offers) decides the encode
// on the present pass's store — the goldens encode through enc_srgb for
// the sRGB formats and compare in byte space (+-2 for the f32-vs-f64
// golden rounding).
//
// Deferred (documented, not skipped): adaptive exposure (v1.1, the plan
// parks it there — v1 ships the fixed exposure uniform); HDR swapchain
// format (A2B10G10R10 is already first in eng_vk_fmt_pref; lavapipe
// offers no float swapchain format, so the RGBA8 path is what CI pins);
// FXAA 3.x quality presets / TAA (v1.1+ candidates — v1 ships the
// console preset per R-REN-7's "FXAA minimum").
//
// Headless: SKIPs without a Vulkan device (run_tests' convention).

import engine from "../../..";
import engine.render;
import engine.assets;
import engine.scene;
import mat;
import vec; // normalize/length/abs
import math; // pow/round
import std;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

fn clamp01(x: f64) -> f64 {
    if x < 0.0 { return 0.0; }
    if x > 1.0 { return 1.0; }
    return x;
}

fn iabs(x: i64) -> i64 {
    if x < 0 { return -x; }
    return x;
}

const FMT_R8G8B8A8_UNORM: i32 = 37;
const FMT_R8G8B8A8_SRGB:  i32 = 43;
const FMT_B8G8R8A8_UNORM: i32 = 44;
const FMT_B8G8R8A8_SRGB:  i32 = 50;

// The encode half of the sRGB transfer (dec_srgb's inverse — 130's
// decode mirrored): the expected byte for a LINEAR value under the
// swapchain format (the present pass's store encodes for the sRGB
// formats; UNORM passes through).
fn enc_srgb(c: f64) -> f64 {
    let v = clamp01(c);
    if v <= 0.0031308 { return v * 12.92; }
    return 1.055 * pow(v, 1.0 / 2.4) - 0.055;
}

fn expected_byte(linear: f64, fmt: i32) -> i64 {
    var v = clamp01(linear);
    if fmt == FMT_R8G8B8A8_SRGB || fmt == FMT_B8G8R8A8_SRGB {
        v = enc_srgb(v);
    }
    return round(v * 255.0) as i64;
}

// mat4 <-> float16 helpers (142's): column-major, the layout every
// block here (view/proj) uses.
fn mat4_f32(m: vec4<f64>[4]) -> f32[16] {
    return [m[0].x as f32, m[0].y as f32, m[0].z as f32, m[0].w as f32,
            m[1].x as f32, m[1].y as f32, m[1].z as f32, m[1].w as f32,
            m[2].x as f32, m[2].y as f32, m[2].z as f32, m[2].w as f32,
            m[3].x as f32, m[3].y as f32, m[3].z as f32, m[3].w as f32];
}

fn f32x16_to_mat4(a: const f32[:]) -> vec4<f64>[4] {
    return [vec4<f64> { a[0], a[1], a[2], a[3] },
            vec4<f64> { a[4], a[5], a[6], a[7] },
            vec4<f64> { a[8], a[9], a[10], a[11] },
            vec4<f64> { a[12], a[13], a[14], a[15] }];
}

// --- the fixture ----------------------------------------------------------------

const FOV:  f64 = 1.0471975511965976; // 60 degrees
const NEAR: f64 = 0.1;
const FAR:  f64 = 10.0;
// The 4 strips: vertical quads on the z=0 plane, centers x = -1.2,
// -0.4, 0.4, 1.2 (half-width 0.25, half-height 1.5 — the camera at
// (0, 0, 3) with 60 deg FOV sees y in [-1.73, 1.73] at z=0, so the
// strips' top/bottom ends are free-floating corners, on screen). The
// gray HDR emissives 0.25 / 1 / 2 / 4: with zero lights the strip pixel
// is the emissive exactly (mesh_pbr's pbr_lights output with count 0).
fn strip_cx(i: i64) -> f64 { return -1.2 + 0.8 * (i as f64); }
const STRIP_HW: f64 = 0.25;
const STRIP_HH: f64 = 1.5;
fn strip_emissive(i: i64) -> f64 {
    if i == 0 { return 0.25; }
    if i == 1 { return 1.0; }
    if i == 2 { return 2.0; }
    return 4.0;
}

// The unit quad in the XY plane (the world matrix scales/translates it
// into each strip's slot): +Z normals, tangent +x, zero UVs (142's
// vertex layout — every texture slot binds handle 0, the fallbacks are
// identities under the glTF multiplication).
fn quad_verts() -> f32[>..] {
    var out: f32[>..] = [];
    out.resize(4 * assets::MESH_VERTEX_FLOATS, 0.0);
    let qx: f32[4] = [-1.0, 1.0, 1.0, -1.0];
    let qy: f32[4] = [-1.0, -1.0, 1.0, 1.0];
    var v: i64 = 0;
    while v < 4 {
        let o = v * assets::MESH_VERTEX_FLOATS;
        out[o] = qx[v];
        out[o + 1] = qy[v];
        out[o + 2] = 0.0;
        out[o + 3] = 0.0; out[o + 4] = 0.0; out[o + 5] = 1.0;
        out[o + 6] = 1.0; out[o + 7] = 0.0; out[o + 8] = 0.0; out[o + 9] = 1.0;
        v += 1;
    }
    return out;
}

// Per-pixel strip membership through the f32-rounded view*proj the GPU
// rasterized with (142's NDC convention: row 0 = ndc.y -1). The strips
// span y symmetrically about 0, so the y convention is
// membership-irrelevant; the ray-vs-z=0-plane intersection is exact for
// the head-on camera.   -1 = background, 0..3 = strip index.
fn strip_twin(inv_vp: vec4<f64>[4], W: i64, H: i64) -> i32[>..] {
    var m: i32[>..] = [];
    m.resize(W * H, 0);
    var py: i64 = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let x_ndc = 2.0 * (px + 0.5) / W - 1.0;
            let y_ndc = 2.0 * (py + 0.5) / H - 1.0;
            let near_pt = transform_point(inv_vp,
                          vec3<f64> { x_ndc, y_ndc, 0.0 });
            let far_pt = transform_point(inv_vp,
                          vec3<f64> { x_ndc, y_ndc, 1.0 });
            let dir = normalize(far_pt - near_pt);
            var cls: i32 = -1;
            if dir.z < -1e-9 {
                let t = (0.0 - near_pt.z) / dir.z;
                if t > 1e-6 {
                    let P = near_pt + dir * t;
                    if abs(P.y) <= STRIP_HH {
                        var s: i64 = 0;
                        while s < 4 {
                            if abs(P.x - strip_cx(s)) <= STRIP_HW {
                                cls = s as i32;
                            }
                            s += 1;
                        }
                    }
                }
            }
            m[py * W + px] = cls;
            px += 1;
        }
        py += 1;
    }
    return m;
}

// The strip's center pixel from the twin's membership: the x-extremes
// of the strip's pixels (the strips are axis-aligned rectangles), the
// screen's vertical center row. Deep inside the strip — the golden
// samples a pixel no rasterization edge or FXAA tap touches.
fn strip_center(m: const i32[:], s: i32, W: i64, H: i64) -> i64, i64 {
    var min_x: i64 = W;
    var max_x: i64 = 0;
    var py:    i64 = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            if m[py * W + px] == s {
                if px < min_x { min_x = px; }
                if px > max_x { max_x = px; }
            }
            px += 1;
        }
        py += 1;
    }
    return (min_x + max_x) / 2, H / 2;
}

// --- the tonemap goldens (post_tonemap.slang's curves, mirrored) ------

// Stephen Hill's ACES fit, per channel. The fit's input/output matrices
// are white-preserving (row sums 1 — see the shader's LAYOUT note), so
// a GRAY input stays gray through both matrices and the whole 3-channel
// path reduces to the rational fit + saturate. The fixture's strips are
// gray, which is what makes this scalar twin exact.
fn aces_fit(x: f64) -> f64 {
    let a = x * (x + 0.0245786) - 0.000090537;
    let b = x * (0.983729 * x + 0.432951) + 0.238081;
    return a / b;
}

fn tonemap_aces_gray(g: f64) -> f64 {
    return clamp01(aces_fit(g));
}

fn tonemap_reinhard(g: f64) -> f64 {
    return g / (1.0 + g);
}

// --- one full chain frame ------------------------------------------------------

// Records the whole chain (scene -> barrier -> tonemap -> barrier ->
// FXAA -> present) into one frame, submits it, waits, and reads the
// swapchain image back. Returns the pixel buffer (W*H*4, RGBA order —
// readback_read normalizes the byte order only, the encoding decode is
// the caller's). `curve`: the tonemap pass's curve selector (0 ACES /
// 1 Reinhard / 2 linear clamp); `fxaa`: the FXAA pass's enabled flag.
fn chain_frame(sc: render::Swapchain&, rp_scene: render::RenderPass&,
               rp_ldr: render::RenderPass&,
               rp_present: render::RenderPass&,
               pipe_scene: render::Pipeline&,
               pipe_tonemap: render::Pipeline&, pipe_fxaa: render::Pipeline&,
               fb_scene: render::Framebuffer&, fb_ldr: render::Framebuffer&,
               fbh: const u64[:], rb: render::Readback&,
               hdr: u64, ldr: u64, post_samp: u64, quad: u64,
               frame48: const f32[:], lights: const f32[:],
               timeout: i64, curve: f32, fxaa: f32,
               W: i64, H: i64) -> u8[>..] {
    let fidx = render::begin_frame(sc, timeout);
    check("begin_frame", fidx >= 0);
    var fb = render::Framebuffer { handle: fbh[fidx as i32], error: [] };

    // The scene pass: 4 emissive strips into the RGBA16F target (black
    // clear + depth 1.0; zero lights -> output = emissive exactly).
    render::begin_pass(sc, rp_scene, fb_scene, 0, 0, W as u32, H as u32,
                       0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(pipe_scene);
    var tex5:  u64[>..] = [0, 0, 0, 0, 0];
    var samp5: u64[>..] = [0, 0, 0, 0, 0];
    var s:     i64      = 0;
    while s < 4 {
        let cx = strip_cx(s);
        let e  = strip_emissive(s) as f32;
        // Material (16-float flat mirror, the reflected layout):
        // base_color @0..3, metal_rough @4..5, emissive @8..10, tiling
        // @12..13, offset @14..15 (142's mat_white + the emissive slot).
        var mvals: f32[16] = [1.0, 1.0, 1.0, 1.0,
                              0.0, 1.0,
                              0.0, 0.0,
                              e, e, e, 0.0,
                              1.0, 1.0,
                              0.0, 0.0];
        // World: scale (hw, hh, 1) then translate (cx, 0, 0) —
        // column-major (the mat convention).
        var w: f32[16] = [STRIP_HW as f32, 0.0, 0.0, 0.0,
                          0.0, STRIP_HH as f32, 0.0, 0.0,
                          0.0, 0.0, 1.0, 0.0,
                          cx as f32, 0.0, 0.0, 1.0];
        check("strip draw", render::draw_mesh(sc, pipe_scene, quad,
                      mvals, frame48, tex5, samp5, w, lights) == 0);
        s += 1;
    }
    render::end_pass(sc);

    // The HDR target's write -> read dependency before the tonemap pass
    // samples it.
    check("hdr barrier", render::barrier_color_read(sc, hdr) == 0);

    // The tonemap pass: fixed exposure 1.0 + the frame's curve.
    var tframe: f32[4] = [1.0, curve, 0.0, 0.0];
    var tex1:   u64[>..] = [hdr];
    var samp1:  u64[>..] = [post_samp];
    render::begin_pass(sc, rp_ldr, fb_ldr, 0, 0, W as u32, H as u32,
                       0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(pipe_tonemap);
    check("tonemap draw", render::draw_post(sc, pipe_tonemap, tframe,
                  tex1, samp1) == 0);
    render::end_pass(sc);

    // The LDR target's write -> read dependency before the FXAA pass.
    check("ldr barrier", render::barrier_color_read(sc, ldr) == 0);

    // The FXAA pass -> present: threshold 0.05 (linear luma; the
    // weakest edge — aces(0.25) vs black — spans 0.168), span_max 8
    // texels (the console preset's FXAA_SPAN_MAX), texel-sized taps.
    var fframe: f32[8] = [fxaa, 0.05, 8.0, 0.0,
                          1.0 / (W as f32), 1.0 / (H as f32), 0.0, 0.0];
    var tex2: u64[>..] = [ldr];
    var samp2: u64[>..] = [post_samp];
    render::begin_pass(sc, rp_present, fb, 0, 0, W as u32, H as u32,
                       0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(pipe_fxaa);
    check("fxaa draw", render::draw_post(sc, pipe_fxaa, fframe,
                  tex2, samp2) == 0);
    render::end_pass(sc);

    render::readback_record(rb, sc, fidx as i32);
    check("end_frame", render::end_frame(sc, fidx) == 0);
    check("wait_idle", render::wait_idle(sc, timeout) == 0);
    var gpu: u8[>..] = [];
    gpu.resize(W * H * 4, 0);
    let got = render::readback_read(rb, gpu);
    check("readback size", got == W * H * 4);
    return gpu;
}

// The pixel's R channel (readback_read normalizes to RGBA order; the
// strips are gray, R == G == B — the golden pins that separately).
fn px_r(g: const u8[:], px: i64, py: i64, W: i64) -> i64 {
    return g[(py * W + px) * 4] as i64;
}

// The count of pixels with any RGB channel at `val` (the alpha channel
// is 255 everywhere — the post chain writes 1.0 — so it is excluded).
fn count_rgb(g: const u8[:], W: i64, H: i64, val: u8) -> i64 {
    var n:  i64 = 0;
    var py: i64 = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let o = (py * W + px) * 4;
            if g[o] == val || g[o + 1] == val || g[o + 2] == val { n += 1; }
            px += 1;
        }
        py += 1;
    }
    return n;
}

fn main() {
    var d = render::init(false, "");
    if d.handle == 0 {
        render::shutdown(d);
        print("SKIP no Vulkan device");
        return;
    }
    var hs = render::headless_surface(d);
    var sc = render::swapchain_create(d, hs, 256, 256);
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
    let fmt_ok = fmt == FMT_R8G8B8A8_UNORM || fmt == FMT_R8G8B8A8_SRGB
              || fmt == FMT_B8G8R8A8_UNORM || fmt == FMT_B8G8R8A8_SRGB;
    check("swapchain format supported", fmt_ok);

    // --- camera, blocks, mesh --------------------------------------------------
    let eye = vec3<f64> { 0.0, 0.0, 3.0 };
    let view = look_at(eye, vec3<f64> { 0.0, 0.0, 0.0 },
                       vec3<f64> { 0.0, 1.0, 0.0 });
    let proj = perspective(FOV, (W as f64) / (H as f64), NEAR, FAR);
    let vp = mul(proj, view);
    // The twin unprojects through the f32-rounded view*proj the GPU got
    // (142's), so its rays land on exactly the GPU's pixel centers.
    let vf = mat4_f32(view);
    let pf = mat4_f32(proj);
    let vp32 = mul(f32x16_to_mat4(pf), f32x16_to_mat4(vf));
    let inv_vp = inverse(vp32);

    // The light block: ZERO lights (empty scene) — the pbr_lights
    // variant's loop runs 0 times, so the strips' output is their
    // emissive exactly (142's "shadowed ground is EXACTLY zero" note's
    // mirror: with no light at all, only the emissive survives).
    scene::clear();
    let lights = scene::light_list_build(vp, 8);
    check("light list empty", lights[0] == 0.0);

    // The frame block (48 floats — the pbr_lights variant's layout):
    // view@0..15, proj@16..31, light_dir/color unused (zero lights),
    // cam_pos@40..42, fog density 0 (the exact no-op).
    var frame48: f32[48] = [0.0; 48];
    var k:        i64    = 0;
    while k < 16 { frame48[k] = vf[k]; frame48[k + 16] = pf[k]; k += 1; }
    frame48[40] = 0.0; frame48[41] = 0.0; frame48[42] = 3.0; // cam_pos

    let qverts = quad_verts();
    let qidx: u32[6] = [0, 1, 2, 0, 2, 3];
    let quad = assets::mesh_upload(d.handle, qverts, 4, qidx, 6);
    check("quad mesh upload", quad.handle != 0);
    check("quad mesh waited", assets::mesh_wait(quad));

    // --- the post chain's resources --------------------------------------------
    // The scene target: RGBA16F color + D32 depth, offscreen pass (the
    // color ends SHADER_READ_ONLY — the tonemap pass samples it).
    var rp_scene = render::render_pass_create_offscreen(d, 97, 126);
    check("scene offscreen pass", rp_scene.handle != 0);
    let hdr = render::texture_create_color(d, info.width, info.height, 97);
    check("hdr texture (RGBA16F)", hdr != 0);
    let depth = render::texture_create_depth(d, info.width, info.height);
    check("depth texture", depth != 0);
    var fb_scene = render::framebuffer_create_offscreen(d, rp_scene, hdr,
                                                        depth,
                                                        info.width,
                                                        info.height);
    check("scene framebuffer", fb_scene.handle != 0);

    // The LDR target: RGBA8 linear, color-only offscreen pass.
    var rp_ldr = render::render_pass_create_offscreen(d, 37, 0);
    check("ldr offscreen pass", rp_ldr.handle != 0);
    let ldr = render::texture_create_color(d, info.width, info.height, 37);
    check("ldr texture (RGBA8)", ldr != 0);
    var fb_ldr = render::framebuffer_create_offscreen(d, rp_ldr, ldr, 0,
                                                      info.width,
                                                      info.height);
    check("ldr framebuffer", fb_ldr.handle != 0);

    // The present pass: color-only (the post chain's depth is the
    // scene's — the post passes have depth test + write off).
    var rp_present = render::render_pass_create(d, fmt, 0);
    check("present pass", rp_present.handle != 0);

    // The three pipelines: the scene's mesh lights variant against the
    // offscreen scene pass; the two post passes against their targets.
    var pipe_scene = render::mesh_pipeline_lights(d, rp_scene);
    check("mesh lights pipeline", pipe_scene.handle != 0);
    var pipe_tonemap = render::post_tonemap_pipeline(d, rp_ldr);
    check("tonemap pipeline", pipe_tonemap.handle != 0);
    var pipe_fxaa = render::post_fxaa_pipeline(d, rp_present);
    check("fxaa pipeline", pipe_fxaa.handle != 0);

    // The post sampler: linear + clamp. Pixel-center sampling of the
    // post targets is exact (the uv lands on texel centers); the clamp
    // keeps the FXAA edge taps inside the target.
    let post_samp = assets::sampler_create(d.handle, assets::FILTER_LINEAR,
                    assets::FILTER_LINEAR, assets::WRAP_CLAMP_TO_EDGE,
                    assets::WRAP_CLAMP_TO_EDGE, 1);
    check("post sampler", post_samp != 0);

    let rb = render::readback_create(d, sc, info.width, info.height);
    check("readback", rb.handle != 0);

    // Framebuffers for the swapchain images begin_frame hands back.
    var fbh: u64[>..] = [];
    var i:   i32      = 0;
    while i < info.image_count {
        var fb = render::framebuffer_create(d, rp_present, sc, i);
        if fb.handle != 0 { fbh.push(fb.handle); }
        i = i + 1;
    }
    check("framebuffers", fbh.len == info.image_count);

    // --- the twin ---------------------------------------------------------------
    let m = strip_twin(inv_vp, W, H);
    var n_bg:  i64 = 0;
    var n_st:  i64[4] = [0, 0, 0, 0];
    var py: i64 = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let c = m[py * W + px];
            if c < 0 { n_bg += 1; } else { n_st[c] += 1; }
            px += 1;
        }
        py += 1;
    }
    check("all 4 strips on screen", n_st[0] > 100 && n_st[1] > 100
          && n_st[2] > 100 && n_st[3] > 100);
    check("background on screen", n_bg > 100);

    // --- the four frames ---------------------------------------------------------
    // 1: ACES, FXAA off   — the tonemap golden + no-blowout probe.
    // 2: Reinhard, off    — the curve-selector golden.
    // 3: linear clamp, off — the blowout probe (the contrast).
    // 4: ACES, FXAA on    — the on/off diff pair against frame 1.
    let g1 = chain_frame(sc, rp_scene, rp_ldr, rp_present, pipe_scene,
                  pipe_tonemap, pipe_fxaa, fb_scene, fb_ldr, fbh, rb,
                  hdr, ldr, post_samp, quad.handle, frame48, lights,
                  2000000000, 0.0, 0.0, W, H);
    let g2 = chain_frame(sc, rp_scene, rp_ldr, rp_present, pipe_scene,
                  pipe_tonemap, pipe_fxaa, fb_scene, fb_ldr, fbh, rb,
                  hdr, ldr, post_samp, quad.handle, frame48, lights,
                  2000000000, 1.0, 0.0, W, H);
    let g3 = chain_frame(sc, rp_scene, rp_ldr, rp_present, pipe_scene,
                  pipe_tonemap, pipe_fxaa, fb_scene, fb_ldr, fbh, rb,
                  hdr, ldr, post_samp, quad.handle, frame48, lights,
                  2000000000, 2.0, 0.0, W, H);
    let g4 = chain_frame(sc, rp_scene, rp_ldr, rp_present, pipe_scene,
                  pipe_tonemap, pipe_fxaa, fb_scene, fb_ldr, fbh, rb,
                  hdr, ldr, post_samp, quad.handle, frame48, lights,
                  2000000000, 0.0, 1.0, W, H);

    // --- 1. the ACES golden + the no-blowout probe ------------------------------
    var prev_b: i64 = -1;
    var s: i64 = 0;
    while s < 4 {
        let cx, cy = strip_center(m, s as i32, W, H);
        check("aces: strip center on the strip", m[cy * W + cx] == s as i32);
        let exp = expected_byte(tonemap_aces_gray(strip_emissive(s)), fmt);
        let got = px_r(g1, cx, cy, W);
        // +-2 bytes: the f32-vs-f64 golden rounding + UNORM/sRGB encode
        // quantization (the GPU's path is exact to ~1e-6 relative).
        check("aces: strip center matches the analytic fit",
              iabs(got - exp) <= 2);
        // Gray in -> gray out (the matrices are white-preserving).
        let o = (cy * W + cx) * 4;
        check("aces: strip center is gray",
              iabs(g1[o + 1] as i64 - got) <= 1
           && iabs(g1[o + 2] as i64 - got) <= 1);
        // The robust golden: strictly monotonic across the strips.
        check("aces: monotonic across strips", got > prev_b);
        prev_b = got;
        s += 1;
    }
    // The no-blowout histogram probe: ACES rolls the highlights off —
    // no RGB channel anywhere reaches 255 (aces(4) ~ 0.91 -> byte
    // 232 UNORM / 245 sRGB-encoded).
    check("aces: no blowout (no 255 pixel)", count_rgb(g1, W, H, 255) == 0);

    // --- 2. the Reinhard golden (the curve is selectable) ------------------------
    prev_b = -1;
    s = 0;
    while s < 4 {
        let cx, cy = strip_center(m, s as i32, W, H);
        let exp = expected_byte(tonemap_reinhard(strip_emissive(s)), fmt);
        let got = px_r(g2, cx, cy, W);
        check("reinhard: strip center matches the analytic curve",
              iabs(got - exp) <= 2);
        check("reinhard: monotonic across strips", got > prev_b);
        prev_b = got;
        s += 1;
    }
    check("reinhard: no blowout (no 255 pixel)",
          count_rgb(g2, W, H, 255) == 0);

    // --- 3. the blowout probe (the linear-clamp contrast) ------------------------
    // Without tonemapping the >= 1 strips clip: 255 pixels EXIST (the
    // ACES frame's lack of them is the curve's doing, not the fixture's).
    check("linear clamp: blowout exists (255 pixels)",
          count_rgb(g3, W, H, 255) > 0);
    s = 0;
    while s < 4 {
        let cx, cy = strip_center(m, s as i32, W, H);
        let e = strip_emissive(s);
        // saturate: exact for the >= 1 strips (1.0 -> 255 under every
        // encoding); 0.25 passes through (the golden, +-2).
        let lin = if e >= 1.0 { 1.0 } else { e };
        let exp = expected_byte(lin, fmt);
        let got = px_r(g3, cx, cy, W);
        if e >= 1.0 {
            check("linear clamp: hot strip clips to 255", got == 255);
        } else {
            check("linear clamp: sub-1 strip passes through",
                  iabs(got - exp) <= 2);
        }
        s += 1;
    }
    // The background stays 0 (hdr 0 -> clamp 0 -> passthrough).
    var n_bg_dirty: i64 = 0;
    py = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            if m[py * W + px] < 0 {
                let o = (py * W + px) * 4;
                if g3[o] != 0 || g3[o + 1] != 0 || g3[o + 2] != 0 {
                    n_bg_dirty += 1;
                }
            }
            px += 1;
        }
        py += 1;
    }
    check("linear clamp: background stays black", n_bg_dirty == 0);

    // --- 4. the FXAA on/off diff ---------------------------------------------------
    // The console preset's taps run ALONG an edge (straight axis-aligned
    // runs are untouched); the strips' 16 free-floating corners are
    // where the blend lands. Two invariants, both pinned:
    //   * every differing pixel sits in the 3x3-membership-straddle
    //     band — the set of pixels whose processing decision (the
    //     diagonal luma range test) can fire. Flat regions (strip
    //     interiors, background) are byte-identical: the enabled=0
    //     passthrough and the flat-region passthrough are the same
    //     exact center sample.
    //   * the frames DO differ (the corners actually smooth).
    var band: i32[>..] = [];
    band.resize(W * H, 0);
    py = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let pidx = py * W + px;
            let own = m[pidx];
            var mixed: i32 = 0;
            var dy: i64 = -1;
            while dy <= 1 {
                var dx: i64 = -1;
                while dx <= 1 {
                    let nx = px + dx;
                    let ny = py + dy;
                    if nx >= 0 && nx < W && ny >= 0 && ny < H
                       && m[ny * W + nx] != own {
                        mixed = 1;
                    }
                    dx += 1;
                }
                dy += 1;
            }
            band[pidx] = mixed;
            px += 1;
        }
        py += 1;
    }
    var n_diff: i64 = 0;
    var n_out:  i64 = 0;
    py = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let pidx = py * W + px;
            let o = pidx * 4;
            if g1[o] != g4[o] || g1[o + 1] != g4[o + 1]
               || g1[o + 2] != g4[o + 2] {
                n_diff += 1;
                if band[pidx] == 0 { n_out += 1; }
            }
            px += 1;
        }
        py += 1;
    }
    check("fxaa: edge pixels differ (corners smooth)", n_diff > 8);
    check("fxaa: flat regions byte-identical (diffs only in the band)",
          n_out == 0);

    print("OK post tonemap v1");
}
