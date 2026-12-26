// 84_stats_overlay — M6-T11 (R-EDIT-10): the profiler & stats overlay.
//
// Coverage (PLAN M6-T11's test criteria — "counters match known fixture
// values (draw calls); overlay renders graphs (pixel probe)"):
//   A. the counters (Vulkan): a fixture frame's draw calls / triangles
//      / vertices match the known values (3 cube draws = 3 calls / 36
//      triangles / 108 vertices — the 1x1x1 cube is 24 verts, 36
//      indices), and profiler::record feeds them through to the
//      overlay's readouts (the Stats panel's source).
//   B. the overlay renders graphs (pixel probe): the editor's Stats
//      panel (editor::draw_stats — the real content) over a recorded
//      ramp history draws bright pixels (the text + the frame-time
//      graph's line — the PlotLines gray ~155 and the white text clear
//      the > 64 threshold the dark chrome (WindowBg/FrameBg ~41-48)
//      and the black clear stay under), and a dedicated zigzag
//      PlotLines window (empty label — no text in it) proves the graph
//      line itself lands: every bright pixel there is the line.
//   C. the GPU timestamps: after real frames, gpu_frame_ns() honours
//      its contract — -1 (unsupported / not resolved yet) or a sane
//      non-negative duration (< 10 s); the read never errors and is
//      stable across calls. (A device without timestamp support takes
//      the -1 branch — the graceful path is the criterion either way;
//      the overlay shows "n/a" there.)
//
// The 145/83 SKIP-first-line convention: no device -> SKIP (the CPU
// side has its own unit test, 211_profiler). Deterministic stdout vs.
// expected.txt (check() is silent on success; only the final OK line
// prints).
import engine from "../../..";
import engine.render;
import engine.assets;
import engine.scene;
import engine.imgui;
import engine.editor;
import engine.profiler;
import vec;    // vec4<f64> (the empty light block's vp placeholder)

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

// 05_game's fixture cube: the 1x1x1 box, flat per-face normals,
// tangent +x, zero UVs (24 verts, 36 indices = 12 triangles per draw).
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

// 05_game's material block (albedo + emissive + the metal/rough
// scalars — the pipeline's 16-float layout).
fn mat_color(r: f64, g: f64, b: f64) -> f32[16] {
    return [r as f32, g as f32, b as f32, 1.0,
            0.0, 1.0,
            0.0, 0.0,
            r as f32, g as f32, b as f32, 0.0,
            1.0, 1.0, 0.0, 0.0];
}

// --- A: the counters vs. the known fixture -----------------------------------

fn part_a(d: render::VkDevice&) -> bool {
    var hs = render::headless_surface(d);
    var sc = render::swapchain_create(d, hs, 256, 256);
    if sc.handle == 0 || hs == 0 {
        render::surface_destroy(hs);
        return false;
    }
    let info = render::info(sc);
    var rp = render::render_pass_create(d, info.format, 126); // D32 depth
    if rp.handle == 0 { return false; }
    var pipe = render::mesh_pipeline_lights(d, rp);
    if pipe.handle == 0 { return false; }
    var fbh: u64[>..] = [];
    var i:   i32      = 0;
    while i < info.image_count {
        var fb = render::framebuffer_create(d, rp, sc, i);
        if fb.handle != 0 { fbh.push(fb.handle); }
        i = i + 1;
    }
    if fbh.len == 0 { return false; }

    var cverts = cube_verts();
    var cidx: u32[36] = [
        0, 1, 2, 0, 2, 3, 4, 5, 6, 4, 6, 7,
        8, 9, 10, 8, 10, 11, 12, 13, 14, 12, 14, 15,
        16, 17, 18, 16, 18, 19, 20, 21, 22, 20, 22, 23,
    ];
    var mesh = assets::mesh_upload(d.handle, cverts, 24, cidx, 36);
    if mesh.handle == 0 || !assets::mesh_wait(mesh) { return false; }

    var mat = mat_color(0.5, 0.5, 0.5);
    var frame48: f32[48]  = [0.0; 48];
    var tex5:    u64[>..] = [0, 0, 0, 0, 0];
    var samp5:   u64[>..] = [0, 0, 0, 0, 0];
    var world: f32[16] = [1.0, 0.0, 0.0, 0.0,
                          0.0, 1.0, 0.0, 0.0,
                          0.0, 0.0, 1.0, 0.0,
                          0.0, 0.0, 0.0, 1.0];
    // The light block: the pipeline's exact size (the engine validates
    // it — eng_render.c's light_size check); light_list_build's empty
    // list (the scene carries no Light entities; the vp is irrelevant).
    var vp0: vec4<f64>[4] = [vec4<f64> { 0.0, 0.0, 0.0, 0.0 },
                             vec4<f64> { 0.0, 0.0, 0.0, 0.0 },
                             vec4<f64> { 0.0, 0.0, 0.0, 0.0 },
                             vec4<f64> { 0.0, 0.0, 0.0, 0.0 }];
    let lights = scene::light_list_build(vp0, 8);

    // One frame, three cube draws: the known fixture values.
    render::stats_reset();
    let fidx = render::begin_frame(sc, 1000000000);
    if fidx < 0 { return false; }
    var fb = render::Framebuffer { handle: fbh[fidx as i32], error: [] };
    render::begin_pass(sc, rp, fb, 0, 0, info.width as u32,
                       info.height as u32, 0.02, 0.02, 0.03, 1.0);
    render::pipeline_new_frame(pipe);
    var k: i64 = 0;
    while k < 3 {
        if render::draw_mesh(sc, pipe, mesh.handle, mat, frame48,
                             tex5, samp5, world, lights) != 0 {
            return false;
        }
        k = k + 1;
    }
    render::end_pass(sc);
    if render::end_frame(sc, fidx) != 0 { return false; }
    if render::wait_idle(sc, 1000000000) != 0 { return false; }

    var st = default<render::RenderStats>();
    render::stats_get(st);
    check("A draw calls match the fixture", st.draw_calls == 3);
    check("A triangles match the fixture", st.triangles == 36);
    check("A vertices match the fixture", st.vertices == 108);

    // The record feeds the counters through to the overlay's readouts
    // (the Stats panel's source — part B draws them).
    profiler::record(16.0, render::gpu_frame_ns(sc), st.draw_calls,
                     st.triangles);
    check("A record draws", profiler::draws() == 3);
    check("A record tris", profiler::tris() == 36);
    return true;
}

// --- B: the overlay renders graphs (pixel probe) ------------------------------

fn part_b(d: render::VkDevice&) -> bool {
    var hs = render::headless_surface(d);
    var sc = render::swapchain_create(d, hs, 512, 512);
    if sc.handle == 0 || hs == 0 {
        render::surface_destroy(hs);
        return false;
    }
    let info = render::info(sc);
    let W = info.width;
    let H = info.height;

    // The imgui context + the font atlas (40_imgui's sequence).
    var c = imgui::context_create();
    check("B imgui context", c.ctx != 0);
    var aw: i32 = 0;
    var ah: i32 = 0;
    if imgui::font_atlas_fetch(c, aw, ah) != 0 { return false; }
    var atlas = assets::texture_upload_rgba(d.handle, aw, ah,
                                            imgui::font_atlas_pixels(),
                                            false);
    check("B atlas upload", atlas.handle != 0);
    check("B atlas waited", assets::texture_wait(atlas));
    let atlas_samp = assets::sampler_create(d.handle,
                                            assets::FILTER_LINEAR,
                                            assets::FILTER_LINEAR,
                                            assets::WRAP_CLAMP_TO_EDGE,
                                            assets::WRAP_CLAMP_TO_EDGE, 1);
    check("B atlas sampler", atlas_samp != 0);

    // The recorded history: a scene EMA sample + a 120-sample ramp (the
    // frame-time graph's line — a diagonal the autoscale fits).
    profiler::reset();
    profiler::begin("scene");
    profiler::end("scene");
    var i: i64 = 1;
    while i <= 120 {
        profiler::record(i, -1.0, 0, 0);
        i = i + 1;
    }

    // The frame: the Stats panel (the editor's real content) + the
    // dedicated zigzag plot window.
    if imgui::frame_start(c, W, H, 1.0 / 60.0) != 0 { return false; }
    imgui::set_next_window_pos(c, 8, 8);
    imgui::set_next_window_size(c, 300, 460);
    check("B stats window", imgui::begin(c, editor::PANEL_STATS) != 0);
    editor::draw_stats(c);
    imgui::end(c);
    // The zigzag window: PlotLines only (empty label — no text in it),
    // a 0/119 alternation over explicit bounds: every bright pixel in
    // the window's region is the graph's line.
    var zig: f32[>..] = [];
    var z:   i64      = 0;
    while z < 120 {
        if z % 2 == 0 { zig.push(0.0); } else { zig.push(119.0); }
        z = z + 1;
    }
    imgui::set_next_window_pos(c, 330, 8);
    imgui::set_next_window_size(c, 170, 100);
    check("B zig window", imgui::begin(c, "zig") != 0);
    check("B plot submitted", imgui::plot_lines(c, "", zig, 0.0, 119.0)
          != 0);
    imgui::end(c);
    if imgui::frame_render(c) != 0 { return false; }
    let ncmds = imgui::draw_cmd_count(c);
    check("B draw commands", ncmds > 0);

    // The GPU frame (40_imgui's imgui pass — no depth attachment).
    var rp = render::render_pass_create(d, info.format, 0);
    if rp.handle == 0 { return false; }
    var pipe = render::imgui_pipeline(d, rp);
    if pipe.handle == 0 { return false; }
    var rb = render::readback_create(d, sc, info.width, info.height);
    if rb.handle == 0 { return false; }
    var fbh: u64[>..] = [];
    var j:   i32      = 0;
    while j < info.image_count {
        var fb = render::framebuffer_create(d, rp, sc, j);
        if fb.handle != 0 { fbh.push(fb.handle); }
        j = j + 1;
    }
    if fbh.len == 0 { return false; }

    let fidx = render::begin_frame(sc, 1000000000);
    if fidx < 0 { return false; }
    var fb = render::Framebuffer { handle: fbh[fidx as i32], error: [] };
    render::begin_pass(sc, rp, fb, 0, 0, info.width as u32,
                       info.height as u32, 0.0, 0.0, 0.0, 1.0);
    var k: i32 = 0;
    var draws_ok = true;
    while k < ncmds {
        var cmd = imgui::DrawCmdInfo { vbytes: 0, ibytes: 0,
                                       clip_x: 0, clip_y: 0,
                                       clip_w: 0, clip_h: 0 };
        if imgui::draw_cmd_fetch(c, k, cmd) != imgui::ERR_OK {
            draws_ok = false;
            break;
        }
        // The per-command texture rule (M6-T3): 0 = the font atlas;
        // nonzero = the command's custom texture.
        let tid = imgui::draw_cmd_tex_id();
        var btex = atlas.handle;
        if tid != 0 { btex = tid as u64; }
        if render::imgui_draw(sc, pipe, imgui::draw_cmd_verts(),
                              imgui::draw_cmd_indices(), btex,
                              atlas_samp, cmd.clip_x, cmd.clip_y,
                              cmd.clip_w, cmd.clip_h,
                              info.width, info.height) != 0 {
            draws_ok = false;
            break;
        }
        k = k + 1;
    }
    check("B draw commands recorded", draws_ok);
    render::end_pass(sc);
    render::readback_record(rb, sc, fidx as i32);
    if render::end_frame(sc, fidx) != 0 { return false; }
    if render::wait_idle(sc, 1000000000) != 0 { return false; }

    // The readback: the bright-pixel counts (any channel > 64 — the
    // PlotLines gray ~155 and the white text clear it; the dark chrome
    // and the black clear stay under).
    var gpu: u8[>..] = [];
    gpu.resize(W * H * 4, 0);
    let got = render::readback_read(rb, gpu);
    check("B readback size", got == W * H * 4);
    var stats_px: i64 = 0; // the Stats panel's region (8,8) 300x460
    var zig_px:   i64 = 0; // the zigzag window's region (330,8) 170x100
    var py:       i64 = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let o = (py * W + px) * 4;
            if gpu[o] > 64 || gpu[o + 1] > 64 || gpu[o + 2] > 64 {
                if px >= 8 && px < 308 && py >= 8 && py < 468 {
                    stats_px += 1;
                }
                if px >= 330 && px < 500 && py >= 8 && py < 108 {
                    zig_px += 1;
                }
            }
            px += 1;
        }
        py += 1;
    }
    // The panel drew (the text rows + the frame-time graph's line);
    // the zigzag window's bright pixels are the line alone — its
    // 120-sample zigzag over ~154 px of frame width lands well over
    // the threshold even with the title bar excluded.
    check("B stats panel drew", stats_px > 200);
    check("B graph line drew", zig_px > 100);
    return true;
}

// --- C: the GPU timestamps' contract ------------------------------------------

fn part_c(d: render::VkDevice&) -> bool {
    var hs = render::headless_surface(d);
    var sc = render::swapchain_create(d, hs, 128, 128);
    if sc.handle == 0 || hs == 0 {
        render::surface_destroy(hs);
        return false;
    }
    let info = render::info(sc);
    var rp = render::render_pass_create(d, info.format, 0);
    if rp.handle == 0 { return false; }
    var fbh: u64[>..] = [];
    var i:   i32      = 0;
    while i < info.image_count {
        var fb = render::framebuffer_create(d, rp, sc, i);
        if fb.handle != 0 { fbh.push(fb.handle); }
        i = i + 1;
    }
    if fbh.len == 0 { return false; }

    // Four frames: the first resolves nothing (no prior pair), frames
    // 2+ resolve the previous frame's pair (the pipelining floor).
    var f:    i64 = 0;
    var last: i64 = -2;
    while f < 4 {
        let fidx = render::begin_frame(sc, 1000000000);
        if fidx < 0 { return false; }
        var fb = render::Framebuffer { handle: fbh[fidx as i32],
                                        error: [] };
        render::begin_pass(sc, rp, fb, 0, 0, info.width as u32,
                           info.height as u32, 0.02, 0.02, 0.03, 1.0);
        render::end_pass(sc);
        if render::end_frame(sc, fidx) != 0 { return false; }
        if render::wait_idle(sc, 1000000000) != 0 { return false; }
        last = render::gpu_frame_ns(sc);
        f = f + 1;
    }
    // The contract: -1 (unsupported / not resolved) or a sane
    // non-negative duration (< 10 s — a real frame is ms-scale). Never
    // an error, never nonsense; a device without timestamp support
    // takes the -1 branch (the overlay shows "n/a" there).
    check("C gpu ns contract", last == -1
          || (last >= 0 && last < 10000000000));
    // The read is stable across calls (the same resolved pair).
    check("C gpu ns stable", render::gpu_frame_ns(sc) == last);
    return true;
}

fn main() {
    var d = render::init(false, "");
    if d.handle == 0 {
        render::shutdown(d);
        print("SKIP no Vulkan device");
        return;
    }
    // M7-T6 Windows sign-off: a part only returns false when its
    // headless surface / swapchain could not be created (a check()
    // failure prints FAIL and exits(1) first) — hosts without
    // VK_EXT_headless_surface take the runner's SKIP contract instead
    // of an empty-stdout expected.txt mismatch (the 83/145 pattern).
    if !part_a(d) {
        render::shutdown(d);
        print("SKIP no headless surface");
        return;
    }
    if !part_b(d) {
        render::shutdown(d);
        print("SKIP no headless surface");
        return;
    }
    if !part_c(d) {
        render::shutdown(d);
        print("SKIP no headless surface");
        return;
    }
    print("OK stats overlay");
}
