// editor — Dear ImGui editor mode: docking shell & layout persistence,
// 3D viewport (gizmos, picking, grid), hierarchy/inspector/asset-browser/
// material/animation panels, play modes, profiler & console, keybinding
// UI. Imported only by editor roots; native ImGui/Slang shims are linked
// in only when these symbols are referenced (DESIGN.md §15.5).
// REQUIREMENTS R-EDIT-*; DESIGN.md §3/§15. Stubs at M0-T2; substance
// from M6-T1.
namespace editor;

/// Module name, for import verification and diagnostics.
fn name() -> u8[:] { "editor" }
