// assets — asset registry (path → handle, refcount, content hash),
// glTF import, texture import & upload, material assets (.mat),
// watch/re-import.
// REQUIREMENTS R-ASSET-*; DESIGN.md §3/§11. Stubs at M0-T2; substance
// from M1-T2.
namespace assets;

/// Module name, for import verification and diagnostics.
fn name() -> u8[:] { "assets" }
