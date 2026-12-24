// M7-T2 benchmark: the R-NF-1 reference scene, measured (R-NF-1/2).
//
// The scene (PLAN M7-T2's fixed scene, REQUIREMENTS R-NF-1):
//   * 200 skinned characters (bench_char.glb: a 9,800-tri sphere bound
//     to a 32-joint spine; 200 * 9800 = 1.96M tris, inside the 2M
//     ceiling). Each frame every character runs the full CPU skin path
//     — anim::pose_at_into (the allocation-free twin, R-NF-2) into one
//     reused pose buffer, anim::skeleton_palette into one reused
//     palette, one skinned draw_mesh — with a per-character phase so
//     the crowd animates out of sync. Characters render through the
//     pbr_skin pipeline (the SKINNING+PBR_LIGHTS binding-14 collision
//     is documented in render.goose; a combined permutation must move
//     one of the two — out of M7-T2's scope, recorded in the results).
//   * 8 static props (the same sphere, unskinned) on the
//     pbr_lights_ibl_shadows pipeline — the full PBR_LIGHTS + PBR_IBL
//     + SHADOWS permutation — and the ground plane: the light list's
//     direct term, the split-sum IBL terms and both shadow atlases.
//   * 1 sun + 7 spots, all shadows=true (8 shadow-casting lights per
//     R-NF-1; the engine packs the sun + 4 spot slots —
//     SPOT_SHADOW_SLOTS — the remaining 3 degrade to lit, the
//     documented gap in the results doc).
//   * IBL from test/fixtures/sky_equirect.png (the prefiltered cube
//     chain the scene pass binds at the env slot).
//
// The measurement (PLAN M7-T2: "profile with the M6-T11 tools,
// optimize hot spots, record results"):
//   * CPU ms per frame: eng_now_ns() around the frame block's work
//     (the same clock the profiler folds into its EMAs).
//   * GPU ms per frame: render::gpu_frame_ns — the timestamp pair the
//     device resolves K frames late (frames-in-flight); the mean over
//     the run is the honest GPU cost (the pipeline delay only shifts
//     which frame a sample belongs to, not the distribution).
//   * draws/triangles per frame: render::stats_reset/stats_get.
//   * VRAM: render::memory_stats — the cumulative device-byte counter
//     (a conservative peak bound; steady-state frames allocate nothing,
//     R-REN-11). Sampled after setup (the baseline) and at the end
//     (the peak).
//   * The frame-time distribution: every frame's CPU/GPU ms lands in
//     an array; the summary reports mean/median/p95/p99/min/max and
//     the 60 FPS pass/fail (p95 <= 16.67 ms).
//
// Modes: the engine opens a window when a display exists (windowed,
// vsync OFF — uncapped is the honest measurement) and falls back to
// VK_EXT_headless_surface when none does (CI, display-less boxes);
// engine::headless() reports which ran. The frame count is fixed
// (--frames, default 600; --warmup, default 60, excluded from stats)
// and the run stops itself with engine::request_close().
//
// Flags (unknown flags are ignored by the engine/settings layers):
//   --frames=N     measured frames after the warmup (default 600)
//   --warmup=N     warmup frames, excluded from stats (default 60)
//   --width=N      framebuffer width  (default 1920 — R-NF-1's 1080p)
//   --height=N     framebuffer height (default 1080)
//   --chars=N      crowd size (default 200 — R-NF-1's ceiling)
//   --nocull       draw every character (skip the frustum cull)
//   --json=PATH    write the machine-readable results (default
//                  build/bench-m7-t2.json)
//   plus every render::settings_apply_args flag (--shadow-map-size,
//   --shadow-cascades, --light-budget, ... — 02_lit's set).
//
// Run (repo root):
//   goose run tools/bench/bench.goose
//   LD_LIBRARY_PATH=/usr/lib/x86_64-linux-gnu goose run tools/bench/bench.goose
//     (the RADV workaround — the results doc records which device ran)
import engine from "../..";
import engine.render;
import engine.assets;
import engine.anim;
import engine.scene;
import engine.geometry;
import mat;   // mul, look_at, perspective
import quat;  // rotation
import vec;   // normalize
import math;  // cos, sin, PI
import os;    // args, write_file

extern fn eng_now_ns() -> u64 = "eng_now_ns";

// --- the scene's fixed geometry -------------------------------------------------

const CHAR_GLTF: const u8[:] = "test/fixtures/gltf/bench_char.glb";
const SKY_EQ:    const u8[:] =
    embed_file("../../test/fixtures/sky_equirect.png");

// The crowd grid: 20 x 10, 2.5 m apart, centred on the origin; the
// sphere's centre sits at y = 0.8 so its bottom touches the ground.
const GRID_X:  i64 = 20;
const GRID_Z:  i64 = 10;
const SPACING: f64 = 2.5;
const CHAR_R:  f64 = 0.8;  // the fixture's sphere radius (cull margin)

// The 8 props: two rows flanking the crowd — the shadow casters (the
// characters cast none; no skinned depth variant — the results doc's
// gap). Flat [x,y,z] triples, scale 1.4 keeps them prop-sized.
const PROP_POS: f64[24] = [
    -14.0, 1.12, -8.0, 14.0, 1.12, -8.0,
    -14.0, 1.12, 8.0, 14.0, 1.12, 8.0,
    0.0, 1.12, -14.0, 0.0, 1.12, 14.0,
    -20.0, 1.12, 0.0, 20.0, 1.12, 0.0,
];
const PROP_SCALE: f64 = 1.4;

const GROUND_HALF: f64 = 40.0;

// The sun's direction TOWARD the light (mesh_pbr's convention) and the
// spot ring: 7 spots at 18 m, 7 m up, aimed at the field centre — all
// shadows=true (R-NF-1's 8 shadow-casting lights: 1 sun + 7 spots).
const SUN_X:       f64 = -0.35;
const SUN_Y:       f64 = 0.62;
const SUN_Z:       f64 = -0.70;
const SUN_INT:     f64 = 3.0;
const SPOT_N:      i64 = 7;
const SPOT_RADIUS: f64 = 18.0;
const SPOT_HEIGHT: f64 = 7.0;
const SPOT_INT:    f64 = 250.0; // inverse-square: ~0.8 at the 18 m ring
const SPOT_RANGE:  f64 = 45.0;
const SPOT_INNER:  f64 = 18.0;
const SPOT_OUTER:  f64 = 30.0;

// The spot atlas: 2x2 tiles of 256^2 (02_lit/142's geometry).
const SPOT_ATLAS: i64 = 512;
const SPOT_TILES: i64 = 2;

// The IBL cube: 64-face equirect -> 3-level prefiltered chain.
const SKY_FACE:   i64 = 64;
const SKY_LEVELS: i64 = 3;

// The camera: fixed, high behind the -z edge, looking over the crowd.
const CAM_POS: vec3<f64> = vec3<f64> { 0.0, 6.0, -30.0 };
const CAM_AIM: vec3<f64> = vec3<f64> { 0.0, 1.0, 0.0 };
const CAM_FOV: f64       = 1.0471975511965976; // 60 degrees
const CAM_FAR: f64       = 200.0;

// The 60 FPS budget (R-NF-1's p95 gate).
const FRAME_BUDGET_MS: f64 = 16.6667;

// --- small helpers --------------------------------------------------------------

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

fn mat4_f32(m: vec4<f64>[4]) -> f32[16] {
    return [m[0].x as f32, m[0].y as f32, m[0].z as f32, m[0].w as f32,
            m[1].x as f32, m[1].y as f32, m[1].z as f32, m[1].w as f32,
            m[2].x as f32, m[2].y as f32, m[2].z as f32, m[2].w as f32,
            m[3].x as f32, m[3].y as f32, m[3].z as f32, m[3].w as f32];
}

// A translation x scale matrix (column-major f32[16]) — the props'
// world push.
fn world_ts(x: f64, y: f64, z: f64, s: f64) -> f32[16] {
    return [s as f32, 0.0, 0.0, 0.0,
            0.0, s as f32, 0.0, 0.0,
            0.0, 0.0, s as f32, 0.0,
            x as f32, y as f32, z as f32, 1.0];
}

// The pi-th prop's 16-float world matrix out of the flat array
// (draw_mesh takes an f32[:] slice — the 16-float window).
fn prop_world_sub(pw: f32[:], pi: i64) -> f32[16] {
    var m: f32[16] = [0.0; 16];
    var i: i64     = 0;
    while i < 16 { m[i] = pw[pi * 16 + i]; i += 1; }
    return m;
}

// "--key=value" -> the value as i64 (-1 when the key is absent or the
// value is not all digits). Byte-wise prefix compare — the parser's
// only string ops (no slice syntax needed).
fn arg_val(arg: const u8[:], key: const u8[:]) -> i64 {
    if arg.len <= key.len + 1 { return -1; }
    var i: i64 = 0;
    while i < key.len {
        if arg[i] != key[i] { return -1; }
        i += 1;
    }
    if arg[key.len] != 61 { return -1; } // '='
    var n: i64 = 0;
    var k = key.len + 1;
    while k < arg.len {
        let c = arg[k] as i64 - 48;
        if c < 0 || c > 9 { return -1; }
        n = n * 10 + c;
        k += 1;
    }
    return n;
}

// Insertion sort (the sample arrays are <= a few thousand elements).
fn sort_f64(a: f64[>..]&) {
    var i: i64 = 1;
    while i < a.len {
        let v = a[i];
        var j = i - 1;
        while j >= 0 && a[j] > v {
            a[j + 1] = a[j];
            j -= 1;
        }
        a[j + 1] = v;
        i += 1;
    }
}

// Percentile of a SORTED array (nearest-rank).
fn pct(sorted: f64[:], p: f64) -> f64 {
    if sorted.len == 0 { return 0.0; }
    var i = (p * (sorted.len - 1.0) + 0.5) as i64;
    if i < 0 { i = 0; }
    if i >= sorted.len { i = sorted.len - 1; }
    return sorted[i];
}

// The summary stats of one ms array: mean/median/p95/p99/min/max.
// gpu_ms arrays may hold -1 (no timestamp support) — those frames are
// excluded (n reports how many landed).
struct MsStats {
    mean: f64, median: f64, p95: f64, p99: f64,
    min:  f64, max: f64, n: i64,
}

fn ms_stats(a: f64[:]) -> MsStats {
    var s = MsStats { mean: 0.0, median: 0.0, p95: 0.0, p99: 0.0,
                      min: 0.0, max: 0.0, n: 0 };
    var keep: f64[>..] = [];
    var i:    i64      = 0;
    while i < a.len {
        if a[i] >= 0.0 {
            keep.push(a[i]);
            if s.n == 0 || a[i] < s.min { s.min = a[i]; }
            if a[i] > s.max { s.max = a[i]; }
            s.mean = s.mean + a[i];
            s.n += 1;
        }
        i += 1;
    }
    if s.n == 0 { return s; }
    s.mean = s.mean / s.n;
    sort_f64(keep);
    s.median = pct(keep, 0.5);
    s.p95 = pct(keep, 0.95);
    s.p99 = pct(keep, 0.99);
    return s;
}

// Fixed-3-decimal JSON number (str() on an f64 is precision-dependent;
// the bench pins the shape). Negatives clamp to 0 (a frame time is
// never negative; the gpu -1 sentinel is filtered before this).
fn jnum(x: f64) -> u8[>..] {
    var scaled = (x * 1000.0 + 0.0000001) as i64;
    if scaled < 0 { scaled = 0; }
    let ip = scaled / 1000;
    let fp = scaled % 1000;
    var out: u8[>..] = [];
    let head = str(ip);
    for b in 0..head.len { out.push(head[b]); }
    out.push(46); // '.'
    let d2 = str(fp / 100);
    let d1 = str((fp / 10) % 10);
    let d0 = str(fp % 10);
    for b in 0..d2.len { out.push(d2[b]); }
    for b in 0..d1.len { out.push(d1[b]); }
    for b in 0..d0.len { out.push(d0[b]); }
    return out;
}

fn jpush(buf: u8[>..]&, s: const u8[:]) {
    for b in 0..s.len { buf.push(s[b]); }
}

// --- the scene build -------------------------------------------------------------

// The ground: one 80x80 m quad, +Y normal (the engine's interleaved
// {pos3, nrm3, tan4, uv2} format; CCW-from-above winding).
fn ground_mesh_data() -> f32[>..], u32[>..] {
    var v: f32[>..] = [];
    v.resize(4 * assets::MESH_VERTEX_FLOATS, 0.0);
    let h = GROUND_HALF as f32;
    let corners: f32[8] = [-h, -h, h, -h, h, h, -h, h];
    var i: i64 = 0;
    while i < 4 {
        let o = i * assets::MESH_VERTEX_FLOATS;
        v[o] = corners[2 * i];
        v[o + 1] = 0.0;
        v[o + 2] = corners[2 * i + 1];
        v[o + 3] = 0.0; v[o + 4] = 1.0; v[o + 5] = 0.0;  // normal +Y
        v[o + 6] = 1.0; v[o + 7] = 0.0; v[o + 8] = 0.0; v[o + 9] = 1.0;
        i += 1;
    }
    var idx: u32[>..] = [];
    idx.resize(6, 0);
    idx[0] = 0; idx[1] = 2; idx[2] = 1;
    idx[3] = 0; idx[4] = 3; idx[5] = 2;
    return v, idx;
}

fn main() {
    var v: u8[>..] = [];
    engine::version(v);
    print("engine ", v, " · M7-T2 benchmark: the R-NF-1 reference scene");

    // --- args (manual; the engine/settings layers take the rest) --------------
    var frames: i64 = 600;
    var warmup: i64 = 60;
    var width:  i32 = 1920;
    var height: i32 = 1080;
    var nchars: i64 = 200;
    var nocull = false;
    // The --json override buffer (an owned dynamic array — the default
    // path is an inline literal at the write site: a slice variable
    // must not stay live across engine::init's global reset, §5.1).
    var json_override: u8[>..]            = [];
    var cli:           (const u8[:])[>..] = [];
    for a in args() { cli.push(a); }
    var ai: i64 = 1;
    while ai < cli.len {
        let arg = cli[ai];
        var n = arg_val(arg, "--frames");
        if n > 0 { frames = n; }
        n = arg_val(arg, "--warmup");
        if n >= 0 { warmup = n; }
        n = arg_val(arg, "--width");
        if n > 0 { width = n as i32; }
        n = arg_val(arg, "--height");
        if n > 0 { height = n as i32; }
        n = arg_val(arg, "--chars");
        if n > 0 { nchars = n; }
        if arg == "--nocull" { nocull = true; }
        // --json=PATH takes any string (the digit parser above rejects
        // paths): a byte-wise prefix scan into the override buffer.
        let key = "--json=";
        if arg.len > key.len {
            var pre = true;
            var bi: i64 = 0;
            while bi < key.len {
                if arg[bi] != key[bi] { pre = false; }
                bi += 1;
            }
            if pre {
                json_override.resize(0, 0);
                var k2: i64 = 0;
                while k2 < arg.len - key.len {
                    json_override.push(arg[key.len + k2]);
                    k2 += 1;
                }
            }
        }
        ai += 1;
    }

    var cfg = engine::default_config();
    engine::config_apply_args(cfg, cli[..]);
    cfg.width = width;   // the engine layer has no width flag: re-pin
    cfg.height = height;
    cfg.vsync = false;   // uncapped: the honest measurement

    // The render settings (shadow params etc.): defaults + the CLI's
    // known flags (02_lit's pattern; unknown flags ignored).
    var s = render::default_settings();
    render::settings_apply_args(s, cli[..]);
    let map_size = s.shadow_map_size;
    let cascades = s.shadow_cascades;
    let atlas: i64 = 2 * map_size;
    let const_bias = s.shadow_const_bias;
    let slope_scale = s.shadow_slope_scale;
    let budget = s.light_budget;

    guard engine::init(cfg) else {
        print("FATAL: engine init failed");
        return;
    }
    var sc = engine::swapchain();
    var d = engine::device();
    if sc.handle == 0 || d.handle == 0 {
        print("FATAL: no swapchain/device");
        engine::shutdown();
        return;
    }
    let info = render::info(sc);
    let W = info.width as i64;
    let H = info.height as i64;
    print("mode: ", if engine::headless() { "headless" } else { "windowed" },
          " · ", W, "x", H, " · ", info.image_count, " images");
    print("scene: ", nchars, " chars (", 9800 * nchars, " tris) · 8 props",
          " · sun + ", SPOT_N, " spots · ", cascades, " cascades @ ",
          map_size, " · budget ", budget);
    print("frames: ", frames, " + ", warmup, " warmup · cull: ",
          if nocull { "off" } else { "on" });

    // --- the scene: the light entities (the light list's source) ---------------
    scene::clear();
    let sun_e = scene::entity_new();
    var t_sun = scene::Transform { .. };
    t_sun.rot = rotation(vec3<f64> { 0.0, 0.0, 1.0 },
                         normalize(vec3<f64> { SUN_X, SUN_Y, SUN_Z }));
    scene::transform_set(sun_e, t_sun);
    var lt_sun = scene::Light { .. };
    lt_sun.kind = scene::LIGHT_DIRECTIONAL;
    lt_sun.color = vec3<f64> { 1.0, 1.0, 1.0 };
    lt_sun.intensity = SUN_INT;
    lt_sun.shadows = true;
    scene::light_set(sun_e, lt_sun);
    var si: i64 = 0;
    while si < SPOT_N {
        let ang = 2.0 * PI * si / SPOT_N;
        let e = scene::entity_new();
        var t = scene::Transform { .. };
        let pos = vec3<f64> { SPOT_RADIUS * cos(ang), SPOT_HEIGHT,
                              SPOT_RADIUS * sin(ang) };
        t.pos = pos;
        let aim = normalize(CAM_AIM - pos);
        t.rot = rotation(vec3<f64> { 0.0, 0.0, 1.0 },
                         vec3<f64> { -aim.x, -aim.y, -aim.z });
        scene::transform_set(e, t);
        var lt = scene::Light { .. };
        lt.kind = scene::LIGHT_SPOT;
        lt.color = vec3<f64> { 1.0, 0.92 + 0.04 * (si % 2),
                               0.85 + 0.08 * (si % 3) };
        lt.intensity = SPOT_INT;
        lt.range = SPOT_RANGE;
        lt.inner_deg = SPOT_INNER;
        lt.outer_deg = SPOT_OUTER;
        lt.shadows = true;
        scene::light_set(e, lt);
        si += 1;
    }

    // --- the camera + the static fits (fixed camera, fixed lights: the
    //     cascade fit, the spot pack, the light list and both frame
    //     blocks are computed ONCE — the per-frame work is the crowd) ---
    let view = look_at(CAM_POS, CAM_AIM, vec3<f64> { 0.0, 1.0, 0.0 });
    let proj = perspective(CAM_FOV, (W as f64) / H,
                           0.1, CAM_FAR);
    let vp = mul(proj, view);
    let vf = mat4_f32(view);
    let pf = mat4_f32(proj);

    let toward = normalize(vec3<f64> { SUN_X, SUN_Y, SUN_Z });
    let cv = scene::cascade_fit(view, proj, toward, cascades,
                                map_size, const_bias, slope_scale);
    let slots, dropped = scene::spot_shadow_pack(vp, budget,
                                                 scene::SPOT_SHADOW_SLOTS,
                                                 SPOT_ATLAS, SPOT_TILES,
                                                 const_bias, slope_scale);
    if dropped > 0 {
        print("NOTE: ", dropped, " spot(s) beyond the ",
              scene::SPOT_SHADOW_SLOTS, " shadow slots (lit fallback)");
    }
    var lights = scene::light_list_build(vp, budget);
    while lights.len < 136 { lights.push(0.0); }

    // The SHADOWS-layout frame block (228 floats): the shared 48-float
    // prefix + the cascade region + the spot region (02_lit's writer,
    // verbatim — the layout the shader's reflection pins).
    var frame228: f32[228] = [0.0; 228];
    var k:        i64      = 0;
    while k < 16 { frame228[k] = vf[k]; frame228[k + 16] = pf[k]; k += 1; }
    frame228[40] = CAM_POS.x as f32;
    frame228[41] = CAM_POS.y as f32;
    frame228[42] = CAM_POS.z as f32;
    var c: i64 = 0;
    while c < cv.count {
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
    k = 0;
    while k < 96 { frame228[132 + k] = slots[k]; k += 1; }

    // The skin pipeline's frame block (the 48-float default layout:
    // view/proj + the pbr_skin variant's single-light default fragment
    // reads light_dir/light_color/cam_pos; the crowd's look comes from
    // the palette + this default light — 03_anim's writer).
    var frame48: f32[48] = [0.0; 48];
    k = 0;
    while k < 16 { frame48[k] = vf[k]; frame48[k + 16] = pf[k]; k += 1; }
    frame48[32] = 0.0; frame48[33] = 0.0; frame48[34] = 1.0;
    frame48[36] = 1.0; frame48[37] = 1.0; frame48[38] = 1.0;
    frame48[40] = CAM_POS.x as f32;
    frame48[41] = CAM_POS.y as f32;
    frame48[42] = CAM_POS.z as f32;

    // The frustum (the cull's source).
    let frustum = geometry::frustum_from_view_projection(vp);

    // --- render setup -----------------------------------------------------------
    var rp_scene = render::render_pass_create(d, info.format, 126);
    var rp_d = render::render_pass_create_depth(d, 126);
    check("render passes", rp_scene.handle != 0 && rp_d.handle != 0);

    var pipe_skin = render::mesh_pipeline_skin(d, rp_scene);
    var pipe_ls = render::mesh_pipeline_lights_ibl_shadows(d, rp_scene);
    var pipe_d = render::shadow_depth_pipeline(d, rp_d);
    check("pipelines", pipe_skin.handle != 0 && pipe_ls.handle != 0
          && pipe_d.handle != 0);
    if pipe_skin.handle == 0 { print(pipe_skin.error); }
    if pipe_ls.handle == 0 { print(pipe_ls.error); }

    // The character mesh (the fixture's skin path: gltf prim verts +
    // skin verts + indices, uploaded once — every character draws it).
    let doc = assets::gltf_load(CHAR_GLTF);
    if doc.handle == 0 {
        print("FATAL: gltf load: ", assets::last_error());
        engine::shutdown();
        return;
    }
    let skel = anim::skeleton_load(doc, 0);
    let clip = anim::clip_load(doc, 0, skel);
    if skel == 0 || clip == 0 {
        print("FATAL: skeleton/clip: ", anim::last_error());
        engine::shutdown();
        return;
    }
    let sverts = assets::gltf_prim_verts(doc, 0, 0);
    let sidx = assets::gltf_prim_indices(doc, 0, 0);
    let sskin = assets::gltf_prim_skin_verts(doc, 0, 0);
    let char_mesh = assets::mesh_upload_skin(d.handle, sverts,
                    sverts.len / assets::MESH_VERTEX_FLOATS, sskin,
                    sidx, sidx.len);
    check("char mesh", char_mesh.handle != 0 && assets::mesh_wait(char_mesh));

    // The ground (a static mesh_upload).
    let gv, gi = ground_mesh_data();
    let ground_mesh = assets::mesh_upload(d.handle, gv,
                    gv.len / assets::MESH_VERTEX_FLOATS, gi, gi.len);
    check("ground mesh",
          ground_mesh.handle != 0 && assets::mesh_wait(ground_mesh));

    // The IBL: the equirect fixture -> the prefiltered cube chain.
    let sky_img = assets::image_load_mem(SKY_EQ);
    check("sky fixture", sky_img.handle != 0);
    let chain = assets::cube_from_equirect(sky_img, SKY_FACE as i32,
                                           SKY_LEVELS as i32);
    let env_cube = assets::cube_upload(d.handle, chain, SKY_FACE as i32,
                                       SKY_LEVELS as i32, false);
    check("env cube", env_cube.handle != 0 && assets::texture_wait(env_cube));
    let samp_cube = assets::sampler_create(d.handle, assets::FILTER_LINEAR,
                                           assets::FILTER_LINEAR,
                                           assets::WRAP_CLAMP_TO_EDGE,
                                           assets::WRAP_CLAMP_TO_EDGE, 1);
    // The shadow atlases' sampler: nearest + clamp (02_lit's).
    let samp_shadow = assets::sampler_create(d.handle,
                                             assets::FILTER_NEAREST,
                                             assets::FILTER_NEAREST,
                                             assets::WRAP_CLAMP_TO_EDGE,
                                             assets::WRAP_CLAMP_TO_EDGE, 1);
    check("samplers", samp_cube != 0 && samp_shadow != 0);

    // The shadow atlases + their depth framebuffers (the raw-u64 maps
    // die with the device — 02_lit's teardown shape).
    let sun_map = render::texture_create_depth(d, atlas as i32,
                                               atlas as i32);
    let spot_map = render::texture_create_depth(d, SPOT_ATLAS as i32,
                                                SPOT_ATLAS as i32);
    check("shadow maps", sun_map != 0 && spot_map != 0);
    var fb_sun = render::framebuffer_create_depth(d, rp_d, sun_map,
                                                  atlas as i32,
                                                  atlas as i32);
    var fb_spot = render::framebuffer_create_depth(d, rp_d, spot_map,
                                                   SPOT_ATLAS as i32,
                                                   SPOT_ATLAS as i32);
    check("shadow framebuffers", fb_sun.handle != 0 && fb_spot.handle != 0);

    // The swapchain framebuffers.
    var fbh: u64[>..] = [];
    var fi:  i32      = 0;
    while fi < info.image_count {
        let fb = render::framebuffer_create(d, rp_scene, sc, fi);
        if fb.handle != 0 { fbh.push(fb.handle); }
        fi += 1;
    }
    check("swapchain framebuffers", fbh.len == info.image_count);

    // The props' world matrices (flat: pi * 16 stride).
    var prop_world: f32[>..] = [];
    prop_world.resize(8 * 16, 0.0);
    var pi: i64 = 0;
    while pi < 8 {
        let m = world_ts(PROP_POS[pi * 3], PROP_POS[pi * 3 + 1],
                         PROP_POS[pi * 3 + 2], PROP_SCALE);
        var mi: i64 = 0;
        while mi < 16 { prop_world[pi * 16 + mi] = m[mi]; mi += 1; }
        pi += 1;
    }
    let w_ground = world_ts(0.0, 0.0, 0.0, 1.0);
    let w_ident: f32[16] = [1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0,
                            0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0];

    // The scene pass's texture/sampler lists (8 pairs, ascending
    // binding order): albedo, metal-rough, normal, occlusion, emissive,
    // the env cube (12), the sun's shadow map (15), the spot atlas
    // (17). 0 = the pipeline fallback.
    var tex8: u64[>..] = [0, 0, 0, 0, 0, env_cube.handle,
                          sun_map, spot_map];
    var samp8: u64[>..] = [0, 0, 0, 0, 0, samp_cube,
                           samp_shadow, samp_shadow];
    // The skin pipeline: 5 pairs, all fallbacks (the palette rides the
    // lights slot — 03_anim's lists).
    var tex5:  u64[>..] = [0, 0, 0, 0, 0];
    var samp5: u64[>..] = [0, 0, 0, 0, 0];
    // The depth pipeline's empty lists + the 4-float material stub.
    var none64: u64[>..] = [];
    var noneF:  f32[>..] = [];
    var stub4:  f32[4]   = [0.0, 0.0, 0.0, 0.0];
    var mat_white: f32[16] = [1.0, 1.0, 1.0, 1.0,
                              0.0, 1.0,
                              0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
                              1.0, 1.0, 0.0, 0.0];

    // --- the crowd: positions + phases (deterministic) ------------------------
    var cpos: f64[>..] = [];
    cpos.resize(nchars * 3, 0.0);
    var cphase: f64[>..] = [];
    cphase.resize(nchars, 0.0);
    var ci: i64 = 0;
    while ci < nchars {
        let gx = ci % GRID_X;
        let gz = ci / GRID_X;
        cpos[ci * 3 + 0] = (gx - (GRID_X - 1) / 2.0) * SPACING;
        cpos[ci * 3 + 1] = CHAR_R;
        cpos[ci * 3 + 2] = (gz - (GRID_Z - 1) / 2.0) * SPACING;
        // The phase: a diagonal wave across the grid (the crowd ripples).
        cphase[ci] = ((gx + gz) % 8) * 0.25;
        ci += 1;
    }
    let clip_dur = anim::clip_duration(clip) as f64;

    // The reused CPU buffers (R-NF-2: no per-frame allocation).
    let njoints = anim::skeleton_joint_count(skel) as i64;
    var posebuf: f32[>..] = [];
    posebuf.resize(njoints * 10, 0.0);
    var pal: f32[>..] = [];
    pal.resize(1024, 0.0);

    // --- the run ----------------------------------------------------------------
    var cpu_ms:     f64[>..] = [];
    var gpu_ms:     f64[>..] = [];
    var draws_acc:  i64      = 0;
    var tris_acc:   i64      = 0;
    var drawn_acc:  i64      = 0;
    var frames_run: i64      = 0;
    var t_sim:      f64      = 0.0;
    // The per-stage CPU accumulators (ms, summed over the measured
    // frames — the breakdown the results doc's hot-spot table reads).
    var sh_acc: f64 = 0.0;           // the two shadow passes
    var cr_acc: f64 = 0.0;           // the crowd (pose+palette+cull+draw)
    var st_acc: f64 = 0.0;           // the statics + the frame tail
    var setup_ms = render::MemoryStats { bytes: 0, allocations: 0 };
    render::memory_stats(setup_ms);

    engine::run() { dt => {
        let fc = engine::frame_count() as i64;
        if fc > warmup + frames {
            // request_close ends the loop after this frame's present
            // (the block's work still runs, unmeasured). A bare
            // `return` here would NOT end the frame — it terminates
            // the whole program (verified against the v2026.6
            // compiler: a block's return escapes to main and exits
            // silently), so the block never returns early.
            engine::request_close();
        }
        // The engine calls the block only after a successful
        // begin_frame, so idx is a valid frame image (and
        // fbh.len == image_count was checked at setup) — no guard.
        let idx = engine::frame_image_index();
        let measuring = fc > warmup && fc <= warmup + frames;

        let t0 = eng_now_ns();
        render::stats_reset();
        t_sim = t_sim + dt;
        let t_sh = eng_now_ns();

        // --- the shadow passes (the 8 props; the characters cast none —
        //     no skinned depth variant, the results doc's gap) -----------
        render::begin_pass(sc, rp_d, fb_sun, 0, 0,
                           atlas as u32, atlas as u32, 0.0, 0.0, 0.0, 1.0);
        render::pipeline_new_frame(pipe_d);
        var cc: i64 = 0;
        while cc < cv.count {
            var sframe: f32[20] = [0.0; 20];
            var r:      i64     = 0;
            while r < 4 {
                let col4 = cv.vps[cc * 4 + r];
                sframe[r * 4] = col4.x as f32;
                sframe[r * 4 + 1] = col4.y as f32;
                sframe[r * 4 + 2] = col4.z as f32;
                sframe[r * 4 + 3] = col4.w as f32;
                r += 1;
            }
            sframe[16] = cv.params[cc * 4 + 0];
            sframe[17] = cv.params[cc * 4 + 1];
            sframe[18] = cv.params[cc * 4 + 2];
            sframe[19] = cv.params[cc * 4 + 3];
            let col = cc % 2;
            let row = cc / 2;
            render::set_viewport_scissor(sc, (col * map_size) as i32,
                                         (row * map_size) as i32,
                                         map_size as u32, map_size as u32);
            var pj: i64 = 0;
            while pj < 8 {
                render::draw_mesh(sc, pipe_d, char_mesh.handle, stub4,
                                  sframe, none64, none64,
                                  prop_world_sub(prop_world, pj), noneF);
                pj += 1;
            }
            cc += 1;
        }
        render::end_pass(sc);

        render::begin_pass(sc, rp_d, fb_spot, 0, 0,
                           SPOT_ATLAS as u32, SPOT_ATLAS as u32,
                           0.0, 0.0, 0.0, 1.0);
        render::pipeline_new_frame(pipe_d);
        var sl: i64 = 0;
        while sl < scene::SPOT_SHADOW_SLOTS {
            let frac = slots[80 + sl * 4 + 2];
            if frac > 0.0 {
                let col = sl % SPOT_TILES;
                let row = sl / SPOT_TILES;
                let edge = (SPOT_ATLAS / SPOT_TILES) as i32;
                render::set_viewport_scissor(sc, (col as i32) * edge,
                                             (row as i32) * edge,
                                             edge as u32, edge as u32);
                var sframe: f32[20] = [0.0; 20];
                var r:      i64     = 0;
                while r < 16 { sframe[r] = slots[sl * 16 + r]; r += 1; }
                sframe[16] = slots[64 + sl * 4 + 0];
                sframe[17] = slots[64 + sl * 4 + 1];
                sframe[18] = slots[64 + sl * 4 + 2];
                sframe[19] = slots[64 + sl * 4 + 3];
                var pj: i64 = 0;
                while pj < 8 {
                    render::draw_mesh(sc, pipe_d, char_mesh.handle, stub4,
                                      sframe, none64, none64,
                                      prop_world_sub(prop_world, pj), noneF);
                    pj += 1;
                }
            }
            sl += 1;
        }
        render::end_pass(sc);

        let t_sh2 = eng_now_ns();
        render::barrier_depth_read(sc, sun_map);
        render::barrier_depth_read(sc, spot_map);

        // --- the scene pass --------------------------------------------------
        var fb = render::Framebuffer { handle: fbh[idx as i32], error: [] };
        render::begin_pass(sc, rp_scene, fb, 0, 0, W as u32, H as u32,
                           0.0, 0.0, 0.0, 1.0);

        // The crowd: per character — pose, palette, cull, draw. The
        // pose + palette buffers are REUSED (R-NF-2's churn contract).
        let t_cr = eng_now_ns();
        render::pipeline_new_frame(pipe_skin);
        var drawn: i64 = 0;
        var qi:    i64 = 0;
        var alive = true;
        while qi < nchars && alive {
            var t = t_sim + cphase[qi];
            while t >= clip_dur { t -= clip_dur; }
            if !anim::pose_at_into(skel, clip, t as f32, posebuf) {
                print("FATAL: pose_at_into: ", anim::last_error());
                engine::request_close();
                alive = false;
            } else {
                // The placement rides the root joint's translation (the
                // palette carries world-space joints; skinned draws
                // never transform — 03_anim's contract).
                posebuf[0] = posebuf[0] + (cpos[qi * 3 + 0] as f32);
                posebuf[1] = posebuf[1] + (cpos[qi * 3 + 1] as f32);
                posebuf[2] = posebuf[2] + (cpos[qi * 3 + 2] as f32);
                if !anim::skeleton_palette(skel, posebuf, pal) {
                    print("FATAL: skeleton_palette: ",
                          anim::last_error());
                    engine::request_close();
                    alive = false;
                } else {
                    var visible = true;
                    if !nocull {
                        let cx = cpos[qi * 3 + 0];
                        let cy = cpos[qi * 3 + 1];
                        let cz = cpos[qi * 3 + 2];
                        let aabb = geometry::aabb_new(
                            vec3<f64> { cx - CHAR_R, cy - CHAR_R,
                                         cz - CHAR_R },
                            vec3<f64> { cx + CHAR_R, cy + CHAR_R,
                                         cz + CHAR_R });
                        if !geometry::frustum_aabb_overlap(frustum,
                                                           aabb) {
                            visible = false;
                        }
                    }
                    if visible {
                        render::draw_mesh(sc, pipe_skin,
                                          char_mesh.handle, mat_white,
                                          frame48, tex5, samp5, w_ident,
                                          pal);
                        drawn += 1;
                    }
                }
            }
            qi += 1;
        }

        // The statics: the ground + the 8 props (the full
        // lights + IBL + shadows permutation).
        let t_cr2 = eng_now_ns();
        render::pipeline_new_frame(pipe_ls);
        render::draw_mesh(sc, pipe_ls, ground_mesh.handle, mat_white,
                          frame228, tex8, samp8, w_ground, lights);
        var pj2: i64 = 0;
        while pj2 < 8 {
            render::draw_mesh(sc, pipe_ls, char_mesh.handle, mat_white,
                              frame228, tex8, samp8,
                              prop_world_sub(prop_world, pj2), lights);
            pj2 += 1;
        }
        render::end_pass(sc);

        // --- the measurement -------------------------------------------------
        var st = render::RenderStats { draw_calls: 0, triangles: 0,
                                       vertices: 0 };
        render::stats_get(st);
        let cpu = eng_now_ns();
        if measuring {
            cpu_ms.push((cpu - t0) as f64 / 1.0e6);
            sh_acc = sh_acc + (t_sh2 - t_sh) as f64 / 1.0e6;
            cr_acc = cr_acc + (t_cr2 - t_cr) as f64 / 1.0e6;
            st_acc = st_acc + (cpu - t_cr2) as f64 / 1.0e6;
            let g = render::gpu_frame_ns(sc);
            gpu_ms.push(if g < 0 { -1.0 } else { g as f64 / 1.0e6 });
            draws_acc = draws_acc + st.draw_calls;
            tris_acc = tris_acc + st.triangles;
            drawn_acc = drawn_acc + drawn;
            frames_run += 1;
        }
    } };

    // --- the summary -------------------------------------------------------------
    let cs = ms_stats(cpu_ms);
    let gs = ms_stats(gpu_ms);
    var mem = render::MemoryStats { bytes: 0, allocations: 0 };
    render::memory_stats(mem);

    print("");
    print("=== M7-T2 results (", frames_run, " measured frames ) ===");
    print("cpu ms: mean ", jnum(cs.mean), " median ", jnum(cs.median),
          " p95 ", jnum(cs.p95), " p99 ", jnum(cs.p99),
          " min ", jnum(cs.min), " max ", jnum(cs.max));
    print("gpu ms: mean ", jnum(gs.mean), " median ", jnum(gs.median),
          " p95 ", jnum(gs.p95), " p99 ", jnum(gs.p99),
          " min ", jnum(gs.min), " max ", jnum(gs.max),
          " (", gs.n, " samples)");
    if frames_run > 0 {
        print("draws/frame: ", draws_acc / frames_run,
              " · tris/frame: ", tris_acc / frames_run,
              " · chars drawn/frame: ", drawn_acc / frames_run,
              " of ", nchars);
        let fps_cpu = 1000.0 / cs.mean;
        let fps_gpu = if gs.mean > 0.0 { 1000.0 / gs.mean } else { 0.0 };
        print("fps: cpu ", jnum(fps_cpu), " · gpu ", jnum(fps_gpu));
        print("cpu breakdown ms: shadow ", jnum(sh_acc / frames_run),
              " · crowd ", jnum(cr_acc / frames_run),
              " · statics+tail ", jnum(st_acc / frames_run));
        // The gate: the frame rate is bounded by the SLOWER of the CPU
        // and GPU p95 (with N frames in flight the two overlap; the
        // present cadence follows the max). No timestamp support ->
        // the CPU p95 alone (documented in the results doc).
        var gate = cs.p95;
        if gs.n > 0 && gs.p95 > gate { gate = gs.p95; }
        print("60 FPS p95 gate: cpu ", jnum(cs.p95), " ms · gpu ",
              jnum(gs.p95), " ms (", gs.n, " samples) vs ",
              jnum(FRAME_BUDGET_MS), " ms — ",
              if gate <= FRAME_BUDGET_MS { "PASS" } else { "MISS" });
    }
    print("vram: ", mem.bytes, " bytes cumulative (",
          mem.allocations, " allocations) · setup baseline ",
          setup_ms.bytes, " bytes · runtime delta ",
          mem.bytes - setup_ms.bytes);
    var gate_all = cs.p95;
    if gs.n > 0 && gs.p95 > gate_all { gate_all = gs.p95; }
    print("60 FPS @1080p R-NF-1: ",
          if gate_all <= FRAME_BUDGET_MS { "MET" } else { "MISS" },
          " (worst p95 ", jnum(gate_all), " ms)");

    // --- the JSON -----------------------------------------------------------------
    var js: u8[>..] = [];
    jpush(js, "{\n");
    jpush(js, "  \"bench\": \"m7-t2\", \"mode\": \"");
    jpush(js, if engine::headless() { "headless" } else { "windowed" });
    jpush(js, "\",\n");
    jpush(js, "  \"width\": "); jpush(js, str(W));
    jpush(js, ", \"height\": "); jpush(js, str(H));
    jpush(js, ",\n");
    jpush(js, "  \"frames\": "); jpush(js, str(frames_run));
    jpush(js, ", \"warmup\": "); jpush(js, str(warmup));
    jpush(js, ", \"chars\": "); jpush(js, str(nchars));
    jpush(js, ", \"nocull\": ");
    jpush(js, if nocull { "true" } else { "false" });
    jpush(js, ",\n");
    jpush(js, "  \"draws_avg\": ");
    jpush(js, str(if frames_run > 0 { draws_acc / frames_run } else { 0 }));
    jpush(js, ", \"tris_avg\": ");
    jpush(js, str(if frames_run > 0 { tris_acc / frames_run } else { 0 }));
    jpush(js, ", \"chars_drawn_avg\": ");
    jpush(js, str(if frames_run > 0 { drawn_acc / frames_run } else { 0 }));
    jpush(js, ",\n");
    jpush(js, "  \"cpu_ms\": { \"mean\": "); jpush(js, jnum(cs.mean));
    jpush(js, ", \"median\": "); jpush(js, jnum(cs.median));
    jpush(js, ", \"p95\": "); jpush(js, jnum(cs.p95));
    jpush(js, ", \"p99\": "); jpush(js, jnum(cs.p99));
    jpush(js, ", \"min\": "); jpush(js, jnum(cs.min));
    jpush(js, ", \"max\": "); jpush(js, jnum(cs.max));
    jpush(js, " },\n");
    var fr: i64 = frames_run;
    if fr == 0 { fr = 1; }
    jpush(js, "  \"cpu_breakdown_ms\": { \"shadow\": ");
    jpush(js, jnum(sh_acc / fr));
    jpush(js, ", \"crowd\": "); jpush(js, jnum(cr_acc / fr));
    jpush(js, ", \"statics_tail\": "); jpush(js, jnum(st_acc / fr));
    jpush(js, " },\n");
    jpush(js, "  \"gpu_ms\": { \"mean\": "); jpush(js, jnum(gs.mean));
    jpush(js, ", \"median\": "); jpush(js, jnum(gs.median));
    jpush(js, ", \"p95\": "); jpush(js, jnum(gs.p95));
    jpush(js, ", \"p99\": "); jpush(js, jnum(gs.p99));
    jpush(js, ", \"min\": "); jpush(js, jnum(gs.min));
    jpush(js, ", \"max\": "); jpush(js, jnum(gs.max));
    jpush(js, ", \"n\": "); jpush(js, str(gs.n));
    jpush(js, " },\n");
    jpush(js, "  \"fps\": { \"cpu\": ");
    jpush(js, jnum(if cs.mean > 0.0 { 1000.0 / cs.mean } else { 0.0 }));
    jpush(js, ", \"gpu\": ");
    jpush(js, jnum(if gs.mean > 0.0 { 1000.0 / gs.mean } else { 0.0 }));
    jpush(js, " },\n");
    var gate_js = cs.p95;
    if gs.n > 0 && gs.p95 > gate_js { gate_js = gs.p95; }
    jpush(js, "  \"gate_ms\": "); jpush(js, jnum(gate_js));
    jpush(js, ", \"gate_pass\": ");
    jpush(js, if gate_js <= FRAME_BUDGET_MS { "true" } else { "false" });
    jpush(js, ",\n");
    jpush(js, "  \"vram_bytes\": "); jpush(js, str(mem.bytes));
    jpush(js, ", \"vram_allocations\": "); jpush(js, str(mem.allocations));
    jpush(js, ", \"setup_bytes\": "); jpush(js, str(setup_ms.bytes));
    jpush(js, "\n}\n");
    var jok = false;
    if json_override.len > 0 {
        jok = write_file(json_override, js);
    } else {
        jok = write_file("build/bench-m7-t2.json", js);
    }
    if jok {
        print("json written");
    } else {
        print("WARN: json unwritable");
    }

    // --- teardown -------------------------------------------------------------------
    var ti: i64 = 0;
    while ti < fbh.len {
        let fb2 = render::Framebuffer { handle: fbh[ti], error: [] };
        render::framebuffer_destroy(fb2);
        ti += 1;
    }
    render::pipeline_destroy(pipe_skin);
    render::pipeline_destroy(pipe_ls);
    render::pipeline_destroy(pipe_d);
    render::framebuffer_destroy(fb_sun);
    render::framebuffer_destroy(fb_spot);
    assets::texture_destroy(env_cube);
    assets::sampler_destroy(samp_cube);
    assets::sampler_destroy(samp_shadow);
    assets::mesh_destroy(char_mesh);
    assets::mesh_destroy(ground_mesh);
    render::render_pass_destroy(rp_scene);
    render::render_pass_destroy(rp_d);
    scene::clear();
    engine::shutdown();
}
