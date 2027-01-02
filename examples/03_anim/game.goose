// M3 demo (M3-T8, the M3 exit criterion): the animated character —
// char.glb's Idle/Walk clips on a state machine driven by a movement
// speed signal, rendered through the GPU skinning pipeline (M3-T2's
// pbr_skin variant), with the clip markers routed into the scene event
// bus (M3-T7) and dispatched to a placeholder footstep sound hook.
//
// The character walks in place (the spec's allowed shape): the speed
// signal is scripted by frame count, and the machine advances at a
// FIXED 1/60 step — the render loop's real dt drives nothing but the
// informational fps — so every frame's pose is a pure function of its
// frame number. That determinism is what the CI golden gate rides:
//
//   frames   0.. 59  speed 0  -> idle   (playhead 0.00 .. 0.98)
//   frame  60         idle -> walk       (Idle@1.0 = bind = Walk@0:
//                                        the cut is invisible)
//   frames 60..179  speed 1  -> walk     (playhead 0.00 .. 1.98; the
//                                        "step" markers at 0.24/1.24
//                                        fire at frames 75 and 135 —
//                                        the times sit clear of the
//                                        exact boundaries because the
//                                        f32 playhead drifts; see
//                                        clip_add_marker's note)
//   frame 180         walk -> idle       (Walk@2.0 holds Spine y=0
//                                        after its 1.0 key: invisible)
//   frames 180..269 speed 0  -> idle     (playhead 0.00 .. 1.48)
//
// Golden frames (headless, FRAME_CAP=270): t0 = frame 0 (the bind
// pose), mid = frame 90 (Walk@0.5 — the Spine bounce peak, the most
// deformed pose), late = frame 210 (Idle@0.5 — the breath peak; the
// Idle keys put the zeros at the whole seconds, so the cut frames and
// the peak frames never coincide). tools/verify_anim_golden.py checks
// the three PPMs structurally and asserts the stdout trace (the state
// cuts at frames 60/180, the two footsteps at 75/135 — exact, because
// the step is fixed).
//
// State machine shape (M3-T5): two LOOP_WRAP states at speed 1.0; the
// transitions are the COND_SPEED/COND_SLOW hysteresis pair (SPEED
// >= 0.5 fires idle->walk; SLOW < 0.25 fires walk->idle) with blend
// 0.0 (immediate switch — both clips restart from 0; the cut lands on
// the bind pose both times, and a crossfade would suppress the
// markers anyway). The machine's speed input is the demo's scripted
// signal — in a game it would be the entity's locomotion speed (M5's
// territory).
//
// Run from the repo root:
//   goose run examples/03_anim/game.goose            (windowed)
//   goose run examples/03_anim/game.goose -- --validation
//
// CI (headless): runs windowless (no xvfb-run: glfwInit fails ->
// engine::init falls back to VK_EXT_headless_surface), caps at
// FRAME_CAP frames, saves golden_t0/mid/late.ppm; the verifier + trace
// assertion gate the run. A windowless run with a failed render setup
// is FATAL (exit 1): the golden gate must not pass on a stale artifact.
// Windowed runs are uncapped and take no input (the X button closes).

import engine from "../..";
import engine.anim;
import engine.assets;
import engine.render;
import engine.scene;
import engine.camera;
import vec;   // vec3 (the camera's eye/target/up)
import mat;   // look_at (the view; the projection is camera::projection's)
import std;

const CHAR_GLTF: const u8[:] = "test/fixtures/gltf/char.glb";

const FRAME_CAP: u64 = 270;          // 4.5 s at the fixed 1/60 step
const FIXED_DT:  f32 = 1.0 / 60.0;   // the machine's step (determinism)
const GOLD_T0:   i64 = 0;            // the bind pose
const GOLD_MID:  i64 = 90;           // Walk@0.5 — the bounce peak
const GOLD_LATE: i64 = 210;          // Idle@0.5 — the breath peak
const TIMEOUT:   i64 = 1000000000;

// mat4 <-> float16 (150_skinning's): column-major, the layout the
// frame block uses.
fn mat4_f32(m: vec4<f64>[4]) -> f32[16] {
    return [m[0].x as f32, m[0].y as f32, m[0].z as f32, m[0].w as f32,
            m[1].x as f32, m[1].y as f32, m[1].z as f32, m[1].w as f32,
            m[2].x as f32, m[2].y as f32, m[2].z as f32, m[2].w as f32,
            m[3].x as f32, m[3].y as f32, m[3].z as f32, m[3].w as f32];
}

/// Placeholder sound hook (M3-T7's wiring, M3-T8's showcase): an
/// animation marker event reached the scene bus. The full game plays
/// the footstep sound at the entity's position here (audio is out of
/// v1's scope — the hook point IS the integration surface). The
/// `trace:` lines are the CI-assertable record (the verifier checks
/// the exact frames); everything else on stdout is informational.
fn footstep_hook(clip: u32, entity: u32, marker: i32, time: f32,
                 frame: i64) {
    let name = anim::clip_marker_name(clip, marker);
    print("trace: footstep ", name, " (frame=", frame, ")");
}

/// Save one golden PPM. The engine owns the frame boundary (begin_frame
/// before the loop block, end_frame + present after), so the capture
/// runs ONE FRAME LATE: by iteration f's start, frame f-1 is fully
/// submitted — wait_idle lands its staging copy, then the save reads it.
fn save_golden(sc: render::Swapchain&, rb: render::Readback&,
               path: const u8[:], frame: i64) {
    if render::wait_idle(sc, TIMEOUT) != 0 {
        print("FATAL: wait_idle: ", render::last_error());
        engine::shutdown();
        exit(1);
    }
    if render::readback_save_ppm(rb, path) == 0 {
        print("golden frame ", frame, ": ", path);
    } else {
        print("FATAL: golden save: ", render::last_error());
        engine::shutdown();
        exit(1);
    }
}

fn main() {
    var v: u8[>..] = [];
    engine::version(v);
    print("engine ", v, " · M3 demo: the animated character");

    // --- config: defaults -> level file -> CLI (M0-T10's layering) ------------
    var cfg = engine::default_config();
    engine::load_config_file(cfg, "examples/03_anim/config.json");
    var cli: (const u8[:])[>..] = [];
    for a in args() { cli.push(a); }
    engine::config_apply_args(cfg, cli[..]);

    // --- init: window (or headless fallback) + device + swapchain --------------
    guard engine::init(cfg) else { print("engine init failed"); return; }
    var sc = engine::swapchain();
    var d = engine::device();
    var w = engine::window();

    // The validation baseline (test_swapchain's pattern): the loader
    // forwards ICD init failures as ERROR-severity debug messages during
    // physical device enumeration, so the count is already nonzero by the
    // time init returns. The gate below is the DELTA over setup + the
    // loop — the ICD noise is baselined out.
    var verr0: i64 = 0;
    if cfg.validation && d.handle != 0 {
        verr0 = render::validation_errors(d);
    }

    // --- the fixture: char.glb's rig + the skinned quad -------------------------
    if !assets::registry_load(CHAR_GLTF) {
        print("FATAL: cannot read ", CHAR_GLTF);
        engine::shutdown();
        exit(1);
    }
    var doc = assets::registry_gltf(CHAR_GLTF);
    if doc.handle == 0 {
        print("FATAL: char glTF failed to load: ", CHAR_GLTF);
        engine::shutdown();
        exit(1);
    }
    var skel = anim::skeleton_load(doc, 0);
    if skel == 0 {
        print("FATAL: skeleton_load: ", anim::last_error());
        engine::shutdown();
        exit(1);
    }
    // Clip indices are the fixture's contract (the generator's ground
    // truth): 0 = Walk (skin.glb's, verbatim), 1 = Idle (the breath).
    var clip_walk = anim::clip_load(doc, 0, skel);
    var clip_idle = anim::clip_load(doc, 1, skel);
    if clip_walk == 0 || clip_idle == 0 {
        print("FATAL: clip_load: ", anim::last_error());
        engine::shutdown();
        exit(1);
    }
    if anim::clip_duration(clip_walk) != 2.0
            || anim::clip_duration(clip_idle) != 2.0 {
        print("FATAL: fixture drift: clip durations changed — the demo's");
        print("       timeline (and the CI golden frames) assume 2.0 s");
        engine::shutdown();
        exit(1);
    }
    // The gait markers (the (a, b] convention fires each once per
    // crossing): 0.24 + 1.24 = one step per foot per 2 s cycle. The
    // demo's walk phase is exactly one cycle, so exactly two footsteps.
    // The times sit 0.01 clear of the exact quarter/half boundaries on
    // purpose: the f32 playhead accumulates dt with rounding (75 steps
    // land a hair BELOW 1.25), so a boundary-exact marker can fire a
    // frame late — 0.01 of margin (>> the ~1e-7 drift) keeps the
    // crossings at the hand-computed frames 75/135 exactly.
    if !anim::clip_add_marker(clip_walk, "step", 0.24)
            || !anim::clip_add_marker(clip_walk, "step", 1.24) {
        print("FATAL: clip_add_marker: ", anim::last_error());
        engine::shutdown();
        exit(1);
    }

    // --- the state machine: the COND_SPEED/COND_SLOW hysteresis pair ------------
    // (blend 0.0 = immediate switch; both clips hold the bind pose at
    // t=0 and the timeline lands every cut on one — see the header.)
    var mac = anim::machine_new(skel);
    if mac == 0 {
        print("FATAL: machine_new: ", anim::last_error());
        engine::shutdown();
        exit(1);
    }
    var s_idle = anim::machine_add_state(mac, "idle", clip_idle,
                                         anim::LOOP_WRAP, 1.0);
    var s_walk = anim::machine_add_state(mac, "walk", clip_walk,
                                         anim::LOOP_WRAP, 1.0);
    if s_idle != 0 || s_walk != 1 {
        print("FATAL: machine_add_state: ", anim::last_error());
        engine::shutdown();
        exit(1);
    }
    if !anim::machine_set_entry(mac, s_idle) {
        print("FATAL: machine_set_entry: ", anim::last_error());
        engine::shutdown();
        exit(1);
    }
    var t_iw = anim::machine_add_transition(mac, s_idle, s_walk,
                                            anim::COND_SPEED, 0.5, 0, 0.0);
    var t_wi = anim::machine_add_transition(mac, s_walk, s_idle,
                                            anim::COND_SLOW, 0.25, 0, 0.0);
    if t_iw < 0 || t_wi < 0 {
        print("FATAL: machine_add_transition: ", anim::last_error());
        engine::shutdown();
        exit(1);
    }
    if !anim::machine_start(mac) {
        print("FATAL: machine_start: ", anim::last_error());
        engine::shutdown();
        exit(1);
    }

    // --- the character's entity (the bus attribution target) ---------------------
    var ent = scene::entity_new();
    if ent == scene::ENTITY_NONE {
        print("FATAL: entity_new: ", scene::error_string(scene::ERR_CAPACITY));
        engine::shutdown();
        exit(1);
    }

    // --- render setup: the pbr_skin variant over the skinned quad -----------------
    var sw: i32 = 0;
    var sh: i32 = 0;
    var rendered = false;
    var rp = render::RenderPass { handle: 0, error: [] };
    var pipe = render::Pipeline { handle: 0, uniform_size: 0, error: [] };
    var char_mesh = default<assets::GpuMesh>();
    var rb = render::Readback { handle: 0, error: [] };
    var fbh: u64[>..] = [];
    // The frame block (150_skinning's 48-float layout): view[0..16],
    // proj[16..32], light_dir[32..35] (TOWARD), light_color[36..39],
    // cam_pos[40..43], fog[44..48] (density 0 = off).
    var frame48: f32[48] = [0.0; 48];
    // The IDENTITY world push: the palette carries world-space joint
    // transforms (glTF convention), so skinned draws never transform.
    var w_ident: f32[16] = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1];
    // Material: white albedo, metallic 0, roughness 1 (140/150's).
    var mat_white: f32[16] = [1.0, 1.0, 1.0, 1.0,
                              0.0, 1.0,
                              0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
                              1.0, 1.0, 0.0, 0.0];
    var pal: f32[>..] = [];
    pal.resize(1024, 0.0);
    var tex5:  u64[>..] = [0, 0, 0, 0, 0];
    var samp5: u64[>..] = [0, 0, 0, 0, 0];

    if sc.handle != 0 && d.handle != 0 {
        let info = render::info(sc);
        sw = info.width;
        sh = info.height;
        print("swapchain: ", sw, "x", sh, " · ", info.image_count,
              " images · fmt ", info.format);

        // The quad through the real asset path (150_skinning's shape):
        // gltf_prim_verts/indices/skin_verts + mesh_upload_skin.
        let sverts = assets::gltf_prim_verts(doc, 0, 0);
        let sidx = assets::gltf_prim_indices(doc, 0, 0);
        let sskin = assets::gltf_prim_skin_verts(doc, 0, 0);
        char_mesh = assets::mesh_upload_skin(d.handle, sverts, 4, sskin,
                                             sidx, 6);
        if char_mesh.handle == 0 || !assets::mesh_wait(char_mesh) {
            print("WARN: skin mesh upload failed: ", assets::last_error());
        }

        rp = render::render_pass_create(d, info.format, 126);
        pipe = render::mesh_pipeline_skin(d, rp);
        rb = render::readback_create(d, sc, sw, sh);
        var i: i32 = 0;
        while i < info.image_count {
            var fb = render::framebuffer_create(d, rp, sc, i);
            if fb.handle != 0 { fbh.push(fb.handle); }
            i = i + 1;
        }
        rendered = char_mesh.handle != 0 && rp.handle != 0
                && pipe.handle != 0 && rb.handle != 0
                && fbh.len == info.image_count;
        if !rendered { print("render setup failed — loop runs window-only"); }
    } else {
        print("no swapchain (no Vulkan runtime?) — window-only mode");
    }

    // Windowless runs must fail loudly (the CI golden gate must not pass
    // on a stale artifact); windowed runs degrade like 00/01/02.
    if !rendered && (engine::headless() || w.handle == 0) {
        print("FATAL: render setup failed in windowless mode");
        engine::shutdown();
        exit(1);
    }
    // The cap: headless runs (CI goldens) and degraded runs must
    // terminate; a rendered windowed run stays uncapped (the X button
    // closes it — the demo takes no input).
    var capped = engine::headless() || !rendered;

    // The fixed camera: the quad faces +Z; the camera looks down -Z at
    // it; the sun is behind the camera (NoL = 1 on the quad's face) —
    // 150_skinning's framing, so the golden gates know where the
    // character is. The projection goes through camera::projection:
    // Vulkan NDC (the y flip — a raw mat::perspective renders this
    // upside down in Vulkan's y-down framebuffer).
    let eye = vec3<f64> { 0.0, 0.0, 3.0 };
    let view = look_at(eye, vec3<f64> { 0.0, 0.0, 0.0 },
                       vec3<f64> { 0.0, 1.0, 0.0 });
    var cam = camera::camera_new();
    cam.fov_deg = 65.0; // 1.1344640137963142 rad — 150's fov
    cam.near = 0.1;
    cam.far = 15.0;
    let proj = camera::projection(cam, (sw as f64) / sh);
    let vf = mat4_f32(view);
    let pf = mat4_f32(proj);
    var k: i64 = 0;
    while k < 16 { frame48[k] = vf[k]; frame48[k + 16] = pf[k]; k += 1; }
    frame48[34] = 1.0; // light_dir = +Z (toward the quad's face)
    frame48[36] = 1.0; frame48[37] = 1.0; frame48[38] = 1.0;
    frame48[42] = 3.0; // cam_pos z

    // --- run: the fixed-step machine -> bus -> hook, then the draw ----------------
    var total_dt: f64 = 0.0;
    var f:        i64 = 0;
    engine::run() { dt => {
        total_dt = total_dt + dt;
        if capped && engine::frame_count() >= FRAME_CAP {
            engine::request_close();
        }
        // Golden capture — one frame late (save_golden's note): frame
        // f-1 is fully submitted by now.
        if f == GOLD_T0 + 1 { save_golden(sc, rb, "golden_t0.ppm", GOLD_T0); }
        if f == GOLD_MID + 1 { save_golden(sc, rb, "golden_mid.ppm", GOLD_MID); }
        if f == GOLD_LATE + 1 {
            save_golden(sc, rb, "golden_late.ppm", GOLD_LATE);
        }
        // The sim: the speed signal scripted by frame count (the
        // timeline in the header), the machine at the fixed step.
        var speed: f32 = 0.0;
        if f >= 60 && f < 180 { speed = 1.0; }
        let prev_state = anim::machine_state(mac);
        if !anim::machine_update(mac, FIXED_DT, speed) {
            print("FATAL: machine_update: ", anim::last_error());
            engine::shutdown();
            exit(1);
        }
        let cur_state = anim::machine_state(mac);
        if cur_state != prev_state {
            print("trace: state ",
                  anim::machine_state_name(mac, prev_state), " -> ",
                  anim::machine_state_name(mac, cur_state),
                  " (frame=", f, ")");
        }
        // The markers -> the scene bus -> the hook (M3-T7's wiring:
        // the game owns the playbacks, so anim never imports scene).
        let spb = anim::machine_state_playback(mac, cur_state);
        for mev in anim::playback_drain_events(spb) {
            if scene::event_emit(scene::EV_ANIM_MARKER, ent,
                                 mev.marker, mev.time) != 0 {
                print("FATAL: event_emit rejected a known kind");
                engine::shutdown();
                exit(1);
            }
        }
        for gev in scene::event_drain() {
            if gev.kind == scene::EV_ANIM_MARKER {
                footstep_hook(clip_walk, gev.entity, gev.tag, gev.value, f);
            }
        }
        // The draw: the machine's pose -> the palette -> the skin
        // pipeline. The palette rides draw_mesh's `lights` slot (the
        // skin variant's storage binding IS the palette — binding 14,
        // 1024 floats; mesh_pipeline_skin's docs), and the palette
        // carries the world, so the push stays identity.
        if rendered {
            let pose = anim::machine_pose(mac);
            if !anim::skeleton_palette(skel, pose, pal) {
                print("FATAL: skeleton_palette: ", anim::last_error());
                engine::shutdown();
                exit(1);
            }
            let idx = engine::frame_image_index();
            if idx >= 0 && idx < fbh.len {
                var fb = render::Framebuffer {
                    handle: fbh[idx as i32], error: [],
                };
                render::begin_pass(sc, rp, fb, 0, 0, sc.width as u32,
                                   sc.height as u32, 0.0, 0.0, 0.0, 1.0);
                render::pipeline_new_frame(pipe);
                if render::draw_mesh(sc, pipe, char_mesh.handle, mat_white,
                                     frame48, tex5, samp5, w_ident,
                                     pal) != 0 {
                    print("FATAL: draw_mesh: ", render::last_error());
                    engine::shutdown();
                    exit(1);
                }
                render::end_pass(sc);
                render::readback_record(rb, sc, idx as i32);
            }
        }
        f += 1;
    } };
    print("frames: ", engine::frame_count(), " · sim time: ", total_dt);
    if total_dt > 0.0 {
        print("avg fps: ", (engine::frame_count()) / total_dt,
              " (informational)");
    }

    // --- the validation gate (the CI validation-clean run) ------------------------
    if cfg.validation && rendered {
        let verr = render::validation_errors(d) as i64;
        let delta = verr - verr0;
        if delta > 0 {
            print("FATAL: ", delta, " Vulkan validation error(s) during render");
            engine::shutdown();
            exit(1);
        }
        print("validation clean (0 errors during render; ",
              verr0, " ICD-noise baselined)");
    }

    // --- teardown: render objects first, then the engine ---------------------------
    // The last frames may still be on the GPU.
    if rendered { let _ = render::wait_idle(sc, TIMEOUT); }
    render::readback_destroy(rb);
    var i: i64 = 0;
    while i < fbh.len {
        var fb = render::Framebuffer { handle: fbh[i], error: [] };
        render::framebuffer_destroy(fb);
        i = i + 1;
    }
    if char_mesh.handle != 0 { assets::mesh_destroy(char_mesh); }
    render::pipeline_destroy(pipe);
    render::render_pass_destroy(rp);
    anim::machine_delete(mac);
    assets::gltf_destroy(doc);
    engine::shutdown();
    print("bye");
}
