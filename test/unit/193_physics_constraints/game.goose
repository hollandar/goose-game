// M4-T8 integration gate: constraints & joints (R-PHY-4) through
// physics.goose — the PLAN criteria plus the entity-tied lifecycle:
//   A. a point constraint holds under gravity + a 2000 N·s impulse
//      (the distance probe < 0.1 m over 300 steps, the kick at 150);
//   B. the hinge rotates about its axis (the angle readout grows, the
//      orbit keeps its radius and plane);
//   C. the break force snaps a loaded constraint (the handle goes
//      stale, the body falls free);
//   D. lifecycle: body_remove cascades the constraint (the other body
//      survives, stepping stays clean), world_reset clears every
//      constraint, refusals are safe no-ops.
//
// Pure CPU: no window, no Vulkan. Deterministic stdout vs. expected.txt
// (Jolt is bit-deterministic in-process, the T3 gate).
import engine from "../../..";
import engine.scene;
import engine.physics;
import vec;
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

// The fixture pair: a static anchor box at (0, 2, 0) (half 0.5) and a
// dynamic ball (r 0.5, ~524 kg at Jolt's 1000 kg/m^3) at `ball_pos`.
// Built through the scene + body_add path, so constraint_add_* resolves
// entities to bodies exactly like the game does.
fn fixture(world: u64, ball_pos: vec3<f64>) -> u32, u32, u64 {
    let anchor = scene::entity_new();
    var t = scene::Transform { .. };
    t.pos = vec3<f64> { 0.0, 2.0, 0.0 };
    scene::transform_set(anchor, t);
    scene::rigid_body_set(anchor, scene::RigidBody {
        shape: scene::SHAPE_BOX,
        dims:  vec3<f64> { 0.5, 0.5, 0.5 },
        motion: scene::MOTION_STATIC });
    check("fixture anchor body", physics::body_add(world, anchor) != 0);

    let ball = scene::entity_new();
    t.pos = ball_pos;
    scene::transform_set(ball, t);
    scene::rigid_body_set(ball, scene::RigidBody {
        shape: scene::SHAPE_SPHERE,
        dims:  vec3<f64> { 0.5, 0.0, 0.0 },
        motion: scene::MOTION_DYNAMIC });
    let body = physics::body_add(world, ball);
    check("fixture ball body", body != 0);
    return anchor, ball, body;
}

// --- suite A: the point constraint holds under gravity + impulse ----------------

fn suite_a() {
    let world = physics::world_create();
    check("A world", world != 0);
    let anchor, ball, ball_body = fixture(world, vec3<f64> { 3.0, 4.0, 0.0 });

    // Pin the ball's center at its spawn point: the constraint holds it
    // there against gravity and the kick (the anchor box stays put).
    let c = physics::constraint_add_point(world, anchor, ball,
                                          vec3<f64> { 3.0, 4.0, 0.0 });
    check("A point created", c != 0);
    check("A point valid", physics::constraint_valid(world, c));
    check("A count 1", physics::constraint_count(world) == 1);

    // 300 steps under gravity; the distance probe every 10. A 2000 N·s
    // kick (~3.8 m/s on a 524 kg ball) at step 150: the solver cancels
    // it before integration — the ball never leaves the anchor.
    var step: i32 = 0;
    while step < 300 {
        step += 1;
        if step == 150 {
            physics::body_apply_impulse(world, ball_body,
                                        vec3<f64> { 2000.0, 0.0, 0.0 });
        }
        check("A step", physics::world_step(world, 1.0 / 60.0) == 0);
        if step % 10 == 0 {
            physics::sync(world);
            let t, has = scene::transform_get(ball);
            check("A ball transform", has);
            let dx = t.pos.x - 3.0;
            let dy = t.pos.y - 4.0;
            let dz = t.pos.z - 0.0;
            check("A attached", dx * dx + dy * dy + dz * dz < 0.01);
            check("A unbreakable", physics::constraint_count(world) == 1);
        }
    }

    physics::world_destroy(world);
}

// --- suite B: the hinge rotates about the expected axis -------------------------

fn suite_b() {
    let world = physics::world_create();
    check("B world", world != 0);
    // The ball 2 m from the hinge point (clear of the anchor box), the
    // hinge axis vertical: the orbit is horizontal, so gravity torques
    // the rotation not at all — the spin stays clean.
    let anchor, ball, ball_body = fixture(world, vec3<f64> { 2.0, 2.0, 0.0 });

    let c = physics::constraint_add_hinge(world, anchor, ball,
                                          vec3<f64> { 0.0, 2.0, 0.0 },
                                          vec3<f64> { 0.0, 1.0, 0.0 });
    check("B hinge created", c != 0);
    check("B hinge rest", near(physics::hinge_angle(world, c), 0.0, 1e-3));

    // Spin about the hinge axis. The ball's center sits 2 m off the
    // axis, so a pure spin is INCONSISTENT with the pinned anchor
    // point: the orbital motion needs the matching center velocity
    // v = ω × (center − anchor) = (0,3,0) × (2,0,0) = (0,0,−6). Set
    // both and the ball is already on the constraint manifold — it
    // orbits cleanly instead of the solver projecting the rotation
    // away. An off-axis ω component would be killed by the hinge.
    physics::body_set_angular_velocity(world, ball_body,
                                       vec3<f64> { 0.0, 3.0, 0.0 });
    physics::body_set_linear_velocity(world, ball_body,
                                      vec3<f64> { 0.0, 0.0, -6.0 });

    var step: i32 = 0;
    while step < 60 {
        step += 1;
        check("B step", physics::world_step(world, 1.0 / 60.0) == 0);
    }

    // The angle grew (it is rotating about the axis).
    check("B angle grew", abs(physics::hinge_angle(world, c)) > 0.5);

    // The orbit: the radius from the hinge point is preserved and the
    // plane stays horizontal — a rotation about any other axis (or no
    // constraint at all: gravity would drop the ball) fails these.
    physics::sync(world);
    let t, has = scene::transform_get(ball);
    check("B ball transform", has);
    let dx = t.pos.x - 0.0;
    let dy = t.pos.y - 2.0;
    let dz = t.pos.z - 0.0;
    let r2 = dx * dx + dy * dy + dz * dz;
    check("B radius kept", r2 > 3.61 && r2 < 4.41); // |r − 2| < 0.1
    check("B plane kept", abs(dy) < 0.1);
    check("B moved along the circle", abs(t.pos.x - 2.0) + abs(t.pos.z) > 0.5);

    physics::world_destroy(world);
}

// --- suite C: the break force (the optional flag) --------------------------------

fn suite_c() {
    let world = physics::world_create();
    check("C world", world != 0);
    let anchor, ball, ball_body = fixture(world, vec3<f64> { 3.0, 4.0, 0.0 });
    let _ = ball_body;

    let c = physics::constraint_add_point(world, anchor, ball,
                                          vec3<f64> { 3.0, 4.0, 0.0 });
    check("C point created", c != 0);

    // 10 N break force: the ball's weight (~5134 N) snaps it on the
    // first step — the gravity impulse (~85.6 N·s) far exceeds
    // 10 N * 1/60 s. The handle goes stale (safe no-ops).
    physics::constraint_set_break_force(world, c, 10.0);
    check("C step", physics::world_step(world, 1.0 / 60.0) == 0);
    check("C snapped", !physics::constraint_valid(world, c));
    check("C count 0", physics::constraint_count(world) == 0);

    // The ball falls free (~4.9 m in the next second).
    physics::sync(world);
    let t0, has0 = scene::transform_get(ball);
    check("C ball transform", has0);
    let y0 = t0.pos.y;
    var step: i32 = 0;
    while step < 60 {
        step += 1;
        check("C fall step", physics::world_step(world, 1.0 / 60.0) == 0);
    }
    physics::sync(world);
    let t1, has1 = scene::transform_get(ball);
    check("C ball transform 2", has1);
    check("C fell", t1.pos.y < y0 - 2.0);

    // Break force on a stale handle: a safe no-op.
    physics::constraint_set_break_force(world, c, 100.0);

    physics::world_destroy(world);
}

// --- suite D: the entity-tied lifecycle ------------------------------------------

fn suite_d() {
    let world = physics::world_create();
    check("D world", world != 0);
    let anchor, ball, ball_body = fixture(world, vec3<f64> { 3.0, 4.0, 0.0 });

    let c = physics::constraint_add_point(world, anchor, ball,
                                          vec3<f64> { 3.0, 4.0, 0.0 });
    check("D point created", c != 0);
    check("D count 1", physics::constraint_count(world) == 1);

    // Refusals: an entity without a body here, the same entity twice
    // (the shim rejects same-body pairs). Refusals are logged no-ops.
    let stray = scene::entity_new();
    check("D no-body refused",
          physics::constraint_add_point(world, stray, ball,
                                        vec3<f64> { 3.0, 4.0, 0.0 }) == 0);
    check("D same-entity refused",
          physics::constraint_add_point(world, ball, ball,
                                        vec3<f64> { 3.0, 4.0, 0.0 }) == 0);
    check("D refusals no-op", physics::constraint_count(world) == 1);

    // body_remove cascades: the constraint on a destroyed body dies
    // with it (a constraint holds a raw Body* — never let one dangle),
    // the other body survives, and stepping stays clean.
    physics::body_remove(world, anchor);
    check("D cascade invalid", !physics::constraint_valid(world, c));
    check("D cascade count", physics::constraint_count(world) == 0);
    check("D ball survives", physics::body_valid(world, ball_body));
    check("D step clean", physics::world_step(world, 1.0 / 60.0) == 0);

    // world_reset clears every constraint (R-PHY-9).
    scene::rigid_body_set(anchor, scene::RigidBody {
        shape: scene::SHAPE_BOX,
        dims:  vec3<f64> { 0.5, 0.5, 0.5 },
        motion: scene::MOTION_STATIC });
    check("D anchor re-add", physics::body_add(world, anchor) != 0);
    let c2 = physics::constraint_add_point(world, anchor, ball,
                                           vec3<f64> { 3.0, 4.0, 0.0 });
    check("D second created", c2 != 0);
    physics::world_reset(world);
    check("D reset clears", physics::constraint_count(world) == 0);
    check("D reset invalid", !physics::constraint_valid(world, c2));

    physics::world_destroy(world);
}

fn main() {
    suite_a();
    suite_b();
    suite_c();
    suite_d();
    print("physics constraints ok");
}
