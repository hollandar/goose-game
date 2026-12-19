// M5-T9 skeleton: a game written against the FROZEN engine::run
// contract — the API-shape reference (M5-T11 grows this into the sample
// game; the shape stays). Everything a game touches, in the frozen
// form:
//
//   * config: default_config -> CLI (R-LOOP-6's layering, no config
//     file at this size),
//   * init with the error contract: false = nothing to run (exit);
//     partial failures degrade and log — the game reads engine::headless()
//     / swapchain() to pick its frame cap,
//   * input (M5-T4..T6): action_define + bind_default (user rebinds
//     replace the defaults through bindings.json; a missing file is a
//     no-op), contexts gate the gameplay actions, context-free actions
//     (pause, slow-mo) fire everywhere; per frame the block folds the
//     window's event snapshot in and updates BEFORE querying (R-INP-7),
//   * the block callback contract (R-LOOP-1): dt is GAME time (scaled
//     by time_scale, exactly 0 while paused); the fixed-step hook is a
//     PULL — last_fixed_steps()/fixed_alpha() at the top of the block
//     (no registration: Goose stores no function values),
//   * time services (R-LOOP-2): the pause toggle and the slow-mo hook
//     are two lines each; movement consumes dt and is paused/slowed
//     for free,
//   * the scene container + event bus (R-LOOP-3): entities carry
//     Transforms; the spawn announcements drain through event_each,
//   * shutdown: engine::shutdown() resets every subsystem's state, so
//     the next init()/run() cycle starts fresh.
//
// No rendering: the skeleton is the API shape, not a picture (M5-T11
// adds the ImGui panel + the render pass). Windowless runs (CI, the
// headless stub) cap at FRAME_CAP frames and exit; windowed runs are
// uncapped — close the window.
//
// Run from the repo root:
//   goose run examples/05_game/game.goose
// Controls: WASD/arrows move · Space jump · P pause · LeftShift slow-mo.
import engine from "../..";
import engine.scene;
import engine.input;

// --- constants ------------------------------------------------------------------

// The windowless frame cap: the M5-T9 test criterion runs the skeleton
// 600 frames headless, assert-free — the cap makes that terminate.
const FRAME_CAP: u64 = 600;

const MOVE_SPEED: f64 = 4.0;  // m/s in game time
const SLOW_SCALE: f64 = 0.25; // the slow-mo hook's scale
const GAME_NAME:  u8[:] = "05_game"; // the bindings.json identity

// --- setup: the frozen game-shape calls ---------------------------------------------

/// Define the actions, bind their defaults, seed the user's rebinds.
/// Returns the action count; exits on a setup failure that a fresh
/// reset() cannot cause (the honest error-propagation shape: codes are
/// checked, nothing is ignored).
fn setup_input() -> i64 {
    // Wipe any previous state and re-seed the base `game` context
    // (M5-T6: the stack always has a top; bindings without contexts —
    // the global rule — fire in every context).
    input::reset();

    // Movement: WASD + arrows, gated to the `game` context (a menu
    // that pushes its own context silences them for free). Every
    // action gets two bindings — bind_default marks them DEFAULTS, so
    // a user's bindings.json replaces the active set wholesale
    // (M5-T5) while the defaults table survives for reset.
    let fwd = input::action_define("move_forward", false);
    let back = input::action_define("move_back", false);
    let left = input::action_define("move_left", false);
    let right = input::action_define("move_right", false);
    let jump = input::action_define("jump", false);
    if fwd == 0 || back == 0 || left == 0 || right == 0 || jump == 0 {
        print("FATAL: action_define failed"); exit(1);
    }
    var bad = false;
    if input::bind_default(fwd, input::SRC_KEY, input::KEY_W, 0) != 0
            || input::bind_default(fwd, input::SRC_KEY, input::KEY_UP, 0) != 0
            || input::bind_default(back, input::SRC_KEY, input::KEY_S, 0) != 0
            || input::bind_default(back, input::SRC_KEY, input::KEY_DOWN, 0)
                != 0
            || input::bind_default(left, input::SRC_KEY, input::KEY_A, 0)
                != 0
            || input::bind_default(left, input::SRC_KEY, input::KEY_LEFT, 0)
                != 0
            || input::bind_default(right, input::SRC_KEY, input::KEY_D, 0)
                != 0
            || input::bind_default(right, input::SRC_KEY, input::KEY_RIGHT, 0)
                != 0
            || input::bind_default(jump, input::SRC_KEY, input::KEY_SPACE, 0)
                != 0 {
        bad = true;
    }
    if bad { print("FATAL: bind_default failed"); exit(1); }

    // Contexts: the gameplay actions live in `game`; pause and slow-mo
    // stay context-free (raw visibility — they fire in every context).
    var c: i64 = 0;
    while c < 5 {
        let a = if c == 0 { fwd } else if c == 1 { back }
                else if c == 2 { left } else if c == 3 { right }
                else { jump };
        if input::action_add_context(a, "game") != 0 {
            print("FATAL: action_add_context failed"); exit(1);
        }
        c += 1;
    }
    let pause = input::action_define("pause", false);
    let slow = input::action_define("slowmo", false);
    if pause == 0 || slow == 0
            || input::bind_default(pause, input::SRC_KEY, input::KEY_P, 0)
                != 0
            || input::bind_default(slow, input::SRC_KEY,
                                   input::KEY_LEFT_SHIFT, 0) != 0 {
        print("FATAL: pause/slowmo setup failed"); exit(1);
    }

    // User rebinds (M5-T5): bindings.json REPLACES the active set —
    // a missing file is a no-op (the defaults stand), a malformed or
    // wrong-version file is reported and skipped (defaults survive).
    let path = input::bindings_path(GAME_NAME);
    let r = input::load_bindings(path);
    if r < 0 {
        print("note: bindings not loaded (", r,
              ") — running on defaults");
    }
    return input::action_count();
}

/// What setup_scene built (the skeleton level; M5-T11 makes it real).
struct LevelInfo {
    player:   u32 = 0,
    entities: i64 = 0,
    spawns:   i64 = 0,
}

/// Build the skeleton level: ground + player + two collectible
/// placeholders. Exits on a failed entity_new (the arena-full path is
/// the honest failure; the skeleton's four entities cannot hit it).
fn setup_scene() -> LevelInfo {
    scene::clear();

    let ground = scene::entity_new();
    let player = scene::entity_new();
    let m1 = scene::entity_new();
    let m2 = scene::entity_new();
    if ground == scene::ENTITY_NONE || player == scene::ENTITY_NONE
            || m1 == scene::ENTITY_NONE || m2 == scene::ENTITY_NONE {
        print("FATAL: entity_new failed"); exit(1);
    }
    var pt = scene::Transform { .. };
    pt.pos = vec3<f64> { 0.0, 0.0, 3.0 };
    scene::transform_set(player, pt);
    var mt = scene::Transform { .. };
    mt.pos = vec3<f64> { -2.0, 0.5, -2.0 };
    scene::transform_set(m1, mt);
    mt.pos = vec3<f64> { 2.0, 0.5, -2.0 };
    scene::transform_set(m2, mt);

    // The event bus shape (R-LOOP-3): entity_new announced every
    // spawn — the zero-allocation block drain consumes them.
    var spawns: i64 = 0;
    scene::event_each() { ev =>
        if ev.kind == scene::EV_ENTITY_SPAWNED { spawns = spawns + 1; }
    };
    var info = LevelInfo { .. };
    info.player = player;
    info.entities = scene::entity_count();
    info.spawns = spawns;
    return info;
}

// --- main ---------------------------------------------------------------------------

fn main() {
    var v: u8[>..] = [];
    engine::version(v);
    print("engine ", v, " · M5 skeleton: the frozen game shape");

    // Config: defaults -> CLI (no config file at this size).
    var cfg = engine::default_config();
    cfg.title = "05_game (M5 skeleton)";
    var cli: (const u8[:])[>..] = [];
    for a in args() { cli.push(a); }
    engine::config_apply_args(cfg, cli[..]);

    // Init + the error contract: false = nothing to run — exit loudly
    // (a CI gate must not pass on a dead engine). Partial failures
    // degrade with a log; the game picks its cap from the state.
    guard engine::init(cfg) else {
        print("FATAL: engine::init failed (no window, no Vulkan)");
        exit(1);
    }
    // No swapchain (window-only mode) or headless surface: the run must
    // terminate; windowed + rendered runs are uncapped (close the window).
    var capped = engine::headless() || engine::swapchain().handle == 0;

    let n_actions = setup_input();
    let lvl = setup_scene();
    let player = lvl.player;

    // --- the frozen block contract ------------------------------------------------
    // dt: GAME time (scaled, paused-exact-zero). Fixed step: PULL at
    // the top (M5-T11 swaps in physics::tick(world, steps, alpha)
    // here — the engine never imports physics).
    var t = scene::Transform { .. };
    let got_t, t_ok = scene::transform_get(player);
    if t_ok { t = got_t; }
    var total_steps: i64 = 0;
    var jumps: i64 = 0;

    engine::run() { dt => {
        if capped && engine::frame_count() >= FRAME_CAP {
            engine::request_close();
        }

        // 1. Input: fold this frame's snapshot, then update — queries
        //    read the one stable snapshot (R-INP-7). engine::run has
        //    already pumped the window before the block.
        input::feed_all(engine::window().events);
        input::update();

        // 2. The fixed-step hook shape (pull, not registration).
        total_steps = total_steps + engine::last_fixed_steps() as i64;

        // 3. Movement consumes GAME time — pause and slow-mo apply
        //    for free (dt is the scaled, pausable delta).
        input::when_held("move_forward") {
            t.pos.z = t.pos.z - MOVE_SPEED * dt;
        };
        input::when_held("move_back") {
            t.pos.z = t.pos.z + MOVE_SPEED * dt;
        };
        input::when_held("move_left") {
            t.pos.x = t.pos.x - MOVE_SPEED * dt;
        };
        input::when_held("move_right") {
            t.pos.x = t.pos.x + MOVE_SPEED * dt;
        };
        input::when_pressed("jump") { jumps = jumps + 1; };

        // 4. The slow-mo hook (R-LOOP-2): held = quarter speed,
        //    released = real time. A slider maps onto the same knob.
        let sm, sm_ok = input::action_state("slowmo");
        if sm_ok {
            engine::set_time_scale(if sm.held { SLOW_SCALE } else { 1.0 });
        }

        // 5. The pause toggle: game time freezes (dt exactly 0), the
        //    engine keeps delivering frames and presenting (R-LOOP-2).
        input::when_pressed("pause") {
            if engine::is_paused() { engine::unpause(); }
            else { engine::pause(); }
        };

        // 6. Write the transform back (the container is the source of
        //    truth; render/physics read from it).
        scene::transform_set(player, t);
    } };

    // --- summary + shutdown ---------------------------------------------------------
    // (Wall-clock-dependent fields vary windowed; the headless run is
    // deterministic in frame count — the M5-T9 criterion.)
    print("05_game: ", engine::frame_count(), " frames · ", lvl.entities,
          " entities (", lvl.spawns, " spawn events) · ", n_actions,
          " actions · ", total_steps, " fixed steps · ", jumps, " jumps");
    engine::shutdown();
    input::reset(); // module state fresh for the next cycle
    print("05_game ok");
}
