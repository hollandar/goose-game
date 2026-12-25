// M7-T5 tutorial — step 2: the world is data (scene ECS).
//
// Guide: TUTORIAL.md (repo root). Companion branch: tutorial/step-2.
// Step 1 (window + frame loop) is unchanged; this step adds the scene
// module and spawns the tutorial world as ECS entities.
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

fn main() {
    // --- version: the engine reports the bytes it was built from ---------
    var v: u8[>..] = [];
    engine::version(v);
    print("engine ", v, " · my first game — step 2");

    // --- config: defaults, then an optional JSON file on top --------------
    var cfg = engine::default_config();
    cfg.title = "My First Game";

    // --- init: window + Vulkan device. Graceful: false + a logged reason
    // on failure — the game exits cleanly, it does not trap.
    guard engine::init(cfg) else { print("engine init failed"); return; }

    // --- step 2: build the world, then look at it -------------------------
    let cubes = build_world();
    print_world(cubes);

    // --- run: the engine owns the frame loop; this block runs once per
    // rendered frame until the window closes. dt is the scaled, clamped
    // frame time in seconds (pause freezes it; time_scale stretches it).
    engine::run() { dt => {
        if engine::frame_count() % 60 == 0 {
            print("frame ", engine::frame_count(), " · dt ", dt);
        }
    } };

    // --- shutdown: the reverse of init -------------------------------------
    engine::shutdown();
    print("window closed — bye");
}