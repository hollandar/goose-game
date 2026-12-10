// M0-T8 unit: fixed-step accumulator math + time-service setters — pure
// Goose (no window, no Vulkan), environment-independent like
// 10_event_decode. Exact step counts and remainders use binary-exact
// rates (powers of two, where step = 1/hz is an exact double); the 60 Hz
// default is asserted where its math is exact too (adding exactly one
// step per call never drifts). Deterministic stdout is compared against
// expected.txt by tools/run_tests.py.
//
// Loop-level time-scale/pause semantics (the dt the block actually
// receives) live in test/integration/20_run — they only exist inside
// run(); this file covers the setters' state round-trips.
import engine from "../../..";
import std;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

fn main() {
    // --- exact step counts at binary-exact rates -------------------------
    var a = engine::acc_new(64.0); // step = 1/64, an exact double
    check("64Hz: 1.0s -> 64 steps", engine::acc_advance(a, 1.0) == 64);
    check("64Hz: carry drains to exactly 0", a.carry == 0.0);
    check("64Hz: steps counter", a.steps == 64);

    // dt below one step: no steps, the carry accumulates
    var b = engine::acc_new(64.0);
    check("64Hz: 0.01s -> 0 steps", engine::acc_advance(b, 0.01) == 0);
    check("64Hz: carry kept", b.carry > 0.0099 && b.carry < 0.0101);
    check("64Hz: +1/64 -> 1 step", engine::acc_advance(b, 1.0 / 64.0) == 1);
    check("64Hz: carry back near 0.01", b.carry > 0.0099 && b.carry < 0.0101);

    // long exact sequence: 0.5s chunks at 64Hz -> 32 steps each, no drift
    var c = engine::acc_new(64.0);
    var total: i32 = 0;
    for i in 0..10 {
        total = total + engine::acc_advance(c, 0.5);
    }
    check("64Hz: 10x0.5s -> 320 steps", total == 320);
    check("64Hz: no drift over the sequence", c.carry == 0.0);

    // remainder below one step, exact subtraction at 16Hz (step 1/16)
    var e = engine::acc_new(16.0);
    check("16Hz: 0.1s -> 1 step", engine::acc_advance(e, 0.1) == 1);
    check("16Hz: carry = 0.0375", e.carry > 0.0374 && e.carry < 0.0376);
    check("16Hz: +1/16 -> 1 step", engine::acc_advance(e, 0.0625) == 1);
    check("16Hz: carry ~0.0375 again", e.carry > 0.0374 && e.carry < 0.0376);

    // --- the 60 Hz default: adding exactly one step per call is exact ---
    var d = engine::acc_new(60.0);
    var dtotal: i32 = 0;
    for i in 0..100 {
        dtotal = dtotal + engine::acc_advance(d, 1.0 / 60.0);
    }
    check("60Hz: 100x one step -> 100 steps", dtotal == 100);
    check("60Hz: no drift", d.carry == 0.0);

    // negative dt counts as zero (clock paranoia), carry untouched
    check("negative dt -> 0 steps", engine::acc_advance(d, -1.0) == 0);
    check("negative dt: carry untouched", d.carry == 0.0);

    // --- interpolation alpha in [0, 1) ------------------------------------
    var f = engine::acc_new(4.0); // step = 0.25, exact
    engine::acc_advance(f, 0.1);  // carry = 0.1, no step
    let alpha = engine::acc_alpha(f);
    check("alpha in [0,1)", alpha >= 0.0 && alpha < 1.0);
    check("alpha = carry/step = 0.4", alpha > 0.3999 && alpha < 0.4001);
    check("alpha of a drained accumulator is 0",
          engine::acc_alpha(a) == 0.0);

    // --- time-service setters (state round-trips) -------------------------
    check("frame_count starts at 0", engine::frame_count() == 0);
    engine::set_time_scale(2.5);
    check("time_scale round-trip", engine::time_scale() == 2.5);
    engine::set_time_scale(-1.0);
    check("negative scale clamps to 0", engine::time_scale() == 0.0);
    engine::set_time_scale(1.0);
    check("scale restored", engine::time_scale() == 1.0);
    engine::pause();
    engine::unpause(); // no run in flight: must not disturb anything
    check("pause/unpause survive without a run", true);

    // constants the loop and the M4 physics hook build on
    check("default rate is 60Hz", engine::DEFAULT_FIXED_STEP_HZ == 60.0);
    check("MAX_FRAME_DT bounds a stall",
          engine::MAX_FRAME_DT > 0.0 && engine::MAX_FRAME_DT <= 1.0);

    print("accumulator ok");
}
