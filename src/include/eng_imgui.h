// Engine Dear ImGui shim — M6-T1 (R-EDIT-14, ADR-09).
//
// The editor's only ImGui access point: a hand-rolled extern "C" surface
// over the vendored Dear ImGui (vendor/imgui/, v1.93.1-docking — the
// pinned docking release). Neither upstream backend is compiled:
//   * input is fed from the engine's event ring (the window shim owns
//     the GLFW callbacks, so imgui_impl_glfw's callback model would
//     fight the engine's input ownership — ADR-09);
//   * rendering goes through the engine's frame graph: the draw-data
//     export below feeds eng_render_imgui_* (eng_render.h), the
//     engine's imgui pass after transparents (R-REN-12/R-EDIT-14).
//
// Conventions (DESIGN.md §6.2): eng_ prefix, opaque u64 handles
// (0 = invalid), i32 returns (ENG_OK = 0, negative = error class —
// eng_window.h's codes), errors via eng_last_error(). Strings arrive
// as Goose slices (EngStr) and are copied into bounded buffers where
// ImGui's C API wants NUL-terminated names. Main-thread only
// (engine.build: main_thread_only = true).
//
// Context model: one ImGui context per process (the editor); the
// handle indexes a small table. Every entry point makes the handle's
// context current first, so multi-context safety is free.
//
// Frame lifecycle (once per frame):
//   eng_imgui_frame_start(ctx, w, h, dt)   — DisplaySize/DeltaTime + NewFrame
//   ...input feeds (event ring) + widget calls (Begin/Text/...)...
//   eng_imgui_frame_render(ctx)            — ImGui::Render()
//   ...eng_imgui_draw_cmd_* / eng_imgui_font_atlas_* export
//   -> eng_render_imgui_draw...
//
// The widget surface below is the spike's seed (PLAN M6-T1: "one
// dockable window"); it grows with the M6-T2+ panels (sliders, color
// edits, trees, tables, ...). ImGui's full API stays reachable by
// editing this shim — that is the hand-rolled bet (ADR-09): the
// surface is exactly the editor's need, nothing generated.

#ifndef ENG_IMGUI_H
#define ENG_IMGUI_H

#include "eng_types.h"
#include "eng_window.h" // error codes (ENG_OK, ENG_ERR_BAD_ARG, ...) + eng__set_last_error

#include <stdint.h>

// C ABI on both sides: this header is included from C (eng_render.c's
// draw path, Goose's generated glue) and from the C++ shim TU
// (src/editor/eng_imgui.cpp), which implements it with extern "C"
// linkage (the eng_jolt.h pattern — without this guard the shim's
// symbols come out C++-mangled and the Goose link fails).
#ifdef __cplusplus
extern "C" {
#endif

// --- Context --------------------------------------------------------------------

// Create an ImGui context (IO + default fonts). Returns a 1-based
// handle (0 = failure + eng_last_error). Up to 4 contexts (the engine
// is single-editor-context; headroom for tests).
uint64_t eng_imgui_create(void);
uint64_t eng_imgui_create_scaled(float scale);

// Destroy a context. Invalid/double-destroy: safe no-op (handle
// convention).
void eng_imgui_destroy(uint64_t ctx);

// --- Frame lifecycle --------------------------------------------------------------

// Begin a frame: sets io.DisplaySize = (width, height) pixels,
// io.DeltaTime = dt seconds, calls ImGui::NewFrame(). Width/height
// <= 0: ENG_ERR_BAD_ARG. Between frame_start and frame_render, feed
// input (below) and build widgets.
int32_t eng_imgui_frame_start(uint64_t ctx, int32_t width, int32_t height,
                              float dt);

// End the frame: ImGui::Render() — finalizes the draw data (valid
// until the next frame_start). The export functions below read it.
int32_t eng_imgui_frame_render(uint64_t ctx);

// Docking (io.ConfigFlags |= ImGuiConfigFlags_DockingEnable). Call
// before the first frame_start of a context (the dock space structures
// build on it); on/off both directions.
int32_t eng_imgui_set_docking(uint64_t ctx, int32_t on);

// Next-window placement (ImGui's SetNextWindowPos/Size, FirstUseEver
// condition — the window keeps its user-moved position afterwards;
// layout persistence is the editor shell's job, R-EDIT-13/M6-T2).
int32_t eng_imgui_set_next_window_pos(uint64_t ctx, float x, float y);
int32_t eng_imgui_set_next_window_size(uint64_t ctx, float w, float h);

// --- Input feed (the engine's event ring) ------------------------------------------
//
// The window shim queues GLFW-coded events (eng_window.h's table);
// these translate them into ImGui's input queue (io.Add*Event, the
// 1.91.5+ model). Call between frame_start and frame_render, in event
// order. imgui.goose's feed_event() maps engine::Event onto these.

// Cursor position, window coordinates (CURSOR events).
int32_t eng_imgui_mouse_pos(uint64_t ctx, float x, float y);

// Mouse button: `button` = GLFW's (0 left, 1 right, 2 middle; the
// shim maps GLFW_BUTTON_* onto ImGuiMouseButton), `down` = 1 press /
// 0 release (MOUSE_BUTTON events; action 2 repeat maps to a press).
int32_t eng_imgui_mouse_button(uint64_t ctx, int32_t button, int32_t down);

// Key: `glfw_key` = the event ring's GLFW key code; the shim maps it
// through the reference backend's table (vendor/imgui/README.md).
// Unknown codes: ignored (ENG_OK — the ring carries every GLFW key,
// ImGui only knows the mapped subset). `down` = 1 press / 0 release.
int32_t eng_imgui_key(uint64_t ctx, int32_t glfw_key, int32_t down);

// Text input: a UTF-32 codepoint (CHAR events). ImGui takes it as a
// full codepoint (AddInputCharacter(unsigned int)).
int32_t eng_imgui_char(uint64_t ctx, int32_t codepoint);

// Scroll deltas (SCROLL events; ImGui's wheel signs match GLFW's).
int32_t eng_imgui_scroll(uint64_t ctx, float x, float y);

// --- Widgets (the spike's seed; grows with M6-T2+) ---------------------------------

// Begin a window (`name`, NUL-terminated copy of the EngStr, max 255
// bytes). Returns ImGui's Begin contract: 1 = visible (draw contents),
// 0 = collapsed — End must still be called either way (the pair
// brackets the frame's widgets). ENG_ERR_BAD_ARG on a bad ctx / empty
// name.
int32_t eng_imgui_begin(uint64_t ctx, EngStr name);

// End the current window (balances Begin).
void eng_imgui_end(uint64_t ctx);

// Display text (EngStr, UTF-8). ENG_OK (ImGui::Text is void — no
// visibility result).
int32_t eng_imgui_text(uint64_t ctx, EngStr text);

// A button; returns 1 when clicked this frame.
int32_t eng_imgui_button(uint64_t ctx, EngStr label);

// A checkbox bound to `v` (in/out: the checked state); returns 1 when
// the user toggled it this frame.
int32_t eng_imgui_checkbox(uint64_t ctx, EngStr label, int32_t* v);

// A horizontal separator.
int32_t eng_imgui_separator(uint64_t ctx);

// --- Viewport image (M6-T3, R-EDIT-2) --------------------------------------------------
//
// The 3D viewport's display surface: the scene renders offscreen (an
// HDR target the post chain tonemaps to LDR), and the LDR target shows
// up as an ImGui image. The image carries the engine's texture handle
// as its ImTextureID; the draw-data export surfaces the ID per command
// (eng_imgui_draw_cmd_tex_id) and the Goose side binds that handle
// when it records the command (render.goose's imgui_draw takes the
// texture per call — the engine's imgui pass has no other texture
// path).

// Image widget: ImGui::Image — a `w` x `h` pixel quad of `tex_id`
// (uv 0..1) at the current cursor position. tex_id: the app's texture
// identifier (the engine's texture handle for the viewport image;
// 0 = ImTextureID_Invalid — the command still emits, and the engine
// binds the font atlas, so the quad reads white). Between begin/end.
// ENG_ERR_BAD_ARG on a bad ctx (ImGui::Image itself is void).
// After Image: normalized XY pairs for three 48-point rings in rotate mode,
// or the seven axis, plane and center anchors for translation and scale.
int32_t eng_imgui_transform_overlay(uint64_t ctx, EngF32Slice points, int32_t mode, float scale);
int32_t eng_imgui_image(uint64_t ctx, int64_t tex_id, float w, float h);

// Background-drawlist image: ImGui::GetBackgroundDrawList()->AddImage
// — an exact screen-pixel rect (x0,y0)-(x1,y1) with no window around
// it (no title bar/padding/clip): the viewport's test path and the
// future gizmo/debug-overlay layer. Same tex_id contract as
// eng_imgui_image. A degenerate rect (x1 <= x0 or y1 <= y0) is a clean
// no-op (ENG_OK — nothing to draw). ENG_ERR_BAD_ARG on a bad ctx.
int32_t eng_imgui_bg_image(uint64_t ctx, int64_t tex_id,
                           float x0, float y0, float x1, float y1);

// The current window's remaining content-region size
// (ImGui::GetContentRegionAvail, pixels): the viewport window sizes
// its image to this (the image fills its dock node). Call between
// begin/end. Outputs filled; ENG_ERR_BAD_ARG on a bad ctx / null
// outputs.
int32_t eng_imgui_content_avail(uint64_t ctx, float* out_w, float* out_h);

// The current window's cursor position in SCREEN coordinates
// (ImGui::GetCursorScreenPos, pixels): called right after begin (before
// any widget) this is the content region's top-left — the rect the
// viewport's image lands in, which the app's mouse->viewport-pixel
// mapping needs (M6-T4 picking). Call between begin/end; ENG_ERR_BAD_ARG
// on a bad ctx / null outputs.
int32_t eng_imgui_cursor_screen_pos(uint64_t ctx, float* out_x,
                                    float* out_y);

// --- Hierarchy-panel widgets (M6-T5, R-EDIT-3) --------------------------------------
//
// The tree view / selectable rows / text fields / row drag-and-drop —
// the hierarchy panel's widget surface (the asset browser's when it
// lands reuses it). All of these need a current window: call between
// begin/end. ENG_ERR_BAD_ARG on a bad ctx.

// A tree node (ImGui::TreeNodeEx): `flags` carries the raw
// ImGuiTreeNodeFlags bits (Leaf = no arrow, always open; OpenOnArrow =
// the label click does not toggle — the arrow only; SpanAvailWidth =
// the hit box extends to the right edge). Returns 1 when the node is
// open — the caller iterates its children and calls
// eng_imgui_tree_pop — 0 when closed.
int32_t eng_imgui_tree_node_ex(uint64_t ctx, EngStr label, int32_t flags);

// Closes the tree node the previous eng_imgui_tree_node_ex opened
// (ImGui::TreePop).
int32_t eng_imgui_tree_pop(uint64_t ctx);

// Was the last item hovered and clicked (ImGui::IsItemClicked)? 1 =
// yes — the tree rows' click-to-select (a TreeNode's label click also
// toggles it unless OpenOnArrow is set).
int32_t eng_imgui_is_item_clicked(uint64_t ctx);

// Pushes a style color (ImGui::PushStyleColor, ImGuiCol idx + RGBA
// floats) — the selection highlight (ImGuiCol_Text = 0 tints the rows'
// labels). Pop with eng_imgui_pop_style_color, in pairs.
int32_t eng_imgui_push_style_color(uint64_t ctx, int32_t idx,
                                   float r, float g, float b, float a);
int32_t eng_imgui_pop_style_color(uint64_t ctx);

// An editable text field (ImGui::InputText): `buf` is the caller's
// writable byte slice — NUL-terminated in place, edited in place, up
// to buf.len bytes (the caller keeps the capacity). Returns 1 when the
// field edited this frame, 0 when not; the string reads back from buf
// (up to its first NUL).
int32_t eng_imgui_input_text(uint64_t ctx, EngStr label, EngU8Slice buf);

// The row drag-and-drop (the reparent drag, M6-T5): the source side —
// call after the row item; eng_imgui_begin_drag_drop_source returns 1
// when the drag started, and the caller must then set the payload and
// call eng_imgui_end_drag_drop_source.
int32_t eng_imgui_begin_drag_drop_source(uint64_t ctx);
// Sets the payload (the type string, <= 32 chars; the data is an i64 —
// the dragged entity's handle). 1 = set.
int32_t eng_imgui_set_drag_payload(uint64_t ctx, EngStr type, int64_t data);
int32_t eng_imgui_end_drag_drop_source(uint64_t ctx);

// The target side — call after the row item;
// eng_imgui_begin_drag_drop_target returns 1 when the target is active
// and the caller must then accept and call
// eng_imgui_end_drag_drop_target.
int32_t eng_imgui_begin_drag_drop_target(uint64_t ctx);
// Accepts a payload of `type`: its i64 data, or -1 when absent.
int64_t eng_imgui_accept_drag_payload(uint64_t ctx, EngStr type);
int32_t eng_imgui_end_drag_drop_target(uint64_t ctx);

// --- Inspector-panel widgets (M6-T6, R-EDIT-4) ---------------------------------------
//
// The typed field editors + the combo/selectable pair the inspector's
// sections build on (the asset browser's when it lands reuses them).
// All need a current window: call between begin/end. ENG_ERR_BAD_ARG on
// a bad ctx.

// A drag+text field bound to a double (ImGui::DragScalar,
// ImGuiDataType_Double): drag (or Ctrl+Click for text input) adjusts
// `v` in place; [min, max] bound the drag (min >= max: no bounds —
// the (0.0, 0.0) convention). `format` is the display/parse format
// (NULL: ImGui's default). Returns 1 when the value changed this
// frame. ImGui clamps on drag; callers clamp on write-back too (the
// inspector's write path is the tested one).
int32_t eng_imgui_drag_double(uint64_t ctx, EngStr label, double* v,
                              float speed, double min, double max,
                              EngStr format);

// The int sibling (ImGui::DragScalar, ImGuiDataType_S32) — layer/flags
// fields. Returns 1 when changed.
int32_t eng_imgui_drag_i32(uint64_t ctx, EngStr label, int32_t* v,
                           float speed, int32_t min, int32_t max);

// A color editor (ImGui::ColorEdit3): `col` is 3 editable floats
// (RGB, in place). Returns 1 when changed.
int32_t eng_imgui_color_edit3(uint64_t ctx, EngStr label, float col[3]);

// M6-T11 (R-EDIT-10): a history graph (ImGui::PlotLines) — the
// profiler overlay's per-system time histories. `values` is the
// sample ring (oldest first; len 0 draws an empty graph); vmin/vmax
// are the scale bounds (equal = ImGui's autoscale). The frame size is
// fixed (0 x 60 px — the overlay's row height); the overlay owns the
// layout. Returns 1 on success (PlotLines' own bool is a click flag a
// graph has no use for); ENG_ERR_BAD_ARG on a bad context/label.
int32_t eng_imgui_plot_lines(uint64_t ctx, EngStr label, EngF32Slice values,
                             float vmin, float vmax);

// M6-T12 (R-EDIT-11): a child window — the console's scrollable entry
// list. `id` names it (##-prefixed IDs stay out of the label system);
// w/h are the frame_size (0 = fill the remainder — the console's
// shape). Returns 1 when open (the child never collapses);
// ENG_ERR_BAD_ARG on a bad context/empty id.
int32_t eng_imgui_begin_child(uint64_t ctx, EngStr id, float w, float h);

// Closes the child window the previous eng_imgui_begin_child opened.
int32_t eng_imgui_end_child(uint64_t ctx);

// M6-T12: scroll so the next submitted item stays visible (the
// console's follow-the-tail: called after the last row). 1 =
// submitted; ENG_ERR_BAD_ARG on a bad context.
int32_t eng_imgui_set_scroll_here_y(uint64_t ctx);

// M6-T12: put the next item on the same line as the previous one
// (SameLine — the console toolbar's horizontal layout). `offset` 0 =
// the default style gap. 1 = submitted; ENG_ERR_BAD_ARG on a bad
// context.
int32_t eng_imgui_same_line(uint64_t ctx, float offset);

// M6-T12: the system clipboard's text (the console's Copy button).
// eng_imgui_set_clipboard replaces the clipboard (any payload length —
// the shim NUL-terminates an ImGui-allocator copy for the duration of
// the call; SetClipboardText copies internally). 1 = set.
// eng_imgui_clipboard_into copies the clipboard into `out` (up to
// out.len bytes) and returns the full length (the eng_last_error_into
// pattern — the caller resizes to min(n, cap)); an empty clipboard
// reads as 0, a bad context/-1 signals the error.
int32_t eng_imgui_set_clipboard(uint64_t ctx, EngStr text);
int64_t eng_imgui_clipboard_into(uint64_t ctx, EngU8Slice out);

// A collapsing header (ImGui::CollapsingHeader): `flags` carries the
// raw ImGuiTreeNodeFlags bits (DEFAULT_OPEN: the section starts open —
// the inspector's sections do). Returns 1 when open (draw the
// contents). No TreePop (the header doesn't push on the ID stack).
int32_t eng_imgui_collapsing_header(uint64_t ctx, EngStr label,
                                    int32_t flags);

// The combo pair (ImGui::BeginCombo/EndCombo): begin with the label +
// the preview text (a NUL-terminated buffer's slice — read up to its
// NUL). 1 = open — submit the items (eng_imgui_selectable) and call
// eng_imgui_combo_end; 0 = closed (end is NOT called — ImGui's
// contract); negative = error (guard callers with == 1).
int32_t eng_imgui_combo_begin(uint64_t ctx, EngStr label,
                              EngStr preview);
// A selectable row inside an open combo: `selected` carries the
// current selection (read-only highlight); returns 1 when clicked —
// the caller records the choice.
int32_t eng_imgui_selectable(uint64_t ctx, EngStr label,
                             int32_t selected);
void eng_imgui_combo_end(uint64_t ctx);

// The held-modifier state (io.KeyCtrl — the panels' Ctrl+Click
// multi-select). Call between begin/end: 1 = Ctrl held at the last
// fed key/mouse event.
int32_t eng_imgui_key_ctrl(uint64_t ctx);

// Feeds the modifier snapshot (io.KeyShift/KeyCtrl/KeyAlt/KeySuper)
// from an event's mods bitmask (the engine's MOD_* values match
// GLFW_MOD_*). Call before feeding a key/mouse event whose mods differ
// from the last feed (feed_event does this per event) — ImGui reads
// the held state at click time.
int32_t eng_imgui_set_mods(uint64_t ctx, int32_t mods);

// --- Editor shell (M6-T2, R-EDIT-1) ---------------------------------------------------
//
// The docking shell's widget surface: the main menu bar, the viewport
// dockspace, and ImGui's programmatic-docking path (DockBuilder,
// imgui_internal.h — the wiki's editor-shell pattern). DockBuilder
// node IDs are stable hashes (eng_imgui_get_id / the split outputs);
// the ini's [Docking][Data] section persists the node tree, so a saved
// layout restores WITHOUT re-running the builder (R-EDIT-13).

// Stable ID for a string (ImGui::GetID — hash of the ID stack + the
// string; deterministic across frames/contexts). Call inside a frame
// (frame_start..frame_render): the hash seeds from the current window's
// ID stack, and outside a frame there is none. -1 on a bad ctx or
// outside a frame.
int64_t eng_imgui_get_id(uint64_t ctx, EngStr id);

// DockSpaceOverViewport: an invisible window covering the viewport with
// a DockSpace() inside it (imgui.h's "most applications" entry).
// `id` = 0 lets ImGui pick; `flags` = ImGuiDockNodeFlags (imgui.goose
// mirrors the values — PASSTHRU_CENTRAL makes the central node
// transparent, the viewport area). Submit EVERY frame before the
// windows it hosts: an unsubmitted dockspace undocks its windows.
// Returns the dockspace ID (positive) or a negative error code.
int64_t eng_imgui_dockspace_over_viewport(uint64_t ctx, int64_t id,
                                          int32_t flags);

// The main menu bar (BeginMainMenuBar/EndMainMenuBar): 1 = the bar is
// open — call eng_imgui_end_main_bar only then (ImGui's contract).
// The bar's window is "##MainMenuBar"; the viewport's work rect
// accounts for it (docked panels start below).
int32_t eng_imgui_begin_main_bar(uint64_t ctx);
void eng_imgui_end_main_bar(uint64_t ctx);

// A menu inside the current menu bar (BeginMenu/EndMenu): 1 = open —
// call eng_imgui_end_menu only then; its items are submitted inside.
int32_t eng_imgui_begin_menu(uint64_t ctx, EngStr label);
void eng_imgui_end_menu(uint64_t ctx);

// A menu item; 1 = activated this frame.
int32_t eng_imgui_menu_item(uint64_t ctx, EngStr label);

// DockBuilder (imgui_internal.h — "expect this API to change/break";
// pinned with the vendored ImGui, vendor/imgui/README.md's bump rule).
// imgui.cpp's contract: call BEFORE the frame's dockspace submission.
// Node IDs: eng_imgui_get_id or the split outputs.

// Create a dockspace-flagged node (the internal ImGuiDockNodeFlags_
// DockSpace is fixed here — it doesn't cross the ABI); an existing node
// with the same ID is removed first (imgui.cpp's DockBuilderAddNode),
// so re-running this resets the tree.
int32_t eng_imgui_dock_builder_add(uint64_t ctx, int64_t node_id);

// Node size (imgui.cpp: splitting code needs a base size — set this
// before DockBuilderSplitNode on a fresh node).
int32_t eng_imgui_dock_builder_set_size(uint64_t ctx, int64_t node_id,
                                        float w, float h);

// Split a node into two children along `dir` (imgui.goose's DIR_*):
// `ratio` = the at-dir node's fraction of the node's extent. Both
// child IDs land in the outputs (the return is the at-dir ID, per
// ImGui's signature). A missing node: ENG_ERR_BAD_ARG.
int32_t eng_imgui_dock_builder_split(uint64_t ctx, int64_t node_id,
                                     int32_t dir, float ratio,
                                     int64_t* out_id_at_dir,
                                     int64_t* out_id_other_dir);

// Dock a window (by name) into a node — applies to the window's
// settings when it doesn't exist yet (the first-frame case: the shell
// builds the layout before any Begin).
int32_t eng_imgui_dock_builder_dock_window(uint64_t ctx, int64_t node_id,
                                           EngStr window_name);

// Finish the builder pass (rebinds live windows to their nodes).
int32_t eng_imgui_dock_builder_finish(uint64_t ctx, int64_t node_id);

// --- Layout persistence (R-EDIT-13) ---------------------------------------------------
//
// ImGui's ini: window settings (pos/size/collapsed/DockId) + the dock
// node tree ([Docking][Data]). The context is created with
// io.IniFilename = NULL (eng_imgui_create — no surprise file writes);
// the editor shell owns saving/loading these explicitly.

// Save the context's settings to `path` (SaveIniSettingsToDisk —
// docking must be enabled for the node tree to be written).
int32_t eng_imgui_save_ini(uint64_t ctx, EngStr path);

// Load settings from `path` (LoadIniSettingsFromDisk — void in ImGui;
// file existence is the caller's check, os::file_exists). Call after
// context creation and before the first frame_start.
int32_t eng_imgui_load_ini(uint64_t ctx, EngStr path);

// --- Window query ---------------------------------------------------------------------
//
// FindWindowByName (imgui_internal.h) → the window's rect, in pixels
// (a docked window's Pos/Size are its on-screen rect inside its node).
// 1 = found (outputs filled), 0 = no such window (a query miss, not an
// error), ENG_ERR_BAD_ARG on a bad ctx / null output / empty name.

int32_t eng_imgui_window_info(uint64_t ctx, EngStr name, float* out_x,
                              float* out_y, float* out_w, float* out_h);

// --- Draw-data export ----------------------------------------------------------------
//
// After frame_render, until the next frame_start: the frame's draw
// commands (ImGui 1.93's model: each ImDrawCmd = one GPU draw call —
// one per clipped region, window/menu-bar/tooltip piece). Each command
// carries its vertices (ImGui's 20-byte draw vertex {pos2 f32, uv2
// f32, col u32 RGBA}, screen-space pixels, y down), its indices (u16 —
// ImDrawIdx's default), and its clip rect. The Goose side copies each
// command into growable buffers and draws it with
// eng_render_imgui_draw (render.goose's imgui_draw). Every command
// samples the font atlas (below) unless it carries a custom texture
// ID (eng_imgui_draw_cmd_tex_id — the M6-T3 viewport image lands
// here; 0 = the atlas).
//
// Commands with a user callback (ImDrawList::AddCallback — ImGui's
// custom-render-target path) are EXCLUDED from the count: the spike
// draws vertex geometry only.

// Number of drawable draw commands in the rendered frame (0 = nothing
// to draw).
int32_t eng_imgui_draw_cmd_count(uint64_t ctx);

// Command i's payload sizes + clip rect (commands enumerate
// list-major: list 0's commands, then list 1's, ...). *out_vbytes =
// vertex bytes — the OWNING LIST's full vertex buffer (ImGui's indices
// are list-relative, so every command's payload is the list's vertices
// + its own index slice; self-contained for the engine's copy-based
// draw — see eng_imgui.cpp's export comment). *out_ibytes = the
// command's index bytes (2 per index). The clip rect
// {clip_x, clip_y, clip_w, clip_h} is in framebuffer pixels
// (floored/ceiled — never cuts a visible pixel; w/h <= 0 = fully
// culled, skip the command). ENG_ERR_BAD_ARG on a bad ctx / a context
// that hasn't rendered yet / out-of-range i.
int32_t eng_imgui_draw_cmd_info(uint64_t ctx, int32_t i,
                                int64_t* out_vbytes, int64_t* out_ibytes,
                                int32_t* clip_x, int32_t* clip_y,
                                int32_t* clip_w, int32_t* clip_h);

// Copy command i's vertices (the owning list's full vertex buffer) and
// indices (the command's exact slice) into the caller's buffers.
// All-or-nothing: a buffer smaller than the payload writes nothing and
// fails ENG_ERR_BAD_ARG with the needed sizes in eng_last_error
// (query with draw_cmd_info first; the Goose side keeps buffers that
// only grow).
int32_t eng_imgui_draw_cmd_copy(uint64_t ctx, int32_t i,
                                EngU8Slice verts, EngU8Slice indices);

// Command i's texture ID (ImDrawCmd::GetTexID — the 1.92+ accessor;
// the old TextureId field is gone). 0 (ImTextureID_Invalid) = the
// command samples the font atlas — text glyphs, and shapes, which
// sample the atlas's reserved white pixel (ImGui's untextured-
// primitive convention); the Goose side binds the atlas for those.
// Nonzero = the app's custom texture, handed to ImGui::Image /
// ImDrawList::AddImage (the M6-T3 viewport image carries the engine's
// texture handle as its ID); the Goose side binds that handle instead
// (render.goose's imgui_draw takes the texture per call). -1 on a bad
// ctx / a context that hasn't rendered yet / out-of-range i (an error
// marker, not a texture ID — valid IDs are the app's).
int64_t eng_imgui_draw_cmd_tex_id(uint64_t ctx, int32_t i);

// --- Font atlas ------------------------------------------------------------------------
//
// ImGui's baked font atlas (RGBA8, row-major, 4 bytes/texel — the
// default font + anything added later). Bakes on first query (after
// context create; independent of frames). The Goose side uploads it
// once (assets::texture_create, srgb = 0 — glyph coverage data, not
// albedo) + waits, and binds the handle to every imgui draw.

// Atlas dimensions (*out_w x *out_h, bytes = w*h*4).
int32_t eng_imgui_font_atlas_size(uint64_t ctx, int32_t* out_w,
                                  int32_t* out_h);

// Copy the atlas pixels (all-or-nothing, like draw_cmd_copy: a
// too-small buffer fails ENG_ERR_BAD_ARG, nothing written).
int32_t eng_imgui_font_atlas_copy(uint64_t ctx, EngU8Slice pixels);

#ifdef __cplusplus
}
#endif

#endif // ENG_IMGUI_H