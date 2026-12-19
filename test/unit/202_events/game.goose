// M5-T7 unit: event bus completion — the PLAN criteria plus R-LOOP-3:
//   A. the typed kind set: all seven families emit (anim marker,
//      entity spawned/destroyed, physics contact, action fired, asset
//      loaded/failed); kinds outside the set are rejected
//      (ERR_BAD_ARG); the flat payload round-trips;
//   B. spawn/destroy fire EXACTLY once: entity_new announces its own
//      handle, entity_delete the dead one, a second delete is silent,
//      delete_many announces one per entity;
//   C. per-kind FIFO + independence: interleaved kinds drain as exact
//      subsequences (emit order is the ground truth), the other kinds
//      stay in place, a full drain recovers the exact emit order;
//   D. the zero-allocation block drains: event_each iterates in place
//      and consumes; event_each_kind takes one kind (unknown kinds
//      run zero times and touch nothing); emits DURING a block ride
//      the next drain (re-entrant emit);
//   E. the bounded queue: a full queue rejects (ERR_CAPACITY — it
//      drops, never crashes), and the capacity is FLAT over 10k
//      events — the pooling contract, observable via event_capacity
//      (the bus's allocation counter: chosen at construction, the
//      drains consume in place, so it never moves in the steady
//      state);
//   F. the pinned payload conventions (contact/action/asset kinds).
//
// Pure Goose, no window, no Vulkan. Deterministic stdout vs.
// expected.txt.
import engine from "../../..";
import engine.scene;
import std;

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

// --- suite A: the typed kind set --------------------------------------------------

fn suite_a() {
    scene::clear();

    // All seven families emit.
    check("A anim", scene::event_emit(scene::EV_ANIM_MARKER, 0, 0, 0.0) == 0);
    check("A spawned", scene::event_emit(scene::EV_ENTITY_SPAWNED, 0, 0, 0.0) == 0);
    check("A destroyed", scene::event_emit(scene::EV_ENTITY_DESTROYED, 0, 0, 0.0) == 0);
    check("A contact", scene::event_emit(scene::EV_PHYSICS_CONTACT, 0, 0, 0.0) == 0);
    check("A action", scene::event_emit(scene::EV_ACTION_FIRED, 0, 0, 0.0) == 0);
    check("A asset ok", scene::event_emit(scene::EV_ASSET_LOADED, 0, 0, 0.0) == 0);
    check("A asset fail", scene::event_emit(scene::EV_ASSET_FAILED, 0, 0, 0.0) == 0);
    check("A count", scene::event_count() == 7);

    // Kinds outside the typed set are rejected — never queued.
    check("A zero rejected",
          scene::event_emit(0, 0, 0, 0.0) == scene::ERR_BAD_ARG);
    check("A eight rejected",
          scene::event_emit(8, 0, 0, 0.0) == scene::ERR_BAD_ARG);
    check("A big rejected",
          scene::event_emit(99, 0, 0, 0.0) == scene::ERR_BAD_ARG);
    check("A rejects queue nothing", scene::event_count() == 7);
    scene::event_clear();

    // The flat payload round-trips (fields ride untouched).
    check("A payload",
          scene::event_emit(scene::EV_ANIM_MARKER, 42, 7, 1.5) == 0);
    var evs = scene::event_drain();
    check("A payload lands",
        evs.len == 1 && evs[0].kind == scene::EV_ANIM_MARKER
        && evs[0].entity == 42 && evs[0].tag == 7
        && near(evs[0].value, 1.5));
}

// --- suite B: spawn/destroy fire exactly once -------------------------------------

fn suite_b() {
    scene::clear();

    // entity_new announces its own handle — exactly one event.
    let e = scene::entity_new();
    check("B entity", e != scene::ENTITY_NONE);
    check("B one announcement", scene::event_count() == 1);
    var evs = scene::event_drain();
    check("B spawn payload",
        evs.len == 1 && evs[0].kind == scene::EV_ENTITY_SPAWNED
        && evs[0].entity == e);

    // entity_delete announces the dead handle — exactly one.
    check("B delete", scene::entity_delete(e));
    check("B one death", scene::event_count() == 1);
    evs = scene::event_drain();
    check("B destroy payload",
        evs.len == 1 && evs[0].kind == scene::EV_ENTITY_DESTROYED
        && evs[0].entity == e);

    // A second delete is silent (the stale handle fails validity).
    check("B stale delete", !scene::entity_delete(e));
    check("B silent", scene::event_count() == 0);

    // delete_many: one announcement per entity actually deleted.
    let a = scene::entity_new();
    let b = scene::entity_new();
    let c = scene::entity_new();
    check("B three spawns", scene::event_count() == 3);
    scene::event_clear();
    let list: u32[3] = [a, b, c];
    check("B delete_many count", scene::entity_delete_many(list) == 3);
    check("B one per entity", scene::event_count() == 3);
    evs = scene::event_drain();
    var kinds_ok = evs.len == 3;
    var i: i64 = 0;
    while i < 3 {
        if evs[i].kind != scene::EV_ENTITY_DESTROYED { kinds_ok = false; }
        i += 1;
    }
    check("B all destroyed", kinds_ok
          && evs[0].entity == a && evs[1].entity == b && evs[2].entity == c);
    // ...and deleting stale handles from the list adds nothing.
    check("B stale many", scene::entity_delete_many(list) == 0);
    check("B stale silent", scene::event_count() == 0);

    scene::clear();
}

// --- suite C: per-kind FIFO + independence -----------------------------------------

fn suite_c() {
    scene::clear();

    // Interleaved kinds, tags marking the exact emit order.
    check("C interleave",
        scene::event_emit(scene::EV_ENTITY_SPAWNED, 0, 1, 0.0) == 0
        && scene::event_emit(scene::EV_ACTION_FIRED, 0, 2, 0.0) == 0
        && scene::event_emit(scene::EV_ENTITY_SPAWNED, 0, 3, 0.0) == 0
        && scene::event_emit(scene::EV_ASSET_LOADED, 0, 4, 0.0) == 0
        && scene::event_emit(scene::EV_ACTION_FIRED, 0, 5, 0.0) == 0
        && scene::event_emit(scene::EV_ENTITY_SPAWNED, 0, 6, 0.0) == 0);

    // Draining one kind takes its exact subsequence, leaves the rest.
    var k = scene::event_drain_kind(scene::EV_ENTITY_SPAWNED);
    check("C spawn subsequence",
        k.len == 3 && k[0].tag == 1 && k[1].tag == 3 && k[2].tag == 6);
    check("C others stay", scene::event_count() == 3);
    k = scene::event_drain_kind(scene::EV_ACTION_FIRED);
    check("C action subsequence", k.len == 2 && k[0].tag == 2 && k[1].tag == 5);
    check("C one left", scene::event_count() == 1);

    // A full drain recovers the remaining exact order.
    var evs = scene::event_drain();
    check("C tail order",
        evs.len == 1 && evs[0].kind == scene::EV_ASSET_LOADED
        && evs[0].tag == 4);
    check("C empty after", scene::event_count() == 0);

    // Unknown kinds drain nothing and touch nothing.
    scene::event_emit(scene::EV_ANIM_MARKER, 0, 9, 0.0);
    check("C unknown drains nothing",
          scene::event_drain_kind(99).len == 0);
    check("C unknown leaves queue", scene::event_count() == 1);
    scene::event_clear();
}

// --- suite D: the zero-allocation block drains --------------------------------------

fn suite_d() {
    scene::clear();

    // event_each: in-order iteration + consumption.
    check("D emits",
        scene::event_emit(scene::EV_ENTITY_SPAWNED, 0, 1, 0.0) == 0
        && scene::event_emit(scene::EV_ACTION_FIRED, 0, 2, 0.0) == 0
        && scene::event_emit(scene::EV_ASSET_FAILED, 0, 3, 0.0) == 0);
    var seen: i64 = 0;
    var order_ok = true;
    scene::event_each() { ev =>
        seen += 1;
        if ev.tag != seen as i32 { order_ok = false; }
    };
    check("D each in order", seen == 3 && order_ok);
    check("D each consumes", scene::event_count() == 0);

    // event_each_kind: one kind, the others stay.
    check("D mixed",
        scene::event_emit(scene::EV_ENTITY_SPAWNED, 0, 1, 0.0) == 0
        && scene::event_emit(scene::EV_ACTION_FIRED, 0, 2, 0.0) == 0
        && scene::event_emit(scene::EV_ENTITY_SPAWNED, 0, 3, 0.0) == 0);
    var got: i64 = 0;
    scene::event_each_kind(scene::EV_ENTITY_SPAWNED) { ev =>
        got += 1;
        if ev.entity != 0 { got = 100; } // payload sanity
    };
    check("D kind block", got == 2);
    check("D others remain", scene::event_count() == 1);
    var rest = scene::event_drain();
    check("D remaining is the action",
        rest.len == 1 && rest[0].kind == scene::EV_ACTION_FIRED
        && rest[0].tag == 2);

    // Unknown kind: zero runs, queue untouched.
    scene::event_emit(scene::EV_ANIM_MARKER, 0, 5, 0.0);
    var ran: i64 = 0;
    scene::event_each_kind(99) { ev => ran += 1; };
    check("D unknown kind no-op", ran == 0 && scene::event_count() == 1);
    scene::event_clear();

    // Re-entrant emit: an event emitted DURING the block rides the
    // next drain (it is not lost, and it is not re-visited).
    scene::event_emit(scene::EV_ENTITY_SPAWNED, 0, 1, 0.0);
    var re_emitted: i64 = 0;
    scene::event_each() { ev =>
        re_emitted += 1;
        if ev.tag == 1 {
            scene::event_emit(scene::EV_ACTION_FIRED, 0, 2, 0.0);
        }
    };
    check("D block saw one", re_emitted == 1);
    check("D re-emit survives", scene::event_count() == 1);
    var again = scene::event_drain();
    check("D next drain gets it",
        again.len == 1 && again[0].kind == scene::EV_ACTION_FIRED
        && again[0].tag == 2);

    scene::clear();
}

// --- suite E: the bounded queue + flat capacity --------------------------------------

fn suite_e() {
    scene::clear();

    // Fill to the bound: the queue takes exactly EVENT_MAX, the next
    // emit is rejected (ERR_CAPACITY — drops, never crashes).
    var e: i64 = 0;
    while e < scene::EVENT_MAX {
        if scene::event_emit(scene::EV_ENTITY_SPAWNED, 0, e as i32, 0.0) != 0 {
            check("E fill", false);
        }
        e += 1;
    }
    check("E full", scene::event_count() == scene::EVENT_MAX as i32);
    check("E overflow rejected",
          scene::event_emit(scene::EV_ACTION_FIRED, 0, 0, 0.0)
          == scene::ERR_CAPACITY);
    check("E overflow queues nothing",
          scene::event_count() == scene::EVENT_MAX as i32);

    // The block drain consumes the full queue at scale.
    var drained: i64 = 0;
    scene::event_each() { drained += 1; };
    check("E drained all", drained == scene::EVENT_MAX);
    check("E empty", scene::event_count() == 0);

    // The pooling contract: over 10k events (1000 cycles x 10), the
    // capacity NEVER moves — the queue was constructed at EVENT_MAX
    // and the drains consume in place, so the steady state does not
    // allocate (event_capacity is the observable allocation counter).
    var cap = scene::event_capacity();
    check("E capacity at bound", cap == scene::EVENT_MAX);
    var c: i64 = 0;
    var total: i64 = 0;
    while c < 1000 {
        var base = c * 10;
        var j: i64 = 0;
        while j < 10 {
            let kind = if j % 2 == 0 {
                scene::EV_ENTITY_SPAWNED
            } else {
                scene::EV_ACTION_FIRED
            };
            if scene::event_emit(kind, 0, (base + j) as i32, 0.0) != 0 {
                check("E cycle emit", false);
            }
            j += 1;
        }
        total += 10;
        var seen: i64 = 0;
        var bad = false;
        scene::event_each() { ev =>
            seen += 1;
            if ev.tag != (base + seen - 1) as i32 { bad = true; }
        };
        if seen != 10 || bad
                || scene::event_count() != 0
                || scene::event_capacity() != cap {
            check("E steady state", false);
        }
        c += 1;
    }
    check("E 10k events", total == 10000);
    check("E capacity flat", scene::event_capacity() == cap);

    scene::clear();
    // clear() keeps the capacity too (the next frame does not
    // reallocate).
    check("E clear keeps capacity", scene::event_capacity() == cap);
}

// --- suite F: the pinned payload conventions ----------------------------------------

fn suite_f() {
    scene::clear();

    // EV_PHYSICS_CONTACT: entity = Contact.entity1, tag = entity2
    // (as i32), value = penetration_depth.
    check("F contact",
          scene::event_emit(scene::EV_PHYSICS_CONTACT, 123, 456, 0.25) == 0);
    // EV_ACTION_FIRED: unattributed, the action handle in tag, the
    // frame's value.
    check("F action",
          scene::event_emit(scene::EV_ACTION_FIRED, scene::ENTITY_NONE, 3, 1.0)
          == 0);
    // EV_ASSET_LOADED / FAILED: handle in tag (0 on failure), 0.0.
    check("F asset ok",
          scene::event_emit(scene::EV_ASSET_LOADED, scene::ENTITY_NONE, 9, 0.0)
          == 0);
    check("F asset fail",
          scene::event_emit(scene::EV_ASSET_FAILED, scene::ENTITY_NONE, 0, 0.0)
          == 0);

    var evs = scene::event_drain();
    check("F conventions ride",
        evs.len == 4
        && evs[0].kind == scene::EV_PHYSICS_CONTACT
        && evs[0].entity == 123 && evs[0].tag == 456
        && near(evs[0].value, 0.25)
        && evs[1].kind == scene::EV_ACTION_FIRED
        && evs[1].entity == scene::ENTITY_NONE && evs[1].tag == 3
        && near(evs[1].value, 1.0)
        && evs[2].kind == scene::EV_ASSET_LOADED && evs[2].tag == 9
        && evs[3].kind == scene::EV_ASSET_FAILED && evs[3].tag == 0);

    scene::clear();
}

fn main() {
    suite_a();
    suite_b();
    suite_c();
    suite_d();
    suite_e();
    suite_f();
    print("events ok");
}
