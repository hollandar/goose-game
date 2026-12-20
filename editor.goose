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
//
// M6-T3 (R-EDIT-2 nav / R-CAM-4 / R-EDIT-2) — the viewport: the free-fly
// editor camera (WASD + mouse-look, routed only while the viewport has
// focus), the "view via scene camera" toggle that switches the viewport's
// view/projection source between the editor camera and a scene camera
// entity (multi-camera), the offscreen render chain (scene -> HDR target
// -> tonemap -> LDR) whose LDR target displays as the shell's Viewport
// panel image, and the grid geometry (size/spacing config) the root draws
// through it. The root owns the swapchain pass + imgui pipeline; the
// shell docks the Viewport panel into the (otherwise passthrough) central
// node whenever it carries a viewport texture.
namespace editor;

import std;    // format/str (the log-facade pattern)
import engine; // Event (shell_frame's input feed), log
import imgui;  // the M6-T1 shim surface — every widget call below
import camera; // the free-fly editor camera + FP controller (M6-T3 viewport)
import vec;    // vec3 (the editor camera's start pose)
import math;   // radians (the start pitch)
import render; // the viewport's offscreen chain (M6-T3)
import assets; // texture/sampler/mesh lifecycle (M6-T3 viewport GPU)

/// Module name, for import verification and diagnostics.
fn name() -> u8[:] { "editor" }

// === Panel identity (the shell's panels; content lands M6-T3+) ============

const PANEL_HIERARCHY: u8[:] = "Hierarchy"; // scene tree — M6-T4
const PANEL_INSPECTOR: u8[:] = "Inspector"; // component editor — M6-T5
const PANEL_BROWSER:   u8[:] = "Browser";   // asset tree — M6-T6
const PANEL_CONSOLE:   u8[:] = "Console";   // log console — M6-T9
const PANEL_VIEWPORT:  u8[:] = "Viewport";  // the 3D viewport — M6-T3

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
    viewport_tex:    i64,     // the viewport's display texture (the LDR
    // target's engine texture handle as an ImGui
    // texture ID; 0 = no viewport — the central
    // node stays passthrough-transparent, M6-T3)
    layout: u8[>..], // layout file path (shell_init sets it)
}

/// A fresh shell: all four panels visible, the default layout pending,
/// the first frame queued to settle (warmup — see shell_frame), no
/// layout path (shell_init supplies both), no viewport (the root sets
/// viewport_tex once its offscreen chain exists — M6-T3).
/// Example:
///     var s = editor::shell_new();
fn shell_new() -> Shell {
    return Shell {
        show_hierarchy:  1, show_inspector: 1,
        show_browser:    1, show_console: 1,
        default_pending: true, warmup: 1, layout: [],
        viewport_tex:    0,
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
/// bottom -> right column -> hierarchy / inspector / browser. The center
/// is the viewport area: when `viewport` is set (the shell carries a
/// viewport texture — M6-T3) the Viewport panel docks there and fills
/// the node; otherwise the center is left empty and the dockspace's
/// passthrough-central-node flag keeps it transparent (the scene shows
/// through). DockBuilder's contract (imgui.cpp): run BEFORE the frame's
/// dockspace submission, on the first frame only — a saved layout
/// restores from the ini instead. AddNode removes any existing tree
/// under the root ID first, so re-running (Reset Layout) rebuilds
/// cleanly. `root` = imgui::get_id(c, DOCKSPACE_ID).
fn build_default_layout(c: imgui::Context&, root: i64,
                        width: i32, height: i32, viewport: bool) -> i32 {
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
    // Right column: panels; the rest is the center — the viewport's
    // dock node (empty + passthrough when the shell has no viewport).
    rc = imgui::dock_builder_split(c, top_node, imgui::DIR_RIGHT,
                                   PANELS_FRAC, at, other);
    if rc != imgui::ERR_OK { return rc; }
    let col_node = at;
    let center_nd = other;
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
    if viewport {
        // The viewport fills the center node (M6-T3): docking it there
        // makes the node non-empty, so the dockspace's passthrough-central
        // hole closes and the image draws over the dockspace background.
        rc = imgui::dock_builder_dock_window(c, center_nd, PANEL_VIEWPORT);
        if rc != imgui::ERR_OK { return rc; }
    }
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

/// The Viewport panel (M6-T3, R-EDIT-2): the offscreen chain's LDR
/// target as an ImGui image filling the docked window's content region
/// (the root renders the scene -> HDR -> tonemap -> LDR before the
/// shell frame; the image command carries the LDR texture's handle as
/// its texture ID — the root's draw loop binds it, imgui::draw_cmd_tex_id).
/// A no-op while the shell carries no viewport texture (viewport_tex
/// == 0 — the 50_editor CPU-only mode and any non-editor root): the
/// window is not submitted, so the central node stays empty and the
/// dockspace's passthrough flag keeps the center transparent.
/// Example:
///     s.viewport_tex = vg.ldr as i64; // the root, once
fn draw_viewport(s: Shell&, c: imgui::Context&) -> i32 {
    if s.viewport_tex == 0 { return imgui::ERR_OK; }
    if imgui::begin(c, PANEL_VIEWPORT) != 0 {
        var sz = imgui::ContentSize { w: 0, h: 0 };
        if imgui::content_avail(c, sz) == imgui::ERR_OK
                && sz.w > 0.0 && sz.h > 0.0 {
            imgui::image(c, s.viewport_tex, sz.w, sz.h);
        }
    }
    imgui::end(c);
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
        rc = build_default_layout(c, root, width, height,
                                  s.viewport_tex != 0);
        if rc != imgui::ERR_OK { return rc; }
        s.default_pending = false;
    }
    // Passthrough central node: with no viewport texture the center
    // renders nothing and lets input pass (the scene shows through —
    // M6-T3's viewport docks into it once the shell carries one).
    let ds = imgui::dockspace_over_viewport(c, root,
                                            imgui::DOCK_NODE_PASSTHRU_CENTRAL);
    if ds < 0 { return imgui::ERR_BAD_ARG; }
    draw_menu_bar(s, c);
    draw_panels(s, c);
    draw_viewport(s, c);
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

// === Viewport camera & navigation (M6-T3, R-EDIT-2 nav / R-CAM-4) ================
//
// The 3D viewport's camera: a free-fly editor camera (camera.goose's FP
// controller in no-clip mode — WASD + mouse-look) that takes navigation
// input only while the viewport has focus, plus the R-CAM-4 "view via
// scene camera" toggle that switches the viewport's view/projection source
// to a scene camera entity. The grid config (size/spacing) rides along;
// the grid geometry draws in the viewport's scene render. The caller owns
// the scene camera entity — the viewport only reads it (R-CAM-4: the scene
// camera and the editor camera coexist, each with its own view/projection).

const GRID_SIZE:          f64 = 10.0;  // grid half-extent (world units; the grid spans ±size)
const GRID_SPACING:       f64 = 1.0;   // distance between grid lines (world units)
const EDITOR_MOVE_SPEED:  f64 = 5.0;       // free-fly speed (m/s)
const EDITOR_SENSITIVITY: f64 = 0.0025;    // mouse-look radians per pixel

/// The 3D viewport's state: the free-fly editor camera (+ its FP controller
/// state), whether the viewport has input focus (navigation routes to the
/// camera only then), the R-CAM-4 "view via scene camera" toggle, and the
/// grid config. Build with viewport_new; drive with viewport_update each
/// frame; read the active view/projection with viewport_view_proj.
struct Viewport {
    cam:           camera::Camera,  // the free-fly editor camera
    fp:            camera::FpState, // controller state (fly config; window 0 = headless)
    focused:       bool,            // the viewport has input focus
    use_scene_cam: bool,            // R-CAM-4: view via the scene camera entity
    grid_size:     f64,             // grid half-extent (world units)
    grid_spacing:  f64,             // grid line spacing (world units)
    show_grid:     bool,            // draw the grid
}

/// A fresh viewport: the editor camera at a sensible overview pose (a bit
/// back and above the origin, looking slightly down at it), free-fly
/// (no-clip) config, no focus, viewing via the editor camera (not the
/// scene camera), and the default grid.
/// Example:
///     var vp = editor::viewport_new();
fn viewport_new() -> Viewport {
    var vp = Viewport {
        cam:           camera::camera_new(),
        fp:            camera::FpState { .. },
        focused:       false,
        use_scene_cam: false,
        grid_size:     GRID_SIZE,
        grid_spacing:  GRID_SPACING,
        show_grid:     true,
    };
    vp.fp.cfg.fly = true; // no-clip (the editor default, R-CAM-3)
    vp.fp.cfg.move_speed = EDITOR_MOVE_SPEED;
    vp.fp.cfg.look_sensitivity = EDITOR_SENSITIVITY;
    vp.cam.flags = camera::F_CAM_EDITOR;
    vp.cam.pos = vec3<f64> { 0.0, 2.0, 5.0 };
    vp.cam.pitch = radians(-20.0); // look slightly down at the origin
    return vp;
}

/// Advance the viewport one frame. Navigation (`inp`: WASD axes + mouse
/// deltas) moves the editor camera only while the viewport is `focused`
/// and not viewing via the scene camera: focus mirrors the FP controller's
/// capture state (mouse-look flows when focused, R-INP-5), and movement +
/// look are skipped entirely otherwise (the editor camera is idle). The
/// scene camera entity is not modified — the caller owns it.
/// Example:
///     editor::viewport_update(vp, scene_cam, frame_input, dt);
fn viewport_update(vp: Viewport&, scene_cam: camera::Camera,
                   inp: camera::FrameInput, dt: f64) {
    if vp.use_scene_cam || !vp.focused {
        return; // scene-camera view, or no focus: the editor camera is idle
    }
    if !vp.fp.captured {
        camera::set_captured(vp.fp, true); // focus => mouse-look enabled
    }
    camera::update(vp.cam, vp.fp, inp, dt);
}

/// The viewport's active view·projection (R-CAM-4): the scene camera
/// entity's when `use_scene_cam` is set, the free-fly editor camera's
/// otherwise. `aspect` = the viewport's width/height. The two sources are
/// independent — toggling switches which one the viewport (and its scene
/// render) uses, without disturbing either camera's state.
/// Example:
///     let vp_mat = editor::viewport_view_proj(vp, scene_cam, 1280.0 / 720.0);
fn viewport_view_proj(vp: Viewport&, scene_cam: camera::Camera,
                      aspect: f64) -> vec4<f64>[4] {
    let cam = if vp.use_scene_cam { scene_cam } else { vp.cam };
    return camera::view_projection(cam, aspect);
}

// === Viewport GPU (M6-T3, R-EDIT-2) =====================================================
//
// The viewport's offscreen render chain (DESIGN.md §15.3): the scene
// renders into an RGBA16F HDR target, the tonemap pass converts it to
// linear RGBA8 LDR, and the LDR target displays as an ImGui image (the
// shell's Viewport panel — Shell.viewport_tex — or a test's full-screen
// bg_image rect). The ROOT owns the swapchain pass + imgui pipeline +
// present; this section owns the offscreen half only:
//
//     scene -> fb_scene (RGBA16F + D32 depth)
//           -> barrier_color_read(hdr)
//           -> tonemap (exposure + curve) -> fb_ldr (RGBA8 linear)
//           -> barrier_color_read(ldr)
//           -> the root's imgui pass samples ldr (the image command)
//
// The scene pipeline is pass-specific, so viewport_gpu_new owns
// pipe_scene (the mesh-lights variant against rp_scene): the root draws
// the scene with it inside the rp_scene pass, exactly as it would with
// its own pipeline against the swapchain pass. The grid mesh
// (grid_mesh_new) draws through the same pipeline via draw_mesh_ex's
// DRAW_LINES mode — an emissive material reads as a flat debug color
// (zero lights: output == emissive exactly, 144_post_tonemap's pin).
//
// Format IDs (the engine's VkFormat table — the same literals
// 144_post_tonemap uses): 97 = RGBA16F (HDR scene color), 126 = D32
// (depth), 37 = RGBA8 UNORM (linear LDR). The offscreen passes leave
// their color targets SHADER_READ_ONLY_OPTIMAL — matching the imgui
// pass's descriptor layout for the LDR sample.

const VP_FMT_HDR:   i32 = 97;  // VK_FORMAT_R16G16B16A16_SFLOAT
const VP_FMT_DEPTH: i32 = 126; // VK_FORMAT_D32_SFLOAT
const VP_FMT_LDR:   i32 = 37;  // VK_FORMAT_R8G8B8A8_UNORM

/// The viewport's offscreen GPU resources, as raw engine handles: the
/// HDR scene target (+ its offscreen pass, depth, framebuffer, scene
/// pipeline), the LDR target (+ pass, framebuffer, tonemap pipeline),
/// and the post sampler. Build with viewport_gpu_new at the viewport's
/// pixel size; the root draws the scene into fb_scene with pipe_scene,
/// tonemaps into fb_ldr, and displays ldr as the Viewport panel's image
/// (Shell.viewport_tex = ldr). Destroy with viewport_gpu_destroy after
/// wait_idle.
///
/// Raw handles (not render.goose's structs): those carry growable error
/// fields, and a struct cannot embed more than one — the accessors
/// (viewport_rp_scene & co.) reconstruct them for the render calls.
struct ViewportGpu {
    rp_scene:     u64,  // RGBA16F + D32 offscreen pass (the scene's)
    rp_ldr:       u64,  // RGBA8 linear, color-only offscreen pass
    pipe_scene:   u64,  // the mesh-lights pipeline against rp_scene
    pipe_tonemap: u64,  // the tonemap pipeline against rp_ldr
    hdr:          u64,  // the RGBA16F scene target
    ldr:          u64,  // the RGBA8 LDR target (displays as the image)
    depth:        u64,  // the D32 depth target
    fb_scene:     u64,  // the framebuffer over hdr + depth
    fb_ldr:       u64,  // the framebuffer over ldr
    post_samp:    u64,  // linear/clamp (post + image sampling)
    width:        i32,
    height:       i32,
    ok:           bool, // every resource created
}

/// Create the viewport's offscreen chain at `width` x `height` pixels
/// (the swapchain's size — the root re-creates on resize). ok = false
/// (logged) on any failure — partial resources are destroyed, so the
/// caller checks ok and falls back (or fails) rather than leaking.
/// Example:
///     var vg = editor::viewport_gpu_new(d, sw, sh);
///     if !vg.ok { print("FATAL: viewport GPU setup failed"); ... }
fn viewport_gpu_new(d: render::VkDevice&, width: i32, height: i32) -> ViewportGpu {
    var vg = ViewportGpu {
        rp_scene: 0, rp_ldr: 0, pipe_scene: 0, pipe_tonemap: 0,
        hdr:      0, ldr: 0, depth: 0, fb_scene: 0, fb_ldr: 0, post_samp: 0,
        width:    width, height: height, ok: false,
    };
    if d.handle == 0 || width <= 0 || height <= 0 { return vg; }
    // The scene target: RGBA16F color + D32 depth, offscreen pass (the
    // color ends SHADER_READ_ONLY — the tonemap pass samples it).
    var rp = render::render_pass_create_offscreen(d, VP_FMT_HDR, VP_FMT_DEPTH);
    vg.rp_scene = rp.handle;
    vg.hdr = render::texture_create_color(d, width, height, VP_FMT_HDR);
    vg.depth = render::texture_create_depth(d, width, height);
    var fb = render::framebuffer_create_offscreen(d, rp, vg.hdr,
                    vg.depth, width, height);
    vg.fb_scene = fb.handle;
    // The LDR target: RGBA8 linear, color-only offscreen pass.
    var rpl = render::render_pass_create_offscreen(d, VP_FMT_LDR, 0);
    vg.rp_ldr = rpl.handle;
    vg.ldr = render::texture_create_color(d, width, height, VP_FMT_LDR);
    var fbl = render::framebuffer_create_offscreen(d, rpl, vg.ldr,
                    0, width, height);
    vg.fb_ldr = fbl.handle;
    // The scene pipeline (the mesh-lights variant against the offscreen
    // pass) + the tonemap pipeline + the post sampler (linear/clamp —
    // pixel-center sampling of the post targets is exact).
    var ps = render::mesh_pipeline_lights(d, rp);
    vg.pipe_scene = ps.handle;
    var pt = render::post_tonemap_pipeline(d, rpl);
    vg.pipe_tonemap = pt.handle;
    vg.post_samp = assets::sampler_create(d.handle, assets::FILTER_LINEAR,
                    assets::FILTER_LINEAR, assets::WRAP_CLAMP_TO_EDGE,
                    assets::WRAP_CLAMP_TO_EDGE, 1);
    vg.ok = vg.rp_scene != 0 && vg.rp_ldr != 0
         && vg.pipe_scene != 0 && vg.pipe_tonemap != 0
         && vg.hdr != 0 && vg.ldr != 0 && vg.depth != 0
         && vg.fb_scene != 0 && vg.fb_ldr != 0 && vg.post_samp != 0;
    if !vg.ok {
        engine::log("viewport GPU setup failed", engine::LOG_ERROR, "editor");
        viewport_gpu_destroy(vg);
    }
    return vg;
}

/// Destroy the viewport's GPU resources (every destroy is zero-guarded,
/// so a partial ViewportGpu — viewport_gpu_new's failure path — tears
/// down cleanly). Call after wait_idle (the engine's resource contract).
/// Example:
///     editor::viewport_gpu_destroy(vg);
fn viewport_gpu_destroy(vg: ViewportGpu&) {
    // The render.goose structs take & params (no temporaries): bind
    // each reconstruction to a local. Every destroy is zero-guarded,
    // so the failure path's partial handles tear down cleanly.
    var fb = render::Framebuffer { handle: vg.fb_scene, error: [] };
    render::framebuffer_destroy(fb);
    var fl = render::Framebuffer { handle: vg.fb_ldr, error: [] };
    render::framebuffer_destroy(fl);
    var ps = render::Pipeline { handle: vg.pipe_scene, uniform_size: 0, error: [] };
    render::pipeline_destroy(ps);
    var pt = render::Pipeline { handle: vg.pipe_tonemap, uniform_size: 0, error: [] };
    render::pipeline_destroy(pt);
    var rs = render::RenderPass { handle: vg.rp_scene, error: [] };
    render::render_pass_destroy(rs);
    var rl = render::RenderPass { handle: vg.rp_ldr, error: [] };
    render::render_pass_destroy(rl);
    assets::texture_destroy(assets::Texture { handle: vg.hdr, width: vg.width, height: vg.height, mip_levels: 1, is_cube: 0 });
    assets::texture_destroy(assets::Texture { handle: vg.ldr, width: vg.width, height: vg.height, mip_levels: 1, is_cube: 0 });
    assets::texture_destroy(assets::Texture { handle: vg.depth, width: vg.width, height: vg.height, mip_levels: 1, is_cube: 0 });
    if vg.post_samp != 0 { assets::sampler_destroy(vg.post_samp); }
}

/// The scene render pass (reconstructed for the render calls — see
/// ViewportGpu's note on raw handles; bind to a local — the render
/// calls take & params).
/// Example:
///     var rp = editor::viewport_rp_scene(vg);
///     render::begin_pass(sc, rp, fb, 0, 0, w, h, 0, 0, 0, 1);
fn viewport_rp_scene(vg: ViewportGpu&) -> render::RenderPass {
    return render::RenderPass { handle: vg.rp_scene, error: [] };
}

/// The LDR render pass (reconstructed for the render calls).
/// Example:
///     var rp = editor::viewport_rp_ldr(vg);
///     render::begin_pass(sc, rp, fb, 0, 0, w, h, 0, 0, 0, 1);
fn viewport_rp_ldr(vg: ViewportGpu&) -> render::RenderPass {
    return render::RenderPass { handle: vg.rp_ldr, error: [] };
}

/// The scene framebuffer (over hdr + depth — reconstructed).
/// Example:
///     var fb = editor::viewport_fb_scene(vg);
///     render::begin_pass(sc, rp, fb, 0, 0, w, h, 0, 0, 0, 1);
fn viewport_fb_scene(vg: ViewportGpu&) -> render::Framebuffer {
    return render::Framebuffer { handle: vg.fb_scene, error: [] };
}

/// The LDR framebuffer (over ldr — reconstructed).
/// Example:
///     var fb = editor::viewport_fb_ldr(vg);
///     render::begin_pass(sc, rp, fb, 0, 0, w, h, 0, 0, 0, 1);
fn viewport_fb_ldr(vg: ViewportGpu&) -> render::Framebuffer {
    return render::Framebuffer { handle: vg.fb_ldr, error: [] };
}

/// The scene pipeline (the mesh-lights variant against rp_scene —
/// reconstructed; the root draws the scene with it exactly as it would
/// with its own pipeline against the swapchain pass).
/// Example:
///     var p = editor::viewport_pipe_scene(vg);
///     render::pipeline_new_frame(p);
fn viewport_pipe_scene(vg: ViewportGpu&) -> render::Pipeline {
    return render::Pipeline { handle: vg.pipe_scene, uniform_size: 0, error: [] };
}

/// The tonemap pipeline (against rp_ldr — reconstructed).
/// Example:
///     var p = editor::viewport_pipe_tonemap(vg);
///     render::draw_post(sc, p, tframe, tex, samp);
fn viewport_pipe_tonemap(vg: ViewportGpu&) -> render::Pipeline {
    return render::Pipeline { handle: vg.pipe_tonemap, uniform_size: 0, error: [] };
}

// One grid vertex: pos + a +Y normal (the shader normalizes i.nrm — a
// zero normal would NaN) + zero tangent + zero uv (physics.goose's
// dbg_vert layout — 12 floats = MESH_VERTEX_FLOATS; the resize fill
// zeroes the rest).
fn grid_vert(out: f32[>..]&, i: i64, x: f64, y: f64, z: f64) {
    let o = i * assets::MESH_VERTEX_FLOATS;
    out[o] = x as f32;
    out[o + 1] = y as f32;
    out[o + 2] = z as f32;
    out[o + 4] = 1.0; // the normal's y
}

/// The viewport's grid mesh (M6-T3): line segments on the XZ plane at
/// y = 0, spanning ±`size` (the half-extent — lines land at multiples
/// of `spacing` within it), `spacing` apart. Each line is one index
/// pair (render::DRAW_LINES draws the mesh's index list verbatim as
/// line pairs); draw it through the scene pipeline with an emissive
/// material for a flat debug color. create + wait happen here (the
/// async staging ring must fence before the first draw — the
/// assets::mesh_wait precedent); handle 0 (error = true) on a bad
/// config or upload failure. The mesh lives for the process (the
/// physics debug-mesh precedent) — destroy it only at teardown.
/// Example:
///     let grid = editor::grid_mesh_new(d.handle, vp.grid_size, vp.grid_spacing);
fn grid_mesh_new(device: u64, size: f64, spacing: f64) -> assets::GpuMesh {
    if device == 0 || size <= 0.0 || spacing <= 0.0 {
        // The clean failure path (an empty upload -> a failed mesh;
        // the empty dynamic arrays bind as writable slices — a []
        // literal is read-only and the mesh extern wants writable).
        var empty:     f32[>..] = [];
        var empty_idx: u32[>..] = [];
        return assets::mesh_upload(device, empty, 0, empty_idx, 0);
    }
    let n = (size / spacing) as i64;      // cells per direction (floor)
    let ext = n * spacing;       // the grid's actual half-extent
    let nlines = 2 * (2 * n + 1);         // Z-parallel + X-parallel lines
    var verts: f32[>..] = [];
    verts.resize(2 * nlines * assets::MESH_VERTEX_FLOATS, 0.0);
    var idx: u32[>..] = [];
    idx.resize(2 * nlines, 0);
    var v: i64 = 0;
    var k: i64 = -n;
    while k <= n {
        // The Z-parallel line at x = k*spacing.
        grid_vert(verts, v, k * spacing, 0.0, -ext);
        grid_vert(verts, v + 1, k * spacing, 0.0, ext);
        v += 2;
        k += 1;
    }
    k = -n;
    while k <= n {
        // The X-parallel line at z = k*spacing.
        grid_vert(verts, v, -ext, 0.0, k * spacing);
        grid_vert(verts, v + 1, ext, 0.0, k * spacing);
        v += 2;
        k += 1;
    }
    var p: i64 = 0;
    while p < nlines {
        idx[2 * p] = (2 * p) as u32;
        idx[2 * p + 1] = (2 * p + 1) as u32;
        p += 1;
    }
    let m = assets::mesh_upload(device, verts, v, idx, 2 * nlines);
    if m.handle != 0 && !assets::mesh_wait(m) {
        assets::mesh_destroy(m);
        var empty:     f32[>..] = [];
        var empty_idx: u32[>..] = [];
        return assets::mesh_upload(device, empty, 0, empty_idx, 0);
    }
    return m;
}
