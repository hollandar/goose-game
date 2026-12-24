// profiler.goose — the profiler & stats overlay's CPU side (M6-T11; R-EDIT-10).
//
// Two layers, one module:
//   1. Per-system CPU timers. `begin(name)` / `end(name)` bracket a
//      system's work with eng_now_ns(); `end` folds the elapsed ns into
//      the system's running exponential moving average (EMA). The
//      systems are the fixed engine set — scene / render / physics /
//      anim / input / imgui — an unknown name is a silent no-op (the
//      overlay displays the fixed set; a game may bracket anything,
//      unknown names just don't show).
//   2. History rings. `record()` samples every system's EMA (ms), the
//      frame time (ms), the GPU frame time (ms, -1 = n/a) and the
//      draw/triangle counters into rings capped at HISTORY samples
//      (120 = two seconds at 60 fps); the overlay reads them for its
//      graphs (the editor's Stats panel, M6-T11).
//
// Overhead discipline (R-EDIT-10's < 1% criterion): a begin/end pair is
// two clock reads, one branch and a float multiply — no allocation, no
// logging, no branching on state beyond the open/closed flag. The
// with/without measurement is test/unit/211_profiler's part C.
//
// This module is CPU-only: no engine::init, no device. The editor's
// Stats panel (editor.goose) and the --stats CLI (engine.goose's Config
// + 05_game) sit on top.
//
// Example:
//     import engine from "../../..";
//     import engine.profiler;
//     profiler::begin("physics");
//     physics::tick(world, steps, alpha);
//     profiler::end("physics");
//     // ... once per frame, after the frame's work:
//     profiler::record(frame_ms, gpu_ms, draw_calls, triangles);

namespace profiler;

extern fn eng_now_ns() -> u64 = "eng_now_ns";

/// The fixed system table's size — the overlay displays exactly these,
/// in this order (the history rings' per-frame layout is sys_ms's
/// column order: one entry per system per recorded frame).
const NSYS: i64 = 6;

/// The ring length in samples (120 = ~2 s at 60 fps).
const HISTORY: i64 = 120;

/// The EMA smoothing factor: ~10-frame effective window (K=0.1).
const EMA_K: f64 = 0.1;

// The system indices (the sys_ms column order).
const SYS_SCENE:   i64 = 0;
const SYS_RENDER:  i64 = 1;
const SYS_PHYSICS: i64 = 2;
const SYS_ANIM:    i64 = 3;
const SYS_INPUT:   i64 = 4;
const SYS_IMGUI:   i64 = 5;

// The per-system state (parallel arrays, NSYS entries; ensure() fills
// them on first use — no init call required).
var g_active:  bool[>..] = [];  // a begin is open right now
var g_last_ns: u64[>..]  = [];  // eng_now_ns at the last begin
var g_ema_ms:  f64[>..]  = [];  // smoothed per-call cost (ms)
var g_calls:   u64[>..]  = [];  // completed samples since reset

// The history rings (frame-aligned: sys_ms holds NSYS entries per
// recorded frame, in SYS_* order).
var g_frame_ms: f64[>..] = [];
var g_gpu_ms:   f64[>..] = [];
var g_sys_ms:   f64[>..] = [];

// The last recorded frame's counters (the overlay's readouts; the
// render-side truth is render::stats_get — record() is fed from it).
var g_draw_calls: i64 = 0;
var g_triangles:  i64 = 0;

// private: lazy-init plumbing — every entry point calls it; users never do.
/// Fill the state arrays on first use (idempotent; every entry point
/// calls it so no init ordering is ever required).
fn ensure() {
    if g_active.len == NSYS { return; }
    g_active.clear();
    g_last_ns.clear();
    g_ema_ms.clear();
    g_calls.clear();
    var i: i64 = 0;
    while i < NSYS {
        g_active.push(false);
        g_last_ns.push(0);
        g_ema_ms.push(0.0);
        g_calls.push(0);
        i = i + 1;
    }
}

/// The fixed table's index for `name` (-1 = unknown — a silent no-op).
/// Example:
///     let i = profiler::system_idx("physics");   // 2; -1 = unknown name
fn system_idx(name: const u8[:]) -> i64 {
    if name == "scene" { return SYS_SCENE; }
    if name == "render" { return SYS_RENDER; }
    if name == "physics" { return SYS_PHYSICS; }
    if name == "anim" { return SYS_ANIM; }
    if name == "input" { return SYS_INPUT; }
    if name == "imgui" { return SYS_IMGUI; }
    return -1;
}

/// Open the `name` timer. A second begin before the end is ignored (the
/// outer bracket wins — no nested timing); an unknown name is a no-op.
/// Example:
///     profiler::begin("physics");
fn begin(name: const u8[:]) {
    ensure();
    let i = system_idx(name);
    if i < 0 { return; }
    if g_active[i] { return; }
    g_active[i] = true;
    g_last_ns[i] = eng_now_ns();
}

/// Close the `name` timer and fold the elapsed ns into its EMA. A close
/// without a begin is a no-op (never negative, never a crash).
/// Example:
///     profiler::end("physics");
fn end(name: const u8[:]) {
    ensure();
    let i = system_idx(name);
    if i < 0 { return; }
    if !g_active[i] { return; }
    let now = eng_now_ns();
    let ms = (now - g_last_ns[i]) as f64 / 1000000.0;
    if g_calls[i] == 0 {
        g_ema_ms[i] = ms;
    } else {
        g_ema_ms[i] = g_ema_ms[i] + EMA_K * (ms - g_ema_ms[i]);
    }
    g_calls[i] = g_calls[i] + 1;
    g_active[i] = false;
}

/// Sample one frame into the history rings: every system's EMA (ms),
/// the frame time (ms), the GPU frame time (ms; pass -1 when the device
/// reports no timestamp support), and the frame's draw/triangle counts
/// (from render::stats_get). Call once per frame, after the frame's
/// work. The rings cap at HISTORY samples (the oldest drop when the
/// ring would double past the cap — amortized O(1) per frame).
/// Example:
///     var st = default<render::RenderStats>();
///     render::stats_get(st);
///     profiler::record(engine::unscaled_dt() * 1000.0, -1.0,
///                      st.draw_calls, st.triangles);
fn record(frame_ms: f64, gpu_ms: f64, draws: i64, tris: i64) {
    ensure();
    g_draw_calls = draws;
    g_triangles = tris;
    g_frame_ms.push(frame_ms);
    g_gpu_ms.push(gpu_ms);
    var i: i64 = 0;
    while i < NSYS {
        g_sys_ms.push(g_ema_ms[i]);
        i = i + 1;
    }
    if g_frame_ms.len > 2 * HISTORY {
        let drop = g_frame_ms.len - HISTORY;
        var f:  f64[>..] = [];
        var g2: f64[>..] = [];
        var k = drop;
        while k < g_frame_ms.len {
            f.push(g_frame_ms[k]);
            g2.push(g_gpu_ms[k]);
            k = k + 1;
        }
        g_frame_ms = copy(f);
        g_gpu_ms = copy(g2);
        var s: f64[>..] = [];
        k = drop * NSYS;
        while k < g_sys_ms.len {
            s.push(g_sys_ms[k]);
            k = k + 1;
        }
        g_sys_ms = copy(s);
    }
}

/// The EMA of the `name` system in ms (0.0 = unknown or no samples).
/// Example:
///     let p = profiler::ms("physics");
fn ms(name: const u8[:]) -> f64 {
    ensure();
    let i = system_idx(name);
    if i < 0 { return 0.0; }
    return g_ema_ms[i];
}

/// The frame time of the last recorded frame, in ms (0.0 = none yet).
/// Example:
///     let ms = profiler::last_frame_ms();
fn last_frame_ms() -> f64 {
    if g_frame_ms.len == 0 { return 0.0; }
    return g_frame_ms[g_frame_ms.len - 1];
}

/// The GPU frame time of the last recorded frame, in ms
/// (-1.0 = unsupported / not resolved yet / none recorded).
/// Example:
///     let ms = profiler::last_gpu_ms();   // -1.0 = no timestamp support
fn last_gpu_ms() -> f64 {
    if g_gpu_ms.len == 0 { return -1.0; }
    return g_gpu_ms[g_gpu_ms.len - 1];
}

/// The recorded draw-call count of the last frame (0 = none yet).
/// Example:
///     let d = profiler::draws();
fn draws() -> i64 { return g_draw_calls; }

/// The recorded triangle count of the last frame (0 = none yet).
/// Example:
///     let t = profiler::tris();
fn tris() -> i64 { return g_triangles; }

/// The number of recorded samples so far (<= HISTORY after the cap).
/// Example:
///     let n = profiler::history_len();
fn history_len() -> i64 { return g_frame_ms.len; }

/// The frame-time history, oldest first (a copy; len <= HISTORY). The
/// overlay's PlotLines source — the editor converts f64 -> f32.
/// Example:
///     let hist = profiler::history_frame();
fn history_frame() -> f64[>..] {
    let n = g_frame_ms.len;
    var out: f64[>..] = [];
    var start = n - HISTORY;
    if start < 0 { start = 0; }
    var k = start;
    while k < n {
        out.push(g_frame_ms[k]);
        k = k + 1;
    }
    return out;
}

/// The GPU-time history, oldest first (a copy; len <= HISTORY).
/// Example:
///     let hist = profiler::history_gpu();
fn history_gpu() -> f64[>..] {
    let n = g_gpu_ms.len;
    var out: f64[>..] = [];
    var start = n - HISTORY;
    if start < 0 { start = 0; }
    var k = start;
    while k < n {
        out.push(g_gpu_ms[k]);
        k = k + 1;
    }
    return out;
}

/// The `name` system's EMA history, oldest first (a copy; empty when
/// the system is unknown). The overlay's per-system PlotLines source.
/// Example:
///     let hist = profiler::history_sys("physics");
fn history_sys(name: const u8[:]) -> f64[>..] {
    ensure();
    let i = system_idx(name);
    var out: f64[>..] = [];
    if i < 0 { return out; }
    let n = g_sys_ms.len;
    let frames = n / NSYS; // the recorded frames the ring holds
    var start = frames - HISTORY;
    if start < 0 { start = 0; }
    var f = start;
    while f < frames {
        out.push(g_sys_ms[f * NSYS + i]);
        f = f + 1;
    }
    return out;
}

/// Reset every system's stats and the history rings (the overlay's
/// "clear" action; tests use it for isolation).
/// Example:
///     profiler::reset();
fn reset() {
    g_active.clear();
    g_last_ns.clear();
    g_ema_ms.clear();
    g_calls.clear();
    g_frame_ms.clear();
    g_gpu_ms.clear();
    g_sys_ms.clear();
    g_draw_calls = 0;
    g_triangles = 0;
}
