// M6-T1 integration: the Dear ImGui overlay spike (R-EDIT-14, ADR-09).
//
// The whole M6-T1 stack headless: the eng_imgui_* shim (vendored Dear
// ImGui v1.93.1-docking) builds one dockable window, the per-command
// draw-data export feeds render.goose's imgui_draw (the imgui pass —
// push-constant pixel->NDC + font-atlas sample), and the readback
// proves ImGui's pixels landed:
//   * the frame produced draw commands (the window exists),
//   * every command recorded clean (the pipeline + descriptor path),
//   * the readback shows non-clear pixels inside the window's region
//     and nothing outside it (the transform + scissor are right — a
//     wrong pixel->NDC or a stuck scissor draws garbage elsewhere),
//   * zero Vulkan validation messages over setup + the frame (05_game's
//     delta gate; the layer is best-effort, so a machine without it
//     trivially passes — CI's lavapipe run is the real gate).
//
// The clear is black: it encodes identically under every swapchain
// format interpretation (97's reasoning) AND survives the readback's
// per-pixel RGBA8 decode (format-agnostic: no 97-style format gate —
// the assertions hold for RGBA8/BGRA8/A2B10G10R10, sRGB or not; a
// black texel decodes to [0,0,0,255], any non-black texel keeps a
// non-zero RGB byte through every decode).
//
// The input path rides the same frame: synthetic events through
// feed_event (the event-ring dispatch M6-T2's frame loop will use —
// cursor/char/scroll/key/mouse; no state to assert, the point is the
// feed crossing the shim without error).
//
// M6-T3 regression (multi-command frames): two more windows, each
// holding an Image of a different solid-color texture. The M6-T1
// draw path memcpy'd every command's payload at offset 0 and wrote
// one descriptor set per slot — in a multi-command frame every draw
// executed with the LAST command's vertices sampling the LAST
// command's texture (the editor frame came out as clear color). The
// appended-buffer + per-frame texture-set cache fix is pinned here:
// each window's region must show ITS color (red-dominant /
// blue-dominant pixels inside the region, none outside it).
//
// GPU half runs only where a device exists (the parity pattern of
// 97_pbr_sphere): machines without one print a visible "SKIP <reason>"
// line (exit 0); run_tests.py reports a leading SKIP as a skip without
// comparing expected.txt. On a working device the run prints exactly
// the expected.txt line.
import engine from "../../..";
import engine.render;
import engine.assets;
import engine.imgui;
import std;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

// A shim call's result: non-zero fails with the shim's last error
// (the reason is in the message — the draw path's handle/size/kind
// checks are the likeliest failure points).
fn check_rc(name: const u8[:], rc: i32) {
    if rc != 0 {
        print("FAIL ", name, ": ", imgui::last_error());
        exit(1);
    }
}

fn main() {
    var d = render::init(true, ""); // validation on — the test's gate
    if d.handle == 0 {
        render::shutdown(d);
        print("SKIP no Vulkan device");
        return;
    }
    var hs = render::headless_surface(d);
    var sc = render::swapchain_create(d, hs, 480, 270);
    if sc.handle == 0 || hs == 0 {
        render::surface_destroy(hs);
        render::shutdown(d);
        print("SKIP no headless surface");
        return;
    }
    let info = render::info(sc);
    let W = info.width;
    let H = info.height;

    // 05_game's validation delta gate: zero messages over setup + the
    // frame (captured before any pipeline/texture work).
    var verr0: i64 = 0;
    if d.instance != 0 {
        verr0 = render::validation_errors(d);
    }

    // --- ImGui: context + docking + the font atlas ----------------------------
    var c = imgui::context_create();
    check("imgui context", c.ctx != 0);
    check_rc("docking on", imgui::set_docking(c, 1));

    // The font atlas: bake, upload (srgb = false — glyph coverage
    // data, not albedo), wait, linear/clamp sampler.
    var aw: i32 = 0;
    var ah: i32 = 0;
    check_rc("font atlas fetch", imgui::font_atlas_fetch(c, aw, ah));
    check("font atlas size", aw > 0 && ah > 0);
    var atlas = assets::texture_upload_rgba(d.handle, aw, ah,
                                            imgui::font_atlas_pixels(), false);
    check("atlas upload", atlas.handle != 0);
    check("atlas upload waited", assets::texture_wait(atlas));
    let atlas_samp = assets::sampler_create(d.handle, assets::FILTER_LINEAR,
                                            assets::FILTER_LINEAR,
                                            assets::WRAP_CLAMP_TO_EDGE,
                                            assets::WRAP_CLAMP_TO_EDGE, 1);
    check("atlas sampler", atlas_samp != 0);

    // The regression's two solid-color textures (4x4, RGBA8, one
    // color — the linear sampler samples it exactly).
    var redpx: u8[>..] = [];
    redpx.resize(4 * 4 * 4, 0);
    var pi: i64 = 0;
    while pi < 16 {
        redpx[pi * 4] = 255;     // R
        redpx[pi * 4 + 3] = 255; // A
        pi += 1;
    }
    var red = assets::texture_upload_rgba(d.handle, 4, 4, redpx, false);
    check("red upload", red.handle != 0);
    check("red waited", assets::texture_wait(red));
    var bluepx: u8[>..] = [];
    bluepx.resize(4 * 4 * 4, 0);
    pi = 0;
    while pi < 16 {
        bluepx[pi * 4 + 2] = 255; // B
        bluepx[pi * 4 + 3] = 255; // A
        pi += 1;
    }
    var blue = assets::texture_upload_rgba(d.handle, 4, 4, bluepx, false);
    check("blue upload", blue.handle != 0);
    check("blue waited", assets::texture_wait(blue));

    // --- the frame's widgets (the spike's seed surface) ------------------------
    check_rc("frame start", imgui::frame_start(c, W, H, 1.0 / 60.0));

    // Input first (the event-ring dispatch — synthetic; M6-T2's frame
    // loop feeds pump()'s events here instead).
    check_rc("feed cursor",
             imgui::feed_event(c, engine::Event.Cursor { x: 105.0, y: 120.0 }));
    check_rc("feed char",
             imgui::feed_event(c, engine::Event.Char { codepoint: 65 }));
    check_rc("feed scroll",
             imgui::feed_event(c, engine::Event.Scroll { x: 0.0, y: -1.0 }));
    check_rc("feed key",
             imgui::feed_event(c, engine::Event.Key { key: 342, action: 1, mods: 0 }));
    check_rc("feed mouse press",
             imgui::feed_event(c, engine::Event.MouseButton { button: 0, action: 1, mods: 0 }));
    check_rc("feed mouse release",
             imgui::feed_event(c, engine::Event.MouseButton { button: 0, action: 0, mods: 0 }));
    check_rc("feed closed ignored",
             imgui::feed_event(c, engine::Event.Closed));

    // One dockable window (docking is on above; the dockspace layout
    // itself is M6-T2 — this proves the flag + a floating window).
    imgui::set_next_window_pos(c, 10, 10);
    imgui::set_next_window_size(c, 200, 150);
    var show_grid: i32 = 1;
    check("window visible", imgui::begin(c, "M6-T1 spike") != 0);
    imgui::text(c, "hello, imgui");
    imgui::separator(c);
    check_rc("checkbox", imgui::checkbox(c, "show grid", show_grid));
    imgui::button(c, "press me");
    imgui::end(c);

    // The regression's two windows: one Image each (the content-region
    // fill — the viewport panel's pattern), different textures, disjoint
    // regions (the spike window's outer extent stays left of x=240).
    imgui::set_next_window_pos(c, 230, 10);
    imgui::set_next_window_size(c, 150, 100);
    check("red window", imgui::begin(c, "red") != 0);
    var rsz = imgui::ContentSize { w: 0, h: 0 };
    check_rc("red content avail", imgui::content_avail(c, rsz));
    check_rc("red image", imgui::image(c, red.handle as i64, rsz.w, rsz.h));
    imgui::end(c);
    imgui::set_next_window_pos(c, 230, 140);
    imgui::set_next_window_size(c, 150, 100);
    check("blue window", imgui::begin(c, "blue") != 0);
    var bsz = imgui::ContentSize { w: 0, h: 0 };
    check_rc("blue content avail", imgui::content_avail(c, bsz));
    check_rc("blue image", imgui::image(c, blue.handle as i64, bsz.w,
                                        bsz.h));
    imgui::end(c);
    check_rc("frame render", imgui::frame_render(c));

    let ncmds = imgui::draw_cmd_count(c);
    check("draw commands", ncmds > 0);

    // --- the GPU frame ----------------------------------------------------------
    // No depth attachment: the overlay composites over everything (the
    // pipeline's depth state is off either way).
    var rp = render::render_pass_create(d, info.format, 0);
    check("render pass", rp.handle != 0);
    var pipe = render::imgui_pipeline(d, rp);
    check("imgui pipeline", pipe.handle != 0);
    var rb = render::readback_create(d, sc, info.width, info.height);
    check("readback", rb.handle != 0);
    var fbh: u64[>..] = [];
    var i:   i32      = 0;
    while i < info.image_count {
        var fb = render::framebuffer_create(d, rp, sc, i);
        if fb.handle != 0 { fbh.push(fb.handle); }
        i = i + 1;
    }
    check("framebuffers", fbh.len == info.image_count);

    let fidx = render::begin_frame(sc, 1000000000);
    check("begin_frame", fidx >= 0);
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
        // nonzero = the command's custom texture (the Images' handles).
        let tid = imgui::draw_cmd_tex_id();
        var btex = atlas.handle;
        if tid != 0 { btex = tid as u64; }
        if render::imgui_draw(sc, pipe, imgui::draw_cmd_verts(),
                              imgui::draw_cmd_indices(), btex,
                              atlas_samp, cmd.clip_x, cmd.clip_y,
                              cmd.clip_w, cmd.clip_h,
                              info.width, info.height) != 0 {
            print("FAIL imgui draw ", k, ": ", render::last_error());
            draws_ok = false;
            break;
        }
        k = k + 1;
    }
    check("draw commands recorded", draws_ok);
    render::end_pass(sc);
    render::readback_record(rb, sc, fidx as i32);
    check("end_frame", render::end_frame(sc, fidx) == 0);
    check("wait_idle", render::wait_idle(sc, 1000000000) == 0);

    // --- readback: the window's pixels vs the clear ----------------------------
    var gpu: u8[>..] = [];
    gpu.resize(W * H * 4, 0);
    let got = render::readback_read(rb, gpu);
    check("readback size", got == W * H * 4);

    // The window at (10,10) + 200x150: the size may mean content or
    // outer (ImGui's decoration ambiguity — title bar ~19px + 1px
    // border), so the outer extent is <= (212, 181) either way. The
    // "drawn region" carries a 28px margin (decoration slack; the
    // shadow is invisible on a black clear — black over black). The
    // far corner is comfortably outside it.
    var drew:         i64 = 0; // non-clear pixels (the window's geometry)
    var outside:      i64 = 0; // non-clear pixels outside the drawn region
    var corner_dirty: i64 = 0; // non-clear pixels in the far corner
    var red_px:       i64 = 0; // red-dominant pixels (the red Image)
    var red_out:      i64 = 0; // ...outside the red window's region
    var blue_px:      i64 = 0; // blue-dominant pixels (the blue Image)
    var blue_out:     i64 = 0; // ...outside the blue window's region
    var py:           i64 = 0;
    while py < H {
        var px: i64 = 0;
        while px < W {
            let o = (py * W + px) * 4;
            // A pixel is "clear" iff it matches the black clear's
            // decode ([0,0,0,255] under every format — see the header);
            // any non-zero RGB byte (or a wrong alpha) means drawn.
            let dirty = gpu[o] != 0 || gpu[o + 1] != 0 || gpu[o + 2] != 0
                     || gpu[o + 3] != 255;
            if dirty {
                drew += 1;
                // The drawn region: the spike window's margin + the
                // two regression windows' columns (their y ranges
                // tile the frame, so the union is the x band).
                let in_spike = px < 240 && py < 208;
                let in_lr = px >= 218 && px <= 404;
                if !in_spike && !in_lr { outside += 1; }
                if px >= 405 && py >= 216 { corner_dirty += 1; }
            }
            // The regression's color pins: channel-dominant counts (the
            // decode is format-agnostic and monotonic per channel — a
            // solid red texel stays red-dominant under every swapchain
            // format interpretation, see the header).
            let rr = gpu[o];
            let gg = gpu[o + 1];
            let bb = gpu[o + 2];
            if rr > 128 && gg < 64 && bb < 64 {
                red_px += 1;
                if !(px >= 236 && px <= 374 && py >= 35 && py <= 105) {
                    red_out += 1;
                }
            }
            if bb > 128 && rr < 64 && gg < 64 {
                blue_px += 1;
                if !(px >= 236 && px <= 374 && py >= 165 && py <= 235) {
                    blue_out += 1;
                }
            }
            px += 1;
        }
        py += 1;
    }
    check("imgui drew pixels", drew > 0);
    check("nothing drawn outside the window region", outside == 0);
    check("far corner clean", corner_dirty == 0);
    check("red image drew", red_px > 0);
    check("red pixels stay in the red region", red_out == 0);
    check("blue image drew", blue_px > 0);
    check("blue pixels stay in the blue region", blue_out == 0);

    // The validation gate (05_game's delta pattern).
    let verr = render::validation_errors(d) as i64;
    check("validation clean", verr - verr0 == 0);

    // --- teardown: render objects first, then the engine ------------------------
    render::readback_destroy(rb);
    var i2: i64 = 0;
    while i2 < fbh.len {
        var fb2 = render::Framebuffer { handle: fbh[i2], error: [] };
        render::framebuffer_destroy(fb2);
        i2 += 1;
    }
    render::imgui_pipeline_destroy(pipe);
    render::render_pass_destroy(rp);
    assets::texture_destroy(atlas);
    assets::texture_destroy(red);
    assets::texture_destroy(blue);
    assets::sampler_destroy(atlas_samp);
    render::swapchain_destroy(sc);
    render::surface_destroy(hs);
    imgui::context_destroy(c);
    render::shutdown(d);
    print("imgui ok");
}
