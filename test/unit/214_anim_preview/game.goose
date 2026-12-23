// M6-T15 unit: the animation preview panel's backend — the
// enumeration API (clip_count/clip_name/clip_skeleton/skeleton_name +
// the playback getters) and the panel's evaluation contract:
// scrubbing the playhead (playback_seek) yields the pose_at reference
// BIT-EXACTLY (the panel previews through playback_pose — the same
// evaluation the reference path uses, so the two can never drift),
// and the transport controls (play/pause/stop/speed/loop) move the
// playback state the panel's widgets read.
// Pure CPU — anim.glb (the Walk ground truth from
// tools/gen_anim_fixtures.py), embedded like 155_playback.
import engine from "../../..";
import engine.anim;
import engine.assets;

const ANIM: const u8[:] = embed_file("../../../test/fixtures/gltf/anim.glb");

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

fn eq(a: u8[:], b: const u8[:]) -> bool {
    if a.len != b.len { return false; }
    for i in 0..a.len {
        if a[i] != b[i] { return false; }
    }
    return true;
}

// f32 compare with slack (the panel's readouts are display-only; the
// playhead math itself is pinned bit-exact where it matters).
fn near(a: f32, b: f32) -> bool {
    let d = a - b;
    if d < 0.0 { return -d < 1e-6; }
    return d < 1e-6;
}

fn main() {
    var doc = assets::gltf_load_mem(ANIM);
    check("load anim.glb", doc.handle != 0);

    // --- the enumeration backend (the panel's combos + filters) ----------
    check("skeleton count 0", anim::skeleton_live_count() == 0);
    var skel = anim::skeleton_load(doc, 0);
    check("skeleton_load", skel != 0);
    check("skeleton count 1", anim::skeleton_live_count() == 1);
    check("skeleton name", eq(anim::skeleton_name(skel), "Rig"));
    check("clip count 0", anim::clip_count() == 0);
    var walk = anim::clip_load(doc, 0, skel);
    check("clip_load", walk != 0);
    check("clip count 1", anim::clip_count() == 1);
    check("clip name", eq(anim::clip_name(walk), "Walk"));
    check("clip skeleton", anim::clip_skeleton(walk) == skel);
    check("clip duration", anim::clip_duration(walk) == 2.0);

    // The invalid-handle edges (the panel's guards' other half).
    check("clip_name(0) empty", anim::clip_name(0).len == 0);
    check("clip_skeleton(0) zero", anim::clip_skeleton(0) == 0);
    check("skeleton_name(0) empty", anim::skeleton_name(0).len == 0);
    check("playback_speed(0) zero", anim::playback_speed(0) == 0.0);
    check("playback_loop(0) once",
          anim::playback_loop(0) == anim::LOOP_ONCE);
    check("playback_state(0) -1", anim::playback_state(0) == -1);

    // --- the scrub contract: seek -> pose == pose_at (bit-exact) ----------
    var pb = anim::playback_new(skel, walk);
    check("playback_new", pb != 0);
    check("playback defaults",
          anim::playback_state(pb) == anim::PLAYBACK_STOPPED
          && anim::playback_time(pb) == 0.0
          && anim::playback_speed(pb) == 1.0
          && anim::playback_loop(pb) == anim::LOOP_ONCE);
    // The panel's timeline scrub lands on these times (keyframe-exact,
    // mid-track, and the range ends); playback_pose must equal the
    // pose_at reference float-for-float at every one.
    var ts: f32[6] = [0.0, 0.37, 0.5, 1.0, 1.618, 2.0];
    var ti: i64    = 0;
    while ti < 6 {
        let t = ts[ti];
        check("seek ok", anim::playback_seek(pb, t));
        let a = anim::playback_pose(pb);
        let b = anim::pose_at(skel, walk, t);
        check("pose length", a.len == 50 && b.len == 50);
        var same = a.len == b.len;
        var j: i64 = 0;
        while j < a.len {
            if a[j] != b[j] { same = false; break; }
            j += 1;
        }
        check("scrub pose == pose_at", same);
        check("playhead at t", near(anim::playback_time(pb), t));
        ti += 1;
    }
    // The seek clamps into the range (the panel's drag never leaves it).
    anim::playback_seek(pb, 99.0);
    check("seek clamps high", near(anim::playback_time(pb), 2.0));
    anim::playback_seek(pb, -5.0);
    check("seek clamps low", anim::playback_time(pb) == 0.0);

    // --- the controls move the playback state ------------------------------
    check("play", anim::playback_play(pb));
    check("state playing",
          anim::playback_state(pb) == anim::PLAYBACK_PLAYING);
    check("advance", anim::playback_advance(pb, 0.5) >= 0);
    check("time advanced", near(anim::playback_time(pb), 0.5));
    check("pause", anim::playback_pause(pb));
    check("state paused",
          anim::playback_state(pb) == anim::PLAYBACK_PAUSED);
    anim::playback_advance(pb, 0.5);
    check("time held", near(anim::playback_time(pb), 0.5));
    // Resume, then the speed multiplier scales the advance (2.0 x 0.25
    // = +0.5 on top of the held 0.5).
    check("resume", anim::playback_play(pb));
    check("set speed", anim::playback_set_speed(pb, 2.0));
    check("speed getter", anim::playback_speed(pb) == 2.0);
    anim::playback_advance(pb, 0.25);
    check("speed applied", near(anim::playback_time(pb), 1.0));
    check("set loop", anim::playback_set_loop(pb, anim::LOOP_WRAP));
    check("loop getter", anim::playback_loop(pb) == anim::LOOP_WRAP);
    check("stop", anim::playback_stop(pb));
    check("state stopped",
          anim::playback_state(pb) == anim::PLAYBACK_STOPPED);
    check("playhead rewound", anim::playback_time(pb) == 0.0);

    print("OK anim preview backend");
}
