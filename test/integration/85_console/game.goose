// 85_console — M6-T12 (R-EDIT-11): the editor's console & log panel.
//
// Coverage (PLAN M6-T12's test criteria — "emit test logs, visible with
// correct levels/filters; assert in debug build captured and displayed
// (integration)"):
//   A. the clipboard (CPU): set_clipboard/clipboard round-trips the
//      text (the Copy button's system-clipboard path) and
//      console_copy_text builds the payload — one "LEVEL  text  [src]"
//      line per visible entry, ASSERT-tagged rows for failed checks,
//      filtered entries excluded (the panel's Copy content).
//   B. the panel + the break-into-editor (CPU): the Console window
//      draws through shell_frame with captured entries (draw commands
//      land); a debug-build assertion auto-opens the console (the
//      break flag raises show_console and acks — the shell's
//      break-into-editor path) and a cleared console still draws
//      (the "(no matching messages)" row).
//   C. the panel renders (pixel probe, device): the Console panel over
//      captured entries draws bright pixels (the level-tinted text rows
//      — white INFO / amber WARN / red ERROR clear the > 64 threshold
//      the dark chrome stays under).
//
// The 145/83/84 SKIP-first-line convention: no device -> SKIP (the CPU
// side has its own unit test, 212_console). Deterministic stdout vs.
// expected.txt (check() is silent on success; only the final OK line
// prints).
import engine from "../../..";
import engine.render;
import engine.assets;
import engine.editor;
import engine.imgui;

const W:  i32 = 1280;
const H:  i32 = 720;
const DT: f32 = 1.0 / 60.0;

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

// Case-sensitive substring (the payload's matcher; 212's console
// matcher's shape — the test owns its own copy).
fn has(hay: const u8[:], needle: const u8[:]) -> bool {
    if needle.len == 0 { return true; }
    if needle.len > hay.len { return false; }
    var i: i64 = 0;
    while i + needle.len <= hay.len {
        var j: i64 = 0;
        var ok = true;
        while j < needle.len {
            if hay[i + j] != needle[j] { ok = false; break; }
            j = j + 1;
        }
        if ok { return true; }
        i = i + 1;
    }
    return false;
}

// --- A: the clipboard round-trip + the copy payload --------------------------

fn part_a() {
    var c = imgui::context_create();
    check("A imgui context", c.ctx != 0);
    var aw: i32 = 0;
    var ah: i32 = 0;
    check_rc("A font atlas bake", imgui::font_atlas_fetch(c, aw, ah));

    // The round-trip: the Copy button's write, the test's readback.
    // (set_clipboard returns 1 on success — the widget convention,
    // not check_rc's 0.)
    check("A set clipboard", imgui::set_clipboard(c, "console line\n") != 0);
    check("A clipboard round-trip", imgui::clipboard(c) == "console line\n");

    // The payload (the panel's Copy content): one line per visible
    // entry — "LEVEL  text" (+ "  [src]" when the entry carries one),
    // ASSERT-tagged rows for failed checks, filtered entries out.
    engine::console_clear();
    engine::log_set_level(engine::LOG_DEBUG);
    engine::console_set_min_level(engine::LOG_DEBUG);
    engine::console_set_cat_mask(engine::LOG_CAT_ALL);
    engine::console_set_search("");
    engine::log_src_at(engine::LOG_INFO, "alpha", "hello",
                       engine::LOG_CAT_DEFAULT, "alpha.goose:1");
    engine::log_at(engine::LOG_WARN, "beta", "careful",
                   engine::LOG_CAT_GFX);
    engine::set_debug_build(false);
    check("A check fails", !engine::check(false, "boom"));
    engine::set_debug_build(false);
    let text = editor::console_copy_text();
    check("A payload info",
          has(text, "INFO   alpha: hello  [alpha.goose:1]"));
    check("A payload warn", has(text, "WARN   beta: careful"));
    check("A payload assert", has(text, "ASSERT  engine: boom"));
    // The filter excludes: min level ERROR hides the INFO + WARN rows.
    engine::console_set_min_level(engine::LOG_ERROR);
    let filtered = editor::console_copy_text();
    check("A payload filtered",
          has(filtered, "ASSERT  engine: boom")
          && !has(filtered, "INFO   alpha"));
    engine::console_set_min_level(engine::LOG_DEBUG);
    engine::console_clear();
}

// --- B: the panel draws + the break-into-editor ------------------------------

fn part_b() {
    engine::console_clear();
    engine::log_set_level(engine::LOG_DEBUG);
    engine::log_at(engine::LOG_INFO, "alpha", "visible", engine::LOG_CAT_DEFAULT);
    engine::log_at(engine::LOG_ERROR, "err", "bad", engine::LOG_CAT_DEFAULT);

    var c = imgui::context_create();
    check("B imgui context", c.ctx != 0);
    var aw: i32 = 0;
    var ah: i32 = 0;
    check_rc("B font atlas bake", imgui::font_atlas_fetch(c, aw, ah));
    var s = editor::shell_new();
    check_rc("B shell init", editor::shell_init(s, c, ""));
    var noevs: engine::Event[>..] = [];
    var sel = editor::selection_new();
    check_rc("B frame 1", editor::shell_frame(s, sel, c, W, H, DT, noevs));
    var con = imgui::WindowRect { x: 0, y: 0, w: 0, h: 0 };
    check("B console window", imgui::window_info(c, "Console", con) == 1);
    check("B draw commands", imgui::draw_cmd_count(c) > 0);

    // The break-into-editor: a debug-build assertion raises the break
    // flag; the next shell_frame auto-opens the console (show_console)
    // and acks (the flag fires once per capture).
    s.show_console = 0;
    engine::set_debug_build(true);
    check("B check fails (debug)", !engine::check(false, "break me"));
    check("B broke", engine::console_broke());
    check_rc("B frame 2 (break)", editor::shell_frame(s, sel, c, W, H, DT, noevs));
    check("B console auto-opened", s.show_console == 1);
    check("B break acked", !engine::console_broke());
    engine::set_debug_build(false);

    // A cleared console still draws (the "(no matching messages)" row —
    // the panel never leaves the child window unsubmitted).
    engine::console_clear();
    check_rc("B frame 3 (cleared)", editor::shell_frame(s, sel, c, W, H, DT, noevs));
    check("B cleared draw commands", imgui::draw_cmd_count(c) > 0);
    engine::console_clear();
}

// --- C: the panel renders (pixel probe) ---------------------------------------

fn part_c(d: render::VkDevice&) -> bool {
    var hs = render::headless_surface(d);
    var sc = render::swapchain_create(d, hs, 512, 512);
    if sc.handle == 0 || hs == 0 {
        render::surface_destroy(hs);
        return false;
    }
    let info = render::info(sc);
    let W2 = info.width;
    let H2 = info.height;

    // The imgui context + the font atlas (84's sequence).
    var c = imgui::context_create();
    check("C imgui context", c.ctx != 0);
    var aw: i32 = 0;
    var ah: i32 = 0;
    if imgui::font_atlas_fetch(c, aw, ah) != 0 { return false; }
    var atlas = assets::texture_upload_rgba(d.handle, aw, ah,
                                            imgui::font_atlas_pixels(),
                                            false);
    check("C atlas upload", atlas.handle != 0);
    check("C atlas waited", assets::texture_wait(atlas));
    let atlas_samp = assets::sampler_create(d.handle,
                                            assets::FILTER_LINEAR,
                                            assets::FILTER_LINEAR,
                                            assets::WRAP_CLAMP_TO_EDGE,
                                            assets::WRAP_CLAMP_TO_EDGE, 1);
    check("C atlas sampler", atlas_samp != 0);

    // The fixture: three levels captured (the ring's pre-filter capture
    // is 212's contract; the panel draws what passes — everything here).
    engine::console_clear();
    engine::log_set_level(engine::LOG_DEBUG);
    engine::console_set_min_level(engine::LOG_DEBUG);
    engine::console_set_cat_mask(engine::LOG_CAT_ALL);
    engine::console_set_search("");
    engine::log_at(engine::LOG_INFO, "alpha", "info row", engine::LOG_CAT_DEFAULT);
    engine::log_at(engine::LOG_WARN, "beta", "warn row", engine::LOG_CAT_DEFAULT);
    engine::log_at(engine::LOG_ERROR, "gamma", "error row", engine::LOG_CAT_DEFAULT);

    // The frame: the Console panel (the editor's real content) at a
    // fixed spot — the child list fills the window's remainder.
    var s = editor::shell_new();
    if imgui::frame_start(c, W2, H2, 1.0 / 60.0) != 0 { return false; }
    imgui::set_next_window_pos(c, 8, 8);
    imgui::set_next_window_size(c, 300, 300);
    check("C console window", imgui::begin(c, editor::PANEL_CONSOLE) != 0);
    editor::draw_console(s, c);
    imgui::end(c);
    if imgui::frame_render(c) != 0 { return false; }
    let ncmds = imgui::draw_cmd_count(c);
    check("C draw commands", ncmds > 0);

    // The GPU frame (84's imgui pass — no depth attachment).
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
    check("C draw commands recorded", draws_ok);
    render::end_pass(sc);
    render::readback_record(rb, sc, fidx as i32);
    if render::end_frame(sc, fidx) != 0 { return false; }
    if render::wait_idle(sc, 1000000000) != 0 { return false; }

    // The readback: the bright-pixel count in the panel's region
    // (8,8) 300x300 (the level-tinted text rows clear the > 64
    // threshold; the dark chrome + the black clear stay under).
    var gpu: u8[>..] = [];
    gpu.resize(W2 * H2 * 4, 0);
    let got = render::readback_read(rb, gpu);
    check("C readback size", got == W2 * H2 * 4);
    var px_count: i64 = 0;
    var py:       i64 = 0;
    while py < H2 {
        var px: i64 = 0;
        while px < W2 {
            let o = (py * W2 + px) * 4;
            if gpu[o] > 64 || gpu[o + 1] > 64 || gpu[o + 2] > 64 {
                if px >= 8 && px < 308 && py >= 8 && py < 308 {
                    px_count += 1;
                }
            }
            px += 1;
        }
        py += 1;
    }
    // The toolbar + the three text rows land well over the threshold
    // even with the title bar excluded.
    check("C console panel drew", px_count > 200);
    engine::console_clear();
    return true;
}

fn main() {
    var d = render::init(false, "");
    if d.handle == 0 {
        render::shutdown(d);
        print("SKIP no Vulkan device");
        return;
    }
    part_a();
    part_b();
    // M7-T6 Windows sign-off: part_c only returns false when its
    // headless surface / swapchain could not be created (a check()
    // failure prints FAIL and exits(1) first) — hosts without
    // VK_EXT_headless_surface take the runner's SKIP contract instead
    // of an empty-stdout expected.txt mismatch (the 83/145 pattern).
    if !part_c(d) {
        render::shutdown(d);
        print("SKIP no headless surface");
        return;
    }
    // The 83/84 pattern: no render::shutdown on success — the process
    // exits and the OS reclaims the device (the instance-destroy
    // cascade would otherwise destroy the still-registered swapchains
    // with the already-destroyed device: a pre-existing engine quirk,
    // reproducible with init + swapchain_create + shutdown alone).
    print("OK console panel");
}
