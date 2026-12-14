// M2-T2 unit: point & spot lighting in PBR (R-REN-5, PLAN M2-T2).
//
// Six golden frames over one white 2x2 quad (z=0, normal +Z, identity
// world) — camera (0,0,3) -> origin, 50-degree FOV, 128x128. Each
// frame's GPU pixels compare against a CPU twin (ray-plane hit + the
// same GGX / attenuation model as mesh_pbr.slang's PBR_LIGHTS loop),
// pinning each light type against its reference:
//   1. directional — tilted -0.7 rad about X, so the record's
//      toward-light dir is (0, sin, cos) with NoL ~ 0.76: a wrong axis
//      (e.g. -Z) blacks the quad and fails the golden;
//   2. point — white at (0,0,1.5), intensity 2, range 5 (the native
//      test_pbr_lights frame-2 setup, on the quad);
//   3. spot — at (0,0,2.5) pointing -Z (identity rotation), 12/30
//      degree cone: the quad spans the smoothstep edge — center fully
//      lit, corners near zero — pinning the cone curve per pixel;
//   4/5. the energy law — the same point light (range 20 so the window
//      is ~1) at d=1.5 and d=3.0: the center pixel's decoded linear
//      luminance ratio must be 1/4 (inverse-square) within 5%;
//   6. the M2-T2 combination — pbr_lights_ibl: the point light plus a
//      uniform (128,128,128) env cube. For a uniform cube every
//      prefiltered mip and the coarsest irradiance mip sample the same
//      constant, so the split-sum twin is analytic (Lagarde/Filament
//      env-BRDF fit x C + C x albedo x (1 - metallic)).
//
// SKIPs (exit 0) without a Vulkan device. Golden compares use 120's
// tolerances (max 6 / mean 1.5 per channel, comparable pixels only).

import engine from "../../..";
import engine.render;
import engine.assets;
import engine.scene;
import engine.render_bindings; // the reflected light-list block layout
import mat;
import vec; // dot/cross/normalize/length/xyz
import math; // sqrt/pow/sin/cos (std has no transcendentals)
import quat; // angle_axis (bare), as scene.goose imports it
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

// sRGB transfer (the encode half; the readback bytes of an sRGB
// attachment are sRGB-encoded).
fn enc_srgb(c: f64) -> f64 {
    let v = clamp01(c);
    if v <= 0.0031308 { return 12.92 * v; }
    return 1.055 * pow(v, 1.0 / 2.4) - 0.055;
}

// The decode half (the energy law reads linear luminance back out).
fn dec_srgb(c: f64) -> f64 {
    let v = clamp01(c);
    if v <= 0.04045 { return v / 12.92; }
    return pow((v + 0.055) / 1.055, 2.4);
}

// One linear RGBA -> the swapchain's byte order + encoding (120's).
fn encode_px(fmt: i32, r: f64, g: f64, b: f64, a: f64) -> u8[4] {
    var er: f64;
    var eg: f64;
    var eb: f64;
    if fmt == FMT_R8G8B8A8_SRGB || fmt == FMT_B8G8R8A8_SRGB {
        er = enc_srgb(r);
        eg = enc_srgb(g);
        eb = enc_srgb(b);
    } else {
        er = clamp01(r);
        eg = clamp01(g);
        eb = clamp01(b);
    }
    // Alpha is never sRGB-encoded.
    var br: u8;
    var bg: u8;
    var bb: u8;
    if fmt == FMT_B8G8R8A8_UNORM || fmt == FMT_B8G8R8A8_SRGB {
        br = (eb * 255.0 + 0.5) as u8;
        bg = (eg * 255.0 + 0.5) as u8;
        bb = (er * 255.0 + 0.5) as u8;
    } else {
        br = (er * 255.0 + 0.5) as u8;
        bg = (eg * 255.0 + 0.5) as u8;
        bb = (eb * 255.0 + 0.5) as u8;
    }
    let ba = (clamp01(a) * 255.0 + 0.5) as u8;
    return [br, bg, bb, ba];
}

// One readback pixel's mean linear luminance. readback_read normalizes
// byte order / bit depth only (eng_render_decode_pixel) — the encoding
// decode is format-dependent, so the energy law decodes here.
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

const FOV: f64 = 0.8726646259971648;
// The pbr_lights / pbr_lights_ibl permutations compile with
// PBR_LIGHT_BUDGET = 8.
const BUDGET: i64 = 8;
// Golden tolerances (120's): per-channel max / mean.
const TOL_MAX:  i64 = 6;
const TOL_MEAN: f64 = 1.5;

const FMT_R8G8B8A8_UNORM: i32 = 37;
const FMT_R8G8B8A8_SRGB:  i32 = 43;
const FMT_B8G8R8A8_UNORM: i32 = 44;
const FMT_B8G8R8A8_SRGB:  i32 = 50;

// Cook-Torrance GGX, the CPU twin of shaders/passes/mesh_pbr.slang's
// fragMain (120's, unchanged — the light loop supplies lcol pre-scaled
// by the per-light attenuation).
fn shade_ggx(nrm: vec3<f64>, vdir: vec3<f64>, ldir: vec3<f64>,
             lcol: vec3<f64>, alb: vec3<f64>, metallic: f64,
             rough: f64) -> vec3<f64> {
    let v = normalize(vdir);
    let l = normalize(ldir);
    let h = normalize(v + l);
    let nol = clamp01(dot(nrm, l));
    let nov = clamp(abs(dot(nrm, v)), 1e-4, 1.0);
    let noh = clamp01(dot(nrm, h));
    let voh = clamp01(dot(v, h));
    let white = vec3<f64> { 1.0, 1.0, 1.0 };
    let a = rough * rough;
    let a2 = a * a;
    let f0 = vec3<f64> { 0.04, 0.04, 0.04 }
    + (alb - vec3<f64> { 0.04, 0.04, 0.04 }) * metallic;
    let f = f0 + (white - f0) * pow(1.0 - voh, 5.0);
    let kd = (white - f) * (1.0 - metallic);
    let dd = noh * noh * (a2 - 1.0) + 1.0;
    let d = a2 / max(PI * dd * dd, 1e-7);
    let gv = nol * sqrt(nov * nov * (1.0 - a2) + a2);
    let gl = nov * sqrt(nol * nol * (1.0 - a2) + a2);
    let vis = 0.5 / max(gv + gl, 1e-7);
    let ks = f * d * vis; // Fresnel on the specular lobe (issue #1 P2)
    return (kd * (alb / PI) + ks) * lcol * nol;
}

// The light-list loop, the CPU twin of mesh_pbr.slang's PBR_LIGHTS
// section (120's, unchanged): directional lights contribute no
// attenuation; point/spot inverse-square x the smooth range window
// (q^2), spots x the smoothstep cone.
fn shade_lit(blk: const f32[:], P: vec3<f64>, cam_pos: vec3<f64>,
             nrm: vec3<f64>, alb: vec3<f64>, metallic: f64,
             rough: f64) -> vec3<f64> {
    var color = vec3<f64> { 0.0, 0.0, 0.0 };
    let V = normalize(cam_pos - P);
    var nlights = blk[0] as i64;
    if nlights > BUDGET { nlights = BUDGET; }
    var li: i64 = 0;
    while li < nlights {
        let b = rec_base(li);
        let kind = blk[b + REC_KIND] as f64;
        let lcol = vec3<f64> {
            blk[b + REC_COLOR] as f64 * (blk[b + REC_INTEN] as f64),
            blk[b + REC_COLOR + 1] as f64 * (blk[b + REC_INTEN] as f64),
            blk[b + REC_COLOR + 2] as f64 * (blk[b + REC_INTEN] as f64),
        };
        var L: vec3<f64>;
        var atten = 1.0;
        if kind < 0.5 {
            // Directional: pos_dir is the (normalized) direction toward
            // the light; no attenuation.
            L = normalize(vec3<f64> { blk[b + REC_POS] as f64,
                                      blk[b + REC_POS + 1] as f64,
                                      blk[b + REC_POS + 2] as f64 });
        } else {
            // Point/spot: inverse-square falloff with the smooth range
            // window (q^2 -> 0 at the range edge) — mesh_pbr.slang.
            let lp = vec3<f64> { blk[b + REC_POS] as f64,
                                 blk[b + REC_POS + 1] as f64,
                                 blk[b + REC_POS + 2] as f64 };
            let rng = blk[b + REC_RANGE] as f64;
            let dv = lp - P;
            let dist = length(dv);
            L = dv / max(dist, 1e-6);
            atten = 1.0 / max(dist * dist, 1e-4);
            let q = clamp(1.0 - pow(dist / max(rng, 1e-4), 4.0), 0.0, 1.0);
            atten *= q * q;
            if kind > 1.5 {
                // Spot cone: smoothstep between the cosines (the
                // hard-edge fallback when inner <= outer).
                let sd = normalize(vec3<f64> { blk[b + REC_SPOT] as f64,
                                               blk[b + REC_SPOT + 1] as f64,
                                               blk[b + REC_SPOT + 2] as f64 });
                let cd = dot(-L, sd);
                let co = blk[b + REC_COS_O] as f64;
                let ci = blk[b + REC_COS_I] as f64;
                let spot = if ci > co { smoothstep(co, ci, cd) }
                           else { if cd >= co { 1.0 } else { 0.0 } };
                atten *= spot;
            }
        }
        color += shade_ggx(nrm, V, L, lcol * atten, alb, metallic, rough);
        li += 1;
    }
    return color;
}

// Column-major mat4 (mat.goose: m[i] = column i) -> 16 floats in the
// order std140/Slang expect (120's).
fn mat4_f32(m: vec4<f64>[4]) -> f32[16] {
    return [m[0].x as f32, m[0].y as f32, m[0].z as f32, m[0].w as f32,
            m[1].x as f32, m[1].y as f32, m[1].z as f32, m[1].w as f32,
            m[2].x as f32, m[2].y as f32, m[2].z as f32, m[2].w as f32,
            m[3].x as f32, m[3].y as f32, m[3].z as f32, m[3].w as f32];
}

// The inverse of mat4_f32 (120's): the 16 column-major floats back into
// a column-major mat4 (widened to f64), recovering exactly the
// f32-rounded view/proj the GPU received.
fn f32x16_to_mat4(a: const f32[:]) -> vec4<f64>[4] {
    return [vec4<f64> { a[0], a[1], a[2], a[3] },
            vec4<f64> { a[4], a[5], a[6], a[7] },
            vec4<f64> { a[8], a[9], a[10], a[11] },
            vec4<f64> { a[12], a[13], a[14], a[15] }];
}

// --- the reflected light-list block layout (120's) ---------------------------
const REC_OFF:    i64 = render_bindings::MESH_PBR_PBR_LIGHTS_LIGHT_LIST_LIGHTS_OFFSET / 4;
const REC_STRIDE: i64 =
    render_bindings::MESH_PBR_PBR_LIGHTS_LIGHT_LIST_LIGHTS_STRIDE / 4;
const REC_POS:   i64 = 0;  // pos_dir.xyz (w unused)
const REC_COLOR: i64 = 4;  // color.rgb (linear)
const REC_INTEN: i64 = 7;  // color.w = intensity
const REC_RANGE: i64 = 8;  // params.x
const REC_KIND:  i64 = 9;  // params.y: 0 directional, 1 point, 2 spot
const REC_COS_O: i64 = 10; // params.z: cos(outer half-angle)
const REC_COS_I: i64 = 11; // params.w: cos(inner half-angle)
const REC_SPOT:  i64 = 12; // spot_dir.xyz (w unused)

fn rec_base(i: i64) -> i64 { return REC_OFF + i * REC_STRIDE; }

// --- the quad (100_ibl's) -----------------------------------------------------

// The 2x2 white quad at z=0: positions, +Z normals, tangent +x, zero
// UVs (all texture slots bind handle 0 — the fallbacks are identities
// under glTF multiplication).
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

// Ray-vs-quad (the plane z = zp inside [cx +- hx] x [cy +- hy]): the
// forward hit's t and whether anything was hit (100_ibl's).
fn quad_hit(o: vec3<f64>, d: vec3<f64>, zp: f64, cx: f64, cy: f64,
            hx: f64, hy: f64) -> f64, bool {
    if d.z >= -1e-9 { return 0.0, false; } // away from / parallel to the plane
    let t = (zp - o.z) / d.z;
    if t <= 1e-6 { return 0.0, false; }
    let px = o.x + t * d.x;
    let py = o.y + t * d.y;
    if px < cx - hx || px > cx + hx { return 0.0, false; }
    if py < cy - hy || py > cy + hy { return 0.0, false; }
    return t, true;
}

// A pixel is comparable when all its in-bounds 8 neighbors carry the
// same hit value (100_ibl's): the coverage band around quad edges drops
// out.
fn comparable(hm: const u8[:], py: i64, px: i64, w: i64, h: i64) -> bool {
    let hv = hm[py * w + px];
    var dy: i64 = -1;
    while dy <= 1 {
        var dx: i64 = -1;
        while dx <= 1 {
            if dx != 0 || dy != 0 {
                let ny = py + dy;
                let nx = px + dx;
                if ny >= 0 && ny < h && nx >= 0 && nx < w
                        && hm[ny * w + nx] != hv {
                    return false;
                }
            }
            dx += 1;
        }
        dy += 1;
    }
    return true;
}

// The analytic split-sum twin for a UNIFORM cube (M2-T2): every
// prefiltered mip and the coarsest irradiance mip are the constant C,
// so pre = irr = C and mesh_pbr.slang's PBR_IBL terms collapse to
// C * (f0 * ab.x + ab.y) + C * albedo * (1 - metallic), ab from the
// Lagarde/Filament env-BRDF fit. Scalars: the test material is white
// albedo, so f0 is the uniform 0.04 and every channel agrees.
fn ibl_add(nov: f64, rough: f64, f0: f64, alb: f64, metallic: f64,
           cube: f64) -> f64 {
    let rcx = rough * -1.0 + 1.0;
    let rcy = rough * -0.0275 + 0.0425;
    let rcz = rough * -0.572 + 1.0;
    let rcw = rough * 0.022 - 0.04;
    let a004 = min(rcx * rcx, pow(2.0, -9.28 * nov)) * rcx + rcy;
    let abx = -1.04 * a004 + rcz;
    let aby = 1.04 * a004 + rcw;
    return cube * (f0 * abx + aby) + cube * alb * (1.0 - metallic);
}

// --- the CPU reference render --------------------------------------------------

// One reference frame: pixel-center rays through the f32-rounded
// view*proj the GPU got (120's NDC convention), ray-quad hit, shade_lit
// over the built light block (+ the analytic IBL term when ibl != 0),
// encoded per the swapchain format. Returns the expected bytes + the
// hit mask.
fn twin_frame(lights: const f32[:], inv_vp: vec4<f64>[4], cam: vec3<f64>,
              fmt: i32, W: i64, H: i64, ibl: i32, cube_lin: f64,
              metallic: f64, rough: f64) -> u8[>..], u8[>..] {
    var exp: u8[>..] = [];
    exp.resize(W * H * 4, 0);
    var hm: u8[>..] = [];
    hm.resize(W * H, 0);
    let nrm = vec3<f64> { 0.0, 0.0, 1.0 };
    let alb = vec3<f64> { 1.0, 1.0, 1.0 };
    let black = encode_px(fmt, 0.0, 0.0, 0.0, 1.0);
    var py: i64 = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let pidx = py * W + px;
            let o = pidx * 4;
            let x_ndc = 2.0 * (px + 0.5) / W - 1.0;
            let y_ndc = 2.0 * (py + 0.5) / H - 1.0;
            let near_pt = transform_point(inv_vp,
                          vec3<f64> { x_ndc, y_ndc, 0.0 });
            let far_pt = transform_point(inv_vp,
                         vec3<f64> { x_ndc, y_ndc, 1.0 });
            let dir = normalize(far_pt - near_pt);
            let t, hit = quad_hit(near_pt, dir, 0.0, 0.0, 0.0, 1.0, 1.0);
            if hit {
                hm[pidx] = 1;
                let P = near_pt + dir * t;
                var c = shade_lit(lights, P, cam, nrm, alb, metallic, rough);
                if ibl != 0 {
                    let nov = clamp(abs(dot(nrm, normalize(cam - P))),
                                    1e-4, 1.0);
                    let ib = ibl_add(nov, rough, 0.04, 1.0, metallic,
                                     cube_lin);
                    c = c + vec3<f64> { ib, ib, ib };
                }
                let pxb = encode_px(fmt, c.x, c.y, c.z, 1.0);
                exp[o] = pxb[0];
                exp[o + 1] = pxb[1];
                exp[o + 2] = pxb[2];
                exp[o + 3] = pxb[3];
            } else {
                exp[o] = black[0];
                exp[o + 1] = black[1];
                exp[o + 2] = black[2];
                exp[o + 3] = black[3];
            }
            px += 1;
        }
        py += 1;
    }
    return exp, hm;
}

// --- the GPU frame runner ------------------------------------------------------

// One golden frame: begin -> black-clear pass -> draw -> record ->
// present -> wait -> read back. The staging buffer is re-recorded per
// frame (test_pbr_lights' pattern), so each frame reads before the next
// begins. Returns the GPU bytes.
fn golden_draw(sc: render::Swapchain&, rp: render::RenderPass&,
               p:     render::Pipeline&, mesh: u64, mat: const f32[:],
               frame: const f32[:], w: const f32[:], lights: const f32[:],
               tex:   const u64[:], samp: const u64[:], fbh: const u64[:],
               rb: render::Readback&, seed: i64) -> u8[>..] {
    let info = render::info(sc);
    let W = info.width as i64;
    let H = info.height as i64;
    let fidx = render::begin_frame(sc, seed);
    check("begin_frame", fidx >= 0);
    var fb = render::Framebuffer { handle: fbh[fidx as i32], error: [] };
    // Black clear (120's): encodes identically under every format
    // interpretation. Depth clears to 1.0 (the pass's loadOp).
    render::begin_pass(sc, rp, fb, 0, 0, info.width as u32,
                       info.height as u32, 0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(p);
    check("draw", render::draw_mesh(sc, p, mesh, mat, frame, tex, samp,
                                    w, lights) == 0);
    render::end_pass(sc);
    render::readback_record(rb, sc, fidx as i32);
    check("end_frame", render::end_frame(sc, fidx) == 0);
    check("wait_idle", render::wait_idle(sc, 1000000000) == 0);
    var gpu: u8[>..] = [];
    gpu.resize(W * H * 4, 0);
    let got = render::readback_read(rb, gpu);
    check("readback size", got == W * H * 4);
    return gpu;
}

// Golden compare (120's shape): comparable pixels only, per-channel
// tolerance, plus the frame's lit sanity floor. `name` labels the
// checks so a failure names the light type.
fn compare_golden(gpu: const u8[:], exp: const u8[:], hm: const u8[:],
                  W: i64, H: i64, name: const u8[:], sanity_min: i64) {
    var maxd:        i64 = 0;
    var sumd:        f64 = 0.0;
    var ninterior:   i64 = 0;
    var sanity_best: i64 = -1;
    var py:          i64 = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let pidx = py * W + px;
            if comparable(hm, py, px, W, H) {
                let o = pidx * 4;
                var c: i64 = 0;
                while c < 3 {
                    let g = gpu[o + c] as i64;
                    let e = exp[o + c] as i64;
                    let diff = if g > e { g - e } else { e - g };
                    if diff > maxd { maxd = diff; }
                    sumd = sumd + diff;
                    c += 1;
                }
                ninterior += 1;
                let m = max(gpu[o] as i64,
                            max(gpu[o + 1] as i64, gpu[o + 2] as i64));
                if m > sanity_best { sanity_best = m; }
            }
            px += 1;
        }
        py += 1;
    }
    var nm: u8[>..] = [];
    format(nm, name, ": golden max channel diff <= 6");
    check(nm, ninterior > 1000 && maxd <= TOL_MAX);
    var nm2: u8[>..] = [];
    format(nm2, name, ": golden mean channel diff <= 1.5");
    var mean = 0.0;
    if ninterior > 0 { mean = sumd / (ninterior * 3.0); }
    check(nm2, mean <= TOL_MEAN);
    var nm3: u8[>..] = [];
    format(nm3, name, ": frame lit (sanity)");
    check(nm3, sanity_best >= sanity_min);
}

// A light entity: Transform at `pos` with rotation `rot`, Light `lt`
// (120's add_light, generalized — the directional golden tilts).
fn add_light_rot(pos: vec3<f64>, rot: quat<f64>, lt: scene::Light) -> u32 {
    let e = scene::entity_new();
    var t = scene::Transform { .. };
    t.pos = pos;
    t.rot = rot;
    scene::transform_set(e, t);
    scene::light_set(e, lt);
    return e;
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

    // --- the quad + pipelines + readback ----------------------------------
    var qverts = quad_mesh_verts();
    var qidx: u32[6] = [0, 1, 2, 0, 2, 3];
    let mesh = assets::mesh_upload(d.handle, qverts, 4, qidx, 6);
    check("quad mesh upload", mesh.handle != 0);
    check("quad mesh waited", assets::mesh_wait(mesh));

    // D32_SFLOAT depth attachment (120's): the pass draws both sides.
    var rp = render::render_pass_create(d, fmt, 126);
    check("render pass", rp.handle != 0);
    var pipe = render::mesh_pipeline_lights(d, rp);
    check("mesh lights pipeline", pipe.handle != 0);
    var pipe_ibl = render::mesh_pipeline_lights_ibl(d, rp);
    check("mesh lights+ibl pipeline", pipe_ibl.handle != 0);
    var rb = render::readback_create(d, sc, info.width, info.height);
    check("readback", rb.handle != 0);

    // Framebuffers for the images begin_frame hands back.
    var fbh: u64[>..] = [];
    var i:   i32      = 0;
    while i < info.image_count {
        var fb = render::framebuffer_create(d, rp, sc, i);
        if fb.handle != 0 { fbh.push(fb.handle); }
        i = i + 1;
    }
    check("framebuffers", fbh.len == info.image_count);

    // --- the uniform env cube for the IBL frame ----------------------------
    // (128,128,128,255) in every texel of the full 4-level chain: every
    // prefiltered mip and the coarsest irradiance mip sample the same
    // constant, which makes the split-sum twin analytic.
    var chain: u8[>..] = [];
    chain.resize(2040, 0); // 6 faces x (64+16+4+1) texels x 4 bytes
    var ci: i64 = 0;
    while ci < chain.len {
        chain[ci] = if ci % 4 == 3 { 255 } else { 128 };
        ci += 1;
    }
    let cube = assets::cube_upload(d.handle, chain, 8, 4, false);
    check("gray cube upload", cube.handle != 0);
    check("gray cube waited", assets::texture_wait(cube));
    // The cube sampler: clamp both axes, no LOD clamp (100_ibl's).
    let samp_cube = assets::sampler_create(d.handle, assets::FILTER_LINEAR,
                    assets::FILTER_LINEAR, assets::WRAP_CLAMP_TO_EDGE,
                    assets::WRAP_CLAMP_TO_EDGE, 1);
    check("cube sampler", samp_cube != 0);

    // --- material + frame + camera (120's) ----------------------------------
    // Material: white albedo, metallic 0, roughness 1.
    var mat_white: f32[16] = [1.0, 1.0, 1.0, 1.0,
                              0.0, 1.0,
                              0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
                              1.0, 1.0, 0.0, 0.0];
    let eye = vec3<f64> { 0.0, 0.0, 3.0 };
    let view = look_at(eye, vec3<f64> { 0.0, 0.0, 0.0 },
                       vec3<f64> { 0.0, 1.0, 0.0 });
    let proj = perspective(FOV, (W as f64) / H, 0.1, 100.0);
    // Frame (the reflected 192-byte std140 layout): view@0..15,
    // proj@16..31, cam_pos@40. light_dir/light_color stay zero — the
    // PBR_LIGHTS variants never read them.
    var frame: f32[48] = [0.0; 48];
    let vf = mat4_f32(view);
    let pf = mat4_f32(proj);
    var k: i64 = 0;
    while k < 16 { frame[k] = vf[k]; frame[k + 16] = pf[k]; k += 1; }
    frame[40] = 0.0; frame[41] = 0.0; frame[42] = 3.0; // cam_pos
    let vp = mul(proj, view);
    // Unproject rays through the f32-rounded view*proj the GPU got.
    let inv_vp = inverse(mul(f32x16_to_mat4(pf), f32x16_to_mat4(vf)));
    // The quad's world matrix: identity (100_ibl's).
    let w_ident: f32[16] = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1];

    // Texture/sampler lists: handle 0 = the pipeline's fallbacks; the
    // IBL frame grows the cube pair after the five 2D slots (100_ibl's).
    var tex5:  u64[>..] = [0, 0, 0, 0, 0];
    var samp5: u64[>..] = [0, 0, 0, 0, 0];
    var tex6:  u64[>..] = [0, 0, 0, 0, 0, cube.handle];
    var samp6: u64[>..] = [0, 0, 0, 0, 0, samp_cube];
    let ident = quat<f64> { 0.0, 0.0, 0.0, 1.0 };

    // --- 1. directional golden ----------------------------------------------
    // Tilted -0.7 rad about X: the toward-light dir is (0, sin, cos),
    // NoL ~ 0.76 — a -Z mixup would black the quad.
    scene::clear();
    var l_dir = scene::Light { .. };
    l_dir.kind = scene::LIGHT_DIRECTIONAL;
    l_dir.color = vec3<f64> { 1.0, 1.0, 1.0 };
    l_dir.intensity = 3.0;
    add_light_rot(vec3<f64> { 0.0, 0.0, 0.0 },
                  angle_axis(-0.7, vec3<f64> { 1.0, 0.0, 0.0 }), l_dir);
    let lights_d = scene::light_list_build(vp, BUDGET);
    check("dir block: one light", lights_d[0] == 1.0);
    let gpu_d = golden_draw(sc, rp, pipe, mesh.handle, mat_white, frame,
                            w_ident, lights_d, tex5, samp5, fbh, rb,
                            1000000000);
    let exp_d, hm_d = twin_frame(lights_d, inv_vp, eye, fmt, W, H, 0, 0.0,
                                 0.0, 1.0);
    compare_golden(gpu_d, exp_d, hm_d, W, H, "directional", 120);

    // --- 2. point golden ------------------------------------------------------
    // The native test_pbr_lights frame-2 setup on the quad: white at
    // (0,0,1.5), intensity 2, range 5 — center ~0.27 linear.
    scene::clear();
    var l_pt = scene::Light { .. };
    l_pt.kind = scene::LIGHT_POINT;
    l_pt.color = vec3<f64> { 1.0, 1.0, 1.0 };
    l_pt.intensity = 2.0;
    l_pt.range = 5.0;
    add_light_rot(vec3<f64> { 0.0, 0.0, 1.5 }, ident, l_pt);
    let lights_p = scene::light_list_build(vp, BUDGET);
    check("point block: one light", lights_p[0] == 1.0);
    let gpu_p = golden_draw(sc, rp, pipe, mesh.handle, mat_white, frame,
                            w_ident, lights_p, tex5, samp5, fbh, rb,
                            1000000001);
    let exp_p, hm_p = twin_frame(lights_p, inv_vp, eye, fmt, W, H, 0, 0.0,
                                 0.0, 1.0);
    compare_golden(gpu_p, exp_p, hm_p, W, H, "point", 40);

    // --- 3. spot golden -------------------------------------------------------
    // At (0,0,2.5) with identity rotation: spot_dir = -Z, straight at
    // the quad. 12/30-degree cone — the quad spans the smoothstep
    // edge (center fully lit, corners near zero).
    scene::clear();
    var l_sp = scene::Light { .. };
    l_sp.kind = scene::LIGHT_SPOT;
    l_sp.color = vec3<f64> { 1.0, 1.0, 1.0 };
    l_sp.intensity = 6.0;
    l_sp.range = 10.0;
    l_sp.inner_deg = 12.0;
    l_sp.outer_deg = 30.0;
    add_light_rot(vec3<f64> { 0.0, 0.0, 2.5 }, ident, l_sp);
    let lights_s = scene::light_list_build(vp, BUDGET);
    check("spot block: one light", lights_s[0] == 1.0);
    let gpu_s = golden_draw(sc, rp, pipe, mesh.handle, mat_white, frame,
                            w_ident, lights_s, tex5, samp5, fbh, rb,
                            1000000002);
    let exp_s, hm_s = twin_frame(lights_s, inv_vp, eye, fmt, W, H, 0, 0.0,
                                 0.0, 1.0);
    compare_golden(gpu_s, exp_s, hm_s, W, H, "spot", 50);

    // --- 4/5. the energy law: 2x distance = 1/4 intensity --------------------
    // Range 20 keeps the window ~1 at both distances, so the ratio is
    // the inverse-square law (4.0) within the window's ~0.1%.
    var l_en = scene::Light { .. };
    l_en.kind = scene::LIGHT_POINT;
    l_en.color = vec3<f64> { 1.0, 1.0, 1.0 };
    l_en.intensity = 6.0;
    l_en.range = 20.0;
    scene::clear();
    add_light_rot(vec3<f64> { 0.0, 0.0, 1.5 }, ident, l_en);
    let lights_a = scene::light_list_build(vp, BUDGET);
    check("energy A block: one light", lights_a[0] == 1.0);
    let gpu_a = golden_draw(sc, rp, pipe, mesh.handle, mat_white, frame,
                            w_ident, lights_a, tex5, samp5, fbh, rb,
                            1000000003);
    let exp_a, hm_a = twin_frame(lights_a, inv_vp, eye, fmt, W, H, 0, 0.0,
                                 0.0, 1.0);
    compare_golden(gpu_a, exp_a, hm_a, W, H, "energy near", 150);

    scene::clear();
    add_light_rot(vec3<f64> { 0.0, 0.0, 3.0 }, ident, l_en);
    let lights_b = scene::light_list_build(vp, BUDGET);
    check("energy B block: one light", lights_b[0] == 1.0);
    let gpu_b = golden_draw(sc, rp, pipe, mesh.handle, mat_white, frame,
                            w_ident, lights_b, tex5, samp5, fbh, rb,
                            1000000004);
    let exp_b, hm_b = twin_frame(lights_b, inv_vp, eye, fmt, W, H, 0, 0.0,
                                 0.0, 1.0);
    compare_golden(gpu_b, exp_b, hm_b, W, H, "energy far", 30);

    // The law itself: the center pixel's decoded linear luminance at
    // twice the distance is a quarter of the near one (within 5% —
    // 8-bit quantization plus the window's residual).
    let cen = (H / 2 * W + W / 2) * 4;
    let la = px_lum(fmt, gpu_a, cen);
    let lb = px_lum(fmt, gpu_b, cen);
    check("energy: near frame lit", la >= 0.5);
    let ratio = la / max(lb, 1e-6);
    check("energy: 2x distance = 1/4 intensity (ratio ~ 4)",
          ratio >= 3.8 && ratio <= 4.2);

    // --- 6. the M2-T2 combination: light list + IBL --------------------------
    // The point light over the uniform gray cube: direct term + the
    // analytic split-sum terms. If the GPU dropped either half the
    // golden would differ by ~0.27 or ~0.51 linear — far past tolerance.
    scene::clear();
    add_light_rot(vec3<f64> { 0.0, 0.0, 1.5 }, ident, l_pt);
    let lights_i = scene::light_list_build(vp, BUDGET);
    check("combo block: one light", lights_i[0] == 1.0);
    let gpu_i = golden_draw(sc, rp, pipe_ibl, mesh.handle, mat_white,
                            frame, w_ident, lights_i, tex6, samp6, fbh, rb,
                            1000000005);
    let exp_i, hm_i = twin_frame(lights_i, inv_vp, eye, fmt, W, H, 1,
                                 128.0 / 255.0, 0.0, 1.0);
    compare_golden(gpu_i, exp_i, hm_i, W, H, "lights+ibl", 150);

    // --- teardown: render objects first, then the engine ---------------------
    render::readback_destroy(rb);
    var i2: i64 = 0;
    while i2 < fbh.len {
        var fb2 = render::Framebuffer { handle: fbh[i2], error: [] };
        render::framebuffer_destroy(fb2);
        i2 += 1;
    }
    assets::texture_destroy(cube);
    assets::sampler_destroy(samp_cube);
    render::pipeline_destroy(pipe);
    render::pipeline_destroy(pipe_ibl);
    render::render_pass_destroy(rp);
    assets::mesh_destroy(mesh);
    render::swapchain_destroy(sc);
    render::surface_destroy(hs);
    render::shutdown(d);
    print("light types ok");
}
