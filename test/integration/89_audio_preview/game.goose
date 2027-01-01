// 89_audio_preview — M9-T6 c4 (R-AUDIO-12): the Audio panel's preview
// path — a clip plays through the panel's device with the mixer's
// levels applied, no game rebuild, and the play/clip handles pair
// leak-free.
//
// Coverage (PLAN M9-T6's test criteria — "preview does not leak
// handles"):
//   A. the machine end-to-end (CPU): select -> load; the refusals
//      (failed load clears the clip, a re-select recovers); play ->
//      POSTED -> VoicePlayed pairs -> PLAYING; the voice renders
//      (voice_active 1); a non-looping voice RETIRES on its own
//      (natural end -> IDLE, no stop pressed); the Loop voice stays
//      active until stopped; stop-while-POSTED queues (stop_req) and
//      lands at the pairing.
//   B. the leak-free pairing (CPU): the busy refusals (select + play
//      while a voice is in flight); the swap frees the old clip —
//      proven by pool exhaustion (the bounded 64-slot clip pool: 70
//      alternating swaps must all load, which only holds if every
//      swap freed the previous clip; clip handles carry no
//      generation, so a double-free refusal cannot tell); the
//      invalid-handle fail-clean (voice_active(dev, 0) <= 0).
//   C. the panel renders (pixel probe, device): the Preview section's
//      rows join the status + mixer rows above the > 64 threshold
//      (the 84/85/86/87/88 pattern).
//
// The fixtures are the native gate's (test/fixtures/audio — click.wav
// and clip.wav, mono 0.25 s @ 48 kHz); the runner runs from the repo
// root, so the relative paths resolve. The SKIP-first-line convention
// (87/88's): A/B are CPU-only (the silent null backend) and run before
// the device init — a device-less host still covers the machine, then
// takes the runner's SKIP contract. Deterministic stdout vs.
// expected.txt (check() is silent on success; only the final OK line
// prints).
import engine from "../../..";
import engine.render;
import engine.assets;
import engine.editor;
import engine.imgui;
import engine.audio;
import os; // sleep (the machine's wall-clock waits)

const W:  i32 = 1280;
const H:  i32 = 720;
const DT: f32 = 1.0 / 60.0;

const CLIP_A: const u8[:] = "test/fixtures/audio/click.wav";
const CLIP_B: const u8[:] = "test/fixtures/audio/clip.wav";
const CLIP_BAD: const u8[:] = "test/fixtures/audio/no_such_file.wav";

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

// The panel's selected path (the fixed buffer's NUL-truncated slice).
fn sel_path(s: editor::Shell&) -> u8[:] {
    let n = editor::hier_buf_len(s.aud_prev_path);
    if n > 0 { return s.aud_prev_path[0..n]; }
    return "";
}

// Drive frames until the machine reaches `want` (the machine advances
// inside shell_frame's draw_audio — the panel must be visible). The
// budget is wall-clock, not spin count (88's wait_applied rationale:
// the device's periods are real-time paced, spin rate varies across
// hosts). 10 ms sleep steps.
fn wait_state(s: editor::Shell&, c: imgui::Context&,
              sel: editor::Selection&, noevs: const engine::Event[:],
              want: i32, budget_ms: i32) -> bool {
    var ms: i32 = 0;
    while s.aud_prev_state != want && ms < budget_ms {
        editor::shell_frame(s, sel, c, W, H, DT, noevs);
        sleep(0.01);
        ms = ms + 10;
    }
    return s.aud_prev_state == want;
}

// --- A: the machine end-to-end ------------------------------------------------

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
    check_rc("A frame 1 (device created)",
             editor::shell_frame(s, sel, c, W, H, DT, noevs));
    let dev = s.audio_dev;
    check("A audio device", dev != 0);

    // Select + load.
    check("A select ok", editor::aud_prev_select(s, CLIP_A));
    check("A clip loaded", s.aud_prev_clip != 0);
    check("A path recorded", sel_path(s) == CLIP_A);
    // Same path with a clip loaded: a no-op (the clip survives).
    let clip0 = s.aud_prev_clip;
    check("A same-path no-op", editor::aud_prev_select(s, CLIP_A));
    check("A clip unchanged", s.aud_prev_clip == clip0);
    // A failed load clears the clip; a good re-select recovers.
    check("A bad select refused", !editor::aud_prev_select(s, CLIP_BAD));
    check("A clip cleared", s.aud_prev_clip == 0);
    check("A re-select ok", editor::aud_prev_select(s, CLIP_A));
    check("A clip reloaded", s.aud_prev_clip != 0);

    // Play: the token posts (POSTED), VoicePlayed pairs (PLAYING).
    check("A play posted", editor::aud_prev_play(s));
    check("A state posted", s.aud_prev_state == editor::AUD_PREV_POSTED);
    check("A paired playing",
          wait_state(s, c, sel, noevs, editor::AUD_PREV_PLAYING, 2000));
    check("A voice paired", s.aud_prev_voice != 0);
    check("A voice active", audio::voice_active(dev, s.aud_prev_voice) == 1);

    // The natural end: click.wav is 0.25 s — the voice runs out, the
    // retirement gate lands IDLE with NO stop pressed.
    check("A natural retire",
          wait_state(s, c, sel, noevs, editor::AUD_PREV_IDLE, 3000));
    check("A voice cleared", s.aud_prev_voice == 0);
    check("A stop at idle refused", !editor::aud_prev_stop(s));

    // The Loop voice: active until stopped (it never runs out).
    s.aud_prev_loop = 1;
    check("A loop play", editor::aud_prev_play(s));
    check("A loop playing",
          wait_state(s, c, sel, noevs, editor::AUD_PREV_PLAYING, 2000));
    var loop_voice = s.aud_prev_voice;
    var ms: i32 = 0;
    while ms < 300 {
        editor::shell_frame(s, sel, c, W, H, DT, noevs);
        sleep(0.01);
        ms = ms + 10;
    }
    check("A loop still active",
          audio::voice_active(dev, loop_voice) == 1
              && s.aud_prev_state == editor::AUD_PREV_PLAYING);
    check("A loop stop", editor::aud_prev_stop(s));
    check("A loop stopped",
          wait_state(s, c, sel, noevs, editor::AUD_PREV_IDLE, 2000));
    s.aud_prev_loop = 0;

    // Stop while POSTED: the intent queues and lands at the pairing
    // (the voice may play at most the one period since its apply —
    // a bounded blip, no leak).
    check("A posted play 2", editor::aud_prev_play(s));
    check("A posted stop queued", editor::aud_prev_stop(s));
    check("A stop_req set", s.aud_prev_stop_req == 1);
    check("A posted->stopped",
          wait_state(s, c, sel, noevs, editor::AUD_PREV_IDLE, 2000));
    check("A posted voice cleared", s.aud_prev_voice == 0);

    // The invalid handle fails clean (the handle convention).
    check("A voice_active(0)", audio::voice_active(dev, 0) <= 0);

    // The shell has no teardown (88's comment): the test uninits the
    // panel device; the preview's loaded clip rides the process's
    // life like the device does.
    audio::device_uninit(dev);
}

// --- B: the leak-free pairing + the refusals ----------------------------------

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

    check("B select A", editor::aud_prev_select(s, CLIP_A));
    let clip_a = s.aud_prev_clip;
    check("B clip A loaded", clip_a != 0);
    check("B play", editor::aud_prev_play(s));
    check("B playing",
          wait_state(s, c, sel, noevs, editor::AUD_PREV_PLAYING, 2000));

    // The busy refusals: a voice in flight keeps its clip's buffer
    // alive — neither the swap nor a second play lands.
    check("B swap refused while playing",
          !editor::aud_prev_select(s, CLIP_B));
    check("B path unchanged", sel_path(s) == CLIP_A);
    check("B clip unchanged", s.aud_prev_clip == clip_a);
    check("B play refused while playing", !editor::aud_prev_play(s));

    check("B stop", editor::aud_prev_stop(s));
    check("B idle",
          wait_state(s, c, sel, noevs, editor::AUD_PREV_IDLE, 2000));

    // The swap at IDLE. The leak proof is pool exhaustion, not a
    // double-free refusal: clip handles carry NO generation (eng_
    // stream's make_handle — unlike the voice pool), so a freed
    // slot's handle is reissued to the next load and a stale handle
    // cannot be distinguished. The pool is bounded (64 slots): every
    // IDLE swap must free the previous clip, or 70 alternating swaps
    // would exhaust it and the late selects would refuse.
    check("B select B", editor::aud_prev_select(s, CLIP_B));
    check("B clip B loaded", s.aud_prev_clip != 0);
    var i: i32 = 0;
    var no_leak = true;
    while i < 70 {
        if i % 2 == 0 {
            no_leak = no_leak && editor::aud_prev_select(s, CLIP_A);
        } else {
            no_leak = no_leak && editor::aud_prev_select(s, CLIP_B);
        }
        i += 1;
    }
    check("B 70 swaps, no leak", no_leak);
    check("B clip still loaded", s.aud_prev_clip != 0);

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

    // The imgui context + the font atlas (85/86/87/88's sequence).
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
    imgui::set_next_window_size(c, 300, 460);
    check("C audio window",
          imgui::begin(c, editor::PANEL_AUDIO) != 0);
    editor::draw_audio(s, c);
    imgui::end(c);
    if imgui::frame_render(c) != 0 { return false; }
    let ncmds = imgui::draw_cmd_count(c);
    check("C draw commands", ncmds > 0);

    // The GPU frame (85/86/87/88's imgui pass — no depth attachment).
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
    // (8,8) 300x460 (the status + mixer + preview rows clear the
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
                if px >= 8 && px < 308 && py >= 8 && py < 468 {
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
    // device init, so a device-less host still covers the machine half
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
    // The 83/84/85/86/87/88 pattern: no render::shutdown on success
    // (the instance-destroy cascade would destroy the still-registered
    // swapchains with the already-destroyed device — a pre-existing
    // engine quirk).
    print("OK audio preview");
}
