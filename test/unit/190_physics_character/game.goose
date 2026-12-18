// M4-T6 integration gate: the character controller (R-PHY-5) through
// physics.goose — the PLAN criteria plus the policy details:
//   A. walk up a 30-degree slope (allowed) and a 45-degree slope
//      (blocked) — the slope limit lives in Jolt's ExtendedUpdate;
//   B. auto-step over a 20 cm ledge (step_up 0.4 climbs it, 0 blocks);
//   C. the jump arc apex matches the ballistic estimate within the
//      semi-implicit-Euler tolerance, and the character lands;
//   D. no wall penetration under sprint (position probe);
//   E. the character_move policy: jump is grounded-only, fly takes the
//      wish as the full velocity, teleport zeroes velocity, the ground
//      state transitions InAir -> OnGround, invalid handles refuse.
//
// Pure CPU: no window, no Vulkan. Deterministic stdout vs. expected.txt
// (Jolt is bit-deterministic in-process, the T3 gate).
import engine from "../../..";
import engine.scene;
import engine.physics;
import vec;
import quat; // angle_axis (the rotated ramp)
import math; // radians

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

// A static box body from a scene entity (the fixture pattern 180 uses).
fn add_box(world: u64, pos: vec3<f64>, rot: quat<f64>, half: vec3<f64>) -> u64 {
    let e = scene::entity_new();
    var t = scene::Transform { .. };
    t.pos = pos;
    t.rot = rot;
    scene::transform_set(e, t);
    scene::rigid_body_set(e, scene::RigidBody {
        shape: scene::SHAPE_BOX,
        dims:  half,
        motion: scene::MOTION_STATIC });
    return physics::body_add(world, e);
}

/// The ramp fixture: a big box rotated `deg` about +Z so its top face
/// is the plane y = tan(deg) x (through the origin, rising toward +x).
fn add_ramp(world: u64, deg: f64) -> u64 {
    let cy = -0.5 / cos(radians(deg));
    return add_box(world, vec3<f64> { 0.0, cy, 0.0 },
                   angle_axis(radians(deg), vec3<f64> { 0.0, 0.0, 1.0 }),
                   vec3<f64> { 20.0, 0.5, 20.0 });
}

fn character_at(world: u64, pos: vec3<f64>, slope_deg: f64) -> u64 {
    let ch = physics::character_create(world, pos, quat<f64> { 0, 0, 0, 1 },
        physics::CharacterParams { max_slope_deg: slope_deg, .. });
    check("character_create", ch != 0);
    return ch;
}

// --- suite A: the slope limit -------------------------------------------------

fn suite_a() {
    let world = physics::world_create();
    check("A world", world != 0);

    // 30 degrees with a 40-degree limit: walkable. The character climbs
    // and stays on the surface (the grounded push keeps contact).
    check("A ramp30", add_ramp(world, 30.0) != 0);
    let ch = character_at(world, vec3<f64> { 0.0, 0.0, 0.0 }, 40.0);
    var on_ground = true;
    var i = 0;
    while i < 90 {
        physics::character_move(world, ch, 1.0 / 60.0,
                                vec3<f64> { 3.0, 0.0, 0.0 },
                                physics::MoveParams { .. });
        if physics::character_get_ground_state(world, ch) != physics::GROUND_ON_GROUND {
            on_ground = false;
        }
        i += 1;
    }
    check("A 30deg never lost ground", on_ground);
    let p = physics::character_get_position(world, ch);
    check("A 30deg climbed", p.x > 3.0 && p.y > 1.5);
    let surface = tan(radians(30.0)) * p.x;
    check("A 30deg on the surface", near(p.y, surface, 0.2));

    // 45 degrees: too steep — the character must not climb it.
    physics::world_reset(world);
    check("A world re-simulates", physics::world_body_count(world) == 0);
    check("A ramp45", add_ramp(world, 45.0) != 0);
    let ch2 = character_at(world, vec3<f64> { 0.0, 0.0, 0.0 }, 40.0);
    i = 0;
    while i < 90 {
        physics::character_move(world, ch2, 1.0 / 60.0,
                                vec3<f64> { 3.0, 0.0, 0.0 },
                                physics::MoveParams { .. });
        i += 1;
    }
    let p2 = physics::character_get_position(world, ch2);
    check("A 45deg blocked (x)", p2.x < 1.0);
    check("A 45deg blocked (y)", p2.y < 0.6);
    check("A 45deg did not sink", p2.y > -1.0);

    physics::world_destroy(world);
}

// --- suite B: auto-step over a 20 cm ledge --------------------------------------

fn suite_b() {
    let world = physics::world_create();
    check("B world", world != 0);

    // The ledge: 0.2 m top, spanning x = 1..11.
    check("B ledge", add_box(world, vec3<f64> { 6.0, 0.1, 0.0 },
                             quat<f64> { 0, 0, 0, 1 },
                             vec3<f64> { 5.0, 0.1, 5.0 }) != 0);
    check("B floor", add_box(world, vec3<f64> { 0.0, -0.5, 0.0 },
                             quat<f64> { 0, 0, 0, 1 },
                             vec3<f64> { 20.0, 0.5, 20.0 }) != 0);

    // step_up 0.4 > 0.2: over the ledge, ending on top of it.
    let ch = character_at(world, vec3<f64> { 0.0, 0.0, 0.0 }, 40.0);
    var i = 0;
    while i < 120 {
        physics::character_move(world, ch, 1.0 / 60.0,
                                vec3<f64> { 3.0, 0.0, 0.0 },
                                physics::MoveParams { .. });
        i += 1;
    }
    let p = physics::character_get_position(world, ch);
    check("B stepped over (x)", p.x > 3.0);
    check("B on the 0.2 m top", p.y > 0.1 && p.y < 0.4);
    check("B grounded on top",
          physics::character_get_ground_state(world, ch) == physics::GROUND_ON_GROUND);

    // step_up 0: the ledge blocks.
    physics::world_reset(world);
    check("B ledge2", add_box(world, vec3<f64> { 6.0, 0.1, 0.0 },
                              quat<f64> { 0, 0, 0, 1 },
                              vec3<f64> { 5.0, 0.1, 5.0 }) != 0);
    check("B floor2", add_box(world, vec3<f64> { 0.0, -0.5, 0.0 },
                              quat<f64> { 0, 0, 0, 1 },
                              vec3<f64> { 20.0, 0.5, 20.0 }) != 0);
    let ch2 = physics::character_create(world, vec3<f64> { 0.0, 0.0, 0.0 },
        quat<f64> { 0, 0, 0, 1 },
        physics::CharacterParams { step_up: 0.0, .. });
    check("B char2", ch2 != 0);
    i = 0;
    while i < 120 {
        physics::character_move(world, ch2, 1.0 / 60.0,
                                vec3<f64> { 3.0, 0.0, 0.0 },
                                physics::MoveParams { .. });
        i += 1;
    }
    let p2 = physics::character_get_position(world, ch2);
    check("B blocked at the face (x)", p2.x < 1.0 && p2.x > -0.5);
    check("B never rose", p2.y > -0.1 && p2.y < 0.1);

    physics::world_destroy(world);
}

// --- suite C: the jump arc -------------------------------------------------------

fn suite_c() {
    let world = physics::world_create();
    check("C world", world != 0);
    check("C floor", add_box(world, vec3<f64> { 0.0, -0.5, 0.0 },
                             quat<f64> { 0, 0, 0, 1 },
                             vec3<f64> { 20.0, 0.5, 20.0 }) != 0);
    let ch = character_at(world, vec3<f64> { 0.0, 0.0, 0.0 }, 40.0);

    // Settle: a few zero-wish frames ground the character (the first
    // frame is ballistic — the ground state starts InAir).
    var i = 0;
    while i < 5 {
        physics::character_move(world, ch, 1.0 / 60.0, vec3<f64> { 0.0, 0.0, 0.0 },
                                physics::MoveParams { .. });
        i += 1;
    }
    check("C grounded before the jump",
          physics::character_get_ground_state(world, ch) == physics::GROUND_ON_GROUND);
    let y0 = physics::character_get_position(world, ch).y;

    // Jump: one frame with the edge, then ballistic until landing.
    physics::character_move(world, ch, 1.0 / 60.0, vec3<f64> { 0.0, 0.0, 0.0 },
        physics::MoveParams { jump: true, jump_speed: 5.0, .. });
    var apex = y0;
    var landed = false;
    i = 0;
    while i < 150 && !landed {
        let p = physics::character_get_position(world, ch);
        if p.y > apex { apex = p.y; }
        physics::character_move(world, ch, 1.0 / 60.0, vec3<f64> { 0.0, 0.0, 0.0 },
                                physics::MoveParams { .. });
        if i > 10 && physics::character_get_ground_state(world, ch) == physics::GROUND_ON_GROUND {
            landed = true;
        }
        i += 1;
    }
    let rise = apex - y0;
    // Ballistic estimate v0^2 / 2g = 1.274 m; the semi-implicit Euler
    // apex lands ~4 cm above it (30-step sum), so the gate brackets
    // [1.15, 1.45].
    check("C apex matches ballistic", rise > 1.15 && rise < 1.45);
    check("C landed", landed);
    let pf = physics::character_get_position(world, ch);
    check("C landed back at the floor", near(pf.y, y0, 0.1));
    check("C apex was airborne", apex > y0 + 1.0);

    physics::world_destroy(world);
}

// --- suite D: sprint into a wall --------------------------------------------------

fn suite_d() {
    let world = physics::world_create();
    check("D world", world != 0);
    check("D floor", add_box(world, vec3<f64> { 0.0, -0.5, 0.0 },
                             quat<f64> { 0, 0, 0, 1 },
                             vec3<f64> { 20.0, 0.5, 20.0 }) != 0);
    // Wall: face at x = 4.5.
    check("D wall", add_box(world, vec3<f64> { 5.0, 3.0, 0.0 },
                            quat<f64> { 0, 0, 0, 1 },
                            vec3<f64> { 0.5, 3.0, 5.0 }) != 0);
    let ch = character_at(world, vec3<f64> { 0.0, 0.0, 0.0 }, 40.0);

    // Sprint (10 m/s) for 2 s: 20 m of travel, capsule radius 0.4 —
    // the position must stay short of the face.
    var i = 0;
    while i < 120 {
        physics::character_move(world, ch, 1.0 / 60.0,
                                vec3<f64> { 10.0, 0.0, 0.0 },
                                physics::MoveParams { .. });
        i += 1;
    }
    let p = physics::character_get_position(world, ch);
    check("D reached the wall", p.x > 3.5);
    check("D no penetration", p.x < 4.15);
    check("D did not climb", p.y > -0.1 && p.y < 0.1);

    physics::world_destroy(world);
}

// --- suite E: policy details -------------------------------------------------------

fn suite_e() {
    let world = physics::world_create();
    check("E world", world != 0);
    check("E floor", add_box(world, vec3<f64> { 0.0, -0.5, 0.0 },
                             quat<f64> { 0, 0, 0, 1 },
                             vec3<f64> { 20.0, 0.5, 20.0 }) != 0);

    // Refusals: bad params, invalid handle, dt guard.
    let bad = physics::character_create(world, vec3<f64> { 0.0, 0.0, 0.0 },
        quat<f64> { 0, 0, 0, 1 }, physics::CharacterParams { radius: 0.0, .. });
    check("E radius 0 refused", bad == 0);
    check("E move on invalid handle", physics::character_move(world, 0, 1.0 / 60.0,
          vec3<f64> { 1.0, 0.0, 0.0 }, physics::MoveParams { .. }) == -1);
    check("E valid flags it", !physics::character_valid(world, 0));

    // Ground state: a character in the air reads InAir, lands OnGround.
    let ch = character_at(world, vec3<f64> { 0.0, 3.0, 0.0 }, 40.0);
    check("E count", physics::character_count(world) == 1);
    physics::character_teleport(world, ch, vec3<f64> { 0.0, 3.0, 0.0 });
    var v = physics::character_get_velocity(world, ch);
    check("E teleport zeroes velocity", v.x == 0.0 && v.y == 0.0 && v.z == 0.0);
    var p = physics::character_get_position(world, ch);
    check("E teleport moved", near(p.y, 3.0, 1e-3));

    // dt <= 0 is a no-op (position unchanged).
    physics::character_move(world, ch, 0.0, vec3<f64> { 5.0, 0.0, 0.0 },
                            physics::MoveParams { .. });
    p = physics::character_get_position(world, ch);
    check("E dt 0 no-op", near(p.x, 0.0, 1e-6));

    // Fall: airborne (gravity integrates), then grounded on the floor.
    var airborne = false;
    var grounded = false;
    var i = 0;
    while i < 120 && !grounded {
        physics::character_move(world, ch, 1.0 / 60.0, vec3<f64> { 0.0, 0.0, 0.0 },
                                physics::MoveParams { .. });
        let st = physics::character_get_ground_state(world, ch);
        if st != physics::GROUND_ON_GROUND { airborne = true; }
        if st == physics::GROUND_ON_GROUND { grounded = true; }
        i += 1;
    }
    check("E was airborne", airborne);
    check("E landed", grounded);
    p = physics::character_get_position(world, ch);
    check("E rests at the floor", p.y > -0.05 && p.y < 0.1);
    let n = physics::character_get_ground_normal(world, ch);
    check("E ground normal up", n.y > 0.99);

    // Mid-air jump does nothing (the jump is grounded-only).
    physics::character_teleport(world, ch, vec3<f64> { 0.0, 2.0, 0.0 });
    physics::character_move(world, ch, 1.0 / 60.0, vec3<f64> { 0.0, 0.0, 0.0 },
        physics::MoveParams { jump: true, jump_speed: 5.0, .. });
    v = physics::character_get_velocity(world, ch);
    check("E mid-air jump ignored", v.y < 0.0); // gravity, not +5

    // Fly: the wish is the full velocity (no gravity).
    physics::character_teleport(world, ch, vec3<f64> { 0.0, 2.0, 0.0 });
    physics::character_move(world, ch, 1.0 / 60.0, vec3<f64> { 1.0, 2.0, 0.0 },
        physics::MoveParams { fly: true, .. });
    v = physics::character_get_velocity(world, ch);
    check("E fly takes the wish", near(v.x, 1.0, 1e-3) && near(v.y, 2.0, 1e-3));
    p = physics::character_get_position(world, ch);
    check("E fly rose", p.y > 2.0);

    // Destroy: invalid everywhere; the count drops.
    physics::character_destroy(world, ch);
    check("E destroy invalidates", !physics::character_valid(world, ch));
    check("E count after destroy", physics::character_count(world) == 0);
    check("E move after destroy", physics::character_move(world, ch, 1.0 / 60.0,
          vec3<f64> { 1.0, 0.0, 0.0 }, physics::MoveParams { .. }) == -1);

    physics::world_destroy(world);
}

fn main() {
    suite_a();
    suite_b();
    suite_c();
    suite_d();
    suite_e();
    print("physics character ok");
}