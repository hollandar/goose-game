// M8-T5 unit: R-PLAT-3 — the multi-window handle lifecycle. The M8-T5
// criterion: "Two windows can be created and destroyed through the public
// handle API even if v1 renders only the primary window."
//
// The Window API (engine::open / pump / close) is handle-based: open
// returns a Window{handle} (0 = failure), and the shim keeps a table of
// window slots (ENG_WINDOW_MAX = 8) with 1-based handles. This test pins
// the future-safe multi-window contract through the public API: two
// windows open to distinct live handles, each carries its OWN event queue
// (a resize injected into one and drained never touches the other), and
// close invalidates the handle with the slot reusable. v1 renders only
// the primary window — this test renders nothing; it verifies the handle
// lifecycle a future multi-window renderer will stand on.
//
// Backend-agnostic: the stub backend (in-memory tokens — the local Goose
// build, no display needed) and the GLFW backend under Xvfb (CI; its
// eng_window_create does the lazy glfwInit). Both hand out the same
// 1-based table handles, so every check here runs identically on either.
// Pure window API — no Vulkan, no rendering.
import engine from "../../..";

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

// Number of Resized events in w's snapshot, or -1 if any is not side x side.
// Other kinds are ignored: a real backend queues its own events too (under
// Xvfb the pointer sits inside window B, which reports a Cursor event).
fn resizes(w: engine::Window&, side: i32) -> i32 {
    var n: i32 = 0;
    var wrong = false;
    for ev in w.events {
        match ev {
            Resized v => {
                n += 1;
                if v.width != side || v.height != side { wrong = true; }
            },
            _ => {},
        }
    }
    return if wrong { -1 } else { n };
}

fn main() {
    // --- two windows open to distinct live handles -------------------------
    var cfgA = engine::Config { title: "A", width: 640, height: 480, .. };
    var cfgB = engine::Config { title: "B", width: 800, height: 600, .. };
    var wa = engine::open(cfgA);
    var wb = engine::open(cfgB);
    check("A open", wa.handle != 0);
    check("B open", wb.handle != 0);
    check("handles distinct", wa.handle != wb.handle);
    check("A size at open", wa.width == 640 && wa.height == 480);
    check("B size at open", wb.width == 800 && wb.height == 600);

    // --- per-window event queues are independent ---------------------------
    // Inject a resize into each and drain each: A sees only its own resize,
    // B sees only its own. A shared (or aliased) queue would cross the
    // payloads — this is what proves the two handles are distinct windows
    // and not two views of one slot.
    engine::inject_resize(wa, 100, 100);
    engine::inject_resize(wb, 200, 200);
    engine::pump(wa);
    engine::pump(wb);
    check("A resize payload", resizes(wa, 100) == 1);
    check("B resize payload", resizes(wb, 200) == 1);
    // A's queue is drained; a second pump of A finds no resize — B's did
    // not leak across.
    engine::pump(wa);
    check("A drained", resizes(wa, 100) == 0);

    // --- close invalidates the handle; the slot is reusable ----------------
    engine::close(wa);
    engine::close(wb);
    check("A handle invalidated", wa.handle == 0);
    check("B handle invalidated", wb.handle == 0);
    // pump/close on an invalidated (zero-handle) window are safe no-ops.
    check("pump zero safe", engine::pump(wa) == 0);
    engine::close(wa); // double close: no-op
    // Re-open: the freed slot comes back as a valid handle (the table
    // recycles — the handle API never leaks a slot on close).
    var wc = engine::open(cfgA);
    check("re-open after close", wc.handle != 0);
    engine::close(wc);

    print("two-window handle ok");
}
