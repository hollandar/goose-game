// 142_spot_shadows — M2-T4 (R-REN-6, ADR-12): spot-light shadows.
//
// The spot machinery 140/141 pin for the sun, exercised on a punctual
// light: scene::spot_shadow_pack fits the spot's cone frustum (perspective,
// ZO) into one tile of a 512^2 spot atlas (2x2 tiles of 256^2), the depth
// pass renders the casters into that tile through the per-tile viewport
// pinning, and the pbr_lights_shadows variant darkens the spot's direct
// term by the light record's slot index (spot_dir.w) -> the frame block's
// spot arrays -> shadow_visibility_spot (the cascade path's conventions:
// ZO, no y flip, slope-scaled bias, 3x3 PCF, tile-clamped taps).
//
// The golden is 141's analytic mask twin, adapted: every pixel's camera
// ray is classified on the CPU (cube hit -> skip; ground hit -> cone
// membership + ray-vs-box toward the light), with a THIRD class for the
// cone's smoothstep penumbra band (no expectation there — the GPU's spot
// factor varies smoothly across it). Because one spot is the only light,
// shadowed ground is EXACTLY zero (no ambient, no sun) while lit ground
// carries the inverse-square falloff — the dark threshold sits at 0.01
// linear, and the "lit is bright" probe restricts to dist <= 9 m (the lit
// ground under the cone) where every lit pixel stays well above the
// threshold. Checks:
//   * populations: shadow + lit ground pixels exist AND the penumbra
//     band is on screen (the cone edge is exercised, not vacuous);
//   * no dark pixel outside the dilated expected shadow region, minus the
//     cube's dilated silhouette (a wrong tile offset / vp lands here);
//   * every eroded shadow pixel is dark (a tile never rendered, or a
//     fragment sampled outside its tile, opens a bright gap here);
//   * every eroded lit pixel near the light (dist <= 9 m) is bright
//     (the spot lights nothing at all lands here);
//   * the shadow's centroid sits on the CAMERA side of the cube's front
//     face (the light is on the far -z side, so the shadow sweeps toward
//     the camera: a toward/away mixup — shadow cast behind the cube — or
//     a flipped vp lands here).
//
// Scene: 40x40 ground at y=0; unit cube centered (0, 0.5, -1.5) (base on
// the ground, z in [-2, -1] — 141's placement); spot at (0, 4, -3.5) on
// the CAMERA'S FAR (-z) SIDE, elevated, shining down-and-toward +z over
// the cube (world -Z onto normalize(0, -2, 2.4), ~40 deg below the
// horizontal), inner 18 / outer 30 deg, range 14, intensity 80, shadows
// on. The cube's shadow therefore sweeps TOWARD the camera (+z), onto
// ground the cube does not occlude (141's trick, adapted: the spot's aim
// is steeper than 141's shallow sun so the outer cone still points down
// at the ground — a shallower aim would open the cone past the horizon
// and make its footprint unbounded). Camera (0, 1.6, 4.5) -> (0, 0.5, 0),
// 65 deg FOV, near 0.1, far 17.6 (141's), rendered at 256^2 (the shadow
// is a short band at this grazing angle; the extra resolution keeps it
// wide enough for the R = 3 morphological margins). The cube's analytic
// shadow spans z ~ [-1.0, -0.17] on the ground; it sits ~10-18 deg off the
// cone axis — inside the 18 deg inner cone — which is what makes the
// binary twin valid there.
//
// Headless: SKIPs without a Vulkan device (run_tests' convention).

import engine from "../../..";
import engine.render;
import engine.assets;
import engine.scene;
import mat;
import vec; // dot/cross/normalize/length/abs
import math; // pow/sqrt
import quat; // rotation/compose (bare, as 140/141 import it)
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
const FAR:  f64 = 17.6;
// The spot atlas: 2x2 tiles of MAP_SIZE^2 each (ATLAS_SIZE^2 total);
// one spot casts, filling tile (0, 0).
const MAP_SIZE:    i64 = 512;
const ATLAS_SIZE:  i64 = 512;
const TILES:       i64 = 2;
const BUDGET:      i64 = 8;  // the light list's budget (PBR_LIGHT_BUDGET)
const SPOT_BUDGET: i64 = 4;  // the casting-light budget (one spot here)
// The cube: unit cube centered (0, 0.5, -1.5) — base on the ground,
// top at y=1, z in [-2, -1] (141's placement). (Functions, not consts —
// Goose consts want literals.)
fn cube_min() -> vec3<f64> { vec3<f64> { -0.5, 0.0, -2.0 } }
fn cube_max() -> vec3<f64> { vec3<f64> { 0.5, 1.0, -1.0 } }
// The spot: at (0, 4, -3.5) — on the CAMERA'S FAR (-z) SIDE, elevated,
// shining down-and-toward +z over the cube (the shine direction, the
// scene's spot_dir convention = the negated world +Z axis, is
// normalize(0, -2, 2.4), ~40 deg below horizontal). The cube's shadow
// therefore sweeps toward the CAMERA (+z), onto ground the cube does not
// occlude (141's trick, adapted: the spot's aim is steeper than 141's
// shallow sun so the outer cone still points down at the ground — a
// shallower aim would open the cone past the horizon and make its ground
// footprint unbounded). The twin and the rotation below share it.
fn spot_pos() -> vec3<f64> { vec3<f64> { 0.0, 4.0, -3.5 } }
fn spot_dir() -> vec3<f64> {
    normalize(vec3<f64> { 0.0, -2.0, 2.4 })
}
// The cone: inner 18 / outer 30 deg (half-angles). The axis sits ~40 deg
// below horizontal, so both cone edges point down at the ground (a
// bounded footprint); the inner-cone ground region is penumbra-free —
// the binary twin's valid zone (the shadow sits ~13 deg off the axis).
const INNER_DEG: f64 = 18.0;
const OUTER_DEG: f64 = 30.0;
const RANGE:     f64 = 14.0;
const INTENSITY: f64 = 80.0;
// Bias (world meters): the constant term + slope scale x tan(slope).
// The cone fit's depth range is 0.05..14, so params.w ~ 0.072; the bias
// shifts the shadow edge a fraction of a texel — the R = 3 morphological
// margins absorb it (141's values).
const CONST_BIAS:  f64 = 0.01;
const SLOPE_SCALE: f64 = 0.02;

// The 40x40 ground at y=0: +Y normals, tangent +x, zero UVs (141's
// quad — perimeter-ordered vertices, the fan [0,1,2, 0,2,3] tiles the
// whole surface; every texture slot binds handle 0, the fallbacks are
// identities under the glTF multiplication).
fn ground_verts() -> f32[>..] {
    var out: f32[>..] = [];
    out.resize(4 * assets::MESH_VERTEX_FLOATS, 0.0);
    let gx: f32[4] = [-20.0, -20.0, 20.0, 20.0];
    let gz: f32[4] = [20.0, -20.0, -20.0, 20.0];
    var v: i64 = 0;
    while v < 4 {
        let o = v * assets::MESH_VERTEX_FLOATS;
        out[o] = gx[v];
        out[o + 1] = 0.0;
        out[o + 2] = gz[v];
        out[o + 3] = 0.0; out[o + 4] = 1.0; out[o + 5] = 0.0;
        out[o + 6] = 1.0; out[o + 7] = 0.0; out[o + 8] = 0.0; out[o + 9] = 1.0;
        v += 1;
    }
    return out;
}

// The 1x1x1 cube centered at the origin: 24 verts, flat per-face
// normals (the shadow silhouette stays crisp), tangent +x, zero UVs
// (141's).
fn cube_verts() -> f32[>..] {
    var out: f32[>..] = [];
    out.resize(24 * assets::MESH_VERTEX_FLOATS, 0.0);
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
        -0.5, -0.5, 0.5, 0.5, -0.5, 0.5, 0.5, 0.5, 0.5, 0.5, -0.5, 0.5,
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
// ON the box from self-hitting at t=0 (141's).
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
// rasterized with (141's NDC convention: row 0 = ndc.y -1):
//   -1 = skip (the cube covers the pixel, the ray misses the ground
//        quad / lands beyond the planes, or the ground point is outside
//        the spot's cone/range — the GPU shows black or clear there, so
//        no ground expectation applies),
//   -2 = the cone's smoothstep penumbra band (the GPU's spot factor
//        varies continuously — no binary expectation),
//    0 = the ground is lit there (inside the inner cone, the cube does
//        not block the light),
//    1 = the ground is shadowed there (the ray toward the light hits
//        the cube).
// wz carries the ground hit's z (the centroid sanity check); wd the
// fragment-to-light distance (the "lit is bright" probe's range gate).
fn classify(inv_vp: vec4<f64>[4], view32: vec4<f64>[4],
            lpos:   vec3<f64>, ldir: vec3<f64>,
            cos_in: f64, cos_out: f64, range: f64,
            bmin:   vec3<f64>, bmax: vec3<f64>,
            W: i64, H: i64) -> i32[>..], f64[>..], f64[>..] {
    var cls: i32[>..] = [];
    cls.resize(W * H, 0);
    var wz: f64[>..] = [];
    wz.resize(W * H, 0.0);
    var wd: f64[>..] = [];
    wd.resize(W * H, 0.0);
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
            } else if dir.y < -1e-9 {
                let t = (0.0 - near_pt.y) / dir.y;
                if t > 1e-6 {
                    let P = near_pt + dir * t;
                    let ez = -mul(view32,
                              vec4<f64> { P.x, P.y, P.z, 1.0 }).z;
                    // In the quad, inside the depth range: the far-plane
                    // band skips (the GPU clips there — 141's).
                    if ez >= NEAR && ez <= FAR - 0.05
                       && abs(P.x) <= 20.0 && abs(P.z) <= 20.0 {
                        let to_l = lpos - P;
                        let dist = length(to_l);
                        if dist <= range {
                            // cd: the angle between the light's pointing
                            // direction and the light->fragment direction
                            // (the shader's cone term).
                            let cd = dot(-normalize(to_l), ldir);
                            if cd < cos_out {
                                c = -1; // outside the cone — the GPU is black
                            } else if cd < cos_in {
                                c = -2; // penumbra — no binary expectation
                            } else {
                                wz[pidx] = P.z;
                                wd[pidx] = dist;
                                c = if ray_box(P, normalize(to_l),
                                               bmin, bmax) { 1 } else { 0 };
                            }
                        }
                    }
                }
            }
            cls[pidx] = c;
            px += 1;
        }
        py += 1;
    }
    return cls, wz, wd;
}

// Separable square-kernel morphology over a class mask (s(q) = 1 only
// where cls == `want`; every other class counts as 0 for both
// directions, which is the conservative side). is_max = dilate (any),
// else erode (all). Out-of-image neighbors are neutral (141's).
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

    // --- the scene: ground (receiver) + cube (caster) + spot -------------------
    scene::clear();
    let ground_e = scene::entity_new();
    scene::transform_set(ground_e, scene::Transform { .. });
    var mr_ground = scene::MeshRenderer { .. };
    mr_ground.flags = 2; // bit1: receive (the ground is not a caster)
    scene::mesh_renderer_set(ground_e, mr_ground);

    let cube_e = scene::entity_new();
    var t_cube = scene::Transform { .. };
    t_cube.pos = vec3<f64> { 0.0, 0.5, -1.5 };
    scene::transform_set(cube_e, t_cube);
    var mr_cube = scene::MeshRenderer { .. };
    mr_cube.flags = 1; // bit0: cast — the shadow pass draws this entity
    scene::mesh_renderer_set(cube_e, mr_cube);

    // The spot: at (0, 4, -3.5), shining along normalize(0, -2, 2.4) —
    // the entity's world -Z (the forward convention), so the rotation
    // turns world +Z onto the NEGATED shine direction normalize(0, 2,
    // -2.4) (up-and-back, away from the camera).
    let spot_e = scene::entity_new();
    var t_spot = scene::Transform { .. };
    t_spot.pos = spot_pos();
    t_spot.rot = rotation(vec3<f64> { 0.0, 0.0, 1.0 },
                          normalize(vec3<f64> { 0.0, 2.0, -2.4 }));
    scene::transform_set(spot_e, t_spot);
    var lt = scene::Light { .. };
    lt.kind = scene::LIGHT_SPOT;
    lt.color = vec3<f64> { 1.0, 1.0, 1.0 };
    lt.intensity = INTENSITY;
    lt.range = RANGE;
    lt.inner_deg = INNER_DEG;
    lt.outer_deg = OUTER_DEG;
    lt.shadows = true;
    scene::light_set(spot_e, lt);

    // --- meshes + pipelines ----------------------------------------------------
    let gverts = ground_verts();
    let gidx: u32[6] = [0, 1, 2, 0, 2, 3];
    let ground_mesh = assets::mesh_upload(d.handle, gverts, 4, gidx, 6);
    check("ground mesh upload", ground_mesh.handle != 0);
    check("ground mesh waited", assets::mesh_wait(ground_mesh));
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

    // The spot depth pass: the same depth-only pass shape as 141's over
    // a SECOND D32 texture (the spot atlas) + a framebuffer over its
    // view (the texture outlives the framebuffer). The cascade atlas is
    // not bound here — no directional light; its slots stay on the
    // pipeline's fallbacks.
    var rp_d = render::render_pass_create_depth(d, 126);
    check("depth render pass", rp_d.handle != 0);
    let spot_map = render::texture_create_depth(d, ATLAS_SIZE as i32,
                                                ATLAS_SIZE as i32);
    check("spot atlas texture", spot_map != 0);
    var fb_d = render::framebuffer_create_depth(d, rp_d, spot_map,
                                                ATLAS_SIZE as i32,
                                                ATLAS_SIZE as i32);
    check("depth framebuffer", fb_d.handle != 0);
    var pipe_d = render::shadow_depth_pipeline(d, rp_d);
    check("shadow depth pipeline", pipe_d.handle != 0);

    // The shadow-map sampler: nearest + clamp (the PCF taps are exact
    // texel reads; the clamp keeps edge taps inside the map). One
    // handle serves both sampler slots (16 and 18 — identical state).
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

    // --- camera, spot fit, blocks -------------------------------------------
    let eye = vec3<f64> { 0.0, 1.6, 4.5 };
    let view = look_at(eye, vec3<f64> { 0.0, 0.5, 0.0 },
                       vec3<f64> { 0.0, 1.0, 0.0 });
    let proj = perspective(FOV, (W as f64) / H, NEAR, FAR);
    let vp = mul(proj, view);
    // The twin unprojects through the f32-rounded view*proj the GPU got
    // (130's), so its rays land on exactly the GPU's pixel centers.
    let vf = mat4_f32(view);
    let pf = mat4_f32(proj);
    let vp32 = mul(f32x16_to_mat4(pf), f32x16_to_mat4(vf));
    let inv_vp = inverse(vp32);

    // The light block: the spot carries the shadow flag in pos_dir.w
    // and its slot index (0) in spot_dir.w.
    let lights = scene::light_list_build(vp, BUDGET);
    check("light block built", lights[0] == 1.0);
    check("spot slot packed", lights[32 + 15] == 0.0); // spot_dir.w = slot 0

    // The spot fit: ONE result feeds both the depth pass (the slot's vp
    // + params as its ShadowFrame) and the frame block (the 96-float
    // spot region) — the two can never disagree (ADR-12).
    let slots, dropped = scene::spot_shadow_pack(vp, BUDGET, SPOT_BUDGET,
                                                 MAP_SIZE, TILES,
                                                 CONST_BIAS, SLOPE_SCALE);
    check("spot pack: nothing dropped", dropped == 0);
    check("spot pack: slot 0 active", slots[80 + 2] > 0.0); // tile edge > 0
    check("spot pack: tile at the atlas origin",
          slots[80] == 0.0 && slots[81] == 0.0);
    let tile_frac = slots[82] as f64;
    check("spot pack: tile edge = map/tiles",
          abs(tile_frac - (MAP_SIZE / TILES) as f64 / MAP_SIZE) < 1e-6);

    // The SHADOWS variant's frame block (M2-T4's layout): the standard
    // 48 floats + the cascade region (64 + 16 + 4 = 84 floats, ZERO —
    // no directional light, never sampled) + the spot region (96 floats
    // from slots, spliced at 132) = 228 floats / 912 bytes.
    var frame228: f32[228] = [0.0; 228];
    var k:        i64      = 0;
    while k < 16 { frame228[k] = vf[k]; frame228[k + 16] = pf[k]; k += 1; }
    frame228[40] = 0.0; frame228[41] = 1.6; frame228[42] = 4.5; // cam_pos
    k = 0;
    while k < 96 { frame228[132 + k] = slots[k]; k += 1; }

    // The stub material block (16 B — the 2-UB contract's lower slot).
    var stub4: f32[4] = [0.0, 0.0, 0.0, 0.0];
    // Material: white albedo, metallic 0, roughness 1 (130's).
    var mat_white: f32[16] = [1.0, 1.0, 1.0, 1.0,
                              0.0, 1.0,
                              0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
                              1.0, 1.0, 0.0, 0.0];
    // Texture/sampler lists in the variant's binding order: the five
    // base pairs + the cascade atlas slot stay on fallbacks (handle 0 —
    // no directional light); the spot atlas rides binding 17 and the
    // shared nearest sampler both sampler slots (16/18).
    var tex7:   u64[>..] = [0, 0, 0, 0, 0, 0, spot_map];
    var samp7:  u64[>..] = [0, 0, 0, 0, 0, samp_shadow, samp_shadow];
    var none64: u64[>..] = [];
    var noneF:  f32[>..] = [];

    // --- the frame: spot depth pass -> barrier -> main pass -------------------
    let fidx = render::begin_frame(sc, 1420000000);
    check("begin_frame", fidx >= 0);
    var fb = render::Framebuffer { handle: fbh[fidx as i32], error: [] };

    // The depth-only pass: begin_pass clears the whole atlas (loadOp
    // CLEAR ignores the scissor), then one draw group per ACTIVE slot:
    // the viewport/scissor pin the tile, every MeshRenderer with flags
    // bit0 draws with that slot's ShadowFrame bytes (the same vp/params
    // the frame block carries).
    render::begin_pass(sc, rp_d, fb_d, 0, 0,
                       ATLAS_SIZE as u32, ATLAS_SIZE as u32,
                       0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(pipe_d);
    var ncasters: i64 = 0;
    var s:        i64 = 0;
    while s < scene::SPOT_SHADOW_SLOTS {
        // Slot s's tile: only slots with an edge (frac > 0) were fitted.
        let frac = slots[80 + s * 4 + 2];
        if frac > 0.0 {
            // Tile grid: slot k at column k % TILES, row k / TILES —
            // the same offsets the frame block's spot_tile carries.
            let col = s % TILES;
            let row = s / TILES;
            let edge = (MAP_SIZE / TILES) as i32;
            check("tile viewport", render::set_viewport_scissor(
                sc, (col as i32) * edge, (row as i32) * edge,
                edge as u32, edge as u32) == 0);
            // The slot's ShadowFrame: vp (16 floats) + params (4).
            var sframe: f32[20] = [0.0; 20];
            var r:      i64     = 0;
            while r < 16 { sframe[r] = slots[s * 16 + r]; r += 1; }
            sframe[16] = slots[64 + s * 4 + 0];
            sframe[17] = slots[64 + s * 4 + 1];
            sframe[18] = slots[64 + s * 4 + 2];
            sframe[19] = slots[64 + s * 4 + 3];
            var e: u32 = 0;
            let nent = scene::entity_count();
            while e < nent {
                let ent = scene::entity_at(e);
                let mr, mok = scene::mesh_renderer_get(ent);
                if mok && (mr.flags & 1) != 0 {
                    let t, tok = scene::transform_get(ent);
                    check("caster transform", tok);
                    let w = mat4_f32(compose(t.pos, t.rot, t.scale));
                    check("shadow draw", render::draw_mesh(sc, pipe_d,
                                  cube_mesh.handle, stub4, sframe,
                                  none64, none64, w, noneF) == 0);
                    ncasters += 1;
                }
                e += 1;
            }
        }
        s += 1;
    }
    check("one caster in the scene", ncasters == 1);
    render::end_pass(sc);

    // The atlas's write -> read dependency before the sampling pass.
    check("depth barrier", render::barrier_depth_read(sc, spot_map) == 0);

    // The main pass: ground + cube through the SHADOWS variant.
    render::begin_pass(sc, rp, fb, 0, 0, info.width as u32,
                       info.height as u32, 0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(pipe);
    let w_ident: f32[16] = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1];
    check("ground draw", render::draw_mesh(sc, pipe, ground_mesh.handle,
                  mat_white, frame228, tex7, samp7, w_ident, lights) == 0);
    // The cube's world: translate (0, 0.5, -0.5), identity rotation.
    var w_cube: f32[16] = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0,
                           0.0, 0.5, -1.5, 1];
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
    let cls, wz, wd = classify(inv_vp, f32x16_to_mat4(vf),
                               spot_pos(), spot_dir(),
                               cos(radians(INNER_DEG)),
                               cos(radians(OUTER_DEG)), RANGE,
                               cube_min(), cube_max(), W, H);
    // Dark = the spot's contribution is gone: shadowed ground is EXACTLY
    // zero here (the spot is the only light — no ambient, no sun), while
    // the lit ground under the cone (dist <= 9 m from the light) carries
    // the inverse-square falloff but stays well above the 0.01 threshold
    // (the frame's peak linear luminance is ~1.0). The PCF penumbra's
    // partial values land on the lit side, which only ever widens the
    // safe margins.
    var dark: i32[>..] = [];
    dark.resize(W * H, 0);
    var n_dark:   i64 = 0;
    var n_shadow: i64 = 0;
    var n_lit:    i64 = 0;
    var n_pen:    i64 = 0;
    var py:       i64 = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let pidx = py * W + px;
            let lum = px_lum(fmt, gpu, pidx * 4);
            if lum < 0.01 { dark[pidx] = 1; n_dark += 1; }
            if cls[pidx] == 1 { n_shadow += 1; }
            if cls[pidx] == 0 { n_lit += 1; }
            if cls[pidx] == -2 { n_pen += 1; }
            px += 1;
        }
        py += 1;
    }
    check("mask has shadow + lit ground pixels",
          n_shadow > 50 && n_lit > 300);
    check("penumbra band on screen (cone edge exercised)", n_pen > 0);
    check("GPU dark pixels exist", n_dark > 50);

    // The margins: 3 px ~ 0.5 m of ground at this distance — the bias
    // (a fraction of a texel at the fit's depth range), the PCF reach
    // (~1 texel) and the quantization all fit well inside (141's R).
    let R: i64 = 3;
    let er = mask_morph(cls, W, H, R, false, 1); // eroded: deep shadow
    let di = mask_morph(cls, W, H, R, true, 1);  // dilated: maybe shadow
    // The cube's own silhouette, dilated: the rasterizer covers the
    // pixel band around the analytic box with the cube's (partly black)
    // faces — excluded like the cls < 0 pixels themselves (141's).
    let cube_dil = mask_morph(cls, W, H, R, true, -1);

    // 1. No dark pixel outside the dilated expected region: no acne on
    //    the ground, no shadow cast where the cube cannot block the
    //    spot (a wrong tile offset / vp / slot lands here).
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

    // 2. Every eroded expected-shadow pixel is dark: the tile was
    //    rendered and the fragment sampled inside it — a tile that was
    //    never rendered, or a fragment sampled outside its tile, opens
    //    a bright gap inside the shadow and lands here.
    var n_missed: i64 = 0;
    var n_er:     i64 = 0;
    py = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let pidx = py * W + px;
            if er[pidx] == 1 {
                n_er += 1;
                if dark[pidx] == 0 { n_missed += 1; }
            }
            px += 1;
        }
        py += 1;
    }
    check("eroded shadow region populated", n_er > 20);
    check("eroded shadow region fully dark (tile rendered + sampled)",
          n_missed == 0);

    // 3. Every eroded LIT pixel near the light is bright: the spot
    //    actually lights the ground (a black frame would pass checks 1-2
    //    vacuously). Gated to dist <= 9 m (the lit ground under the cone
    //    sits ~6 m from the light); the far ground inside the cone is
    //    legitimately dim — inverse-square — and carries no expectation.
    let er0 = mask_morph(cls, W, H, R, false, 0); // eroded: deep lit
    var n_dim:    i64 = 0;
    var n_bright: i64 = 0;
    py = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let pidx = py * W + px;
            if er0[pidx] == 1 && wd[pidx] > 0.0 && wd[pidx] <= 9.0 {
                let lum = px_lum(fmt, gpu, pidx * 4);
                if lum > 0.15 { n_bright += 1; } else { n_dim += 1; }
            }
            px += 1;
        }
        py += 1;
    }
    check("eroded lit region populated", n_bright > 100);
    check("eroded lit region near the light is bright", n_dim == 0);

    // 4. The shadow falls TOWARD the camera (the spot is on the far -z
    //    side, so the shadow sweeps +z): the dark ground pixels' centroid
    //    sits on the camera side of the cube's front face (z > -0.9; the
    //    cube's front face is z = -1, the analytic shadow span is
    //    ~[-1.0, -0.17], centroid ~-0.6) — a toward/away mixup (shadow
    //    cast behind the cube) or a flipped vp lands here.
    var cz: f64 = 0.0;
    var n:  i64 = 0;
    py = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let pidx = py * W + px;
            if dark[pidx] == 1 && cls[pidx] >= 0 {
                cz += wz[pidx];
                n += 1;
            }
            px += 1;
        }
        py += 1;
    }
    check("centroid has pixels", n > 0);
    cz = cz / n;
    check("shadow centroid toward the camera (+z side)", cz > -0.9);

    print("OK spot shadows v1");
}
