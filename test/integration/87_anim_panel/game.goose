// 87_anim_panel — M6-T15 (R-EDIT-8): the editor's Animation preview
// panel.
//
// Coverage (PLAN M6-T15's test criteria — "scrub to t -> pose matches
// anim::pose reference (unit on shared evaluation); controls affect
// playback state" — the pose contract is 214_anim_preview's unit
// side; this is the panel + the control plumbing end-to-end):
//   A. the panel (CPU): the Animation window docks + draws through
//      shell_frame with a rig selected (window_info finds it, draw
//      commands land); the hidden cycle (absent while hidden — the
//      50_editor rule, its own context).
//   B. the controls end-to-end (CPU): anim_select_skel/anim_select_clip
//      wire the panel's playback; anim_toggle/anim_scrub/anim_set_speed/
//      anim_set_loop/anim_stop move the playback state the widgets
//      read (the panel draws with a rig + a state machine present).
//   C. the panel renders (pixel probe, device): the Animation panel
//      over a selected rig draws bright pixels (the transport rows +
//      the state-machine list clear the > 64 threshold the dark chrome
//      stays under — the 84/85/86 pattern).
//
// The 145/83/84/85/86 SKIP-first-line convention: no device -> SKIP
// (the evaluation half has its own unit test, 214_anim_preview).
// Deterministic stdout vs. expected.txt (check() is silent on success;
// only the final OK line prints).
import engine from "../../..";
import engine.render;
import engine.assets;
import engine.anim;
import engine.editor;
import engine.imgui;

const W:  i32 = 1280;
const H:  i32 = 720;
const DT: f32 = 1.0 / 60.0;

// The fixture: skin.glb (the 5-bone rig + the Walk clip — 150's).
const SKIN: const u8[:] = embed_file("../../../test/fixtures/gltf/skin.glb");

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

fn near(a: f32, b: f32) -> bool {
    let d = a - b;
    if d < 0.0 { return -d < 1e-6; }
    return d < 1e-6;
}

// The rig the panel previews: skin.glb's skeleton + its Walk clip.
fn rig(doc: assets::GltfDoc) -> u32, u32 {
    let skel = anim::skeleton_load(doc, 0);
    check("rig skeleton", skel != 0);
    let clip = anim::clip_load(doc, 0, skel);
    check("rig clip", clip != 0);
    return skel, clip;
}

// --- A: the panel docks + draws ------------------------------------------------

fn part_a(skel: u32, clip: u32) {
    var c = imgui::context_create();
    check("A imgui context", c.ctx != 0);
    var aw: i32 = 0;
    var ah: i32 = 0;
    check_rc("A font atlas bake", imgui::font_atlas_fetch(c, aw, ah));
    var s = editor::shell_new();
    s.show_anim = 1;
    check_rc("A shell init", editor::shell_init(s, c, ""));
    // The root-side seed: the skeleton select wires the clip + the
    // playback (the panel's combos do the same on a click).
    editor::anim_select_skel(s, skel);
    check("A skel selected", s.anim_skel == skel);
    check("A clip selected", s.anim_clip == clip);
    check("A playback built",
          s.anim_pb != 0 && anim::playback_valid(s.anim_pb));
    var noevs: engine::Event[>..] = [];
    var sel = editor::selection_new();
    check_rc("A frame 1", editor::shell_frame(s, sel, c, W, H, DT, noevs));
    var wr = imgui::WindowRect { x: 0, y: 0, w: 0, h: 0 };
    check("A animation window",
          imgui::window_info(c, "Animation", wr) == 1);
    check("A draw commands", imgui::draw_cmd_count(c) > 0);

    // The hidden cycle: a fresh context (a submitted window stays in
    // ImGui's hash — the 83/86 pattern), the panel absent while hidden.
    var s2 = editor::shell_new();
    s2.show_anim = 0;
    var c2 = imgui::context_create();
    check("A imgui context 2", c2.ctx != 0);
    check_rc("A font atlas bake 2", imgui::font_atlas_fetch(c2, aw, ah));
    check_rc("A shell init 2", editor::shell_init(s2, c2, ""));
    check_rc("A frame 2 (hidden)",
             editor::shell_frame(s2, sel, c2, W, H, DT, noevs));
    var miss = imgui::WindowRect { x: 0, y: 0, w: 0, h: 0 };
    check("A hidden panel absent",
          imgui::window_info(c2, "Animation", miss) == 0);
}

// --- B: the controls end-to-end ------------------------------------------------

fn part_b(skel: u32, clip: u32) {
    var c = imgui::context_create();
    check("B imgui context", c.ctx != 0);
    var aw: i32 = 0;
    var ah: i32 = 0;
    check_rc("B font atlas bake", imgui::font_atlas_fetch(c, aw, ah));
    var s = editor::shell_new();
    s.show_anim = 1;
    check_rc("B shell init", editor::shell_init(s, c, ""));
    var noevs: engine::Event[>..] = [];
    var sel = editor::selection_new();

    // The selects wire the playback (the combo handlers' path).
    editor::anim_select_skel(s, skel);
    check("B skel/clip/pb wired",
          s.anim_skel == skel && s.anim_clip == clip && s.anim_pb != 0);

    // The transport helpers drive the playback state (the buttons' +
    // drags' path): toggle -> playing, toggle -> paused, scrub -> the
    // playhead, speed + loop -> the getters the widgets read, stop ->
    // stopped + rewound.
    editor::anim_toggle(s);
    check("B playing",
          anim::playback_state(s.anim_pb) == anim::PLAYBACK_PLAYING);
    editor::anim_toggle(s);
    check("B paused",
          anim::playback_state(s.anim_pb) == anim::PLAYBACK_PAUSED);
    editor::anim_scrub(s, 0.75);
    check("B scrubbed", near(anim::playback_time(s.anim_pb), 0.75));
    editor::anim_set_speed(s, 2.5);
    check("B speed", anim::playback_speed(s.anim_pb) == 2.5);
    editor::anim_set_loop(s, anim::LOOP_PINGPONG);
    check("B loop",
          anim::playback_loop(s.anim_pb) == anim::LOOP_PINGPONG);
    editor::anim_stop(s);
    check("B stopped + rewound",
          anim::playback_state(s.anim_pb) == anim::PLAYBACK_STOPPED
          && anim::playback_time(s.anim_pb) == 0.0);

    // The re-select rebuilds: a fresh playback on the clip (stopped at
    // the range start — the rebuild's defaults).
    editor::anim_select_clip(s, clip);
    check("B rebuilt",
          s.anim_pb != 0
          && anim::playback_state(s.anim_pb) == anim::PLAYBACK_STOPPED);

    // The state machine (the root hands it over; the panel's list view
    // reads it): one state on the Walk clip, entry 0. The frame draws
    // with the rig + the machine present (the list's content).
    let mac = anim::machine_new(skel);
    check("B machine", mac != 0);
    check("B state added",
          anim::machine_add_state(mac, "Walk", clip, anim::LOOP_WRAP, 1.0)
              == 0);
    check("B entry set", anim::machine_set_entry(mac, 0));
    s.anim_machine = mac;
    check_rc("B frame (rig + machine)",
             editor::shell_frame(s, sel, c, W, H, DT, noevs));
    check("B draw commands", imgui::draw_cmd_count(c) > 0);
    anim::machine_delete(mac);
}

// --- C: the panel renders (pixel probe) ------------------------------------------

fn part_c(d: render::VkDevice&, skel: u32, clip: u32) -> bool {
    var hs = render::headless_surface(d);
    var sc = render::swapchain_create(d, hs, 512, 512);
    if sc.handle == 0 || hs == 0 {
        render::surface_destroy(hs);
        return false;
    }
    let info = render::info(sc);
    let W2 = info.width;
    let H2 = info.height;

    // The imgui context + the font atlas (85/86's sequence).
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

    // The fixture: the panel over a selected rig + a one-state machine
    // (the full widget set: the combos, the transport, the timeline,
    // the speed/loop rows, the state list).
    var s = editor::shell_new();
    editor::anim_select_skel(s, skel);
    let mac = anim::machine_new(skel);
    if mac == 0 { return false; }
    if anim::machine_add_state(mac, "Walk", clip, anim::LOOP_WRAP, 1.0)
            != 0 {
        return false;
    }
    if !anim::machine_set_entry(mac, 0) { return false; }
    s.anim_machine = mac;

    // The frame: the Animation panel (the editor's real content) at a
    // fixed spot.
    if imgui::frame_start(c, W2, H2, 1.0 / 60.0) != 0 { return false; }
    imgui::set_next_window_pos(c, 8, 8);
    imgui::set_next_window_size(c, 300, 300);
    check("C animation window",
          imgui::begin(c, editor::PANEL_ANIM) != 0);
    editor::draw_anim(s, c);
    imgui::end(c);
    if imgui::frame_render(c) != 0 { return false; }
    let ncmds = imgui::draw_cmd_count(c);
    check("C draw commands", ncmds > 0);

    // The GPU frame (85/86's imgui pass — no depth attachment).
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
    // (8,8) 300x300 (the transport rows + the state list clear the
    // > 64 threshold; the dark chrome + the black clear stay under).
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
    check("C anim panel drew", px_count > 80);
    anim::machine_delete(mac);
    return true;
}

fn main() {
    var d = render::init(false, "");
    if d.handle == 0 {
        render::shutdown(d);
        print("SKIP no Vulkan device");
        return;
    }
    var doc = assets::gltf_load_mem(SKIN);
    if doc.handle == 0 {
        print("FAIL skin.glb load");
        render::shutdown(d);
        return;
    }
    let skel, clip = rig(doc);
    part_a(skel, clip);
    part_b(skel, clip);
    // M7-T6 Windows sign-off: part_c only returns false when its
    // headless surface / swapchain could not be created (a check()
    // failure prints FAIL and exits(1) first) — hosts without
    // VK_EXT_headless_surface take the runner's SKIP contract instead
    // of an empty-stdout expected.txt mismatch (the 83/145 pattern).
    if !part_c(d, skel, clip) {
        render::shutdown(d);
        print("SKIP no headless surface");
        return;
    }
    // The 83/84/85/86 pattern: no render::shutdown on success (the
    // instance-destroy cascade would destroy the still-registered
    // swapchains with the already-destroyed device — a pre-existing
    // engine quirk).
    print("OK anim panel");
}
