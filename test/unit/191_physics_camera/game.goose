// M4-T6 integration gate: the FP camera's physics mode (R-CAM-2/3) —
// fp_bind_physics + update()'s character path: the camera rides the
// character's feet plus the eye offset (walking, jumping, flying all
// tracked), WASD is yaw-relative through the character's velocity, the
// jump edge fires through FrameInput, and the fallbacks hold — an
// unbound controller moves directly (the M1-T8 path, unchanged) and a
// character that died (world_reset) drops back to direct movement.
// dt-0 frames still track the character (paused view follows teleports).
//
// Pure CPU: no window, no Vulkan. Deterministic stdout vs. expected.txt
// (Jolt is bit-deterministic in-process, the T3 gate).
import engine from "../../..";
import engine.scene;
import engine.physics;
import engine.camera;
import vec;
import quat;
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

// A world with a floor whose top face is at y = 0.
fn world_with_floor() -> u64 {
    let world = physics::world_create();
    check("world", world != 0);
    let e = scene::entity_new();
    var t = scene::Transform { .. };
    t.pos = vec3<f64> { 0.0, -0.5, 0.0 };
    scene::transform_set(e, t);
    scene::rigid_body_set(e, scene::RigidBody {
        shape: scene::SHAPE_BOX,
        dims: vec3<f64> { 20.0, 0.5, 20.0 },
        motion: scene::MOTION_STATIC });
    check("floor", physics::body_add(world, e) != 0);
    return world;
}

fn bound_state(world: u64, pos: vec3<f64>) -> camera::FpState {
    let ch = physics::character_create(world, pos, quat<f64> { 0, 0, 0, 1 },
                                       physics::CharacterParams { .. });
    check("character", ch != 0);
    var st = camera::FpState { .. };
    st.cfg.fly = false;      // walk mode for the riding tests
    st.cfg.eye_offset = 1.6; // human eye height
    st.cfg.move_speed = 4.0;
    camera::fp_bind_physics(st, world, ch);
    return st;
}

// --- suite A: the camera rides the character (walk) ------------------------------

fn suite_a() {
    let world = world_with_floor();
    var cam = camera::camera_new();
    let st = bound_state(world, vec3<f64> { 0.0, 0.0, 0.0 });

    // One frame: the character steps onto the floor, the camera lands
    // at feet + eye offset (not the spawn — the ridden position).
    camera::update(cam, st, camera::FrameInput { .. }, 1.0 / 60.0);
    check("A rides feet + eye", near(cam.pos.y, 1.6, 0.1));

    // Walk forward (yaw 0 = -z) for a second: the character moves at
    // move_speed, the camera tracks.
    var i = 0;
    while i < 60 {
        camera::update(cam, st, camera::FrameInput { forward: 1.0 }, 1.0 / 60.0);
        i += 1;
    }
    check("A walked -z", near(cam.pos.z, -4.0, 0.3));
    check("A stayed at eye height", near(cam.pos.y, 1.6, 0.15));

    // Yaw-relative: yaw 90 degrees looks toward -x; forward input now
    // drives the character -x (R-CAM-2 through the character).
    cam.yaw = radians(90.0);
    i = 0;
    while i < 60 {
        camera::update(cam, st, camera::FrameInput { forward: 1.0 }, 1.0 / 60.0);
        i += 1;
    }
    check("A yaw-relative -x", near(cam.pos.x, -4.0, 0.4));

    // Sprint doubles the speed; crouch slows it.
    let x0 = cam.pos.x;
    i = 0;
    while i < 60 {
        camera::update(cam, st, camera::FrameInput { forward: 1.0, sprint: true },
                       1.0 / 60.0);
        i += 1;
    }
    check("A sprint", near(x0 - cam.pos.x, 8.0, 0.4));
    let x1 = cam.pos.x;
    i = 0;
    while i < 60 {
        camera::update(cam, st, camera::FrameInput { forward: 1.0, crouch: true },
                       1.0 / 60.0);
        i += 1;
    }
    check("A crouch", near(x1 - cam.pos.x, 1.6, 0.2));

    physics::world_destroy(world);
}

// --- suite B: the jump edge -------------------------------------------------------

fn suite_b() {
    let world = world_with_floor();
    var cam = camera::camera_new();
    let st = bound_state(world, vec3<f64> { 0.0, 0.0, 0.0 });

    // Settle on the floor.
    var i = 0;
    while i < 10 {
        camera::update(cam, st, camera::FrameInput { .. }, 1.0 / 60.0);
        i += 1;
    }
    let y0 = cam.pos.y;

    // Jump edge: one frame with jump, then ballistic; the camera rises
    // with the feet and comes back down.
    camera::update(cam, st, camera::FrameInput { jump: true }, 1.0 / 60.0);
    var apex = cam.pos.y;
    i = 0;
    var landed = false;
    while i < 150 && !landed {
        camera::update(cam, st, camera::FrameInput { .. }, 1.0 / 60.0);
        if cam.pos.y > apex { apex = cam.pos.y; }
        if i > 20 && near(cam.pos.y, y0, 0.1) { landed = true; }
        i += 1;
    }
    check("B jumped", apex > y0 + 0.8);          // ballistic ~1.27 m rise
    check("B apex under the estimate", apex < y0 + 1.5);
    check("B landed back", landed);
    check("B eye height restored", near(cam.pos.y, y0, 0.1));

    physics::world_destroy(world);
}

// --- suite C: fly mode --------------------------------------------------------------

fn suite_c() {
    let world = world_with_floor();
    var cam = camera::camera_new();
    let st = bound_state(world, vec3<f64> { 0.0, 0.0, 0.0 });
    st.cfg.fly = true; // gravity-off flight that still collides (R-CAM-3)

    // Up input: the character rises at move_speed; the camera tracks.
    var i = 0;
    while i < 60 {
        camera::update(cam, st, camera::FrameInput { up: 1.0 }, 1.0 / 60.0);
        i += 1;
    }
    check("C flew up", near(cam.pos.y, 1.6 + 4.0, 0.3));

    // Forward + up together. The up axis is added after the wish is
    // length-clamped (the M1-T8 contract: up is a separate axis), so
    // the diagonal runs at (0, speed, -speed) — rise and -z both 4 m.
    let y0 = cam.pos.y;
    i = 0;
    while i < 60 {
        camera::update(cam, st, camera::FrameInput { forward: 1.0, up: 1.0 },
                       1.0 / 60.0);
        i += 1;
    }
    let dy = cam.pos.y - y0;
    check("C diagonal rise", near(dy, 4.0, 0.15));
    check("C diagonal z", near(cam.pos.z, -4.0, 0.15));

    physics::world_destroy(world);
}

// --- suite D: the fallbacks -----------------------------------------------------------

fn suite_d() {
    let world = world_with_floor();

    // Unbound: direct movement, the M1-T8 path — unchanged golden.
    var cam = camera::camera_new();
    var st = camera::FpState { .. }; // fly default true, no binding
    var i = 0;
    while i < 60 {
        camera::update(cam, st, camera::FrameInput { forward: 1.0 }, 1.0 / 60.0);
        i += 1;
    }
    check("D unbound direct", near(cam.pos.z, -4.0, 1e-9));
    check("D unbound fly up default", near(cam.pos.y, 0.0, 1e-9));

    // Bound, then the character dies (world_reset): the next update
    // falls back to direct movement from the last ridden position.
    let st2 = bound_state(world, vec3<f64> { 0.0, 0.0, 0.0 });
    var cam2 = camera::camera_new();
    i = 0;
    while i < 10 {
        camera::update(cam2, st2, camera::FrameInput { forward: 1.0 }, 1.0 / 60.0);
        i += 1;
    }
    let z_ridden = cam2.pos.z;
    check("D rode", z_ridden < -0.5);
    physics::world_reset(world);
    check("D character died", !physics::character_valid(st2.world, st2.character));
    camera::update(cam2, st2, camera::FrameInput { forward: 1.0 }, 1.0 / 60.0);
    // Direct movement from here: dz = -speed*dt (fly on, no up input).
    check("D fallback resumes", near(cam2.pos.z - z_ridden, -4.0 / 60.0, 1e-9));

    physics::world_destroy(world);
}

// --- suite E: dt-0 frames track the character -------------------------------------------

fn suite_e() {
    let world = world_with_floor();
    var cam = camera::camera_new();
    let st = bound_state(world, vec3<f64> { 0.0, 0.0, 0.0 });

    // Teleport the character while the camera is paused (dt 0): the
    // view still tracks (the camera rides feet + eye offset).
    let ch = st.character;
    physics::character_teleport(world, ch, vec3<f64> { 5.0, 3.0, 5.0 });
    camera::update(cam, st, camera::FrameInput { .. }, 0.0);
    check("E dt0 tracks x", near(cam.pos.x, 5.0, 1e-6));
    check("E dt0 tracks y", near(cam.pos.y, 3.0 + 1.6, 1e-6));
    check("E dt0 tracks z", near(cam.pos.z, 5.0, 1e-6));

    // Look still applies at dt 0 (event-driven, M1-T8 contract).
    var cam2 = camera::camera_new();
    var st2 = camera::FpState { .. };
    st2.captured = true;
    camera::update(cam2, st2, camera::FrameInput { mouse_dx: 100.0 }, 0.0);
    check("E look at dt0", near(cam2.yaw, -100.0 * 0.0025, 1e-12));

    physics::world_destroy(world);
}

fn main() {
    suite_a();
    suite_b();
    suite_c();
    suite_d();
    suite_e();
    print("physics camera ok");
}