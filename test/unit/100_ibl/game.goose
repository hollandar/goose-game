// M1-T10 unit: image-based lighting (R-REN-4) + the cubemap plumbing.
// Five pinned behaviors, in the order the frames run:
//
//   * IDENTITY (the headline golden): the pbr_ibl pipeline with every
//     slot unbound reproduces the DEFAULT pipeline's pixels
//     byte-for-byte — the pipeline's 1x1 BLACK cube fallback is zero
//     IBL radiance, so the shader's added terms are exactly 0.0 and
//     the rest of the pipeline is the same SPIR-V modulo the #ifdef
//     block. (The native cube test pins the same identity at the C
//     level; this one pins it through the Goose wrappers.)
//   * BOUND IBL CHANGES PIXELS: a constant-WHITE cube bound at the env
//     slot adds prefiltered specular + diffuse irradiance to a
//     dielectric quad — every quad pixel brightens (the addition is
//     positive in linear space; the encode is monotone), the frame mean
//     jumps.
//   * MONOTONICITY (PLAN's "readback variance" criterion): a metallic
//     quad lit by a CHECKERBOARD cube — high-frequency content that
//     prefiltering genuinely erases — rendered at roughness 0.1 / 0.5 /
//     1.0. The reflection sharpness (luminance variance over the quad
//     interior) decreases with roughness: sharp mip-0 reflection ->
//     coarse-mip blur -> 1x1 flat. (The sky gradient fixture would NOT
//     show this: a linear gradient survives box prefiltering almost
//     exactly — bilinear of a linear ramp is the ramp — so the checker
//     is the honest test environment.)
//   * MIP BUDGET: chain byte counts are hand-computed
//     (6 * sum(face>>l)^2 * 4), and every cubemap level reads back at
//     exactly 6 * (face>>l)^2 * 4 bytes.
//   * SKY CUBEMAP vs EQUIRECT (R-SKY-1 "matching", the PLAN's
//     sky-and-IBL-share-one-source criterion): the SAME fixture
//     rendered through the sky pass's two paths — equirect directly vs
//     the fixture converted to a single-level cube — agree within
//     tolerance (both are bilinear resamples of one source; the cube
//     path resamples once more on the CPU, hence tolerance, not
//     byte-equality — the same libm/resampling caveat as 99's f64
//     reference).
//
// Plus the CPU-only preflight (runs everywhere, GPU or not): chain-byte
// math, the constant-color conversion golden (tiny.png — every face
// texel of every level is the source color, byte-exact), the ORIENTATION
// golden (the ramp fixture's -Z/+X face centers pin the direction
// mapping — a constant source cannot see orientation), bad-arg guards,
// and the reflected pbr_ibl binding layout (12/13, 192 B frame).
//
// The GPU half also pins the upload LAYOUT: every checker level and the
// sky cube's level 0 read back byte-exact against the chain slice (the
// sizes alone cannot catch a wrong level offset — they are computed the
// same way on both sides).
//
// The GPU half skips with the 99/97 pattern (leading "SKIP <reason>"
// line, exit 0, expected.txt not compared); on a working device the run
// prints exactly the expected.txt line.
import engine from "../../..";
import engine.render;
import engine.assets;
import engine.sky;
import mat;
import vec; // normalize
import math; // PI
import std;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

// FOV = 50 degrees (97/99's); the frame-loop timeouts; the direct light
// is 0.5*PI so the unbound frame sits mid-range (a PI light would
// saturate the quad and hide the IBL brightening).
const FOV:     f64 = 0.8726646259971648;
const TIMEOUT: i64 = 1000000000;
const LIGHT:   f64 = 1.5707963267948966;
// The sky cubemap-vs-equirect tolerance: two GPU resamples of one
// source (the cube path resamples once more on the CPU) — the face
// seams and the double bilinear keep this off byte-exact.
const TOL_SKY_MAX:  i64 = 16;
const TOL_SKY_MEAN: f64 = 4.0;

// VkFormat values (vulkan_core.h) — the swapchain preference's possible
// formats (99's set; anything else fails loudly).
const FMT_R8G8B8A8_UNORM: i32 = 37;
const FMT_R8G8B8A8_SRGB:  i32 = 43;
const FMT_B8G8R8A8_UNORM: i32 = 44;
const FMT_B8G8R8A8_SRGB:  i32 = 50;

// The checker cube (monotonicity): 32x32 faces, the full 6-level chain
// (32760 bytes — hand-computed below), 4x4-texel cells so the mip
// pyramid erases the pattern progressively (mip 2 still checks, mip 3+
// is flat).
const CHECK_FACE:  i32 = 32;
const CHECK_MIPS:  i32 = 6;
const CHECK_BYTES: i64 = 32760; // 6 * (1024+256+64+16+4+1) * 4
// Per-level readback budgets for the 32-face checker cube.
const CHECK_LEVEL_BYTES: i32[6] = [24576, 6144, 1536, 384, 96, 24];

// tiny.png (tools/gen_fixtures.py): 1x1 (200, 100, 50, 255) — the
// constant-color conversion golden.
const TINY:     const u8[:] = embed_file("../../../test/fixtures/tiny.png");
const TINY_RGB: u8[4]       = [200, 100, 50, 255];
// The sky gradient fixture (99's): 64x32, row 0 = zenith.
const SKY_EQ: const u8[:] = embed_file("../../../test/fixtures/sky_equirect.png");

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

// One linear RGBA -> the swapchain's byte order + encoding (99's).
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

// Column-major mat4 -> 16 std140 floats, and back (99's pair).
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

// Closed-form axis-aligned quad hit (99's): the plane z = zp, the rect
// [cx -/+ hx] x [cy -/+ hy]; returns the distance along the normalized
// ray from `o` and whether it hit.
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
// same hit value (99's): the coverage band around quad edges drops out.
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

// Mean luminance (encoded bytes) over the gated quad interior.
fn quad_mean(px: const u8[:], hm: const u8[:], w: i64, h: i64) -> f64, i64 {
    var n:  i64 = 0;
    var s:  f64 = 0.0;
    var py: i64 = 0;
    while py < h {
        var pxx: i64 = 0;
        while pxx < w {
            if hm[py * w + pxx] != 0 && comparable(hm, py, pxx, w, h) {
                let o = (py * w + pxx) * 4;
                // Per-channel f64 conversion (99's pattern): a u8 sum
                // would wrap at 255.
                let c0 = px[o] as f64;
                let c1 = px[o + 1] as f64;
                let c2 = px[o + 2] as f64;
                s = s + (c0 + c1 + c2) / 3.0;
                n += 1;
            }
            pxx += 1;
        }
        py += 1;
    }
    if n == 0 { return 0.0, 0; }
    return s / n, n;
}

// Luminance variance over the gated quad interior — the "reflection
// sharpness" metric (PLAN M1-T10: roughness 0->1 decreases it).
fn quad_var(px: const u8[:], hm: const u8[:], w: i64, h: i64) -> f64, i64 {
    var n:  i64 = 0;
    var s:  f64 = 0.0;
    var s2: f64 = 0.0;
    var py: i64 = 0;
    while py < h {
        var pxx: i64 = 0;
        while pxx < w {
            if hm[py * w + pxx] != 0 && comparable(hm, py, pxx, w, h) {
                let o = (py * w + pxx) * 4;
                let c0 = px[o] as f64;
                let c1 = px[o + 1] as f64;
                let c2 = px[o + 2] as f64;
                let l = (c0 + c1 + c2) / 3.0;
                s = s + l;
                s2 = s2 + l * l;
                n += 1;
            }
            pxx += 1;
        }
        py += 1;
    }
    if n == 0 { return 0.0, 0; }
    let m = s / n;
    return s2 / n - m * m, n;
}

// The mesh_pbr frame block (99's layout: view@0, proj@16, light_dir@32,
// light_color@36, cam_pos@40, fog@44 = off).
fn base_frame(vf: const f32[:], pf: const f32[:]) -> f32[48] {
    var frame: f32[48] = [0.0; 48];
    var k:     i64     = 0;
    while k < 16 { frame[k] = vf[k]; frame[k + 16] = pf[k]; k += 1; }
    frame[32] = 0.0; frame[33] = 0.0; frame[34] = 1.0; // light_dir
    frame[36] = LIGHT as f32; frame[37] = LIGHT as f32; frame[38] = LIGHT as f32;
    frame[40] = 0.0; frame[41] = 0.0; frame[42] = 3.0; // cam_pos
    return frame;
}

// One unit quad in the engine's 48-byte interleaved format
// {pos3, nrm3, tan4, uv2} (99's): corners (+/-1, +/-1, 0), normal +z,
// tangent +x, zero UVs (all texture slots bind handle 0 — the
// fallbacks are identities under glTF multiplication).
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

// The monotonicity environment: a checkerboard cube built HERE (not via
// the equirect converter — the gradient fixture is nearly linear in the
// face parameterization where the quad samples, and a linear ramp
// survives box prefiltering almost exactly, so it cannot demonstrate
// roughness-driven blur). 4x4-texel cells; each next level the 2x2 box
// average (truncated division, mirroring eng_assets' convention).
fn checker_chain(face: i32, levels: i32) -> u8[>..] {
    var out: u8[>..] = [];
    let nb = assets::cube_chain_bytes(face, levels);
    if nb <= 0 { return out; }
    out.resize(nb, 0);
    var cur: u8[>..] = [];
    var f = face as i64;
    cur.resize(f * f * 4 * 6, 0);
    // Level 0: the per-face checker (cell parity).
    var fl: i64 = 0;
    while fl < 6 {
        var y: i64 = 0;
        while y < f {
            var x: i64 = 0;
            while x < f {
                let v: u8 = if ((x / 4 + y / 4) % 2) != 0 { 255 } else { 0 };
                let o = fl * f * f * 4 + (y * f + x) * 4;
                cur[o] = v;
                cur[o + 1] = v;
                cur[o + 2] = v;
                cur[o + 3] = 255;
                x += 1;
            }
            y += 1;
        }
        fl += 1;
    }
    // Copy each level into the chain, box-filtering the next from it.
    var off: i64 = 0;
    var l:   i32 = 0;
    while l < levels {
        var i: i64 = 0;
        while i < cur.len { out[off + i] = cur[i]; i += 1; }
        off += cur.len;
        if l + 1 < levels {
            let nf = f / 2;
            var nxt: u8[>..] = [];
            nxt.resize(nf * nf * 4 * 6, 0);
            fl = 0;
            while fl < 6 {
                var y: i64 = 0;
                while y < nf {
                    var x: i64 = 0;
                    while x < nf {
                        var ch: i64 = 0;
                        while ch < 4 {
                            let so = fl * f * f * 4 + (y * 2 * f + x * 2) * 4 + ch;
                            var sum: i64 = 0;
                            sum = sum + cur[so] + cur[so + 4]
                                    + cur[so + f * 4] + cur[so + f * 4 + 4];
                            nxt[fl * nf * nf * 4 + (y * nf + x) * 4 + ch]
                                = (sum / 4) as u8;
                            ch += 1;
                        }
                        x += 1;
                    }
                    y += 1;
                }
                fl += 1;
            }
            cur = copy(nxt);
            f = nf;
        }
        l += 1;
    }
    return out;
}

fn main() {
    // --- CPU-only preflight (runs everywhere, GPU or not) -----------------
    // Chain-byte math (hand-computed) + the constant-color conversion
    // golden: tiny.png is one color, so EVERY face texel of EVERY level
    // is that color — bilinear and box filter of a constant are exact.
    check("chain bytes 32/6", assets::cube_chain_bytes(CHECK_FACE, CHECK_MIPS)
          == CHECK_BYTES);
    check("chain bytes 8/4", assets::cube_chain_bytes(8, 4) == 2040);
    check("chain bytes invalid",
          assets::cube_chain_bytes(0, 4) == 0
          && assets::cube_chain_bytes(8, 0) == 0
          && assets::cube_chain_bytes(8, 33) == 0);
    let tiny = assets::image_load_mem(TINY);
    check("tiny decode", tiny.handle != 0 && tiny.width == 1 && tiny.height == 1);
    let chain8 = assets::cube_from_equirect(tiny, 8, 4);
    check("tiny chain size", chain8.len == 2040);
    var const_ok = true;
    var ci: i64 = 0;
    while ci < chain8.len {
        if chain8[ci] != TINY_RGB[ci % 4] { const_ok = false; }
        ci += 1;
    }
    check("tiny chain constant golden (byte-exact)", const_ok);
    check("cube_from_equirect bad face",
          assets::cube_from_equirect(tiny, 0, 4).len == 0);
    check("cube_from_equirect bad levels",
          assets::cube_from_equirect(tiny, 8, 0).len == 0);
    // The sky fixture + its single-level cube conversion (the GPU half's
    // sky-cubemap source) — and the ORIENTATION golden, CPU-side so it
    // runs everywhere. The fixture varies in u (G = horizontal ramp), so
    // a face's center texel pins the direction mapping: the -Z face's
    // center looks down -z, where the pinned convention puts u = 0.25
    // (column ~16 of 64 -> G ~63); a sign-flipped -Z direction would put
    // u = 0.75 there instead (G ~193). The +X face's center looks at +x:
    // u = 0.5 (G ~127). (A constant source cannot see orientation — this
    // is why the golden uses the ramp fixture.)
    let eqp = assets::image_load_mem(SKY_EQ);
    check("sky fixture decode", eqp.handle != 0 && eqp.width == 64
          && eqp.height == 32);
    let chain_sky = assets::cube_from_equirect(eqp, 64, 1);
    check("sky cube chain size",
          chain_sky.len == assets::cube_chain_bytes(64, 1));
    let gz = 5 * 64 * 64 * 4 + (32 * 64 + 32) * 4 + 1; // face 5 (-Z), texel (32, 32), G
    check("-Z face center u ~ 0.25 (G in [40, 90])",
          chain_sky[gz] >= 40 && chain_sky[gz] <= 90);
    let gx = 0 * 64 * 64 * 4 + (32 * 64 + 32) * 4 + 1; // face 0 (+X), G
    check("+X face center u ~ 0.5 (G in [105, 150])",
          chain_sky[gx] >= 105 && chain_sky[gx] <= 150);
    // The reflected pbr_ibl layout (the single source of truth is the
    // shader; pin the tables the wrappers consume): env cube + sampler
    // at 12/13, the frame block unchanged at 192 B.
    check("ibl env cube binding 12",
          render_bindings::MESH_PBR_PBR_IBL_ENV_CUBE_BINDING == 12);
    check("ibl env cube samp binding 13",
          render_bindings::MESH_PBR_PBR_IBL_ENV_CUBE_SAMP_BINDING == 13);
    check("ibl frame block 192 B",
          render_bindings::MESH_PBR_PBR_IBL_FRAME_UNIFORMS_SIZE == 192);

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

    // D32_SFLOAT depth pass (97/99's): the sky draws depth-off, the mesh
    // path keeps its depth test + write.
    var rp = render::render_pass_create(d, fmt, 126);
    check("render pass", rp.handle != 0);
    var mpipe = render::mesh_pipeline(d, rp, false, false);
    check("mesh pipeline", mpipe.handle != 0);
    var ipipe = render::mesh_pipeline(d, rp, false, true);
    check("ibl mesh pipeline", ipipe.handle != 0);
    var spipe = render::sky_pipeline(d, rp);
    check("sky pipeline", spipe.handle != 0);

    // The environment sources. The fixture + its cube conversion came
    // from the CPU preflight (the SAME bytes the orientation golden
    // checked; single level: no mip/derivative ambiguity in the compare).
    let tex = assets::texture_upload(d.handle, eqp, false, false);
    check("equirect upload", tex.handle != 0);
    check("equirect waited", assets::texture_wait(tex));
    let cube_sky = assets::cube_upload(d.handle, chain_sky, 64, 1, false);
    check("sky cube upload", cube_sky.handle != 0);
    check("sky cube waited", assets::texture_wait(cube_sky));
    // The monotonicity source: the checker cube (32 faces, full chain).
    let chain_grad = checker_chain(CHECK_FACE, CHECK_MIPS);
    check("checker chain size", chain_grad.len == CHECK_BYTES);
    let cube_grad = assets::cube_upload(d.handle, chain_grad, CHECK_FACE,
                                        CHECK_MIPS, false);
    check("checker cube upload", cube_grad.handle != 0);
    check("checker cube waited", assets::texture_wait(cube_grad));
    // The brightening source: a constant-white cube (8 faces, full
    // chain — every mip is white, so every roughness adds the same).
    var chain_white: u8[>..] = [];
    chain_white.resize(2040, 0);
    var wi: i64 = 0;
    while wi < chain_white.len { chain_white[wi] = 255; wi += 1; }
    let cube_white = assets::cube_upload(d.handle, chain_white, 8, 4, false);
    check("white cube upload", cube_white.handle != 0);
    check("white cube waited", assets::texture_wait(cube_white));
    // cube_upload's chain-length contract (issue #2's defect class on
    // the new path).
    var chain_short: u8[>..] = [];
    chain_short.resize(2040 - 4, 0);
    check("cube_upload rejects short chain",
          assets::cube_upload(d.handle, chain_short, 8, 4, false).handle == 0);

    // Samplers: the equirect path wraps u / clamps v (99's); the cube
    // path clamps both (face-local coords are inside [0,1]^2; the wrap
    // modes only matter at face edges). User samplers carry no LOD
    // clamp (VK_LOD_CLAMP_NONE) — the pipeline fallback's maxLod 1.0
    // would starve the roughness->mip mapping.
    let samp_eq = assets::sampler_create(d.handle, assets::FILTER_LINEAR,
                                         assets::FILTER_LINEAR,
                                         assets::WRAP_REPEAT,
                                         assets::WRAP_CLAMP_TO_EDGE, 1);
    check("equirect sampler", samp_eq != 0);
    let samp_cube = assets::sampler_create(d.handle, assets::FILTER_LINEAR,
                                           assets::FILTER_LINEAR,
                                           assets::WRAP_CLAMP_TO_EDGE,
                                           assets::WRAP_CLAMP_TO_EDGE, 1);
    check("cube sampler", samp_cube != 0);

    // The quad + framebuffers (99's pattern). The readback table holds
    // only ENG_RENDER_MAX_RB (4) slots, so the eight frames run in two
    // batches of four (create -> render -> read back -> destroy).
    var qverts = quad_mesh_verts();
    var qidx: u32[6] = [0, 1, 2, 0, 2, 3];
    let qmesh = assets::mesh_upload(d.handle, qverts, 4, qidx, 6);
    check("quad mesh upload", qmesh.handle != 0);
    check("quad mesh waited", assets::mesh_wait(qmesh));

    var fbh: u64[>..] = [];
    var i:   i32      = 0;
    while i < info.image_count {
        var fb = render::framebuffer_create(d, rp, sc, i);
        if fb.handle != 0 { fbh.push(fb.handle); }
        i = i + 1;
    }
    check("framebuffers", fbh.len == info.image_count);

    // --- camera + matrices + sky blocks (99's convention) ------------------
    let eye = vec3<f64> { 0.0, 0.0, 3.0 };
    let view = look_at(eye, vec3<f64> { 0.0, 0.0, 0.0 },
                       vec3<f64> { 0.0, 1.0, 0.0 });
    let proj = perspective(FOV, (W as f64) / H, 0.1, 100.0);
    let vf = mat4_f32(view);
    let pf = mat4_f32(proj);
    let inv_vp = inverse(mul(f32x16_to_mat4(pf), f32x16_to_mat4(vf)));
    let invvp_f32 = mat4_f32(inv_vp);
    let inv_vp_ref = f32x16_to_mat4(invvp_f32);

    var env_g = sky::environment_new();
    env_g.cubemap = false;
    var env_h = sky::environment_new();
    env_h.cubemap = true;
    let blk_g = sky::sky_block(f32x16_to_mat4f32(invvp_f32),
                               vec3<f32> { 0.0, 0.0, 3.0 }, env_g);
    let blk_h = sky::sky_block(f32x16_to_mat4f32(invvp_f32),
                               vec3<f32> { 0.0, 0.0, 3.0 }, env_h);

    // Materials: the brightening quad (dielectric, albedo 0.5, rough
    // 0.45) and the monotonicity quads (metallic white at three
    // roughnesses). Frame: light (0,0,1) color 0.5*PI, cam (0,0,3),
    // fog off. World: identity (the quad is already at the origin).
    var mat_b: f32[16] = [0.5, 0.5, 0.5, 1.0,
                          0.0, 0.45,
                          0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
                          1.0, 1.0, 0.0, 0.0];
    var mat_m01: f32[16] = [1.0, 1.0, 1.0, 1.0,
                            1.0, 0.1,
                            0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
                            1.0, 1.0, 0.0, 0.0];
    var mat_m05: f32[16] = [1.0, 1.0, 1.0, 1.0,
                            1.0, 0.5,
                            0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
                            1.0, 1.0, 0.0, 0.0];
    var mat_m10: f32[16] = [1.0, 1.0, 1.0, 1.0,
                            1.0, 1.0,
                            0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
                            1.0, 1.0, 0.0, 0.0];
    let frame = base_frame(vf, pf);
    // The monotonicity frames use a LIGHT-FREE frame block: the quad
    // faces the camera and the light dead-on, so the direct GGX peak at
    // mid roughness saturates the quad — clipped pixels erase the IBL
    // ripple the variance measures. IBL is light-independent, so
    // light_color 0 isolates it (frames D/E/F).
    var frame_nl = frame;
    frame_nl[36] = 0.0;
    frame_nl[37] = 0.0;
    frame_nl[38] = 0.0;
    let world: f32[16] = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1];

    // Handle lists: the default pipeline takes 5 (tex, samp) pairs, the
    // ibl pipeline 6 (the env cube appended). 0 = the pipeline fallback.
    var tex5:   u64[>..] = [0, 0, 0, 0, 0];
    var samp5:  u64[>..] = [0, 0, 0, 0, 0];
    var tex6z:  u64[>..] = [0, 0, 0, 0, 0, 0];
    var samp6z: u64[>..] = [0, 0, 0, 0, 0, 0];
    var tex6w:  u64[>..] = [0, 0, 0, 0, 0, cube_white.handle];
    var tex6g:  u64[>..] = [0, 0, 0, 0, 0, cube_grad.handle];
    var samp6c: u64[>..] = [0, 0, 0, 0, 0, samp_cube];

    // The quad hit mask (frames A-F share the quad + camera): analytic
    // plane z=0, rect +/-1; the gated interior is what the metrics use.
    var hitmask: u8[>..] = [];
    hitmask.resize(W * H, 0);
    var py: i64 = 0;
    while py < H {
        var pxx: i64 = 0;
        while pxx < W {
            let x_ndc = 2.0 * (pxx + 0.5) / W - 1.0;
            let y_ndc = 2.0 * (py + 0.5) / H - 1.0;
            let near_pt = transform_point(inv_vp_ref,
                                          vec3<f64> { x_ndc, y_ndc, 0.0 });
            let far_pt = transform_point(inv_vp_ref,
                                         vec3<f64> { x_ndc, y_ndc, 1.0 });
            let dir = normalize(far_pt - near_pt);
            let _, hit = quad_hit(eye, dir, 0.0, 0.0, 0.0, 1.0, 1.0);
            if hit { hitmask[py * W + pxx] = 1; }
            pxx += 1;
        }
        py += 1;
    }
    var nq: i64 = 0;
    py = 0;
    while py < H {
        var pxx: i64 = 0;
        while pxx < W {
            if comparable(hitmask, py, pxx, W, H) && hitmask[py * W + pxx] != 0 {
                nq += 1;
            }
            pxx += 1;
        }
        py += 1;
    }
    check("quad interior sampled", nq > 1000);

    // --- batch 1 (frames A-D): identity / brightening / roughness 0.1 -----
    var rbA = render::readback_create(d, sc, info.width, info.height);
    var rbB = render::readback_create(d, sc, info.width, info.height);
    var rbC = render::readback_create(d, sc, info.width, info.height);
    var rbD = render::readback_create(d, sc, info.width, info.height);
    check("readbacks batch 1", rbA.handle != 0 && rbB.handle != 0
          && rbC.handle != 0 && rbD.handle != 0);

    // --- frame A: the default pipeline, quad, all slots unbound -----------
    let fa = render::begin_frame(sc, TIMEOUT);
    check("A begin_frame", fa >= 0);
    var fbA = render::Framebuffer { handle: fbh[fa as i32], error: [] };
    render::begin_pass(sc, rp, fbA, 0, 0, info.width as u32,
                       info.height as u32, 0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(mpipe);
    check("A draw", render::draw_mesh(sc, mpipe, qmesh.handle,
          mat_b, frame, tex5, samp5, world, []) == 0);
    render::end_pass(sc);
    render::readback_record(rbA, sc, fa as i32);
    check("A end_frame", render::end_frame(sc, fa) == 0);
    check("A wait_idle", render::wait_idle(sc, TIMEOUT) == 0);

    // --- frame B: pbr_ibl, everything unbound -> the identity golden ------
    let fb_idx = render::begin_frame(sc, TIMEOUT);
    check("B begin_frame", fb_idx >= 0);
    var fbB = render::Framebuffer { handle: fbh[fb_idx as i32], error: [] };
    render::begin_pass(sc, rp, fbB, 0, 0, info.width as u32,
                       info.height as u32, 0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(ipipe);
    check("B draw", render::draw_mesh(sc, ipipe, qmesh.handle,
          mat_b, frame, tex6z, samp6z, world, []) == 0);
    render::end_pass(sc);
    render::readback_record(rbB, sc, fb_idx as i32);
    check("B end_frame", render::end_frame(sc, fb_idx) == 0);
    check("B wait_idle", render::wait_idle(sc, TIMEOUT) == 0);

    // --- frame C: pbr_ibl, the white cube bound -> brightening ------------
    let fc = render::begin_frame(sc, TIMEOUT);
    check("C begin_frame", fc >= 0);
    var fbC = render::Framebuffer { handle: fbh[fc as i32], error: [] };
    render::begin_pass(sc, rp, fbC, 0, 0, info.width as u32,
                       info.height as u32, 0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(ipipe);
    check("C draw", render::draw_mesh(sc, ipipe, qmesh.handle,
          mat_b, frame, tex6w, samp6c, world, []) == 0);
    render::end_pass(sc);
    render::readback_record(rbC, sc, fc as i32);
    check("C end_frame", render::end_frame(sc, fc) == 0);
    check("C wait_idle", render::wait_idle(sc, TIMEOUT) == 0);

    // --- frame D: the checker cube at roughness 0.1 (batch 1) ------------
    let fd = render::begin_frame(sc, TIMEOUT);
    check("D begin_frame", fd >= 0);
    var fbD = render::Framebuffer { handle: fbh[fd as i32], error: [] };
    render::begin_pass(sc, rp, fbD, 0, 0, info.width as u32,
                       info.height as u32, 0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(ipipe);
    check("D draw", render::draw_mesh(sc, ipipe, qmesh.handle,
          mat_m01, frame_nl, tex6g, samp6c, world, []) == 0);
    render::end_pass(sc);
    render::readback_record(rbD, sc, fd as i32);
    check("D end_frame", render::end_frame(sc, fd) == 0);
    check("D wait_idle", render::wait_idle(sc, TIMEOUT) == 0);

    var gpuA: u8[>..] = [];
    gpuA.resize(W * H * 4, 0);
    var gpuB: u8[>..] = [];
    gpuB.resize(W * H * 4, 0);
    var gpuC: u8[>..] = [];
    gpuC.resize(W * H * 4, 0);
    var gpuD: u8[>..] = [];
    gpuD.resize(W * H * 4, 0);
    check("A readback size", render::readback_read(rbA, gpuA) == W * H * 4);
    check("B readback size", render::readback_read(rbB, gpuB) == W * H * 4);
    check("C readback size", render::readback_read(rbC, gpuC) == W * H * 4);
    check("D readback size", render::readback_read(rbD, gpuD) == W * H * 4);
    render::readback_destroy(rbA);
    render::readback_destroy(rbB);
    render::readback_destroy(rbC);
    render::readback_destroy(rbD);

    // --- batch 2 (frames E-H): roughness 0.5 / 1.0 + the sky paths --------
    var rbE = render::readback_create(d, sc, info.width, info.height);
    var rbF = render::readback_create(d, sc, info.width, info.height);
    var rbG = render::readback_create(d, sc, info.width, info.height);
    var rbH = render::readback_create(d, sc, info.width, info.height);
    check("readbacks batch 2", rbE.handle != 0 && rbF.handle != 0
          && rbG.handle != 0 && rbH.handle != 0);

    // --- frame E: the checker cube at roughness 0.5 ------------------------
    let fe = render::begin_frame(sc, TIMEOUT);
    check("E begin_frame", fe >= 0);
    var fbE = render::Framebuffer { handle: fbh[fe as i32], error: [] };
    render::begin_pass(sc, rp, fbE, 0, 0, info.width as u32,
                       info.height as u32, 0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(ipipe);
    check("E draw", render::draw_mesh(sc, ipipe, qmesh.handle,
          mat_m05, frame_nl, tex6g, samp6c, world, []) == 0);
    render::end_pass(sc);
    render::readback_record(rbE, sc, fe as i32);
    check("E end_frame", render::end_frame(sc, fe) == 0);
    check("E wait_idle", render::wait_idle(sc, TIMEOUT) == 0);

    let ff = render::begin_frame(sc, TIMEOUT);
    check("F begin_frame", ff >= 0);
    var fbF = render::Framebuffer { handle: fbh[ff as i32], error: [] };
    render::begin_pass(sc, rp, fbF, 0, 0, info.width as u32,
                       info.height as u32, 0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(ipipe);
    check("F draw", render::draw_mesh(sc, ipipe, qmesh.handle,
          mat_m10, frame_nl, tex6g, samp6c, world, []) == 0);
    render::end_pass(sc);
    render::readback_record(rbF, sc, ff as i32);
    check("F end_frame", render::end_frame(sc, ff) == 0);
    check("F wait_idle", render::wait_idle(sc, TIMEOUT) == 0);

    // --- frame G/H: the sky pass, equirect vs cubemap path -----------------
    let fg = render::begin_frame(sc, TIMEOUT);
    check("G begin_frame", fg >= 0);
    var fbG = render::Framebuffer { handle: fbh[fg as i32], error: [] };
    render::begin_pass(sc, rp, fbG, 0, 0, info.width as u32,
                       info.height as u32, 0.0, 0.0, 0.0, 1.0);
    var sky_tex_g: u64[>..] = [tex.handle, 0];
    var sky_samp:  u64[>..] = [samp_eq, samp_cube];
    check("G draw_sky",
          render::draw_sky(sc, spipe, blk_g, sky_tex_g, sky_samp) == 0);
    render::end_pass(sc);
    render::readback_record(rbG, sc, fg as i32);
    check("G end_frame", render::end_frame(sc, fg) == 0);
    check("G wait_idle", render::wait_idle(sc, TIMEOUT) == 0);

    let fh = render::begin_frame(sc, TIMEOUT);
    check("H begin_frame", fh >= 0);
    var fbH = render::Framebuffer { handle: fbh[fh as i32], error: [] };
    render::begin_pass(sc, rp, fbH, 0, 0, info.width as u32,
                       info.height as u32, 0.0, 0.0, 0.0, 1.0);
    var sky_tex_h: u64[>..] = [0, cube_sky.handle];
    check("H draw_sky",
          render::draw_sky(sc, spipe, blk_h, sky_tex_h, sky_samp) == 0);
    render::end_pass(sc);
    render::readback_record(rbH, sc, fh as i32);
    check("H end_frame", render::end_frame(sc, fh) == 0);
    check("H wait_idle", render::wait_idle(sc, TIMEOUT) == 0);

    var gpuE: u8[>..] = [];
    gpuE.resize(W * H * 4, 0);
    var gpuF: u8[>..] = [];
    gpuF.resize(W * H * 4, 0);
    var gpuG: u8[>..] = [];
    gpuG.resize(W * H * 4, 0);
    var gpuH: u8[>..] = [];
    gpuH.resize(W * H * 4, 0);
    check("E readback size", render::readback_read(rbE, gpuE) == W * H * 4);
    check("F readback size", render::readback_read(rbF, gpuF) == W * H * 4);
    check("G readback size", render::readback_read(rbG, gpuG) == W * H * 4);
    check("H readback size", render::readback_read(rbH, gpuH) == W * H * 4);
    render::readback_destroy(rbE);
    render::readback_destroy(rbF);
    render::readback_destroy(rbG);
    render::readback_destroy(rbH);

    // --- golden 1: the identity (byte-exact) --------------------------------
    var ident = true;
    var ii: i64 = 0;
    while ii < W * H * 4 {
        if gpuA[ii] != gpuB[ii] { ident = false; }
        ii += 1;
    }
    check("identity: unbound pbr_ibl == default (byte-exact)", ident);
    // And the frame is not blank: the quad interior is lit (the direct
    // light + fallbacks; a black frame would make the identity vacuous).
    let mean_a, _ = quad_mean(gpuA, hitmask, W, H);
    check("quad lit in A (mean > 20)", mean_a > 20.0);

    // --- golden 2: the bound cube brightens ---------------------------------
    let mean_b, _ = quad_mean(gpuB, hitmask, W, H);
    let mean_c, _ = quad_mean(gpuC, hitmask, W, H);
    check("bound IBL brightens (mean jump > 8)", mean_c > mean_b + 8.0);
    // Per-channel: the IBL addition is positive in linear space and the
    // encode is monotone, so no quad pixel may drop (rounding slack 1).
    var nodrop = true;
    py = 0;
    while py < H {
        var pxx: i64 = 0;
        while pxx < W {
            if hitmask[py * W + pxx] != 0 && comparable(hitmask, py, pxx, W, H) {
                let o = (py * W + pxx) * 4;
                var ch: i64 = 0;
                while ch < 3 {
                    let gc: i64 = gpuC[o + ch];
                    let gb: i64 = gpuB[o + ch];
                    if gc < gb - 1 { nodrop = false; }
                    ch += 1;
                }
            }
            pxx += 1;
        }
        py += 1;
    }
    check("bound IBL never darkens a quad pixel", nodrop);

    // --- golden 3: monotonicity (variance decreases with roughness) --------
    let var_d, _ = quad_var(gpuD, hitmask, W, H);
    let var_e, _ = quad_var(gpuE, hitmask, W, H);
    let var_f, _ = quad_var(gpuF, hitmask, W, H);
    check("monotonicity: var(0.1) > var(0.5)", var_d > var_e);
    check("monotonicity: var(0.5) > var(1.0)", var_e > var_f);
    check("monotonicity: sharp >> flat (var(0.1) > 4*var(1.0) + 1)",
          var_d > 4.0 * var_f + 1.0);

    // --- golden 4: the sky cubemap path matches the equirect path ---------
    var smax: i64 = 0;
    var ssum: f64 = 0.0;
    var sn:   i64 = 0;
    py = 0;
    while py < H {
        var pxx: i64 = 0;
        while pxx < W {
            let o = (py * W + pxx) * 4;
            var ch: i64 = 0;
            while ch < 3 {
                let a = gpuG[o + ch] as i64;
                let b = gpuH[o + ch] as i64;
                let dd = if a > b { a - b } else { b - a };
                if dd > smax { smax = dd; }
                ssum = ssum + dd;
                ch += 1;
            }
            sn += 1;
            pxx += 1;
        }
        py += 1;
    }
    check("sky cube vs equirect: max diff <= TOL_SKY_MAX", smax <= TOL_SKY_MAX);
    check("sky cube vs equirect: mean diff <= TOL_SKY_MEAN",
          ssum / (sn * 3.0) <= TOL_SKY_MEAN);
    // Both paths painted the fixture (not the clear color).
    let mean_g, _ = quad_mean(gpuG, hitmask, W, H); // any region: the sky covers all
    let mean_h, _ = quad_mean(gpuH, hitmask, W, H);
    check("sky paths painted (mean > 20)", mean_g > 20.0 && mean_h > 20.0);

    // --- golden 5: the mip budget + the upload-layout round-trip -----------
    // Sizes: 6 * (face>>l)^2 * 4 per level. Content: byte-exact against
    // the chain slice — the upload maps chain level lv to image mip lv
    // (level-major, 6 faces per level). The sizes alone cannot catch a
    // wrong level offset (they are computed the same way on both sides);
    // the content can — a misoffset upload reads level lv's bytes from
    // inside another level's data.
    var l:    i32 = 0;
    var coff: i64 = 0;
    while l < CHECK_MIPS {
        let rb = assets::texture_readback(cube_grad, l);
        check("mip budget: checker level", rb.len == CHECK_LEVEL_BYTES[l]);
        var same = true;
        var j: i64 = 0;
        while j < rb.len {
            if rb[j] != chain_grad[coff + j] { same = false; }
            j += 1;
        }
        check("chain round-trip: checker level byte-exact", same);
        coff += CHECK_LEVEL_BYTES[l];
        l += 1;
    }
    let rb_sky0 = assets::texture_readback(cube_sky, 0);
    check("mip budget: sky cube level 0", rb_sky0.len == 6 * 64 * 64 * 4);
    var ssame = true;
    var sj: i64 = 0;
    while sj < rb_sky0.len {
        if rb_sky0[sj] != chain_sky[sj] { ssame = false; }
        sj += 1;
    }
    check("chain round-trip: sky cube level 0 byte-exact", ssame);

    // --- teardown: render objects first, then the engine ---------------------
    var i2: i64 = 0;
    while i2 < fbh.len {
        var fb2 = render::Framebuffer { handle: fbh[i2], error: [] };
        render::framebuffer_destroy(fb2);
        i2 += 1;
    }
    render::pipeline_destroy(spipe);
    render::pipeline_destroy(ipipe);
    render::pipeline_destroy(mpipe);
    render::render_pass_destroy(rp);
    assets::mesh_destroy(qmesh);
    assets::texture_destroy(tex);
    assets::texture_destroy(cube_sky);
    assets::texture_destroy(cube_grad);
    assets::texture_destroy(cube_white);
    assets::sampler_destroy(samp_eq);
    assets::sampler_destroy(samp_cube);
    render::swapchain_destroy(sc);
    render::surface_destroy(hs);
    render::shutdown(d);
    print("ibl ok");
}
