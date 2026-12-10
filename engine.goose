// The engine entry module: `namespace engine`.
//
// M0-T1 skeleton (PLAN.md): engine lifecycle stubs + version, proving the
// package's native sidecar (engine.build → cmake_target "engine_native")
// builds, links and runs. M0-T5 adds the platform layer at the bottom of
// this file (window + event pump, per the M0-T2 ADR's placement note).
// The real init/run/frame loop (engine::run with its trailing-block frame
// callback) lands in M0-T8/M5-T9; see DESIGN.md §4 for the target shape.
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

// === Platform: window + event pump (M0-T5) =====================================
//
// The Goose-side window layer over the native shim (src/include/
// eng_window.h): a typed handle wrapper, Config -> creation, and pump()
// draining the shim's event ring into a decoded Event snapshot. The shim
// never calls back into Goose — backend callbacks queue into a
// shim-owned ring and the frame loop drains it once per frame
// (DESIGN.md §6.2, §14).
//
// Two native backends implement the same API; CMake compiles exactly one:
//   * eng_window_glfw.c — real GLFW windows (X11/Wayland dev headers);
//   * eng_window_stub.c — headless in-memory windows with the same event
//     ring and semantics, so programs link and tests run anywhere.
//
// Event arrays cross the boundary with the physics package's blessed
// pattern: an `EngEventRaw[:]` slice arrives at C as { data, len }; C
// fills up to len and returns how many it drained (DESIGN.md §6.3).

// Raw event mirroring C's EngEvent: six 4-byte fields, no pointers — the
// packed Goose layout and the C layout are identical. Field meanings per
// kind: see the table in eng_window.h. Kind/code/action/mods hold small
// non-negative values, so i32 reads them exactly.
struct EngEventRaw {
    kind: i32,    // EV_* below
    code: i32,    // key / button / codepoint, per kind
    action: i32,  // 0 = release, 1 = press, 2 = repeat
    mods: i32,    // modifier bitmask (the backend's, passed through)
    x: f32,       // per-kind meaning
    y: f32,
}

// Event kinds — must stay in sync with EngEventKind in eng_window.h.
let EV_NONE: i32 = 0;
let EV_CLOSE: i32 = 1;
let EV_RESIZE: i32 = 2;
let EV_KEY: i32 = 3;
let EV_CHAR: i32 = 4;
let EV_MOUSE_BUTTON: i32 = 5;
let EV_CURSOR: i32 = 6;
let EV_SCROLL: i32 = 7;

// Decoded event — what game code sees from pump().
enum Event {
    Closed,
    Resized { width: i32, height: i32 },
    Key { key: i32, action: i32, mods: i32 },
    Char { codepoint: i32 },
    MouseButton { button: i32, action: i32, mods: i32 },
    Cursor { x: f32, y: f32 },
    Scroll { x: f32, y: f32 },
    Unknown { kind: i32 },    // a kind this decode doesn't know
}

// Decode one raw shim event. Pure — unit-testable without a window
// (test/unit/10_event_decode feeds it a fake shim buffer).
fn decode_event(r: EngEventRaw) -> Event {
    match r.kind {
        EV_CLOSE => Event.Closed,
        EV_RESIZE => Event.Resized { width: r.x as i32, height: r.y as i32 },
        EV_KEY => Event.Key { key: r.code, action: r.action, mods: r.mods },
        EV_CHAR => Event.Char { codepoint: r.code },
        EV_MOUSE_BUTTON => Event.MouseButton {
            button: r.code, action: r.action, mods: r.mods,
        },
        EV_CURSOR => Event.Cursor { x: r.x, y: r.y },
        EV_SCROLL => Event.Scroll { x: r.x, y: r.y },
        _ => Event.Unknown { kind: r.kind },
    }
}

// --- Native window API (both backends; see eng_window.h) -----------------------

extern fn eng_window_create(width: i32, height: i32, title: const u8[:]) -> u64 = "eng_window_create";
extern fn eng_window_destroy(handle: u64) = "eng_window_destroy";
extern fn eng_window_term() = "eng_window_term";
extern fn eng_window_poll_events(handle: u64, out: EngEventRaw[:]) -> i32 = "eng_window_poll_events";
extern fn eng_window_should_close(handle: u64) -> i32 = "eng_window_should_close";
extern fn eng_window_set_vsync(handle: u64, on: i32) -> i32 = "eng_window_set_vsync";
extern fn eng_window_set_cursor_mode(handle: u64, mode: i32) -> i32 = "eng_window_set_cursor_mode";
extern fn eng_window_inject_resize(handle: u64, width: i32, height: i32) = "eng_window_inject_resize";
extern fn eng_window_resize(handle: u64, width: i32, height: i32) -> i32 = "eng_window_resize";
extern fn eng_window_framebuffer_size(handle: u64, w: i32&, h: i32&) -> i32 = "eng_window_framebuffer_size";

// --- Config & window -----------------------------------------------------------

// Window configuration. Defaults per R-PLAT-5: 1280x720, vsync on,
// title "engine". (Grows with the engine-wide fields of DESIGN.md §4 at
// M0-T8: validation, vulkan_device, scene, editor.)
struct Config {
    title: const u8[:] = "engine",
    width: i32 = 1280,
    height: i32 = 720,
    vsync: bool = true,
}

/// The R-PLAT-5 default config.
/// Example:
///     var cfg = engine::default_config();   // 1280x720, vsync, "engine"
fn default_config() -> Config {
    Config { title: "engine", width: 1280, height: 720, vsync: true }
}

// A window: the shim's opaque handle (0 = invalid) plus the events
// decoded by the most recent pump().
struct Window {
    handle: u64,          // 0 = not open / creation failed
    width: i32,           // size at open; Resized events track changes
    height: i32,
    closed: bool,         // a CLOSE event was seen, or close was requested
    events: Event[>..],   // snapshot drained by the latest pump()
}

/// Open a window per cfg. handle == 0 means creation failed (no display,
/// backend missing) — check it before use; every function below tolerates
/// a zero handle.
/// Example:
///     var w = engine::open(engine::default_config());
///     if w.handle == 0 { print("no window"); }
fn open(cfg: Config) -> Window {
    var w = Window {
        handle: 0, width: cfg.width, height: cfg.height,
        closed: false, events: [],
    };
    w.handle = eng_window_create(cfg.width, cfg.height, cfg.title);
    if w.handle != 0 {
        eng_window_set_vsync(w.handle, if cfg.vsync { 1 } else { 0 });
    }
    return w;
}

// Events drained per pump; matches the shim's per-window ring size.
let MAX_EVENTS: i32 = 512;
let EVENT_ZERO: EngEventRaw =
    EngEventRaw { kind: 0, code: 0, action: 0, mods: 0, x: 0.0, y: 0.0 };

/// Drain the shim's queue into w.events — one snapshot per frame
/// (DESIGN.md §14) — and return how many events were decoded. Sets
/// w.closed on a CLOSE event or when the backend asks to close.
/// Example:
///     engine::pump(w);
///     for ev in w.events { ... }
fn pump(w: Window&) -> i32 {
    w.events = [];
    if w.handle == 0 { return 0; }
    var buf: EngEventRaw[>..] = [];
    buf.resize(MAX_EVENTS, EVENT_ZERO);
    let n = eng_window_poll_events(w.handle, buf);
    if n <= 0 { return 0; }
    for i in 0..n {
        let ev = decode_event(buf[i]);
        match ev {
            Closed => { w.closed = true; },
            _ => {},
        }
        w.events.push(ev);
    }
    if eng_window_should_close(w.handle) == 1 { w.closed = true; }
    return n;
}

/// Destroy the window and invalidate the handle; closing twice is safe.
/// Example:
///     engine::close(w);
fn close(w: Window&) {
    if w.handle != 0 {
        eng_window_destroy(w.handle);
        w.handle = 0;
    }
}

/// Test/debug hook (M0-T4): queue a RESIZE event through the same path
/// the backend's framebuffer callback uses, so the queue -> drain round
/// trip can be tested without a window manager resizing the window.
fn inject_resize(w: Window&, width: i32, height: i32) {
    if w.handle != 0 {
        eng_window_inject_resize(w.handle, width, height);
    }
}

/// Resize the window (M0-T7): the GLFW backend calls glfwSetWindowSize
/// (the change surfaces as a RESIZE event on the next pump), the stub
/// updates its stored size and queues the event. false on a zero handle
/// or an invalid size. The frame loop (M0-T8) pairs this with
/// framebuffer_size to drive swapchain recreation.
/// Example:
///     engine::resize(w, 800, 600);
fn resize(w: Window&, width: i32, height: i32) -> bool {
    if w.handle == 0 { return false; }
    return eng_window_resize(w.handle, width, height) == 0;
}

/// Framebuffer size in pixels (0x0 while minimized). false on a zero
/// handle. Compare against the swapchain extent to decide recreation
/// (M0-T8's frame loop does exactly this).
/// Example:
///     var fw: i32 = 0; var fh: i32 = 0;
///     if engine::framebuffer_size(w, fw, fh) { ... }
fn framebuffer_size(w: Window&, out_w: i32&, out_h: i32&) -> bool {
    out_w = 0;
    out_h = 0;
    if w.handle == 0 { return false; }
    return eng_window_framebuffer_size(w.handle, out_w, out_h) == 0;
}

/// Terminate the windowing backend once no windows remain (clean process
/// exit; safe with zero windows). The frame loop's shutdown calls this
/// (M0-T8).
fn window_term() { eng_window_term(); }
