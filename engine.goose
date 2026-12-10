// The engine entry module: `namespace engine`.
//
// M0-T1 skeleton (PLAN.md): engine lifecycle stubs + version, proving the
// package's native sidecar (engine.build → cmake_target "engine_native")
// builds, links and runs. M0-T5 adds the platform layer (window + event
// pump). M0-T8 (this revision) adds the frame loop: engine::run() with
// its per-frame block (Goose §7.6 trailing-block sugar), the time
// services (frame count, time scale, pause), the fixed-step accumulator
// (60 Hz default, interpolation hook for M4 physics), and the clean
// init -> run -> shutdown lifecycle over window + swapchain (DESIGN.md
// §4/§5).
//
// Everything here is main-thread only (engine.build sets
// main_thread_only = true), matching the native shims behind it.
namespace engine;

import std;
import render; // sibling module (packages.md §4): the frame loop drives
               // the swapchain through render's begin_frame/end_frame.

// --- Native lifecycle stubs (src/window/eng_window.c) -----------------------

extern fn eng_init() -> bool = "eng_init";
extern fn eng_shutdown() = "eng_shutdown";

// Packed version: major<<32 | minor<<16 | patch (src/core/eng_core.c).
extern fn eng_version() -> u64 = "eng_version";

// Monotonic nanosecond clock (src/core/eng_core.c, M0-T8): the frame
// loop's dt source — never runs backwards, ignores wall-clock steps.
extern fn eng_now_ns() -> u64 = "eng_now_ns";

// --- Public API ---------------------------------------------------------------

/// Initialize the engine: window first (GLFW's required Vulkan instance
/// extensions are enabled at instance creation, so the window must exist
/// before render::init — DESIGN §9), then Vulkan device + window surface
/// + swapchain. Vulkan failures are graceful (logged, window-only mode:
/// the frame loop, timing and the game block still run — machines without
/// a loader/ICD behave identically to the headless window stub). Returns
/// false only when the window itself could not be created. Call run()
/// after a true, shutdown() after run() returns.
/// Example:
///     guard engine::init(engine::default_config()) else { return; }
fn init(cfg: Config) -> bool {
    // Defensive: a previous run that forgot shutdown() must not leak its
    // window/device into this one.
    if g_window.handle != 0 { close(g_window); }
    if g_device.handle != 0 { render::shutdown(g_device); }

    g_window = open(cfg);
    if g_window.handle == 0 {
        log("window creation failed (no display, or backend missing)");
        return false;
    }
    eng_init();

    // Track the framebuffer size so check_resize() only recreates on an
    // actual change (the swapchain extent can be clamped by the surface's
    // capabilities, so it must not be compared against the window size).
    var fw: i32 = 0;
    var fh: i32 = 0;
    framebuffer_size(g_window, fw, fh);
    g_fw = fw;
    g_fh = fh;

    g_device = render::init(cfg.validation, cfg.vulkan_device);
    if g_device.handle == 0 {
        log("no Vulkan device — running window-only (frame loop still live)");
        return true;
    }
    if render::window_surface_supported() {
        g_surface = render::surface_from_window(g_device, g_window.handle);
    }
    if g_surface != 0 {
        g_swapchain = render::swapchain_create(g_device, g_surface,
                                               g_window.width, g_window.height);
        if g_swapchain.handle == 0 {
            log("no swapchain — running window-only");
        }
    }
    return true;
}

/// Shut down everything init() created, in reverse order: swapchain ->
/// surface -> device -> instance, then the window and the windowing
/// backend. Module state resets, so init() can run again (tests do).
/// Safe to call when init() failed or never ran.
/// Example:
///     engine::shutdown();
fn shutdown() {
    render::swapchain_destroy(g_swapchain);
    if g_surface != 0 {
        render::surface_destroy(g_surface);
        g_surface = 0;
    }
    render::shutdown(g_device); // device, then instance; no-op on failure
    close(g_window);
    window_term();
    eng_shutdown();

    // Fresh state for the next init/run cycle.
    g_window = Window {
        handle: 0, width: 0, height: 0, closed: false, events: [],
    };
    g_device = render::VkDevice {
        instance: 0, handle: 0, api_version: 0, vendor_id: 0, device_id: 0,
        device_type: 0, graphics_family: -1, present_family: -1,
        compute_family: -1, queue_family_count: 0, name_len: -1,
        name: [0; 256], error: [],
    };
    g_swapchain = render::Swapchain {
        surface: 0, handle: 0, width: 0, height: 0, image_count: 0,
        format: 0, color_space: 0, present_mode: 0, error: [],
    };
    g_frame_count = 0;
    g_time_scale = 1.0;
    g_paused = false;
    g_fixed = acc_new(DEFAULT_FIXED_STEP_HZ);
    g_interp_alpha = 0.0;
    g_last_steps = 0;
    g_fw = -1;
    g_fh = -1;
}

/// Log a lifecycle message to stderr (the engine log facade, M1-T10, will
/// replace this; stderr keeps test stdout comparisons clean).
fn log(msg: const u8[:]) {
    var line: u8[>..] = [];
    format(line, "engine: ", msg, "\n");
    write_stderr(line);
}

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

// Window + engine configuration. Defaults per R-PLAT-5: 1280x720, vsync
// on, title "engine". M0-T8 grows it with the engine-wide fields of
// DESIGN.md §4 that init() consumes now (validation, vulkan_device);
// scene/editor land with the systems that read them (M5/M6).
struct Config {
    title: const u8[:] = "engine",
    width: i32 = 1280,
    height: i32 = 720,
    vsync: bool = true,
    validation: bool = false,     // Vulkan validation layer + debug messenger
    vulkan_device: const u8[:] = "", // substring device-name override ("")
}

/// The R-PLAT-5 default config.
/// Example:
///     var cfg = engine::default_config();   // 1280x720, vsync, "engine"
fn default_config() -> Config {
    Config {
        title: "engine", width: 1280, height: 720, vsync: true,
        validation: false, vulkan_device: "",
    }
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
/// exit; safe with zero windows). The frame loop's shutdown calls this.
fn window_term() { eng_window_term(); }

// === Fixed-step accumulator (M0-T8; R-PHY-2 harness) ============================
//
// Simulation runs on a fixed step (60 Hz default) while rendering runs at
// the display rate: acc_advance() converts elapsed (scaled) time into a
// whole number of steps and keeps the remainder as interpolation carry.
// M4 physics plugs its ticks into run()'s step hook and interpolates
// render transforms with interp_alpha(); until then the steps are only
// counted. Pure functions over plain state: unit-testable without a
// window or Vulkan (test/unit/40_accumulator).
//
// Declared before the frame-loop state below: g_fixed's initializer runs
// at module init, and globals initialize in declaration order (§11.1).

/// Default fixed step rate (PLAN M0-T8: 60 Hz).
const DEFAULT_FIXED_STEP_HZ: f64 = 60.0;

/// Upper bound on one frame's raw dt (seconds): after a stall (alt-tab,
/// debugger) the accumulator catches up at most this much simulated time
/// — the classic spiral-of-death guard.
const MAX_FRAME_DT: f64 = 0.25;

struct Accumulator {
    carry: f64,   // unconsumed time, kept below one step
    step: f64,    // fixed step period in seconds
    steps: u64,   // total steps consumed since acc_new (diagnostics)
}

/// Fresh accumulator at the given rate (Hz).
/// Example:
///     var a = engine::acc_new(60.0);
fn acc_new(step_hz: f64) -> Accumulator {
    return Accumulator { carry: 0.0, step: 1.0 / step_hz, steps: 0 };
}

/// Add dt to the carry and return how many fixed steps it produced
/// (steps * step <= carry + dt, within float error). The caller runs
/// that many ticks; the remainder stays for the next call. Negative dt
/// counts as 0.
/// Example:
///     let steps = engine::acc_advance(a, dt);
fn acc_advance(a: Accumulator&, dt: f64) -> i32 {
    let d = if dt < 0.0 { 0.0 } else { dt };
    a.carry = a.carry + d;
    var steps: i32 = 0;
    while a.carry >= a.step {
        a.carry = a.carry - a.step;
        steps = steps + 1;
        a.steps = a.steps + 1;
    }
    return steps;
}

/// Interpolation alpha in [0, 1): how far the carry sits into the next
/// step — render transforms lerp between previous and current physics
/// state with it (M4; DESIGN §13).
/// Example:
///     let alpha = engine::acc_alpha(a);
fn acc_alpha(a: Accumulator&) -> f64 {
    if a.step <= 0.0 { return 0.0; }
    return a.carry / a.step;
}

/// Interpolation alpha of the most recent frame (0 outside a run).
fn interp_alpha() -> f64 { g_interp_alpha }

/// Fixed steps the most recent frame consumed (0 outside a run). The M4
/// physics hook runs exactly this many ticks.
fn last_fixed_steps() -> i32 { g_last_steps }

// === Frame-loop state (M0-T8) ===================================================
//
// Top-level `var`s: module state owned by init/run/shutdown, reset by
// shutdown() so the next init() starts fresh (tests run several cycles).
// The window/device/swapchain structs carry resizable tails (events,
// error) — verified to work as top-level state.

var g_window: Window = Window {
    handle: 0, width: 0, height: 0, closed: false, events: [],
};
var g_device: render::VkDevice = render::VkDevice {
    instance: 0, handle: 0, api_version: 0, vendor_id: 0, device_id: 0,
    device_type: 0, graphics_family: -1, present_family: -1,
    compute_family: -1, queue_family_count: 0, name_len: -1,
    name: [0; 256], error: [],
};
var g_surface: u64 = 0; // 0 = no surface (window-only mode)
var g_swapchain: render::Swapchain = render::Swapchain {
    surface: 0, handle: 0, width: 0, height: 0, image_count: 0,
    format: 0, color_space: 0, present_mode: 0, error: [],
};
var g_frame_count: u64 = 0;
var g_time_scale: f64 = 1.0;
var g_paused: bool = false;
var g_last_ns: u64 = 0;      // monotonic clock at the previous frame
var g_fixed: Accumulator = acc_new(DEFAULT_FIXED_STEP_HZ);
var g_interp_alpha: f64 = 0.0;
var g_last_steps: i32 = 0;  // fixed steps the last frame consumed
var g_fw: i32 = -1;         // last-seen framebuffer size (resize edge
var g_fh: i32 = -1;         // detection — see check_resize)

// === Time services (M0-T8; DESIGN §4) ===========================================

/// Simulation time scale (1.0 = real time). The block receives scaled dt
/// and the fixed-step accumulator consumes scaled time; negative scales
/// clamp to 0 (time does not run backwards).
/// Example:
///     engine::set_time_scale(0.5);   // half speed
fn time_scale() -> f64 { g_time_scale }

fn set_time_scale(s: f64) {
    g_time_scale = if s < 0.0 { 0.0 } else { s };
}

/// Freeze simulation time: dt becomes 0. The block and presenting keep
/// running — pause is a simulation state, not a stopped engine.
/// Example:
///     engine::pause();
fn pause() { g_paused = true; }

/// Resume after pause().
/// Example:
///     engine::unpause();
fn unpause() { g_paused = false; }

/// Frames run() has delivered this session — 1-based, so inside the
/// block it is the current frame number (a block can stop the run at an
/// exact count with engine::request_close()). Resets on shutdown().
/// Example:
///     if engine::frame_count() >= 100 { engine::request_close(); }
fn frame_count() -> u64 { g_frame_count }

/// Ask the frame loop to stop: the current frame finishes and run()
/// returns. Equivalent to the user closing the window (pump() sets
/// closed on a CLOSE event).
/// Example:
///     engine::request_close();
fn request_close() { g_window.closed = true; }

// === The frame loop (M0-T8; DESIGN §4/§5.1) =====================================
//
// run() takes the game's per-frame logic as a generic block parameter —
// Goose function values are compile-time entities (§7.6), so the engine
// passes callbacks at the single entry point instead of a registration
// API. The real sugar (verified against goose v2026.6) is:
//
//     engine::run() { dt => { ... } };   // or the implicit `it` form
//
// (DESIGN §5.1's `frame(dt) { ... }` spelling was an idealization; the
// docs were updated to match.) Per frame: monotonic dt (clamped) ->
// scale/pause -> pump events -> resize check -> fixed-step accumulator
// -> begin_frame (acquire) -> the block -> interpolation alpha ->
// end_frame (submit + present). The loop ends when the window closes
// (user, or request_close() from the block). Without a swapchain
// (window-only mode: no loader/ICD, or surface/swapchain failure) the
// loop is pure logic + timing — games and tests run identically
// everywhere.

/// Run the frame loop until the window closes. The block runs once per
/// frame with the scaled frame delta; engine::frame_count() is 1-based
/// inside it. Returns when the loop ends; call shutdown() after.
/// Example:
///     engine::run() { dt => { my_update(dt); } };
fn run<F: fn(f64)>() {
    if g_window.handle == 0 { return; } // init() failed or never ran
    // `closed` is this run's stop flag (set by pump() on a CLOSE event or
    // by request_close()); a previous run's close must not turn this run
    // into a no-op. A genuinely closed window is re-closed by pump() on
    // the first frame — the backend's should_close() reports it.
    g_window.closed = false;
    g_last_ns = eng_now_ns();           // first dt starts from now
    while !g_window.closed {
        // 1. Real dt from the monotonic clock, clamped (spiral-of-death
        //    guard: a stall catches up at most MAX_FRAME_DT of sim time).
        let now = eng_now_ns();
        var raw_dt = (now - g_last_ns) as f64 * 1.0e-9;
        g_last_ns = now;
        if raw_dt < 0.0 { raw_dt = 0.0; }
        if raw_dt > MAX_FRAME_DT { raw_dt = MAX_FRAME_DT; }

        // 2. Scaled dt: pause freezes sim time (the block still runs —
        //    the engine keeps presenting), time_scale stretches it.
        let sdt = if g_paused { 0.0 } else { raw_dt * g_time_scale };

        // 3. Events: close/resize/key/... (pump sets g_window.closed).
        pump(g_window);

        // 4. Window framebuffer moved -> recreate the swapchain to match.
        check_resize();

        // 5. Fixed step BEFORE the block (DESIGN §4). M4 physics ticks
        //    run here; until then the steps are counted only.
        g_last_steps = acc_advance(g_fixed, sdt);

        // 6. Frame boundary: acquire before the block so M9 records draws
        //    inside it; present after. Window-only mode skips both.
        var idx: i64 = -1;
        if g_swapchain.handle != 0 {
            idx = render::begin_frame(g_swapchain, -1);
            if idx < 0 {
                if idx == render::ERR_OUT_OF_DATE as i64 {
                    recreate_swapchain();
                    continue; // retry: pump + resize already ran this pass
                }
                // Device lost or other failure: stop cleanly, not spin.
                request_close();
                continue;
            }
        }

        // 7. The game block. frame_count() is 1-based and already counts
        //    this frame, so a block can stop the run at an exact count.
        g_frame_count = g_frame_count + 1;
        F(sdt);

        // 8. Interpolation hook (DESIGN §13): alpha for render
        //    transforms, computed after the block; M4 reads interp_alpha.
        g_interp_alpha = acc_alpha(g_fixed);

        // 9. Present.
        if idx >= 0 {
            let pr = render::end_frame(g_swapchain, idx);
            if pr == render::ERR_OUT_OF_DATE { recreate_swapchain(); }
        }
    }
}

/// Recreate the swapchain at the window's current framebuffer size — the
/// resize / out-of-date path. Minimized (0x0): nothing valid to recreate
/// to, the restore triggers the recreate. A failed recreation stops the
/// loop cleanly rather than spin on a dead swapchain.
fn recreate_swapchain() {
    if g_swapchain.handle == 0 { return; }
    var fw: i32 = 0;
    var fh: i32 = 0;
    if !framebuffer_size(g_window, fw, fh) { return; }
    if fw <= 0 || fh <= 0 { return; }
    g_fw = fw;
    g_fh = fh;
    if !render::recreate(g_swapchain, fw, fh) {
        request_close();
    }
}

/// Per-frame resize check: the window's framebuffer size vs. the last
/// one seen. Only an actual change recreates — the swapchain extent can
/// be clamped by the surface's capabilities, so comparing against it
/// would recreate every frame. Minimized (0x0) is skipped.
fn check_resize() {
    if g_swapchain.handle == 0 { return; }
    var fw: i32 = 0;
    var fh: i32 = 0;
    if !framebuffer_size(g_window, fw, fh) { return; }
    if fw <= 0 || fh <= 0 { return; }
    if fw == g_fw && fh == g_fh { return; }
    recreate_swapchain();
}
