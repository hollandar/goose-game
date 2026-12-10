// M0-T8 frame-loop demo: the engine lifecycle (init -> run -> shutdown)
// with the per-frame block. Runs exactly 120 frames, then closes — the
// block sees the 1-based frame_count() and can stop the run at an exact
// count. The swapchain may or may not exist (no Vulkan runtime on a dev
// machine): the loop is identical either way — window-only mode skips
// acquire/present. The Vulkan triangle itself lands in M0-T9; this
// example grows into the full M0 demo (PLAN.md M0-T11).
// Examples live inside the engine package but are standalone root files:
// they declare the package by relative path (packages.md §4).
import engine from "../..";
import engine.scene;

fn main() {
    var v: u8[>..] = [];
    engine::version(v);
    print("engine ", v, " · module: ", scene::name());

    var cfg = engine::default_config();
    cfg.title = "00_triangle (M0-T8 frame loop)";
    guard engine::init(cfg) else { print("engine init failed"); return; }
    print("engine initialized");

    // The block runs once per frame with the scaled frame delta; it
    // captures locals (Goose function values are compile-time — §7.6).
    var total_dt: f64 = 0.0;
    engine::run() { dt => {
        total_dt = total_dt + dt;
        if engine::frame_count() >= 120 {
            engine::request_close();
        }
    } };
    print("frames: ", engine::frame_count(), " · sim time: ", total_dt);

    engine::shutdown();
    print("bye");
}
