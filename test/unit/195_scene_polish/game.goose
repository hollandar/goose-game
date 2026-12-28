// M5-T1 unit: entity & hierarchy polish — the PLAN criteria plus the
// component/bulk surface:
//   A. set_parent with keep_world: the world pose survives the move
//      (matrix tolerance — the bake is a TRS decompose round-trip),
//      under a rotated+scaled parent; the detach bake too; the
//      keep_world=false path follows the new parent; the validation
//      matches transform_set (self/cycle/dead/Transform-less parents,
//      singular parent worlds);
//   B. the Name component: set/get round-trip, the 64-byte truncation
//      (the inline capacity), find_by_name, remove, dead-handle
//      refusals; the v4 save (names serialize — a named entity
//      round-trips its name);
//   C. the free list + stale-handle reuse: LIFO slot reuse with the
//      bumped generation (the old handle stays dead — R-ENT-1), clear
//      resets the arena;
//   D. bulk delete (entity_delete_many) + the EV_ENTITY_DESTROYED
//      event (one per delete, the dead handle rides along).
//
// Pure Goose, no window, no Vulkan — environment-independent like
// 110_scene. Deterministic stdout vs. expected.txt.
import engine from "../../..";
import engine.scene;
import std;
import vec;
import mat;
import quat;
import math; // PI

fn near(a: f64, b: f64, tol: f64) -> bool {
    let d = a - b;
    if d < 0.0 { return -d < tol; }
    return d < tol;
}

fn near3(a: vec3<f64>, b: vec3<f64>, tol: f64) -> bool {
    return near(a.x, b.x, tol) && near(a.y, b.y, tol) && near(a.z, b.z, tol);
}

fn near4(a: vec4<f64>, b: vec4<f64>, tol: f64) -> bool {
    return near(a.x, b.x, tol) && near(a.y, b.y, tol)
        && near(a.z, b.z, tol) && near(a.w, b.w, tol);
}

fn nearm(a: vec4<f64>[4], b: vec4<f64>[4], tol: f64) -> bool {
    var k: i64 = 0;
    while k < 4 {
        if !near4(a[k], b[k], tol) { return false; }
        k += 1;
    }
    return true;
}

fn xyz(v: vec4<f64>) -> vec3<f64> { vec3<f64> { v.x, v.y, v.z } }

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

// The keep_world tolerance: the bake is inverse(parent_world) * world
// decomposed back to TRS — exact arithmetic would round-trip to the
// bit, f64 rounding does not (the PLAN's "matrix tolerance"). 1e-9 is
// ~7 orders past the rounding of a well-conditioned chain.
const TOL: f64 = 1.0e-9;

// A local transform helper (pos + yaw + scale).
fn local_at(x: f64, y: f64, z: f64, yaw: f64, s: f64) -> scene::Transform {
    var t = scene::Transform { .. };
    t.pos = vec3<f64> { x, y, z };
    t.rot = angle_axis(yaw, vec3<f64> { 0.0, 1.0, 0.0 });
    t.scale = vec3<f64> { s, s, s };
    return t;
}

// --- suite A: set_parent + keep_world ---------------------------------------------

fn suite_a() {
    scene::clear();

    // The chain: root (translated, yawed, scaled 2x) -> child -> grand.
    // The root's non-uniform-ish TRS is what makes the bake meaningful
    // (an identity parent would bake to nothing).
    let root = scene::entity_new();
    var rt = local_at(1.0, 2.0, 3.0, PI / 4.0, 2.0);
    rt.parent = scene::ENTITY_NONE;
    check("A root transform", scene::transform_set(root, rt) == 0);

    let child = scene::entity_new();
    var ct = local_at(0.5, 0.0, 0.0, 0.0, 1.0);
    ct.parent = root;
    check("A child transform", scene::transform_set(child, ct) == 0);

    let grand = scene::entity_new();
    var gt = local_at(0.0, 0.25, 0.0, PI / 6.0, 0.5);
    gt.parent = child;
    check("A grand transform", scene::transform_set(grand, gt) == 0);

    let w0c, okc = scene::world_transform_get(child);
    let w0g, okg = scene::world_transform_get(grand);
    check("A worlds built", okc && okg);

    // The new parent: translated + yawed (no scale — the bake's inverse
    // stays well-conditioned).
    let p2 = scene::entity_new();
    var p2t = local_at(-2.0, 1.0, 0.5, PI / 3.0, 1.0);
    p2t.parent = scene::ENTITY_NONE;
    check("A p2 transform", scene::transform_set(p2, p2t) == 0);

    // keep_world attach: the worlds survive the move (child AND the
    // grand riding along — the subtree re-dirties and recomputes).
    check("A reparent keep_world", scene::set_parent(child, p2, true) == 0);
    let w1c, ok1 = scene::world_transform_get(child);
    let w1g, ok2 = scene::world_transform_get(grand);
    check("A worlds readable", ok1 && ok2);
    check("A child world preserved", nearm(w1c.matrix, w0c.matrix, TOL));
    check("A grand world preserved", nearm(w1g.matrix, w0g.matrix, TOL));
    // The local actually changed (the bake wrote a new local).
    let ct1, _ = scene::transform_get(child);
    check("A local baked", !near3(ct1.pos, vec3<f64> { 0.5, 0.0, 0.0 }, 1.0e-12));
    // The links moved: the child is under p2, gone from root's list.
    check("A parent is p2", ct1.parent == p2);

    // keep_world detach: the world bakes into the local, stays put.
    check("A detach keep_world", scene::set_parent(child, scene::ENTITY_NONE, true) == 0);
    let w2c, _ = scene::world_transform_get(child);
    check("A world preserved on detach", nearm(w2c.matrix, w0c.matrix, TOL));
    let ct2, _ = scene::transform_get(child);
    check("A detached", ct2.parent == scene::ENTITY_NONE);

    // keep_world=false: the local stays, the world follows the parent.
    // (The local is the baked one from the detach; the world must equal
    // p2_world * that local — recomputed here, not hardcoded.)
    check("A reparent plain", scene::set_parent(child, p2, false) == 0);
    let w3c, _ = scene::world_transform_get(child);
    let wp2, _ = scene::world_transform_get(p2);
    let ct3, _ = scene::transform_get(child);
    let expect = mul(wp2.matrix, compose(ct3.pos, ct3.rot, ct3.scale));
    check("A plain reparent follows parent", nearm(w3c.matrix, expect, TOL));
    check("A plain reparent changed world", !nearm(w3c.matrix, w0c.matrix, TOL));

    // Validation: self, cycle, dead parent, Transform-less parent.
    check("A self rejected", scene::set_parent(root, root, false) == scene::ERR_BAD_ARG);
    // root -> (child left) ; build a fresh chain for the cycle: c1 -> c2.
    let c1 = scene::entity_new();
    var t1 = scene::Transform { .. };
    t1.parent = scene::ENTITY_NONE;
    scene::transform_set(c1, t1);
    let c2 = scene::entity_new();
    var t2 = scene::Transform { .. };
    t2.parent = c1;
    scene::transform_set(c2, t2);
    check("A cycle rejected", scene::set_parent(c1, c2, false) == scene::ERR_BAD_ARG);
    check("A dead parent rejected",
          scene::set_parent(c1, 99999999, false) == scene::ERR_NO_ENTITY);
    let bare = scene::entity_new(); // no Transform at all
    check("A Transform-less parent rejected",
          scene::set_parent(c1, bare, false) == scene::ERR_BAD_ARG);
    check("A dead entity rejected",
          scene::set_parent(99999999, p2, false) == scene::ERR_NO_ENTITY);
    check("A no-Transform entity rejected",
          scene::set_parent(bare, p2, false) == scene::ERR_NO_COMPONENT);

    // A singular parent world (zero scale) is rejected — its inverse
    // does not exist.
    let sing = scene::entity_new();
    var st = scene::Transform { .. };
    st.scale = vec3<f64> { 0.0, 1.0, 1.0 };
    st.parent = scene::ENTITY_NONE;
    scene::transform_set(sing, st);
    check("A singular parent rejected",
          scene::set_parent(c2, sing, true) == scene::ERR_BAD_ARG);

    // The grand is still under the child (the moves above never touched
    // it) — and the whole forest is still acyclic + consistent.
    let gt2, ok3 = scene::transform_get(grand);
    check("A grand untouched", ok3 && gt2.parent == child);

    scene::clear();
}

// --- suite B: the Name component ---------------------------------------------------

fn suite_b() {
    scene::clear();

    let e = scene::entity_new();
    check("B name_set", scene::name_set(e, "crate_stack") == 0);
    let n, ok = scene::name_get(e);
    check("B name_get ok", ok && n.len == 11);
    check("B name round-trip", n[0] == 'c' && n[1] == 'r' && n[10] == 'k');
    check("B find_by_name", scene::find_by_name("crate_stack") == e);
    check("B find misses", scene::find_by_name("nope") == scene::ENTITY_NONE);

    // The empty name is a name (the mask distinguishes it from none).
    check("B empty name", scene::name_set(e, "") == 0);
    let n0, ok0 = scene::name_get(e);
    check("B empty round-trip", ok0 && n0.len == 0);
    check("B find empty", scene::find_by_name("") == e);

    // The truncation: 100 bytes in, NAME_MAX (64) out — the overflow
    // drops, it does not fail.
    var big: u8[>..] = [];
    var i: i64 = 0;
    while i < 100 { big.push((65 + (i % 26)) as u8); i += 1; }
    check("B long name set", scene::name_set(e, big) == 0);
    let nb, okb = scene::name_get(e);
    check("B truncated to 64", okb && nb.len == 64);
    check("B truncation keeps the head", nb[0] == 65 && nb[63] == big[63]);
    // find_by_name truncates its input the same way — the stored (and
    // the queried) bytes agree.
    check("B find truncated", scene::find_by_name(big) == e);

    // Unnamed entities + dead handles refuse.
    let bare = scene::entity_new();
    let _, ok2 = scene::name_get(bare);
    check("B unnamed is false", !ok2);
    check("B name_remove on unnamed",
          scene::name_remove(bare) == scene::ERR_NO_COMPONENT);
    check("B name_set on dead",
          scene::name_set(99999999, "x") == scene::ERR_NO_ENTITY);
    let _, okd = scene::name_get(99999999);
    check("B name_get on dead", !okd);

    // Remove kills the name; the entity survives.
    check("B name_remove", scene::name_remove(e) == 0);
    let _, ok3 = scene::name_get(e);
    check("B name gone", !ok3);
    check("B find gone", scene::find_by_name("crate_stack") == scene::ENTITY_NONE);

    // Delete takes the name with it (the slot clears).
    let d = scene::entity_new();
    scene::name_set(d, "temp");
    scene::entity_delete(d);
    check("B deleted name gone", scene::find_by_name("temp") == scene::ENTITY_NONE);

    // v4 (M5-T3): names serialize — a named entity round-trips WITH its
    // name (the record carries the Name payload after RigidBody).
    scene::clear(); // isolate: one named entity in the file
    let s = scene::entity_new();
    scene::name_set(s, "saved?");
    var t = scene::Transform { .. };
    t.pos = vec3<f64> { 1.0, 2.0, 3.0 };
    scene::transform_set(s, t);
    let bytes = scene::save();
    scene::clear();
    check("B load ok", scene::load(bytes) == 0);
    check("B entity survived", scene::entity_count() == 1);
    let n4, ok4 = scene::name_get(scene::entity_at(0));
    check("B name serialized (v4)", ok4 && n4.len == 6 && n4[0] == 's' && n4[5] == '?');
    // The component survived the round-trip (the mask kept Transform).
    let _, tok5 = scene::transform_get(scene::entity_at(0));
    check("B transform serialized", tok5);

    scene::clear();
}

// --- suite C: the free list + stale-handle reuse ------------------------------------

fn suite_c() {
    scene::clear();

    let a = scene::entity_new();
    let b = scene::entity_new();
    let c = scene::entity_new();
    check("C three entities", scene::entity_count() == 3);

    // Delete b, reuse: the new entity takes b's slot with the bumped
    // generation — b's handle stays dead everywhere (R-ENT-1).
    check("C delete b", scene::entity_delete(b));
    let d = scene::entity_new();
    check("C reuse takes the slot", scene::entity_index(d) == scene::entity_index(b));
    check("C generation bumped", scene::entity_generation(d) > scene::entity_generation(b));
    check("C old handle dead", !scene::entity_valid(b));
    let _, tok = scene::transform_get(b);
    check("C stale transform_get", !tok);
    let _, nok = scene::name_get(b);
    check("C stale name_get", !nok);
    check("C stale name_set", scene::name_set(b, "x") == scene::ERR_NO_ENTITY);
    check("C stale set_parent", scene::set_parent(b, d, false) == scene::ERR_NO_ENTITY);
    // The new occupant is fully clean (the slot_assign path).
    let _, dok = scene::name_get(d);
    check("C reuse starts clean", !dok && scene::component_mask(d) == 0);

    // LIFO: delete a then c — the next entities come back c's slot
    // first, then a's.
    check("C delete a", scene::entity_delete(a));
    check("C delete c", scene::entity_delete(c));
    let e1 = scene::entity_new();
    let e2 = scene::entity_new();
    check("C LIFO pops newest", scene::entity_index(e1) == scene::entity_index(c));
    check("C LIFO then older", scene::entity_index(e2) == scene::entity_index(a));
    check("C count right", scene::entity_count() == 3); // d, e1, e2

    // clear resets the arena AND the free list (the ground truth after
    // a load: the linear scan, no stale entries).
    scene::clear();
    check("C clear empties", scene::entity_count() == 0);
    let f = scene::entity_new();
    check("C post-clear create", f != scene::ENTITY_NONE);
    check("C post-clear count", scene::entity_count() == 1);
    check("C post-clear find clean",
          scene::find_by_name("crate_stack") == scene::ENTITY_NONE);

    // Component cleanup (R-ENT-7): an entity that carried components
    // dies completely — every component query on the dead handle fails,
    // and the reused slot (LIFO: g's slot is the free-list top) starts
    // with an empty component mask (no stale components leak in).
    let g = scene::entity_new();
    check("C loaded created", g != scene::ENTITY_NONE);
    check("C loaded transform", scene::transform_set(g, scene::Transform { .. }) == 0);
    check("C loaded name", scene::name_set(g, "loaded-crate") == 0);
    check("C loaded light", scene::light_set(g, scene::Light { .. }) == 0);
    check("C loaded rigid body", scene::rigid_body_set(g, scene::RigidBody { .. }) == 0);
    check("C loaded mask set", scene::component_mask(g) != 0);
    check("C loaded delete", scene::entity_delete(g));
    let _, t_ok = scene::transform_get(g);
    let _, n_ok = scene::name_get(g);
    let _, l_ok = scene::light_get(g);
    let _, r_ok = scene::rigid_body_get(g);
    check("C dead: all component queries fail", !t_ok && !n_ok && !l_ok && !r_ok);
    let h = scene::entity_new();
    check("C reuse takes the loaded slot",
          scene::entity_index(h) == scene::entity_index(g));
    check("C reused slot mask empty", scene::component_mask(h) == 0);
    check("C post-cleanup count", scene::entity_count() == 2); // f + h

    scene::clear();
}

// --- suite D: bulk delete + the destroyed event --------------------------------------

fn suite_d() {
    scene::clear();
    scene::event_clear();

    var list: u32[>..] = [];
    var i: i64 = 0;
    while i < 5 { list.push(scene::entity_new()); i += 1; }
    check("D five entities", scene::entity_count() == 5);
    // Consume the five SPAWNED announcements (M5-T7: entity_new emits
    // them) — this suite's event assertions are about the DESTROYED
    // family (202_events covers spawn exactly-once).
    scene::event_clear();

    // One delete up front (it emits its event too — the count check
    // below accounts for it) so the bulk list has a stale handle.
    check("D single delete", scene::entity_delete(list[4]));
    check("D count after single", scene::entity_count() == 4);

    // Bulk delete with junk in the list (ENTITY_NONE, a stale handle,
    // a duplicate): the valid ones go, the rest are skipped — the
    // count is the honest number deleted.
    var victims: u32[>..] = [];
    victims.push(list[0]);
    victims.push(scene::ENTITY_NONE);
    victims.push(list[4]); // stale (deleted above)
    victims.push(list[1]);
    victims.push(list[1]); // duplicate
    check("D delete_many count", scene::entity_delete_many(victims) == 2);
    check("D count after bulk", scene::entity_count() == 2);
    check("D listed survivors live", scene::entity_valid(list[2]) && scene::entity_valid(list[3]));
    check("D listed victims dead", !scene::entity_valid(list[0]) && !scene::entity_valid(list[1]));

    // The event family: one EV_ENTITY_DESTROYED per delete, the dead
    // handle rides along — the single delete of list[4] + the two bulk
    // deletes (list[0], list[1]) = 3 events since the clear.
    check("D event count", scene::event_count() == 3);
    let evs = scene::event_drain();
    check("D drained", evs.len == 3);
    var all_destroyed = true;
    var k: i64 = 0;
    while k < evs.len {
        if evs[k].kind != scene::EV_ENTITY_DESTROYED { all_destroyed = false; }
        k += 1;
    }
    check("D kinds", all_destroyed);
    check("D carries the dead handle",
          evs[0].entity == list[4] && evs[1].entity == list[0] && evs[2].entity == list[1]);

    // Unknown kinds still refuse.
    check("D unknown kind", scene::event_emit(999, 0, 0, 0.0) == scene::ERR_BAD_ARG);

    scene::clear();
    scene::event_clear();
}

fn main() {
    suite_a();
    suite_b();
    suite_c();
    suite_d();
    print("scene polish ok");
}