// render — Vulkan device & queues, swapchain, frame graph and passes
// (shadow / opaque PBR / skybox / transparent / post / debug), materials,
// pipeline cache, GPU stats, debug draw.
// REQUIREMENTS R-REN-*; DESIGN.md §3/§9. Stubs at M0-T2; substance from
// M0-T6 (device), M0-T9 (shaders), M1/M2 (passes).
namespace render;

/// Module name, for import verification and diagnostics.
fn name() -> u8[:] { "render" }
