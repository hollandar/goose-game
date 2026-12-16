// M3-T3 unit: clip playback & CPU pose evaluation (R-ANIM-3, R-ANIM-7).
// Pure CPU — anim.glb (the Walk clip ground truth from
// tools/gen_anim_fixtures.py) and cubic.glb (hand-computable
// CUBICSPLINE channels) embedded via embed_file. Covers:
//   - pose_at sampling at keyframe times is bit-exact; mid-track
//     interpolation vs hand-computed references (lerp/slerp/STEP);
//   - CUBICSPLINE hermite per glTF Appendix C.5: cubic.glb's ramp
//     pins the t_d-scaled tangent formula (x(0.5) == 0.5; dropping
//     t_d would give 0.40625), and its zero-tangent rotation is the
//     smoothstep-blend (lerp at the midpoint) 22.5deg-about-Y
//     quaternion at t=0.5;
//   - the playback state machine: play/pause/stop, speed (incl.
//     reverse), loop modes (once/wrap/ping-pong), start/end range,
//     seek, slot reuse;
//   - markers: fired once per crossing at various speeds, in time
//     order, per-playback; the (a, b]/[b, a) segment convention
//     (range-start markers never fire forward; range-end markers do).
import engine from "../../..";
import engine.anim;
import engine.assets;
import std;
import math;

// (embed_file paths are relative to this file's directory.)
const ANIM:  const u8[:] = embed_file("../../../test/fixtures/gltf/anim.glb");
const CUBIC: const u8[:] = embed_file("../../../test/fixtures/gltf/cubic.glb");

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

// f32 compare with slack (the fixtures' rotation quaternion uses a
// rounded sin/cos 45deg; everything else is exact in binary).
fn near(a: f32, b: f32) -> bool {
    let d = a - b;
    if d < 0.0 { return -d < 1e-6; }
    return d < 1e-6;
}

fn near3(a: f32[:], at: i64, x: f32, y: f32, z: f32) -> bool {
    return near(a[at], x) && near(a[at + 1], y) && near(a[at + 2], z);
}

fn contains(hay: const u8[:], needle: const u8[:]) -> bool {
    if needle.len > hay.len { return false; }
    for i in 0..hay.len - needle.len + 1 {
        var hit = true;
        for k in 0..needle.len {
            if hay[i + k] != needle[k] { hit = false; break; }
        }
        if hit { return true; }
    }
    return false;
}

// Walk pose slots (anim.glb, all-identity bind): joint j occupies
// pose[j*10 .. +10] = {t:3, q:4 (x,y,z,w), s:3}.
const J_HIP:   i64 = 0;
const J_SPINE: i64 = 1;
const J_HEAD:  i64 = 2;

// The Walk clip's Head keys are identity -> ~90deg about Y (the
// fixture rounds sin/cos 45 to 0.7071068). Halfway (t=0.5) the slerp
// is ~45deg about Y: (0, sin 22.5, 0, cos 22.5).
const Q_45Y_X: f32 = 0.0;
const Q_45Y_Y: f32 = 0.3826834;
const Q_45Y_W: f32 = 0.9238795;

fn main() {
    var doc = assets::gltf_load_mem(ANIM);
    check("load anim.glb", doc.handle != 0);
    var skel = anim::skeleton_load(doc, 0);
    check("skeleton", skel != 0);

    // --- pose_at: exactness at keyframe times -----------------------------
    var walk = anim::clip_load(doc, 0, skel);
    check("clip", walk != 0);
    check("duration", anim::clip_duration(walk) == 2.0);

    // t = 0: every track holds its first key — the bind pose, bit-exact.
    var p = anim::pose_at(skel, walk, 0.0);
    check("pose t=0", p.len == 50
        && near3(p, J_SPINE * 10, 0.0, 0.0, 0.0)
        && near(p[J_SPINE * 10 + 3], 0.0) && near(p[J_HEAD * 10 + 6], 1.0)
        && near3(p, J_HIP * 10 + 7, 1.0, 1.0, 1.0));
    // t = 0.5: the Spine track's middle key — exact (0, 1, 0).
    p = anim::pose_at(skel, walk, 0.5);
    check("pose t=0.5 spine key", near3(p, J_SPINE * 10, 0.0, 1.0, 0.0));
    // Head halfway through the 90deg Y rotation: ~45deg Y.
    check("pose t=0.5 head slerp",
        near(p[J_HEAD * 10 + 4], Q_45Y_Y) && near(p[J_HEAD * 10 + 6], Q_45Y_W));
    // t = 1.0: Spine back to the origin key; Head at its last key.
    p = anim::pose_at(skel, walk, 1.0);
    check("pose t=1.0 keys", near3(p, J_SPINE * 10, 0.0, 0.0, 0.0));
    // t = 2.0: the STEP scale track's last key — exact (2, 2, 2).
    p = anim::pose_at(skel, walk, 2.0);
    check("pose t=2.0 step scale", near3(p, J_HIP * 10 + 7, 2.0, 2.0, 2.0));
    // Just before the STEP key: the first key holds.
    p = anim::pose_at(skel, walk, 1.999);
    check("pose step hold", near3(p, J_HIP * 10 + 7, 1.0, 1.0, 1.0));

    // --- pose_at: mid-track interpolation vs hand-computed references -----
    // Spine LINEAR (0,0,0)->(0,1,0) over [0, 0.5]: y = 2t.
    p = anim::pose_at(skel, walk, 0.25);
    check("spine lerp mid", near3(p, J_SPINE * 10, 0.0, 0.5, 0.0));
    p = anim::pose_at(skel, walk, 0.75);
    check("spine lerp mid2", near3(p, J_SPINE * 10, 0.0, 0.5, 0.0));
    // Clamping: before 0 is the bind pose, after the duration is the
    // end pose (Spine home, Head 90deg Y, Hip scale 2).
    p = anim::pose_at(skel, walk, -5.0);
    check("clamp low", near3(p, J_SPINE * 10, 0.0, 0.0, 0.0)
        && near(p[J_HEAD * 10 + 6], 1.0));
    p = anim::pose_at(skel, walk, 99.0);
    check("clamp high", near3(p, J_SPINE * 10, 0.0, 0.0, 0.0)
        && near(p[J_HEAD * 10 + 4], 0.7071068)
        && near3(p, J_HIP * 10 + 7, 2.0, 2.0, 2.0));

    // --- CUBICSPLINE (cubic.glb) ------------------------------------------
    var cdoc = assets::gltf_load_mem(CUBIC);
    check("load cubic.glb", cdoc.handle != 0);
    var cskel = anim::skeleton_load(cdoc, 0);
    var cubic = anim::clip_load(cdoc, 0, cskel);
    check("cubic clip", cubic != 0);
    check("cubic meta", anim::clip_track_count(cubic) == 2
        && anim::clip_duration(cubic) == 2.0);
    var ct0 = anim::clip_track(cubic, 0);
    var ct1 = anim::clip_track(cubic, 1);
    check("cubic track meta",
        ct0.joint == J_SPINE && ct0.path == assets::PATH_TRANSLATION
        && ct0.interp == assets::INTERP_CUBICSPLINE
        && ct0.key_count == 2 && ct0.comp == 9
        && ct1.joint == J_HEAD && ct1.path == assets::PATH_ROTATION
        && ct1.interp == assets::INTERP_CUBICSPLINE
        && ct1.key_count == 2 && ct1.comp == 12);

    // Keyframe times: exact (the hold path takes the key's value).
    p = anim::pose_at(cskel, cubic, 0.0);
    check("cubic t=0", near3(p, J_SPINE * 10, 0.0, 0.0, 0.0)
        && near(p[J_HEAD * 10 + 6], 1.0));
    p = anim::pose_at(cskel, cubic, 2.0);
    check("cubic t=2", near3(p, J_SPINE * 10, 2.0, 0.0, 0.0));

    // The ramp x(t) = t pins the t_d-scaled tangent formula (dropping
    // t_d would give x(0.5) = 0.40625, far outside the slack).
    p = anim::pose_at(cskel, cubic, 0.5);
    check("cubic ramp 0.5", near3(p, J_SPINE * 10, 0.5, 0.0, 0.0));
    p = anim::pose_at(cskel, cubic, 1.0);
    check("cubic ramp 1.0", near3(p, J_SPINE * 10, 1.0, 0.0, 0.0));
    p = anim::pose_at(cskel, cubic, 1.5);
    check("cubic ramp 1.5", near3(p, J_SPINE * 10, 1.5, 0.0, 0.0));

    // Zero-tangent rotation: the hermite degenerates to a smoothstep
    // blend (ease-in-out), then normalize. At t=0.5 smoothstep is
    // exactly 0.5, so this is the 22.5deg-about-Y quaternion.
    p = anim::pose_at(cskel, cubic, 0.5);
    check("cubic rot 22.5",
        near(p[J_HEAD * 10 + 3], 0.0)
        && near(p[J_HEAD * 10 + 4], Q_45Y_Y)
        && near(p[J_HEAD * 10 + 6], Q_45Y_W));
    // At t=0.25 vs the hand-computed reference: smoothstep weights
    // (0.84375/0.15625 — NOT the 0.75/0.25 a plain lerp would use),
    // then normalize.
    p = anim::pose_at(cskel, cubic, 0.25);
    let s:  f32 = 0.7071068;
    let tc: f32 = 0.25;
    let sm: f32 = 3.0 * tc * tc - 2.0 * tc * tc * tc; // smoothstep(0.25) = 0.15625
    let vy: f32 = sm * s;
    let vw: f32 = (1.0 - sm) + sm * s;
    let n:  f32 = sqrt(vy * vy + vw * vw);
    check("cubic rot smoothstep ref",
        near(p[J_HEAD * 10 + 4], vy / n) && near(p[J_HEAD * 10 + 6], vw / n));
    // Clamping behaves as for LINEAR tracks.
    p = anim::pose_at(cskel, cubic, -1.0);
    check("cubic clamp low", near3(p, J_SPINE * 10, 0.0, 0.0, 0.0));
    p = anim::pose_at(cskel, cubic, 99.0);
    check("cubic clamp high", near3(p, J_SPINE * 10, 2.0, 0.0, 0.0));

    // --- playback: state machine -------------------------------------------
    var pb = anim::playback_new(skel, walk);
    check("playback new", pb != 0 && anim::playback_valid(pb)
        && anim::playback_state(pb) == anim::PLAYBACK_STOPPED
        && anim::playback_time(pb) == 0.0
        && anim::playback_clip(pb) == walk
        && anim::playback_skeleton(pb) == skel);
    check("play", anim::playback_play(pb)
        && anim::playback_state(pb) == anim::PLAYBACK_PLAYING);
    anim::playback_advance(pb, 0.25);
    anim::playback_advance(pb, 0.25);
    check("advance x2", anim::playback_time(pb) == 0.5);
    // t=0.5 is the Spine track's middle key — the pose holds it exactly.
    p = anim::playback_pose(pb);
    check("playback pose", near3(p, J_SPINE * 10, 0.0, 1.0, 0.0));
    check("pause", anim::playback_pause(pb)
        && anim::playback_state(pb) == anim::PLAYBACK_PAUSED);
    anim::playback_advance(pb, 0.5);
    check("paused holds", anim::playback_time(pb) == 0.5);
    anim::playback_play(pb);
    anim::playback_advance(pb, 0.25);
    check("resume", anim::playback_time(pb) == 0.75);
    check("stop", anim::playback_stop(pb)
        && anim::playback_state(pb) == anim::PLAYBACK_STOPPED
        && anim::playback_time(pb) == 0.0);

    // Speed: 2x, then reverse (clamps at the range start, keeps playing).
    anim::playback_play(pb);
    check("speed 2", anim::playback_set_speed(pb, 2.0));
    anim::playback_advance(pb, 0.25);
    check("speed 2 advance", anim::playback_time(pb) == 0.5);
    anim::playback_set_speed(pb, -1.0);
    anim::playback_advance(pb, 0.75);
    check("reverse clamps", anim::playback_time(pb) == 0.0
        && anim::playback_state(pb) == anim::PLAYBACK_PLAYING);
    anim::playback_set_speed(pb, 1.0);

    // LOOP_ONCE: stop at the range end; a stopped playback ignores
    // advance; play() from the end restarts.
    check("seek", anim::playback_seek(pb, 1.0)
        && anim::playback_time(pb) == 1.0);
    anim::playback_advance(pb, 1.5);
    check("once stops at end", anim::playback_time(pb) == 2.0
        && anim::playback_state(pb) == anim::PLAYBACK_STOPPED);
    anim::playback_advance(pb, 1.0);
    check("stopped ignores", anim::playback_time(pb) == 2.0);
    anim::playback_play(pb);
    check("play restarts", anim::playback_time(pb) == 0.0
        && anim::playback_state(pb) == anim::PLAYBACK_PLAYING);
    anim::playback_stop(pb);

    // LOOP_WRAP: 2.3s from 0 wraps to 0.3; then 1.8s wraps to 0.1.
    var pb2 = anim::playback_new(skel, walk);
    check("wrap loop", anim::playback_set_loop(pb2, anim::LOOP_WRAP)
        && anim::playback_play(pb2));
    anim::playback_advance(pb2, 2.3);
    check("wrap 2.3", near(anim::playback_time(pb2), 0.3));
    anim::playback_advance(pb2, 1.8);
    check("wrap 1.8", near(anim::playback_time(pb2), 0.1));
    anim::playback_stop(pb2);
    check("delete", anim::playback_delete(pb2)
        && !anim::playback_valid(pb2));
    check("double delete", !anim::playback_delete(pb2));
    // Freed slots are reused.
    var pb2b = anim::playback_new(skel, walk);
    check("slot reuse", pb2b == pb2);

    // LOOP_PINGPONG: reflect at both ends, heading flips.
    var pb3 = anim::playback_new(skel, walk);
    anim::playback_set_loop(pb3, anim::LOOP_PINGPONG);
    anim::playback_play(pb3);
    anim::playback_advance(pb3, 2.3);
    check("pingpong reflect end", near(anim::playback_time(pb3), 1.7)
        && anim::playback_direction(pb3) == -1.0);
    anim::playback_advance(pb3, 0.5);
    check("pingpong back", near(anim::playback_time(pb3), 1.2));
    anim::playback_advance(pb3, 1.0);
    check("pingpong back2", near(anim::playback_time(pb3), 0.2));
    anim::playback_advance(pb3, 0.5);
    check("pingpong reflect start", near(anim::playback_time(pb3), 0.3)
        && anim::playback_direction(pb3) == 1.0);
    anim::playback_delete(pb3);

    // Range: [0.5, 1.5], ONCE — the playhead clamps into the range and
    // stops at the range end, not the clip end.
    var pb4 = anim::playback_new(skel, walk);
    check("range", anim::playback_set_range(pb4, 0.5, 1.5)
        && anim::playback_time(pb4) == 0.5);
    check("range inverted", !anim::playback_set_range(pb4, 1.5, 0.5)
        && contains(anim::last_error(), "after end"));
    anim::playback_set_range(pb4, -1.0, 99.0); // clamps to [0, 2]
    anim::playback_set_range(pb4, 0.5, 1.5);
    anim::playback_play(pb4);
    anim::playback_advance(pb4, 2.0);
    check("range once stops", near(anim::playback_time(pb4), 1.5)
        && anim::playback_state(pb4) == anim::PLAYBACK_STOPPED);
    anim::playback_delete(pb4);

    // --- playback: bad handles / bad inputs --------------------------------
    check("new bad skel", anim::playback_new(0, walk) == 0
        && contains(anim::last_error(), "invalid skeleton"));
    check("new bad clip", anim::playback_new(skel, 0) == 0
        && contains(anim::last_error(), "invalid clip"));
    check("invalid accessors", !anim::playback_valid(0)
        && anim::playback_state(0) == -1
        && anim::playback_time(0) == 0.0
        && anim::playback_clip(0) == 0
        && anim::playback_skeleton(0) == 0
        && anim::playback_advance(0, 0.1) == -1
        && !anim::playback_play(0)
        && !anim::playback_pause(0)
        && !anim::playback_stop(0)
        && !anim::playback_set_speed(0, 1.0)
        && !anim::playback_set_loop(0, anim::LOOP_WRAP)
        && !anim::playback_set_range(0, 0.0, 1.0)
        && !anim::playback_seek(0, 0.5)
        && !anim::playback_delete(0)
        && anim::playback_drain_events(0).len == 0
        && anim::playback_pose(0).len == 0);
    check("bad speed", !anim::playback_set_speed(pb, NAN));
    check("bad loop", !anim::playback_set_loop(pb, 9)
        && contains(anim::last_error(), "unknown loop mode"));
    check("bad dt", anim::playback_advance(pb, NAN) == -1
        && contains(anim::last_error(), "finite"));
    check("bad seek", !anim::playback_seek(pb, NAN));

    // --- markers: data ------------------------------------------------------
    check("add markers", anim::clip_add_marker(walk, "step_l", 0.25)
        && anim::clip_add_marker(walk, "step_r", 0.5)
        && anim::clip_add_marker(walk, "swing", 1.0));
    check("marker count", anim::clip_marker_count(walk) == 3);
    check("marker accessors",
        anim::clip_marker_time(walk, 0) == 0.25
        && anim::clip_marker_time(walk, 1) == 0.5
        && anim::clip_marker_time(walk, 2) == 1.0
        && eq(anim::clip_marker_name(walk, 0), "step_l")
        && eq(anim::clip_marker_name(walk, 1), "step_r")
        && eq(anim::clip_marker_name(walk, 2), "swing"));
    check("marker bad index", anim::clip_marker_time(walk, 3) == -1.0
        && anim::clip_marker_name(walk, -1).len == 0
        && anim::clip_marker_count(0) == -1);
    check("marker validation", !anim::clip_add_marker(walk, "", 1.0)
        && !anim::clip_add_marker(walk, "x", -1.0)
        && !anim::clip_add_marker(walk, "x", NAN)
        && !anim::clip_add_marker(0, "x", 1.0));

    // ONCE: one advance of 1.5s crosses all three markers (0, 1.5],
    // in time order; the second advance reaches the end, fires nothing.
    var pbm = anim::playback_new(skel, walk);
    anim::playback_play(pbm);
    anim::playback_advance(pbm, 1.5);
    var ev = anim::playback_drain_events(pbm);
    check("once fires all", ev.len == 3
        && ev[0].marker == 0 && near(ev[0].time, 0.25)
        && ev[1].marker == 1 && near(ev[1].time, 0.5)
        && ev[2].marker == 2 && near(ev[2].time, 1.0));
    check("drain clears", anim::playback_drain_events(pbm).len == 0);
    anim::playback_advance(pbm, 0.5);
    check("once end fires none", anim::playback_drain_events(pbm).len == 0
        && anim::playback_state(pbm) == anim::PLAYBACK_STOPPED);
    anim::playback_delete(pbm);

    // Speed 2, WRAP: each 1.0s advance covers the full range — every
    // marker fires exactly once per advance, every loop.
    var pbw = anim::playback_new(skel, walk);
    anim::playback_set_speed(pbw, 2.0);
    anim::playback_set_loop(pbw, anim::LOOP_WRAP);
    anim::playback_play(pbw);
    anim::playback_advance(pbw, 1.0);
    ev = anim::playback_drain_events(pbw);
    check("speed2 loop1", ev.len == 3);
    anim::playback_advance(pbw, 1.0);
    ev = anim::playback_drain_events(pbw);
    check("speed2 loop2", ev.len == 3
        && ev[0].marker == 0 && ev[1].marker == 1 && ev[2].marker == 2);
    anim::playback_delete(pbw);

    // Speed 0.5, WRAP: each 0.5s advance covers 0.25 clip seconds —
    // step_l at the first, step_r at the second, swing at the fourth,
    // none after. The eighth advance lands exactly on the range end,
    // which the wrap consumes — the playhead reports the seam (0.0).
    var pbq = anim::playback_new(skel, walk);
    anim::playback_set_speed(pbq, 0.5);
    anim::playback_set_loop(pbq, anim::LOOP_WRAP);
    anim::playback_play(pbq);
    var total: i64      = 0;
    var order: i32[>..] = [];
    for i in 0..8 {
        anim::playback_advance(pbq, 0.5);
        var e2 = anim::playback_drain_events(pbq);
        total += e2.len;
        for j in 0..e2.len { order.push(e2[j].marker); }
    }
    check("speed0.5 crossings", total == 3
        && order.len == 3 && order[0] == 0 && order[1] == 1 && order[2] == 2
        && near(anim::playback_time(pbq), 0.0));
    anim::playback_delete(pbq);

    // Reverse (speed -1, WRAP): from 0 the first advance wraps to the
    // range end; then each marker fires exactly once, in reverse time
    // order (swing, step_r, step_l).
    var pbr = anim::playback_new(skel, walk);
    anim::playback_set_speed(pbr, -1.0);
    anim::playback_set_loop(pbr, anim::LOOP_WRAP);
    anim::playback_play(pbr);
    anim::playback_advance(pbr, 0.25);
    check("reverse wrap", near(anim::playback_time(pbr), 1.75)
        && anim::playback_drain_events(pbr).len == 0);
    anim::playback_advance(pbr, 0.75);
    ev = anim::playback_drain_events(pbr);
    check("reverse swing", ev.len == 1 && ev[0].marker == 2);
    anim::playback_advance(pbr, 0.5);
    ev = anim::playback_drain_events(pbr);
    check("reverse step_r", ev.len == 1 && ev[0].marker == 1);
    anim::playback_advance(pbr, 0.25);
    ev = anim::playback_drain_events(pbr);
    check("reverse step_l", ev.len == 1 && ev[0].marker == 0);
    anim::playback_delete(pbr);

    // Segment convention: a marker at the range start never fires
    // forward (the segment owns (a, b]); at the range end it does.
    var seam_doc = assets::gltf_load_mem(ANIM);
    var seam_skel = anim::skeleton_load(seam_doc, 0);
    var seam = anim::clip_load(seam_doc, 0, seam_skel);
    anim::clip_add_marker(seam, "zero", 0.0);
    anim::clip_add_marker(seam, "endm", 2.0);
    var pbs = anim::playback_new(seam_skel, seam);
    anim::playback_set_loop(pbs, anim::LOOP_WRAP);
    anim::playback_play(pbs);
    anim::playback_advance(pbs, 2.0);
    ev = anim::playback_drain_events(pbs);
    check("seam convention", ev.len == 1 && ev[0].marker == 1);
    anim::playback_delete(pbs);

    // Events are per-playback: a second playback on the same clip
    // fires into its own queue.
    var pbx = anim::playback_new(skel, walk);
    anim::playback_play(pbx);
    anim::playback_advance(pbx, 0.25);
    var pby = anim::playback_new(skel, walk);
    anim::playback_play(pby);
    anim::playback_advance(pby, 0.5);
    check("events per playback",
        anim::playback_drain_events(pbx).len == 1
        && anim::playback_drain_events(pby).len == 2);
    anim::playback_delete(pbx);
    anim::playback_delete(pby);

    assets::gltf_destroy(doc);
    assets::gltf_destroy(cdoc);
    assets::gltf_destroy(seam_doc);

    print("playback ok");
}
