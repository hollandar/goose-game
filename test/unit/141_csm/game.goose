// 141_csm — M2-T3b (R-REN-6): cascaded shadow maps, seam probe.
//
// 140 pins the single-cascade fit; this test exercises the cascade
// machinery: scene::cascade_fit splits the frustum into 4 geometric
// slabs, the depth pass renders each cascade into its own 1024^2 tile
// of the 2048^2 atlas (one render pass, one clear, per-tile
// set_viewport_scissor between draw groups), and the shader selects a
// cascade per fragment by view-space depth, lerping across each split's
// blend band (never multiplying — no double-darkening).
//
// The golden is an ANALYTIC mask twin (140's, moved to a ground plane):
// every pixel's camera ray is classified on the CPU (cube hit -> skip;
// ground hit -> eye depth + ray-vs-box shadow test toward the sun), and
// the GPU's dark/lit mask is compared against it with morphological
// margins. The cascade-specific probes:
//   * the split z3 strictly crosses the cube's shadow on the ground
//     (shadowed pixels exist at eye depths on both sides of z3 — the
//     blend band is exercised, not vacuous);
//   * every band pixel (|eye_z - z3| <= blend_frac * z3) that the twin
//     says is deep shadow is DARK on the GPU — a fragment whose cascade
//     box missed it would sample the cleared tile and come out lit
//     (bright seam lands here);
//   * the band's mean luminance is continuous across z3 (|below -
//     above| < 0.05) — a step at the cascade switch lands here;
//   * 140's acne/missed checks over the whole image (a wrong cascade
//     box, tile offset or split lands in one of them).
//
// Scene: 40x40 ground at y=0, 1x1x1 cube centered (0, 0.5, -1.5) (base
// on the ground), sun toward normalize(0.3, 0.45, -0.8) — the shadow
// sweeps toward the camera (+z), onto ground the cube does not occlude.
// Camera (0, 1.6, 4.5) looking at (0, 0.5, 0), 65 deg FOV, near 0.1,
// far 17.6 -> geometric splits ~[0.36, 1.33, 4.83]; z3 (~4.83) crosses
// the shadow's eye-depth span (~[4.0, 5.7]).
//
// Headless: SKIPs without a Vulkan device (run_tests' convention).

import engine from "../../..";
import engine.render;
import engine.assets;
import engine.scene;
import mat;
import vec; // dot/cross/normalize/length/abs
import math; // pow/sqrt
import quat; // rotation/compose (bare, as 140 imports it)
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
// The atlas: 2x2 tiles of MAP_SIZE^2 each (ATLAS_SIZE^2 total, the
// 2048^2 budget). 4 cascades fill all four tiles.
const MAP_SIZE:   i64 = 1024;
const ATLAS_SIZE: i64 = 2048;
const BUDGET:     i64 = 8;
// The cube: unit cube centered (0, 0.5, -1.5) — base on the ground,
// top at y=1. (Functions, not consts — Goose consts want literals.)
fn cube_min() -> vec3<f64> { vec3<f64> { -0.5, 0.0, -2.0 } }
fn cube_max() -> vec3<f64> { vec3<f64> { 0.5, 1.0, -1.0 } }
// The sun: direction TOWARD the light (the scene's convention), from
// the camera's far side so the shadow sweeps toward the camera (+z),
// onto ground the cube does not occlude.
fn sun_toward() -> vec3<f64> { normalize(vec3<f64> { 0.3, 0.45, -0.8 }) }
// Bias (world meters): the constant term + slope scale x tan(slope).
// Small: the ground is flat (constant NoL) and D32 depth over the tight
// per-cascade fits needs little — and the bias shifts the shadow edge
// ~1 px on the ground, which the R=3 morphological margins absorb.
const CONST_BIAS:  f64 = 0.01;
const SLOPE_SCALE: f64 = 0.02;

// The 40x40 ground at y=0: +Y normals, tangent +x, zero UVs (140's
// quad rotated -90 deg about X — the same winding seen from the +Y
// side that 140's has from +Z; every texture slot binds handle 0, the
// fallbacks are identities under the glTF multiplication).
fn ground_verts() -> f32[>..] {
    var out: f32[>..] = [];
    out.resize(4 * assets::MESH_VERTEX_FLOATS, 0.0);
    // The quad's corners in PERIMETER order — (x, z) = (-20, 20),
    // (-20, -20), (20, -20), (20, 20) — so the [0,1,2, 0,2,3] fan tiles
    // the whole surface. (140's corner list mapped (x, y) -> (x, 0, -y)
    // lands v2/v3 out of perimeter order, which makes the two triangles
    // overlap in the near wedge and leave the far wedge {z < -|x|} as a
    // rasterization hole; the winding is irrelevant here — the engine
    // culls nothing and every vertex carries the +Y normal.)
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
// ON the box (the cube's base contact line) from self-hitting at t=0.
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
//   -1 = skip (the cube covers the pixel, or the ray misses the ground
//        quad / lands beyond the far plane — the GPU shows the clear
//        color there, so no ground expectation applies),
//    0 = the ground is lit there (no occluder toward the sun),
//    1 = the ground is shadowed there (the sun ray hits the cube).
// eyez carries the pixel's view-space depth along the camera's forward
// axis (the shader's cascade-select key, computed from the same f32-
// rounded view the frame block carries); wz carries the ground hit's z
// (the shadow-direction centroid sanity check).
fn classify(inv_vp: vec4<f64>[4], view32: vec4<f64>[4],
            toward: vec3<f64>, bmin: vec3<f64>, bmax: vec3<f64>,
            W: i64, H: i64) -> i32[>..], f64[>..], f64[>..] {
    var cls: i32[>..] = [];
    cls.resize(W * H, 0);
    var eyez: f64[>..] = [];
    eyez.resize(W * H, 0.0);
    var wz: f64[>..] = [];
    wz.resize(W * H, 0.0);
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
                    // band (FAR - 0.05 .. FAR) skips too — the GPU clips
                    // there and shows the clear color, which would read
                    // as false acne.
                    if ez >= NEAR && ez <= FAR - 0.05
                       && abs(P.x) <= 20.0 && abs(P.z) <= 20.0 {
                        eyez[pidx] = ez;
                        wz[pidx] = P.z;
                        c = if ray_box(P, toward, bmin, bmax) { 1 } else { 0 };
                    }
                }
            }
            cls[pidx] = c;
            px += 1;
        }
        py += 1;
    }
    return cls, eyez, wz;
}

// Separable square-kernel morphology over a class mask (s(q) = 1 only
// where cls == `want`; every other class counts as 0 for both
// directions, which is the conservative side). is_max = dilate (any),
// else erode (all). Out-of-image neighbors are neutral (0 for dilate,
// 1 for erode).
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

    // --- the scene: ground (receiver) + cube (caster) + sun -------------------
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

    // The sun: directional, shadows on; the rotation turns the world
    // +Z axis (the toward-light convention) onto TOWARD.
    let sun_e = scene::entity_new();
    var t_sun = scene::Transform { .. };
    t_sun.rot = rotation(vec3<f64> { 0.0, 0.0, 1.0 }, sun_toward());
    scene::transform_set(sun_e, t_sun);
    var lt = scene::Light { .. };
    lt.kind = scene::LIGHT_DIRECTIONAL;
    lt.color = vec3<f64> { 1.0, 1.0, 1.0 };
    lt.intensity = 6.0;
    lt.shadows = true;
    scene::light_set(sun_e, lt);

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

    // The shadow pass: depth-only rp + the 2x2 cascade atlas + a
    // framebuffer over the atlas's view (the texture outlives the
    // framebuffer). One render pass renders all four cascade tiles.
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

    // --- camera, cascade fit, blocks -------------------------------------------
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

    // One cascade_fit feeds BOTH frame blocks (the pass that writes the
    // tiles and the pass that samples them can never disagree).
    let cv = scene::cascade_fit(view, proj, sun_toward(), 4,
                                MAP_SIZE, CONST_BIAS, SLOPE_SCALE);
    check("cascade fit non-degenerate", cv.count == 4 && cv.params[0] > 0.0);
    let z1 = cv.splits[0] as f64;
    let z2 = cv.splits[1] as f64;
    let z3 = cv.splits[2] as f64;
    check("splits ordered between the camera planes",
          NEAR < z1 && z1 < z2 && z2 < z3 && z3 < FAR);

    // The light block (the sun carries the shadow flag in pos_dir.w).
    let lights = scene::light_list_build(vp, BUDGET);
    check("light block built", lights[0] == 1.0);

    // The SHADOWS variant's frame block (M2-T4's layout): the standard
    // 48 floats + shadow_vp[4] (64) + shadow_params[4] (16) +
    // shadow_splits (4) + spot_vp[4] (64) + spot_params[4] (16) +
    // spot_tile[4] (16) = 228 floats / 912 bytes; the cascade region is
    // all from cv, the M2-T4 spot region stays zero (no spot lights:
    // every slot inactive = lit, the render is M2-T3b's exactly).
    var frame228: f32[228] = [0.0; 228];
    var k:        i64      = 0;
    while k < 16 { frame228[k] = vf[k]; frame228[k + 16] = pf[k]; k += 1; }
    frame228[40] = 0.0; frame228[41] = 1.6; frame228[42] = 4.5; // cam_pos
    var c: i64 = 0;
    while c < 4 {
        var r: i64 = 0;
        while r < 4 {
            let col4 = cv.vps[c * 4 + r];
            let o = 48 + c * 16 + r * 4;
            frame228[o] = col4.x as f32;
            frame228[o + 1] = col4.y as f32;
            frame228[o + 2] = col4.z as f32;
            frame228[o + 3] = col4.w as f32;
            r += 1;
        }
        frame228[112 + c * 4 + 0] = cv.params[c * 4 + 0];
        frame228[112 + c * 4 + 1] = cv.params[c * 4 + 1];
        frame228[112 + c * 4 + 2] = cv.params[c * 4 + 2];
        frame228[112 + c * 4 + 3] = cv.params[c * 4 + 3];
        c += 1;
    }
    frame228[128] = cv.splits[0];
    frame228[129] = cv.splits[1];
    frame228[130] = cv.splits[2];
    frame228[131] = cv.splits[3];

    // The stub material block (16 B — the 2-UB contract's lower slot).
    var stub4: f32[4] = [0.0, 0.0, 0.0, 0.0];
    // Material: white albedo, metallic 0, roughness 1 (130's).
    var mat_white: f32[16] = [1.0, 1.0, 1.0, 1.0,
                              0.0, 1.0,
                              0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
                              1.0, 1.0, 0.0, 0.0];
    // Texture/sampler lists in the variant's binding order: the five
    // base pairs stay on fallbacks (handle 0); the sun's atlas + nearest
    // sampler ride bindings 15/16; the M2-T4 spot atlas pair (17/18)
    // stays on fallbacks (no spot lights — never sampled; the sampler
    // slot would reuse samp_shadow's handle, the state is identical).
    var tex7:   u64[>..] = [0, 0, 0, 0, 0, map, 0];
    var samp7:  u64[>..] = [0, 0, 0, 0, 0, samp_shadow, samp_shadow];
    var none64: u64[>..] = [];
    var noneF:  f32[>..] = [];

    // --- the frame: shadow pass -> barrier -> main pass ------------------------
    let fidx = render::begin_frame(sc, 1410000000);
    check("begin_frame", fidx >= 0);
    var fb = render::Framebuffer { handle: fbh[fidx as i32], error: [] };

    // The depth-only pass: one render pass for the whole atlas —
    // begin_pass clears it all (loadOp CLEAR ignores the scissor) —
    // then one draw group per cascade tile: the viewport/scissor pin
    // the tile, every MeshRenderer with flags bit0 draws with that
    // cascade's ShadowFrame bytes (the same cv the frame block carries).
    render::begin_pass(sc, rp_d, fb_d, 0, 0,
                       ATLAS_SIZE as u32, ATLAS_SIZE as u32,
                       0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(pipe_d);
    var ncasters: i64 = 0;
    c = 0;
    while c < 4 {
        var sframe: f32[20] = [0.0; 20];
        var r:      i64     = 0;
        while r < 4 {
            let col4 = cv.vps[c * 4 + r];
            sframe[r * 4] = col4.x as f32;
            sframe[r * 4 + 1] = col4.y as f32;
            sframe[r * 4 + 2] = col4.z as f32;
            sframe[r * 4 + 3] = col4.w as f32;
            r += 1;
        }
        sframe[16] = cv.params[c * 4 + 0];
        sframe[17] = cv.params[c * 4 + 1];
        sframe[18] = cv.params[c * 4 + 2];
        sframe[19] = cv.params[c * 4 + 3];
        // Cascade k rides tile (k % 2, k / 2) — the same offset the
        // shader adds to the local uv.
        let col = c % 2;
        let row = c / 2;
        check("tile viewport", render::set_viewport_scissor(
            sc, (col * MAP_SIZE) as i32, (row * MAP_SIZE) as i32,
            MAP_SIZE as u32, MAP_SIZE as u32) == 0);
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
        c += 1;
    }
    check("one caster in the scene", ncasters == 4);
    render::end_pass(sc);

    // The atlas's write -> read dependency before the sampling pass.
    check("depth barrier", render::barrier_depth_read(sc, map) == 0);

    // The main pass: ground + cube through the SHADOWS variant.
    render::begin_pass(sc, rp, fb, 0, 0, info.width as u32,
                       info.height as u32, 0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(pipe);
    let w_ident: f32[16] = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1];
    check("ground draw", render::draw_mesh(sc, pipe, ground_mesh.handle,
                  mat_white, frame228, tex7, samp7, w_ident, lights) == 0);
    // The cube's world: translate (0, 0.5, -1.5), identity rotation.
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
    let cls, eyez, wz = classify(inv_vp, f32x16_to_mat4(vf),
                                 sun_toward(), cube_min(), cube_max(),
                                 W, H);
    // Dark = the sun's contribution is gone: the lit ground sits near
    // 0.9 linear, the shadowed ground at 0 — 0.25 splits them with room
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
    check("mask has shadow + lit ground pixels", n_shadow > 200 && n_lit > 1000);
    check("GPU dark pixels exist", n_dark > 50);

    // The margins: 3 px ~ 0.5 m of ground at this distance — the bias
    // (~0.05 m along the light, ~1 px on the ground), the PCF reach
    // (~1 texel) and the quantization all fit well inside.
    let R: i64 = 3;
    let er = mask_morph(cls, W, H, R, false, 1); // eroded: deep shadow
    let di = mask_morph(cls, W, H, R, true, 1);  // dilated: maybe shadow
    // The cube's own silhouette, dilated: the rasterizer covers the
    // pixel band around the analytic box with the cube's (partly black)
    // faces, so a pixel whose center ray misses the box can still show
    // cube — those are excluded like the cls < 0 pixels themselves
    // (subpixel; R = 3 px is ample margin).
    let cube_dil = mask_morph(cls, W, H, R, true, -1);

    // 1. No dark pixel outside the dilated expected region: no acne on
    //    the ground, no shadow cast where the cube cannot block the sun
    //    (a wrong cascade box/tile lands here).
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
    //    there in EVERY cascade that covers it — a tile that was never
    //    rendered, or a fragment sampled outside its tile, opens a
    //    bright gap inside the shadow and lands here.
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
    check("eroded shadow region fully dark (no missing cascade)",
          n_missed == 0);

    // 3. The cascade switch is exercised: shadowed ground pixels exist
    //    at eye depths on BOTH sides of z3 — the blend band at z3 is
    //    not vacuous (a split that missed the shadow would make the
    //    seam probes below trivially pass).
    var n_lo: i64 = 0;
    var n_hi: i64 = 0;
    py = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let pidx = py * W + px;
            if cls[pidx] == 1 {
                if eyez[pidx] < z3 { n_lo += 1; } else { n_hi += 1; }
            }
            px += 1;
        }
        py += 1;
    }
    check("shadow crosses z3 (both cascades exercised)", n_lo > 20 && n_hi > 20);

    // 4. The blend band at z3: every deep-shadow pixel inside the band
    //    is DARK. A fragment whose selected cascade's box missed it
    //    would sample the cleared tile (depth 1.0) and come out lit —
    //    the bright seam lands here.
    let bf = cv.splits[3] as f64;
    let w_band = bf * z3;
    var n_band: i64 = 0;
    var n_bad:  i64 = 0;
    var sum_lo: f64 = 0.0;
    var n_clo:  i64 = 0;
    var sum_hi: f64 = 0.0;
    var n_chi:  i64 = 0;
    py = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let pidx = py * W + px;
            let in_band = cls[pidx] >= 0 && abs(eyez[pidx] - z3) <= w_band;
            if in_band && cls[pidx] == 1 && er[pidx] == 1
               && cube_dil[pidx] == 0 {
                n_band += 1;
                let lum = px_lum(fmt, gpu, pidx * 4);
                if dark[pidx] == 0 { n_bad += 1; }
                // 5. Continuity across the split: the band's mean
                //    luminance below z3 (cascade 2's side) vs above it
                //    (cascade 3's side) — a step at the cascade switch
                //    (double-darkening or a hard hand-off) lands here.
                if eyez[pidx] < z3 { sum_lo += lum; n_clo += 1; }
                else { sum_hi += lum; n_chi += 1; }
            }
            px += 1;
        }
        py += 1;
    }
    check("band shadow pixels exist", n_band > 20);
    check("band deep shadow fully dark (no bright seam)", n_bad == 0);
    check("band continuity sides populated", n_clo > 10 && n_chi > 10);
    check("band luminance continuous across z3",
          abs(sum_lo / n_clo - sum_hi / n_chi) < 0.05);

    // 6. The shadow falls TOWARD the camera (the sun is on the far
    //    side): the dark ground pixels' centroid sits on the +z side of
    //    the cube's base edge — a toward/away mixup lands here.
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
    check("shadow centroid toward the camera", cz > -0.9);

    print("OK cascaded shadows v1");
}
