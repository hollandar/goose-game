// 60_viewport — M6-T3 (R-EDIT-2 / R-CAM-4): the 3D viewport.
//
// The viewport's render path end to end: the scene (one floating emissive
// quad + the editor grid) renders through editor.goose's offscreen chain
// (viewport_gpu_new: RGBA16F HDR target -> tonemap -> RGBA8 LDR), and the
// LDR target displays as an ImGui image — here as a full-screen
// bg_image rect (the shell's Viewport panel shows the windowed image
// widget). Two frames pin the path:
//
//   * the REFERENCE frame: scene -> HDR -> tonemap -> LDR -> FXAA
//     (enabled 0 — the exact passthrough, 144's pin) -> swapchain;
//   * the VIEWPORT frame: the same scene -> HDR -> tonemap -> LDR, then
//     the LDR sampled by the imgui pass (the bg_image command carries
//     the LDR texture's handle as its texture ID — the per-command
//     export M6-T3 lands) -> swapchain.
//
// Checks:
//   * the CPU-only texture-ID export: the bg_image/image commands carry
//     the IDs they were given (12345 / 54321), text + window shapes
//     carry 0 (the font atlas), no stray IDs (runs before the device
//     check — silent on success, so a device-less machine's first
//     stdout line stays the SKIP line the runner keys on).
//   * the viewport readback is non-empty, and the quad's center pixel
//     matches the analytic ACES golden (144's aces_fit twin: gray in ->
//     gray out, +-2 bytes for the f32-vs-f64 rounding).
//   * the grid is present: green-dominant pixels (the grid's emissive
//     green through ACES) exist in quantity, and the grid origin's
//     projected pixel sits on a grid line (the XZ plane at y = 0
//     through the origin — the grid's placement).
//   * the viewport frame matches the reference frame within +-2 bytes
//     per channel (the imgui image path is the FXAA passthrough's
//     exactness: pixel-center texel sampling of the same LDR target,
//     the same swapchain encode).
//   * zero Vulkan validation messages over setup + both frames (05_game's
//     delta gate; the layer is best-effort locally — CI's lavapipe run
//     is the real gate).
//
// The editor camera drives the view: editor::viewport_new()'s free-fly
// pose (a bit back and above the origin, looking slightly down at it)
// through viewport_view_proj — the same source the shell's scene render
// uses (R-CAM-4's default: the editor camera, not the scene camera).
//
// Headless: SKIPs without a Vulkan device (run_tests' convention).
import engine from "../../..";
import engine.render;
import engine.assets;
import engine.scene;
import engine.imgui;
import engine.editor;
import engine.camera;
import mat;   // mul / transform_point — the golden's projection
import vec;   // vec3
import math;  // pow/round
import std;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

// A shim call's result: non-zero fails with the shim's last error.
fn check_rc(name: const u8[:], rc: i32) {
    if rc != 0 {
        print("FAIL ", name, ": ", imgui::last_error());
        exit(1);
    }
}

fn clamp01(x: f64) -> f64 {
    if x < 0.0 { return 0.0; }
    if x > 1.0 { return 1.0; }
    return x;
}

fn iabs(x: i64) -> i64 {
    if x < 0 { return -x; }
    return x;
}

const FMT_R8G8B8A8_UNORM: i32 = 37;
const FMT_R8G8B8A8_SRGB:  i32 = 43;
const FMT_B8G8R8A8_UNORM: i32 = 44;
const FMT_B8G8R8A8_SRGB:  i32 = 50;

// The encode half of the sRGB transfer (144's): the expected byte for a
// LINEAR value under the swapchain format (the present pass's store
// encodes for the sRGB formats; UNORM passes through).
fn enc_srgb(c: f64) -> f64 {
    let v = clamp01(c);
    if v <= 0.0031308 { return v * 12.92; }
    return 1.055 * pow(v, 1.0 / 2.4) - 0.055;
}

fn expected_byte(linear: f64, fmt: i32) -> i64 {
    var v = clamp01(linear);
    if fmt == FMT_R8G8B8A8_SRGB || fmt == FMT_B8G8R8A8_SRGB {
        v = enc_srgb(v);
    }
    return round(v * 255.0) as i64;
}

// mat4 <-> float16 helpers (144's): column-major, the layout every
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

// Stephen Hill's ACES fit, per channel (144's mirror of
// post_tonemap.slang): the fit's matrices are white-preserving, so a
// GRAY input stays gray and the 3-channel path reduces to this scalar
// fit + saturate. The fixture's quad is gray — what makes the twin exact.
fn aces_fit(x: f64) -> f64 {
    let a = x * (x + 0.0245786) - 0.000090537;
    let b = x * (0.983729 * x + 0.432951) + 0.238081;
    return a / b;
}

fn tonemap_aces_gray(g: f64) -> f64 {
    return clamp01(aces_fit(g));
}

// The unit quad in the XY plane (144's vertex layout — +Z normals,
// tangent +x, zero UVs; every texture slot binds handle 0, the
// fallbacks are identities): the world matrix scales/translates it into
// the scene's slot.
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

// The scene's shared half: the quad + grid into the HDR target, the
// barrier, the tonemap into the LDR target, the barrier (recorded into
// the current frame; the caller owns begin_frame/end_frame and the
// final present pass). 0 = recorded; negative = the failing stage.
fn scene_tonemap(sc: render::Swapchain&, vg: editor::ViewportGpu&,
                 quad:     u64, grid: u64, wquad: const f32[:], wid: const f32[:],
                 mat_quad: const f32[:], mat_grid: const f32[:],
                 frame48:  const f32[:], lights: const f32[:],
                 W: i64, H: i64) -> i32 {
    var rp_s = editor::viewport_rp_scene(vg);
    var fb_s = editor::viewport_fb_scene(vg);
    var p_s = editor::viewport_pipe_scene(vg);
    var rp_l = editor::viewport_rp_ldr(vg);
    var fb_l = editor::viewport_fb_ldr(vg);
    var p_t = editor::viewport_pipe_tonemap(vg);
    var tex5:  u64[>..] = [0, 0, 0, 0, 0];
    var samp5: u64[>..] = [0, 0, 0, 0, 0];
    // The scene pass: black clear + depth 1.0; zero lights -> each
    // surface's output is its emissive exactly (144's pin).
    if render::begin_pass(sc, rp_s, fb_s, 0, 0, W as u32, H as u32,
                          0.0, 0.0, 0.0, 1.0) != 0 { return -1; }
    render::pipeline_new_frame(p_s);
    if render::draw_mesh(sc, p_s, quad, mat_quad, frame48,
                  tex5, samp5, wquad, lights) != 0 { return -2; }
    // The grid: the mesh's own index list as line pairs (DRAW_LINES),
    // the emissive green reading as a flat debug color.
    if render::draw_mesh_ex(sc, p_s, grid, render::DRAW_LINES, mat_grid,
                  frame48, tex5, samp5, wid, lights) != 0 { return -3; }
    render::end_pass(sc);
    // The HDR target's write -> read dependency before the tonemap.
    if render::barrier_color_read(sc, vg.hdr) != 0 { return -4; }
    // The tonemap pass: fixed exposure 1.0 + ACES (curve 0).
    var tframe: f32[4]   = [1.0, 0.0, 0.0, 0.0];
    var tex1:   u64[>..] = [vg.hdr];
    var samp1:  u64[>..] = [vg.post_samp];
    if render::begin_pass(sc, rp_l, fb_l, 0, 0, W as u32, H as u32,
                          0.0, 0.0, 0.0, 1.0) != 0 { return -5; }
    render::pipeline_new_frame(p_t);
    if render::draw_post(sc, p_t, tframe, tex1, samp1) != 0 { return -6; }
    render::end_pass(sc);
    // The LDR target's write -> read dependency (the FXAA pass / the
    // imgui pass sample it).
    if render::barrier_color_read(sc, vg.ldr) != 0 { return -7; }
    return 0;
}

fn main() {
    // --- the CPU-only texture-ID export (M6-T3's shim surface) ----------------
    // Silent on success (check prints only on failure): a device-less
    // machine's first stdout line stays the SKIP line below. The probe:
    // a bg_image (ID 12345), a window with text + an image widget
    // (ID 54321); the export must surface each command's ID — the two
    // image commands their given IDs, text + the window's background/
    // border shapes 0 (the font atlas), nothing else.
    var c1 = imgui::context_create();
    check("imgui context", c1.ctx != 0);
    // Bake the font atlas before the first frame (50_editor's pattern):
    // Render() errors — and cannot bake text vertices — on an unbaked
    // atlas; this CPU-only probe just bakes.
    var aw: i32 = 0;
    var ah: i32 = 0;
    check_rc("probe font atlas bake", imgui::font_atlas_fetch(c1, aw, ah));
    check_rc("probe frame start", imgui::frame_start(c1, 256, 256, 1.0 / 60.0));
    check_rc("probe bg image",
             imgui::bg_image(c1, 12345, 0.0, 0.0, 256.0, 256.0));
    // Place + size the window first (40_imgui's pattern — a default-
    // placed window's commands can land outside the display's cull).
    imgui::set_next_window_pos(c1, 10.0, 10.0);
    imgui::set_next_window_size(c1, 200.0, 150.0);
    check("probe window", imgui::begin(c1, "tex id probe") != 0);
    imgui::text(c1, "text command");
    imgui::image(c1, 54321, 32.0, 32.0);
    imgui::end(c1);
    check_rc("probe frame render", imgui::frame_render(c1));
    let nprobe = imgui::draw_cmd_count(c1);
    check("probe: draw commands", nprobe >= 3);
    var n_bg = 0; var n_img = 0; var n_atlas = 0; var n_other = 0;
    var kp: i64 = 0;
    while kp < nprobe {
        var cmd = imgui::DrawCmdInfo { vbytes: 0, ibytes: 0,
                                       clip_x: 0, clip_y: 0,
                                       clip_w: 0, clip_h: 0 };
        check_rc("probe fetch", imgui::draw_cmd_fetch(c1, kp as i32, cmd));
        let t = imgui::draw_cmd_tex_id();
        if t == 12345 { n_bg += 1; }
        else if t == 54321 { n_img += 1; }
        else if t == 0 { n_atlas += 1; }
        else { n_other += 1; }
        kp += 1;
    }
    check("probe: bg image carries its ID", n_bg == 1);
    check("probe: image carries its ID", n_img == 1);
    check("probe: text/shapes carry the atlas (0)", n_atlas >= 1);
    check("probe: no stray texture IDs", n_other == 0);
    imgui::context_destroy(c1);

    // --- the device ------------------------------------------------------------
    var d = render::init(true, ""); // validation on — the test's gate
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
    check("swapchain format supported",
          fmt == FMT_R8G8B8A8_UNORM || fmt == FMT_R8G8B8A8_SRGB
          || fmt == FMT_B8G8R8A8_UNORM || fmt == FMT_B8G8R8A8_SRGB);

    // 05_game's validation delta gate: zero messages over setup + both
    // frames (captured before any pipeline/texture work).
    var verr0: i64 = 0;
    if d.instance != 0 {
        verr0 = render::validation_errors(d);
    }

    // --- the editor camera's view/projection (the viewport's source) ------------
    // viewport_new's free-fly pose: (0, 2, 5), pitch -20 deg (looking
    // slightly down at the origin), the default 70 deg vertical FOV.
    // use_scene_cam is false — the editor camera is the source (R-CAM-4's
    // default; the toggle itself is 204_editor_camera's unit).
    var vp = editor::viewport_new();
    var scene_cam = camera::camera_new(); // the toggle's other source (unused)
    check("editor camera pose", vp.cam.pos.y == 2.0 && vp.cam.pos.z == 5.0
          && !vp.use_scene_cam);
    let view = camera::view(vp.cam);
    let proj = camera::projection(vp.cam, (W as f64) / H);
    // The twin's projection: the f32-rounded view*proj the GPU rasterizes
    // with (144's convention — the frame block carries the same f32s;
    // the f32[16]s round-trip back to mat4 so mul sees its own shape).
    let vf = mat4_f32(view);
    let pf = mat4_f32(proj);
    let vp32 = mul(f32x16_to_mat4(pf), f32x16_to_mat4(vf));

    // The frame block (48 floats — the pbr_lights variant's layout):
    // view@0..15, proj@16..31, cam_pos@40..42 = the editor camera's
    // pose, fog density 0 (the exact no-op; zero lights).
    var frame48: f32[48] = [0.0; 48];
    var j:       i64     = 0;
    while j < 16 { frame48[j] = vf[j]; frame48[j + 16] = pf[j]; j += 1; }
    frame48[40] = 0.0; frame48[41] = 2.0; frame48[42] = 5.0;

    // --- the scene: one floating emissive quad + the editor grid ----------------
    // The quad: 2x2 at (0, 2, 0) (the unit quad translated — y in
    // [1, 3], the z=0 plane), emissive 2.0 gray: below the ACES fit's
    // clip point (aces(2) ~ 0.80), so the golden has no 255 bytes. The
    // grid: editor.goose's grid mesh (10 half-extent, 1 spacing — the
    // viewport's default config), emissive green to distinguish it from
    // the quad. Both float clear of each other (the quad's y >= 1).
    scene::clear();
    let lights = scene::light_list_build(mul(proj, view), 8);
    check("light list empty", lights[0] == 0.0);

    let qverts = quad_verts();
    let qidx: u32[6] = [0, 1, 2, 0, 2, 3];
    let quad = assets::mesh_upload(d.handle, qverts, 4, qidx, 6);
    check("quad mesh upload", quad.handle != 0);
    check("quad mesh waited", assets::mesh_wait(quad));
    // World: translate (0, 2, 0) — column-major (the mat convention).
    var wquad: f32[16] = [1.0, 0.0, 0.0, 0.0,
                          0.0, 1.0, 0.0, 0.0,
                          0.0, 0.0, 1.0, 0.0,
                          0.0, 2.0, 0.0, 1.0];
    // Material (16-float flat mirror, the reflected layout): base
    // [1,1,1,1], metal 0 / rough 1, emissive 2.0 gray, tiling 1, offset 0.
    var mat_quad: f32[16] = [1.0, 1.0, 1.0, 1.0,
                             0.0, 1.0,
                             0.0, 0.0,
                             2.0, 2.0, 2.0, 0.0,
                             1.0, 1.0,
                             0.0, 0.0];
    // The grid: the viewport's default config (size 10, spacing 1).
    let grid = editor::grid_mesh_new(d.handle, vp.grid_size, vp.grid_spacing);
    check("grid mesh upload", grid.handle != 0);
    check("grid mesh waited", assets::mesh_wait(grid));
    var wid: f32[16] = [1.0, 0.0, 0.0, 0.0,
                        0.0, 1.0, 0.0, 0.0,
                        0.0, 0.0, 1.0, 0.0,
                        0.0, 0.0, 0.0, 1.0];
    var mat_grid: f32[16] = [1.0, 1.0, 1.0, 1.0,
                             0.0, 1.0,
                             0.0, 0.0,
                             0.0, 1.0, 0.0, 0.0,
                             1.0, 1.0,
                             0.0, 0.0];

    // --- the viewport chain + the present resources -----------------------------
    var vg = editor::viewport_gpu_new(d, info.width, info.height);
    check("viewport GPU chain", vg.ok);
    check("viewport GPU size", vg.width == info.width && vg.height == info.height);

    // The present pass (color-only — the post/imgui passes have depth
    // test + write off) carries both the FXAA pipeline (the reference)
    // and the imgui pipeline (the viewport).
    var rp_present = render::render_pass_create(d, fmt, 0);
    check("present pass", rp_present.handle != 0);
    var pipe_fxaa = render::post_fxaa_pipeline(d, rp_present);
    check("fxaa pipeline", pipe_fxaa.handle != 0);
    var pipe_imgui = render::imgui_pipeline(d, rp_present);
    check("imgui pipeline", pipe_imgui.handle != 0);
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

    // --- frame A: the reference chain (-> FXAA passthrough -> present) -----------
    let fidxA = render::begin_frame(sc, 2000000000);
    check("begin_frame A", fidxA >= 0);
    var fbA = render::Framebuffer { handle: fbh[fidxA as i32], error: [] };
    check("scene+tonemap A",
          scene_tonemap(sc, vg, quad.handle, grid.handle, wquad, wid,
                        mat_quad, mat_grid, frame48, lights, W, H) == 0);
    // The FXAA pass with enabled 0 — the exact passthrough (144's pin):
    // the LDR's pixel-center texel to the swapchain, unblended.
    var fframe: f32[8] = [0.0, 0.05, 8.0, 0.0,
                          1.0 / W, 1.0 / H, 0.0, 0.0];
    var tex2:  u64[>..] = [vg.ldr];
    var samp2: u64[>..] = [vg.post_samp];
    check("present pass A",
          render::begin_pass(sc, rp_present, fbA, 0, 0,
                        info.width as u32, info.height as u32,
                        0.0, 0.0, 0.0, 1.0) == 0);
    render::pipeline_new_frame(pipe_fxaa);
    check("fxaa draw A", render::draw_post(sc, pipe_fxaa, fframe,
                  tex2, samp2) == 0);
    render::end_pass(sc);
    render::readback_record(rb, sc, fidxA as i32);
    check("end_frame A", render::end_frame(sc, fidxA) == 0);
    check("wait_idle A", render::wait_idle(sc, 2000000000) == 0);
    var gA: u8[>..] = [];
    gA.resize(W * H * 4, 0);
    check("readback A size", render::readback_read(rb, gA) == W * H * 4);

    // --- frame B: the viewport (LDR -> imgui image -> present) --------------------
    // The imgui frame (CPU): the LDR target as a full-screen background
    // image — the rect is exact screen pixels (no window chrome), the
    // test path for a pixel-exact comparison (the shell's Viewport
    // panel shows the windowed image widget instead).
    var c2 = imgui::context_create();
    check("viewport imgui context", c2.ctx != 0);
    // Each context bakes its own atlas (50_editor's per-context bake).
    var aw2: i32 = 0;
    var ah2: i32 = 0;
    check_rc("vp font atlas bake", imgui::font_atlas_fetch(c2, aw2, ah2));
    check_rc("vp frame start",
             imgui::frame_start(c2, info.width, info.height, 1.0 / 60.0));
    check_rc("vp bg image",
             imgui::bg_image(c2, vg.ldr as i64, 0.0, 0.0,
                             info.width, info.height));
    check_rc("vp frame render", imgui::frame_render(c2));
    let nvp = imgui::draw_cmd_count(c2);
    check("viewport draw commands", nvp >= 1);

    let fidxB = render::begin_frame(sc, 2000000000);
    check("begin_frame B", fidxB >= 0);
    var fbB = render::Framebuffer { handle: fbh[fidxB as i32], error: [] };
    check("scene+tonemap B",
          scene_tonemap(sc, vg, quad.handle, grid.handle, wquad, wid,
                        mat_quad, mat_grid, frame48, lights, W, H) == 0);
    // The imgui pass: the LDR image over the swapchain. Each command
    // carries the LDR's handle as its texture ID (the bg_image's); the
    // draw loop binds it (the per-command tex_id rule — 0 would bind
    // the atlas, but this frame has no text).
    check("present pass B",
          render::begin_pass(sc, rp_present, fbB, 0, 0,
                        info.width as u32, info.height as u32,
                        0.0, 0.0, 0.0, 1.0) == 0);
    render::pipeline_new_frame(pipe_imgui);
    var kb: i64 = 0;
    var draws_ok = true;
    while kb < nvp {
        var cmd = imgui::DrawCmdInfo { vbytes: 0, ibytes: 0,
                                       clip_x: 0, clip_y: 0,
                                       clip_w: 0, clip_h: 0 };
        if imgui::draw_cmd_fetch(c2, kb as i32, cmd) != imgui::ERR_OK {
            draws_ok = false;
            break;
        }
        let tid = imgui::draw_cmd_tex_id();
        if tid != vg.ldr as i64 {
            // Every command in this frame is the bg image: its ID is
            // the LDR handle (a stray ID would misbind the sample).
            draws_ok = false;
            break;
        }
        if render::imgui_draw(sc, pipe_imgui, imgui::draw_cmd_verts(),
                              imgui::draw_cmd_indices(), tid as u64,
                              vg.post_samp, cmd.clip_x, cmd.clip_y,
                              cmd.clip_w, cmd.clip_h,
                              info.width, info.height) != 0 {
            draws_ok = false;
            break;
        }
        kb += 1;
    }
    check("viewport draws recorded", draws_ok);
    render::end_pass(sc);
    render::readback_record(rb, sc, fidxB as i32);
    check("end_frame B", render::end_frame(sc, fidxB) == 0);
    check("wait_idle B", render::wait_idle(sc, 2000000000) == 0);
    var gB: u8[>..] = [];
    gB.resize(W * H * 4, 0);
    check("readback B size", render::readback_read(rb, gB) == W * H * 4);
    imgui::context_destroy(c2);

    // --- 1. the viewport readback is non-empty -----------------------------------
    var drew: i64 = 0;
    var py:   i64 = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let o = (py * W + px) * 4;
            if gB[o] != 0 || gB[o + 1] != 0 || gB[o + 2] != 0 { drew += 1; }
            px += 1;
        }
        py += 1;
    }
    check("viewport readback non-empty", drew > 100);

    // --- 2. the quad center matches the analytic ACES golden ---------------------
    // Project the quad's world center (0, 2, 0) through the f32-rounded
    // view*proj the GPU got (transform_point perspective-divides); the
    // pixel sits deep inside the quad (~39 px half-extent at that
    // depth — no rasterization edge or rounding touches it).
    let ndc = transform_point(vp32, vec3<f64> { 0.0, 2.0, 0.0 });
    let qx = ((ndc.x + 1.0) / 2.0 * W) as i64;
    let qy = ((ndc.y + 1.0) / 2.0 * H) as i64;
    check("quad center on screen",
          qx >= 0 && qx < W && qy >= 0 && qy < H);
    let exp = expected_byte(tonemap_aces_gray(2.0), fmt);
    let oq = (qy * W + qx) * 4;
    check("quad center matches the ACES golden",
          iabs(gB[oq] - exp) <= 2);
    // Gray in -> gray out (the fit's matrices are white-preserving).
    check("quad center is gray",
          iabs(gB[oq + 1] - gB[oq]) <= 2
          && iabs(gB[oq + 2] - gB[oq]) <= 2);

    // --- 3. the grid is present ----------------------------------------------------
    // Green-dominant pixels: the grid's emissive (0, 1, 0) through ACES
    // is (0, ~0.62, 0) — R/B clamp to 0, so any pixel with G well above
    // both is a grid line (the quad is gray; nothing else is green).
    var n_green: i64 = 0;
    py = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let o = (py * W + px) * 4;
            let r = gB[o] as i64;
            let g = gB[o + 1] as i64;
            let b = gB[o + 2] as i64;
            if g > r + 30 && g > b + 30 { n_green += 1; }
            px += 1;
        }
        py += 1;
    }
    check("grid pixels present", n_green > 50);
    // The grid's placement: the origin's projected pixel sits on a grid
    // line (the XZ plane at y = 0 through (0, 0, 0) — the x=0 and z=0
    // lines cross there). A 5x5 neighborhood absorbs the line
    // rasterization's sub-pixel rounding; the ray to the origin passes
    // below the quad (y = 0 < 1), so nothing occludes it.
    let gndc = transform_point(vp32, vec3<f64> { 0.0, 0.0, 0.0 });
    let gx = ((gndc.x + 1.0) / 2.0 * W) as i64;
    let gy = ((gndc.y + 1.0) / 2.0 * H) as i64;
    check("grid origin on screen", gx >= 0 && gx < W && gy >= 0 && gy < H);
    var on_line = false;
    var dy: i64 = -2;
    while dy <= 2 {
        var dx: i64 = -2;
        while dx <= 2 {
            let nx = gx + dx;
            let ny = gy + dy;
            if nx >= 0 && nx < W && ny >= 0 && ny < H {
                let o = (ny * W + nx) * 4;
                let r = gB[o] as i64;
                let g = gB[o + 1] as i64;
                let b = gB[o + 2] as i64;
                if g > r + 30 && g > b + 30 { on_line = true; }
            }
            dx += 1;
        }
        dy += 1;
    }
    check("grid origin sits on a grid line", on_line);

    // --- 4. the viewport frame matches the reference frame ------------------------
    // The imgui image path is the FXAA passthrough's exactness: the same
    // LDR target, pixel-center texel sampling (the full-screen image's
    // uv lands on texel centers), the same swapchain encode — +-2 bytes
    // per channel covers the f32-vs-f64 golden rounding (144's
    // tolerance). Alpha too (both write 1.0).
    var n_diff: i64 = 0;
    py = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let o = (py * W + px) * 4;
            var c: i64 = 0;
            while c < 4 {
                if iabs(gA[o + c] - gB[o + c]) > 2 { n_diff += 1; }
                c += 1;
            }
            px += 1;
        }
        py += 1;
    }
    check("viewport matches the reference chain (+-2 bytes)", n_diff == 0);

    // --- the validation gate (05_game's delta pattern) ----------------------------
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
    render::imgui_pipeline_destroy(pipe_imgui);
    render::pipeline_destroy(pipe_fxaa);
    render::render_pass_destroy(rp_present);
    editor::viewport_gpu_destroy(vg);
    assets::mesh_destroy(grid);
    assets::mesh_destroy(quad);
    render::swapchain_destroy(sc);
    render::surface_destroy(hs);
    render::shutdown(d);
    print("viewport ok");
}
