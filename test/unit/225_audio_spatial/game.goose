// M9-T3 unit: the audio spatial + device playback surface above the
// native eng_spatial core and eng_audio_device (R-AUDIO-2/3/4/10/11,
// ADR-15) — the registry + generation contract, the source-state mirror
// through the 68-byte native struct (the u8 tail + padding), listener
// transforms + camera binding, the output-mode enum, and (E–G) the
// device seam. A–D are pure state; E–G run on the silent null backend
// and are post-side/query-side ONLY — no worker waits, no sleeps, no
// timing-dependent output (the worker-gated event CONTENT is never
// asserted; the numeric goldens live native-side, in
// test/native/test_audio_spatial.c / test_audio_device.c). This pins
// the GOOSE surface:
//   A. registry: bind/for/release, idempotent re-bind, invalid + stale
//      entities fail safe (0), slot recycling, the 32-source cap.
//   B. source state: fresh defaults == descriptor defaults, full-replace
//      round-trip (mode/enabled u8 fields included), native
//      sanitization, dead/foreign handles refused + zero-filled.
//   C. listener: transform round-trip, camera binding (yaw/pitch ->
//      forward/up, velocity preserved), destroy clears the active slot.
//   D. output mode: default Binaural, round-trip through Stereo.
//   E. device + clips: the silent null backend (no hardware, no
//      phonon), backend identity, the empty-ring anchor (poll -> None
//      before any start), clip load (fixture + refusals).
//   F. playback posts: request tokens, dead device/clip refusals, the
//      looping path, stop_voice, the spatial attach, re-bind clip
//      preservation, and the marker flow (EV_ANIM_MARKER emit ->
//      drain -> trigger_marker) with its no-entry/no-clip/stale/
//      dead-device refusals.
//   G. lifecycle: start/stop idempotence, uninit joining the worker
//      (the clip frees AFTER it — the buffer-outlives-the-voice
//      contract), post-uninit dead-handle refusals.
// Deterministic stdout is compared against expected.txt by
// tools/run_tests.py.
import engine from "../../..";
import engine.audio;
import engine.scene;
import engine.camera;
import std;
import math; // radians
import vec;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

// f32 tolerance for the f64 camera -> f32 spatial-state casts (the
// round-trips themselves are exact: same f32 bits in, same bits out).
fn near(a: f32, b: f32) -> bool {
    var d = a - b;
    if d < 0.0 { d = -d; }
    return d < 1e-5;
}

fn near3(a: vec3<f32>, b: vec3<f32>) -> bool {
    return near(a.x, b.x) && near(a.y, b.y) && near(a.z, b.z);
}

fn main() {
    // --- A. registry + generations (R-AUDIO-2) -------------------------------
    // The native source handles carry no generation (eng_spatial.h: the
    // Goose-side registry owns entity/generation validation), so the
    // registry IS the validation layer — a source lives exactly as long
    // as its entity.
    // Slot recycling: a new entity binds fresh. Native handles carry no
    // generation (a recycled slot re-issues the same handle value), so
    // the contract is entity-mediated: source_for(dead) -> 0, and the
    // recycled source starts from the fresh defaults — proving the old
    // one was destroyed, not just re-reported.
    let e1 = scene::entity_new();
    check("entity_new", e1 != 0);
    let h1 = audio::source_bind(e1, 0);
    check("source_bind", h1 != 0);
    check("source_for", audio::source_for(e1) == h1);
    check("re-bind is idempotent", audio::source_bind(e1, 0) == h1);
    check("bind invalid entity refused", audio::source_bind(0, 0) == 0);
    let e_unused = scene::entity_new();
    check("source_for unbound entity", audio::source_for(e_unused) == 0);

    // Mark e1's source with a distinctive state, so the recycle checks
    // below prove the old source was destroyed.
    var marked = audio::AudioSourceState { .. };
    marked.gain = 0.125;
    marked.min_distance = 7.0;
    check("mark source", audio::source_set(h1, marked));

    // A dead entity fails safe everywhere: source_for -> 0, and the
    // cached handle dies with it (every registry entry point sweeps dead
    // entities first).
    check("entity_delete", scene::entity_delete(e1));
    check("stale entity source_for", audio::source_for(e1) == 0);
    var dead = audio::AudioSourceState { .. };
    check("stale cached handle refused", !audio::source_set(h1, dead));
    var dz = audio::source_get(h1);
    check("stale cached handle zero-filled", !dz.enabled && dz.gain == 0.0);

    let e2 = scene::entity_new();
    let h2 = audio::source_bind(e2, 0);
    check("rebind after entity death", h2 != 0);
    check("recycled source_for", audio::source_for(e2) == h2);
    var fs = audio::source_get(h2);
    check("recycled source fresh",
          fs.enabled && fs.gain == 1.0 && fs.min_distance == 1.0
              && fs.max_distance == 0.0);

    // Release: idempotent, and the handle dies with the entry.
    check("source_release", audio::source_release(e2));
    check("release is idempotent", !audio::source_release(e2));
    check("released source_for", audio::source_for(e2) == 0);
    check("released handle dead", !audio::source_set(h2, dead));

    // The cap: ENG_SPATIAL_MAX_SOURCES = 32 concurrent sources; the 33rd
    // bind is refused until one is freed, and a freed slot recycles.
    var ents: u32[32] = [0; 32];
    var full = true;
    for i in 0..32 {
        ents[i] = scene::entity_new();
        if audio::source_bind(ents[i], 0) == 0 { full = false; }
    }
    check("pool binds 32", full);
    let e33 = scene::entity_new();
    check("33rd bind refused", audio::source_bind(e33, 0) == 0);
    check("free slot for recycle", scene::entity_delete(ents[0]));
    let h33 = audio::source_bind(e33, 0);
    check("bind after free", h33 != 0);
    check("recycled source_for e33", audio::source_for(e33) == h33);
    check("freed entity stale", audio::source_for(ents[0]) == 0);
    check("release e33", audio::source_release(e33));
    for i in 0..32 { audio::source_release(ents[i]); }

    // --- B. source state (R-AUDIO-2) ------------------------------------------
    let e = scene::entity_new();
    let h = audio::source_bind(e, 0);
    check("bind for state", h != 0);

    // A fresh native source matches the descriptor defaults exactly
    // (enabled, 3D, origin, omni, unity gain/pitch, attenuation off —
    // max_distance 0 = full gain until the game sets it).
    var d = audio::source_get(h);
    check("fresh defaults",
          d.enabled && d.mode == audio::MODE_3D
              && d.gain == 1.0 && d.pitch == 1.0
              && d.inner_angle == 0.0 && d.outer_angle == 0.0
              && d.outer_gain == 0.0
              && d.min_distance == 1.0 && d.max_distance == 0.0
              && d.pos.x == 0.0 && d.pos.y == 0.0 && d.pos.z == 0.0
              && d.vel.x == 0.0 && d.vel.y == 0.0 && d.vel.z == 0.0
              && d.fwd.x == 0.0 && d.fwd.y == 0.0 && d.fwd.z == 0.0);

    // Full-replace round-trip — mode/enabled ride the u8 tail of the
    // 68-byte native struct; the Goose mirror pads to match (Goose
    // structs are PACKED, DESIGN §6.2).
    var s = audio::AudioSourceState { .. };
    s.pos = vec3<f32> { 1.5, -2.25, 3.0 };
    s.vel = vec3<f32> { 0.0, 9.5, -0.5 };
    s.fwd = vec3<f32> { 0.0, 0.0, -1.0 };
    s.gain = 0.75;
    s.pitch = 1.25;
    s.inner_angle = 0.3;
    s.outer_angle = 0.9;
    s.outer_gain = 0.25;
    s.min_distance = 2.0;
    s.max_distance = 30.0;
    s.mode = audio::MODE_2D;
    s.enabled = false;
    check("source_set", audio::source_set(h, s));
    var g = audio::source_get(h);
    check("state round-trip",
          near3(g.pos, s.pos) && near3(g.vel, s.vel) && near3(g.fwd, s.fwd)
              && g.gain == 0.75 && g.pitch == 1.25
              && g.inner_angle == 0.3 && g.outer_angle == 0.9
              && g.outer_gain == 0.25
              && g.min_distance == 2.0 && g.max_distance == 30.0);
    check("mode u8 round-trip", g.mode == audio::MODE_2D);
    check("enabled u8 round-trip", !g.enabled);

    // Native sanitization (eng_spatial_source_set): out-of-domain values
    // are clamped into the documented domain on write.
    s.pitch = -1.0;
    audio::source_set(h, s);
    check("pitch <= 0 -> 1.0", audio::source_get(h).pitch == 1.0);
    s.pitch = 1.0;
    s.gain = -2.0;
    audio::source_set(h, s);
    check("gain < 0 -> 0", audio::source_get(h).gain == 0.0);
    s.gain = 1.0;
    s.min_distance = 5.0;
    s.max_distance = 1.0;
    audio::source_set(h, s);
    var gd = audio::source_get(h);
    check("max <= min -> above min", gd.max_distance > gd.min_distance);
    s.min_distance = 1.0;
    s.max_distance = 0.0;
    s.inner_angle = 1.0;
    s.outer_angle = 0.5;
    audio::source_set(h, s);
    var gc = audio::source_get(h);
    check("outer < inner -> clamped", gc.outer_angle == gc.inner_angle);
    s.outer_gain = 2.0;
    audio::source_set(h, s);
    check("outer_gain clamped to 1", audio::source_get(h).outer_gain == 1.0);
    s.mode = 7;
    audio::source_set(h, s);
    check("mode sanitized to 3D", audio::source_get(h).mode == audio::MODE_3D);

    // Dead / foreign / null handles: refused writes, zero-filled reads.
    check("h == 0 set refused", !audio::source_set(0, s));
    var z0 = audio::source_get(0);
    check("h == 0 get zero-filled", !z0.enabled && z0.gain == 0.0);
    check("foreign handle refused", !audio::source_set(12345, s));
    check("entity death", scene::entity_delete(e));
    check("dead source set refused", !audio::source_set(h, s));
    var z = audio::source_get(h);
    check("dead source get zero-filled",
          !z.enabled && z.gain == 0.0 && z.pitch == 0.0);

    // --- C. listener + camera (R-AUDIO-3) -------------------------------------
    let l = audio::listener_create();
    check("listener_create", l != 0);
    check("no active listener", audio::active_listener() == 0);
    check("set_active", audio::listener_set_active(l));
    check("active listener", audio::active_listener() == l);

    // Fresh listener: at the origin looking down -z with +y up (the
    // camera's yaw-0 axes).
    var t = audio::listener_get_transform(l);
    check("fresh listener axes",
          near3(t[0], vec3<f32> { 0.0, 0.0, 0.0 })
              && near3(t[1], vec3<f32> { 0.0, 0.0, -1.0 })
              && near3(t[2], vec3<f32> { 0.0, 1.0, 0.0 })
              && near3(t[3], vec3<f32> { 0.0, 0.0, 0.0 }));

    var pos = vec3<f32> { 1.0, 2.0, 3.0 };
    var fwd = vec3<f32> { 0.0, 0.0, -1.0 };
    var up = vec3<f32> { 0.0, 1.0, 0.0 };
    var vel = vec3<f32> { 0.5, 0.0, -0.25 };
    check("listener_set_transform",
          audio::listener_set_transform(l, pos, fwd, up, vel));
    t = audio::listener_get_transform(l);
    check("transform round-trip",
          near3(t[0], pos) && near3(t[1], fwd)
              && near3(t[2], up) && near3(t[3], vel));

    // Camera binding: pos/forward/up are patched from the camera (yaw 90
    // -> forward -x, up +y), the velocity is preserved (patch semantics —
    // a moving camera keeps its motion).
    var cam = camera::camera_new();
    cam.pos = vec3<f64> { 4.0, 5.0, 6.0 };
    cam.yaw = radians(90.0);
    check("bind_camera", audio::listener_bind_camera(l, cam));
    t = audio::listener_get_transform(l);
    check("camera pos", near3(t[0], vec3<f32> { 4.0, 5.0, 6.0 }));
    check("camera forward -x", near3(t[1], vec3<f32> { -1.0, 0.0, 0.0 }));
    check("camera up +y", near3(t[2], vec3<f32> { 0.0, 1.0, 0.0 }));
    check("velocity preserved", near3(t[3], vel));

    cam.yaw = 0.0;
    cam.pitch = radians(30.0);
    audio::listener_bind_camera(l, cam);
    t = audio::listener_get_transform(l);
    check("pitch 30 forward", near3(t[1], vec3<f32> { 0.0, 0.5, -0.8660254 }));
    check("pitch 30 up", near3(t[2], vec3<f32> { 0.0, 0.8660254, 0.5 }));

    // Destroy clears the active selection; dead listeners refuse writes.
    audio::listener_destroy(l);
    check("destroy clears active", audio::active_listener() == 0);
    check("dead listener set refused",
          !audio::listener_set_transform(l, pos, fwd, up, vel));
    check("dead listener bind refused", !audio::listener_bind_camera(l, cam));

    // --- D. output mode (R-AUDIO-3/4) -----------------------------------------
    check("output default Binaural",
          audio::output_mode() == audio::OutputMode.Binaural);
    audio::set_output_mode(audio::OutputMode.Stereo);
    check("output Stereo", audio::output_mode() == audio::OutputMode.Stereo);
    audio::set_output_mode(audio::OutputMode.Binaural);
    check("output back to Binaural",
          audio::output_mode() == audio::OutputMode.Binaural);

    // --- E. device + clips (silent null backend — no hardware, no phonon) ---------
    // The device seam (M9-T3 c4): everything below is post-side or
    // query-side — deterministic on the null backend, no worker waits,
    // no sleeps, no timing-dependent output (the worker-gated event
    // CONTENT is never asserted; only the empty-ring anchor before any
    // start is).
    let dev = audio::device_init_silent(0, 0);
    check("device_init_silent", dev != 0);
    check("silent backend forced",
          audio::device_backend(dev) == audio::DEVICE_BACKEND_NULL);

    // The deterministic event anchor: nothing has been applied yet, so
    // the event ring is empty and poll reads None (poll never blocks).
    check("poll empty before start",
          audio::poll_event(dev) == audio::DeviceEvent.None);

    // Clips: the committed fixture decodes; bad paths refuse.
    let clip = audio::clip_load("test/fixtures/audio/click.wav", 0, 0);
    check("clip_load fixture", clip != 0);
    check("clip_load bad path",
          audio::clip_load("no/such/file.wav", 0, 0) == 0);
    check("clip_load empty path", audio::clip_load("", 0, 0) == 0);
    check("clip_free dead handle", !audio::clip_free(0));

    // --- F. playback posts (deterministic anchors only) ----------------------------
    // Dead handles refuse on the POSTING side (the clip is resolved
    // here, never on the worker): token 0 / false, no crash.
    check("play dead device",
          audio::play_clip(0, clip, 1.0, 1.0, false, 0) == 0);
    check("play dead clip",
          audio::play_clip(dev, 0, 1.0, 1.0, false, 0) == 0);

    // Posts succeed: the token is the request tag VOICE_PLAYED echoes
    // (never 0), and successive tokens are distinct.
    let tok1 = audio::play_clip(dev, clip, 0.8, 1.0, false, 0);
    check("play_clip token", tok1 != 0);
    let tok2 = audio::play_clip(dev, clip, 1.0, 1.0, true, 0);
    check("play_clip looping token", tok2 != 0 && tok2 != tok1);

    // stop_voice posts (a foreign voice is swallowed worker-side — the
    // post is what this reports); dead device refuses.
    check("stop_voice posts", audio::stop_voice(dev, 12345));
    check("stop_voice dead device", !audio::stop_voice(0, 1));

    // The spatial attach posts; the APPLIED state is worker-gated, so
    // device_spatial_attached is deliberately NOT asserted (the race).
    check("spatial_attach posts", audio::device_spatial_attach(dev));

    // The marker flow: bind an entity to a clip, fire the game-side
    // EV_ANIM_MARKER drain at audio::trigger_marker (the 03_anim
    // pattern — anim stays pure), and the post goes through.
    let me = scene::entity_new();
    let hm = audio::source_bind(me, clip);
    check("marker bind", hm != 0);
    check("event_emit",
          scene::event_emit(scene::EV_ANIM_MARKER, me, 2, 0.5) == 0);
    var markers = scene::event_drain_kind(scene::EV_ANIM_MARKER);
    check("drain marker",
          markers.len == 1 && markers[0].entity == me && markers[0].tag == 2);
    check("trigger_marker posts", audio::trigger_marker(dev, me));

    // Re-bind with clip 0 preserves the entry's clip (source_bind's
    // documented contract — a generic re-bind path can't forget it).
    check("re-bind preserves clip", audio::source_bind(me, 0) == hm);
    check("trigger_marker after re-bind", audio::trigger_marker(dev, me));

    // The refusals: no entry, no clip, dead device, dead entity.
    let e_unbound = scene::entity_new();
    check("trigger_marker no entry", !audio::trigger_marker(dev, e_unbound));
    let e_noclip = scene::entity_new();
    check("bind clipless", audio::source_bind(e_noclip, 0) != 0);
    check("trigger_marker no clip", !audio::trigger_marker(dev, e_noclip));
    check("trigger_marker dead device", !audio::trigger_marker(0, me));
    check("delete marker entity", scene::entity_delete(me));
    check("trigger_marker stale entity", !audio::trigger_marker(dev, me));
    // The sweep killed the stale entry's source with the entity — the
    // entity-mediated contract (section A) holds for the clip entry.
    var zst = audio::AudioSourceState { .. };
    check("stale marker source dead", !audio::source_set(hm, zst));

    // --- G. lifecycle: start/stop idempotence, uninit, dead-handle refusals ---------
    // Start is idempotent (a running device re-starts OK). From here
    // the worker applies the queued posts — the clip is still alive,
    // so the buffer-outlives-the-voice contract holds. Nothing is
    // asserted about what the worker does (that's the race); the posts
    // themselves were proven above.
    check("device_start", audio::device_start(dev));
    check("device_start idempotent", audio::device_start(dev));
    check("device_stop", audio::device_stop(dev));
    check("device_stop idempotent", audio::device_stop(dev));

    // uninit joins the audio worker ("after this returns, no callback
    // runs again" — eng_audio_device.c): the clip buffer can never be
    // read again, so THIS is where it frees safely.
    audio::device_uninit(dev);
    check("clip_free after uninit", audio::clip_free(clip));

    // Dead-handle refusals everywhere (post-side, deterministic).
    check("start dead device", !audio::device_start(dev));
    check("stop dead device", !audio::device_stop(dev));
    // C's contract: a dead handle reads 0 — neither REAL nor NULL.
    check("backend dead device", audio::device_backend(dev) == 0);
    check("play dead device after uninit",
          audio::play_clip(dev, clip, 1.0, 1.0, false, 0) == 0);
    check("stop_voice dead after uninit", !audio::stop_voice(dev, 1));
    check("poll dead device",
          audio::poll_event(dev) == audio::DeviceEvent.None);
    check("spatial_attach dead device", !audio::device_spatial_attach(dev));
    audio::device_uninit(dev);  // idempotent for dead handles — no crash

    print("spatial ok");
}
