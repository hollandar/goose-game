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
//
// M6-T4 (R-EDIT-2) — selection, gizmos & picking: click-pick via ray vs
// entity bounds (screen_ray maps a viewport pixel to a world ray through
// the active camera; pick_at takes the nearest hit), the transform gizmo
// math (translate/rotate/scale drag as pure functions of the start
// transform + the pixel delta since grab, with snap quantization and
// axis/plane handles), the gizmo + outline line geometry (the root draws
// them through the viewport's scene pass like the grid), and the
// selection state (selected/hover entity, gizmo mode + snap, drag).
namespace editor;

import std;    // format/str (the log-facade pattern)
import engine; // Event (shell_frame's input feed), log
import input;  // the action/binding tables (the keybinding panel's
// read + rebind surface — M6-T13, R-EDIT-12)
import imgui;  // the M6-T1 shim surface — every widget call below
import camera; // the free-fly editor camera + FP controller (M6-T3 viewport)
import vec;    // vec3 (the editor camera's start pose), cross (the camera's up)
import math;   // radians (the start pitch), tan/round (the picking/gizmo math)
import mat;    // translate/scale (the gizmo's world matrices — M6-T4)
import quat;   // angle_axis/mul (the gizmo's rotate drag — M6-T4)
import geometry; // AABB/Ray (the picking primitives — M6-T4)
import scene;  // Transform/ENTITY_NONE (the gizmo drag's output — M6-T4)
import os;     // list_dir/is_dir (the browser's directory walk — M6-T7)
import render; // the viewport's offscreen chain (M6-T3)
import assets; // texture/sampler/mesh lifecycle (M6-T3 viewport GPU);
// registry_load/hash + file_hash/file_mtime (the
// browser's import + re-import — M6-T7)
import physics; // the debug overlay's cvar (M6-T10's Physics panel)
import profiler; // the CPU timers + history rings (M6-T11's Stats panel)
import anim;    // the skeleton/clip/playback API (M6-T15's Animation panel)
import audio;   // the source registry + listener + material surface (the
// inspector's Audio sections — M9-T6, R-AUDIO-2/12)

/// Module name, for import verification and diagnostics.
/// Example:
///     let n = editor::name();   // "editor"
fn name() -> u8[:] { "editor" }

// === Panel identity (the shell's panels; content lands M6-T3+) ============

const PANEL_HIERARCHY: u8[:] = "Hierarchy"; // scene tree — M6-T5
const PANEL_INSPECTOR: u8[:] = "Inspector"; // component editor — M6-T6
const PANEL_BROWSER:   u8[:] = "Browser";   // asset tree — M6-T7
const PANEL_MATERIALS: u8[:] = "Materials"; // material editor — M6-T8
const PANEL_PHYSICS:   u8[:] = "Physics";   // physics debug — M6-T10
const PANEL_STATS:     u8[:] = "Stats";     // profiler overlay — M6-T11
const PANEL_CONSOLE:   u8[:] = "Console";   // log console — M6-T9
const PANEL_KEYBINDS:  u8[:] = "Keybinds";  // keybinding panel — M6-T13
const PANEL_ANIM:      u8[:] = "Animation"; // animation preview — M6-T15
const PANEL_AUDIO:     u8[:] = "Audio";     // mixer/device status — M9-T6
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
// M6-T8: the Materials panel's share of the browser's node — the
// browser keeps its spot above the inspector; materials lands at the
// column's bottom.
const MATS_FRAC: f32 = 0.42;
// M6-T10: the Physics panel's share of the Materials node — physics
// lands at the column's bottom (below Materials).
const PHYSICS_FRAC: f32 = 0.42;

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

// private: the browser's path-parent helper.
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
///     var c = imgui::Context { .. };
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
///     var c = imgui::Context { .. };
///     var path = "layout.json";
///     if editor::layout_load(c, path) { }  // defaults skipped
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
    orbit_points: f32[288], // three projected rings of 48 xy pairs
    handle_points: f32[14], // normalized gizmo anchors, indexed by handle
    handle_scale: f32, // zero hides the overlay
    handle_mode: i32,
    vp_clicked: bool, // ImGui gave the viewport image the left click
    vp_x: f32,       // the viewport image's screen rect (the content
    vp_y: f32,       // region draw_viewport lands it in — the app's
    vp_w: f32,       // mouse -> viewport-pixel mapping for picking/
    vp_h: f32,       // gizmos, M6-T4; w/h 0 = no viewport image)
    // M6-T5's hierarchy panel state (R-EDIT-3): the filter field's
    // buffer (InputText edits it in place, NUL-terminated — a true
    // fixed array: `u8[..N]` is a bounded view whose len tracks the
    // source, not a capacity), the rename field's buffer (loaded
    // from the selection's name — see hier_rename_from), and the
    // selection the rename buffer was loaded from (a selection change
    // reloads it).
    hier_filter:      u8[128] = [0; 128],
    hier_name_buf:    u8[128] = [0; 128],
    hier_rename_from: u32     = scene::ENTITY_NONE,
    // M6-T6's inspector Name field (R-EDIT-4's inline Name): its own
    // buffer + the selection it was loaded from (the hierarchy's
    // rename field keeps its own — two InputTexts never share a
    // buffer).
    insp_name_buf:  u8[128] = [0; 128],
    insp_name_from: u32     = scene::ENTITY_NONE,
    // M6-T7's browser state (R-EDIT-5): the root field's buffer (the
    // effective root — shell_init seeds "assets"; an empty field falls
    // back to the same default), the filter field's buffer, and the
    // frame counter the re-import poll gates on (BROWSER_POLL_FRAMES).
    browser_root:   u8[128] = [0; 128],
    browser_filter: u8[128] = [0; 128],
    // M6-T8's material editor state (R-EDIT-7): the panel's visibility,
    // the material being edited (the param widgets write through it;
    // the root renders the preview sphere from it), the Save/Load
    // path field's buffer (shell_init seeds the default), the preview's
    // display texture (the root's offscreen preview chain's LDR target
    // as an ImGui texture ID; 0 = no preview — the panel skips the
    // image), and the last Save/Load's status (MAT_ST_*).
    show_materials:  i32,
    mat:             assets::Material,
    mat_path_buf:    u8[128] = [0; 128],
    mat_preview_tex: i64,
    mat_status:      i32,
    // M6-T10's Physics panel (R-EDIT-9/10 partial): the panel's
    // visibility (the View menu's checkbox). The panel's other state
    // is stateless — the debug cvar lives in physics (M4-T9's
    // debug_draw_set) and the body list reads the scene every frame.
    show_physics: i32,
    // M6-T11's Stats panel (R-EDIT-10): the panel's visibility (the
    // View menu's checkbox; --stats / "stats": true shows it at
    // startup). A floating overlay window (not a dock node — the
    // right column's six-panel stack leaves the docked panels
    // degenerate; the spec's "overlay window" is the floating kind),
    // at ImGui's default placement until the user drags it (the ini
    // remembers). The panel is stateless — the timers + history rings
    // live in profiler, the graphs read them every frame.
    show_stats: i32,
    // M6-T12's console state (R-EDIT-11): follow-the-tail (new entries
    // scroll into view — on by default) + the ring count at the last
    // frame (follow's change detector; the capture ring itself lives in
    // engine — the console section) + the search box's text (the
    // InputText widget's buffer — the engine's filter is the store).
    console_follow:     i32,
    console_last_count: i64,
    console_search_buf: u8[128] = [0; 128],
    // M6-T13's keybinding panel state (R-EDIT-12): the panel's
    // visibility (the View menu's checkbox), the bindings profile the
    // Save button writes to (bindings_path's <profile> component — the
    // root seeds the game's name; "" = no profile, Save reports it),
    // the capture-next-input state (kb_cap_active gates the poll; the
    // action handle + the binding being replaced ride along — the
    // rebind flow is unbind-then-bind), the conflict flag (the action
    // whose last rebind hit ERR_CONFLICT — the row tints red; a
    // successful rebind or a new arm clears it), the context filter's
    // combo index (0 = All), and the last Save/Reset's status
    // (KB_ST_* + the path/message buffer).
    show_keybinds: i32,
    kb_profile:    u8[64] = [0; 64],
    kb_cap_active: i32,
    kb_cap_action: u32,
    kb_cap_src:    i32,
    kb_cap_code:   i32,
    kb_cap_mods:   i32,
    kb_conflict:   u32,
    kb_ctx_filter: i64,
    kb_status:     i32,
    kb_status_buf: u8[128] = [0; 128],
    // M6-T15's animation preview panel state (R-EDIT-8): the panel's
    // visibility (the View menu's checkbox; starts hidden), the
    // selected skeleton/clip handles + the panel-owned playback
    // instance (anim_select_skel/anim_select_clip rebuild it; the
    // transport helpers drive it), the state machine the root hands
    // the panel for the list view (0 = none — the section says so),
    // and the preview's display texture (the root's second offscreen
    // chain's LDR target as an ImGui texture ID; 0 = no preview — the
    // panel skips the image, the material-preview precedent).
    show_anim:        i32,
    anim_skel:        u32,
    anim_clip:        u32,
    anim_pb:          u32,
    anim_machine:     u32,
    anim_preview_tex: i64,
    // M9-T6's inspector Audio-material fields (R-AUDIO-5/12): the
    // scene-global acoustic material the inspector's Audio Material
    // section authors (the seven phonon bands). The game reads it
    // through audio::material_data when it builds/rebuilds its audio
    // meshes (phonon's meshes are immutable — M9-T4: the editor
    // authors, the game applies). Seeded to audio::Material's defaults
    // in shell_new (the partial literal would zero-fill).
    insp_audio_mat: audio::Material,
    // M9-T6's audio panel state (R-AUDIO-10/12/13): the panel's
    // visibility (the View menu's checkbox; starts hidden — a FLOATING
    // window, the keybinds/anim precedent: not a dock node, so the
    // default layout's panel stack keeps its shape), the panel-owned
    // silent device the mixer controls, the status readout and the
    // preview (c4) run on (0 = not created yet — draw_audio creates +
    // starts it on the panel's first visible frame; the writes need
    // the worker to apply them), the settings profile the Save button
    // writes to (audio_settings_path's <profile> component — the root
    // seeds the game's name; "" = no profile, Save reports it; the
    // kb_profile precedent), and the last Save/Load's status
    // (AUD_ST_* + the path/message buffer).
    show_audio:     i32,
    audio_dev:      u64,
    aud_profile:    u8[64] = [0; 64],
    aud_status:     i32,
    aud_status_buf: u8[128] = [0; 128],
    // M9-T6 c4's preview (R-AUDIO-12's preview path): the selected
    // clip's path + the loaded clip handle, the play request token and
    // the voice handle VoicePlayed pairs with it, the machine's state
    // (AUD_PREV_*), the stop-while-posted intent, and the Loop
    // checkbox. All zeros = IDLE / no clip / no voice (shell_new's
    // partial literal skips them). The retirement gate (voice_active)
    // is what makes the pairing leak-free: a clip is freed only once
    // no voice references its buffer.
    aud_prev_path:     u8[260] = [0; 260],
    aud_prev_clip:     u64 = 0,
    aud_prev_token:    u64 = 0,
    aud_prev_voice:    u64 = 0,
    aud_prev_state:    i32 = 0,
    aud_prev_stop_req: i32 = 0,
    aud_prev_loop:     i32 = 0,
    // M9-T6 c5's debug overlay + bake container state (R-AUDIO-7/12's
    // editor surface): the backend-counter cache the Debug section
    // mirrors (refreshed every visible frame — the "debug overlays
    // match backend counters" surface), the lazy diagnostic sim
    // (phonon only; 0 = not created / no backend) + its source
    // position, and the bake management state (the lazy phonon ctx,
    // the loaded batch + the container's size for the save buffer,
    // the path, the staleness flag, the status line, and the settings
    // form the container's hash triple records).
    aud_dbg_frames:    u64 = 0,
    aud_dbg_cmds:      u64 = 0,
    aud_dbg_drops:     u64 = 0,
    aud_dbg_active:    u32 = 0,
    aud_dbg_underruns: u32 = 0,
    aud_sim_on:        i32 = 0,
    aud_sim_ctx:       u64 = 0,
    aud_sim_scene:     u64 = 0,
    aud_sim:           u64 = 0,
    aud_sim_src:       u64 = 0,
    aud_sim_px:        f32 = 2.0,
    aud_sim_py:        f32 = 1.5,
    aud_sim_pz:        f32 = 0.0,
    aud_bake_ctx:      u64 = 0,
    aud_bake_batch:    u64 = 0,
    aud_bake_size:     u64 = 0,
    aud_bake_path:     u8[260] = [0; 260],
    aud_bake_stale:    i32 = 0,
    aud_bake_status:   i32 = 0,
    aud_bake_buf:      u8[192] = [0; 192],
    aud_bake_refl:     audio::ReflectionsBakeParams,
    aud_bake_pathp:    audio::PathBakeParams,
    frame:            i64 = 0,
    layout:           u8[>..], // layout file path (shell_init sets it) — the
    // resizable field rides last (the struct's one resizable field)
}

/// A fresh shell: all five panels visible, the default layout pending,
/// the first frame queued to settle (warmup — see shell_frame), no
/// layout path (shell_init supplies both), no viewport (the root sets
/// viewport_tex once its offscreen chain exists — M6-T3).
/// Example:
///     var s = editor::shell_new();
fn shell_new() -> Shell {
    var s = Shell {
        show_hierarchy:  1, show_inspector: 1,
        show_browser:    1, show_console: 1,
        default_pending: true, warmup: 1,
        viewport_tex:    0,
        orbit_points: [0.0; 288],
        handle_points: [0.0; 14], handle_scale: 0.0, handle_mode: 0,
        vp_clicked: false,
        vp_x:            0.0, vp_y: 0.0, vp_w: 0.0, vp_h: 0.0,
        // M6-T8's material editor state (the fields' declaration
        // order — the literal must follow it).
        show_materials:  1,
        mat:             default<assets::Material>(),
        mat_preview_tex: 0, mat_status: 0,
        // M6-T10's Physics panel (the same rule).
        show_physics: 1,
        // M6-T11's Stats panel starts hidden (--stats shows it).
        show_stats: 0,
        // M6-T12's console: follow on, no entries seen yet.
        console_follow:     1,
        console_last_count: 0,
        // M6-T13's keybinding panel starts hidden (the View menu shows
        // it); no profile, no capture, no conflict, All contexts.
        show_keybinds: 0,
        kb_cap_active: 0, kb_cap_action: 0,
        kb_cap_src:    0, kb_cap_code: 0, kb_cap_mods: 0,
        kb_conflict:   0, kb_ctx_filter: 0, kb_status: 0,
        // M6-T15's animation panel starts hidden (the View menu shows
        // it); no skeleton/clip/playback/machine, no preview texture
        // (the root's editor branch wires them).
        show_anim:    0, anim_skel: 0, anim_clip: 0, anim_pb: 0,
        anim_machine: 0, anim_preview_tex: 0,
        insp_audio_mat: default<audio::Material>(),
        show_audio: 0, audio_dev: 0, aud_status: 0,
        // M9-T6 c5: the bake settings form starts at the engine's
        // defaults (the partial literal zero-fills — a zero-duration
        // bake would be refused, not silent).
        aud_bake_refl:  default<audio::ReflectionsBakeParams>(),
        aud_bake_pathp: default<audio::PathBakeParams>(),
        layout:       [],
        // The hierarchy state takes its struct defaults (the zero-
        // filled buffers + no selection — shell_new lists the fields
        // it sets; the partial literal fills the rest).
    };
    // M6-T8: the edited material starts at the engine default (the
    // zero-filled block would be a black, non-metal, zero-roughness
    // surface — not a useful starting point).
    s.mat = assets::material_default();
    // M9-T6: the inspector's audio material starts at the engine's
    // drywall-ish default (the partial literal would zero-fill —
    // absorption 0/scattering 0 would author a mirror-room by
    // accident).
    s.insp_audio_mat = audio::Material { .. };
    // M9-T6 c5: the bake settings form starts at the engine's bake
    // defaults (the zero-filled block would carry a zero duration —
    // the shim refuses it, and the settings hash would record the
    // refusal, not a usable starting point).
    s.aud_bake_refl = audio::ReflectionsBakeParams { .. };
    s.aud_bake_pathp = audio::PathBakeParams { .. };
    return s;
}

/// Prepare for shell use: remember `path`, enable docking, and restore
/// a saved layout when one exists (default_pending = false — the ini's
/// [Docking][Data] carries the node tree) or mark the default layout
/// pending (no file). Call once, after imgui::context_create and before
/// the first shell_frame. 0 = ready; imgui::ERR_BAD_ARG on a bad
/// context.
/// Example:
///     var c = imgui::Context { .. };
///     var s = editor::shell_new();
///     editor::shell_init(s, c, editor::layout_path("mygame"));
fn shell_init(s: Shell&, c: imgui::Context&, path: const u8[:]) -> i32 {
    s.layout = path;
    // The browser's root field: seed the default (an empty field falls
    // back to it anyway — seeding keeps the InputText honest).
    if hier_buf_len(s.browser_root) == 0 {
        hier_buf_load(s.browser_root, "assets");
    }
    // M6-T8: the material editor's Save/Load path field — same rule
    // (an empty field falls back to MAT_PATH_DEFAULT; seeding keeps
    // the InputText honest).
    if hier_buf_len(s.mat_path_buf) == 0 {
        hier_buf_load(s.mat_path_buf, MAT_PATH_DEFAULT);
    }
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

// private: the shell's default layout builder.
/// The default dock layout (PLAN M6-T2): root -> console strip at the
/// bottom -> right column -> hierarchy / inspector / browser /
/// materials. The center is the viewport area: when `viewport` is set
/// (the shell carries a viewport texture — M6-T3) the Viewport panel docks there and fills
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
    let browser_nd = at;    // bottom of the rest
    // M6-T8: the Materials panel splits off the browser's node — the
    // browser keeps its spot (below the inspector), materials lands at
    // the column's bottom. Same DOWN-split rule: the at-dir (bottom)
    // node gets MATS_FRAC, the other side (the browser) the rest.
    rc = imgui::dock_builder_split(c, browser_nd, imgui::DIR_DOWN,
                                   MATS_FRAC, at, other);
    if rc != imgui::ERR_OK { return rc; }
    let browser_node = other; // top: the browser
    let mats_split = at;      // bottom: materials + physics (M6-T10)
    // M6-T10: the Physics panel splits off the Materials node — the
    // same DOWN-split rule: the at-dir (bottom) node gets PHYSICS_FRAC,
    // the other side (Materials) the rest.
    rc = imgui::dock_builder_split(c, mats_split, imgui::DIR_DOWN,
                                   PHYSICS_FRAC, at, other);
    if rc != imgui::ERR_OK { return rc; }
    let mats_node = other; // top: the Materials panel
    let phys_node = at;    // bottom: the Physics panel
    // The windows don't exist yet on the first frame: the docks land in
    // their settings and apply at the first begin (DockBuilderDockWindow).
    rc = imgui::dock_builder_dock_window(c, hier_node, PANEL_HIERARCHY);
    if rc != imgui::ERR_OK { return rc; }
    rc = imgui::dock_builder_dock_window(c, insp_node, PANEL_INSPECTOR);
    if rc != imgui::ERR_OK { return rc; }
    rc = imgui::dock_builder_dock_window(c, browser_node, PANEL_BROWSER);
    if rc != imgui::ERR_OK { return rc; }
    rc = imgui::dock_builder_dock_window(c, mats_node, PANEL_MATERIALS);
    if rc != imgui::ERR_OK { return rc; }
    rc = imgui::dock_builder_dock_window(c, phys_node, PANEL_PHYSICS);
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

// private: the shell's menu bar — draw_panels draws it.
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
    // M6-T9's play modes (R-EDIT-6): the session state machine — Play
    // snapshots the scene and runs the game block, Pause freezes game
    // time, Stop restores the pre-play state (the prompt handles the
    // edited-session choice). The wrong-state clicks are no-ops
    // (PLAY_ERR_STATE).
    if imgui::begin_menu(c, "Play") != 0 {
        if imgui::menu_item(c, "Play") != 0 {
            play_begin();
        }
        if imgui::menu_item(c, if g_play_state == PLAY_PAUSED { "Resume" }
                               else { "Pause" }) != 0 {
            play_toggle_pause();
        }
        if imgui::menu_item(c, "Stop") != 0 {
            play_stop_request();
        }
        imgui::end_menu(c);
    }
    if imgui::begin_menu(c, "View") != 0 {
        imgui::checkbox(c, "Hierarchy", s.show_hierarchy);
        imgui::checkbox(c, "Inspector", s.show_inspector);
        imgui::checkbox(c, "Browser", s.show_browser);
        imgui::checkbox(c, "Materials", s.show_materials);
        imgui::checkbox(c, "Physics", s.show_physics);
        imgui::checkbox(c, "Stats", s.show_stats);
        imgui::checkbox(c, "Console", s.show_console);
        imgui::checkbox(c, "Keybinds", s.show_keybinds);
        imgui::checkbox(c, "Animation", s.show_anim);
        imgui::checkbox(c, "Audio", s.show_audio);
        imgui::end_menu(c);
    }
    imgui::end_main_bar(c);
    return imgui::ERR_OK;
}

// private: the panel composite — the editor frame path draws it.
/// The panels — the hierarchy (M6-T5), the inspector (M6-T6), the
/// browser (M6-T7) and the material editor (M6-T8) are live; the
/// console stays a placeholder until M6-T9 lands.
/// A hidden panel is not submitted at all: ImGui keeps its settings
/// (position/dock) for the next show, and the ini round-trips the
/// hidden state as "absent" (50_editor asserts both).
fn draw_panels(s: Shell&, sel: Selection&, c: imgui::Context&) -> i32 {
    if s.show_hierarchy != 0 {
        if imgui::begin(c, PANEL_HIERARCHY) != 0 {
            draw_hierarchy(s, c, sel);
        }
        imgui::end(c);
    }
    if s.show_inspector != 0 {
        if imgui::begin(c, PANEL_INSPECTOR) != 0 {
            draw_inspector(s, c, sel);
        }
        imgui::end(c);
    }
    if s.show_browser != 0 {
        if imgui::begin(c, PANEL_BROWSER) != 0 {
            draw_browser(s, c);
        }
        imgui::end(c);
    }
    if s.show_materials != 0 {
        if imgui::begin(c, PANEL_MATERIALS) != 0 {
            draw_materials(s, c);
        }
        imgui::end(c);
    }
    if s.show_physics != 0 {
        if imgui::begin(c, PANEL_PHYSICS) != 0 {
            draw_physics(c, sel);
        }
        imgui::end(c);
    }
    if s.show_stats != 0 {
        if imgui::begin(c, PANEL_STATS) != 0 {
            draw_stats(c);
        }
        imgui::end(c);
    }
    if s.show_console != 0 {
        if imgui::begin(c, PANEL_CONSOLE) != 0 {
            draw_console(s, c);
        }
        imgui::end(c);
    }
    if s.show_keybinds != 0 {
        if imgui::begin(c, PANEL_KEYBINDS) != 0 {
            draw_keybinds(s, c);
        }
        imgui::end(c);
    }
    if s.show_anim != 0 {
        if imgui::begin(c, PANEL_ANIM) != 0 {
            draw_anim(s, c);
        }
        imgui::end(c);
    }
    if s.show_audio != 0 {
        if imgui::begin(c, PANEL_AUDIO) != 0 {
            draw_audio(s, c);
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
///     var d = render::init(false, "");
///     var vg = editor::viewport_gpu_new(d, 1280, 720);
///     var s = editor::shell_new();
///     s.viewport_tex = vg.ldr as i64; // the root, once
fn draw_viewport(s: Shell&, c: imgui::Context&) -> i32 {
    s.vp_clicked = false;
    if s.viewport_tex == 0 { return imgui::ERR_OK; }
    if imgui::begin(c, PANEL_VIEWPORT) != 0 {
        // The image's screen rect (M6-T4's picking/gizmo input mapping):
        // right after begin the cursor IS the content region's top-left,
        // and content_avail is the image's size (the image fills the
        // window). The app reads shell.vp_x..vp_h next frame (the rect
        // is stable unless the user moves/resizes the window).
        var p = imgui::CursorPos { x: 0.0, y: 0.0 };
        if imgui::cursor_screen_pos(c, p) == imgui::ERR_OK {
            s.vp_x = p.x;
            s.vp_y = p.y;
        }
        var sz = imgui::ContentSize { w: 0, h: 0 };
        if imgui::content_avail(c, sz) == imgui::ERR_OK
                && sz.w > 0.0 && sz.h > 0.0 {
            imgui::image(c, s.viewport_tex, sz.w, sz.h);
            s.vp_clicked = imgui::is_item_clicked(c) == 1;
            if s.handle_scale > 0.0 {
                if s.handle_mode == GIZMO_ROTATE {
                    imgui::transform_overlay(c, s.orbit_points[..], s.handle_mode, s.handle_scale);
                } else {
                    imgui::transform_overlay(c, s.handle_points[..], s.handle_mode, s.handle_scale);
                }
            }
            s.vp_w = sz.w;
            s.vp_h = sz.h;
        }
    }
    imgui::end(c);
    return imgui::ERR_OK;
}

// private: the editor shell's frame driver.
/// One ImGui frame cycle of the shell: frame_start, the frame's input
/// events (engine::pump's snapshot — the event-ring feed, ADR-09), the
/// default dock layout when pending, the dockspace submission (every
/// frame: an unsubmitted dockspace undocks its windows), the menu bar,
/// the panels, frame_render. No warm-up handling — that is
/// shell_frame's job. ERR_BAD_ARG propagates from any stage (the frame
/// is then incomplete — don't draw it); a per-event feed failure is
/// ignored (the shim drops what it can't map — a garbage event must
/// not fail the frame).
fn shell_frame_once(s: Shell&, sel: Selection&, c: imgui::Context&,
                    width: i32, height: i32,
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
    // The re-import watch (M6-T7, R-ASSET-6): poll the watch cache
    // every BROWSER_POLL_FRAMES — with the browser closed too (an
    // imported asset stays live). One stat per watched path; the hash
    // compare + reload only fire on a changed mtime.
    s.frame += 1;
    if s.frame % BROWSER_POLL_FRAMES == 0 {
        browser_poll();
    }
    // M6-T13's capture-next-input poll (R-EDIT-12): an armed rebind
    // collects its input whenever the press lands — panel visibility
    // or not (a capture armed and then hidden still completes).
    kb_poll_capture(s);
    draw_menu_bar(s, c);
    draw_panels(s, sel, c);
    // M6-T9's stop prompt (the discard/commit choice — a floating
    // window, submitted only while the session waits for it).
    draw_play_prompt(c);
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
///     var win = engine::open(engine::default_config());
///     let n = engine::pump(win);
///     var s = editor::shell_new();
///     var sel = editor::Selection { .. };
///     var c = imgui::Context { .. };
///     var W: i32 = 1280;
///     var H: i32 = 720;
///     var dt: f32 = 0.016;
///     editor::shell_frame(s, sel, c, W, H, dt, win.events);
fn shell_frame(s: Shell&, sel: Selection&, c: imgui::Context&,
               width: i32, height: i32,
               dt: f32, evs: const engine::Event[:]) -> i32 {
    // M6-T12's break-into-editor (R-EDIT-11): a debug-build assertion
    // capture (engine::check under debug_build) raised the break flag —
    // auto-open the console so the ASSERT row is in view, and ack (the
    // flag fires once per capture; the red row is the signal).
    if engine::console_broke() {
        s.show_console = 1;
        engine::console_ack_break();
    }
    var rc = shell_frame_once(s, sel, c, width, height, dt, evs);
    if rc != imgui::ERR_OK { return rc; }
    var noevs: engine::Event[>..] = [];
    while s.warmup > 0 {
        s.warmup -= 1;
        rc = shell_frame_once(s, sel, c, width, height, dt, noevs);
        if rc != imgui::ERR_OK { return rc; }
    }
    return imgui::ERR_OK;
}

// === Play modes (M6-T9, R-EDIT-6) =====================================================
//
// The play state machine + the pre-play snapshot. Play runs the game
// block against the current scene; Pause freezes GAME time (the engine's
// pause — frames keep being delivered and the render loop runs on,
// R-LOOP-2); Stop restores the pre-play state: the scene from the byte
// snapshot (scene::save's image — the f64 transform round-trip is
// lossless, and the slots+generations ride as-is so handles taken
// before the session stay valid), the physics via the root's
// reset+reload (world_reset + re-attach — the root owns the world), and
// time (unpause + scale 1.0).
//
// The edit policy (R-EDIT-6): edits made during play — the panels'
// write paths and the root's gizmo drag call play_mark_edit — mark the
// session. Stop with a marked session opens the discard/commit prompt
// (the floating window draw_play_prompt submits from the shell frame)
// instead of restoring straight away: Discard reloads the snapshot,
// Keep keeps the played scene, Cancel stays in the session. An unmarked
// Stop restores immediately (the world-side reset still runs — the root
// observes the STOPPED transition).
//
// The state is app-level module state (like the scene itself): one play
// session per process. The play UI (the menu bar's Play menu + the
// prompt window) drives it; the root's loop reads play_state() to gate
// the game block and runs the world-side restore on the transition.
// 82_play_modes drives the machine CPU-side.

const PLAY_STOPPED: i32 = 0; // editing at rest — the game block is idle
const PLAY_PLAYING: i32 = 1; // the game block runs (game time flows)
const PLAY_PAUSED:  i32 = 2; // the session holds — GAME time frozen

/// An invalid transition for the current state (play_begin while a
/// session runs, play_confirm without a prompt, ...): the state and the
/// snapshot are untouched.
const PLAY_ERR_STATE: i32 = -1;

var g_play_state:  i32     = PLAY_STOPPED;
var g_play_edited: bool    = false; // the session saw an edit (the prompt gate)
var g_play_prompt: bool    = false; // the stop prompt waits for the choice
var g_play_snap:   u8[>..] = [];    // the pre-play scene image (scene::save)

/// The play state: PLAY_STOPPED / PLAY_PLAYING / PLAY_PAUSED. The root
/// gates its game block on it (anything but STOPPED runs the sim); the
/// menu bar labels the Pause item from it.
/// Example:
///     if editor::play_state() == editor::PLAY_STOPPED { }
fn play_state() -> i32 { return g_play_state; }

/// Did the session see an edit? (The stop prompt's gate — an unmarked
/// stop restores without asking.) Always false outside a session.
/// Example:
///     if editor::play_edited() { }
fn play_edited() -> bool { return g_play_edited; }

/// Is the stop prompt open (waiting for the discard/commit choice)?
/// Example:
///     if editor::play_prompt_open() { }
fn play_prompt_open() -> bool { return g_play_prompt; }

/// Start a play session: snapshot the scene (the byte image Stop's
/// discard restores), then clean the time state (unpause, scale 1.0)
/// and go. The world side (physics re-attach, the game's own state) is
/// the root's — it observes the STOPPED->PLAYING transition. PLAY_ERR_STATE
/// while a session runs.
/// Example:
///     if editor::play_begin() == 0 { }
fn play_begin() -> i32 {
    if g_play_state != PLAY_STOPPED { return PLAY_ERR_STATE; }
    g_play_snap = scene::save();
    g_play_edited = false;
    g_play_prompt = false;
    engine::unpause();
    engine::set_time_scale(1.0);
    g_play_state = PLAY_PLAYING;
    return 0;
}

/// Pause the session (PLAYING only): GAME time freezes — the block's
/// dt goes to exactly 0 and the fixed-step accumulator stops — while
/// frames keep being delivered (R-LOOP-2: the render/editor time runs
/// on). PLAY_ERR_STATE outside PLAYING.
/// Example:
///     editor::play_pause();
fn play_pause() -> i32 {
    if g_play_state != PLAY_PLAYING { return PLAY_ERR_STATE; }
    engine::pause();
    g_play_state = PLAY_PAUSED;
    return 0;
}

/// Resume a paused session (PLAY_PAUSED only). PLAY_ERR_STATE outside
/// PLAY_PAUSED.
/// Example:
///     editor::play_resume();
fn play_resume() -> i32 {
    if g_play_state != PLAY_PAUSED { return PLAY_ERR_STATE; }
    engine::unpause();
    g_play_state = PLAY_PLAYING;
    return 0;
}

/// The pause key's route: pause when playing, resume when paused.
/// PLAY_ERR_STATE while stopped (nothing to pause).
/// Example:
///     editor::play_toggle_pause();
fn play_toggle_pause() -> i32 {
    if g_play_state == PLAY_PLAYING { return play_pause(); }
    if g_play_state == PLAY_PAUSED { return play_resume(); }
    return PLAY_ERR_STATE;
}

/// Mark the session as edited (R-EDIT-6's policy gate): the panels'
/// write paths and the root's gizmo drag call it after a successful
/// scene write. A no-op outside a session (play_begin clears the flag).
/// Example:
///     var e: u32 = 0;
///     var t = scene::Transform { .. };
///     scene::transform_set(e, t);
///     editor::play_mark_edit();
fn play_mark_edit() {
    if g_play_state != PLAY_STOPPED { g_play_edited = true; }
}

// private: the play/stop prompt's apply path.
/// Apply the stop: restore the scene when `discard` (the snapshot's
/// byte-exact reload — a failed load logs and stops anyway; the world
/// side is the root's reset path), clear the session, and clean the
/// time state.
fn play_apply_stop(discard: bool) -> i32 {
    if discard {
        if scene::load(g_play_snap) != 0 {
            // The snapshot is scene::save()'s own output — a failure
            // here means the image was corrupted mid-session; the
            // session ends either way (the root still resets the world).
            engine::log("play: snapshot restore failed",
                        engine::LOG_ERROR, "editor");
        }
    }
    g_play_state = PLAY_STOPPED;
    g_play_edited = false;
    g_play_prompt = false;
    g_play_snap = [];
    engine::unpause();
    engine::set_time_scale(1.0);
    return 0;
}

/// Request the stop. Unmarked session: restore straight away. Marked
/// session: open the prompt (the choice lands via play_confirm; Cancel
/// via play_cancel_prompt keeps the session). PLAY_ERR_STATE while
/// stopped.
/// Example:
///     editor::play_stop_request();
fn play_stop_request() -> i32 {
    if g_play_state == PLAY_STOPPED { return PLAY_ERR_STATE; }
    if g_play_edited {
        g_play_prompt = true;
        return 0;
    }
    return play_apply_stop(true);
}

/// Answer the stop prompt: `discard` reloads the pre-play snapshot,
/// otherwise the played scene (edits included) is kept — both end the
/// session and reset the time state. PLAY_ERR_STATE without a prompt.
/// Example:
///     editor::play_confirm(true);  // discard the play edits
fn play_confirm(discard: bool) -> i32 {
    if !g_play_prompt { return PLAY_ERR_STATE; }
    return play_apply_stop(discard);
}

/// Close the stop prompt without choosing — the session continues
/// (the state and the edits stand). PLAY_ERR_STATE without a prompt.
/// Example:
///     editor::play_cancel_prompt();
fn play_cancel_prompt() -> i32 {
    if !g_play_prompt { return PLAY_ERR_STATE; }
    g_play_prompt = false;
    return 0;
}

// private: the play prompt overlay.
/// The stop prompt (drawn from the shell frame while it's open): the
/// discard/commit choice R-EDIT-6 asks for. A plain floating window
/// (the shim has no modal surface) — the session keeps running behind
/// it until the choice lands.
fn draw_play_prompt(c: imgui::Context&) {
    if !g_play_prompt { return; }
    if imgui::begin(c, "Stop Play?") != 0 {
        imgui::text(c, "The scene was edited during play.");
        imgui::text(c, "Discard the edits, or keep them?");
        if imgui::button(c, "Discard edits") != 0 { play_confirm(true); }
        if imgui::button(c, "Keep edits") != 0 { play_confirm(false); }
        if imgui::button(c, "Cancel") != 0 { play_cancel_prompt(); }
    }
    imgui::end(c);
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
///     var vp = editor::Viewport { .. };
///     var scene_cam = camera::Camera { .. };
///     var frame_input = camera::FrameInput { .. };
///     var dt: f64 = 0.016;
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
///     var vp = editor::Viewport { .. };
///     var scene_cam = camera::Camera { .. };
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
///     var d = render::init(false, "");
///     var sw: i32 = 1280;
///     var sh: i32 = 720;
///     var vg = editor::viewport_gpu_new(d, sw, sh);
///     if !vg.ok { print("FATAL: viewport GPU setup failed"); }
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
///     var d = render::init(false, "");
///     var vg = editor::viewport_gpu_new(d, 1280, 720);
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
///     var d = render::init(false, "");
///     var vg = editor::viewport_gpu_new(d, 1280, 720);
///     var sc = render::Swapchain { .. };
///     var fb = render::Framebuffer { .. };
///     var w: u32 = 1280;
///     var h: u32 = 720;
///     var rp = editor::viewport_rp_scene(vg);
///     render::begin_pass(sc, rp, fb, 0, 0, w, h, 0, 0, 0, 1);
fn viewport_rp_scene(vg: ViewportGpu&) -> render::RenderPass {
    return render::RenderPass { handle: vg.rp_scene, error: [] };
}

/// The LDR render pass (reconstructed for the render calls).
/// Example:
///     var d = render::init(false, "");
///     var vg = editor::viewport_gpu_new(d, 1280, 720);
///     var sc = render::Swapchain { .. };
///     var fb = render::Framebuffer { .. };
///     var w: u32 = 1280;
///     var h: u32 = 720;
///     var rp = editor::viewport_rp_ldr(vg);
///     render::begin_pass(sc, rp, fb, 0, 0, w, h, 0, 0, 0, 1);
fn viewport_rp_ldr(vg: ViewportGpu&) -> render::RenderPass {
    return render::RenderPass { handle: vg.rp_ldr, error: [] };
}

/// The scene framebuffer (over hdr + depth — reconstructed).
/// Example:
///     var d = render::init(false, "");
///     var vg = editor::viewport_gpu_new(d, 1280, 720);
///     var sc = render::Swapchain { .. };
///     var rp = render::RenderPass { .. };
///     var w: u32 = 1280;
///     var h: u32 = 720;
///     var fb = editor::viewport_fb_scene(vg);
///     render::begin_pass(sc, rp, fb, 0, 0, w, h, 0, 0, 0, 1);
fn viewport_fb_scene(vg: ViewportGpu&) -> render::Framebuffer {
    return render::Framebuffer { handle: vg.fb_scene, error: [] };
}

/// The LDR framebuffer (over ldr — reconstructed).
/// Example:
///     var d = render::init(false, "");
///     var vg = editor::viewport_gpu_new(d, 1280, 720);
///     var sc = render::Swapchain { .. };
///     var rp = render::RenderPass { .. };
///     var w: u32 = 1280;
///     var h: u32 = 720;
///     var fb = editor::viewport_fb_ldr(vg);
///     render::begin_pass(sc, rp, fb, 0, 0, w, h, 0, 0, 0, 1);
fn viewport_fb_ldr(vg: ViewportGpu&) -> render::Framebuffer {
    return render::Framebuffer { handle: vg.fb_ldr, error: [] };
}

/// The scene pipeline (the mesh-lights variant against rp_scene —
/// reconstructed; the root draws the scene with it exactly as it would
/// with its own pipeline against the swapchain pass).
/// Example:
///     var d = render::init(false, "");
///     var vg = editor::viewport_gpu_new(d, 1280, 720);
///     var p = editor::viewport_pipe_scene(vg);
///     render::pipeline_new_frame(p);
fn viewport_pipe_scene(vg: ViewportGpu&) -> render::Pipeline {
    return render::Pipeline { handle: vg.pipe_scene, uniform_size: 0, error: [] };
}

/// The tonemap pipeline (against rp_ldr — reconstructed).
/// Example:
///     var d = render::init(false, "");
///     var vg = editor::viewport_gpu_new(d, 1280, 720);
///     var sc = render::Swapchain { .. };
///     var tframe: f32[>..] = [];
///     var tex: u64[>..] = [];
///     var samp: u64[>..] = [];
///     var p = editor::viewport_pipe_tonemap(vg);
///     render::draw_post(sc, p, tframe, tex, samp);
fn viewport_pipe_tonemap(vg: ViewportGpu&) -> render::Pipeline {
    return render::Pipeline { handle: vg.pipe_tonemap, uniform_size: 0, error: [] };
}

// private: the grid's vertex writer (the dbg_vert layout).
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
///     var d = render::init(false, "");
///     var vp = editor::Viewport { .. };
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

// === Picking (M6-T4, R-EDIT-2) ============================================================
//
// Click-pick: a ray vs the entity's bounds (R-EDIT-2 "pick entity by
// click (ray cast against bounds/meshes)"). The primitives are
// geometry.goose's pure fns (ray_hit_aabb) — the app builds one
// PickEntry per pickable entity (its world-space AABB: local bounds
// through geometry::aabb_transform + the entity's world matrix) and
// screen_ray maps a viewport pixel to a world ray through the active
// camera. The nearest hit wins. physics::ray_cast (M4-T7) stays the
// option for physics-exact picks of physics bodies — bounds picking is
// the editor default (it works for any entity, with or without a body).

/// One pickable entity: its handle + world-space bounds. The app builds
/// the list per frame (transforms move); pick_at reads it.
struct PickEntry {
    entity: u32,            // the entity handle (never scene::ENTITY_NONE)
    aabb:   geometry::AABB, // world-space bounds
}

/// The nearest entry the ray hits (forward t >= 0; a ray starting inside
/// an entry hits it at t = 0), or scene::ENTITY_NONE on a miss / empty
/// list. Ties (equal t) keep the earlier entry.
/// Example:
///     var entries: editor::PickEntry[>..] = [];
///     var cam = camera::Camera { .. };
///     var px: f64 = 1.0;
///     var py: f64 = 2.0;
///     var w: f64 = 1280.0;
///     var h: f64 = 720.0;
///     let e = editor::pick_at(entries, editor::screen_ray(cam, px, py, w, h));
fn pick_at(entries: PickEntry[:], ray: geometry::Ray) -> u32 {
    var best:   u32 = scene::ENTITY_NONE;
    var best_t: f64 = 0.0;
    var i:      i64 = 0;
    while i < entries.len {
        let t, hit = geometry::ray_hit_aabb(ray, entries[i].aabb);
        if hit && (best == scene::ENTITY_NONE || t < best_t) {
            best = entries[i].entity;
            best_t = t;
        }
        i += 1;
    }
    return best;
}

/// The world ray through a viewport pixel: (px, py) in viewport pixels
/// (y down — the image's own space), (w, h) the viewport's pixel size.
/// The mapping inverts camera::projection: Vulkan NDC is y-down like the
/// pixel space (ndc.y = -1 is the top row), so ny = 2*py/h - 1 feeds the
/// camera's up basis NEGATED. Perspective: the ray from the camera's
/// position through the frustum corner direction (fov_deg is the vertical
/// fov). Ortho: the ray direction is the camera's forward; the origin sits
/// on the camera plane at the NDC offset (ortho_size = the vertical
/// half-extent). Degenerate size (w or h <= 0): the forward ray (a clean
/// miss rather than a NaN).
/// Example:
///     var vp = editor::Viewport { .. };
///     var shell = editor::shell_new();
///     var mx: f64 = 10.0;
///     var my: f64 = 20.0;
///     let ray = editor::screen_ray(vp.cam, mx - shell.vp_x as f64,
///                                  my - shell.vp_y as f64,
///                                  shell.vp_w as f64, shell.vp_h as f64);
fn screen_ray(cam: camera::Camera, px: f64, py: f64,
              w: f64, h: f64) -> geometry::Ray {
    let f = camera::forward(cam);
    let r = camera::right(cam);
    let u = cross(r, f); // the camera's up (right-handed: r x f)
    if w <= 0.0 || h <= 0.0 {
        return geometry::ray_new(cam.pos, f);
    }
    let aspect = w / h;
    let nx = 2.0 * px / w - 1.0; // Vulkan NDC: -1 left/top .. +1 right/bottom
    let ny = 2.0 * py / h - 1.0;
    if cam.ortho {
        let o = cam.pos + r * (nx * aspect * cam.ortho_size)
                       + u * (-ny * cam.ortho_size);
        return geometry::ray_new(o, f);
    }
    let th = tan(radians(cam.fov_deg) * 0.5);
    let dir = normalize(f + r * (nx * aspect * th) + u * (-ny * th));
    return geometry::ray_new(cam.pos, dir);
}

/// The pick under a WINDOW-space mouse position: (mx, my) mapped through
/// the viewport image's screen rect (the shell's vp_x..vp_h — draw_viewport
/// records it) to a viewport pixel, then screen_ray + pick_at. ENTITY_NONE
/// when the cursor is outside the image (or the image has no size) or
/// nothing is hit. The 1-frame-stale rect (events run before shell_frame)
/// is stable unless the user moves/resizes the window.
/// Example:
///     var entries: editor::PickEntry[>..] = [];
///     var cam = camera::Camera { .. };
///     var shell = editor::shell_new();
///     var mx: f64 = 10.0;
///     var my: f64 = 20.0;
///     let h = editor::pick_mouse(entries, cam, shell.vp_x as f64,
///                                shell.vp_y as f64, shell.vp_w as f64,
///                                shell.vp_h as f64, mx, my);
fn pick_mouse(entries: PickEntry[:], cam: camera::Camera,
              vp_x: f64, vp_y: f64, vp_w: f64, vp_h: f64,
              mx: f64, my: f64) -> u32 {
    if vp_w <= 0.0 || vp_h <= 0.0 { return scene::ENTITY_NONE; }
    let vx = mx - vp_x;
    let vy = my - vp_y;
    if vx < 0.0 || vy < 0.0 || vx >= vp_w || vy >= vp_h {
        return scene::ENTITY_NONE;
    }
    return pick_at(entries, screen_ray(cam, vx, vy, vp_w, vp_h));
}

/// Project a world point through a view·projection matrix (mul(proj,
/// view)) to viewport PIXELS (the inverse of screen_ray's mapping):
/// (px, py) in the viewport's pixel space, and whether the point is in
/// FRONT of the camera (perspective w > 0 — behind the camera the NDC
/// mirrors, so the caller treats false as off-screen). Used for the
/// gizmo handles' screen-space hit test (M6-T4).
/// Example:
///     var cam = camera::Camera { .. };
///     var vpm = camera::view_projection(cam, 16.0 / 9.0);
///     var tip = vec3<f64> { 1.0, 2.0, 3.0 };
///     var vp_w: f64 = 1280.0;
///     var vp_h: f64 = 720.0;
///     let px, py, front = editor::world_to_px(vpm, tip, vp_w, vp_h);
fn world_to_px(m: vec4<f64>[4], p: vec3<f64>,
               screen_w: f64, screen_h: f64) -> f64, f64, bool {
    let c = mul(m, vec4<f64> { p.x, p.y, p.z, 1.0 });
    if c.w <= 0.0 { return 0.0, 0.0, false; }
    let nx = c.x / c.w;
    let ny = c.y / c.w;
    return (nx + 1.0) * 0.5 * screen_w, (ny + 1.0) * 0.5 * screen_h, true;
}

// === Transform gizmo (M6-T4, R-EDIT-2) ====================================================
//
// The gizmo's drag math: pure functions of (start transform, pixel delta
// since grab) — the app snapshots the entity's transform at grab
// (gizmo_drag_begin) so a drag never accumulates drift, and applies the
// result with scene::transform_set per frame. Handles: axes 0..2 (x/y/z)
// and, for translate, the axis planes 3..5 (the squares between two axes,
// normals z/y/x); scale adds the center handle 6 (uniform). Snap
// increments quantize the result (0 = off). The drawing side (meshes +
// colors) lands below; the interaction side (handle hit test, mode keys)
// is the root's — world_to_px + gizmo_handle_pos give it the anchors.

const GIZMO_TRANSLATE: i32 = 0;
const GIZMO_ROTATE:    i32 = 1;
const GIZMO_SCALE:     i32 = 2;

// Handle IDs: 0..2 = the axes x/y/z (translate/scale: the moved/scaled
// axis; rotate: the rotation axis); 3..5 = translate's planes (XY/XZ/YZ —
// the plane's normal is z/y/x); 6 = scale's center (uniform).
const GIZMO_HANDLE_X:      i32 = 0;
const GIZMO_HANDLE_Y:      i32 = 1;
const GIZMO_HANDLE_Z:      i32 = 2;
const GIZMO_PLANE_XY:      i32 = 3; // normal +z
const GIZMO_PLANE_XZ:      i32 = 4; // normal +y (the floor plane)
const GIZMO_PLANE_YZ:      i32 = 5; // normal +x
const GIZMO_HANDLE_CENTER: i32 = 6;

const GIZMO_ROTATE_SENS: f64 = 0.01;   // radians per pixel of horizontal drag
const GIZMO_SCALE_SENS:  f64 = 0.005;  // scale factor per pixel of horizontal drag
const GIZMO_SIZE:        f64 = 1.0;    // the arms' reach (world units)
const GIZMO_PX_SCALE:    f64 = 0.01;   // translate: world units per pixel

// private: the gizmo's axis-direction helper.
/// The unit vector of an axis handle (0..2); anything else reads as +z
/// (the callers only pass valid handles).
fn gizmo_axis_vec(handle: i32) -> vec3<f64> {
    if handle == GIZMO_HANDLE_X { return vec3<f64> { 1.0, 0.0, 0.0 }; }
    if handle == GIZMO_HANDLE_Y { return vec3<f64> { 0.0, 1.0, 0.0 }; }
    return vec3<f64> { 0.0, 0.0, 1.0 };
}

// private: the gizmo's plane-normal helper.
/// The plane handle's normal (3..5): XY -> +z, XZ -> +y, YZ -> +x.
fn gizmo_plane_normal(handle: i32) -> vec3<f64> {
    if handle == GIZMO_PLANE_XY { return vec3<f64> { 0.0, 0.0, 1.0 }; }
    if handle == GIZMO_PLANE_XZ { return vec3<f64> { 0.0, 1.0, 0.0 }; }
    return vec3<f64> { 1.0, 0.0, 0.0 };
}

/// Quantize v to the incr grid (round-half-up via round()). incr <= 0
/// leaves v untouched (snap off).
/// Example:
///     editor::snap_value(1.23, 0.5); // 1.0
fn snap_value(v: f64, incr: f64) -> f64 {
    if incr <= 0.0 { return v; }
    return round(v / incr) * incr;
}

/// The translate drag's new position: `start`, the pixel delta `dpx`
/// (y down), the camera's basis, the handle, the snap increment and the
/// world-units-per-pixel `scale`. The raw screen motion maps to world
/// (right*dx - up*dy) * scale; an AXIS handle keeps only the component
/// along the axis (the perpendicular motion is ignored), a PLANE handle
/// removes the normal component (the motion stays in the plane). Snap
/// quantizes the moved component(s): the axis for axis handles, both
/// free coordinates for planes (the axis handles leave the other two
/// coordinates exactly at start).
/// Example:
///     var t = scene::Transform { .. };
///     var dpx = vec2<f64> { 1.0, 2.0 };
///     var cam = camera::Camera { .. };
///     let p = editor::gizmo_translate(t.pos, dpx, cam,
///                                     editor::GIZMO_HANDLE_X, 0.25,
///                                     editor::GIZMO_PX_SCALE);
fn gizmo_translate(start: vec3<f64>, dpx: vec2<f64>, cam: camera::Camera,
                   handle: i32, snap: f64, scale: f64) -> vec3<f64> {
    let f = camera::forward(cam);
    let r = camera::right(cam);
    let u = cross(r, f);
    let raw = (r * dpx.x - u * dpx.y) * scale;
    if handle <= GIZMO_HANDLE_Z {
        let a = gizmo_axis_vec(handle);
        var out = start + a * dot(raw, a);
        if handle == GIZMO_HANDLE_X {
            out.x = snap_value(out.x, snap);
        } else if handle == GIZMO_HANDLE_Y {
            out.y = snap_value(out.y, snap);
        } else {
            out.z = snap_value(out.z, snap);
        }
        return out;
    }
    let n = gizmo_plane_normal(handle);
    var out = start + (raw - n * dot(raw, n));
    if handle == GIZMO_PLANE_XY {
        out.x = snap_value(out.x, snap);
        out.y = snap_value(out.y, snap);
    } else if handle == GIZMO_PLANE_XZ {
        out.x = snap_value(out.x, snap);
        out.z = snap_value(out.z, snap);
    } else {
        out.y = snap_value(out.y, snap);
        out.z = snap_value(out.z, snap);
    }
    return out;
}

/// The rotate drag's new orientation: `start`, the pixel delta (only the
/// horizontal component feeds the angle), the rotation axis (handle
/// 0..2) and the snap in DEGREES (0 = off). angle = dx *
/// GIZMO_ROTATE_SENS radians, applied world-space (pre-multiplied: the
/// rotation lands in the parent/world frame, not the entity's local one).
/// Example:
///     var t = scene::Transform { .. };
///     var dpx = vec2<f64> { 1.0, 2.0 };
///     let q = editor::gizmo_rotate(t.rot, dpx, editor::GIZMO_HANDLE_Y,
///                                  15.0);
fn gizmo_rotate(start: quat<f64>, dpx: vec2<f64>, axis: i32,
                snap_deg: f64) -> quat<f64> {
    return rotate_angle(start, dpx.x * GIZMO_ROTATE_SENS, axis, snap_deg);
}

/// Rotate about a world axis by delta radians, optionally snapping in degrees.
/// Example:
///     var t = scene::Transform { .. };
///     let q = editor::rotate_angle(t.rot, 0.25, editor::GIZMO_HANDLE_Y, 15.0);
fn rotate_angle(start: quat<f64>, delta: f64, axis: i32, snap_deg: f64) -> quat<f64> {
    var angle = delta;
    if snap_deg > 0.0 {
        angle = radians(snap_value(degrees(angle), snap_deg));
    }
    return unit_rotation(mul(angle_axis(angle, gizmo_axis_vec(axis)), start));
}

/// The scale drag's new scale: `start`, the pixel delta (horizontal
/// component), the handle (0..2 = the axis, 6 = uniform center) and the
/// snap on the FACTOR (the app passes e.g. 0.1; 0 = off). factor = 1 +
/// dx * GIZMO_SCALE_SENS, clamped to >= 0.01 (a scale never crosses zero
/// or inverts); the axis handle scales only that component, the center
/// handle all three.
/// Example:
///     var t = scene::Transform { .. };
///     var dpx = vec2<f64> { 1.0, 2.0 };
///     let s = editor::gizmo_scale(t.scale, dpx, editor::GIZMO_HANDLE_Y,
///                                 0.1);
fn gizmo_scale(start: vec3<f64>, dpx: vec2<f64>, handle: i32,
               snap: f64) -> vec3<f64> {
    var factor = 1.0 + dpx.x * GIZMO_SCALE_SENS;
    if snap > 0.0 { factor = snap_value(factor, snap); }
    if factor < 0.01 { factor = 0.01; }
    if handle == GIZMO_HANDLE_CENTER {
        return vec3<f64> { start.x * factor, start.y * factor,
                           start.z * factor };
    }
    if handle == GIZMO_HANDLE_X {
        return vec3<f64> { start.x * factor, start.y, start.z };
    }
    if handle == GIZMO_HANDLE_Y {
        return vec3<f64> { start.x, start.y * factor, start.z };
    }
    return vec3<f64> { start.x, start.y, start.z * factor };
}

/// An in-progress gizmo drag: the grabbed handle, the entity's transform
/// at grab time (the drag's reference — gizmo_drag_apply is a pure
/// function of it + the pixel delta since grab) and the grab point.
/// gizmo_drag_begin snapshots; the app calls gizmo_drag_apply per
/// mouse-move frame; gizmo_drag_end clears.
struct GizmoDrag {
    active:      bool      = false,
    handle:      i32       = -1,
    start_pos:   vec3<f64> = vec3<f64> { 0.0, 0.0, 0.0 },
    start_rot:   quat<f64> = quat<f64> { 0.0, 0.0, 0.0, 1.0 },
    start_scale: vec3<f64> = vec3<f64> { 1.0, 1.0, 1.0 },
    grab_x:      f64       = 0.0,
    grab_y:      f64       = 0.0,
}

/// Snapshot the drag: `handle` grabbed at the mouse position (mx, my),
/// `t` the entity's transform at that moment. Idempotent (a second
/// begin re-snapshots).
/// Example:
///     var sel = editor::Selection { .. };
///     var t = scene::Transform { .. };
///     var mx: f64 = 10.0;
///     var my: f64 = 20.0;
///     editor::gizmo_drag_begin(sel.drag, t, editor::GIZMO_HANDLE_X, mx, my);
fn gizmo_drag_begin(d: GizmoDrag&, t: scene::Transform, handle: i32,
                    mx: f64, my: f64) {
    d.active = true;
    d.handle = handle;
    d.start_pos = t.pos;
    d.start_rot = t.rot;
    d.start_scale = t.scale;
    d.grab_x = mx;
    d.grab_y = my;
}

/// End the drag (the result stays applied — the app already wrote it
/// through transform_set; this only clears the state).
/// Example:
///     var sel = editor::Selection { .. };
///     editor::gizmo_drag_end(sel.drag);
fn gizmo_drag_end(d: GizmoDrag&) {
    d.active = false;
    d.handle = -1;
}

/// The transform the drag implies right now: `mode` picks the math
/// (translate/rotate/scale), `snap` the quantization (translate: world
/// units; rotate: degrees; scale: the factor), `px_scale` the translate's
/// world-units-per-pixel. The pixel delta runs from the grab point to
/// (mx, my). An inactive drag returns the start transform untouched.
/// The result's parent is ENTITY_NONE / dirty true — the app copies
/// pos/rot/scale onto the live transform and transform_sets it (the
/// parent/dirty bookkeeping stays the component's).
/// Example:
///     var sel = editor::Selection { .. };
///     var cam = camera::Camera { .. };
///     var mx: f64 = 10.0;
///     var my: f64 = 20.0;
///     let nt = editor::gizmo_drag_apply(sel.drag, sel.mode, cam, mx, my,
///                                       sel.snap, editor::GIZMO_PX_SCALE);
fn gizmo_drag_apply(d: GizmoDrag&, mode: i32, cam: camera::Camera,
                    mx: f64, my: f64, snap: f64,
                    px_scale: f64) -> scene::Transform {
    var t = scene::Transform { .. };
    t.pos = d.start_pos;
    t.rot = d.start_rot;
    t.scale = d.start_scale;
    if d.active {
        let dpx = vec2<f64> { mx - d.grab_x, my - d.grab_y };
        if mode == GIZMO_ROTATE {
            t.rot = gizmo_rotate(d.start_rot, dpx, d.handle, snap);
        } else if mode == GIZMO_SCALE {
            t.scale = gizmo_scale(d.start_scale, dpx, d.handle, snap);
        } else {
            t.pos = gizmo_translate(d.start_pos, dpx, cam, d.handle, snap,
                                    px_scale);
        }
    }
    t.dirty = true;
    return t;
}

/// The handle's anchor point (world space) — the app's screen-space hit
/// test: axes = the arm tip (center + axis*size); planes = the square's
/// middle (center + (free-axis sum)*0.625*size — the square spans
/// [0.25, 1.0] along the first free axis, so its middle sits at 0.625);
/// the center handle = the center. Project each with world_to_px and
/// take the nearest within a pixel threshold.
/// Example:
///     var center = vec3<f64> { 0.0, 0.0, 0.0 };
///     let tip = editor::gizmo_handle_pos(editor::GIZMO_HANDLE_X, center,
///                                        editor::GIZMO_SIZE);
fn gizmo_handle_pos(handle: i32, center: vec3<f64>, size: f64) -> vec3<f64> {
    if handle <= GIZMO_HANDLE_Z {
        return center + gizmo_axis_vec(handle) * size;
    }
    if handle == GIZMO_HANDLE_CENTER {
        return center;
    }
    // The planes: the two free axes' unit vectors summed, at 0.625*size.
    var off = vec3<f64> { 0.0, 0.0, 0.0 };
    if handle == GIZMO_PLANE_XY {
        off = vec3<f64> { 1.0, 1.0, 0.0 };
    } else if handle == GIZMO_PLANE_XZ {
        off = vec3<f64> { 1.0, 0.0, 1.0 };
    } else {
        off = vec3<f64> { 0.0, 1.0, 1.0 };
    }
    return center + off * (0.625 * size);
}

// === Gizmo & outline meshes (M6-T4, R-EDIT-2) ==============================================
//
// The gizmo/outline geometry: line-primitive meshes (render::DRAW_LINES
// draws each mesh's index list verbatim as line pairs — the grid's path)
// placed by translate(center)·scale(size) world matrices. Every handle's
// geometry is built in its FINAL orientation (no rotations in the draw
// path — each axis/plane/ring gets its own mesh):
//
//   axis[a]  — the unit arm along axis a (origin -> unit length);
//   ring[a]  — the unit circle in the plane normal to axis a (48
//              segments — the rotate handles);
//   plane[a] — the plane handle's square outline (a: 0 = XY, 1 = XZ,
//              2 = YZ; spans [0.25, 1.0] along the first free axis,
//              [-0.35, 0.35] along the second);
//   box      — the unit cube ±0.5 as 12 segments (the selection/hover
//              outline + the scale center handle).
//
// The colors are per-draw emissive materials (the grid's flat-debug-
// color path): one draw per handle, axis-colored (x red, y green, z
// blue). Handle hover highlighting is M6-T7+ — the axis colors carry
// the identification meanwhile.

/// The gizmo's meshes (axis/ring/plane per axis + the unit box). Build
/// with gizmo_meshes_new (create + wait happen there, the grid's
/// pattern); the meshes live for the process — destroy only at
/// teardown. A failed build leaves handles at 0 (error true) — the
/// caller checks before drawing (the grid_mesh.handle != 0 pattern).
struct GizmoMeshes {
    axis:  assets::GpuMesh[3],
    ring:  assets::GpuMesh[3],
    plane: assets::GpuMesh[3],
    box:   assets::GpuMesh,
}

// private: the gizmo mesh builder's vertex writer.
/// One gizmo-mesh vertex (the grid_vert pattern: pos + the normal's y —
/// the line draws' emissive path ignores normals, the format demands
/// the slot).
fn gizmo_vert(out: f32[>..]&, i: i64, x: f64, y: f64, z: f64) {
    let o = i * assets::MESH_VERTEX_FLOATS;
    out[o] = x as f32;
    out[o + 1] = y as f32;
    out[o + 2] = z as f32;
    out[o + 4] = 1.0; // the normal's y
}

// private: the gizmo meshes' upload path.
/// Upload + fence one gizmo mesh (the grid's create+wait shape: the
/// async staging ring must fence before the first draw). A failed wait
/// destroys the mesh and returns the clean failed mesh.
fn gizmo_upload(device: u64, verts: f32[>..]&, nverts: i64,
                idx: u32[>..]&, nidx: i64) -> assets::GpuMesh {
    let m = assets::mesh_upload(device, verts, nverts, idx, nidx);
    if m.handle != 0 && !assets::mesh_wait(m) {
        assets::mesh_destroy(m);
        var empty:     f32[>..] = [];
        var empty_idx: u32[>..] = [];
        return assets::mesh_upload(device, empty, 0, empty_idx, 0);
    }
    return m;
}

// private: the gizmo mesh builder — the axis mesh.
/// The unit arm along axis `a` (0 = x, 1 = y, 2 = z): one segment,
/// origin -> unit length (the world scale stretches it to GIZMO_SIZE).
fn gizmo_build_axis(device: u64, a: i32) -> assets::GpuMesh {
    var end = vec3<f64> { 0.0, 0.0, 0.0 };
    if a == 0 { end.x = 1.0; }
    if a == 1 { end.y = 1.0; }
    if a == 2 { end.z = 1.0; }
    var verts: f32[>..] = [];
    verts.resize(2 * assets::MESH_VERTEX_FLOATS, 0.0);
    gizmo_vert(verts, 0, 0.0, 0.0, 0.0);
    gizmo_vert(verts, 1, end.x, end.y, end.z);
    var idx: u32[>..] = [];
    idx.resize(2, 0);
    idx[0] = 0;
    idx[1] = 1;
    return gizmo_upload(device, verts, 2, idx, 2);
}

const GIZMO_RING_SEGS: i64 = 48;

// An orbit turns about the object's own axis. Post-multiplication keeps
// that axis fixed even when the object already has a rotation.
/// Rotate about a local axis by delta radians, optionally snapping in degrees.
/// Example:
///     var t = scene::Transform { .. };
///     let q = editor::orbit_rotate(t.rot, 0.5, editor::GIZMO_HANDLE_X, 0.0);
fn orbit_rotate(start: quat<f64>, delta: f64, axis: i32, snap_deg: f64) -> quat<f64> {
    var angle = delta;
    if snap_deg > 0.0 { angle = radians(snap_value(degrees(angle), snap_deg)); }
    return unit_rotation(mul(start, angle_axis(angle, gizmo_axis_vec(axis))));
}

/// Project a local rotation guide at the pivot's depth. Using one depth
/// keeps opposite points centered even when the camera is close to the ring.
/// The radius follows the scaled box, with limits for tiny or huge objects.
/// Example:
///     var shell = editor::shell_new();
///     shell.vp_w = 1200.0; shell.vp_h = 900.0;
///     var cam = camera::camera_new();
///     let vp = camera::view_projection(cam, 4.0 / 3.0);
///     let world = compose(vec3<f64> { 0.0, 0.0, -8.0 },
///                         quat<f64> { 0.0, 0.0, 0.0, 1.0 },
///                         vec3<f64> { 1.0, 1.0, 1.0 });
///     let half = vec3<f64> { 0.5, 0.5, 0.5 };
///     let shown = editor::orbit_project(shell, vp, world, half, 2.0);
fn orbit_project(s: Shell&, vp: vec4<f64>[4], world: vec4<f64>[4],
                 half: vec3<f64>, density: f64) -> bool {
    if s.vp_w <= 0.0 || s.vp_h <= 0.0 { return false; }
    let pivot = mul(vp, world[3]);
    if pivot.w <= 0.0 { return false; }
    let cx = (1.0 + pivot.x / pivot.w) * 0.5;
    let cy = (1.0 + pivot.y / pivot.w) * 0.5;
    let ext = vec3<f64> { half.x * length(world[0]), half.y * length(world[1]),
                           half.z * length(world[2]) };
    // The length of the projection's vertical row is the focal scale.
    let focal = length(vec3<f64> { vp[0].y, vp[1].y, vp[2].y });
    var radius = 1.1 * length(ext) * focal * s.vp_h / (2.0 * pivot.w);
    if radius < 30.0 * density { radius = 30.0 * density; }
    if radius > 0.42 * s.vp_h { radius = 0.42 * s.vp_h; }
    if radius > 0.42 * s.vp_w { radius = 0.42 * s.vp_w; }
    for axis in 0..3 {
        let u = world[(axis + 1) % 3];
        let v = world[(axis + 2) % 3];
        if length_sq(u) < 1.0e-20 || length_sq(v) < 1.0e-20 { return false; }
        let du = mul(vp, normalize(u));
        let dv = mul(vp, normalize(v));
        for i in 0..GIZMO_RING_SEGS {
            let a = 2.0 * PI * i / GIZMO_RING_SEGS as f64;
            let delta = (du * cos(a) + dv * sin(a)) * (radius / focal);
            let k = 2 * (axis * GIZMO_RING_SEGS + i);
            s.orbit_points[k] = (cx + delta.x / s.vp_h) as f32;
            s.orbit_points[k+1] = (cy + delta.y / s.vp_h) as f32;
        }
    }
    return true;
}

// Use the exact polyline shown in the viewport for both picking and dragging.
/// Return pixel distance and angle in radians for the nearest point on a projected ring.
/// Example:
///     var shell = editor::shell_new();
///     let dist, angle = editor::orbit_nearest(shell, editor::GIZMO_HANDLE_Z,
///                                            100.0, 50.0);
fn orbit_nearest(s: Shell&, axis: i32, x: f64, y: f64) -> f64, f64 {
    var best = 1.0e30;
    var angle = 0.0;
    let base = 2 * axis * GIZMO_RING_SEGS;
    for i in 0..GIZMO_RING_SEGS {
        let j = base + 2 * i;
        let k = base + 2 * ((i + 1) % GIZMO_RING_SEGS);
        let ax = s.orbit_points[j] * s.vp_w;
        let ay = s.orbit_points[j+1] * s.vp_h;
        let dx = s.orbit_points[k] * s.vp_w - ax;
        let dy = s.orbit_points[k+1] * s.vp_h - ay;
        let len2 = dx * dx + dy * dy;
        if len2 <= 0.000001 { continue; }
        var t = ((x - ax) * dx + (y - ay) * dy) / len2;
        if t < 0.0 { t = 0.0; }
        if t > 1.0 { t = 1.0; }
        let rx = x - ax - t * dx;
        let ry = y - ay - t * dy;
        let d = rx * rx + ry * ry;
        if d < best {
            best = d;
            angle = (i + t) * 2.0 * PI / GIZMO_RING_SEGS;
        }
    }
    return sqrt(best), angle;
}

// private: the gizmo mesh builder — the ring mesh.
/// The unit circle in the plane normal to axis `a` (0 = YZ, 1 = XZ,
/// 2 = XY): GIZMO_RING_SEGS line segments (the rotate handles).
fn gizmo_build_ring(device: u64, a: i32) -> assets::GpuMesh {
    var verts: f32[>..] = [];
    verts.resize(GIZMO_RING_SEGS * assets::MESH_VERTEX_FLOATS, 0.0);
    var idx: u32[>..] = [];
    idx.resize(GIZMO_RING_SEGS * 2, 0);
    var s: i64 = 0;
    while s < GIZMO_RING_SEGS {
        let ang = 2.0 * PI * s / GIZMO_RING_SEGS as f64;
        let ca = cos(ang);
        let sa = sin(ang);
        var p = vec3<f64> { 0.0, 0.0, 0.0 };
        if a == 0 { p.y = ca; p.z = sa; } // YZ (normal x)
        if a == 1 { p.x = ca; p.z = sa; } // XZ (normal y)
        if a == 2 { p.x = ca; p.y = sa; } // XY (normal z)
        gizmo_vert(verts, s, p.x, p.y, p.z);
        idx[2 * s] = s as u32;
        idx[2 * s + 1] = ((s + 1) % GIZMO_RING_SEGS) as u32;
        s += 1;
    }
    return gizmo_upload(device, verts, GIZMO_RING_SEGS, idx,
                        GIZMO_RING_SEGS * 2);
}

// private: the gizmo mesh builder — the plane mesh.
/// The plane handle's square outline (`a`: 0 = XY, 1 = XZ, 2 = YZ):
/// [0.25, 1.0] along the first free axis, [-0.35, 0.35] along the
/// second — four segments.
fn gizmo_build_plane(device: u64, a: i32) -> assets::GpuMesh {
    var us:    f64[4]   = [0.25, 1.0, 1.0, 0.25];
    var vs:    f64[4]   = [-0.35, -0.35, 0.35, 0.35];
    var verts: f32[>..] = [];
    verts.resize(4 * assets::MESH_VERTEX_FLOATS, 0.0);
    var i: i64 = 0;
    while i < 4 {
        var p = vec3<f64> { 0.0, 0.0, 0.0 };
        if a == 0 { p.x = us[i]; p.y = vs[i]; } // XY
        if a == 1 { p.x = us[i]; p.z = vs[i]; } // XZ
        if a == 2 { p.y = us[i]; p.z = vs[i]; } // YZ
        gizmo_vert(verts, i, p.x, p.y, p.z);
        i += 1;
    }
    var idx: u32[>..] = [];
    idx.resize(8, 0);
    idx[0] = 0; idx[1] = 1; idx[2] = 1; idx[3] = 2;
    idx[4] = 2; idx[5] = 3; idx[6] = 3; idx[7] = 0;
    return gizmo_upload(device, verts, 4, idx, 8);
}

// private: the gizmo mesh builder — the box mesh.
/// The unit cube ±0.5 as 12 segments (24 vertices — no sharing; the
/// line mesh's simplicity over vertex economy): the selection/hover
/// outline + the scale center handle.
fn gizmo_build_box(device: u64) -> assets::GpuMesh {
    var corners: f64[24] = [
        -0.5, -0.5, -0.5, 0.5, -0.5, -0.5, 0.5, -0.5, 0.5,
        -0.5, -0.5, 0.5, -0.5, 0.5, -0.5, 0.5, 0.5, -0.5,
        0.5, 0.5, 0.5, -0.5, 0.5, 0.5,
    ];
    var edges: i64[24] = [
        0, 1, 1, 2, 2, 3, 3, 0,    // the y- face loop
        4, 5, 5, 6, 6, 7, 7, 4,    // the y+ face loop
        0, 4, 1, 5, 2, 6, 3, 7,    // the verticals
    ];
    var verts: f32[>..] = [];
    verts.resize(24 * assets::MESH_VERTEX_FLOATS, 0.0);
    var v: i64 = 0;
    var k: i64 = 0;
    while k < 12 {
        let ci = edges[2 * k];
        let cj = edges[2 * k + 1];
        gizmo_vert(verts, v, corners[3 * ci], corners[3 * ci + 1],
                   corners[3 * ci + 2]);
        gizmo_vert(verts, v + 1, corners[3 * cj], corners[3 * cj + 1],
                   corners[3 * cj + 2]);
        v += 2;
        k += 1;
    }
    var idx: u32[>..] = [];
    idx.resize(24, 0);
    k = 0;
    while k < 12 {
        idx[2 * k] = (2 * k) as u32;
        idx[2 * k + 1] = (2 * k + 1) as u32;
        k += 1;
    }
    return gizmo_upload(device, verts, 24, idx, 24);
}

/// Build the gizmo's meshes (create + wait per mesh — the grid's
/// pattern). A bad device or a failed upload leaves that handle at 0
/// (error true); the caller checks before drawing.
/// Example:
///     var d = render::init(false, "");
///     var gm = editor::gizmo_meshes_new(d.handle);
fn gizmo_meshes_new(device: u64) -> GizmoMeshes {
    return GizmoMeshes {
        axis: [gizmo_build_axis(device, 0), gizmo_build_axis(device, 1),
               gizmo_build_axis(device, 2)],
        ring: [gizmo_build_ring(device, 0), gizmo_build_ring(device, 1),
               gizmo_build_ring(device, 2)],
        plane: [gizmo_build_plane(device, 0), gizmo_build_plane(device, 1),
                gizmo_build_plane(device, 2)],
        box: gizmo_build_box(device),
    };
}

/// Destroy the gizmo's meshes (teardown only — the process-lifetime
/// meshes' precedent). A 0 handle is a clean no-op.
/// Example:
///     var d = render::init(false, "");
///     var gm = editor::gizmo_meshes_new(d.handle);
///     editor::gizmo_meshes_destroy(gm);
fn gizmo_meshes_destroy(g: GizmoMeshes&) {
    var i: i64 = 0;
    while i < 3 {
        if g.axis[i].handle != 0 { assets::mesh_destroy(g.axis[i]); }
        if g.ring[i].handle != 0 { assets::mesh_destroy(g.ring[i]); }
        if g.plane[i].handle != 0 { assets::mesh_destroy(g.plane[i]); }
        i += 1;
    }
    if g.box.handle != 0 { assets::mesh_destroy(g.box); }
}

// private: the gizmo color -> material helper.
/// A flat emissive material (the 05_game mat_color layout — the line
/// draws read it as a flat color; the grid's path).
fn gizmo_mat(r: f64, g: f64, b: f64) -> f32[16] {
    return [r as f32, g as f32, b as f32, 1.0,
            0.0, 1.0,
            0.0, 0.0,
            r as f32, g as f32, b as f32, 0.0,
            1.0, 1.0, 0.0, 0.0];
}

// private: the gizmo's x-axis color (red).
// The handle colors (the axis identification): x red, y green, z blue;
// the planes neutral; the selection outline orange, the hover gray; the
// scale center near-white.
fn gizmo_col_x() -> f32[16] { return gizmo_mat(1.00, 0.25, 0.25); }
// private: the gizmo's y-axis color (green).
fn gizmo_col_y() -> f32[16] { return gizmo_mat(0.30, 1.00, 0.40); }
// private: the gizmo's z-axis color (blue).
fn gizmo_col_z() -> f32[16] { return gizmo_mat(0.35, 0.55, 1.00); }
// private: the gizmo's plane-handle color.
fn gizmo_col_plane() -> f32[16] { return gizmo_mat(0.65, 0.65, 0.60); }
// private: the gizmo's selection-outline color.
fn gizmo_col_sel() -> f32[16] { return gizmo_mat(1.00, 0.75, 0.10); }
// private: the gizmo's hover color.
fn gizmo_col_hover() -> f32[16] { return gizmo_mat(0.50, 0.50, 0.55); }
// private: the gizmo's scale-center color.
fn gizmo_col_center() -> f32[16] { return gizmo_mat(0.85, 0.85, 0.85); }

// private: the gizmo draw's mat4 -> f32[16] converter.
/// Column-major f32[16] from the mat layout (the draw_mesh_ex world
/// matrix's shape — 05_game's mat4_f32).
fn mat4_f32(m: vec4<f64>[4]) -> f32[16] {
    return [m[0].x as f32, m[0].y as f32, m[0].z as f32, m[0].w as f32,
            m[1].x as f32, m[1].y as f32, m[1].z as f32, m[1].w as f32,
            m[2].x as f32, m[2].y as f32, m[2].z as f32, m[2].w as f32,
            m[3].x as f32, m[3].y as f32, m[3].z as f32, m[3].w as f32];
}

// private: the gizmo's world-matrix path.
/// The world matrix placing a unit-sized gizmo mesh at `center` scaled
/// to `size` (translate·scale — the meshes are built unit-sized in
/// their final orientation).
fn gizmo_world(center: vec3<f64>, size: f64) -> f32[16] {
    return mat4_f32(mul(translate(center),
                        scale(vec3<f64> { size, size, size })));
}

/// Draw the gizmo for the entity at `center`: the mode's handles as
/// line draws through the scene pipeline (the grid's path — DRAW_LINES +
/// the emissive material = a flat color), each handle's mesh placed by
/// its translate·scale world matrix. Translate: the 3 axis arms + the 3
/// plane squares; rotate: the 3 rings; scale: the 3 axis arms + the
/// center cube. `size` = the arms' reach (GIZMO_SIZE). The first draw
/// failure propagates (the caller FATALs, the grid's pattern); 0 = all
/// draws recorded.
/// Example:
///     var sc = render::Swapchain { .. };
///     var p_s = render::Pipeline { .. };
///     var gm = editor::gizmo_meshes_new(0);
///     var t = scene::Transform { .. };
///     var sel = editor::Selection { .. };
///     var frame48: f32[>..] = [];
///     var tex5: u64[>..] = [];
///     var samp5: u64[>..] = [];
///     var vlights: f32[>..] = [];
///     editor::gizmo_draw(sc, p_s, gm, t.pos, sel.mode, editor::GIZMO_SIZE,
///                        frame48, tex5, samp5, vlights);
fn gizmo_draw(sc: render::Swapchain&, p: render::Pipeline&, g: GizmoMeshes&,
              center:  vec3<f64>, mode: i32, size: f64,
              frame48: const f32[:], tex: const u64[:], samp: const u64[:],
              lights: const f32[:]) -> i32 {
    let w = gizmo_world(center, size);
    if mode == GIZMO_ROTATE {
        if render::draw_mesh_ex(sc, p, g.ring[0].handle, render::DRAW_LINES,
                      gizmo_col_x(), frame48, tex, samp, w,
                      lights) != 0 { return -1; }
        if render::draw_mesh_ex(sc, p, g.ring[1].handle, render::DRAW_LINES,
                      gizmo_col_y(), frame48, tex, samp, w,
                      lights) != 0 { return -2; }
        if render::draw_mesh_ex(sc, p, g.ring[2].handle, render::DRAW_LINES,
                      gizmo_col_z(), frame48, tex, samp, w,
                      lights) != 0 { return -3; }
        return 0;
    }
    if mode == GIZMO_SCALE {
        if render::draw_mesh_ex(sc, p, g.axis[0].handle, render::DRAW_LINES,
                      gizmo_col_x(), frame48, tex, samp, w,
                      lights) != 0 { return -4; }
        if render::draw_mesh_ex(sc, p, g.axis[1].handle, render::DRAW_LINES,
                      gizmo_col_y(), frame48, tex, samp, w,
                      lights) != 0 { return -5; }
        if render::draw_mesh_ex(sc, p, g.axis[2].handle, render::DRAW_LINES,
                      gizmo_col_z(), frame48, tex, samp, w,
                      lights) != 0 { return -6; }
        // The center cube lifts 4% (the outline's z-fight note: lines at
        // the exact surface depth flicker — a unit-size entity's box
        // surface would sit exactly on the cube's).
        let wc = gizmo_world(center, size * 1.04);
        if render::draw_mesh_ex(sc, p, g.box.handle, render::DRAW_LINES,
                      gizmo_col_center(), frame48, tex, samp, wc,
                      lights) != 0 { return -7; }
        return 0;
    }
    // GIZMO_TRANSLATE (and the default): the arms + the plane squares.
    if render::draw_mesh_ex(sc, p, g.axis[0].handle, render::DRAW_LINES,
                  gizmo_col_x(), frame48, tex, samp, w,
                  lights) != 0 { return -8; }
    if render::draw_mesh_ex(sc, p, g.axis[1].handle, render::DRAW_LINES,
                  gizmo_col_y(), frame48, tex, samp, w,
                  lights) != 0 { return -9; }
    if render::draw_mesh_ex(sc, p, g.axis[2].handle, render::DRAW_LINES,
                  gizmo_col_z(), frame48, tex, samp, w,
                  lights) != 0 { return -10; }
    if render::draw_mesh_ex(sc, p, g.plane[0].handle, render::DRAW_LINES,
                  gizmo_col_plane(), frame48, tex, samp, w,
                  lights) != 0 { return -11; }
    if render::draw_mesh_ex(sc, p, g.plane[1].handle, render::DRAW_LINES,
                  gizmo_col_plane(), frame48, tex, samp, w,
                  lights) != 0 { return -12; }
    if render::draw_mesh_ex(sc, p, g.plane[2].handle, render::DRAW_LINES,
                  gizmo_col_plane(), frame48, tex, samp, w,
                  lights) != 0 { return -13; }
    return 0;
}

/// The selection/hover outline: the entity's world AABB as a line box —
/// the unit box mesh centered on the AABB and scaled to its full size,
/// lifted 2% so the lines clear the surfaces they outline (the grid's
/// z-fight note: lines at the exact surface depth flicker). `sel` picks
/// the color (true: the selection orange; false: the hover gray). The
/// first draw failure propagates; 0 = recorded.
/// Example:
///     var sc = render::Swapchain { .. };
///     var p_s = render::Pipeline { .. };
///     var gm = editor::gizmo_meshes_new(0);
///     var entry = editor::PickEntry { .. };
///     var frame48: f32[>..] = [];
///     var tex5: u64[>..] = [];
///     var samp5: u64[>..] = [];
///     var vlights: f32[>..] = [];
///     editor::outline_draw(sc, p_s, gm.box.handle, entry.aabb, true,
///                           frame48, tex5, samp5, vlights);
fn outline_draw(sc: render::Swapchain&, p: render::Pipeline&,
                box_mesh: u64, aabb: geometry::AABB, sel: bool,
                frame48:  const f32[:], tex: const u64[:],
                samp: const u64[:], lights: const f32[:]) -> i32 {
    let c = geometry::aabb_center(aabb);
    let e = geometry::aabb_extents(aabb);
    let w = mat4_f32(mul(translate(c),
                         scale(vec3<f64> { e.x * 2.04, e.y * 2.04,
                                           e.z * 2.04 })));
    let m = if sel { gizmo_col_sel() } else { gizmo_col_hover() };
    return render::draw_mesh_ex(sc, p, box_mesh, render::DRAW_LINES, m,
                                frame48, tex, samp, w, lights);
}

// === Selection state (M6-T4, R-EDIT-2) =====================================================
//
// The editor's selection bundle: the selected entity (the gizmo's
// owner), the hovered entity (the cursor's pick under it, no click),
// the gizmo's mode + snap increment, and the in-progress drag. The root
// drives it (pick_mouse per frame for the hover; the click/drag events
// per the interaction below); the panels read it (M6-T5's hierarchy
// highlights the selection, M6-T6's inspector edits it).
//
// The interaction contract (the root's frame loop, cursor-free mode —
// the captured cursor is the navigation's):
//   - mouse move:  hover = pick_mouse(...)
//   - left press:  a gizmo handle within the pixel threshold of the
//                  cursor (gizmo_handle_pos + world_to_px) -> begin the
//                  drag; else the hovered entity -> select it; else
//                  deselect.
//   - drag frames: transform_set(entity, gizmo_drag_apply(...))
//   - left release: gizmo_drag_end.

/// The selection bundle (see above). selection_new starts clean (no
/// selection, translate mode, snap off, no drag).
struct Selection {
    entity: u32       = scene::ENTITY_NONE, // the selected entity (gizmo's owner)
    hover:  u32       = scene::ENTITY_NONE, // the hovered entity (cursor's pick)
    mode:   i32       = GIZMO_TRANSLATE,    // the gizmo's mode
    snap:   f64       = 0.0,                // the snap increment (0 = off)
    drag:   GizmoDrag = GizmoDrag { .. },
    // M6-T6 (R-EDIT-4's multi-select): the additional selections
    // (Ctrl+Click). The primary (`entity`) owns the gizmo + the
    // inspector's values; the extras narrow the inspector to the
    // SHARED components (insp_shared_mask). The struct's one
    // resizable field — it rides last.
    extra: u32[>..] = [],
}

/// A clean selection state.
/// Example:
///     var sel = editor::selection_new();
fn selection_new() -> Selection {
    return Selection { .. };
}

// === Selection multi-select (M6-T6, R-EDIT-4) =========================================
//
// The primary (`entity`) owns the gizmo + the inspector's displayed
// values; `extra` holds the Ctrl+Click additions. The panels' click
// paths route through sel_select/sel_toggle (the hierarchy rows read
// io.KeyCtrl; the viewport's click reads the event's mods) — the pure
// helpers below are the 208 test's surface.

/// The number of selected entities (the primary when set + the extras).
/// Example:
///     var sel = editor::Selection { .. };
///     editor::sel_count(sel);
fn sel_count(sel: Selection&) -> i64 {
    var n: i64 = 0;
    if sel.entity != scene::ENTITY_NONE { n = 1; }
    return n + sel.extra.len;
}

/// Plain click-select: `e` becomes the sole selection (the extras go).
/// Example:
///     var sel = editor::Selection { .. };
///     var e: u32 = 0;
///     editor::sel_select(sel, e);
fn sel_select(sel: Selection&, e: u32) {
    sel.entity = e;
    sel.extra.clear();
}

/// Ctrl+Click toggle: `e` joins or leaves the selection. Toggling the
/// primary off promotes the first extra (the gizmo keeps an owner while
/// anything is selected); toggling off a non-primary removes it.
/// Example:
///     var sel = editor::Selection { .. };
///     var e: u32 = 0;
///     editor::sel_toggle(sel, e);
fn sel_toggle(sel: Selection&, e: u32) {
    if e == sel.entity {
        sel.entity = scene::ENTITY_NONE;
        if sel.extra.len > 0 {
            sel.entity = sel.extra[0];
            sel_remove_at(sel, 0);
        }
        return;
    }
    var i: i64 = 0;
    while i < sel.extra.len {
        if sel.extra[i] == e {
            sel_remove_at(sel, i);
            return;
        }
        i += 1;
    }
    sel.extra.push(e);
}

// private: the selection list's removal primitive.
/// Removes the extra at `i` (the shift-down; the caller bounds-checks).
fn sel_remove_at(sel: Selection&, i: i64) {
    var j = i;
    while j < sel.extra.len - 1 {
        sel.extra[j] = sel.extra[j + 1];
        j += 1;
    }
    sel.extra.pop();
}

/// Is `e` selected (the primary or an extra)?
/// Example:
///     var sel = editor::Selection { .. };
///     var e: u32 = 0;
///     editor::sel_contains(sel, e);
fn sel_contains(sel: Selection&, e: u32) -> bool {
    if e == sel.entity { return true; }
    var i: i64 = 0;
    while i < sel.extra.len {
        if sel.extra[i] == e { return true; }
        i += 1;
    }
    return false;
}

/// Clears the selection (the primary + the extras; the hover is the
/// caller's — the delete paths clear it too).
/// Example:
///     var sel = editor::Selection { .. };
///     editor::sel_clear(sel);
fn sel_clear(sel: Selection&) {
    sel.entity = scene::ENTITY_NONE;
    sel.extra.clear();
}

/// The inspector's effective primary: `entity` when valid, else the
/// first valid extra (a stale primary — deleted behind the panel's
/// back — falls through instead of blanking the panel), else NONE.
/// Example:
///     var sel = editor::Selection { .. };
///     let e = editor::insp_primary(sel);
fn insp_primary(sel: Selection&) -> u32 {
    if scene::entity_valid(sel.entity) { return sel.entity; }
    var i: i64 = 0;
    while i < sel.extra.len {
        if scene::entity_valid(sel.extra[i]) { return sel.extra[i]; }
        i += 1;
    }
    return scene::ENTITY_NONE;
}

// === Hierarchy panel (M6-T5, R-EDIT-3) ================================================
//
// The scene tree: names + parent/child structure, create/delete/
// rename, drag-to-reparent (world-preserving per M5-T1), search/
// filter, and the visibility/lock toggles wired to the Editor
// component (scene::editor_*). The hier_* functions are the pure,
// imgui-free API 207_editor_hierarchy tests; draw_hierarchy +
// hier_row + draw_tree are the submission surface (the shell calls
// draw_hierarchy between begin(PANEL_HIERARCHY)/end).
//
// The panel owns no selection state: it reads and writes the root's
// Selection (click-select; create selects the new entity; delete
// clears the selection + hover).

const HIER_PAYLOAD: u8[:] = "HIER"; // the reparent drag's payload type

// private: the hierarchy search's case-fold helper.
/// Lowercase one ASCII byte (the filter's case folding — anything
/// outside A-Z passes through, so UTF-8 tails never break).
fn hier_tolower(b: u8) -> u8 {
    if b >= 65 && b <= 90 { return b + 32; }
    return b;
}

/// Case-insensitive substring: does `name` contain `filter`? The
/// empty filter matches everything (the panel shows the full tree).
/// Example:
///     editor::hier_match("Crate_01", "rat") == true;
fn hier_match(name: const u8[:], filter: const u8[:]) -> bool {
    if filter.len == 0 { return true; }
    if filter.len > name.len { return false; }
    var i: i64 = 0;
    var hit = false;
    while i + filter.len <= name.len && !hit {
        var j: i64 = 0;
        hit = true;
        while j < filter.len {
            if hier_tolower(name[i + j]) != hier_tolower(filter[j]) {
                hit = false;
            }
            j += 1;
        }
        i += 1;
    }
    return hit;
}

/// Copy `src` into the fixed buffer `buf` (clipped at buf.len - 1,
/// NUL-terminated — InputText's C-string contract).
/// Example:
///     var buf: u8[128] = [0; 128];
///     editor::hier_buf_load(buf, "child");
fn hier_buf_load(buf: u8[:], src: const u8[:]) {
    var n = src.len;
    if n > buf.len - 1 { n = buf.len - 1; }
    var i: i64 = 0;
    while i < n { buf[i] = src[i]; i += 1; }
    buf[n] = 0;
}

/// The fixed buffer's string length (up to the first NUL — InputText
/// NUL-terminates in place).
/// Example:
///     var buf: u8[128] = [0; 128];
///     let n = editor::hier_buf_len(buf);
fn hier_buf_len(buf: u8[:]) -> i64 {
    var n: i64 = 0;
    while n < buf.len && buf[n] != 0 { n += 1; }
    return n;
}

/// The row label: the entity's name, or "Entity" + the slot index
/// when unnamed — unique per entity, because TreeNodeEx hashes the
/// label for the open/close state (two rows sharing a label would
/// toggle together).
/// Example:
///     var e: u32 = 0;
///     let label = editor::hier_label(e);
fn hier_label(e: u32) -> u8[>..] {
    let n, ok = scene::name_get(e);
    if ok && n.len > 0 { return n; }
    var out: u8[>..] = [];
    let pre: const u8[:] = "Entity";
    for b in 0..pre.len { out.push(pre[b]); }
    let idx = scene::entity_index(e);
    if idx == 0 {
        out.push(48); // '0'
    } else {
        var digits: u8[>..] = [];
        var v = idx as i64;
        while v > 0 {
            digits.push(((v % 10) as u8) + 48);
            v = v / 10;
        }
        var k = digits.len - 1;
        while k >= 0 {
            out.push(digits[k]);
            k -= 1;
        }
    }
    return out;
}

/// Collect the panel's row list (appended to `out`; returns the
/// number appended). Empty filter: the full tree in DFS pre-order —
/// roots in slot order (entity_at's rank walk), children in the
/// cascade's list order (child_at). Non-empty filter: a flat list
/// (slot order) of every entity whose LABEL matches — search results
/// carry no tree structure (a collapsed parent can't hide a match).
/// Example:
///     var rows: u32[>..] = [];
///     editor::hier_collect("", rows);
fn hier_collect(filter: const u8[:], out: u32[>..]&) -> i64 {
    var start = out.len;
    let n = scene::entity_count();
    if filter.len > 0 {
        var i: u32 = 0;
        while i < n {
            let e = scene::entity_at(i);
            if e != scene::ENTITY_NONE {
                let lb = hier_label(e);
                if hier_match(lb, filter) { out.push(e); }
            }
            i += 1;
        }
        return out.len - start;
    }
    // Full tree — iterative DFS (DESIGN §11: no deep recursion on
    // data-driven trees): the explicit stack mirrors the walk.
    var st_e:   u32[>..] = [];
    var st_ci:  i64[>..] = [];
    var cursor: u32      = 0;
    while true {
        if st_e.len > 0 {
            let top = st_e.len - 1;
            if st_ci[top] >= scene::child_count(st_e[top]) {
                st_e.pop();
                st_ci.pop();
                continue;
            }
            let ch = scene::child_at(st_e[top], st_ci[top]);
            st_ci[top] += 1;
            if ch != scene::ENTITY_NONE {
                out.push(ch);
                st_e.push(ch);
                st_ci.push(0);
            }
            continue;
        }
        var found = false;
        while cursor < n {
            let e = scene::entity_at(cursor);
            cursor += 1;
            if e == scene::ENTITY_NONE { continue; }
            let t, tok = scene::transform_get(e);
            if tok && t.parent != scene::ENTITY_NONE { continue; }
            out.push(e);
            st_e.push(e);
            st_ci.push(0);
            found = true;
            break;
        }
        if !found { break; }
    }
    return out.len - start;
}

/// Create an entity for the panel's "+ Entity" button: a fresh entity
/// with the default Transform (a root) and the name "Entity" (rename
/// it in the field). ENTITY_NONE when the arena is full. The caller
/// selects the result.
/// Example:
///     let e = editor::hier_create();
fn hier_create() -> u32 {
    let e = scene::entity_new();
    if e == scene::ENTITY_NONE { return e; }
    scene::transform_set(e, scene::Transform { .. });
    scene::name_set(e, "Entity");
    play_mark_edit();
    return e;
}

/// Delete an entity (the panel's Delete button). False for an invalid
/// handle. The selection cleanup is the caller's — the shell clears
/// sel.entity/hover around it (the panel owns no selection state).
/// Example:
///     var sel = editor::Selection { .. };
///     if editor::hier_delete(sel.entity) {
///         sel.entity = scene::ENTITY_NONE;
///     }
fn hier_delete(e: u32) -> bool {
    let ok = scene::entity_delete(e);
    if ok { play_mark_edit(); }
    return ok;
}

/// Rename an entity (the panel's name field; truncates at NAME_MAX
/// like scene::name_set). ERR_NO_ENTITY on a stale handle.
/// Example:
///     var e: u32 = 0;
///     editor::hier_rename(e, "crate_stack");
fn hier_rename(e: u32, name: const u8[:]) -> i32 {
    let rc = scene::name_set(e, name);
    if rc == 0 { play_mark_edit(); }
    return rc;
}

/// The reparent drag's drop: `src` becomes a child of `target`,
/// world-preserving (M5-T1's keep_world — the dragged entity's world
/// transform survives the reparent). Rejects a missing handle
/// (ERR_NO_ENTITY), a drop on itself (ERR_BAD_ARG), and cycles —
/// dropping an ancestor onto its own descendant fails through
/// scene::set_parent's guard. 0 = reparented.
/// Example:
///     var dragged: u32 = 0;
///     var target: u32 = 0;
///     editor::hier_drop(dragged, target);
fn hier_drop(src: u32, target: u32) -> i32 {
    if src == scene::ENTITY_NONE || target == scene::ENTITY_NONE {
        return scene::ERR_NO_ENTITY;
    }
    if src == target { return scene::ERR_BAD_ARG; }
    let rc = scene::set_parent(src, target, true);
    if rc == 0 { play_mark_edit(); }
    return rc;
}

// private: the hierarchy tree's row builder.
/// Submit one row: the label (tinted — the selection gets an accent,
/// hidden entities go gray), click-to-select, the drag source (the
/// HIER payload), and the drop target (hier_drop on accept). `flat`
/// forces the leaf look (search results: no arrow, no id scope — the
/// flat walk submits no TreePops). Returns the node's open state —
/// in tree mode the caller pops the scope when the subtree is done
/// (LEAF rows push a scope too; the walk pops them uniformly).
fn hier_row(c: imgui::Context&, e: u32, sel: Selection&, flat: bool) -> i32 {
    let label = hier_label(e);
    let selected = sel.entity == e;
    let vis = scene::editor_visible(e);
    if selected {
        imgui::push_style_color(c, imgui::COL_TEXT, 0.35, 0.70, 1.00, 1.0);
    } else if !vis {
        imgui::push_style_color(c, imgui::COL_TEXT, 0.45, 0.45, 0.45, 1.0);
    }
    var flags: i32;
    if flat {
        flags = imgui::TREE_NODE_LEAF | imgui::TREE_NODE_NO_PUSH
              | imgui::TREE_NODE_SPAN_AVAIL;
    } else if scene::child_count(e) > 0 {
        flags = imgui::TREE_NODE_OPEN_ON_ARROW | imgui::TREE_NODE_SPAN_AVAIL
              | imgui::TREE_NODE_DEFAULT_OPEN;
    } else {
        flags = imgui::TREE_NODE_LEAF | imgui::TREE_NODE_SPAN_AVAIL;
    }
    let open = imgui::tree_node_ex(c, label, flags);
    if imgui::is_item_clicked(c) != 0 {
        // M6-T6: Ctrl+Click multi-selects (io.KeyCtrl — the feed
        // carries the mods snapshot); a plain click selects alone.
        if imgui::key_ctrl(c) != 0 {
            sel_toggle(sel, e);
        } else {
            sel_select(sel, e);
        }
    }
    if imgui::begin_drag_drop_source(c) != 0 {
        imgui::set_drag_payload(c, HIER_PAYLOAD, e); // u32 -> i64 implicit
        imgui::end_drag_drop_source(c);
    }
    if imgui::begin_drag_drop_target(c) != 0 {
        let src = imgui::accept_drag_payload(c, HIER_PAYLOAD);
        if src > 0 { hier_drop(src as u32, e); }
        imgui::end_drag_drop_target(c);
    }
    if selected || !vis { imgui::pop_style_color(c); }
    return open;
}

// private: the hierarchy's imgui tree draw.
/// The full tree, open-aware: an iterative walk (DESIGN §11) whose
/// stack mirrors ImGui's tree-id stack — every node submitted open
/// pushes an entry, and the entry's tree_pop lands when the subtree
/// is done (same frame, LIFO — ImGui's pairing rule). Roots come
/// from entity_at's rank walk (slot order).
fn draw_tree(c: imgui::Context&, sel: Selection&) {
    var st_e:   u32[>..] = [];
    var st_ci:  i64[>..] = [];
    var cursor: u32      = 0;
    let n = scene::entity_count();
    while true {
        if st_e.len > 0 {
            let top = st_e.len - 1;
            if st_ci[top] >= scene::child_count(st_e[top]) {
                imgui::tree_pop(c);
                st_e.pop();
                st_ci.pop();
                continue;
            }
            let ch = scene::child_at(st_e[top], st_ci[top]);
            st_ci[top] += 1;
            let open = hier_row(c, ch, sel, false);
            if open != 0 {
                st_e.push(ch);
                st_ci.push(0);
            }
            continue;
        }
        var found = false;
        while cursor < n {
            let e = scene::entity_at(cursor);
            cursor += 1;
            if e == scene::ENTITY_NONE { continue; }
            let t, tok = scene::transform_get(e);
            if tok && t.parent != scene::ENTITY_NONE { continue; }
            let open = hier_row(c, e, sel, false);
            if open != 0 {
                st_e.push(e);
                st_ci.push(0);
            }
            found = true;
            break;
        }
        if !found { break; }
    }
}

// private: the hierarchy panel.
/// The panel's content (the shell calls it between
/// begin(PANEL_HIERARCHY)/end): the toolbar — the filter field,
/// create/delete, the rename field, the visibility/lock toggles —
/// over the tree (or the flat search results). Mutates `sel`
/// (click-select; create selects the new entity; delete clears the
/// selection + hover).
fn draw_hierarchy(s: Shell&, c: imgui::Context&, sel: Selection&) {
    // The filter field (InputText edits the buffer in place).
    imgui::input_text(c, "Filter##hier", s.hier_filter);
    // The filter string (up to the NUL InputText maintains).
    var flt: u8[>..] = [];
    let flen = hier_buf_len(s.hier_filter);
    flt.resize(flen, 0);
    var z: i64 = 0;
    while z < flen { flt[z] = s.hier_filter[z]; z += 1; }

    imgui::separator(c);
    // Create / delete. Delete removes EVERY selected entity (the
    // primary + the extras — the multi-select's delete), then clears
    // the selection + hover.
    if imgui::button(c, "+ Entity") != 0 {
        let e = hier_create();
        if e != scene::ENTITY_NONE { sel_select(sel, e); }
    }
    if sel_count(sel) > 0 && imgui::button(c, "Delete") != 0 {
        if sel.entity != scene::ENTITY_NONE {
            hier_delete(sel.entity);
        }
        var i: i64 = 0;
        while i < sel.extra.len {
            hier_delete(sel.extra[i]);
            i += 1;
        }
        sel_clear(sel);
        sel.hover = scene::ENTITY_NONE;
    }
    // The rename field: loaded from the selection's name whenever the
    // selection changes (hier_rename_from tracks the load); edits
    // write through live.
    if s.hier_rename_from != sel.entity {
        s.hier_rename_from = sel.entity;
        // name_get's array is empty on a stale/unnamed entity — the
        // empty buffer IS the unnamed state.
        let nm, _ = scene::name_get(sel.entity);
        hier_buf_load(s.hier_name_buf, nm);
    }
    if sel.entity != scene::ENTITY_NONE {
        if imgui::input_text(c, "Name##hier", s.hier_name_buf) != 0 {
            let nlen = hier_buf_len(s.hier_name_buf);
            var nb: u8[>..] = [];
            nb.resize(nlen, 0);
            var q: i64 = 0;
            while q < nlen { nb[q] = s.hier_name_buf[q]; q += 1; }
            hier_rename(sel.entity, nb);
        }
        // The visibility/lock toggles (the Editor component — the
        // viewport draw skips invisible entities, the gizmo refuses
        // locked ones; both wired in the root).
        var vis: i32 = if scene::editor_visible(sel.entity) { 1 } else { 0 };
        if imgui::checkbox(c, "Visible", vis) != 0 {
            let rc = scene::editor_set_visible(sel.entity, vis != 0);
            if rc == 0 { play_mark_edit(); }
        }
        var lck: i32 = if scene::editor_locked(sel.entity) { 1 } else { 0 };
        if imgui::checkbox(c, "Locked", lck) != 0 {
            let rc = scene::editor_set_locked(sel.entity, lck != 0);
            if rc == 0 { play_mark_edit(); }
        }
    }
    imgui::separator(c);
    // The tree — or the flat search results.
    if flt.len == 0 {
        draw_tree(c, sel);
    } else {
        var rows: u32[>..] = [];
        hier_collect(flt, rows);
        var i: i64 = 0;
        while i < rows.len {
            hier_row(c, rows[i], sel, true);
            i += 1;
        }
    }
}

// === Inspector panel (M6-T6, R-EDIT-4) ================================================
//
// Typed widgets per component field of the selection — numbers with
// drag+clamp, vectors, quats, colors, enums, checkboxes, the asset
// pickers — with live apply through the scene setters. The pure
// surface the 208 test drives: insp_clamp, insp_asset_kind/
// insp_asset_matches/insp_asset_list, insp_shared_mask, the name
// helpers, and the insp_apply_* write-backs (the widget change path:
// ImGui edits the local, the section writes the component back through
// these — the clamp lives here, the tested one). The submission
// surface: draw_inspector + the insp_section_* functions (the shell
// calls draw_inspector between begin(PANEL_INSPECTOR)/end).
//
// Multi-select: the sections render for the SHARED components only
// (insp_shared_mask over the primary + the extras); the values shown
// are the primary's (insp_primary — a stale primary falls through to
// the first valid extra). The gizmo stays single-entity (the primary).

// The asset picker's kind filter — the extension classification of the
// scene asset table (R-ENT-4's path+hash entries).
const INSP_ASSET_MESH: i32 = 0;  // .glb / .gltf
const INSP_ASSET_MAT:  i32 = 1;  // .mat
const INSP_ASSET_TEX:  i32 = 2;  // image files
const INSP_ASSET_ANIM: i32 = 3;  // animation SOURCES: the glTF files —
// clips live inside them (anim::clip_load), so ANIM shares MESH's
// extensions; M8's AnimationPlayer picker consumes the kind when the
// component lands.
const INSP_ASSET_OTHER: i32 = 4;

/// The small-positive floor the inspector's widgets clamp to —
/// degenerate/negative scale inverts faces and a non-positive light
/// range fails light_set (the scene stores any float; the editor
/// refuses).
const INSP_SCALE_MIN: f64 = 0.0001;
/// The "unbounded above" stand-in (DragScalar bounds both ends; a
/// 1e30 ceiling is unreachable in practice).
const INSP_NO_MAX: f64 = 1e30;
/// The drag fields' display/parse format.
const INSP_FMT: const u8[:] = "%.3f";

/// Clamps `v` into [lo, hi] (lo > hi: unchanged — the caller's bound
/// order is theirs).
/// Example:
///     editor::insp_clamp(-5.0, 0.0, 10.0); // 0.0
fn insp_clamp(v: f64, lo: f64, hi: f64) -> f64 {
    if lo > hi { return v; }
    if v < lo { return lo; }
    if v > hi { return hi; }
    return v;
}

/// Case-insensitive extension match: does `path` end in `.<ext>`?
/// (The dot must precede the extension — "noglob" is not a .glb.)
/// Example:
///     editor::insp_ext_is("models/a.GLB", "glb"); // true
fn insp_ext_is(path: const u8[:], ext: const u8[:]) -> bool {
    if ext.len == 0 || ext.len + 1 > path.len { return false; }
    if path[path.len - ext.len - 1] != 46 { return false; } // '.'
    var i: i64 = 0;
    while i < ext.len {
        if hier_tolower(path[path.len - ext.len + i]) != hier_tolower(ext[i]) {
            return false;
        }
        i += 1;
    }
    return true;
}

/// The asset kind by extension (INSP_ASSET_*; OTHER when none match).
/// Example:
///     editor::insp_asset_kind("mats/brick.mat"); // INSP_ASSET_MAT
fn insp_asset_kind(path: const u8[:]) -> i32 {
    if insp_ext_is(path, "glb") || insp_ext_is(path, "gltf") {
        return INSP_ASSET_MESH;
    }
    if insp_ext_is(path, "mat") { return INSP_ASSET_MAT; }
    if insp_ext_is(path, "png") || insp_ext_is(path, "jpg")
            || insp_ext_is(path, "jpeg") || insp_ext_is(path, "tga")
            || insp_ext_is(path, "bmp") {
        return INSP_ASSET_TEX;
    }
    return INSP_ASSET_OTHER;
}

/// Does `path` belong to the picker's `kind`? ANIM matches the glTF
/// files (the clip sources — see INSP_ASSET_ANIM); the rest compare
/// the extension classification.
/// Example:
///     editor::insp_asset_matches("sky.png", editor::INSP_ASSET_TEX);
fn insp_asset_matches(path: const u8[:], kind: i32) -> bool {
    if kind == INSP_ASSET_ANIM {
        return insp_ext_is(path, "glb") || insp_ext_is(path, "gltf");
    }
    return insp_asset_kind(path) == kind;
}

/// Appends the asset-table indices (1-based) whose path matches `kind`
/// (slot order; returns the number appended). The picker's list.
/// Example:
///     var idxs: u32[>..] = [];
///     editor::insp_asset_list(editor::INSP_ASSET_MESH, idxs);
fn insp_asset_list(kind: i32, out: u32[>..]&) -> i64 {
    let start = out.len;
    var i: u32 = 1;
    while i <= scene::asset_count() {
        let p = scene::asset_path(i);
        if insp_asset_matches(p, kind) { out.push(i); }
        i += 1;
    }
    return out.len - start;
}

/// The component bits the selection SHARES (present on the primary
/// AND every valid extra — a stale extra is skipped, not intersected;
/// the section renderer submits only these). 0 with no valid selection.
/// Example:
///     var sel = editor::Selection { .. };
///     let mask = editor::insp_shared_mask(sel);
fn insp_shared_mask(sel: Selection&) -> u32 {
    let e = insp_primary(sel);
    if e == scene::ENTITY_NONE { return 0; }
    var mask = scene::component_mask(e);
    var i: i64 = 0;
    while i < sel.extra.len {
        let x = sel.extra[i];
        if scene::entity_valid(x) { mask &= scene::component_mask(x); }
        i += 1;
    }
    return mask & scene::COMP_ALL;
}

/// Copies a fixed buffer's string (up to the first NUL) into a new
/// dynamic slice — the InputText buffer -> scene name handoff.
/// Example:
///     var s = editor::shell_new();
///     let name = editor::insp_buf_slice(s.insp_name_buf);
fn insp_buf_slice(buf: u8[:]) -> u8[>..] {
    var out: u8[>..] = [];
    let n = hier_buf_len(buf);
    out.resize(n, 0);
    var i: i64 = 0;
    while i < n { out[i] = buf[i]; i += 1; }
    return out;
}

/// The light kind's label (the combo preview + options).
/// Example:
///     let n = editor::insp_light_kind_name(0);
fn insp_light_kind_name(kind: i32) -> const u8[:] {
    if kind == scene::LIGHT_POINT { return "Point"; }
    if kind == scene::LIGHT_SPOT { return "Spot"; }
    return "Directional";
}

/// The RigidBody shape kind's label.
/// Example:
///     let n = editor::insp_shape_name(0);
fn insp_shape_name(shape: i32) -> const u8[:] {
    if shape == scene::SHAPE_SPHERE { return "Sphere"; }
    if shape == scene::SHAPE_CAPSULE { return "Capsule"; }
    return "Box";
}

/// The RigidBody motion type's label.
/// Example:
///     let n = editor::insp_motion_name(0);
fn insp_motion_name(motion: i32) -> const u8[:] {
    if motion == scene::MOTION_KINEMATIC { return "Kinematic"; }
    if motion == scene::MOTION_DYNAMIC { return "Dynamic"; }
    return "Static";
}

// --- The write-backs (the widget change path — the tested clamp lives here) -------------

// A zero quaternion has no orientation. Recover identity for old edits.
/// Normalize a rotation and substitute identity for a degenerate quaternion.
/// Example:
///     let q = editor::unit_rotation(quat<f64> { 0.0, 0.0, 0.0, 0.0 });
fn unit_rotation(q: quat<f64>) -> quat<f64> {
    if length_sq(q) > 1.0e-20 { return normalize(q); }
    return quat<f64> { 0.0, 0.0, 0.0, 1.0 };
}

/// Convert an orientation to the Inspector’s X, Y and Z angles in degrees.
/// Example:
///     let angles = editor::insp_rotation_degrees(editor::insp_rotation(0.0, 0.0, 45.0));
fn insp_rotation_degrees(q: quat<f64>) -> vec3<f64> {
    let a = euler_angles(unit_rotation(q));
    return vec3<f64> { degrees(a.x), degrees(a.y), degrees(a.z) };
}

/// Build a unit quaternion from Inspector X, Y and Z angles in degrees.
/// Example:
///     let q = editor::insp_rotation(0.0, 0.0, 45.0);
fn insp_rotation(x: f64, y: f64, z: f64) -> quat<f64> {
    return unit_rotation(from_euler(vec3<f64> { radians(x), radians(y), radians(z) }));
}

/// Transform write-back keeps rotation unit length and scale positive.
/// Example:
///     var e: u32 = 0;
///     var t = scene::Transform { .. };
///     editor::insp_apply_transform(e, t);
fn insp_apply_transform(e: u32, t: scene::Transform&) -> i32 {
    t.rot = unit_rotation(t.rot);
    t.scale.x = insp_clamp(t.scale.x, INSP_SCALE_MIN, INSP_NO_MAX);
    t.scale.y = insp_clamp(t.scale.y, INSP_SCALE_MIN, INSP_NO_MAX);
    t.scale.z = insp_clamp(t.scale.z, INSP_SCALE_MIN, INSP_NO_MAX);
    let rc = scene::transform_set(e, t);
    if rc == 0 { play_mark_edit(); }
    return rc;
}

/// Light write-back: intensity floors at 0; range floors at the
/// small-positive floor (light_set rejects a non-positive range for the
/// non-directional kinds — the floor keeps the write-back valid); the
/// spot cone half-angles clamp to [0, 90] degrees with the outer never
/// below the inner (light_set's ordering). The widget bounds mirror
/// these — the write path is the tested one.
/// Example:
///     var e: u32 = 0;
///     var lt = scene::Light { .. };
///     editor::insp_apply_light(e, lt);
fn insp_apply_light(e: u32, lt: scene::Light&) -> i32 {
    lt.intensity = insp_clamp(lt.intensity, 0.0, INSP_NO_MAX);
    lt.range = insp_clamp(lt.range, INSP_SCALE_MIN, INSP_NO_MAX);
    lt.inner_deg = insp_clamp(lt.inner_deg, 0.0, 90.0);
    lt.outer_deg = insp_clamp(lt.outer_deg, lt.inner_deg, 90.0);
    let rc = scene::light_set(e, lt);
    if rc == 0 { play_mark_edit(); }
    return rc;
}

/// RigidBody write-back. The < 0 sentinels (shape-derived mass, the
/// Jolt defaults, the derived layer) pass through untouched — the
/// widgets' floors (0) keep new negatives out, so a sentinel survives
/// a sibling field's edit; an edit OF the sentinel field replaces it
/// with the widget's value.
/// Example:
///     var e: u32 = 0;
///     var rb = scene::RigidBody { .. };
///     editor::insp_apply_rigid_body(e, rb);
fn insp_apply_rigid_body(e: u32, rb: scene::RigidBody&) -> i32 {
    let rc = scene::rigid_body_set(e, rb);
    if rc == 0 { play_mark_edit(); }
    return rc;
}

/// MeshRenderer write-back. mesh_renderer_set validates the indices
/// (0 or a live asset-table index — ERR_NO_ASSET otherwise; the
/// picker only offers live indices, so the guard is belt-and-
/// suspenders here).
/// Example:
///     var e: u32 = 0;
///     var mr = scene::MeshRenderer { .. };
///     editor::insp_apply_mesh_renderer(e, mr);
fn insp_apply_mesh_renderer(e: u32, mr: scene::MeshRenderer&) -> i32 {
    let rc = scene::mesh_renderer_set(e, mr);
    if rc == 0 { play_mark_edit(); }
    return rc;
}

// --- The widget sections --------------------------------------------------------------

/// The three-option enum combo (the light kind, the shape, the
/// motion): `preview` shows the current option's label; the options'
/// values are 0/1/2. Returns the (possibly new) value.
/// Example:
///     var c = imgui::Context { .. };
///     var lt = scene::Light { .. };
///     var prev = "Point";
///     let k = editor::insp_combo3(c, "Kind", lt.kind, "Directional", "Point", "Spot", prev);
fn insp_combo3(c: imgui::Context&, label: const u8[:], cur: i32,
               n0: const u8[:], n1: const u8[:], n2: const u8[:],
               preview: const u8[:]) -> i32 {
    var result = cur;
    if imgui::combo_begin(c, label, preview) == 1 {
        var s0: i32 = if cur == 0 { 1 } else { 0 };
        var s1: i32 = if cur == 1 { 1 } else { 0 };
        var s2: i32 = if cur == 2 { 1 } else { 0 };
        if imgui::selectable(c, n0, s0) != 0 { result = 0; }
        if imgui::selectable(c, n1, s1) != 0 { result = 1; }
        if imgui::selectable(c, n2, s2) != 0 { result = 2; }
        imgui::combo_end(c);
    }
    return result;
}

/// The asset picker (R-EDIT-4's pickers): the combo lists "(none)" +
/// every asset of `kind` (insp_asset_list); the preview shows the
/// current asset's path. Returns the (possibly new) 1-based index
/// (0 = none). The selection updates the caller's field — the section
/// writes it back through the apply helpers.
/// Example:
///     var c = imgui::Context { .. };
///     var mr = scene::MeshRenderer { .. };
///     mr.mesh = editor::insp_asset_picker(c, "Mesh", editor::INSP_ASSET_MESH, mr.mesh);
fn insp_asset_picker(c: imgui::Context&, label: const u8[:], kind: i32,
                     cur: u32) -> u32 {
    var prev: u8[256] = [0; 256];
    if cur != 0 {
        hier_buf_load(prev, scene::asset_path(cur));
    } else {
        hier_buf_load(prev, "(none)");
    }
    var result = cur;
    if imgui::combo_begin(c, label, prev) == 1 {
        var s0: i32 = if cur == 0 { 1 } else { 0 };
        if imgui::selectable(c, "(none)", s0) != 0 { result = 0; }
        var idxs: u32[>..] = [];
        insp_asset_list(kind, idxs);
        var i: i64 = 0;
        while i < idxs.len {
            let idx = idxs[i];
            var s: i32 = if cur == idx { 1 } else { 0 };
            if imgui::selectable(c, scene::asset_path(idx), s) != 0 {
                result = idx;
            }
            i += 1;
        }
        imgui::combo_end(c);
    }
    return result;
}

// private: the inspector's Transform section.
/// Transform: pos/rot/scale drags (pos/rot unbounded; scale floored
/// at INSP_SCALE_MIN) + the read-only parent (the hierarchy owns the
/// reparenting). Any widget change writes the whole component back
/// (insp_apply_transform — the scale clamp).
fn insp_section_transform(c: imgui::Context&, e: u32) {
    if imgui::collapsing_header(c, "Transform", imgui::TREE_NODE_DEFAULT_OPEN) == 0 { return; }
    var t, ok = scene::transform_get(e);
    if !ok { return; }
    var changed = false;
    var px = t.pos.x;
    var py = t.pos.y;
    var pz = t.pos.z;
    if imgui::drag_float(c, "Pos X", px, 1.0, 0.0, 0.0, INSP_FMT) != 0 { changed = true; }
    if imgui::drag_float(c, "Pos Y", py, 1.0, 0.0, 0.0, INSP_FMT) != 0 { changed = true; }
    if imgui::drag_float(c, "Pos Z", pz, 1.0, 0.0, 0.0, INSP_FMT) != 0 { changed = true; }
    // Only rebuild the quaternion on an angle edit. Position and scale
    // changes should not round-trip through Euler angles.
    var angles = insp_rotation_degrees(t.rot);
    var rotated = false;
    if imgui::drag_float(c, "Rot X", angles.x, 0.1, 0.0, 0.0, "%.2f deg") != 0 { rotated = true; }
    if imgui::drag_float(c, "Rot Y", angles.y, 0.1, 0.0, 0.0, "%.2f deg") != 0 { rotated = true; }
    if imgui::drag_float(c, "Rot Z", angles.z, 0.1, 0.0, 0.0, "%.2f deg") != 0 { rotated = true; }
    if rotated {
        t.rot = insp_rotation(angles.x, angles.y, angles.z);
        changed = true;
    }
    var sx = t.scale.x;
    var sy = t.scale.y;
    var sz = t.scale.z;
    if imgui::drag_float(c, "Scale X", sx, 1.0, INSP_SCALE_MIN, INSP_NO_MAX, INSP_FMT) != 0 { changed = true; }
    if imgui::drag_float(c, "Scale Y", sy, 1.0, INSP_SCALE_MIN, INSP_NO_MAX, INSP_FMT) != 0 { changed = true; }
    if imgui::drag_float(c, "Scale Z", sz, 1.0, INSP_SCALE_MIN, INSP_NO_MAX, INSP_FMT) != 0 { changed = true; }
    if t.parent != scene::ENTITY_NONE {
        let pn, pok = scene::name_get(t.parent);
        if pok && pn.len > 0 {
            var s: u8[>..] = [];
            format(s, "Parent: ", pn);
            imgui::text(c, s);
        }
    }
    if changed {
        t.pos = vec3<f64> { px, py, pz };
        t.scale = vec3<f64> { sx, sy, sz };
        insp_apply_transform(e, t);
    }
}

// private: the inspector's MeshRenderer section.
/// MeshRenderer: the mesh/material asset pickers + the shadow flags'
/// checkboxes (bit0 cast / bit1 receive).
fn insp_section_mesh(c: imgui::Context&, e: u32) {
    if imgui::collapsing_header(c, "Mesh Renderer", imgui::TREE_NODE_DEFAULT_OPEN) == 0 { return; }
    var mr, ok = scene::mesh_renderer_get(e);
    if !ok { return; }
    var changed = false;
    var mesh = insp_asset_picker(c, "Mesh", INSP_ASSET_MESH, mr.mesh);
    if mesh != mr.mesh { mr.mesh = mesh; changed = true; }
    // M6-T7's drag-to-assign: the browser's "ASSET" rows drop onto
    // the picker rows (payload row -> the listing -> import + assign;
    // the assignment writes the component, so the section's local
    // re-reads instead of re-applying below).
    if imgui::begin_drag_drop_target(c) != 0 {
        let row = imgui::accept_drag_payload(c, BROWSER_PAYLOAD);
        if row >= 0 {
            let p = browser_line_at(g_browser_files, row);
            if p.len > 0 && browser_assign_mesh(e, p) == 0 {
                let mr2, ok2 = scene::mesh_renderer_get(e);
                if ok2 { mr = mr2; }
                changed = false;
            }
        }
        imgui::end_drag_drop_target(c);
    }
    var mat = insp_asset_picker(c, "Material", INSP_ASSET_MAT, mr.material);
    if mat != mr.material { mr.material = mat; changed = true; }
    if imgui::begin_drag_drop_target(c) != 0 {
        let row = imgui::accept_drag_payload(c, BROWSER_PAYLOAD);
        if row >= 0 {
            let p = browser_line_at(g_browser_files, row);
            if p.len > 0 && browser_assign_mat(e, p) == 0 {
                let mr2, ok2 = scene::mesh_renderer_get(e);
                if ok2 { mr = mr2; }
                changed = false;
            }
        }
        imgui::end_drag_drop_target(c);
    }
    var cast: i32 = if (mr.flags & 1) != 0 { 1 } else { 0 };
    if imgui::checkbox(c, "Cast Shadows", cast) != 0 {
        if cast != 0 {
            if (mr.flags & 1) == 0 { mr.flags += 1; }
        } else {
            if (mr.flags & 1) != 0 { mr.flags -= 1; }
        }
        changed = true;
    }
    var recv: i32 = if (mr.flags & 2) != 0 { 1 } else { 0 };
    if imgui::checkbox(c, "Receive Shadows", recv) != 0 {
        if recv != 0 {
            if (mr.flags & 2) == 0 { mr.flags += 2; }
        } else {
            if (mr.flags & 2) != 0 { mr.flags -= 2; }
        }
        changed = true;
    }
    if changed { insp_apply_mesh_renderer(e, mr); }
}

// private: the inspector's Light section.
/// Light: the kind combo, the color editor, the intensity/range/
/// cone drags (bounded), the shadows checkbox.
fn insp_section_light(c: imgui::Context&, e: u32) {
    if imgui::collapsing_header(c, "Light", imgui::TREE_NODE_DEFAULT_OPEN) == 0 { return; }
    var lt, ok = scene::light_get(e);
    if !ok { return; }
    var changed = false;
    var prev: u8[64] = [0; 64];
    hier_buf_load(prev, insp_light_kind_name(lt.kind));
    var kind = insp_combo3(c, "Kind", lt.kind, "Directional", "Point",
                           "Spot", prev);
    if kind != lt.kind { lt.kind = kind; changed = true; }
    var col: f32[3] = [lt.color.x as f32, lt.color.y as f32,
                       lt.color.z as f32];
    if imgui::color_edit3(c, "Color", col) != 0 {
        lt.color = vec3<f64> { col[0], col[1], col[2] };
        changed = true;
    }
    var inten = lt.intensity;
    if imgui::drag_float(c, "Intensity", inten, 1.0, 0.0, INSP_NO_MAX, INSP_FMT) != 0 {
        lt.intensity = inten; changed = true;
    }
    var rng = lt.range;
    if imgui::drag_float(c, "Range", rng, 1.0, INSP_SCALE_MIN, INSP_NO_MAX,
                         INSP_FMT) != 0 {
        lt.range = rng; changed = true;
    }
    var inner = lt.inner_deg;
    if imgui::drag_float(c, "Inner Deg", inner, 1.0, 0.0, 90.0, INSP_FMT) != 0 {
        lt.inner_deg = inner; changed = true;
    }
    var outer = lt.outer_deg;
    if imgui::drag_float(c, "Outer Deg", outer, 1.0, 0.0, 90.0, INSP_FMT) != 0 {
        lt.outer_deg = outer; changed = true;
    }
    var shad: i32 = if lt.shadows { 1 } else { 0 };
    if imgui::checkbox(c, "Shadows", shad) != 0 {
        lt.shadows = shad != 0; changed = true;
    }
    if changed { insp_apply_light(e, lt); }
}

// private: the inspector's RigidBody section.
/// RigidBody: the shape/motion combos, the dims drags, the
/// mass/friction/restitution drags (floored at 0 — the < 0 sentinels
/// pass through, see insp_apply_rigid_body), the layer drag (any int;
/// < 0 = derive from the motion type).
fn insp_section_rbody(c: imgui::Context&, e: u32) {
    if imgui::collapsing_header(c, "Rigid Body", imgui::TREE_NODE_DEFAULT_OPEN) == 0 { return; }
    var rb, ok = scene::rigid_body_get(e);
    if !ok { return; }
    var changed = false;
    var prev: u8[64] = [0; 64];
    hier_buf_load(prev, insp_shape_name(rb.shape));
    var shape = insp_combo3(c, "Shape", rb.shape, "Box", "Sphere",
                            "Capsule", prev);
    if shape != rb.shape { rb.shape = shape; changed = true; }
    var dx = rb.dims.x;
    var dy = rb.dims.y;
    var dz = rb.dims.z;
    if imgui::drag_float(c, "Dims X", dx, 1.0, 0.0, INSP_NO_MAX, INSP_FMT) != 0 {
        rb.dims.x = dx; changed = true;
    }
    if imgui::drag_float(c, "Dims Y", dy, 1.0, 0.0, INSP_NO_MAX, INSP_FMT) != 0 {
        rb.dims.y = dy; changed = true;
    }
    if imgui::drag_float(c, "Dims Z", dz, 1.0, 0.0, INSP_NO_MAX, INSP_FMT) != 0 {
        rb.dims.z = dz; changed = true;
    }
    hier_buf_load(prev, insp_motion_name(rb.motion));
    var motion = insp_combo3(c, "Motion", rb.motion, "Static",
                             "Kinematic", "Dynamic", prev);
    if motion != rb.motion { rb.motion = motion; changed = true; }
    var mass = rb.mass;
    if imgui::drag_float(c, "Mass", mass, 1.0, 0.0, INSP_NO_MAX, INSP_FMT) != 0 {
        rb.mass = mass; changed = true;
    }
    var fric = rb.friction;
    if imgui::drag_float(c, "Friction", fric, 1.0, 0.0, INSP_NO_MAX, INSP_FMT) != 0 {
        rb.friction = fric; changed = true;
    }
    var rest = rb.restitution;
    if imgui::drag_float(c, "Restitution", rest, 1.0, 0.0, INSP_NO_MAX, INSP_FMT) != 0 {
        rb.restitution = rest; changed = true;
    }
    var layer = rb.layer;
    // (0, 0): DragScalar's no-bounds convention (v_min == v_max == 0).
    if imgui::drag_int(c, "Layer", layer, 1.0, 0, 0) != 0 {
        rb.layer = layer; changed = true;
    }
    if changed { insp_apply_rigid_body(e, rb); }
}

// private: the inspector's Name section.
/// Name (R-EDIT-4's inline Name): the InputText field — loaded from
/// the selection's name on selection change (its own buffer: the
/// hierarchy's rename field keeps its own), written through live
/// (name_set truncates at NAME_MAX).
fn insp_section_name(s: Shell&, c: imgui::Context&, e: u32) {
    if imgui::collapsing_header(c, "Name", imgui::TREE_NODE_DEFAULT_OPEN) == 0 { return; }
    if s.insp_name_from != e {
        s.insp_name_from = e;
        // name_get's array is empty on a stale/unnamed entity — the
        // empty buffer IS the unnamed state.
        let nm, _ = scene::name_get(e);
        hier_buf_load(s.insp_name_buf, nm);
    }
    if imgui::input_text(c, "Name##insp", s.insp_name_buf) != 0 {
        let rc = scene::name_set(e, insp_buf_slice(s.insp_name_buf));
        if rc == 0 { play_mark_edit(); }
    }
}

// private: the inspector's Editor section.
/// Editor: the visibility/lock toggles (the same component the
/// hierarchy's toolbar writes — both panels stay in sync through it).
fn insp_section_editor(c: imgui::Context&, e: u32) {
    if imgui::collapsing_header(c, "Editor", imgui::TREE_NODE_DEFAULT_OPEN) == 0 { return; }
    var vis: i32 = if scene::editor_visible(e) { 1 } else { 0 };
    if imgui::checkbox(c, "Visible", vis) != 0 {
        let rc = scene::editor_set_visible(e, vis != 0);
        if rc == 0 { play_mark_edit(); }
    }
    var lck: i32 = if scene::editor_locked(e) { 1 } else { 0 };
    if imgui::checkbox(c, "Locked", lck) != 0 {
        let rc = scene::editor_set_locked(e, lck != 0);
        if rc == 0 { play_mark_edit(); }
    }
}

// private: the inspector's Environment section.
/// Environment (the scene-level record — the inspector's texture
/// picker's home): the sky texture picker (TEX kind) + the intensity
/// drag + the cubemap checkbox. (The Euler rotation stays out: the
/// gizmo owns rotation editing; the fields remain reachable through
/// scene::environment_set.)
fn insp_section_environment(c: imgui::Context&) {
    if imgui::collapsing_header(c, "Environment", imgui::TREE_NODE_DEFAULT_OPEN) == 0 { return; }
    var env = scene::environment_get();
    var changed = false;
    var tex = insp_asset_picker(c, "Sky Texture", INSP_ASSET_TEX, env.tex);
    if tex != env.tex { env.tex = tex; changed = true; }
    // M6-T7's drag-to-assign (the sky slot — same re-read semantics
    // as the MeshRenderer's pickers).
    if imgui::begin_drag_drop_target(c) != 0 {
        let row = imgui::accept_drag_payload(c, BROWSER_PAYLOAD);
        if row >= 0 {
            let p = browser_line_at(g_browser_files, row);
            if p.len > 0 && browser_assign_env(p) == 0 {
                env = scene::environment_get();
                changed = false;
            }
        }
        imgui::end_drag_drop_target(c);
    }
    var inten = env.intensity as f64;
    if imgui::drag_float(c, "Intensity", inten, 1.0, 0.0, INSP_NO_MAX, INSP_FMT) != 0 {
        env.intensity = inten as f32; changed = true;
    }
    var cube: i32 = if env.cubemap { 1 } else { 0 };
    if imgui::checkbox(c, "Cubemap", cube) != 0 {
        env.cubemap = cube != 0; changed = true;
    }
    if changed {
        if scene::environment_set(env) == 0 { play_mark_edit(); }
    }
}

// === Inspector audio sections (M9-T6, R-AUDIO-2/3/5/12) =========================
//
// The editor's audio authoring surface. The source section is
// entity-scoped but NOT mask-gated: the binding is registry state
// (source_bind's entity key — R-AUDIO-2's ECS compatibility is the
// entity-keyed registry with generation validation, M9-T3), not a
// component bit, so there is no COMP_* to gate on — the section is
// always submitted for a selection and reads the binding honestly.
// Listener + material are scene-global (the insp_section_environment
// precedent). Widget labels carry section prefixes ("Src ", "Lis ",
// band names): ImGui keys drag state by label, and the transform
// section's "Pos X" can be live on the same entity.
//
// The write-backs are the tested surface (the insp_apply_* contract).
// The native side sanitizes the source state on write (gain < 0 -> 0,
// pitch <= 0 -> 1.0, outer_angle >= inner_angle, unknown modes -> 3D),
// so the editor adds no clamps the native side doesn't already apply
// — except the material's [0,1] bands (phonon's coefficients are
// normalized; the mesh_add path doesn't re-sanitize them).

/// Audio write-back: the Audio section's single apply point —
/// source_set + the play-mode edit mark (the insp_apply_* contract).
/// 0 = written; -1 = the source is gone (a registry sweep between the
/// section's read and this write — the entity died or the handle is
/// foreign). The readback after a write is the NATIVE-sanitized state
/// (source_get).
/// Example:
///     var e: u32 = 0;
///     var h: u64 = 0;
///     var st = audio::AudioSourceState { .. };
///     editor::insp_apply_audio(h, st);
fn insp_apply_audio(h: u64, st: audio::AudioSourceState&) -> i32 {
    if !audio::source_set(h, st) { return -1; }
    play_mark_edit();
    return 0;
}

/// Listener write-back: listener_set_transform + the play-mode edit
/// mark. 0 = written; -1 = dead listener handle. The section shows
/// pos/vel editable and the orientation READ-ONLY: a camera-driven
/// listener's basis is patched by the root each frame (R-AUDIO-3), and
/// a hand-typed non-orthonormal basis would corrupt the decode — the
/// placement editing R-AUDIO-12 asks for is the position/velocity.
/// Example:
///     var l: u64 = 0;
///     let p = vec3<f32> { 0.0, 0.0, 0.0 };
///     editor::insp_apply_listener(l, p, p, p, p);
fn insp_apply_listener(l: u64, pos: vec3<f32>, fwd: vec3<f32>,
                       up: vec3<f32>, vel: vec3<f32>) -> i32 {
    if !audio::listener_set_transform(l, pos, fwd, up, vel) { return -1; }
    play_mark_edit();
    return 0;
}

/// The acoustic material's [0,1] clamp — all seven bands (absorption
/// x3, scattering, transmission x3: phonon's normalized coefficients).
/// Pure: the section's widget bounds mirror it, this is the tested
/// path (the insp_clamp contract).
/// Example:
///     let m = editor::insp_audio_mat_clamp(audio::Material { .. });
fn insp_audio_mat_clamp(m: audio::Material) -> audio::Material {
    var r = m;
    r.absorption.x = insp_clamp(m.absorption.x, 0.0, 1.0) as f32;
    r.absorption.y = insp_clamp(m.absorption.y, 0.0, 1.0) as f32;
    r.absorption.z = insp_clamp(m.absorption.z, 0.0, 1.0) as f32;
    r.scattering = insp_clamp(m.scattering, 0.0, 1.0) as f32;
    r.transmission.x = insp_clamp(m.transmission.x, 0.0, 1.0) as f32;
    r.transmission.y = insp_clamp(m.transmission.y, 0.0, 1.0) as f32;
    r.transmission.z = insp_clamp(m.transmission.z, 0.0, 1.0) as f32;
    return r;
}

/// Audio-material write-back: clamp + the Shell field write + the
/// play-mode edit mark. 0 = written. The game applies the material by
/// rebuilding its audio meshes (phonon's meshes are immutable —
/// M9-T4): the editor authors insp_audio_mat, the game reads it
/// through audio::material_data at build time.
/// Example:
///     var s = editor::shell_new();
///     var m = audio::Material { .. };
///     editor::insp_apply_audio_mat(s, m);
fn insp_apply_audio_mat(s: Shell&, m: audio::Material&) -> i32 {
    s.insp_audio_mat = insp_audio_mat_clamp(m);
    play_mark_edit();
    return 0;
}

// private: the inspector's Audio section — the bound source's full
// R-AUDIO-2 surface (position, velocity, cone, distances, gain,
// pitch, mode, enabled), written through live.
fn insp_section_audio(s: Shell&, c: imgui::Context&, e: u32) {
    if imgui::collapsing_header(c, "Audio", imgui::TREE_NODE_DEFAULT_OPEN) == 0 { return; }
    let h = audio::source_for(e);
    if h == 0 {
        imgui::text(c, "no audio source bound");
        return;
    }
    var st = audio::source_get(h);
    var changed = false;
    // Position (world meters; (0, 0) = DragScalar's no-bounds).
    var px = st.pos.x as f64;
    var py = st.pos.y as f64;
    var pz = st.pos.z as f64;
    if imgui::drag_float(c, "Src Pos X", px, 1.0, 0.0, 0.0, INSP_FMT) != 0 {
        st.pos.x = px as f32; changed = true;
    }
    if imgui::drag_float(c, "Src Pos Y", py, 1.0, 0.0, 0.0, INSP_FMT) != 0 {
        st.pos.y = py as f32; changed = true;
    }
    if imgui::drag_float(c, "Src Pos Z", pz, 1.0, 0.0, 0.0, INSP_FMT) != 0 {
        st.pos.z = pz as f32; changed = true;
    }
    // Velocity (m/s — the source Doppler).
    var vx = st.vel.x as f64;
    var vy = st.vel.y as f64;
    var vz = st.vel.z as f64;
    if imgui::drag_float(c, "Src Vel X", vx, 1.0, 0.0, 0.0, INSP_FMT) != 0 {
        st.vel.x = vx as f32; changed = true;
    }
    if imgui::drag_float(c, "Src Vel Y", vy, 1.0, 0.0, 0.0, INSP_FMT) != 0 {
        st.vel.y = vy as f32; changed = true;
    }
    if imgui::drag_float(c, "Src Vel Z", vz, 1.0, 0.0, 0.0, INSP_FMT) != 0 {
        st.vel.z = vz as f32; changed = true;
    }
    // Cone axis (radians internally; a zero axis = omni — the native
    // convention).
    var fx = st.fwd.x as f64;
    var fy = st.fwd.y as f64;
    var fz = st.fwd.z as f64;
    if imgui::drag_float(c, "Src Cone X", fx, 1.0, 0.0, 0.0, INSP_FMT) != 0 {
        st.fwd.x = fx as f32; changed = true;
    }
    if imgui::drag_float(c, "Src Cone Y", fy, 1.0, 0.0, 0.0, INSP_FMT) != 0 {
        st.fwd.y = fy as f32; changed = true;
    }
    if imgui::drag_float(c, "Src Cone Z", fz, 1.0, 0.0, 0.0, INSP_FMT) != 0 {
        st.fwd.z = fz as f32; changed = true;
    }
    imgui::text(c, "zero cone axis = omni");
    // Cone angles (radians — the engine's unit; the write path keeps
    // outer >= inner natively).
    var inner = st.inner_angle as f64;
    if imgui::drag_float(c, "Src Inner Angle", inner, 0.5, 0.0, INSP_NO_MAX,
                         INSP_FMT) != 0 {
        st.inner_angle = inner as f32; changed = true;
    }
    var outer = st.outer_angle as f64;
    if imgui::drag_float(c, "Src Outer Angle", outer, 0.5, 0.0, INSP_NO_MAX,
                         INSP_FMT) != 0 {
        st.outer_angle = outer as f32; changed = true;
    }
    var og = st.outer_gain as f64;
    if imgui::drag_float(c, "Src Outer Gain", og, 0.5, 0.0, 1.0,
                         INSP_FMT) != 0 {
        st.outer_gain = og as f32; changed = true;
    }
    // Distances (meters; max 0 = attenuation off — the native rule).
    var mind = st.min_distance as f64;
    if imgui::drag_float(c, "Src Min Dist", mind, 1.0, 0.0, INSP_NO_MAX,
                         INSP_FMT) != 0 {
        st.min_distance = mind as f32; changed = true;
    }
    var maxd = st.max_distance as f64;
    if imgui::drag_float(c, "Src Max Dist", maxd, 1.0, 0.0, INSP_NO_MAX,
                         INSP_FMT) != 0 {
        st.max_distance = maxd as f32; changed = true;
    }
    imgui::text(c, "max dist 0 = attenuation off");
    // Gain + pitch (the native sanitize floors: gain < 0 -> 0,
    // pitch <= 0 -> 1.0; Doppler scales pitch on bound voices).
    var g = st.gain as f64;
    if imgui::drag_float(c, "Src Gain", g, 1.0, 0.0, INSP_NO_MAX,
                         INSP_FMT) != 0 {
        st.gain = g as f32; changed = true;
    }
    var pitch = st.pitch as f64;
    if imgui::drag_float(c, "Src Pitch", pitch, 1.0, 0.0, INSP_NO_MAX,
                         INSP_FMT) != 0 {
        st.pitch = pitch as f32; changed = true;
    }
    // Mode + enabled.
    var mode2d: i32 = if st.mode == audio::MODE_2D { 1 } else { 0 };
    if imgui::checkbox(c, "Src 2D Mode", mode2d) != 0 {
        st.mode = if mode2d != 0 { audio::MODE_2D } else { audio::MODE_3D };
        changed = true;
    }
    var en: i32 = if st.enabled { 1 } else { 0 };
    if imgui::checkbox(c, "Src Enabled", en) != 0 {
        st.enabled = en != 0; changed = true;
    }
    if changed { insp_apply_audio(h, st); }
}

// private: the inspector's Listener section (R-AUDIO-3/12): the
// active listener's placement (pos + vel editable; orientation
// read-only — see insp_apply_listener's contract).
fn insp_section_listener(s: Shell&, c: imgui::Context&) {
    if imgui::collapsing_header(c, "Listener", imgui::TREE_NODE_DEFAULT_OPEN) == 0 { return; }
    let l = audio::active_listener();
    if l == 0 {
        imgui::text(c, "no active listener");
        return;
    }
    let t = audio::listener_get_transform(l); // [pos, fwd, up, vel]
    var pos = t[0];
    var fwd = t[1];
    var up = t[2];
    var vel = t[3];
    var changed = false;
    var px = pos.x as f64;
    var py = pos.y as f64;
    var pz = pos.z as f64;
    if imgui::drag_float(c, "Lis Pos X", px, 1.0, 0.0, 0.0, INSP_FMT) != 0 {
        pos.x = px as f32; changed = true;
    }
    if imgui::drag_float(c, "Lis Pos Y", py, 1.0, 0.0, 0.0, INSP_FMT) != 0 {
        pos.y = py as f32; changed = true;
    }
    if imgui::drag_float(c, "Lis Pos Z", pz, 1.0, 0.0, 0.0, INSP_FMT) != 0 {
        pos.z = pz as f32; changed = true;
    }
    var vx = vel.x as f64;
    var vy = vel.y as f64;
    var vz = vel.z as f64;
    if imgui::drag_float(c, "Lis Vel X", vx, 1.0, 0.0, 0.0, INSP_FMT) != 0 {
        vel.x = vx as f32; changed = true;
    }
    if imgui::drag_float(c, "Lis Vel Y", vy, 1.0, 0.0, 0.0, INSP_FMT) != 0 {
        vel.y = vy as f32; changed = true;
    }
    if imgui::drag_float(c, "Lis Vel Z", vz, 1.0, 0.0, 0.0, INSP_FMT) != 0 {
        vel.z = vz as f32; changed = true;
    }
    // The orientation is NOT shown or edited: the root's camera
    // binding owns it (R-AUDIO-3), and a truncated basis display would
    // mislead (arbitrary yaw/pitch components). Placement is the
    // position/velocity (insp_apply_listener's contract).
    if changed { insp_apply_listener(l, pos, fwd, up, vel); }
}

// private: the inspector's Audio Material section (R-AUDIO-5/12):
// the scene-global acoustic material the game's audio meshes are
// built from (the Shell field; the game applies by rebuilding —
// phonon's meshes are immutable, M9-T4).
fn insp_section_audio_material(s: Shell&, c: imgui::Context&) {
    if imgui::collapsing_header(c, "Audio Material", imgui::TREE_NODE_DEFAULT_OPEN) == 0 { return; }
    imgui::text(c, "scene-global — the game rebuilds meshes to apply");
    var m = s.insp_audio_mat;
    var changed = false;
    var ax = m.absorption.x as f64;
    if imgui::drag_float(c, "Absorb 500Hz", ax, 0.5, 0.0, 1.0, INSP_FMT) != 0 {
        m.absorption.x = ax as f32; changed = true;
    }
    var ay = m.absorption.y as f64;
    if imgui::drag_float(c, "Absorb 1kHz", ay, 0.5, 0.0, 1.0, INSP_FMT) != 0 {
        m.absorption.y = ay as f32; changed = true;
    }
    var az = m.absorption.z as f64;
    if imgui::drag_float(c, "Absorb 2kHz", az, 0.5, 0.0, 1.0, INSP_FMT) != 0 {
        m.absorption.z = az as f32; changed = true;
    }
    var sc = m.scattering as f64;
    if imgui::drag_float(c, "Scattering", sc, 0.5, 0.0, 1.0, INSP_FMT) != 0 {
        m.scattering = sc as f32; changed = true;
    }
    var tx = m.transmission.x as f64;
    if imgui::drag_float(c, "Transmit 500Hz", tx, 0.5, 0.0, 1.0, INSP_FMT) != 0 {
        m.transmission.x = tx as f32; changed = true;
    }
    var ty = m.transmission.y as f64;
    if imgui::drag_float(c, "Transmit 1kHz", ty, 0.5, 0.0, 1.0, INSP_FMT) != 0 {
        m.transmission.y = ty as f32; changed = true;
    }
    var tz = m.transmission.z as f64;
    if imgui::drag_float(c, "Transmit 2kHz", tz, 0.5, 0.0, 1.0, INSP_FMT) != 0 {
        m.transmission.z = tz as f32; changed = true;
    }
    if changed { insp_apply_audio_mat(s, m); }
}

// private: the inspector panel.
/// The panel's content (the shell calls it between
/// begin(PANEL_INSPECTOR)/end): the shared-component sections over
/// the selection (insp_shared_mask — multi-select narrows to what
/// every selected entity carries; the values are the primary's),
/// then the scene-level Environment section.
fn draw_inspector(s: Shell&, c: imgui::Context&, sel: Selection&) {
    let e = insp_primary(sel);
    if e == scene::ENTITY_NONE {
        imgui::text(c, "no selection");
        imgui::separator(c);
        insp_section_environment(c);
        insp_section_listener(s, c);
        insp_section_audio_material(s, c);
        return;
    }
    var hdr: u8[>..] = [];
    format(hdr, "entity ", str(e));
    imgui::text(c, hdr);
    let n = sel_count(sel);
    if n > 1 {
        var note: u8[>..] = [];
        format(note, str(n), " selected — shared components only");
        imgui::text(c, note);
    }
    let mask = insp_shared_mask(sel);
    if (mask & scene::COMP_TRANSFORM) != 0 { insp_section_transform(c, e); }
    if (mask & scene::COMP_MESH_RENDERER) != 0 { insp_section_mesh(c, e); }
    if (mask & scene::COMP_LIGHT) != 0 { insp_section_light(c, e); }
    if (mask & scene::COMP_RIGID_BODY) != 0 { insp_section_rbody(c, e); }
    if (mask & scene::COMP_NAME) != 0 { insp_section_name(s, c, e); }
    if (mask & scene::COMP_EDITOR) != 0 { insp_section_editor(c, e); }
    // M9-T6: the Audio section is not mask-gated — the binding is
    // registry state (source_bind's entity key), not a component bit.
    insp_section_audio(s, c, e);
    imgui::separator(c);
    insp_section_environment(c);
    insp_section_listener(s, c);
    insp_section_audio_material(s, c);
}

// === Asset browser (M6-T7, R-EDIT-5 + R-ASSET-6) =======================================
//
// The project asset tree + the re-import watch. Pure surface (the 209
// test drives): browser_collect (the file walk — an explicit-stack
// DFS over list_dir, bytewise-sorted, hidden names skipped, depth-
// capped; files-then-dirs per directory),
// browser_import (registry_load + the scene table + the watch cache),
// browser_poll (the mtime-poll: a changed mtime triggers the hash
// compare; a changed hash reloads the registry + refreshes the table —
// R-ASSET-6's "without restart"), browser_deps (the live-usage scan:
// which entities' MeshRenderer mesh/material slots + the environment's
// sky reference the path), browser_thumb (the CPU box-average
// downscale — the texture thumbnail's pixel work) and browser_assign_*
// (the drag-to-assign: import + set the slot).
//
// Deferred (GPU-only, untestable headless): the mesh turntable preview
// and the on-screen thumbnails — the shell carries no device handle
// yet; the offscreen pass exists (render::render_pass_create_offscreen)
// and browser_thumb produces the pixels. A follow-up task wires them.
//
// Submission: draw_browser (the toolbar — the root + filter fields —
// over the tree or the flat filter rows; every file row is the "ASSET"
// drag source carrying its g_browser_files line index). The
// inspector's picker rows are the drop targets (payload row -> path ->
// import + assign).

const BROWSER_PAYLOAD:     u8[:] = "ASSET"; // the drag payload type
const BROWSER_MAX_DEPTH:   i64   = 16;      // collect's recursion cap
const BROWSER_POLL_FRAMES: i64   = 30;      // the watch poll's cadence (~0.5s)

// The listing draw_browser rebuilt this frame — one path per line
// (DFS order, no trailing newline). The drag payload's row indices
// resolve against it; the inspector's drop targets read it one frame
// stale (the panels draw before the browser in draw_panels) — stable
// between directory changes.
var g_browser_files: u8[>..] = [];

// The re-import watch cache (the editor's, not the scene's: the scene
// table stores the hash, the watch stores the mtime + size it was last
// verified at). Entries are added by browser_import; browser_poll
// verifies them. (The AssetEntry pattern: bounded-view path + scalars
// — array elements may not be resizable.)
struct BrowserWatch {
    mtime: i64,
    size:  i64,
    idx:   u32,
    path:  u8[..256] = "",
}
var g_watch: BrowserWatch[>..] = [];

/// The effective browser root: the shell's field (NUL-truncated) or
/// the "assets" default when empty.
/// Example:
///     var s = editor::shell_new();
///     let root = editor::browser_root_of(s);
fn browser_root_of(s: Shell&) -> u8[:] {
    let n = hier_buf_len(s.browser_root);
    if n > 0 { return s.browser_root[0..n]; }
    return "assets";
}

/// Splits a newline-joined buffer into line views (the os::list_dir
/// format — no trailing empty line).
/// Example:
///     var src: u8[>..] = [];
///     format(src, "a\nbb");
///     var lines: u8[:][>..] = [];
///     editor::browser_split(src, lines);
fn browser_split(text: u8[:], out: u8[:][>..]&) {
    var start: i64 = 0;
    var i:     i64 = 0;
    while i <= text.len {
        if i == text.len || text[i] == 10 {
            if i > start { out.push(text[start..i]); }
            start = i + 1;
        }
        i += 1;
    }
}

/// The path's final segment (after the last '/'; the whole path when
/// none — an absolute path's basename).
/// Example:
///     let b = editor::browser_basename("a/b/c.glb");
fn browser_basename(path: const u8[:]) -> u8[:] {
    var i = path.len;
    while i > 0 {
        if path[i - 1] == 47 { return path[i..]; } // '/'
        i -= 1;
    }
    return path;
}

/// The number of lines in a newline-joined buffer (0 when empty).
/// Example:
///     let n = editor::browser_line_count("a\nbb\nccc");
fn browser_line_count(text: const u8[:]) -> i64 {
    if text.len == 0 { return 0; }
    var n: i64 = 1;
    for i in 0..text.len {
        if text[i] == 10 { n += 1; }
    }
    return n;
}

/// The nth line's view (no trailing '\n'; "" out of range).
/// Example:
///     let p = editor::browser_line_at(editor::g_browser_files, 0);
fn browser_line_at(text: const u8[:], n: i64) -> u8[:] {
    if n < 0 { return ""; }
    var start: i64 = 0;
    var line:  i64 = 0;
    var i:     i64 = 0;
    while i < text.len {
        if line == n {
            var end = i;
            while end < text.len && text[end] != 10 { end += 1; }
            return text[start..end];
        }
        if text[i] == 10 { line += 1; start = i + 1; }
        i += 1;
    }
    if line == n && start < text.len { return text[start..text.len]; }
    return "";
}

/// The line index of `path` in the joined buffer (-1 when absent) —
/// the drag payload's row. Linear (editor-scale listings).
/// Example:
///     var path = "assets/models";
///     let row = editor::browser_row_of(editor::g_browser_files, path);
fn browser_row_of(text: const u8[:], path: const u8[:]) -> i64 {
    var start: i64 = 0;
    var n:     i64 = 0;
    var i:     i64 = 0;
    while i <= text.len {
        if i == text.len || text[i] == 10 {
            if text[start..i] == path { return n; }
            start = i + 1;
            n += 1;
        }
        i += 1;
    }
    return -1;
}

/// Appends the files under `root` to `files` (one path per line),
/// hidden names ("." prefix) skipped, depth capped at
/// BROWSER_MAX_DEPTH (deeper dirs are not visited). Per directory the
/// order is files first, then subdirectories — each in list_dir's
/// bytewise-sorted order — depth-first (a subdir's whole listing
/// completes before the next sibling). Also fills `plan` with the
/// display walk: one line per node, "d<depth>:<path>" for a directory,
/// "f<depth>:<path>" for a file — the same order, so the file lines
/// map 1:1 onto `files` (the drag payload's rows). A missing or
/// unreadable root yields nothing. Returns the file count.
/// Example:
///     var listing: u8[>..] = [];
///     var plan: u8[>..] = [];
///     editor::browser_collect("assets", listing, plan);
fn browser_collect(root: const u8[:], files: u8[>..]&, plan: u8[>..]&) -> i64 {
    files.clear();
    plan.clear();
    // The iterative walk (the hierarchy's explicit-stack pattern —
    // §7.8 bars dynamic locals across a recursive call): parallel
    // stacks of dir paths (newline-joined) and depths; popping a dir
    // lists it, emits its node lines and pushes its subdirs (reversed,
    // so they pop in sorted order).
    var st_paths:  u8[>..]  = [];
    var st_depths: i64[>..] = [];
    format(st_paths, root);
    st_depths.push(0);
    var n: i64 = 0;
    while st_paths.len > 0 {
        let dp = st_depths[st_depths.len - 1];
        st_depths.pop();
        // The last line of st_paths (paths carry no '\n') — copied
        // out before the shrink (resize may reallocate the buffer).
        let e = st_paths.len;
        var s = e;
        while s > 0 && st_paths[s - 1] != 10 { s -= 1; }
        let dir: u8[>..] = [];
        format(dir, st_paths[s..e]);
        st_paths.resize(s);
        if s > 0 { st_paths.resize(s - 1); } // drop the separator
        var text: u8[>..] = [];
        if !list_dir(dir, text) { continue; }
        // The dir's node line (the display's tree chrome).
        if plan.len > 0 { format(plan, "\n"); }
        format(plan, "d", str(dp), ":", dir);
        var names: u8[:][>..] = [];
        browser_split(text, names);
        var subs: u8[>..] = []; // the dir's subdirs (joined), pushed reversed below
        var i:    i64     = 0;
        while i < names.len {
            let nm = names[i];
            // Hidden entries stay out: the listing is the project's
            // assets, not the filesystem dump.
            if nm.len > 0 && nm[0] != 46 {
                let full: u8[>..] = [];
                format(full, dir, "/", nm);
                if is_dir(full) {
                    if dp + 1 <= BROWSER_MAX_DEPTH {
                        if subs.len > 0 { format(subs, "\n"); }
                        format(subs, full);
                    }
                } else {
                    if files.len > 0 { format(files, "\n"); }
                    format(files, full);
                    if plan.len > 0 { format(plan, "\n"); }
                    format(plan, "f", str(dp + 1), ":", full);
                    n += 1;
                }
            }
            i += 1;
        }
        // Push the subdirs in reverse (list_dir's order is sorted;
        // LIFO pop must yield the first dir first).
        if subs.len > 0 {
            var sub_names: u8[:][>..] = [];
            browser_split(subs, sub_names);
            var j = sub_names.len - 1;
            while j >= 0 {
                if st_paths.len > 0 { st_paths.push(10); } // separator
                format(st_paths, sub_names[j]);
                st_depths.push(dp + 1);
                j -= 1;
            }
        }
    }
    return n;
}

/// The plan line's node flag ('d' = dir, 'f' = file; 0 when empty).
/// Example:
///     let f = editor::browser_plan_flag("d0:a/b");
fn browser_plan_flag(ln: u8[:]) -> u8 {
    if ln.len > 0 { return ln[0]; }
    return 0;
}

/// The plan line's depth (the digits between the flag and the first
/// ':').
/// Example:
///     let d = editor::browser_plan_depth("f12:x");
fn browser_plan_depth(ln: u8[:]) -> i64 {
    var d: i64 = 0;
    var j: i64 = 1;
    while j < ln.len && ln[j] != 58 {
        d = d * 10 + (ln[j] - 48);
        j += 1;
    }
    return d;
}

/// The plan line's path (everything after the first ':').
/// Example:
///     let p = editor::browser_plan_path("d0:a/b");
fn browser_plan_path(ln: u8[:]) -> u8[:] {
    var j: i64 = 1;
    while j < ln.len && ln[j] != 58 { j += 1; }
    if j < ln.len { return ln[j + 1..]; }
    return "";
}

// private: the browser's watch-list add.
/// Adds `path` to the watch cache (idempotent — an already-watched
/// path is left alone; browser_import calls it).
fn browser_watch_add(path: const u8[:], idx: u32) {
    var i: i64 = 0;
    while i < g_watch.len {
        if g_watch[i].path == path { return; }
        i += 1;
    }
    g_watch.push(BrowserWatch { mtime: assets::file_mtime(path),
                                size: assets::file_size(path),
                                idx: idx, path: path });
}

/// Imports `path` into the editor: the registry loads it (CPU decode —
/// the GPU upload rides the render side), the scene table gains the
/// (path, hash) entry, and the watch cache starts tracking it. Returns
/// the 1-based table index; 0 = load failed (unreadable / unsupported
/// extension / decode error — logged by the registry).
/// Example:
///     let idx = editor::browser_import("models/prop.glb");
fn browser_import(path: const u8[:]) -> u32 {
    if !assets::registry_load(path) { return 0; }
    let idx = scene::asset_add(path, assets::registry_hash(path));
    if idx != 0 { browser_watch_add(path, idx); }
    return idx;
}

/// The re-import poll (R-ASSET-6): every watched path's mtime + size
/// are stat'ed; a changed mtime or size triggers the content-hash
/// compare, and a changed hash reloads the registry (drop + re-read) +
/// refreshes the table's hash (scene::asset_hash_set). A touch without
/// a content change advances the watch only (the hash matched).
/// Deleted files stay watched (they reload if they reappear changed —
/// both stats read -1 then, and the m >= 0 guard holds them).
///
/// Why the size rides along (M7-T6, Windows sign-off): ReFS — the dev
/// drive — drops the mtime update on rapid successive overwrites (~50%
/// of writes in the 80_browser pattern; reproducible with plain Win32
/// writes, no engine code, and NTFS never does it). The size update is
/// synchronous, so a size-changing rewrite is always caught; a
/// same-size rewrite whose mtime update gets dropped is the one hole
/// left, and it closes on the next write (the frozen mtime is
/// per-write-event — the following write refreshes it).
///
/// The reload caveat: registry_unload destroys the entry only at
/// refcount 0 — when another owner (a running game) holds a reference,
/// the old doc survives the swap and the registry hash stays stale.
/// The poll then leaves the watch's mtime alone and retries on the
/// next pass (the table hash is only refreshed once the registry
/// actually serves the new bytes — no split-brain between the two).
/// Returns the number of assets reloaded.
/// Example:
///     editor::browser_poll();
fn browser_poll() -> i64 {
    var reloaded: i64 = 0;
    var i:        i64 = 0;
    while i < g_watch.len {
        let path = g_watch[i].path;
        let m = assets::file_mtime(path);
        let sz = assets::file_size(path);
        if m >= 0 && (m != g_watch[i].mtime || sz != g_watch[i].size) {
            let h, ok = assets::file_hash(path);
            if ok {
                if h == assets::registry_hash(path) {
                    // Touched, unchanged: the watch moves on.
                    g_watch[i].mtime = m;
                    g_watch[i].size = sz;
                } else {
                    // The bytes changed: reload + refresh the table.
                    assets::registry_unload(path);
                    if assets::registry_load(path)
                            && assets::registry_hash(path) == h {
                        scene::asset_hash_set(g_watch[i].idx, h);
                        g_watch[i].mtime = m;
                        g_watch[i].size = sz;
                        reloaded += 1;
                    }
                }
            }
        }
        i += 1;
    }
    return reloaded;
}

/// Drops every watch entry (the test's reset; the editor keeps its
/// watches for the process lifetime).
/// Example:
///     editor::browser_watch_clear();
fn browser_watch_clear() {
    g_watch.clear();
    g_browser_files.clear();
}

/// The dependency view (R-EDIT-5's "which scenes/materials use an
/// asset"): the live scene's usage of `path` — every entity whose
/// MeshRenderer mesh/material slot references it + the environment's
/// sky. Appends one "name (role)" line per use; returns the count.
/// (.mat sidecars arrive with M6-T8's material editor; glTF-embedded
/// images have no file paths to reference.)
/// Example:
///     var uses: u8[>..] = [];
///     editor::browser_deps("models/prop.glb", uses);
fn browser_deps(path: const u8[:], out: u8[>..]&) -> i64 {
    var n: i64 = 0;
    var i: u32 = 0;
    while i < scene::entity_count() {
        let e = scene::entity_at(i);
        let mr, mok = scene::mesh_renderer_get(e);
        if mok {
            if mr.mesh != 0 && scene::asset_path(mr.mesh) == path {
                let nm, _ = scene::name_get(e);
                if out.len > 0 { format(out, "\n"); }
                if nm.len > 0 { format(out, nm); }
                else { format(out, "entity ", str(e)); }
                format(out, " (mesh)");
                n += 1;
            }
            if mr.material != 0 && scene::asset_path(mr.material) == path {
                let nm, _ = scene::name_get(e);
                if out.len > 0 { format(out, "\n"); }
                if nm.len > 0 { format(out, nm); }
                else { format(out, "entity ", str(e)); }
                format(out, " (material)");
                n += 1;
            }
        }
        i += 1;
    }
    let env = scene::environment_get();
    if env.tex != 0 && scene::asset_path(env.tex) == path {
        if out.len > 0 { format(out, "\n"); }
        format(out, "environment (sky)");
        n += 1;
    }
    return n;
}

/// The texture thumbnail's pixel work (R-EDIT-5's texture preview):
/// box-average downscale of `w`x`h` RGBA8 `pixels` to `size`x`size`
/// (the output is RGBA8, row-major). Source rects tile the input
/// exactly (floor/ceil bounds); a source smaller than the destination
/// upscales by nearest sampling. The GPU upload + imgui::image display
//  ride with the viewport's device plumbing (deferred — see the section
//  header); this is the tested half.
/// Example:
///     var px: u8[>..] = [];
///     var iw: i64 = 64;
///     var ih: i64 = 64;
///     let thumb = editor::browser_thumb(px, iw, ih, 32);
fn browser_thumb(pixels: u8[:], w: i64, h: i64, size: i64) -> u8[>..] {
    var out: u8[>..] = [];
    out.resize(size * size * 4, 0);
    if w <= 0 || h <= 0 || size <= 0 || pixels.len < w * h * 4 {
        return out;
    }
    var ty: i64 = 0;
    while ty < size {
        var tx: i64 = 0;
        while tx < size {
            // The destination texel's source rect (the exact tiling:
            // every source pixel lands in exactly one texel).
            var x0 = (tx * w) / size;
            var x1 = ((tx + 1) * w + size - 1) / size; // ceil
            var y0 = (ty * h) / size;
            var y1 = ((ty + 1) * h + size - 1) / size;
            if x1 <= x0 { x1 = x0 + 1; if x1 > w { x1 = w; x0 = w - 1; } }
            if y1 <= y0 { y1 = y0 + 1; if y1 > h { y1 = h; y0 = h - 1; } }
            var sr: i64 = 0;
            var sg: i64 = 0;
            var sb: i64 = 0;
            var sa: i64 = 0;
            var sy = y0;
            while sy < y1 {
                var sx = x0;
                while sx < x1 {
                    let o = (sy * w + sx) * 4;
                    sr += pixels[o];
                    sg += pixels[o + 1];
                    sb += pixels[o + 2];
                    sa += pixels[o + 3];
                    sx += 1;
                }
                sy += 1;
            }
            let cnt = (x1 - x0) * (y1 - y0);
            let o = (ty * size + tx) * 4;
            out[o] = (sr / cnt) as u8;
            out[o + 1] = (sg / cnt) as u8;
            out[o + 2] = (sb / cnt) as u8;
            out[o + 3] = (sa / cnt) as u8;
            tx += 1;
        }
        ty += 1;
    }
    return out;
}

// --- The drag-to-assign (the import + set-slot helpers the drop
// targets and the tests drive) ------------------------------------------------

/// Imports `path` + assigns it to the entity's MeshRenderer mesh slot
/// (creating the component when absent). The table index; 0 = import
/// failed (ERR_NO_ASSET) or the setter rejected.
/// Example:
///     var e: u32 = 0;
///     editor::browser_assign_mesh(e, "models/prop.glb");
fn browser_assign_mesh(e: u32, path: const u8[:]) -> i32 {
    let idx = browser_import(path);
    if idx == 0 { return scene::ERR_NO_ASSET; }
    var mr, ok = scene::mesh_renderer_get(e);
    if !ok { mr = scene::MeshRenderer { .. }; }
    mr.mesh = idx;
    let rc = scene::mesh_renderer_set(e, mr);
    if rc == 0 { play_mark_edit(); }
    return rc;
}

/// Imports `path` + assigns it to the entity's MeshRenderer material
/// slot (same create-when-absent semantics).
/// Example:
///     var e: u32 = 0;
///     editor::browser_assign_mat(e, "mats/brick.mat");
fn browser_assign_mat(e: u32, path: const u8[:]) -> i32 {
    let idx = browser_import(path);
    if idx == 0 { return scene::ERR_NO_ASSET; }
    var mr, ok = scene::mesh_renderer_get(e);
    if !ok { mr = scene::MeshRenderer { .. }; }
    mr.material = idx;
    let rc = scene::mesh_renderer_set(e, mr);
    if rc == 0 { play_mark_edit(); }
    return rc;
}

/// Imports `path` + assigns it to the environment's sky texture.
/// Example:
///     editor::browser_assign_env("tex/sky.png");
fn browser_assign_env(path: const u8[:]) -> i32 {
    let idx = browser_import(path);
    if idx == 0 { return scene::ERR_NO_ASSET; }
    var env = scene::environment_get();
    env.tex = idx;
    let rc = scene::environment_set(env);
    if rc == 0 { play_mark_edit(); }
    return rc;
}

// --- The submission surface ---------------------------------------------------

// private: the browser tree's row builder.
/// One file row: the basename + the "ASSET" drag source (the payload
/// is the row's line index in g_browser_files — the inspector's drop
/// targets resolve it against the listing).
fn browser_row(c: imgui::Context&, path: const u8[:], row: i64) {
    imgui::text(c, browser_basename(path));
    if imgui::begin_drag_drop_source(c) != 0 {
        imgui::set_drag_payload(c, BROWSER_PAYLOAD, row);
        imgui::end_drag_drop_source(c);
    }
}

// private: the browser panel.
/// The panel's content (the shell calls it between
/// begin(PANEL_BROWSER)/end): the toolbar (the root + filter fields)
/// over the tree, or the flat filter rows (every file whose NAME
/// matches — hier_match's case-insensitive substring). Rebuilds
/// g_browser_files + the walk plan every frame (the drag payload's
/// rows resolve against g_browser_files; directory listings are
/// stable frame-to-frame, so the inspector's drop targets — drawn
/// before this panel — read a consistent one-frame-stale listing).
fn draw_browser(s: Shell&, c: imgui::Context&) {
    imgui::input_text(c, "Root##browser", s.browser_root);
    imgui::input_text(c, "Filter##browser", s.browser_filter);
    var plan: u8[>..] = [];
    browser_collect(browser_root_of(s), g_browser_files, plan);
    let filter = browser_trunc(s.browser_filter);
    if filter.len > 0 {
        // Flat rows: every file whose basename matches the filter.
        let nf = browser_line_count(g_browser_files);
        var n: i64 = 0;
        while n < nf {
            let p = browser_line_at(g_browser_files, n);
            if hier_match(browser_basename(p), filter) {
                browser_row(c, p, n);
            }
            n += 1;
        }
        return;
    }
    // The tree: walk the plan's lines, tracking how deep the open
    // nodes go (open_to). A node at depth d shows while open_to >= d;
    // opening a dir pushes open_to to d + 1, closing sets it to d.
    // ImGui's TreeNodeEx owns the open state (hashed against the ID
    // stack — same-name dirs in different parents stay distinct).
    let np = browser_line_count(plan);
    var open_to: i64 = 0;
    var i:       i64 = 0;
    while i < np {
        let ln = browser_line_at(plan, i);
        let d = browser_plan_depth(ln);
        while open_to > d { imgui::tree_pop(c); open_to -= 1; }
        let p = browser_plan_path(ln);
        if browser_plan_flag(ln) == 102 { // 'f'
            if open_to >= d {
                browser_row(c, p, browser_row_of(g_browser_files, p));
            }
        } else if open_to >= d {
            let open = imgui::tree_node_ex(c, browser_basename(p),
                                           imgui::TREE_NODE_DEFAULT_OPEN);
            if open != 0 { open_to = d + 1; } else { open_to = d; }
        }
        i += 1;
    }
    while open_to > 0 { imgui::tree_pop(c); open_to -= 1; }
}

// private: the browser's path-truncation helper.
/// The fixed buffer's NUL-truncated slice (browser_root_of/browser_trunc
/// share the hier_buf_len read).
fn browser_trunc(buf: u8[:]) -> u8[:] {
    let n = hier_buf_len(buf);
    if n > 0 { return buf[0..n]; }
    return "";
}

// === Material editor (M6-T8, R-EDIT-7 + R-ASSET-7) =================================
//
// The reflection-driven param UI + the live preview's CPU side. The
// param rows are generated from the spec functions below: one entry
// per reflected block field (the float indices ARE the Slang
// reflection's std140 offsets / 4 — assets::MAT_F_*, generated by
// tools/gen_reflection.py from shaders/reflection.json), and the kind
// picks the widget (ColorEdit3 / drag scalar / drag vec2 pair). Adding
// a field to the shader's material block + a spec entry lights it up
// in the panel with no other UI code.
//
// The preview: mat_preview_mesh_new builds the unit UV sphere; the
// root renders it with the edited material through its own offscreen
// chain (the viewport's pattern — viewport_gpu_new at the preview's
// size) and hands the LDR target back as Shell.mat_preview_tex. The
// panel shows it as an image; parameter edits land in this frame's UI
// and the preview shows them the next frame (the browser listing's
// one-frame-stale precedent). mat_preview_draw binds the pipeline's
// fallback textures: the .mat's slots carry glTF image indices
// (ADR-05's convention — indices into the source .glb's image table),
// not GPU handles, so mapping a slot to a live texture needs the
// registry's per-glb grouping (future work); the panel edits the
// indices as integers until then.
//
// The Save/Load pair writes/reads the .mat sidecar through the
// registry's file I/O (assets::mat_save_file's atomic write /
// mat_load_file); the unknown-key warnings (M6-T8) ride with the
// parser, so a file from a newer schema loads its known subset with a
// logged warning instead of failing.

/// mat_editor_save/load's result, recorded in Shell.mat_status.
const MAT_ST_NONE:   i32 = 0;
const MAT_ST_SAVED:  i32 = 1;
const MAT_ST_LOADED: i32 = 2;
const MAT_ST_FAIL:   i32 = -1;

/// The Save/Load path field's fallback (an empty field saves/loads
/// here — the browser root's fallback rule).
const MAT_PATH_DEFAULT: u8[:] = "assets/edited.mat";

/// The param widget kinds (MatParam.kind).
const MAT_PK_COLOR: i32 = 0;   // ColorEdit3 (the rgb; a 4th component
// rides untouched — base_color's alpha)
const MAT_PK_SCALAR: i32 = 1;  // drag scalar, clamped [lo, hi]
const MAT_PK_VEC2:   i32 = 2;  // two drag scalars, clamped [lo, hi]

/// The reflected block field count (mat_param's domain).
const MAT_PARAM_COUNT: i64 = 6;

/// One param row's spec: the widget kind, the float index into
/// Material.params (the reflection's std140 offset / 4 — the
/// assets::MAT_F_* constants), the component count, and the scalar
/// clamp range. The label comes from mat_param_name (a struct cannot
/// carry a view field — the label is a const slice).
struct MatParam {
    kind: i32,
    idx:  i64,
    n:    i64,
    lo:   f64,
    hi:   f64,
}

/// The i-th param row's spec (0..MAT_PARAM_COUNT — the std140 block's
/// fields in layout order). Out of range: a zeroed spec (n = 0 draws
/// nothing; the panel's loop stays in range).
/// Example:
///     let p = editor::mat_param(0); // Base Color: MAT_PK_COLOR @ 0
fn mat_param(i: i64) -> MatParam {
    if i == 0 {
        return MatParam { kind: MAT_PK_COLOR,
                          idx: assets::MAT_F_BASE_COLOR, n: 4,
                          lo: 0.0, hi: 1.0 };
    }
    if i == 1 {
        return MatParam { kind: MAT_PK_SCALAR,
                          idx: assets::MAT_F_METAL_ROUGH, n: 1,
                          lo: 0.0, hi: 1.0 };
    }
    if i == 2 {
        return MatParam { kind: MAT_PK_SCALAR,
                          idx: assets::MAT_F_METAL_ROUGH + 1, n: 1,
                          lo: 0.0, hi: 1.0 };
    }
    if i == 3 {
        return MatParam { kind: MAT_PK_COLOR,
                          idx: assets::MAT_F_EMISSIVE, n: 3,
                          lo: 0.0, hi: 1.0 };
    }
    if i == 4 {
        return MatParam { kind: MAT_PK_VEC2,
                          idx: assets::MAT_F_TILING, n: 2,
                          lo: 0.0, hi: 32.0 };
    }
    if i == 5 {
        return MatParam { kind: MAT_PK_VEC2,
                          idx: assets::MAT_F_OFFSET, n: 2,
                          lo: -8.0, hi: 8.0 };
    }
    return MatParam { kind: MAT_PK_SCALAR, idx: 0, n: 0,
                      lo: 0.0, hi: 0.0 };
}

/// The i-th param row's label (mat_param's domain).
/// Example:
///     editor::mat_param_name(0); // "Base Color"
fn mat_param_name(i: i64) -> u8[:] {
    if i == 0 { return "Base Color"; }
    if i == 1 { return "Metallic"; }
    if i == 2 { return "Roughness"; }
    if i == 3 { return "Emissive"; }
    if i == 4 { return "Tiling"; }
    if i == 5 { return "Offset"; }
    return "";
}

/// The path field's effective value: the buffer's NUL-terminated text,
/// or MAT_PATH_DEFAULT when empty (the browser root's fallback rule).
/// Example:
///     var s = editor::shell_new();
///     let p = editor::mat_editor_path(s);
fn mat_editor_path(s: Shell&) -> u8[:] {
    let t = browser_trunc(s.mat_path_buf);
    if t.len > 0 { return t; }
    return MAT_PATH_DEFAULT;
}

/// Save the edited material to the path field's file (atomic write —
/// the registry's mat_save_file). MAT_ST_SAVED on success, MAT_ST_FAIL
/// + a logged reason otherwise; Shell.mat_status records the result
/// for the panel's status line.
/// Example:
///     var s = editor::shell_new();
///     if editor::mat_editor_save(s) == editor::MAT_ST_FAIL { }
fn mat_editor_save(s: Shell&) -> i32 {
    let path = mat_editor_path(s);
    let st = if assets::mat_save_file(path, s.mat) {
        MAT_ST_SAVED
    } else {
        MAT_ST_FAIL
    };
    s.mat_status = st;
    return st;
}

/// Load the path field's file into the edited material (the registry's
/// mat_load_file — strict parse, unknown keys warn and are ignored).
/// MAT_ST_LOADED on success (Shell.mat replaced by the file's
/// material), MAT_ST_FAIL + a logged reason otherwise.
/// Example:
///     var s = editor::shell_new();
///     if editor::mat_editor_load(s) == editor::MAT_ST_LOADED { }
fn mat_editor_load(s: Shell&) -> i32 {
    let path = mat_editor_path(s);
    let m, ok = assets::mat_load_file(path);
    if !ok {
        s.mat_status = MAT_ST_FAIL;
        return MAT_ST_FAIL;
    }
    s.mat = m;
    s.mat_status = MAT_ST_LOADED;
    return MAT_ST_LOADED;
}

/// The preview sphere's tessellation (stacks x slots — 97_pbr_sphere's
/// generator at preview resolution; the panel's image is at most 256px
/// across, so the faceting stays sub-pixel).
const MAT_PREVIEW_STACKS: i64 = 24;
const MAT_PREVIEW_SLOTS:  i64 = 32;

/// The preview's unit UV sphere in the engine's 48-byte interleaved
/// format {pos:3, nrm:3, tan:4, uv:2}: analytic normals, tangents
/// along +theta (handedness +1), UV in [0,1]^2 — 97_pbr_sphere's
/// generator. The upload is fenced before the return (the grid's
/// create+wait shape — the async staging ring must fence before the
/// first draw). A failed upload leaves the handle at 0; a failed wait
/// returns the empty mesh (the grid's clean-failure shape — a no-op
/// draw) — the preview shows nothing either way; the panels still run.
/// Destroy with assets::mesh_destroy.
/// Example:
///     var d = render::init(false, "");
///     var sphere = editor::mat_preview_mesh_new(d.handle);
fn mat_preview_mesh_new(device: u64) -> assets::GpuMesh {
    let vcount = (MAT_PREVIEW_STACKS + 1) * (MAT_PREVIEW_SLOTS + 1);
    var verts: f32[>..] = [];
    verts.resize(vcount * assets::MESH_VERTEX_FLOATS, 0.0);
    var si: i64 = 0;
    while si <= MAT_PREVIEW_STACKS {
        let phi = PI * si / MAT_PREVIEW_STACKS as f64;
        var sl: i64 = 0;
        while sl <= MAT_PREVIEW_SLOTS {
            let theta = 2.0 * PI * sl / MAT_PREVIEW_SLOTS as f64;
            let v = si * (MAT_PREVIEW_SLOTS + 1) + sl;
            let o = v * assets::MESH_VERTEX_FLOATS;
            let sp = sin(phi);
            let cp = cos(phi);
            let st = sin(theta);
            let ct = cos(theta);
            verts[o] = (sp * ct) as f32;
            verts[o + 1] = cp as f32;
            verts[o + 2] = (sp * st) as f32;
            verts[o + 3] = (sp * ct) as f32; // the unit normal
            verts[o + 4] = cp as f32;
            verts[o + 5] = (sp * st) as f32;
            verts[o + 6] = (-st) as f32; // tangent along +theta
            verts[o + 7] = 0.0;
            verts[o + 8] = ct as f32;
            verts[o + 9] = 1.0; // handedness
            // f64 division (i64/i64 would truncate).
            verts[o + 10] = ((sl as f64) / MAT_PREVIEW_SLOTS) as f32;
            verts[o + 11] = (1.0 - (si as f64) / MAT_PREVIEW_STACKS) as f32;
            sl += 1;
        }
        si += 1;
    }
    var idx: u32[>..] = [];
    idx.resize(MAT_PREVIEW_STACKS * MAT_PREVIEW_SLOTS * 6, 0);
    var k: i64 = 0;
    si = 0;
    while si < MAT_PREVIEW_STACKS {
        var sl: i64 = 0;
        while sl < MAT_PREVIEW_SLOTS {
            let v00 = si * (MAT_PREVIEW_SLOTS + 1) + sl;
            let v01 = v00 + 1;
            let v10 = v00 + (MAT_PREVIEW_SLOTS + 1);
            let v11 = v10 + 1;
            idx[k] = v00 as u32;     idx[k + 1] = v10 as u32;
            idx[k + 2] = v01 as u32; idx[k + 3] = v01 as u32;
            idx[k + 4] = v10 as u32; idx[k + 5] = v11 as u32;
            k += 6;
            sl += 1;
        }
        si += 1;
    }
    let m = assets::mesh_upload(device, verts, vcount, idx, idx.len);
    if m.handle != 0 && !assets::mesh_wait(m) {
        assets::mesh_destroy(m);
        var empty:     f32[>..] = [];
        var empty_idx: u32[>..] = [];
        return assets::mesh_upload(device, empty, 0, empty_idx, 0);
    }
    return m;
}

/// One preview draw: the sphere with the material's reflected block
/// through the mesh pipeline (the root's preview chain's scene pass).
/// The texture/sampler slots bind handle 0 — the pipeline's fallbacks
/// (white / flat normal; the .mat slots are glTF image indices, not
/// GPU handles — see the section header). draw_mesh's ERR_* propagate.
/// Example:
///     var sc = render::Swapchain { .. };
///     var pipe = render::Pipeline { .. };
///     var sphere = assets::GpuMesh { .. };
///     var s = editor::shell_new();
///     var frame: f32[>..] = [];
///     var world: f32[>..] = [];
///     var lights: f32[>..] = [];
///     editor::mat_preview_draw(sc, pipe, sphere.handle, s.mat,
///                              frame, world, lights);
fn mat_preview_draw(sc: render::Swapchain&, p: render::Pipeline&,
                    mesh:  u64, m: assets::Material&,
                    frame: const f32[:], world: const f32[:],
                    lights: const f32[:]) -> i32 {
    var tex5:  u64[>..] = [0, 0, 0, 0, 0];
    var samp5: u64[>..] = [0, 0, 0, 0, 0];
    return render::draw_mesh(sc, p, mesh, m.params, frame, tex5, samp5,
                             world, lights);
}

/// The Materials panel (M6-T8): the Save/Load row + status, the
/// generated param rows (mat_param/mat_param_name over the reflected
/// block), the texture slot indices, the variant selector, and the
/// preview image (when the root's preview chain handed back a
/// texture — Shell.mat_preview_tex; 0 skips the image, the CPU-only
/// mode). The widgets write Shell.mat in place — the root renders the
/// preview from it the next frame.
/// Example:
///     // draw_panels submits it inside begin(PANEL_MATERIALS).
fn draw_materials(s: Shell&, c: imgui::Context&) {
    // --- the path field + Save/Load ---------------------------------------
    imgui::input_text(c, "Path", s.mat_path_buf);
    if imgui::button(c, "Save") != 0 {
        mat_editor_save(s);
    }
    if imgui::button(c, "Load") != 0 {
        mat_editor_load(s);
    }
    if s.mat_status == MAT_ST_SAVED {
        imgui::text(c, "saved");
    } else if s.mat_status == MAT_ST_LOADED {
        imgui::text(c, "loaded");
    } else if s.mat_status == MAT_ST_FAIL {
        imgui::text(c, "save/load failed (see log)");
    }
    imgui::separator(c);
    // --- the generated param rows ------------------------------------------
    var i: i64 = 0;
    while i < MAT_PARAM_COUNT {
        let p = mat_param(i);
        let name = mat_param_name(i);
        if p.kind == MAT_PK_COLOR {
            // ColorEdit3 edits the rgb; a 4th component (base_color's
            // alpha) rides untouched.
            var col: f32[3] = [s.mat.params[p.idx],
                               s.mat.params[p.idx + 1],
                               s.mat.params[p.idx + 2]];
            if imgui::color_edit3(c, name, col) != 0 {
                s.mat.params[p.idx] = col[0];
                s.mat.params[p.idx + 1] = col[1];
                s.mat.params[p.idx + 2] = col[2];
            }
        } else if p.kind == MAT_PK_SCALAR {
            var v: f64 = s.mat.params[p.idx];
            if imgui::drag_float(c, name, v, 0.005, p.lo, p.hi,
                                 INSP_FMT) != 0 {
                s.mat.params[p.idx] = v as f32;
            }
        } else {
            // VEC2: two clamped drag scalars ("Tiling X" / "Y").
            var vx: f64     = s.mat.params[p.idx];
            var vy: f64     = s.mat.params[p.idx + 1];
            var lx: u8[>..] = [];
            format(lx, name, " X");
            var ly: u8[>..] = [];
            format(ly, name, " Y");
            if imgui::drag_float(c, lx, vx, 0.01, p.lo, p.hi,
                                 INSP_FMT) != 0 {
                s.mat.params[p.idx] = vx as f32;
            }
            if imgui::drag_float(c, ly, vy, 0.01, p.lo, p.hi,
                                 INSP_FMT) != 0 {
                s.mat.params[p.idx + 1] = vy as f32;
            }
        }
        i += 1;
    }
    imgui::separator(c);
    // --- the texture slots --------------------------------------------------
    // glTF image indices (ADR-05 — indices into the source .glb's
    // image table; -1 = slot empty). The mapping to live GPU textures
    // is future work (the section header); the panel edits the indices.
    imgui::text(c, "Textures (glTF image idx, -1 = none)");
    imgui::drag_int(c, "Base Color", s.mat.tex.base_color, 1.0, -1, 4095);
    imgui::drag_int(c, "Metal-Rough", s.mat.tex.metal_rough, 1.0, -1, 4095);
    imgui::drag_int(c, "Normal", s.mat.tex.normal, 1.0, -1, 4095);
    imgui::drag_int(c, "Occlusion", s.mat.tex.occlusion, 1.0, -1, 4095);
    imgui::drag_int(c, "Emissive", s.mat.tex.emissive, 1.0, -1, 4095);
    // --- the variant selector -------------------------------------------------
    // The shader permutations the reflection knows (material.slang
    // carries 'default' today — the list grows with the permutations).
    if imgui::combo_begin(c, "Variant", "default") == 1 {
        let cur: i32 = if s.mat.variant == 0 { 1 } else { 0 };
        if imgui::selectable(c, "default", cur) != 0 {
            s.mat.variant = 0;
        }
        imgui::combo_end(c);
    }
    // --- the preview image ----------------------------------------------------
    if s.mat_preview_tex != 0 {
        var sz = imgui::ContentSize { w: 0, h: 0 };
        if imgui::content_avail(c, sz) == imgui::ERR_OK && sz.w > 0.0 {
            // Square (the preview chain is square), capped at the
            // chain's native size — the image never upscales past it.
            var iw = sz.w;
            if iw > 256.0 { iw = 256.0; }
            imgui::image(c, s.mat_preview_tex, iw, iw);
        }
    }
}

// === Physics debug panel (M6-T10, R-EDIT-9/10 partial) =====================
//
// The panel's three surfaces (PLAN M6-T10):
//   - the debug-draw toggle: M4-T9's cvar (physics::debug_draw_set —
//     the same one 04_physics's F3 key flips); the root's viewport
//     scene pass calls physics::debug_draw every frame, which is a
//     no-op while the cvar is off (the golden path never sets it),
//   - the physics step-rate readout: the engine's fixed-step
//     accumulator's rate (DEFAULT_FIXED_STEP_HZ) + the last frame's
//     step count (last_fixed_steps — what the game block's tick took),
//   - the per-body inspector shortcut: every scene entity carrying a
//     RigidBody, one selectable row each (the label carries the shape);
//     a click selects the entity (the inspector + the gizmo follow —
//     sel_select's plain-click rule).
// The panel holds no state of its own: the cvar lives in physics, the
// body list reads the scene every frame (phys_body_list).

/// The scene's rigid-body entities in slot order — the Physics panel's
/// per-body list (the inspector-shortcut surface). Entities without a
/// RigidBody component are skipped; free slots never appear (the
/// scene's own validity gate).
/// Example:
///     let bodies = editor::phys_body_list();
fn phys_body_list() -> u32[>..] {
    var out: u32[>..] = [];
    var i:   i64      = 0;
    let n = scene::entity_count();
    while i < n {
        let e = scene::entity_at(i as u32);
        if e == scene::ENTITY_NONE { continue; }
        if scene::has_component(e, scene::COMP_RIGID_BODY) {
            out.push(e);
        }
        i += 1;
    }
    return out;
}

/// The Physics panel's content: the debug-draw toggle, the step-rate
/// readout, the per-body list. The debug checkbox's storage is a
/// frame-local mirror of the cvar (the checkbox edits an i32; the
/// write-back below pushes it — idempotent, and the cvar survives the
/// panel being hidden: the overlay stays as the user left it).
/// Example:
///     var c = imgui::Context { .. };
///     var sel = editor::Selection { .. };
///     editor::draw_physics(c, sel); // draw_panels routes it
fn draw_physics(c: imgui::Context&, sel: Selection&) {
    // --- the debug overlay's cvar (M4-T9's debug_draw) -------------------
    var dbg_on: i32 = 0;
    if physics::debug_draw_enabled() { dbg_on = 1; }
    imgui::checkbox(c, "Debug draw (shapes, contacts, constraints)",
                    dbg_on);
    physics::debug_draw_set(dbg_on != 0);
    // --- the step rate (the engine's fixed-step accumulator) -------------
    var hz = engine::DEFAULT_FIXED_STEP_HZ as i64;
    var rate: u8[>..] = [];
    format(rate, "Fixed step: 1/", str(hz), " s (", str(hz), " Hz)");
    imgui::text(c, rate);
    var steps: u8[>..] = [];
    format(steps, "Steps last frame: ", str(engine::last_fixed_steps() as i64));
    imgui::text(c, steps);
    imgui::separator(c);
    // --- the per-body list (the inspector shortcut) ----------------------
    imgui::text(c, "Bodies (click to inspect)");
    let bodies = phys_body_list();
    var i: i64 = 0;
    while i < bodies.len {
        let e = bodies[i];
        var rb, rok = scene::rigid_body_get(e);
        var label: u8[>..] = [];
        var nm, nok = scene::name_get(e);
        if rok && nok && nm.len > 0 {
            format(label, nm, " (", insp_shape_name(rb.shape), ")");
        } else {
            format(label, "entity ", str(e as i64), " (",
                          insp_shape_name(rb.shape), ")");
        }
        if imgui::selectable(c, label, if sel.entity == e { 1 } else { 0 })
                != 0 {
            sel_select(sel, e);
        }
        i += 1;
    }
}

// === The Stats panel (M6-T11, R-EDIT-10) ==================================
//
// The profiler overlay: the frame readouts (frame ms, GPU ms, draw
// calls, triangles) and the history graphs — the frame-time ring, the
// GPU-time ring and one ring per engine system (profiler's EMA
// histories). A floating window (the spec's "overlay window": not a
// dock node — ImGui's default placement until the user drags it; the
// ini remembers), hidden until --stats / the View menu shows it. The
// panel is stateless: the timers + rings live in profiler (the root
// brackets the systems and records once per frame); the panel just
// reads them every frame.

// private: the stats bar's system label.
/// The system-table index's name (profiler's fixed set, in order).
fn stats_sys_name(i: i64) -> const u8[:] {
    if i == 0 { return "scene"; }
    if i == 1 { return "render"; }
    if i == 2 { return "physics"; }
    if i == 3 { return "anim"; }
    if i == 4 { return "input"; }
    return "imgui";
}

// private: the stats bar's ms formatter.
/// A millisecond value as "12.34" (two decimals, truncating) — the
/// Stats panel's readout (Goose has no float formatting; this is the
/// overlay's own). Negative values carry a minus sign.
fn stats_fmt_ms(v: f64) -> u8[>..] {
    var x = v;
    var neg = x < 0.0;
    if neg { x = -x; }
    let scaled = (x * 100.0) as i64; // the cast truncates the fraction
    let ip = scaled / 100;
    let fp = scaled % 100;
    var out: u8[>..] = [];
    if neg { out.append("-"); }
    format(out, str(ip), ".");
    if fp < 10 { out.append("0"); }
    format(out, str(fp));
    return out;
}

// private: the stats bar's f32 formatter.
/// A history ring as f32 (PlotLines' input; the rings are f64).
fn stats_f32(src: f64[:]) -> f32[>..] {
    var out: f32[>..] = [];
    var i:   i64      = 0;
    while i < src.len {
        out.push(src[i] as f32);
        i = i + 1;
    }
    return out;
}

/// The Stats panel's content: the readouts, then the frame-time and
/// GPU-time graphs, then the per-system breakdown (one EMA ms readout +
/// history graph per engine system). Every graph autoscales (the
/// shim's vmin >= vmax contract).
/// Example:
///     var c = imgui::Context { .. };
///     editor::draw_stats(c); // draw_panels routes it
fn draw_stats(c: imgui::Context&) {
    // --- the readouts ------------------------------------------------------
    var line: u8[>..] = [];
    format(line, "Frame: ", stats_fmt_ms(profiler::last_frame_ms()),
                  " ms");
    imgui::text(c, line);
    var gl: u8[>..] = [];
    if profiler::last_gpu_ms() < 0.0 {
        format(gl, "GPU: n/a");
    } else {
        format(gl, "GPU: ", stats_fmt_ms(profiler::last_gpu_ms()), " ms");
    }
    imgui::text(c, gl);
    var dl: u8[>..] = [];
    format(dl, "Draws: ", str(profiler::draws()),
                  "   Tris: ", str(profiler::tris()));
    imgui::text(c, dl);
    imgui::separator(c);
    // --- the frame-time + GPU-time graphs -----------------------------------
    imgui::text(c, "Frame time (ms)");
    var fr = stats_f32(profiler::history_frame());
    imgui::plot_lines(c, "frame", fr, 0.0, 0.0);
    imgui::text(c, "GPU time (ms)");
    var gr = stats_f32(profiler::history_gpu());
    imgui::plot_lines(c, "gpu", gr, 0.0, 0.0);
    imgui::separator(c);
    // --- the per-system breakdown (profiler's fixed table, in order) --------
    imgui::text(c, "Systems (EMA ms)");
    var i: i64 = 0;
    while i < profiler::NSYS {
        let nm = stats_sys_name(i);
        var row: u8[>..] = [];
        format(row, nm, "  ", stats_fmt_ms(profiler::ms(nm)), " ms");
        imgui::text(c, row);
        var ring = stats_f32(profiler::history_sys(nm));
        imgui::plot_lines(c, nm, ring, 0.0, 0.0);
        i = i + 1;
    }
}

// === The Console panel (M6-T12, R-EDIT-11) =================================
//
// The log console: a VIEW on the engine's capture ring (engine.goose's
// console section — every log_at/log_src_at/check message lands there,
// bounded). The toolbar carries the display filters (the min-level +
// category combos, the search box) and the actions (Clear empties the
// ring, Copy puts the visible rows on the system clipboard); the list
// is a scrollable child window of level-tinted rows — the source
// location as a second column where the entry carries one, failed
// checks tagged ASSERT in bright red. Follow (on by default) keeps new
// entries in view.
//
// The panel is stateless as to messages (the ring is the only store;
// the Shell holds the follow state + the search box's text). The
// filters write the engine's console state directly — tests exercise
// the same surface (console_passes et al) without drawing. The search
// box pushes its text to the engine on edits (InputText edits the
// buffer in place — the hier_filter pattern); a programmatic
// console_set_search filters without typing (the box's stale text is
// cosmetic).

// private: the console's level label.
/// The level filter's label ("Debug" shows everything captured — the
/// console's min level defaults to LOG_DEBUG).
fn console_level_label(level: i32) -> const u8[:] {
    if level <= engine::LOG_DEBUG { return "Debug"; }
    if level <= engine::LOG_INFO { return "Info"; }
    if level <= engine::LOG_WARN { return "Warn"; }
    return "Error";
}

// private: the console's category index.
/// The category filter's option index for a mask (0 = All; the three
/// known single-bit categories; an unknown mask reads as All — the
/// combo offers the engine's set, games' custom bits pass under All).
fn console_cat_index(mask: i64) -> i64 {
    if mask == engine::LOG_CAT_DEFAULT { return 1; }
    if mask == engine::LOG_CAT_GFX { return 2; }
    if mask == engine::LOG_CAT_PHYSICS { return 3; }
    return 0;
}

// private: the console's category label.
/// The category filter's option label (the index's name).
fn console_cat_label(i: i64) -> const u8[:] {
    if i == 1 { return "Engine"; }
    if i == 2 { return "Gfx"; }
    if i == 3 { return "Physics"; }
    return "All";
}

/// The visible rows as clipboard text (Copy's payload): one
/// "LEVEL  category: message  [src]" line each, in ring order.
/// Example:
///     let t = editor::console_copy_text();
fn console_copy_text() -> u8[>..] {
    var out: u8[>..] = [];
    var i:   i64     = 0;
    while i < engine::console_count() {
        if engine::console_passes(i) {
            if engine::console_is_assert(i) {
                format(out, "ASSERT  ", engine::console_text(i));
            } else {
                format(out, engine::level_name(engine::console_level(i)),
                      "  ", engine::console_text(i));
            }
            var src = engine::console_src(i);
            if src.len > 0 { format(out, "  [", src, "]"); }
            out.append("\n");
        }
        i = i + 1;
    }
    return out;
}

/// The Console panel's content (draw_panels routes it): the toolbar
/// (filters + actions) over the scrollable entry list. See the section
/// header.
/// Example:
///     var s = editor::shell_new();
///     var c = imgui::Context { .. };
///     editor::draw_console(s, c);
fn draw_console(s: Shell&, c: imgui::Context&) {
    // --- the toolbar: level + category combos, the follow toggle --------
    let lvl = engine::console_min_level();
    if imgui::combo_begin(c, "Level##console", console_level_label(lvl)) == 1 {
        var l: i32 = engine::LOG_DEBUG;
        while l <= engine::LOG_ERROR {
            var sel0: i32 = if lvl == l { 1 } else { 0 };
            if imgui::selectable(c, console_level_label(l), sel0) != 0 {
                engine::console_set_min_level(l);
            }
            l = l + 1;
        }
        imgui::combo_end(c);
    }
    imgui::same_line(c, 0.0);
    let cat = engine::console_cat_mask();
    if imgui::combo_begin(c, "Cat##console",
                          console_cat_label(console_cat_index(cat))) == 1 {
        var k: i64 = 0;
        while k < 4 {
            var sel1: i32 = if console_cat_index(cat) == k { 1 } else { 0 };
            if imgui::selectable(c, console_cat_label(k), sel1) != 0 {
                if k == 1 { engine::console_set_cat_mask(engine::LOG_CAT_DEFAULT); }
                else if k == 2 { engine::console_set_cat_mask(engine::LOG_CAT_GFX); }
                else if k == 3 { engine::console_set_cat_mask(engine::LOG_CAT_PHYSICS); }
                else { engine::console_set_cat_mask(engine::LOG_CAT_ALL); }
            }
            k = k + 1;
        }
        imgui::combo_end(c);
    }
    imgui::same_line(c, 0.0);
    imgui::checkbox(c, "Follow", s.console_follow);

    // --- the search box + the actions ------------------------------------
    // The box edits s.console_search_buf in place; on an edit the text
    // (up to the NUL InputText maintains — the hier_filter pattern)
    // pushes to the engine's filter.
    if imgui::input_text(c, "Search##console", s.console_search_buf) != 0 {
        let n = hier_buf_len(s.console_search_buf);
        engine::console_set_search(s.console_search_buf[0..n]);
    }
    if imgui::button(c, "Clear") != 0 {
        engine::console_clear();
        s.console_last_count = 0;
    }
    imgui::same_line(c, 0.0);
    if imgui::button(c, "Copy") != 0 {
        imgui::set_clipboard(c, console_copy_text());
    }

    // --- the entry list (the scrollable child) ----------------------------
    imgui::separator(c);
    if imgui::begin_child(c, "##console_log", 0.0, 0.0) > 0 {
        var i: i64 = 0;
        var drew = false;
        while i < engine::console_count() {
            if engine::console_passes(i) {
                // The row tint (the dark style's palette): asserts burn
                // bright red, errors red, warnings amber, debug dimmed,
                // info neutral.
                var r: f32 = 0.80;
                var g: f32 = 0.80;
                var b: f32 = 0.80;
                let el = engine::console_level(i);
                if engine::console_is_assert(i) {
                    r = 1.00; g = 0.15; b = 0.15;
                } else if el <= engine::LOG_DEBUG {
                    r = 0.50; g = 0.50; b = 0.50;
                } else if el <= engine::LOG_INFO {
                    r = 0.80; g = 0.80; b = 0.80;
                } else if el <= engine::LOG_WARN {
                    r = 1.00; g = 0.85; b = 0.20;
                } else {
                    r = 1.00; g = 0.30; b = 0.30;
                }
                imgui::push_style_color(c, imgui::COL_TEXT, r, g, b, 1.0);
                var row: u8[>..] = [];
                if engine::console_is_assert(i) {
                    format(row, "ASSERT  ", engine::console_text(i));
                } else {
                    format(row, engine::level_name(el), "  ",
                          engine::console_text(i));
                }
                var src = engine::console_src(i);
                if src.len > 0 { format(row, "  [", src, "]"); }
                imgui::text(c, row);
                imgui::pop_style_color(c);
                drew = true;
            }
            i = i + 1;
        }
        if !drew { imgui::text(c, "(no matching messages)"); }
        // Follow: a changed count scrolls the new tail into view.
        if s.console_follow != 0 &&
           engine::console_count() != s.console_last_count {
            imgui::set_scroll_here_y(c);
        }
        s.console_last_count = engine::console_count();
        imgui::end_child(c);
    }
}

// === The Keybinds panel (M6-T13, R-EDIT-12) ==================================
//
// The keybinding panel: a VIEW on the input module's action/binding
// tables (M5-T5's rebinding backend — the panel never touches the
// tables' internals, only input's API). The toolbar carries the
// context filter (All + the distinct contexts across the actions — an
// action with no contexts is always active and shows in every context
// view, matching ctx_active's rule), Reset-to-defaults and Save. The
// list is one row per action (its name + context tags) over one subrow
// per binding (a readable "Shift+F"-style label + the Rebind button).
//
// The capture-next-input UX (R-EDIT-12): Rebind arms input's capture
// (capture_arm — the next key/mouse press is swallowed, it does not
// fire its action); the shell's frame loop polls (kb_poll_capture) and
// applies the press through kb_rebind — the M5-T5 unbind-then-bind
// flow, which RESTORES the old binding when the new one is rejected
// (a conflict leaves the action exactly as it was). A rejected rebind
// tints the action's row red (kb_conflict — the holder is already
// named in the log by input's conflict logger); a successful rebind or
// a fresh arm clears the flag. Cancel disarms (Esc cannot: the armed
// press swallows it — the button is the honest cancel).
//
// Persistence mirrors M5-T5: Save writes the ACTIVE set to the
// profile's bindings.json (bindings_path's rule — the root seeds the
// game's name, so a rebind survives the next launch's load); Reset
// restores the pristine defaults (the defaults table is untouched by
// save/load — M5-T5's contract). The panel is stateless as to
// bindings (the input tables are the only store; the Shell holds the
// capture + filter + status state).
//
// Example:
//     editor::draw_keybinds(s, c); // draw_panels routes it

/// The last Save/Reset's status (kb_status; the status line renders
/// it with kb_status_buf's path/message).
const KB_ST_NONE:       i32 = 0;
const KB_ST_SAVED:      i32 = 1;
const KB_ST_RESET:      i32 = 2;
const KB_ST_FAIL:       i32 = -1;
const KB_ST_NO_PROFILE: i32 = -2;

/// The context filter's cap (the distinct-context list; the combo
/// offers the engine's realistic set — a game with more contexts than
/// this sees its first KB_CTX_MAX in first-appearance order).
const KB_CTX_MAX: i64 = 32;

/// The binding's readable label: keys as "Ctrl+Shift+F" (the modifier
/// mask in a fixed order + the key's name), mouse/cursor/scroll as
/// "<source> N" (the capture only yields keys/mouse, so those labels
/// are display-only). The fallback for an unnamed key code is
/// "key N" — raw input can carry anything (the list never lies).
/// Example:
///     var b = input::Binding { .. };
///     let l = editor::kb_binding_label(b);
fn kb_binding_label(b: input::Binding) -> u8[>..] {
    var out: u8[>..] = [];
    if b.src == input::SRC_KEY {
        if (b.mods & input::MOD_CONTROL) != 0 { out.append("Ctrl+"); }
        if (b.mods & input::MOD_SHIFT) != 0 { out.append("Shift+"); }
        if (b.mods & input::MOD_ALT) != 0 { out.append("Alt+"); }
        if (b.mods & input::MOD_SUPER) != 0 { out.append("Super+"); }
        out.append(kb_key_name(b.code));
        return out;
    }
    if b.src == input::SRC_MOUSE {
        format(out, "Mouse ", b.code + 1); // GLFW's 0-based -> 1-based
        return out;
    }
    if b.src == input::SRC_CURSOR {
        format(out, "Cursor ", if b.code == input::COMP_X { "X" } else { "Y" });
        return out;
    }
    format(out, "Scroll ", if b.code == input::COMP_X { "X" } else { "Y" });
    return out;
}

// private: the keybind editor's key-name helper.
/// A key code's display name (letters/digits ASCII, the named GLFW
/// specials, "key N" as the fallback).
fn kb_key_name(code: i32) -> u8[>..] {
    var out: u8[>..] = [];
    if code >= input::KEY_A && code <= input::KEY_Z {
        out.append([code as u8]); // ASCII: the uppercase letter
        return out;
    }
    if code >= input::KEY_0 && code <= input::KEY_9 {
        out.append([code as u8]); // ASCII: the digit
        return out;
    }
    if code == input::KEY_SPACE { return "Space"; }
    if code == input::KEY_APOSTROPHE { return "'"; }
    if code == input::KEY_COMMA { return ","; }
    if code == input::KEY_MINUS { return "-"; }
    if code == input::KEY_PERIOD { return "."; }
    if code == input::KEY_SLASH { return "/"; }
    if code == input::KEY_SEMICOLON { return ";"; }
    if code == input::KEY_EQUAL { return "="; }
    if code == input::KEY_BACKSLASH { return "\\"; }
    if code == input::KEY_RIGHT_BRACKET { return "]"; }
    if code == input::KEY_GRAVE_ACCENT { return "`"; }
    if code == input::KEY_ESCAPE { return "Esc"; }
    if code == input::KEY_ENTER { return "Enter"; }
    if code == input::KEY_TAB { return "Tab"; }
    if code == input::KEY_BACKSPACE { return "Backspace"; }
    if code == input::KEY_INSERT { return "Insert"; }
    if code == input::KEY_DELETE { return "Delete"; }
    if code == input::KEY_RIGHT { return "Right"; }
    if code == input::KEY_LEFT { return "Left"; }
    if code == input::KEY_DOWN { return "Down"; }
    if code == input::KEY_UP { return "Up"; }
    if code == input::KEY_PAGE_UP { return "PageUp"; }
    if code == input::KEY_PAGE_DOWN { return "PageDown"; }
    if code == input::KEY_HOME { return "Home"; }
    if code == input::KEY_END { return "End"; }
    if code >= input::KEY_F1 && code <= input::KEY_F12 {
        format(out, "F", code - input::KEY_F1 + 1);
        return out;
    }
    if code == input::KEY_LEFT_SHIFT { return "LShift"; }
    if code == input::KEY_LEFT_CONTROL { return "LCtrl"; }
    if code == input::KEY_LEFT_ALT { return "LAlt"; }
    if code == input::KEY_LEFT_SUPER { return "LSuper"; }
    if code == input::KEY_RIGHT_SHIFT { return "RShift"; }
    if code == input::KEY_RIGHT_CONTROL { return "RCtrl"; }
    if code == input::KEY_RIGHT_ALT { return "RAlt"; }
    if code == input::KEY_RIGHT_SUPER { return "RSuper"; }
    if code == input::KEY_MENU { return "Menu"; }
    format(out, "key ", code);
    return out;
}

// --- the context list (the filter's source) -----------------------------------

// private: the keybind editor's packed-mask test.
/// Is `name` among the NUL-separated names in `packed`?
fn kb_packed_has(packed: const u8[:], name: const u8[:]) -> bool {
    var i: i64 = 0;
    while i < packed.len {
        var j: i64 = 0;
        var ok = true;
        while j < name.len && packed[i + j] == name[j]
                && packed[i + j] != 0 {
            j = j + 1;
        }
        if j == name.len && packed[i + j] == 0 { return true; }
        // Skip past this NUL-terminated name.
        while i < packed.len && packed[i] != 0 { i += 1; }
        i = i + 1;
    }
    return false;
}

// private: the keybind editor's context collector.
/// The distinct context names across all actions (first-appearance
/// order, capped at KB_CTX_MAX — the filter combo's source).
fn kb_contexts_collect() -> u8[>..] {
    var out: u8[>..] = [];
    var n:   i64     = 0;
    var a:   i64     = 1;
    while a <= input::action_count() && n < KB_CTX_MAX {
        let h = a as u32;
        var c: i64 = 0;
        while c < input::context_count(h) {
            let cname, ok = input::context_at(h, c);
            if ok && !kb_packed_has(out, cname) {
                out.append(cname);
                out.append([0]);
                n = n + 1;
            }
            c = c + 1;
        }
        a = a + 1;
    }
    return out;
}

/// How many distinct contexts the actions carry (the filter combo's
/// item count, minus the "All" entry).
/// Example:
///     let n = editor::kb_context_count();
fn kb_context_count() -> i64 {
    let packed = kb_contexts_collect();
    var n: i64 = 0;
    var i: i64 = 0;
    while i < packed.len {
        if packed[i] == 0 { n = n + 1; }
        i = i + 1;
    }
    return n;
}

/// The `i`-th distinct context's name, written into `out`
/// (NUL-terminated, truncated to out.len - 1 — the hier_buf_load
/// pattern; the caller's buffer owns the bytes); false out of range.
/// Example:
///     var cbuf: u8[256] = [0; 256];
///     let ok = editor::kb_context_at(0, cbuf);
fn kb_context_at(i: i64, out: u8[:]) -> bool {
    let packed = kb_contexts_collect();
    if i < 0 { return false; }
    var n:     i64 = 0;
    var start: i64 = 0;
    var k:     i64 = 0;
    while k < packed.len {
        if packed[k] == 0 {
            if n == i {
                hier_buf_load(out, packed[start..k]);
                return true;
            }
            n = n + 1;
            start = k + 1;
        }
        k = k + 1;
    }
    return false;
}

// private: the keybind editor's byte-equality helper.
/// Byte-equal slices (the context comparison has no shorter form —
/// input::s_eq's shape; the names carry exact lens, no NULs).
fn kb_bytes_eq(a: const u8[:], b: const u8[:]) -> bool {
    if a.len != b.len { return false; }
    var k: i64 = 0;
    while k < a.len {
        if a[k] != b[k] { return false; }
        k = k + 1;
    }
    return true;
}

/// Does the action `a` show under the context filter `filter`
/// (0 = All shows everything; otherwise the action's contexts must
/// include the filter's context — an action with NO contexts is
/// always active and shows in every view, matching ctx_active)?
/// Example:
///     let shows = editor::kb_action_shows(0, 0);
fn kb_action_shows(a: u32, filter: i64) -> bool {
    if filter <= 0 { return true; }
    if input::context_count(a) == 0 { return true; }
    var cbuf: u8[32] = [0; 32];
    if !kb_context_at(filter - 1, cbuf) { return true; }
    let clen = hier_buf_len(cbuf);
    var c: i64 = 0;
    while c < input::context_count(a) {
        let an, aok = input::context_at(a, c);
        if aok && an.len == clen && kb_bytes_eq(an[..], cbuf[0..clen]) {
            return true;
        }
        c = c + 1;
    }
    return false;
}

// --- the rebind flow (the panel's API surface — tests drive these) -------------

/// Arm the capture-next-input for the action `a`'s binding `b` (the
/// Rebind button): the shell's frame poll collects the next key/mouse
/// press and applies it through kb_rebind. Arming clears the conflict
/// flag (a fresh attempt) and discards any pending capture (input's
/// capture_arm contract).
/// Example:
///     var s = editor::shell_new();
///     var fire: u32 = 0;
///     var b = input::Binding { .. };
///     editor::kb_arm(s, fire, b);
fn kb_arm(s: Shell&, a: u32, b: input::Binding) {
    s.kb_cap_active = 1;
    s.kb_cap_action = a;
    s.kb_cap_src = b.src;
    s.kb_cap_code = b.code;
    s.kb_cap_mods = b.mods;
    s.kb_conflict = 0;
    input::capture_arm();
}

/// Cancel the armed capture (the panel's Cancel button — Esc cannot:
/// the armed press swallows it).
/// Example:
///     var s = editor::shell_new();
///     editor::kb_cancel_capture(s);
fn kb_cancel_capture(s: Shell&) {
    s.kb_cap_active = 0;
    input::capture_cancel();
}

/// Apply one rebind (the M5-T5 flow the panel drives): unbind the old
/// binding, bind the new. A rejected bind (the conflict case) RESTORES
/// the old — the action never ends up unbound by a failed rebind — and
/// flags the action (s.kb_conflict — the row tints red; input's
/// conflict logger already named the holder). A successful rebind
/// clears the flag. Returns input::bind's result (0 = ok).
/// Example:
///     var s = editor::shell_new();
///     var fire: u32 = 0;
///     var key: i32 = 0;
///     var key_j: i32 = 0;
///     let rc = editor::kb_rebind(s, fire, 0, key, 0, 0, key_j, 0);
fn kb_rebind(s: Shell&, a: u32, old_src: i32, old_code: i32, old_mods: i32,
             src: i32, code: i32, mods: i32) -> i32 {
    input::unbind(a, old_src, old_code, old_mods);
    let rc = input::bind(a, src, code, mods);
    if rc != 0 {
        input::bind(a, old_src, old_code, old_mods); // restore
        if rc == input::ERR_CONFLICT { s.kb_conflict = a; }
        return rc;
    }
    s.kb_conflict = 0;
    return 0;
}

/// The frame poll (shell_frame_once runs it every frame): while a
/// capture is armed, collect the press once it lands and apply it
/// through kb_rebind (the action + the old binding ride in the
/// Shell's kb_cap_* fields). Panel visibility or not — a capture
/// armed and then hidden still completes.
/// Example:
///     var s = editor::shell_new();
///     editor::kb_poll_capture(s); // every shell frame
fn kb_poll_capture(s: Shell&) {
    if s.kb_cap_active == 0 { return; }
    let cap, ok = input::capture_take();
    if !ok { return; }
    let a = s.kb_cap_action;
    let osrc = s.kb_cap_src;
    let ocode = s.kb_cap_code;
    let omods = s.kb_cap_mods;
    s.kb_cap_active = 0;
    kb_rebind(s, a, osrc, ocode, omods, cap.src, cap.code, cap.mods);
}

/// Save the active set to `path` (the Save button's core — the tests
/// drive an explicit build/ path; kb_save resolves the profile's).
/// Records the status (KB_ST_SAVED / KB_ST_FAIL + the path). Returns
/// save_bindings' result.
/// Example:
///     var s = editor::shell_new();
///     let rc = editor::kb_save_to(s, "build/bindings-test.json");
fn kb_save_to(s: Shell&, path: const u8[:]) -> i32 {
    let rc = input::save_bindings(path);
    if rc == 0 {
        s.kb_status = KB_ST_SAVED;
        hier_buf_load(s.kb_status_buf, path);
    } else {
        s.kb_status = KB_ST_FAIL;
        var msg: u8[>..] = [];
        format(msg, "save failed (", rc, ")");
        hier_buf_load(s.kb_status_buf, msg);
    }
    return rc;
}

/// Save the active set to the profile's bindings.json
/// (bindings_path's rule — $XDG_CONFIG_HOME or $HOME/.config +
/// /<profile>/bindings.json). An empty profile reports
/// KB_ST_NO_PROFILE (the root seeds the game's name). Returns
/// kb_save_to's result (or KB_ST_NO_PROFILE's negative).
/// Example:
///     var s = editor::shell_new();
///     editor::hier_buf_load(s.kb_profile, "05_game");
///     editor::kb_save(s);
fn kb_save(s: Shell&) -> i32 {
    let prof = s.kb_profile[..];
    if hier_buf_len(s.kb_profile) == 0 {
        s.kb_status = KB_ST_NO_PROFILE;
        hier_buf_load(s.kb_status_buf, "no profile set");
        return KB_ST_NO_PROFILE;
    }
    let path = input::bindings_path(prof);
    if path.len == 0 {
        s.kb_status = KB_ST_FAIL;
        hier_buf_load(s.kb_status_buf, "config dir unresolvable");
        return KB_ST_FAIL;
    }
    return kb_save_to(s, path);
}

/// Reset the active set to the game's defaults (input's
/// reset_to_defaults — the defaults table is the pristine set, save/
/// load never touch it). Cancels an armed capture (the binding being
/// replaced may be gone) and clears the conflict flag.
/// Example:
///     var s = editor::shell_new();
///     editor::kb_reset(s);
fn kb_reset(s: Shell&) {
    kb_cancel_capture(s);
    input::reset_to_defaults();
    s.kb_conflict = 0;
    s.kb_status = KB_ST_RESET;
    hier_buf_load(s.kb_status_buf, "defaults restored");
}

/// Set the panel's bindings profile (the root seeds the game's name —
/// the Save button resolves it through bindings_path). Truncated to
/// the buffer (63 bytes + NUL).
/// Example:
///     var shell = editor::shell_new();
///     var GAME_NAME = "05_game";
///     editor::kb_set_profile(shell, GAME_NAME);
fn kb_set_profile(s: Shell&, name: const u8[:]) {
    hier_buf_load(s.kb_profile, name);
}

// --- the panel ------------------------------------------------------------------

/// The Keybinds panel's content (draw_panels routes it): the toolbar
/// (context filter + Reset/Save + the status line), the capture
/// indicator + Cancel, then one row per action (name + context tags +
/// the conflict tint) over one subrow per binding (the label + the
/// Rebind button). See the section header.
/// Example:
///     var s = editor::shell_new();
///     var c = imgui::Context { .. };
///     editor::draw_keybinds(s, c);
fn draw_keybinds(s: Shell&, c: imgui::Context&) {
    // --- the toolbar: the context filter combo + the actions ----------
    let nctx = kb_context_count();
    // The combo's preview: the filter's context name (the buffer
    // pattern — cbuf owns the bytes; "All" is the default preview,
    // overwritten in place when a context is selected).
    var cbuf: u8[32] = [0; 32];
    hier_buf_load(cbuf, "All");
    if s.kb_ctx_filter > 0 && s.kb_ctx_filter <= nctx {
        kb_context_at(s.kb_ctx_filter - 1, cbuf);
    }
    if imgui::combo_begin(c, "Context##kb", cbuf[..]) == 1 {
        var sel_all: i32 = if s.kb_ctx_filter == 0 { 1 } else { 0 };
        if imgui::selectable(c, "All", sel_all) != 0 {
            s.kb_ctx_filter = 0;
        }
        var k: i64 = 0;
        while k < nctx {
            if kb_context_at(k, cbuf) {
                var selk: i32 = if s.kb_ctx_filter == k + 1 { 1 } else { 0 };
                if imgui::selectable(c, cbuf[..], selk) != 0 {
                    s.kb_ctx_filter = k + 1;
                }
            }
            k = k + 1;
        }
        imgui::combo_end(c);
    }
    imgui::same_line(c, 0.0);
    if imgui::button(c, "Reset") != 0 { kb_reset(s); }
    imgui::same_line(c, 0.0);
    if imgui::button(c, "Save") != 0 { kb_save(s); }

    // The status line (the last Save/Reset's outcome + the path).
    if s.kb_status != KB_ST_NONE {
        var line: u8[>..] = [];
        if s.kb_status == KB_ST_SAVED {
            format(line, "saved: ", s.kb_status_buf);
        } else if s.kb_status == KB_ST_RESET {
            format(line, "  ", s.kb_status_buf);
        } else if s.kb_status == KB_ST_NO_PROFILE {
            format(line, "  ", s.kb_status_buf);
        } else {
            format(line, "  ", s.kb_status_buf);
        }
        imgui::text(c, line);
    }

    // --- the capture indicator + Cancel ---------------------------------
    if s.kb_cap_active != 0 {
        var line: u8[>..] = [];
        let an, aok = input::action_name(s.kb_cap_action);
        format(line, "press an input to rebind ",
              if aok { an[..] } else { "?" });
        imgui::text(c, line);
        imgui::same_line(c, 0.0);
        if imgui::button(c, "Cancel##kb") != 0 { kb_cancel_capture(s); }
    }

    imgui::separator(c);

    // --- the action rows -------------------------------------------------
    var a: i64 = 1;
    while a <= input::action_count() {
        let h = a as u32;
        let aname, aok = input::action_name(h);
        if aok && kb_action_shows(h, s.kb_ctx_filter) {
            // The action's row: the name + its context tags (or
            // "always" — the context-free actions) + the conflict
            // marker (the red tint rides the whole row below).
            var head: u8[>..] = [];
            format(head, aname[..]);
            if input::context_count(h) == 0 {
                format(head, "  (always)");
            } else {
                var cc: i64 = 0;
                while cc < input::context_count(h) {
                    let cn, cok = input::context_at(h, cc);
                    if cok { format(head, " [", cn[..], "]"); }
                    cc = cc + 1;
                }
            }
            if s.kb_conflict == h { format(head, "  (conflict — input in use)"); }
            let conflict = s.kb_conflict == h;
            if conflict {
                imgui::push_style_color(c, imgui::COL_TEXT,
                                        1.0, 0.30, 0.30, 1.0);
            }
            imgui::text(c, head);
            if conflict { imgui::pop_style_color(c); }

            // The binding subrows (the label + the Rebind button).
            var bi: i64 = 0;
            while bi < input::binding_count(h) {
                let b, bok = input::binding_at(h, bi);
                if bok {
                    var row: u8[>..] = [];
                    format(row, "    ", kb_binding_label(b));
                    let capturing = s.kb_cap_active != 0
                            && s.kb_cap_action == h
                            && s.kb_cap_src == b.src
                            && s.kb_cap_code == b.code
                            && s.kb_cap_mods == b.mods;
                    if capturing { format(row, "   <- press input..."); }
                    imgui::text(c, row);
                    imgui::same_line(c, 0.0);
                    var btn: u8[>..] = [];
                    format(btn, "Rebind##kb", a, "_", bi);
                    if imgui::button(c, btn) != 0 && !capturing {
                        kb_arm(s, h, b);
                    }
                }
                bi = bi + 1;
            }
        }
        a = a + 1;
    }
}

// === Animation preview panel (M6-T15, R-EDIT-8) ================================

/// Two-decimal text for the panel's time/speed readouts (the
/// stats_fmt_ms shape — format() carries no float verbs, so the
/// fraction is split by hand).
/// Example:
///     var t = editor::anim_fmt2(0.375);  // "0.38" (truncated, not
///     // rounded — the same convention as the stats line)
fn anim_fmt2(v: f32) -> u8[>..] {
    var x = v as f64;
    var neg = x < 0.0;
    if neg { x = -x; }
    let scaled = (x * 100.0) as i64; // the cast truncates the fraction
    let ip = scaled / 100;
    let fp = scaled % 100;
    var out: u8[>..] = [];
    if neg { out.append("-"); }
    format(out, str(ip), ".");
    if fp < 10 { out.append("0"); }
    format(out, str(fp));
    return out;
}

// private: the select helpers' playback rebuild.
/// Rebuild the panel's playback for the selected clip: delete the old
/// instance, then playback_new on (clip's skeleton, clip) — the
/// defaults (stopped, speed 1.0, LOOP_ONCE, range [0, duration]) come
/// back with every rebuild. The select helpers call it; the root
/// never does.
fn anim_rebuild(s: Shell&) {
    if s.anim_pb != 0 {
        anim::playback_delete(s.anim_pb);
        s.anim_pb = 0;
    }
    if s.anim_clip == 0 || !anim::clip_valid(s.anim_clip) {
        s.anim_clip = 0;
        return;
    }
    let skel = anim::clip_skeleton(s.anim_clip);
    if !anim::skeleton_valid(skel) {
        s.anim_clip = 0;
        return;
    }
    s.anim_skel = skel;
    s.anim_pb = anim::playback_new(skel, s.anim_clip);
}

/// Select a clip: the panel's playback restarts on it (stopped at the
/// range start — anim_rebuild's defaults). The clip combo's selection
/// calls this; a root may call it to seed the panel.
/// Example:
///     var shell = editor::shell_new();
///     var clip: u32 = 0;
///     editor::anim_select_clip(shell, clip);
fn anim_select_clip(s: Shell&, clip: u32) {
    if !anim::clip_valid(clip) { return; }
    s.anim_clip = clip;
    anim_rebuild(s);
}

/// Select a skeleton: the panel switches to its first bound clip (none
/// -> no clip, no playback). The skeleton combo's selection calls
/// this; a root may call it to seed the panel.
/// Example:
///     var shell = editor::shell_new();
///     var skel: u32 = 0;
///     editor::anim_select_skel(shell, skel);
fn anim_select_skel(s: Shell&, skel: u32) {
    if !anim::skeleton_valid(skel) { return; }
    s.anim_skel = skel;
    var found: u32 = 0;
    var i:     i64 = 1;
    while i <= anim::clip_count() {
        let h = i as u32;
        if anim::clip_skeleton(h) == skel { found = h; break; }
        i += 1;
    }
    if found != 0 {
        anim_select_clip(s, found);
    } else {
        s.anim_clip = 0;
        anim_rebuild(s);
    }
}

/// Play/pause toggle: playing -> pause; stopped/paused -> play (a
/// stop at the range end restarts from the start — playback_play's
/// contract). The panel's Play/Pause button calls this.
/// Example:
///     var shell = editor::shell_new();
///     editor::anim_toggle(shell);
fn anim_toggle(s: Shell&) {
    if s.anim_pb == 0 || !anim::playback_valid(s.anim_pb) { return; }
    if anim::playback_state(s.anim_pb) == anim::PLAYBACK_PLAYING {
        anim::playback_pause(s.anim_pb);
    } else {
        anim::playback_play(s.anim_pb);
    }
}

/// Stop: paused, playhead back at the range start. The panel's Stop
/// button calls this.
/// Example:
///     var shell = editor::shell_new();
///     editor::anim_stop(shell);
fn anim_stop(s: Shell&) {
    if s.anim_pb != 0 && anim::playback_valid(s.anim_pb) {
        anim::playback_stop(s.anim_pb);
    }
}

/// Scrub: seek the playhead to `t` (playback_seek clamps to the
/// range). The timeline drag calls this.
/// Example:
///     var shell = editor::shell_new();
///     editor::anim_scrub(shell, 0.75);
fn anim_scrub(s: Shell&, t: f32) {
    if s.anim_pb != 0 && anim::playback_valid(s.anim_pb) {
        anim::playback_seek(s.anim_pb, t);
    }
}

/// Set the speed multiplier (negative plays backward). The speed drag
/// calls this.
/// Example:
///     var shell = editor::shell_new();
///     editor::anim_set_speed(shell, 2.0);
fn anim_set_speed(s: Shell&, v: f32) {
    if s.anim_pb != 0 && anim::playback_valid(s.anim_pb) {
        anim::playback_set_speed(s.anim_pb, v);
    }
}

/// Set the loop mode (LOOP_ONCE/LOOP_WRAP/LOOP_PINGPONG). The loop
/// combo calls this.
/// Example:
///     var shell = editor::shell_new();
///     editor::anim_set_loop(shell, anim::LOOP_WRAP);
fn anim_set_loop(s: Shell&, mode: i32) {
    if s.anim_pb != 0 && anim::playback_valid(s.anim_pb) {
        anim::playback_set_loop(s.anim_pb, mode);
    }
}

/// The Animation panel (M6-T15, R-EDIT-8): the skeleton/clip selects,
/// the preview image (the root's second offscreen chain's LDR — Shell
/// .anim_preview_tex; 0 skips it, the material-preview precedent),
/// the transport (Play/Pause + Stop), the timeline scrub, the speed
/// drag + loop combo, and the state-machine LIST view (R-EDIT-8's
/// simplified-linear fallback — the graph editor is v1.1). The
/// playback is the panel's own (anim_pb — anim_select_* rebuilds it);
/// the machine (Shell.anim_machine, the root hands it over) is
/// read-only here: its states list with the current one marked.
/// Example:
///     // draw_panels submits it inside begin(PANEL_ANIM).
fn draw_anim(s: Shell&, c: imgui::Context&) {
    // --- the selection row: the skeleton combo + the clip combo --------
    // The skeleton combo: the preview is the selected skeleton's name
    // (the buffer pattern — "Skeleton" is the fallback preview); the
    // items are every live skeleton, labelled by name.
    let nsk = anim::skeleton_live_count();
    if nsk > 0 {
        var sbuf: u8[64] = [0; 64];
        hier_buf_load(sbuf, "Skeleton");
        if s.anim_skel != 0 {
            let nm = anim::skeleton_name(s.anim_skel);
            if nm.len > 0 { hier_buf_load(sbuf, nm); }
        }
        if imgui::combo_begin(c, "Skeleton##anim", sbuf[..]) == 1 {
            var i: i64 = 1;
            while i <= nsk {
                let h = i as u32;
                var lbl: u8[>..] = [];
                let nm = anim::skeleton_name(h);
                if nm.len > 0 {
                    format(lbl, nm[..]);
                } else {
                    format(lbl, "Skeleton ", i);
                }
                let sel_i: i32 = if s.anim_skel == h { 1 } else { 0 };
                if imgui::selectable(c, lbl[..], sel_i) != 0 {
                    anim_select_skel(s, h);
                }
                i += 1;
            }
            imgui::combo_end(c);
        }
    }
    imgui::same_line(c, 0.0);
    // The clip combo: only the clips bound to the selected skeleton
    // (clip_skeleton's filter); the preview is the selected clip's
    // name ("Clip" is the fallback).
    if s.anim_skel != 0 {
        var cbuf: u8[64] = [0; 64];
        hier_buf_load(cbuf, "Clip");
        if s.anim_clip != 0 {
            let nm = anim::clip_name(s.anim_clip);
            if nm.len > 0 { hier_buf_load(cbuf, nm); }
        }
        if imgui::combo_begin(c, "Clip##anim", cbuf[..]) == 1 {
            var i: i64 = 1;
            while i <= anim::clip_count() {
                let h = i as u32;
                if anim::clip_skeleton(h) == s.anim_skel {
                    var lbl: u8[>..] = [];
                    let nm = anim::clip_name(h);
                    if nm.len > 0 {
                        format(lbl, nm[..]);
                    } else {
                        format(lbl, "Clip ", i);
                    }
                    let sel_i: i32 = if s.anim_clip == h { 1 } else { 0 };
                    if imgui::selectable(c, lbl[..], sel_i) != 0 {
                        anim_select_clip(s, h);
                    }
                }
                i += 1;
            }
            imgui::combo_end(c);
        }
    }

    // --- the preview image (the root's second offscreen chain) -----------
    if s.anim_preview_tex != 0 {
        var sz = imgui::ContentSize { w: 0, h: 0 };
        if imgui::content_avail(c, sz) == imgui::ERR_OK && sz.w > 0.0 {
            // Square (the preview chain is square), capped at the
            // chain's native size — the image never upscales past it.
            var iw = sz.w;
            if iw > 256.0 { iw = 256.0; }
            imgui::image(c, s.anim_preview_tex, iw, iw);
        }
    }

    if s.anim_pb != 0 && anim::playback_valid(s.anim_pb) {
        // --- the transport: Play/Pause + Stop ----------------------------
        let st = anim::playback_state(s.anim_pb);
        if imgui::button(c, if st == anim::PLAYBACK_PLAYING
                                { "Pause##anim" } else { "Play##anim" })
                != 0 {
            anim_toggle(s);
        }
        imgui::same_line(c, 0.0);
        if imgui::button(c, "Stop##anim") != 0 { anim_stop(s); }

        // --- the timeline scrub ------------------------------------------
        // The drag reads the playhead every frame (it follows the
        // playback); a drag seeks (clamped to the range).
        let dur = anim::clip_duration(s.anim_clip);
        var t: f64 = anim::playback_time(s.anim_pb);
        if imgui::drag_float(c, "Timeline##anim", t, 0.05,
                             0.0, dur, "%.2f") != 0 {
            anim_scrub(s, t as f32);
        }
        var line: u8[>..] = [];
        format(line, "t = ", anim_fmt2(anim::playback_time(s.anim_pb)),
              " / ", anim_fmt2(dur), " s");
        imgui::text(c, line);

        // --- the speed drag + the loop combo ------------------------------
        var sp: f64 = anim::playback_speed(s.anim_pb);
        if imgui::drag_float(c, "Speed##anim", sp, 0.01,
                             -4.0, 4.0, "%.2f") != 0 {
            anim_set_speed(s, sp as f32);
        }
        var lbuf: u8[32] = [0; 32];
        let lm = anim::playback_loop(s.anim_pb);
        if lm == anim::LOOP_WRAP {
            hier_buf_load(lbuf, "Wrap");
        } else if lm == anim::LOOP_PINGPONG {
            hier_buf_load(lbuf, "PingPong");
        } else {
            hier_buf_load(lbuf, "Once");
        }
        if imgui::combo_begin(c, "Loop##anim", lbuf[..]) == 1 {
            if imgui::selectable(c, "Once",
                                 if lm == anim::LOOP_ONCE { 1 } else { 0 })
                    != 0 {
                anim_set_loop(s, anim::LOOP_ONCE);
            }
            if imgui::selectable(c, "Wrap",
                                 if lm == anim::LOOP_WRAP { 1 } else { 0 })
                    != 0 {
                anim_set_loop(s, anim::LOOP_WRAP);
            }
            if imgui::selectable(c, "PingPong",
                                 if lm == anim::LOOP_PINGPONG { 1 }
                                       else { 0 }) != 0 {
                anim_set_loop(s, anim::LOOP_PINGPONG);
            }
            imgui::combo_end(c);
        }

        // --- the state line -----------------------------------------------
        var sline: u8[>..] = [];
        if st == anim::PLAYBACK_PLAYING {
            format(sline, "state: playing");
        } else if st == anim::PLAYBACK_PAUSED {
            format(sline, "state: paused");
        } else {
            format(sline, "state: stopped");
        }
        if anim::playback_direction(s.anim_pb) < 0.0 {
            format(sline, "  (reverse)");
        }
        imgui::text(c, sline);
    } else {
        imgui::text(c, "no clip selected");
    }

    // --- the state-machine list view (R-EDIT-8's linear fallback) ---------
    imgui::separator(c);
    if s.anim_machine != 0 && anim::machine_valid(s.anim_machine) {
        imgui::text(c, "State machine");
        let cur = anim::machine_state(s.anim_machine);
        var i: i32 = 0;
        while i < anim::machine_state_count(s.anim_machine) {
            let nm = anim::machine_state_name(s.anim_machine, i);
            let cl = anim::machine_state_clip(s.anim_machine, i);
            var row: u8[>..] = [];
            if i == cur {
                format(row, "> ", nm[..]);
            } else {
                format(row, "  ", nm[..]);
            }
            let cn = anim::clip_name(cl);
            if cn.len > 0 { format(row, "  (", cn[..], ")"); }
            if i == cur {
                format(row, "  t=",
                      anim_fmt2(anim::machine_state_time(s.anim_machine)));
            }
            imgui::text(c, row);
            i += 1;
        }
    } else {
        imgui::text(c, "no state machine");
    }
}

// === Audio panel (M9-T6, R-AUDIO-10/12/13) =================================

/// The last Save/Load's status on the audio panel (aud_status; the
/// status line renders it with aud_status_buf's path/message).
const AUD_ST_NONE:       i32 = 0;
const AUD_ST_SAVED:      i32 = 1;
const AUD_ST_LOADED:     i32 = 2;
const AUD_ST_FAIL:       i32 = -1;
const AUD_ST_NO_PROFILE: i32 = -2;

/// The preview voice's machine state (aud_prev_state — R-AUDIO-12's
/// preview path). IDLE: no voice in flight (a clip may still be
/// loaded). POSTED: the PLAY is on the command ring, VoicePlayed has
/// not paired the voice yet. PLAYING: the voice is confirmed. STOPPING:
/// the STOP is posted, waiting for the retirement gate (voice_active).
const AUD_PREV_IDLE:     i32 = 0;
const AUD_PREV_POSTED:   i32 = 1;
const AUD_PREV_PLAYING:  i32 = 2;
const AUD_PREV_STOPPING: i32 = 3;

/// The bake status line's codes (aud_bake_status + aud_bake_buf —
/// M9-T6 c5's "bake errors are visible" surface). NOBACKEND is the
/// R-AUDIO-13 degradation (phonon-only surface on a fallback build);
/// FAIL carries the refusal's reason in the buffer.
const AUD_BK_NONE:      i32 = 0;
const AUD_BK_OK:        i32 = 1;
const AUD_BK_FAIL:      i32 = 2;
const AUD_BK_NOBACKEND: i32 = 3;

// private: the sidecar's format version (the bindings.json precedent —
// a build rejects files it does not understand).
const AUD_SETTINGS_VERSION: i64 = 1;

// private: the gains' decimal places in the sidecar — 9 is exact for
// every f32 gain in [1e-9, 1e9] (f32 needs 8 significant digits; the
// integer part covers the rest), so a save/load round-trip is
// bit-stable.
const AUD_GAIN_DECIMALS: i64 = 9;

/// The conventional per-profile location of the editor's audio
/// settings sidecar: $XDG_CONFIG_HOME or $HOME/.config, then
/// /<game>/audio.json (the bindings_path convention — R-AUDIO-10's
/// "configuration persistence through the engine config system").
/// Empty when the home cannot be resolved (the caller falls back or
/// skips persistence). The parent directory may not exist yet
/// (make_dir before saving).
/// Example:
///     let p = editor::audio_settings_path("mygame");
fn audio_settings_path(game: const u8[:]) -> u8[>..] {
    var base: u8[>..] = [];
    var ok = env("XDG_CONFIG_HOME", base);
    if !ok || base.len == 0 {
        base = [];
        ok = env("HOME", base);
        if !ok || base.len == 0 { return []; }
        format(base, "/.config");
    }
    format(base, "/", game, "/audio.json");
    return base;
}

/// Save the device's mixer state (master + buses 1..7: gain, mute,
/// solo) as an audio-settings sidecar — JSON, atomic write (a crash
/// mid-write cannot corrupt; the bindings precedent). The parent
/// directory is created first (make_dir; audio_settings_path builds
/// the conventional location). The gains round-trip bit-stable
/// (AUD_GAIN_DECIMALS).
/// 0 = written; -1 = dead device (the mixer would read zeros — a save
/// of zeros is a corruption of the user's settings, so it is refused);
/// -2 = io failure (logged).
/// Example:
///     let dev = audio::device_init_silent(0, 0);
///     editor::aud_save_settings(dev, "build/audio.json");
fn aud_save_settings(dev: u64, path: const u8[:]) -> i32 {
    if dev == 0 { return -1; }
    let st = audio::mixer_state(dev);
    var out: u8[>..] = [];
    format(out, "{\n  \"version\": ", AUD_SETTINGS_VERSION,
           ",\n  \"master_gain\": ");
    format_flt(out, st.master_gain, AUD_GAIN_DECIMALS);
    format(out, ",\n  \"master_mute\": ");
    if st.master_mute { format(out, "true"); } else { format(out, "false"); }
    format(out, ",\n  \"buses\": [");
    var i: i32 = 1;
    while i < 8 {
        format(out, "\n    { \"gain\": ");
        format_flt(out, st.bus_gain[i], AUD_GAIN_DECIMALS);
        format(out, ", \"mute\": ");
        if st.bus_mute[i] { format(out, "true"); } else { format(out, "false"); }
        format(out, ", \"solo\": ");
        if st.bus_solo[i] { format(out, "true"); } else { format(out, "false"); }
        format(out, " }");
        if i < 7 { format(out, ","); }
        i += 1;
    }
    format(out, "\n  ]\n}\n");
    let dir = parent_dir(path);
    if dir.len > 0 && !make_dir(dir) {
        engine::log(str("audio settings: cannot create ", dir),
                    engine::LOG_ERROR, "editor");
        return -2;
    }
    if !write_file_atomic(path, out) {
        engine::log(str("audio settings: cannot write ", path),
                    engine::LOG_ERROR, "editor");
        return -2;
    }
    return 0;
}

/// Apply a saved sidecar to the device: master gain/mute + buses 1..7
/// gain/mute/solo, through the command ring (device_set_* — the writes
/// land on the audio thread's next callback; poll device_commands_
/// applied to gate the readback). Strict shape: the buses array must
/// carry exactly 7 well-formed rows (a file from a build with a
/// different mixer shape is rejected whole — nothing half-applied;
/// the version gate covers forward compatibility).
/// 0 = applied, or nothing saved (a missing file is a no-op — the
/// first-run case, the bindings precedent); 1 = malformed or a write
/// was refused (logged); 2 = version this build rejects (logged);
/// -1 = dead device.
/// Example:
///     let dev = audio::device_init_silent(0, 0);
///     editor::aud_load_settings(dev, "build/audio.json");
fn aud_load_settings(dev: u64, path: const u8[:]) -> i32 {
    if dev == 0 { return -1; }
    if !file_exists(path) { return 0; } // first run: nothing saved
    var text: u8[>..] = [];
    if !read_file(path, text) {
        engine::log(str("audio settings: cannot read ", path),
                    engine::LOG_ERROR, "editor");
        return 1;
    }
    var doc:     json::Node[>..] = [];
    var decoded: u8[>..]         = [];
    let root, err = json::parse(text, doc, decoded);
    guard root else {
        engine::log(str("audio settings: malformed (", path, "): ", err),
                    engine::LOG_WARN, "editor");
        return 1;
    }
    let ver, vok = json::as_i64(json::member(root, "version"));
    if !vok || ver != AUD_SETTINGS_VERSION {
        engine::log(str("audio settings: version ", ver,
                        " not understood (this build speaks v",
                        AUD_SETTINGS_VERSION, ")"),
                    engine::LOG_WARN, "editor");
        return 2;
    }
    let mg, mgok = json::as_f64(json::member(root, "master_gain"));
    let mm, mmok = json::as_bool(json::member(root, "master_mute"));
    if !mgok || !mmok {
        engine::log(str("audio settings: bad master fields (", path, ")"),
                    engine::LOG_WARN, "editor");
        return 1;
    }
    let bn = json::member(root, "buses");
    guard bn else {
        engine::log(str("audio settings: no \"buses\" array (", path, ")"),
                    engine::LOG_WARN, "editor");
        return 1;
    }
    match bn.val {
        Arr => {},
        _ => {
            engine::log(str("audio settings: \"buses\" is not an array (",
                            path, ")"), engine::LOG_WARN, "editor");
            return 1;
        },
    }
    // Collect first, apply after: a malformed row refuses the whole
    // file (the strict shape) rather than half-applying a mixer.
    var got: i64 = 0;
    var bad = false;
    var bus_g: f32[8] = [0.0; 8];
    var bus_m: bool[8] = [false; 8];
    var bus_s: bool[8] = [false; 8];
    json::each(bn) { row => {
        let g, gok = json::as_f64(json::member(row, "gain"));
        let m, mok = json::as_bool(json::member(row, "mute"));
        let s, sok = json::as_bool(json::member(row, "solo"));
        if !gok || !mok || !sok { bad = true; }
        else if got < 7 {
            bus_g[got + 1] = g as f32;
            bus_m[got + 1] = m;
            bus_s[got + 1] = s;
        }
        got += 1;
    }; }
    if bad || got != 7 {
        engine::log(str("audio settings: buses malformed (", got,
                        " rows): ", path), engine::LOG_WARN, "editor");
        return 1;
    }
    // All parsed clean — apply (the ring refuses a dead handle; the
    // dev != 0 check above makes a refusal a full-ring case).
    if !audio::device_set_master_gain(dev, mg as f32)
            || !audio::device_set_master_mute(dev, mm) {
        engine::log(str("audio settings: master write refused (", path, ")"),
                    engine::LOG_ERROR, "editor");
        return 1;
    }
    var i: i32 = 1;
    while i < 8 {
        if !audio::device_set_bus_gain(dev, i as u32, bus_g[i])
                || !audio::device_set_bus_mute(dev, i as u32, bus_m[i])
                || !audio::device_set_bus_solo(dev, i as u32, bus_s[i]) {
            engine::log(str("audio settings: bus ", i,
                            " write refused (", path, ")"),
                        engine::LOG_ERROR, "editor");
            return 1;
        }
        i += 1;
    }
    return 0;
}

// private: aud_save_to's status wiring (the kb_save_to precedent).
fn aud_save_to(s: Shell&, path: const u8[:]) -> i32 {
    let rc = aud_save_settings(s.audio_dev, path);
    if rc == 0 {
        s.aud_status = AUD_ST_SAVED;
        hier_buf_load(s.aud_status_buf, path);
    } else {
        s.aud_status = AUD_ST_FAIL;
        var msg: u8[>..] = [];
        format(msg, "save failed (", rc, ")");
        hier_buf_load(s.aud_status_buf, msg);
    }
    return rc;
}

// private: aud_load_to's status wiring (the kb_load_to precedent).
fn aud_load_to(s: Shell&, path: const u8[:]) -> i32 {
    let rc = aud_load_settings(s.audio_dev, path);
    if rc == 0 {
        s.aud_status = AUD_ST_LOADED;
        hier_buf_load(s.aud_status_buf, path);
    } else {
        s.aud_status = AUD_ST_FAIL;
        var msg: u8[>..] = [];
        if rc == 2 {
            format(msg, "version not understood");
        } else {
            format(msg, "load failed (", rc, ")");
        }
        hier_buf_load(s.aud_status_buf, msg);
    }
    return rc;
}

/// Save the panel device's mixer state to the profile's sidecar
/// (audio_settings_path's rule — $XDG_CONFIG_HOME or $HOME/.config +
/// /<profile>/audio.json). An empty profile reports
/// AUD_ST_NO_PROFILE (the root seeds the game's name). Returns
/// aud_save_to's result (or AUD_ST_NO_PROFILE's negative).
/// Example:
///     var s = editor::shell_new();
///     editor::hier_buf_load(s.aud_profile, "05_game");
///     editor::aud_save(s);
fn aud_save(s: Shell&) -> i32 {
    if hier_buf_len(s.aud_profile) == 0 {
        s.aud_status = AUD_ST_NO_PROFILE;
        hier_buf_load(s.aud_status_buf, "no profile set");
        return AUD_ST_NO_PROFILE;
    }
    let path = audio_settings_path(s.aud_profile[..]);
    if path.len == 0 {
        s.aud_status = AUD_ST_FAIL;
        hier_buf_load(s.aud_status_buf, "config dir unresolvable");
        return AUD_ST_FAIL;
    }
    return aud_save_to(s, path);
}

/// Load the profile's sidecar onto the panel device (the writes ride
/// the command ring — the panel's mixer readout shows them once the
/// audio thread applies them). An empty profile reports
/// AUD_ST_NO_PROFILE. Returns aud_load_to's result (or
/// AUD_ST_NO_PROFILE's negative).
/// Example:
///     var s = editor::shell_new();
///     editor::hier_buf_load(s.aud_profile, "05_game");
///     editor::aud_load(s);
fn aud_load(s: Shell&) -> i32 {
    if hier_buf_len(s.aud_profile) == 0 {
        s.aud_status = AUD_ST_NO_PROFILE;
        hier_buf_load(s.aud_status_buf, "no profile set");
        return AUD_ST_NO_PROFILE;
    }
    let path = audio_settings_path(s.aud_profile[..]);
    if path.len == 0 {
        s.aud_status = AUD_ST_FAIL;
        hier_buf_load(s.aud_status_buf, "config dir unresolvable");
        return AUD_ST_FAIL;
    }
    return aud_load_to(s, path);
}

// private: the Audio panel's Save/Load buttons (the profile check +
// status wiring; the device-level work is the aud_*_settings pair).
fn aud_panel_save(s: Shell&, c: imgui::Context&) {
    if imgui::button(c, "Save Audio Settings") != 0 { aud_save(s); }
    if imgui::button(c, "Load Audio Settings") != 0 { aud_load(s); }
    if s.aud_status != AUD_ST_NONE { imgui::text(c, s.aud_status_buf); }
}

// private: the panel device, lazy + started (draw_audio and the
// preview write-backs share it — the mixer writes queue while stopped
// and never apply; the status readout wants RUNNING).
fn aud_dev_ensure(s: Shell&) -> u64 {
    if s.audio_dev == 0 {
        s.audio_dev = audio::device_init_silent(0, 0);
        audio::device_start(s.audio_dev);
    }
    return s.audio_dev;
}

// private: a ".wav" path (the preview picker's filter — R-AUDIO-9's
// short-clip format; FLAC rides the streaming surface, not the picker).
fn aud_prev_is_wav(path: const u8[:]) -> bool {
    if path.len < 4 { return false; }
    return path[path.len - 4..] == ".wav";
}

// private: the .wav files under `root`, newline-joined (the browser's
// listing format — browser_collect's files buffer, filtered). A
// missing/unreadable root yields nothing.
fn aud_prev_wavs(root: const u8[:], out: u8[>..]&) {
    out.clear();
    var files: u8[>..] = [];
    var plan:  u8[>..] = [];
    browser_collect(root, files, plan);
    var n = browser_line_count(files);
    var i: i64 = 0;
    while i < n {
        let p = browser_line_at(files, i);
        if aud_prev_is_wav(p) {
            if out.len > 0 { format(out, "\n"); }
            format(out, p);
        }
        i += 1;
    }
}

// private: advance the preview machine — drain the event ring (the
// editor is the ring's only consumer; a stale event left in a full
// ring would drop the NEXT VoicePlayed, the ring drops newest on
// overflow), pair the current token with its voice, and retire voices
// the mix pass has finished (natural end) or stopped. The retirement
// gate is voice_active: <= 0 means the voice's samples will never be
// read again, which is what makes the clip-free pairing leak-free.
fn aud_prev_advance(s: Shell&, dev: u64) {
    var iters: i32 = 0;
    var more = true;
    while more && iters < 64 {
        var ev = audio::poll_event(dev);
        match ev {
            None => { more = false; },
            VoicePlayed vp => {
                if s.aud_prev_state == AUD_PREV_POSTED
                        && vp.request == s.aud_prev_token
                        && vp.voice != 0 {
                    s.aud_prev_voice = vp.voice;
                    s.aud_prev_state = AUD_PREV_PLAYING;
                    if s.aud_prev_stop_req != 0 {
                        // Stop pressed before the pairing: stop now —
                        // the voice plays at most the one period since
                        // its apply (a bounded blip, no leak).
                        if !audio::stop_voice(dev, vp.voice) {
                            engine::log("audio preview: stop post failed (ring full?)",
                                        engine::LOG_ERROR, "editor");
                        }
                        s.aud_prev_state = AUD_PREV_STOPPING;
                    }
                }
            },
            _ => {},  // Underrun/Notification: the retirement gate covers
                      // natural ends; notifications need no pairing.
        }
        iters += 1;
    }
    if (s.aud_prev_state == AUD_PREV_PLAYING
            || s.aud_prev_state == AUD_PREV_STOPPING)
            && s.aud_prev_voice != 0
            && audio::voice_active(dev, s.aud_prev_voice) <= 0 {
        s.aud_prev_state = AUD_PREV_IDLE;
        s.aud_prev_voice = 0;
        s.aud_prev_token = 0;
        s.aud_prev_stop_req = 0;
    }
}

/// Select the preview's clip: gate on IDLE (a voice in flight keeps
/// its clip's buffer alive — the swap would race the audio thread),
/// free the old clip (safe at IDLE: the retirement gate only reaches
/// it once no voice references it), load the new path. Same path with
/// a clip loaded is a no-op; a failed load clears the clip (the
/// selection shows the attempt, Play refuses until a good one lands).
/// The combo's rows call this; tests drive it directly (the
/// write-back contract — 232's precedent).
/// Example:
///     var s = editor::shell_new();
///     editor::aud_prev_select(s, "assets/hit.wav");
fn aud_prev_select(s: Shell&, path: const u8[:]) -> bool {
    if s.aud_prev_state != AUD_PREV_IDLE {
        engine::log("audio preview: stop the current voice before switching clips",
                    engine::LOG_WARN, "editor");
        return false;
    }
    if path.len == 0 { return false; }
    let cur = browser_trunc(s.aud_prev_path);
    if cur == path && s.aud_prev_clip != 0 { return true; }
    if s.aud_prev_clip != 0 {
        audio::clip_free(s.aud_prev_clip);
        s.aud_prev_clip = 0;
    }
    let clip = audio::clip_load(path, 0, 0);
    hier_buf_load(s.aud_prev_path, path);
    if clip == 0 {
        engine::log(str("audio preview: clip load failed: ", path),
                    engine::LOG_ERROR, "editor");
        return false;
    }
    s.aud_prev_clip = clip;
    return true;
}

/// Post the preview's clip (gain/pitch 1.0 — the mixer's master/bus
/// levels are the control surface under audit; non-spatial). Refused
/// while a voice is in flight (one preview voice at a time: the
/// pairing is single-slot, and a second voice would orphan its
/// token). The token posts; VoicePlayed pairs it (aud_prev_advance).
/// Example:
///     var s = editor::shell_new();
///     editor::aud_prev_select(s, "assets/hit.wav");
///     editor::aud_prev_play(s);
fn aud_prev_play(s: Shell&) -> bool {
    let dev = aud_dev_ensure(s);
    if dev == 0 {
        engine::log("audio preview: device init failed",
                    engine::LOG_ERROR, "editor");
        return false;
    }
    if s.aud_prev_state != AUD_PREV_IDLE {
        engine::log("audio preview: busy — stop the current voice first",
                    engine::LOG_WARN, "editor");
        return false;
    }
    if s.aud_prev_clip == 0 {
        engine::log("audio preview: no clip loaded — select a .wav first",
                    engine::LOG_WARN, "editor");
        return false;
    }
    let tok = audio::play_clip(dev, s.aud_prev_clip, 1.0, 1.0,
                               s.aud_prev_loop != 0, 0);
    if tok == 0 {
        engine::log("audio preview: play post failed (dead device or ring full)",
                    engine::LOG_ERROR, "editor");
        return false;
    }
    s.aud_prev_token = tok;
    s.aud_prev_voice = 0;
    s.aud_prev_stop_req = 0;
    s.aud_prev_state = AUD_PREV_POSTED;
    return true;
}

/// Stop the preview's voice (the STOP rides the command ring; the
/// retirement gate lands IDLE once the worker applies it). Pressed
/// while POSTED, the intent queues (stop_req) and lands at the
/// pairing. Re-pressing at STOPPING re-posts (the worker swallows
/// foreign/dead voices — a lost post is retryable). false = nothing
/// to stop.
/// Example:
///     var s = editor::shell_new();
///     editor::aud_prev_stop(s);
fn aud_prev_stop(s: Shell&) -> bool {
    let dev = s.audio_dev;
    if dev == 0 { return false; }
    if (s.aud_prev_state == AUD_PREV_PLAYING
            || s.aud_prev_state == AUD_PREV_STOPPING)
            && s.aud_prev_voice != 0 {
        if !audio::stop_voice(dev, s.aud_prev_voice) {
            engine::log("audio preview: stop post failed (ring full?)",
                        engine::LOG_ERROR, "editor");
        }
        s.aud_prev_state = AUD_PREV_STOPPING;
        return true;
    }
    if s.aud_prev_state == AUD_PREV_POSTED {
        s.aud_prev_stop_req = 1;
        return true;
    }
    return false;
}

// === Debug overlay + bake management (M9-T6 c5, R-AUDIO-7/12) =================
//
// The editor's audio diagnostics + the bake container's editor
// surface. Two halves:
//
// - DEBUG (the overlay): the backend counters mirrored into a cache
//   every visible frame (aud_dbg_refresh — the "debug overlays match
//   backend counters" surface: the cache is what the section shows,
//   the test asserts it against the same backend reads) + the
//   phonon sim's propagation readouts (occlusion/attenuation/
//   reflections at an editable debug source). The sim's scene is
//   EMPTY by design: the editor holds no bakeable geometry (the
//   scene's meshes are asset-table indices — resolving them into
//   audio meshes is the game's build-time job), so the overlay reads
//   the sim's own outputs rather than baking in-editor. Phonon-only;
//   a fallback build degrades to a status line (R-AUDIO-13).
//
// - BAKE (the container management): load/save the versioned bake
//   container, the hash triple's staleness warning (R-AUDIO-7's
//   editor surface — bake_is_stale against the editor's CURRENT
//   scene/materials/settings), the progress readout, and the cancel
//   surface. The editor does not RUN bakes (phonon's bakers block the
//   caller + return void — the bug catalog — and Goose has no thread
//   primitives, so a cancel from the editor's thread lands on an idle
//   context: the benign Ok 224 pins); the bake itself is the game's
//   build-time job (M9-T5's surface, tested in 224). The editor's
//   job is the container's STATE: what's loaded, is it current, what
//   settings produced it.
//
// The write-backs are the tested surface (the insp_apply_* contract):
// aud_sim_ensure/run/direct/refl + aud_bake_ensure/load/save/cancel.
// The handles (ctx/scene/sim/batch) ride the process's life like the
// panel device — no shell teardown exists (88's comment).

// private: the phonon status's name (the bake error line — the enum's
// order, audio.goose's Status).
fn aud_st_name(st: audio::Status) -> const u8[:] {
    if st == audio::Status.Ok          { return "ok"; }
    if st == audio::Status.NoBackend   { return "no backend"; }
    if st == audio::Status.InitFailed  { return "init failed"; }
    if st == audio::Status.InvalidArg  { return "invalid argument"; }
    if st == audio::Status.InvalidHandle { return "invalid handle"; }
    if st == audio::Status.VersionMismatch { return "version mismatch"; }
    if st == audio::Status.BufferTooSmall  { return "buffer too small"; }
    return "error";
}

// private: the bake status line's failure wiring (msg as the line —
// logged, since the panel may be hidden when the refusal lands).
fn aud_bake_fail(s: Shell&, msg: const u8[:]) -> bool {
    s.aud_bake_status = AUD_BK_FAIL;
    hier_buf_load(s.aud_bake_buf, msg);
    engine::log(str("audio bake: ", msg), engine::LOG_WARN, "editor");
    return false;
}

// private: the NOBACKEND wiring (the R-AUDIO-13 degradation — the
// bake surface is phonon-only).
fn aud_bake_nobackend(s: Shell&) -> bool {
    s.aud_bake_status = AUD_BK_NOBACKEND;
    hier_buf_load(s.aud_bake_buf, "no phonon backend (R-AUDIO-13)");
    return false;
}

/// The bake section's phonon context: created on first use (48000/
/// 1024 — the 224/fixture's rate), 0 on a fallback build or a refused
/// init (last_status says why; the section's line shows it). The ctx
/// rides the process's life like the panel device. The tested surface
/// for the section's Load/Save/Cancel (the write-back contract).
/// Example:
///     var s = editor::shell_new();
///     let ctx = editor::aud_bake_ensure(s);   // 0 without phonon
fn aud_bake_ensure(s: Shell&) -> u64 {
    if s.aud_bake_ctx == 0 {
        s.aud_bake_ctx = audio::init(48000, 1024);
        if s.aud_bake_ctx == 0 {
            engine::log("audio bake: phonon init refused (fallback build?)",
                        engine::LOG_WARN, "editor");
        }
    }
    return s.aud_bake_ctx;
}

// private: the editor's CURRENT hash triple — the staleness baseline:
// the scene's serialization (bake_hash_scene), the inspector's
// acoustic material (the editor's material-authoring surface — c2's
// insp_audio_mat, through material_data's 7 bands), and the settings
// form (the section's drags/combo). All three are always provided, so
// bake_is_stale compares all three (a zero never participates).
fn aud_bake_hashes_now(s: Shell&) -> audio::BakeHashes {
    var mat: f32[7] = audio::material_data(s.insp_audio_mat);
    return audio::BakeHashes {
        scene:    audio::bake_hash_scene(),
        material: audio::bake_hash_materials(mat),
        settings: audio::bake_hash_settings(s.aud_bake_refl,
                                            s.aud_bake_pathp),
    };
}

/// Load a bake container from `path` into the panel's phonon ctx: the
/// version + format gate runs inside bake_load (a foreign/v1 blob is
/// rejected whole — never misread), the hash block rides along (the
/// staleness check reads it back), and the previously loaded batch is
/// destroyed first (the swap frees — the preview-clip precedent).
/// false + a status line (aud_bake_buf) on every refusal: no backend,
/// no ctx, missing/unreadable file, or the gate's rejection (the
/// status's name says which). The Load button calls this; tests drive
/// it directly.
/// Example:
///     var s = editor::shell_new();
///     editor::aud_bake_load(s, "build/room.bin");
fn aud_bake_load(s: Shell&, path: const u8[:]) -> bool {
    if path.len == 0 { return aud_bake_fail(s, "no container path"); }
    if audio::backend() == audio::BACKEND_FALLBACK {
        return aud_bake_nobackend(s);
    }
    let ctx = aud_bake_ensure(s);
    if ctx == 0 { return aud_bake_fail(s, "phonon init refused"); }
    if !file_exists(path) {
        return aud_bake_fail(s, str("no such file: ", path));
    }
    var blob: u8[>..] = [];
    if !read_file(path, blob) {
        return aud_bake_fail(s, str("cannot read ", path));
    }
    if s.aud_bake_batch != 0 {
        audio::probe_destroy(s.aud_bake_batch);
        s.aud_bake_batch = 0;
    }
    let batch = audio::bake_load(ctx, blob);
    if batch == 0 {
        var msg: u8[>..] = [];
        format(msg, "load refused: ", aud_st_name(audio::last_status()));
        return aud_bake_fail(s, msg);
    }
    s.aud_bake_batch = batch;
    s.aud_bake_size = blob.len as u64;
    s.aud_bake_stale = 0;  // the refresh recomputes it next frame
    hier_buf_load(s.aud_bake_path, path);
    var ok: u8[>..] = [];
    format(ok, "loaded ", audio::probe_count(batch), " probes (", path, ")");
    s.aud_bake_status = AUD_BK_OK;
    hier_buf_load(s.aud_bake_buf, ok);
    return true;
}

/// Save the loaded batch + the editor's CURRENT hash triple to
/// `path` (the container bake_save_hashes writes: header + hash block
/// + phonon payload — re-stamping the triple with the editor's present
/// scene/materials/settings hashes is what makes the container's
/// staleness checkable). The buffer is sized from the loaded
/// container's size (the re-serialization is byte-identical — 224's
/// relocation equivalence — so the source file bounds the payload; a
/// growth past it retries by doubling, then reports rather than
/// truncating). false + a status line on every refusal.
/// Example:
///     var s = editor::shell_new();
///     editor::aud_bake_save(s, "build/room.bin");
fn aud_bake_save(s: Shell&, path: const u8[:]) -> bool {
    if path.len == 0 { return aud_bake_fail(s, "no container path"); }
    if audio::backend() == audio::BACKEND_FALLBACK {
        return aud_bake_nobackend(s);
    }
    if s.aud_bake_batch == 0 {
        return aud_bake_fail(s, "no batch loaded — load a container first");
    }
    if aud_bake_ensure(s) == 0 {
        return aud_bake_fail(s, "phonon init refused");
    }
    let hashes = aud_bake_hashes_now(s);
    var cap: i64 = 65536;
    let want: i64 = (s.aud_bake_size + 4096) as i64;
    if want > cap { cap = want; }
    var blob: u8[>..] = [];
    var n: u64 = 0;
    var tries: i32 = 0;
    while n == 0 && tries < 12 {
        blob = [];
        blob.resize(cap, 0);
        n = audio::bake_save_hashes(s.aud_bake_batch, hashes, blob);
        if n == 0 { cap = cap * 2; tries = tries + 1; }
    }
    if n == 0 {
        var msg: u8[>..] = [];
        format(msg, "save refused: ", aud_st_name(audio::last_status()));
        return aud_bake_fail(s, msg);
    }
    if !write_file_atomic(path, blob[0..n as i64]) {
        return aud_bake_fail(s, str("cannot write ", path));
    }
    s.aud_bake_size = n;
    var ok: u8[>..] = [];
    format(ok, "saved ", n, " bytes (", path, ")");
    s.aud_bake_status = AUD_BK_OK;
    hier_buf_load(s.aud_bake_buf, ok);
    return true;
}

/// Cancel any bake running on the panel's phonon ctx (bake_cancel is
/// per-context, both data types). The editor's own bakes are
/// synchronous (phonon's bakers block the caller + return void), so a
/// cancel from the editor's thread lands on an idle context: a benign
/// Ok (224's "bake_cancel idle" — the status line shows it). false =
/// refused (no backend / the shim's rejection — the status line says
/// which). The Cancel button calls this; tests drive it.
/// Example:
///     var s = editor::shell_new();
///     editor::aud_bake_cancel(s);
fn aud_bake_cancel(s: Shell&) -> bool {
    if audio::backend() == audio::BACKEND_FALLBACK {
        return aud_bake_nobackend(s);
    }
    if s.aud_bake_ctx == 0 {
        // Nothing ever posted here: the idle-cancel's benign shape
        // without standing up a ctx to cancel into.
        s.aud_bake_status = AUD_BK_OK;
        hier_buf_load(s.aud_bake_buf, "nothing to cancel (no bake context)");
        return true;
    }
    let st = audio::bake_cancel(s.aud_bake_ctx);
    if st != audio::Status.Ok {
        var msg: u8[>..] = [];
        format(msg, "cancel refused: ", aud_st_name(st));
        return aud_bake_fail(s, msg);
    }
    s.aud_bake_status = AUD_BK_OK;
    hier_buf_load(s.aud_bake_buf, "cancel: ok (no bake running)");
    return true;
}

// private: the Debug section's counter cache — the backend counters
// mirrored every visible frame (the "debug overlays match backend
// counters" surface: the cache is what the section displays, the test
// asserts it against the same backend reads). frames_rendered is a
// snapshot (the worker keeps counting — the cache is always <= the
// live read); commands_applied/events_dropped/active_sources are
// event-driven (stable between posts).
fn aud_dbg_refresh(s: Shell&, dev: u64) {
    s.aud_dbg_frames = audio::device_frames_rendered(dev);
    s.aud_dbg_cmds = audio::device_commands_applied(dev);
    s.aud_dbg_drops = audio::device_events_dropped(dev);
    let st = audio::mixer_state(dev);
    s.aud_dbg_active = st.active_sources;
    s.aud_dbg_underruns = st.underruns;
}

// private: the staleness flag's per-frame refresh — only while a
// batch is loaded (the triple's cost is the scene serialization; no
// batch, nothing to compare). The Bake section's warning line + the
// test read the flag ("stale-data warnings are visible").
fn aud_bake_refresh(s: Shell&) {
    if s.aud_bake_batch == 0 { s.aud_bake_stale = 0; return; }
    s.aud_bake_stale = if audio::bake_is_stale(s.aud_bake_batch,
                                               aud_bake_hashes_now(s))
                       { 1 } else { 0 };
}

/// The debug section's diagnostic sim: lazily creates the phonon ctx
/// + an EMPTY audio scene + the sim + one debug source, and sets the
/// listener to the defaults (origin, identity basis — the Listener's
/// defaults). Returns the sim handle, or 0 on a fallback build / a
/// refused create (last_status says why; the section's line shows
/// it). The scene is empty by design (the editor holds no bakeable
/// geometry), so the overlay reads the sim's own outputs at the debug
/// source's position — which the section makes editable. Handles ride
/// the process's life (no shell teardown exists). The tested surface.
/// Example:
///     var s = editor::shell_new();
///     let sim = editor::aud_sim_ensure(s);   // 0 without phonon
fn aud_sim_ensure(s: Shell&) -> u64 {
    if s.aud_sim == 0 {
        if s.aud_sim_ctx == 0 {
            s.aud_sim_ctx = audio::init(48000, 1024);
            if s.aud_sim_ctx == 0 { return 0; }
        }
        if s.aud_sim_scene == 0 {
            s.aud_sim_scene = audio::scene_create(s.aud_sim_ctx);
            if s.aud_sim_scene == 0 { return 0; }
            audio::scene_commit(s.aud_sim_scene);
        }
        s.aud_sim = audio::sim_create(s.aud_sim_ctx, s.aud_sim_scene, 1);
        if s.aud_sim == 0 { return 0; }
        s.aud_sim_src = audio::source_create(s.aud_sim);
        if s.aud_sim_src == 0 { s.aud_sim = 0; return 0; }
        audio::set_listener(s.aud_sim, audio::Listener { .. });
        audio::source_set(s.aud_sim, s.aud_sim_src,
                          vec3<f32> { s.aud_sim_px, s.aud_sim_py,
                                      s.aud_sim_pz });
        audio::sim_commit(s.aud_sim);
    }
    return s.aud_sim;
}

/// Push the section's current source position into the sim, commit,
/// and run the direct + reflections passes (synchronous — the editor's
/// main thread, not the audio worker: ADR-15's ownership note). 0 =
/// ran; -1 = no sim (ensure refused — last_status says why; a fallback
/// build always lands here). The Run button calls this; the readouts
/// refresh from the sim's outputs on the next frame.
/// Example:
///     var s = editor::shell_new();
///     editor::aud_sim_run(s);
fn aud_sim_run(s: Shell&) -> i32 {
    let sim = aud_sim_ensure(s);
    if sim == 0 { return -1; }
    audio::source_set(sim, s.aud_sim_src,
                      vec3<f32> { s.aud_sim_px, s.aud_sim_py,
                                  s.aud_sim_pz });
    audio::sim_commit(sim);
    audio::sim_run_direct(sim);
    audio::sim_run_reflections(sim);
    return 0;
}

/// The debug source's direct-sim readout (occlusion, distance
/// attenuation, air absorption, directivity) — zeros when no sim
/// exists (ensure refused; last_status says why). The Debug section
/// displays this; the test asserts it against the backend directly.
/// Example:
///     var s = editor::shell_new();
///     editor::aud_sim_run(s);
///     let d = editor::aud_sim_direct(s);
fn aud_sim_direct(s: Shell&) -> audio::DirectOutputs {
    if s.aud_sim == 0 { return audio::DirectOutputs { .. }; }
    return audio::direct_outputs(s.aud_sim, s.aud_sim_src);
}

/// The debug source's reflections readout (valid, channel count, IR
/// size) — zeros when no sim exists. The Debug section displays this.
/// Example:
///     var s = editor::shell_new();
///     editor::aud_sim_run(s);
///     let r = editor::aud_sim_refl(s);
fn aud_sim_refl(s: Shell&) -> audio::ReflectionOutputs {
    if s.aud_sim == 0 { return audio::ReflectionOutputs { .. }; }
    return audio::reflections_outputs(s.aud_sim, s.aud_sim_src);
}

// private: the bake settings form's variation name (the combo's
// preview + rows).
fn aud_bk_var_name(v: audio::BakeVariation) -> const u8[:] {
    if v == audio::BakeVariation.Reverb       { return "Reverb"; }
    if v == audio::BakeVariation.StaticSource { return "StaticSource"; }
    if v == audio::BakeVariation.StaticListener { return "StaticListener"; }
    if v == audio::BakeVariation.Dynamic      { return "Dynamic"; }
    return "Reverb";
}

// private: the Debug section — the backend counter overlay (the whole
// diagnostic surface in one place; the Device section's counters are
// the device's liveness, this mirrors them + the mixer's + the spatial
// attach) + the phonon sim's propagation readouts (occlusion/
// reflections at the editable debug source). Phonon-only half: a
// fallback build's line degrades to the status (R-AUDIO-13).
fn aud_draw_debug(s: Shell&, c: imgui::Context&, dev: u64) {
    if imgui::collapsing_header(c, "Debug",
                                imgui::TREE_NODE_DEFAULT_OPEN) == 0 { return; }
    var buf: u8[>..] = [];
    format(buf, "frames rendered: ", s.aud_dbg_frames);
    imgui::text(c, buf);
    buf = [];
    format(buf, "commands applied: ", s.aud_dbg_cmds);
    imgui::text(c, buf);
    buf = [];
    format(buf, "events dropped: ", s.aud_dbg_drops);
    imgui::text(c, buf);
    buf = [];
    format(buf, "active sources: ", s.aud_dbg_active);
    imgui::text(c, buf);
    buf = [];
    format(buf, "underruns: ", s.aud_dbg_underruns);
    imgui::text(c, buf);
    buf = [];
    format(buf, "spatial attached: ",
           if audio::device_spatial_attached(dev) { "yes" } else { "no" });
    imgui::text(c, buf);

    // The sim half (phonon only — the checkbox gates the lazy create).
    imgui::checkbox(c, "Spatial sim##audio", s.aud_sim_on);
    if s.aud_sim_on == 0 { return; }
    if aud_sim_ensure(s) == 0 {
        buf = [];
        format(buf, "sim: ", aud_st_name(audio::last_status()));
        imgui::text(c, buf);
        return;
    }
    // The debug source's position (the overlay's subject — drag it,
    // Run, and the attenuation follows).
    var px = s.aud_sim_px as f64;
    var py = s.aud_sim_py as f64;
    var pz = s.aud_sim_pz as f64;
    if imgui::drag_float(c, "Sim Src X", px, 1.0, 0.0, 0.0, INSP_FMT) != 0 {
        s.aud_sim_px = px as f32;
    }
    if imgui::drag_float(c, "Sim Src Y", py, 1.0, 0.0, 0.0, INSP_FMT) != 0 {
        s.aud_sim_py = py as f32;
    }
    if imgui::drag_float(c, "Sim Src Z", pz, 1.0, 0.0, 0.0, INSP_FMT) != 0 {
        s.aud_sim_pz = pz as f32;
    }
    if imgui::button(c, "Run##audio") != 0 { aud_sim_run(s); }

    // The readouts (the sim's own outputs — the overlay's payload).
    let d = aud_sim_direct(s);
    let r = aud_sim_refl(s);
    buf = [];
    format(buf, "occlusion: ");
    format_flt(buf, d.occlusion, 2);
    imgui::text(c, buf);
    buf = [];
    format(buf, "distance attenuation: ");
    format_flt(buf, d.distance_attenuation, 3);
    imgui::text(c, buf);
    buf = [];
    format(buf, "air absorption: ", d.air_absorption.x, " ",
           d.air_absorption.y, " ", d.air_absorption.z);
    imgui::text(c, buf);
    buf = [];
    format(buf, "directivity: ");
    format_flt(buf, d.directivity, 2);
    imgui::text(c, buf);
    buf = [];
    format(buf, "reflections: ",
           if r.valid { "valid" } else { "none" },
           " (", r.num_channels, " ch, ir ", r.ir_size, ")");
    imgui::text(c, buf);
}

// private: the Bake section — the container's path + transport
// (Load/Save/Cancel), the status line, the staleness warning
// (R-AUDIO-7's editor surface), the probe/progress/hash readouts, and
// the settings form the container's hash triple records.
fn aud_draw_bake(s: Shell&, c: imgui::Context&) {
    if imgui::collapsing_header(c, "Bake",
                                imgui::TREE_NODE_DEFAULT_OPEN) == 0 { return; }
    imgui::input_text(c, "Bake file##audio", s.aud_bake_path);
    if imgui::button(c, "Load##audio") != 0 {
        aud_bake_load(s, browser_trunc(s.aud_bake_path));
    }
    if imgui::button(c, "Save##audio") != 0 {
        aud_bake_save(s, browser_trunc(s.aud_bake_path));
    }
    if imgui::button(c, "Cancel##audio") != 0 { aud_bake_cancel(s); }
    if s.aud_bake_status != AUD_BK_NONE { imgui::text(c, s.aud_bake_buf); }

    if s.aud_bake_batch != 0 {
        // The staleness warning (the visible half of R-AUDIO-7's
        // stale detection: the flag the refresh computes + this line).
        if s.aud_bake_stale != 0 {
            imgui::text(c, "STALE — scene/materials/settings differ; re-bake");
        }
        var buf: u8[>..] = [];
        format(buf, "probes: ", audio::probe_count(s.aud_bake_batch));
        imgui::text(c, buf);
        buf = [];
        format(buf, "progress: ");
        format_flt(buf, audio::bake_progress(s.aud_bake_batch), 2);
        imgui::text(c, buf);
        let h = audio::bake_hashes(s.aud_bake_batch);
        buf = [];
        format(buf, "hash scene: ", h.scene);
        imgui::text(c, buf);
        buf = [];
        format(buf, "hash material: ", h.material);
        imgui::text(c, buf);
        buf = [];
        format(buf, "hash settings: ", h.settings);
        imgui::text(c, buf);
    }

    // The settings form (the drags/combo write the structs the
    // settings hash records — the form IS the settings).
    var r = s.aud_bake_refl;
    var sim_d = r.simulated_duration as f64;
    if imgui::drag_float(c, "Bake Sim Duration##audio", sim_d,
                         0.1, 0.0, 0.0, INSP_FMT) != 0 {
        r.simulated_duration = sim_d as f32;
    }
    var sav_d = r.saved_duration as f64;
    if imgui::drag_float(c, "Bake Saved Duration##audio", sav_d,
                         0.1, 0.0, 0.0, INSP_FMT) != 0 {
        r.saved_duration = sav_d as f32;
    }
    var ord = r.order;
    if imgui::drag_int(c, "Bake Order##audio", ord, 1.0, 0, 4) != 0 {
        r.order = ord;
    }
    var rays = r.num_rays;
    if imgui::drag_int(c, "Bake Rays##audio", rays, 1.0, 1, 512) != 0 {
        r.num_rays = rays;
    }
    var dif = r.num_diffuse_samples;
    if imgui::drag_int(c, "Bake Diffuse##audio", dif, 1.0, 0, 64) != 0 {
        r.num_diffuse_samples = dif;
    }
    var bnc = r.num_bounces;
    if imgui::drag_int(c, "Bake Bounces##audio", bnc, 1.0, 0, 32) != 0 {
        r.num_bounces = bnc;
    }
    var vprev: u8[48] = [0; 48];
    hier_buf_load(vprev, aud_bk_var_name(r.variation));
    if imgui::combo_begin(c, "Bake Variation##audio", vprev) == 1 {
        var isel: i32 = if r.variation == audio::BakeVariation.Reverb
                        { 1 } else { 0 };
        if imgui::selectable(c, "Reverb", isel) != 0 {
            r.variation = audio::BakeVariation.Reverb;
        }
        isel = if r.variation == audio::BakeVariation.StaticSource
               { 1 } else { 0 };
        if imgui::selectable(c, "StaticSource", isel) != 0 {
            r.variation = audio::BakeVariation.StaticSource;
        }
        isel = if r.variation == audio::BakeVariation.StaticListener
               { 1 } else { 0 };
        if imgui::selectable(c, "StaticListener", isel) != 0 {
            r.variation = audio::BakeVariation.StaticListener;
        }
        isel = if r.variation == audio::BakeVariation.Dynamic
               { 1 } else { 0 };
        if imgui::selectable(c, "Dynamic", isel) != 0 {
            r.variation = audio::BakeVariation.Dynamic;
        }
        imgui::combo_end(c);
    }
    s.aud_bake_refl = r;

    var p = s.aud_bake_pathp;
    var rad = p.radius as f64;
    if imgui::drag_float(c, "Bake Path Radius##audio", rad,
                         0.1, 0.0, 0.0, INSP_FMT) != 0 {
        p.radius = rad as f32;
    }
    var thr = p.threshold as f64;
    if imgui::drag_float(c, "Bake Path Threshold##audio", thr,
                         0.1, 0.0, 1.0, INSP_FMT) != 0 {
        p.threshold = thr as f32;
    }
    s.aud_bake_pathp = p;
}

/// The Audio panel (M9-T6, R-AUDIO-10/12/13): the editor's mixer
/// controls + the device-status readout + the persisted settings.
/// Three sections:
/// - Device: the panel device's backend (the R-AUDIO-13 degradation
///   made visible — "null (silent)" + the init log's reason), state,
///   sample rate, period, the two monotonic counters (frames rendered
///   = the liveness signal, commands applied, events dropped = the
///   R-AUDIO-16 drop policy made visible).
/// - Mixer: master gain/mute + buses 1..7 gain/mute/solo. The writes
///   ride the command ring (device_set_*); the readout is mixer_state
///   (the batched read — a field straddling an apply is the device's
///   read-only-inspection contract).
/// - Settings: Save/Load the profile's sidecar (aud_save/aud_load).
/// - Preview (c4, R-AUDIO-12's preview path): the .wav picker under
///   the browser's root + Loop/Play/Stop + the machine's state line.
///   The preview voice rides the panel device — the mixer edits above
///   are what you hear, with no game rebuild. The machine (POSTED ->
///   PLAYING -> STOPPING -> IDLE) advances every visible frame:
///   VoicePlayed pairs the token, voice_active retires the voice, and
///   the clip is freed only once no voice references its buffer.
/// - Debug (c5): the backend counter overlay (the cache aud_dbg_
///   refresh mirrors every visible frame) + the phonon sim's
///   propagation readouts at an editable debug source (phonon-only;
///   a fallback build degrades to a status line).
/// - Bake (c5): the container's path + Load/Save/Cancel, the status
///   line, the staleness warning (R-AUDIO-7's editor surface), the
///   probe/progress/hash readouts, and the settings form the hash
///   triple records.
/// The panel owns a silent device (created + started on the first
/// visible frame — the writes need the worker to apply them); the
/// editor is a long-running tool, so the device rides the process's
/// life (no shell teardown exists).
/// Example:
///     // draw_panels routes it
fn draw_audio(s: Shell&, c: imgui::Context&) {
    let dev = aud_dev_ensure(s);
    // The preview machine advances with the panel (the editor is the
    // event ring's only consumer — a hidden panel stops draining; the
    // ring's drop-newest policy bounds the backlog, R-AUDIO-13).
    aud_prev_advance(s, dev);
    // The Debug section's counter cache + the Bake section's staleness
    // flag refresh with the panel (the same visible-frame cadence).
    aud_dbg_refresh(s, dev);
    aud_bake_refresh(s);

    // --- Device status (R-AUDIO-13's visible degradation) --------------
    if imgui::collapsing_header(c, "Device",
                                imgui::TREE_NODE_DEFAULT_OPEN) != 0 {
        var buf: u8[>..] = [];
        if audio::device_backend(dev) == audio::DEVICE_BACKEND_REAL {
            format(buf, "backend: real");
        } else {
            format(buf, "backend: null (silent — see log)");
        }
        imgui::text(c, buf);
        buf = [];
        if audio::device_state(dev) == audio::DEVICE_STATE_RUNNING {
            format(buf, "state: running");
        } else {
            format(buf, "state: stopped");
        }
        imgui::text(c, buf);
        buf = [];
        format(buf, "sample rate: ", audio::device_sample_rate(dev),
               " Hz");
        imgui::text(c, buf);
        buf = [];
        format(buf, "period: ", audio::device_frame_size(dev),
               " frames");
        imgui::text(c, buf);
        buf = [];
        format(buf, "frames rendered: ",
               audio::device_frames_rendered(dev));
        imgui::text(c, buf);
        buf = [];
        format(buf, "commands applied: ",
               audio::device_commands_applied(dev));
        imgui::text(c, buf);
        buf = [];
        format(buf, "events dropped: ", audio::device_events_dropped(dev));
        imgui::text(c, buf);
    }

    // --- Mixer (R-AUDIO-10/12's bus levels) -----------------------------
    if imgui::collapsing_header(c, "Mixer",
                                imgui::TREE_NODE_DEFAULT_OPEN) != 0 {
        let st = audio::mixer_state(dev);
        // Master.
        var g = st.master_gain as f64;
        if imgui::drag_float(c, "Master Gain", g, 1.0, 0.0, INSP_NO_MAX,
                             INSP_FMT) != 0 {
            audio::device_set_master_gain(dev, g as f32);
        }
        var mm: i32 = if st.master_mute { 1 } else { 0 };
        if imgui::checkbox(c, "Master Mute", mm) != 0 {
            audio::device_set_master_mute(dev, mm != 0);
        }
        // Buses 1..7 (bus 0 is the master — its own row above). The
        // labels carry the bus number: ImGui keys drag state by label.
        var i: i32 = 1;
        while i < 8 {
            var lab: u8[>..] = [];
            format(lab, "Bus ", i, " Gain");
            var bg = st.bus_gain[i] as f64;
            if imgui::drag_float(c, lab, bg, 1.0, 0.0, INSP_NO_MAX,
                                 INSP_FMT) != 0 {
                audio::device_set_bus_gain(dev, i as u32, bg as f32);
            }
            lab = [];
            format(lab, "Bus ", i, " Mute");
            var bm: i32 = if st.bus_mute[i] { 1 } else { 0 };
            if imgui::checkbox(c, lab, bm) != 0 {
                audio::device_set_bus_mute(dev, i as u32, bm != 0);
            }
            lab = [];
            format(lab, "Bus ", i, " Solo");
            var bs: i32 = if st.bus_solo[i] { 1 } else { 0 };
            if imgui::checkbox(c, lab, bs) != 0 {
                audio::device_set_bus_solo(dev, i as u32, bs != 0);
            }
            i += 1;
        }
    }

    // --- Preview (R-AUDIO-12: the preview path, no game rebuild) --------
    if imgui::collapsing_header(c, "Preview",
                                imgui::TREE_NODE_DEFAULT_OPEN) != 0 {
        // The clip picker: the .wav files under the browser's root
        // (the listing is collected per frame — the browser panel's
        // one-frame pattern; a deleted file's load refuses at select).
        var wavs: u8[>..] = [];
        aud_prev_wavs(browser_root_of(s), wavs);
        let sel = browser_trunc(s.aud_prev_path);
        let nw = browser_line_count(wavs);
        if nw > 0 {
            var preview: u8[260] = [0; 260];
            if sel.len > 0 { hier_buf_load(preview, sel); }
            else { hier_buf_load(preview, "(select a clip)"); }
            if imgui::combo_begin(c, "Clip##audio", preview) == 1 {
                var i: i64 = 0;
                while i < nw {
                    let p = browser_line_at(wavs, i);
                    var is_sel: i32 = if p == sel { 1 } else { 0 };
                    if imgui::selectable(c, p, is_sel) != 0 {
                        aud_prev_select(s, p);
                    }
                    i += 1;
                }
                imgui::combo_end(c);
            }
        } else {
            imgui::text(c, "(no .wav files under the browser root)");
        }

        // The transport row.
        imgui::checkbox(c, "Loop##audio", s.aud_prev_loop);
        if imgui::button(c, "Play##audio") != 0 { aud_prev_play(s); }
        if imgui::button(c, "Stop##audio") != 0 { aud_prev_stop(s); }

        // The machine's state line (the pairing made visible: the
        // token posts, VoicePlayed pairs the voice, the retirement
        // gate lands IDLE).
        var buf: u8[>..] = [];
        if s.aud_prev_state == AUD_PREV_PLAYING {
            format(buf, "state: playing");
        } else if s.aud_prev_state == AUD_PREV_POSTED {
            format(buf, "state: posted");
        } else if s.aud_prev_state == AUD_PREV_STOPPING {
            format(buf, "state: stopping");
        } else {
            format(buf, "state: idle");
        }
        if sel.len > 0 {
            format(buf, " — ", browser_basename(sel));
        }
        imgui::text(c, buf);
    }

    // --- Debug (c5: the counter overlay + the sim readouts) ------------
    aud_draw_debug(s, c, dev);

    // --- Bake (c5: the container management + staleness) ---------------
    aud_draw_bake(s, c);

    // --- Settings (R-AUDIO-10's persistence) ----------------------------
    if imgui::collapsing_header(c, "Settings",
                                imgui::TREE_NODE_DEFAULT_OPEN) != 0 {
        aud_panel_save(s, c);
    }
}
