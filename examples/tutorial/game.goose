// M7-T5 tutorial — step 5 (FINAL): packaging — config file + build.
//
// Guide: TUTORIAL.md (repo root). Companion branch: tutorial/step-5.
// Steps 1-4 (window + scene + spin system + input actions) are
// unchanged; this step layers a JSON config file over the code
// defaults and turns the game into a standalone executable
// (`goose build` — the guide's step 5 covers running and shipping it).
import engine from "../..";
import engine.scene;
import engine.input;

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

// The tutorial world: cube 0 is the player cube (this step drives it).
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

// --- actions: the player connects -------------------------------------------

// Define the semantic actions the game reads, then bind keys to them.
// Bindings are DATA: remapping (or a gamepad layer later) never touches
// the loop. 05_game's setup_input is the full form — it also puts the
// gameplay actions in a `game` context, so a menu pushing its own
// context silences them for free.
fn setup_input() {
    input::reset();
    let left = input::action_define("move_left", false);
    let right = input::action_define("move_right", false);
    let fwd = input::action_define("move_forward", false);
    let back = input::action_define("move_back", false);
    let jump = input::action_define("jump", false);
    if left == 0 || right == 0 || fwd == 0 || back == 0 || jump == 0 {
        print("FATAL: action_define failed"); exit(1);
    }
    // bind_default(action, source, code, mods) — WASD + arrows.
    if input::bind_default(left, input::SRC_KEY, input::KEY_A, 0) != 0
            || input::bind_default(left, input::SRC_KEY, input::KEY_LEFT, 0) != 0
            || input::bind_default(right, input::SRC_KEY, input::KEY_D, 0) != 0
            || input::bind_default(right, input::SRC_KEY, input::KEY_RIGHT, 0) != 0
            || input::bind_default(fwd, input::SRC_KEY, input::KEY_W, 0) != 0
            || input::bind_default(fwd, input::SRC_KEY, input::KEY_UP, 0) != 0
            || input::bind_default(back, input::SRC_KEY, input::KEY_S, 0) != 0
            || input::bind_default(back, input::SRC_KEY, input::KEY_DOWN, 0) != 0
            || input::bind_default(jump, input::SRC_KEY, input::KEY_SPACE, 0) != 0 {
        print("FATAL: bind_default failed"); exit(1);
    }
}

// Move the player cube by a world-space delta. Held actions accumulate
// into ONE delta per frame — one transform_set, not four.
fn move_system(player: u32, dx: f64, dz: f64) {
    var t, ok = scene::transform_get(player);
    if !ok { return; }
    t.pos.x = t.pos.x + dx;
    t.pos.z = t.pos.z + dz;
    scene::transform_set(player, t);
}

const HOP_H: f64 = 0.9;   // hop apex (world units)
const HOP_T: f64 = 0.45;  // hop duration (seconds)

// The jump arc: a pressed edge starts a hop (st = 0); this system rides
// a sine arc up and back down, then lands (st = -1 is idle). Edge
// trigger + a time-based system — the shape of any transient effect.
fn hop_system(player: u32, base_y: f64, st: f64&, dt: f64) {
    if st < 0.0 { return; }
    st = st + dt;
    var t, ok = scene::transform_get(player);
    if !ok { st = -1.0; return; }
    if st >= HOP_T {
        st = -1.0;
        t.pos.y = base_y;
    } else {
        t.pos.y = base_y + HOP_H * sin(3.141592653589793 * (st / HOP_T));
    }
    scene::transform_set(player, t);
}

fn main() {
    // --- version: the engine reports the bytes it was built from ---------
    var v: u8[>..] = [];
    engine::version(v);
    print("engine ", v, " · my first game — step 5 (final)");

    // --- config: defaults -> JSON file on top ------------------------------
    // Step 5: examples/tutorial/config.json (beside this file) overrides
    // the defaults below — the file wins; a missing file leaves the
    // defaults standing. The layering is always defaults -> file -> CLI
    // (engine::config_apply_args, see 00_triangle).
    var cfg = engine::default_config();
    cfg.title = "My First Game";
    engine::load_config_file(cfg, "examples/tutorial/config.json");

    // --- init: window + Vulkan device. Graceful: false + a logged reason
    // on failure — the game exits cleanly, it does not trap.
    guard engine::init(cfg) else { print("engine init failed"); return; }

    // --- step 2: build the world, then look at it -------------------------
    let cubes = build_world();
    print_world(cubes);

    // --- step 4: the player cube's resting Y (for the hop arc) -----------
    var pt, pok = scene::transform_get(cubes[0]);
    var player_y = if pok { pt.pos.y } else { 0.5 };

    // --- step 4: input actions (bindings are data) ------------------------
    setup_input();

    // --- per-frame state the systems share --------------------------------
    var angles: f64[>..] = [];
    var i: i64 = 0;
    while i < cubes.len { angles.push(0.0); i = i + 1; }
    var spin_t: f64 = 0.0;
    var hop_t = -1.0;   // < 0: idle; >= 0: seconds into the hop

    // --- run: the engine owns the frame loop; this block runs once per
    // rendered frame until the window closes. dt is the scaled, clamped
    // frame time in seconds (pause freezes it; time_scale stretches it).
    engine::run() { dt => {
        // Snapshot this frame's input state: the engine pumped events
        // before the block; update() scatters them into the action table.
        // The frame contract: update once, after pump, before queries.
        input::update();

        // step 3: the spin system.
        spin_system(cubes, angles, dt);
        spin_t = spin_t + dt;
        if spin_t >= 1.0 {
            spin_t = spin_t - 1.0;
            print("spin: cube 0 at ", angles[0], " rad");
        }

        // step 4: held actions accumulate into one move per frame...
        var speed = 3.0 * dt;
        var dx = 0.0;
        var dz = 0.0;
        input::when_held("move_left") { dx = dx - speed; };
        input::when_held("move_right") { dx = dx + speed; };
        input::when_held("move_forward") { dz = dz - speed; };
        input::when_held("move_back") { dz = dz + speed; };
        if dx != 0.0 || dz != 0.0 { move_system(cubes[0], dx, dz); }

        // ...and the pressed edge starts a hop the system rides out.
        input::when_pressed("jump") { hop_t = 0.0; print("jump!"); };
        hop_system(cubes[0], player_y, hop_t, dt);

        if engine::frame_count() % 60 == 0 {
            print("frame ", engine::frame_count(), " · dt ", dt);
        }
    } };

    // --- shutdown: the reverse of init -------------------------------------
    engine::shutdown();
    print("window closed — bye");
}