// 140_directional_shadows — M2-T3a (R-REN-6): directional shadows v1.
//
// The full shadow path end to end on lavapipe: a depth-only pass
// (shadow_depth.slang into a D32_SFLOAT map, render::shadow_depth_pipeline)
// renders the cube caster; the pbr_lights_shadows variant samples it
// (PCF + slope-scaled bias, mesh_pbr.slang's SHADOWS section) and the
// plane's shading darkens exactly where the cube occludes the sun.
//
// The golden is an ANALYTIC mask, not a stored image: every pixel's
// camera ray is classified on the CPU (cube hit -> skip; plane hit ->
// ray-vs-box shadow test toward the sun), and the GPU's dark/lit mask
// is compared against it with morphological margins that absorb the
// bias, the 3x3 PCF reach and the texel quantization:
//   * no dark pixel outside the dilated expected region (no acne, no
//     shadow in the wrong place — a -Z/light-direction mixup lands here);
//   * every eroded expected-shadow pixel dark (the shadow is there, not
//     over-shifted by bias — peter-panning lands here);
//   * contact probes 0.15 m out from the cube's base edges stay dark
//     (the shadow is attached to its caster);
//   * the dark pixels' centroid sits on the sun-opposite side of the
//     cube (the shadow falls away from the sun).
//
// Scene: 6x6 plane at z=0, 1x1x1 cube centered (0.6, 0.6, 0.5) (base
// [0.1, 1.1]^2 on the plane, top z=1), sun toward normalize(0.4, 0.3,
// 1.0) — the shadow sweeps the -(0.4, 0.3) direction. Camera (0, 0, 3)
// looking at the origin, 65 deg FOV, far 15 (a modest far keeps the
// fit-to-view map's texels small enough to resolve the 1 m cube).
//
// Headless: SKIPs without a Vulkan device (run_tests' convention).

import engine from "../../..";
import engine.render;
import engine.assets;
import engine.scene;
import mat;
import vec; // dot/cross/normalize/length/abs
import math; // pow/sqrt
import quat; // rotation/compose (bare, as 130 imports it)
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

// The decode half of the sRGB transfer (130's): the readback bytes of
// an sRGB attachment decode to linear here; UNORM formats pass through.
fn dec_srgb(c: f64) -> f64 {
    let v = clamp01(c);
    if v <= 0.04045 { return v / 12.92; }
    return pow((v + 0.055) / 1.055, 2.4);
}

const FMT_R8G8B8A8_UNORM: i32 = 37;
const FMT_R8G8B8A8_SRGB:  i32 = 43;
const FMT_B8G8R8A8_UNORM: i32 = 44;
const FMT_B8G8R8A8_SRGB:  i32 = 50;

// One readback pixel's mean linear luminance (130's — readback_read
// normalizes byte order only, the encoding decode happens here).
fn px_lum(fmt: i32, px: const u8[:], o: i64) -> f64 {
    var r = px[o] as f64 / 255.0;
    var g = px[o + 1] as f64 / 255.0;
    var b = px[o + 2] as f64 / 255.0;
    if fmt == FMT_R8G8B8A8_SRGB || fmt == FMT_B8G8R8A8_SRGB {
        r = dec_srgb(r);
        g = dec_srgb(g);
        b = dec_srgb(b);
    }
    return (r + g + b) / 3.0;
}

// mat4 <-> float16 helpers (130's): column-major, the layout every
// block here (view/proj/world push/ShadowFrame) uses.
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

// --- the scene's geometry ------------------------------------------------------

const FOV:  f64 = 1.1344640137963142; // 65 degrees
const NEAR: f64 = 0.1;
const FAR:  f64 = 15.0;
// M2-T3b: the shadow map is the 2x2 cascade atlas (ATLAS_SIZE^2);
// MAP_SIZE is one cascade's tile edge. This test renders a SINGLE
// cascade (shadow_fit, splits at +inf) into tile 0 — the atlas layout
// is the shader's, the fit is T3a's.
const MAP_SIZE:   i64 = 1024;
const ATLAS_SIZE: i64 = 2048;
const BUDGET:     i64 = 8;
// The cube: base [0.1, 1.1]^2 on the plane, top at z=1. (Functions,
// not consts — Goose consts want literals.)
fn cube_min() -> vec3<f64> { vec3<f64> { 0.1, 0.1, 0.0 } }
fn cube_max() -> vec3<f64> { vec3<f64> { 1.1, 1.1, 1.0 } }
// The sun: direction TOWARD the light (the scene's convention).
fn sun_toward() -> vec3<f64> { normalize(vec3<f64> { 0.4, 0.3, 1.0 }) }
// Bias (world meters): the constant term + slope scale x tan(slope).
const CONST_BIAS:  f64 = 0.03;
const SLOPE_SCALE: f64 = 0.06;

// The 6x6 plane at z=0: +Z normals, tangent +x, zero UVs (130's quad,
// widened — every texture slot binds handle 0, the fallbacks are
// identities under the glTF multiplication).
fn plane_verts() -> f32[>..] {
    var out: f32[>..] = [];
    out.resize(4 * assets::MESH_VERTEX_FLOATS, 0.0);
    let cx: f32[8] = [-3.0, -3.0, 3.0, -3.0, 3.0, 3.0, -3.0, 3.0];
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

// The 1x1x1 cube centered at the origin: 24 verts, flat per-face
// normals (the shadow silhouette stays crisp), tangent +x, zero UVs.
fn cube_verts() -> f32[>..] {
    var out: f32[>..] = [];
    out.resize(24 * assets::MESH_VERTEX_FLOATS, 0.0);
    // Per face: normal + the four corners (CCW seen from outside).
    let nrm: f64[18] = [
        1.0, 0.0, 0.0, -1.0, 0.0, 0.0,
        0.0, 1.0, 0.0, 0.0, -1.0, 0.0,
        0.0, 0.0, 1.0, 0.0, 0.0, -1.0,
    ];
    let cor: f64[72] = [
        // +X
        0.5, -0.5, -0.5, 0.5, 0.5, -0.5, 0.5, 0.5, 0.5, 0.5, -0.5, 0.5,
        // -X
        -0.5, -0.5, -0.5, -0.5, -0.5, 0.5, -0.5, 0.5, 0.5, -0.5, 0.5, -0.5,
        // +Y
        -0.5, 0.5, -0.5, -0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5, -0.5,
        // -Y
        -0.5, -0.5, -0.5, 0.5, -0.5, -0.5, 0.5, -0.5, 0.5, -0.5, -0.5, 0.5,
        // +Z
        -0.5, -0.5, 0.5, 0.5, -0.5, 0.5, 0.5, 0.5, 0.5, -0.5, 0.5, 0.5,
        // -Z
        -0.5, -0.5, -0.5, -0.5, 0.5, -0.5, 0.5, 0.5, -0.5, 0.5, -0.5, -0.5,
    ];
    var f: i64 = 0;
    while f < 6 {
        var v: i64 = 0;
        while v < 4 {
            let o = (f * 4 + v) * assets::MESH_VERTEX_FLOATS;
            out[o] = cor[f * 12 + v * 3] as f32;
            out[o + 1] = cor[f * 12 + v * 3 + 1] as f32;
            out[o + 2] = cor[f * 12 + v * 3 + 2] as f32;
            out[o + 3] = nrm[f * 3] as f32;
            out[o + 4] = nrm[f * 3 + 1] as f32;
            out[o + 5] = nrm[f * 3 + 2] as f32;
            out[o + 6] = 1.0; out[o + 7] = 0.0; out[o + 8] = 0.0; out[o + 9] = 1.0;
            v += 1;
        }
        f += 1;
    }
    return out;
}

// --- the analytic mask twin ------------------------------------------------------

// Ray-vs-AABB (slab method): does the ray from `o` along `d` hit the
// box [bmin, bmax] at t > ~0? The tiny t floor keeps a ray originating
// ON the box (the plane's contact line) from self-hitting at t=0.
fn ray_box(o: vec3<f64>, d: vec3<f64>, bmin: vec3<f64>, bmax: vec3<f64>) -> bool {
    var tmin: f64 = 1e-4;
    var tmax: f64 = 1e9;
    var ax:   i64 = 0;
    while ax < 3 {
        var oc: f64;
        var dc: f64;
        var b0: f64;
        var b1: f64;
        if ax == 0 {
            oc = o.x; dc = d.x; b0 = bmin.x; b1 = bmax.x;
        } else if ax == 1 {
            oc = o.y; dc = d.y; b0 = bmin.y; b1 = bmax.y;
        } else {
            oc = o.z; dc = d.z; b0 = bmin.z; b1 = bmax.z;
        }
        if abs(dc) < 1e-12 {
            if oc < b0 || oc > b1 { return false; }
        } else {
            var t0 = (b0 - oc) / dc;
            var t1 = (b1 - oc) / dc;
            if t0 > t1 {
                let tm = t0; t0 = t1; t1 = tm;
            }
            if t0 > tmin { tmin = t0; }
            if t1 < tmax { tmax = t1; }
            if tmin > tmax { return false; }
        }
        ax += 1;
    }
    return tmax >= tmin;
}

// Per-pixel classification through the f32-rounded view*proj the GPU
// rasterized with (130's NDC convention: row 0 = ndc.y -1):
//   -1 = the cube covers the pixel (skip: it shades, not the plane),
//    0 = the plane is lit there (no occluder toward the sun),
//    1 = the plane is shadowed there (the sun ray hits the cube).
// wx/wy carry the plane hit point (0, 0 when skipped) for the
// centroid sanity check.
fn classify(inv_vp: vec4<f64>[4], W: i64, H: i64) -> i32[>..], f64[>..], f64[>..] {
    var cls: i32[>..] = [];
    cls.resize(W * H, 0);
    var wxs: f64[>..] = [];
    wxs.resize(W * H, 0.0);
    var wys: f64[>..] = [];
    wys.resize(W * H, 0.0);
    let toward = sun_toward();
    let bmin = cube_min();
    let bmax = cube_max();
    var py: i64 = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let pidx = py * W + px;
            let x_ndc = 2.0 * (px + 0.5) / W - 1.0;
            let y_ndc = 2.0 * (py + 0.5) / H - 1.0;
            let near_pt = transform_point(inv_vp,
                          vec3<f64> { x_ndc, y_ndc, 0.0 });
            let far_pt = transform_point(inv_vp,
                         vec3<f64> { x_ndc, y_ndc, 1.0 });
            let dir = normalize(far_pt - near_pt);
            var c: i32 = -1;
            if ray_box(near_pt, dir, bmin, bmax) {
                c = -1; // the cube itself — excluded from the mask
            } else if dir.z < -1e-9 {
                let t = (0.0 - near_pt.z) / dir.z;
                if t > 1e-6 {
                    let P = near_pt + dir * t;
                    if abs(P.x) <= 3.0 && abs(P.y) <= 3.0 {
                        wxs[pidx] = P.x;
                        wys[pidx] = P.y;
                        c = if ray_box(P, toward, bmin, bmax) { 1 } else { 0 };
                    }
                }
            }
            cls[pidx] = c;
            px += 1;
        }
        py += 1;
    }
    return cls, wxs, wys;
}

// Separable square-kernel morphology over a class mask (s(q) = 1 only
// where cls == `want`; every other class counts as 0 for both
// directions, which is the conservative side). is_max = dilate (any),
// else erode (all). Out-of-image neighbors are neutral (0 for dilate,
// 1 for erode). The radius is in pixels: 1 px ~ 0.03 m on the plane
// here.
fn mask_morph(cls: const i32[:], W: i64, H: i64, R: i64, is_max: bool,
              want: i32) -> i32[>..] {
    var tmp: i32[>..] = [];
    tmp.resize(W * H, 0);
    var out: i32[>..] = [];
    out.resize(W * H, 0);
    var py: i64 = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            var acc: i32 = if is_max { 0 } else { 1 };
            var dx:  i64 = -R;
            while dx <= R {
                let nx = px + dx;
                var s: i32 = 0;
                if nx >= 0 && nx < W && cls[py * W + nx] == want { s = 1; }
                if is_max {
                    if s == 1 { acc = 1; }
                } else if s != 1 { acc = 0; }
                dx += 1;
            }
            tmp[py * W + px] = acc;
            px += 1;
        }
        py += 1;
    }
    py = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            var acc: i32 = if is_max { 0 } else { 1 };
            var dy:  i64 = -R;
            while dy <= R {
                let ny = py + dy;
                var s: i32 = 0;
                if ny >= 0 && ny < H && tmp[ny * W + px] == 1 { s = 1; }
                if is_max {
                    if s == 1 { acc = 1; }
                } else if s != 1 { acc = 0; }
                dy += 1;
            }
            out[py * W + px] = acc;
            px += 1;
        }
        py += 1;
    }
    return out;
}

// World point -> the pixel that shows it (the classify convention's
// inverse), clamped into the image.
fn project(vp32: vec4<f64>[4], P: vec3<f64>, W: i64, H: i64) -> i64, i64 {
    let c = mul(vp32, vec4<f64> { P.x, P.y, P.z, 1.0 });
    let ndc = vec3<f64> { c.x / c.w, c.y / c.w, c.z / c.w };
    var px = ((ndc.x + 1.0) * 0.5 * W - 0.5) as i64;
    var py = ((ndc.y + 1.0) * 0.5 * H - 0.5) as i64;
    if px < 0 { px = 0; }
    if px > W - 1 { px = W - 1; }
    if py < 0 { py = 0; }
    if py > H - 1 { py = H - 1; }
    return px, py;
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
    let fmt_ok = fmt == FMT_R8G8B8A8_UNORM || fmt == FMT_R8G8B8A8_SRGB
              || fmt == FMT_B8G8R8A8_UNORM || fmt == FMT_B8G8R8A8_SRGB;
    check("swapchain format supported", fmt_ok);

    // --- the scene: plane (receiver) + cube (caster) + sun -------------------
    scene::clear();
    let plane_e = scene::entity_new();
    scene::transform_set(plane_e, scene::Transform { .. });
    var mr_plane = scene::MeshRenderer { .. };
    mr_plane.flags = 2; // bit1: receive (the plane is not a caster)
    scene::mesh_renderer_set(plane_e, mr_plane);

    let cube_e = scene::entity_new();
    var t_cube = scene::Transform { .. };
    t_cube.pos = vec3<f64> { 0.6, 0.6, 0.5 };
    scene::transform_set(cube_e, t_cube);
    var mr_cube = scene::MeshRenderer { .. };
    mr_cube.flags = 1; // bit0: cast — the shadow pass draws this entity
    scene::mesh_renderer_set(cube_e, mr_cube);

    // The sun: directional, shadows on; the rotation turns the world
    // +Z axis (the toward-light convention) onto TOWARD.
    let sun_e = scene::entity_new();
    var t_sun = scene::Transform { .. };
    t_sun.rot = rotation(vec3<f64> { 0.0, 0.0, 1.0 }, sun_toward());
    scene::transform_set(sun_e, t_sun);
    var lt = scene::Light { .. };
    lt.kind = scene::LIGHT_DIRECTIONAL;
    lt.color = vec3<f64> { 1.0, 1.0, 1.0 };
    lt.intensity = 3.0;
    lt.shadows = true;
    scene::light_set(sun_e, lt);

    // --- meshes + pipelines ----------------------------------------------------
    let pverts = plane_verts();
    let pidx: u32[6] = [0, 1, 2, 0, 2, 3];
    let plane_mesh = assets::mesh_upload(d.handle, pverts, 4, pidx, 6);
    check("plane mesh upload", plane_mesh.handle != 0);
    check("plane mesh waited", assets::mesh_wait(plane_mesh));
    let cverts = cube_verts();
    let cidx: u32[36] = [
        0, 1, 2, 0, 2, 3, 4, 5, 6, 4, 6, 7,
        8, 9, 10, 8, 10, 11, 12, 13, 14, 12, 14, 15,
        16, 17, 18, 16, 18, 19, 20, 21, 22, 20, 22, 23,
    ];
    let cube_mesh = assets::mesh_upload(d.handle, cverts, 24, cidx, 36);
    check("cube mesh upload", cube_mesh.handle != 0);
    check("cube mesh waited", assets::mesh_wait(cube_mesh));

    // The main pass: color + D32 depth (130's shape), PBR + lights +
    // SHADOWS.
    var rp = render::render_pass_create(d, fmt, 126);
    check("render pass", rp.handle != 0);
    var pipe = render::mesh_pipeline_lights_shadows(d, rp);
    check("shadows pipeline", pipe.handle != 0);

    // The shadow pass: depth-only rp + the 2x2 cascade atlas + a
    // framebuffer over the atlas's view (the texture outlives the
    // framebuffer). This test's single cascade rides tile 0.
    var rp_d = render::render_pass_create_depth(d, 126);
    check("depth render pass", rp_d.handle != 0);
    let map = render::texture_create_depth(d, ATLAS_SIZE as i32,
                                           ATLAS_SIZE as i32);
    check("depth map texture", map != 0);
    var fb_d = render::framebuffer_create_depth(d, rp_d, map,
                                                ATLAS_SIZE as i32,
                                                ATLAS_SIZE as i32);
    check("depth framebuffer", fb_d.handle != 0);
    var pipe_d = render::shadow_depth_pipeline(d, rp_d);
    check("shadow depth pipeline", pipe_d.handle != 0);

    // The shadow-map sampler: nearest + clamp (the PCF taps are exact
    // texel reads; the clamp keeps edge taps inside the map).
    let samp_shadow = assets::sampler_create(d.handle, assets::FILTER_NEAREST,
                    assets::FILTER_NEAREST, assets::WRAP_CLAMP_TO_EDGE,
                    assets::WRAP_CLAMP_TO_EDGE, 1);
    check("shadow sampler", samp_shadow != 0);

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

    // --- camera, fit, blocks ---------------------------------------------------
    let eye = vec3<f64> { 0.0, 0.0, 3.0 };
    let view = look_at(eye, vec3<f64> { 0.0, 0.0, 0.0 },
                       vec3<f64> { 0.0, 1.0, 0.0 });
    let proj = perspective(FOV, (W as f64) / H, NEAR, FAR);
    let vp = mul(proj, view);
    // The twin unprojects through the f32-rounded view*proj the GPU got
    // (130's), so its rays land on exactly the GPU's pixel centers.
    let vf = mat4_f32(view);
    let pf = mat4_f32(proj);
    let vp32 = mul(f32x16_to_mat4(pf), f32x16_to_mat4(vf));
    let inv_vp = inverse(vp32);

    // One shadow_fit feeds BOTH frame blocks (the pass that writes the
    // map and the pass that samples it can never disagree).
    let sv = scene::shadow_fit(vp, sun_toward(), MAP_SIZE, CONST_BIAS, SLOPE_SCALE);
    check("shadow fit non-degenerate", sv.params[0] > 0.0);

    // The light block (the sun carries the shadow flag in pos_dir.w).
    let lights = scene::light_list_build(vp, BUDGET);
    check("light block built", lights[0] == 1.0);

    // The SHADOWS variant's frame block (M2-T4's layout): the standard
    // 48 floats + shadow_vp[4] (64) + shadow_params[4] (16) +
    // shadow_splits (4) + spot_vp[4] (64) + spot_params[4] (16) +
    // spot_tile[4] (16) = 228 floats / 912 bytes. This test is the
    // single-cascade regression: cascade 0 carries shadow_fit's bytes,
    // the unused cascades keep identity/zero, and the splits sit at
    // +inf — the shader always selects cascade 0 and never blends. The
    // M2-T4 spot region stays zero (no spot lights: every slot inactive
    // = lit, the render is M2-T3b's exactly).
    var frame228: f32[228] = [0.0; 228];
    var k:        i64      = 0;
    while k < 16 { frame228[k] = vf[k]; frame228[k + 16] = pf[k]; k += 1; }
    frame228[40] = 0.0; frame228[41] = 0.0; frame228[42] = 3.0; // cam_pos
    let svp = mat4_f32(sv.vp);
    k = 0;
    while k < 16 { frame228[48 + k] = svp[k]; k += 1; }
    // Cascades 1-3: identity vp (never sampled — the splits exclude
    // them), zero params.
    let ident16: f32[16] = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1];
    k = 0;
    while k < 16 {
        frame228[64 + k] = ident16[k];
        frame228[80 + k] = ident16[k];
        frame228[96 + k] = ident16[k];
        k += 1;
    }
    frame228[112] = sv.params[0];
    frame228[113] = sv.params[1];
    frame228[114] = sv.params[2];
    frame228[115] = sv.params[3];
    frame228[128] = 1e30;
    frame228[129] = 1e30;
    frame228[130] = 1e30;
    frame228[131] = 0.15; // the blend fraction (unused: no blending)

    // The shadow pass's frame block: cascade 0's bytes, standalone
    // (80 B — the ShadowFrame is per-cascade).
    var sframe: f32[20] = [0.0; 20];
    k = 0;
    while k < 16 { sframe[k] = svp[k]; k += 1; }
    sframe[16] = sv.params[0];
    sframe[17] = sv.params[1];
    sframe[18] = sv.params[2];
    sframe[19] = sv.params[3];
    // The stub material block (16 B — the 2-UB contract's lower slot).
    var stub4: f32[4] = [0.0, 0.0, 0.0, 0.0];

    // Material: white albedo, metallic 0, roughness 1 (130's).
    var mat_white: f32[16] = [1.0, 1.0, 1.0, 1.0,
                              0.0, 1.0,
                              0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
                              1.0, 1.0, 0.0, 0.0];
    // Texture/sampler lists in the variant's binding order: the five
    // base pairs stay on fallbacks (handle 0); the sun's map + nearest
    // sampler ride bindings 15/16; the M2-T4 spot atlas pair (17/18)
    // stays on fallbacks (no spot lights — never sampled; the sampler
    // slot would reuse samp_shadow's handle, the state is identical).
    var tex7:   u64[>..] = [0, 0, 0, 0, 0, map, 0];
    var samp7:  u64[>..] = [0, 0, 0, 0, 0, samp_shadow, samp_shadow];
    var none64: u64[>..] = [];
    var noneF:  f32[>..] = [];

    // --- the frame: shadow pass -> barrier -> main pass ------------------------
    let fidx = render::begin_frame(sc, 1400000000);
    check("begin_frame", fidx >= 0);
    var fb = render::Framebuffer { handle: fbh[fidx as i32], error: [] };

    // The depth-only pass: every MeshRenderer with flags bit0, drawn
    // with the entity's world transform (the scene gates the loop).
    // One render pass for the whole atlas: begin_pass clears it all
    // (loadOp CLEAR ignores the scissor), then the viewport/scissor
    // pin cascade 0's tile before the draws.
    render::begin_pass(sc, rp_d, fb_d, 0, 0,
                       ATLAS_SIZE as u32, ATLAS_SIZE as u32,
                       0.0, 0.0, 0.0, 1.0);
    check("tile viewport", render::set_viewport_scissor(sc, 0, 0,
                          MAP_SIZE as u32, MAP_SIZE as u32) == 0);
    render::pipeline_new_frame(pipe_d);
    var ncasters: i64 = 0;
    var e:        u32 = 0;
    let nent = scene::entity_count();
    while e < nent {
        let ent = scene::entity_at(e);
        let mr, mok = scene::mesh_renderer_get(ent);
        if mok && (mr.flags & 1) != 0 {
            let t, tok = scene::transform_get(ent);
            check("caster transform", tok);
            let w = mat4_f32(compose(t.pos, t.rot, t.scale));
            check("shadow draw", render::draw_mesh(sc, pipe_d, cube_mesh.handle,
                          stub4, sframe, none64, none64, w, noneF) == 0);
            ncasters += 1;
        }
        e += 1;
    }
    check("one caster in the scene", ncasters == 1);
    render::end_pass(sc);

    // The map's write -> read dependency before the sampling pass.
    check("depth barrier", render::barrier_depth_read(sc, map) == 0);

    // The main pass: plane + cube through the SHADOWS variant.
    render::begin_pass(sc, rp, fb, 0, 0, info.width as u32,
                       info.height as u32, 0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(pipe);
    let w_ident: f32[16] = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1];
    check("plane draw", render::draw_mesh(sc, pipe, plane_mesh.handle,
                  mat_white, frame228, tex7, samp7, w_ident, lights) == 0);
    // The cube's world: translate (0.6, 0.6, 0.5), identity rotation.
    var w_cube: f32[16] = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0,
                           0.6, 0.6, 0.5, 1];
    check("cube draw", render::draw_mesh(sc, pipe, cube_mesh.handle,
                  mat_white, frame228, tex7, samp7, w_cube, lights) == 0);
    render::end_pass(sc);

    render::readback_record(rb, sc, fidx as i32);
    check("end_frame", render::end_frame(sc, fidx) == 0);
    check("wait_idle", render::wait_idle(sc, 1000000000) == 0);
    var gpu: u8[>..] = [];
    gpu.resize(W * H * 4, 0);
    let got = render::readback_read(rb, gpu);
    check("readback size", got == W * H * 4);

    // --- the analytic mask + the assertions ------------------------------------
    let cls, wxs, wys = classify(inv_vp, W, H);
    // Dark = the sun's contribution is gone: the lit plane sits near
    // 0.8 linear, the shadowed plane at 0 — 0.25 splits them with room
    // to spare (the PCF penumbra's partial values land on the lit side,
    // which only ever widens the safe margins).
    var dark: i32[>..] = [];
    dark.resize(W * H, 0);
    var n_dark:   i64 = 0;
    var n_shadow: i64 = 0;
    var n_lit:    i64 = 0;
    var py:       i64 = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let pidx = py * W + px;
            let lum = px_lum(fmt, gpu, pidx * 4);
            if lum < 0.25 { dark[pidx] = 1; n_dark += 1; }
            if cls[pidx] == 1 { n_shadow += 1; }
            if cls[pidx] == 0 { n_lit += 1; }
            px += 1;
        }
        py += 1;
    }
    check("mask has shadow + lit plane pixels", n_shadow > 200 && n_lit > 1000);
    check("GPU dark pixels exist", n_dark > 50);

    // The margins: 3 px ~ 0.09 m on the plane — the bias (0.06 m along
    // the light, and the boundary here is texel-quantized anyway), the
    // PCF reach (~1 texel = 0.023 m) and the quantization itself all
    // fit well inside.
    let R: i64 = 3;
    let er = mask_morph(cls, W, H, R, false, 1); // eroded: deep shadow
    let di = mask_morph(cls, W, H, R, true, 1);  // dilated: maybe shadow
    // The cube's own silhouette, dilated: the rasterizer covers the
    // pixel band around the analytic box with the cube's (partly black)
    // faces, so a pixel whose center ray misses the box can still show
    // cube — those are excluded from the acne check like the cls < 0
    // pixels themselves (subpixel; R = 3 px is ample margin).
    let cube_dil = mask_morph(cls, W, H, R, true, -1);

    // 1. No dark pixel outside the dilated expected region: no acne on
    //    the plane, no shadow cast where the cube cannot block the sun
    //    (a -Z/light-direction mixup would light up here).
    var n_acne: i64 = 0;
    py = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let pidx = py * W + px;
            if dark[pidx] == 1 && cls[pidx] >= 0 && di[pidx] == 0
                && cube_dil[pidx] == 0 {
                n_acne += 1;
            }
            px += 1;
        }
        py += 1;
    }
    check("no dark pixel outside the expected region (acne/mixup)", n_acne == 0);

    // 2. Every eroded expected-shadow pixel is dark: the shadow is
    //    there — not missing, not over-shifted by the bias (peter-
    //    panning would open a gap at the caster and land here).
    var n_missed: i64 = 0;
    py = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let pidx = py * W + px;
            if er[pidx] == 1 && dark[pidx] == 0 { n_missed += 1; }
            px += 1;
        }
        py += 1;
    }
    check("eroded shadow region fully dark (no peter-panning)",
          n_missed == 0);

    // 3. Contact: probes 0.15 m out from the cube's base edges (the
    //    shadow side, -x and -y) are dark — the shadow is attached to
    //    its caster, not shifted off it.
    let probe1 = vec3<f64> { -0.05, 0.6, 0.0 }; // 0.15 m past x = 0.1
    let probe2 = vec3<f64> { 0.6, -0.05, 0.0 }; // 0.15 m past y = 0.1
    let pp1x, pp1y = project(vp32, probe1, W, H);
    let pp2x, pp2y = project(vp32, probe2, W, H);
    let p1 = pp1y * W + pp1x;
    let p2 = pp2y * W + pp2x;
    check("contact probe 1 in shadow region", cls[p1] == 1);
    check("contact probe 1 dark", dark[p1] == 1);
    check("contact probe 2 in shadow region", cls[p2] == 1);
    check("contact probe 2 dark", dark[p2] == 1);

    // 4. The shadow falls AWAY from the sun: the dark plane pixels'
    //    centroid sits on the -(0.4, 0.3) side of the cube's center.
    var cx: f64 = 0.0;
    var cy: f64 = 0.0;
    var n:  i64 = 0;
    py = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let pidx = py * W + px;
            if dark[pidx] == 1 && cls[pidx] >= 0 {
                cx += wxs[pidx];
                cy += wys[pidx];
                n += 1;
            }
            px += 1;
        }
        py += 1;
    }
    check("centroid has pixels", n > 0);
    cx = cx / (n as f64);
    cy = cy / (n as f64);
    check("shadow centroid opposite the sun",
          cx < 0.6 && cy < 0.6);

    print("OK directional shadows v1");
}
