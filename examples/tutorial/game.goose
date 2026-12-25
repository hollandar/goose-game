// M7-T5 tutorial — step 3: systems — behavior is code.
//
// Guide: TUTORIAL.md (repo root). Companion branch: tutorial/step-3.
// Steps 1-2 (window + scene ECS) are unchanged; this step adds the
// first system — every cube spins around Y — and calls it from the
// frame block.
import engine from "../..";
import engine.scene;

// --- the world is data ------------------------------------------------------

// Spawn one cube entity: an ECS handle plus a Transform (pos/rot/scale).
// Entities are u32 handles (index + generation — a stale handle can never
// name a live entity); ENTITY_NONE (0) is the null handle.
fn spawn_cube(x: f64, z: f64, s: f64) -> u32 {
    let e = scene::entity_new();
    if e == scene::ENTITY_NONE {
        print("FATAL: entity_new failed"); exit(1);
    }
    var t = scene::Transform { .. };   // defaults: identity transform
    t.pos = vec3<f64> { x, 0.5 * s, z };
    t.scale = vec3<f64> { s, s, s };
    if scene::transform_set(e, t) != 0 {
        print("FATAL: transform_set failed"); exit(1);
    }
    return e;
}

// The tutorial world: cube 0 is the player cube (step 4 drives it).
fn build_world() -> u32[>..] {
    var cubes: u32[>..] = [];
    cubes.push(spawn_cube(0.0, 0.0, 1.0));
    cubes.push(spawn_cube(2.5, 0.0, 0.5));
    cubes.push(spawn_cube(-2.5, 1.5, 0.75));
    return cubes;
}

fn print_world(cubes: const u32[:]) {
    print("world: ", scene::entity_count(), " entity(s)");
    var i: i64 = 0;
    while i < cubes.len {
        let t, ok = scene::transform_get(cubes[i]);
        if ok {
            print("  cube ", i, ": pos (", t.pos.x, ", ", t.pos.z,
                  ") · scale ", t.scale.x);
        }
        i = i + 1;
    }
}

// --- systems: behavior is code ---------------------------------------------

// A system is a plain function over world data, called from the frame
// block — the engine calls the game; the game never registers callbacks
// (DESIGN §5.1, "blocks, not registrations"). Spin: every cube turns
// around Y at its own rate. The angles live OUTSIDE the ECS — systems
// may keep their own scratch state; the ECS stays the single source of
// truth for the world itself.
// The `&` on angles: a resizable array is passed by reference here (the
// engine's own out-parameter pattern — scene.goose's store_set et al.),
// so the system's angle updates persist across frames.
fn spin_system(cubes: const u32[:], angles: f64[>..]&, dt: f64) {
    var i: i64 = 0;
    while i < cubes.len {
        angles[i] = angles[i] + dt * (0.5 + 0.25 * i);  // i widens to f64
        var t, ok = scene::transform_get(cubes[i]);
        if ok {
            // A Y-axis rotation as a quaternion: (0, sin(a/2), 0, cos(a/2)).
            let h = angles[i] * 0.5;
            t.rot = quat<f64> { 0.0, sin(h), 0.0, cos(h) };
            scene::transform_set(cubes[i], t);
        }
        i = i + 1;
    }
    scene::world_update();  // refresh cached world matrices after the edits
}

fn main() {
    // --- version: the engine reports the bytes it was built from ---------
    var v: u8[>..] = [];
    engine::version(v);
    print("engine ", v, " · my first game — step 3");

    // --- config: defaults, then an optional JSON file on top --------------
    var cfg = engine::default_config();
    cfg.title = "My First Game";

    // --- init: window + Vulkan device. Graceful: false + a logged reason
    // on failure — the game exits cleanly, it does not trap.
    guard engine::init(cfg) else { print("engine init failed"); return; }

    // --- step 2: build the world, then look at it -------------------------
    let cubes = build_world();
    print_world(cubes);

    // --- step 3: the system's scratch state (one angle per cube) ----------
    var angles: f64[>..] = [];
    var i: i64 = 0;
    while i < cubes.len { angles.push(0.0); i = i + 1; }
    var spin_t: f64 = 0.0;

    // --- run: the engine owns the frame loop; this block runs once per
    // rendered frame until the window closes. dt is the scaled, clamped
    // frame time in seconds (pause freezes it; time_scale stretches it).
    engine::run() { dt => {
        spin_system(cubes, angles, dt);
        spin_t = spin_t + dt;
        if spin_t >= 1.0 {
            spin_t = spin_t - 1.0;
            print("spin: cube 0 at ", angles[0], " rad");
        }
        if engine::frame_count() % 60 == 0 {
            print("frame ", engine::frame_count(), " · dt ", dt);
        }
    } };

    // --- shutdown: the reverse of init -------------------------------------
    engine::shutdown();
    print("window closed — bye");
}