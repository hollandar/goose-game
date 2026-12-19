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
    var sc = render::swapchain_create(d, hs, 320, 240);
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
    var k:        i32 = 0;
    var draws_ok = true;
    while k < ncmds {
        var cmd = imgui::DrawCmdInfo { vbytes: 0, ibytes: 0,
                                       clip_x: 0, clip_y: 0,
                                       clip_w: 0, clip_h: 0 };
        if imgui::draw_cmd_fetch(c, k, cmd) != imgui::ERR_OK {
            draws_ok = false;
            break;
        }
        if render::imgui_draw(sc, pipe, imgui::draw_cmd_verts(),
                              imgui::draw_cmd_indices(), atlas.handle,
                              atlas_samp, cmd.clip_x, cmd.clip_y,
                              cmd.clip_w, cmd.clip_h,
                              info.width, info.height) != 0 {
            print("FAIL imgui draw ", k, ": ", imgui::last_error());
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
    var drew:        i64 = 0; // non-clear pixels (the window's geometry)
    var outside:     i64 = 0; // non-clear pixels outside the drawn region
    var corner_dirty: i64 = 0; // non-clear pixels in the far corner
    var py: i64 = 0;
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
                if px >= 240 || py >= 208 { outside += 1; }
                if px >= 264 && py >= 216 { corner_dirty += 1; }
            }
            px += 1;
        }
        py += 1;
    }
    check("imgui drew pixels", drew > 0);
    check("nothing drawn outside the window region", outside == 0);
    check("far corner clean", corner_dirty == 0);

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
    assets::sampler_destroy(atlas_samp);
    render::swapchain_destroy(sc);
    render::surface_destroy(hs);
    imgui::context_destroy(c);
    render::shutdown(d);
    print("imgui ok");
}
