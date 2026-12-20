// M6-T4 integration: selection, gizmos & picking (R-EDIT-2).
//
// Two halves:
//   1. The CPU pick path end-to-end — real scene entities' world
//      transforms -> world AABBs (geometry::aabb_transform) -> the
//      projected screen point of each box's center -> screen_ray ->
//      pick_at must return THAT entity (and the gap between the boxes
//      must miss); pick_mouse rides the same math through the viewport
//      rect.
//   2. The overlays in the golden — the scene (two emissive boxes)
//      through the viewport's HDR -> tonemap -> LDR chain, presented
//      pixel-exact (FXAA passthrough) and read back: the selection
//      outline must appear (orange-dominant diff pixels), the hover
//      highlight must appear (gray diff pixels), and each gizmo mode's
//      draws must land (axis-colored diff pixels). The diffs are
//      frame-over-frame (the scene is deterministic — only the overlay
//      pixels change), and the channel asserts are dominant-channel
//      checks (format-agnostic: the swapchain may be UNORM or sRGB).
import engine from "../../..";
import engine.render;
import engine.assets;
import engine.scene;
import engine.editor;
import engine.camera;
import engine.geometry;
import mat;   // mul (the view*proj)
import vec;   // vec3
import math;  // radians

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

fn iabs(x: i64) -> i64 {
    if x < 0 { return -x; }
    return x;
}

const FMT_R8G8B8A8_UNORM: i32 = 37;
const FMT_R8G8B8A8_SRGB:  i32 = 43;
const FMT_B8G8R8A8_UNORM: i32 = 44;
const FMT_B8G8R8A8_SRGB:  i32 = 50;

fn mat4_f32(m: vec4<f64>[4]) -> f32[16] {
    return [m[0].x as f32, m[0].y as f32, m[0].z as f32, m[0].w as f32,
            m[1].x as f32, m[1].y as f32, m[1].z as f32, m[1].w as f32,
            m[2].x as f32, m[2].y as f32, m[2].z as f32, m[2].w as f32,
            m[3].x as f32, m[3].y as f32, m[3].z as f32, m[3].w as f32];
}

/// The unit cube (05_game's builder: 24 verts, flat per-face normals).
fn cube_verts() -> f32[>..] {
    var out: f32[>..] = [];
    out.resize(24 * assets::MESH_VERTEX_FLOATS, 0.0);
    let nrm: f64[18] = [
        1.0, 0.0, 0.0, -1.0, 0.0, 0.0,
        0.0, 1.0, 0.0, 0.0, -1.0, 0.0,
        0.0, 0.0, 1.0, 0.0, 0.0, -1.0,
    ];
    let cor: f64[72] = [
        0.5, -0.5, -0.5, 0.5, 0.5, -0.5, 0.5, 0.5, 0.5, 0.5, -0.5, 0.5,
        -0.5, -0.5, -0.5, -0.5, -0.5, 0.5, -0.5, 0.5, 0.5, -0.5, 0.5, -0.5,
        -0.5, 0.5, -0.5, -0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5, -0.5,
        -0.5, -0.5, -0.5, 0.5, -0.5, -0.5, 0.5, -0.5, 0.5, -0.5, -0.5, 0.5,
        -0.5, -0.5, 0.5, 0.5, -0.5, 0.5, 0.5, 0.5, 0.5, -0.5, 0.5, 0.5,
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

/// The frame's overlay config: which outlines/gizmo the scene pass draws.
struct FrameCfg {
    outline_sel:   bool      = false,     // the selection outline on box A
    outline_hover: bool      = false,     // the hover highlight on box B
    gizmo:         bool      = false,     // the gizmo
    gizmo_mode:    i32       = 0,         // GIZMO_TRANSLATE/ROTATE/SCALE
    gizmo_center:  vec3<f64> = vec3<f64> { 0.0, 0.0, 0.0 },
}

/// The scene's fixed draw data (the two boxes + the gizmo's meshes +
/// the pick AABBs); the per-frame overlay rides FrameCfg.
struct SceneDraw {
    cube:   u64,
    mat_a:  f32[16],
    mat_b:  f32[16],
    wa:     f32[16],
    wb:     f32[16],
    gm:     editor::GizmoMeshes,
    aabb_a: geometry::AABB,
    aabb_b: geometry::AABB,
    cfg:    FrameCfg,
}

/// One full frame: the scene (+ overlays) -> the viewport's HDR target
/// -> tonemap -> LDR -> the FXAA passthrough present -> the readback.
/// g receives the frame's pixels (W*H*4). 0 = the whole chain recorded.
fn run_frame(sc: render::Swapchain&, vg: editor::ViewportGpu&,
             sd:        SceneDraw&, frame48: const f32[:],
             lights:    const f32[:], rp_present: render::RenderPass&,
             pipe_fxaa: render::Pipeline&, fbh: const u64[:],
             rb: render::Readback&, W: i64, H: i64, g: u8[>..]&) -> i32 {
    let fidx = render::begin_frame(sc, 2000000000);
    if fidx < 0 { return -1; }
    var fb = render::Framebuffer { handle: fbh[fidx as i32], error: [] };
    // 1. The scene -> HDR (zero lights: each surface's output is its
    //    emissive exactly — 144's pin; the overlays are line draws).
    var rp_s = editor::viewport_rp_scene(vg);
    var fb_s = editor::viewport_fb_scene(vg);
    var p_s = editor::viewport_pipe_scene(vg);
    var tex5:  u64[>..] = [0, 0, 0, 0, 0];
    var samp5: u64[>..] = [0, 0, 0, 0, 0];
    if render::begin_pass(sc, rp_s, fb_s, 0, 0, W as u32, H as u32,
                          0.0, 0.0, 0.0, 1.0) != 0 { return -2; }
    render::pipeline_new_frame(p_s);
    if render::draw_mesh(sc, p_s, sd.cube, sd.mat_a, frame48,
                  tex5, samp5, sd.wa, lights) != 0 { return -3; }
    if render::draw_mesh(sc, p_s, sd.cube, sd.mat_b, frame48,
                  tex5, samp5, sd.wb, lights) != 0 { return -4; }
    if sd.cfg.outline_sel {
        if editor::outline_draw(sc, p_s, sd.gm.box.handle, sd.aabb_a,
                      true, frame48, tex5, samp5, lights) != 0 { return -5; }
    }
    if sd.cfg.outline_hover {
        if editor::outline_draw(sc, p_s, sd.gm.box.handle, sd.aabb_b,
                      false, frame48, tex5, samp5, lights) != 0 { return -6; }
    }
    if sd.cfg.gizmo {
        if editor::gizmo_draw(sc, p_s, sd.gm, sd.cfg.gizmo_center,
                      sd.cfg.gizmo_mode, editor::GIZMO_SIZE, frame48,
                      tex5, samp5, lights) != 0 { return -7; }
    }
    render::end_pass(sc);
    if render::barrier_color_read(sc, vg.hdr) != 0 { return -8; }
    // 2. The tonemap -> LDR (exposure 1, ACES — the 60_viewport chain).
    var rp_l = editor::viewport_rp_ldr(vg);
    var fb_l = editor::viewport_fb_ldr(vg);
    var p_t = editor::viewport_pipe_tonemap(vg);
    var tframe: f32[4]   = [1.0, 0.0, 0.0, 0.0];
    var tex1:   u64[>..] = [vg.hdr];
    var samp1:  u64[>..] = [vg.post_samp];
    if render::begin_pass(sc, rp_l, fb_l, 0, 0, W as u32, H as u32,
                          0.0, 0.0, 0.0, 1.0) != 0 { return -9; }
    render::pipeline_new_frame(p_t);
    if render::draw_post(sc, p_t, tframe, tex1, samp1) != 0 { return -10; }
    render::end_pass(sc);
    if render::barrier_color_read(sc, vg.ldr) != 0 { return -11; }
    // 3. The present: the FXAA pass with enabled 0 — the exact
    //    passthrough (144's pin): pixel-exact LDR -> swapchain.
    var fframe: f32[8] = [0.0, 0.05, 8.0, 0.0, 1.0 / W, 1.0 / H,
                          0.0, 0.0];
    var tex2:  u64[>..] = [vg.ldr];
    var samp2: u64[>..] = [vg.post_samp];
    if render::begin_pass(sc, rp_present, fb, 0, 0, W as u32, H as u32,
                          0.0, 0.0, 0.0, 1.0) != 0 { return -12; }
    render::pipeline_new_frame(pipe_fxaa);
    if render::draw_post(sc, pipe_fxaa, fframe, tex2, samp2) != 0 {
        return -13;
    }
    render::end_pass(sc);
    render::readback_record(rb, sc, fidx as i32);
    if render::end_frame(sc, fidx) != 0 { return -14; }
    if render::wait_idle(sc, 2000000000) != 0 { return -15; }
    g.resize(W * H * 4, 0);
    if render::readback_read(rb, g) != W * H * 4 { return -16; }
    return 0;
}

/// The pixels that changed between two frames (any channel off by more
/// than the 8/255 noise floor — the scene is deterministic, so only the
/// overlay pixels may move).
fn diff_count(a: u8[:], b: u8[:], W: i64, H: i64) -> i64 {
    var n: i64 = 0;
    var i: i64 = 0;
    while i < W * H {
        let o = i * 4;
        let dr = iabs(a[o] - b[o]);
        let dg = iabs(a[o + 1] - b[o + 1]);
        let db = iabs(a[o + 2] - b[o + 2]);
        if dr + dg + db > 8 { n += 1; }
        i += 1;
    }
    return n;
}

/// The changed pixels' channel signature: 0 = orange (R > G+16 and
/// R > B+40 — the selection outline), 1 = gray (R ~= G ~= B, lit — the
/// hover highlight), 2/3/4 = loose R/G/B dominance (the gizmo's axes).
fn diff_dom(a: u8[:], b: u8[:], W: i64, H: i64, kind: i32) -> i64 {
    var n: i64 = 0;
    var i: i64 = 0;
    while i < W * H {
        let o = i * 4;
        let dr = iabs(a[o] - b[o]);
        let dg = iabs(a[o + 1] - b[o + 1]);
        let db = iabs(a[o + 2] - b[o + 2]);
        if dr + dg + db > 8 { // changed pixel only
            // The signature is read from frame b (the NEW frame — the
            // overlay's color; frame a is the pre-overlay baseline).
            let r:  i64 = b[o];
            let g:  i64 = b[o + 1];
            let bl: i64 = b[o + 2];
            var hit = false;
            if kind == 0 {
                hit = r > g + 16 && r > bl + 40;
            } else if kind == 1 {
                hit = iabs(r - g) < 24 && iabs(g - bl) < 32 && r > 48;
            } else if kind == 2 {
                hit = r > g && r > bl;
            } else if kind == 3 {
                hit = g > r && g > bl;
            } else {
                hit = bl > r && bl > g;
            }
            if hit { n += 1; }
        }
        i += 1;
    }
    return n;
}

fn main() {
    // --- the CPU pick path (no device needed) --------------------------------
    // Two real scene entities at the boxes' poses; their world AABBs
    // (the cascade's world matrix through aabb_transform) are the pick
    // entries — the same construction the editor root does per frame.
    scene::clear();
    let ent_a = scene::entity_new();
    let ent_b = scene::entity_new();
    check("entities", ent_a != scene::ENTITY_NONE && ent_b != scene::ENTITY_NONE);
    var ta = scene::Transform { .. };
    ta.pos = vec3<f64> { -1.5, 0.5, 0.0 };
    scene::transform_set(ent_a, ta);
    var tb = scene::Transform { .. };
    tb.pos = vec3<f64> { 1.5, 0.5, 0.0 };
    scene::transform_set(ent_b, tb);
    scene::world_update();
    let wa_t, wa_ok = scene::world_transform_get(ent_a);
    let wb_t, wb_ok = scene::world_transform_get(ent_b);
    check("world transforms", wa_ok && wb_ok);
    let half = vec3<f64> { 0.5, 0.5, 0.5 };
    let zero = vec3<f64> { 0.0, 0.0, 0.0 };
    let aabb_a = geometry::aabb_transform(
        geometry::aabb_from_center_extents(zero, half), wa_t.matrix);
    let aabb_b = geometry::aabb_transform(
        geometry::aabb_from_center_extents(zero, half), wb_t.matrix);

    // The camera + the view*proj (the same f64 math both sides use).
    var cam = camera::camera_new();
    cam.pos = vec3<f64> { 0.0, 2.0, 6.0 };
    cam.yaw = 0.0;
    cam.pitch = radians(-12.0);
    cam.fov_deg = 60.0;
    cam.near = 0.1;
    cam.far = 100.0;

    // --- the device ------------------------------------------------------------
    var d = render::init(true, ""); // validation on — the test's gate
    if d.handle == 0 {
        render::shutdown(d);
        print("SKIP no Vulkan device");
        return;
    }
    var hs = render::headless_surface(d);
    var sc = render::swapchain_create(d, hs, 512, 288);
    if sc.handle == 0 || hs == 0 {
        render::surface_destroy(hs);
        render::shutdown(d);
        print("SKIP no headless surface");
        return;
    }
    let info = render::info(sc);
    let W = info.width as i64;
    let H = info.height as i64;
    // The f64 bindings (the aspect's division must not resolve to
    // integer division — `W / H` on the i64s would).
    let Wf: f64 = W;
    let Hf: f64 = H;
    let fmt = info.format;
    check("swapchain format supported",
          fmt == FMT_R8G8B8A8_UNORM || fmt == FMT_R8G8B8A8_SRGB
          || fmt == FMT_B8G8R8A8_UNORM || fmt == FMT_B8G8R8A8_SRGB);

    let view = camera::view(cam);
    let proj = camera::projection(cam, Wf / Hf);
    let vpm = mul(proj, view);

    // --- the pick: the boxes' centers project to pixels that pick them ---
    let entries: editor::PickEntry[2] = [
        editor::PickEntry { entity: ent_a, aabb: aabb_a },
        editor::PickEntry { entity: ent_b, aabb: aabb_b },
    ];
    let ca = vec3<f64> { -1.5, 0.5, 0.0 };
    let cb = vec3<f64> { 1.5, 0.5, 0.0 };
    let ax, ay, af = editor::world_to_px(vpm, ca, W, H);
    check("box A in front", af);
    check("box A on screen", ax >= 0.0 && ax < W
          && ay >= 0.0 && ay < H);
    check("pick at A's center = A",
          editor::pick_at(entries,
              editor::screen_ray(cam, ax, ay, W, H)) == ent_a);
    let bx, by, bf = editor::world_to_px(vpm, cb, W, H);
    check("box B in front", bf);
    check("pick at B's center = B",
          editor::pick_at(entries,
              editor::screen_ray(cam, bx, by, W, H)) == ent_b);
    // The gap between the boxes misses (the ray through (0, 0.5, 0)
    // keeps x = 0 — outside both boxes' spans).
    let gx, gy, gf = editor::world_to_px(vpm, vec3<f64> { 0.0, 0.5, 0.0 },
                                         W, H);
    check("gap in front", gf);
    check("gap pick misses",
          editor::pick_at(entries,
              editor::screen_ray(cam, gx, gy, W, H))
          == scene::ENTITY_NONE);
    // pick_mouse through the full-window rect (the shell's image fills
    // the window in this test's layout).
    check("pick_mouse A",
          editor::pick_mouse(entries, cam, 0.0, 0.0, W, H,
                             ax, ay) == ent_a);
    check("pick_mouse outside",
          editor::pick_mouse(entries, cam, 0.0, 0.0, W, H,
                             -5.0, ay) == scene::ENTITY_NONE);

    // 05_game's validation delta gate: zero messages over the frames.
    var verr0: i64 = 0;
    if d.instance != 0 {
        verr0 = render::validation_errors(d);
    }

    // --- the scene + the meshes ------------------------------------------------
    let lights = scene::light_list_build(vpm, 8);
    check("light list empty", lights[0] == 0.0);
    let cverts = cube_verts();
    let cidx: u32[36] = [
        0, 1, 2, 0, 2, 3, 4, 5, 6, 4, 6, 7,
        8, 9, 10, 8, 10, 11, 12, 13, 14, 12, 14, 15,
        16, 17, 18, 16, 18, 19, 20, 21, 22, 20, 22, 23,
    ];
    let cube = assets::mesh_upload(d.handle, cverts, 24, cidx, 36);
    check("cube mesh upload", cube.handle != 0);
    check("cube mesh waited", assets::mesh_wait(cube));
    let gm = editor::gizmo_meshes_new(d.handle);
    check("gizmo meshes", gm.axis[0].handle != 0 && gm.ring[1].handle != 0
          && gm.plane[2].handle != 0 && gm.box.handle != 0);

    // The frame block (48 floats — the pbr_lights variant's layout):
    // view@0..15, proj@16..31, cam_pos@40..42, fog density 0.
    let vf = mat4_f32(view);
    let pf = mat4_f32(proj);
    var frame48: f32[48] = [0.0; 48];
    var j:       i64     = 0;
    while j < 16 { frame48[j] = vf[j]; frame48[j + 16] = pf[j]; j += 1; }
    frame48[40] = 0.0; frame48[41] = 2.0; frame48[42] = 6.0;

    // The world matrices: translate only (the unit cube IS the half-0.5
    // box; column-major).
    var wa: f32[16] = [1.0, 0.0, 0.0, 0.0,
                       0.0, 1.0, 0.0, 0.0,
                       0.0, 0.0, 1.0, 0.0,
                       -1.5, 0.5, 0.0, 1.0];
    var wb: f32[16] = [1.0, 0.0, 0.0, 0.0,
                       0.0, 1.0, 0.0, 0.0,
                       0.0, 0.0, 1.0, 0.0,
                       1.5, 0.5, 0.0, 1.0];
    // The materials: emissive-only (zero lights — the output is the
    // emissive exactly): A green, B cyan (both under the ACES clip).
    var mat_a: f32[16] = [0.15, 0.90, 0.25, 1.0,
                          0.0, 1.0,
                          0.0, 0.0,
                          0.15, 0.90, 0.25, 0.0,
                          1.0, 1.0,
                          0.0, 0.0];
    var mat_b: f32[16] = [0.15, 0.70, 0.90, 1.0,
                          0.0, 1.0,
                          0.0, 0.0,
                          0.15, 0.70, 0.90, 0.0,
                          1.0, 1.0,
                          0.0, 0.0];

    // --- the viewport chain + the present resources -----------------------------
    var vg = editor::viewport_gpu_new(d, info.width, info.height);
    check("viewport GPU chain", vg.ok);
    var rp_present = render::render_pass_create(d, fmt, 0);
    check("present pass", rp_present.handle != 0);
    var pipe_fxaa = render::post_fxaa_pipeline(d, rp_present);
    check("fxaa pipeline", pipe_fxaa.handle != 0);
    var rb = render::readback_create(d, sc, info.width, info.height);
    check("readback", rb.handle != 0);
    var fbh: u64[>..] = [];
    var i:   i32      = 0;
    while i < info.image_count {
        var fb = render::framebuffer_create(d, rp_present, sc, i);
        if fb.handle != 0 { fbh.push(fb.handle); }
        i = i + 1;
    }
    check("framebuffers", fbh.len == info.image_count);

    var sd = SceneDraw {
        cube: cube.handle, mat_a: mat_a, mat_b: mat_b, wa: wa, wb: wb,
        gm:   gm, aabb_a: aabb_a, aabb_b: aabb_b, cfg: FrameCfg { .. },
    };

    // --- the frames: baseline -> +outline -> +hover -> the gizmo modes ----
    var cfg_base = FrameCfg { .. };
    var cfg_sel = FrameCfg { .. };
    cfg_sel.outline_sel = true;
    var cfg_hover = FrameCfg { .. };
    cfg_hover.outline_sel = true;
    cfg_hover.outline_hover = true;
    var cfg_giz_t = FrameCfg { .. };
    cfg_giz_t.outline_sel = true;
    cfg_giz_t.gizmo = true;
    cfg_giz_t.gizmo_mode = editor::GIZMO_TRANSLATE;
    cfg_giz_t.gizmo_center = ca;
    var cfg_giz_r = FrameCfg { .. };
    cfg_giz_r.gizmo = true;
    cfg_giz_r.gizmo_mode = editor::GIZMO_ROTATE;
    cfg_giz_r.gizmo_center = cb;
    var cfg_giz_s = FrameCfg { .. };
    cfg_giz_s.gizmo = true;
    cfg_giz_s.gizmo_mode = editor::GIZMO_SCALE;
    cfg_giz_s.gizmo_center = ca;

    var g0: u8[>..] = [];
    var g1: u8[>..] = [];
    var g2: u8[>..] = [];
    var g3: u8[>..] = [];
    var g4: u8[>..] = [];
    var g5: u8[>..] = [];
    sd.cfg = cfg_base;
    check("frame 0 (baseline)",
          run_frame(sc, vg, sd, frame48, lights, rp_present, pipe_fxaa,
                    fbh, rb, W, H, g0) == 0);
    sd.cfg = cfg_sel;
    check("frame 1 (+ selection outline)",
          run_frame(sc, vg, sd, frame48, lights, rp_present, pipe_fxaa,
                    fbh, rb, W, H, g1) == 0);
    sd.cfg = cfg_hover;
    check("frame 2 (+ hover highlight)",
          run_frame(sc, vg, sd, frame48, lights, rp_present, pipe_fxaa,
                    fbh, rb, W, H, g2) == 0);
    sd.cfg = cfg_giz_t;
    check("frame 3 (translate gizmo)",
          run_frame(sc, vg, sd, frame48, lights, rp_present, pipe_fxaa,
                    fbh, rb, W, H, g3) == 0);
    sd.cfg = cfg_giz_r;
    check("frame 4 (rotate gizmo)",
          run_frame(sc, vg, sd, frame48, lights, rp_present, pipe_fxaa,
                    fbh, rb, W, H, g4) == 0);
    sd.cfg = cfg_giz_s;
    check("frame 5 (scale gizmo)",
          run_frame(sc, vg, sd, frame48, lights, rp_present, pipe_fxaa,
                    fbh, rb, W, H, g5) == 0);

    // --- the golden's assertions (frame-over-frame diffs) -------------------
    // The selection outline: changed pixels exist, and they include the
    // orange signature (the outline over the black background AND over
    // box A's green — both overwrite, so the orange dominates).
    let d_sel = diff_count(g0, g1, W, H);
    check("outline changes pixels", d_sel > 20);
    check("outline is orange", diff_dom(g0, g1, W, H, 0) > 10);
    // The hover highlight: the gray signature over the changed pixels.
    let d_hov = diff_count(g1, g2, W, H);
    check("hover changes pixels", d_hov > 20);
    check("hover is gray", diff_dom(g1, g2, W, H, 1) > 10);
    // The gizmos: each mode's draws land, axis-colored (the arms/rings
    // carry the x-red / y-green / z-blue identification).
    let d_gt = diff_count(g2, g3, W, H);
    check("translate gizmo changes pixels", d_gt > 20);
    check("translate gizmo: red arm", diff_dom(g2, g3, W, H, 2) > 5);
    check("translate gizmo: green arm", diff_dom(g2, g3, W, H, 3) > 5);
    check("translate gizmo: blue arm", diff_dom(g2, g3, W, H, 4) > 5);
    let d_gr = diff_count(g2, g4, W, H);
    check("rotate gizmo changes pixels", d_gr > 20);
    check("rotate gizmo: rings colored",
          diff_dom(g2, g4, W, H, 2) > 5 && diff_dom(g2, g4, W, H, 3) > 5
          && diff_dom(g2, g4, W, H, 4) > 5);
    let d_gs = diff_count(g2, g5, W, H);
    check("scale gizmo changes pixels", d_gs > 20);
    check("scale gizmo: axes colored",
          diff_dom(g2, g5, W, H, 2) > 5 && diff_dom(g2, g5, W, H, 3) > 5
          && diff_dom(g2, g5, W, H, 4) > 5);

    // The validation delta gate.
    let verr = render::validation_errors(d) as i64;
    check("validation clean", verr - verr0 == 0);

    // --- teardown: render objects first, then the engine --------------------------
    render::readback_destroy(rb);
    var i2: i64 = 0;
    while i2 < fbh.len {
        var fb2 = render::Framebuffer { handle: fbh[i2], error: [] };
        render::framebuffer_destroy(fb2);
        i2 += 1;
    }
    render::pipeline_destroy(pipe_fxaa);
    render::render_pass_destroy(rp_present);
    editor::viewport_gpu_destroy(vg);
    editor::gizmo_meshes_destroy(gm);
    assets::mesh_destroy(cube);
    scene::clear();
    render::swapchain_destroy(sc);
    render::surface_destroy(hs);
    render::shutdown(d);
    print("gizmo ok");
}
