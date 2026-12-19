# ADR-09: cimgui vs hand-rolled ImGui shim

Status: **Accepted** — 2026-12-20 (task M6-T1)
Context: R-EDIT-14 ("Dear ImGui (docking branch) behind a C shim
(`eng_imgui_*`; cimgui **or equivalent**, decided at M6-T1)"), DESIGN
§15.1 ("cimgui-vs-hand-rolled decided by M6-T1 spike, risk §18.3"), and
risk §18.3 ("cimgui exists but is a large generated surface; a
hand-rolled shim covering only the widgets the editor needs may be
leaner and safer. Decide in M6 by prototyping both."). M6-T1 is this
ADR's decision point: ImGui integration spike & viewport boot.

## Options

1. **Hand-rolled shim** — `src/editor/eng_imgui_*.{h,cpp}`: a flat
   `extern "C"` surface (context / frame lifecycle / input feed /
   draw-data export) over vendored Dear ImGui + the vendored
   `imgui_impl_vulkan` backend, C-compiled into the engine sidecar.
   ImGui's C API is already the subset we need — the shim is thin:
   handle plumbing (`void*` ↔ `ImGuiContext*`), draw-data hand-off,
   and input marshalling.

2. **cimgui** — the generated C binding (`cimgui/cimgui`, MIT).
   Its default branch is `docking_inter`, but the state of the docking
   binding at decision time argues against it:
   - The latest docking binding tag is **1.93.1WIPdock (2026-10-18)** —
     generated from a WIP commit *before* Dear ImGui's official
     **v1.93.1-docking** (2026-11-27), and the release note itself
     says "I did an error in last commit". The binding lags the
     feature set the engine needs (docking) and tracks upstream only
     reactively.
   - Single maintainer; the repo's own guidance treats the docking
     binding as secondary.
   - cimgui wraps **no backends** — its README points integrators at
     elsewhere for Vulkan/GLFW. Even choosing cimgui, `imgui_impl_*`
     stays C++ and needs our own extern-C wrapper anyway.
   - The "large generated surface" is precisely what risk §18.3 flags:
     ~2k wrapped functions vs the editor's actual need (a few dozen
     widget entry points).

## Decision

**Hand-rolled shim (option 1)**, vendoring Dear ImGui at the official
tag **v1.93.1-docking** (the pinned docking release; DESIGN §15.1
pins "the docking branch tag") — a verbatim copy under `vendor/imgui/`
with both upstream backends (`imgui_impl_vulkan`, `imgui_impl_glfw`)
vendored as reference per PLAN M6-T1's "vendor ImGui docking +
Vulkan/GLFW backends". Neither backend is compiled: the shim is the
only consumer of ImGui, and both backends' models conflict with the
engine's (see below). The shim owns:

- **Context** (`eng_imgui_create/destroy`) — an ImGui context (IO +
  default fonts) as an opaque u64 handle over a small table.
- **Frame** (`eng_imgui_frame_start/frame_render` → `NewFrame`/
  `Render`, the widget seed — `eng_imgui_begin/end/text/button/
  checkbox/separator` + `set_next_window_pos/size` — and the
  `eng_imgui_draw_cmd_*` / `eng_imgui_font_atlas_*` export).
- **Input feed** (`eng_imgui_mouse_pos/mouse_button/key/char/scroll`)
  — the engine's event ring is the
  sole input source. This is architectural, not incidental: the window
  shim owns the GLFW callbacks and converts them to its event ring
  (eng_window.c), so imgui_impl_glfw's callback model would fight the
  engine's input ownership; feeding from the ring keeps one input path
  for game and editor alike, and works headless / under the stub
  window backend (testability — the M6-T1 test runs headless).
- **Render** — the exported vertex/index buffers ride an engine frame-
  graph pass after transparents (R-REN-12, R-EDIT-14), through the
  engine's pipeline/descriptor machinery, not the backend's
  per-frame device calls.

## Consequences

- The vendored tree is a pinned upstream copy (MIT, ImGui's license
  text kept at `vendor/imgui/LICENSE.txt`); updates are deliberate
  vendor bumps, never drift.
- The shim surface grows with editor needs (M6-T2+ add widget
  functions as panels require) — additive, per the engine's shim
  conventions (opaque handles, `eng_last_error`, ENG_OK/ENG_ERR).
- cimgui remains the recorded fallback: if the hand-rolled surface
  grows unwieldy by M6-T14, a binding swap stays possible because the
  editor-side API (`eng_imgui_*`) is already binding-agnostic.
- The vendored `imgui_impl_vulkan` is the reference for the draw-data
  export shape (vertex format, clip rects, per-command draws), but
  none of its Vulkan calls are compiled or run: the engine's own imgui
  pass (`eng_render_imgui_*`, shaders/passes/imgui.slang) owns
  descriptors/pipelines, so the editor never competes with the
  engine's descriptor management.

## Verification

M6-T1 test criteria (PLAN.md): headless/Xvfb run shows ImGui pixels in
readback and the Vulkan validation layer stays clean. Shipped as
`test/integration/40_imgui`: the shim builds one dockable window, the
per-command draw-data export feeds the engine's imgui pass, and the
readback proves non-clear pixels inside the window's region (and
nothing outside it), with a zero validation-message delta. The editor
overlay in the sample game (examples/05_game behind a flag) is M6-T2's
viewport boot and rides the same path.