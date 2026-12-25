// M7-T5 tutorial — step 1: engine import + first window.
//
// Guide: TUTORIAL.md (repo root). Companion branch: tutorial/step-1.
//
// The engine is imported BY PATH — the engine repo sits beside your
// game's directory (TUTORIAL.md step 0). Only the root file declares
// package sources; sibling modules are plain imports (Goose packages).
import engine from "../..";

fn main() {
    // --- version: the engine reports the bytes it was built from ---------
    var v: u8[>..] = [];
    engine::version(v);
    print("engine ", v, " · my first game — step 1");

    // --- config: defaults, then an optional JSON file on top --------------
    var cfg = engine::default_config();
    cfg.title = "My First Game";

    // --- init: window + Vulkan device. Graceful: false + a logged reason
    // on failure — the game exits cleanly, it does not trap.
    guard engine::init(cfg) else { print("engine init failed"); return; }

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