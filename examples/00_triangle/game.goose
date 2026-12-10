// M0-T1 skeleton demo: proves the engine package's native sidecar builds,
// links and reports its version. The Vulkan triangle itself lands in
// M0-T7/T9; this example grows into the full M0 demo (PLAN.md M0-T11).
// Examples live inside the engine package but are standalone root files:
// they declare the package by relative path (packages.md §4).
import engine from "../..";
import engine.scene;

fn main() {
    var v: u8[>..] = [];
    engine::version(v);
    print("engine ", v, " · module: ", scene::name());

    guard engine::init() else { print("engine init failed"); return; }
    print("engine initialized");

    engine::shutdown();
    print("bye");
}
