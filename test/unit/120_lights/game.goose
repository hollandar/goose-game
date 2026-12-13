// M2-T1 unit: the Light component and the per-view light list
// (R-REN-5, PLAN M2-T1).
//
// Part 1 is pure Goose (no window, no Vulkan — environment-independent
// like 110_scene): scene::light_set's validation, and scene::light_list_build's
// culling and packing on a synthetic scene:
//   * a directional light is never culled and sorts ahead of the
//     punctual lights;
//   * a punctual light survives when its range sphere overlaps the view
//     frustum (in-front point light), and is culled when the sphere
//     misses it (behind the camera; laterally out of range — the
//     "out-of-range" case: the sphere is well inside the z slab but
//     past a side plane);
//   * a Light without a Transform is skipped (unplaceable);
//   * spot records carry the entity's -Z as spot_dir and the cone
//     half-angles as cosines;
//   * over-budget scenes drop deterministically: the block keeps the
//     directional light plus the earliest punctual lights (slot order)
//     and truncates at the budget; two builds are byte-identical;
//   * the block is always the full permutation size (the reflected
//     544 bytes / 4 floats), zero-filled past the last record.
//
// Part 2 is the golden draw: one sphere through the real mesh path with
// the 'pbr_lights' pipeline (render::mesh_pipeline_lights) against a
// CPU reference that ray-traces the SAME f32 mesh triangles the GPU
// rasterizes and runs the SAME f32 light-list records through the
// shader's light loop (mesh_pbr.slang fragMain's PBR_LIGHTS branch:
// inverse-square falloff with the smooth range window q^2, then the
// Cook-Torrance GGX with the light color scaled by intensity). Interior
// pixels only (a hit whose 8 neighbors all hit), compared within the
// same perceptual thresholds as 97_pbr_sphere; the white-albedo
// brightest-pixel sanity mirrors 97's "sphere lit" check.
//
// The GPU half runs only where a device exists (parity pattern of
// 97_pbr_sphere): lavapipe on CI, llvmpipe locally. Machines without
// one print a visible "SKIP <reason>" line (exit 0) — the part-1 checks
// still run first and fail the test loudly if the culling is broken.
import engine from "../../..";
import engine.render;
import engine.assets;
import engine.geometry;
import engine.scene;
import engine.render_bindings; // the reflected light-list block layout
import mat;
import vec; // dot/cross/normalize/length/xyz
import math; // sqrt/pow/sin/cos/PI (std has no transcendentals)
import std;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

fn near(a: f64, b: f64) -> bool {
    let d = a - b;
    return (if d < 0.0 { -d } else { d }) <= 1e-9;
}

fn near_tol(a: f64, b: f64, tol: f64) -> bool {
    let d = a - b;
    return (if d < 0.0 { -d } else { d }) <= tol;
}

fn near3(a: vec3<f64>, b: vec3<f64>) -> bool {
    return near(a.x, b.x) && near(a.y, b.y) && near(a.z, b.z);
}

// PI comes from math (imported above); FOV = 50 degrees (97's).
const FOV:    f64 = 0.8726646259971648;
const STACKS: i64 = 32;
const SLOTS:  i64 = 32;
// The pbr_lights permutation compiles with PBR_LIGHT_BUDGET = 8.
const BUDGET: i64 = 8;
// Perceptual thresholds for the golden comparison (same as 97_pbr_sphere:
// f32 GPU math + hardware transcendentals vs the f64 reference, plus
// sphere faceting — both sub-LSB in the interior).
const TOL_MAX:  i64 = 6;
const TOL_MEAN: f64 = 1.5;
// Sanity floor for the white sphere's brightest interior pixel (both
// encodings of ~0.96 linear land >= 243; 235 leaves headroom).
const SANITY_MIN: i64 = 235;
// Bounding-sphere prefilter slack over the max world-vertex distance.
const BOUNDS_EPS: f64 = 1e-3;

// VkFormat values (vulkan_core.h) — the formats the swapchain
// preference can hand back (97's set).
const FMT_R8G8B8A8_UNORM: i32 = 37;
const FMT_R8G8B8A8_SRGB:  i32 = 43;
const FMT_B8G8R8A8_UNORM: i32 = 44;
const FMT_B8G8R8A8_SRGB:  i32 = 50;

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

// One linear RGBA -> the swapchain's byte order + encoding (97's).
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

// Cook-Torrance GGX, the CPU twin of shaders/passes/mesh_pbr.slang's
// fragMain (97's shade_ggx, unchanged — the light loop supplies lcol
// pre-scaled by the per-light attenuation).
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

// Column-major mat4 (mat.goose: m[i] = column i) -> 16 floats in the
// order std140/Slang expect (97's).
fn mat4_f32(m: vec4<f64>[4]) -> f32[16] {
    return [m[0].x as f32, m[0].y as f32, m[0].z as f32, m[0].w as f32,
            m[1].x as f32, m[1].y as f32, m[1].z as f32, m[1].w as f32,
            m[2].x as f32, m[2].y as f32, m[2].z as f32, m[2].w as f32,
            m[3].x as f32, m[3].y as f32, m[3].z as f32, m[3].w as f32];
}

// The inverse of mat4_f32 (97's): the 16 column-major floats back into
// a column-major mat4 (widened to f64), recovering exactly the
// f32-rounded view/proj/world the GPU received.
fn f32x16_to_mat4(a: const f32[:]) -> vec4<f64>[4] {
    return [vec4<f64> { a[0], a[1], a[2], a[3] },
            vec4<f64> { a[4], a[5], a[6], a[7] },
            vec4<f64> { a[8], a[9], a[10], a[11] },
            vec4<f64> { a[12], a[13], a[14], a[15] }];
}

// --- the reflected light-list block layout --------------------------------
// Record i starts at float (LIGHTS_OFFSET / 4) + 16*i; within the
// record the shader's LightData declares pos_dir / color / params /
// spot_dir as four float4s (mesh_pbr.slang). The builder (scene.goose)
// packs the same layout; both sides read it through these constants, so
// a reflection change moves the test with the generated table.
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

// Unit UV sphere in the engine's 48-byte interleaved format
// (97's, unchanged): analytic normals, tangents along +theta, UV in
// [0,1]^2.
fn sphere_mesh_verts() -> f32[>..] {
    let vcount = (STACKS + 1) * (SLOTS + 1);
    var out: f32[>..] = [];
    out.resize(vcount * assets::MESH_VERTEX_FLOATS, 0.0);
    var si: i64 = 0;
    while si <= STACKS {
        let phi = PI * si / STACKS;
        var sl: i64 = 0;
        while sl <= SLOTS {
            let theta = 2.0 * PI * sl / SLOTS;
            let v = si * (SLOTS + 1) + sl;
            let o = v * assets::MESH_VERTEX_FLOATS;
            let sp = sin(phi);
            let cp = cos(phi);
            let st = sin(theta);
            let ct = cos(theta);
            out[o] = (sp * ct) as f32;
            out[o + 1] = cp as f32;
            out[o + 2] = (sp * st) as f32;
            out[o + 3] = (sp * ct) as f32;
            out[o + 4] = cp as f32;
            out[o + 5] = (sp * st) as f32;
            out[o + 6] = (-st) as f32;
            out[o + 7] = 0.0;
            out[o + 8] = ct as f32;
            out[o + 9] = 1.0; // handedness
            // f64 division (sl / SLOTS on i64s would truncate).
            out[o + 10] = ((sl as f64) / SLOTS) as f32;
            out[o + 11] = (1.0 - (si as f64) / STACKS) as f32;
            sl += 1;
        }
        si += 1;
    }
    return out;
}

fn sphere_mesh_indices() -> u32[>..] {
    var out: u32[>..] = [];
    out.resize(STACKS * SLOTS * 6, 0);
    var k:  i64 = 0;
    var si: i64 = 0;
    while si < STACKS {
        var sl: i64 = 0;
        while sl < SLOTS {
            let v00 = si * (SLOTS + 1) + sl;
            let v01 = v00 + 1;
            let v10 = v00 + (SLOTS + 1);
            let v11 = v10 + 1;
            out[k] = v00 as u32; out[k + 1] = v10 as u32; out[k + 2] = v01 as u32;
            out[k + 3] = v01 as u32; out[k + 4] = v10 as u32; out[k + 5] = v11 as u32;
            k += 6;
            sl += 1;
        }
        si += 1;
    }
    return out;
}

// World-transform one sphere's vertices for the CPU ray-tracer (97's):
// positions through the f32-rounded world matrix, normals through its
// inverse-transpose 3x3, each vertex normal normalized as the vertex
// shader does. Also returns the max world-vertex distance from the
// sphere's world center (the conservative bounding-sphere prefilter).
fn world_verts_norms(verts: const f32[:], vc: i64, w: const f32[:])
        -> f64[>..], f64[>..], f64 {
    let w_m = f32x16_to_mat4(w);
    let nrm_mat = transpose(inverse(to3x3(w_m)));
    let center = xyz(w_m[3]);
    var wpos: f64[>..] = [];
    wpos.resize(vc * 3, 0.0);
    var wnrm: f64[>..] = [];
    wnrm.resize(vc * 3, 0.0);
    var max_dist = 0.0;
    var vi: i64 = 0;
    while vi < vc {
        let o = vi * assets::MESH_VERTEX_FLOATS;
        let lp = vec3<f64> { verts[o], verts[o + 1], verts[o + 2] };
        let ln = vec3<f64> { verts[o + 3], verts[o + 4], verts[o + 5] };
        let wp = mul(w_m, vec4<f64> { lp.x, lp.y, lp.z, 1.0 });
        wpos[3 * vi] = wp.x;
        wpos[3 * vi + 1] = wp.y;
        wpos[3 * vi + 2] = wp.z;
        let wn = normalize(mul(nrm_mat, ln));
        wnrm[3 * vi] = wn.x;
        wnrm[3 * vi + 1] = wn.y;
        wnrm[3 * vi + 2] = wn.z;
        let dx = wp.x - center.x;
        let dy = wp.y - center.y;
        let dz = wp.z - center.z;
        let dist = sqrt(dx * dx + dy * dy + dz * dz);
        if dist > max_dist { max_dist = dist; }
        vi += 1;
    }
    return wpos, wnrm, max_dist;
}

// Möller–Trumbore nearest hit over the sphere's triangles (97's): the
// nearest forward hit's t plus the 3D-barycentric-interpolated,
// renormalized world normal there, and whether anything was hit.
fn trace_sphere(ray: geometry::Ray, wpos: const f64[:], wnrm: const f64[:],
                idx: const u32[:], ntri: i64) -> f64, f64, f64, f64, bool {
    var best_t = 1e30;
    var nx = 0.0;
    var ny = 0.0;
    var nz = 0.0;
    var hit = false;
    var tri: i64 = 0;
    while tri < ntri {
        let i0 = idx[3 * tri] as i64;
        let i1 = idx[3 * tri + 1] as i64;
        let i2 = idx[3 * tri + 2] as i64;
        let v0 = vec3<f64> { wpos[3 * i0], wpos[3 * i0 + 1], wpos[3 * i0 + 2] };
        let v1 = vec3<f64> { wpos[3 * i1], wpos[3 * i1 + 1], wpos[3 * i1 + 2] };
        let v2 = vec3<f64> { wpos[3 * i2], wpos[3 * i2 + 1], wpos[3 * i2 + 2] };
        let e1 = v1 - v0;
        let e2 = v2 - v0;
        let h = cross(ray.dir, e2);
        let a = dot(e1, h);
        if a >= 1e-12 || a <= -1e-12 { // not parallel / not degenerate
            let f = 1.0 / a;
            let s = ray.origin - v0;
            let u = f * dot(s, h);
            if u >= 0.0 && u <= 1.0 {
                let q = cross(s, e1);
                let v = f * dot(ray.dir, q);
                if v >= 0.0 && u + v <= 1.0 {
                    let t = f * dot(e2, q);
                    if t >= 1e-6 && t < best_t {
                        best_t = t;
                        let l0 = 1.0 - u - v;
                        let n0 = vec3<f64> { wnrm[3 * i0], wnrm[3 * i0 + 1], wnrm[3 * i0 + 2] };
                        let n1 = vec3<f64> { wnrm[3 * i1], wnrm[3 * i1 + 1], wnrm[3 * i1 + 2] };
                        let n2 = vec3<f64> { wnrm[3 * i2], wnrm[3 * i2 + 1], wnrm[3 * i2 + 2] };
                        let n = normalize(l0 * n0 + u * n1 + v * n2);
                        nx = n.x; ny = n.y; nz = n.z;
                        hit = true;
                    }
                }
            }
        }
        tri += 1;
    }
    return best_t, nx, ny, nz, hit;
}

// The CPU twin of the shader's PBR_LIGHTS loop: the fragment's world
// position P against the block's records (the exact f32 values the GPU
// received), returning the summed direct color. Directional records
// shade with pos_dir as the light direction and no attenuation;
// point/spot records with inverse-square falloff and the smooth range
// window q^2 (and the spot cone when kind = 2). The loop bound is the
// block's count clamped to the budget — the shader's min.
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

// --- part 1 helpers: synthetic scenes ---------------------------------------

// A light entity: Transform at `pos` (identity rotation/scale), Light
// `lt`. Returns the handle.
fn add_light(pos: vec3<f64>, lt: scene::Light) -> u32 {
    let e = scene::entity_new();
    var t = scene::Transform { .. };
    t.pos = pos;
    scene::transform_set(e, t);
    scene::light_set(e, lt);
    return e;
}

// The view-projection the pure tests cull against: camera at (0,0,3)
// looking at the origin (the -Z forward convention), 50-degree FOV,
// square aspect — mat's ZO-depth matrices, as the renderer uses.
fn test_vp() -> vec4<f64>[4] {
    let view = look_at(vec3<f64> { 0.0, 0.0, 3.0 }, vec3<f64> { 0.0, 0.0, 0.0 },
                       vec3<f64> { 0.0, 1.0, 0.0 });
    let proj = perspective(FOV, 1.0, 0.1, 100.0);
    return mul(proj, view);
}

fn part1_culling() {
    let vp = test_vp();
    scene::clear();
    // One of each fate, in creation order (slot order):
    //   slot 0: directional at identity — never culled, sorts first.
    //   slot 1: point in front (0,0,1.5), range 5 — sphere overlaps.
    //   slot 2: point behind the camera (0,0,6), range 2 — sphere
    //           misses the near plane entirely.
    //   slot 3: point laterally out of range (20,0,1.5), range 1 —
    //           inside the z slab, past the side planes: the
    //           "out-of-range" cull (a sphere the frustum cannot see).
    //   slot 4: spot at (0,0,1), 10/30-degree cones, range 10.
    //   slot 5: point with no Transform — skipped (unplaceable).
    let dir = scene::entity_new();
    var t_dir = scene::Transform { .. };
    scene::transform_set(dir, t_dir);
    var l_dir = scene::Light { .. };
    l_dir.kind = scene::LIGHT_DIRECTIONAL;
    scene::light_set(dir, l_dir);
    var l_pt = scene::Light { .. };
    l_pt.kind = scene::LIGHT_POINT;
    l_pt.range = 5.0;
    add_light(vec3<f64> { 0.0, 0.0, 1.5 }, l_pt);
    var l_behind = scene::Light { .. };
    l_behind.kind = scene::LIGHT_POINT;
    l_behind.range = 2.0;
    add_light(vec3<f64> { 0.0, 0.0, 6.0 }, l_behind);
    var l_far = scene::Light { .. };
    l_far.kind = scene::LIGHT_POINT;
    l_far.range = 1.0;
    add_light(vec3<f64> { 20.0, 0.0, 1.5 }, l_far);
    var l_spot = scene::Light { .. };
    l_spot.kind = scene::LIGHT_SPOT;
    l_spot.inner_deg = 10.0;
    l_spot.outer_deg = 30.0;
    l_spot.range = 10.0;
    add_light(vec3<f64> { 0.0, 0.0, 1.0 }, l_spot);
    let no_t = scene::entity_new();
    var l_no = scene::Light { .. };
    l_no.kind = scene::LIGHT_POINT;
    scene::light_set(no_t, l_no);

    let blk = scene::light_list_build(vp, BUDGET);
    check("cull: block is the full permutation size",
          blk.len == REC_OFF + REC_STRIDE * BUDGET);
    check("cull: tail zero-filled", blk[blk.len - 1] == 0.0);
    check("cull: count == 3 (dir + in-front point + spot)",
          blk[0] == 3.0);
    // Record 0 — the directional light: pos_dir = the entity's world +Z
    // (identity -> (0,0,1)), kind 0, range/cones zero.
    let b0 = rec_base(0);
    check("cull: rec0 directional kind", blk[b0 + REC_KIND] == 0.0);
    check("cull: rec0 pos_dir = +Z",
          near(blk[b0 + REC_POS] as f64, 0.0)
          && near(blk[b0 + REC_POS + 1] as f64, 0.0)
          && near(blk[b0 + REC_POS + 2] as f64, 1.0));
    check("cull: rec0 range zero", blk[b0 + REC_RANGE] == 0.0);
    check("cull: rec0 white, intensity 1",
          blk[b0 + REC_COLOR] == 1.0 && blk[b0 + REC_COLOR + 1] == 1.0
          && blk[b0 + REC_COLOR + 2] == 1.0 && blk[b0 + REC_INTEN] == 1.0);
    // Record 1 — the in-front point light: position and range packed.
    let b1 = rec_base(1);
    check("cull: rec1 point kind", blk[b1 + REC_KIND] == 1.0);
    check("cull: rec1 pos = (0,0,1.5)",
          near(blk[b1 + REC_POS] as f64, 0.0)
          && near(blk[b1 + REC_POS + 1] as f64, 0.0)
          && near(blk[b1 + REC_POS + 2] as f64, 1.5));
    check("cull: rec1 range = 5", blk[b1 + REC_RANGE] == 5.0);
    // Record 2 — the spot light: position, range, cone cosines, and
    // spot_dir = the entity's world -Z (identity rotation).
    let b2 = rec_base(2);
    check("cull: rec2 spot kind", blk[b2 + REC_KIND] == 2.0);
    check("cull: rec2 pos = (0,0,1)",
          near(blk[b2 + REC_POS + 2] as f64, 1.0));
    check("cull: rec2 range = 10", blk[b2 + REC_RANGE] == 10.0);
    check("cull: rec2 cosines (30 outer, 10 inner)",
          near_tol(blk[b2 + REC_COS_O] as f64, cos(radians(30.0)), 1e-6)
          && near_tol(blk[b2 + REC_COS_I] as f64, cos(radians(10.0)), 1e-6));
    check("cull: rec2 spot_dir = -Z",
          near(blk[b2 + REC_SPOT] as f64, 0.0)
          && near(blk[b2 + REC_SPOT + 1] as f64, 0.0)
          && near(blk[b2 + REC_SPOT + 2] as f64, -1.0));
}

fn part1_budget() {
    let vp = test_vp();
    scene::clear();
    // A directional light plus 10 in-frustum point lights (a row at
    // z = 1.5, x in [-0.45, 0.45], range 1 each — every sphere overlaps
    // the frustum). Budget 8 keeps the sun + the earliest 7 points;
    // the drop is deterministic (slot order) and repeatable (two builds
    // byte-identical). The over-budget warning goes to stderr via
    // engine::log — stdout stays deterministic.
    var l_dir = scene::Light { .. };
    l_dir.kind = scene::LIGHT_DIRECTIONAL;
    let dir = scene::entity_new();
    var t_dir = scene::Transform { .. };
    scene::transform_set(dir, t_dir);
    scene::light_set(dir, l_dir);
    var i: i64 = 0;
    while i < 10 {
        var lp = scene::Light { .. };
        lp.kind = scene::LIGHT_POINT;
        lp.range = 1.0;
        add_light(vec3<f64> { -0.45 + 0.1 * (i as f64), 0.0, 1.5 }, lp);
        i += 1;
    }
    let blk = scene::light_list_build(vp, BUDGET);
    check("budget: count == budget", blk[0] == BUDGET);
    // Records 1..7 are the first 7 point lights in slot order.
    var order_ok = true;
    var k: i64 = 0;
    while k < 7 {
        let b = rec_base(1 + k);
        let want_x = -0.45 + 0.1 * (k as f64);
        order_ok = order_ok && blk[b + REC_KIND] == 1.0
                   && near_tol(blk[b + REC_POS], want_x, 1e-6);
        k += 1;
    }
    check("budget: directional first, then points in slot order", order_ok);
    // Determinism: a second build over the same scene is identical.
    let blk2 = scene::light_list_build(vp, BUDGET);
    var same = blk.len == blk2.len;
    var j: i64 = 0;
    while same && j < blk.len {
        same = blk[j] == blk2[j];
        j += 1;
    }
    check("budget: two builds byte-identical", same);
    // A budget of 0 keeps nothing (not even the sun) without crashing.
    let empty = scene::light_list_build(vp, 0);
    check("budget: zero budget -> count 0, full-size blk",
          empty[0] == 0.0 && empty.len == REC_OFF);
}

// --- part 2: the golden draw -------------------------------------------------

fn main() {
    // Part 1 first — pure, environment-independent, and it must hold
    // everywhere (a failure here exits 1 even on a Vulkan-less machine,
    // where the GPU half below would otherwise skip).
    part1_culling();
    part1_budget();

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
    var fmt_ok = fmt == FMT_R8G8B8A8_UNORM || fmt == FMT_R8G8B8A8_SRGB
              || fmt == FMT_B8G8R8A8_UNORM || fmt == FMT_B8G8R8A8_SRGB;
    check("swapchain format supported", fmt_ok);

    // --- scene: one unit sphere, scale 0.7 at the origin; one white
    // point light at (0,0,1.5), intensity 2, range 5 — the brightest
    // interior pixel lands ~0.96 linear (diffuse ~ albedo), the same
    // sanity shape as 97's white sphere.
    var verts = sphere_mesh_verts();
    var idx = sphere_mesh_indices();
    let vc = (STACKS + 1) * (SLOTS + 1);
    let ntri = idx.len / 3;
    let mesh = assets::mesh_upload(d.handle, verts, vc, idx, idx.len);
    check("mesh upload", mesh.handle != 0);
    check("mesh upload waited", assets::mesh_wait(mesh));

    // D32_SFLOAT depth attachment (97's): the mesh pass draws both
    // sides with no culling, so without depth the rear triangles
    // overwrite the lit front on a closed sphere.
    var rp = render::render_pass_create(d, fmt, 126);
    check("render pass", rp.handle != 0);
    var pipe = render::mesh_pipeline_lights(d, rp);
    check("mesh lights pipeline", pipe.handle != 0);
    var rb = render::readback_create(d, sc, info.width, info.height);
    check("readback", rb.handle != 0);

    // Framebuffer for the image begin_frame hands back.
    var fbh: u64[>..] = [];
    var i:   i32      = 0;
    while i < info.image_count {
        var fb = render::framebuffer_create(d, rp, sc, i);
        if fb.handle != 0 { fbh.push(fb.handle); }
        i = i + 1;
    }
    check("framebuffers", fbh.len == info.image_count);

    // --- material + frame blocks (render_bindings' reflected layouts) --
    // Material: white albedo, metallic 0, roughness 1 (97's sanity
    // sphere — the light-list loop's lcol carries the intensity).
    var mat_white: f32[16] = [1.0, 1.0, 1.0, 1.0,
                              0.0, 1.0,
                              0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
                              1.0, 1.0, 0.0, 0.0];
    // Frame (the reflected 192-byte std140 layout): view@0..15,
    // proj@16..31, cam_pos@40. light_dir/light_color stay zero — the
    // PBR_LIGHTS variant never reads them (the light list replaces
    // them); cam_pos anchors the shader's P = cam_pos - vdir.
    let eye = vec3<f64> { 0.0, 0.0, 3.0 };
    let view = look_at(eye, vec3<f64> { 0.0, 0.0, 0.0 },
                       vec3<f64> { 0.0, 1.0, 0.0 });
    let proj = perspective(FOV, (W as f64) / H, 0.1, 100.0);
    var frame: f32[48] = [0.0; 48];
    let vf = mat4_f32(view);
    let pf = mat4_f32(proj);
    var k: i64 = 0;
    while k < 16 { frame[k] = vf[k]; frame[k + 16] = pf[k]; k += 1; }
    frame[40] = 0.0; frame[41] = 0.0; frame[42] = 3.0; // cam_pos

    // The light block comes from the REAL builder over a scene with the
    // light entity — the golden pins builder + C pool copy + shader
    // loop together.
    scene::clear();
    var l_gold = scene::Light { .. };
    l_gold.kind = scene::LIGHT_POINT;
    l_gold.color = vec3<f64> { 1.0, 1.0, 1.0 };
    l_gold.intensity = 2.0;
    l_gold.range = 5.0;
    add_light(vec3<f64> { 0.0, 0.0, 1.5 }, l_gold);
    let vp = mul(proj, view);
    let lights = scene::light_list_build(vp, BUDGET);
    check("lights block: full size", lights.len == 544 / 4);
    check("lights blk: one light", lights[0] == 1.0);

    // World matrix: scale 0.7 at the origin (column-major product).
    let w_sphere = scale(vec3<f64> { 0.7, 0.7, 0.7 });
    let wsf = mat4_f32(w_sphere);

    // Unproject rays through the f32-rounded view·proj the GPU got.
    let inv_vp = inverse(mul(f32x16_to_mat4(pf), f32x16_to_mat4(vf)));

    // CPU ray-trace geometry + conservative bounding sphere.
    let sph_wpos, sph_wnrm, sph_maxdist = world_verts_norms(verts, vc, wsf);
    let sph_center = xyz(f32x16_to_mat4(wsf)[3]);
    let sph_bounds = geometry::sphere_new(sph_center, sph_maxdist + BOUNDS_EPS);

    // All texture/sampler slots: handle 0 = the pipeline's fallbacks
    // (white / flat-normal, identity under glTF multiplication).
    var tex0:  u64[>..] = [0, 0, 0, 0, 0];
    var samp0: u64[>..] = [0, 0, 0, 0, 0];

    // --- one frame ---------------------------------------------------------
    let fidx = render::begin_frame(sc, 1000000000);
    check("begin_frame", fidx >= 0);
    var fb = render::Framebuffer { handle: fbh[fidx as i32], error: [] };
    // Black clear (97's): encodes identically under every format
    // interpretation. Depth clears to 1.0 (the pass's loadOp).
    render::begin_pass(sc, rp, fb, 0, 0, info.width as u32,
                       info.height as u32, 0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(pipe);
    check("draw sphere", render::draw_mesh(sc, pipe, mesh.handle,
          mat_white, frame, tex0, samp0, wsf, lights) == 0);
    render::end_pass(sc);
    render::readback_record(rb, sc, fidx as i32);
    check("end_frame", render::end_frame(sc, fidx) == 0);
    check("wait_idle", render::wait_idle(sc, 1000000000) == 0);

    // --- readback ----------------------------------------------------------
    var gpu: u8[>..] = [];
    gpu.resize(W * H * 4, 0);
    let got = render::readback_read(rb, gpu);
    check("readback size", got == W * H * 4);

    // --- CPU reference render ----------------------------------------------
    var exp: u8[>..] = [];
    exp.resize(W * H * 4, 0);
    var hitmask: u8[>..] = [];
    hitmask.resize(W * H, 0);

    let cam_pos = eye;
    let alb_white = vec3<f64> { 1.0, 1.0, 1.0 };

    var py: i64 = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let pidx = py * W + px;
            let o = pidx * 4;
            // Pixel-center NDC (97's): Vulkan's NDC y grows with the
            // framebuffer row; z ∈ {0, 1} for the ZO projection.
            let x_ndc = 2.0 * (px + 0.5) / W - 1.0;
            let y_ndc = 2.0 * (py + 0.5) / H - 1.0;
            let near_pt = transform_point(inv_vp, vec3<f64> { x_ndc, y_ndc, 0.0 });
            let far_pt = transform_point(inv_vp, vec3<f64> { x_ndc, y_ndc, 1.0 });
            let ray = geometry::ray_new(near_pt, normalize(far_pt - near_pt));

            var hit = false;
            var best_t = 0.0;
            var bnx = 0.0;
            var bny = 0.0;
            var bnz = 0.0;
            let tb, thit = geometry::ray_hit_sphere(ray, sph_bounds);
            if thit {
                let st, snx, sny, snz, sok =
                    trace_sphere(ray, sph_wpos, sph_wnrm, idx, ntri);
                if sok {
                    hit = true;
                    best_t = st;
                    bnx = snx; bny = sny; bnz = snz;
                }
            }

            if hit {
                hitmask[pidx] = 1;
                let P = geometry::ray_at(ray, best_t);
                let c = shade_lit(lights, P, cam_pos,
                                  vec3<f64> { bnx, bny, bnz },
                                  alb_white, 0.0, 1.0);
                let pxb = encode_px(fmt, c.x, c.y, c.z, 1.0);
                exp[o] = pxb[0];
                exp[o + 1] = pxb[1];
                exp[o + 2] = pxb[2];
                exp[o + 3] = pxb[3];
            } else {
                let pxb = encode_px(fmt, 0.0, 0.0, 0.0, 1.0);
                exp[o] = pxb[0];
                exp[o + 1] = pxb[1];
                exp[o + 2] = pxb[2];
                exp[o + 3] = pxb[3];
            }
            px += 1;
        }
        py += 1;
    }

    // --- golden compare (interior pixels only) + sanity --------------------
    // Interior = the reference hit here and all 8 neighbors hit (97's):
    // excludes the silhouette/coverage edge where rasterization and
    // ray-tracing coverage can differ by a pixel.
    var maxd:        i64 = 0;
    var sumd:        f64 = 0.0;
    var ninterior:   i64 = 0;
    var sanity_best: i64 = -1; // brightest interior pixel
    py = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let pidx = py * W + px;
            var interior = hitmask[pidx] != 0;
            if interior {
                var dy: i64 = -1;
                while dy <= 1 {
                    var dx: i64 = -1;
                    while dx <= 1 {
                        if dx != 0 || dy != 0 {
                            let ny = py + dy;
                            let nx = px + dx;
                            if ny < 0 || ny >= H || nx < 0 || nx >= W
                                    || hitmask[ny * W + nx] == 0 {
                                interior = false;
                            }
                        }
                        dx += 1;
                    }
                    dy += 1;
                }
            }
            if interior {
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
                let g0 = gpu[o] as i64;
                let g1 = gpu[o + 1] as i64;
                let g2 = gpu[o + 2] as i64;
                let m = max(g0, max(g1, g2));
                if m > sanity_best { sanity_best = m; }
            }
            px += 1;
        }
        py += 1;
    }
    check("golden: interior pixels compared", ninterior > 0);
    check("golden: max channel diff <= 6", maxd <= TOL_MAX);
    var mean = 0.0;
    if ninterior > 0 { mean = sumd / (ninterior * 3.0); }
    check("golden: mean channel diff <= 1.5", mean <= TOL_MEAN);

    // Sanity: the white sphere's brightest interior pixel is lit under
    // the point light (PLAN M2-T1's "draw still correct").
    check("sanity: sphere lit by the light list", sanity_best >= SANITY_MIN);

    // --- teardown: render objects first, then the engine -------------------
    render::readback_destroy(rb);
    var i2: i64 = 0;
    while i2 < fbh.len {
        var fb2 = render::Framebuffer { handle: fbh[i2], error: [] };
        render::framebuffer_destroy(fb2);
        i2 += 1;
    }
    render::pipeline_destroy(pipe);
    render::render_pass_destroy(rp);
    assets::mesh_destroy(mesh);
    render::swapchain_destroy(sc);
    render::surface_destroy(hs);
    render::shutdown(d);
    print("lights ok");
}
