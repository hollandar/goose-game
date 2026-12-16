// M3-T5 unit: the animation state machine (R-ANIM-5).
//
// Pure CPU (the pose pipeline underneath is 150/160's territory):
// scripted input/event sequences drive machines over the two
// shared-rig fixtures (anim.glb's Walk + cubic.glb's CUBICSPLINE,
// bound to one skeleton by node index — 160's pattern) and the state
// trace is compared against expected tables:
//   - speed-driven hysteresis (COND_SPEED >= t up, COND_SLOW < t
//     back — the M3-T8 demo's shape), with the blend poses checked
//     bit-exactly against independent pose_mix/crossfade references;
//   - COND_TIMER immediate transitions (boundary-inclusive: the timer
//     fires on the update that reaches the threshold);
//   - COND_EVENT posted-id transitions, including event consumption
//     (an event posted before its transition exists is gone by the
//     time it does);
//   - the cycle guard: an ANY-cycle alternates exactly one state per
//     update (a chained implementation would not alternate);
//   - insertion order IS the priority (the earlier ANY beats a later
//     matching EVENT in the same update);
//   - from = -1 any-state transitions;
//   - the marker channel: the state's playback drains the clip's
//     fired markers (the scene bus is M3-T7);
//   - restart semantics, slot reuse, and clean errors throughout.
//
// No GPU half: machine_pose feeds the same palette/pipeline 150/160
// already prove (one palette integration check here).

import engine from "../../..";
import engine.anim;
import engine.assets;
import math;  // NAN (the bad-input checks)
import std;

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

fn near(a: f32, b: f32) -> bool {
    let d = a - b;
    if d < 0.0 { return -d < 1e-6; }
    return d < 1e-6;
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

fn pose_eq(a: f32[:], b: f32[:]) -> bool {
    if a.len != b.len { return false; }
    for i in 0..a.len {
        if a[i] != b[i] { return false; }
    }
    return true;
}

fn main() {
    var doc = assets::gltf_load_mem(ANIM);
    check("load anim.glb", doc.handle != 0);
    var skel = anim::skeleton_load(doc, 0);
    check("skeleton", skel != 0);
    var clip_a = anim::clip_load(doc, 0, skel);
    check("clip A (Walk)", clip_a != 0);
    var cdoc = assets::gltf_load_mem(CUBIC);
    check("load cubic.glb", cdoc.handle != 0);
    var clip_b = anim::clip_load(cdoc, 0, skel);
    check("clip B (Cubic)", clip_b != 0);

    // The marker the state-playback channel check drains (clip-level,
    // shared by every machine over Walk — each playback has its own
    // queue).
    check("marker", anim::clip_add_marker(clip_a, "step", 0.25));

    // --- speed-driven hysteresis with blends (the demo's shape) ----------------
    var m = anim::machine_new(skel);
    check("machine new", m != 0 && anim::machine_valid(m)
        && anim::machine_skeleton(m) == skel
        && anim::machine_state(m) == -1);
    var s0 = anim::machine_add_state(m, "idle", clip_a, anim::LOOP_WRAP, 1.0);
    var s1 = anim::machine_add_state(m, "run", clip_b, anim::LOOP_WRAP, 1.0);
    check("states", s0 == 0 && s1 == 1
        && anim::machine_state_count(m) == 2
        && eq(anim::machine_state_name(m, 0), "idle")
        && eq(anim::machine_state_name(m, 1), "run")
        && anim::machine_state_clip(m, 1) == clip_b
        && anim::machine_state_loop(m, 0) == anim::LOOP_WRAP
        && anim::machine_state_speed(m, 0) == 1.0);
    check("entry", anim::machine_set_entry(m, s0)
        && anim::machine_entry(m) == s0);
    var t0 = anim::machine_add_transition(m, s0, s1, anim::COND_SPEED,
                                          0.5, 0, 0.25);
    var t1 = anim::machine_add_transition(m, s1, s0, anim::COND_SLOW,
                                          0.5, 0, 0.25);
    check("transitions", t0 == 0 && t1 == 1
        && anim::machine_transition_count(m) == 2);
    var tr0 = anim::machine_transition(m, 0);
    check("transition data", tr0.from == s0 && tr0.to == s1
        && tr0.cond == anim::COND_SPEED && near(tr0.threshold, 0.5)
        && near(tr0.blend, 0.25));
    check("start", anim::machine_start(m)
        && anim::machine_state(m) == s0
        && anim::machine_state_time(m) == 0.0);

    // Scripted frame sequence: idle at rest, accelerate (the SPEED
    // transition fires with a 0.25s blend), run, decelerate (SLOW
    // fires back). The trace must match exactly.
    var dts:   f32[8]   = [0.1, 0.1, 0.1, 0.1, 0.1, 0.25, 0.1, 0.25];
    var spd:   f32[8]   = [0.0, 0.0, 0.0, 1.0, 1.0, 1.0, 0.1, 0.1];
    var want:  i32[8]   = [0, 0, 0, 1, 1, 1, 0, 0];
    var trace: i32[>..] = [];
    for i in 0..8 {
        check("update", anim::machine_update(m, dts[i], spd[i]));
        trace.push(anim::machine_state(m));
        // Per-frame spot checks.
        if i == 3 {
            // The firing frame: the blend just started (weight 0) —
            // the pose is the outgoing clip at its restart, bit-exact.
            check("fire frame pose", anim::machine_state(m) == s1
                && anim::machine_state_time(m) == 0.0
                && pose_eq(anim::machine_pose(m),
                                 anim::pose_at(skel, clip_a, 0.0)));
        }
        if i == 4 {
            // Mid-blend: weight 0.4, both playheads 0.1 — the pose
            // equals an INDEPENDENT pose_mix of the two evaluated
            // poses, bit-exactly (0.1/0.25 is exact in f32: division
            // by a power of two).
            var ref = anim::pose_mix(anim::pose_at(skel, clip_a, 0.1),
                                     anim::pose_at(skel, clip_b, 0.1), 0.4);
            check("blend pose", near(anim::machine_state_time(m), 0.1)
                && pose_eq(anim::machine_pose(m), ref));
        }
        if i == 5 {
            // The blend completed (weight clamped to 1): the pose is
            // the run state's playback pose, in step with the blend
            // (both advanced 0.1 + 0.25 from the restart).
            check("blend done", anim::machine_state_time(m) == 0.35
                && pose_eq(anim::machine_pose(m),
                                 anim::pose_at(skel, clip_b, 0.35)));
        }
        if i == 6 {
            check("slow fires", anim::machine_state(m) == s0
                && anim::machine_state_time(m) == 0.0);
        }
        if i == 7 {
            check("slow blend done", anim::machine_state_time(m) == 0.25
                && pose_eq(anim::machine_pose(m),
                                 anim::pose_at(skel, clip_a, 0.25)));
        }
    }
    var tok = trace.len == 8;
    for i in 0..8 {
        if tok && trace[i] != want[i] { tok = false; }
    }
    check("trace", tok);

    // The machine's pose feeds the palette pipeline (the 150/160
    // contract, one integration point).
    var pal: f32[>..] = [];
    pal.resize(1024, 0.0);
    check("palette integration",
        anim::skeleton_palette(skel, anim::machine_pose(m), pal));

    // Restart: machine_start re-enters the entry state from the top.
    anim::machine_update(m, 0.3, 0.0);
    check("restart", anim::machine_start(m)
        && anim::machine_state(m) == s0
        && anim::machine_state_time(m) == 0.0
        && pose_eq(anim::machine_pose(m),
                         anim::pose_at(skel, clip_a, 0.0)));
    anim::machine_delete(m);
    check("delete", !anim::machine_valid(m)
        && !anim::machine_delete(m));

    // --- COND_TIMER, immediate --------------------------------------------------
    var mt = anim::machine_new(skel);
    var ts0 = anim::machine_add_state(mt, "wait", clip_a, anim::LOOP_ONCE, 1.0);
    var ts1 = anim::machine_add_state(mt, "done", clip_b, anim::LOOP_ONCE, 1.0);
    anim::machine_set_entry(mt, ts0);
    anim::machine_add_transition(mt, ts0, ts1, anim::COND_TIMER, 0.5, 0, 0.0);
    anim::machine_start(mt);
    anim::machine_update(mt, 0.3, 0.0);
    check("timer not yet", anim::machine_state(mt) == ts0
        && near(anim::machine_state_time(mt), 0.3));
    anim::machine_update(mt, 0.3, 0.0);
    // Boundary-inclusive: the update that REACHES the threshold fires
    // (0.6 >= 0.5), immediately (no blend): the pose is the target
    // state's clip at its restart.
    check("timer fires", anim::machine_state(mt) == ts1
        && anim::machine_state_time(mt) == 0.0
        && pose_eq(anim::machine_pose(mt),
                         anim::pose_at(skel, clip_b, 0.0)));
    anim::machine_delete(mt);

    // --- COND_EVENT, with consumption --------------------------------------------
    var me = anim::machine_new(skel);
    var es0 = anim::machine_add_state(me, "a", clip_a, anim::LOOP_WRAP, 1.0);
    var es1 = anim::machine_add_state(me, "b", clip_b, anim::LOOP_WRAP, 1.0);
    anim::machine_set_entry(me, es0);
    anim::machine_add_transition(me, es0, es1, anim::COND_EVENT, 0.0, 7, 0.0);
    anim::machine_start(me);
    check("post", anim::machine_post_event(me, 7));
    anim::machine_update(me, 0.1, 0.0);
    check("event fires", anim::machine_state(me) == es1);
    // An event with no matching transition is consumed anyway: post
    // 8, update, THEN add the COND_EVENT 8 transition — it must not
    // fire (the 8 is gone).
    anim::machine_post_event(me, 8);
    anim::machine_update(me, 0.1, 0.0);
    anim::machine_add_transition(me, es1, es0, anim::COND_EVENT, 0.0, 8, 0.0);
    anim::machine_update(me, 0.1, 0.0);
    check("event consumed", anim::machine_state(me) == es1);
    anim::machine_delete(me);

    // --- the cycle guard: an ANY-cycle alternates one state per update -----------
    var mc = anim::machine_new(skel);
    var cs0 = anim::machine_add_state(mc, "a", clip_a, anim::LOOP_WRAP, 1.0);
    var cs1 = anim::machine_add_state(mc, "b", clip_b, anim::LOOP_WRAP, 1.0);
    anim::machine_set_entry(mc, cs0);
    anim::machine_add_transition(mc, cs0, cs1, anim::COND_ANY, 0.0, 0, 0.0);
    anim::machine_add_transition(mc, cs1, cs0, anim::COND_ANY, 0.0, 0, 0.0);
    anim::machine_start(mc);
    var cwant:  i32[6]   = [1, 0, 1, 0, 1, 0];
    var ctrace: i32[>..] = [];
    for i in 0..6 {
        anim::machine_update(mc, 0.05, 0.0);
        ctrace.push(anim::machine_state(mc));
    }
    // Exactly one transition per update: a chained implementation
    // would resolve A->B->A inside one update and never alternate.
    var cok = ctrace.len == 6;
    for i in 0..6 {
        if cok && ctrace[i] != cwant[i] { cok = false; }
    }
    check("cycle alternates", cok);
    anim::machine_delete(mc);

    // --- insertion order IS the priority ------------------------------------------
    var mp = anim::machine_new(skel);
    var ps0 = anim::machine_add_state(mp, "a", clip_a, anim::LOOP_WRAP, 1.0);
    var ps1 = anim::machine_add_state(mp, "b", clip_b, anim::LOOP_WRAP, 1.0);
    var ps2 = anim::machine_add_state(mp, "c", clip_a, anim::LOOP_WRAP, 1.0);
    anim::machine_set_entry(mp, ps0);
    // The ANY transition is inserted FIRST: it wins over the later
    // matching EVENT transition in the same update.
    anim::machine_add_transition(mp, ps0, ps1, anim::COND_ANY, 0.0, 0, 0.0);
    anim::machine_add_transition(mp, ps0, ps2, anim::COND_EVENT, 0.0, 5, 0.0);
    anim::machine_start(mp);
    anim::machine_post_event(mp, 5);
    anim::machine_update(mp, 0.1, 0.0);
    check("priority", anim::machine_state(mp) == ps1);
    anim::machine_delete(mp);

    // --- from = -1: any-state transitions ------------------------------------------
    var ma = anim::machine_new(skel);
    var as0 = anim::machine_add_state(ma, "a", clip_a, anim::LOOP_WRAP, 1.0);
    var as1 = anim::machine_add_state(ma, "b", clip_b, anim::LOOP_WRAP, 1.0);
    anim::machine_set_entry(ma, as0);
    anim::machine_add_transition(ma, as0, as1, anim::COND_EVENT, 0.0, 5, 0.0);
    anim::machine_add_transition(ma, -1, as0, anim::COND_EVENT, 0.0, 99, 0.0);
    anim::machine_start(ma);
    anim::machine_post_event(ma, 5);
    anim::machine_update(ma, 0.1, 0.0);
    check("any-state setup", anim::machine_state(ma) == as1);
    anim::machine_post_event(ma, 99);
    anim::machine_update(ma, 0.1, 0.0);
    // The from = -1 transition matches from ANY state (here: b) and
    // pulls the machine back to a.
    check("any-state fires", anim::machine_state(ma) == as0);
    anim::machine_delete(ma);

    // --- the marker channel: state playbacks drain the clip's markers --------------
    var mm = anim::machine_new(skel);
    var ms0 = anim::machine_add_state(mm, "a", clip_a, anim::LOOP_WRAP, 1.0);
    anim::machine_set_entry(mm, ms0);
    anim::machine_start(mm);
    anim::machine_update(mm, 0.3, 0.0); // the playhead crosses the 0.25 marker
    var spb = anim::machine_state_playback(mm, ms0);
    check("state playback", spb != 0 && anim::playback_valid(spb));
    var ev = anim::playback_drain_events(spb);
    check("marker channel", ev.len == 1 && ev[0].marker == 0
        && near(ev[0].time, 0.25));
    check("machine_delete frees playbacks",
        anim::machine_delete(mm) && !anim::playback_valid(spb));

    // --- bad construction / bad inputs ----------------------------------------------
    check("new bad skel", anim::machine_new(0) == 0
        && contains(anim::last_error(), "invalid skeleton"));
    // A LIVE machine, so the field validations below are the ones hit.
    var mb = anim::machine_new(skel);
    var mb0 = anim::machine_add_state(mb, "a", clip_a, anim::LOOP_WRAP, 1.0);
    check("add_state bad name",
        anim::machine_add_state(mb, "", clip_a, anim::LOOP_WRAP, 1.0) == -1
        && contains(anim::last_error(), "name is empty"));
    check("add_state bad clip",
        anim::machine_add_state(mb, "x", 0, anim::LOOP_WRAP, 1.0) == -1
        && contains(anim::last_error(), "invalid clip"));
    check("add_state bad loop",
        anim::machine_add_state(mb, "x", clip_a, 9, 1.0) == -1
        && contains(anim::last_error(), "loop mode"));
    check("add_state bad speed",
        anim::machine_add_state(mb, "x", clip_a, anim::LOOP_WRAP, NAN) == -1
        && contains(anim::last_error(), "finite"));
    check("add_state local indices", mb0 == 0
        && anim::machine_state_count(mb) == 1);
    check("state index out of range",
        anim::machine_state_name(mb, 99).len == 0
        && anim::machine_state_clip(mb, -1) == 0
        && anim::machine_transition(mb, 99).from == -1
        && !anim::machine_set_entry(mb, 9)
        && contains(anim::last_error(), "out of range"));
    check("add_transition bad from",
        anim::machine_add_transition(mb, 9, 0, anim::COND_ANY, 0.0, 0, 0.0) == -1
        && contains(anim::last_error(), "source out of range"));
    check("add_transition bad to",
        anim::machine_add_transition(mb, 0, 9, anim::COND_ANY, 0.0, 0, 0.0) == -1
        && contains(anim::last_error(), "target out of range"));
    check("add_transition bad cond",
        anim::machine_add_transition(mb, 0, 0, 9, 0.0, 0, 0.0) == -1
        && contains(anim::last_error(), "condition"));
    check("add_transition bad threshold",
        anim::machine_add_transition(mb, 0, 0, anim::COND_TIMER, NAN, 0, 0.0) == -1
        && contains(anim::last_error(), "finite"));
    check("add_transition bad blend",
        anim::machine_add_transition(mb, 0, 0, anim::COND_ANY, 0.0, 0, -1.0) == -1
        && contains(anim::last_error(), "blend"));
    anim::machine_delete(mb);
    check("invalid accessors", !anim::machine_valid(0)
        && anim::machine_state(0) == -1
        && anim::machine_state_time(0) == -1.0
        && anim::machine_entry(0) == -1
        && anim::machine_state_count(0) == -1
        && anim::machine_state_name(0, 0).len == 0
        && anim::machine_state_clip(0, 0) == 0
        && anim::machine_state_loop(0, 0) == -1
        && anim::machine_state_speed(0, 0) == -1.0
        && anim::machine_state_playback(0, 0) == 0
        && anim::machine_transition_count(0) == -1
        && anim::machine_transition(0, 0).from == -1
        && anim::machine_skeleton(0) == 0
        && anim::machine_pose(0).len == 0
        && !anim::machine_start(0)
        && !anim::machine_update(0, 0.1, 0.0)
        && !anim::machine_post_event(0, 1)
        && !anim::machine_delete(0)
        && !anim::machine_set_entry(0, 0)
        && anim::machine_add_state(0, "x", clip_a, anim::LOOP_WRAP, 1.0) == -1
        && anim::machine_add_transition(0, 0, 0, anim::COND_ANY, 0.0, 0, 0.0) == -1);
    // A machine with no entry state / not started.
    var mn = anim::machine_new(skel);
    anim::machine_add_state(mn, "a", clip_a, anim::LOOP_WRAP, 1.0);
    check("no entry", !anim::machine_start(mn)
        && contains(anim::last_error(), "entry"));
    check("not started", !anim::machine_update(mn, 0.1, 0.0)
        && contains(anim::last_error(), "not started")
        && anim::machine_pose(mn).len == 0);
    anim::machine_set_entry(mn, 0);
    anim::machine_start(mn);
    check("update bad dt", !anim::machine_update(mn, NAN, 0.0)
        && contains(anim::last_error(), "finite"));
    check("update bad speed", !anim::machine_update(mn, 0.1, NAN));
    anim::machine_delete(mn);

    // Slot reuse.
    var mr = anim::machine_new(skel);
    check("slot reuse", mr == mm);
    anim::machine_delete(mr);

    assets::gltf_destroy(doc);
    assets::gltf_destroy(cdoc);
    print("statemachine ok");
}
