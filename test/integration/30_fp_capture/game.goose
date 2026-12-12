// M1-T8 integration: the FP controller's capture toggle (R-INP-5) reaches
// the window shim and reads back — captured = hidden+locked (2), free =
// normal (0). Runs against the real GLFW backend under Xvfb (CI) and the
// headless stub backend everywhere else; the expected output is identical
// on both (the stub mirrors the shim's cursor-mode flag, see
// src/window/eng_window_stub.c — that parity is the point).
//
// The controller half (mouse-look gating, movement) is covered
// deterministically by test/unit/98_fp_camera; this test only proves the
// state change crosses the FFI boundary into the window.
import engine from "../../..";
import engine.camera;
import std;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

fn main() {
    var w = engine::open(engine::default_config());
    if w.handle == 0 {
        print("FAIL: open returned an invalid handle");
        exit(1);
    }

    // Starting free: the shim reports the normal cursor mode.
    var st = camera::fp_new(w.handle, false);
    check("fp_new applies free mode", camera::cursor_mode(w.handle) == camera::CURSOR_FREE);

    // The capture-toggle edge through update() flips state + shim flag.
    var cam = camera::camera_new();
    camera::update(cam, st, camera::FrameInput { capture_pressed: true }, 0.0);
    check("capture_pressed captures", st.captured
          && camera::cursor_mode(w.handle) == camera::CURSOR_CAPTURED);
    camera::update(cam, st, camera::FrameInput { capture_pressed: true }, 0.0);
    check("capture_pressed releases", !st.captured
          && camera::cursor_mode(w.handle) == camera::CURSOR_FREE);

    // The direct setter mirrors too (idempotent, games use it outside the
    // frame input).
    camera::set_captured(st, true);
    check("set_captured applies", camera::cursor_mode(w.handle) == camera::CURSOR_CAPTURED);
    camera::set_captured(st, true);
    check("set_captured idempotent", camera::cursor_mode(w.handle) == camera::CURSOR_CAPTURED);
    camera::set_captured(st, false);

    // An invalid handle is refused, not crashed (handle convention).
    check("cursor_mode guards zero handle", camera::cursor_mode(0) < 0);

    engine::close(w);
    engine::window_term();
    print("fp capture ok");
}
