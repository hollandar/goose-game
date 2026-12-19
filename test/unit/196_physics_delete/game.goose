// M5-T1 integration gate: the delete cascade (R-ENT-7's physics half) —
// a deleted entity's Jolt body dies via the registry sweep:
//   A. sweep at world_step: N bodies, one entity deleted -> the count
//      drops at the next step (lazily — the delete itself never
//      touches physics, the layering), the body handle goes invalid,
//      the survivors keep simulating, body_remove still works;
//   B. sweep at sync and tick too (the other two access gates);
//   C. constraints on a deleted body cascade (Jolt's RemoveBody
//      cleans them — no dangling Body*, 193-D's guarantee through the
//      sweep path);
//   D. the immediate path still works: body_remove before the delete
//      (the sweep then finds nothing — no double-destroy);
//   E. characters are NOT registry entries — the sweep leaves them
//      alone (the game destroys them explicitly).
//
// Pure CPU: no window, no Vulkan. Deterministic stdout vs. expected.txt.
import engine from "../../..";
import engine.scene;
import engine.physics;
import vec;
import quat;
import std; // abs

fn near(a: f64, b: f64, tol: f64) -> bool {
    let d = a - b;
    if d < 0.0 { return -d < tol; }
    return d < tol;
}

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

// A dynamic ball entity at pos (half 0.5 sphere), with its body added.
// Returns the entity and its body handle.
fn ball_at(world: u64, pos: vec3<f64>) -> u32, u64 {
    let e = scene::entity_new();
    var t = scene::Transform { .. };
    t.pos = pos;
    scene::transform_set(e, t);
    scene::rigid_body_set(e, scene::RigidBody {
        shape: scene::SHAPE_SPHERE,
        dims:  vec3<f64> { 0.5, 0.0, 0.0 },
        motion: scene::MOTION_DYNAMIC });
    let body = physics::body_add(world, e);
    check("ball body", body != 0);
    return e, body;
}

// --- suite A: the sweep at world_step ----------------------------------------------

fn suite_a() {
    let world = physics::world_create();
    check("A world", world != 0);

    let b1, body1 = ball_at(world, vec3<f64> { 0.0, 5.0, 0.0 });
    let b2, body2 = ball_at(world, vec3<f64> { 3.0, 5.0, 0.0 });
    let b3, body3 = ball_at(world, vec3<f64> { -3.0, 5.0, 0.0 });
    check("A three bodies", physics::world_body_count(world) == 3);
    check("A body handles", body2 != 0 && physics::body_valid(world, body2)
          && physics::body_valid(world, body1) && physics::body_valid(world, body3));

    // Delete b2's entity: the Jolt body lives on until the next access
    // (the delete itself never calls physics — scene has no path to
    // physics, the layering).
    check("A delete", scene::entity_delete(b2));
    check("A lazy: count still 3", physics::world_body_count(world) == 3);
    check("A lazy: still valid", physics::body_valid(world, body2));

    // The step sweeps: the dead entity's body is destroyed here.
    check("A step", physics::world_step(world, 1.0 / 60.0) == 0);
    check("A swept: count 2", physics::world_body_count(world) == 2);
    check("A swept: handle invalid", !physics::body_valid(world, body2));

    // The survivors keep simulating (b1 falls under gravity).
    var step: i32 = 0;
    while step < 60 {
        step += 1;
        check("A step more", physics::world_step(world, 1.0 / 60.0) == 0);
    }
    physics::sync(world);
    let t1, ok1 = scene::transform_get(b1);
    let t3, ok3 = scene::transform_get(b3);
    check("A survivors readable", ok1 && ok3);
    check("A b1 fell", t1.pos.y < 4.0);
    check("A b3 fell", t3.pos.y < 4.0);

    // body_remove on a survivor still works (the immediate path).
    physics::body_remove(world, b1);
    check("A remove: count 1", physics::world_body_count(world) == 1);
    check("A remove: invalid", !physics::body_valid(world, body1));

    physics::world_destroy(world);
}

// --- suite B: the sweep at sync and tick --------------------------------------------

fn suite_b() {
    let world = physics::world_create();
    check("B world", world != 0);
    let b1, _ = ball_at(world, vec3<f64> { 0.0, 5.0, 0.0 });
    let b2, _ = ball_at(world, vec3<f64> { 3.0, 5.0, 0.0 });

    // sync sweeps too.
    scene::entity_delete(b1);
    physics::sync(world);
    check("B sync swept", physics::world_body_count(world) == 1);

    // tick sweeps too (the frame-loop path).
    scene::entity_delete(b2);
    physics::tick(world, 1, 0.0);
    check("B tick swept", physics::world_body_count(world) == 0);

    physics::world_destroy(world);
}

// --- suite C: constraints cascade through the sweep ----------------------------------

fn suite_c() {
    let world = physics::world_create();
    check("C world", world != 0);

    // A static anchor + a dynamic ball pinned by a point constraint.
    let anchor = scene::entity_new();
    var t = scene::Transform { .. };
    t.pos = vec3<f64> { 0.0, 2.0, 0.0 };
    scene::transform_set(anchor, t);
    scene::rigid_body_set(anchor, scene::RigidBody {
        shape: scene::SHAPE_BOX,
        dims:  vec3<f64> { 0.5, 0.5, 0.5 },
        motion: scene::MOTION_STATIC });
    check("C anchor body", physics::body_add(world, anchor) != 0);

    let ball, _ = ball_at(world, vec3<f64> { 2.0, 2.0, 0.0 });
    let c = physics::constraint_add_point(world, anchor, ball,
                                          vec3<f64> { 2.0, 2.0, 0.0 });
    check("C constraint", c != 0 && physics::constraint_count(world) == 1);

    // Delete the ball's entity; the next step destroys its body, and
    // Jolt's RemoveBody cascades the constraint (a constraint holds a
    // raw Body* — never let one dangle; 193-D's guarantee, sweep path).
    check("C delete", scene::entity_delete(ball));
    check("C step", physics::world_step(world, 1.0 / 60.0) == 0);
    check("C constraint gone", !physics::constraint_valid(world, c));
    check("C constraint count", physics::constraint_count(world) == 0);
    check("C anchor survives", physics::world_body_count(world) == 1);
    check("C steps stay clean", physics::world_step(world, 1.0 / 60.0) == 0);

    physics::world_destroy(world);
}

// --- suite D: the immediate path (body_remove first) ---------------------------------

fn suite_d() {
    let world = physics::world_create();
    check("D world", world != 0);
    let b1, body = ball_at(world, vec3<f64> { 0.0, 5.0, 0.0 });
    check("D body", body != 0);

    // The explicit teardown order still works: remove first, delete
    // after. The sweep then finds no registry entry for the dead
    // entity — no double-destroy, stepping stays clean.
    physics::body_remove(world, b1);
    check("D removed", !physics::body_valid(world, body));
    check("D count 0", physics::world_body_count(world) == 0);
    check("D delete", scene::entity_delete(b1));
    check("D step after", physics::world_step(world, 1.0 / 60.0) == 0);
    check("D count stays 0", physics::world_body_count(world) == 0);

    physics::world_destroy(world);
}

// --- suite E: characters are not registry entries ------------------------------------

fn suite_e() {
    let world = physics::world_create();
    check("E world", world != 0);
    let ch = physics::character_create(world, vec3<f64> { 0.0, 0.0, 0.0 },
                                       quat<f64> { 0.0, 0.0, 0.0, 1.0 },
                                       physics::CharacterParams { .. });
    check("E character", ch != 0);
    check("E count 1", physics::character_count(world) == 1);

    // The sweep ignores characters (they live outside the registry —
    // the game destroys them explicitly with character_destroy).
    let e = scene::entity_new(); // an unrelated entity, deleted
    check("E delete", scene::entity_delete(e));
    physics::world_step(world, 1.0 / 60.0);
    check("E character untouched", physics::character_count(world) == 1);

    physics::character_destroy(world, ch);
    check("E destroyed", physics::character_count(world) == 0);
    physics::world_destroy(world);
}

fn main() {
    suite_a();
    suite_b();
    suite_c();
    suite_d();
    suite_e();
    print("physics delete ok");
}