// 88_audio_panel — M9-T6 c3 (R-AUDIO-10/12/13): the editor's Audio
// panel — mixer controls + device-status readout + persisted settings.
//
// Coverage (PLAN M9-T6's test criteria — "editor fixture changes
// update live source/material/bus state": source + material ride 232's
// write-backs, bus state rides this test's mixer round-trip; "shipping
// builds exclude editor-only audio diagnostics" is c6's nm audit):
//   A. the panel (CPU): the Audio window draws through shell_frame
//      with show_audio (window_info finds it, draw commands land); the
//      panel device is created + started on the first visible frame
//      (the mixer writes need the worker to apply them); the hidden
//      cycle (absent while hidden — the 50_editor rule, its own
//      context).
//   B. the mixer + persistence end-to-end (CPU): writes land on the
//      panel device (device_set_* -> applied counter -> mixer_state
//      readback — the plan's "fixture changes update live bus state");
//      the sidecar round-trip (save -> mutate -> load -> restored);
//      the strict shape's refusals (malformed / wrong version / wrong
//      row count / missing file / dead handles); the path resolution +
//      the NO_PROFILE branch (the config-home write branch follows
//      200's bindings_path precedent: resolve, don't write).
//   C. the panel renders (pixel probe, device): the Audio panel draws
//      bright pixels (the status rows + mixer rows clear the > 64
//      threshold the dark chrome stays under — the 84/85/86/87
//      pattern).
//
// The SKIP-first-line convention (87's): A/B are CPU-only and run
// before the device init — a device-less host still covers the mixer
// half, then takes the runner's SKIP contract. Deterministic stdout
// vs. expected.txt (check() is silent on success; only the final OK
// line prints).
import engine from "../../..";
import engine.render;
import engine.assets;
import engine.editor;
import engine.imgui;
import engine.audio;
import os; // write_file/read_file/delete_file (the sidecar fixtures)

const W:  i32 = 1280;
const H:  i32 = 720;
const DT: f32 = 1.0 / 60.0;

// The sidecar fixture (200_rebind's build/ convention).
const SIDE_PATH: const u8[:] = "build/audio-settings-test-88.json";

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

// Wait for `n` commands to be applied by the audio thread (the
// device's liveness signal). The budget is wall-clock, not spin count:
// a post made in the first two periods after start lands on the third
// (~21 ms at the default rate, plus START-op timer-reset and 10 ms
// sleep-granularity jitter — measured 21-60 ms on this host), and spin
// rate varies ~10x across hosts (the native gate's WAIT_TIMEOUT_S is
// the wall-clock precedent). 10 ms sleep steps, 2 s total.
fn wait_applied(dev: u64, n0: u64, n: u64) -> bool {
    var waited_ms: i32 = 0;
    while audio::device_commands_applied(dev) - n0 < n && waited_ms < 2000 {
        sleep(0.01);
        waited_ms = waited_ms + 10;
    }
    return audio::device_commands_applied(dev) - n0 >= n;
}

// --- A: the panel draws + the hidden cycle ----------------------------------

fn part_a() {
    var c = imgui::context_create();
    check("A imgui context", c.ctx != 0);
    var aw: i32 = 0;
    var ah: i32 = 0;
    check_rc("A font atlas bake", imgui::font_atlas_fetch(c, aw, ah));
    var s = editor::shell_new();
    s.show_audio = 1;
    check_rc("A shell init", editor::shell_init(s, c, ""));
    var noevs: engine::Event[>..] = [];
    var sel = editor::selection_new();
    check_rc("A frame 1", editor::shell_frame(s, sel, c, W, H, DT, noevs));
    // The panel device: created + started on the first visible frame.
    check("A audio device created", s.audio_dev != 0);
    check("A device running",
          audio::device_state(s.audio_dev) == audio::DEVICE_STATE_RUNNING);
    var wr = imgui::WindowRect { x: 0, y: 0, w: 0, h: 0 };
    check("A audio window", imgui::window_info(c, "Audio", wr) == 1);
    check("A draw commands", imgui::draw_cmd_count(c) > 0);

    // The hidden cycle: a fresh context (a submitted window stays in
    // ImGui's hash — the 83/86 pattern), the panel absent while hidden.
    var s2 = editor::shell_new();
    s2.show_audio = 0;
    var c2 = imgui::context_create();
    check("A imgui context 2", c2.ctx != 0);
    check_rc("A font atlas bake 2", imgui::font_atlas_fetch(c2, aw, ah));
    check_rc("A shell init 2", editor::shell_init(s2, c2, ""));
    check_rc("A frame 2 (hidden)",
             editor::shell_frame(s2, sel, c2, W, H, DT, noevs));
    var miss = imgui::WindowRect { x: 0, y: 0, w: 0, h: 0 };
    check("A hidden panel absent",
          imgui::window_info(c2, "Audio", miss) == 0);
    // The hidden shell never created a device; the visible one is
    // uninited here (the shell has no teardown — the panel device
    // rides the process's life in real use).
    audio::device_uninit(s.audio_dev);
}

// --- B: the mixer + persistence end-to-end -----------------------------------

fn part_b() {
    var c = imgui::context_create();
    check("B imgui context", c.ctx != 0);
    var aw: i32 = 0;
    var ah: i32 = 0;
    check_rc("B font atlas bake", imgui::font_atlas_fetch(c, aw, ah));
    var s = editor::shell_new();
    s.show_audio = 1;
    check_rc("B shell init", editor::shell_init(s, c, ""));
    var noevs: engine::Event[>..] = [];
    var sel = editor::selection_new();
    check_rc("B frame (device created)",
             editor::shell_frame(s, sel, c, W, H, DT, noevs));
    let dev = s.audio_dev;
    check("B device", dev != 0);

    // Writes land on the panel device (the plan's "fixture changes
    // update live bus state"): post -> applied counter -> readback.
    let n0 = audio::device_commands_applied(dev);
    check("B writes post",
          audio::device_set_master_gain(dev, 0.25)
              && audio::device_set_bus_solo(dev, 3, true)
              && audio::device_set_bus_mute(dev, 5, true));
    check("B writes applied", wait_applied(dev, n0, 3));
    var st = audio::mixer_state(dev);
    check("B live bus state (the plan's criterion)",
          st.master_gain == 0.25 && st.bus_solo[3] && st.bus_mute[5]
              && !st.bus_solo[5]);

    // The sidecar round-trip: save -> mutate -> load -> restored.
    check("B save ok", editor::aud_save_settings(dev, SIDE_PATH) == 0);
    var text: u8[>..] = [];
    check("B file readable", read_file(SIDE_PATH, text));
    check("B file non-empty", text.len > 0);
    // Mutate away from the saved state...
    let n1 = audio::device_commands_applied(dev);
    check("B mutate posts",
          audio::device_set_master_gain(dev, 1.0)
              && audio::device_set_bus_solo(dev, 3, false));
    check("B mutate applied", wait_applied(dev, n1, 2));
    var st2 = audio::mixer_state(dev);
    check("B mutated",
          st2.master_gain == 1.0 && !st2.bus_solo[3]);
    // ...then load restores it (the load posts 17 writes: 2 master +
    // 15 bus).
    check("B load ok", editor::aud_load_settings(dev, SIDE_PATH) == 0);
    let n2 = audio::device_commands_applied(dev);
    check("B load applied", wait_applied(dev, n2, 17));
    var st3 = audio::mixer_state(dev);
    check("B restored (bit-stable gain)",
          st3.master_gain == 0.25 && st3.bus_solo[3] && st3.bus_mute[5]);

    // The strict shape's refusals: nothing half-applied.
    check("B malformed refused",
          write_file(SIDE_PATH, "not json at all")
              && editor::aud_load_settings(dev, SIDE_PATH) == 1);
    check("B version refused",
          write_file(SIDE_PATH, "{\"version\": 2, \"master_gain\": 1.0, \"master_mute\": false, \"buses\": []}")
              && editor::aud_load_settings(dev, SIDE_PATH) == 2);
    // Six rows (one bus short): the strict shape refuses the file.
    var six: u8[>..] = [];
    format(six, "{\"version\": 1, \"master_gain\": 1.0, \"master_mute\": false, \"buses\": [");
    var r: i32 = 0;
    while r < 6 {
        if r > 0 { format(six, ","); }
        format(six, "{ \"gain\": 1.0, \"mute\": false, \"solo\": false }");
        r += 1;
    }
    format(six, "]}");
    check("B row count refused",
          write_file(SIDE_PATH, six)
              && editor::aud_load_settings(dev, SIDE_PATH) == 1);
    // The restored state survived all three refusals (nothing applied).
    var st4 = audio::mixer_state(dev);
    check("B refusals applied nothing",
          st4.master_gain == 0.25 && st4.bus_solo[3] && st4.bus_mute[5]);
    // A missing file is a no-op success (the first-run case).
    check("B missing file no-op",
          delete_file(SIDE_PATH)
              && editor::aud_load_settings(dev, SIDE_PATH) == 0);
    // Dead handles: a save of zeros is a corruption, so it is refused.
    check("B dead save refused", editor::aud_save_settings(0, SIDE_PATH) == -1);
    check("B dead load refused", editor::aud_load_settings(0, SIDE_PATH) == -1);

    // The path resolution (200's bindings_path precedent: resolve,
    // don't write) + the NO_PROFILE branch (the only aud_save/aud_load
    // branch that cannot touch the config home).
    const TAIL: const u8[:] = "goose88/audio.json";
    let p = editor::audio_settings_path("goose88");
    check("B path resolves", p.len > TAIL.len);
    var tail_ok = true;
    var i: i64 = 0;
    while i < TAIL.len {
        if p[p.len - TAIL.len + i] != TAIL[i] { tail_ok = false; }
        i += 1;
    }
    check("B path tail", tail_ok);
    check("B save no profile",
          editor::aud_save(s) == editor::AUD_ST_NO_PROFILE);
    check("B load no profile",
          editor::aud_load(s) == editor::AUD_ST_NO_PROFILE);
    check("B status no profile", s.aud_status == editor::AUD_ST_NO_PROFILE);

    audio::device_uninit(dev);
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

    // The imgui context + the font atlas (85/86/87's sequence).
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

    // The frame: the Audio panel (the editor's real content) at a
    // fixed spot. draw_audio creates the panel device on this call.
    var s = editor::shell_new();
    if imgui::frame_start(c, W2, H2, 1.0 / 60.0) != 0 { return false; }
    imgui::set_next_window_pos(c, 8, 8);
    imgui::set_next_window_size(c, 300, 400);
    check("C audio window",
          imgui::begin(c, editor::PANEL_AUDIO) != 0);
    editor::draw_audio(s, c);
    imgui::end(c);
    if imgui::frame_render(c) != 0 { return false; }
    let ncmds = imgui::draw_cmd_count(c);
    check("C draw commands", ncmds > 0);

    // The GPU frame (85/86/87's imgui pass — no depth attachment).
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
    // (8,8) 300x400 (the status rows + the mixer rows clear the > 64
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
                if px >= 8 && px < 308 && py >= 8 && py < 408 {
                    px_count += 1;
                }
            }
            px += 1;
        }
        py += 1;
    }
    check("C audio panel drew", px_count > 80);
    audio::device_uninit(s.audio_dev);
    return true;
}

fn main() {
    // A/B are CPU-only (the silent null backend): they run before the
    // device init, so a device-less host still covers the mixer half
    // before the SKIP.
    part_a();
    part_b();
    var d = render::init(false, "");
    if d.handle == 0 {
        render::shutdown(d);
        print("SKIP no Vulkan device");
        return;
    }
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
    // The 83/84/85/86/87 pattern: no render::shutdown on success (the
    // instance-destroy cascade would destroy the still-registered
    // swapchains with the already-destroyed device — a pre-existing
    // engine quirk).
    print("OK audio panel");
}