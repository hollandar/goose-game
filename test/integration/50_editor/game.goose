// M6-T2 integration: the editor shell & layout persistence (R-EDIT-1/13).
//
// Headless by design — the shell is pure ImGui (no window, no Vulkan):
// the context + dockspace + DockBuilder defaults + the ini round-trip
// carry the whole task. What it proves:
//   * the config entry: --editor sets Config.editor (M0-T10's CLI layer)
//     and the root enters editor mode on the flag alone,
//   * layout_path: the user-config-dir convention ($XDG_CONFIG_HOME or
//     $HOME/.config, <app>/editor.ini — input::bindings_path's rule),
//   * fresh launch: the default dock layout — menu bar window, panels
//     in the right column (hierarchy over inspector over browser), the
//     console strip at the bottom (PLAN M6-T2's arrangement),
//   * save -> restore: a FRESH context (no DockBuilder pass — the ini's
//     [Docking][Data] node tree + window settings carry the layout)
//     reproduces every panel's rect. (shell_frame's warm-up cycle
//     absorbs ImGui's first-frame restore glitch — the ini carries the
//     nodes' SizeRefs, not their live rects — so one shell_frame call
//     yields the settled layout.)
//   * hidden panels: not submitted -> absent; re-shown -> restored to
//     their saved spot (the View menu's contract).
//
// The layout file lives at the test's own config-dir entry
// (<config>/goose_50_editor_test/editor.ini) and is removed at the end;
// a crashed previous run's leftover is cleaned up at the start. No
// device dependency -> no SKIP line except a missing HOME (then the
// runner reports a skip without the expected.txt compare).
import engine from "../../..";
import engine.editor;
import engine.imgui;
import std;

const W:        i32   = 1280;
const H:        i32   = 720;
const DT:       f32   = 1.0 / 60.0;
const APP:      u8[:] = "goose_50_editor_test"; // this test's config-dir entry
const INI_TAIL: i64   = 11;                 // len("/editor.ini")

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

// A shim call's result: non-zero fails with the shim's last error.
fn check_rc(name: const u8[:], rc: i32) {
    if rc != 0 {
        print("FAIL ", name, ": ", imgui::last_error());
        exit(1);
    }
}

// Rects agree within `tol` (the ini quantizes positions to 16-bit
// ints, so a restored rect can be a pixel off the live one).
fn near(a: f32, b: f32, tol: f32) -> bool {
    let d = if a > b { a - b } else { b - a };
    return d <= tol;
}

fn rect_near(a: imgui::WindowRect&, b: imgui::WindowRect&, tol: f32) -> bool {
    return near(a.x, b.x, tol) && near(a.y, b.y, tol)
        && near(a.w, b.w, tol) && near(a.h, b.h, tol);
}

fn contains(hay: const u8[:], needle: const u8[:]) -> bool {
    if needle.len == 0 { return true; }
    if hay.len < needle.len { return false; }
    var i: i64 = 0;
    while i + needle.len <= hay.len {
        var j: i64 = 0;
        var hit = true;
        while j < needle.len {
            if hay[i + j] != needle[j] { hit = false; break; }
            j += 1;
        }
        if hit { return true; }
        i += 1;
    }
    return false;
}

fn main() {
    // --- the config entry (R-EDIT-1: --editor / "editor": true) ---------
    var cfg = engine::default_config();
    check("default config: editor off", cfg.editor == false);
    engine::config_apply_args(cfg, ["50_editor", "--editor"]);
    check("--editor sets cfg.editor", cfg.editor == true);
    // The root's editor branch is this flag alone (the wiring 50_editor
    // stands in for; 05_game's lands with M6-T3's viewport).
    if !cfg.editor {
        print("FAIL editor entry");
        exit(1);
    }

    // --- the layout path: the user-config-dir convention (R-EDIT-13) ----
    let path = editor::layout_path(APP);
    if path.len == 0 {
        print("SKIP no HOME/XDG_CONFIG_HOME");
        return;
    }
    check("layout path is <config>/<app>/editor.ini",
          contains(path, str("/", APP, "/editor.ini")));
    // Clean a crashed previous run's file (the test owns this path).
    if file_exists(path) {
        check("stale layout removed", delete_file(path));
    }

    // --- fresh launch: the default dock layout ---------------------------
    var c = imgui::context_create();
    check("imgui context", c.ctx != 0);
    // Bake the font atlas before the first frame: Render() errors (and
    // cannot bake text vertices) on an unbaked atlas — editor roots bake
    // + upload once (40_imgui's pattern); this CPU-only test just bakes.
    var aw: i32 = 0;
    var ah: i32 = 0;
    check_rc("font atlas bake", imgui::font_atlas_fetch(c, aw, ah));
    var s = editor::shell_new();
    check_rc("shell init", editor::shell_init(s, c, path));
    check("no layout -> defaults pending", s.default_pending == true);
    var noevs: engine::Event[>..] = [];
    // M6-T5: the hierarchy panel reads/writes the selection — the
    // shell frames carry one (empty scene: the panel's toolbar only).
    var sel = editor::selection_new();
    check_rc("shell frame 1", editor::shell_frame(s, sel, c, W, H, DT, noevs));
    check("defaults applied", s.default_pending == false);

    // The menu bar (R-EDIT-1): ImGui's internal main-menu-bar window.
    var bar = imgui::WindowRect { x: 0, y: 0, w: 0, h: 0 };
    check("menu bar window", imgui::window_info(c, "##MainMenuBar", bar) == 1);

    // The panels: right column + bottom console (generous tolerances —
    // docked-window rects carry decoration slack; the point is the
    // arrangement, not the pixels).
    var hier = imgui::WindowRect { x: 0, y: 0, w: 0, h: 0 };
    check("hierarchy window", imgui::window_info(c, "Hierarchy", hier) == 1);
    check("hierarchy in the right column", hier.x > W * 0.6);
    check("hierarchy at the right edge", hier.x + hier.w >= W - 8.0);
    var insp = imgui::WindowRect { x: 0, y: 0, w: 0, h: 0 };
    check("inspector window", imgui::window_info(c, "Inspector", insp) == 1);
    check("inspector below hierarchy", insp.y > hier.y + hier.h - 2.0);
    check("inspector in the right column", insp.x > W * 0.6);
    var brow = imgui::WindowRect { x: 0, y: 0, w: 0, h: 0 };
    check("browser window", imgui::window_info(c, "Browser", brow) == 1);
    check("browser below inspector", brow.y > insp.y + insp.h - 2.0);
    check("browser in the right column", brow.x > W * 0.6);
    // M6-T8: the Materials panel docks below the browser (the browser
    // keeps its spot above the inspector).
    var mats = imgui::WindowRect { x: 0, y: 0, w: 0, h: 0 };
    check("materials window", imgui::window_info(c, "Materials", mats) == 1);
    check("materials below browser", mats.y > brow.y + brow.h - 2.0);
    check("materials in the right column", mats.x > W * 0.6);
    var cons = imgui::WindowRect { x: 0, y: 0, w: 0, h: 0 };
    check("console window", imgui::window_info(c, "Console", cons) == 1);
    check("console at the bottom", cons.y + cons.h >= H - 4.0);
    check("console spans the width", cons.x <= 6.0 && cons.w >= W - 12.0);
    check("console below the panels", cons.y > hier.y + hier.h);
    check("draw commands", imgui::draw_cmd_count(c) > 0);

    // --- save: the ini carries windows + the dock tree -------------------
    check_rc("layout save", editor::layout_save(c, path));
    check("layout file exists", file_exists(path));
    var text: u8[>..] = [];
    check("layout readable", read_file(path, text));
    check("ini has window settings", contains(text, "[Window][Hierarchy]"));
    check("ini has the dock tree", contains(text, "[Docking][Data]"));

    // --- restore: a fresh context, the saved layout, NO DockBuilder -----
    // (shell_init sees the file -> default_pending stays false; the ini's
    // [Docking][Data] node tree + window settings carry the layout.)
    var c2 = imgui::context_create();
    check("imgui context 2", c2.ctx != 0);
    check_rc("font atlas bake 2", imgui::font_atlas_fetch(c2, aw, ah));
    var s2 = editor::shell_new();
    check_rc("shell init 2", editor::shell_init(s2, c2, path));
    check("layout loaded -> no defaults", s2.default_pending == false);
    check_rc("shell frame 2", editor::shell_frame(s2, sel, c2, W, H, DT, noevs));
    var h2 = imgui::WindowRect { x: 0, y: 0, w: 0, h: 0 };
    check("hierarchy restored", imgui::window_info(c2, "Hierarchy", h2) == 1);
    check("hierarchy rect kept", rect_near(h2, hier, 2.0));
    var i2 = imgui::WindowRect { x: 0, y: 0, w: 0, h: 0 };
    check("inspector restored", imgui::window_info(c2, "Inspector", i2) == 1);
    check("inspector rect kept", rect_near(i2, insp, 2.0));
    var b2 = imgui::WindowRect { x: 0, y: 0, w: 0, h: 0 };
    check("browser restored", imgui::window_info(c2, "Browser", b2) == 1);
    check("browser rect kept", rect_near(b2, brow, 2.0));
    var m2 = imgui::WindowRect { x: 0, y: 0, w: 0, h: 0 };
    check("materials restored", imgui::window_info(c2, "Materials", m2) == 1);
    check("materials rect kept", rect_near(m2, mats, 2.0));
    var n2 = imgui::WindowRect { x: 0, y: 0, w: 0, h: 0 };
    check("console restored", imgui::window_info(c2, "Console", n2) == 1);
    check("console rect kept", rect_near(n2, cons, 2.0));

    // --- hidden panels: absent while hidden, restored when re-shown -----
    // M6-T8: each panel's hidden cycle gets its own context — a window
    // submitted once stays in ImGui's hash (FindWindowByName finds it
    // even while hidden), so the "absent" checks need contexts that
    // never submitted the panel. Browser AND materials are never hidden
    // at the same time: they dock as a split (M6-T8), and an empty split
    // node is dropped by ImGui — the re-shown windows would lose their
    // dock and fall back to floating. One visible partner keeps the node.
    var s3 = editor::shell_new();
    s3.show_browser = 0;
    var c3 = imgui::context_create();
    check("imgui context 3", c3.ctx != 0);
    check_rc("font atlas bake 3", imgui::font_atlas_fetch(c3, aw, ah));
    check_rc("shell init 3", editor::shell_init(s3, c3, path));
    check_rc("shell frame 3 (browser hidden)",
             editor::shell_frame(s3, sel, c3, W, H, DT, noevs));
    var miss = imgui::WindowRect { x: 0, y: 0, w: 0, h: 0 };
    check("hidden panel absent", imgui::window_info(c3, "Browser", miss) == 0);
    check("partner panel present",
          imgui::window_info(c3, "Materials", miss) == 1);
    var h3 = imgui::WindowRect { x: 0, y: 0, w: 0, h: 0 };
    check("visible panel present", imgui::window_info(c3, "Hierarchy", h3) == 1);
    s3.show_browser = 1;
    check_rc("shell frame 4 (browser shown)",
             editor::shell_frame(s3, sel, c3, W, H, DT, noevs));
    var b3 = imgui::WindowRect { x: 0, y: 0, w: 0, h: 0 };
    check("re-shown panel restored",
          imgui::window_info(c3, "Browser", b3) == 1 && rect_near(b3, brow, 2.0));
    // M6-T8: the same cycle for the Materials panel (its own context —
    // the check above submitted Materials there).
    var s4 = editor::shell_new();
    s4.show_materials = 0;
    var c4 = imgui::context_create();
    check("imgui context 4", c4.ctx != 0);
    check_rc("font atlas bake 4", imgui::font_atlas_fetch(c4, aw, ah));
    check_rc("shell init 4", editor::shell_init(s4, c4, path));
    check_rc("shell frame 5 (materials hidden)",
             editor::shell_frame(s4, sel, c4, W, H, DT, noevs));
    check("materials hidden absent",
          imgui::window_info(c4, "Materials", miss) == 0);
    check("materials partner present",
          imgui::window_info(c4, "Browser", miss) == 1);
    s4.show_materials = 1;
    check_rc("shell frame 6 (materials shown)",
             editor::shell_frame(s4, sel, c4, W, H, DT, noevs));
    var m3 = imgui::WindowRect { x: 0, y: 0, w: 0, h: 0 };
    check("materials re-shown restored",
          imgui::window_info(c4, "Materials", m3) == 1
          && rect_near(m3, mats, 2.0));

    // --- teardown: the test's layout file (and its dir, when empty) -----
    check("layout removed", delete_file(path));
    let dir = path[0..path.len - INI_TAIL]; // the <config>/<app> dir
    delete_dir(dir); // empty-only; a pre-existing dir stays (harmless)
    imgui::context_destroy(c);
    imgui::context_destroy(c2);
    imgui::context_destroy(c3);
    print("editor shell ok");
}
