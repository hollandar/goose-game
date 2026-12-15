// 145_render_settings — M2-T6 (R-REN-9 partial): the config-driven
// render settings layer, the wireframe/bounds debug draw modes and the
// frame stats counters.
//
// Coverage (PLAN M2-T6's test criteria — "changing each cvar via config
// changes output/behavior (automated where pixel-checkable); debug
// modes add expected draw calls (counter assert)"):
//   A. settings cvars (CPU-only): the defaults, set/get round-trips,
//      range/type rejection (a rejected set leaves the value alone),
//      the JSON "render" section load (bool + numeric keys, missing
//      file / missing section / malformed JSON / invalid key skipped),
//      the CLI layer (kebab-case + snake_case keys, bare bool toggles,
//      unknown/unparsable/positional args ignored) and fxaa_frame's
//      uniform-block packing.
//   B. light_budget (CPU-only): four scene point lights ->
//      light_list_build keeps min(budget, 4) (the count header) and the
//      block grows with the budget — the cvar the game feeds the
//      per-view light list with.
//   C. wireframe + bounds (Vulkan): a CONCAVE L-shaped mesh — its AABB
//      strictly overshoots the L, so the box's edges cross the empty
//      notch (a convex mesh's AABB coincides with its own edges;
//      depth-equal lines rasterize nowhere reliable) — drawn through
//      the full post chain in each draw mode:
//        * solid fills exactly the L, notch + outside stay black;
//        * wireframe rasterizes lines, not fill: bright pixels exist
//          (the lazy LINE_LIST twin + the mesh's edge index buffer
//          work), all on the mesh, far fewer than the solid fill, and
//          the frames differ hugely;
//        * bounds lights notch pixels the solid frame cannot (box
//          edges cross the notch at world x=1 / y=1).
//      Frame stats pinned per mode: 3 recorded draws per chain frame
//      (mesh + tonemap + FXAA), triangles only from the solid mesh
//      draw (4) + the two post draws (2), vertices = the index counts
//      (solid 12, wireframe 24, bounds 24) + the posts' 3 each.
//   D. fxaa_threshold through the full chain (144's strip fixture):
//      threshold 0.95 — above the frame's max luma range (aces(4) ~
//      0.91) — is byte-identical to fxaa-off (every pixel's 3x3 range
//      is under the threshold -> exact center-sample passthrough);
//      threshold 0.05 differs from off in > 8 pixels (144's pinned
//      corner blend).
//
// Parts A/B are pure CPU (they run before the device check); the
// SKIP-first-line convention covers the Vulkan parts.
import engine from "../../..";
import engine.render;
import engine.assets;
import engine.scene;
import mat;
import vec; // normalize
import std;
import os; // write_file (the settings config fixtures)

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

const FOV: f64 = 1.0471975511965976; // 60 degrees
const NEAR: f64 = 0.1;
const FAR: f64 = 10.0;

const CFG_PATH:      const u8[:] = "build/settings-test-145.json";
const CFG2_PATH:     const u8[:] = "build/settings-test-145-nosection.json";
const CFG3_PATH:     const u8[:] = "build/settings-test-145-malformed.json";
const CFG4_PATH:     const u8[:] = "build/settings-test-145-badvalue.json";
const CFG_MISSING:   const u8[:] = "build/settings-test-145-missing.json";

// A full "render" section (every cvar) + a window section the render
// layer must ignore (engine.goose's config layer reads the same file).
const CFG_TEXT: const u8[:] = "{\"window\": {\"title\": \"ignored\", \"width\": 800}, \"render\": {\"shadow_map_size\": 512, \"shadow_cascades\": 2, \"shadow_const_bias\": 0.1, \"shadow_slope_scale\": 0.01, \"light_budget\": 4, \"fxaa\": false, \"fxaa_threshold\": 0.2, \"exposure\": 1, \"wireframe\": true, \"bounds\": true}}";

// mat4 <-> float16 helpers (142/144's): column-major, the layout every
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

// --- the fixtures ----------------------------------------------------------------

// 144's strip fixture (part D): vertical quads on z=0, centers x =
// -1.2/-0.4/0.4/1.2, gray HDR emissives 0.25/1/2/4 — with zero lights
// the strip pixel is the emissive exactly, and the hottest strip
// (aces(4) ~ 0.91 luma) pins the frame's max contrast for part D's
// threshold checks.
fn strip_cx(i: i64) -> f64 { return -1.2 + 0.8 * i; }
const STRIP_HW: f64 = 0.25;
const STRIP_HH: f64 = 1.5;
fn strip_emissive(i: i64) -> f64 {
    if i == 0 { return 0.25; }
    if i == 1 { return 1.0; }
    if i == 2 { return 2.0; }
    return 4.0;
}

// The unit quad in the XY plane (144's): +Z normals, tangent +x, zero
// UVs (the engine's 12-float vertex layout).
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

// The L fixture (part C): two unit rects — A x:0..2 y:0..1, B x:0..1
// y:1..2 — on the z=0 plane, 8 verts / 4 triangles / 12 indices. Its
// AABB (0..2)^2 strictly overshoots the L: the box's x=2 and y=2 edges
// cross the empty notch (x:1..2, y:1..2), which is what makes the
// bounds mode pixel-checkable (a convex mesh's AABB coincides with its
// own edges — depth-equal lines rasterize nowhere reliable). The world
// matrix translates by (-1, -1), centering the L on the camera axis:
// world L = x:-1..1 y:-1..0 (rect A) + x:-1..0 y:0..1 (rect B), notch
// = world x:0..1 y:0..1.
fn l_verts() -> f32[>..] {
    var out: f32[>..] = [];
    out.resize(8 * assets::MESH_VERTEX_FLOATS, 0.0);
    let lx: f32[8] = [0.0, 2.0, 2.0, 0.0, 0.0, 1.0, 1.0, 0.0];
    let ly: f32[8] = [0.0, 0.0, 1.0, 1.0, 1.0, 1.0, 2.0, 2.0];
    var v: i64 = 0;
    while v < 8 {
        let o = v * assets::MESH_VERTEX_FLOATS;
        out[o] = lx[v];
        out[o + 1] = ly[v];
        out[o + 2] = 0.0;
        out[o + 3] = 0.0; out[o + 4] = 0.0; out[o + 5] = 1.0; // +z normal
        out[o + 6] = 1.0; out[o + 7] = 0.0; out[o + 8] = 0.0; out[o + 9] = 1.0;
        v += 1;
    }
    return out;
}

// Per-pixel L membership through the f32-rounded view*proj the GPU
// rasterized with (144's twin convention: row 0 = ndc.y -1; the
// ray-vs-z=0-plane intersection is exact for the head-on camera).
// cls: 0 = inside the L, 1 = the AABB notch (in the box, out of the
// L), 2 = outside the box.
fn l_twin(inv_vp: vec4<f64>[4], W: i64, H: i64) -> i32[>..] {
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
            var cls: i32 = 2;
            if dir.z < -1e-9 {
                let t = (0.0 - near_pt.z) / dir.z;
                if t > 1e-6 {
                    let P = near_pt + dir * t;
                    let in_l =
                        (P.x >= -1.0 && P.x <= 1.0 && P.y >= -1.0 && P.y <= 0.0)
                     || (P.x >= -1.0 && P.x <= 0.0 && P.y >= 0.0 && P.y <= 1.0);
                    let in_box = P.x >= -1.0 && P.x <= 1.0
                              && P.y >= -1.0 && P.y <= 1.0;
                    if in_l { cls = 0; } else if in_box { cls = 1; }
                }
            }
            m[py * W + px] = cls;
            px += 1;
        }
        py += 1;
    }
    return m;
}

// --- pixel helpers ----------------------------------------------------------------

// The count of pixels of class `cls` with any RGB channel above the
// "bright" threshold (the emissive-4 strips land ~232/245 depending on
// the swapchain encoding; black stays 0 — the threshold is wide).
fn count_bright_cls(g: const u8[:], m: const i32[:], W: i64, H: i64,
                    cls: i32) -> i64 {
    var n: i64 = 0;
    var py: i64 = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let pidx = py * W + px;
            if m[pidx] == cls {
                let o = pidx * 4;
                if g[o] > 64 || g[o + 1] > 64 || g[o + 2] > 64 { n += 1; }
            }
            px += 1;
        }
        py += 1;
    }
    return n;
}

// The total bright-pixel count (all classes).
fn count_bright(g: const u8[:], W: i64, H: i64) -> i64 {
    var n: i64 = 0;
    var i: i64 = 0;
    let npx = W * H;
    while i < npx {
        let o = i * 4;
        if g[o] > 64 || g[o + 1] > 64 || g[o + 2] > 64 { n += 1; }
        i += 1;
    }
    return n;
}

// The count of pixels whose RGB differs between two frames.
fn count_diff(a: const u8[:], b: const u8[:], W: i64, H: i64) -> i64 {
    var n: i64 = 0;
    var i: i64 = 0;
    let npx = W * H;
    while i < npx {
        let o = i * 4;
        if a[o] != b[o] || a[o + 1] != b[o + 1] || a[o + 2] != b[o + 2] {
            n += 1;
        }
        i += 1;
    }
    return n;
}

// --- one full chain frame ----------------------------------------------------------

// Records the whole chain (scene -> barrier -> tonemap -> barrier ->
// FXAA (off) -> present) with the L mesh drawn in draw mode `mode`
// (the debug-draw cvar path: DRAW_SOLID / DRAW_WIREFRAME / DRAW_BOUNDS),
// submits it, waits, reads the swapchain image back. The frame stats
// counters are reset before recording and read after: every recorded
// draw counts (mesh + tonemap + FXAA = 3), triangles only from the
// solid mesh draw, vertices = the mode's index count + the posts' 3.
// Returns the pixels + the three counters.
fn l_frame(sc: render::Swapchain&, rp_scene: render::RenderPass&,
           rp_ldr: render::RenderPass&, rp_present: render::RenderPass&,
           pipe_scene: render::Pipeline&, pipe_tonemap: render::Pipeline&,
           pipe_fxaa: render::Pipeline&, fb_scene: render::Framebuffer&,
           fb_ldr: render::Framebuffer&, fbh: const u64[:],
           rb: render::Readback&, hdr: u64, ldr: u64, post_samp: u64,
           lmesh: u64, frame48: const f32[:], lights: const f32[:],
           mode: i32, timeout: i64, W: i64, H: i64)
    -> u8[>..], i64, i64, i64 {
    render::stats_reset();
    let fidx = render::begin_frame(sc, timeout);
    check("begin_frame", fidx >= 0);
    var fb = render::Framebuffer { handle: fbh[fidx as i32], error: [] };

    // The scene pass: the L mesh, emissive 4.0 (aces(4) ~ 0.91 ->
    // clearly bright; zero lights -> output = emissive exactly, 144's
    // invariant). The world matrix translates (-1, -1, 0) (column-
    // major), centering the L on the camera axis.
    render::begin_pass(sc, rp_scene, fb_scene, 0, 0, W as u32, H as u32,
                       0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(pipe_scene);
    var tex5:  u64[>..] = [0, 0, 0, 0, 0];
    var samp5: u64[>..] = [0, 0, 0, 0, 0];
    var mvals: f32[16] = [1.0, 1.0, 1.0, 1.0,
                          0.0, 1.0,
                          0.0, 0.0,
                          4.0, 4.0, 4.0, 0.0,
                          1.0, 1.0,
                          0.0, 0.0];
    var w: f32[16] = [1.0, 0.0, 0.0, 0.0,
                      0.0, 1.0, 0.0, 0.0,
                      0.0, 0.0, 1.0, 0.0,
                      -1.0, -1.0, 0.0, 1.0];
    check("L draw", render::draw_mesh_ex(sc, pipe_scene, lmesh, mode,
                  mvals, frame48, tex5, samp5, w, lights) == 0);
    render::end_pass(sc);

    // The HDR target's write -> read dependency before the tonemap pass.
    check("hdr barrier", render::barrier_color_read(sc, hdr) == 0);

    // The tonemap pass: fixed exposure 1.0 + ACES.
    var tframe: f32[4] = [1.0, 0.0, 0.0, 0.0];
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

    // The FXAA pass -> present: DISABLED (exact passthrough — part C
    // checks geometry pixels, not the blend).
    var fframe: f32[8] = [0.0, 0.05, 8.0, 0.0,
                          1.0 / W, 1.0 / H, 0.0, 0.0];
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
    var st = render::RenderStats { draw_calls: 0, triangles: 0, vertices: 0 };
    render::stats_get(st);
    return gpu, st.draw_calls, st.triangles, st.vertices;
}

// 144's chain_frame with the tonemap curve pinned to ACES and the FXAA
// threshold a parameter (part D): the 4 emissive strips through the
// full chain. Returns the swapchain pixels.
fn strips_frame(sc: render::Swapchain&, rp_scene: render::RenderPass&,
                rp_ldr: render::RenderPass&, rp_present: render::RenderPass&,
                pipe_scene: render::Pipeline&,
                pipe_tonemap: render::Pipeline&,
                pipe_fxaa: render::Pipeline&,
                fb_scene: render::Framebuffer&,
                fb_ldr: render::Framebuffer&, fbh: const u64[:],
                rb: render::Readback&, hdr: u64, ldr: u64,
                post_samp: u64, quad: u64, frame48: const f32[:],
                lights: const f32[:], timeout: i64, thr: f64,
                fxaa: f64, W: i64, H: i64) -> u8[>..] {
    let fidx = render::begin_frame(sc, timeout);
    check("begin_frame", fidx >= 0);
    var fb = render::Framebuffer { handle: fbh[fidx as i32], error: [] };

    render::begin_pass(sc, rp_scene, fb_scene, 0, 0, W as u32, H as u32,
                       0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(pipe_scene);
    var tex5:  u64[>..] = [0, 0, 0, 0, 0];
    var samp5: u64[>..] = [0, 0, 0, 0, 0];
    var s:     i64      = 0;
    while s < 4 {
        let cx = strip_cx(s);
        let e  = strip_emissive(s) as f32;
        var mvals: f32[16] = [1.0, 1.0, 1.0, 1.0,
                              0.0, 1.0,
                              0.0, 0.0,
                              e, e, e, 0.0,
                              1.0, 1.0,
                              0.0, 0.0];
        var w: f32[16] = [STRIP_HW as f32, 0.0, 0.0, 0.0,
                          0.0, STRIP_HH as f32, 0.0, 0.0,
                          0.0, 0.0, 1.0, 0.0,
                          cx as f32, 0.0, 0.0, 1.0];
        check("strip draw", render::draw_mesh(sc, pipe_scene, quad,
                      mvals, frame48, tex5, samp5, w, lights) == 0);
        s += 1;
    }
    render::end_pass(sc);

    check("hdr barrier", render::barrier_color_read(sc, hdr) == 0);
    var tframe: f32[4] = [1.0, 0.0, 0.0, 0.0];
    var tex1:   u64[>..] = [hdr];
    var samp1:  u64[>..] = [post_samp];
    render::begin_pass(sc, rp_ldr, fb_ldr, 0, 0, W as u32, H as u32,
                       0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(pipe_tonemap);
    check("tonemap draw", render::draw_post(sc, pipe_tonemap, tframe,
                  tex1, samp1) == 0);
    render::end_pass(sc);

    check("ldr barrier", render::barrier_color_read(sc, ldr) == 0);
    var fframe: f32[8] = [fxaa as f32, thr as f32, 8.0, 0.0,
                          1.0 / W, 1.0 / H, 0.0, 0.0];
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

// --- part A: the settings cvars (CPU-only) -----------------------------------------

fn part_a() {
    // The defaults — the values the M2 tests pin (140's cascade tile +
    // biases, 144's FXAA threshold, the shader permutation's budget).
    var s = render::default_settings();
    check("default shadow_map_size", s.shadow_map_size == 1024);
    check("default shadow_cascades", s.shadow_cascades == 4);
    check("default shadow_const_bias", s.shadow_const_bias == 0.03);
    check("default shadow_slope_scale", s.shadow_slope_scale == 0.06);
    check("default light_budget", s.light_budget == 8);
    check("default fxaa", s.fxaa);
    check("default fxaa_threshold", s.fxaa_threshold == 0.05);
    check("default exposure", s.exposure == 0);
    check("default wireframe off", !s.wireframe);
    check("default bounds off", !s.bounds);

    // set/get round-trip — every cvar, non-default values.
    var s2 = render::default_settings();
    check("set shadow_map_size",
          render::settings_set(s2, "shadow_map_size", 512.0) == 0);
    check("set shadow_cascades",
          render::settings_set(s2, "shadow_cascades", 2.0) == 0);
    check("set shadow_const_bias",
          render::settings_set(s2, "shadow_const_bias", 0.1) == 0);
    check("set shadow_slope_scale",
          render::settings_set(s2, "shadow_slope_scale", 0.02) == 0);
    check("set light_budget",
          render::settings_set(s2, "light_budget", 3.0) == 0);
    check("set fxaa off", render::settings_set(s2, "fxaa", 0.0) == 0);
    check("set fxaa_threshold",
          render::settings_set(s2, "fxaa_threshold", 0.25) == 0);
    check("set exposure", render::settings_set(s2, "exposure", 1.0) == 0);
    check("set wireframe", render::settings_set(s2, "wireframe", 1.0) == 0);
    check("set bounds", render::settings_set(s2, "bounds", 1.0) == 0);
    var v = 0.0;
    check("get shadow_map_size",
          render::settings_get(s2, "shadow_map_size", v) == 0 && v == 512.0);
    check("get shadow_cascades",
          render::settings_get(s2, "shadow_cascades", v) == 0 && v == 2.0);
    check("get shadow_const_bias",
          render::settings_get(s2, "shadow_const_bias", v) == 0
          && v == 0.1);
    check("get shadow_slope_scale",
          render::settings_get(s2, "shadow_slope_scale", v) == 0
          && v == 0.02);
    check("get light_budget",
          render::settings_get(s2, "light_budget", v) == 0 && v == 3.0);
    check("get fxaa off",
          render::settings_get(s2, "fxaa", v) == 0 && v == 0.0);
    check("get fxaa_threshold",
          render::settings_get(s2, "fxaa_threshold", v) == 0 && v == 0.25);
    check("get exposure",
          render::settings_get(s2, "exposure", v) == 0 && v == 1.0);
    check("get wireframe",
          render::settings_get(s2, "wireframe", v) == 0 && v == 1.0);
    check("get bounds",
          render::settings_get(s2, "bounds", v) == 0 && v == 1.0);

    // Rejection — out-of-range / wrong-type values fail AND leave the
    // setting alone (a partially-applied config beats a hard failure).
    check("reject shadow_map_size 0",
          render::settings_set(s2, "shadow_map_size", 0.0) != 0);
    check("reject shadow_map_size 16385",
          render::settings_set(s2, "shadow_map_size", 16385.0) != 0);
    check("reject shadow_map_size 512.5",
          render::settings_set(s2, "shadow_map_size", 512.5) != 0);
    check("reject shadow_map_size unchanged",
          render::settings_get(s2, "shadow_map_size", v) == 0 && v == 512.0);
    check("reject shadow_cascades 0",
          render::settings_set(s2, "shadow_cascades", 0.0) != 0);
    check("reject shadow_cascades 5",
          render::settings_set(s2, "shadow_cascades", 5.0) != 0);
    check("reject shadow_cascades 2.5",
          render::settings_set(s2, "shadow_cascades", 2.5) != 0);
    check("reject light_budget -1",
          render::settings_set(s2, "light_budget", -1.0) != 0);
    check("reject light_budget 9",
          render::settings_set(s2, "light_budget", 9.0) != 0);
    check("reject light_budget 2.5",
          render::settings_set(s2, "light_budget", 2.5) != 0);
    check("reject exposure 2",
          render::settings_set(s2, "exposure", 2.0) != 0);
    check("reject exposure -1",
          render::settings_set(s2, "exposure", -1.0) != 0);
    check("reject exposure 0.5",
          render::settings_set(s2, "exposure", 0.5) != 0);
    check("reject fxaa 0.5",
          render::settings_set(s2, "fxaa", 0.5) != 0);
    check("reject fxaa unchanged",
          render::settings_get(s2, "fxaa", v) == 0 && v == 0.0);
    check("reject wireframe 2.0",
          render::settings_set(s2, "wireframe", 2.0) != 0);
    check("reject bounds -1.0",
          render::settings_set(s2, "bounds", -1.0) != 0);
    check("reject negative const bias",
          render::settings_set(s2, "shadow_const_bias", -0.1) != 0);
    check("reject negative threshold",
          render::settings_set(s2, "fxaa_threshold", -1.0) != 0);
    check("reject unknown name (set)",
          render::settings_set(s2, "nope", 1.0) != 0);
    check("reject unknown name (get)",
          render::settings_get(s2, "nope", v) != 0);

    // The file layer — the same config.json engine.goose's
    // load_config_file reads: the "render" section applies key by key,
    // the window section is ignored by this layer.
    check("write config", write_file(CFG_PATH, CFG_TEXT));
    var s3 = render::default_settings();
    check("load render section", render::settings_load_file(s3, CFG_PATH));
    check("file shadow_map_size", s3.shadow_map_size == 512);
    check("file shadow_cascades", s3.shadow_cascades == 2);
    check("file shadow_const_bias", s3.shadow_const_bias == 0.1);
    check("file shadow_slope_scale", s3.shadow_slope_scale == 0.01);
    check("file light_budget", s3.light_budget == 4);
    check("file fxaa false", !s3.fxaa);
    check("file fxaa_threshold", s3.fxaa_threshold == 0.2);
    check("file exposure", s3.exposure == 1);
    check("file wireframe", s3.wireframe);
    check("file bounds", s3.bounds);

    // A missing file: false, the settings keep their values.
    var s4 = render::default_settings();
    check("missing file false", !render::settings_load_file(s4, CFG_MISSING));
    check("missing file leaves defaults",
          s4.shadow_map_size == 1024 && s4.fxaa);

    // A file without a "render" section: true, nothing applied.
    check("write no-section config",
          write_file(CFG2_PATH, "{\"window\": {\"title\": \"x\"}}"));
    var s5 = render::default_settings();
    check("no-section true", render::settings_load_file(s5, CFG2_PATH));
    check("no-section untouched",
          s5.shadow_map_size == 1024 && s5.fxaa_threshold == 0.05);

    // Malformed JSON: false, nothing applied.
    check("write malformed config", write_file(CFG3_PATH, "{\"render\": "));
    var s6 = render::default_settings();
    check("malformed false", !render::settings_load_file(s6, CFG3_PATH));
    check("malformed untouched", s6.light_budget == 8);

    // An invalid key is skipped, the rest of the section applies.
    check("write bad-value config", write_file(CFG4_PATH,
          "{\"render\": {\"shadow_map_size\": 0, \"fxaa\": false}}"));
    var s7 = render::default_settings();
    check("bad-value true", render::settings_load_file(s7, CFG4_PATH));
    check("bad key skipped", s7.shadow_map_size == 1024);
    check("good key applied", !s7.fxaa);

    // The CLI layer — kebab-case + snake_case keys, bare bool toggles;
    // unknown / unparsable / positional args ignored (the engine's
    // config_apply_arg is silent about unknown keys too — the game may
    // hand the full argv to both layers).
    var s8 = render::default_settings();
    let applied = render::settings_apply_args(s8, [
        "game",
        "--shadow-map-size=256",
        "--fxaa-threshold=0.3",
        "--wireframe",
        "--light-budget=4",
        "--nope=1",
        "--fxaa=0.5",
        "positional",
    ]);
    check("cli applied count", applied == 4);
    check("cli kebab shadow_map_size", s8.shadow_map_size == 256);
    check("cli kebab fxaa_threshold", s8.fxaa_threshold == 0.3);
    check("cli bare toggle wireframe", s8.wireframe);
    check("cli light_budget", s8.light_budget == 4);
    check("cli rejected fxaa value ignored", s8.fxaa);

    var s9 = render::default_settings();
    let a9 = render::settings_apply_args(s9, ["game", "--fxaa_threshold=0.11"]);
    check("cli snake_case form", a9 == 1 && s9.fxaa_threshold == 0.11);

    var s10 = render::default_settings();
    let a10 = render::settings_apply_args(s10, ["game", "--fxaa"]);
    check("cli bare fxaa toggle", a10 == 1 && s10.fxaa);

    var s11 = render::default_settings();
    let a11 = render::settings_apply_args(s11,
                  ["game", "--shadow-map-size=abc"]);
    check("cli unparsable ignored", a11 == 0 && s11.shadow_map_size == 1024);

    // fxaa_frame — the FXAA uniform block packed from the settings +
    // the viewport extent (the block post_fxaa.slang reflects).
    var sf = render::default_settings(); // fxaa on, threshold 0.05
    let f = render::fxaa_frame(sf, 256, 256);
    check("fxaa_frame enabled", f[0] == 1.0);
    let e05 = 0.05 as f32;
    check("fxaa_frame threshold", f[1] == e05);
    check("fxaa_frame span_max", f[2] == 8.0);
    check("fxaa_frame pad", f[3] == 0.0);
    let inv = (1.0 / 256.0) as f32; // 2^-8 — exact in f32
    check("fxaa_frame inv_res", f[4] == inv && f[5] == inv);
    check("fxaa_frame tail pad", f[6] == 0.0 && f[7] == 0.0);
    render::settings_set(sf, "fxaa", 0.0);
    let f2 = render::fxaa_frame(sf, 256, 256);
    check("fxaa_frame off", f2[0] == 0.0);
    check("fxaa_frame threshold kept when off", f2[1] == e05);
}

// --- part B: the light budget cvar (CPU-only) ---------------------------------------

fn part_b() {
    // Four point lights in the view; the budget cvar the game feeds
    // light_list_build with decides how many survive: budget 2 keeps
    // 2 (the count header), budget 8 keeps all 4, and the block grows
    // with the budget (the reflected layout's 16 floats per record).
    let view = look_at(vec3<f64> { 0.0, 0.0, 3.0 },
                       vec3<f64> { 0.0, 0.0, 0.0 },
                       vec3<f64> { 0.0, 1.0, 0.0 });
    let proj = perspective(FOV, 1.0, NEAR, FAR);
    let vp = mul(proj, view);
    scene::clear();
    let xs: f64[4] = [-0.5, 0.5, -0.5, 0.5];
    let ys: f64[4] = [-0.5, -0.5, 0.5, 0.5];
    var i: i64 = 0;
    while i < 4 {
        let e = scene::entity_new();
        var t = scene::Transform { .. };
        t.pos = vec3<f64> { xs[i], ys[i], 0.0 };
        scene::transform_set(e, t);
        var lt = scene::Light { .. };
        lt.kind = scene::LIGHT_POINT;
        lt.intensity = 5.0;
        lt.range = 10.0;
        scene::light_set(e, lt);
        i += 1;
    }
    let lb2 = scene::light_list_build(vp, 2);
    check("budget 2 keeps 2", lb2[0] == 2.0);
    let lb8 = scene::light_list_build(vp, 8);
    check("budget 8 keeps all 4", lb8[0] == 4.0);
    check("block scales with budget", lb8.len == lb2.len + 16 * 6);
    // The scene is cleared again in main (the chain frames want the
    // empty-scene light list).
}

fn main() {
    // --- parts A + B: pure CPU, they run with or without a device -----
    part_a();
    part_b();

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
    let fmt_ok = fmt == 37 || fmt == 43 || fmt == 44 || fmt == 50;
    check("swapchain format supported", fmt_ok);

    // --- camera, frame block, meshes --------------------------------------
    let view = look_at(vec3<f64> { 0.0, 0.0, 3.0 },
                       vec3<f64> { 0.0, 0.0, 0.0 },
                       vec3<f64> { 0.0, 1.0, 0.0 });
    let proj = perspective(FOV, W / H, NEAR, FAR);
    let vp = mul(proj, view);
    // The twin unprojects through the f32-rounded view*proj the GPU got
    // (142/144's), so its rays land on exactly the GPU's pixel centers.
    let vf = mat4_f32(view);
    let pf = mat4_f32(proj);
    let vp32 = mul(f32x16_to_mat4(pf), f32x16_to_mat4(vf));
    let inv_vp = inverse(vp32);

    // ZERO lights (144's invariant): the emissive strips/L are the
    // output exactly.
    scene::clear();
    let lights = scene::light_list_build(vp, 8);
    check("light list empty", lights[0] == 0.0);

    // The frame block (48 floats — the pbr_lights variant's layout).
    var frame48: f32[48] = [0.0; 48];
    var k:       i64    = 0;
    while k < 16 { frame48[k] = vf[k]; frame48[k + 16] = pf[k]; k += 1; }
    frame48[40] = 0.0; frame48[41] = 0.0; frame48[42] = 3.0; // cam_pos

    let lverts = l_verts();
    let lidx: u32[12] = [0, 1, 2, 0, 2, 3, 4, 5, 6, 4, 6, 7];
    let lmesh = assets::mesh_upload(d.handle, lverts, 8, lidx, 12);
    check("L mesh upload", lmesh.handle != 0);
    check("L mesh waited", assets::mesh_wait(lmesh));
    let qverts = quad_verts();
    let qidx: u32[6] = [0, 1, 2, 0, 2, 3];
    let quad = assets::mesh_upload(d.handle, qverts, 4, qidx, 6);
    check("quad mesh upload", quad.handle != 0);
    check("quad mesh waited", assets::mesh_wait(quad));

    // --- the post chain's resources (144's) --------------------------------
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
    var rp_ldr = render::render_pass_create_offscreen(d, 37, 0);
    check("ldr offscreen pass", rp_ldr.handle != 0);
    let ldr = render::texture_create_color(d, info.width, info.height, 37);
    check("ldr texture (RGBA8)", ldr != 0);
    var fb_ldr = render::framebuffer_create_offscreen(d, rp_ldr, ldr, 0,
                                                      info.width,
                                                      info.height);
    check("ldr framebuffer", fb_ldr.handle != 0);
    var rp_present = render::render_pass_create(d, fmt, 0);
    check("present pass", rp_present.handle != 0);
    var pipe_scene = render::mesh_pipeline_lights(d, rp_scene);
    check("mesh lights pipeline", pipe_scene.handle != 0);
    var pipe_tonemap = render::post_tonemap_pipeline(d, rp_ldr);
    check("tonemap pipeline", pipe_tonemap.handle != 0);
    var pipe_fxaa = render::post_fxaa_pipeline(d, rp_present);
    check("fxaa pipeline", pipe_fxaa.handle != 0);
    let post_samp = assets::sampler_create(d.handle, assets::FILTER_LINEAR,
                    assets::FILTER_LINEAR, assets::WRAP_CLAMP_TO_EDGE,
                    assets::WRAP_CLAMP_TO_EDGE, 1);
    check("post sampler", post_samp != 0);
    let rb = render::readback_create(d, sc, info.width, info.height);
    check("readback", rb.handle != 0);
    var fbh: u64[>..] = [];
    var fi:  i32      = 0;
    while fi < info.image_count {
        var fb = render::framebuffer_create(d, rp_present, sc, fi);
        if fb.handle != 0 { fbh.push(fb.handle); }
        fi = fi + 1;
    }
    check("framebuffers", fbh.len == info.image_count);

    // --- part C: the wireframe + bounds debug draws ------------------------
    let m = l_twin(inv_vp, W, H);
    var n_l:     i64 = 0;
    var n_notch: i64 = 0;
    var n_out:   i64 = 0;
    var py: i64 = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let c = m[py * W + px];
            if c == 0 { n_l += 1; } else if c == 1 { n_notch += 1; }
            else { n_out += 1; }
            px += 1;
        }
        py += 1;
    }
    check("L on screen", n_l > 1000);
    check("notch on screen", n_notch > 500);
    check("outside on screen", n_out > 500);

    let g_solid, sd, stri_s, sv_s = l_frame(sc, rp_scene, rp_ldr,
                  rp_present, pipe_scene, pipe_tonemap, pipe_fxaa,
                  fb_scene, fb_ldr, fbh, rb, hdr, ldr, post_samp,
                  lmesh.handle, frame48, lights, render::DRAW_SOLID,
                  2000000000, W, H);
    let g_wire, wd, stri_w, sv_w = l_frame(sc, rp_scene, rp_ldr,
                  rp_present, pipe_scene, pipe_tonemap, pipe_fxaa,
                  fb_scene, fb_ldr, fbh, rb, hdr, ldr, post_samp,
                  lmesh.handle, frame48, lights, render::DRAW_WIREFRAME,
                  2000000000, W, H);
    let g_bnds, bd, stri_b, sv_b = l_frame(sc, rp_scene, rp_ldr,
                  rp_present, pipe_scene, pipe_tonemap, pipe_fxaa,
                  fb_scene, fb_ldr, fbh, rb, hdr, ldr, post_samp,
                  lmesh.handle, frame48, lights, render::DRAW_BOUNDS,
                  2000000000, W, H);

    // The frame stats counters (the M6 profiler's data): 3 recorded
    // draws per chain frame (mesh + tonemap + FXAA); triangles only
    // from the solid mesh draw (4 tris) + the two post draws (1 each);
    // vertices = the mode's index count (solid 12, wireframe 24,
    // bounds 24) + the posts' 3 each.
    check("solid stats (3 draws / 6 tris / 18 verts)",
          sd == 3 && stri_s == 6 && sv_s == 18);
    check("wireframe stats (3 draws / 2 tris / 30 verts)",
          wd == 3 && stri_w == 2 && sv_w == 30);
    check("bounds stats (3 draws / 2 tris / 30 verts)",
          bd == 3 && stri_b == 2 && sv_b == 30);

    // Solid: the L fills exactly — bright inside the L, black in the
    // notch AND outside the box (the concave fixture is on screen and
    // the notch is genuinely empty).
    let nb_solid = count_bright_cls(g_solid, m, W, H, 0);
    check("solid: L bright", nb_solid > 1000);
    check("solid: notch black", count_bright_cls(g_solid, m, W, H, 1) == 0);
    check("solid: outside black", count_bright_cls(g_solid, m, W, H, 2) == 0);

    // Wireframe: lines, not fill — the lazy LINE_LIST twin + the
    // mesh's edge index buffer rasterize (bright pixels exist, all on
    // the mesh), far fewer than the solid fill (a fill would be
    // ~nb_solid; the edges land at ~5% of it), and the frames differ
    // hugely. (Lavapipe's line rasterization covers one row/col per
    // line — empirically the L's side for every edge of this fixture —
    // so the wireframe's bright pixels are all cls-0; the notch- and
    // silhouette-side coverage is not checkable head-on. The bounds
    // mode's box edges DO cross the notch — checkable, below.)
    check("wireframe: lines rasterize", count_bright(g_wire, W, H) > 0);
    check("wireframe: lines on the mesh",
          count_bright_cls(g_wire, m, W, H, 0) > 100);
    check("wireframe: not fill (< 1/4 of the solid)",
          count_bright(g_wire, W, H) < nb_solid / 4);
    check("wireframe: frame differs from solid",
          count_diff(g_solid, g_wire, W, H) > 1000);

    // Bounds: the AABB box's edges cross the notch (world x=1 / y=1
    // edges land on the notch-side pixel row/col) — pixels the solid
    // frame cannot light (no geometry there) DO light up in the bounds
    // frame; the frames differ.
    check("bounds: notch lights up (box crosses empty space)",
          count_bright_cls(g_bnds, m, W, H, 1) > 0);
    check("bounds: frame differs from solid",
          count_diff(g_solid, g_bnds, W, H) > 10);

    // --- part D: the FXAA threshold through the chain -----------------------
    // The console preset's threshold is a cvar (fxaa_threshold): at
    // 0.95 — above the frame's max luma range (the hottest strip is
    // aces(4) ~ 0.91) — every pixel's 3x3 range is under the threshold
    // -> the exact center sample everywhere -> byte-identical to
    // fxaa-off. At 0.05 the corners blend (144's pinned diff).
    let g_off = strips_frame(sc, rp_scene, rp_ldr, rp_present,
                  pipe_scene, pipe_tonemap, pipe_fxaa, fb_scene, fb_ldr,
                  fbh, rb, hdr, ldr, post_samp, quad.handle, frame48,
                  lights, 2000000000, 0.05, 0.0, W, H);
    let g_lo = strips_frame(sc, rp_scene, rp_ldr, rp_present,
                  pipe_scene, pipe_tonemap, pipe_fxaa, fb_scene, fb_ldr,
                  fbh, rb, hdr, ldr, post_samp, quad.handle, frame48,
                  lights, 2000000000, 0.05, 1.0, W, H);
    let g_hi = strips_frame(sc, rp_scene, rp_ldr, rp_present,
                  pipe_scene, pipe_tonemap, pipe_fxaa, fb_scene, fb_ldr,
                  fbh, rb, hdr, ldr, post_samp, quad.handle, frame48,
                  lights, 2000000000, 0.95, 1.0, W, H);
    check("fxaa threshold 0.95 == off (byte-identical)",
          count_diff(g_off, g_hi, W, H) == 0);
    check("fxaa threshold 0.05 differs from off",
          count_diff(g_off, g_lo, W, H) > 8);
    check("fxaa threshold 0.05 differs from 0.95",
          count_diff(g_lo, g_hi, W, H) > 8);

    print("OK render settings v1");
}
