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
// samples the one font atlas (below); custom textures (the M6-T3
// viewport image) extend this export with per-command texture IDs
// later.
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