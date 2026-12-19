// 175_anim_events — M3-T7 (R-ANIM-3): animation events → the scene
// event bus.
//
// The bus (DESIGN §5.3): one FIFO queue of typed flat events, polled
// once per frame — no callbacks (§5.1). M3-T7 opens the animation
// family: the game code routes clip markers from the playback queues
// it owns (playback_drain_events) into the bus with its entity id —
// anim stays pure (no scene import). M5-T7 completes the kind set +
// pooling.
//
// The spec's integration, both shapes:
//   - a raw playback over skin.glb's Walk clip with two markers
//     (heel @ 0.27, toe @ 0.71 — off the 1/60 frame grid on purpose),
//     advanced 90 frames: the bus must carry EXACTLY the expected
//     sequence, and every event must arrive within one frame of the
//     playhead crossing its marker time — asserted against the
//     engine's own playhead readback (t_prev < m <= t_cur, the
//     markers' (a, b] forward convention), not a re-derived clock;
//   - the machine shape (the realistic per-entity wiring): one frame
//     loop of machine_update over the same clip's markers, drained
//     through the state playback, same exact-sequence + crossing
//     contract.
//
// Plus the bus basics: emit/drain order, unknown-kind rejection,
// ENTITY_NONE attribution, event_clear, and scene::clear() resetting
// the bus with the world.
//
// Pure CPU (no GPU half, no SKIP): scene + anim are pure Goose.

import engine from "../../..";
import engine.anim;
import engine.assets;
import engine.scene;
import std;

// (embed_file paths are relative to this file's directory.)
const SKIN: const u8[:] = embed_file("../../../test/fixtures/gltf/skin.glb");

const DT: f32 = 1.0 / 60.0;  // the test's frame step

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

fn near(a: f32, b: f32) -> bool {
    let d = a - b;
    if d < 0.0 { return -d < 1e-6; }
    return d < 1e-6;
}

fn main() {
    // --- the bus basics (M3-T7's core, no animation involved) --------------
    scene::clear();
    check("bus starts empty", scene::event_count() == 0);
    check("emit none-attributed",
        scene::event_emit(scene::EV_ANIM_MARKER, scene::ENTITY_NONE,
                          0, 0.25) == 0);
    check("emit attributed",
        scene::event_emit(scene::EV_ANIM_MARKER, 777, 1, 0.75) == 0);
    check("emit count", scene::event_count() == 2);
    var evs = scene::event_drain();
    check("drain takes all", evs.len == 2);
    check("drain order + fields",
        evs[0].kind == scene::EV_ANIM_MARKER
        && evs[0].entity == scene::ENTITY_NONE
        && evs[0].tag == 0 && near(evs[0].value, 0.25)
        && evs[1].kind == scene::EV_ANIM_MARKER
        && evs[1].entity == 777
        && evs[1].tag == 1 && near(evs[1].value, 0.75));
    check("drain clears", scene::event_count() == 0);
    var empty = scene::event_drain();
    check("drain empty", empty.len == 0);
    check("unknown kind rejected",
        scene::event_emit(99, 0, 0, 0.0) == scene::ERR_BAD_ARG
        && scene::event_count() == 0);
    check("unknown kind drains nothing",
        scene::event_drain_kind(99).len == 0);
    // The drain-kind path (v1's only kind: it takes everything, the
    // queue empties — M5-T7's kinds make the independence explicit).
    scene::event_emit(scene::EV_ANIM_MARKER, 0, 5, 1.0);
    scene::event_emit(scene::EV_ANIM_MARKER, 0, 6, 2.0);
    var k = scene::event_drain_kind(scene::EV_ANIM_MARKER);
    check("drain_kind takes the kind",
        k.len == 2 && k[0].tag == 5 && k[1].tag == 6
        && scene::event_count() == 0);
    // event_clear drops pending.
    scene::event_emit(scene::EV_ANIM_MARKER, 0, 0, 0.0);
    scene::event_clear();
    check("event_clear", scene::event_count() == 0);
    // scene::clear() resets the bus with the world.
    var ent = scene::entity_new();
    check("entity", ent != scene::ENTITY_NONE);
    scene::event_emit(scene::EV_ANIM_MARKER, ent, 0, 0.0);
    scene::clear();
    check("clear resets bus + world",
        scene::event_count() == 0 && scene::entity_count() == 0);

    // --- the fixtures: skin.glb's rig + Walk, two markers ------------------
    var doc = assets::gltf_load_mem(SKIN);
    check("load skin.glb", doc.handle != 0);
    var skel = anim::skeleton_load(doc, 0);
    check("skeleton", skel != 0);
    var clip = anim::clip_load(doc, 0, skel);
    check("clip", clip != 0 && anim::clip_duration(clip) == 2.0);
    // The markers sit OFF the 1/60 frame grid (0.27*60 = 16.2,
    // 0.71*60 = 42.6), so no crossing lands on a frame boundary and
    // the within-one-frame assertions are unambiguous.
    check("markers", anim::clip_add_marker(clip, "heel", 0.27)
        && anim::clip_add_marker(clip, "toe", 0.71));

    // --- shape 1: a raw playback, routed by the game code -------------------
    var ent2 = scene::entity_new();
    check("entity 2", ent2 != scene::ENTITY_NONE);
    // Consume the SPAWNED announcement (M5-T7: entity_new emits it) —
    // the loop below expects the bus to carry EXACTLY the marker
    // sequence, nothing else.
    scene::event_drain();
    var pb = anim::playback_new(skel, clip);
    check("playback", pb != 0 && anim::playback_valid(pb));
    check("play", anim::playback_play(pb));
    var t_prev:   f32 = 0.0;
    var n_events: i32 = 0;
    var f:        i32 = 0;
    while f < 90 {
        check("advance", anim::playback_advance(pb, DT) >= 0);
        let t_cur = anim::playback_time(pb);
        // The routing (the pattern the bus docs pin — the game owns
        // the playbacks, so anim never imports scene).
        for mev in anim::playback_drain_events(pb) {
            check("route emit",
                scene::event_emit(scene::EV_ANIM_MARKER, ent2,
                                  mev.marker, mev.time) == 0);
        }
        var bus = scene::event_drain();
        for ev in bus {
            // Within one frame: the playhead crossed the marker's
            // time during THIS frame's advance (the engine's own
            // readback is the ground truth — no re-derived clock).
            check("within one frame",
                t_prev < ev.value && ev.value <= t_cur);
            // The exact expected sequence: heel (0) then toe (1).
            if n_events == 0 {
                check("sequence heel",
                    ev.tag == 0 && near(ev.value, 0.27)
                    && ev.entity == ent2);
            } else if n_events == 1 {
                check("sequence toe",
                    ev.tag == 1 && near(ev.value, 0.71)
                    && ev.entity == ent2);
            } else {
                check("no extra events", false);
            }
            n_events += 1;
        }
        t_prev = t_cur;
        f += 1;
    }
    check("exact sequence count", n_events == 2);
    check("playback drained", scene::event_count() == 0);

    // --- shape 2: the machine (the realistic per-entity wiring) --------------
    // Same clip -> same clip-level markers; the machine's state
    // playback owns its own queue (the clip's queue is untouched).
    var m = anim::machine_new(skel);
    check("machine", m != 0);
    var s0 = anim::machine_add_state(m, "walk", clip, anim::LOOP_WRAP, 1.0);
    check("state", s0 == 0);
    anim::machine_set_entry(m, s0);
    anim::machine_start(m);
    var mpb = anim::machine_state_playback(m, s0);
    check("state playback", mpb != 0);
    t_prev = 0.0;
    n_events = 0;
    f = 0;
    while f < 90 {
        check("machine update", anim::machine_update(m, DT, 1.0));
        let t_cur = anim::playback_time(mpb);
        for mev in anim::playback_drain_events(mpb) {
            check("route emit",
                scene::event_emit(scene::EV_ANIM_MARKER, ent2,
                                  mev.marker, mev.time) == 0);
        }
        var bus = scene::event_drain();
        for ev in bus {
            check("within one frame",
                t_prev < ev.value && ev.value <= t_cur);
            if n_events == 0 {
                check("sequence heel", ev.tag == 0
                    && near(ev.value, 0.27));
            } else if n_events == 1 {
                check("sequence toe", ev.tag == 1
                    && near(ev.value, 0.71));
            } else {
                check("no extra events", false);
            }
            n_events += 1;
        }
        t_prev = t_cur;
        f += 1;
    }
    check("machine exact sequence count", n_events == 2);
    anim::machine_delete(m);
    anim::playback_delete(pb);
    assets::gltf_destroy(doc);

    print("animevents ok");
}
