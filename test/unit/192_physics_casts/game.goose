// M4-T7 integration gate: ray & shape casts (R-PHY-6) through
// physics.goose — the PLAN criteria plus the lifecycle:
//   A. casts against a fixture scene hit the expected entities
//      (wall, ball, floor) with the geometry's distance/fraction/
//      position; inside (convex solid: fraction 0), miss and
//      max-distance-clamp cases behave per the documented contract;
//   B. hit normals match the surfaces (wall face -x, ball radial +z,
//      floor up);
//   C. entity ids map back through the arena: hit.entity is the scene
//      entity whose RigidBody component carries hit.body (the
//      user-data bridge, R-PHY-7);
//   D. shape casts (sphere/box/capsule) stop at the expected
//      distances; the rotated box proves the rotation is applied;
//   E. point overlap reports the containing bodies' entities, air
//      misses;
//   F. lifecycle: world_reset clears the targets (casts miss after),
//      an invalid world never hits.
//
// Pure CPU: no window, no Vulkan. Deterministic stdout vs. expected.txt
// (Jolt is bit-deterministic in-process, the T3 gate).
import engine from "../../..";
import engine.scene;
import engine.physics;
import vec;
import quat; // the rotated-box cast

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

// --- the fixture scene ---------------------------------------------------------
//
// Built through the scene + body_add path (not the raw shim), so every
// body carries its entity as user_data — the bridge suite C walks back.
//   floor: 40x40 box, top face y = 0
//   wall:  1x6x10 box, face at x = 4 (center x = 4.5)
//   ball:  radius-0.5 sphere at (0, 0.5, -6), surface at z = -5.5

fn add_box(world: u64, pos: vec3<f64>, half: vec3<f64>) -> u32 {
    let e = scene::entity_new();
    var t = scene::Transform { .. };
    t.pos = pos;
    scene::transform_set(e, t);
    scene::rigid_body_set(e, scene::RigidBody {
        shape: scene::SHAPE_BOX,
        dims:  half,
        motion: scene::MOTION_STATIC });
    check("body_add box", physics::body_add(world, e) != 0);
    return e;
}

fn add_sphere(world: u64, pos: vec3<f64>, radius: f64) -> u32 {
    let e = scene::entity_new();
    var t = scene::Transform { .. };
    t.pos = pos;
    scene::transform_set(e, t);
    scene::rigid_body_set(e, scene::RigidBody {
        shape: scene::SHAPE_SPHERE,
        dims:  vec3<f64> { radius, 0.0, 0.0 },
        motion: scene::MOTION_STATIC });
    check("body_add sphere", physics::body_add(world, e) != 0);
    return e;
}

fn fixtures(world: u64) -> u32, u32, u32 {
    let floor = add_box(world, vec3<f64> { 0.0, -0.5, 0.0 },
                        vec3<f64> { 20.0, 0.5, 20.0 });
    let wall  = add_box(world, vec3<f64> { 4.5, 3.0, 0.0 },
                        vec3<f64> { 0.5, 3.0, 5.0 });
    let ball  = add_sphere(world, vec3<f64> { 0.0, 0.5, -6.0 }, 0.5);
    return floor, wall, ball;
}

// Suite C's walk: the hit's entity id maps back through the arena to the
// body handle — the entity is live and its RigidBody component carries
// exactly this body (the user-data bridge, R-PHY-7).
fn bridge_ok(h: physics::CastHit) -> bool {
    if !scene::entity_valid(h.entity) { return false; }
    let rb, has = scene::rigid_body_get(h.entity);
    return has && rb.body == h.body;
}

// --- suite A: rays --------------------------------------------------------------

fn suite_a() {
    let world = physics::world_create();
    check("A world", world != 0);
    let floor, wall, ball = fixtures(world);

    // Head-on at the wall: origin (0,1,0), +x, 10 m. The wall's face is
    // at x = 4: distance 4, fraction 0.4, normal -x, hit on the face.
    var h = physics::ray_cast(world, vec3<f64> { 0.0, 1.0, 0.0 },
                              vec3<f64> { 1.0, 0.0, 0.0 }, 10.0);
    check("A wall hit", h.hit);
    check("A wall entity", h.entity == wall);
    check("A wall bridge", bridge_ok(h));
    check("A wall distance", near(h.distance, 4.0, 1e-3));
    check("A wall fraction", near(h.fraction, 0.4, 1e-4));
    check("A wall normal", near(h.normal.x, -1.0, 1e-3) &&
                           near(h.normal.y, 0.0, 1e-3) &&
                           near(h.normal.z, 0.0, 1e-3));
    check("A wall position", near(h.position.x, 4.0, 1e-3) &&
                             near(h.position.y, 1.0, 1e-3));

    // The entity bridge on a curved surface: the ball carries its own
    // entity; the radial normal points back at the ray origin (+z).
    h = physics::ray_cast(world, vec3<f64> { 0.0, 0.5, 0.0 },
                          vec3<f64> { 0.0, 0.0, -1.0 }, 10.0);
    check("A ball hit", h.hit && h.entity == ball);
    check("A ball bridge", bridge_ok(h));
    check("A ball distance", near(h.distance, 5.5, 1e-3)); // surface z = -5.5
    check("A ball normal radial", near(h.normal.z, 1.0, 1e-2));

    // Down at the floor: distance 5, normal up.
    h = physics::ray_cast(world, vec3<f64> { 0.0, 5.0, 0.0 },
                          vec3<f64> { 0.0, -1.0, 0.0 }, 10.0);
    check("A floor hit", h.hit && h.entity == floor);
    check("A floor bridge", bridge_ok(h));
    check("A floor distance", near(h.distance, 5.0, 1e-3));
    check("A floor normal up", near(h.normal.y, 1.0, 1e-3));

    // Inside case (convex solid): a ray starting inside the wall hits at
    // distance 0 (Jolt's documented behavior).
    h = physics::ray_cast(world, vec3<f64> { 4.5, 1.0, 0.0 },
                          vec3<f64> { 1.0, 0.0, 0.0 }, 10.0);
    check("A inside hits", h.hit && h.entity == wall);
    check("A inside distance 0", near(h.distance, 0.0, 1e-5));

    // Miss: straight up, nothing above.
    h = physics::ray_cast(world, vec3<f64> { 0.0, 1.0, 0.0 },
                          vec3<f64> { 0.0, 1.0, 0.0 }, 100.0);
    check("A miss", !h.hit && h.entity == 0 && h.distance == 0.0);

    // max_distance clamp: the wall is at 4 m, a 2 m ray misses.
    h = physics::ray_cast(world, vec3<f64> { 0.0, 1.0, 0.0 },
                          vec3<f64> { 1.0, 0.0, 0.0 }, 2.0);
    check("A clamp misses", !h.hit);

    // Unnormalized direction: same hit as the first ray.
    h = physics::ray_cast(world, vec3<f64> { 0.0, 1.0, 0.0 },
                          vec3<f64> { 10.0, 0.0, 0.0 }, 10.0);
    check("A unnormalized", h.hit && near(h.distance, 4.0, 1e-3));

    physics::world_destroy(world);
}

// --- suite B: shape casts ---------------------------------------------------------

fn suite_b() {
    let world = physics::world_create();
    check("B world", world != 0);
    let floor, wall, ball = fixtures(world);
    let _ = floor; let _ = ball; // the shape casts below target the wall

    // Sphere cast at the wall: radius 0.3 from (0,1,0) toward +x stops
    // with its center 0.3 short of the face: x = 3.7 — the position a
    // camera should stop at (the camera-collision pattern).
    var h = physics::cast_sphere(world, vec3<f64> { 0.0, 1.0, 0.0 }, 0.3,
                                 vec3<f64> { 1.0, 0.0, 0.0 }, 10.0);
    check("B sphere hit", h.hit && h.entity == wall);
    check("B sphere bridge", bridge_ok(h));
    check("B sphere distance", near(h.distance, 3.7, 1e-3));
    check("B sphere center at contact", near(h.position.x, 3.7, 1e-3));
    check("B sphere normal", near(h.normal.x, -1.0, 1e-3));

    // Sphere cast misses upward; starts inside the wall at fraction 0.
    h = physics::cast_sphere(world, vec3<f64> { 0.0, 1.0, 0.0 }, 0.3,
                             vec3<f64> { 0.0, 1.0, 0.0 }, 10.0);
    check("B sphere miss", !h.hit);
    h = physics::cast_sphere(world, vec3<f64> { 4.5, 1.0, 0.0 }, 0.3,
                             vec3<f64> { 1.0, 0.0, 0.0 }, 10.0);
    check("B sphere inside", h.hit && near(h.distance, 0.0, 1e-5));

    // Box cast: an asymmetric box (0.3 x 0.1 x 0.1, long along +x) stops
    // at its 0.3 reach: x = 3.7.
    let bh = vec3<f64> { 0.3, 0.1, 0.1 };
    h = physics::cast_box(world, vec3<f64> { 0.0, 1.0, 0.0 },
                          quat<f64> { 0, 0, 0, 1 }, bh,
                          vec3<f64> { 1.0, 0.0, 0.0 }, 10.0);
    check("B box hit", h.hit && h.entity == wall);
    check("B box distance", near(h.distance, 3.7, 1e-3));

    // The same box rotated 90 degrees about +Y: its long axis now points
    // along z, the reach toward +x drops to 0.1, it stops at x = 3.9.
    // A rotation that was ignored would still report 3.7.
    h = physics::cast_box(world, vec3<f64> { 0.0, 1.0, 0.0 },
                          quat<f64> { 0.0, 0.70710678, 0.0, 0.70710678 }, bh,
                          vec3<f64> { 1.0, 0.0, 0.0 }, 10.0);
    check("B rotbox hit", h.hit);
    check("B rotbox rotation applied", near(h.distance, 3.9, 2e-3));

    // Capsule cast: vertical capsule (radius 0.2, half-height 0.5) swept
    // +x — its radius stops it at x = 3.8.
    h = physics::cast_capsule(world, vec3<f64> { 0.0, 1.0, 0.0 }, 0.2, 0.5,
                              vec3<f64> { 1.0, 0.0, 0.0 }, 10.0);
    check("B capsule hit", h.hit && h.entity == wall);
    check("B capsule distance", near(h.distance, 3.8, 1e-3));

    physics::world_destroy(world);
}

// --- suite C: point overlap ----------------------------------------------------------

fn suite_c() {
    let world = physics::world_create();
    check("C world", world != 0);
    let floor, wall, ball = fixtures(world);
    let _ = floor;

    // Inside the wall and inside the ball: their entities come back.
    let e, hit = physics::point_overlaps(world, vec3<f64> { 4.5, 1.0, 0.0 });
    check("C wall overlap", hit && e == wall);
    let e2, hit2 = physics::point_overlaps(world, vec3<f64> { 0.0, 0.5, -6.0 });
    check("C ball overlap", hit2 && e2 == ball);

    // Empty space: no overlap.
    let e3, hit3 = physics::point_overlaps(world, vec3<f64> { 0.0, 5.0, 0.0 });
    check("C air misses", !hit3 && e3 == 0);

    physics::world_destroy(world);
}

// --- suite D: lifecycle -----------------------------------------------------------------

fn suite_d() {
    let world = physics::world_create();
    check("D world", world != 0);
    let floor, wall, ball = fixtures(world);
    let _ = floor; let _ = wall; let _ = ball;

    // The wall is hit before the reset...
    var h = physics::ray_cast(world, vec3<f64> { 0.0, 1.0, 0.0 },
                              vec3<f64> { 1.0, 0.0, 0.0 }, 10.0);
    check("D hit before reset", h.hit);

    // ...and missed after it (R-PHY-9: the reset clears every body).
    physics::world_reset(world);
    check("D reset empties", physics::world_body_count(world) == 0);
    h = physics::ray_cast(world, vec3<f64> { 0.0, 1.0, 0.0 },
                          vec3<f64> { 1.0, 0.0, 0.0 }, 10.0);
    check("D miss after reset", !h.hit);
    let e, hit = physics::point_overlaps(world, vec3<f64> { 4.5, 1.0, 0.0 });
    check("D overlap after reset", !hit && e == 0);

    // An invalid world never hits (a refused cast is a miss, never a
    // block — what camera collision wants).
    h = physics::ray_cast(0, vec3<f64> { 0.0, 1.0, 0.0 },
                          vec3<f64> { 1.0, 0.0, 0.0 }, 10.0);
    check("D invalid world misses", !h.hit);
    let e2, hit2 = physics::point_overlaps(0, vec3<f64> { 0.0, 0.0, 0.0 });
    check("D invalid world overlap", !hit2 && e2 == 0);

    physics::world_destroy(world);
}

fn main() {
    suite_a();
    suite_b();
    suite_c();
    suite_d();
    print("physics casts ok");
}
