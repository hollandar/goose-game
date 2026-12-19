// M5-T8 unit: time services completion (R-LOOP-2) — the PLAN test
// criteria: a pause/scale matrix of dt outcomes, and the paused engine
// still rendering. Deterministic stdout is compared against
// expected.txt by tools/run_tests.py.
//
//   A. the scale rule: scaled_dt(raw) = raw * scale across a matrix of
//      scales (dyadic values: exact f64 products), negative scales
//      clamp to 0 (time does not run backwards);
//   B. the pause rule: scaled_dt is EXACTLY 0 while paused at any
//      scale; the scale survives the pause (unpause resumes at it);
//      is_paused/time_scale mirror the state; unscaled_dt is 0
//      outside a run;
//   C. integration: a real (headless-safe) run — the paused engine
//      still renders: frames keep being delivered (frame_count
//      advances, the block runs) with dt exactly 0, a scene transform
//      driven by dt is static, and the unscaled clock (editor/render
//      time) keeps advancing while paused AND at zero time scale;
//      a restored scale runs healthy again; shutdown resets it all.
import engine from "../../..";
import engine.scene;
import std;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

fn near(a: f64, b: f64) -> bool {
    let d = a - b;
    if d < 0.0 { return -d < 1e-9; }
    return d < 1e-9;
}

// --- suite A: the scale rule ------------------------------------------------------

fn suite_a() {
    // The raw frame delta: 0.25 s (dyadic — every product below is
    // exact in f64, so the matrix asserts equalities, not tolerances).
    let raw: f64 = 0.25;

    engine::unpause();
    engine::set_time_scale(0.0);
    check("A scale 0", near(engine::scaled_dt(raw), 0.0));
    engine::set_time_scale(0.25);
    check("A scale 0.25", near(engine::scaled_dt(raw), 0.0625));
    engine::set_time_scale(0.5);
    check("A scale 0.5", near(engine::scaled_dt(raw), 0.125));
    engine::set_time_scale(1.0);
    check("A scale 1", near(engine::scaled_dt(raw), 0.25));
    engine::set_time_scale(2.0);
    check("A scale 2", near(engine::scaled_dt(raw), 0.5));
    engine::set_time_scale(4.0);
    check("A scale 4", near(engine::scaled_dt(raw), 1.0));

    // Negative scales clamp to 0 at the setter — time never runs
    // backwards, and the readback shows the clamp.
    engine::set_time_scale(-2.0);
    check("A negative clamps", engine::time_scale() == 0.0
          && engine::scaled_dt(raw) == 0.0);

    // The rule is pure: calling it changes no state.
    engine::set_time_scale(0.5);
    let d1 = engine::scaled_dt(raw);
    let d2 = engine::scaled_dt(raw);
    check("A rule is pure", d1 == d2 && engine::time_scale() == 0.5);
}

// --- suite B: the pause rule + state accessors --------------------------------------

fn suite_b() {
    // Paused: dt is EXACTLY 0 at any scale (game time frozen).
    engine::set_time_scale(0.5);
    engine::pause();
    check("B is_paused", engine::is_paused());
    check("B paused at 0.5", engine::scaled_dt(0.25) == 0.0);
    engine::set_time_scale(4.0); // scale changes while paused: still frozen
    check("B paused at 4", engine::scaled_dt(0.25) == 0.0);
    engine::set_time_scale(0.0);
    check("B paused at 0", engine::scaled_dt(0.25) == 0.0);

    // The scale SURVIVES the pause: unpause resumes at the current
    // scale (0 here — restore a real one to see it).
    engine::unpause();
    check("B unpause", !engine::is_paused());
    check("B scale survives pause", engine::scaled_dt(0.25) == 0.0);
    engine::set_time_scale(2.0);
    check("B resume at scale", near(engine::scaled_dt(0.25), 0.5));

    // Outside a run: the unscaled clock reads 0 (no frame yet).
    check("B unscaled outside run", engine::unscaled_dt() == 0.0);

    engine::set_time_scale(1.0); // healthy default for suite C
}

// --- suite C: integration — the paused engine still renders ---------------------------

fn suite_c() {
    guard engine::init(engine::default_config()) else {
        print("FAIL: engine::init"); exit(1);
    }

    // The "scene": one entity whose transform pos.x is driven by the
    // block's dt — the game-time consumer. Paused, it must not move.
    let e = scene::entity_new();
    check("C entity", e != scene::ENTITY_NONE);
    var pos: f64 = 0.0;

    // 1. A normal run: frames flow, the clock advances, the scene moves.
    var moving: i32 = 0;
    engine::run() { dt => {
        pos = pos + 1.0 * dt;
        if dt > 0.0 { moving = moving + 1; }
        if engine::frame_count() >= 30 { engine::request_close(); }
    } };
    check("C run frames", engine::frame_count() == 30);
    check("C clock advanced", moving > 0);
    check("C scene moved", pos > 0.0);
    let pos_at_pause = pos;

    // 2. PAUSED: the engine still renders — 40 more frames delivered,
    //    every dt exactly 0, the scene static, the unscaled clock
    //    (editor/render time) advancing (R-LOOP-2).
    engine::pause();
    var paused_ok: bool = true;
    var paused_flag_ok: bool = true;
    var unscaled_sum: f64 = 0.0;
    engine::run() { dt => {
        if dt != 0.0 { paused_ok = false; }
        if !engine::is_paused() { paused_flag_ok = false; }
        pos = pos + 1.0 * dt; // the frozen consumer: adding 0.0 is exact
        unscaled_sum = unscaled_sum + engine::unscaled_dt();
        if engine::frame_count() >= 70 { engine::request_close(); }
    } };
    engine::unpause();
    check("C paused: dt exactly 0", paused_ok);
    check("C paused: is_paused in block", paused_flag_ok);
    check("C paused: frames advanced", engine::frame_count() == 70);
    check("C paused: scene static", pos == pos_at_pause);
    check("C paused: unscaled clock ran", unscaled_sum > 0.0);

    // 3. Zero time scale: the same freeze mechanism, and the unscaled
    //    clock still runs (slow-mo to a halt is a scale, not a pause).
    engine::set_time_scale(0.0);
    var zero_ok: bool = true;
    var unscaled_sum2: f64 = 0.0;
    engine::run() { dt => {
        if dt != 0.0 { zero_ok = false; }
        unscaled_sum2 = unscaled_sum2 + engine::unscaled_dt();
        if engine::frame_count() >= 80 { engine::request_close(); }
    } };
    check("C scale 0: dt exactly 0", zero_ok);
    check("C scale 0: frames advanced", engine::frame_count() == 80);
    check("C scale 0: unscaled clock ran", unscaled_sum2 > 0.0);

    // 4. Restored scale: the loop runs healthy again (the exact factor
    //    is wall-clock dependent — the matrix in suites A/B covers the
    //    rule; here only the plumbing: frames flow, dt sane).
    engine::set_time_scale(0.5);
    var sane: bool = true;
    engine::run() { dt => {
        pos = pos + 0.5 * dt; // the consumer runs again
        if dt < 0.0 || dt > engine::MAX_FRAME_DT { sane = false; }
        if engine::frame_count() >= 90 { engine::request_close(); }
    } };
    check("C restored: dt sane", sane);
    check("C restored: frames advanced", engine::frame_count() == 90);
    check("C restored: scene moved", pos > pos_at_pause);

    // 5. Shutdown resets every time-service state.
    engine::shutdown();
    check("C shutdown: counter", engine::frame_count() == 0);
    check("C shutdown: scale", engine::time_scale() == 1.0);
    check("C shutdown: paused", !engine::is_paused());
    check("C shutdown: unscaled", engine::unscaled_dt() == 0.0);
}

fn main() {
    suite_a();
    suite_b();
    suite_c();
    print("time ok");
}
