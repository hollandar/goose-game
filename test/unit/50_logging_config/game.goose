// M0-T10 unit: logging + config foundations — pure Goose, deterministic
// (no timing, no window). The file sink writes under build/ (run_tests.py
// guarantees it exists) and its contents are asserted by re-reading the
// file; console lines go to stderr and are not compared (expected.txt
// covers stdout only).
//
// Coverage (PLAN M0-T10 test criteria): level filtering, category
// filtering, file sink contents, layering precedence (defaults < file <
// CLI), CLI overrides, config round-trip save/load equality.
import engine from "../../..";
import std;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

const LOG_PATH:  const u8[:] = "build/log-test.log";
const CFG_PATH:  const u8[:] = "build/log-test-config.json";
const CFG2_PATH: const u8[:] = "build/log-test-layer.json";

fn main() {
    // --- logging: levels + categories + file sink --------------------------
    engine::log_remove_all();
    engine::log_set_level(engine::LOG_INFO);
    engine::log_set_category_mask(engine::LOG_CAT_ALL);
    check("log_level starts at INFO", engine::log_level() == engine::LOG_INFO);
    check("log_category_mask starts at ALL",
          engine::log_category_mask() == engine::LOG_CAT_ALL);

    delete_file(LOG_PATH);
    check("file sink added", engine::log_add_file_sink(LOG_PATH));

    engine::log("file sink open");                                // INFO engine
    engine::log_at(engine::LOG_DEBUG, "engine", "debug line",
                   engine::LOG_CAT_DEFAULT);                      // filtered
    engine::log_at(engine::LOG_WARN, "engine", "warn line",
                   engine::LOG_CAT_DEFAULT);                      // kept
    engine::log("render line", "gfx");                            // INFO gfx

    engine::log_set_level(engine::LOG_ERROR);
    engine::log("still filtered");                                // below level
    engine::log_set_level(engine::LOG_INFO);

    // Category mask: engine-category messages drop when the mask is GFX.
    engine::log_set_category_mask(engine::LOG_CAT_GFX);
    engine::log("engine line dropped", "engine");
    engine::log_at(engine::LOG_INFO, "gfx", "gfx line kept",
                   engine::LOG_CAT_GFX);
    engine::log_set_category_mask(engine::LOG_CAT_ALL);

    var log_text: u8[>..] = [];
    check("log file readable", read_file(LOG_PATH, log_text));
    let s = log_text[..];
    check("file: INFO line written", find(s, "INFO   engine: file sink open\n") >= 0);
    check("file: WARN line written", find(s, "WARN   engine: warn line\n") >= 0);
    check("file: category line written", find(s, "INFO   gfx: render line\n") >= 0);
    check("file: category line kept", find(s, "INFO   gfx: gfx line kept\n") >= 0);
    check("file: DEBUG line filtered", find(s, "debug line") < 0);
    check("file: below-threshold line filtered", find(s, "still filtered") < 0);
    check("file: masked-out line filtered", find(s, "engine line dropped") < 0);

    // set/get round-trips
    engine::log_set_level(engine::LOG_WARN);
    check("log_level set/get", engine::log_level() == engine::LOG_WARN);
    engine::log_set_level(engine::LOG_INFO);
    engine::log_set_category_mask(engine::LOG_CAT_PHYSICS);
    check("log_category_mask set/get",
          engine::log_category_mask() == engine::LOG_CAT_PHYSICS);
    engine::log_set_category_mask(engine::LOG_CAT_ALL);
    engine::log_remove_file_sink();
    engine::log("after sink removed");    // console only; no crash

    // --- config: round-trip save/load equality -----------------------------
    var cfg = engine::default_config();
    check("default width", cfg.width == 1280);
    check("default vsync", cfg.vsync);
    cfg.scene = "levels/forest.json";
    cfg.editor = true;
    cfg.stats = true;
    cfg.debug = true;
    cfg.title = "qu\"ote";    // exercises JSON string escaping
    check("save_config_file", engine::save_config_file(cfg, CFG_PATH));

    var cfg2 = engine::default_config();
    check("load_config_file", engine::load_config_file(cfg2, CFG_PATH));
    check("round-trip title (escaped)", cfg2.title == cfg.title);
    check("round-trip width", cfg2.width == cfg.width);
    check("round-trip height", cfg2.height == cfg.height);
    check("round-trip vsync", cfg2.vsync == cfg.vsync);
    check("round-trip validation", cfg2.validation == cfg.validation);
    check("round-trip vulkan_device", cfg2.vulkan_device == cfg.vulkan_device);
    check("round-trip scene", cfg2.scene == cfg.scene);
    check("round-trip editor", cfg2.editor == cfg.editor);
    check("round-trip stats", cfg2.stats == cfg.stats);
    check("round-trip debug", cfg2.debug == cfg.debug);

    // log_level is engine state: save writes the current level, load
    // restores it.
    engine::log_set_level(engine::LOG_WARN);
    check("save with level", engine::save_config_file(cfg, CFG_PATH));
    check("load restores level", engine::load_config_file(cfg2, CFG_PATH));
    check("log_level round-trip", engine::log_level() == engine::LOG_WARN);
    engine::log_set_level(engine::LOG_INFO);

    // missing file -> false, nothing applied
    check("missing file", !engine::load_config_file(cfg2, "build/no-such-config.json"));

    // --- config: layering defaults < file < CLI ----------------------------
    let file_text: u8[>..] = [];
    format(file_text, "{\"window\": {\"width\": 800, \"vsync\": false}, \"log_level\": \"debug\"}");
    check("layer file written", write_file(CFG2_PATH, file_text));

    var cfg3 = engine::default_config();
    check("layer: file loads", engine::load_config_file(cfg3, CFG2_PATH));
    check("layer: file overrides default", cfg3.width == 800);
    check("layer: file vsync", !cfg3.vsync);
    check("layer: file log_level", engine::log_level() == engine::LOG_DEBUG);
    check("layer: untouched default kept", cfg3.title == "engine");

    let applied = engine::config_apply_args(cfg3, [
        "game",
        "--window-size=1024x768",
        "--vsync",
        "--validation",
        "--vulkan-device=lavapipe",
        "--scene=levels/a.json",
        "--editor",
        "--title=cli",
        "--log-level=error",
        "--stats",
        "--debug",
        "--bogus",
        "positional",
    ]);
    check("layer: CLI overrides file width", cfg3.width == 1024);
    check("layer: CLI height", cfg3.height == 768);
    check("layer: CLI --vsync overrides file", cfg3.vsync);
    check("layer: CLI --validation", cfg3.validation);
    check("layer: CLI --vulkan-device", cfg3.vulkan_device == "lavapipe");
    check("layer: CLI --scene", cfg3.scene == "levels/a.json");
    check("layer: CLI --editor", cfg3.editor);
    check("layer: CLI --title", cfg3.title == "cli");
    check("layer: CLI --log-level", engine::log_level() == engine::LOG_ERROR);
    check("layer: CLI --stats", cfg3.stats);
    check("layer: CLI --debug", cfg3.debug);
    check("layer: 10 flags applied, unknown/positional ignored", applied == 10);

    // malformed values are ignored, not fatal
    engine::config_apply_args(cfg3, ["game", "--window-size=bad", "--log-level=nope"]);
    check("malformed --window-size ignored", cfg3.width == 1024);
    check("malformed --log-level ignored", engine::log_level() == engine::LOG_ERROR);

    print("PASS logging + config");
}
