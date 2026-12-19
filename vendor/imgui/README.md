# vendor/imgui — Dear ImGui (pinned)

Upstream: https://github.com/ocornut/imgui
Tag: **v1.93.1-docking** (commit 144727f, 2026-11-27) — the official
docking-branch release DESIGN.md §15.1 pins ("the docking branch tag").
License: MIT (LICENSE.txt, upstream's).

Vendored files (upstream paths kept):

| File | Role |
|---|---|
| imgui.h / imgui.cpp / imgui_draw.cpp / imgui_tables.cpp / imgui_widgets.cpp | ImGui core — **compiled** (eng_imgui object lib) |
| imgui_internal.h | core-internal header (imgui.cpp's) |
| imstb_rectpack.h / imstb_textedit.h / imstb_truetype.h | upstream's bundled stb headers |
| imconfig.h | upstream default, unmodified |
| backends/imgui_impl_vulkan.{h,cpp} | **reference only, not compiled** — the engine renders ImGui draw data through its own frame-graph pass (ADR-09); the backend is the reference for blend state, vertex format and descriptor conventions |
| backends/imgui_impl_glfw.{h,cpp} | **reference only, not compiled** — input is fed from the engine's event ring (ADR-09); the backend's GLFW-key→ImGuiKey table is the reference for the shim's mapping |

Rules:
- Upstream files are copied verbatim; updates are deliberate vendor bumps
  (new tag → re-copy → re-run gates), never in-place edits. Engine-side
  glue lives in `src/editor/eng_imgui.cpp`, never here.
- The GLFW-key→ImGuiKey mapping the shim carries mirrors
  `imgui_impl_glfw.cpp`'s `ProcessKey` switch (1.91.5+ `io.AddKeyEvent`
  model); when bumping ImGui, re-diff that switch.