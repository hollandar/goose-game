// examples/06_audio — M9-T7 (R-AUDIO-1..15): the audio playground.
//
// The spatial-audio demo, now with the room: a 12x12x3 m interior
// (rendered flat-color boxes AND the acoustic scene — one geometry,
// two consumers), a CPU propagation sim on the context the device's
// spatial attach created (audio::spatial_context — phonon runs ONE
// context at a time, ADR-15, so the HRTF playback path and the
// propagation path SHARE the attach's context instead of initing a
// second one), occlusion read back per PROP tick and scaled into the
// audible source gain (R-AUDIO-15's game-side trick: the floor keeps
// occluded sources faint, never silent — no low-pass on the audible
// path, R-AUDIO-13), a reflections bake round-tripped through the
// versioned container and attached to the sim (R-AUDIO-7), an
// on-demand reverb drive (R: a deterministic 440 Hz decaying tone
// through sim_run_reflections -> reverb_render -> reverb_decode_ex,
// the decoded stereo's RMS printed, and with a window the block plus
// its tail played through the device's PCM push),
// and an ambisonic bed (N: a synthetic first-order N3D field — the
// engine's native format, ADR-15 §13 — decoded through
// reverb_decode_ex against the listener's basis and pushed to the
// device, so the audible stereo
// rotates with the camera; the cumulative L/R energy is the readout —
// an emitter on the listener's right reads dom=r, and turning 180°
// migrates it to dom=l — plus an N3D<->SN3D round-trip proving the
// format layer, R-AUDIO-8).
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
// Degradation shape (both build shapes run): no phonon context ->
// prop=off (the audible core + engine-pan only); no hardware -> the
// null backend; no Vulkan windowless -> FATAL (the CI gate must not
// pass on a stale artifact, 04_physics's rule).
//
// Threading (ADR-15 §5 + the shared-context note): the sim/bake/reverb
// calls run on the GAME thread — never the audio callback (phonon's
// own rule for sim with occlusion enabled) — while the worker renders
// the HRTF path on the same context. Phonon documents iplHRTFCreate as
// the one not-thread-safe call (the attach creates it on the worker,
// before the first sim call); the ray tracer is documented
// multi-thread-capable. The trace test (M9-T7 c4) pins this pattern's
// determinism.
//
// Run:
//     goose run examples/06_audio/game.goose     (windowed walk)
//     (headless CI runs cap at FRAME_CAP and print AUDIO_SUMMARY)
//
// Controls:
//     WASD + mouse (click to capture, ESC releases)   move the listener
//     E            positional one-shot (the click, behind the partition)
//     L            toggle the looping ambience bed
//     R            reverb drive (reflections run + tone render + decode)
//     N            toggle the ambisonic N3D bed (listener-basis decode)
//     B            toggle binaural / stereo output (R-AUDIO-4's seam)
//     PageUp/Down  master volume (keyboard mirror of the gamepad)
//     gamepad RT/LT  master volume (analog, deadzoned)
//     F3           debug trace toggle

import engine from "../..";
import engine.audio;
import engine.camera;
import engine.input;
import engine.render;
import engine.assets;
import engine.scene;
import quat;    // compose — the room boxes' world matrices
import vec;     // vec4<f64> (the identity block for light_list_build)
import math;    // sin / sqrt / PI (the reverb tone + the RMS)
import os;      // sleep (the spatial-attach guard's wall-clock wait)

// --- constants -------------------------------------------------------------------

// The headless cap (04_physics's convention): CI runs terminate here
// (1-based); the summary fires one frame early so the cap frame's
// request_close lands after the log line.
const FRAME_CAP:     u64 = 601;
const SUMMARY_FRAME: i64 = 600;
// The headless reverb drive (the windowed R key's scripted twin — the
// CI smoke exercises the reflections/render/decode path too).
const REVERB_FRAME:  i64 = 120;
// The headless bed start (the windowed N key's scripted twin — the bed
// runs from here to the summary; the camera is input-free so the
// cumulative L/R readout is deterministic).
const BED_FRAME:     i64 = 60;

// The ambisonic bed (N3D, order 1): one emitter at world +x with a
// small omni (W) component — directional enough that the listener-basis
// rotation migrates the decoded L/R dominance (the readout), W carrying
// a little diffuse energy so the field is not purely directional.
const BED_HZ:     f64 = 440.0;   // the bed's tone
const BED_OMNI:   f32 = 0.1;     // the W (omni) component's amplitude
const BED_DIR:    f32 = 1.0;     // the X (directional) component's amplitude
const BED_SAMPLES: i64 = 1024;   // the decode frame (the reverb's frame_size)
const BED_QUEUE:  i32 = 4096;    // bed frames kept queued (~85 ms of latency)
const LANE_BED:    u32 = 0;      // the device PCM lanes
const LANE_REVERB: u32 = 1;
const REVERB_TAIL_BLOCKS: i64 = 96;  // ~2 s, the reverb's duration

// The propagation tick: 10 Hz at 60 fps (the sim is the expensive
// path; the audible gain rides the tick, not the frame).
const PROP_EVERY: i64 = 6;
// The occlusion floor (R-AUDIO-15): an occluded source keeps this
// fraction of its gain — faint, never silent (the audible path carries
// no low-pass, R-AUDIO-13; the floor IS the occlusion cue).
const OCCL_FLOOR: f32 = 0.1;

// The room (meters): 12x12 floor, 3 m walls at x/z = ±6, a partition
// at x = -1 with a 2 m doorway (z in [0.5, 2.5]). The spawn faces -z;
// the one-shot sits BEHIND the partition (occluded from the spawn —
// the doorway is the clear path), the ambience bed on the spawn's
// side (always clear).
const SPAWN: vec3<f64> = vec3<f64> { 2.5, 1.6, 3.5 };
const SHOT_POS: vec3<f32> = vec3<f32> { -3.5, 1.2, -2.5 };
const AMB_POS:  vec3<f32> = vec3<f32> { 3.5, 1.5, -3.5 };

// The wall/partition slab geometry (the render boxes double as the
// acoustic meshes — add_box's centers/halves, in meters).
const WALL_T: f32 = 0.1;   // wall half-thickness
const PART_T: f32 = 0.1;   // partition half-thickness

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
const KEY_N:      i32 = 78;
const KEY_R:      i32 = 82;
const KEY_ESCAPE: i32 = 256;
const KEY_PAGEUP:   i32 = 266;
const KEY_PAGEDOWN: i32 = 267;
const KEY_F3:     i32 = 292;
const KEY_MAX:    i32 = 512;
const GLFW_PRESS: i32 = 1;
const MOUSE_LEFT: i32 = 0;

// --- helpers ---------------------------------------------------------------------

/// Column-major f32 matrix (194's): the layout every uniform block here
/// uses (04_physics's).
/// Example:
///     let vf = mat4_f32(camera::view(cam));
fn mat4_f32(m: vec4<f64>[4]) -> f32[16] {
    return [m[0].x as f32, m[0].y as f32, m[0].z as f32, m[0].w as f32,
            m[1].x as f32, m[1].y as f32, m[1].z as f32, m[1].w as f32,
            m[2].x as f32, m[2].y as f32, m[2].z as f32, m[2].w as f32,
            m[3].x as f32, m[3].y as f32, m[3].z as f32, m[3].w as f32];
}

/// A flat-color material block (the 194/03_anim 16-float layout):
/// zero lights make the shader's output the emissive exactly (144's
/// invariant), so the emissive slot carries the box's color.
/// Example:
///     let m = mat_color(0.78, 0.47, 0.16);
fn mat_color(r: f64, g: f64, b: f64) -> f32[16] {
    return [r as f32, g as f32, b as f32, 1.0,
            0.0, 1.0,
            0.0, 0.0,
            r as f32, g as f32, b as f32, 0.0,
            1.0, 1.0, 0.0, 0.0];
}

/// The 1x1x1 cube centered at the origin: 24 verts, flat per-face
/// normals, tangent +x, zero UVs (04_physics's — every box draws it
/// scaled by its full extents through the world push constant).
/// Example:
///     let v = cube_verts();
fn cube_verts() -> f32[>..] {
    var out: f32[>..] = [];
    out.resize(24 * assets::MESH_VERTEX_FLOATS, 0.0);
    // Per face: normal + the four corners (CCW seen from outside).
    let nrm: f64[18] = [
        1.0, 0.0, 0.0, -1.0, 0.0, 0.0,
        0.0, 1.0, 0.0, 0.0, -1.0, 0.0,
        0.0, 0.0, 1.0, 0.0, 0.0, -1.0,
    ];
    let cor: f64[72] = [
        // +X
        0.5, -0.5, -0.5, 0.5, 0.5, -0.5, 0.5, 0.5, 0.5, 0.5, -0.5, 0.5,
        // -X
        -0.5, -0.5, -0.5, -0.5, -0.5, 0.5, -0.5, 0.5, 0.5, -0.5, 0.5, -0.5,
        // +Y
        -0.5, 0.5, -0.5, -0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5, -0.5,
        // -Y
        -0.5, -0.5, -0.5, 0.5, -0.5, -0.5, 0.5, -0.5, 0.5, -0.5, -0.5, 0.5,
        // +Z
        -0.5, -0.5, 0.5, 0.5, -0.5, 0.5, 0.5, 0.5, 0.5, -0.5, 0.5, 0.5,
        // -Z
        -0.5, -0.5, -0.5, -0.5, 0.5, -0.5, 0.5, 0.5, -0.5, 0.5, -0.5, -0.5,
    ];
    var f: i64 = 0;
    while f < 6 {
        let o = f * 12;   // 12 floats/vert: pos3 + nrm3 + tan4 + uv2
        var v: i64 = 0;
        while v < 4 {
            let vo = (f * 4 + v) * assets::MESH_VERTEX_FLOATS;
            out[vo] = cor[f * 12 + v * 3] as f32;
            out[vo + 1] = cor[f * 12 + v * 3 + 1] as f32;
            out[vo + 2] = cor[f * 12 + v * 3 + 2] as f32;
            out[vo + 3] = nrm[f * 3] as f32;
            out[vo + 4] = nrm[f * 3 + 1] as f32;
            out[vo + 5] = nrm[f * 3 + 2] as f32;
            out[vo + 6] = 1.0;   // tangent +x
            out[vo + 7] = 0.0;
            out[vo + 8] = 0.0;
            out[vo + 9] = 1.0;
            v += 1;
        }
        f += 1;
    }
    return out;
}

/// Add one axis-aligned box to the ACOUSTIC scene: 8 corners + 24
/// triangles (every quad BOTH windings — the occlusion raycasts hit
/// the walls from either side, 224's double-sided-wall rule). The
/// material slice is material_data()'s 7-float layout.
/// Example:
///     let m = add_box(scene, vec3<f32> { 0.0, -0.25, 0.0 },
///                     vec3<f32> { 6.2, 0.25, 6.2 }, mat);
fn add_box(scene: u64, c: vec3<f32>, h: vec3<f32>,
           mat: const f32[:]) -> u64 {
    var verts: f32[24] = [
        c.x - h.x, c.y - h.y, c.z - h.z,   // 0
        c.x + h.x, c.y - h.y, c.z - h.z,   // 1
        c.x + h.x, c.y + h.y, c.z - h.z,   // 2
        c.x - h.x, c.y + h.y, c.z - h.z,   // 3
        c.x - h.x, c.y - h.y, c.z + h.z,   // 4
        c.x + h.x, c.y - h.y, c.z + h.z,   // 5
        c.x + h.x, c.y + h.y, c.z + h.z,   // 6
        c.x - h.x, c.y + h.y, c.z + h.z,   // 7
    ];
    // The six quads (corner indices); each emits its two forward tris
    // plus the two reversed (double-sided).
    let quads: i32[24] = [
        0, 1, 2, 3,   // -z
        5, 4, 7, 6,   // +z
        4, 0, 3, 7,   // -x
        1, 5, 6, 2,   // +x
        4, 5, 1, 0,   // -y
        3, 2, 6, 7,   // +y
    ];
    var tris: i32[>..] = [];
    var ids: i32[>..] = [];
    var q: i64 = 0;
    while q < 6 {
        let a = quads[q * 4];
        let b = quads[q * 4 + 1];
        let d = quads[q * 4 + 2];
        let e = quads[q * 4 + 3];
        tris.push(a); tris.push(b); tris.push(d);
        tris.push(a); tris.push(d); tris.push(e);
        tris.push(d); tris.push(b); tris.push(a);   // reversed
        tris.push(e); tris.push(d); tris.push(a);   // reversed
        // One material index per triangle (4 per quad).
        ids.push(0); ids.push(0); ids.push(0); ids.push(0);
        q += 1;
    }
    return audio::mesh_add(scene, verts, tris, mat, ids);
}

/// Append one material's 7-float block to the hash buffer (the bake's
/// material hash covers the room's whole material table).
/// Example:
///     push_material(mats, audio::Material { .. });
fn push_material(mats: f32[>..]&, m: audio::Material) {
    let md = audio::material_data(m);
    for i in 0..7 { mats.push(md[i]); }
}

/// The sim listener from the camera: the basis is the camera's axes
/// (camera::forward; right = the horizontal cross with world-up, no
/// roll — the FP controller clamps the pitch short of the pole), the
/// position the camera's (to_sim's f64 -> f32, ADR-15 §10).
/// Example:
///     audio::set_listener(sim, sim_listener_of(cam));
fn sim_listener_of(cam: camera::Camera) -> audio::Listener {
    let fw = camera::forward(cam);
    // right = normalize(cross(fw, (0,1,0))) = (-fw.z, 0, fw.x) / len
    var rx = -fw.z;
    var rz = fw.x;
    let rl = sqrt(rx * rx + rz * rz);
    if rl < 1e-9 { rx = 1.0; rz = 0.0; } else { rx = rx / rl; rz = rz / rl; }
    // up = cross(right, fw)
    let ux = -rz * fw.y;
    let uy = rz * fw.x - rx * fw.z;
    let uz = rx * fw.y;
    return audio::Listener {
        right: vec3<f32> { rx as f32, 0.0, rz as f32 },
        up:    vec3<f32> { ux as f32, uy as f32, uz as f32 },
        ahead: vec3<f32> { fw.x as f32, fw.y as f32, fw.z as f32 },
        pos:   audio::to_sim(cam.pos),
    };
}

/// The listener's basis as the 9-float decode orientation
/// ([right(3), up(3), ahead(3)] — reverb_decode_ex's contract, the same
/// basis set_listener documents). The bed rides the camera through it.
/// Example:
///     let o = listener_orient(cam);
fn listener_orient(cam: camera::Camera) -> f32[9] {
    let l = sim_listener_of(cam);
    return [l.right.x, l.right.y, l.right.z,
            l.up.x, l.up.y, l.up.z,
            l.ahead.x, l.ahead.y, l.ahead.z];
}

/// One ambisonic bed block (N3D, order 1): 4 planes x 1024 samples,
/// phase-continuous across blocks (phase = the running sample count).
/// ACN channel order: 0=W (omni), 1=Y, 2=Z, 3=X — the emitter sits at
/// world +x, so the directional energy rides the X channel (Y/Z stay
/// zero). The W component carries a little diffuse energy (BED_OMNI) so
/// the field is not purely directional. Deterministic: no library RNG.
/// Example:
///     bed_block(bed, bed_samples);
fn bed_block(bed: f32[:], phase: i64) {
    var i: i64 = 0;
    while i < BED_SAMPLES {
        let t = (phase + i) as f64 / 48000.0;
        let s = sin(2.0 * PI * BED_HZ * t);
        bed[0 * BED_SAMPLES + i] = (BED_OMNI * s) as f32;   // W (omni)
        bed[1 * BED_SAMPLES + i] = 0.0;                     // Y
        bed[2 * BED_SAMPLES + i] = 0.0;                     // Z
        bed[3 * BED_SAMPLES + i] = (BED_DIR * s) as f32;    // X (emitter)
        i += 1;
    }
}

/// One reverb drive (the R key + the headless scripted twin): a
/// reflections run (one consumable IR generation), a deterministic
/// 440 Hz decaying tone (linear envelope — no library variance)
/// through reverb_render, the Ambisonics decoded to stereo through
/// the listener's basis (reverb_decode_ex — the world-fixed field
/// rotates with it), and the decoded stereo's RMS printed. With a
/// window, the block and ~2 s of its tail (zero input) then play on
/// PCM lane 1, unless the previous tail is still playing. Returns
/// the RMS (-1 on a refusal).
/// Example:
///     rev_rms = reverb_drive(dev, rev, sim, src, cam, f);
fn reverb_drive(dev: u64, rev: u64, sim: u64, src: u64,
                cam: camera::Camera, f: i64) -> f32 {
    audio::sim_run_reflections(sim);
    // The tone: 440 Hz, linear decay over the block.
    var tone: f32[1024] = [0.0; 1024];
    var i: i64 = 0;
    while i < 1024 {
        let t = i / 48000.0;
        tone[i] = (sin(2.0 * PI * 440.0 * t)
                   * (1.0 - i / 1024.0)) as f32;
        i += 1;
    }
    // Order 1 -> (1+1)^2 = 4 Ambisonics planes of 1024.
    var amb: f32[4096] = [0.0; 4096];
    let st = audio::reverb_render(rev, sim, src, tone, amb);
    // The decode orientation: [right(3), up(3), ahead(3)].
    let l = sim_listener_of(cam);
    var orient: f32[9] = [l.right.x, l.right.y, l.right.z,
                          l.up.x, l.up.y, l.up.z,
                          l.ahead.x, l.ahead.y, l.ahead.z];
    var out: f32[2048] = [0.0; 2048];
    let st2 = audio::reverb_decode_ex(rev, amb, out, orient);
    if st != audio::Status.Ok || st2 != audio::Status.Ok {
        print("reverb: frame=", f, " render=",
              if st == audio::Status.Ok { "ok" } else { "err" },
              " decode=", if st2 == audio::Status.Ok { "ok" } else { "err" });
        return -1.0;
    }
    var acc: f64 = 0.0;
    var j: i64 = 0;
    while j < 2048 {
        acc += out[j] * out[j];
        j += 1;
    }
    let rms = sqrt(acc / 2048.0) as f32;
    print("reverb: frame=", f, " render=ok decode=ok rms=", rms);
    if !engine::headless() && audio::device_pcm_queued(dev, LANE_REVERB) == 0 {
        audio::device_push_pcm(dev, LANE_REVERB, out);
        var silence: f32[1024] = [0.0; 1024];
        var k: i64 = 0;
        while k < REVERB_TAIL_BLOCKS {
            if audio::reverb_render(rev, sim, src, silence, amb)
                    == audio::Status.Ok
                    && audio::reverb_decode_ex(rev, amb, out, orient)
                    == audio::Status.Ok {
                audio::device_push_pcm(dev, LANE_REVERB, out);
            }
            k += 1;
        }
    }
    return rms;
}

/// One room-box draw: the unit cube scaled to the box's full extents
/// through the world push constant (04_physics's draw_body shape).
/// Example:
///     draw_box(sc, pipe, cube_mesh.handle, FLOOR_C, FLOOR_H, mat_floor,
///              frame48, tex5, samp5, lights);
fn draw_box(sc: render::Swapchain&, p: render::Pipeline&, mesh: u64,
            pos: vec3<f64>, half: vec3<f64>, mat: const f32[:],
            frame48: const f32[:], tex: const u64[:], samp: const u64[:],
            lights: const f32[:]) {
    let w = compose(pos, quat<f64> { 0.0, 0.0, 0.0, 1.0 },
                    vec3<f64> { half.x * 2.0, half.y * 2.0, half.z * 2.0 });
    let m = mat4_f32(w);
    if render::draw_mesh(sc, p, mesh, mat, frame48, tex, samp, m,
                         lights) != 0 {
        print("FATAL: draw_mesh: ", render::last_error());
        engine::shutdown();
        exit(1);
    }
}

fn main() {
    var v: u8[>..] = [];
    engine::version(v);
    print("engine ", v, " - M9 demo: the audio playground");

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
          " - spatial attach=", if attached { "yes" } else { "no" });

    // --- the clips (engine-owned buffers — they live until teardown;
    // the demo never frees a clip under a live voice). ------------------
    let clip_shot = audio::clip_load(CLIP_SHOT, 0, 0);
    let clip_amb = audio::clip_load(CLIP_AMB, 0, 0);
    if clip_shot == 0 || clip_amb == 0 {
        print("FATAL: clip_load failed (run from the repo root - the",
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

    // --- the audible sources: entity-bound (the registry owns the
    // entity-keyed validation — R-AUDIO-2's contract); the shot
    // attenuates over 24 m, the bed over 40 m (beyond: silence — the
    // distance range is the demo's attenuation demo; the cone stays
    // omni). The per-tick occlusion scaling (below) re-sets the state
    // with the occlusion-scaled gain. ----------------------------------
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

    // --- propagation (M9-T7 c2): the room scene + the CPU sim + the
    // bake, on the context the device's spatial attach created
    // (audio::spatial_context — the one-context contract, ADR-15: a
    // second audio::init while the attach is live leaks phonon's
    // process-global state). No context -> the audible core alone
    // (R-AUDIO-13's degradation). ----------------------------------------
    let pctx = audio::spatial_context();
    var prop = pctx != 0;
    var sim: u64 = 0;
    var rev: u64 = 0;
    var ssrc_shot: u64 = 0;
    var ssrc_amb: u64 = 0;
    var lbatch: u64 = 0;
    var probe_n: u64 = 0;
    var bake_state: i32 = 0;    // 0 = skip, 1 = ok, 2 = fail
    var stale_flag = false;
    var occ_shot: f32 = 0.0;
    var occ_amb: f32 = 0.0;
    var rev_rms: f32 = -1.0;
    // The ambisonic bed (c3): a dedicated decode handle (its own HRTF +
    // decode effect — the convolver state stays independent of the R-key
    // reverb drive's), the N3D<->SN3D round-trip state, the running
    // phase + cumulative L/R energy (the readout), and the toggle.
    var rev_bed: u64 = 0;
    var bed_fmt: i32 = 0;        // 0 = skip, 1 = ok, 2 = fail
    var bed_on = false;
    var bed_samples: i64 = 0;    // the phase-continuous sample count
    var bed_frames: i64 = 0;     // the decoded block count
    var bed_l: f64 = 0.0;
    var bed_r: f64 = 0.0;
    if prop {
        print("audio: propagation on - shared attach ctx (one context:",
              " HRTF playback + sim + reverb + bake)");
        // The room: 7 boxes (floor, 4 walls, 2 partition segments with
        // the 2 m doorway), double-sided triangles, per-box acoustic
        // materials (the floor absorptive, the walls drywall-default,
        // the partition heavier).
        let ascene = audio::scene_create(pctx);
        if ascene == 0 {
            print("FATAL: propagation scene_create failed");
            engine::shutdown();
            exit(1);
        }
        let mat_floor_ac = audio::Material {
            absorption: vec3<f32> { 0.5, 0.6, 0.7 }, scattering: 0.3,
            transmission: vec3<f32> { 0.05, 0.05, 0.05 } };
        let mat_wall_ac = audio::Material { .. };
        let mat_part_ac = audio::Material {
            absorption: vec3<f32> { 0.1, 0.08, 0.06 }, scattering: 0.2,
            transmission: vec3<f32> { 0.15, 0.1, 0.05 } };
        // The boxes: floor, 4 walls, partition A (z -6..0.5), partition
        // B (z 2.5..6) — the doorway gap between them.
        if add_box(ascene, vec3<f32> { 0.0, -0.25, 0.0 },
                   vec3<f32> { 6.2, 0.25, 6.2 },
                   audio::material_data(mat_floor_ac)) == 0 {
            print("FATAL: floor mesh_add failed: ",
                  if audio::last_status() == audio::Status.InvalidArg
                  { "InvalidArg" }
                  else if audio::last_status() == audio::Status.InitFailed
                  { "InitFailed" }
                  else if audio::last_status() == audio::Status.NoBackend
                  { "NoBackend" } else { "?" });
            engine::shutdown();
            exit(1);
        }
        if add_box(ascene, vec3<f32> { 0.0, 1.5, -6.0 },
                   vec3<f32> { 6.1, 1.5, WALL_T },
                   audio::material_data(mat_wall_ac)) == 0
                || add_box(ascene, vec3<f32> { 0.0, 1.5, 6.0 },
                           vec3<f32> { 6.1, 1.5, WALL_T },
                           audio::material_data(mat_wall_ac)) == 0
                || add_box(ascene, vec3<f32> { -6.0, 1.5, 0.0 },
                           vec3<f32> { WALL_T, 1.5, 6.1 },
                           audio::material_data(mat_wall_ac)) == 0
                || add_box(ascene, vec3<f32> { 6.0, 1.5, 0.0 },
                           vec3<f32> { WALL_T, 1.5, 6.1 },
                           audio::material_data(mat_wall_ac)) == 0 {
            print("FATAL: wall mesh_add failed");
            engine::shutdown();
            exit(1);
        }
        if add_box(ascene, vec3<f32> { -1.0, 1.5, -2.75 },
                   vec3<f32> { PART_T, 1.5, 3.25 },
                   audio::material_data(mat_part_ac)) == 0
                || add_box(ascene, vec3<f32> { -1.0, 1.5, 4.25 },
                           vec3<f32> { PART_T, 1.5, 1.75 },
                           audio::material_data(mat_part_ac)) == 0 {
            print("FATAL: partition mesh_add failed");
            engine::shutdown();
            exit(1);
        }
        audio::scene_commit(ascene);
        // The sim: a 1 s window at order 1 (the reverb's duration/order
        // MUST match), a modest ray budget (the demo's scale), 8
        // occlusion samples (the binary raycast is budget-independent —
        // ADR-15).
        sim = audio::sim_create_ex(pctx, ascene, 1, audio::SimParams {
            max_duration: 1.0, max_order: 1, max_num_rays: 64,
            num_diffuse_samples: 2, max_num_occlusion_samples: 8,
            num_bounces: 2, .. });
        if sim == 0 {
            print("FATAL: sim_create_ex failed");
            engine::shutdown();
            exit(1);
        }
        // The sim sources: the one-shot (behind the partition) + the
        // bed (always clear) — static positions; the listener rides.
        ssrc_shot = audio::source_create(sim);
        ssrc_amb = audio::source_create(sim);
        if ssrc_shot == 0 || ssrc_amb == 0 {
            print("FATAL: propagation source_create failed");
            engine::shutdown();
            exit(1);
        }
        audio::source_set(sim, ssrc_shot, SHOT_POS);
        audio::source_set(sim, ssrc_amb, AMB_POS);
        // The spawn basis is the Listener's default (yaw 0); the first
        // PROP tick sets the camera's full basis.
        audio::set_listener(sim, audio::Listener {
            pos: audio::to_sim(SPAWN), .. });
        audio::sim_commit(sim);
        // The warm-up reflections run (the R key re-runs + renders; each
        // run produces ONE consumable IR generation).
        audio::sim_run_reflections(sim);
        // The reverb renderer — duration/order MATCH the sim's.
        rev = audio::reverb_create(pctx, 48000, 1024, 1.0, 1);
        if rev == 0 {
            print("WARN: reverb_create failed - no reverb path");
        }
        // The bed's decode handle (c3): its own HRTF + decode effect, so
        // the bed's convolver state stays independent of the R-key
        // reverb drive's (reverb_decode_ex is a streaming decoder — the
        // repeated per-frame applies are the intended shape). The
        // duration/order only size the (unused here) reflection effect;
        // they match the sim's for consistency.
        rev_bed = audio::reverb_create(pctx, 48000, 1024, 1.0, 1);
        if rev_bed == 0 {
            print("WARN: bed reverb_create failed - no ambisonic bed");
        } else {
            // The format layer (R-AUDIO-8): the bed is synthesized N3D
            // (the engine's native format); one round-trip N3D -> SN3D
            // -> N3D proves the conversion is lossless at order 1 (the
            // schemes agree there — ADR-15 §13).
            var bed_t: f32[4096] = [0.0; 4096];
            bed_block(bed_t, 0);
            var bed_sn: f32[4096] = [0.0; 4096];
            var bed_bk: f32[4096] = [0.0; 4096];
            let cs1 = audio::ambisonic_convert(pctx,
                          audio::AmbisonicFormat.N3D,
                          audio::AmbisonicFormat.SN3D, 4, bed_t, bed_sn);
            let cs2 = audio::ambisonic_convert(pctx,
                          audio::AmbisonicFormat.SN3D,
                          audio::AmbisonicFormat.N3D, 4, bed_sn, bed_bk);
            var md: f64 = 0.0;
            var ci: i64 = 0;
            while ci < 4096 {
                var dd = bed_t[ci] - bed_bk[ci];
                if dd < 0.0 { dd = -dd; }
                if dd > md { md = dd; }
                ci += 1;
            }
            if cs1 == audio::Status.Ok && cs2 == audio::Status.Ok
                    && md < 0.0001 {
                bed_fmt = 1;
                print("audio: bed fmt ok - N3D<->SN3D round-trip maxdiff=",
                      md);
            } else {
                bed_fmt = 2;
                print("WARN: bed fmt round-trip failed - maxdiff=", md);
            }
        }
        // The bake (R-AUDIO-7): probes over the room, a small
        // reflections layer, the hash triple (scene image + the room's
        // material table + the bake settings), an in-memory save/load
        // round-trip through the versioned container, and the attach.
        let gbatch = audio::probe_batch_create(pctx);
        if gbatch != 0 {
            probe_n = audio::probe_generate(gbatch, ascene,
                            vec3<f32> { -6.0, 0.0, -6.0 },
                            vec3<f32> { 6.0, 3.0, 6.0 }, 4.0, 1.5);
            if probe_n > 0 {
                audio::probe_commit(gbatch);
                let refl_p = audio::ReflectionsBakeParams {
                    simulated_duration: 0.5, saved_duration: 0.25,
                    num_rays: 16, num_diffuse_samples: 0, num_bounces: 1,
                    bake_batch_size: 2, .. };
                let path_p = audio::PathBakeParams { .. };
                let bst = audio::bake_reflections(gbatch, ascene, refl_p);
                if bst == audio::Status.Ok
                        && audio::bake_progress(gbatch) == 1.0 {
                    // The material hash covers the room's whole table
                    // (box order: floor, 4 walls, 2 partition segments).
                    var mats: f32[>..] = [];
                    push_material(mats, mat_floor_ac);
                    push_material(mats, mat_wall_ac);
                    push_material(mats, mat_wall_ac);
                    push_material(mats, mat_wall_ac);
                    push_material(mats, mat_wall_ac);
                    push_material(mats, mat_part_ac);
                    push_material(mats, mat_part_ac);
                    let hs = audio::BakeHashes {
                        scene: audio::bake_hash_scene(),
                        material: audio::bake_hash_materials(mats),
                        settings: audio::bake_hash_settings(refl_p, path_p),
                    };
                    // The growable blob: 4 MiB start, double on a
                    // BufferTooSmall refusal (there is no size-query
                    // API — bake_save reports 0).
                    var blob: u8[>..] = [];
                    blob.resize(4 * 1024 * 1024, 0);
                    var n = audio::bake_save_hashes(gbatch, hs, blob[..]);
                    var tries: i64 = 0;
                    while n == 0 && tries < 8 {
                        blob.resize(blob.len * 2, 0);
                        n = audio::bake_save_hashes(gbatch, hs, blob[..]);
                        tries += 1;
                    }
                    if n > 0 {
                        lbatch = audio::bake_load(pctx, blob[0..n as i64]);
                    }
                    if lbatch != 0 {
                        audio::sim_add_baked(sim, lbatch);
                        stale_flag = audio::bake_is_stale(lbatch, hs);
                        bake_state = 1;
                        print("audio: bake ok - probes=", probe_n,
                              " - blob=", n, " B - attached - stale=",
                              if stale_flag { "yes" } else { "no" });
                    } else {
                        print("WARN: bake_load failed - runtime reverb only");
                        bake_state = 2;
                    }
                } else {
                    print("WARN: bake_reflections failed - runtime reverb only");
                    bake_state = 2;
                }
            } else {
                print("WARN: probe_generate failed - runtime reverb only");
                bake_state = 2;
            }
            audio::probe_destroy(gbatch);
        } else {
            print("WARN: probe_batch_create failed - runtime reverb only");
            bake_state = 2;
        }
    } else {
        print("audio: propagation off - no phonon context (engine-pan",
              " hook; audible core only - R-AUDIO-13)");
    }

    // --- render setup: the room's flat-color boxes (04_physics's
    // pattern — one unit-cube mesh, scaled draws; no readback/goldens:
    // the CI gate is the headless run + the AUDIO_SUMMARY line). -----
    var sw: i32 = 0;
    var sh: i32 = 0;
    var rendered = false;
    var rp = render::RenderPass { handle: 0, error: [] };
    var pipe = render::Pipeline { handle: 0, uniform_size: 0, error: [] };
    var cube_mesh = default<assets::GpuMesh>();
    var fbh: u64[>..] = [];
    var frame48: f32[48] = [0.0; 48];
    var tex5: u64[>..] = [0, 0, 0, 0, 0];
    var samp5: u64[>..] = [0, 0, 0, 0, 0];
    // The zero-light block (194's invariant: output = emissive exactly
    // — the flat colors ARE the lighting).
    let ident: vec4<f64>[4] = [vec4<f64> { 1.0, 0.0, 0.0, 0.0 },
                               vec4<f64> { 0.0, 1.0, 0.0, 0.0 },
                               vec4<f64> { 0.0, 0.0, 1.0, 0.0 },
                               vec4<f64> { 0.0, 0.0, 0.0, 1.0 }];
    let lights = scene::light_list_build(ident, 8);
    let mat_floor = mat_color(0.35, 0.35, 0.38);
    let mat_wall  = mat_color(0.55, 0.52, 0.48);
    let mat_part  = mat_color(0.78, 0.47, 0.16);
    // The source markers (what you hear, what you see — the one-shot's
    // red cube sits behind the partition; the bed's green on this side).
    let mat_shot = mat_color(0.85, 0.25, 0.20);
    let mat_amb  = mat_color(0.30, 0.75, 0.35);

    var sc = engine::swapchain();
    var d = engine::device();
    if sc.handle != 0 && d.handle != 0 {
        let info = render::info(sc);
        sw = info.width;
        sh = info.height;
        print("swapchain: ", sw, "x", sh, " - ", info.image_count,
              " images - fmt ", info.format);

        let cverts = cube_verts();
        let cidx: u32[36] = [
            0, 1, 2, 0, 2, 3, 4, 5, 6, 4, 6, 7,
            8, 9, 10, 8, 10, 11, 12, 13, 14, 12, 14, 15,
            16, 17, 18, 16, 18, 19, 20, 21, 22, 20, 22, 23,
        ];
        cube_mesh = assets::mesh_upload(d.handle, cverts, 24, cidx, 36);
        if cube_mesh.handle == 0 || !assets::mesh_wait(cube_mesh) {
            print("WARN: cube mesh upload failed: ", assets::last_error());
        }

        rp = render::render_pass_create(d, info.format, 126);
        pipe = render::mesh_pipeline_lights(d, rp);
        var i: i32 = 0;
        while i < info.image_count {
            var fb = render::framebuffer_create(d, rp, sc, i);
            if fb.handle != 0 { fbh.push(fb.handle); }
            i = i + 1;
        }
        rendered = cube_mesh.handle != 0 && rp.handle != 0
                && pipe.handle != 0 && fbh.len == info.image_count;
        if !rendered { print("render setup failed - loop runs window-only"); }
    } else {
        print("no swapchain (no Vulkan runtime?) - window-only mode");
    }

    // Windowless runs must fail loudly (the CI gate must not pass on a
    // stale artifact, 04_physics's rule); windowed runs degrade like
    // 00/01/02/03 (the audio demo's point survives window-only).
    if !rendered && (engine::headless() || w.handle == 0) {
        print("FATAL: render setup failed in windowless mode");
        engine::shutdown();
        exit(1);
    }
    // The cap: headless runs (the CI smoke) and windowless runs
    // terminate; a windowed run stays uncapped (the X button closes it).
    var capped = engine::headless() || w.handle == 0;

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
    var sent_gain: f32 = gain;    // the last value posted
    // The starting level lands on the ring (post-only; applied on the
    // next callback — the summary's readback sees it).
    audio::device_set_master_gain(dev, gain);
    var out_binaural = true;

    // --- run: events -> input -> camera -> listener -> audio -> draw --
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
                            if kk.key == KEY_R {
                                if prop && rev != 0 {
                                    rev_rms = reverb_drive(dev, rev, sim,
                                                           ssrc_shot, cam, f);
                                } else {
                                    print("reverb: unavailable (propagation",
                                          " off - R-AUDIO-13)");
                                }
                            }
                            if kk.key == KEY_N {
                                if prop && rev_bed != 0 {
                                    bed_on = !bed_on;
                                    if bed_on {
                                        // A fresh session: reset the
                                        // running phase + the cumulative
                                        // energy (the readout restarts).
                                        bed_samples = 0;
                                        bed_frames = 0;
                                        bed_l = 0.0;
                                        bed_r = 0.0;
                                    }
                                    print("trace: bed ",
                                          if bed_on { "on" } else { "off" },
                                          " (frame=", f, ")");
                                } else {
                                    print("bed: unavailable (propagation",
                                          " off - R-AUDIO-13)");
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

        // --- the propagation tick (10 Hz): the sim listener rides the
        // camera, the direct pass runs on the GAME thread (never the
        // audio callback — phonon's rule with occlusion enabled), the
        // occlusion readouts scale the audible source gains (R-AUDIO-15's
        // game-side trick: eff = floor + (1 - floor) * occ — the floor
        // keeps occluded sources faint, not silent; the audible path
        // carries no low-pass, R-AUDIO-13; distance attenuation stays
        // in eng_spatial's max_distance — phonon's distance_attenuation /
        // air_absorption are NOT applied here (they would double it)). -
        if prop && f % PROP_EVERY == 0 {
            audio::set_listener(sim, sim_listener_of(cam));
            audio::sim_commit(sim);
            audio::sim_run_direct(sim);
            occ_shot = audio::direct_outputs(sim, ssrc_shot).occlusion;
            occ_amb = audio::direct_outputs(sim, ssrc_amb).occlusion;
            var st_s = audio::AudioSourceState {
                pos: SHOT_POS,
                gain: OCCL_FLOOR + (1.0 - OCCL_FLOOR) * occ_shot,
                max_distance: 24.0, .. };
            audio::source_set(src_shot, st_s);
            var st_a = audio::AudioSourceState {
                pos: AMB_POS,
                gain: OCCL_FLOOR + (1.0 - OCCL_FLOOR) * occ_amb,
                max_distance: 40.0, .. };
            audio::source_set(src_amb, st_a);
            if dbg && f % 60 == 0 {
                print("trace: frame=", f, " occ_shot=", occ_shot,
                      " occ_amb=", occ_amb);
            }
        }
        // The headless reverb drive (the windowed R key's scripted
        // twin — the CI smoke exercises the whole CPU reverb path).
        if engine::headless() && prop && rev != 0 && f == REVERB_FRAME {
            rev_rms = reverb_drive(dev, rev, sim, ssrc_shot, cam, f);
        }
        // The headless bed start (the windowed N key's scripted twin —
        // the bed runs from here to the summary; the camera is input-free
        // so the cumulative L/R readout is deterministic).
        if engine::headless() && prop && rev_bed != 0 && f == BED_FRAME {
            bed_on = true;
        }

        // --- the ambisonic bed (c3): while on, synthesize N3D blocks,
        // decode them against the listener's basis (the camera), play
        // them on PCM lane 0 and accumulate the L/R energy — the
        // basis-rotation readout (an emitter on the listener's right
        // reads dom=r; a 180° turn migrates it to dom=l). Windowed, the
        // queue depth paces the blocks (the device clock, not the frame
        // rate); headless takes exactly one per frame so the readout is
        // deterministic. Runs on the GAME thread (the same threading as
        // the reverb drive — the decode effect is applied here only; the
        // worker never touches the bed's handle). -------------------------
        if bed_on && prop && rev_bed != 0 {
            var blocks: i64 = 0;
            while blocks < (if engine::headless() { 1 } else { 4 })
                    && (engine::headless()
                        || audio::device_pcm_queued(dev, LANE_BED)
                           < BED_QUEUE) {
                var bed: f32[4096] = [0.0; 4096];
                bed_block(bed, bed_samples);
                var bed_out: f32[2048] = [0.0; 2048];
                let bst = audio::reverb_decode_ex(rev_bed, bed, bed_out,
                                                  listener_orient(cam));
                if bst == audio::Status.Ok {
                    var bi: i64 = 0;
                    while bi < BED_SAMPLES {
                        bed_l += bed_out[bi] * bed_out[bi];
                        bed_r += bed_out[BED_SAMPLES + bi]
                                 * bed_out[BED_SAMPLES + bi];
                        bi += 1;
                    }
                    audio::device_push_pcm(dev, LANE_BED, bed_out);
                    bed_samples = bed_samples + BED_SAMPLES;
                    bed_frames = bed_frames + 1;
                } else if dbg {
                    print("trace: bed decode failed (frame=", f, ")");
                }
                blocks += 1;
            }
            if dbg && f % 60 == 0 && bed_frames > 0 {
                let bn = (bed_frames * BED_SAMPLES) as f64;
                print("trace: frame=", f, " bed_l=", sqrt(bed_l / bn),
                      " bed_r=", sqrt(bed_r / bn));
            }
        }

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
                gain = gain + vol_delta;
                if gain < 0.0 { gain = 0.0; }
                if gain > 1.0 { gain = 1.0; }
            }
            // One frame's ramp is under the step: compare with what was
            // last sent, and always land the end stops.
            if gain != sent_gain
                    && ((gain - sent_gain) * (gain - sent_gain) > 0.0001
                        || gain == 0.0 || gain == 1.0) {
                if audio::device_set_master_gain(dev, gain) {
                    sent_gain = gain;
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

        // The summary (the headless CI gate's line — the device
        // counters ride the run; the propagation fields are
        // deterministic: the sim/bake/reverb are single-threaded and
        // the spawn is input-free).
        if f == SUMMARY_FRAME {
            let ms = audio::mixer_state(dev);
            // The bed readout (the cumulative L/R energy; dom is the
            // 5%-margin dominance — the basis-rotation signal).
            let bed_n = (bed_frames * BED_SAMPLES) as f64;
            let bed_lr = if bed_n > 0.0 { sqrt(bed_l / bed_n) } else { 0.0 };
            let bed_rr = if bed_n > 0.0 { sqrt(bed_r / bed_n) } else { 0.0 };
            let bed_dom = if bed_frames == 0 { "na" }
                          else if bed_rr > bed_lr * 1.05 { "r" }
                          else if bed_lr > bed_rr * 1.05 { "l" } else { "even" };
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
                  " shots=", shots_fired,
                  " prop=", if prop { "on" } else { "off" },
                  " occ_shot=", occ_shot,
                  " occ_amb=", occ_amb,
                  " bake=", if !prop { "skip" }
                            else if bake_state == 1 { "ok" } else { "fail" },
                  " probes=", probe_n,
                  " rev_rms=", rev_rms,
                  " stale=", if bake_state != 1 { "na" }
                             else if stale_flag { "yes" } else { "no" },
                  " bed=", if bed_on { "on" } else { "off" },
                  " bed_l=", bed_lr,
                  " bed_r=", bed_rr,
                  " dom=", bed_dom,
                  " fmt=", if !prop { "skip" }
                           else if bed_fmt == 1 { "ok" } else { "fail" });
        }

        // The draw: the room's boxes + the source markers.
        if rendered {
            let idx = engine::frame_image_index();
            if idx >= 0 && idx < fbh.len {
                var fb = render::Framebuffer {
                    handle: fbh[idx as i32], error: [],
                };
                render::begin_pass(sc, rp, fb, 0, 0, sc.width as u32,
                                   sc.height as u32, 0.0, 0.0, 0.0, 1.0);
                render::pipeline_new_frame(pipe);
                // The frame block (the 48-float layout): view, proj,
                // zero lights, the camera position, no fog.
                let view = camera::view(cam);
                let proj = camera::projection(cam,
                              (sw as f64) / (sh as f64));
                let vf = mat4_f32(view);
                let pf = mat4_f32(proj);
                var k: i64 = 0;
                while k < 16 {
                    frame48[k] = vf[k];
                    frame48[k + 16] = pf[k];
                    k += 1;
                }
                frame48[40] = cam.pos.x as f32;
                frame48[41] = cam.pos.y as f32;
                frame48[42] = cam.pos.z as f32;
                // The room: floor, 4 walls, 2 partition segments.
                draw_box(sc, pipe, cube_mesh.handle,
                         vec3<f64> { 0.0, -0.25, 0.0 },
                         vec3<f64> { 6.2, 0.25, 6.2 }, mat_floor,
                         frame48, tex5, samp5, lights);
                draw_box(sc, pipe, cube_mesh.handle,
                         vec3<f64> { 0.0, 1.5, -6.0 },
                         vec3<f64> { 6.1, 1.5, WALL_T as f64 }, mat_wall,
                         frame48, tex5, samp5, lights);
                draw_box(sc, pipe, cube_mesh.handle,
                         vec3<f64> { 0.0, 1.5, 6.0 },
                         vec3<f64> { 6.1, 1.5, WALL_T as f64 }, mat_wall,
                         frame48, tex5, samp5, lights);
                draw_box(sc, pipe, cube_mesh.handle,
                         vec3<f64> { -6.0, 1.5, 0.0 },
                         vec3<f64> { WALL_T as f64, 1.5, 6.1 }, mat_wall,
                         frame48, tex5, samp5, lights);
                draw_box(sc, pipe, cube_mesh.handle,
                         vec3<f64> { 6.0, 1.5, 0.0 },
                         vec3<f64> { WALL_T as f64, 1.5, 6.1 }, mat_wall,
                         frame48, tex5, samp5, lights);
                draw_box(sc, pipe, cube_mesh.handle,
                         vec3<f64> { -1.0, 1.5, -2.75 },
                         vec3<f64> { PART_T as f64, 1.5, 3.25 }, mat_part,
                         frame48, tex5, samp5, lights);
                draw_box(sc, pipe, cube_mesh.handle,
                         vec3<f64> { -1.0, 1.5, 4.25 },
                         vec3<f64> { PART_T as f64, 1.5, 1.75 }, mat_part,
                         frame48, tex5, samp5, lights);
                // The source markers (0.3 m cubes at the emitters).
                draw_box(sc, pipe, cube_mesh.handle,
                         vec3<f64> { SHOT_POS.x as f64, SHOT_POS.y as f64,
                                     SHOT_POS.z as f64 },
                         vec3<f64> { 0.3, 0.3, 0.3 }, mat_shot,
                         frame48, tex5, samp5, lights);
                draw_box(sc, pipe, cube_mesh.handle,
                         vec3<f64> { AMB_POS.x as f64, AMB_POS.y as f64,
                                     AMB_POS.z as f64 },
                         vec3<f64> { 0.3, 0.3, 0.3 }, mat_amb,
                         frame48, tex5, samp5, lights);
                render::end_pass(sc);
            }
        }
    } };

    // --- teardown: the render objects first, then the phonon objects
    // on the shared context (the reverb drive + the bed's decode handle
    // + the loaded bake batch — the
    // scene + sim ride the context: there is no sim_destroy and the
    // device owns the context, so they die at process exit), then the
    // device (the worker stops; the voices go with it), the clips (no
    // voice can reference them), the sources + entities, the listener,
    // the engine. ----------------------------------------------------------
    // Land in-flight frames first: destroying objects the GPU still uses
    // is a driver timeout on the Windows AMD stack.
    if fbh.len > 0 && render::wait_idle(sc, 1000000000) != 0 {
        print("WARN: teardown wait_idle: ", render::last_error());
    }
    var i: i64 = 0;
    while i < fbh.len {
        var fb = render::Framebuffer { handle: fbh[i], error: [] };
        render::framebuffer_destroy(fb);
        i += 1;
    }
    if cube_mesh.handle != 0 { assets::mesh_destroy(cube_mesh); }
    render::pipeline_destroy(pipe);
    render::render_pass_destroy(rp);
    if prop {
        if rev != 0 { audio::reverb_destroy(rev); }
        if rev_bed != 0 { audio::reverb_destroy(rev_bed); }
        if lbatch != 0 { audio::probe_destroy(lbatch); }
    }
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