// M1-T7 unit: the PBR golden sphere (R-REN-3, PLAN M1-T7).
//
// Two spheres drawn through the real mesh path (eng_render_pipeline_mesh
// + eng_render_draw_mesh, per-draw descriptor sets) against a CPU
// reference GGX renderer:
//   * golden:  albedo (0.75, 0.25, 0.2), metallic 0, roughness 0.45 —
//              every pixel compared against the reference within a
//              perceptual threshold (max 6/255 per channel, mean 1.5),
//              format-aware via sc.format (the readback is raw bytes in
//              the swapchain's channel order + encoding).
//   * sanity:  white albedo, roughness 1 under a white (PI-scaled so
//              diffuse ~ albedo) directional light — the PLAN's
//              "white-albedo sphere ≈ albedo within tolerance at
//              roughness 1". Encoding-agnostic: the brightest pixel in
//              the white sphere's screen region must stay bright under
//              both UNORM and sRGB storage (>= 235/255).
//
// All texture slots bind handle 0 (the pipeline's fallbacks: white /
// flat-normal 1x1), so glTF multiplication is the identity and the
// reference needs no texture sampling — uniform fallbacks make the
// bilinear-filter replication question moot. The light is exactly
// behind the camera ((0,0,1) toward the light, camera at +z) so the
// sanity sphere's center faces light + camera head-on.
//
// GPU half runs only where a device exists (parity pattern of
// 20_render_device/70_texture): lavapipe on CI, llvmpipe locally, real
// GPUs on sign-off machines. Machines without one skip the branch and
// print the same expected.txt.
import engine from "../../..";
import engine.render;
import engine.assets;
import engine.geometry;
import mat;
import math; // sqrt/pow/sin/cos/tan (std has no transcendentals)
import std;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

// PI comes from math (imported above); FOV = 50 degrees.
const FOV: f64 = 0.8726646259971648;
const STACKS: i64 = 32;
const SLOTS: i64 = 32;
// Perceptual thresholds for the golden comparison (encoded byte space):
// f32 GPU math + hardware transcendentals vs the f64 reference, plus
// sphere faceting (32x32) — both are sub-LSB in the interior and at
// most a couple of LSB near silhouettes.
const TOL_MAX: i64 = 6;
const TOL_MEAN: f64 = 1.5;
// Sanity floor for the white sphere's brightest pixel (both encodings
// of ~0.97 linear land >= 245; 235 leaves headroom for faceting).
const SANITY_MIN: i64 = 235;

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
    let ks = f0 * d * vis;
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
    var k: i64 = 0;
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

fn main() {
    var d = render::init(false, "");
    if d.handle == 0 {
        render::shutdown(d);
        print("pbr ok"); // no device: parity skip (see header)
        return;
    }
    var hs = render::headless_surface(d);
    var sc = render::swapchain_create(d, hs, 128, 128);
    if sc.handle == 0 || hs == 0 {
        render::surface_destroy(hs);
        render::shutdown(d);
        print("pbr ok");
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
    let mesh = assets::mesh_upload(d.handle, verts, vc, idx, idx.len);
    check("mesh upload", mesh.handle != 0);
    check("mesh upload waited", assets::mesh_wait(mesh));

    var rp = render::render_pass_create(d, fmt, 0);
    check("render pass", rp.handle != 0);
    var pipe = render::mesh_pipeline(d, rp, false);
    check("mesh pipeline", pipe.handle != 0);
    var rb = render::readback_create(d, sc, info.width, info.height);
    check("readback", rb.handle != 0);

    // Framebuffer for the image begin_frame hands back.
    var fbh: u64[>..] = [];
    var i: i32 = 0;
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
    // Frame (render_bindings' reflected 176-byte std140 layout):
    // view@0..15, proj@16..31, light_dir@32 (byte 128), light_color@36
    // (byte 144), cam_pos@40 (byte 160) — each vec3 occupies its own
    // 16-byte slot; the block pads to 44 floats.
    let eye = vec3<f64> { 0.0, 0.0, 3.0 };
    // mat's names come into scope via `import mat` (assets.goose's
    // pattern); column-major, RH, ZO-depth — the Vulkan/Slang convention.
    let view = look_at(eye, vec3<f64> { 0.0, 0.0, 0.0 },
                       vec3<f64> { 0.0, 1.0, 0.0 });
    let proj = perspective(FOV, (W as f64) / H, 0.1, 100.0);
    var frame: f32[44] = [0.0; 44];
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

    // All texture/sampler slots: handle 0 = the pipeline's fallbacks
    // (white / flat-normal, identity under glTF multiplication).
    var tex0: u64[>..] = [0, 0, 0, 0, 0];
    var samp0: u64[>..] = [0, 0, 0, 0, 0];

    // --- one frame ---------------------------------------------------------
    let fidx = render::begin_frame(sc, 1000000000);
    check("begin_frame", fidx >= 0);
    var fb = render::Framebuffer { handle: fbh[fidx as i32], error: [] };
    // Black clear: encodes identically under every format interpretation,
    // so the reference's background needs no format reasoning.
    render::begin_pass(sc, rp, fb, 0, 0, info.width as u32,
                       info.height as u32, 0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(pipe);
    check("draw golden", render::draw_mesh(sc, pipe, mesh.handle,
          mat_gold, frame, tex0, samp0, wgf) == 0);
    check("draw white", render::draw_mesh(sc, pipe, mesh.handle,
          mat_white, frame, tex0, samp0, wwf) == 0);
    render::end_pass(sc);
    render::readback_record(rb, sc, fidx as i32);
    check("end_frame", render::end_frame(sc, fidx) == 0);
    check("wait_idle", render::wait_idle(sc, 1000000000) == 0);

    // TEMP: dump the GPU image for inspection.
    if render::readback_save_ppm(rb, "/tmp/opencode/pbr_gpu.ppm") != 0 {
        print("save_ppm failed");
    }

    // --- CPU reference render + compare ------------------------------------
    var gpu: u8[>..] = [];
    gpu.resize(W * H * 4, 0);
    let got = render::readback_read(rb, gpu);
    check("readback size", got == W * H * 4);

    var exp: u8[>..] = [];
    exp.resize(W * H * 4, 0);
    let fp = 1.0 / tan(FOV * 0.5);
    let aspect = (W as f64) / H;
    // Camera basis (eye (0,0,3) -> origin, y up): forward (0,0,-1),
    // right (1,0,0), up (0,1,0) — exact for this setup.
    let fwd = vec3<f64> { 0.0, 0.0, -1.0 };
    let rgt = vec3<f64> { 1.0, 0.0, 0.0 };
    let upv = vec3<f64> { 0.0, 1.0, 0.0 };
    let light_dir = vec3<f64> { 0.0, 0.0, 1.0 };
    let light_col = vec3<f64> { PI, PI, PI };
    let alb_gold = vec3<f64> { 0.75, 0.25, 0.2 };
    let alb_white = vec3<f64> { 1.0, 1.0, 1.0 };
    var s_gold = geometry::sphere_new(vec3<f64> { -0.9, 0.0, 0.0 }, 0.7);
    var s_white = geometry::sphere_new(vec3<f64> { 0.9, 0.0, 0.0 }, 0.7);

    var maxd: i64 = 0;
    var sumd: f64 = 0.0;
    var sanity_best: i64 = -1;   // brightest white-sphere pixel (max channel)
    var sanity_o: i64 = -1;      // its byte offset
    var py: i64 = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let o = (py * W + px) * 4;
            // Vulkan: NDC y = +1 is the top row (row 0).
            let x_ndc = 2.0 * ((px as f64) + 0.5) / W - 1.0;
            let y_ndc = 1.0 - 2.0 * ((py as f64) + 0.5) / H;
            let cd = vec3<f64> { x_ndc * aspect / fp, y_ndc / fp, -1.0 };
            let ray = geometry::ray_new(eye,
                        normalize(cd.x * rgt + cd.y * upv + fwd));
            var tg, hg = geometry::ray_hit_sphere(ray, s_gold);
            var tw, hw = geometry::ray_hit_sphere(ray, s_white);
            var hit = false;
            var t = 0.0;
            var is_white = false;
            if hg && hw {
                if tg <= tw { hit = true; t = tg; }
                else { hit = true; t = tw; is_white = true; }
            } else if hg { hit = true; t = tg; }
            else if hw { hit = true; t = tw; is_white = true; }
            if !hit {
                let pxb = encode_px(fmt, 0.0, 0.0, 0.0, 1.0);
                exp[o] = pxb[0]; exp[o + 1] = pxb[1];
                exp[o + 2] = pxb[2]; exp[o + 3] = pxb[3];
            } else {
                let p = ray.origin + ray.dir * t;
                var center = vec3<f64> { -0.9, 0.0, 0.0 };
                var alb = alb_gold;
                var rough = 0.45;
                if is_white {
                    center = vec3<f64> { 0.9, 0.0, 0.0 };
                    alb = alb_white;
                    rough = 1.0;
                }
                let nrm = normalize(p - center);
                let c = shade_ggx(nrm, eye - p, light_dir, light_col,
                                  alb, 0.0, rough);
                let pxb = encode_px(fmt, c.x, c.y, c.z, 1.0);
                exp[o] = pxb[0]; exp[o + 1] = pxb[1];
                exp[o + 2] = pxb[2]; exp[o + 3] = pxb[3];
                if is_white {
                    // Brightest-pixel tracking for the sanity check —
                    // the max of the three color bytes is order-agnostic
                    // (BGRA only permutes which is where).
                    let b0 = exp[o] as i64;
                    let b1 = exp[o + 1] as i64;
                    let b2 = exp[o + 2] as i64;
                    let best = max(b0, max(b1, b2));
                    if best > sanity_best {
                        sanity_best = best;
                        sanity_o = o;
                    }
                }
            }
            px += 1;
        }
        py += 1;
    }

    // Golden: perceptual diff, every channel.
    var n = W * H * 4;
    var j: i64 = 0;
    while j < n {
        let g = gpu[j] as i64;
        let e = exp[j] as i64;
        let diff = if g > e { g - e } else { e - g };
        if diff > maxd { maxd = diff; }
        sumd = sumd + diff;
        j += 1;
    }
    // TEMP: where did the GPU draw anything?
    var gminx: i64 = W; var gmaxx: i64 = -1;
    var gminy: i64 = H; var gmaxy: i64 = -1;
    var g_nz: i64 = 0;
    var gy: i64 = 0;
    while gy < H {
        var gx: i64 = 0;
        while gx < W {
            let o2 = (gy * W + gx) * 4;
            if gpu[o2] > 8 || gpu[o2 + 1] > 8 || gpu[o2 + 2] > 8 {
                g_nz += 1;
                if gx < gminx { gminx = gx; }
                if gx > gmaxx { gmaxx = gx; }
                if gy < gminy { gminy = gy; }
                if gy > gmaxy { gmaxy = gy; }
            }
            gx += 1;
        }
        gy += 1;
    }
    print("nonzero px: ", g_nz, " bbox x ", gminx, "..", gmaxx,
          " y ", gminy, "..", gmaxy);
    // TEMP: diff stats for tolerance tuning.
    var probe: i64 = 0;
    while probe < 6 {
        var qpy: i64;
        var qpx: i64;
        if probe == 0 { qpy = 64; qpx = 23; }
        else if probe == 1 { qpy = 64; qpx = 105; }
        else if probe == 2 { qpy = 10; qpx = 10; }
        else if probe == 3 { qpy = 64; qpx = 64; }
        else if probe == 4 { qpy = 30; qpx = 23; }
        else { qpy = 98; qpx = 23; }
        let qo = (qpy * W + qpx) * 4;
        print("px(", qpy, ",", qpx, ") gpu=", gpu[qo], gpu[qo+1], gpu[qo+2],
              " exp=", exp[qo], exp[qo+1], exp[qo+2]);
        probe += 1;
    }
    print("stats maxd=", maxd, " mean=", sumd / n);
    var worst_o: i64 = -1;
    var worst_d: i64 = 0;
    j = 0;
    while j < n {
        let g = gpu[j] as i64;
        let e = exp[j] as i64;
        let diff = if g > e { g - e } else { e - g };
        if diff > worst_d { worst_d = diff; worst_o = j; }
        j += 1;
    }
    if worst_o >= 0 {
        print("worst px=", (worst_o / 4) / W, " ", (worst_o / 4) % W,
              " diff=", worst_d);
    }
    check("golden: max channel diff <= 6", maxd <= TOL_MAX);
    check("golden: mean channel diff <= 1.5", sumd / n <= TOL_MEAN);

    // Sanity: the white sphere's brightest pixel is ~albedo (white)
    // within tolerance, under any encoding (PLAN M1-T7).
    check("sanity: white sphere lit", sanity_best >= SANITY_MIN);
    if sanity_o >= 0 {
        var bright = true;
        var c: i64 = 0;
        while c < 3 {
            let v = if fmt == FMT_B8G8R8A8_UNORM
                      || fmt == FMT_B8G8R8A8_SRGB { gpu[sanity_o + (2 - c)] }
                    else { gpu[sanity_o + c] };
            if v < SANITY_MIN { bright = false; }
            c += 1;
        }
        check("sanity: white sphere ~ albedo", bright);
    }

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
