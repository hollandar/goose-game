// The engine entry module: `namespace engine`.
//
// M0-T1 skeleton (PLAN.md): engine lifecycle stubs + version, proving the
// package's native sidecar (engine.build → cmake_target "engine_native")
// builds, links and runs. The real init/run/frame loop (engine::run with
// its trailing-block frame callback) lands in M0-T8/M5-T9; see DESIGN.md
// §4 for the target shape of this module.
//
// Everything here is main-thread only (engine.build sets
// main_thread_only = true), matching the native shims behind it.
namespace engine;

import std;

// --- Native lifecycle stubs (src/window/eng_window.c) -----------------------

extern fn eng_init() -> bool = "eng_init";
extern fn eng_shutdown() = "eng_shutdown";

// Packed version: major<<32 | minor<<16 | patch (src/core/eng_core.c).
extern fn eng_version() -> u64 = "eng_version";

// --- Public API ---------------------------------------------------------------

/// Initialize engine subsystems. Stub in M0-T1: always returns true.
/// Example:
///     guard engine::init() else { return; }
fn init() -> bool { eng_init() }

/// Shut down engine subsystems, releasing native resources. Stub in
/// M0-T1: no-op. Call once after the frame loop ends.
/// Example:
///     engine::shutdown();
fn shutdown() { eng_shutdown(); }

/// Append the engine version as text (e.g. "v0.1.0") to `out`.
/// Example:
///     var v: u8[>..] = [];
///     engine::version(v);
///     print("engine ", v);          // engine v0.1.0
fn version(out: u8[>..]&) {
    let v = eng_version();
    format(out, "v", (v >> 32) & 0xff, ".", (v >> 16) & 0xff, ".", v & 0xffff);
}
