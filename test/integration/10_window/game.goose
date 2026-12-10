// M0-T5 integration: the full window round trip through the native shim —
// open with the R-PLAT-5 default config, a scripted resize injected
// through the backend's test hook, decoded by pump(), clean close.
//
// Runs against the real GLFW backend under Xvfb (CI) and the headless
// stub backend everywhere else; the expected output is identical on both
// (that parity is the point of the stub — see src/window/eng_window_stub.c).
import engine from "../../..";

fn main() {
    // Default config per R-PLAT-5: 1280x720, vsync on.
    var cfg = engine::default_config();
    print("config ", cfg.width, "x", cfg.height, " vsync ", cfg.vsync);
    if cfg.width != 1280 || cfg.height != 720 || !cfg.vsync {
        print("FAIL: default config");
        exit(1);
    }

    var w = engine::open(cfg);
    if w.handle == 0 {
        print("FAIL: open returned an invalid handle");
        exit(1);
    }
    print("open ok");

    // Drain anything the backend queued at open — a mapping X11 window
    // can deliver map-time events (the headless stub never does). Their
    // contents don't matter; pumping to empty must be stable. The final
    // 0-return below is the empty-queue stability check.
    var drained = 0;
    while drained < 64 {
        let n = engine::pump(w);
        if n <= 0 { break; }
        drained += n;
    }

    // Scripted resize through the same path the backend's framebuffer
    // callback uses (M0-T4 test hook). The queue was just drained, so
    // the next snapshot holds exactly this event on both backends.
    engine::inject_resize(w, 640, 480);
    engine::pump(w);
    if w.events.len != 1 {
        print("FAIL: snapshot held ", w.events.len, " events, expected 1");
        exit(1);
    }
    match w.events[0] {
        Resized r => {
            if r.width != 640 || r.height != 480 {
                print("FAIL: resize payload ", r.width, "x", r.height);
                exit(1);
            }
            print("resized ", r.width, "x", r.height);
        },
        _ => { print("FAIL: resize did not decode as Resized"); exit(1); }
    }

    // M0-T7: resize() + framebuffer_size() — the pair the frame loop
    // (M0-T8) uses to drive swapchain recreation. Both backends apply the
    // resize and report positive dimensions; exact framebuffer values are
    // backend-dependent (the inject above moved the stub's stored size,
    // the real window's is its own), so the invariants are what's
    // compared — the exact-extent asserts live in test/native/test_swapchain.c.
    if !engine::resize(w, 640, 480) {
        print("FAIL: resize rejected");
        exit(1);
    }
    var fw: i32 = 0; var fh: i32 = 0;
    if !engine::framebuffer_size(w, fw, fh) || fw <= 0 || fh <= 0 {
        print("FAIL: framebuffer_size ", fw, "x", fh);
        exit(1);
    }
    print("resize ok");

    // Not closed yet; close cleanly; the handle invalidates; a second
    // close must be a safe no-op.
    if w.closed {
        print("FAIL: window reported closed unexpectedly");
        exit(1);
    }
    engine::close(w);
    engine::close(w);
    print("close ok ", w.handle == 0);

    // Guards on the invalidated handle: both queries refuse, and
    // framebuffer_size zeroes its out params.
    var cw: i32 = 1; var ch: i32 = 1;
    print("closed guards ", engine::framebuffer_size(w, cw, ch) == false &&
          cw == 0 && ch == 0 && engine::resize(w, 1, 1) == false);

    engine::window_term();
    print("window ok");
}
