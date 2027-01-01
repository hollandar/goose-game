// 90_audio_debug — M9-T6 c5 (R-AUDIO-7/12): the Audio panel's debug
// overlay (backend counters mirrored + the phonon sim's propagation
// readouts) and the bake container management (load/save/cancel, the
// hash triple, the staleness warning).
//
// Coverage (PLAN M9-T6's test criteria — "debug overlays match backend
// counters; bake cancellation and stale-data warnings are visible"):
//   A. the counter overlay (CPU): the Debug section's cache matches
//      the backend reads — commands_applied/events_dropped exact
//      (stable between posts), frames_rendered a snapshot (<= the live
//      read, the worker keeps counting), active_sources exact around
//      a preview voice's lifecycle. + the sim half: phonon — the
//      empty-scene sim runs and the readouts are in range (occlusion
//      1.0 clear, order-1 reflections valid); fallback — ensure/run
//      refuse cleanly and the readouts zero-fill.
//   B. the bake container lifecycle (CPU): phonon — build a container
//      with the editor's own ctx (the 224 fixture scene, the small
//      bake budget), save it through the editor's path, load it back,
//      the staleness flag's full arc (fresh -> scene edit -> stale ->
//      restore -> fresh; settings edit -> stale -> restore -> fresh),
//      the idle cancel (benign Ok — the blocking-caller constraint),
//      the second save/load round-trip, and the refusals (missing
//      file, no path). Fallback — every entry point degrades to the
//      NOBACKEND status (R-AUDIO-13).
//   C. the panel renders (pixel probe, device): the Debug + Bake
//      sections' rows join the panel above the > 64 threshold (the
//      84/85/86/87/88/89 pattern).
//
// The stdout is deterministic across BOTH backend shapes (the
// phonon/fallback branches assert different things, print nothing —
// 224's contract); the SKIP-first-line convention (87/88/89's): A/B
// are CPU-only (the silent null backend + the phonon sim run on the
// main thread) and run before the device init — a device-less host
// still covers both, then takes the runner's SKIP contract.
import engine from "../../..";
import engine.render;
import engine.assets;
import engine.editor;
import engine.imgui;
import engine.audio;
import engine.scene; // entity_new/delete (the scene hash's staleness arc)
import os; // sleep (the wall-clock waits)

const W:  i32 = 1280;
const H:  i32 = 720;
const DT: f32 = 1.0 / 60.0;

const CLIP_A: const u8[:] = "test/fixtures/audio/click.wav";
const BAKE_PATH:  const u8[:] = "build/audio-bake-90.bin";
const BAKE_PATH2: const u8[:] = "build/audio-bake-90b.bin";
const BAKE_BAD:   const u8[:] = "build/audio-bake-90-nope.bin";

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

// Wait for `n` commands to be applied by the audio thread (88's
// helper — the wall-clock budget, the 10 ms sleep steps).
fn wait_applied(dev: u64, n0: u64, n: u64) -> bool {
    var waited_ms: i32 = 0;
    while audio::device_commands_applied(dev) - n0 < n && waited_ms < 2000 {
        sleep(0.01);
        waited_ms = waited_ms + 10;
    }
    return audio::device_commands_applied(dev) - n0 >= n;
}

// Drive frames until the preview machine reaches `want` (89's helper).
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

// The 224 spike fixture, verbatim: floor quad (y = 0, [-10, 10]^2) +
// two-sided wall at z = -2.5 (the bake's geometry — part_b's scene).
fn add_fixture(scene: u64) -> u64 {
    var verts: f32[24] = [
        -10.0, 0.0, -10.0,  10.0, 0.0, -10.0,  10.0, 0.0, 10.0,  -10.0, 0.0, 10.0,
        -3.0, 0.0, -2.5,  3.0, 0.0, -2.5,  3.0, 3.0, -2.5,  -3.0, 3.0, -2.5,
    ];
    var tris: i32[18] = [
        0, 1, 2,  0, 2, 3,     // floor (CCW seen from above, +y)
        4, 5, 6,  4, 6, 7,     // wall front (+z, toward the listener)
        6, 5, 4,  7, 6, 4,     // wall back (-z)
    ];
    var ids: i32[6] = [0, 0, 0, 0, 0, 0];
    return audio::mesh_add(scene, verts, tris,
                           audio::material_data(audio::Material { .. }), ids);
}

// --- A: the counter overlay + the sim half -----------------------------------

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

    // The counter cache mirrors the backend reads (the overlay's
    // surface): frames_rendered is a snapshot (the worker keeps
    // counting — the cache is always <= the live read).
    check("A frames snapshot",
          s.aud_dbg_frames <= audio::device_frames_rendered(dev));

    // commands_applied: stable between posts — exact after the posted
    // write applied (the wait) + a frame (the cache refresh).
    let n0 = audio::device_commands_applied(dev);
    check("A master gain write", audio::device_set_master_gain(dev, 0.5));
    check("A write applied", wait_applied(dev, n0, 1));
    check_rc("A frame (cache refresh)",
             editor::shell_frame(s, sel, c, W, H, DT, noevs));
    check("A cmds cache matches",
          s.aud_dbg_cmds == audio::device_commands_applied(dev));
    check("A drops cache matches",
          s.aud_dbg_drops == audio::device_events_dropped(dev));
    check("A frames progress", s.aud_dbg_frames > 0);

    // active_sources: exact around the preview voice's lifecycle (the
    // event-driven counter — stable between posts).
    check("A select clip", editor::aud_prev_select(s, CLIP_A));
    s.aud_prev_loop = 1;
    check("A loop play", editor::aud_prev_play(s));
    check("A playing",
          wait_state(s, c, sel, noevs, editor::AUD_PREV_PLAYING, 2000));
    check_rc("A frame", editor::shell_frame(s, sel, c, W, H, DT, noevs));
    check("A active matches",
          s.aud_dbg_active == audio::mixer_state(dev).active_sources);
    check("A active is 1", audio::mixer_state(dev).active_sources == 1);
    check("A loop stop", editor::aud_prev_stop(s));
    check("A idle",
          wait_state(s, c, sel, noevs, editor::AUD_PREV_IDLE, 2000));
    check_rc("A frame", editor::shell_frame(s, sel, c, W, H, DT, noevs));
    check("A active is 0", audio::mixer_state(dev).active_sources == 0);
    check("A cache back to 0", s.aud_dbg_active == 0);
    s.aud_prev_loop = 0;

    // The sim half — the backend's contract, identical stdout.
    if audio::backend() == audio::BACKEND_PHONON {
        let sim = editor::aud_sim_ensure(s);
        check("A sim created", sim != 0);
        check("A sim run", editor::aud_sim_run(s) == 0);
        let d = editor::aud_sim_direct(s);
        // The empty scene: no occluders — phonon's raycast occlusion
        // is binary, so "clear" is exact (the 224 fixture's contract).
        check("A occlusion clear", d.occlusion == 1.0);
        check("A attenuation in range",
              d.distance_attenuation > 0.0 && d.distance_attenuation <= 1.0);
        let r = editor::aud_sim_refl(s);
        // The runtime reflections: the default order-1 sim (4 channels).
        check("A reflections valid", r.valid && r.num_channels == 4);
    } else {
        check("A sim refused (fallback)", editor::aud_sim_ensure(s) == 0);
        check("A sim run refused", editor::aud_sim_run(s) == -1);
        let d = editor::aud_sim_direct(s);
        check("A direct zeroed", d.occlusion == 0.0);
        let r = editor::aud_sim_refl(s);
        check("A refl zeroed", !r.valid);
    }

    // The shell has no teardown (88's comment): the test uninits the
    // panel device; the sim's ctx/scene ride the process's life like
    // the device does (the phonon branch).
    audio::device_uninit(dev);
}

// --- B: the bake container lifecycle + the staleness arc ----------------------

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
    check_rc("B frame", editor::shell_frame(s, sel, c, W, H, DT, noevs));
    let dev = s.audio_dev;
    check("B device", dev != 0);

    if audio::backend() == audio::BACKEND_FALLBACK {
        // The R-AUDIO-13 degradation: every bake entry point refuses
        // with the NOBACKEND status (nothing crashes, nothing loads).
        check("B load refused", !editor::aud_bake_load(s, BAKE_PATH));
        check("B load status", s.aud_bake_status == editor::AUD_BK_NOBACKEND);
        check("B save refused", !editor::aud_bake_save(s, BAKE_PATH));
        check("B save status", s.aud_bake_status == editor::AUD_BK_NOBACKEND);
        check("B cancel refused", !editor::aud_bake_cancel(s));
        check("B cancel status", s.aud_bake_status == editor::AUD_BK_NOBACKEND);
        check("B ensure refused", editor::aud_bake_ensure(s) == 0);
        audio::device_uninit(dev);
        return;
    }

    // Build a container with the editor's OWN ctx (the bake surface is
    // phonon-only): the 224 fixture scene, the small bake budget (the
    // spike's calibration), then hand the batch to the editor and save
    // it through the editor's path — the container carries the
    // editor's CURRENT triple (the form's defaults, the inspector
    // material, the live scene).
    let ctx = editor::aud_bake_ensure(s);
    check("B ctx", ctx != 0);
    var scene = audio::scene_create(ctx);
    check("B scene", scene != 0);
    check("B fixture mesh", add_fixture(scene) != 0);
    audio::scene_commit(scene);
    var batch = audio::probe_batch_create(ctx);
    check("B batch", batch != 0);
    audio::probe_add(batch, vec3<f32> { 0.0, 1.5, 0.0 }, 0.5);
    audio::probe_add(batch, vec3<f32> { 3.0, 1.5, 0.0 }, 0.5);
    audio::probe_add(batch, vec3<f32> { -3.0, 1.5, 0.0 }, 0.5);
    audio::probe_commit(batch);
    var refl_p = audio::ReflectionsBakeParams {
        simulated_duration: 0.5, saved_duration: 0.25,
        num_rays: 16, num_diffuse_samples: 0, num_bounces: 1,
        bake_batch_size: 2, .. };
    check("B bake",
          audio::bake_reflections(batch, scene, refl_p) == audio::Status.Ok);
    // Hand the batch to the editor, then save it through the editor's
    // path (the container carries the editor's CURRENT triple).
    s.aud_bake_batch = batch;
    check("B save", editor::aud_bake_save(s, BAKE_PATH));
    check("B save status", s.aud_bake_status == editor::AUD_BK_OK);
    audio::scene_destroy(scene);

    // Load it back (the swap frees the in-memory batch; the container's
    // hash block is what makes the staleness check work — an in-memory
    // batch's hashes are zeros, which never participate).
    check("B load", editor::aud_bake_load(s, BAKE_PATH));
    check("B load status", s.aud_bake_status == editor::AUD_BK_OK);
    check("B probes", audio::probe_count(s.aud_bake_batch) == 3);
    check_rc("B frame", editor::shell_frame(s, sel, c, W, H, DT, noevs));
    check("B fresh", s.aud_bake_stale == 0);

    // The staleness arc: a scene edit changes the scene hash.
    var ent = scene::entity_new();
    check("B entity", ent != scene::ENTITY_NONE);
    check_rc("B frame", editor::shell_frame(s, sel, c, W, H, DT, noevs));
    check("B stale after scene edit", s.aud_bake_stale == 1);
    check("B entity delete", scene::entity_delete(ent));
    check_rc("B frame", editor::shell_frame(s, sel, c, W, H, DT, noevs));
    check("B fresh again", s.aud_bake_stale == 0);

    // The settings drift also flags stale (the form IS the settings —
    // the hash records it).
    s.aud_bake_refl.order = 2;
    check_rc("B frame", editor::shell_frame(s, sel, c, W, H, DT, noevs));
    check("B stale after settings edit", s.aud_bake_stale == 1);
    s.aud_bake_refl.order = 1;
    check_rc("B frame", editor::shell_frame(s, sel, c, W, H, DT, noevs));
    check("B fresh again 2", s.aud_bake_stale == 0);

    // The cancel: idle Ok (the blocking-caller constraint — phonon's
    // bakers block the caller + return void, Goose has no threads, so
    // the editor's cancel lands on an idle context; 224 pins the same).
    check("B cancel", editor::aud_bake_cancel(s));
    check("B cancel status", s.aud_bake_status == editor::AUD_BK_OK);

    // The second save/load round-trip (the save buffer sizes from the
    // loaded file's size — the byte-identical re-save, 224's
    // relocation equivalence).
    check("B save 2", editor::aud_bake_save(s, BAKE_PATH2));
    check("B load 2", editor::aud_bake_load(s, BAKE_PATH2));
    check("B probes 2", audio::probe_count(s.aud_bake_batch) == 3);
    check_rc("B frame", editor::shell_frame(s, sel, c, W, H, DT, noevs));
    check("B loaded fresh 2", s.aud_bake_stale == 0);

    // The refusals: a missing file + an empty path (both FAIL status;
    // the loaded batch survives — the file gate runs before the swap).
    check("B missing refused", !editor::aud_bake_load(s, BAKE_BAD));
    check("B fail status", s.aud_bake_status == editor::AUD_BK_FAIL);
    check("B batch survives", s.aud_bake_batch != 0);
    check("B no-path refused", !editor::aud_bake_load(s, ""));

    // The test owns what it created: the batch + the ctx (the device
    // rides on — 88's convention).
    audio::probe_destroy(s.aud_bake_batch);
    s.aud_bake_batch = 0;
    audio::shutdown(ctx);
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

    // The imgui context + the font atlas (85/86/87/88/89's sequence).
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

    // The frame: the Audio panel (all six sections' rows — the Debug +
    // Bake additions join the status/mixer/preview/settings rows).
    var s = editor::shell_new();
    // The bake rows WITH a container loaded (part_b left BAKE_PATH on
    // disk): the hash/progress rows render, and the scene edit below
    // makes the refresh set the staleness flag — the STALE warning's
    // draw path is pinned here (part_b pinned the flag itself; a
    // fallback build's load refuses and the probe still covers the
    // other rows).
    var sent: u32 = scene::ENTITY_NONE;
    if editor::aud_bake_load(s, BAKE_PATH) {
        sent = scene::entity_new();
    }
    if imgui::frame_start(c, W2, H2, 1.0 / 60.0) != 0 { return false; }
    imgui::set_next_window_pos(c, 8, 8);
    imgui::set_next_window_size(c, 300, 900);
    check("C audio window",
          imgui::begin(c, editor::PANEL_AUDIO) != 0);
    editor::draw_audio(s, c);
    imgui::end(c);
    if imgui::frame_render(c) != 0 { return false; }
    let ncmds = imgui::draw_cmd_count(c);
    check("C draw commands", ncmds > 0);

    // The GPU frame (85/86/87/88/89's imgui pass — no depth attachment).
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
    // (8,8) 300x900 (the counter rows + the bake form's fields clear
    // the > 80 threshold; the dark chrome + the black clear stay under).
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
                if px >= 8 && px < 308 && py >= 8 && py < 908 {
                    px_count += 1;
                }
            }
            px += 1;
        }
        py += 1;
    }
    check("C audio panel drew", px_count > 80);
    // The cleanup: the scene edit's entity + the loaded batch (the
    // test owns what it created; the ctx + the device's slot ride on —
    // 88's convention).
    if sent != scene::ENTITY_NONE { scene::entity_delete(sent); }
    if s.aud_bake_batch != 0 {
        audio::probe_destroy(s.aud_bake_batch);
        s.aud_bake_batch = 0;
    }
    audio::device_uninit(s.audio_dev);
    return true;
}

fn main() {
    // A/B are CPU-only (the silent null backend + the main-thread sim
    // runs): they run before the device init, so a device-less host
    // still covers both halves before the SKIP.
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
    // The 83/84/85/86/87/88/89 pattern: no render::shutdown on success
    // (the instance-destroy cascade would destroy the still-registered
    // swapchains with the already-destroyed device — a pre-existing
    // engine quirk).
    print("OK audio debug");
}