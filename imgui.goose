// imgui — Dear ImGui editor shim bindings (M6-T1, R-EDIT-14, ADR-09).
//
// The Goose-side surface over the engine's hand-rolled imgui shim
// (src/include/eng_imgui.h + src/editor/eng_imgui.cpp — a hand-written
// extern "C" over the vendored Dear ImGui v1.93.1-docking,
// vendor/imgui/): context lifecycle, the frame lifecycle, the
// event-ring input feed, the spike's widget seed, the per-command
// draw-data export, and the font atlas. Neither upstream ImGui backend
// is compiled (ADR-09): input rides the engine's event ring
// (feed_event below), and rendering rides the engine's frame graph —
// the exported commands draw through render.goose's imgui_pipeline /
// imgui_draw (the imgui pass, shaders/passes/imgui.slang).
//
// Frame lifecycle (once per frame — the editor shell's frame loop or a
// test):
//
//     frame_start(ctx, w, h, dt)    — display size + NewFrame
//     feed_event(ctx, ev) ...       — pump()'s events, in order
//     begin/text/button/.../end     — widgets
//     frame_render(ctx)             — ImGui::Render()
//     draw_cmd_fetch(ctx, i, info)  — per-command export
//     render::imgui_draw(...)       — record the command (render.goose)
//
// The font atlas bakes once (font_atlas_fetch), uploads through
// assets::texture_upload_rgba (srgb = false — glyph coverage data, not
// albedo), and its handle binds to every draw without a custom
// texture ID (draw_cmd_tex_id — the M6-T3 viewport image carries the
// engine's texture handle; render::imgui_draw requires a nonzero,
// waited texture + sampler per call).
//
// Main-thread only (engine.build: main_thread_only = true) — the shim's
// context table and this module's scratch buffers are single-threaded.
namespace imgui;

import std;    // min/format (the render.goose log pattern)
import os;     // write_stderr — the log facade's stderr (render.goose pattern)
import engine; // Event — feed_event's input (sibling-module pattern, input.goose)

/// Module name, for import verification and diagnostics.
/// Example:
///     let n = imgui::name();   // "imgui"
fn name() -> u8[:] { "imgui" }

// The shim's error codes (eng_window.h; C macros do not cross into
// Goose — the same values render.goose declares).
const ERR_OK:      i32 = 0;
const ERR_BAD_ARG: i32 = -2;

// ImGui enum values the shell's surface mirrors (imgui.h; C enums do
// not cross into Goose — the constants' rule). Bump rule: re-check
// against vendor/imgui/imgui.h when ImGui is bumped
// (vendor/imgui/README.md).
const DIR_LEFT:  i32 = 0;   // ImGuiDir_Left  (dock_builder_split)
const DIR_RIGHT: i32 = 1;   // ImGuiDir_Right
const DIR_UP:    i32 = 2;   // ImGuiDir_Up
const DIR_DOWN:  i32 = 3;   // ImGuiDir_Down

// ImGuiDockNodeFlags_PassthruCentralNode (1 << 3): the central node
// renders nothing and lets input through — the viewport area (the
// shell docks its panels around it; M6-T3's viewport renders there).
const DOCK_NODE_PASSTHRU_CENTRAL: i32 = 8;

extern fn eng_last_error_into(out: u8[:]) -> i64 = "eng_last_error_into";

// The shim's last error message (the render.goose pattern: C copies up
// to the buffer's length, returns the full length).
/// Example:
///     let e = imgui::last_error();   // "" when nothing failed
fn last_error() -> u8[>..] {
    var text: u8[>..] = [];
    text.resize(256, 0);
    let n = eng_last_error_into(text);
    text.resize(min(n, 256));
    return text;
}

// private: the module's own failure logging — games read failures via
// last_error.
// Log an imgui failure reason to stderr (the render.goose pattern —
// stderr keeps test stdout comparisons clean).
fn log(prefix: const u8[:], reason: const u8[:]) {
    var line: u8[>..] = [];
    format(line, "imgui: ", prefix, reason, "\n");
    write_stderr(line);
}

// === Context ============================================================================

/// A Dear ImGui context (IO + default fonts). ctx == 0 means creation
/// failed; error holds the reason ("" on success). The engine's model
/// is one context per process (the editor); the shim's table allows a
/// few (headroom for tests). Destroy after the last frame
/// (context_destroy); invalid/double-destroy is a safe no-op (the
/// handle convention).
/// Example:
///     var c = imgui::context_create();
///     if c.ctx == 0 { print("imgui: ", c.error); exit(1); }
struct Context {
    ctx:   u64,
    error: u8[>..],
}

/// Create an ImGui context (IO + default fonts; no imgui.ini — the
/// editor shell owns layout persistence, R-EDIT-13/M6-T2).
/// Example:
///     var c = imgui::context_create();
fn context_create() -> Context {
    return context_create_scaled(1.0);
}

/// Bake a font at the display's pixel density before uploading the atlas.
/// Example:
///     var c = imgui::context_create_scaled(2.0);
fn context_create_scaled(scale: f32) -> Context {
    var c = Context { ctx: 0, error: [] };
    c.ctx = eng_imgui_create_scaled(scale);
    if c.ctx == 0 {
        c.error = last_error();
        log("context creation failed", c.error);
    }
    return c;
}

/// Destroy a context; destroying twice is safe.
/// Example:
///     var c = imgui::context_create();
///     imgui::context_destroy(c);
fn context_destroy(c: Context&) {
    if c.ctx != 0 {
        eng_imgui_destroy(c.ctx);
        c.ctx = 0;
    }
}

// === Frame lifecycle =======================================================================

/// Begin a frame: sets the display size (pixels) + delta time (seconds)
/// and calls ImGui::NewFrame. Once per frame, before the widgets; feed
/// input + build widgets between frame_start and frame_render.
/// ERR_BAD_ARG on a bad context / non-positive size.
/// Example:
///     var c = imgui::context_create();
///     var fb_w: i32 = 1280;
///     var fb_h: i32 = 720;
///     var dt: f32 = 0.016;
///     imgui::frame_start(c, fb_w, fb_h, dt);
fn frame_start(c: Context&, width: i32, height: i32, dt: f32) -> i32 {
    return eng_imgui_frame_start(c.ctx, width, height, dt);
}

/// End a frame: ImGui::Render() — finalizes the draw data (valid until
/// the next frame_start). The draw_cmd_* export reads it.
/// Example:
///     var c = imgui::context_create();
///     imgui::frame_render(c);
fn frame_render(c: Context&) -> i32 {
    return eng_imgui_frame_render(c.ctx);
}

/// Docking (io.ConfigFlags |= ImGuiConfigFlags_DockingEnable —
/// R-EDIT-14's dockable panels). Call before the context's first
/// frame_start (the dock-space structures build on it); on/off both
/// directions.
/// Example:
///     var c = imgui::context_create();
///     imgui::set_docking(c, 1);
fn set_docking(c: Context&, on: i32) -> i32 {
    return eng_imgui_set_docking(c.ctx, on);
}

/// Next window's position (pixels) — ImGui's SetNextWindowPos,
/// FirstUseEver condition: the window keeps its user-moved position
/// afterwards (layout persistence is the editor shell's job,
/// R-EDIT-13/M6-T2). Call right before begin.
/// Example:
///     var c = imgui::context_create();
///     imgui::set_next_window_pos(c, 10, 10);
fn set_next_window_pos(c: Context&, x: f32, y: f32) -> i32 {
    return eng_imgui_set_next_window_pos(c.ctx, x, y);
}

/// Next window's size (pixels) — SetNextWindowSize, FirstUseEver (the
/// same persistence rule as set_next_window_pos).
/// Example:
///     var c = imgui::context_create();
///     imgui::set_next_window_size(c, 200, 150);
fn set_next_window_size(c: Context&, w: f32, h: f32) -> i32 {
    return eng_imgui_set_next_window_size(c.ctx, w, h);
}

// === Input feed (the engine's event ring) ================================================
//
// The window shim queues GLFW-coded events (eng_window.h's table) and
// pump() decodes them into engine::Event; feed_event maps each onto
// ImGui's input queue (io.Add*Event, the 1.91.5+ model — ADR-09: the
// window shim owns the GLFW callbacks, so imgui_impl_glfw's callback
// model would fight the engine's input ownership). Call between
// frame_start and frame_render, in event order. The individual feeders
// are exported for synthetic input (tests drive sequences directly —
// the input.goose pattern).

/// Cursor position, window coordinates (CURSOR events).
/// Example:
///     var c = imgui::context_create();
///     imgui::mouse_pos(c, 100.0, 50.0);
fn mouse_pos(c: Context&, x: f32, y: f32) -> i32 {
    return eng_imgui_mouse_pos(c.ctx, x, y);
}

/// Mouse button: `button` = GLFW's (0 left, 1 right, 2 middle; the
/// shim maps onto ImGuiMouseButton), `down` = GLFW's action (0
/// release, 1 press, 2 repeat — nonzero = press).
/// Example:
///     var c = imgui::context_create();
///     imgui::mouse_button(c, 0, 1);   // left press
fn mouse_button(c: Context&, button: i32, down: i32) -> i32 {
    return eng_imgui_mouse_button(c.ctx, button, down);
}

/// Key: `glfw_key` = the event ring's GLFW key code (the shim's table
/// maps it; unmapped codes are ignored — eng_imgui.h), `down` =
/// GLFW's action (nonzero = press).
/// Example:
///     var c = imgui::context_create();
///     imgui::key(c, 342, 1);          // LeftAlt press
fn key(c: Context&, glfw_key: i32, down: i32) -> i32 {
    return eng_imgui_key(c.ctx, glfw_key, down);
}

/// Text input: a UTF-32 codepoint (CHAR events; out-of-Unicode values
/// are ignored like unknown keys — input robustness).
/// Example:
///     var c = imgui::context_create();
///     imgui::char(c, 65);             // 'A'
fn char(c: Context&, codepoint: i32) -> i32 {
    return eng_imgui_char(c.ctx, codepoint);
}

/// Scroll deltas (SCROLL events; ImGui's wheel signs match GLFW's).
/// Example:
///     var c = imgui::context_create();
///     imgui::scroll(c, 0.0, -1.0);    // scroll down
fn scroll(c: Context&, x: f32, y: f32) -> i32 {
    return eng_imgui_scroll(c.ctx, x, y);
}

/// Fold one pump() event into the context's ImGui input queue: Cursor
/// -> mouse_pos, MouseButton/Key -> the button/key feeders (the action
/// passes through — nonzero = press, repeat included), Char -> char,
/// Scroll -> scroll. Events with no ImGui counterpart (Closed/Resized/
/// Unknown) are ignored. ERR_BAD_ARG only from a bad context.
/// Example (the editor shell's frame loop):
///     var c = imgui::context_create();
///     var w = engine::window();
///     let n = engine::pump(w);
///     for i in 0..n { imgui::feed_event(c, w.events[i]); }
fn feed_event(c: Context&, ev: engine::Event) -> i32 {
    match ev {
        Cursor cu => { return mouse_pos(c, cu.x, cu.y); },
        MouseButton b => {
            // The mods snapshot rides every key/mouse event — feed it
            // first so io.Key* reflects the held state at click time
            // (the panels' Ctrl+Click multi-select reads it).
            set_mods(c, b.mods);
            return mouse_button(c, b.button, b.action);
        },
        Key k => {
            set_mods(c, k.mods);
            return key(c, k.key, k.action);
        },
        Char ch => { return char(c, ch.codepoint); },
        Scroll s => { return scroll(c, s.x, s.y); },
        _ => { return ERR_OK; },
    }
}

// === Widgets (the spike's seed; the shell's surface is below) ==============================

/// Begin a window (`name`). ImGui's Begin contract: 1 = visible (draw
/// the contents), 0 = collapsed — end must still be called either way
/// (the pair brackets the frame's widgets). ERR_BAD_ARG on a bad
/// context / empty name.
/// Example:
///     var c = imgui::context_create();
///     if imgui::begin(c, "Debug") != 0 { imgui::text(c, "hello"); }
///     imgui::end(c);
fn begin(c: Context&, name: const u8[:]) -> i32 {
    return eng_imgui_begin(c.ctx, name);
}

/// End the current window (balances begin).
/// Example:
///     var c = imgui::context_create();
///     imgui::end(c);
fn end(c: Context&) {
    eng_imgui_end(c.ctx);
}

/// Display text (UTF-8).
/// Example:
///     var c = imgui::context_create();
///     imgui::text(c, "frame budget: 3.2ms");
fn text(c: Context&, s: const u8[:]) -> i32 {
    return eng_imgui_text(c.ctx, s);
}

/// A button; returns 1 when clicked this frame.
/// Example:
///     var c = imgui::context_create();
///     var reloading = false;
///     if imgui::button(c, "Reload") != 0 { reloading = true; }
fn button(c: Context&, label: const u8[:]) -> i32 {
    return eng_imgui_button(c.ctx, label);
}

/// A checkbox bound to `v` (in/out: the checked state); returns 1 when
/// the user toggled it this frame.
/// Example:
///     var c = imgui::context_create();
///     var show_grid: i32 = 1;
///     imgui::checkbox(c, "Show grid", show_grid);
fn checkbox(c: Context&, label: const u8[:], v: i32&) -> i32 {
    return eng_imgui_checkbox(c.ctx, label, v);
}

/// A horizontal separator.
/// Example:
///     var c = imgui::context_create();
///     imgui::separator(c);
fn separator(c: Context&) -> i32 {
    return eng_imgui_separator(c.ctx);
}

// === Viewport image (M6-T3, R-EDIT-2) =====================================================
//
// The 3D viewport's display surface: the scene renders offscreen (an
// HDR target the post chain tonemaps to LDR) and the LDR target shows
// up as an ImGui image. The image carries the engine's texture handle
// as its texture ID; the draw export surfaces the ID per command
// (draw_cmd_tex_id) and the draw loop binds that handle — the engine's
// imgui pass has no other texture path.

/// Image widget: a `w` x `h` pixel quad of texture `tex_id` (uv 0..1)
/// at the current cursor position (call between begin/end). tex_id:
/// the app's texture identifier — the engine's texture handle for the
/// viewport image (it surfaces in draw_cmd_tex_id at draw time; the
/// engine's imgui draw binds it). 0 = ImTextureID_Invalid: the command
/// still emits and the draw loop binds the font atlas, so the quad
/// reads white. ERR_BAD_ARG on a bad context.
/// Example:
///     var c = imgui::context_create();
///     var ldr_tex: i64 = 1;   // a loaded texture's handle (assets)
///     var avail = imgui::ContentSize { w: 0.0, h: 0.0 };
///     imgui::image(c, ldr_tex, avail.w, avail.h);
fn image(c: Context&, tex_id: i64, w: f32, h: f32) -> i32 {
    return eng_imgui_image(c.ctx, tex_id, w, h);
}

/// Background-drawlist image: an exact screen-pixel rect
/// (x0,y0)-(x1,y1) with no window around it (no title bar/padding/
/// clip — the rect is what lands): the viewport's test path and the
/// future gizmo/debug-overlay layer. Same tex_id contract as image.
/// A degenerate rect (x1 <= x0 or y1 <= y0) is a clean no-op
/// (ERR_OK — nothing to draw). ERR_BAD_ARG on a bad context.
/// Example:
///     var c = imgui::context_create();
///     var ldr_tex: i64 = 1;   // a loaded texture's handle (assets)
///     var W: i32 = 1280;
///     var H: i32 = 720;
///     imgui::bg_image(c, ldr_tex, 0.0, 0.0, W, H);
fn bg_image(c: Context&, tex_id: i64, x0: f32, y0: f32,
            x1: f32, y1: f32) -> i32 {
    return eng_imgui_bg_image(c.ctx, tex_id, x0, y0, x1, y1);
}

/// The current window's remaining content-region size (pixels —
/// GetContentRegionAvail): the viewport window sizes its image to
/// this (the image fills its dock node). Call between begin/end.
/// ERR_BAD_ARG on a bad context.
/// Example:
///     var c = imgui::context_create();
///     var sz = imgui::ContentSize { w: 0, h: 0 };
///     imgui::content_avail(c, sz);
///     imgui::image(c, ldr_tex, sz.w, sz.h);
struct ContentSize {
    w: f32,
    h: f32,
}

/// Fill `out` with the content region's remaining size (see above).
/// Example:
///     var c = imgui::context_create();
///     var sz = imgui::ContentSize { w: 0.0, h: 0.0 };
///     imgui::content_avail(c, sz);   // sz.w / sz.h: the region left
fn content_avail(c: Context&, out: ContentSize&) -> i32 {
    var w: f32 = 0;
    var h: f32 = 0;
    let r = eng_imgui_content_avail(c.ctx, w, h);
    if r == ERR_OK {
        out.w = w;
        out.h = h;
    }
    return r;
}

/// A screen-pixel position (GetCursorScreenPos' output shape).
struct CursorPos {
    x: f32,
    y: f32,
}

/// The current window's cursor position in SCREEN coordinates
/// (GetCursorScreenPos): called right after begin (before any widget)
/// this is the content region's top-left — the rect the viewport's
/// image lands in (the app's mouse -> viewport-pixel mapping for
/// picking/gizmos, M6-T4). Call between begin/end.
/// Example:
///     var c = imgui::context_create();
///     var p = imgui::CursorPos { x: 0.0, y: 0.0 };
///     imgui::begin(c, "Viewport");
///     imgui::cursor_screen_pos(c, p); // the image's top-left
fn cursor_screen_pos(c: Context&, out: CursorPos&) -> i32 {
    var x: f32 = 0;
    var y: f32 = 0;
    let r = eng_imgui_cursor_screen_pos(c.ctx, x, y);
    if r == ERR_OK {
        out.x = x;
        out.y = y;
    }
    return r;
}

// === Hierarchy-panel widgets (M6-T5, R-EDIT-3) ========================================
//
// The tree view / click / highlight / text-field / drag-and-drop
// surface the hierarchy panel draws with (the asset browser reuses it
// when it lands). All need a current window: call between begin/end.

// The TreeNodeEx flag bits (the raw ImGuiTreeNodeFlags values): a leaf
// has no arrow and is always "open"; OpenOnArrow moves the toggle to
// the arrow (the label click selects instead); DefaultOpen shows the
// node open on its first frame (Unity's hierarchy starts expanded —
// and the open -> tree_pop pairing then runs from frame one);
// NoTreePushOnOpen skips the id-scope push (a leaf with it needs no
// TreePop — the flat search rows); SpanAvailWidth extends the hit box
// to the window's right edge.
const TREE_NODE_LEAF:          i32 = 256;  // 1 << 8
const TREE_NODE_OPEN_ON_ARROW: i32 = 128;  // 1 << 7
const TREE_NODE_DEFAULT_OPEN:  i32 = 32;   // 1 << 5
const TREE_NODE_NO_PUSH:       i32 = 8;    // 1 << 3
const TREE_NODE_SPAN_AVAIL:    i32 = 2048; // 1 << 11

// The style-color slots the panels push (ImGuiCol's first entries):
// Text = 0 tints the rows' labels (the selection highlight).
const COL_TEXT: i32 = 0;

/// A tree node (the raw ImGuiTreeNodeEx): `flags` = the TREE_NODE_*
/// bits. Returns 1 when the node is open — the caller iterates its
/// children and calls tree_pop; 0 when closed. Negative = error (bad
/// ctx / over-long label).
/// Example:
///     var c = imgui::context_create();
///     if imgui::tree_node_ex(c, "Assets", imgui::TREE_NODE_OPEN_ON_ARROW) != 0 {
///         imgui::text(c, "  player.mesh");
///         imgui::tree_pop(c);
///     }
fn tree_node_ex(c: Context&, label: const u8[:], flags: i32) -> i32 {
    return eng_imgui_tree_node_ex(c.ctx, label, flags);
}

/// Closes the tree node the previous tree_node_ex opened.
/// Example:
///     var c = imgui::context_create();
///     if imgui::tree_node_ex(c, "Assets", 0) > 0 {
///         imgui::tree_pop(c);
///     }
fn tree_pop(c: Context&) {
    eng_imgui_tree_pop(c.ctx);
}

/// Was the last item hovered and clicked (IsItemClicked)? 1 = yes —
/// the tree rows' click-to-select (a node's label click toggles it too
/// unless TREE_NODE_OPEN_ON_ARROW is set). Negative = error.
/// Example:
///     var c = imgui::context_create();
///     let clicked = imgui::is_item_clicked(c);   // 1 = clicked
fn is_item_clicked(c: Context&) -> i32 {
    return eng_imgui_is_item_clicked(c.ctx);
}

/// Pushes a style color (PushStyleColor): the rows' labels tint with
/// COL_TEXT while the selection highlight is up. Pop in pairs.
/// Example:
///     var c = imgui::context_create();
///     imgui::push_style_color(c, imgui::COL_TEXT, 1.0, 1.0, 1.0, 1.0);
fn push_style_color(c: Context&, idx: i32, r: f32, g: f32, b: f32,
                    a: f32) -> i32 {
    return eng_imgui_push_style_color(c.ctx, idx, r, g, b, a);
}

/// Pops the style color (see push_style_color).
/// Example:
///     var c = imgui::context_create();
///     imgui::push_style_color(c, imgui::COL_TEXT, 1.0, 1.0, 1.0, 1.0);
///     imgui::pop_style_color(c);
fn pop_style_color(c: Context&) -> i32 {
    return eng_imgui_pop_style_color(c.ctx);
}

/// An editable text field (InputText): `buf` is the caller's writable
/// byte buffer — NUL-terminated in place, edited in place, up to its
/// len bytes (the caller keeps the capacity; the string reads back from
/// buf up to its first NUL). Returns 1 when the field edited this
/// frame, 0 when not; negative = error.
/// Example:
///     var c = imgui::context_create();
///     var q: u8[>..] = [102, 105, 108, 116, 101, 114, 0]; // "filter\0"
///     imgui::input_text(c, "Filter##hier", q);
fn input_text(c: Context&, label: const u8[:], buf: u8[:]) -> i32 {
    return eng_imgui_input_text(c.ctx, label, buf);
}

/// The drag source's begin (BeginDragDropSource): call after the row
/// item; returns 1 when the drag started — the caller must then set the
/// payload and call end_drag_drop_source. Negative = error.
/// Example:
///     var c = imgui::context_create();
///     if imgui::begin_drag_drop_source(c) == 1 {
///         imgui::set_drag_payload(c, "HIER", 42);
///         imgui::end_drag_drop_source(c);
///     }
fn begin_drag_drop_source(c: Context&) -> i32 {
    return eng_imgui_begin_drag_drop_source(c.ctx);
}

/// Sets the drag payload (SetDragDropPayload): the type string (<= 32
/// chars; the panels use "HIER") + the i64 data (the entity handle).
/// 1 = set; negative = error.
/// Example:
///     // between a started source's begin and end:
///     var c = imgui::context_create();
///     imgui::set_drag_payload(c, "HIER", 42);   // the entity handle
fn set_drag_payload(c: Context&, typ: const u8[:], data: i64) -> i32 {
    return eng_imgui_set_drag_payload(c.ctx, typ, data);
}

/// Ends the drag source (EndDragDropSource — only after
/// begin_drag_drop_source returned 1).
/// Example:
///     var c = imgui::context_create();
///     if imgui::begin_drag_drop_source(c) == 1 {
///         imgui::set_drag_payload(c, "HIER", 42);
///         imgui::end_drag_drop_source(c);
///     }
fn end_drag_drop_source(c: Context&) {
    eng_imgui_end_drag_drop_source(c.ctx);
}

/// The drag target's begin (BeginDragDropTarget): call after the row
/// item; returns 1 when the target is active — the caller must then
/// accept and call end_drag_drop_target. Negative = error.
/// Example:
///     var c = imgui::context_create();
///     if imgui::begin_drag_drop_target(c) == 1 {
///         let src = imgui::accept_drag_payload(c, "HIER");
///         imgui::end_drag_drop_target(c);
///     }
fn begin_drag_drop_target(c: Context&) -> i32 {
    return eng_imgui_begin_drag_drop_target(c.ctx);
}

/// Accepts a payload of `typ`: its i64 data, or -1 when absent
/// (AcceptDragDropPayload).
/// Example:
///     var c = imgui::context_create();
///     if imgui::begin_drag_drop_target(c) == 1 {
///         let src = imgui::accept_drag_payload(c, "HIER");   // -1 = none
///         imgui::end_drag_drop_target(c);
///     }
fn accept_drag_payload(c: Context&, typ: const u8[:]) -> i64 {
    return eng_imgui_accept_drag_payload(c.ctx, typ);
}

/// Ends the drag target (EndDragDropTarget — only after
/// begin_drag_drop_target returned 1).
/// Example:
///     var c = imgui::context_create();
///     if imgui::begin_drag_drop_target(c) == 1 {
///         let src = imgui::accept_drag_payload(c, "HIER");
///         imgui::end_drag_drop_target(c);
///     }
fn end_drag_drop_target(c: Context&) {
    eng_imgui_end_drag_drop_target(c.ctx);
}

// === Inspector-panel widgets (M6-T6, R-EDIT-4) ==========================================
//
// The typed field editors + the combo/selectable pair — the inspector's
// sections build on these (the asset browser reuses them when it
// lands). drag_float/drag_int bound their drag with [min, max]
// (min >= max: no bounds); the write path clamps again (the tested
// one). combo_begin returns 1 when open — submit the selectables and
// call combo_end (ImGui's contract: 0 = closed, no end).

/// A drag+text field bound to a double (DragScalar Double): drag (or
/// Ctrl+Click for text input) adjusts `v` in place; [min, max] bound
/// the drag (min >= max: no bounds); `format` the display/parse format
/// ("" : ImGui's default). Returns 1 when changed this frame.
/// Example:
///     var c = imgui::context_create();
///     var px: f64 = 1.0;
///     var changed = false;
///     if imgui::drag_float(c, "Pos X", px, 1.0, 0.0, 0.0, "%.3f") != 0 { changed = true; }
fn drag_float(c: Context&, label: const u8[:], v: f64&, speed: f32,
              min: f64, max: f64, format: const u8[:]) -> i32 {
    return eng_imgui_drag_double(c.ctx, label, v, speed, min, max,
                                 format);
}

/// The int sibling (DragScalar S32) — layer/flags fields. Returns 1
/// when changed.
/// Example:
///     var c = imgui::context_create();
///     var layer: i32 = 0;
///     var changed = false;
///     if imgui::drag_int(c, "Layer", layer, 1.0, -1, 1023) != 0 { changed = true; }
fn drag_int(c: Context&, label: const u8[:], v: i32&, speed: f32,
            min: i32, max: i32) -> i32 {
    return eng_imgui_drag_i32(c.ctx, label, v, speed, min, max);
}

/// A color editor (ColorEdit3): `col` is 3 editable RGB floats, in
/// place. Returns 1 when changed.
/// Example:
///     var c = imgui::context_create();
///     var col: f32[3] = [1.0, 0.5, 0.25];
///     imgui::color_edit3(c, "Color", col);   // edited in place
fn color_edit3(c: Context&, label: const u8[:], col: f32[:]) -> i32 {
    return eng_imgui_color_edit3(c.ctx, label, col);
}

/// A history graph (PlotLines): `values` is the sample ring, oldest
/// first (len 0 draws an empty graph); vmin/vmax are the scale bounds
/// (equal = ImGui's autoscale). The frame size is fixed (full width x
/// 60 px — the profiler overlay's row height); the caller owns the
/// layout. 1 = submitted (PlotLines' own bool is a click flag a graph
/// has no use for).
/// Example:
///     var c = imgui::context_create();
///     var vals: f32[4] = [0.0, 1.0, 2.0, 1.0];
///     imgui::plot_lines(c, "frame ms", vals, 0.0, 33.0);
fn plot_lines(c: Context&, label: const u8[:], values: f32[:],
              vmin: f32, vmax: f32) -> i32 {
    return eng_imgui_plot_lines(c.ctx, label, values, vmin, vmax);
}

/// A child window (BeginChild): a scrollable region inside the current
/// window — the console's entry list. `id` names it (##-prefixed ids
/// stay out of the label system); w/h are the frame_size (0 = fill
/// the window's remainder — the console's shape). The scrollbar appears
/// when the content overflows. 1 = open (a child never collapses);
/// negative = error (close the end_child pair on error paths).
/// Example:
///     var c = imgui::context_create();
///     if imgui::begin_child(c, "##log", 0.0, 0.0) > 0 {
///         imgui::text(c, "row");
///         imgui::end_child(c);
///     }
fn begin_child(c: Context&, id: const u8[:], w: f32, h: f32) -> i32 {
    return eng_imgui_begin_child(c.ctx, id, w, h);
}

/// Closes the child window the previous begin_child opened.
/// Example:
///     var c = imgui::context_create();
///     if imgui::begin_child(c, "##log", 0.0, 0.0) > 0 {
///         imgui::end_child(c);
///     }
fn end_child(c: Context&) {
    eng_imgui_end_child(c.ctx);
}

/// Scroll so the next submitted item stays visible (SetScrollHereY):
/// the console's follow-the-tail — call it after the last row while
/// following. 1 = submitted; negative = error.
/// Example:
///     var c = imgui::context_create();
///     imgui::set_scroll_here_y(c);   // after the last row, while following
fn set_scroll_here_y(c: Context&) -> i32 {
    return eng_imgui_set_scroll_here_y(c.ctx);
}

/// Put the next item on the same line as the previous one (SameLine):
/// the console toolbar's horizontal layout. `offset` 0 = the default
/// style gap. 1 = submitted; negative = error.
/// Example:
///     var c = imgui::context_create();
///     imgui::button(c, "Clear");
///     imgui::same_line(c, 0.0);
///     imgui::button(c, "Copy");
fn same_line(c: Context&, offset: f32) -> i32 {
    return eng_imgui_same_line(c.ctx, offset);
}

/// Replace the system clipboard's text with `text` (any length — the
/// shim NUL-terminates a private copy for the call). 1 = set; negative
/// = error. The console's Copy button.
/// Example:
///     var c = imgui::context_create();
///     const lines: u8[:] = "line 1\nline 2";
///     imgui::set_clipboard(c, lines);
fn set_clipboard(c: Context&, text: const u8[:]) -> i32 {
    return eng_imgui_set_clipboard(c.ctx, text);
}

/// The system clipboard's text (the Copy button's round-trip; tests
/// read it back). An empty clipboard reads as an empty array.
/// Example:
///     var c = imgui::context_create();
///     let text = imgui::clipboard(c);
fn clipboard(c: Context&) -> u8[>..] {
    var out: u8[>..] = [];
    out.resize(4096, 0);
    let n = eng_imgui_clipboard_into(c.ctx, out);
    if n < 0 { return []; }
    out.resize(min(n, 4096));
    return out;
}

/// A collapsing header (CollapsingHeader): `flags` carries the raw
/// ImGuiTreeNodeFlags bits (TREE_NODE_DEFAULT_OPEN: the section starts
/// open — the inspector's sections do). 1 = open (draw the contents)
/// — the section chrome. No TreePop.
/// Example:
///     var c = imgui::context_create();
///     if imgui::collapsing_header(c, "Transform", imgui::TREE_NODE_DEFAULT_OPEN) != 0 {
///         imgui::text(c, "  pos: 0, 0, 0");
///     }
fn collapsing_header(c: Context&, label: const u8[:], flags: i32) -> i32 {
    return eng_imgui_collapsing_header(c.ctx, label, flags);
}

/// Opens a combo (BeginCombo): `preview` shows the current choice (a
/// NUL-terminated buffer's slice — read up to its NUL). Returns 1 when
/// open — submit the items (selectable) and call combo_end; 0 when
/// closed (do NOT call combo_end — ImGui's contract); negative on
/// error (guard with == 1, never != 0).
/// Example:
///     var c = imgui::context_create();
///     if imgui::combo_begin(c, "Mesh", "cube") == 1 {
///         imgui::selectable(c, "cube", 1);
///         imgui::combo_end(c);
///     }
fn combo_begin(c: Context&, label: const u8[:], preview: const u8[:]) -> i32 {
    return eng_imgui_combo_begin(c.ctx, label, preview);
}

/// A selectable row inside an open combo: `selected` highlights the
/// current choice; 1 = clicked (the caller records the choice).
/// Example:
///     var c = imgui::context_create();
///     var choice = 0;
///     if imgui::combo_begin(c, "Mesh", "cube") == 1 {
///         if imgui::selectable(c, "cube", 1) == 1 { choice = 1; }
///         imgui::combo_end(c);
///     }
fn selectable(c: Context&, label: const u8[:], selected: i32) -> i32 {
    return eng_imgui_selectable(c.ctx, label, selected);
}

/// Closes an open combo (EndCombo) — only after combo_begin returned 1.
/// Example:
///     var c = imgui::context_create();
///     if imgui::combo_begin(c, "Mesh", "cube") == 1 {
///         imgui::combo_end(c);
///     }
fn combo_end(c: Context&) {
    eng_imgui_combo_end(c.ctx);
}

/// The held-modifier state (io.KeyCtrl — the panels' Ctrl+Click
/// multi-select): 1 = Ctrl held at the last fed key/mouse event.
/// Example:
///     var c = imgui::context_create();
///     let ctrl = imgui::key_ctrl(c);   // 1 = Ctrl held
fn key_ctrl(c: Context&) -> i32 {
    return eng_imgui_key_ctrl(c.ctx);
}

/// Feeds the modifier snapshot (io.KeyShift/Ctrl/Alt/Super) from an
/// event's mods bitmask — call before feeding a key/mouse event (the
/// shell's feed_event does). The engine's MOD_* match GLFW_MOD_*.
/// Example:
///     var c = imgui::context_create();
///     imgui::set_mods(c, input::MOD_CONTROL);
fn set_mods(c: Context&, mods: i32) -> i32 {
    return eng_imgui_set_mods(c.ctx, mods);
}

// === Editor shell (M6-T2, R-EDIT-1) ============================================================
//
// The docking shell's surface: the main menu bar, the viewport
// dockspace, and DockBuilder (ImGui's programmatic-docking path —
// imgui_internal.h, "expect this API to change/break", pinned with the
// vendored ImGui). Node IDs are stable hashes (get_id / the split
// outputs); the editor shell (editor.goose) composes them into the
// default layout and persists the result through save_ini/load_ini.

/// Stable ID for a string (ImGui::GetID — deterministic across
/// frames/contexts; the ini's dock-node entries reference it). Call
/// inside a frame (frame_start..frame_render): the hash seeds from the
/// current window's ID stack, and outside a frame there is none. -1 on
/// a bad context or outside a frame.
/// Example:
///     var c = imgui::context_create();
///     let root = imgui::get_id(c, "##editor_dockspace");
fn get_id(c: Context&, id: const u8[:]) -> i64 {
    return eng_imgui_get_id(c.ctx, id);
}

/// DockSpaceOverViewport: an invisible window covering the viewport
/// with a DockSpace() inside it. `id` = 0 lets ImGui pick; pass a
/// get_id hash to anchor DockBuilder nodes to it. `flags` =
/// ImGuiDockNodeFlags (DOCK_NODE_PASSTHRU_CENTRAL keeps the center
/// transparent). Submit EVERY frame before the windows it hosts — an
/// unsubmitted dockspace undocks its windows. Returns the dockspace ID
/// (positive) or a negative error code.
/// Example:
///     var c = imgui::context_create();
///     var root = imgui::get_id(c, "##editor_dockspace");
///     let ds = imgui::dockspace_over_viewport(c, root, imgui::DOCK_NODE_PASSTHRU_CENTRAL);
fn dockspace_over_viewport(c: Context&, id: i64, flags: i32) -> i64 {
    return eng_imgui_dockspace_over_viewport(c.ctx, id, flags);
}

/// The main menu bar (BeginMainMenuBar): 1 = the bar is open — call
/// end_main_bar only then (ImGui's contract). The bar's window is
/// "##MainMenuBar"; the viewport's work rect accounts for it.
/// Example:
///     var c = imgui::context_create();
///     if imgui::begin_main_bar(c) != 0 {
///         imgui::end_main_bar(c);
///     }
fn begin_main_bar(c: Context&) -> i32 {
    return eng_imgui_begin_main_bar(c.ctx);
}

/// Close the main menu bar (balances a begin_main_bar that returned 1).
/// Example:
///     var c = imgui::context_create();
///     imgui::end_main_bar(c);
fn end_main_bar(c: Context&) {
    eng_imgui_end_main_bar(c.ctx);
}

/// A menu inside the current menu bar (BeginMenu): 1 = open — call
/// end_menu only then; submit the menu's items inside the pair.
/// Example:
///     var c = imgui::context_create();
///     if imgui::begin_menu(c, "File") != 0 {
///         imgui::menu_item(c, "Save Layout");
///         imgui::end_menu(c);
///     }
fn begin_menu(c: Context&, label: const u8[:]) -> i32 {
    return eng_imgui_begin_menu(c.ctx, label);
}

/// Close the current menu (balances a begin_menu that returned 1).
/// Example:
///     var c = imgui::context_create();
///     imgui::end_menu(c);
fn end_menu(c: Context&) {
    eng_imgui_end_menu(c.ctx);
}

/// A menu item; 1 = activated this frame.
/// Example:
///     var c = imgui::context_create();
///     if imgui::menu_item(c, "Save Layout") != 0 { imgui::save_ini(c, "my_editor.ini"); }
fn menu_item(c: Context&, label: const u8[:]) -> i32 {
    return eng_imgui_menu_item(c.ctx, label);
}

/// DockBuilder: create a dockspace-flagged node (the internal flag is
/// fixed in the shim — it doesn't cross the ABI). An existing node
/// with the same ID is removed first, so re-running resets the tree.
/// Call before the frame's dockspace submission (imgui.cpp's
/// contract); the shell runs it on the first frame only.
/// ERR_BAD_ARG on a bad context / a non-positive node ID.
/// Example:
///     var c = imgui::context_create();
///     var root = imgui::get_id(c, "##editor_dockspace");
///     imgui::dock_builder_add(c, root);
fn dock_builder_add(c: Context&, node: i64) -> i32 {
    return eng_imgui_dock_builder_add(c.ctx, node);
}

/// DockBuilder: a node's size — the splitting code needs a base size,
/// so set this before dock_builder_split on a fresh node.
/// ERR_BAD_ARG on a bad context / non-positive ID or size.
/// Example:
///     var c = imgui::context_create();
///     var root = imgui::get_id(c, "##editor_dockspace");
///     imgui::dock_builder_set_size(c, root, 1280.0, 720.0);
fn dock_builder_set_size(c: Context&, node: i64, w: f32, h: f32) -> i32 {
    return eng_imgui_dock_builder_set_size(c.ctx, node, w, h);
}

/// DockBuilder: split a node into two children along `dir` (DIR_*):
/// `ratio` = the at-dir child's fraction of the node's extent. Both
/// child IDs land in the outputs. ERR_BAD_ARG on a bad context / a
/// missing node / a bad direction.
/// Example:
///     var c = imgui::context_create();
///     var root = imgui::get_id(c, "##editor_dockspace");
///     var at: i64 = 0;
///     var other: i64 = 0;
///     imgui::dock_builder_split(c, root, imgui::DIR_DOWN, 0.24, at, other);
fn dock_builder_split(c: Context&, node: i64, dir: i32, ratio: f32,
                      out_at: i64&, out_other: i64&) -> i32 {
    return eng_imgui_dock_builder_split(c.ctx, node, dir, ratio, out_at, out_other);
}

/// DockBuilder: dock a window (by name) into a node — applies to the
/// window's settings when it doesn't exist yet (the first-frame case:
/// the layout is built before any begin).
/// ERR_BAD_ARG on a bad context / a non-positive node ID / an empty name.
/// Example:
///     var c = imgui::context_create();
///     var console_node = imgui::get_id(c, "##console_node");
///     imgui::dock_builder_dock_window(c, console_node, "Console");
fn dock_builder_dock_window(c: Context&, node: i64, window: const u8[:]) -> i32 {
    return eng_imgui_dock_builder_dock_window(c.ctx, node, window);
}

/// DockBuilder: finish the pass (rebinds live windows to their nodes).
/// ERR_BAD_ARG on a bad context / a non-positive node ID.
/// Example:
///     var c = imgui::context_create();
///     var root = imgui::get_id(c, "##editor_dockspace");
///     imgui::dock_builder_finish(c, root);
fn dock_builder_finish(c: Context&, node: i64) -> i32 {
    return eng_imgui_dock_builder_finish(c.ctx, node);
}

// === Layout persistence (R-EDIT-13) ============================================================
//
// ImGui's ini: window settings (pos/size/collapsed/DockId) + the dock
// node tree ([Docking][Data]). The context is created with no ini file
// of its own (context_create) — the editor shell owns saving/loading
// these explicitly (editor.goose's layout_save/layout_load wrap these
// with the user-config-dir path).

/// Save the context's settings to `path` (docking must be enabled for
/// the node tree to be written). A write failure surfaces via ImGui's
/// internal log, not the return code (SaveIniSettingsToDisk is void).
/// ERR_BAD_ARG on a bad context / an empty path.
/// Example:
///     var c = imgui::context_create();
///     imgui::save_ini(c, "my_editor.ini");
fn save_ini(c: Context&, path: const u8[:]) -> i32 {
    return eng_imgui_save_ini(c.ctx, path);
}

/// Load settings from `path` — call after context_create and before
/// the first frame_start. ImGui's load is void and tolerant (a missing
/// or malformed file leaves the context at defaults); gate on
/// os::file_exists to tell "loaded" from "not". ERR_BAD_ARG on a bad
/// context / an empty path.
/// Example:
///     var c = imgui::context_create();
///     const path: u8[:] = "my_editor.ini";
///     if file_exists(path) { imgui::load_ini(c, path); }
fn load_ini(c: Context&, path: const u8[:]) -> i32 {
    return eng_imgui_load_ini(c.ctx, path);
}

// === Window query ============================================================================

/// A window's rect (pixels; a docked window's x/y/w/h are its
/// on-screen rect inside its node).
/// Example:
///     var c = imgui::context_create();
///     var r = imgui::WindowRect { x: 0, y: 0, w: 0, h: 0 };
///     if imgui::window_info(c, "Hierarchy", r) == 1 { ... }
struct WindowRect {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
}

/// Find a window by name and fill `out` with its rect: 1 = found,
/// 0 = no such window (a query miss — e.g. a panel the shell didn't
/// submit this frame), ENG_ERR_BAD_ARG on a bad context / an empty
/// name. Valid after the window's first begin (windows are created
/// lazily by begin).
/// Example:
///     var c = imgui::context_create();
///     var r = imgui::WindowRect { x: 0, y: 0, w: 0, h: 0 };
///     let found = imgui::window_info(c, "Console", r);
fn window_info(c: Context&, name: const u8[:], out: WindowRect&) -> i32 {
    var x: f32 = 0;
    var y: f32 = 0;
    var w: f32 = 0;
    var h: f32 = 0;
    let r = eng_imgui_window_info(c.ctx, name, x, y, w, h);
    if r == 1 {
        out.x = x;
        out.y = y;
        out.w = w;
        out.h = h;
    }
    return r;
}

// === Draw-data export ========================================================================
//
// After frame_render, until the next frame_start: the frame's draw
// commands (ImGui 1.93's model — each ImDrawCmd is one GPU draw call,
// one per clipped region: a window's pieces, the menu bar, a tooltip).
// draw_cmd_fetch copies command i's payload (the owning list's full
// vertex buffer + the command's own index slice — self-contained for
// the engine's copy-based draw; eng_imgui.cpp's export comment) into
// the module's buffers, and the draw_cmd_verts/indices views hand them
// to render::imgui_draw. Commands with a user callback (ImDrawList::
// AddCallback — ImGui's custom-render-target path) are excluded from
// the count: the spike draws vertex geometry only. Each command also
// carries a texture ID (draw_cmd_tex_id — 0 = the font atlas, nonzero
// = the app's custom texture: the M6-T3 viewport image); the draw loop
// binds the atlas or that texture per command.

/// A draw command's payload sizes + clip rect (draw_cmd_fetch's
/// output). The clip is in framebuffer pixels (floored/ceiled outward —
/// never cuts a visible pixel; w/h <= 0 = fully culled, skip the
/// command — render::imgui_draw skips those too).
struct DrawCmdInfo {
    vbytes: i64,
    ibytes: i64,
    clip_x: i32,
    clip_y: i32,
    clip_w: i32,
    clip_h: i32,
}

// The module's payload buffers (main-thread only — the shim's
// single-threaded contract). draw_cmd_fetch resizes them to the
// command's exact payload; the views hand them out. g_cmd_tex_id
// carries the command's texture ID (0 = the font atlas).
var g_cmd_verts:   u8[>..] = [];
var g_cmd_indices: u8[>..] = [];
var g_cmd_tex_id:  i64     = 0;

/// Number of drawable draw commands in the rendered frame (0 = nothing
/// to draw; a context that hasn't rendered yet is also a clean 0).
/// Example:
///     var c = imgui::context_create();
///     let n = imgui::draw_cmd_count(c);
fn draw_cmd_count(c: Context&) -> i32 {
    return eng_imgui_draw_cmd_count(c.ctx);
}

/// Fetch draw command i: copy its payload into the module's buffers
/// (resized to the exact sizes) and fill `out` (sizes + clip rect).
/// The draw_cmd_verts/indices views are valid until the next fetch —
/// draw immediately after. ERR_BAD_ARG on a bad context / a context
/// that hasn't rendered yet / out-of-range i (the needed sizes land in
/// last_error when the copy side fails).
/// Example:
///     var c = imgui::context_create();
///     var info = imgui::DrawCmdInfo { vbytes: 0, ibytes: 0,
///                                     clip_x: 0, clip_y: 0, clip_w: 0, clip_h: 0 };
///     if imgui::draw_cmd_fetch(c, 0, info) == imgui::ERR_OK {
///         let vb = info.vbytes;   // draw_cmd_verts()/indices() hold the payloads
///     }
fn draw_cmd_fetch(c: Context&, i: i32, out: DrawCmdInfo&) -> i32 {
    // Query first (the two-call pattern): sizes + clip rect.
    var vb: i64 = 0;
    var ib: i64 = 0;
    var cx: i32 = 0;
    var cy: i32 = 0;
    var cw: i32 = 0;
    var ch: i32 = 0;
    var r = eng_imgui_draw_cmd_info(c.ctx, i, vb, ib, cx, cy, cw, ch);
    if r != ERR_OK { return r; }
    // Then copy: the buffers to the exact payload, then the bytes.
    g_cmd_verts.resize(vb, 0);
    g_cmd_indices.resize(ib, 0);
    r = eng_imgui_draw_cmd_copy(c.ctx, i, g_cmd_verts, g_cmd_indices);
    if r != ERR_OK { return r; }
    // The command's texture ID (0 = the font atlas; nonzero = the
    // app's custom texture — the draw_cmd_tex_id view hands it out).
    g_cmd_tex_id = eng_imgui_draw_cmd_tex_id(c.ctx, i);
    out.vbytes = vb;
    out.ibytes = ib;
    out.clip_x = cx;
    out.clip_y = cy;
    out.clip_w = cw;
    out.clip_h = ch;
    return ERR_OK;
}

/// The fetched command's vertex payload (valid until the next
/// draw_cmd_fetch): 20-byte ImGui draw vertices (pos2 f32 pixels,
/// uv2 f32, col u32 RGBA), y down — render::imgui_draw's `verts`.
/// Example:
///     let v = imgui::draw_cmd_verts();   // valid until the next fetch
fn draw_cmd_verts() -> u8[:] {
    return g_cmd_verts;
}

/// The fetched command's index payload (u16, list-relative — drawn
/// verbatim against the copied vertex buffer; valid until the next
/// draw_cmd_fetch): render::imgui_draw's `indices`.
/// Example:
///     let idx = imgui::draw_cmd_indices();   // valid until next fetch
fn draw_cmd_indices() -> u8[:] {
    return g_cmd_indices;
}

/// The fetched command's texture ID (valid until the next
/// draw_cmd_fetch): 0 = the command samples the font atlas (text
/// glyphs + shapes — bind the atlas handle), nonzero = the app's
/// custom texture (the M6-T3 viewport image carries the engine's
/// texture handle — bind that handle). The draw loop's rule:
///     let tex = if imgui::draw_cmd_tex_id() != 0 {
///         imgui::draw_cmd_tex_id() as u64
///     } else { atlas.handle };
/// Example:
///     let tex = imgui::draw_cmd_tex_id();   // 0 = bind the font atlas
fn draw_cmd_tex_id() -> i64 {
    return g_cmd_tex_id;
}

// === Font atlas ===============================================================================
//
// ImGui's baked font atlas (RGBA8, row-major, 4 bytes/texel — the
// default font + anything added later). Bakes on first fetch (after
// context create; independent of frames). Upload once through
// assets::texture_upload_rgba (srgb = false — glyph coverage data, not
// albedo) + assets::texture_wait, and bind the handle to every draw.

var g_atlas_pixels: u8[>..] = [];

/// Fetch the font atlas: bake if needed, copy into the module's buffer
/// (resized to the exact size), and report the dimensions (pixels;
/// bytes = w*h*4). ERR_BAD_ARG on a bad context.
/// Example:
///     var c = imgui::context_create();
///     var aw: i32 = 0;
///     var ah: i32 = 0;
///     imgui::font_atlas_fetch(c, aw, ah);
///     let px = imgui::font_atlas_pixels();   // aw*ah*4 RGBA bytes
fn font_atlas_fetch(c: Context&, out_w: i32&, out_h: i32&) -> i32 {
    var w: i32 = 0;
    var h: i32 = 0;
    var r = eng_imgui_font_atlas_size(c.ctx, w, h);
    if r != ERR_OK { return r; }
    g_atlas_pixels.resize((w * h * 4) as i64, 0);
    r = eng_imgui_font_atlas_copy(c.ctx, g_atlas_pixels);
    if r != ERR_OK { return r; }
    out_w = w;
    out_h = h;
    return ERR_OK;
}

/// The fetched atlas's pixels (RGBA8, w*h*4 bytes; valid until the
/// next font_atlas_fetch).
/// Example:
///     let px = imgui::font_atlas_pixels();   // valid until next fetch
fn font_atlas_pixels() -> u8[:] {
    return g_atlas_pixels;
}

// === Native externs (src/include/eng_imgui.h — the API contract +
// the frame/input/export lifecycle live there; the wrappers above are
// the thin Goose surface over them) ===========================================================

extern fn eng_imgui_create_scaled(scale: f32) -> u64 = "eng_imgui_create_scaled";
extern fn eng_imgui_destroy(ctx: u64) = "eng_imgui_destroy";
extern fn eng_imgui_frame_start(ctx: u64, width: i32, height: i32, dt: f32) -> i32 = "eng_imgui_frame_start";
extern fn eng_imgui_frame_render(ctx: u64) -> i32 = "eng_imgui_frame_render";
extern fn eng_imgui_set_docking(ctx: u64, on: i32) -> i32 = "eng_imgui_set_docking";
extern fn eng_imgui_set_next_window_pos(ctx: u64, x: f32, y: f32) -> i32 = "eng_imgui_set_next_window_pos";
extern fn eng_imgui_set_next_window_size(ctx: u64, w: f32, h: f32) -> i32 = "eng_imgui_set_next_window_size";
extern fn eng_imgui_mouse_pos(ctx: u64, x: f32, y: f32) -> i32 = "eng_imgui_mouse_pos";
extern fn eng_imgui_mouse_button(ctx: u64, button: i32, down: i32) -> i32 = "eng_imgui_mouse_button";
extern fn eng_imgui_key(ctx: u64, glfw_key: i32, down: i32) -> i32 = "eng_imgui_key";
extern fn eng_imgui_char(ctx: u64, codepoint: i32) -> i32 = "eng_imgui_char";
extern fn eng_imgui_scroll(ctx: u64, x: f32, y: f32) -> i32 = "eng_imgui_scroll";
extern fn eng_imgui_begin(ctx: u64, name: const u8[:]) -> i32 = "eng_imgui_begin";
extern fn eng_imgui_end(ctx: u64) = "eng_imgui_end";
extern fn eng_imgui_text(ctx: u64, text: const u8[:]) -> i32 = "eng_imgui_text";
extern fn eng_imgui_button(ctx: u64, label: const u8[:]) -> i32 = "eng_imgui_button";
extern fn eng_imgui_checkbox(ctx: u64, label: const u8[:], v: i32&) -> i32 = "eng_imgui_checkbox";
extern fn eng_imgui_separator(ctx: u64) -> i32 = "eng_imgui_separator";
/// Overlay normalized handle positions on the last viewport image. Supply 48 XY pairs per rotation ring or seven XY pairs for the other modes.
/// Example:
///     var c = imgui::context_create();
///     var pts: f32[14] = [0.0, 0.0, 1.0, 0.0, 0.0, 1.0, -1.0, 0.0,
///                        0.0, -1.0, 0.0, 1.0, 0.0, 0.0];
///     imgui::transform_overlay(c, pts, 0, 2.0);
fn transform_overlay(c: Context&, points: const f32[:], mode: i32, scale: f32) -> i32 {
    return eng_imgui_transform_overlay(c.ctx, points, mode, scale);
}

extern fn eng_imgui_transform_overlay(ctx: u64, points: const f32[:], mode: i32, scale: f32) -> i32 = "eng_imgui_transform_overlay";
extern fn eng_imgui_image(ctx: u64, tex_id: i64, w: f32, h: f32) -> i32 = "eng_imgui_image";
extern fn eng_imgui_bg_image(ctx: u64, tex_id: i64, x0: f32, y0: f32, x1: f32, y1: f32) -> i32 = "eng_imgui_bg_image";
extern fn eng_imgui_content_avail(ctx: u64, out_w: f32&, out_h: f32&) -> i32 = "eng_imgui_content_avail";
extern fn eng_imgui_cursor_screen_pos(ctx: u64, out_x: f32&, out_y: f32&) -> i32 = "eng_imgui_cursor_screen_pos";
extern fn eng_imgui_tree_node_ex(ctx: u64, label: const u8[:], flags: i32) -> i32 = "eng_imgui_tree_node_ex";
extern fn eng_imgui_tree_pop(ctx: u64) -> i32 = "eng_imgui_tree_pop";
extern fn eng_imgui_is_item_clicked(ctx: u64) -> i32 = "eng_imgui_is_item_clicked";
extern fn eng_imgui_push_style_color(ctx: u64, idx: i32, r: f32, g: f32, b: f32, a: f32) -> i32 = "eng_imgui_push_style_color";
extern fn eng_imgui_pop_style_color(ctx: u64) -> i32 = "eng_imgui_pop_style_color";
extern fn eng_imgui_input_text(ctx: u64, label: const u8[:], buf: u8[:]) -> i32 = "eng_imgui_input_text";
extern fn eng_imgui_begin_drag_drop_source(ctx: u64) -> i32 = "eng_imgui_begin_drag_drop_source";
extern fn eng_imgui_set_drag_payload(ctx: u64, typ: const u8[:], data: i64) -> i32 = "eng_imgui_set_drag_payload";
extern fn eng_imgui_end_drag_drop_source(ctx: u64) -> i32 = "eng_imgui_end_drag_drop_source";
extern fn eng_imgui_begin_drag_drop_target(ctx: u64) -> i32 = "eng_imgui_begin_drag_drop_target";
extern fn eng_imgui_accept_drag_payload(ctx: u64, typ: const u8[:]) -> i64 = "eng_imgui_accept_drag_payload";
extern fn eng_imgui_end_drag_drop_target(ctx: u64) -> i32 = "eng_imgui_end_drag_drop_target";
extern fn eng_imgui_drag_double(ctx: u64, label: const u8[:], v: f64&, speed: f32, min: f64, max: f64, format: const u8[:]) -> i32 = "eng_imgui_drag_double";
extern fn eng_imgui_drag_i32(ctx: u64, label: const u8[:], v: i32&, speed: f32, min: i32, max: i32) -> i32 = "eng_imgui_drag_i32";
extern fn eng_imgui_color_edit3(ctx: u64, label: const u8[:], col: f32[:]) -> i32 = "eng_imgui_color_edit3";
extern fn eng_imgui_plot_lines(ctx: u64, label: const u8[:], values: f32[:], vmin: f32, vmax: f32) -> i32 = "eng_imgui_plot_lines";
extern fn eng_imgui_begin_child(ctx: u64, id: const u8[:], w: f32, h: f32) -> i32 = "eng_imgui_begin_child";
extern fn eng_imgui_end_child(ctx: u64) -> i32 = "eng_imgui_end_child";
extern fn eng_imgui_set_scroll_here_y(ctx: u64) -> i32 = "eng_imgui_set_scroll_here_y";
extern fn eng_imgui_same_line(ctx: u64, offset: f32) -> i32 = "eng_imgui_same_line";
extern fn eng_imgui_set_clipboard(ctx: u64, text: const u8[:]) -> i32 = "eng_imgui_set_clipboard";
extern fn eng_imgui_clipboard_into(ctx: u64, out: u8[:]) -> i64 = "eng_imgui_clipboard_into";
extern fn eng_imgui_collapsing_header(ctx: u64, label: const u8[:], flags: i32) -> i32 = "eng_imgui_collapsing_header";
extern fn eng_imgui_combo_begin(ctx: u64, label: const u8[:], preview: const u8[:]) -> i32 = "eng_imgui_combo_begin";
extern fn eng_imgui_selectable(ctx: u64, label: const u8[:], selected: i32) -> i32 = "eng_imgui_selectable";
extern fn eng_imgui_combo_end(ctx: u64) = "eng_imgui_combo_end";
extern fn eng_imgui_key_ctrl(ctx: u64) -> i32 = "eng_imgui_key_ctrl";
extern fn eng_imgui_set_mods(ctx: u64, mods: i32) -> i32 = "eng_imgui_set_mods";
extern fn eng_imgui_get_id(ctx: u64, id: const u8[:]) -> i64 = "eng_imgui_get_id";
extern fn eng_imgui_dockspace_over_viewport(ctx: u64, id: i64, flags: i32) -> i64 = "eng_imgui_dockspace_over_viewport";
extern fn eng_imgui_begin_main_bar(ctx: u64) -> i32 = "eng_imgui_begin_main_bar";
extern fn eng_imgui_end_main_bar(ctx: u64) = "eng_imgui_end_main_bar";
extern fn eng_imgui_begin_menu(ctx: u64, label: const u8[:]) -> i32 = "eng_imgui_begin_menu";
extern fn eng_imgui_end_menu(ctx: u64) = "eng_imgui_end_menu";
extern fn eng_imgui_menu_item(ctx: u64, label: const u8[:]) -> i32 = "eng_imgui_menu_item";
extern fn eng_imgui_dock_builder_add(ctx: u64, node: i64) -> i32 = "eng_imgui_dock_builder_add";
extern fn eng_imgui_dock_builder_set_size(ctx: u64, node: i64, w: f32, h: f32) -> i32 = "eng_imgui_dock_builder_set_size";
extern fn eng_imgui_dock_builder_split(ctx: u64, node: i64, dir: i32, ratio: f32, out_at: i64&, out_other: i64&) -> i32 = "eng_imgui_dock_builder_split";
extern fn eng_imgui_dock_builder_dock_window(ctx: u64, node: i64, window: const u8[:]) -> i32 = "eng_imgui_dock_builder_dock_window";
extern fn eng_imgui_dock_builder_finish(ctx: u64, node: i64) -> i32 = "eng_imgui_dock_builder_finish";
extern fn eng_imgui_save_ini(ctx: u64, path: const u8[:]) -> i32 = "eng_imgui_save_ini";
extern fn eng_imgui_load_ini(ctx: u64, path: const u8[:]) -> i32 = "eng_imgui_load_ini";
extern fn eng_imgui_window_info(ctx: u64, name: const u8[:], out_x: f32&, out_y: f32&, out_w: f32&, out_h: f32&) -> i32 = "eng_imgui_window_info";
extern fn eng_imgui_draw_cmd_count(ctx: u64) -> i32 = "eng_imgui_draw_cmd_count";
extern fn eng_imgui_draw_cmd_info(ctx: u64, i: i32, out_vbytes: i64&, out_ibytes: i64&, out_clip_x: i32&, out_clip_y: i32&, out_clip_w: i32&, out_clip_h: i32&) -> i32 = "eng_imgui_draw_cmd_info";
extern fn eng_imgui_draw_cmd_copy(ctx: u64, i: i32, verts: u8[:], indices: u8[:]) -> i32 = "eng_imgui_draw_cmd_copy";
extern fn eng_imgui_draw_cmd_tex_id(ctx: u64, i: i32) -> i64 = "eng_imgui_draw_cmd_tex_id";
extern fn eng_imgui_font_atlas_size(ctx: u64, out_w: i32&, out_h: i32&) -> i32 = "eng_imgui_font_atlas_size";
extern fn eng_imgui_font_atlas_copy(ctx: u64, pixels: u8[:]) -> i32 = "eng_imgui_font_atlas_copy";
