// M8-T5 unit: reset-and-replay determinism (R-PHY-9 + R-PHY-10). The
// M8-T5 criterion: "reset-and-replay produces identical physics hashes
// for 600 steps."
//
// The fixture: a static floor, three dynamic bodies (two boxes of
// different mass + a sphere), a point-to-point constraint between the
// boxes, and a character on the floor. The input script is a pure
// function of the step index (impulses at steps 30/120/300, a
// piecewise character wish with a jump at step 200) — the R-PHY-10
// "same inputs, same step order" side.
//
// Three runs, all 600 fixed steps at 1/60:
//   A. a fresh world — the reference hash;
//   B. world_reset (the R-PHY-9 editor stop/level-restart path) on the
//      SAME world, rebuild the identical playground on the SAME
//      entities (they survive the reset — descriptions persist), replay
//      the script — the hash must be bit-identical to A;
//   C. a third fresh world with brand-new entities + the same script —
//      also identical to A: the reset path leaves no residue the sim
//      can observe.
// The reset itself is checked against the leak gate: world_body_count
// is 0 and character_count 0 after world_reset. The hashes are NOT
// printed: their cross-host identity is M8-T1/ADR-13's recorded item —
// this gate is the in-process reset identity.
//
// Pure CPU: no window, no Vulkan (Jolt is bit-deterministic in-process,
// the M4-T3 gate). Deterministic stdout vs. expected.txt.
import engine from "../../..";
import engine.scene;
import engine.physics;
import vec;
import quat;
import binary; // write_f64le — the byte-exact state hash (04_physics)

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

fn fnv1a(data: const u8[:]) -> u64 {
    var h: u64 = 0xcbf29ce484222325;
    for i in 0..data.len {
        h = h ^ data[i];
        h = h * 1099511628211;
    }
    return h;
}

const FIXED_DT: f64 = 1.0 / 60.0;
const STEPS:    i64 = 600;

/// The playground's handles. The entities survive world_reset (the
/// component descriptions persist — body_add re-claims); the body
/// handles and the character handle are re-created by build().
struct Fix {
    e_floor: u32,
    e_box0:  u32,
    e_box1:  u32,
    e_ball:  u32,
    b_box0:  u64,
    b_box1:  u64,
    b_ball:  u64,
    ch:      u64,
}

/// Brand-new entities (run A / run C).
fn new_fix() -> Fix {
    return Fix {
        e_floor: scene::entity_new(),
        e_box0:  scene::entity_new(),
        e_box1:  scene::entity_new(),
        e_ball:  scene::entity_new(),
        b_box0:  0, b_box1: 0, b_ball: 0, ch: 0,
    };
}

/// Build (or rebuild — run B re-runs this on the SAME world and the
/// SAME entities after world_reset) the whole playground: the floor,
/// the three dynamics, the point constraint, the character. The
/// transforms are re-set to the spawn poses, the components
/// re-described, body_add re-claims (its body field went back to 0 at
/// the reset), and the character is a NEW handle (the old one died
/// with the reset — stale handles are safe no-ops).
fn build(world: u64, f: Fix) -> Fix {
    var g = f;
    // The static floor: top face at y = 0.
    var t = scene::Transform { .. };
    t.pos = vec3<f64> { 0.0, -0.5, 0.0 };
    scene::transform_set(g.e_floor, t);
    scene::rigid_body_set(g.e_floor, scene::RigidBody {
        shape:  scene::SHAPE_BOX,
        dims:   vec3<f64> { 20.0, 0.5, 20.0 },
        motion: scene::MOTION_STATIC });
    if physics::body_add(world, g.e_floor) == 0 {
        print("FATAL: floor body"); exit(1);
    }
    // The three dynamics: two boxes (1 kg / 2 kg) + a sphere
    // (mass-derived), spawned above the floor.
    t.pos = vec3<f64> { 0.0, 1.5, 0.0 };
    scene::transform_set(g.e_box0, t);
    scene::rigid_body_set(g.e_box0, scene::RigidBody {
        shape:  scene::SHAPE_BOX,
        dims:   vec3<f64> { 0.5, 0.5, 0.5 },
        motion: scene::MOTION_DYNAMIC,
        mass:   1.0 });
    t.pos = vec3<f64> { 3.0, 1.5, 0.0 };
    scene::transform_set(g.e_box1, t);
    scene::rigid_body_set(g.e_box1, scene::RigidBody {
        shape:  scene::SHAPE_BOX,
        dims:   vec3<f64> { 0.5, 0.5, 0.5 },
        motion: scene::MOTION_DYNAMIC,
        mass:   2.0 });
    t.pos = vec3<f64> { 1.5, 2.5, 1.0 };
    scene::transform_set(g.e_ball, t);
    scene::rigid_body_set(g.e_ball, scene::RigidBody {
        shape:  scene::SHAPE_SPHERE,
        dims:   vec3<f64> { 0.4, 0.0, 0.0 },
        motion: scene::MOTION_DYNAMIC,
        mass:   -1.0 });
    g.b_box0 = physics::body_add(world, g.e_box0);
    g.b_box1 = physics::body_add(world, g.e_box1);
    g.b_ball = physics::body_add(world, g.e_ball);
    if g.b_box0 == 0 || g.b_box1 == 0 || g.b_ball == 0 {
        print("FATAL: dynamic body"); exit(1);
    }
    // The point constraint: box0 + box1 pinned at the midpoint — the
    // bodies yank toward each other (contact/constraint-force chaos,
    // the determinism's hard part).
    if physics::constraint_add_point(world, g.e_box0, g.e_box1,
                                     vec3<f64> { 1.5, 1.5, 0.0 }) == 0 {
        print("FATAL: constraint"); exit(1);
    }
    // The character: feet on the floor's top face (y = 0).
    g.ch = physics::character_create(world, vec3<f64> { -3.0, 0.0, 0.0 },
                                     quat<f64> { 0.0, 0.0, 0.0, 1.0 },
                                     physics::CharacterParams { .. });
    if g.ch == 0 { print("FATAL: character"); exit(1); }
    return g;
}

/// The scripted input for step s (0-based): the impulse events + the
/// character's wish/jump. A pure function of s — the replay feeds the
/// identical sequence (R-PHY-10's "same inputs").
fn script_step(s: i64, world: u64, f: Fix) {
    if s == 30  { physics::body_apply_impulse(world, f.b_box0, vec3<f64> {  4.0, 2.0, -1.0 }); }
    if s == 120 { physics::body_apply_impulse(world, f.b_ball, vec3<f64> { -2.0, 5.0,  3.0 }); }
    if s == 300 { physics::body_apply_impulse(world, f.b_box1, vec3<f64> {  1.0, 3.0,  2.0 }); }
    var wish = vec3<f64> { 0.0, 0.0, 0.0 };
    var jump = false;
    if s < 150 {
        wish = vec3<f64> { 2.0, 0.0, -1.0 };
    } else if s < 400 {
        wish = vec3<f64> { -1.5, 0.0, 0.5 };
        jump = (s == 200);
    } else {
        wish = vec3<f64> { 1.0, 0.0, 1.0 };
    }
    physics::character_move(world, f.ch, FIXED_DT, wish,
                            physics::MoveParams { jump: jump, .. });
}

/// The state hash: the three dynamic bodies' synced transforms (pos +
/// rot, f64) in fixed entity order + the character's position — the
/// 04_physics gate's shape, minus the render-side entities.
fn hash_state(world: u64, f: Fix) -> u64 {
    var buf: u8[>..] = [];
    let es: u32[3] = [f.e_box0, f.e_box1, f.e_ball];
    var i: i64 = 0;
    while i < 3 {
        let t, ok = scene::transform_get(es[i]);
        if ok {
            binary::write_f64le(buf, t.pos.x);
            binary::write_f64le(buf, t.pos.y);
            binary::write_f64le(buf, t.pos.z);
            binary::write_f64le(buf, t.rot.x);
            binary::write_f64le(buf, t.rot.y);
            binary::write_f64le(buf, t.rot.z);
            binary::write_f64le(buf, t.rot.w);
        }
        i += 1;
    }
    let feet = physics::character_get_position(world, f.ch);
    binary::write_f64le(buf, feet.x);
    binary::write_f64le(buf, feet.y);
    binary::write_f64le(buf, feet.z);
    return fnv1a(buf);
}

/// The 600-step run: script + fixed step + sync, every step, in that
/// order (R-PHY-10's "same step order"). Returns the state hash.
fn run(world: u64, f: Fix) -> u64 {
    var s: i64 = 0;
    while s < STEPS {
        script_step(s, world, f);
        if physics::world_step(world, FIXED_DT) != 0 {
            print("FATAL: world_step"); exit(1);
        }
        if physics::sync(world) != 0 { print("FATAL: sync"); exit(1); }
        s += 1;
    }
    return hash_state(world, f);
}

fn main() {
    // --- run A: a fresh world ------------------------------------------------
    let wA = physics::world_create();
    check("A: world", wA != 0);
    let fA = build(wA, new_fix());
    check("A: four bodies", physics::world_body_count(wA) == 4);
    check("A: one character", physics::character_count(wA) == 1);
    let hA = run(wA, fA);

    // --- the reset (R-PHY-9): the leak gate ----------------------------------
    physics::world_reset(wA);
    check("reset: no bodies left", physics::world_body_count(wA) == 0);
    check("reset: no characters left", physics::character_count(wA) == 0);

    // --- run B: rebuild on the SAME world + SAME entities, replay -------------
    let fB = build(wA, Fix {
        e_floor: fA.e_floor, e_box0: fA.e_box0,
        e_box1: fA.e_box1,   e_ball: fA.e_ball,
        b_box0: 0, b_box1: 0, b_ball: 0, ch: 0 });
    check("B: four bodies", physics::world_body_count(wA) == 4);
    check("B: one character", physics::character_count(wA) == 1);
    let hB = run(wA, fB);
    check("B: reset-and-replay hash identical to fresh", hB == hA);

    // --- run C: a third fresh world (no reset) — reset == fresh ----------------
    let wC = physics::world_create();
    check("C: world", wC != 0);
    let fC = build(wC, new_fix());
    let hC = run(wC, fC);
    check("C: fresh-world hash identical to A", hC == hA);

    print("physics reset-replay ok");
}