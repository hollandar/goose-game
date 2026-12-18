// M4-T5 integration gate: fixed-step integration & interpolation
// (R-PHY-2). Three suites:
//   A. a simulated variable-dt render loop (the test's own accumulator,
//      jittery dyadic frame times): the interpolated render poses are
//      continuous — monotonic through free fall and never moving more
//      than the physics could have moved in the frame's sim time
//      ("no >1-step jumps").
//   B. the spec's determinism gate: one 600-step seeded scenario run at
//      two frame pacings (flat 60 Hz vs. a jittery 2/0/1/1-step cycle)
//      — the accumulator decouples physics from the render rate, so
//      the post-600-step pose is pacing-independent. Exact pose
//      equality, which is stronger than the hash the spec names.
//   C. slow motion: run() feeds the accumulator scaled dt
//      (raw * time_scale), so half-speed frames halve the step count
//      and quarter-ish the fall (t^2) — simulated here with the same
//      acc -> tick chain.
//
// Pure CPU: no window, no Vulkan. Deterministic stdout vs. expected.txt
// (Jolt is bit-deterministic in-process, the T3 gate).
import engine from "../../..";
import engine.scene;
import engine.physics;
import vec;
import quat; // angle_axis (the tilted slope)
import math; // radians

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

// --- suite A: variable-dt interpolation continuity --------------------------

fn suite_a() {
    let world = physics::world_create();
    check("A world", world != 0);
    physics::world_set_gravity(world, vec3<f64> { 0.0, -9.81, 0.0 });

    let floor = scene::entity_new();
    var ft = scene::Transform { .. };
    ft.pos = vec3<f64> { 0.0, -1.0, 0.0 };
    check("A floor transform", scene::transform_set(floor, ft) == 0);
    check("A floor component", scene::rigid_body_set(floor, scene::RigidBody {
        shape: scene::SHAPE_BOX,
        dims:  vec3<f64> { 20.0, 1.0, 20.0 },
        motion: scene::MOTION_STATIC }) == 0);
    check("A floor body", physics::body_add(world, floor) != 0);

    let ball = scene::entity_new();
    var bt = scene::Transform { .. };
    bt.pos = vec3<f64> { 0.0, 5.0, 0.0 };
    check("A ball transform", scene::transform_set(ball, bt) == 0);
    check("A ball component", scene::rigid_body_set(ball, scene::RigidBody {
        shape: scene::SHAPE_SPHERE,
        dims:  vec3<f64> { 0.5, 0.0, 0.0 } }) == 0);
    check("A ball body", physics::body_add(world, ball) != 0);

    // The simulated render loop: the test's own accumulator (engine's
    // is wall-clock driven), jittery dyadic frame times — every dt an
    // exact binary fraction, so the carry arithmetic is exact. The
    // cycle runs 3 steps per 4 frames, including 0-step frames.
    var acc = engine::acc_new(physics::FIXED_STEP_HZ);
    var dts: f64[4] = [1.0 / 64.0, 1.0 / 128.0, 1.0 / 64.0, 1.0 / 128.0];
    var t_sim = 0.0;
    var prev_y = 5.0;
    var max_drop = 0.0;
    var i = 0;
    while t_sim < 4.0 {
        let dt = dts[i % 4];
        let steps = engine::acc_advance(acc, dt);
        physics::tick(world, steps, engine::acc_alpha(acc));
        t_sim += dt;
        i += 1;
        let t, ok = scene::transform_get(ball);
        check("A transform readable", ok);
        if t_sim <= 0.85 {
            // Free fall (impact at ~0.96 s): the render pose is a lerp
            // of two falling poses, so it never rises, and its drop per
            // frame is bounded by the physics' own: v <= g*t over the
            // frame's sim time, plus the interpolation error slop
            // (~0.4 mm lerp-vs-arc; 2 mm gate).
            let drop = prev_y - t.pos.y;
            check("A fall monotonic", drop >= -1e-6);
            check("A no >1-step jump", drop <= 9.81 * t_sim * dt + 0.002);
            if drop > max_drop { max_drop = drop; }
        }
        prev_y = t.pos.y;
    }
    check("A actually fell", max_drop > 0.1);
    // Settled sanity: the interpolated pipeline ends where sync does.
    physics::sync(world);
    let tf, okf = scene::transform_get(ball);
    check("A rests after settling", okf && tf.pos.y > 0.4 && tf.pos.y < 0.6);
    scene::entity_delete(floor);
    scene::entity_delete(ball);
    physics::shutdown();
}

// --- suite B: 600-step determinism across frame pacings ---------------------

struct RunResult {
    pos:   vec3<f64>,
    rot:   quat<f64>,
    steps: u64,
    moved: f64, // |x_final - spawn_x|: the scenario actually ran
}

/// The seeded scenario at one pacing: floor + 20-degree slope + ball
/// dropped onto the slope (it rolls down, off the edge, onto the floor).
/// Pacing 1: flat 1/64 frames (1 step each). Pacing 2: the jittery
/// cycle [1/32, 1/128, 1/64, 1/128] (2/0/1/1 steps, 4 per 4 frames,
/// carry exact). Both consume exactly 600 steps and end with carry 0.
fn run_paced(pacing: i32) -> RunResult {
    let world = physics::world_create();
    check("B world", world != 0);
    physics::world_set_gravity(world, vec3<f64> { 0.0, -9.81, 0.0 });

    let floor = scene::entity_new();
    var ft = scene::Transform { .. };
    ft.pos = vec3<f64> { 0.0, -1.0, 0.0 };
    scene::transform_set(floor, ft);
    scene::rigid_body_set(floor, scene::RigidBody {
        shape: scene::SHAPE_BOX,
        dims:  vec3<f64> { 20.0, 1.0, 20.0 },
        motion: scene::MOTION_STATIC });
    check("B floor body", physics::body_add(world, floor) != 0);

    // The slope: an 8x1x8 slab tilted 20 degrees about z — the
    // rotated-spawn path (Transform rot -> set_transform at creation).
    let slope = scene::entity_new();
    var st = scene::Transform { .. };
    st.pos = vec3<f64> { -2.0, 1.5, 0.0 };
    st.rot = angle_axis(radians(20.0), vec3<f64> { 0.0, 0.0, 1.0 });
    scene::transform_set(slope, st);
    scene::rigid_body_set(slope, scene::RigidBody {
        shape: scene::SHAPE_BOX,
        dims:  vec3<f64> { 4.0, 0.5, 4.0 },
        motion: scene::MOTION_STATIC });
    check("B slope body", physics::body_add(world, slope) != 0);

    let ball = scene::entity_new();
    var bt = scene::Transform { .. };
    bt.pos = vec3<f64> { -4.5, 4.0, 0.0 };
    scene::transform_set(ball, bt);
    scene::rigid_body_set(ball, scene::RigidBody {
        shape: scene::SHAPE_SPHERE,
        dims:  vec3<f64> { 0.5, 0.0, 0.0 },
        friction: 0.5 });
    check("B ball body", physics::body_add(world, ball) != 0);

    var acc = engine::acc_new(physics::FIXED_STEP_HZ);
    var dts: f64[4] = [1.0 / 32.0, 1.0 / 128.0, 1.0 / 64.0, 1.0 / 128.0];
    var frames = 0;
    while acc.steps < 600 {
        var dt: f64;
        if pacing == 1 { dt = 1.0 / 64.0; } else { dt = dts[frames % 4]; }
        let steps = engine::acc_advance(acc, dt);
        physics::tick(world, steps, engine::acc_alpha(acc));
        frames += 1;
    }
    // sync(): the exact post-600-step pose (no interpolation lag).
    physics::sync(world);
    let t, ok = scene::transform_get(ball);
    check("B transform readable", ok);
    var m = t.pos.x - (-4.5);
    if m < 0.0 { m = -m; }
    let r = RunResult { pos: t.pos, rot: t.rot, steps: acc.steps, moved: m };
    scene::entity_delete(floor);
    scene::entity_delete(slope);
    scene::entity_delete(ball);
    physics::shutdown();
    return r;
}

fn suite_b() {
    let a = run_paced(1);
    let b = run_paced(2);
    check("B pacing A ran exactly 600 steps", a.steps == 600);
    check("B pacing B ran exactly 600 steps", b.steps == 600);
    check("B ball moved off the spawn", a.moved > 0.5);
    // The gate: identical step sequences -> bit-identical poses, at
    // any frame pacing.
    check("B pose equal across pacings (pos)",
          a.pos.x == b.pos.x && a.pos.y == b.pos.y && a.pos.z == b.pos.z);
    check("B pose equal across pacings (rot)",
          a.rot.x == b.rot.x && a.rot.y == b.rot.y
          && a.rot.z == b.rot.z && a.rot.w == b.rot.w);
}

// --- suite C: slow motion ----------------------------------------------------

/// 45 frames of `dt` through the acc -> tick chain; returns the
/// ball's synced y and the step count. Half-speed frames (dt halved)
/// halve the steps; the fall scales with the squared sim time.
fn fall_for(dt: f64) -> f64, u64 {
    let world = physics::world_create();
    check("C world", world != 0);
    physics::world_set_gravity(world, vec3<f64> { 0.0, -9.81, 0.0 });
    let ball = scene::entity_new();
    var bt = scene::Transform { .. };
    bt.pos = vec3<f64> { 0.0, 5.0, 0.0 };
    scene::transform_set(ball, bt);
    scene::rigid_body_set(ball, scene::RigidBody {
        shape: scene::SHAPE_SPHERE,
        dims:  vec3<f64> { 0.5, 0.0, 0.0 } });
    check("C ball body", physics::body_add(world, ball) != 0);
    var acc = engine::acc_new(physics::FIXED_STEP_HZ);
    var i = 0;
    while i < 45 {
        let steps = engine::acc_advance(acc, dt);
        physics::tick(world, steps, engine::acc_alpha(acc));
        i += 1;
    }
    physics::sync(world);
    let t, ok = scene::transform_get(ball);
    check("C transform readable", ok);
    scene::entity_delete(ball);
    physics::shutdown();
    return t.pos.y, acc.steps;
}

fn suite_c() {
    // Full speed: 45 frames of 1/60 — exactly one step per frame (the
    // accumulator's step is 1.0/60.0 itself; carry stays exactly 0).
    let y1, s1 = fall_for(1.0 / 60.0);
    check("C full speed ran 45 steps", s1 == 45);
    // Half speed (what run() produces at time_scale 0.5): 45 frames of
    // 1/120 — exactly half a step per frame (0/1 alternating), 22 steps.
    let y2, s2 = fall_for(1.0 / 120.0);
    check("C half speed ran 22 steps", s2 == 22);
    // Free fall (no contact: both end well above the floor).
    check("C full-speed fall", y1 > 2.0 && y1 < 3.0);
    check("C half-speed fall", y2 > 4.0 && y2 < 4.7);
    // The t^2 law with the (n+1)/n semi-implicit correction:
    // 45*46 / (22*23) = 4.09.
    let ratio = (5.0 - y1) / (5.0 - y2);
    check("C half speed fell ~4x less", ratio > 3.9 && ratio < 4.3);
}

fn main() {
    // Outside a run the accumulator is fresh: alpha 0 (run() sets the
    // real values per frame; fixed_alpha is what the block reads).
    check("fixed_alpha idle", engine::fixed_alpha() == 0.0);
    suite_a();
    suite_b();
    suite_c();
    print("physics interp ok");
}