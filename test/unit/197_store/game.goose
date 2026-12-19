// M5-T2 unit: generic component stores (DESIGN §10.3, ADR-07) against the
// REAL entity arena — the game-side pattern the spike validated, now with
// the engine's generation scheme doing the validation:
//   A. two game component types in ONE module's generic store, two
//      independent Store<T> values (cross-module monomorphization: the
//      structs below are the game's, scene::store_* is the engine's);
//      set/get round-trip, per-type counts;
//   B. delete safety (M5-T1's R-ENT-1 extends to game components): a
//      deleted entity's entries go stale (unreachable), the surviving
//      entity's entry is untouched;
//   C. slot reuse: a recycled slot's old entry stays unreachable (the
//      stamp no longer matches), a fresh write lands, the dead handle
//      stays dead;
//   D. each_with: visits exactly the live entries, skips stale ones, and
//      mutates the component IN PLACE through the val& the block receives;
//   E. store_remove detaches; F. store_clear empties;
//   G. scene::clear() retires every entry (the handles die);
//   H. store_set refuses invalid / dead handles.
//
// Pure Goose, no window, no Vulkan — environment-independent like
// 195_scene_polish. Deterministic stdout vs. expected.txt.
import engine from "../../..";
import engine.scene;
import std;

// The game's own component structs — scene::store_* instantiates over
// them from a different module (the cross-module case ADR-07 verified).
struct Pickup { value: i64 = 0, collected: bool = false }
struct Health { amount: i64 = 0 }

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

fn main() {
    // --- A. two types, two stores, cross-module -----------------------------
    var pickups = scene::store_new<Pickup>();
    var health  = scene::store_new<Health>();

    let e1 = scene::entity_new();
    let e2 = scene::entity_new();
    check("A entities valid", scene::entity_valid(e1) && scene::entity_valid(e2));

    check("A set p1", scene::store_set(pickups, e1, Pickup { value: 10 }));
    check("A set p2", scene::store_set(pickups, e2, Pickup { value: 20 }));
    check("A set h1", scene::store_set(health,  e1, Health { amount: 50 }));

    let p1, ok1 = scene::store_get(pickups, e1);
    check("A get p1", ok1 && p1.value == 10 && !p1.collected);
    let p2, ok2 = scene::store_get(pickups, e2);
    check("A get p2", ok2 && p2.value == 20);
    let h1, okh = scene::store_get(health, e1);
    check("A get h1", okh && h1.amount == 50);

    let _, ok_h2 = scene::store_get(health, e2);  // e2 carries no Health
    check("A e2 has no health", !ok_h2);
    check("A counts", scene::store_count(pickups) == 2
                      && scene::store_count(health) == 1);

    // --- B. delete safety: the dead entity's entries go stale ---------------
    scene::entity_delete(e1);
    let _, ok_dp = scene::store_get(pickups, e1);
    let _, ok_dh = scene::store_get(health,  e1);
    check("B pickup stale", !ok_dp);
    check("B health stale", !ok_dh);
    let p2b, ok2b = scene::store_get(pickups, e2);
    check("B survivor intact", ok2b && p2b.value == 20);
    check("B counts after delete", scene::store_count(pickups) == 1);

    // --- C. slot reuse: the old entry never aliases the new occupant --------
    let e3 = scene::entity_new();               // recycles e1's slot, gen bumped
    let _, ok_e3 = scene::store_get(pickups, e3);
    check("C new occupant has no entry", !ok_e3);
    check("C set e3", scene::store_set(pickups, e3, Pickup { value: 99 }));
    let p3, ok3 = scene::store_get(pickups, e3);
    check("C get e3", ok3 && p3.value == 99);
    let _, ok_dead = scene::store_get(pickups, e1);
    check("C dead handle stays dead", !ok_dead);

    // --- D. each_with: live-only walk + in-place mutation through val& ------
    var total: i64 = 0;
    var visits: i64 = 0;
    scene::each_with(pickups) { e, p => {
        visits += 1;
        total += p.value;
        if p.value < 50 { p.value = 50; }       // mutate the component in place
    }; };
    check("D visits live only", visits == 2);   // e2 (20) + e3 (99); e1's slot stale
    check("D total", total == 119);
    let p2c, ok2c = scene::store_get(pickups, e2);
    check("D e2 mutated in place", ok2c && p2c.value == 50);
    let p3c, ok3c = scene::store_get(pickups, e3);
    check("D e3 untouched", ok3c && p3c.value == 99);

    // --- E. store_remove detaches -------------------------------------------
    check("E remove e2", scene::store_remove(pickups, e2));
    let _, ok_e2 = scene::store_get(pickups, e2);
    check("E e2 gone", !ok_e2);
    check("E count", scene::store_count(pickups) == 1);   // only e3 left

    // --- F. store_clear empties ---------------------------------------------
    scene::store_clear(pickups);
    check("F cleared", scene::store_count(pickups) == 0);

    // --- G. scene::clear() retires every entry ------------------------------
    check("G set e3", scene::store_set(pickups, e3, Pickup { value: 7 }));
    let p3d, ok3d = scene::store_get(pickups, e3);
    check("G e3 before clear", ok3d && p3d.value == 7);
    scene::clear();
    let _, ok_e3c = scene::store_get(pickups, e3);
    check("G e3 after clear", !ok_e3c);
    check("G count after clear", scene::store_count(pickups) == 0);

    // --- H. store_set refuses invalid / dead handles ------------------------
    let e4 = scene::entity_new();
    scene::entity_delete(e4);
    check("H refuse ENTITY_NONE", !scene::store_set(pickups, scene::ENTITY_NONE, Pickup { value: 1 }));
    check("H refuse dead handle", !scene::store_set(pickups, e4, Pickup { value: 1 }));

    scene::clear();
    print("store ok");
}