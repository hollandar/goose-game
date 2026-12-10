// Smoke test (M0-T3): the whole package loads, every module imports, the
// native sidecar links, lifecycle stubs run. Deterministic stdout is
// compared against expected.txt by tools/run_tests.py.
import engine from "../../..";
import engine.render;
import engine.scene;
import engine.assets;
import engine.anim;
import engine.physics;
import engine.input;
import engine.camera;
import engine.editor;

fn main() {
    // Lifecycle stubs must succeed (M0-T4/T6 replace them with real work).
    guard engine::init() else { print("FAIL: engine::init"); exit(1); }

    var v: u8[>..] = [];
    engine::version(v);
    print("version ", v);

    // Every sibling module resolves and answers.
    print("modules ", render::name(), " ", scene::name(), " ",
          assets::name(), " ", anim::name(), " ", physics::name(), " ",
          input::name(), " ", camera::name(), " ", editor::name());

    engine::shutdown();
    print("smoke ok");
}