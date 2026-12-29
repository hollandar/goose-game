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
import engine.audio;

fn main() {
    // The M0-T8 lifecycle: init(cfg) opens a window (stub backend locally,
    // GLFW under Xvfb on CI) and degrades gracefully without a Vulkan
    // runtime; it must succeed on any machine the test runs on.
    guard engine::init(engine::default_config()) else {
        print("FAIL: engine::init"); exit(1);
    }

    var v: u8[>..] = [];
    engine::version(v);
    print("version ", v);

    // Every sibling module resolves and answers.
    print("modules ", render::name(), " ", scene::name(), " ",
          assets::name(), " ", anim::name(), " ", physics::name(), " ",
          input::name(), " ", camera::name(), " ", editor::name(), " ",
          audio::name());

    engine::shutdown();
    print("smoke ok");
}