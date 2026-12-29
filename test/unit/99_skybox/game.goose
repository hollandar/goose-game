// M1-T9 unit: the skybox background pass + distance fog (R-SKY-1/2/4,
// PLAN M1-T9). Three sequential renders through the real GPU paths
// (eng_render_pipeline_sky + eng_render_draw_sky for the sky, the M1-T7
// mesh path for geometry), each compared against a CPU reference:
//
//   * frame A — sky only, against the equirect fixture's bilinear
//     CPU twin: u wraps (REPEAT), v clamps (CLAMP_TO_EDGE), texel
//     centers at (i+0.5)/size. The fixture is uploaded UNORM (the
//     sampled values are the decoded bytes; the HDR/sRGB sky path
//     arrives with M1-T10's IBL). Every pixel is compared (the
//     full-screen triangle covers all pixel centers exactly). An
//     orientation anchor pins the v convention absolutely: the fixture
//     row 0 is the zenith (R = 0 there); under the engine's pinned NDC
//     convention (row 0 <-> ndc.y = -1, triangle.slang's golden-verified
//     trap) the top of the screen looks below the camera axis
//     (dir.y < 0 -> v > 0.5 -> R above the fixture's midpoint), the
//     bottom mirrors — so R(top) > 127 > R(bottom). NOTE: this test
//     drives the GPU with bare mat::perspective (GL-convention, y up),
//     so its image IS vertically flipped — the engine's own render
//     path uses camera::projection, which negates the y components
//     (flip_y_vulkan) so scenes render upright in Vulkan's y-down
//     framebuffer. The anchor pins the un-flipped math path, not the
//     engine's camera output.
//   * frame B — sky + two axis-aligned white quads (near z = -3, far
//     z = -20, screen-disjoint), fog density 0. The quads' reference is
//     closed-form per pixel: analytic plane hit (t = (zp - eye.z)/dir.z,
//     rect bounds), full shade_ggx (NoV varies off-axis). This proves
//     the sky does not occlude geometry — the depth-write-off
//     regression: a sky writing clip z = 0 would land depth 0.5 and
//     cull the quads (depth LESS), failing the goldens.
//   * frame C — the same scene with fog density 0.06 + fog color:
//     per-pixel reference lerp(fog, shade, exp(-density*t)). Asserts
//     both frames match their references AND the fog golden pair: the
//     far quad (t ~ 23) moves toward the fog color much more than the
//     near quad (t ~ 6).
//
// The reference mirrors the GPU end to end: rays unprojected through the
// f32-rounded inv(proj*view) the GPU received (z in {0, 1} — this
// engine's NDC depth convention, mat.goose's perspective maps near -> 0,
// far -> 1), the sky block packed by sky.goose from the same f32 values,
// the quad shade the same Cook-Torrance GGX as 97_pbr_sphere, the fog
// lerp the same exp formula as mesh_pbr.slang. Pixels near a quad edge
// are excluded from the comparison (all 8 neighbors must carry the same
// hit value — rasterization vs the analytic rect can differ by a pixel
// in the coverage band; 97's interior-mask philosophy).
//
// A CPU-only preflight (equirect_uv anchors, sky_block layout against
// the reflected tables, fog_frame_index) runs everywhere — even on a
// machine without a device, where the GPU half skips (parity pattern of
// 20_render_device/70_texture/97: a leading "SKIP <reason>" line, exit
// 0, expected.txt not compared). On a working device the run prints
// exactly the expected.txt line.
import engine from "../../..";
import engine.render;
import engine.assets;
import engine.sky;
import mat;
import vec; // dot/cross/normalize/xyz
import math; // atan2/acos/pow/sqrt/exp/floor/radians/PI
import std;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

// FOV = 50 degrees (97's); the frame-loop timeouts.
const FOV:     f64 = 0.8726646259971648;
const TIMEOUT: i64 = 1000000000;
// Perceptual thresholds for the golden comparison (encoded byte space):
// f32 GPU math + hardware transcendentals + bilinear filtering vs the
// f64 reference (97's pattern).
const TOL_MAX:  i64 = 6;
const TOL_MEAN: f64 = 1.5;

// The fog under test (frame C): color is linear, density 1/meters.
const FOG_R: f64 = 0.25;
const FOG_G: f64 = 0.35;
const FOG_B: f64 = 0.55;
const FOG_D: f64 = 0.06;

// Quad geometry (world space; the reference's closed-form hit uses the
// same constants): near quad z = -3, center x = -1.3, half-size 1; far
// quad z = -20, center x = 5, half-size 3.5. Screen-disjoint under the
// test camera (eye (0,0,3), FOV 50).
const NEAR_Z:  f64 = -3.0;
const NEAR_CX: f64 = -1.3;
const NEAR_H:  f64 = 1.0;
const FAR_Z:   f64 = -20.0;
const FAR_CX:  f64 = 5.0;
const FAR_H:   f64 = 3.5;

// VkFormat values (vulkan_core.h) — the formats the swapchain preference
// can hand back (97's set; anything else fails loudly).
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

// Cook-Torrance GGX (97's CPU twin of mesh_pbr's fragMain).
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
    let ks = f * d * vis;
    return (kd * (alb / PI) + ks) * lcol * nol;
}

// Column-major mat4 -> 16 std140 floats, and back (97's pair).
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

// f32[16] -> mat's float4x4 (columns), for sky::sky_block.
fn f32x16_to_mat4f32(a: const f32[:]) -> vec4<f32>[4] {
    return [vec4<f32> { a[0], a[1], a[2], a[3] },
            vec4<f32> { a[4], a[5], a[6], a[7] },
            vec4<f32> { a[8], a[9], a[10], a[11] },
            vec4<f32> { a[12], a[13], a[14], a[15] }];
}

// Bilinear tap of the fixture's decoded bytes (texel centers at
// (i+0.5)/size — the GPU's LINEAR-filter convention), one channel.
fn bilinear(px: const u8[:], w: i64, h: i64, xa: i64, xb: i64,
            ya: i64, yb: i64, fx: f64, fy: f64, ch: i64) -> f64 {
    let t00 = px[(ya * w + xa) * 4 + ch] as f64 / 255.0;
    let t10 = px[(ya * w + xb) * 4 + ch] as f64 / 255.0;
    let t01 = px[(yb * w + xa) * 4 + ch] as f64 / 255.0;
    let t11 = px[(yb * w + xb) * 4 + ch] as f64 / 255.0;
    let a = t00 + (t10 - t00) * fx;
    let b = t01 + (t11 - t01) * fx;
    return a + (b - a) * fy;
}

// The equirect fixture sampled the way the GPU's sampler does it:
// u wraps (REPEAT), v clamps (CLAMP_TO_EDGE). Returns linear 0..1.
fn sample_sky(px: const u8[:], w: i64, h: i64, u: f64, v: f64) -> vec3<f64> {
    let uf = u - floor(u);
    let tx = uf * w - 0.5;
    let x0 = floor(tx);
    let fx = tx - x0;
    let xa = (x0 - w * floor(x0 / w)) as i64;
    let xb = ((x0 + 1.0) - w * floor((x0 + 1.0) / w)) as i64;
    let vf = clamp(v, 0.0, 1.0);
    let ty = vf * h - 0.5;
    let y0 = floor(ty);
    let fy = ty - y0;
    let ya = clamp(y0, 0.0, h - 1) as i64;
    let yb = clamp(y0 + 1.0, 0.0, h - 1) as i64;
    return vec3<f64> {
        bilinear(px, w, h, xa, xb, ya, yb, fx, fy, 0),
        bilinear(px, w, h, xa, xb, ya, yb, fx, fy, 1),
        bilinear(px, w, h, xa, xb, ya, yb, fx, fy, 2),
    };
}

// Closed-form axis-aligned quad hit: the plane z = zp, the rect
// [cx -/+ hx] x [cy -/+ hy]. Returns the distance along the normalized
// ray from `o` (the camera position) and whether it hit.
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
// same hit value (quad interiors, clean sky) — the coverage-ambiguity
// band around quad edges drops out (see the header).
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

// The mesh_pbr frame block without fog (97's layout: view@0, proj@16,
// light_dir@32, light_color@36, cam_pos@40; fog@44 stays 0).
fn base_frame(vf: const f32[:], pf: const f32[:]) -> f32[48] {
    var frame: f32[48] = [0.0; 48];
    var k:     i64     = 0;
    while k < 16 { frame[k] = vf[k]; frame[k + 16] = pf[k]; k += 1; }
    frame[32] = 0.0; frame[33] = 0.0; frame[34] = 1.0; // light_dir
    frame[36] = PI; frame[37] = PI; frame[38] = PI;    // light_color
    frame[40] = 0.0; frame[41] = 0.0; frame[42] = 3.0; // cam_pos
    return frame;
}

// One unit quad in the engine's 48-byte interleaved format
// {pos3, nrm3, tan4, uv2}: corners (+/-1, +/-1, 0), normal +z, tangent
// +x (handedness 1), zero UVs (the mesh pipeline's texture slots bind
// handle 0 — the fallbacks are identities under glTF multiplication).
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

// The equirect fixture (tools/gen_sky_fixture.py): 64x32 RGBA8, row 0 =
// zenith, R = vertical gradient, G = horizontal gradient, B = 128.
const SKY_EQ: const u8[:] = embed_file("../../../test/fixtures/sky_equirect.png");

fn main() {
    // --- CPU-only preflight (runs everywhere, GPU or not) -----------------
    // The pinned equirect convention (sky.goose's equirect_uv — the
    // shader and this test's reference mirror it): zenith v = 0, nadir
    // v = 1, +x -> u 0.5, +z -> u 0.75.
    let uv_zen = sky::equirect_uv(vec3<f32> { 0.0, 1.0, 0.0 });
    check("equirect_uv: zenith v = 0", uv_zen.y < 1e-6);
    let uv_nad = sky::equirect_uv(vec3<f32> { 0.0, -1.0, 0.0 });
    check("equirect_uv: nadir v = 1", uv_nad.y > 1.0 - 1e-6);
    let uv_px = sky::equirect_uv(vec3<f32> { 1.0, 0.0, 0.0 });
    check("equirect_uv: +x -> u 0.5", abs(uv_px.x - 0.5) < 1e-6);
    let uv_pz = sky::equirect_uv(vec3<f32> { 0.0, 0.0, 1.0 });
    check("equirect_uv: +z -> u 0.75", abs(uv_pz.x - 0.75) < 1e-6);

    // sky_block's layout against the reflected tables (the packer is the
    // single source of truth — pin it here, not per-test): 40 floats,
    // cam_pos @32, rotation columns @16..31, params.x @36, params.y @37.
    let ident: vec4<f32>[4] = [vec4<f32> { 1.0, 0.0, 0.0, 0.0 },
                               vec4<f32> { 0.0, 1.0, 0.0, 0.0 },
                               vec4<f32> { 0.0, 0.0, 1.0, 0.0 },
                               vec4<f32> { 0.0, 0.0, 0.0, 1.0 }];
    var envt = sky::environment_new();
    envt.intensity = 2.5;
    envt.cubemap = true;
    envt.yaw = radians(90.0) as f32;
    let blk = sky::sky_block(ident, vec3<f32> { 1.0, 2.0, 3.0 }, envt);
    check("sky_block: 40 floats", blk.len == 40);
    check("sky_block: cam_pos @32", blk[32] == 1.0 && blk[33] == 2.0
                                  && blk[34] == 3.0);
    // yaw 90deg: Ry * (0,0,1) = (1,0,0) — rotation column 2 @ blk[24..26].
    check("sky_block: rotation col2 = Ry*(0,0,1)", blk[24] > 0.99
          && abs(blk[25]) < 1e-6 && abs(blk[26]) < 1e-6);
    check("sky_block: params.x = intensity", blk[36] == 2.5);
    check("sky_block: params.y = cubemap flag", blk[37] == 1.0);
    check("fog_frame_index = 44", sky::fog_frame_index() == 44);
    let fp0 = sky::pack_fog(sky::fog_new());
    check("pack_fog: density 0 = identity", fp0[0] == 0.0 && fp0[3] == 0.0);

    // R-SKY-2's three exposed sky parameters: rotation (yaw/pitch/roll,
    // pinned above via sky_block's rotation columns), intensity/exposure
    // (params.x above), and the reflection-blur amount. blur round-trips
    // through the singleton — the environment-level control point. (The
    // per-surface blur mechanism is the material roughness selecting a mip
    // on the prefiltered cube, R-REN-5; the global-bias consumption is a
    // recorded follow-up, REQUIREMENTS §18.13.)
    let env_save = sky::environment();
    check("environment_new: blur defaults 0", sky::environment_new().blur == 0.0);
    var envb = sky::environment_new();
    envb.blur = 0.375;
    sky::set_environment(envb);
    check("blur round-trips", sky::environment().blur == 0.375);
    sky::set_environment(env_save);   // restore the singleton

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

    // The fixture: decode (CPU) -> upload UNORM, no mips (LOD always 0)
    // -> wait. Sampler: LINEAR both, u REPEAT / v CLAMP_TO_EDGE.
    let img = assets::image_load_mem(SKY_EQ);
    check("fixture decode", img.handle != 0);
    let fpx = assets::image_pixels(img);
    let FW = img.width as i64;
    let FH = img.height as i64;
    check("fixture size", FW == 64 && FH == 32);
    let tex = assets::texture_upload(d.handle, img, false, false);
    check("texture upload", tex.handle != 0);
    check("texture upload waited", assets::texture_wait(tex));
    let samp = assets::sampler_create(d.handle, assets::FILTER_LINEAR,
                                      assets::FILTER_LINEAR,
                                      assets::WRAP_REPEAT,
                                      assets::WRAP_CLAMP_TO_EDGE, 1);
    check("sampler create", samp != 0);

    // D32_SFLOAT depth pass (97's): the sky draws with depth test +
    // write off; the mesh path keeps its depth test + write (LESS).
    var rp = render::render_pass_create(d, fmt, 126);
    check("render pass", rp.handle != 0);
    var mpipe = render::mesh_pipeline(d, rp, false, false);
    check("mesh pipeline", mpipe.handle != 0);
    var spipe = render::sky_pipeline(d, rp);
    check("sky pipeline", spipe.handle != 0);
    var rbA = render::readback_create(d, sc, info.width, info.height);
    var rbB = render::readback_create(d, sc, info.width, info.height);
    var rbC = render::readback_create(d, sc, info.width, info.height);
    check("readbacks", rbA.handle != 0 && rbB.handle != 0 && rbC.handle != 0);

    var fbh: u64[>..] = [];
    var i:   i32      = 0;
    while i < info.image_count {
        var fb = render::framebuffer_create(d, rp, sc, i);
        if fb.handle != 0 { fbh.push(fb.handle); }
        i = i + 1;
    }
    check("framebuffers", fbh.len == info.image_count);

    // The quad mesh (one unit quad; the two draws differ by world matrix).
    var qverts = quad_mesh_verts();
    var qidx: u32[6] = [0, 1, 2, 0, 2, 3];
    let qmesh = assets::mesh_upload(d.handle, qverts, 4, qidx, 6);
    check("quad mesh upload", qmesh.handle != 0);
    check("quad mesh waited", assets::mesh_wait(qmesh));

    // --- environment + fog singletons (sky.goose) --------------------------
    var env = sky::environment_new();
    env.tex = tex.handle;
    env.samp = samp;
    sky::set_environment(env);
    let env_back = sky::environment();
    check("env roundtrip", env_back.tex == tex.handle && env_back.samp == samp
          && env_back.intensity == 1.0 && !env_back.cubemap);
    sky::set_fog(sky::Fog { color: vec3<f32> { FOG_R as f32, FOG_G as f32,
                                                FOG_B as f32 },
                            density: FOG_D as f32 });
    let fog_back = sky::fog();
    check("fog roundtrip", fog_back.density == FOG_D as f32);

    // --- camera + matrices (97's convention, verbatim) ---------------------
    // eye (0,0,3) looking at the origin; mat's names come into scope via
    // `import mat`; column-major, RH, ZO-depth — the Vulkan/Slang
    // convention. NDC depth: near -> 0, far -> 1 (mat.goose's
    // perspective; 97 unprojects z in {0, 1}).
    let eye = vec3<f64> { 0.0, 0.0, 3.0 };
    let view = look_at(eye, vec3<f64> { 0.0, 0.0, 0.0 },
                       vec3<f64> { 0.0, 1.0, 0.0 });
    let proj = perspective(FOV, (W as f64) / H, 0.1, 100.0);
    let vf = mat4_f32(view);
    let pf = mat4_f32(proj);
    let inv_vp = inverse(mul(f32x16_to_mat4(pf), f32x16_to_mat4(vf)));
    // The exact f32 values the GPU received, and the f64 view of them
    // the reference unprojects through (97's pattern).
    let invvp_f32 = mat4_f32(inv_vp);
    let inv_vp_ref = f32x16_to_mat4(invvp_f32);

    // The sky block: packed by sky.goose from the same f32 values.
    let sky_blk = sky::sky_block(f32x16_to_mat4f32(invvp_f32),
                                 vec3<f32> { 0.0, 0.0, 3.0 },
                                 sky::environment());
    check("sky block size", sky_blk.len * 4
          == render_bindings::SKYBOX_DEFAULT_SKY_UNIFORMS_SIZE);
    // draw_sky handle lists: (equirect, cubemap) — the cubemap slot is
    // 0 (the pipeline fallback) until M1-T10's cubemap import.
    var sky_tex:  u64[>..] = [env_back.tex, 0];
    var sky_samp: u64[>..] = [env_back.samp, 0];

    // Mesh material (white, roughness 1) + frame blocks (fog off/on).
    var mat_white: f32[16] = [1.0, 1.0, 1.0, 1.0,
                              0.0, 1.0,
                              0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
                              1.0, 1.0, 0.0, 0.0];
    var frame0 = base_frame(vf, pf);
    var frameF = base_frame(vf, pf);
    let fp = sky::pack_fog(sky::fog());
    let fi = sky::fog_frame_index();
    frameF[fi] = fp[0];
    frameF[fi + 1] = fp[1];
    frameF[fi + 2] = fp[2];
    frameF[fi + 3] = fp[3];

    // World matrices: near = translate only (half-size 1); far =
    // translate * scale(3.5, 3.5, 1) (the normal +z survives the
    // inverse-transpose: the z scale is 1).
    let w_near = translate(vec3<f64> { NEAR_CX, 0.0, NEAR_Z });
    let w_far = mul(translate(vec3<f64> { FAR_CX, 0.0, FAR_Z }),
                    scale(vec3<f64> { FAR_H, FAR_H, 1.0 }));
    let wnf = mat4_f32(w_near);
    let wff = mat4_f32(w_far);

    // All mesh texture/sampler slots: handle 0 = the pipeline fallbacks.
    var tex0:  u64[>..] = [0, 0, 0, 0, 0];
    var samp0: u64[>..] = [0, 0, 0, 0, 0];

    // --- frame A: sky only --------------------------------------------------
    let fa = render::begin_frame(sc, TIMEOUT);
    check("A begin_frame", fa >= 0);
    var fbA = render::Framebuffer { handle: fbh[fa as i32], error: [] };
    render::begin_pass(sc, rp, fbA, 0, 0, info.width as u32,
                       info.height as u32, 0.0, 0.0, 0.0, 1.0);
    check("A draw_sky",
          render::draw_sky(sc, spipe, sky_blk, sky_tex, sky_samp) == 0);
    render::end_pass(sc);
    render::readback_record(rbA, sc, fa as i32);
    check("A end_frame", render::end_frame(sc, fa) == 0);
    check("A wait_idle", render::wait_idle(sc, TIMEOUT) == 0);

    // --- frame B: sky + quads, fog off --------------------------------------
    let fb_idx = render::begin_frame(sc, TIMEOUT);
    check("B begin_frame", fb_idx >= 0);
    var fbB = render::Framebuffer { handle: fbh[fb_idx as i32], error: [] };
    render::begin_pass(sc, rp, fbB, 0, 0, info.width as u32,
                       info.height as u32, 0.0, 0.0, 0.0, 1.0);
    check("B draw_sky",
          render::draw_sky(sc, spipe, sky_blk, sky_tex, sky_samp) == 0);
    render::pipeline_new_frame(mpipe);
    check("B draw near", render::draw_mesh(sc, mpipe, qmesh.handle,
          mat_white, frame0, tex0, samp0, wnf, []) == 0);
    check("B draw far", render::draw_mesh(sc, mpipe, qmesh.handle,
          mat_white, frame0, tex0, samp0, wff, []) == 0);
    render::end_pass(sc);
    render::readback_record(rbB, sc, fb_idx as i32);
    check("B end_frame", render::end_frame(sc, fb_idx) == 0);
    check("B wait_idle", render::wait_idle(sc, TIMEOUT) == 0);

    // --- frame C: sky + quads, fog on ---------------------------------------
    let fc = render::begin_frame(sc, TIMEOUT);
    check("C begin_frame", fc >= 0);
    var fbC = render::Framebuffer { handle: fbh[fc as i32], error: [] };
    render::begin_pass(sc, rp, fbC, 0, 0, info.width as u32,
                       info.height as u32, 0.0, 0.0, 0.0, 1.0);
    check("C draw_sky",
          render::draw_sky(sc, spipe, sky_blk, sky_tex, sky_samp) == 0);
    render::pipeline_new_frame(mpipe);
    check("C draw near", render::draw_mesh(sc, mpipe, qmesh.handle,
          mat_white, frameF, tex0, samp0, wnf, []) == 0);
    check("C draw far", render::draw_mesh(sc, mpipe, qmesh.handle,
          mat_white, frameF, tex0, samp0, wff, []) == 0);
    render::end_pass(sc);
    render::readback_record(rbC, sc, fc as i32);
    check("C end_frame", render::end_frame(sc, fc) == 0);
    check("C wait_idle", render::wait_idle(sc, TIMEOUT) == 0);

    // --- readbacks -----------------------------------------------------------
    var gpuA: u8[>..] = [];
    gpuA.resize(W * H * 4, 0);
    var gpuB: u8[>..] = [];
    gpuB.resize(W * H * 4, 0);
    var gpuC: u8[>..] = [];
    gpuC.resize(W * H * 4, 0);
    check("A readback size", render::readback_read(rbA, gpuA) == W * H * 4);
    check("B readback size", render::readback_read(rbB, gpuB) == W * H * 4);
    check("C readback size", render::readback_read(rbC, gpuC) == W * H * 4);

    // --- CPU reference for all three frames ---------------------------------
    // Per pixel: the ray through the f32-rounded inv(proj*view), the
    // equirect sample (u/v per the pinned convention), the quad hit
    // (closed-form plane + rect), the shade, the fog lerp. hitmask:
    // 0 = sky, 1 = near quad, 2 = far quad.
    var expA: u8[>..] = [];
    expA.resize(W * H * 4, 0);
    var expB: u8[>..] = [];
    expB.resize(W * H * 4, 0);
    var expC: u8[>..] = [];
    expC.resize(W * H * 4, 0);
    var hitmask: u8[>..] = [];
    hitmask.resize(W * H, 0);

    let light_dir = vec3<f64> { 0.0, 0.0, 1.0 };
    let light_col = vec3<f64> { PI, PI, PI };
    let alb_white = vec3<f64> { 1.0, 1.0, 1.0 };
    let fog_col = vec3<f64> { FOG_R, FOG_G, FOG_B };

    var py: i64 = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let pidx = py * W + px;
            let o = pidx * 4;
            // Pixel-center NDC (97's convention; row 0 <-> ndc.y = -1).
            let x_ndc = 2.0 * (px + 0.5) / W - 1.0;
            let y_ndc = 2.0 * (py + 0.5) / H - 1.0;
            let near_pt = transform_point(inv_vp_ref,
                                          vec3<f64> { x_ndc, y_ndc, 0.0 });
            let far_pt = transform_point(inv_vp_ref,
                                         vec3<f64> { x_ndc, y_ndc, 1.0 });
            let dir = normalize(far_pt - near_pt);

            // Sky (identical in all three frames — the fog is a
            // mesh_pbr frame-block feature; the sky pass is unaffected).
            let u = atan2(dir.z, dir.x) / (2.0 * PI) + 0.5;
            let v = acos(clamp(dir.y, -1.0, 1.0)) / PI;
            let sky = sample_sky(fpx, FW, FH, u, v);

            // Quads: nearest hit wins (they are screen-disjoint).
            var which: i64 = 0;
            var t = 0.0;
            var shade = vec3<f64> { 0.0, 0.0, 0.0 };
            let tn, hn = quad_hit(eye, dir, NEAR_Z, NEAR_CX, 0.0,
                                  NEAR_H, NEAR_H);
            let tf, hf = quad_hit(eye, dir, FAR_Z, FAR_CX, 0.0,
                                  FAR_H, FAR_H);
            if hn || hf {
                if hf && (!hn || tf < tn) {
                    which = 2;
                    t = tf;
                } else {
                    which = 1;
                    t = tn;
                }
                let p = eye + t * dir;
                shade = shade_ggx(vec3<f64> { 0.0, 0.0, 1.0 }, eye - p,
                                  light_dir, light_col, alb_white, 0.0, 1.0);
            }
            hitmask[pidx] = which as u8;

            // Frame A: sky everywhere.
            let pa = encode_px(fmt, sky.x, sky.y, sky.z, 1.0);
            expA[o] = pa[0];
            expA[o + 1] = pa[1];
            expA[o + 2] = pa[2];
            expA[o + 3] = pa[3];

            // Frame B: quad shade (fog density 0 = the identity).
            var cb = if which != 0 { shade } else { sky };
            let pb = encode_px(fmt, cb.x, cb.y, cb.z, 1.0);
            expB[o] = pb[0];
            expB[o + 1] = pb[1];
            expB[o + 2] = pb[2];
            expB[o + 3] = pb[3];

            // Frame C: lerp(fog, shade, exp(-density*t)).
            var cc = cb;
            if which != 0 {
                let tr = exp(-FOG_D * t);
                cc = fog_col * (1.0 - tr) + shade * tr;
            }
            let pc = encode_px(fmt, cc.x, cc.y, cc.z, 1.0);
            expC[o] = pc[0];
            expC[o + 1] = pc[1];
            expC[o + 2] = pc[2];
            expC[o + 3] = pc[3];
            px += 1;
        }
        py += 1;
    }

    // --- golden compares -----------------------------------------------------
    // Frame A: every pixel comparable (no geometry — the full-screen
    // triangle covers all pixel centers exactly).
    var maxA: i64 = 0;
    var sumA: f64 = 0.0;
    var nA:   i64 = 0;
    var maxB: i64 = 0;
    var sumB: f64 = 0.0;
    var nB:   i64 = 0;
    var nBq:  i64 = 0; // comparable quad pixels in B
    var maxC: i64 = 0;
    var sumC: f64 = 0.0;
    var nC:   i64 = 0;
    var nCq:  i64 = 0;
    py = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let o = (py * W + px) * 4;
            // Frame A: sky only on the GPU — no geometry, no coverage
            // ambiguity; EVERY pixel compares against the reference.
            // Frames B/C: the comparable() gate drops the quad-edge
            // coverage band (rasterization vs the analytic rect can
            // differ by a pixel there).
            var c: i64 = 0;
            while c < 3 {
                let gA = gpuA[o + c] as i64;
                let eA = expA[o + c] as i64;
                let dA = if gA > eA { gA - eA } else { eA - gA };
                if dA > maxA { maxA = dA; }
                sumA = sumA + dA;
                c += 1;
            }
            nA += 1;
            if comparable(hitmask, py, px, W, H) {
                c = 0;
                while c < 3 {
                    let gB = gpuB[o + c] as i64;
                    let eB = expB[o + c] as i64;
                    let dB = if gB > eB { gB - eB } else { eB - gB };
                    if dB > maxB { maxB = dB; }
                    sumB = sumB + dB;
                    let gC = gpuC[o + c] as i64;
                    let eC = expC[o + c] as i64;
                    let dC = if gC > eC { gC - eC } else { eC - gC };
                    if dC > maxC { maxC = dC; }
                    sumC = sumC + dC;
                    c += 1;
                }
                nB += 1;
                nC += 1;
                if hitmask[py * W + px] != 0 {
                    nBq += 1;
                    nCq += 1;
                }
            }
            px += 1;
        }
        py += 1;
    }
    check("A: every pixel compared", nA == W * H);
    check("A: max channel diff <= 6", maxA <= TOL_MAX);
    check("A: mean channel diff <= 1.5", sumA / (nA * 3.0) <= TOL_MEAN);
    check("B: quad pixels compared", nBq > 0);
    check("B: max channel diff <= 6", maxB <= TOL_MAX);
    check("B: mean channel diff <= 1.5", sumB / (nB * 3.0) <= TOL_MEAN);
    check("C: quad pixels compared", nCq > 0);
    check("C: max channel diff <= 6", maxC <= TOL_MAX);
    check("C: mean channel diff <= 1.5", sumC / (nC * 3.0) <= TOL_MEAN);

    // Orientation anchor (frame A, format-aware): the fixture row 0 is
    // the zenith (R = 0); under the engine's pinned NDC convention the
    // top of the screen looks below the camera axis (dir.y < 0 ->
    // v > 0.5 -> R above the midpoint), the bottom mirrors. This is
    // the bare mat::perspective (GL-convention) path — the engine's
    // camera::projection flips y for Vulkan (see the header NOTE).
    let r_idx = if fmt == FMT_B8G8R8A8_UNORM || fmt == FMT_B8G8R8A8_SRGB {
        2
    } else {
        0
    };
    let r_top = gpuA[4 * (4 * W + 64) + r_idx] as i64;
    let r_bot = gpuA[4 * (123 * W + 64) + r_idx] as i64;
    check("anchor: top row R above midpoint (v > 0.5)", r_top > 127);
    check("anchor: bottom row R below midpoint (v < 0.5)", r_bot < 128);

    // --- fog golden pair (frames B vs C) -------------------------------------
    // Mean |C - B| over the near vs far quad interiors: the far quad
    // (t ~ 23, transmittance ~0.25) moves toward the fog color much
    // more than the near one (t ~ 6, transmittance ~0.70).
    var sumN: f64 = 0.0;
    var nN:   i64 = 0;
    var sumF: f64 = 0.0;
    var nF:   i64 = 0;
    // Directional: the far quad's pixels move CLOSER to the encoded fog
    // color from B to C.
    var distB: f64 = 0.0;
    var distC: f64 = 0.0;
    let fog_px = encode_px(fmt, FOG_R, FOG_G, FOG_B, 1.0);
    let fog_enc: f64[3] = [fog_px[0], fog_px[1], fog_px[2]];
    py = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let hv = hitmask[py * W + px];
            if hv != 0 && comparable(hitmask, py, px, W, H) {
                let o = (py * W + px) * 4;
                var c:    i64 = 0;
                var dsum: f64 = 0.0;
                var db:   f64 = 0.0;
                var dc:   f64 = 0.0;
                while c < 3 {
                    let gB = gpuB[o + c] as f64;
                    let gC = gpuC[o + c] as f64;
                    let ad = if gC > gB { gC - gB } else { gB - gC };
                    dsum = dsum + ad;
                    let fe = fog_enc[c];
                    let fb = if gB > fe { gB - fe } else { fe - gB };
                    let fc = if gC > fe { gC - fe } else { fe - gC };
                    db = db + fb;
                    dc = dc + fc;
                    c += 1;
                }
                if hv == 1 {
                    sumN = sumN + dsum;
                    nN += 1;
                } else {
                    sumF = sumF + dsum;
                    nF += 1;
                    distB = distB + db;
                    distC = distC + dc;
                }
            }
            px += 1;
        }
        py += 1;
    }
    check("fog: both quad interiors sampled", nN > 0 && nF > 0);
    let meanN = sumN / (nN * 3.0);
    let meanF = sumF / (nF * 3.0);
    check("fog: far quad moved (mean diff > 20/255)", meanF > 20.0);
    check("fog: far moves > 2x near", meanF > 2.0 * meanN);
    check("fog: far quad moves toward fog color",
          distC / (nF * 3.0) < distB / (nF * 3.0));

    // --- teardown: render objects first, then the engine ---------------------
    render::readback_destroy(rbA);
    render::readback_destroy(rbB);
    render::readback_destroy(rbC);
    var i2: i64 = 0;
    while i2 < fbh.len {
        var fb2 = render::Framebuffer { handle: fbh[i2], error: [] };
        render::framebuffer_destroy(fb2);
        i2 += 1;
    }
    render::pipeline_destroy(spipe);
    render::pipeline_destroy(mpipe);
    render::render_pass_destroy(rp);
    assets::mesh_destroy(qmesh);
    assets::texture_destroy(tex);
    assets::sampler_destroy(samp);
    render::swapchain_destroy(sc);
    render::surface_destroy(hs);
    render::shutdown(d);
    print("skybox ok");
}
