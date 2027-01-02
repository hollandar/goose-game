// The engine entry module: `namespace engine`.
//
// M0-T1 skeleton (PLAN.md): engine lifecycle stubs + version, proving the
// package's native sidecar (engine.build → cmake_target "engine_native")
// builds, links and runs. M0-T5 adds the platform layer (window + event
// pump). M0-T8 (this revision) adds the frame loop: engine::run() with
// its per-frame block (Goose §7.6 trailing-block sugar), the time
// services (frame count, time scale, pause), the fixed-step accumulator
// (60 Hz default, the alpha physics::tick interpolates with), and the clean
// init -> run -> shutdown lifecycle over window + swapchain (DESIGN.md
// §4/§5).
//
// Everything here is main-thread only (engine.build sets
// main_thread_only = true), matching the native shims behind it.
namespace engine;

import std;
import json; // config file layer (M0-T10)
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
/// before render::init — DESIGN §9), then Vulkan device + surface +
/// swapchain. The surface is the window's when one exists and the backend
/// supports it; otherwise init falls back to VK_EXT_headless_surface and
/// the engine renders offscreen (CI's headless variant — display-less
/// machines, the headless window stub, GLFW-less builds). Vulkan failures
/// are graceful (logged, window-only mode: the frame loop, timing and the
/// game block still run — machines without a loader/ICD behave identically
/// to the headless window stub). Returns false only when there is nothing
/// to run (no window AND no Vulkan device). Call run() after a true,
/// shutdown() after run() returns.
///
/// Init order (finalized M5-T9; DESIGN §4/§9): defensive close of any
/// stale state -> window -> eng_init -> render::init -> surface (the
/// window's when one exists and is supported, else VK_EXT_headless_
/// surface) -> swapchain. Error propagation is DATA: the bool is the
/// all-or-nothing answer (false = nothing to run — the game exits);
/// every partial failure degrades with a log and keeps the loop live,
/// so the game probes headless() / swapchain() to adapt (e.g. picking
/// a frame cap), and post-init subsystem failures are i32 codes +
/// last_error strings — nothing throws, nothing panics across the
/// boundary (R-EXT-5's flat-data rule).
/// Example:
///     guard engine::init(engine::default_config()) else { return; }
fn init(cfg: Config) -> bool {
    // Defensive: a previous run that forgot shutdown() must not leak its
    // window/device into this one.
    if g_window.handle != 0 { close(g_window); }
    if g_device.handle != 0 { render::shutdown(g_device); }

    // Ordering (§9): the window opens before render::init — eng_vk's
    // instance creation asks GLFW for the required extensions, and GLFW
    // probes its platform when the first window is created. cfg's string
    // fields are views (config-file / CLI strings); §5.1 rejects a
    // whole-assignment to a resizable-tailed global (§4.4's
    // clear-then-construct) while a mixed-provenance struct like cfg can
    // still be read — so its view field is extracted first, cfg dies at
    // its last read (open), and the extracted view dies inside the call
    // that consumes it. Window holds no views of its own, so it is
    // built first and assigned after (copy(): variable-size, §4.1).
    let pref = cfg.vulkan_device;
    let validation = cfg.validation;
    // M6-T12's debug-build flag (Config.debug / --debug): extracted
    // with the other bools before cfg dies at open() (same §5.1 rule
    // as the strings — the whole struct's views end there).
    let dbg = cfg.debug;
    let w = open(cfg); // cfg dies here
    eng_init();
    set_debug_build(dbg);
    let d = render::init(validation, pref);
    g_window = copy(w);
    g_device = copy(d);

    if g_window.handle == 0 {
        // Not fatal by itself: with a Vulkan device the engine still runs
        // headless (VK_EXT_headless_surface below).
        log("window creation failed (no display, or backend missing)");
    }

    // Track the framebuffer size so check_resize() only recreates on an
    // actual change (the swapchain extent can be clamped by the surface's
    // capabilities, so it must not be compared against the window size).
    var fw: i32 = 0;
    var fh: i32 = 0;
    framebuffer_size(g_window, fw, fh);
    g_fw = fw;
    g_fh = fh;

    if g_device.handle == 0 {
        if g_window.handle == 0 {
            log("no window and no Vulkan device - nothing to run");
            return false;
        }
        log("no Vulkan device - running window-only (frame loop still live)");
        return true;
    }
    if g_window.handle != 0 && render::window_surface_supported() {
        g_surface = render::surface_from_window(g_device, g_window.handle);
    }
    if g_surface == 0 {
        // No window surface: display-less machine, the headless window
        // stub, or no window at all. VK_EXT_headless_surface keeps the
        // engine rendering offscreen (R-LOOP-6) instead of window-only.
        g_surface = render::headless_surface(g_device);
        if g_surface != 0 {
            g_headless = true;
            log("headless surface - offscreen rendering (no window surface)");
        }
    }
    if g_surface != 0 {
        g_swapchain = render::swapchain_create(g_device, g_surface,
                                               g_window.width, g_window.height);
        if g_swapchain.handle == 0 {
            log("no swapchain - running window-only");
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
        instance:       0, handle: 0, api_version: 0, vendor_id: 0, device_id: 0,
        device_type:    0, graphics_family: -1, present_family: -1,
        compute_family: -1, queue_family_count: 0, name_len: -1,
        name:           [0; 256], error: [],
    };
    g_swapchain = render::Swapchain {
        surface: 0, handle: 0, width: 0, height: 0, image_count: 0,
        format:  0, color_space: 0, present_mode: 0, error: [],
    };
    g_frame_count = 0;
    g_frame_index = -1;
    g_headless = false;
    g_time_scale = 1.0;
    g_paused = false;
    g_unscaled_dt = 0.0;
    g_fixed = acc_new(DEFAULT_FIXED_STEP_HZ);
    g_interp_alpha = 0.0;
    g_last_steps = 0;
    g_fw = -1;
    g_fh = -1;
}

// === Logging (M0-T10; R-LOOP-4, R-EDIT-11 foundation) ============================
//
// Level + category tagged messages with two sinks: the console (stderr,
// always on — the engine's existing behavior) and an optional file sink
// (append-per-line, crash-safe per R-LOOP-4: a crash loses at most the
// line in flight). The facade keeps the engine's existing `log(msg)`
// spelling (INFO, category "engine") so every current caller keeps
// working.
//
// Goose v1 function values cannot be stored (§7.6: "storing them,
// returning them, or putting them in data is a compile error"), so sinks
// are DATA, not callbacks: the file sink is a path in a global. The
// editor console (R-EDIT-11) reads the capture ring below — the ring-
// buffer half of this note, M6-T12. PLAN's "thread-safe single-writer
// queue drained by pump" is deferred to M4 (the first threading
// consumer): the engine is main-thread-only today (engine.build),
// so a queue would only defer writes and weaken crash-safety.
//
// Levels are i32 constants (no FFI/enum friction), categories are an i64
// bitmask; both filters apply before any sink runs.

/// Log levels, ascending severity (R-LOOP-4: at least debug/info/warn/
/// error). Messages below the current level are dropped.
const LOG_DEBUG: i32 = 0;
const LOG_INFO:  i32 = 1;
const LOG_WARN:  i32 = 2;
const LOG_ERROR: i32 = 3;

/// Category masks: a message carries one, the engine's filter is a mask;
/// a message passes when (msg_mask & filter_mask) != 0.
const LOG_CAT_DEFAULT: i64 = 1; // engine messages (the facade's category)
const LOG_CAT_GFX:     i64 = 8; // render/GPU
const LOG_CAT_PHYSICS: i64 = 16;
const LOG_CAT_ALL:     i64 = 0x7fffffff; // "no filtering" (the starting mask)

var g_log_level:       i32     = LOG_INFO;    // threshold (log_set_level)
var g_log_cat_mask:    i64     = LOG_CAT_ALL; // category filter (log_set_category_mask)
var g_log_file:        u8[>..] = [];          // file sink path ("" = none)
var g_log_file_on:     bool    = false;
var g_log_file_warned: bool    = false; // report a write failure once

/// Log `msg` at INFO under category "engine" — the facade every existing
/// engine call site uses (kept for M0 compatibility).
/// Example:
///     engine::log("engine initialized");
fn log(msg: const u8[:]) {
    log_at(LOG_INFO, "engine", msg, LOG_CAT_DEFAULT);
}

/// Log `msg` at INFO with an explicit category name.
/// Example:
///     engine::log("frame budget blown", "gfx");
fn log(msg: const u8[:], category: const u8[:]) {
    log_at(LOG_INFO, category, msg, LOG_CAT_DEFAULT);
}

/// Log `msg` at an explicit level + category name.
/// Example:
///     engine::log("retrying", engine::LOG_WARN, "assets");
fn log(msg: const u8[:], level: i32, category: const u8[:]) {
    log_at(level, category, msg, LOG_CAT_DEFAULT);
}

/// Log `msg` at an explicit level + category mask — the full facade
/// without a source location (log_src_at carries one).
/// Levels: LOG_DEBUG/LOG_INFO/LOG_WARN/LOG_ERROR; masks: the LOG_CAT_*
/// constants (or any bits the game defines). Messages below the current
/// level (log_set_level) or outside the category mask
/// (log_set_category_mask) are dropped from the sinks — but every
/// message is captured in the console ring regardless (M6-T12: the
/// console's own filters govern what it displays). Accepted messages go
/// to the console (stderr) and, when enabled, the file sink.
/// Example:
///     engine::log_at(engine::LOG_WARN, "physics", "deep contact", engine::LOG_CAT_PHYSICS);
fn log_at(level: i32, category: const u8[:], msg: const u8[:], cat_mask: i64) {
    log_src_at(level, category, msg, cat_mask, "");
}

/// The full logging facade with a source location: like log_at, but the
/// captured entry also carries `src` — the console shows it as a second
/// column ("file:line"; "" = none). Goose does not expose the caller's
/// source position, so the location is caller-supplied (R-EDIT-11's
/// "where available"). The sinks' behavior is log_at's exactly.
/// Example:
///     engine::log_src_at(engine::LOG_WARN, "physics", "deep contact",
///                        engine::LOG_CAT_PHYSICS, "physics.goose:88");
fn log_src_at(level: i32, category: const u8[:], msg: const u8[:],
              cat_mask: i64, src: const u8[:]) {
    // Capture first (before the sinks' filters): the console ring holds
    // every level/category the run logged — the editor's console panel
    // filters for display (M6-T12, R-EDIT-11).
    console_capture(level, category, msg, cat_mask, src, false);
    if level < g_log_level { return; }
    if (cat_mask & g_log_cat_mask) == 0 { return; }
    var line: u8[>..] = [];
    format(line, level_name(level), "  ", category, ": ", msg, "\n");
    write_stderr(line);
    if g_log_file_on {
        if !append_file(g_log_file, line) && !g_log_file_warned {
            g_log_file_warned = true;
            var w: u8[>..] = [];
            format(w, "engine: log file sink failed (", g_log_file, ")\n");
            write_stderr(w);
        }
    }
}

/// The level's name ("DEBUG"/"INFO "/"WARN "/"ERROR"; padded to 5 so
/// console and file columns align).
/// Example:
///     let n = engine::level_name(engine::LOG_WARN);   // "WARN "
fn level_name(level: i32) -> const u8[:] {
    if level <= LOG_DEBUG { return "DEBUG"; }
    if level <= LOG_INFO { return "INFO "; }
    if level <= LOG_WARN { return "WARN "; }
    return "ERROR";
}

/// Enable the file sink: every accepted message is appended to `path`
/// (one line per message, "LEVEL  category: message\n"). The path is
/// copied, so the caller's buffer may die immediately. Returns false
/// when a sink is already enabled at a different path (call
/// log_remove_file_sink first to switch).
/// Example:
///     engine::log_add_file_sink("build/engine.log");
fn log_add_file_sink(path: const u8[:]) -> bool {
    if g_log_file_on && g_log_file != path { return false; }
    g_log_file = [];
    g_log_file.append(path);
    g_log_file_on = true;
    g_log_file_warned = false;
    return true;
}

/// Disable the file sink (console keeps running).
/// Example:
///     engine::log_remove_file_sink();
fn log_remove_file_sink() {
    g_log_file_on = false;
    g_log_file = [];
}

/// Remove every sink (tests use this to reset between cases): the file
/// sink is dropped; the console sink is unconditional.
/// Example:
///     engine::log_remove_all();
fn log_remove_all() { log_remove_file_sink(); }

/// Set the minimum level (messages below it are dropped everywhere).
/// Example:
///     engine::log_set_level(engine::LOG_WARN);
fn log_set_level(level: i32) { g_log_level = level; }
/// Get the current minimum level.
/// Example:
///     let lvl = engine::log_level();
fn log_level() -> i32 { return g_log_level; }

/// Set the category mask (a message passes when its mask AND this are
/// non-zero). LOG_CAT_ALL passes everything.
/// Example:
///     engine::log_set_category_mask(engine::LOG_CAT_ALL);
fn log_set_category_mask(mask: i64) { g_log_cat_mask = mask; }
/// Get the current category mask.
/// Example:
///     let m = engine::log_category_mask();
fn log_category_mask() -> i64 { return g_log_cat_mask; }

// === Console: the capture ring + display filters (M6-T12, R-EDIT-11) =========
//
// The editor's console panel (editor.goose's draw_console) is a VIEW on
// the log backend above: every message that passes through log_at /
// log_src_at is captured in a bounded ring — before the sinks' filters,
// so the console's own level/category/search filters govern what it
// displays while log_set_level only quiets the sinks.
//
// The ring is a hard-capped CIRCULAR buffer (CONSOLE_MAX entries; the
// oldest is overwritten when full — O(1), no shifting) over FIXED
// storage: parallel fixed arrays + fixed text/src pools (.bss). The
// capture path never resizes a global — verified against goose
// v2026.6's §5.1 borrow checker, which refuses a resizable-global
// mutation while any slice-bearing value is live (every json::each
// loop in the codebase holds one across its log calls). The pools
// compact when exhausted (the dropped entries' bytes are reclaimed) and
// reset when even that leaves no room — bounded by design (~256 KB).
//
// Assertions capture through the same ring: check() records a failed
// invariant as an ERROR entry tagged ASSERT, and — in debug builds
// (debug_build(); Config.debug / --debug / set_debug_build) — raises
// the break flag the editor shell consumes (it auto-opens the console:
// the break-into-editor). Goose's `assert` keyword kills the process
// (gs_abort), so the engine's assertion shape is capture-and-continue,
// never abort.
//
// Source locations ("file:line where available"): Goose exposes no
// caller source position, so locations are caller-supplied —
// log_src_at / the capture carry an explicit src string and the panel
// shows it as a second column when present (R-EDIT-11's "where
// available").
//
// The state persists across engine::shutdown (like the sinks' log
// config — a session's console survives an init/run cycle); tests use
// console_clear for isolation.
//
// Example:
//     engine::log_at(engine::LOG_WARN, "physics", "deep contact",
//                    engine::LOG_CAT_PHYSICS);
//     guard engine::check(world != 0, "world missing") else { return; }
//     // the panel reads: console_count(), console_passes(i),
//     // console_level/text/src/is_assert(i)

/// The ring's cap: a hard CONSOLE_MAX-entry circular buffer (the
/// oldest entry is overwritten when full — O(1) per capture).
const CONSOLE_MAX: i64 = 512;

/// The text pool's size (the "category: message" bytes; ~384 B/entry
/// average across the cap) and the source pool's (the "file:line"
/// bytes — short, 1/3 of the text pool).
const CONSOLE_POOL_TEXT: i64 = 196608;
const CONSOLE_POOL_SRC:  i64 = 65536;

/// The search box's text capacity (the panel's filter buffer).
const CONSOLE_SEARCH_CAP: i64 = 128;

// The ring (fixed parallel arrays — one slot per entry; entry i reads
// slot (head + i) % CONSOLE_MAX, i = 0 the oldest). The text and the
// source live in the fixed pools with per-entry offsets — arrays of
// structs with a resizable field are rejected by the compiler, and the
// capture path must never resize a global (§5.1, see the section
// header; verified against goose v2026.6).
var g_con_level:  i32[512] = [0; 512];
var g_con_mask:   i64[512] = [0; 512];
var g_con_assert: u8[512]  = [0; 512]; // 1 = a failed check's capture
var g_con_off:    i64[512] = [0; 512];
var g_con_len:    i64[512] = [0; 512];
var g_con_soff:   i64[512] = [0; 512];
var g_con_slen:   i64[512] = [0; 512];
var g_con_head:   i64      = 0; // the oldest entry's slot
var g_con_count:  i64      = 0; // live entries (<= CONSOLE_MAX)

// The pools (fixed .bss — zero-filled; the offsets above index them).
var g_con_pool:  u8[196608] = [0; 196608];
var g_con_spool: u8[65536]  = [0; 65536];
var g_con_used:  i64        = 0; // the text pool's high-water mark
var g_con_sused: i64        = 0; // the source pool's high-water mark

// The out-of-range reads' empty answer (a returned slice must root in
// a real value — "return []" is a reference into a temporary).
var g_con_empty: u8[1] = [0];

// The display filters (the console panel's controls write these; the
// getters read them — tests exercise the same surface). The search is
// fixed too (the capture-adjacent writes must never resize a global).
var g_con_min_level:  i32     = LOG_DEBUG; // show entries at/above this
var g_con_cat_mask:   i64     = LOG_CAT_ALL; // entries whose mask ANDs zero hide
var g_con_search:     u8[128] = [0; 128];
var g_con_search_len: i64     = 0;

// The break flag (check raises it in debug builds; the editor shell
// consumes it — auto-opening the console — and clears it) and the
// debug-build flag (Config.debug / --debug / set_debug_build; default
// false = release-like: assertions capture but never interrupt).
var g_con_broke:   bool = false;
var g_debug_build: bool = false;

// private: ring/pool plumbing — console_clear and console_capture drive it.
/// Reset the ring + the pools (the counters only — the pool bytes are
/// garbage once the offsets reset; console_clear's core).
fn console_reset() {
    g_con_head = 0;
    g_con_count = 0;
    g_con_used = 0;
    g_con_sused = 0;
}

// private: pool compaction — console_capture calls it when the pools run low.
/// Copy the live entries' text/src to the pool fronts (the compaction
/// reclaims the overwritten entries' bytes; new offsets <= old, so the
/// forward byte copies never clobber a live source).
fn console_compact() {
    var i: i64 = 0;
    var w: i64 = 0;
    while i < g_con_count {
        let slot = (g_con_head + i) % CONSOLE_MAX;
        let o = g_con_off[slot];
        let l = g_con_len[slot];
        var j: i64 = 0;
        while j < l {
            g_con_pool[w + j] = g_con_pool[o + j];
            j = j + 1;
        }
        g_con_off[slot] = w;
        w = w + l;
        i = i + 1;
    }
    g_con_used = w;
    i = 0;
    w = 0;
    while i < g_con_count {
        let slot = (g_con_head + i) % CONSOLE_MAX;
        let o = g_con_soff[slot];
        let l = g_con_slen[slot];
        var j: i64 = 0;
        while j < l {
            g_con_spool[w + j] = g_con_spool[o + j];
            j = j + 1;
        }
        g_con_soff[slot] = w;
        w = w + l;
        i = i + 1;
    }
    g_con_sused = w;
}

// private: pool plumbing — console_capture appends through it.
/// Append `s` to the text pool; returns its offset.
fn console_pool_text(s: const u8[:]) -> i64 {
    var off = g_con_used;
    var i: i64 = 0;
    while i < s.len {
        g_con_pool[g_con_used + i] = s[i];
        i = i + 1;
    }
    g_con_used = g_con_used + s.len;
    return off;
}

// private: pool plumbing — console_capture appends through it.
/// Append `s` to the source pool; returns its offset.
fn console_pool_src(s: const u8[:]) -> i64 {
    var off = g_con_sused;
    var i: i64 = 0;
    while i < s.len {
        g_con_spool[g_con_sused + i] = s[i];
        i = i + 1;
    }
    g_con_sused = g_con_sused + s.len;
    return off;
}

// private: the capture sink — log_src_at and check record through it;
// games call those.
/// Capture one entry (the sinks for log_src_at / check). The text is
/// stored as "category: message"; the src as-is ("" = none). Oversized
/// entries truncate to the pools' capacities (the console displays what
/// fits; the sinks keep the full line — so the post-reset write always
/// fits). The ring is circular (the oldest entry's slot is overwritten
/// when full); the pools compact when exhausted and reset when even
/// that leaves no room (bounded by design).
fn console_capture(level: i32, category: const u8[:], msg: const u8[:],
                   cat_mask: i64, src: const u8[:], is_assert: bool) {
    // The clamped text + src (see the doc).
    var text: u8[>..] = [];
    format(text, category, ": ");
    let room = CONSOLE_POOL_TEXT - text.len;
    if msg.len <= room {
        text.append(msg);
    } else if room > 0 {
        text.append(msg[0..room]);
    }
    var src_c = src;
    if src.len > CONSOLE_POOL_SRC { src_c = src[0..CONSOLE_POOL_SRC]; }
    // The pool room — compact first, reset if still short (the ring
    // restarts; the console's history is the bounded part of the
    // contract). With the clamps above, the post-reset write fits.
    if g_con_used + text.len > CONSOLE_POOL_TEXT ||
       g_con_sused + src_c.len > CONSOLE_POOL_SRC {
        console_compact();
        if g_con_used + text.len > CONSOLE_POOL_TEXT ||
           g_con_sused + src_c.len > CONSOLE_POOL_SRC {
            console_reset();
        }
    }
    // The slot (circular: full -> the oldest's slot, then head advances).
    var slot = g_con_head;
    if g_con_count < CONSOLE_MAX {
        slot = (g_con_head + g_con_count) % CONSOLE_MAX;
        g_con_count = g_con_count + 1;
    } else {
        g_con_head = (g_con_head + 1) % CONSOLE_MAX;
    }
    g_con_level[slot] = level;
    g_con_mask[slot] = cat_mask;
    g_con_assert[slot] = if is_assert { 1 } else { 0 };
    g_con_off[slot] = console_pool_text(text);
    g_con_len[slot] = text.len;
    g_con_soff[slot] = console_pool_src(src_c);
    g_con_slen[slot] = src_c.len;
}

/// The captured entries currently in the ring (the panel iterates
/// 0..count; capped at CONSOLE_MAX — the oldest drop when full).
/// Example:
///     let n = engine::console_count();
fn console_count() -> i64 { return g_con_count; }

/// Entry `i`'s level (LOG_* constant; out of range reads LOG_DEBUG).
/// Example:
///     let lvl = engine::console_level(0);
fn console_level(i: i64) -> i32 {
    if i < 0 || i >= g_con_count { return LOG_DEBUG; }
    return g_con_level[(g_con_head + i) % CONSOLE_MAX];
}

/// Entry `i`'s text ("category: message"; out of range reads empty).
/// Example:
///     let t = engine::console_text(0);
fn console_text(i: i64) -> u8[:] {
    if i < 0 || i >= g_con_count { return g_con_empty[0..0]; }
    let slot = (g_con_head + i) % CONSOLE_MAX;
    return g_con_pool[g_con_off[slot]..g_con_off[slot] + g_con_len[slot]];
}

/// Entry `i`'s source location ("file:line"; "" = none — out of range
/// reads empty).
/// Example:
///     let s = engine::console_src(0);
fn console_src(i: i64) -> u8[:] {
    if i < 0 || i >= g_con_count { return g_con_empty[0..0]; }
    let slot = (g_con_head + i) % CONSOLE_MAX;
    return g_con_spool[g_con_soff[slot]..g_con_soff[slot] + g_con_slen[slot]];
}

/// Was entry `i` captured by a failed check (the ASSERT tag — the
/// panel tints those rows bright red)?
/// Example:
///     let a = engine::console_is_assert(0);
fn console_is_assert(i: i64) -> bool {
    if i < 0 || i >= g_con_count { return false; }
    return g_con_assert[(g_con_head + i) % CONSOLE_MAX] != 0;
}

/// Empty the ring (the console's Clear button; tests reset state). The
/// pools' high-water marks reset with it; the filters + the break flag
/// survive (they're session state).
/// Example:
///     engine::console_clear();
fn console_clear() { console_reset(); }

/// Set the console's minimum display level (entries below are hidden;
/// LOG_DEBUG shows everything captured). Independent of the sinks'
/// log_set_level.
/// Example:
///     engine::console_set_min_level(engine::LOG_INFO);
fn console_set_min_level(level: i32) { g_con_min_level = level; }
/// Get the console's minimum display level.
/// Example:
///     let lvl = engine::console_min_level();
fn console_min_level() -> i32 { return g_con_min_level; }

/// Set the console's display category mask (entries whose mask ANDs
/// this zero are hidden).
/// Example:
///     engine::console_set_cat_mask(engine::LOG_CAT_ALL);
fn console_set_cat_mask(mask: i64) { g_con_cat_mask = mask; }
/// Get the console's display category mask.
/// Example:
///     let m = engine::console_cat_mask();
fn console_cat_mask() -> i64 { return g_con_cat_mask; }

/// Set the search substring (case-sensitive; matches the entry's text
/// or source; "" shows all) — the console's search box writes this.
/// Truncated to CONSOLE_SEARCH_CAP bytes.
/// Example:
///     engine::console_set_search("shader");
fn console_set_search(s: const u8[:]) {
    let n = min(s.len, CONSOLE_SEARCH_CAP);
    var i: i64 = 0;
    while i < n {
        g_con_search[i] = s[i];
        i = i + 1;
    }
    g_con_search_len = n;
}
/// Get the search substring.
/// Example:
///     let q = engine::console_search();
fn console_search() -> u8[:] {
    return g_con_search[0..g_con_search_len];
}

/// Does entry `i` pass the display filters (the panel draws exactly the
/// entries this returns true for; tests assert the same)? Level >= the
/// console's min level, the entry's mask ANDs the console's mask
/// non-zero, and the search (when non-empty) is a case-sensitive
/// substring of the entry's text or source.
/// Example:
///     for i in 0..engine::console_count() {
///         if engine::console_passes(i) { print("row", i); }
///     }
fn console_passes(i: i64) -> bool {
    if i < 0 || i >= g_con_count { return false; }
    let slot = (g_con_head + i) % CONSOLE_MAX;
    if g_con_level[slot] < g_con_min_level { return false; }
    if (g_con_mask[slot] & g_con_cat_mask) == 0 { return false; }
    if g_con_search_len > 0 &&
       !console_contains(i, g_con_search[0..g_con_search_len]) {
        return false;
    }
    return true;
}

// private: console_passes' search matcher — the panel filters via
// console_passes.
/// Case-sensitive substring search over entry `i`'s text or source
/// (the search filter's matcher; naive O(n*m) — console rows are
/// short). Out-of-range entries never contain.
fn console_contains(i: i64, needle: const u8[:]) -> bool {
    if i < 0 || i >= g_con_count { return false; }
    let slot = (g_con_head + i) % CONSOLE_MAX;
    if console_slice_has(
        g_con_pool[g_con_off[slot]..g_con_off[slot] + g_con_len[slot]],
        needle) {
        return true;
    }
    return console_slice_has(
        g_con_spool[g_con_soff[slot]..g_con_soff[slot] + g_con_slen[slot]],
        needle);
}

// private: console_contains' substring helper.
/// Does `hay` contain `needle` (empty needle = yes)?
fn console_slice_has(hay: const u8[:], needle: const u8[:]) -> bool {
    if needle.len == 0 { return true; }
    if needle.len > hay.len { return false; }
    var i: i64 = 0;
    while i + needle.len <= hay.len {
        var j: i64 = 0;
        var ok = true;
        while j < needle.len {
            if hay[i + j] != needle[j] { ok = false; break; }
            j = j + 1;
        }
        if ok { return true; }
        i = i + 1;
    }
    return false;
}

/// Was a debug-build assertion captured since the last acknowledge?
/// The editor shell consumes this (auto-opening the console — the
/// break-into-editor) and clears it with console_ack_break.
/// Example:
///     if engine::console_broke() { print("assertion break"); }
fn console_broke() -> bool { return g_con_broke; }
/// Acknowledge the break (clear the flag — the editor does this when it
/// auto-opens the console).
/// Example:
///     engine::console_ack_break();
fn console_ack_break() { g_con_broke = false; }

/// The engine's assertion facade (R-EDIT-11's capture half): when
/// `cond` is false, capture an ERROR entry tagged ASSERT (the console
/// shows it) and — in debug builds (debug_build()) — raise the break
/// flag (the editor auto-opens the console: the break-into-editor).
/// Returns `cond`, so callers `guard` on it; never aborts (Goose's
/// `assert` keyword kills the process — this is the capture-and-
/// continue shape the editor needs).
/// Example:
///     var world: u64 = 0;
///     guard engine::check(world != 0, "world missing") else { return; }
fn check(cond: bool, msg: const u8[:]) -> bool {
    if cond { return true; }
    console_capture(LOG_ERROR, "engine", msg, LOG_CAT_DEFAULT, "", true);
    if g_debug_build { g_con_broke = true; }
    return false;
}

/// Is the engine in debug-build mode? (Config.debug / --debug /
/// set_debug_build.) Debug builds raise the console's break flag on
/// captured assertions (the editor breaks into the console); the
/// default (false) is release-like: assertions capture but never
/// interrupt.
/// Example:
///     let dbg = engine::debug_build();
fn debug_build() -> bool { return g_debug_build; }
/// Set the debug-build flag (tests; games wire their own debug
/// configuration through Config.debug).
/// Example:
///     engine::set_debug_build(true);
fn set_debug_build(on: bool) { g_debug_build = on; }
/// Append the engine version as text (e.g. "v0.2.0") to `out`.
/// Example:
///     var v: u8[>..] = [];
///     engine::version(v);
///     print("engine ", v);          // engine v0.2.0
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
    kind:   i32,  // EV_* below
    code:   i32,  // key / button / codepoint, per kind
    action: i32,  // 0 = release, 1 = press, 2 = repeat
    mods:   i32,  // modifier bitmask (the backend's, passed through)
    x:      f32,  // per-kind meaning
    y:      f32,
}

// Event kinds — must stay in sync with EngEventKind in eng_window.h.
let EV_NONE:             i32 = 0;
let EV_CLOSE:            i32 = 1;
let EV_RESIZE:           i32 = 2;
let EV_KEY:              i32 = 3;
let EV_CHAR:             i32 = 4;
let EV_MOUSE_BUTTON:     i32 = 5;
let EV_CURSOR:           i32 = 6;
let EV_SCROLL:           i32 = 7;
let EV_GAMEPAD_CONNECT:    i32 = 8;  // R-INP-6: code = device slot
let EV_GAMEPAD_DISCONNECT: i32 = 9;  // R-INP-6: code = device slot

// Raw gamepad state mirroring C's EngGamepadState (R-INP-6): fixed size,
// no pointers, same field order — the packed layout equals the C layout.
// axes: the standard mapping (GLFW's glfwGetGamepadState — Xbox-style:
// LX LY LT RX RY RT); buttons: 0/1 per standard-mapping button (A..dpad-
// right, 15 of them). input.goose's gamepad_state wraps this into the
// domain struct.
struct EngGamepadRaw {
    present: i32,         // 1 = connected, 0 = absent
    axes:    f32[6],
    buttons: i32[15],
}

// Decoded event — what game code sees from pump().
enum Event {
    Closed,
    Resized { width: i32, height: i32 },
    Key { key: i32, action: i32, mods: i32 },
    Char { codepoint: i32 },
    MouseButton { button: i32, action: i32, mods: i32 },
    Cursor { x: f32, y: f32 },
    Scroll { x: f32, y: f32 },
    GamepadConnected { slot: i32 },    // R-INP-6 hot-plug (code = slot)
    GamepadDisconnected { slot: i32 }, // R-INP-6 hot-plug (code = slot)
    Unknown { kind: i32 },    // a kind this decode doesn't know
}

/// Decode one raw shim event. Pure — unit-testable without a window
/// (test/unit/10_event_decode feeds it a fake shim buffer).
/// Example:
///     var r = engine::EngEventRaw { kind: 3, code: 65, action: 1,
///                                   mods: 0, x: 0.0, y: 0.0 };
///     let ev = engine::decode_event(r);   // Event.Key { key: 65, ... }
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
        EV_GAMEPAD_CONNECT =>
            Event.GamepadConnected { slot: r.code },
        EV_GAMEPAD_DISCONNECT =>
            Event.GamepadDisconnected { slot: r.code },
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
extern fn eng_window_size(handle: u64, w: i32&, h: i32&) -> i32 = "eng_window_size";
extern fn eng_window_framebuffer_size(handle: u64, w: i32&, h: i32&) -> i32 = "eng_window_framebuffer_size";

// Gamepads (M8-T5 R-INP-6): the shim's backend-agnostic device table —
// polling, hot-plug drain, the vibration pass-through hook, and the
// inject hooks that script a device without hardware (the
// eng_window_inject_resize precedent). input.goose wraps these into the
// gamepad domain API (mapping constants, deadzones, GamepadState).
extern fn eng_gamepad_present(slot: i32) -> i32 = "eng_gamepad_present";
extern fn eng_gamepad_state(slot: i32, out: EngGamepadRaw&) -> i32 = "eng_gamepad_state";
extern fn eng_gamepad_poll_events(out: EngEventRaw[:]) -> i32 = "eng_gamepad_poll_events";
extern fn eng_gamepad_vibrate(slot: i32, weak: f32, strong: f32) -> i32 = "eng_gamepad_vibrate";
extern fn eng_gamepad_inject_connect(slot: i32) = "eng_gamepad_inject_connect";
extern fn eng_gamepad_inject_disconnect(slot: i32) = "eng_gamepad_inject_disconnect";
extern fn eng_gamepad_inject_axis(slot: i32, axis: i32, value: f32) = "eng_gamepad_inject_axis";
extern fn eng_gamepad_inject_button(slot: i32, button: i32, pressed: i32) = "eng_gamepad_inject_button";

// --- Config & window -----------------------------------------------------------

// Window + engine configuration. Defaults per R-PLAT-5: 1280x720, vsync
// on, title "engine". M0-T8 grows it with the engine-wide fields of
// DESIGN.md §4 that init() consumes now (validation, vulkan_device);
// scene/editor land with the systems that read them (M5/M6).
struct Config {
    title:         const u8[:] = "engine",
    width:         i32         = 1280,
    height:        i32         = 720,
    vsync:         bool        = true,
    validation:    bool        = false, // Vulkan validation layer + debug messenger
    vulkan_device: const u8[:] = "", // substring device-name override ("")
    scene:         const u8[:] = "",    // scene file to load at startup ("")
    editor:        bool        = false, // start in editor mode (M6)
    stats:         bool        = false, // show the profiler/stats overlay at startup (M6-T11)
    debug:         bool        = false, // debug-build mode: captured assertions break into the editor console (M6-T12)
}

/// The R-PLAT-5 default config.
/// Example:
///     var cfg = engine::default_config();   // 1280x720, vsync, "engine"
fn default_config() -> Config {
    Config {
        title:      "engine", width: 1280, height: 720, vsync: true,
        validation: false, vulkan_device: "", scene: "", editor: false,
        stats:      false,
        debug:      false,
    }
}

// === Config file + CLI layers (M0-T10; R-LOOP-5/6) ================================
//
// Layered sources, in order: defaults (default_config) -> JSON file
// (load_config_file) -> command line (config_apply_args). Later layers
// override earlier ones key by key; unknown keys are ignored (logged at
// DEBUG), so a newer config file with keys this build doesn't know still
// loads. The JSON shape (save_config_file writes exactly this, so
// save -> load round-trips):
//
//     { "window": { "title": ..., "width": ..., "height": ...,
//                   "vsync": ... },
//       "validation": ..., "vulkan_device": ..., "scene": ...,
//       "editor": ..., "stats": ..., "debug": ...,
//       "log_level": "debug|info|warn|error" }
//
// log_level is engine state, not a Config field: it is applied to the
// logging globals as it is parsed (and save_config_file writes the
// current level back out).
//
// CLI flags (R-LOOP-6 / PLAN M0-T10), all `--key=value` except the
// boolean toggles: --title, --window-size=WxH, --vsync / --no-vsync,
// --validation / --no-validation, --vulkan-device, --scene, --editor,
// --log-level. String values are copied into the config arena (cfg_str),
// so argv may die with the caller.

/// Escape `s` for a JSON string (quotes, backslash, control chars as
/// short escapes) and append it to `out` (without the surrounding
/// quotes).
/// Example:
///     var out: u8[>..] = [];
///     engine::json_escape(out, "say \"hi\"");   // out = "say \\"hi\\""
fn json_escape(out: u8[>..]&, s: const u8[:]) {
    var i = 0;
    while i < s.len {
        let c = s[i];
        if c == '"' { out.push('\\'); out.push('"'); }
        else if c == '\\' { out.push('\\'); out.push('\\'); }
        else if c == '\n' { out.push('\\'); out.push('n'); }
        else if c == '\r' { out.push('\\'); out.push('r'); }
        else if c == '\t' { out.push('\\'); out.push('t'); }
        else { out.push(c); }
        i = i + 1;
    }
}

/// The level's JSON name ("debug"/"info"/"warn"/"error").
/// Example:
///     let s = engine::level_json(engine::LOG_WARN);   // "warn"
fn level_json(level: i32) -> const u8[:] {
    if level <= LOG_DEBUG { return "debug"; }
    if level <= LOG_INFO { return "info"; }
    if level <= LOG_WARN { return "warn"; }
    return "error";
}

/// Parse a level name ("debug"/"info"/"warn"/"error", case-insensitive);
/// false for anything else.
/// Example:
///     let lvl, ok = engine::level_parse("WARN");
fn level_parse(name: const u8[:]) -> i32, bool {
    var n: u8[>..] = [];
    // lower-case copy (ASCII only; config values are engine-controlled)
    var i = 0;
    while i < name.len {
        let c = name[i];
        if c >= 'A' && c <= 'Z' { n.push(c + 32); } else { n.push(c); }
        i = i + 1;
    }
    if n == "debug" { return LOG_DEBUG, true; }
    if n == "info" { return LOG_INFO, true; }
    if n == "warn" { return LOG_WARN, true; }
    if n == "error" { return LOG_ERROR, true; }
    return LOG_INFO, false;
}

// Config strings parsed from files/CLI are views into parse buffers that
// die with the function; §9.2 forbids rooting Config's fields at them.
// Loaded strings are copied into this process-lifetime arena instead (a
// config loads once at startup; the arena is bounded by the file sizes).
var g_config_arena: u8[>..] = [];

/// Copy `s` into the config arena and return a view of the copy (valid
/// for the process lifetime).
/// Example:
///     var cfg = engine::default_config();
///     cfg.title = engine::cfg_str("my game");
fn cfg_str(s: const u8[:]) -> const u8[:] {
    let off = g_config_arena.len;
    g_config_arena.append(s);
    return g_config_arena[off..];
}

/// Apply a JSON config file onto `cfg` (layer 2). Returns false when the
/// file can't be read or parsed (nothing is applied in that case);
/// individual unknown/mistyped keys are skipped with a DEBUG log. A
/// "log_level" key is applied to the logging globals as it is parsed.
/// Example:
///     var cfg = engine::default_config();
///     guard engine::load_config_file(cfg, "game.json") else { return; }
fn load_config_file(cfg: Config&, path: const u8[:]) -> bool {
    var text: u8[>..] = [];
    if !read_file(path, text) {
        log_at(LOG_WARN, "engine", str("config file unreadable: ", path), LOG_CAT_DEFAULT);
        return false;
    }
    var doc:     json::Node[>..] = [];
    var decoded: u8[>..]         = [];
    let root, err = json::parse(text, doc, decoded);
    guard root else {
        log_at(LOG_WARN, "engine", str("config file malformed (", path, "): ", err), LOG_CAT_DEFAULT);
        return false;
    }

    let win = json::member(root, "window");
    let t, tok = json::as_string(json::member(win, "title"));
    if tok { cfg.title = cfg_str(t); }
    let w, wok = json::as_i64(json::member(win, "width"));
    if wok { cfg.width = w as! i32; }
    let h, hok = json::as_i64(json::member(win, "height"));
    if hok { cfg.height = h as! i32; }
    let v, vok = json::as_bool(json::member(win, "vsync"));
    if vok { cfg.vsync = v; }

    let val, valok = json::as_bool(json::member(root, "validation"));
    if valok { cfg.validation = val; }
    let vd, vdok = json::as_string(json::member(root, "vulkan_device"));
    if vdok { cfg.vulkan_device = cfg_str(vd); }
    let sc, scok = json::as_string(json::member(root, "scene"));
    if scok { cfg.scene = cfg_str(sc); }
    let ed, edok = json::as_bool(json::member(root, "editor"));
    if edok { cfg.editor = ed; }
    let stats_b, stats_ok = json::as_bool(json::member(root, "stats"));
    if stats_ok { cfg.stats = stats_b; }
    let dbg_b, dbg_ok = json::as_bool(json::member(root, "debug"));
    if dbg_ok { cfg.debug = dbg_b; }

    let ll, ll_ok = json::as_string(json::member(root, "log_level"));
    if ll_ok {
        let lvl, ok = level_parse(ll);
        if ok { log_set_level(lvl); }
        else { log_at(LOG_DEBUG, "engine", str("config: bad log_level '", ll, "'"), LOG_CAT_DEFAULT); }
    }
    return true;
}

/// Write `cfg` (+ the current log level) as a JSON config file — the
/// inverse of load_config_file, so save -> load round-trips. Overwrites
/// `path`. Returns false when the write fails.
/// Example:
///     var cfg = engine::default_config();
///     engine::save_config_file(cfg, "game.json");
fn save_config_file(cfg: Config&, path: const u8[:]) -> bool {
    var out: u8[>..] = [];
    format(out, "{\"window\": {\"title\": \"");
    json_escape(out, cfg.title);
    format(out, "\", \"width\": ", cfg.width, ", \"height\": ", cfg.height);
    format(out, ", \"vsync\": ", if cfg.vsync { "true" } else { "false" });
    format(out, "}, \"validation\": ", if cfg.validation { "true" } else { "false" });
    format(out, ", \"vulkan_device\": \"");
    json_escape(out, cfg.vulkan_device);
    format(out, "\", \"scene\": \"");
    json_escape(out, cfg.scene);
    format(out, "\", \"editor\": ", if cfg.editor { "true" } else { "false" });
    format(out, ", \"stats\": ", if cfg.stats { "true" } else { "false" });
    format(out, ", \"debug\": ", if cfg.debug { "true" } else { "false" });
    format(out, ", \"log_level\": \"", level_json(log_level()), "\"}\n");
    return write_file(path, out);
}

/// Apply one CLI argument to `cfg`; returns 1 when applied, 0 when the
/// flag is unknown (ignored, R-LOOP-6: unknown flags must not break a
/// game that passes through foreign arguments).
/// Example:
///     var cfg = engine::default_config();
///     let rc = engine::config_apply_arg(cfg, "--vsync");
fn config_apply_arg(cfg: Config&, arg: const u8[:]) -> i32 {
    if !starts_with(arg, "--") { return 0; } // positional: ignored here
    let body = arg[2..];
    // --key=value form
    let eq = find(body, "=");
    if eq >= 0 {
        let key = body[..eq];
        let val = body[eq + 1..];
        if key == "title" { cfg.title = cfg_str(val); return 1; }
        if key == "vulkan-device" { cfg.vulkan_device = cfg_str(val); return 1; }
        if key == "scene" { cfg.scene = cfg_str(val); return 1; }
        if key == "log-level" {
            let lvl, ok = level_parse(val);
            if ok { log_set_level(lvl); return 1; }
            log_at(LOG_WARN, "engine", str("cli: bad --log-level '", val, "'"), LOG_CAT_DEFAULT);
            return 0;
        }
        if key == "window-size" {
            let x = find(val, "x");
            let x2 = find(val, "X");
            let sep = if x >= 0 { x } else { x2 };
            if sep > 0 {
                var ws: u8[>..] = [];
                var hw: u8[>..] = [];
                ws.append(val[..sep]);
                hw.append(val[sep + 1..]);
                let w, wok = parse_int(ws, 10);
                let h, hok = parse_int(hw, 10);
                if wok && hok {
                    cfg.width = w as! i32;
                    cfg.height = h as! i32;
                    return 1;
                }
            }
            log_at(LOG_WARN, "engine", str("cli: bad --window-size '", val, "' (want WxH)"), LOG_CAT_DEFAULT);
            return 0;
        }
        return 0; // unknown key
    }
    // boolean toggle forms
    if body == "vsync" { cfg.vsync = true; return 1; }
    if body == "no-vsync" { cfg.vsync = false; return 1; }
    if body == "validation" { cfg.validation = true; return 1; }
    if body == "no-validation" { cfg.validation = false; return 1; }
    if body == "editor" { cfg.editor = true; return 1; }
    if body == "stats" { cfg.stats = true; return 1; }
    if body == "debug" { cfg.debug = true; return 1; }
    return 0;
}

/// Apply command-line arguments (layer 3, overrides the file): skips
/// args[0] (the program name) and delegates each to config_apply_arg.
/// Returns the number of arguments applied. Unknown flags are ignored.
/// (The arg type is a read-only slice of read-only string slices — what
/// an array literal infers. `import os;` then `args()` hands out MUTABLE
/// slices: copy them into a `(const u8[:])[>..]` and pass `cli[..]` —
/// examples/00_triangle shows the pattern.)
/// Example:
///     var cfg = engine::default_config();
///     var cli = ["--vsync"];
///     engine::config_apply_args(cfg, cli[..]);
fn config_apply_args(cfg: Config&, args: const (const u8[:])[:]) -> i64 {
    var n: i64 = 0;
    var i = 1;
    while i < args.len {
        n = n + config_apply_arg(cfg, args[i]);
        i = i + 1;
    }
    return n;
}

// A window: the shim's opaque handle (0 = invalid) plus the events
// decoded by the most recent pump().
struct Window {
    handle: u64,          // 0 = not open / creation failed
    width:  i32,          // size at open; Resized events track changes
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
let MAX_EVENTS: i32         = 512;
let EVENT_ZERO: EngEventRaw =
    EngEventRaw { kind: 0, code: 0, action: 0, mods: 0, x: 0.0, y: 0.0 };

/// Drain the shim's queue into w.events — one snapshot per frame
/// (DESIGN.md §14) — and return how many events were decoded. Gamepad
/// hot-plug events (R-INP-6) ride along: devices are global, not per-
/// window, so the shim's global gamepad ring is drained into the same
/// snapshot (the first pump to drain gets them; v1 games are single-
/// window — multi-window fan-out lands with the R-PLAT-3 multi-window
/// renderer). Sets w.closed on a CLOSE event or when the backend asks
/// to close.
/// Example:
///     var w = engine::open(engine::default_config());
///     engine::pump(w);
///     for ev in w.events {
///         match ev {
///             Closed => print("window closed"),
///             _ => print("event"),
///         }
///     }
fn pump(w: Window&) -> i32 {
    w.events = [];
    if w.handle == 0 { return 0; }
    var buf: EngEventRaw[>..] = [];
    buf.resize(MAX_EVENTS, EVENT_ZERO);
    let n = eng_window_poll_events(w.handle, buf);
    // Gamepad hot-plug drain (R-INP-6) — before the early return: a
    // quiet window frame still reports a connect/disconnect.
    let gn = eng_gamepad_poll_events(buf);
    var g: i32 = 0;
    while g < gn {
        w.events.push(decode_event(buf[g]));
        g += 1;
    }
    if n <= 0 { return gn; }
    for i in 0..n {
        let ev = decode_event(buf[i]);
        match ev {
            Closed => { w.closed = true; },
            _ => {},
        }
        w.events.push(ev);
    }
    if eng_window_should_close(w.handle) == 1 { w.closed = true; }
    return n + gn;
}

/// Destroy the window and invalidate the handle; closing twice is safe.
/// Example:
///     var w = engine::open(engine::default_config());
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
/// Example:
///     var w = engine::open(engine::default_config());
///     engine::inject_resize(w, 800, 600);
///     engine::pump(w);   // w.events gains a Resized
fn inject_resize(w: Window&, width: i32, height: i32) {
    if w.handle != 0 {
        eng_window_inject_resize(w.handle, width, height);
    }
}

// --- Gamepad platform primitives (M8-T5, R-INP-6) --------------------------------
//
// Thin wrappers over the shim's backend-agnostic device table (the gamepad
// section of eng_window.h). input.goose builds the domain API on top
// (mapping constants, deadzones, GamepadState); these are the platform
// primitives — polling, the vibration hook, and the test injection hooks
// that script a device without hardware.

/// Presence of `slot`: true when connected. A bad slot reads as absent
/// (false) — presence is a state, not an error.
/// Example:
///     if engine::gamepad_present(0) { print("pad 0"); }
fn gamepad_present(slot: i32) -> bool {
    return eng_gamepad_present(slot) == 1;
}

/// Raw polled state of `slot` (the EngGamepadRaw mirror of the C struct).
/// Absent or bad slot: present 0 + zeroed state — absence is a state, not
/// an error, so callers never branch on the return.
/// Example:
///     let r = engine::gamepad_raw(0);
///     // r.axes[0] = left stick x (standard mapping)
fn gamepad_raw(slot: i32) -> EngGamepadRaw {
    var r = EngGamepadRaw { present: 0, axes: [0.0; 6], buttons: [0; 15] };
    eng_gamepad_state(slot, r);
    return r;
}

/// Vibration hook (R-INP-6): the pass-through point to platform haptics.
/// GLFW has no haptics API — a request for a present slot is accepted and
/// dropped there (this is the seam a haptics-capable backend plugs into).
/// False for a bad or absent slot. weak/strong: 0..1, passed through.
/// Example:
///     engine::gamepad_vibrate(0, 0.0, 0.5);   // strong rumble only
fn gamepad_vibrate(slot: i32, weak: f32, strong: f32) -> bool {
    return eng_gamepad_vibrate(slot, weak, strong) == 0;
}

/// Test/debug hook (R-INP-6; the inject_resize precedent): script a
/// gamepad connection — queues the hot-plug event through the same path
/// the GLFW joystick callback uses. A transition, not a level: re-
/// connecting a present slot queues nothing.
/// Example:
///     engine::gamepad_inject_connect(0);
fn gamepad_inject_connect(slot: i32) {
    eng_gamepad_inject_connect(slot);
}

/// Test/debug hook (R-INP-6): script a gamepad disconnection (the
/// transition half of gamepad_inject_connect; clears the slot's state).
/// Example:
///     engine::gamepad_inject_disconnect(0);
fn gamepad_inject_disconnect(slot: i32) {
    eng_gamepad_inject_disconnect(slot);
}

/// Test/debug hook (R-INP-6): script an axis value (axis: GP_AXIS_* in
/// input.goose's standard mapping; bad slot/axis: no-op).
/// Example:
///     engine::gamepad_inject_axis(0, 0, 0.875);   // left stick x
fn gamepad_inject_axis(slot: i32, axis: i32, value: f32) {
    eng_gamepad_inject_axis(slot, axis, value);
}

/// Test/debug hook (R-INP-6): script a button state (button: GP_BTN_* in
/// input.goose's standard mapping; bad slot/button: no-op).
/// Example:
///     engine::gamepad_inject_button(0, 0, 1);   // A pressed
fn gamepad_inject_button(slot: i32, button: i32, pressed: i32) {
    eng_gamepad_inject_button(slot, button, pressed);
}

/// Resize the window (M0-T7): the GLFW backend calls glfwSetWindowSize
/// (the change surfaces as a RESIZE event on the next pump), the stub
/// updates its stored size and queues the event. false on a zero handle
/// or an invalid size. The frame loop (M0-T8) pairs this with
/// framebuffer_size to drive swapchain recreation.
/// Example:
///     var w = engine::open(engine::default_config());
///     engine::resize(w, 800, 600);
fn resize(w: Window&, width: i32, height: i32) -> bool {
    if w.handle == 0 { return false; }
    return eng_window_resize(w.handle, width, height) == 0;
}

/// Framebuffer size in pixels (0x0 while minimized). false on a zero
/// handle. Compare against the swapchain extent to decide recreation
/// (M0-T8's frame loop does exactly this).
/// Example:
///     var w = engine::open(engine::default_config());
///     var fw: i32 = 0; var fh: i32 = 0;
///     if engine::framebuffer_size(w, fw, fh) { print(fw, "x", fh); }
fn framebuffer_size(w: Window&, out_w: i32&, out_h: i32&) -> bool {
    out_w = 0;
    out_h = 0;
    if w.handle == 0 { return false; }
    return eng_window_framebuffer_size(w.handle, out_w, out_h) == 0;
}

/// Window content size in the same logical coordinates as Cursor events.
/// Example:
///     var w = engine::open(engine::default_config());
///     var width: i32 = 0; var height: i32 = 0;
///     let ok = engine::window_size(w, width, height);
fn window_size(w: Window&, out_w: i32&, out_h: i32&) -> bool {
    return w.handle != 0 && eng_window_size(w.handle, out_w, out_h) == 0;
}

/// Terminate the windowing backend once no windows remain (clean process
/// exit; safe with zero windows). The frame loop's shutdown calls this.
/// Example:
///     engine::window_term();
fn window_term() { eng_window_term(); }

// === Fixed-step accumulator (M0-T8; R-PHY-2 harness) ============================
//
// Simulation runs on a fixed step (60 Hz default) while rendering runs at
// the display rate: acc_advance() converts elapsed (scaled) time into a
// whole number of steps and keeps the remainder as interpolation carry.
// M4-T5: the game block calls physics::tick(world, last_fixed_steps(),
// fixed_alpha()) at its top — the engine never imports physics; the
// wiring is explicit. Pure functions over plain state: unit-testable
// without a window or Vulkan (test/unit/40_accumulator).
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
    step:  f64,   // fixed step period in seconds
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
///     var a = engine::acc_new(60.0);
///     let steps = engine::acc_advance(a, 0.016);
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
///     var a = engine::acc_new(60.0);
///     let alpha = engine::acc_alpha(a);
fn acc_alpha(a: Accumulator&) -> f64 {
    if a.step <= 0.0 { return 0.0; }
    return a.carry / a.step;
}

/// Interpolation alpha of the most recent frame (0 outside a run).
/// Example:
///     let a = engine::interp_alpha();   // previous frame's carry
fn interp_alpha() -> f64 { g_interp_alpha }

/// Interpolation alpha of the CURRENT frame: the live accumulator's
/// carry/step, valid from the moment acc_advance ran (run()'s step 5)
/// through the block — interp_alpha() only updates after the block, so
/// it would still hold the previous frame's value here. The M4 physics
/// tick reads this from inside the block.
/// Example:
///     var world: u64 = physics::world_create();
///     engine::run() { dt => {
///         physics::tick(world, engine::last_fixed_steps(),
///                       engine::fixed_alpha());
///     } };
fn fixed_alpha() -> f64 { return acc_alpha(g_fixed); }

/// Fixed steps the most recent frame consumed (0 outside a run). The M4
/// physics hook runs exactly this many ticks.
/// Example:
///     var world: u64 = physics::world_create();
///     engine::run() { dt => {
///         physics::tick(world, engine::last_fixed_steps(), dt);
///     } };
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
    instance:       0, handle: 0, api_version: 0, vendor_id: 0, device_id: 0,
    device_type:    0, graphics_family: -1, present_family: -1,
    compute_family: -1, queue_family_count: 0, name_len: -1,
    name:           [0; 256], error: [],
};
var g_surface:  u64  = 0; // 0 = no surface (window-only mode)
var g_headless: bool = false; // true: rendering via VK_EXT_headless_surface
var g_swapchain: render::Swapchain = render::Swapchain {
    surface: 0, handle: 0, width: 0, height: 0, image_count: 0,
    format:  0, color_space: 0, present_mode: 0, error: [],
};
var g_frame_count:  u64         = 0;
var g_frame_index:  i64         = -1; // image the current frame acquired (-1 = none)
var g_time_scale:   f64         = 1.0;
var g_paused:       bool        = false;
var g_unscaled_dt:  f64         = 0.0; // raw dt of the most recent frame (the unscaled clock, R-LOOP-2)
var g_last_ns:      u64         = 0; // monotonic clock at the previous frame
var g_fixed:        Accumulator = acc_new(DEFAULT_FIXED_STEP_HZ);
var g_interp_alpha: f64         = 0.0;
var g_last_steps:   i32         = 0;  // fixed steps the last frame consumed
var g_fw:           i32         = -1; // last-seen framebuffer size (resize edge
var g_fh:           i32         = -1; // detection — see check_resize)

// === Time services (M0-T8 core, M5-T8 completion; DESIGN §4, R-LOOP-2) ============
//
// Three clocks, one rule:
//   - GAME time: the dt the run() block receives — raw dt * time_scale,
//     frozen at exactly 0 while paused (scaled_dt is the single rule).
//     The fixed-step accumulator consumes the same value, so physics
//     and gameplay share one notion of "now".
//   - UNSCALED time: unscaled_dt() — the clamped raw frame delta, no
//     scale, no pause. This is the editor/render clock: it keeps
//     advancing while the game is paused or in slow motion, so editor
//     UI, debug overlays and real-time effects stay at wall speed
//     (R-LOOP-2: pause stops game time, editor/render time runs on).
//   - The FRAME COUNTER: frame_count() — every delivered frame,
//     paused or not (u64; the wrap behavior is documented on it).
//
// Cumulative clocks are deliberately NOT engine state: a game that
// needs total elapsed time accumulates the dt it is given — that
// state is saveable, the engine's would not be.

/// Simulation time scale (1.0 = real time) — the slow-motion knob.
/// set_time_scale() drives it: play mode's slow-motion hook (M6's
/// editor) and a time-scale slider both map straight onto it. The
/// block receives scaled dt and the fixed-step accumulator consumes
/// scaled time; negative scales clamp to 0 (time does not run
/// backwards). The unscaled clock (unscaled_dt) ignores it.
/// Example:
///     engine::set_time_scale(0.5);   // half speed
fn time_scale() -> f64 { g_time_scale }

/// Set the simulation time scale (the slow-motion / time-scale-slider
/// knob). Negative scales clamp to 0 — time never runs backwards.
/// Example:
///     engine::set_time_scale(0.25);  // quarter speed
fn set_time_scale(s: f64) {
    g_time_scale = if s < 0.0 { 0.0 } else { s };
}

/// The frame dt rule (M5-T8; the single source of truth run() applies
/// per frame): game time = raw * scale, frozen at exactly 0 while
/// paused. Exported so the pause/scale matrix is testable without a
/// window (test/unit/203_time); games rarely need it — the block
/// receives the result directly.
/// Example:
///     let dt = engine::scaled_dt(0.016);   // what the block would get
fn scaled_dt(raw: f64) -> f64 {
    if g_paused { return 0.0; }
    return raw * g_time_scale;
}

/// Freeze GAME time: the block receives dt = 0 and the fixed-step
/// accumulator stops consuming. The engine keeps running — frames are
/// still delivered (frame_count advances), presenting continues, and
/// the unscaled clock (unscaled_dt) keeps advancing: pause is a
/// simulation state, not a stopped engine (R-LOOP-2: editor/render
/// time keeps running).
/// Example:
///     engine::pause();
fn pause() { g_paused = true; }

/// Resume after pause() (a changed time scale still applies).
/// Example:
///     engine::unpause();
fn unpause() { g_paused = false; }

/// Is the simulation paused? Game time is frozen while true; the
/// editor/render clock (unscaled_dt) and frame delivery are not
/// affected. Game code gates its own UI on it (a PAUSED overlay).
/// Example:
///     if engine::is_paused() { print("paused"); }
fn is_paused() -> bool { return g_paused; }

/// The UNSCALED dt of the most recent frame (R-LOOP-2): the clamped
/// raw frame delta — no time scale, no pause. The editor/render
/// clock: it keeps advancing while the game is paused or in slow
/// motion. 0 until the first frame of a run (and after shutdown).
/// Clamped like the block's dt (MAX_FRAME_DT), so an alt-tab stall
/// cannot jump it either.
/// Example:
///     var ui_anim_t: f64 = 0.0;
///     ui_anim_t = ui_anim_t + engine::unscaled_dt();
fn unscaled_dt() -> f64 { return g_unscaled_dt; }

/// Frames run() has delivered this session — 1-based, so inside the
/// block it is the current frame number (a block can stop the run at
/// an exact count with engine::request_close()). Paused frames count:
/// the counter is the render clock's tick, not the simulation's.
/// Resets on shutdown().
///
/// u64 WRAPS (Goose integer arithmetic wraps: u64::MAX + 1 == 0) — at
/// 60 fps that is ~10 billion years, and the counter is session-
/// scoped anyway, so wrap is theoretical; still, don't build logic
/// that assumes monotonicity across the full u64 range.
/// Example:
///     if engine::frame_count() >= 100 { engine::request_close(); }
fn frame_count() -> u64 { g_frame_count }

/// Ask the frame loop to stop: the current frame finishes and run()
/// returns. Equivalent to the user closing the window (pump() sets
/// closed on a CLOSE event).
/// Example:
///     engine::request_close();
fn request_close() { g_window.closed = true; }

// === Frame context (M0-T11; DESIGN §5.1) ======================================
//
// The run() block receives only dt, but DESIGN §5.1 has it "call into
// render freely" — so the engine exposes the frame's live context: the
// swapchain + device references (recreate mutates g_swapchain in place,
// so the references stay valid across a resize) and the image index the
// current frame acquired (begin_frame's return value — the block uses it
// to pick the framebuffer/readback target). Handles are 0 / -1 in
// window-only mode: blocks must guard.

/// The live swapchain (reference — the frame loop mutates it in place on
/// recreate; re-read width/height/image_count each frame, don't cache
/// them across a resize). handle == 0: window-only mode.
/// Example:
///     var sc = engine::swapchain();
fn swapchain() -> render::Swapchain& { return g_swapchain; }

var g_swapchain_generation: i64 = 0;

/// Changes whenever run replaces the swapchain images, even at the same size.
/// Rebuild image-dependent framebuffers before drawing the next frame.
/// Example:
///     let generation = engine::swapchain_generation();
fn swapchain_generation() -> i64 { return g_swapchain_generation; }

/// The live Vulkan device (reference). handle == 0: window-only mode.
/// Example:
///     var d = engine::device();
fn device() -> render::VkDevice& { return g_device; }

/// The swapchain image index the current frame acquired (begin_frame's
/// return value); -1 outside a frame or in window-only mode. Valid only
/// inside the run() block.
/// Example:
///     let idx = engine::frame_image_index();
fn frame_image_index() -> i64 { g_frame_index }

/// The live window (reference). The frame loop pumps it once per frame
/// BEFORE the run() block, so inside the block `engine::window().events`
/// is this frame's input snapshot (keys, mouse, cursor, close/resize) —
/// the game's per-frame input source (M1-T12's demo fills camera's
/// FrameInput from it; the M5 action layer will own the mapping).
/// handle == 0: no window at all (engine::init failed past the
/// window-only branch).
/// Example:
///     for ev in engine::window().events {
///         match ev {
///             Closed => print("window closed"),
///             _ => print("event"),
///         }
///     }
fn window() -> Window& { return g_window; }

/// True when init fell back to VK_EXT_headless_surface (offscreen:
/// display-less machine, the headless window stub, or no window at all)
/// instead of a window surface. Set once by engine::init, stable for the
/// run. Programs use it to pick a bounded offscreen run (CI golden
/// frames) over an uncapped windowed one (close the window to exit) —
/// window().handle can't tell: the headless stub hands out real tokens.
/// Example:
///     if engine::headless() && engine::frame_count() >= 120 { engine::request_close(); }
fn headless() -> bool { return g_headless; }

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

/// Run the frame loop until the window closes. THE block-callback
/// contract (finalized M5-T9 — the freeze candidate; R-LOOP-1,
/// DESIGN §4/§5.1):
///   - the block runs once per frame with the SCALED game delta
///     (scaled_dt of the clamped raw frame time: time_scale applies,
///     paused frames get exactly 0.0);
///   - engine::frame_count() is 1-based inside it (the current frame
///     number); request_close() stops the run at an exact count;
///   - the fixed-step hook is a PULL, not a registration (Goose
///     stores no function values): read last_fixed_steps() /
///     fixed_alpha() at the TOP of the block and hand them to
///     physics::tick — the engine never imports physics;
///   - pause freezes game time only: frame delivery, presenting and
///     the unscaled clock (unscaled_dt) keep running (R-LOOP-2).
/// Returns when the loop ends; call shutdown() after.
/// Example:
///     engine::run() { dt => { print("frame", dt); } };
fn run<F: fn(f64)>() {
    if g_window.handle == 0 && g_swapchain.handle == 0 {
        return; // init() failed or never ran (no window, no headless swapchain)
    }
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
        // The unscaled clock (M5-T8, R-LOOP-2): raw, no scale, no pause
        // — the editor/render time that runs on while game time freezes.
        g_unscaled_dt = raw_dt;

        // 2. Scaled dt: pause freezes sim time (the block still runs —
        //    the engine keeps presenting), time_scale stretches it.
        //    scaled_dt() is the single rule (M5-T8; matrix-tested).
        let sdt = scaled_dt(raw_dt);

        // 3. Events: close/resize/key/... (pump sets g_window.closed).
        pump(g_window);

        // 4. Window framebuffer moved -> recreate the swapchain to match.
        check_resize();

        // 5. Fixed step BEFORE the block (DESIGN §4): the game block's
        //    first call reads these (last_fixed_steps / fixed_alpha) and
        //    hands them to physics::tick.
        g_last_steps = acc_advance(g_fixed, sdt);

        // 6. Frame boundary: acquire before the block so M9 records draws
        //    inside it; present after. Window-only mode skips both.
        var idx: i64 = -1;
        g_frame_index = -1;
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
            g_frame_index = idx;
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

// private: the resize / out-of-date path — run() calls it (and
// check_resize does too); games never drive swapchain recreation.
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
    if render::recreate(g_swapchain, fw, fh) {
        g_swapchain_generation += 1;
    } else {
        request_close();
    }
}

// private: run()'s per-frame resize check — the frame loop drives it.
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
