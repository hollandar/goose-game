// editor — Dear ImGui editor mode: docking shell & layout persistence,
// 3D viewport (gizmos, picking, grid), hierarchy/inspector/asset-browser/
// material/animation panels, play modes, profiler & console, keybinding
// UI. Imported only by editor roots; native ImGui/Slang shims are linked
// in only when these symbols are referenced (DESIGN.md §15.5).
// REQUIREMENTS R-EDIT-*; DESIGN.md §3/§15.
//
// M6-T2 (R-EDIT-1/13) — the shell: a docking layout (viewport center via
// a passthrough central node, hierarchy/inspector/browser right, console
// bottom, main menu bar), per-user-config-dir layout save/restore (ImGui
// ini: window settings + the [Docking][Data] node tree — a saved layout
// restores without re-running the DockBuilder pass), and the config
// entry (engine::Config.editor — "editor": true / --editor): the root
// checks the flag and drives shell_frame once per frame (test/integration/
// 50_editor shows the wiring). Panel CONTENT lands with M6-T3..T9; the
// shell is the frame they dock into.
namespace editor;

import std;    // format/str (the log-facade pattern)
import engine; // Event (shell_frame's input feed), log
import imgui;  // the M6-T1 shim surface — every widget call below

/// Module name, for import verification and diagnostics.
fn name() -> u8[:] { "editor" }

// === Panel identity (the shell's four panels; content lands M6-T3+) ====

const PANEL_HIERARCHY: u8[:] = "Hierarchy"; // scene tree — M6-T4
const PANEL_INSPECTOR: u8[:] = "Inspector"; // component editor — M6-T5
const PANEL_BROWSER:   u8[:] = "Browser";   // asset tree — M6-T6
const PANEL_CONSOLE:   u8[:] = "Console";   // log console — M6-T9

// The dockspace's stable root ID (GetID hash — deterministic across
// frames/contexts; the ini's [Docking][Data] node tree hangs under it;
// "##" is ImGui's hidden-label prefix).
const DOCKSPACE_ID: u8[:] = "##editor_dockspace";

// Default-layout fractions (PLAN M6-T2: viewport center, panels right,
// console bottom): the console strip takes the bottom, the right column
// the remaining width, the column splits hierarchy / inspector / browser.
const CONSOLE_FRAC:   f32 = 0.24;
const PANELS_FRAC:    f32 = 0.26;
const HIERARCHY_FRAC: f32 = 0.34;
const INSPECTOR_FRAC: f32 = 0.5;

// === Layout persistence (R-EDIT-13) ====================================

/// The layout file's path for `app`: $XDG_CONFIG_HOME/<app>/editor.ini,
/// else $HOME/.config/<app>/editor.ini — the same convention as
/// input::bindings_path. Empty when the home cannot be resolved (no
/// env): the caller treats "" as "no persistence" (shell_init then
/// rebuilds the default layout every launch). The parent directory may
/// not exist yet (layout_save creates it).
/// Example:
///     let p = editor::layout_path("mygame");
fn layout_path(app: const u8[:]) -> u8[>..] {
    var base: u8[>..] = [];
    var ok = env("XDG_CONFIG_HOME", base);
    if !ok || base.len == 0 {
        base = [];
        ok = env("HOME", base);
        if !ok || base.len == 0 { return []; }
        format(base, "/.config");
    }
    format(base, "/", app, "/editor.ini");
    return base;
}

/// The directory of `path` (everything before the last '/'); "" when
/// the path has no directory component.
fn parent_dir(path: const u8[:]) -> u8[>..] {
    var i: i64 = path.len;
    while i > 0 && path[i - 1] != '/' { i -= 1; }
    var out: u8[>..] = [];
    var j:   i64     = 0;
    while j < i - 1 {
        out.push(path[j]);
        j += 1;
    }
    return out;
}

/// Save the context's layout (window pos/size/collapsed/DockId + the
/// [Docking][Data] node tree) to `path`, creating the parent directory.
/// 0 = saved; imgui::ERR_BAD_ARG on an empty path / unwritable parent /
/// bad context. ImGui's SaveIniSettingsToDisk is void: an unwritable
/// target surfaces through ImGui's internal log, not the return code —
/// gate on file_exists after saving when the write must be confirmed.
/// Example:
///     editor::layout_save(c, editor::layout_path("mygame"));
fn layout_save(c: imgui::Context&, path: const u8[:]) -> i32 {
    if path.len == 0 {
        engine::log(str("layout: no path; nothing saved"),
                    engine::LOG_WARN, "editor");
        return imgui::ERR_BAD_ARG;
    }
    let dir = parent_dir(path);
    if dir.len > 0 && !make_dir(dir) {
        engine::log(str("layout: cannot create ", dir),
                    engine::LOG_ERROR, "editor");
        return imgui::ERR_BAD_ARG;
    }
    let rc = imgui::save_ini(c, path);
    if rc != imgui::ERR_OK {
        engine::log(str("layout: save failed (", path, "): ",
                        imgui::last_error()),
                    engine::LOG_ERROR, "editor");
    }
    return rc;
}

/// Load a saved layout from `path` into the context — call after
/// context creation and before the first frame_start (ImGui's load
/// contract). true = a file was loaded; false = no file (or a bad
/// context/path — the reason is in imgui::last_error when the load
/// itself failed).
/// Example:
///     if editor::layout_load(c, path) { ... }  // defaults skipped
fn layout_load(c: imgui::Context&, path: const u8[:]) -> bool {
    if path.len == 0 { return false; }
    if !file_exists(path) { return false; }
    let rc = imgui::load_ini(c, path);
    if rc != imgui::ERR_OK {
        engine::log(str("layout: load failed (", path, "): ",
                        imgui::last_error()),
                    engine::LOG_ERROR, "editor");
        return false;
    }
    return true;
}

// === The shell (R-EDIT-1) =================================================

/// The shell's state: panel visibility (the View menu's checkboxes —
/// i32 because imgui::checkbox's storage is i32), whether the default
/// dock layout is pending (first frame without a saved layout, or after
/// Reset Layout), extra settling frames (shell_frame consumes them —
/// see shell_frame's warm-up note), and the layout file's path
/// ("" = no persistence). Build with shell_new; drive with
/// shell_init + shell_frame.
struct Shell {
    show_hierarchy:  i32,     // 1 = the panel is submitted this frame
    show_inspector:  i32,
    show_browser:    i32,
    show_console:    i32,
    default_pending: bool,    // next frame rebuilds the default layout
    warmup:          i32,     // extra frames shell_frame runs to settle a restore
    layout:          u8[>..], // layout file path (shell_init sets it)
}

/// A fresh shell: all four panels visible, the default layout pending,
/// the first frame queued to settle (warmup — see shell_frame), no
/// layout path (shell_init supplies both).
/// Example:
///     var s = editor::shell_new();
fn shell_new() -> Shell {
    return Shell {
        show_hierarchy:  1, show_inspector: 1,
        show_browser:    1, show_console: 1,
        default_pending: true, warmup: 1, layout: [],
    };
}

/// Prepare for shell use: remember `path`, enable docking, and restore
/// a saved layout when one exists (default_pending = false — the ini's
/// [Docking][Data] carries the node tree) or mark the default layout
/// pending (no file). Call once, after imgui::context_create and before
/// the first shell_frame. 0 = ready; imgui::ERR_BAD_ARG on a bad
/// context.
/// Example:
///     var s = editor::shell_new();
///     check_rc(editor::shell_init(s, c, editor::layout_path("mygame")));
fn shell_init(s: Shell&, c: imgui::Context&, path: const u8[:]) -> i32 {
    s.layout = path;
    let rc = imgui::set_docking(c, 1);
    if rc != imgui::ERR_OK { return rc; }
    if path.len == 0 {
        engine::log(str("layout: no config home; defaults every launch"),
                    engine::LOG_WARN, "editor");
        s.default_pending = true;
        return imgui::ERR_OK;
    }
    if layout_load(c, path) {
        s.default_pending = false;
        engine::log(str("layout restored (", path, ")"),
                    engine::LOG_INFO, "editor");
    } else {
        s.default_pending = true;
    }
    return imgui::ERR_OK;
}

/// The default dock layout (PLAN M6-T2): root -> console strip at the
/// bottom -> right column -> hierarchy / inspector / browser, the
/// center left passthrough-transparent (the viewport area; M6-T3
/// renders the scene there). DockBuilder's contract (imgui.cpp): run
/// BEFORE the frame's dockspace submission, on the first frame only —
/// a saved layout restores from the ini instead. AddNode removes any
/// existing tree under the root ID first, so re-running (Reset Layout)
/// rebuilds cleanly. `root` = imgui::get_id(c, DOCKSPACE_ID).
fn build_default_layout(c: imgui::Context&, root: i64,
                        width: i32, height: i32) -> i32 {
    // The splitting code needs a base size on a fresh node (imgui.cpp's
    // DockBuilderAddNode comment) — the full display; the dockspace
    // submission re-hosts the root at the viewport's work rect.
    var rc = imgui::dock_builder_add(c, root);
    if rc != imgui::ERR_OK { return rc; }
    rc = imgui::dock_builder_set_size(c, root, width, height);
    if rc != imgui::ERR_OK { return rc; }
    var at:    i64 = 0;
    var other: i64 = 0;
    // Console strip: full-width bottom.
    rc = imgui::dock_builder_split(c, root, imgui::DIR_DOWN,
                                   CONSOLE_FRAC, at, other);
    if rc != imgui::ERR_OK { return rc; }
    let console_node = at;
    let top_node = other;
    // Right column: panels; the rest is the center (passthrough).
    rc = imgui::dock_builder_split(c, top_node, imgui::DIR_RIGHT,
                                   PANELS_FRAC, at, other);
    if rc != imgui::ERR_OK { return rc; }
    let col_node = at;
    // Column: hierarchy on top, inspector above browser. A DOWN split's
    // ratio is the AT-DIR (bottom) node's fraction (imgui.cpp's
    // DockBuilderSplitNode: at-dir gets `ratio`, the other side the
    // rest), so the top fraction is 1 - ratio and hierarchy lands in
    // the "other" output.
    rc = imgui::dock_builder_split(c, col_node, imgui::DIR_DOWN,
                                   1.0 - HIERARCHY_FRAC, at, other);
    if rc != imgui::ERR_OK { return rc; }
    let hier_node = other; // top: HIERARCHY_FRAC of the column
    let rest_node = at;    // bottom: the rest
    rc = imgui::dock_builder_split(c, rest_node, imgui::DIR_DOWN,
                                   INSPECTOR_FRAC, at, other);
    if rc != imgui::ERR_OK { return rc; }
    let insp_node = other;    // top of the rest
    let browser_node = at;    // bottom of the rest
    // The windows don't exist yet on the first frame: the docks land in
    // their settings and apply at the first begin (DockBuilderDockWindow).
    rc = imgui::dock_builder_dock_window(c, hier_node, PANEL_HIERARCHY);
    if rc != imgui::ERR_OK { return rc; }
    rc = imgui::dock_builder_dock_window(c, insp_node, PANEL_INSPECTOR);
    if rc != imgui::ERR_OK { return rc; }
    rc = imgui::dock_builder_dock_window(c, browser_node, PANEL_BROWSER);
    if rc != imgui::ERR_OK { return rc; }
    rc = imgui::dock_builder_dock_window(c, console_node, PANEL_CONSOLE);
    if rc != imgui::ERR_OK { return rc; }
    return imgui::dock_builder_finish(c, root);
}

/// The main menu bar (R-EDIT-1): File (save/reset the layout) + View
/// (panel visibility). Save writes the ini to the shell's layout path —
/// the root may also save on shutdown (nothing auto-saves: the context
/// has no ini file of its own, M6-T1's contract).
fn draw_menu_bar(s: Shell&, c: imgui::Context&) -> i32 {
    if imgui::begin_main_bar(c) == 0 { return imgui::ERR_OK; }
    if imgui::begin_menu(c, "File") != 0 {
        if imgui::menu_item(c, "Save Layout") != 0 {
            layout_save(c, s.layout);
        }
        if imgui::menu_item(c, "Reset Layout") != 0 {
            s.default_pending = true;
        }
        imgui::end_menu(c);
    }
    if imgui::begin_menu(c, "View") != 0 {
        imgui::checkbox(c, "Hierarchy", s.show_hierarchy);
        imgui::checkbox(c, "Inspector", s.show_inspector);
        imgui::checkbox(c, "Browser", s.show_browser);
        imgui::checkbox(c, "Console", s.show_console);
        imgui::end_menu(c);
    }
    imgui::end_main_bar(c);
    return imgui::ERR_OK;
}

/// The four panels — placeholders until their tasks land (M6-T3..T9).
/// A hidden panel is not submitted at all: ImGui keeps its settings
/// (position/dock) for the next show, and the ini round-trips the
/// hidden state as "absent" (50_editor asserts both).
fn draw_panels(s: Shell&, c: imgui::Context&) -> i32 {
    if s.show_hierarchy != 0 {
        if imgui::begin(c, PANEL_HIERARCHY) != 0 {
            imgui::text(c, "scene tree (M6-T4)");
        }
        imgui::end(c);
    }
    if s.show_inspector != 0 {
        if imgui::begin(c, PANEL_INSPECTOR) != 0 {
            imgui::text(c, "component editor (M6-T5)");
        }
        imgui::end(c);
    }
    if s.show_browser != 0 {
        if imgui::begin(c, PANEL_BROWSER) != 0 {
            imgui::text(c, "asset browser (M6-T6)");
        }
        imgui::end(c);
    }
    if s.show_console != 0 {
        if imgui::begin(c, PANEL_CONSOLE) != 0 {
            imgui::text(c, "log console (M6-T9)");
        }
        imgui::end(c);
    }
    return imgui::ERR_OK;
}

/// One ImGui frame cycle of the shell: frame_start, the frame's input
/// events (engine::pump's snapshot — the event-ring feed, ADR-09), the
/// default dock layout when pending, the dockspace submission (every
/// frame: an unsubmitted dockspace undocks its windows), the menu bar,
/// the panels, frame_render. No warm-up handling — that is
/// shell_frame's job. ERR_BAD_ARG propagates from any stage (the frame
/// is then incomplete — don't draw it); a per-event feed failure is
/// ignored (the shim drops what it can't map — a garbage event must
/// not fail the frame).
fn shell_frame_once(s: Shell&, c: imgui::Context&, width: i32, height: i32,
                    dt: f32, evs: const engine::Event[:]) -> i32 {
    var rc = imgui::frame_start(c, width, height, dt);
    if rc != imgui::ERR_OK { return rc; }
    var i: i64 = 0;
    while i < evs.len {
        imgui::feed_event(c, evs[i]);
        i += 1;
    }
    // The dockspace's stable root ID — the DockBuilder pass and the
    // submission below must agree on it. (GetID hashes against the
    // current window's ID stack: call it inside a frame, right after
    // frame_start — the fallback window is current then.)
    let root = imgui::get_id(c, DOCKSPACE_ID);
    if root < 0 { return imgui::ERR_BAD_ARG; }
    if s.default_pending {
        rc = build_default_layout(c, root, width, height);
        if rc != imgui::ERR_OK { return rc; }
        s.default_pending = false;
    }
    // Passthrough central node: the center renders nothing (the scene
    // shows through — M6-T3's viewport) and lets input pass.
    let ds = imgui::dockspace_over_viewport(c, root,
                                            imgui::DOCK_NODE_PASSTHRU_CENTRAL);
    if ds < 0 { return imgui::ERR_BAD_ARG; }
    draw_menu_bar(s, c);
    draw_panels(s, c);
    return imgui::frame_render(c);
}

/// One shell frame: the frame cycle (shell_frame_once), plus any
/// warm-up cycles shell_init queued after a layout restore. The caller
/// draws the frame's commands after this returns (imgui::draw_cmd_fetch
/// -> render::imgui_draw — 50_editor and 40_imgui show the export; the
/// root owns the pass order: game render first, imgui overlay after).
///
/// Warm-up: the first frame is never final, so shell_new queues one
/// warm-up cycle (shell_frame runs it back-to-back, without re-feeding
/// the events) and the caller's export sees the settled layout:
///   - after a layout restore, the ini carries the node tree's SizeRefs
///     but not their live Pos/Size, and no window is bound to a node
///     yet when the dockspace is submitted (ImGui's documented
///     first-frame glitch: the first frame lays panels out degenerate);
///   - the menu bar's work rect (its height taken off the viewport)
///     isn't known until the bar has been submitted once — without the
///     warm-up the top panels would tuck under the menu bar.
/// The last frame_start supersedes the warm-up frame's draw data.
/// ERR_BAD_ARG propagates from any stage (the frame is then incomplete
/// — don't draw it).
/// Example (the editor root's loop body):
///     let n = engine::pump(win);
///     check_rc(editor::shell_frame(s, c, W, H, dt, win.events));
///     ... draw commands ...
fn shell_frame(s: Shell&, c: imgui::Context&, width: i32, height: i32,
               dt: f32, evs: const engine::Event[:]) -> i32 {
    var rc = shell_frame_once(s, c, width, height, dt, evs);
    if rc != imgui::ERR_OK { return rc; }
    var noevs: engine::Event[>..] = [];
    while s.warmup > 0 {
        s.warmup -= 1;
        rc = shell_frame_once(s, c, width, height, dt, noevs);
        if rc != imgui::ERR_OK { return rc; }
    }
    return imgui::ERR_OK;
}
