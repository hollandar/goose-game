// M8-T5 unit: R-INP-6 — the scripted gamepad lifecycle + deadzone golden
// snapshot. The M8-T5 criterion: "scripted gamepad connect/input/
// disconnect and deadzone cases match golden snapshots."
//
// The flow scripts a device through the shim's inject hooks (the
// eng_window_inject_resize precedent — no hardware needed, both backends):
//   1. connect    — the hot-plug event rides the window snapshot (the
//                   global gamepad ring, folded in by engine::pump) and
//                   the full input frame path (input::pump -> feed ->
//                   update) passes it through without disturbing actions.
//   2. input      — scripted axis/button values read back through the
//                   standard mapping (GLFW's Xbox-style layout), and the
//                   deadzone helpers rescale them.
//   3. disconnect — the event, the absent state, the rejected vibrate,
//                   and the neutral re-connect (disconnect clears state).
//
// Golden values: floats print as (v * 1000) as i32 — exact for the
// power-of-two values used here and independent of the platform's float
// formatting. The deadzone inputs/outputs are chosen so the rescale is
// exact in binary:
//   stick(0.625, 0, 0.25)    -> (0.5, 0)        [(0.625-0.25)/0.75 = 0.5]
//   stick(1.0,   0, 0.25)    -> (1.0, 0)        [full throw]
//   stick(0.25,  0, 0.25)    -> (0, 0)          [boundary: len == dz]
//   stick(0.125, 0.125, 0.25)-> (0, 0)          [inside the deadzone]
//   stick(0.3125, 0.3125, .25)-> (0.1809.., .)  -> 180/180 [diagonal]
//   axis(0.875, 0.25)        -> 0.8333..        -> 833
//   axis(-0.5, 0.25)         -> -0.3333..       -> -333 [sign kept]
//   axis(0.25, 0.25)         -> 0               [boundary]
//
// Backend-agnostic (the stub backend's table is inject-only; the GLFW
// backend's real joystick path is dead code without hardware — the
// inject path is the contract both share). No Vulkan, no display.
import engine from "../../..";
import engine.input;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

fn main() {
    input::reset();

    // A window to pump the global gamepad ring through (headless-safe:
    // the stub backend is in-memory tokens, the GLFW backend runs under
    // Xvfb on CI).
    var cfg = engine::Config { title: "gp", width: 64, height: 64, .. };
    var w = engine::open(cfg);
    check("window open", w.handle != 0);

    // The standard mapping table (GLFW's Xbox-style layout).
    check("mapping axes", input::GP_AXIS_LX == 0 && input::GP_AXIS_LY == 1
          && input::GP_AXIS_LT == 2 && input::GP_AXIS_RX == 3
          && input::GP_AXIS_RY == 4 && input::GP_AXIS_RT == 5);
    check("mapping buttons", input::GP_BTN_A == 0 && input::GP_BTN_B == 1
          && input::GP_BTN_X == 2 && input::GP_BTN_Y == 3
          && input::GP_BTN_DPAD_RIGHT == 14 && input::GP_MAX == 4);

    // --- 1. connect: the hot-plug event rides the frame path --------------
    engine::gamepad_inject_connect(0);
    input::pump(w);      // engine::pump + feed_all — the real frame path
    input::update();     // the action snapshot must come through untouched
    check("one event", w.events.len == 1);
    var conn = false;
    if w.events.len == 1 {
        match w.events[0] {
            GamepadConnected v => { conn = v.slot == 0; },
            _ => {},
        }
    }
    check("GamepadConnected slot 0", conn);
    print("connect slot 0");

    // Hot-plug events are TRANSITIONS: re-connecting a present slot is
    // idempotent and queues nothing.
    engine::gamepad_inject_connect(0);
    engine::pump(w);
    check("reconnect quiet", w.events.len == 0);

    // --- 2. input: scripted values through the standard mapping -----------
    engine::gamepad_inject_axis(0, input::GP_AXIS_LX, 0.875);
    engine::gamepad_inject_axis(0, input::GP_AXIS_LY, 0.0);
    engine::gamepad_inject_button(0, input::GP_BTN_X, 1);
    var st = input::gamepad_state(0);
    check("state present", st.present);
    check("lx value", (st.axes[input::GP_AXIS_LX] * 1000.0) as i32 == 875);
    check("x pressed", st.buttons[input::GP_BTN_X] == 1);
    check("a idle", st.buttons[input::GP_BTN_A] == 0);
    print("axis lx ", (st.axes[0] * 1000.0) as i32,
          " ly ", (st.axes[1] * 1000.0) as i32);
    print("button x ", st.buttons[input::GP_BTN_X]);

    // --- deadzone golden: radial stick rescale -----------------------------
    let s1 = input::gamepad_stick(0.625, 0.0, 0.25);
    check("stick rescale", (s1.x * 1000.0) as i32 == 500
          && (s1.y * 1000.0) as i32 == 0);
    print("stick ", (s1.x * 1000.0) as i32, " ", (s1.y * 1000.0) as i32);

    let s2 = input::gamepad_stick(1.0, 0.0, 0.25);   // full throw -> 1.0
    check("stick full", (s2.x * 1000.0) as i32 == 1000);
    print("stick ", (s2.x * 1000.0) as i32, " ", (s2.y * 1000.0) as i32);

    let s3 = input::gamepad_stick(0.25, 0.0, 0.25);  // boundary len == dz
    check("stick boundary", (s3.x * 1000.0) as i32 == 0
          && (s3.y * 1000.0) as i32 == 0);
    print("stick ", (s3.x * 1000.0) as i32, " ", (s3.y * 1000.0) as i32);

    let s4 = input::gamepad_stick(0.125, 0.125, 0.25); // inside deadzone
    check("stick inside", (s4.x * 1000.0) as i32 == 0
          && (s4.y * 1000.0) as i32 == 0);
    print("stick ", (s4.x * 1000.0) as i32, " ", (s4.y * 1000.0) as i32);

    let s5 = input::gamepad_stick(0.3125, 0.3125, 0.25); // diagonal path
    check("stick diagonal", (s5.x * 1000.0) as i32 == 180
          && (s5.y * 1000.0) as i32 == 180);
    print("stick ", (s5.x * 1000.0) as i32, " ", (s5.y * 1000.0) as i32);

    // --- deadzone golden: per-axis rescale (triggers) -----------------------
    let a1 = input::gamepad_axis(0.875, 0.25);
    check("axis rescale", (a1 * 1000.0) as i32 == 833);
    print("axis ", (a1 * 1000.0) as i32);

    let a2 = input::gamepad_axis(-0.5, 0.25);
    check("axis sign", (a2 * 1000.0) as i32 == -333);
    print("axis ", (a2 * 1000.0) as i32);

    let a3 = input::gamepad_axis(0.25, 0.25);
    check("axis boundary", (a3 * 1000.0) as i32 == 0);
    print("axis ", (a3 * 1000.0) as i32);

    // --- vibration hook ------------------------------------------------------
    check("vibrate present", input::gamepad_vibrate(0, 0.0, 0.5));
    check("vibrate bad slot", !input::gamepad_vibrate(9, 0.0, 0.5));
    print("vibrate ok");

    // --- 3. disconnect: event + absent state + neutral re-connect ----------
    engine::gamepad_inject_disconnect(0);
    engine::pump(w);
    check("one event", w.events.len == 1);
    var disc = false;
    if w.events.len == 1 {
        match w.events[0] {
            GamepadDisconnected v => { disc = v.slot == 0; },
            _ => {},
        }
    }
    check("GamepadDisconnected slot 0", disc);
    print("disconnect slot 0");

    var st2 = input::gamepad_state(0);
    check("absent", !st2.present);
    check("vibrate absent", !input::gamepad_vibrate(0, 0.0, 0.5));
    let pv = if st2.present { 1 } else { 0 };
    print("absent ", pv);

    // Re-connect starts neutral: the disconnect cleared the scripted state.
    engine::gamepad_inject_connect(0);
    engine::pump(w);
    var st3 = input::gamepad_state(0);
    check("reconnected", st3.present);
    check("neutral", (st3.axes[0] * 1000.0) as i32 == 0
          && st3.buttons[0] == 0);
    print("reconnect neutral");

    // A bad slot reads as absent with zeroed state — never a crash.
    var st4 = input::gamepad_state(9);
    check("bad slot absent", !st4.present);
    check("bad slot zero", (st4.axes[0] * 1000.0) as i32 == 0);
    print("bad slot absent");

    engine::close(w);
    print("gamepad ok");
}