// examples/06_audio — M9-T7 (R-AUDIO-1..15): the audio playground.
//
// The spatial-audio demo: a moving listener (the FP camera IS the
// listener — listener_bind_camera's patch semantics), positional
// one-shots (play_clip bound to a spatial source), a looping ambience
// bed, gamepad volume controls (the raw polled state — R-INP-6's
// granularity; the SRC_GAMEPAD action bindings are a follow-up), and
// the debug trace (F3). The room, the occlusion/reverb/bake surfaces
// and the rendered scene land with the rest of M9-T7's commits; this
// file is the audible core.
//
// The audible path (ADR-15 §5's ownership): device_init degrades to
// the silent null backend with no hardware (R-AUDIO-13 — the demo runs
// identically everywhere), device_spatial_attach picks the phonon
// HRTF hook when the backend is real and the engine-pan hook
// otherwise (R-AUDIO-4's degradation), and every PLAY carrying a
// spatial_id binds its voice to the source on the audio thread. The
// game reads the mixer state back once per frame (the batched read —
// a field straddling an apply reads as a snapshot).
//
// Run:
//     goose run examples/06_audio/game.goose     (windowed walk)
//     (headless CI runs cap at FRAME_CAP and print AUDIO_SUMMARY)
//
// Controls:
//     WASD + mouse (click to capture, ESC releases)   move the listener
//     E            positional one-shot (the click, left side)
//     L            toggle the looping ambience bed
//     B            toggle binaural / stereo output (R-AUDIO-4's seam)
//     PageUp/Down  master volume (keyboard mirror of the gamepad)
//     gamepad RT/LT  master volume (analog, deadzoned)
//     F3           debug trace toggle

import engine from "../..";
import engine.audio;
import engine.camera;
import engine.input;
import engine.scene;
import os;   // sleep (the spatial-attach guard's wall-clock wait)

// --- constants -------------------------------------------------------------------

// The headless cap (04_physics's convention): CI runs terminate here
// (1-based); the summary fires one frame early so the cap frame's
// request_close lands after the log line.
const FRAME_CAP:     u64 = 601;
const SUMMARY_FRAME: i64 = 600;

// The spawn + the source placements (meters — the spatial core's
// space; the listener starts facing -z, the sources' direction).
const SPAWN: vec3<f64> = vec3<f64> { 0.0, 1.6, 4.0 };
const SHOT_POS:  vec3<f32> = vec3<f32> { -3.0, 1.2, 0.0 };
const AMB_POS:   vec3<f32> = vec3<f32> { 0.0, 1.5, -4.0 };

// The fixture clips (committed, deterministic — tools/gen_audio_fixtures.py):
// click.wav is the 0.25 s mono one-shot, clip.wav the 2.0 s stereo bed.
const CLIP_SHOT: const u8[:] = "test/fixtures/audio/click.wav";
const CLIP_AMB:  const u8[:] = "test/fixtures/audio/clip.wav";

// The volume ramp (full sweep in ~2 s) + the trigger deadzone.
const VOL_RATE: f32 = 0.5;
const GP_DEADZONE: f32 = 0.25;

// GLFW codes (01_scene/04_physics's direct-wiring pattern — the M5
// action layer owns the real mapping).
const KEY_W:      i32 = 87;
const KEY_A:      i32 = 65;
const KEY_S:      i32 = 83;
const KEY_D:      i32 = 68;
const KEY_B:      i32 = 66;
const KEY_E:      i32 = 69;
const KEY_L:      i32 = 76;
const KEY_ESCAPE: i32 = 256;
const KEY_PAGEUP:   i32 = 266;
const KEY_PAGEDOWN: i32 = 267;
const KEY_F3:     i32 = 292;
const KEY_MAX:    i32 = 512;
const GLFW_PRESS: i32 = 1;
const MOUSE_LEFT: i32 = 0;

fn main() {
    var v: u8[>..] = [];
    engine::version(v);
    print("engine ", v, " · M9 demo: the audio playground");

    // --- config: defaults -> example file -> CLI (M0-T10's layering) -----------
    var cfg = engine::default_config();
    engine::load_config_file(cfg, "examples/06_audio/config.json");
    var cli: (const u8[:])[>..] = [];
    for a in args() { cli.push(a); }
    engine::config_apply_args(cfg, cli[..]);

    guard engine::init(cfg) else { print("engine init failed"); return; }
    var w = engine::window();

    // --- the device: init (auto-degrades to the silent null backend,
    // R-AUDIO-13) -> start -> spatial attach (the phonon HRTF hook when
    // the backend is real, the engine pan otherwise — R-AUDIO-4). -----
    let dev = audio::device_init(0, 0);
    if dev == 0 {
        print("FATAL: audio::device_init failed");
        engine::shutdown();
        exit(1);
    }
    audio::device_start(dev);
    audio::device_spatial_attach(dev);
    // The attach posts; the worker applies it on the next callback (the
    // atomic flag — poll, never assume).
    var attached = false;
    var guard_ms: i32 = 0;
    while !audio::device_spatial_attached(dev) && guard_ms < 2000 {
        sleep(0.01);
        guard_ms = guard_ms + 10;
    }
    attached = audio::device_spatial_attached(dev);
    print("audio: backend=",
          if audio::device_backend(dev) == audio::DEVICE_BACKEND_REAL
          { "real" } else { "null" },
          " · spatial attach=", if attached { "yes" } else { "no" });

    // --- the clips (engine-owned buffers — they live until teardown;
    // the demo never frees a clip under a live voice). ------------------
    let clip_shot = audio::clip_load(CLIP_SHOT, 0, 0);
    let clip_amb = audio::clip_load(CLIP_AMB, 0, 0);
    if clip_shot == 0 || clip_amb == 0 {
        print("FATAL: clip_load failed (run from the repo root — the",
              " fixtures live under test/fixtures/audio/)");
        audio::device_uninit(dev);
        engine::shutdown();
        exit(1);
    }

    // --- the listener: one, active; its transform rides the camera. --
    let lis = audio::listener_create();
    if lis == 0 {
        print("FATAL: listener_create failed (pool full?)");
        audio::clip_free(clip_shot);
        audio::clip_free(clip_amb);
        audio::device_uninit(dev);
        engine::shutdown();
        exit(1);
    }
    audio::listener_set_active(lis);

    // --- the sources: entity-bound (the registry owns the entity-keyed
    // validation — R-AUDIO-2's contract); the shot attenuates over 24 m,
    // the bed over 40 m (beyond: silence — the distance range is the
    // demo's attenuation demo; the cone stays omni). ---------------------
    let ent_shot = scene::entity_new();
    let ent_amb = scene::entity_new();
    if ent_shot == scene::ENTITY_NONE || ent_amb == scene::ENTITY_NONE {
        print("FATAL: scene::entity_new failed");
        audio::listener_destroy(lis);
        audio::clip_free(clip_shot);
        audio::clip_free(clip_amb);
        audio::device_uninit(dev);
        engine::shutdown();
        exit(1);
    }
    let src_shot = audio::source_bind(ent_shot, clip_shot);
    let src_amb = audio::source_bind(ent_amb, clip_amb);
    if src_shot == 0 || src_amb == 0 {
        print("FATAL: source_bind failed (32-source pool full?)");
        audio::listener_destroy(lis);
        audio::clip_free(clip_shot);
        audio::clip_free(clip_amb);
        engine::shutdown();
        exit(1);
    }
    var st_shot = audio::AudioSourceState {
        pos: SHOT_POS, max_distance: 24.0, .. };
    var st_amb = audio::AudioSourceState {
        pos: AMB_POS, max_distance: 40.0, .. };
    audio::source_set(src_shot, st_shot);
    audio::source_set(src_amb, st_amb);

    // --- the ambience starts on its own (the looping bed; the L key
    // toggles it). --------------------------------------------------------
    var amb_token: u64 = 0;
    var amb_voice: u64 = 0;
    var shot_token: u64 = 0;
    var shot_voice: u64 = 0;
    var shots_fired: i64 = 0;
    amb_token = audio::play_clip(dev, clip_amb, 0.8, 1.0, true, src_amb);

    // --- the camera: the FP controller over the window's event stream
    // (the listener rides it — listener_bind_camera's patch semantics
    // keep the listener's velocity). --------------------------------------
    var cam = camera::camera_new();
    cam.pos = SPAWN;
    var fp = camera::fp_new(w.handle, false);
    fp.cfg.move_speed = 4.0;   // fly mode (the default) — no-clip walk

    // Input state (04_physics's): held keys, the cursor's last position
    // (deltas only while captured).
    var held: bool[>..] = [];
    held.resize(KEY_MAX as i64, false);
    var inp = camera::FrameInput { .. };
    var cur_x: f64 = 0.0;
    var cur_y: f64 = 0.0;
    var cur_valid = false;
    var dbg_flag = false;
    var dbg = false;              // the F3 trace (off by default)
    var gain: f32 = 0.8;          // the master-gain intent (the ring applies)
    // The starting level lands on the ring (post-only; applied on the
    // next callback — the summary's readback sees it).
    audio::device_set_master_gain(dev, gain);
    var out_binaural = true;

    // Windowless runs (headless CI or a degraded host) cap; a windowed
    // run stays uncapped (the X button closes it — the playground runs
    // until the player leaves).
    var capped = engine::headless() || w.handle == 0;

    // --- run: events -> input -> camera -> listener -> audio ----------
    var f: i64 = 0;
    engine::run() { dt => {
        f = f + 1;
        if capped && engine::frame_count() >= FRAME_CAP {
            engine::request_close();
        }

        // Input: this frame's event snapshot (R-INP-7's one-snapshot
        // shape; the demo's direct wiring).
        inp = camera::FrameInput { .. };
        for ev in w.events {
            match ev {
                Key kk => {
                    if kk.key >= 0 && kk.key < KEY_MAX {
                        held[kk.key as i64] = kk.action != 0;
                    }
                    if kk.action == GLFW_PRESS {
                        if kk.key == KEY_F3 { dbg_flag = true; }
                        if kk.key == KEY_ESCAPE {
                            inp.capture_pressed = true;
                        }
                        // The transport toggles (press edges; windowed
                        // runs only — the headless CI smoke run is the
                        // device/lifecycle path, and the scripted drives
                        // live in the trace test).
                        if !engine::headless() {
                            if kk.key == KEY_E {
                                // The one-shot: a fresh voice bound to
                                // the source (overlaps allowed — the
                                // mixer's polyphony; the last token
                                // pairs).
                                let tok = audio::play_clip(dev, clip_shot,
                                                           1.0, 1.0,
                                                           false,
                                                           src_shot);
                                if tok != 0 {
                                    shot_token = tok;
                                    shots_fired = shots_fired + 1;
                                } else {
                                    print("WARN: play_clip post failed (ring full?)");
                                }
                            }
                            if kk.key == KEY_L {
                                if amb_voice != 0
                                        && audio::voice_active(dev,
                                                               amb_voice) > 0 {
                                    audio::stop_voice(dev, amb_voice);
                                    amb_voice = 0;
                                    amb_token = 0;
                                    if dbg {
                                        print("trace: ambience off (frame=", f, ")");
                                    }
                                } else if amb_token == 0 {
                                    amb_token = audio::play_clip(dev,
                                                                 clip_amb,
                                                                 0.8, 1.0,
                                                                 true,
                                                                 src_amb);
                                    if dbg {
                                        print("trace: ambience on (frame=", f, ")");
                                    }
                                }
                            }
                            if kk.key == KEY_B {
                                out_binaural = !out_binaural;
                                audio::set_output_mode(
                                    if out_binaural
                                    { audio::OutputMode.Binaural }
                                    else { audio::OutputMode.Stereo });
                                print("trace: output ",
                                      if out_binaural { "binaural" }
                                      else { "stereo" },
                                      " (frame=", f, ")");
                            }
                        }
                    }
                },
                MouseButton b => {
                    if b.button == MOUSE_LEFT && b.action == GLFW_PRESS
                            && !fp.captured {
                        inp.capture_pressed = true;
                    }
                },
                Cursor c => {
                    if fp.captured {
                        if cur_valid {
                            inp.mouse_dx = inp.mouse_dx + (c.x as f64 - cur_x);
                            inp.mouse_dy = inp.mouse_dy + (c.y as f64 - cur_y);
                        }
                        cur_x = c.x as f64;
                        cur_y = c.y as f64;
                        cur_valid = true;
                    }
                },
                _ => {}, // Closed/Resized/Char/Scroll/Gamepad*/Unknown:
                         // the gamepad rides the polled state below.
            }
        }
        if dbg_flag {
            dbg_flag = false;
            dbg = !dbg;
            print("trace: debug ", if dbg { "on" } else { "off" },
                  " (frame=", f, ")");
        }

        // The camera: fly mode, direct movement (no physics binding —
        // the audio demo walks the air).
        inp.forward = (if held[KEY_W as i64] { 1.0 } else { 0.0 })
                    - (if held[KEY_S as i64] { 1.0 } else { 0.0 });
        inp.right = (if held[KEY_D as i64] { 1.0 } else { 0.0 })
                  - (if held[KEY_A as i64] { 1.0 } else { 0.0 });
        camera::update(cam, fp, inp, dt);
        // The listener rides the camera (pos/forward/up patched; the
        // velocity is preserved — a moving listener keeps its Doppler).
        audio::listener_bind_camera(lis, cam);

        // --- the volume: gamepad RT/LT (analog, deadzoned) or the
        // keyboard mirror — a ramped master gain, posted only on a
        // meaningful change (the ring is bounded; R-AUDIO-13). -----
        if !engine::headless() {
            var vol_delta: f32 = 0.0;
            let gp = input::gamepad_state(0);
            if gp.present {
                let rt = input::gamepad_axis(
                    gp.axes[input::GP_AXIS_RT], GP_DEADZONE);
                let lt = input::gamepad_axis(
                    gp.axes[input::GP_AXIS_LT], GP_DEADZONE);
                vol_delta = (rt - lt) * VOL_RATE * dt as f32;
            }
            if held[KEY_PAGEUP as i64] {
                vol_delta = vol_delta + VOL_RATE * dt as f32;
            }
            if held[KEY_PAGEDOWN as i64] {
                vol_delta = vol_delta - VOL_RATE * dt as f32;
            }
            if vol_delta != 0.0 {
                let g0 = gain;
                gain = gain + vol_delta;
                if gain < 0.0 { gain = 0.0; }
                if gain > 1.0 { gain = 1.0; }
                if (gain - g0) * (gain - g0) > 0.0001 {
                    audio::device_set_master_gain(dev, gain);
                }
            }
        }

        // --- the voice events (once per frame — the ring's single
        // consumer; the drop-newest policy bounds the backlog). --------
        let ev2 = audio::poll_event(dev);
        match ev2 {
            VoicePlayed pe => {
                if pe.request == amb_token { amb_voice = pe.voice; }
                if pe.request == shot_token { shot_voice = pe.voice; }
                if dbg {
                    print("trace: frame=", f, " voice_played request=",
                          pe.request, " voice=", pe.voice);
                }
            },
            Underrun ur => {
                if dbg {
                    print("trace: frame=", f, " underrun count=",
                          ur.count);
                }
            },
            Notification n => {
                if dbg {
                    print("trace: frame=", f, " notification code=",
                          n.code);
                }
            },
            _ => {},  // None: the queue is empty.
        }

        // The throttled state trace (dbg only — one line per second).
        if dbg && f % 60 == 0 {
            let ms = audio::mixer_state(dev);
            print("trace: frame=", f, " pos=", cam.pos.x, " ",
                  cam.pos.y, " ", cam.pos.z, " active=",
                  ms.active_sources, " gain=", ms.master_gain,
                  " backend=",
                  if audio::device_backend(dev) == audio::DEVICE_BACKEND_REAL
                  { "real" } else { "null" });
        }

        // The summary (the headless CI gate's line — structure
        // deterministic; the counters ride the run).
        if f == SUMMARY_FRAME {
            let ms = audio::mixer_state(dev);
            print("AUDIO_SUMMARY backend=",
                  if audio::device_backend(dev) == audio::DEVICE_BACKEND_REAL
                  { "real" } else { "null" },
                  " state=",
                  if audio::device_state(dev) == audio::DEVICE_STATE_RUNNING
                  { "running" } else { "stopped" },
                  " frames=", audio::device_frames_rendered(dev),
                  " cmds=", audio::device_commands_applied(dev),
                  " active=", ms.active_sources,
                  " underruns=", ms.underruns,
                  " gain=", ms.master_gain,
                  " out=",
                  if audio::output_mode() == audio::OutputMode.Stereo
                  { "stereo" } else { "binaural" },
                  " shots=", shots_fired);
        }
    } };

    // --- teardown: the device first (the worker stops; the voices go
    // with it), then the clips (no voice can reference them), the
    // sources + entities, the listener, the engine. ---------------------
    audio::device_uninit(dev);
    audio::clip_free(clip_shot);
    audio::clip_free(clip_amb);
    audio::source_release(ent_shot);
    audio::source_release(ent_amb);
    scene::entity_delete(ent_shot);
    scene::entity_delete(ent_amb);
    audio::listener_destroy(lis);
    engine::shutdown();
    print("bye");
}