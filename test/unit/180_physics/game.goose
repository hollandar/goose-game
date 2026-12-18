// M4-T4 integration gate: the physics Goose wrapper & ECS sync. The
// four PLAN criteria — a falling sphere's Transform.y decreases
// monotonically then rests (R-PHY-4 basic); teleport moves the body
// (and zeroes its velocities); world_reset clears every body
// (counter == 0, R-PHY-9); component removal destroys the body with
// handle invalidation detected (R-PHY-7) — plus the RigidBody params
// round-trip (friction/restitution readback: the padding-free struct
// mirror reached Jolt intact), the rotated-spawn rotation written back
// through sync, static bodies left alone, and the module surviving an
// init/shutdown cycle.
//
// Pure CPU: no window, no Vulkan — environment-independent like
// 110_scene. Deterministic stdout is compared against expected.txt by
// tools/run_tests.py (Jolt is bit-deterministic in-process, the T3
// gate).
import engine from "../../..";
import engine.scene;
import engine.physics;
import vec;
import quat; // angle_axis (the rotated spawn)
import math; // PI

fn near(a: f64, b: f64, tol: f64) -> bool {
    let d = a - b;
    if d < 0.0 { return -d < tol; }
    return d < tol;
}

fn near3(a: vec3<f64>, b: vec3<f64>, tol: f64) -> bool {
    near(a.x, b.x, tol) && near(a.y, b.y, tol) && near(a.z, b.z, tol)
}

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

fn main() {
    let world = physics::world_create();
    check("world_create", world != 0);
    physics::world_set_gravity(world, vec3<f64> { 0.0, -9.81, 0.0 });

    // --- floor (static) + ball (dynamic sphere), the falling scenario ---
    let floor = scene::entity_new();
    var ft = scene::Transform { .. };
    ft.pos = vec3<f64> { 0.0, -1.0, 0.0 }; // half-extents (20,1,20): top at y=0
    check("floor transform", scene::transform_set(floor, ft) == 0);
    check("floor component", scene::rigid_body_set(floor, scene::RigidBody {
        shape: scene::SHAPE_BOX,
        dims:  vec3<f64> { 20.0, 1.0, 20.0 },
        motion: scene::MOTION_STATIC }) == 0);
    let floor_body = physics::body_add(world, floor);
    check("floor body added", floor_body != 0);
    check("floor body valid", physics::body_valid(world, floor_body));

    let ball = scene::entity_new();
    var bt = scene::Transform { .. };
    bt.pos = vec3<f64> { 0.0, 5.0, 0.0 };
    check("ball transform", scene::transform_set(ball, bt) == 0);
    check("ball component", scene::rigid_body_set(ball, scene::RigidBody {
        shape: scene::SHAPE_SPHERE,
        dims:  vec3<f64> { 0.5, 0.0, 0.0 }, // radius
        friction: 0.6, restitution: 0.0 }) == 0);
    let ball_body = physics::body_add(world, ball);
    check("ball body added", ball_body != 0);
    check("ball body valid", physics::body_valid(world, ball_body));
    // Idempotent re-add: the same live handle comes back.
    check("body_add idempotent", physics::body_add(world, ball) == ball_body);

    // --- criterion 1: the fall is monotonic, then rests -------------------
    // 4 s at 60 Hz: ~0.9 s of free fall, then contact + settle + sleep.
    // "Monotonic" holds up to the solver's first-impact penetration
    // recovery: at this 9.4 m/s impact the contact solver pushes the
    // sphere back out over a few steps (measured 2.4 cm, geometric
    // decay, restitution 0 — constraint solving, not a material
    // bounce). The 5 cm ceiling is 2x the measured recovery and far
    // below what real restitution would produce; the rest gates below
    // catch anything that keeps moving.
    var max_rise = 0.0;
    var prev_y = 5.0;
    var ys: f64[>..] = [];
    for i in 0..240 {
        physics::world_step(world, 1.0 / 60.0);
        physics::sync(world);
        let t, ok = scene::transform_get(ball);
        check("ball transform readable", ok);
        ys.push(t.pos.y);
        var rise = t.pos.y - prev_y;
        if rise > max_rise { max_rise = rise; }
        prev_y = t.pos.y;
    }
    check("fall monotonic (impact recovery <= 5cm)", max_rise <= 0.05);
    let y_final = ys[239];
    // Rest on the floor: the sphere's center sits a radius above y = 0
    // (measured 0.48: the solver keeps ~2 cm of contact slop).
    check("ball rests at y ~= 0.5", y_final > 0.4 && y_final < 0.6);
    // Stillness from step 90 on (settled by ~78): < 2 mm per step
    // (T3's jitter gate).
    var jitter_ok = true;
    for i in 90..240 {
        var d = ys[i] - ys[i - 1];
        if d < 0.0 { d = -d; }
        if d > 0.002 { jitter_ok = false; }
    }
    check("rest is still (no jitter)", jitter_ok);
    // Static bodies are not synced: the floor kept its authored pose.
    let ft2, fok = scene::transform_get(floor);
    check("static body transform untouched", fok && near(ft2.pos.y, -1.0, 1e-12));

    // --- the params round-trip (the struct mirror gate) -------------------
    // friction/restitution came through the marshaled JoltBodyParamsRaw
    // into Jolt and read back — the f32 boundary rounds, so 1e-6.
    let f, fok = physics::body_get_friction(world, ball_body);
    check("friction round-trip", fok && near(f, 0.6, 1e-6));
    let r, rok = physics::body_get_restitution(world, ball_body);
    check("restitution round-trip", rok && near(r, 0.0, 1e-6));

    // --- crate: params + criterion 4 (removal destroys the body) ----------
    let crate = scene::entity_new();
    var ct = scene::Transform { .. };
    ct.pos = vec3<f64> { -3.0, 1.0, 0.0 };
    check("crate transform", scene::transform_set(crate, ct) == 0);
    check("crate component", scene::rigid_body_set(crate, scene::RigidBody {
        shape: scene::SHAPE_BOX,
        dims:  vec3<f64> { 0.5, 0.5, 0.5 },
        mass: 3.0, friction: 0.75, restitution: 0.25 }) == 0);
    let crate_body = physics::body_add(world, crate);
    check("crate body added", crate_body != 0);
    let cf, cfok = physics::body_get_friction(world, crate_body);
    let cr, crok = physics::body_get_restitution(world, crate_body);
    check("crate params round-trip",
          cfok && near(cf, 0.75, 1e-6) && crok && near(cr, 0.25, 1e-6));

    let count_before = physics::world_body_count(world);
    check("body_remove", physics::body_remove(world, crate) == 0);
    check("removed body invalidated", !physics::body_valid(world, crate_body));
    check("body count dropped", physics::world_body_count(world) == count_before - 1);
    check("component gone", !scene::has_component(crate, scene::COMP_RIGID_BODY));
    let _, crate_gone = scene::rigid_body_get(crate);
    check("rigid_body_get after remove -> false", !crate_gone);
    // Edge paths: a deleted entity is ERR_NO_ENTITY; a bare entity (no
    // component, no body) is a successful no-op.
    scene::entity_delete(crate);
    check("body_remove on a deleted entity",
          physics::body_remove(world, crate) == physics::ERR_NO_ENTITY);
    let bare = scene::entity_new();
    check("body_remove without a component", physics::body_remove(world, bare) == 0);
    scene::entity_delete(bare);

    // --- criterion 2: teleport moves the body, zeroes velocities -----------
    // Drop the ball from (3, 4, 0) so it is moving fast when the teleport
    // lands: a preserved velocity would carry it far past the target.
    var tt = scene::Transform { .. };
    tt.pos = vec3<f64> { 3.0, 4.0, 0.0 };
    check("ball to (3,4,0)", scene::transform_set(ball, tt) == 0
          && physics::body_teleport(world, ball) == 0);
    for i in 0..30 {
        physics::world_step(world, 1.0 / 60.0);
        physics::sync(world);
    }
    // Now falling at ~ -4.9 m/s; teleport to (3, 2, 0) and freeze.
    var tt2 = scene::Transform { .. };
    tt2.pos = vec3<f64> { 3.0, 2.0, 0.0 };
    check("ball transform to (3,2,0)", scene::transform_set(ball, tt2) == 0);
    check("teleport to (3,2,0)", physics::body_teleport(world, ball) == 0);
    physics::sync(world);
    let t3, ok3 = scene::transform_get(ball);
    check("teleport moved the body",
          ok3 && near3(t3.pos, vec3<f64> { 3.0, 2.0, 0.0 }, 1e-4));
    // One step from rest: free fall drops ~2.7 mm (semi-implicit Euler).
    // A preserved -4.9 m/s would drop ~82 mm — the gap is the gate.
    physics::world_step(world, 1.0 / 60.0);
    physics::sync(world);
    let t4, ok4 = scene::transform_get(ball);
    check("teleport zeroed the velocities",
          ok4 && t4.pos.y > 1.99 && t4.pos.y < 2.0 && near(t4.pos.x, 3.0, 1e-3));

    // --- rotated spawn: the rotation survives sync's writeback -------------
    let box = scene::entity_new();
    var bt3 = scene::Transform { .. };
    bt3.pos = vec3<f64> { 0.0, 4.0, 0.0 };
    bt3.rot = angle_axis(PI / 2.0, vec3<f64> { 0.0, 1.0, 0.0 }); // yaw 90
    check("box transform", scene::transform_set(box, bt3) == 0);
    check("box component", scene::rigid_body_set(box, scene::RigidBody {
        shape: scene::SHAPE_BOX,
        dims: vec3<f64> { 0.5, 0.5, 0.5 } }) == 0);
    let box_body = physics::body_add(world, box);
    check("rotated box body added", box_body != 0);
    for i in 0..120 {
        physics::world_step(world, 1.0 / 60.0);
        physics::sync(world);
    }
    let t5, ok5 = scene::transform_get(box);
    let s = 0.70710678; // sin/cos(pi/4): the yaw-90 quaternion {0, s, 0, s}
    check("spawn rotation written back (yaw 90 preserved)",
          ok5 && t5.pos.y > 0.4 && t5.pos.y < 0.6
          && t5.rot.x * t5.rot.x < 1e-6 && t5.rot.z * t5.rot.z < 1e-6
          && near(t5.rot.y, s, 1e-3) && near(t5.rot.w, s, 1e-3));

    // --- criterion 3: world_reset clears every body (R-PHY-9) --------------
    check("bodies before reset (floor, ball, box)",
          physics::world_body_count(world) == 3);
    physics::world_reset(world);
    check("reset clears the counter", physics::world_body_count(world) == 0);
    check("ball handle invalidated", !physics::body_valid(world, ball_body));
    check("floor handle invalidated", !physics::body_valid(world, floor_body));
    check("box handle invalidated", !physics::body_valid(world, box_body));
    // Descriptions survive with zeroed handles; sync over the emptied
    // registry is a no-op.
    let rb, rbok = scene::rigid_body_get(ball);
    check("component body zeroed, description kept",
          rbok && rb.body == 0 && rb.shape == scene::SHAPE_SPHERE
          && near(rb.friction, 0.6, 1e-12));
    check("sync after reset", physics::sync(world) == 0);
    // The world is reusable: reset cleared EVERY body (R-PHY-9), so the
    // re-run re-creates the floor too — then the ball falls and rests
    // again, proving the recreated world simulates.
    check("re-add floor after reset", physics::body_add(world, floor) != 0);
    var rt = scene::Transform { .. };
    rt.pos = vec3<f64> { 3.0, 3.0, 0.0 };
    check("ball lifted for the re-run", scene::transform_set(ball, rt) == 0);
    let ball2 = physics::body_add(world, ball);
    check("re-add after reset", ball2 != 0 && physics::body_valid(world, ball2));
    for i in 0..60 {
        physics::world_step(world, 1.0 / 60.0);
        physics::sync(world);
    }
    let t6, ok6 = scene::transform_get(ball);
    check("re-added world simulates (ball rests again)",
          ok6 && t6.pos.y > 0.4 && t6.pos.y < 0.6);

    // --- module lifecycle: shutdown + re-init ------------------------------
    physics::shutdown();
    check("shutdown invalidates the world", physics::world_body_count(world) == 0);
    let world2 = physics::world_create();
    check("world_create after shutdown", world2 != 0);
    physics::world_destroy(world2);
    physics::shutdown();

    print("physics ok");
}
