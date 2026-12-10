// M0-T8 integration: the frame loop end to end (PLAN M0-T8 test
// criteria): a 100-frame run delivers exactly 100 frames (frame counter
// == 100), the counter accumulates across run() calls, pause freezes dt
// (every block dt is exactly 0.0 while the loop keeps running), a zero
// time scale does the same, and shutdown() resets the state. The native
// half of the criterion — no fence stalls, validation clean — is the
// 100-frame begin_frame/end_frame loop in test/native/test_swapchain.c.
//
// Runs on the stub window backend (dev machines) and the real GLFW
// backend under Xvfb (CI); no Vulkan runtime needed: without one the
// loop is window-only and every invariant here holds identically
// (graceful-degradation pattern, DESIGN §9). Deterministic stdout is
// compared against expected.txt by tools/run_tests.py.
import engine from "../../..";
import std;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

fn main() {
    guard engine::init(engine::default_config()) else {
        print("FAIL: engine::init");
        exit(1);
    }

    // --- 100-frame run: frame counter == 100 (PLAN criterion) ------------
    // The block sees the 1-based count, so closing at >= 100 stops the
    // loop at exactly 100. dt is wall-clock real: never negative, and
    // the clock must have advanced at least once over 100 frames.
    var dt_sum: f64 = 0.0;
    var pos_frames: i32 = 0;
    engine::run() { dt => {
        dt_sum = dt_sum + dt;
        if dt > 0.0 { pos_frames = pos_frames + 1; }
        if engine::frame_count() >= 100 { engine::request_close(); }
    } };
    check("100-frame run: counter == 100", engine::frame_count() == 100);
    check("100-frame run: dt never negative", dt_sum >= 0.0);
    check("100-frame run: clock advanced", pos_frames > 0);

    // --- pause: dt exactly 0.0, the loop keeps running --------------------
    engine::pause();
    var paused_ok: bool = true;
    var pframes: i32 = 0;
    engine::run() { dt => {
        if dt != 0.0 { paused_ok = false; }
        pframes = pframes + 1;
        if pframes >= 10 { engine::request_close(); }
    } };
    check("pause: every dt exactly 0", paused_ok);
    check("pause: loop kept running (10 frames)", pframes == 10);
    check("pause: counter accumulates across runs",
          engine::frame_count() == 110);
    engine::unpause();

    // --- zero time scale: same freeze mechanism ----------------------------
    engine::set_time_scale(0.0);
    var zero_ok: bool = true;
    var zframes: i32 = 0;
    engine::run() { dt => {
        if dt != 0.0 { zero_ok = false; }
        zframes = zframes + 1;
        if zframes >= 5 { engine::request_close(); }
    } };
    check("scale 0: every dt exactly 0", zero_ok);
    check("scale 0: counter accumulates", engine::frame_count() == 115);

    // --- restored scale: the loop runs healthy again -----------------------
    // (The exact scale factor is wall-clock dependent and not assertable
    // here; the scaled-time math is unit-tested in 40_accumulator.)
    engine::set_time_scale(2.0);
    var sframes: i32 = 0;
    engine::run() { dt => {
        if dt < 0.0 { check("scale 2: dt negative", false); }
        sframes = sframes + 1;
        if sframes >= 5 { engine::request_close(); }
    } };
    check("scale 2: frames ran", sframes == 5);
    check("scale 2: counter accumulates", engine::frame_count() == 120);

    // --- clean shutdown: state resets, a fresh init/run could start --------
    engine::shutdown();
    check("shutdown resets the frame counter", engine::frame_count() == 0);
    check("shutdown resets the time scale", engine::time_scale() == 1.0);

    print("run ok");
}
