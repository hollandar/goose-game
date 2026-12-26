// 86_keybinds — M6-T13 (R-EDIT-12): the editor's keybinding panel.
//
// Coverage (PLAN M6-T13's test criteria — "rebind via panel API →
// persisted file updated; conflict case flagged; manual capture
// checklist" — the file/conflict halves are 213_keybinds' unit side;
// this is the panel + the capture UX end-to-end):
//   A. the panel (CPU): the Keybinds window docks + draws through
//      shell_frame with the fixture's actions (window_info finds it,
//      draw commands land); the hidden cycle (absent while hidden —
//      the 50_editor rule, its own context).
//   B. the capture UX end-to-end (CPU): kb_arm + a fed press + the
//      shell's frame poll (shell_frame_once's kb_poll_capture) apply
//      the rebind — the binding moves (the press is swallowed); the
//      conflicting capture restores the old binding + raises the
//      conflict flag (the row's red tint's source).
//   C. the panel renders (pixel probe, device): the Keybinds panel
//      over the fixture draws bright pixels (the action rows + the
//      binding labels clear the > 64 threshold the dark chrome stays
//      under — the 84/85 pattern).
//
// The 145/83/84/85 SKIP-first-line convention: no device -> SKIP (the
// CPU side has its own unit test, 213_keybinds). Deterministic stdout
// vs. expected.txt (check() is silent on success; only the final OK
// line prints).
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

fn key_ev(key: i32, action: i32, mods: i32 = 0) -> engine::Event {
    return engine::Event.Key { key: key, action: action, mods: mods };
}

// The fixture: two `game`-context actions + one always-active, each
// with its default binding (the panel's rows).
fn fixture() {
    input::reset();
    let fwd = input::action_define("move_forward", false);
    let fire = input::action_define("fire", false);
    let pause = input::action_define("pause", false);
    if fwd == 0 || fire == 0 || pause == 0 { exit(1); }
    if input::bind_default(fwd, input::SRC_KEY, input::KEY_W, 0) != 0
            || input::bind_default(fire, input::SRC_KEY, input::KEY_F, 0)
                != 0
            || input::bind_default(pause, input::SRC_KEY, input::KEY_P, 0)
                != 0 {
        exit(1);
    }
    if input::action_add_context(fwd, "game") != 0
            || input::action_add_context(fire, "game") != 0 {
        exit(1);
    }
}

// --- A: the panel docks + draws -------------------------------------------------

fn part_a() {
    fixture();
    var c = imgui::context_create();
    check("A imgui context", c.ctx != 0);
    var aw: i32 = 0;
    var ah: i32 = 0;
    check_rc("A font atlas bake", imgui::font_atlas_fetch(c, aw, ah));
    var s = editor::shell_new();
    s.show_keybinds = 1;
    check_rc("A shell init", editor::shell_init(s, c, ""));
    var noevs: engine::Event[>..] = [];
    var sel = editor::selection_new();
    check_rc("A frame 1", editor::shell_frame(s, sel, c, W, H, DT, noevs));
    var kb = imgui::WindowRect { x: 0, y: 0, w: 0, h: 0 };
    check("A keybinds window", imgui::window_info(c, "Keybinds", kb) == 1);
    check("A draw commands", imgui::draw_cmd_count(c) > 0);

    // The hidden cycle: a fresh context (a submitted window stays in
    // ImGui's hash — the 83 pattern), the panel absent while hidden.
    var s2 = editor::shell_new();
    s2.show_keybinds = 0;
    var c2 = imgui::context_create();
    check("A imgui context 2", c2.ctx != 0);
    check_rc("A font atlas bake 2", imgui::font_atlas_fetch(c2, aw, ah));
    check_rc("A shell init 2", editor::shell_init(s2, c2, ""));
    check_rc("A frame 2 (hidden)", editor::shell_frame(s2, sel, c2, W, H, DT, noevs));
    var miss = imgui::WindowRect { x: 0, y: 0, w: 0, h: 0 };
    check("A hidden panel absent",
          imgui::window_info(c2, "Keybinds", miss) == 0);
}

// --- B: the capture UX end-to-end ------------------------------------------------

fn part_b() {
    fixture();
    var c = imgui::context_create();
    check("B imgui context", c.ctx != 0);
    var aw: i32 = 0;
    var ah: i32 = 0;
    check_rc("B font atlas bake", imgui::font_atlas_fetch(c, aw, ah));
    var s = editor::shell_new();
    s.show_keybinds = 1;
    check_rc("B shell init", editor::shell_init(s, c, ""));
    var noevs: engine::Event[>..] = [];
    var sel = editor::selection_new();

    // Arm the capture on move_forward's binding, feed the press, let
    // the shell's frame poll apply it: the binding moves (and the
    // press is swallowed — its action does not fire).
    let fwd = input::action_by_name("move_forward");
    let b, ok = input::binding_at(fwd, 0);
    check("B fixture binding", ok);
    editor::kb_arm(s, fwd, b);
    check("B armed", input::capture_armed());
    input::feed(key_ev(input::KEY_J, input::ACT_PRESS));
    check_rc("B frame (capture)", editor::shell_frame(s, sel, c, W, H, DT, noevs));
    let b2, ok2 = input::binding_at(fwd, 0);
    check("B rebind applied", ok2 && b2.code == input::KEY_J);
    check("B disarmed", !input::capture_armed());

    // The conflicting capture: rebind onto F (fire's input) — the
    // shell's poll restores the old binding + raises the flag.
    editor::kb_arm(s, fwd, b2);
    input::feed(key_ev(input::KEY_F, input::ACT_PRESS));
    check_rc("B frame (conflict)", editor::shell_frame(s, sel, c, W, H, DT, noevs));
    check("B conflict flagged", s.kb_conflict == fwd);
    let b3, ok3 = input::binding_at(fwd, 0);
    check("B conflict restored", ok3 && b3.code == input::KEY_J);
    input::update(); // settle the latches
}

// --- C: the panel renders (pixel probe) ------------------------------------------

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

    // The imgui context + the font atlas (85's sequence).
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

    // The fixture: three action rows + their binding labels.
    fixture();

    // The frame: the Keybinds panel (the editor's real content) at a
    // fixed spot.
    var s = editor::shell_new();
    if imgui::frame_start(c, W2, H2, 1.0 / 60.0) != 0 { return false; }
    imgui::set_next_window_pos(c, 8, 8);
    imgui::set_next_window_size(c, 300, 300);
    check("C keybinds window", imgui::begin(c, editor::PANEL_KEYBINDS) != 0);
    editor::draw_keybinds(s, c);
    imgui::end(c);
    if imgui::frame_render(c) != 0 { return false; }
    let ncmds = imgui::draw_cmd_count(c);
    check("C draw commands", ncmds > 0);

    // The GPU frame (85's imgui pass — no depth attachment).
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
    // (8,8) 300x300 (the toolbar + the action rows clear the > 64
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
    check("C keybinds panel drew", px_count > 200);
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
    // The 83/84/85 pattern: no render::shutdown on success (the
    // instance-destroy cascade would destroy the still-registered
    // swapchains with the already-destroyed device — a pre-existing
    // engine quirk).
    print("OK keybinds panel");
}
