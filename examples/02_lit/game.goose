// M2 demo (M2-T7, the M2 exit criterion): the shadowed lighting testbed —
// the full M2 stack in one runnable thing:
//
//   * multi-light (M2-T1/T2): one directional sun + one spot + one
//     point light, scene-managed (Light entities -> light_list_build's
//     per-view culled storage block, budget from the settings),
//   * shadows (M2-T3/T4): the sun's cascaded shadow atlas (scene::
//     cascade_fit, one draw group per tile) + the spot's cone-frustum
//     atlas (scene::spot_shadow_pack, ADR-12), through the
//     pbr_lights_shadows variant; the point light is unshadowed fill,
//   * the HDR post chain (M2-T5): scene -> RGBA16F offscreen -> ACES
//     tonemap -> FXAA -> present,
//   * render settings (M2-T6): the config.json "render" section +
//     --kebab-case CLI overrides feed every knob below (cascade count /
//     map size / biases -> the fits, light_budget -> the light list,
//     fxaa + threshold -> the post block, wireframe/bounds -> the debug
//     draw modes), and the stats counters print every 60 frames (the
//     M6 profiler's data source).
//
// The scene is a procedural testbed (ground + a wall + three boxes):
// known geometry means the golden verifier can reason about where the
// shadows fall without re-deriving a glTF's layout. The M1 demo
// (examples/01_scene) covers the scene-container/glTF/IBL side; this
// one is the lighting side. There is no sky and no IBL here: the
// shader's variants offer PBR_LIGHTS, PBR_IBL and PBR_LIGHTS+SHADOWS
// but no three-way combination, and the milestone is about the lights.
//
// Rendering is environment-adaptive (engine::init's surface choice, as
// in 00/01):
//   - window + Vulkan surface (real GPU, CI's Xvfb): windowed, UNCAPPED
//     — walk the testbed (the manual checklist), close the window to
//     exit;
//   - no window surface (display-less CI run): VK_EXT_headless_surface,
//     capped at FRAME_CAP frames, golden screenshot saved;
//   - no Vulkan at all: window-only mode — capped, no screenshot; in
//     windowless mode a failed render setup is FATAL (exit 1): the CI
//     golden gate must not pass on a stale golden.ppm.
// With --validation (or "validation": true in the config) the run ends
// FATAL unless the render added zero Vulkan validation errors over init —
// the CI validation-clean gate (the ICD enumeration noise is baselined
// out first, test_swapchain's pattern).
//
// Run from the repo root (program args go after `--`; goose run otherwise
// treats them as its own options):
//   goose run examples/02_lit/game.goose                       (windowed walk)
//   goose run examples/02_lit/game.goose -- --wireframe        (debug draw)
//   goose run examples/02_lit/game.goose -- --shadow-map-size=512 \
//       --fxaa-threshold=0.2 --light-budget=4                  (cvar overrides)
// Golden gate:
//   python3 tools/verify_lit_golden.py golden.ppm
import engine from "../..";
import engine.render;
import engine.assets;
import engine.scene;
import engine.camera;
import vec;   // normalize
import mat;   // mul
import quat;  // rotation, compose

// --- level constants -----------------------------------------------------------

// The sun's direction TOWARD the light (mesh_pbr's convention): high,
// on the far (-z) side, slightly left — so the boxes' shadows sweep
// toward the camera (+z, +x) across the floor, into the golden's view.
const SUN_X: f64 = -0.35;
const SUN_Y: f64 = 0.62;
const SUN_Z: f64 = -0.70;

// The spot: high on the camera's side, shining down-and-away over the
// boxes (the entity's world -Z is the shine direction — the rotation
// turns +Z onto the negated aim, 142's convention). Warm-white.
const SPOT_POS:   vec3<f64> = vec3<f64> { 3.5, 4.5, 2.5 };
const SPOT_AIM:   vec3<f64> = vec3<f64> { 0.0, 0.5, -1.5 };
const SPOT_INNER: f64       = 14.0;
const SPOT_OUTER: f64       = 26.0;
const SPOT_RANGE: f64       = 16.0;
const SPOT_INT:   f64       = 150.0; // inverse-square: ~3 at the boxes' ~7 m
// The spot atlas: 2x2 tiles of 256^2 (142's geometry — the cvars'
// shadow_map_size is the CASCADE atlas's tile edge; the spot atlas is
// fixed, ADR-12 packs it at 512).
const SPOT_ATLAS: i64 = 512;
const SPOT_TILES: i64 = 2;

// The point light: warm unshadowed fill near the boxes' left flank.
const PT_POS:   vec3<f64> = vec3<f64> { -3.0, 1.2, 0.5 };
const PT_INT:   f64       = 20.0;
const PT_RANGE: f64       = 9.0;

const SUN_INT: f64 = 3.0;

// The golden camera pose: eye height 1.7 m, centred, looking down -z
// at the boxes + wall (the default yaw). The verifier's region gates
// assume it.
const CAM_X:   f64 = 0.0;
const CAM_Y:   f64 = 1.7;
const CAM_Z:   f64 = 6.0;
const CAM_FAR: f64 = 60.0;

// The CI/headless frame cap: windowless runs must not spin forever.
const FRAME_CAP: u64 = 120;

// GLFW key codes (the event stream is a passthrough), as 01_scene's.
const KEY_W:      i32 = 87;
const KEY_A:      i32 = 65;
const KEY_S:      i32 = 83;
const KEY_D:      i32 = 68;
const KEY_SPACE:  i32 = 32;
const KEY_C:      i32 = 67;
const KEY_LSHIFT: i32 = 340;
const KEY_ESCAPE: i32 = 256;
const KEY_MAX:    i32 = 512;
const GLFW_PRESS: i32 = 1;
const MOUSE_LEFT: i32 = 0;

// --- helpers --------------------------------------------------------------------

// Column-major mat4 (stdlib layout) -> 16 std140 floats (01's).
fn mat4_f32(m: vec4<f64>[4]) -> f32[16] {
    return [m[0].x as f32, m[0].y as f32, m[0].z as f32, m[0].w as f32,
            m[1].x as f32, m[1].y as f32, m[1].z as f32, m[1].w as f32,
            m[2].x as f32, m[2].y as f32, m[2].z as f32, m[2].w as f32,
            m[3].x as f32, m[3].y as f32, m[3].z as f32, m[3].w as f32];
}

// --- the testbed's geometry -------------------------------------------------------

// 40x40 ground at y=0, +Y normals (141's perimeter-order quad).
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

// The backdrop wall: x in [-20, 20], y in [0, 6], at z = -5, facing
// +Z (the camera side). Same perimeter-order fan as the ground.
fn wall_verts() -> f32[>..] {
    var out: f32[>..] = [];
    out.resize(4 * assets::MESH_VERTEX_FLOATS, 0.0);
    let wx: f32[4] = [-20.0, 20.0, 20.0, -20.0];
    let wy: f32[4] = [0.0, 0.0, 6.0, 6.0];
    var v: i64 = 0;
    while v < 4 {
        let o = v * assets::MESH_VERTEX_FLOATS;
        out[o] = wx[v];
        out[o + 1] = wy[v];
        out[o + 2] = -5.0;
        out[o + 3] = 0.0; out[o + 4] = 0.0; out[o + 5] = 1.0;
        out[o + 6] = 1.0; out[o + 7] = 0.0; out[o + 8] = 0.0; out[o + 9] = 1.0;
        v += 1;
    }
    return out;
}

// The unit cube (141's: 24 verts, flat per-face normals, tangent +x,
// zero UVs) — the three boxes instance it at different scales/positions
// through their world matrices.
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

// A material block (141/145's 16-float layout): albedo vec4, metallic,
// roughness, emissive vec3 (zero — the lights do the work here).
fn mat_block(r: f64, g: f64, b: f64) -> f32[16] {
    return [r as f32, g as f32, b as f32, 1.0,
            0.0, 1.0,
            0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
            1.0, 1.0, 0.0, 0.0];
}

// --- the draw list ----------------------------------------------------------------
//
// Meshes are demo-side (the M1 demo covers the scene-container bridge;
// this one's scene entities carry the LIGHTS). Each entry: the mesh
// handle, the world matrix and the material block. The three boxes are
// the shadow casters (they draw into both shadow atlases); the ground
// and wall only receive.

struct Draw {
    mesh:   u64,
    world:  f32[16],
    mat:    f32[16],
    caster: bool,
}

fn main() {
    var v: u8[>..] = [];
    engine::version(v);
    print("engine ", v, " · M2 demo: shadowed lighting testbed");

    // --- config: defaults -> level file -> CLI (M0-T10's layering) ------------
    var cfg = engine::default_config();
    engine::load_config_file(cfg, "examples/02_lit/config.json");
    var cli: (const u8[:])[>..] = [];
    for a in args() { cli.push(a); }
    engine::config_apply_args(cfg, cli[..]);

    // The render settings (M2-T6): the SAME config.json's "render"
    // section (engine.goose's layer ignores it) + the same CLI argv
    // (kebab-case --key=value / bare toggles; unknown keys ignored).
    var s = render::default_settings();
    let cfg_ok = render::settings_load_file(s, "examples/02_lit/config.json");
    let n_args = render::settings_apply_args(s, cli[..]);
    if !cfg_ok { print("WARN: config.json render section unreadable — defaults"); }
    var map_size = s.shadow_map_size;   // one cascade tile's edge (px)
    var cascades = s.shadow_cascades;   // 1..4
    var atlas: i64 = 2 * map_size;      // the 2x2 cascade atlas
    var mode = render::DRAW_SOLID;
    if s.wireframe { mode = render::DRAW_WIREFRAME; }
    if s.bounds { mode = render::DRAW_BOUNDS; }
    let const_bias = s.shadow_const_bias;
    let slope_scale = s.shadow_slope_scale;
    print("settings: map ", map_size, " cascades ", cascades,
          " bias ", const_bias, "/", slope_scale,
          " budget ", s.light_budget,
          " fxaa ", if s.fxaa { 1.0 } else { 0.0 },
          " thr ", s.fxaa_threshold,
          " exposure ", s.exposure,
          " mode ", mode, " (", n_args, " CLI overrides)");

    // --- init: window (or headless fallback) + device + swapchain --------------
    guard engine::init(cfg) else { print("engine init failed"); return; }
    var sc = engine::swapchain();
    var d = engine::device();
    var w = engine::window();

    // The validation baseline (test_swapchain's pattern): the loader
    // forwards ICD init failures (a broken / GPU-less ICD, e.g. radeon on
    // a software-only box) as ERROR-severity debug messages during physical
    // device enumeration, so the count is already nonzero by the time init
    // returns. The render gate below is the DELTA over setup + the loop —
    // the ICD noise is baselined out, exactly as test_swapchain baselines
    // verr0 before its swapchain lifecycle.
    var verr0: i64 = 0;
    if cfg.validation && d.handle != 0 {
        verr0 = render::validation_errors(d);
    }

    // --- the scene: three Light entities (the light list's source) --------------
    scene::clear();
    // The sun: directional, shadows on; the rotation turns the world
    // +Z axis (the toward-light convention) onto TOWARD.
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
    // The spot: world -Z is the shine direction (the rotation turns +Z
    // onto the negated aim — 142's convention).
    let spot_e = scene::entity_new();
    var t_spot = scene::Transform { .. };
    t_spot.pos = SPOT_POS;
    let aim = normalize(SPOT_AIM - SPOT_POS);
    t_spot.rot = rotation(vec3<f64> { 0.0, 0.0, 1.0 },
                          vec3<f64> { -aim.x, -aim.y, -aim.z });
    scene::transform_set(spot_e, t_spot);
    var lt_spot = scene::Light { .. };
    lt_spot.kind = scene::LIGHT_SPOT;
    lt_spot.color = vec3<f64> { 1.0, 0.95, 0.85 };
    lt_spot.intensity = SPOT_INT;
    lt_spot.range = SPOT_RANGE;
    lt_spot.inner_deg = SPOT_INNER;
    lt_spot.outer_deg = SPOT_OUTER;
    lt_spot.shadows = true;
    scene::light_set(spot_e, lt_spot);
    // The point: warm unshadowed fill.
    let pt_e = scene::entity_new();
    var t_pt = scene::Transform { .. };
    t_pt.pos = PT_POS;
    scene::transform_set(pt_e, t_pt);
    var lt_pt = scene::Light { .. };
    lt_pt.kind = scene::LIGHT_POINT;
    lt_pt.color = vec3<f64> { 1.0, 0.62, 0.3 };
    lt_pt.intensity = PT_INT;
    lt_pt.range = PT_RANGE;
    scene::light_set(pt_e, lt_pt);

    // --- render setup (only when a swapchain exists) ------------------------------
    var rp = render::RenderPass { handle: 0, error: [] };
    var rp_d = render::RenderPass { handle: 0, error: [] };
    var rp_scene = render::RenderPass { handle: 0, error: [] };
    var rp_ldr = render::RenderPass { handle: 0, error: [] };
    var rp_present = render::RenderPass { handle: 0, error: [] };
    var pipe = render::Pipeline { handle: 0, uniform_size: 0, error: [] };
    var pipe_d = render::Pipeline { handle: 0, uniform_size: 0, error: [] };
    var pipe_tonemap = render::Pipeline { handle: 0, uniform_size: 0, error: [] };
    var pipe_fxaa = render::Pipeline { handle: 0, uniform_size: 0, error: [] };
    var fbh: u64[>..] = [];
    var rb = render::Readback { handle: 0, error: [] };
    var sw: i32 = 0;
    var sh: i32 = 0;
    var rendered = false;
    var draws:       Draw[>..] = [];
    var hdr:         u64       = 0;
    var ldr:         u64       = 0;
    var depth_scene: u64       = 0;
    var sun_map:     u64       = 0;
    var spot_map:    u64       = 0;
    var fb_scene_h:  u64       = 0;
    var fb_ldr_h:    u64       = 0;
    var fb_sun_h:    u64       = 0;
    var fb_spot_h:   u64       = 0;
    var samp_shadow: u64       = 0;
    var post_samp:   u64       = 0;

    if sc.handle != 0 && d.handle != 0 {
        let info = render::info(sc);
        sw = info.width;
        sh = info.height;
        print("swapchain: ", sw, "x", sh, " · ", info.image_count,
              " images · fmt ", info.format);
        let fmt = info.format;

        // The meshes: ground + wall + the unit cube (the boxes instance
        // it).
        let gverts = ground_verts();
        let gidx: u32[6] = [0, 1, 2, 0, 2, 3];
        let ground_mesh = assets::mesh_upload(d.handle, gverts, 4, gidx, 6);
        let wverts = wall_verts();
        let wall_mesh = assets::mesh_upload(d.handle, wverts, 4, gidx, 6);
        let cverts = cube_verts();
        let cidx: u32[36] = [
            0, 1, 2, 0, 2, 3, 4, 5, 6, 4, 6, 7,
            8, 9, 10, 8, 10, 11, 12, 13, 14, 12, 14, 15,
            16, 17, 18, 16, 18, 19, 20, 21, 22, 20, 22, 23,
        ];
        let cube_mesh = assets::mesh_upload(d.handle, cverts, 24, cidx, 36);
        rendered = ground_mesh.handle != 0 && wall_mesh.handle != 0
                && cube_mesh.handle != 0
                && assets::mesh_wait(ground_mesh)
                && assets::mesh_wait(wall_mesh) && assets::mesh_wait(cube_mesh);
        if !rendered {
            print("FATAL: mesh upload failed: ", assets::last_error());
            engine::shutdown();
            exit(1);
        }

        // The draw list: ground, wall, three boxes (casters). The boxes'
        // world matrices scale the unit cube (translate * scale — the
        // shadow silhouettes stay axis-aligned).
        let w_ground = mat4_f32(compose(vec3<f64> { 0.0, 0.0, 0.0 },
                                        quat<f64> { 0.0, 0.0, 0.0, 1.0 },
                                        vec3<f64> { 1.0, 1.0, 1.0 }));
        draws.push(Draw { mesh: ground_mesh.handle, world: w_ground,
                          mat: mat_block(0.55, 0.55, 0.58), caster: false });
        let w_wall = mat4_f32(compose(vec3<f64> { 0.0, 0.0, 0.0 },
                                      quat<f64> { 0.0, 0.0, 0.0, 1.0 },
                                      vec3<f64> { 1.0, 1.0, 1.0 }));
        draws.push(Draw { mesh: wall_mesh.handle, world: w_wall,
                          mat: mat_block(0.70, 0.68, 0.65), caster: false });
        draws.push(Draw { mesh: cube_mesh.handle,
                          world: mat4_f32(compose(
                              vec3<f64> { -1.2, 0.5, -1.0 },
                              quat<f64> { 0.0, 0.0, 0.0, 1.0 },
                              vec3<f64> { 1.0, 1.0, 1.0 })),
                          mat: mat_block(0.90, 0.90, 0.90), caster: true });
        draws.push(Draw { mesh: cube_mesh.handle,
                          world: mat4_f32(compose(
                              vec3<f64> { 0.8, 0.75, -2.0 },
                              quat<f64> { 0.0, 0.0, 0.0, 1.0 },
                              vec3<f64> { 1.5, 1.5, 1.5 })),
                          mat: mat_block(0.75, 0.25, 0.20), caster: true });
        draws.push(Draw { mesh: cube_mesh.handle,
                          world: mat4_f32(compose(
                              vec3<f64> { 2.2, 0.4, -0.2 },
                              quat<f64> { 0.0, 0.0, 0.0, 1.0 },
                              vec3<f64> { 0.8, 0.8, 0.8 })),
                          mat: mat_block(0.25, 0.40, 0.75), caster: true });

        // The main pass's target is the post chain's RGBA16F scene
        // target (145's chain): the meshes + depth render there, the
        // tonemap pass reads it into the LDR target, FXAA presents.
        rp_scene = render::render_pass_create_offscreen(d, 97, 126);
        rp_ldr = render::render_pass_create_offscreen(d, 37, 0);
        rp_present = render::render_pass_create(d, fmt, 0);
        // The shadow passes share one depth-only render pass over the
        // two atlases (one begin_pass per atlas, 141/142's shape).
        rp_d = render::render_pass_create_depth(d, 126);
        pipe = render::mesh_pipeline_lights_shadows(d, rp_scene);
        pipe_d = render::shadow_depth_pipeline(d, rp_d);
        pipe_tonemap = render::post_tonemap_pipeline(d, rp_ldr);
        pipe_fxaa = render::post_fxaa_pipeline(d, rp_present);
        rendered = rp_scene.handle != 0 && rp_ldr.handle != 0
                && rp_present.handle != 0 && rp_d.handle != 0
                && pipe.handle != 0 && pipe_d.handle != 0
                && pipe_tonemap.handle != 0 && pipe_fxaa.handle != 0;

        hdr = render::texture_create_color(d, info.width, info.height, 97);
        ldr = render::texture_create_color(d, info.width, info.height, 37);
        depth_scene = render::texture_create_depth(d, info.width,
                                                   info.height);
        sun_map = render::texture_create_depth(d, atlas as i32,
                                               atlas as i32);
        spot_map = render::texture_create_depth(d, SPOT_ATLAS as i32,
                                                SPOT_ATLAS as i32);
        var fb_scene = render::Framebuffer { handle: 0, error: [] };
        var fb_ldr = render::Framebuffer { handle: 0, error: [] };
        var fb_sun = render::Framebuffer { handle: 0, error: [] };
        var fb_spot = render::Framebuffer { handle: 0, error: [] };
        if hdr != 0 && ldr != 0 && depth_scene != 0 && sun_map != 0
                && spot_map != 0 {
            fb_scene = render::framebuffer_create_offscreen(d, rp_scene, hdr,
                                                            depth_scene,
                                                            info.width,
                                                            info.height);
            fb_ldr = render::framebuffer_create_offscreen(d, rp_ldr, ldr, 0,
                                                          info.width,
                                                          info.height);
            fb_sun = render::framebuffer_create_depth(d, rp_d, sun_map,
                                                      atlas as i32,
                                                      atlas as i32);
            fb_spot = render::framebuffer_create_depth(d, rp_d, spot_map,
                                                       SPOT_ATLAS as i32,
                                                       SPOT_ATLAS as i32);
            rendered = fb_scene.handle != 0 && fb_ldr.handle != 0
                    && fb_sun.handle != 0 && fb_spot.handle != 0;
            fb_scene_h = fb_scene.handle;
            fb_ldr_h = fb_ldr.handle;
            fb_sun_h = fb_sun.handle;
            fb_spot_h = fb_spot.handle;
        }

        // The samplers: nearest + clamp for the shadow atlases (the PCF
        // taps are exact texel reads), linear for the post chain.
        samp_shadow = assets::sampler_create(d.handle,
                      assets::FILTER_NEAREST, assets::FILTER_NEAREST,
                      assets::WRAP_CLAMP_TO_EDGE, assets::WRAP_CLAMP_TO_EDGE,
                      1);
        post_samp = assets::sampler_create(d.handle, assets::FILTER_LINEAR,
                    assets::FILTER_LINEAR, assets::WRAP_CLAMP_TO_EDGE,
                    assets::WRAP_CLAMP_TO_EDGE, 1);
        rendered = rendered && samp_shadow != 0 && post_samp != 0;

        rb = render::readback_create(d, sc, sw, sh);
        rendered = rendered && rb.handle != 0;
        var i: i32 = 0;
        while i < info.image_count {
            var fb = render::framebuffer_create(d, rp_present, sc, i);
            if fb.handle != 0 { fbh.push(fb.handle); }
            i = i + 1;
        }
        rendered = rendered && fbh.len == info.image_count;
        if !rendered { print("render setup failed — loop runs window-only"); }
    } else {
        print("no swapchain (no Vulkan runtime?) — window-only mode");
    }

    // Windowless runs must fail loudly (the CI golden gate must not pass
    // on a stale golden.ppm); windowed runs degrade like 00/01.
    if !rendered && (engine::headless() || w.handle == 0) {
        print("FATAL: render setup failed in windowless mode");
        engine::shutdown();
        exit(1);
    }
    var capped = engine::headless() || !rendered;

    // --- camera: the FP controller over the window's event stream ----------------
    var cam = camera::camera_new();
    cam.pos = vec3<f64> { CAM_X, CAM_Y, CAM_Z };
    cam.far = CAM_FAR;
    var st = camera::fp_new(w.handle, false);

    var held: bool[>..] = [];
    held.resize(KEY_MAX as i64, false);
    var inp = camera::FrameInput { .. };
    var cur_x: f64 = 0.0;
    var cur_y: f64 = 0.0;
    var cur_valid = false;
    var total_dt: f64 = 0.0;

    // The texture/sampler lists in the SHADOWS variant's binding order:
    // the five base pairs stay on fallbacks (no textures here); the
    // sun's cascade atlas + the spot's atlas ride slots 5/6; both
    // sampler slots (16/18) share the nearest sampler.
    var tex7:   u64[>..] = [0, 0, 0, 0, 0, sun_map, spot_map];
    var samp7:  u64[>..] = [0, 0, 0, 0, 0, samp_shadow, samp_shadow];
    var none64: u64[>..] = [];
    var noneF:  f32[>..] = [];
    var stub4:  f32[4]   = [0.0, 0.0, 0.0, 0.0];
    // The tonemap block: fixed exposure 1.0 (settings.exposure 1 = the
    // v1.1 adaptive mode, a no-op until then) + the ACES curve (0).
    var tframe: f32[4] = [1.0, 0.0, 0.0, 0.0];

    // --- run: input -> camera -> fits -> shadow passes -> chain -------------------
    engine::run() { dt => {
        total_dt = total_dt + dt;
        if capped && engine::frame_count() >= FRAME_CAP {
            engine::request_close();
        }
        inp = camera::FrameInput { .. };
        let was_captured = st.captured;
        for ev in w.events {
            match ev {
                Key kk => {
                    if kk.key >= 0 && kk.key < KEY_MAX {
                        held[kk.key as i64] = kk.action != 0;
                    }
                    if kk.key == KEY_ESCAPE && kk.action == GLFW_PRESS {
                        inp.capture_pressed = true;
                    }
                },
                MouseButton b => {
                    if b.button == MOUSE_LEFT && b.action == GLFW_PRESS
                            && !st.captured {
                        inp.capture_pressed = true;
                    }
                },
                Cursor c => {
                    if st.captured {
                        if cur_valid {
                            inp.mouse_dx = inp.mouse_dx + (c.x as f64 - cur_x);
                            inp.mouse_dy = inp.mouse_dy + (c.y as f64 - cur_y);
                        }
                        cur_x = c.x as f64;
                        cur_y = c.y as f64;
                        cur_valid = true;
                    }
                },
                _ => {},
            }
        }
        if held[KEY_W as i64] { inp.forward = inp.forward + 1.0; }
        if held[KEY_S as i64] { inp.forward = inp.forward - 1.0; }
        if held[KEY_D as i64] { inp.right = inp.right + 1.0; }
        if held[KEY_A as i64] { inp.right = inp.right - 1.0; }
        if held[KEY_SPACE as i64] { inp.up = inp.up + 1.0; }
        if held[KEY_C as i64] { inp.up = inp.up - 1.0; }
        inp.sprint = held[KEY_LSHIFT as i64];
        camera::update(cam, st, inp, dt);
        if st.captured != was_captured { cur_valid = false; }

        let idx = engine::frame_image_index();
        // The render is GUARDED, not early-returned: a block's bare
        // `return` exits main (the function this block is written in),
        // not the frame — see docs/known-issues/bare-return-in-block.md.
        // `rendered` verified the pipelines/framebuffers/readback and
        // `idx` is this frame's swapchain image; when either fails the
        // block falls through to its end (input + camera above ran —
        // the window-only degradation).
        if rendered && idx >= 0 && idx < fbh.len {
            // The stats counters (M6's profiler data source): reset per
            // frame, printed every 60.
            render::stats_reset();
            scene::world_update();

            let W = sc.width as i64;
            let H = sc.height as i64;
            let view = camera::view(cam);
            let proj = camera::projection(cam, (sc.width as f64) / (sc.height as f64));
            let vp = mul(proj, view);
            let vf = mat4_f32(view);
            let pf = mat4_f32(proj);

            // The fits — ONE result feeds each atlas's depth pass AND the
            // frame block's shadow regions (the writer and the sampler can
            // never disagree).
            let toward = normalize(vec3<f64> { SUN_X, SUN_Y, SUN_Z });
            let cv = scene::cascade_fit(view, proj, toward, cascades,
                                        map_size, const_bias, slope_scale);
            let slots, dropped = scene::spot_shadow_pack(vp, s.light_budget,
                                                         scene::SPOT_SHADOW_SLOTS,
                                                         SPOT_ATLAS, SPOT_TILES,
                                                         const_bias, slope_scale);
            if dropped > 0 {
                print("WARN: ", dropped, " spot light(s) dropped (budget)");
            }

            // The light block: built at the settings' budget (the cull +
            // the slot assignment), then zero-padded to the shader's full
            // permutation size — draw_mesh's size check is exact, and the
            // shader's loop bound is the header's count, so the pad is
            // never read.
            var lights = scene::light_list_build(vp, s.light_budget);
            while lights.len < 136 { lights.push(0.0); }

            // The SHADOWS variant's frame block (141/142's 228-float
            // layout): view/proj + cam_pos, the cascade region from cv,
            // the spot region from slots.
            var frame228: f32[228] = [0.0; 228];
            var k:        i64      = 0;
            while k < 16 { frame228[k] = vf[k]; frame228[k + 16] = pf[k]; k += 1; }
            frame228[40] = cam.pos.x as f32;
            frame228[41] = cam.pos.y as f32;
            frame228[42] = cam.pos.z as f32;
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

            // The engine's run loop owns the frame boundary (begin_frame
            // before the block, end_frame + present after): the block
            // records passes into the frame image engine::frame_image_index
            // handed back (01_scene's contract).
            var fb = render::Framebuffer { handle: fbh[idx as i32], error: [] };

            // --- the sun's cascade atlas: one draw group per cascade tile --
            var fb_sun = render::Framebuffer { handle: fb_sun_h, error: [] };
            render::begin_pass(sc, rp_d, fb_sun, 0, 0,
                               atlas as u32, atlas as u32, 0.0, 0.0, 0.0, 1.0);
            render::pipeline_new_frame(pipe_d);
            c = 0;
            while c < cv.count {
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
                // Cascade k rides tile (k % 2, k / 2) — the offset the
                // shader adds to the local uv (141's convention).
                let col = c % 2;
                let row = c / 2;
                render::set_viewport_scissor(sc, (col * map_size) as i32,
                                             (row * map_size) as i32,
                                             map_size as u32, map_size as u32);
                var dk: i64 = 0;
                while dk < draws.len {
                    if draws[dk].caster {
                        render::draw_mesh(sc, pipe_d, draws[dk].mesh, stub4,
                                          sframe, none64, none64,
                                          draws[dk].world, noneF);
                    }
                    dk += 1;
                }
                c += 1;
            }
            render::end_pass(sc);

            // --- the spot atlas: one draw group per ACTIVE slot --------------
            var fb_spot = render::Framebuffer { handle: fb_spot_h, error: [] };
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
                    var dk: i64 = 0;
                    while dk < draws.len {
                        if draws[dk].caster {
                            render::draw_mesh(sc, pipe_d, draws[dk].mesh, stub4,
                                              sframe, none64, none64,
                                              draws[dk].world, noneF);
                        }
                        dk += 1;
                    }
                }
                sl += 1;
            }
            render::end_pass(sc);

            // The atlases' write -> read dependencies before sampling.
            render::barrier_depth_read(sc, sun_map);
            render::barrier_depth_read(sc, spot_map);

            // --- the scene pass: the testbed into the HDR target --------------
            var fb_scene = render::Framebuffer { handle: fb_scene_h, error: [] };
            render::begin_pass(sc, rp_scene, fb_scene, 0, 0,
                               W as u32, H as u32, 0.0, 0.0, 0.0, 1.0);
            render::pipeline_new_frame(pipe);
            var dk: i64 = 0;
            while dk < draws.len {
                render::draw_mesh_ex(sc, pipe, draws[dk].mesh, mode,
                                     draws[dk].mat, frame228, tex7, samp7,
                                     draws[dk].world, lights);
                dk += 1;
            }
            render::end_pass(sc);

            // --- the post chain: tonemap -> FXAA -> present (145's shape) ----
            render::barrier_color_read(sc, hdr);
            var fb_ldr = render::Framebuffer { handle: fb_ldr_h, error: [] };
            var tex1:  u64[>..] = [hdr];
            var samp1: u64[>..] = [post_samp];
            render::begin_pass(sc, rp_ldr, fb_ldr, 0, 0,
                               W as u32, H as u32, 0.0, 0.0, 0.0, 1.0);
            render::pipeline_new_frame(pipe_tonemap);
            render::draw_post(sc, pipe_tonemap, tframe, tex1, samp1);
            render::end_pass(sc);

            render::barrier_color_read(sc, ldr);
            let fframe = render::fxaa_frame(s, W as i32, H as i32);
            var tex2:  u64[>..] = [ldr];
            var samp2: u64[>..] = [post_samp];
            render::begin_pass(sc, rp_present, fb, 0, 0,
                               W as u32, H as u32, 0.0, 0.0, 0.0, 1.0);
            render::pipeline_new_frame(pipe_fxaa);
            render::draw_post(sc, pipe_fxaa, fframe, tex2, samp2);
            render::end_pass(sc);

            render::readback_record(rb, sc, idx as i32);

            // The stats overlay data (M6's profiler source): every 60 frames.
            let fc = engine::frame_count();
            if fc % 60 == 0 {
                var stt = render::RenderStats { draw_calls: 0, triangles: 0,
                                                vertices: 0 };
                render::stats_get(stt);
                print("stats: ", stt.draw_calls, " draws · ", stt.triangles,
                      " tris · ", stt.vertices, " verts");
            }
        }
    } };
    print("frames: ", engine::frame_count(), " · sim time: ", total_dt);
    if total_dt > 0.0 {
        print("avg fps: ", (engine::frame_count()) / total_dt,
              " (informational)");
    }

    // --- golden screenshot: the last recorded frame -> PPM ------------------------
    if rendered {
        if render::wait_idle(sc, 1000000000) != 0 {
            print("wait_idle: ", render::last_error());
        }
        if engine::headless() {
            if render::readback_save_ppm(rb, "golden.ppm") == 0 {
                print("golden screenshot: golden.ppm (", sw, "x", sh, ")");
            } else {
                print("golden screenshot failed: ", render::last_error());
            }
        }
    }

    // --- the validation gate (the CI validation-clean run) ------------------------
    // The DELTA over setup + the render loop (verr0 baselined the ICD
    // enumeration noise above, test_swapchain's pattern). A clean M2 render
    // — cascade + spot shadow passes, the HDR post chain, the FXAA present —
    // adds zero validation errors. (Where the Khronos validation layer is
    // not installed the messenger still runs but reports nothing, so this
    // holds there too, as in test_swapchain.)
    if cfg.validation && rendered {
        let verr = render::validation_errors(d) as i64;
        let delta = verr - verr0;
        if delta > 0 {
            print("FATAL: ", delta, " Vulkan validation error(s) during render");
            engine::shutdown();
            exit(1);
        }
        print("validation clean (0 errors during render; ",
              verr0, " ICD-noise baselined)");
    }

    // --- teardown: render objects first (no cascade), then the engine -------------
    // The last frames may still be on the GPU.
    if rendered { let _ = render::wait_idle(sc, 1000000000); }
    render::readback_destroy(rb);
    var i: i64 = 0;
    while i < fbh.len {
        var fb = render::Framebuffer { handle: fbh[i], error: [] };
        render::framebuffer_destroy(fb);
        i = i + 1;
    }
    for h in [fb_scene_h, fb_ldr_h, fb_sun_h, fb_spot_h] {
        var fb = render::Framebuffer { handle: h, error: [] };
        render::framebuffer_destroy(fb);
    }
    for h in [hdr, ldr, depth_scene, sun_map, spot_map] {
        var t = default<assets::Texture>();
        t.handle = h;
        assets::texture_destroy(t);
    }
    if samp_shadow != 0 { assets::sampler_destroy(samp_shadow); }
    if post_samp != 0 { assets::sampler_destroy(post_samp); }
    var dk: i64 = 0;
    while dk < draws.len {
        let gm = default<assets::GpuMesh>();
        gm.handle = draws[dk].mesh;
        assets::mesh_destroy(gm);   // double-destroy is a safe no-op
        dk += 1;
    }
    render::pipeline_destroy(pipe_fxaa);
    render::pipeline_destroy(pipe_tonemap);
    render::pipeline_destroy(pipe_d);
    render::pipeline_destroy(pipe);
    render::render_pass_destroy(rp_present);
    render::render_pass_destroy(rp_ldr);
    render::render_pass_destroy(rp_scene);
    render::render_pass_destroy(rp_d);
    engine::shutdown();
    print("bye");
}
