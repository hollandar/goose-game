// M1-T7 unit: the PBR golden sphere (R-REN-3, PLAN M1-T7 / M1-T7-R).
//
// Two spheres drawn through the real mesh path (eng_render_pipeline_mesh
// + eng_render_draw_mesh, per-draw descriptor sets, a D32_SFLOAT depth
// attachment) against a CPU reference that ray-traces the SAME f32
// mesh triangles the GPU rasterizes (issue #1 P2s / PLAN M1-T7-R
// step 3):
//   * golden:  albedo (0.75, 0.25, 0.2), metallic 0, roughness 0.45 —
//              compared against the reference within a perceptual
//              threshold (max 6/255 per channel, mean 1.5), on INTERIOR
//              pixels only (a hit whose 8 neighbors all hit — the
//              silhouette/coverage edge is excluded), format-aware via
//              sc.format (the readback is raw bytes in the swapchain's
//              channel order + encoding).
//   * sanity:  white albedo, roughness 1 under a white (PI-scaled so
//              diffuse ~ albedo) directional light — the PLAN's
//              "white-albedo sphere ≈ albedo within tolerance at
//              roughness 1". Encoding-agnostic: the brightest pixel in
//              the white sphere's interior must stay bright under both
//              UNORM and sRGB storage (>= 235/255).
//
// The reference mirrors the GPU pipeline end to end:
//   * rays are unprojected through the f32-rounded view·proj the GPU
//     actually received (inv = inverse(mul(proj, view)), per-pixel NDC
//     x = 2(px+.5)/W − 1, y = 2(py+.5)/H − 1 — Vulkan's NDC y grows
//     with the framebuffer row — z ∈ {0, 1} for the ZO projection,
//     transform_point at each);
//   * vertices/normals come from the same f32 sphere_mesh_verts/indices,
//     world-transformed with the f32-rounded world matrices; normals go
//     through transpose(inverse(W3)) (the shader's cofactor inverse-
//     transpose) and are interpolated with the hit's 3D barycentric
//     coords, then renormalized (fragMain's normalize(i.nrm));
//   * shading is the same Cook-Torrance GGX, specular carrying the
//     Fresnel factor (ks = F·D·V).
// A conservative bounding-sphere prefilter (geometry::ray_hit_sphere,
// radius = max world-vertex distance + ε) skips the triangle loop for
// rays that miss; Möller–Trumbore then finds the nearest hit.
//
// All texture slots bind handle 0 (the pipeline's fallbacks: white /
// flat-normal 1x1), so glTF multiplication is the identity and the
// reference needs no texture sampling. The light is exactly behind the
// camera ((0,0,1) toward the light, camera at +z) so the sanity
// sphere's center faces light + camera head-on.
//
// GPU half runs only where a device exists (parity pattern of
// 20_render_device/70_texture): lavapipe on CI, llvmpipe locally, real
// GPUs on sign-off machines. Machines without one print a visible
// "SKIP <reason>" line (exit 0); run_tests.py reports a leading SKIP as
// a skip without comparing expected.txt. On a working device the run
// prints exactly the expected.txt line.
import engine from "../../..";
import engine.render;
import engine.assets;
import engine.geometry;
import mat;
import vec; // dot/cross/normalize/length/xyz
import math; // sqrt/pow/sin/cos/tan/PI (std has no transcendentals)
import std;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

// PI comes from math (imported above); FOV = 50 degrees.
const FOV:    f64 = 0.8726646259971648;
const STACKS: i64 = 32;
const SLOTS:  i64 = 32;
// Perceptual thresholds for the golden comparison (encoded byte space):
// f32 GPU math + hardware transcendentals vs the f64 reference, plus
// sphere faceting (32x32) — both are sub-LSB in the interior.
const TOL_MAX:  i64 = 6;
const TOL_MEAN: f64 = 1.5;
// Sanity floor for the white sphere's brightest interior pixel (both
// encodings of ~0.97 linear land >= 245; 235 leaves headroom).
const SANITY_MIN: i64 = 235;
// Bounding-sphere prefilter slack over the max world-vertex distance.
const BOUNDS_EPS: f64 = 1e-3;

// VkFormat values (vulkan_core.h) — the formats the swapchain
// preference can hand back. Anything else fails loudly (the readback
// byte order + encoding depend on it).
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

// One linear RGBA -> the swapchain's byte order + encoding (returns the
// 4 bytes; the caller stores them — no mutable-slice parameters).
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
// fragMain (Smith height-correlated visibility, Schlick Fresnel,
// energy-conserving diffuse). f64; the GPU runs the same math in f32.
// The specular lobe carries the Fresnel factor (ks = F·D·V, issue #1
// P2) — a constant f0 would underestimate grazing specular.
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
// order std140/Slang expect.
fn mat4_f32(m: vec4<f64>[4]) -> f32[16] {
    return [m[0].x as f32, m[0].y as f32, m[0].z as f32, m[0].w as f32,
            m[1].x as f32, m[1].y as f32, m[1].z as f32, m[1].w as f32,
            m[2].x as f32, m[2].y as f32, m[2].z as f32, m[2].w as f32,
            m[3].x as f32, m[3].y as f32, m[3].z as f32, m[3].w as f32];
}

// The inverse of mat4_f32: the 16 column-major floats back into a
// column-major mat4 (widened to f64 for the reference's math). Used to
// recover exactly the f32-rounded view/proj/world the GPU received.
fn f32x16_to_mat4(a: const f32[:]) -> vec4<f64>[4] {
    return [vec4<f64> { a[0], a[1], a[2], a[3] },
            vec4<f64> { a[4], a[5], a[6], a[7] },
            vec4<f64> { a[8], a[9], a[10], a[11] },
            vec4<f64> { a[12], a[13], a[14], a[15] }];
}

// Unit UV sphere in the engine's 48-byte interleaved format
// {pos:3, nrm:3, tan:4, uv:2}: analytic normals, tangents along +theta
// (perpendicular to the normal everywhere, handedness w = +1), UV in
// [0,1]^2. Poles duplicate vertices (degenerate tris there — the
// rasterizer drops them; cull is none anyway).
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

// World-transform one sphere's vertices for the CPU ray-tracer:
// positions through the f32-rounded world matrix, normals through its
// inverse-transpose 3x3 (the shader's normalToWorld cofactor identity,
// here the exact transpose(inverse(W3)) — equal up to a positive scale
// that normalize cancels), each vertex normal normalized as the vertex
// shader does. Also returns the max world-vertex distance from the
// sphere's world center (for the conservative bounding-sphere
// prefilter). Returns (world positions, world normals, max distance).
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

// Möller–Trumbore nearest hit over one sphere's triangles (world-space
// positions wpos, world normals wnrm, shared index buffer idx). Returns
// the nearest forward hit's t plus the 3D-barycentric-interpolated,
// renormalized world normal there (fragMain's normalize(i.nrm)), and
// whether anything was hit. Winding is irrelevant (cull is none — both
// sides hit, depth picks the front); degenerate pole tris and rays
// parallel to a triangle are skipped.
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
    var fmt_ok = fmt == FMT_R8G8B8A8_UNORM || fmt == FMT_R8G8B8A8_SRGB
              || fmt == FMT_B8G8R8A8_UNORM || fmt == FMT_B8G8R8A8_SRGB;
    check("swapchain format supported", fmt_ok);

    // --- scene: two unit spheres, scale 0.7, centers (-/+ 0.9, 0, 0) ----
    // Golden: albedo (0.75, 0.25, 0.2), metallic 0, roughness 0.45.
    // Sanity: white albedo, roughness 1 (PLAN's check). Light behind
    // the camera, PI-scaled white so diffuse ~ albedo at the center.
    var verts = sphere_mesh_verts();
    var idx = sphere_mesh_indices();
    let vc = (STACKS + 1) * (SLOTS + 1);
    let ntri = idx.len / 3;
    let mesh = assets::mesh_upload(d.handle, verts, vc, idx, idx.len);
    check("mesh upload", mesh.handle != 0);
    check("mesh upload waited", assets::mesh_wait(mesh));

    // D32_SFLOAT depth attachment (issue #1 P1 / PLAN step 3): the mesh
    // pass draws both sides with no culling, so without depth the rear
    // triangles overwrite the lit front on a closed sphere. The pass
    // clears depth (1.0) and both pipeline paths add depth test + write
    // (LESS) when the pass has a depth format.
    var rp = render::render_pass_create(d, fmt, 126);
    check("render pass", rp.handle != 0);
    var pipe = render::mesh_pipeline(d, rp, false, false);
    check("mesh pipeline", pipe.handle != 0);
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

    // --- material + frame blocks (render_bindings' reflected layout) ----
    // Material: base_color@0..3, metal_rough@4..5, emissive@8..10,
    // tiling@12..13, offset@14..15 (M1-T6's flat mirror).
    var mat_gold: f32[16] = [0.75, 0.25, 0.2, 1.0,
                             0.0, 0.45,
                             0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
                             1.0, 1.0, 0.0, 0.0];
    var mat_white: f32[16] = [1.0, 1.0, 1.0, 1.0,
                              0.0, 1.0,
                              0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
                              1.0, 1.0, 0.0, 0.0];
    // Frame (render_bindings' reflected 192-byte std140 layout):
    // view@0..15, proj@16..31, light_dir@32 (byte 128), light_color@36
    // (byte 144), cam_pos@40 (byte 160), fog@44 (byte 176 — M1-T9's
    // float4) — each vec3 occupies its own 16-byte slot; the block pads
    // to 48 floats. Fog stays zero here (density 0 = the exact no-op,
    // so the goldens are the pre-fog ones).
    let eye = vec3<f64> { 0.0, 0.0, 3.0 };
    // mat's names come into scope via `import mat`; column-major, RH,
    // ZO-depth — the Vulkan/Slang convention.
    let view = look_at(eye, vec3<f64> { 0.0, 0.0, 0.0 },
                       vec3<f64> { 0.0, 1.0, 0.0 });
    let proj = perspective(FOV, (W as f64) / H, 0.1, 100.0);
    var frame: f32[48] = [0.0; 48];
    let vf = mat4_f32(view);
    let pf = mat4_f32(proj);
    var k: i64 = 0;
    while k < 16 { frame[k] = vf[k]; frame[k + 16] = pf[k]; k += 1; }
    frame[32] = 0.0; frame[33] = 0.0; frame[34] = 1.0; // light_dir (toward light)
    frame[36] = PI; frame[37] = PI; frame[38] = PI;    // light_color
    frame[40] = 0.0; frame[41] = 0.0; frame[42] = 3.0; // cam_pos

    // World matrices: scale 0.7 then translate (column-major product).
    let w_gold = mul(translate(vec3<f64> { -0.9, 0.0, 0.0 }),
                     scale(vec3<f64> { 0.7, 0.7, 0.7 }));
    let w_white = mul(translate(vec3<f64> { 0.9, 0.0, 0.0 }),
                      scale(vec3<f64> { 0.7, 0.7, 0.7 }));
    let wgf = mat4_f32(w_gold);
    let wwf = mat4_f32(w_white);

    // Unproject rays through the f32-rounded view·proj the GPU got.
    let inv_vp = inverse(mul(f32x16_to_mat4(pf), f32x16_to_mat4(vf)));

    // CPU ray-trace geometry: world positions/normals + conservative
    // bounding spheres (max world-vertex distance + slack).
    let gold_wpos, gold_wnrm, gold_maxdist = world_verts_norms(verts, vc, wgf);
    let gold_center = xyz(f32x16_to_mat4(wgf)[3]);
    let gold_bounds = geometry::sphere_new(gold_center, gold_maxdist + BOUNDS_EPS);
    let white_wpos, white_wnrm, white_maxdist = world_verts_norms(verts, vc, wwf);
    let white_center = xyz(f32x16_to_mat4(wwf)[3]);
    let white_bounds = geometry::sphere_new(white_center, white_maxdist + BOUNDS_EPS);

    // All texture/sampler slots: handle 0 = the pipeline's fallbacks
    // (white / flat-normal, identity under glTF multiplication).
    var tex0:  u64[>..] = [0, 0, 0, 0, 0];
    var samp0: u64[>..] = [0, 0, 0, 0, 0];

    // --- one frame ---------------------------------------------------------
    let fidx = render::begin_frame(sc, 1000000000);
    check("begin_frame", fidx >= 0);
    var fb = render::Framebuffer { handle: fbh[fidx as i32], error: [] };
    // Black clear: encodes identically under every format interpretation,
    // so the reference's background needs no format reasoning. Depth
    // clears to 1.0 (the pass's loadOp).
    render::begin_pass(sc, rp, fb, 0, 0, info.width as u32,
                       info.height as u32, 0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(pipe);
    check("draw golden", render::draw_mesh(sc, pipe, mesh.handle,
          mat_gold, frame, tex0, samp0, wgf, []) == 0);
    check("draw white", render::draw_mesh(sc, pipe, mesh.handle,
          mat_white, frame, tex0, samp0, wwf, []) == 0);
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
    // Per-pixel which sphere was hit: 0 = background, 1 = gold, 2 =
    // white. Drives the interior mask and the sanity region.
    var hitmask: u8[>..] = [];
    hitmask.resize(W * H, 0);

    let light_dir = vec3<f64> { 0.0, 0.0, 1.0 };
    let light_col = vec3<f64> { PI, PI, PI };
    let cam_pos = vec3<f64> { 0.0, 0.0, 3.0 };
    let alb_gold = vec3<f64> { 0.75, 0.25, 0.2 };
    let alb_white = vec3<f64> { 1.0, 1.0, 1.0 };

    var py: i64 = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let pidx = py * W + px;
            let o = pidx * 4;
            // Pixel-center NDC. Vulkan: NDC y grows with the framebuffer
            // row (row 0 = top = -1); z ∈ {0, 1} for the ZO projection.
            let x_ndc = 2.0 * (px + 0.5) / W - 1.0;
            let y_ndc = 2.0 * (py + 0.5) / H - 1.0;
            let near_pt = transform_point(inv_vp, vec3<f64> { x_ndc, y_ndc, 0.0 });
            let far_pt = transform_point(inv_vp, vec3<f64> { x_ndc, y_ndc, 1.0 });
            let ray = geometry::ray_new(near_pt, normalize(far_pt - near_pt));

            // Nearest hit across both spheres; each triangle loop is
            // gated by its conservative bounding sphere.
            var hit = false;
            var best_t = 0.0;
            var bnx = 0.0;
            var bny = 0.0;
            var bnz = 0.0;
            var is_white = false;

            let gtb, ghit = geometry::ray_hit_sphere(ray, gold_bounds);
            if ghit {
                let gt, gnx, gny, gnz, gok = trace_sphere(ray, gold_wpos, gold_wnrm, idx, ntri);
                if gok {
                    hit = true;
                    best_t = gt;
                    bnx = gnx; bny = gny; bnz = gnz;
                    is_white = false;
                }
            }
            let wtb, whit = geometry::ray_hit_sphere(ray, white_bounds);
            if whit {
                let wt, wnx, wny, wnz, wok = trace_sphere(ray, white_wpos, white_wnrm, idx, ntri);
                if wok && (!hit || wt < best_t) {
                    hit = true;
                    best_t = wt;
                    bnx = wnx; bny = wny; bnz = wnz;
                    is_white = true;
                }
            }

            if hit {
                hitmask[pidx] = if is_white { 2 } else { 1 };
                var alb = alb_gold;
                var rough = 0.45;
                if is_white {
                    alb = alb_white;
                    rough = 1.0;
                }
                let p = geometry::ray_at(ray, best_t);
                let c = shade_ggx(vec3<f64> { bnx, bny, bnz }, cam_pos - p,
                                  light_dir, light_col, alb, 0.0, rough);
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

    // --- golden compare (interior pixels only) + sanity ---------------------
    // Interior = the reference hit here and all 8 neighbors hit, which
    // excludes the silhouette/coverage edge where rasterization and
    // ray-tracing coverage can differ by a pixel and shading is extreme.
    var maxd:        i64 = 0;
    var sumd:        f64 = 0.0;
    var ninterior:   i64 = 0;
    var sanity_best: i64 = -1; // brightest white-sphere interior pixel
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
                if hitmask[pidx] == 2 {
                    let g0 = gpu[o] as i64;
                    let g1 = gpu[o + 1] as i64;
                    let g2 = gpu[o + 2] as i64;
                    let m = max(g0, max(g1, g2));
                    if m > sanity_best { sanity_best = m; }
                }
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

    // Sanity: the white sphere's brightest interior pixel is ~albedo
    // (white) within tolerance, under any encoding (PLAN M1-T7).
    check("sanity: white sphere lit", sanity_best >= SANITY_MIN);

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
    print("pbr ok");
}
