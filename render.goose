// render — Vulkan device & queues, swapchain, frame graph and passes
// (shadow / opaque PBR / skybox / transparent / post / debug), materials,
// pipeline cache, GPU stats, debug draw.
// REQUIREMENTS R-REN-*; DESIGN.md §3/§9. M0-T6: the Vulkan device layer
// below (instance, device selection, logical device). Substance grows:
// swapchain M0-T7, shaders M0-T9, passes M1/M2.
namespace render;

import std;
import os;
import json; // the "render" config section (M2-T6; engine.goose's config layer's sibling)
import render_bindings; // generated reflection tables (M0-T9; tools/gen_reflection.py)

/// Module name, for import verification and diagnostics.
/// Example:
///     let n = render::name();   // "render"
fn name() -> u8[:] { "render" }

// === Vulkan device layer (M0-T6) ================================================
//
// Wrapper around the eng_vk_* shim (src/include/eng_vk.h): instance,
// physical device selection (substring override, type-preference
// fallback) and logical device. Graceful by design: on any failure init()
// returns a VkDevice with handle == 0 and error holding the reason (also
// logged to stderr) — games check the handle, they don't trap.
//
// Surface + swapchain are M0-T7; until then present_family is -1. The
// shim's Vulkan loader is an optional link: without libvulkan at configure
// time every call takes the no-loader path and init() fails gracefully
// with a message (same machine-independence pattern as the headless
// window stub, engine.goose's platform section).

// Mirror of C's EngVkDeviceInfo: all fields 4 bytes, no pointers, matching
// field order (DESIGN.md §6.3); filled through the T& out-param.
struct VkDeviceInfo {
    api_version:        i32, // raw VK version word (major<<22|minor<<12|patch)
    vendor_id:          i32,
    device_id:          i32,
    device_type:        i32, // 0 other, 1 integrated, 2 discrete, 3 virtual, 4 cpu
    graphics_family:    i32, // queue family index, -1 = none
    present_family:     i32, // -1 until a surface exists (M0-T7)
    compute_family:     i32,
    queue_family_count: i32,
}

extern fn eng_vk_instance_create(validation: i32) -> u64 = "eng_vk_instance_create";
extern fn eng_vk_instance_destroy(instance: u64) = "eng_vk_instance_destroy";
extern fn eng_vk_physical_count(instance: u64) -> i32 = "eng_vk_physical_count";
extern fn eng_vk_device_create(instance: u64, device_pref: const u8[:]) -> u64 = "eng_vk_device_create";
extern fn eng_vk_device_destroy(device: u64) = "eng_vk_device_destroy";
extern fn eng_vk_device_info(device: u64, out: VkDeviceInfo&) -> i32 = "eng_vk_device_info";
extern fn eng_vk_device_name(device: u64, out: u8[:]) -> i64 = "eng_vk_device_name";
extern fn eng_vk_validation_errors(instance: u64) -> i32 = "eng_vk_validation_errors";
extern fn eng_last_error_into(out: u8[:]) -> i64 = "eng_last_error_into";

/// The shim's last error message (physics error_into pattern: C copies up
/// to the buffer's length, returns the full length).
/// Example:
///     let e = render::last_error();
fn last_error() -> u8[>..] {
    var text: u8[>..] = [];
    text.resize(256, 0);
    let n = eng_last_error_into(text);
    text.resize(min(n, 256));
    return text;
}

// A initialized Vulkan device. handle == 0 means init failed; error holds
// the reason ("" on success). Goose structs allow one resizable field and
// it must be last, so the name is a fixed buffer + length (not NUL-
// terminated; name_len == -1 when init failed).
struct VkDevice {
    instance:           u64, // 0 = instance creation failed (see error)
    handle:             u64, // logical device; 0 = selection/creation failed
    api_version:        i32,
    vendor_id:          i32,
    device_id:          i32,
    device_type:        i32, // 0 other, 1 integrated, 2 discrete, 3 virtual, 4 cpu
    graphics_family:    i32, // queue family index, -1 = none
    present_family:     i32, // -1 until a surface exists (M0-T7)
    compute_family:     i32,
    queue_family_count: i32,
    name_len:           i32,     // full name length (-1 = failed; buffer may truncate)
    name:               u8[256], // physical device name bytes (no NUL written)
    error:              u8[>..], // "" on success; the failure reason otherwise
}

/// Initialize Vulkan: instance, physical device selection and logical
/// device. device_pref: "" picks by device type (discrete first); a
/// non-empty value must be a substring of the device name (the
/// --vulkan-device override, wired to Config at M0-T8). validation asks
/// for the Khronos validation layer + debug messenger (graceful when the
/// layer is absent). Failures are graceful: handle == 0, error set, reason
/// logged to stderr.
/// Example:
///     var d = render::init(false, "");
///     if d.handle == 0 { print("no Vulkan: ", d.error); }
fn init(validation: bool, device_pref: const u8[:]) -> VkDevice {
    var d = VkDevice {
        instance:       0, handle: 0, api_version: 0, vendor_id: 0, device_id: 0,
        device_type:    0, graphics_family: -1, present_family: -1,
        compute_family: -1, queue_family_count: 0, name_len: -1,
        name:           [0; 256], error: [],
    };
    d.instance = eng_vk_instance_create(if validation { 1 } else { 0 });
    if d.instance == 0 {
        d.error = last_error();
        log("instance creation failed: ", d.error);
        return d;
    }
    d.handle = eng_vk_device_create(d.instance, device_pref);
    if d.handle == 0 {
        d.error = last_error();
        log("device creation failed: ", d.error);
        return d;
    }

    // Name + flat info for diagnostics and the (M6) device picker.
    d.name_len = (eng_vk_device_name(d.handle, d.name) as i32);

    var info = VkDeviceInfo {
        api_version:        0, vendor_id: 0, device_id: 0, device_type: 0,
        graphics_family:    0, present_family: 0, compute_family: 0,
        queue_family_count: 0,
    };
    if eng_vk_device_info(d.handle, info) == 0 {
        d.api_version = info.api_version;
        d.vendor_id = info.vendor_id;
        d.device_id = info.device_id;
        d.device_type = info.device_type;
        d.graphics_family = info.graphics_family;
        d.present_family = info.present_family;
        d.compute_family = info.compute_family;
        d.queue_family_count = info.queue_family_count;
    }
    return d;
}

/// Release a VkDevice (staging ring, then device, then instance). Safe on
/// a failed device (handle == 0): no-op. Call once after the frame loop
/// ends. The staging ring goes first: its slots are process-wide static
/// state with no per-slot destroy API, so they must die with the device
/// (validation sees live children at vkDestroyDevice otherwise, and a
/// later device recreate would reuse stale handles).
/// Example:
///     var d = render::init(false, "");
///     render::shutdown(d);
fn shutdown(d: VkDevice&) {
    if d.handle != 0 {
        eng_render_staging_destroy(d.handle);
        eng_vk_device_destroy(d.handle);
        d.handle = 0;
    }
    if d.instance != 0 {
        eng_vk_instance_destroy(d.instance);
        d.instance = 0;
    }
}

/// Physical devices visible to the instance (-1 = no instance). For the
/// (M6) device picker UI; selection itself happens inside init().
/// Example:
///     var d = render::init(false, "");
///     let n = render::physical_count(d);
fn physical_count(d: VkDevice&) -> i32 {
    if d.instance == 0 { return -1; }
    return eng_vk_physical_count(d.instance);
}

/// Debug-messenger errors seen so far (0 when validation is off or the
/// layer was unavailable). Tests gate on zero (M0-T7's swapchain test).
/// Example:
///     var d = render::init(true, "");
///     let n = render::validation_errors(d);   // 0 = clean
fn validation_errors(d: VkDevice&) -> i32 {
    if d.instance == 0 { return -1; }
    return eng_vk_validation_errors(d.instance);
}

// private: the module's stderr failure logger — every internal failure
// path routes through it (the engine log facade will replace it).
// Log a render failure reason to stderr (the engine log facade, M1, will
// replace this; stderr keeps test stdout comparisons clean).
fn log(prefix: const u8[:], reason: const u8[:]) {
    var line: u8[>..] = [];
    format(line, "render: ", prefix, reason, "\n");
    write_stderr(line);
}

// === Surface & swapchain (M0-T7) ================================================
//
// Window + headless surfaces and the swapchain lifecycle: create/recreate,
// acquire/present with the per-frame semaphore cycle (present's empty
// submit consumes the acquire signal and produces the present signal;
// M0-T8 swaps in the real command buffers), out-of-date handling. Same
// graceful conventions as the device layer: handles are 0 on failure, the
// reason lands in error (also logged to stderr) — games check, they don't
// trap.
//
// Window surfaces need the GLFW+Vulkan build (window_surface_supported());
// the headless surface (VK_EXT_headless_surface) needs a loader/ICD that
// exposes it. Both degrade gracefully elsewhere.

// acquire/present result codes (mirror eng_vk.h / eng_window.h's class
// space; negative = failure, >= 0 from acquire = image index).
const ERR_BAD_ARG:     i32 = -2;
const ERR_OUT_OF_DATE: i32 = -7; // swapchain no longer matches the surface
const ERR_VK_CALL:     i32 = -8; // a vk* call failed (detail in last_error)

extern fn eng_vk_window_surface_supported() -> i32 = "eng_vk_window_surface_supported";
extern fn eng_vk_surface_create(instance: u64, window: u64) -> u64 = "eng_vk_surface_create";
extern fn eng_vk_headless_surface_create(instance: u64) -> u64 = "eng_vk_headless_surface_create";
extern fn eng_vk_surface_destroy(surface: u64) = "eng_vk_surface_destroy";
extern fn eng_vk_swapchain_create(instance: u64, surface: u64, device: u64, width: i32, height: i32) -> u64 = "eng_vk_swapchain_create";
extern fn eng_vk_swapchain_destroy(swapchain: u64) = "eng_vk_swapchain_destroy";
extern fn eng_vk_swapchain_recreate(swapchain: u64, width: i32, height: i32) -> i32 = "eng_vk_swapchain_recreate";
extern fn eng_vk_swapchain_acquire(swapchain: u64, timeout_ns: i64) -> i64 = "eng_vk_swapchain_acquire";
extern fn eng_vk_swapchain_present(swapchain: u64, image_index: i64) -> i32 = "eng_vk_swapchain_present";
extern fn eng_vk_swapchain_begin_frame(swapchain: u64, timeout_ns: i64) -> i64 = "eng_vk_swapchain_begin_frame";
extern fn eng_vk_swapchain_end_frame(swapchain: u64, image_index: i64) -> i32 = "eng_vk_swapchain_end_frame";
extern fn eng_vk_swapchain_gpu_frame_ns(swapchain: u64) -> i64 = "eng_vk_swapchain_gpu_frame_ns";
extern fn eng_vk_swapchain_wait_idle(swapchain: u64, timeout_ns: i64) -> i32 = "eng_vk_swapchain_wait_idle";
extern fn eng_vk_swapchain_info(swapchain: u64, out: SwapchainInfo&) -> i32 = "eng_vk_swapchain_info";

// Mirror of C's EngVkSwapchainInfo: flat 4-byte fields, matching order
// (DESIGN.md §6.3); filled through the T& out-param.
struct SwapchainInfo {
    width:        i32,
    height:       i32,
    image_count:  i32,
    format:       i32, // VkFormat of the surface images
    color_space:  i32, // VkColorSpaceKHR
    present_mode: i32, // VK_PRESENT_MODE_* (MAILBOX preferred, FIFO fallback)
    suboptimal:   i32, // last acquire/present reported VK_SUBOPTIMAL_KHR
}

// A swapchain: handle + cached info + error (same conventions as
// VkDevice). Destroy before the device it was created on.
struct Swapchain {
    surface:      u64, // surface it lives on (0 = creation failed)
    handle:       u64, // 0 = creation failed (see error)
    width:        i32,
    height:       i32,
    image_count:  i32,
    format:       i32,
    color_space:  i32,
    present_mode: i32,
    error:        u8[>..], // "" on success; the failure reason otherwise
}

/// 1 -> true when window-surface creation is compiled in (GLFW + Vulkan
/// loader both present); the headless stub window build and loader-less
/// machines get false. Gate surface_from_window on this.
/// Example:
///     if render::window_surface_supported() {
///         // gate: create the window surface here
///     }
fn window_surface_supported() -> bool {
    return eng_vk_window_surface_supported() == 1;
}

/// Surface from a platform window handle (platform::Window.handle). The
/// window must have been created BEFORE render::init (GLFW's required
/// instance extensions are enabled at instance creation). 0 = failure
/// (reason logged); last_error() carries the message.
/// Example:
///     var d = render::init(false, "");
///     var w = engine::Window { .. };
///     var s = render::surface_from_window(d, w.handle);
fn surface_from_window(d: VkDevice&, window: u64) -> u64 {
    if d.instance == 0 { return 0; }
    let s = eng_vk_surface_create(d.instance, window);
    if s == 0 { log("surface creation failed", last_error()); }
    return s;
}

/// Offscreen surface via VK_EXT_headless_surface — no window system
/// needed (CI's headless variant). 0 = failure (extension/loader absent;
/// reason logged).
/// Example:
///     var d = render::init(false, "");
///     var s = render::headless_surface(d);
fn headless_surface(d: VkDevice&) -> u64 {
    if d.instance == 0 { return 0; }
    let s = eng_vk_headless_surface_create(d.instance);
    if s == 0 { log("headless surface creation failed", last_error()); }
    return s;
}

/// Destroy a surface (window or headless). Invalid handle: safe no-op.
/// Teardown order: swapchains first, then surfaces, then devices, then
/// instances (the shim cascades on instance destroy regardless).
/// Example:
///     var d = render::init(true, "");
///     var s = render::headless_surface(d);
///     render::surface_destroy(s);   // after its swapchains
fn surface_destroy(surface: u64) {
    eng_vk_surface_destroy(surface);
}

/// Create a swapchain on (d, surface) with the desired extent (clamped to
/// the surface's capabilities; format preference HDR -> RGBA8, sRGB color
/// space preferred). handle == 0 on failure: error set + logged, same
/// graceful convention as init().
/// Example:
///     var d = render::init(false, "");
///     var s = render::headless_surface(d);
///     var sc = render::swapchain_create(d, s, 1280, 720);
///     if sc.handle == 0 { print("no swapchain: ", sc.error); }
fn swapchain_create(d: VkDevice&, surface: u64, width: i32, height: i32) -> Swapchain {
    var sc = Swapchain {
        surface: surface, handle: 0, width: 0, height: 0, image_count: 0,
        format:  0, color_space: 0, present_mode: 0, error: [],
    };
    sc.handle = eng_vk_swapchain_create(d.instance, surface, d.handle, width, height);
    if sc.handle == 0 {
        sc.error = last_error();
        log("swapchain creation failed", sc.error);
        return sc;
    }
    var info = SwapchainInfo {
        width:        0, height: 0, image_count: 0, format: 0, color_space: 0,
        present_mode: 0, suboptimal: 0,
    };
    if eng_vk_swapchain_info(sc.handle, info) == 0 {
        sc.width = info.width;
        sc.height = info.height;
        sc.image_count = info.image_count;
        sc.format = info.format;
        sc.color_space = info.color_space;
        sc.present_mode = info.present_mode;
    }
    return sc;
}

/// Recreate in place (same handle) at a new extent — the resize /
/// out-of-date path. false + error set on failure (reason logged);
/// updates the cached info on success.
/// Example:
///     var sc = render::Swapchain { .. };
///     var fw: i32 = 1280;
///     var fh: i32 = 720;
///     render::recreate(sc, fw, fh);
fn recreate(sc: Swapchain&, width: i32, height: i32) -> bool {
    if sc.handle == 0 { return false; }
    let r = eng_vk_swapchain_recreate(sc.handle, width, height);
    if r != 0 {
        sc.error = last_error();
        log("swapchain recreate failed", sc.error);
        return false;
    }
    var info = SwapchainInfo {
        width:        0, height: 0, image_count: 0, format: 0, color_space: 0,
        present_mode: 0, suboptimal: 0,
    };
    if eng_vk_swapchain_info(sc.handle, info) == 0 {
        sc.width = info.width;
        sc.height = info.height;
        sc.image_count = info.image_count;
        sc.format = info.format;
        sc.color_space = info.color_space;
        sc.present_mode = info.present_mode;
    }
    return true;
}

/// Acquire the next image: >= 0 image index, ERR_OUT_OF_DATE when the
/// swapchain no longer matches the surface (recreate and retry), another
/// negative code on failure (detail in last_error; SUBOPTIMAL still yields
/// a valid index — see info()'s suboptimal). timeout_ns < 0 = infinite.
/// Not logged: OUT_OF_DATE is control flow, and callers already see the
/// code.
/// Example:
///     var sc = render::Swapchain { .. };
///     var fw: i32 = 1280;
///     var fh: i32 = 720;
///     let idx = render::acquire(sc, -1);
///     if idx == render::ERR_OUT_OF_DATE { render::recreate(sc, fw, fh); }
fn acquire(sc: Swapchain&, timeout_ns: i64) -> i64 {
    if sc.handle == 0 { return ERR_BAD_ARG; } // i32 widens to i64 implicitly
    return eng_vk_swapchain_acquire(sc.handle, timeout_ns);
}

/// Present one acquired image. ENG_OK / ERR_OUT_OF_DATE (recreate) /
/// ERR_BAD_ARG / other negative codes. The per-frame sync (empty submit
/// wiring the acquire -> present semaphores) happens inside the shim;
/// M0-T8 inserts the real command buffers there.
/// Example:
///     var sc = render::Swapchain { .. };
///     var idx: i64 = 0;
///     render::present(sc, idx);
fn present(sc: Swapchain&, image_index: i64) -> i32 {
    if sc.handle == 0 { return ERR_BAD_ARG; }
    return eng_vk_swapchain_present(sc.handle, image_index);
}

/// Begin one frames-in-flight frame (M0-T8): picks the next slot of the
/// K=2 ring, waits that slot's fence when it still has unwaited GPU work
/// (gating the CPU at most K frames ahead), and acquires an image. Same
/// return contract as acquire(): >= 0 image index, ERR_OUT_OF_DATE
/// (recreate), another negative code on failure. Call exactly once per
/// frame, then end_frame() with the returned index — and do NOT mix with
/// the standalone acquire/present pair on the same swapchain.
/// Example:
///     var sc = render::Swapchain { .. };
///     let idx = render::begin_frame(sc, -1);
fn begin_frame(sc: Swapchain&, timeout_ns: i64) -> i64 {
    if sc.handle == 0 { return ERR_BAD_ARG; }
    return eng_vk_swapchain_begin_frame(sc.handle, timeout_ns);
}

/// End the frame begun by begin_frame(): submits its work (an empty
/// submit until M0-T9 records command buffers), signals the slot's fence
/// and presents. ENG_OK / ERR_OUT_OF_DATE (recreate) / ERR_BAD_ARG /
/// other negative codes.
/// Example:
///     var sc = render::Swapchain { .. };
///     var idx: i64 = 0;
///     render::end_frame(sc, idx);
fn end_frame(sc: Swapchain&, image_index: i64) -> i32 {
    if sc.handle == 0 { return ERR_BAD_ARG; }
    return eng_vk_swapchain_end_frame(sc.handle, image_index);
}

/// The GPU frame time in nanoseconds (M6-T11, R-EDIT-10): the most
/// recent begin_frame's resolved timestamp pair — the frame K frames
/// ago (the pipelining floor's freshness; the pool brackets each
/// frame's command-buffer recording, present latency excluded).
/// -1 = the device reports no timestamp support, the pair is not
/// resolved yet, or the handle is bad — never an error (the profiler
/// overlay shows "n/a"). Graceful by design: swapchain creation never
/// fails over it.
/// Example:
///     var sc = render::Swapchain { .. };
///     let gpu_ns = render::gpu_frame_ns(sc);
fn gpu_frame_ns(sc: Swapchain&) -> i64 {
    if sc.handle == 0 { return -1; }
    return eng_vk_swapchain_gpu_frame_ns(sc.handle);
}

/// Wait until every submitted frame of `sc` has completed (all pending
/// fences signalled). ENG_OK / ERR_BAD_ARG / ERR_VK_CALL (timeout included;
/// detail in last_error). Call after the last end_frame() and before
/// reading back anything the frames wrote (M0-T11's golden screenshot).
/// Example:
///     var sc = render::Swapchain { .. };
///     render::wait_idle(sc, 1000000000);
fn wait_idle(sc: Swapchain&, timeout_ns: i64) -> i32 {
    if sc.handle == 0 { return ERR_BAD_ARG; }
    return eng_vk_swapchain_wait_idle(sc.handle, timeout_ns);
}

/// Current swapchain info from the shim (zeroed when the handle is
/// invalid). The frame loop compares width/height against the window's
/// framebuffer size to decide recreation (M0-T8).
/// Example:
///     var sc = render::Swapchain { .. };
///     var info = render::info(sc);
fn info(sc: Swapchain&) -> SwapchainInfo {
    var out = SwapchainInfo {
        width:        0, height: 0, image_count: 0, format: 0, color_space: 0,
        present_mode: 0, suboptimal: 0,
    };
    if sc.handle == 0 { return out; }
    eng_vk_swapchain_info(sc.handle, out);
    return out;
}

/// Destroy the swapchain and invalidate the handle; destroying twice is
/// safe. Destroy it BEFORE the surface/device it lives on.
/// Example:
///     var sc = render::Swapchain { .. };
///     render::swapchain_destroy(sc);
fn swapchain_destroy(sc: Swapchain&) {
    if sc.handle != 0 {
        eng_vk_swapchain_destroy(sc.handle);
        sc.handle = 0;
    }
}

// === Shaders & pipelines (M0-T9) ================================================
//
// SPIR-V pipeline creation + frame recording on top of the eng_render shim
// (src/include/eng_render.h). Shaders are built at compile time by
// tools/build_shaders.py (pinned slangc) into shaders/spv/ +
// shaders/reflection.json; the binding tables land in render_bindings.goose
// (GENERATED — do not hand-edit; CI diffs it as the drift gate). The
// runtime consumes the SPIR-V + tables only, never the Slang sources
// (DESIGN.md §8.2-8.3).
//
// M0-T9 ships exactly one pass: the triangle (shaders/passes/triangle.slang,
// R-REN-10). M1's pass system generalizes this shape: per-pass render
// passes + pipelines from the same generated tables, recorded between
// begin_frame/end_frame (eng_vk owns the frame command buffer; every
// recording call below is invalid outside that window).
//
// embed_file reads the SPIR-V at compile time, so shaders/spv/ must exist
// before this module compiles — tools/run_tests.py and CI run
// build_shaders.py first. Graceful conventions as everywhere: handles are
// 0 on failure, the reason lands in error (also logged to stderr).

// Triangle pass SPIR-V, named <pass>__<variant>.<stage>.spv by the build
// step (shaders/passes/triangle.slang, variant 'default').
let TRIANGLE_VERTEX_SPV: const u8[:] =
    embed_file("shaders/spv/triangle__default.vertex.spv");
let TRIANGLE_FRAGMENT_SPV: const u8[:] =
    embed_file("shaders/spv/triangle__default.fragment.spv");

// Mesh PBR pass SPIR-V (shaders/passes/mesh_pbr.slang, M1-T7 + M1-T10).
// Variants: 'default' (normals on, full TBN path), 'pbr_no_normal'
// (flat +Z — PLAN M1-T7's "normals on/off" specialization) and
// 'pbr_ibl' (default + the prefiltered-cubemap IBL bindings 12/13 —
// M1-T10, R-REN-4; the uniform blocks are unchanged, so an unbound cube
// reproduces the default variant exactly).
let MESH_PBR_VERTEX_SPV: const u8[:] =
    embed_file("shaders/spv/mesh_pbr__default.vertex.spv");
let MESH_PBR_FRAGMENT_SPV: const u8[:] =
    embed_file("shaders/spv/mesh_pbr__default.fragment.spv");
let MESH_PBR_NO_NORMAL_VERTEX_SPV: const u8[:] =
    embed_file("shaders/spv/mesh_pbr__pbr_no_normal.vertex.spv");
let MESH_PBR_NO_NORMAL_FRAGMENT_SPV: const u8[:] =
    embed_file("shaders/spv/mesh_pbr__pbr_no_normal.fragment.spv");
let MESH_PBR_IBL_VERTEX_SPV: const u8[:] =
    embed_file("shaders/spv/mesh_pbr__pbr_ibl.vertex.spv");
let MESH_PBR_IBL_FRAGMENT_SPV: const u8[:] =
    embed_file("shaders/spv/mesh_pbr__pbr_ibl.fragment.spv");
let MESH_PBR_LIGHTS_VERTEX_SPV: const u8[:] =
    embed_file("shaders/spv/mesh_pbr__pbr_lights.vertex.spv");
let MESH_PBR_LIGHTS_FRAGMENT_SPV: const u8[:] =
    embed_file("shaders/spv/mesh_pbr__pbr_lights.fragment.spv");
let MESH_PBR_LIGHTS_IBL_VERTEX_SPV: const u8[:] =
    embed_file("shaders/spv/mesh_pbr__pbr_lights_ibl.vertex.spv");
let MESH_PBR_LIGHTS_IBL_FRAGMENT_SPV: const u8[:] =
    embed_file("shaders/spv/mesh_pbr__pbr_lights_ibl.fragment.spv");
// M2-T3a (R-REN-6): the shadow variant — PBR_LIGHTS + SHADOWS. The
// frame block grows shadow_vp + shadow_params (272 bytes; every other
// variant keeps 192) and the sun's shadow map rides bindings 15/16.
let MESH_PBR_LIGHTS_SHADOWS_VERTEX_SPV: const u8[:] =
    embed_file("shaders/spv/mesh_pbr__pbr_lights_shadows.vertex.spv");
let MESH_PBR_LIGHTS_SHADOWS_FRAGMENT_SPV: const u8[:] =
    embed_file("shaders/spv/mesh_pbr__pbr_lights_shadows.fragment.spv");
// M7-T2 (R-NF-1): the R-NF-1 reference scene's full permutation —
// PBR_LIGHTS + PBR_IBL + SHADOWS. The source's #ifdefs compose (the
// IBL terms read the light-independent NoV; the shadow sampling sits
// inside the light loop); this variant only pins the combination. The
// frame block is the SHADOWS layout (912 bytes) and the bindings run
// 0..18 (the IBL cube at 12/13).
let MESH_PBR_LIGHTS_IBL_SHADOWS_VERTEX_SPV: const u8[:] =
    embed_file("shaders/spv/mesh_pbr__pbr_lights_ibl_shadows.vertex.spv");
let MESH_PBR_LIGHTS_IBL_SHADOWS_FRAGMENT_SPV: const u8[:] =
    embed_file("shaders/spv/mesh_pbr__pbr_lights_ibl_shadows.fragment.spv");
// M3-T2 (R-ANIM-2): the skinning variant — SKINNING. The vertex stage
// blends the bone palette (binding-14 storage buffer, 64 mat4s) into
// position/normal; the palette rides draw_mesh's `lights` slot (the C
// draw path validates the payload against the reflected size). The
// uniform blocks are unchanged, so an identity palette reproduces the
// bind pose exactly (150_skinning pins that).
let MESH_PBR_SKIN_VERTEX_SPV: const u8[:] =
    embed_file("shaders/spv/mesh_pbr__pbr_skin.vertex.spv");
let MESH_PBR_SKIN_FRAGMENT_SPV: const u8[:] =
    embed_file("shaders/spv/mesh_pbr__pbr_skin.fragment.spv");

// Skybox pass SPIR-V (shaders/passes/skybox.slang, M1-T9): the
// background pass — full-screen triangle, depth test + write off.
let SKYBOX_VERTEX_SPV: const u8[:] =
    embed_file("shaders/spv/skybox__default.vertex.spv");
let SKYBOX_FRAGMENT_SPV: const u8[:] =
    embed_file("shaders/spv/skybox__default.fragment.spv");

// HDR post chain SPIR-V (shaders/passes/post_tonemap.slang +
// post_fxaa.slang, M2-T5): the tonemap + FXAA passes — full-screen
// triangles riding the sky pipeline shape (one UBO + one texture/sampler
// pair, depth off; see the post-chain section below).
let POST_TONEMAP_VERTEX_SPV: const u8[:] =
    embed_file("shaders/spv/post_tonemap__default.vertex.spv");
let POST_TONEMAP_FRAGMENT_SPV: const u8[:] =
    embed_file("shaders/spv/post_tonemap__default.fragment.spv");
let POST_FXAA_VERTEX_SPV: const u8[:] =
    embed_file("shaders/spv/post_fxaa__default.vertex.spv");
let POST_FXAA_FRAGMENT_SPV: const u8[:] =
    embed_file("shaders/spv/post_fxaa__default.fragment.spv");

// Shadow depth pass SPIR-V (shaders/passes/shadow_depth.slang, M2-T3a):
// the depth-only pass that renders the shadow casters into the sun's
// ortho map. Rides the mesh draw path (same vertex input + push-constant
// world); the fragment stage has no color output.
let SHADOW_DEPTH_VERTEX_SPV: const u8[:] =
    embed_file("shaders/spv/shadow_depth__default.vertex.spv");
let SHADOW_DEPTH_FRAGMENT_SPV: const u8[:] =
    embed_file("shaders/spv/shadow_depth__default.fragment.spv");

// Dear ImGui overlay pass SPIR-V (shaders/passes/imgui.slang, M6-T1,
// R-EDIT-14, ADR-09): ImGui draw data (screen-space pixels) through the
// engine's frame graph — a push-constant pixel->NDC transform + font-
// atlas sample x vertex color (the reference Vulkan backend's shape).
// eng_imgui_* (imgui.goose) feeds the draw data; the imgui section
// below records it.
let IMGUI_VERTEX_SPV: const u8[:] =
    embed_file("shaders/spv/imgui__default.vertex.spv");
let IMGUI_FRAGMENT_SPV: const u8[:] =
    embed_file("shaders/spv/imgui__default.fragment.spv");

// Binding kinds for the mesh pipeline spec — mirror eng_render.h's
// ENG_RENDER_BIND_* (C macros do not cross into Goose; these are the
// same values).
const BIND_UNIFORM: i64 = 0;
const BIND_TEXTURE: i64 = 1;
const BIND_SAMPLER: i64 = 2;
// M1-T10: cubemap slot (shader TextureCube). Draws validate that a
// nonzero handle here is a cubemap texture (assets.goose's
// texture_upload_cube) and reject a 2D one — and vice versa for
// BIND_TEXTURE; an unbound (0) slot gets the pipeline's 1x1 cube
// fallback (black for the mesh path = zero IBL radiance, white for the
// sky path).
const BIND_TEXTURE_CUBE: i64 = 3;

// M2-T1 (R-REN-5): storage buffer (the per-view light list). The C
// mesh pipeline allows at most one per spec; draw_mesh's trailing
// `lights` slice carries its block (size = the reflected *_SIZE).
const BIND_STORAGE_BUFFER: i64 = 4;

extern fn eng_render_render_pass_create(device: u64, color_format: i32, depth_format: i32) -> u64 = "eng_render_render_pass_create";
// M2-T3a (R-REN-6): the depth-only shadow pass's three resources — a
// color-less render pass, a D32_SFLOAT depth texture (no staging upload;
// the pass's loadOp CLEAR initializes it), and a framebuffer over the
// texture's own view (the texture must outlive it).
extern fn eng_render_render_pass_create_depth(device: u64, depth_format: i32) -> u64 = "eng_render_render_pass_create_depth";
extern fn eng_render_texture_create_depth(device: u64, width: i32, height: i32) -> u64 = "eng_render_texture_create_depth";
extern fn eng_render_framebuffer_create_depth(device: u64, render_pass: u64, texture: u64, width: i32, height: i32) -> u64 = "eng_render_framebuffer_create_depth";
// M2-T3a: the shadow map's write->read barrier (recorded on the frame
// command buffer; see eng_render.h).
extern fn eng_render_barrier_depth_read(swapchain: u64, texture: u64) -> i32 = "eng_render_barrier_depth_read";
// M2-T5 (R-REN-7): the HDR post chain's offscreen resources — a
// color-ending-SHADER_READ_ONLY render pass (+ optional depth), an
// offscreen color target texture (RGBA16F scene target / RGBA8 LDR
// target; no staging upload), a framebuffer over their views, and the
// color target's write->read barrier (see eng_render.h).
extern fn eng_render_render_pass_create_offscreen(device: u64, color_format: i32, depth_format: i32) -> u64 = "eng_render_render_pass_create_offscreen";
extern fn eng_render_texture_create_color(device: u64, width: i32, height: i32, format: i32) -> u64 = "eng_render_texture_create_color";
extern fn eng_render_framebuffer_create_offscreen(device: u64, render_pass: u64, color_texture: u64, depth_texture: u64, width: i32, height: i32) -> u64 = "eng_render_framebuffer_create_offscreen";
extern fn eng_render_barrier_color_read(swapchain: u64, texture: u64) -> i32 = "eng_render_barrier_color_read";
extern fn eng_render_staging_destroy(device: u64) = "eng_render_staging_destroy";
extern fn eng_render_render_pass_destroy(render_pass: u64) = "eng_render_render_pass_destroy";
extern fn eng_render_pipeline_create(device: u64, render_pass: u64, vert_spv: const u8[:], frag_spv: const u8[:], uniform_size: i64) -> u64 = "eng_render_pipeline_create";
extern fn eng_render_pipeline_destroy(pipeline: u64) = "eng_render_pipeline_destroy";
extern fn eng_render_pipeline_mesh_blend(device: u64, render_pass: u64, vert_spv: const u8[:], frag_spv: const u8[:], vert_entry: const u8[:], frag_entry: const u8[:], bindings: const i64[:], push_size: i64, vertex_input: i64, normal_binding: i32) -> u64 = "eng_render_pipeline_mesh_blend";
extern fn eng_render_pipeline_mesh(device: u64, render_pass: u64, vert_spv: const u8[:], frag_spv: const u8[:], vert_entry: const u8[:], frag_entry: const u8[:], bindings: const i64[:], push_size: i64, vertex_input: i64, normal_binding: i32) -> u64 = "eng_render_pipeline_mesh";
extern fn eng_render_pipeline_new_frame(pipeline: u64) = "eng_render_pipeline_new_frame";
extern fn eng_render_draw_mesh(swapchain: u64, pipeline: u64, mesh: u64, material: const f32[:], frame: const f32[:], textures: const u64[:], samplers: const u64[:], world: const f32[:], lights: const f32[:]) -> i32 = "eng_render_draw_mesh";
// M2-T6: the debug-draw variant (mode 0/1/2 — see draw_mesh_ex) + the
// frame stats counters (the M6 profiler's data).
extern fn eng_render_draw_mesh_ex(swapchain: u64, pipeline: u64, mesh: u64, mode: i32, material: const f32[:], frame: const f32[:], textures: const u64[:], samplers: const u64[:], world: const f32[:], lights: const f32[:]) -> i32 = "eng_render_draw_mesh_ex";
extern fn eng_render_imgui_pipeline_create(device: u64, render_pass: u64, vert_spv: const u8[:], frag_spv: const u8[:]) -> u64 = "eng_render_imgui_pipeline_create";
extern fn eng_render_imgui_pipeline_destroy(pipeline: u64) = "eng_render_imgui_pipeline_destroy";
extern fn eng_render_imgui_draw_rects(swapchain: u64, pipeline: u64, verts: const u8[:], indices: const u8[:], texture: u64, sampler: u64, rects: const i64[:]) -> i32 = "eng_render_imgui_draw_rects";
extern fn eng_render_stats_get(out: RenderStats&) = "eng_render_stats_get";
extern fn eng_render_stats_reset() = "eng_render_stats_reset";
extern fn eng_render_memory_stats(out: MemoryStats&) = "eng_render_memory_stats";
extern fn eng_render_pipeline_sky(device: u64, render_pass: u64, vert_spv: const u8[:], frag_spv: const u8[:], vert_entry: const u8[:], frag_entry: const u8[:], bindings: const i64[:]) -> u64 = "eng_render_pipeline_sky";
extern fn eng_render_draw_sky(swapchain: u64, pipeline: u64, frame: const f32[:], textures: const u64[:], samplers: const u64[:]) -> i32 = "eng_render_draw_sky";
extern fn eng_render_framebuffer_create(device: u64, render_pass: u64, swapchain: u64, image_index: i32, width: i32, height: i32) -> u64 = "eng_render_framebuffer_create";
extern fn eng_render_framebuffer_destroy(framebuffer: u64) = "eng_render_framebuffer_destroy";
extern fn eng_render_begin_pass(swapchain: u64, render_pass: u64, framebuffer: u64, x: i32, y: i32, width: u32, height: u32, clear_r: f32, clear_g: f32, clear_b: f32, clear_a: f32) -> i32 = "eng_render_begin_pass";
extern fn eng_render_set_viewport_scissor(swapchain: u64, x: i32, y: i32, width: u32, height: u32) -> i32 = "eng_render_set_viewport_scissor";
extern fn eng_render_bind_pipeline(swapchain: u64, pipeline: u64) -> i32 = "eng_render_bind_pipeline";
extern fn eng_render_bind_uniform(swapchain: u64, pipeline: u64, data: const f32[:]) -> i64 = "eng_render_bind_uniform";
extern fn eng_render_draw(swapchain: u64, vertex_count: i32) -> i32 = "eng_render_draw";
extern fn eng_render_end_pass(swapchain: u64) -> i32 = "eng_render_end_pass";

// A render pass: one color attachment (+ optional depth). Destroy before
// the device it was created on (no cascade).
struct RenderPass {
    handle: u64,       // 0 = creation failed (see error)
    error:  u8[>..],   // "" on success; the failure reason otherwise
}

// A graphics pipeline. uniform_size: the reflected set-0/binding-0 uniform
// buffer size the pipeline was built with (render_bindings tables; 0 = no
// uniform buffer) — callers fill exactly this many floats per draw.
struct Pipeline {
    handle:       u64, // 0 = creation failed (see error)
    uniform_size: i64,
    error:        u8[>..],
}

// A framebuffer: render pass + one swapchain image at the swapchain's
// extent. One per image index the frame loop may present (M1 caches them).
struct Framebuffer {
    handle: u64,       // 0 = creation failed (see error)
    error:  u8[>..],
}

/// Create a render pass: color attachment (a VkFormat, from the swapchain's
/// info().format) + optional depth (0 = none). The pass clears its color
/// attachment (loadOp CLEAR) and ends present-ready (finalLayout
/// PRESENT_SRC_KHR); a readback copy needs its own barriers (the native
/// test shows the pattern). handle == 0 on failure: error set + logged.
/// Example:
///     var d = render::init(false, "");
///     var sc = render::Swapchain { .. };
///     var rp = render::render_pass_create(d, sc.format, 0);
fn render_pass_create(d: VkDevice&, color_format: i32, depth_format: i32) -> RenderPass {
    var rp = RenderPass { handle: 0, error: [] };
    rp.handle = eng_render_render_pass_create(d.handle, color_format, depth_format);
    if rp.handle == 0 {
        rp.error = last_error();
        log("render pass creation failed", rp.error);
    }
    return rp;
}

/// M2-T3a (R-REN-6): a depth-only render pass for the shadow map — no
/// color attachment, one depth attachment (a VkFormat; the shadow path
/// uses D32_SFLOAT = 126, matching texture_create_depth). loadOp CLEAR,
/// storeOp STORE, finalLayout SHADER_READ_ONLY_OPTIMAL — the layout the
/// PBR SHADOWS variants sample the map in. Back it with a depth texture
/// + framebuffer_create_depth. handle == 0 on failure: error set + logged.
/// Example:
///     var d = render::init(false, "");
///     var rp = render::render_pass_create_depth(d, 126);
fn render_pass_create_depth(d: VkDevice&, depth_format: i32) -> RenderPass {
    var rp = RenderPass { handle: 0, error: [] };
    rp.handle = eng_render_render_pass_create_depth(d.handle, depth_format);
    if rp.handle == 0 {
        rp.error = last_error();
        log("depth render pass creation failed", rp.error);
    }
    return rp;
}

/// M2-T5 (R-REN-7): an OFFSCREEN render pass for the HDR post chain —
/// color attachment (color_format) + optional depth (depth_format, 0 =
/// none). Unlike render_pass_create the color attachment ends
/// SHADER_READ_ONLY_OPTIMAL (not present-ready): the next pass SAMPLES
/// the target (the tonemap pass reads the scene's HDR color). Back it
/// with texture_create_color / texture_create_depth textures via
/// framebuffer_create_offscreen; the write -> read dependency is
/// barrier_color_read. handle == 0 on failure: error set + logged.
/// Example:
///     var d = render::init(false, "");
///     var rp = render::render_pass_create_offscreen(d, 97, 126);
fn render_pass_create_offscreen(d: VkDevice&, color_format: i32,
                                depth_format: i32) -> RenderPass {
    var rp = RenderPass { handle: 0, error: [] };
    rp.handle = eng_render_render_pass_create_offscreen(d.handle,
                                                        color_format,
                                                        depth_format);
    if rp.handle == 0 {
        rp.error = last_error();
        log("offscreen render pass creation failed", rp.error);
    }
    return rp;
}

/// Destroy a render pass; destroying twice is safe.
/// Example:
///     var rp = render::RenderPass { .. };
///     render::render_pass_destroy(rp);
fn render_pass_destroy(rp: RenderPass&) {
    if rp.handle != 0 {
        eng_render_render_pass_destroy(rp.handle);
        rp.handle = 0;
    }
}

/// Graphics pipeline from whole SPIR-V modules (word-aligned, as slangc
/// emits them) + a render pass. uniform_size: the reflected size of the
/// set-0/binding-0 uniform buffer (render_bindings tables); 0 = pipeline
/// without one. Dynamic viewport + scissor, no depth state when the render
/// pass has none, no vertex input (SV_VertexID-style passes). handle == 0
/// on failure: error set + logged.
/// Example:
///     var d = render::init(false, "");
///     var rp = render::RenderPass { .. };
///     var my_vert_spv: u8[>..] = [];
///     var my_frag_spv: u8[>..] = [];
///     var uni_size: i64 = 0;
///     var p = render::pipeline_create(d, rp, my_vert_spv, my_frag_spv, uni_size);
fn pipeline_create(d: VkDevice&, rp: RenderPass&, vert_spv: const u8[:], frag_spv: const u8[:], uniform_size: i64) -> Pipeline {
    var p = Pipeline { handle: 0, uniform_size: uniform_size, error: [] };
    p.handle = eng_render_pipeline_create(d.handle, rp.handle, vert_spv, frag_spv, uniform_size);
    if p.handle == 0 {
        p.error = last_error();
        log("pipeline creation failed", p.error);
    }
    return p;
}

/// The M0-T9 triangle pass pipeline (shaders/passes/triangle.slang, variant
/// 'default'): the embedded SPIR-V above + the reflected uniform size from
/// render_bindings. Draws with 3 vertices, no vertex input (the pass
/// expands SV_VulkanVertexID).
/// Example:
///     var d = render::init(false, "");
///     var rp = render::RenderPass { .. };
///     var p = render::triangle_pipeline(d, rp);
fn triangle_pipeline(d: VkDevice&, rp: RenderPass&) -> Pipeline {
    return pipeline_create(d, rp, TRIANGLE_VERTEX_SPV, TRIANGLE_FRAGMENT_SPV,
                           render_bindings::TRIANGLE_DEFAULT_UNIFORMS_UNIFORMS_SIZE);
}

/// Destroy a pipeline; destroying twice is safe.
/// Example:
///     var p = render::Pipeline { .. };
///     render::pipeline_destroy(p);
fn pipeline_destroy(p: Pipeline&) {
    if p.handle != 0 {
        eng_render_pipeline_destroy(p.handle);
        p.handle = 0;
    }
}

// === Mesh pipelines + indexed draws (M1-T7, R-REN-3) =========================
//
// The draw path for engine meshes (assets.goose's GpuMesh): the mesh_pbr
// pass's SPIR-V + the reflected binding tables above, recorded into the
// frame command buffer between begin_frame/end_frame like everything
// else here. Per-frame bookkeeping: call pipeline_new_frame() once per
// frame before that frame's draws (resets the draw-set cursor); a frame
// drawing more than ENG_RENDER_MAX_DRAW_SETS (32) meshes fails with a
// clear error instead of wrapping onto in-flight sets.

// private: internal binding spec — pipeline creation feeds it.
/// The mesh_pbr binding spec, built from the reflected tables: material
/// + frame uniform buffers, then the five texture/sampler pairs in
/// binding order (draw_mesh pairs texture/sampler handle lists with
/// these in order). Flat (binding, kind, size) i64 triples — the C API
/// takes the flat form because Goose structs are packed, not C structs.
fn mesh_pbr_bindings() -> i64[>..] {
    var b: i64[>..] = [];
    b.push(render_bindings::MESH_PBR_DEFAULT_MATERIAL_UNIFORMS_BINDING);
    b.push(BIND_UNIFORM);
    b.push(render_bindings::MESH_PBR_DEFAULT_MATERIAL_UNIFORMS_SIZE);
    b.push(render_bindings::MESH_PBR_DEFAULT_FRAME_UNIFORMS_BINDING);
    b.push(BIND_UNIFORM);
    b.push(render_bindings::MESH_PBR_DEFAULT_FRAME_UNIFORMS_SIZE);
    // Texture/sampler pairs, ascending binding order: albedo,
    // metal-rough, normal, occlusion, emissive.
    b.push(render_bindings::MESH_PBR_DEFAULT_ALBEDO_TEX_BINDING);
    b.push(BIND_TEXTURE);
    b.push(0);
    b.push(render_bindings::MESH_PBR_DEFAULT_ALBEDO_SAMP_BINDING);
    b.push(BIND_SAMPLER);
    b.push(0);
    b.push(render_bindings::MESH_PBR_DEFAULT_METAL_ROUGH_TEX_BINDING);
    b.push(BIND_TEXTURE);
    b.push(0);
    b.push(render_bindings::MESH_PBR_DEFAULT_METAL_ROUGH_SAMP_BINDING);
    b.push(BIND_SAMPLER);
    b.push(0);
    b.push(render_bindings::MESH_PBR_DEFAULT_NORMAL_TEX_BINDING);
    b.push(BIND_TEXTURE);
    b.push(0);
    b.push(render_bindings::MESH_PBR_DEFAULT_NORMAL_SAMP_BINDING);
    b.push(BIND_SAMPLER);
    b.push(0);
    b.push(render_bindings::MESH_PBR_DEFAULT_OCCLUSION_TEX_BINDING);
    b.push(BIND_TEXTURE);
    b.push(0);
    b.push(render_bindings::MESH_PBR_DEFAULT_OCCLUSION_SAMP_BINDING);
    b.push(BIND_SAMPLER);
    b.push(0);
    b.push(render_bindings::MESH_PBR_DEFAULT_EMISSIVE_TEX_BINDING);
    b.push(BIND_TEXTURE);
    b.push(0);
    b.push(render_bindings::MESH_PBR_DEFAULT_EMISSIVE_SAMP_BINDING);
    b.push(BIND_SAMPLER);
    b.push(0);
    return b;
}

// private: internal binding spec — pipeline creation feeds it.
/// The 'pbr_ibl' variant's binding spec (M1-T10): mesh_pbr_bindings()'
/// list plus the prefiltered environment cube + sampler pair (bindings
/// 12/13, reflected from the pbr_ibl variant). The cube slot is
/// BIND_TEXTURE_CUBE: draw_mesh validates cube/2D handle kinds and an
/// unbound slot samples the pipeline's 1x1 BLACK cube fallback — zero
/// IBL radiance, the exact identity vs the default variant (100_ibl
/// pins that). Flat (binding, kind, size) i64 triples.
fn mesh_pbr_ibl_bindings() -> i64[>..] {
    var b = mesh_pbr_bindings();
    b.push(render_bindings::MESH_PBR_PBR_IBL_ENV_CUBE_BINDING);
    b.push(BIND_TEXTURE_CUBE);
    b.push(0);
    b.push(render_bindings::MESH_PBR_PBR_IBL_ENV_CUBE_SAMP_BINDING);
    b.push(BIND_SAMPLER);
    b.push(0);
    return b;
}

// private: internal binding spec — pipeline creation feeds it.
/// The 'pbr_lights' variant's binding spec (M2-T1, R-REN-5):
/// mesh_pbr_bindings()' list plus the light-list storage buffer
/// (binding 14, reflected from the pbr_lights variant). draw_mesh's
/// `lights` slice carries the block — scene.goose's light_list_build
/// output, MESH_PBR_PBR_LIGHTS_LIGHT_LIST_SIZE/4 floats. Flat
/// (binding, kind, size) i64 triples.
fn mesh_pbr_lights_bindings() -> i64[>..] {
    var b = mesh_pbr_bindings();
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_LIGHT_LIST_BINDING);
    b.push(BIND_STORAGE_BUFFER);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_LIGHT_LIST_SIZE);
    return b;
}

// private: internal binding spec — pipeline creation feeds it.
/// The 'pbr_skin' variant's binding spec (M3-T2, R-ANIM-2):
/// mesh_pbr_bindings()' list plus the bone palette storage buffer
/// (binding 14, reflected from the pbr_skin variant — 64 mat4s =
/// 4096 bytes). draw_mesh's `lights` slot carries the palette: the C
/// draw path validates the payload against the reflected size, and
/// anim.goose's skeleton_palette writes exactly MESH_PBR_PBR_SKIN_
/// BONE_PALETTE_SIZE/4 floats. SKINNING and PBR_LIGHTS are never
/// combined yet — a future lights+skin variant moves the palette to
/// another binding (mesh_pbr.slang's header notes it). Flat
/// (binding, kind, size) i64 triples.
fn mesh_pbr_skin_bindings() -> i64[>..] {
    var b = mesh_pbr_bindings();
    b.push(render_bindings::MESH_PBR_PBR_SKIN_BONE_PALETTE_BINDING);
    b.push(BIND_STORAGE_BUFFER);
    b.push(render_bindings::MESH_PBR_PBR_SKIN_BONE_PALETTE_SIZE);
    return b;
}

// private: internal binding spec — pipeline creation feeds it.
/// The 'pbr_lights_ibl' variant's binding spec (M2-T2): the IBL spec
/// (mesh_pbr_bindings() + the env cube/sampler pair 12/13) plus the
/// light-list storage buffer (14) — ascending binding order, one
/// storage buffer. draw_mesh's `lights` slice carries the block and the
/// tex/samp lists grow by the cube pair (100_ibl's shape). Flat
/// (binding, kind, size) i64 triples.
fn mesh_pbr_lights_ibl_bindings() -> i64[>..] {
    var b = mesh_pbr_ibl_bindings();
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_LIGHT_LIST_BINDING);
    b.push(BIND_STORAGE_BUFFER);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_LIGHT_LIST_SIZE);
    return b;
}

/// Create the mesh PBR pipeline (mesh_pbr pass). `no_normal` picks the
/// 'pbr_no_normal' variant (flat +Z, no tangent frame); `ibl` picks
/// 'pbr_ibl' (default + the M1-T10 IBL bindings 12/13); false/false =
/// 'default' (full TBN path). The two flags are mutually exclusive —
/// there is no pbr_no_normal+ibl variant. The pipeline owns its
/// fallbacks (white 1x1 + flat-normal 1x1 + default sampler, ADR-06;
/// plus a 1x1 black cube when `ibl`): draw_mesh's handle 0 in a
/// texture/sampler slot binds them. handle == 0 on failure: error set +
/// logged. uniform_size is 0 — draw_mesh takes the material + frame
/// blocks explicitly.
/// Example:
///     var d = render::init(false, "");
///     var rp = render::RenderPass { .. };
///     var p = render::mesh_pipeline(d, rp, false, false);
fn mesh_pipeline(d: VkDevice&, rp: RenderPass&, no_normal: bool,
                 ibl: bool) -> Pipeline {
    var p = Pipeline { handle: 0, uniform_size: 0, error: [] };
    if no_normal && ibl {
        p.error = "no pbr_no_normal + pbr_ibl variant (pick one)";
        log("mesh pipeline creation failed", p.error);
        return p;
    }
    var vert = MESH_PBR_VERTEX_SPV;
    var frag = MESH_PBR_FRAGMENT_SPV;
    var ventry = render_bindings::MESH_PBR_DEFAULT_VERTEX_ENTRY;
    var fentry = render_bindings::MESH_PBR_DEFAULT_FRAGMENT_ENTRY;
    var b = mesh_pbr_bindings();
    if no_normal {
        vert = MESH_PBR_NO_NORMAL_VERTEX_SPV;
        frag = MESH_PBR_NO_NORMAL_FRAGMENT_SPV;
        ventry = render_bindings::MESH_PBR_PBR_NO_NORMAL_VERTEX_ENTRY;
        fentry = render_bindings::MESH_PBR_PBR_NO_NORMAL_FRAGMENT_ENTRY;
    }
    if ibl {
        vert = MESH_PBR_IBL_VERTEX_SPV;
        frag = MESH_PBR_IBL_FRAGMENT_SPV;
        ventry = render_bindings::MESH_PBR_PBR_IBL_VERTEX_ENTRY;
        fentry = render_bindings::MESH_PBR_PBR_IBL_FRAGMENT_ENTRY;
        b = mesh_pbr_ibl_bindings();
    }
    p.handle = eng_render_pipeline_mesh(
        d.handle, rp.handle, vert, frag, ventry, fentry,
        b, // (binding, kind, size) i64 triples; C reads len / 3
        render_bindings::MESH_PBR_DEFAULT_WORLD_PUSH_SIZE,
        1, // engine mesh vertex input
        render_bindings::MESH_PBR_DEFAULT_NORMAL_TEX_BINDING);
    if p.handle == 0 {
        p.error = last_error();
        log("mesh pipeline creation failed", p.error);
    }
    return p;
}

/// Create the mesh PBR pipeline with the per-view light list (M2-T1,
/// R-REN-5): the 'pbr_lights' variant — default + the binding-14
/// storage buffer, fragment stage looping over the culled light list
/// (budget = the PBR_LIGHT_BUDGET permutation constant). The frame and
/// material blocks are unchanged; draw_mesh's `lights` slice carries
/// the block (scene.goose's light_list_build output,
/// MESH_PBR_PBR_LIGHTS_LIGHT_LIST_SIZE/4 floats). The IBL combination
/// is mesh_pipeline_lights_ibl (M2-T2) — this is the lights-only
/// permutation, normals on.
/// Example:
///     var d = render::init(false, "");
///     var rp = render::RenderPass { .. };
///     var p = render::mesh_pipeline_lights(d, rp);
fn mesh_pipeline_lights(d: VkDevice&, rp: RenderPass&) -> Pipeline {
    var p = Pipeline { handle: 0, uniform_size: 0, error: [] };
    var b = mesh_pbr_lights_bindings();
    p.handle = eng_render_pipeline_mesh(
        d.handle, rp.handle,
        MESH_PBR_LIGHTS_VERTEX_SPV, MESH_PBR_LIGHTS_FRAGMENT_SPV,
        render_bindings::MESH_PBR_PBR_LIGHTS_VERTEX_ENTRY,
        render_bindings::MESH_PBR_PBR_LIGHTS_FRAGMENT_ENTRY,
        b, // (binding, kind, size) i64 triples; C reads len / 3
        render_bindings::MESH_PBR_DEFAULT_WORLD_PUSH_SIZE,
        1, // engine mesh vertex input
        render_bindings::MESH_PBR_DEFAULT_NORMAL_TEX_BINDING);
    if p.handle == 0 {
        p.error = last_error();
        log("mesh pipeline creation failed", p.error);
    }
    return p;
}

/// Create the mesh PBR pipeline combining the per-view light list with
/// IBL (M2-T2, R-REN-5): the 'pbr_lights_ibl' variant — PBR_LIGHTS +
/// PBR_IBL, normals on. The light list drives the direct term (binding
/// 14 storage buffer, scene.goose's light_list_build output) and the
/// split-sum IBL terms add on top (bindings 12/13, the prefiltered
/// env cube + sampler). draw_mesh takes the same `lights` slice as
/// mesh_pipeline_lights; the tex/samp lists carry the cube pair after
/// the five 2D slots (100_ibl's shape). Handle 0 on failure: error set
/// + logged.
/// Example:
///     var d = render::init(false, "");
///     var rp = render::RenderPass { .. };
///     var p = render::mesh_pipeline_lights_ibl(d, rp);
fn mesh_pipeline_lights_ibl(d: VkDevice&, rp: RenderPass&) -> Pipeline {
    var p = Pipeline { handle: 0, uniform_size: 0, error: [] };
    var b = mesh_pbr_lights_ibl_bindings();
    p.handle = eng_render_pipeline_mesh(
        d.handle, rp.handle,
        MESH_PBR_LIGHTS_IBL_VERTEX_SPV, MESH_PBR_LIGHTS_IBL_FRAGMENT_SPV,
        render_bindings::MESH_PBR_PBR_LIGHTS_IBL_VERTEX_ENTRY,
        render_bindings::MESH_PBR_PBR_LIGHTS_IBL_FRAGMENT_ENTRY,
        b, // (binding, kind, size) i64 triples; C reads len / 3
        render_bindings::MESH_PBR_DEFAULT_WORLD_PUSH_SIZE,
        1, // engine mesh vertex input
        render_bindings::MESH_PBR_DEFAULT_NORMAL_TEX_BINDING);
    if p.handle == 0 {
        p.error = last_error();
        log("mesh pipeline creation failed", p.error);
    }
    return p;
}

/// Create the skinning pipeline (M3-T2, R-ANIM-2): the 'pbr_skin'
/// variant — the default pass's uniform blocks + the bone-palette
/// storage buffer (binding 14) and a second vertex input (binding 1:
/// the {joints:4, weights:4} skin attributes assets'
/// mesh_upload_skin uploads). draw_mesh takes the mesh (created with
/// eng_render_mesh_create_skin — a plain mesh fails the draw cleanly),
/// the palette in its `lights` slot (anim.goose's skeleton_palette
/// output, MESH_PBR_PBR_SKIN_BONE_PALETTE_SIZE/4 floats), and the
/// IDENTITY world push — the palette carries world-space joint
/// transforms (glTF convention), so world stays 1. Zero-weight vertices
/// (the AABB debug corners' padding) pass through unskinned. Handle 0
/// on failure: error set + logged.
/// Example:
///     var d = render::init(false, "");
///     var rp = render::RenderPass { .. };
///     var p = render::mesh_pipeline_skin(d, rp);
fn mesh_pipeline_skin(d: VkDevice&, rp: RenderPass&) -> Pipeline {
    var p = Pipeline { handle: 0, uniform_size: 0, error: [] };
    var b = mesh_pbr_skin_bindings();
    p.handle = eng_render_pipeline_mesh(
        d.handle, rp.handle,
        MESH_PBR_SKIN_VERTEX_SPV, MESH_PBR_SKIN_FRAGMENT_SPV,
        render_bindings::MESH_PBR_PBR_SKIN_VERTEX_ENTRY,
        render_bindings::MESH_PBR_PBR_SKIN_FRAGMENT_ENTRY,
        b, // (binding, kind, size) i64 triples; C reads len / 3
        render_bindings::MESH_PBR_DEFAULT_WORLD_PUSH_SIZE,
        2, // engine mesh + skin attributes (M3-T2)
        render_bindings::MESH_PBR_DEFAULT_NORMAL_TEX_BINDING);
    if p.handle == 0 {
        p.error = last_error();
        log("mesh pipeline creation failed", p.error);
    }
    return p;
}

// private: internal binding spec — pipeline creation feeds it.
/// The 'pbr_lights_shadows' variant's binding spec (M2-T3a/b, R-REN-6):
/// the same base as mesh_pbr_bindings() (material + frame uniform
/// buffers, the five texture/sampler pairs), plus the light-list storage
/// buffer (14), the sun's shadow map + sampler (15/16) and the spot
/// atlas tex/sampler (17/18, M2-T4/ADR-12) — but built from the SHADOWS
/// variant's reflected tables, because the frame block grows the cascade
/// + spot data there: 912 bytes (shadow_vp[4] + shadow_params[4] +
/// shadow_splits + spot_vp[4] + spot_params[4] + spot_tile[4]), not the
/// 192 every other variant (and mesh_pbr_bindings()) carries. Flat
/// (binding, kind, size) i64 triples.
fn mesh_pbr_lights_shadows_bindings() -> i64[>..] {
    var b: i64[>..] = [];
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_SHADOWS_MATERIAL_UNIFORMS_BINDING);
    b.push(BIND_UNIFORM);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_SHADOWS_MATERIAL_UNIFORMS_SIZE);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_SHADOWS_FRAME_UNIFORMS_BINDING);
    b.push(BIND_UNIFORM);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_SHADOWS_FRAME_UNIFORMS_SIZE);
    // Texture/sampler pairs, ascending binding order: albedo,
    // metal-rough, normal, occlusion, emissive — the same slots every
    // variant has (the SHADOWS variant's reflection carries them).
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_SHADOWS_ALBEDO_TEX_BINDING);
    b.push(BIND_TEXTURE);
    b.push(0);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_SHADOWS_ALBEDO_SAMP_BINDING);
    b.push(BIND_SAMPLER);
    b.push(0);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_SHADOWS_METAL_ROUGH_TEX_BINDING);
    b.push(BIND_TEXTURE);
    b.push(0);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_SHADOWS_METAL_ROUGH_SAMP_BINDING);
    b.push(BIND_SAMPLER);
    b.push(0);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_SHADOWS_NORMAL_TEX_BINDING);
    b.push(BIND_TEXTURE);
    b.push(0);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_SHADOWS_NORMAL_SAMP_BINDING);
    b.push(BIND_SAMPLER);
    b.push(0);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_SHADOWS_OCCLUSION_TEX_BINDING);
    b.push(BIND_TEXTURE);
    b.push(0);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_SHADOWS_OCCLUSION_SAMP_BINDING);
    b.push(BIND_SAMPLER);
    b.push(0);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_SHADOWS_EMISSIVE_TEX_BINDING);
    b.push(BIND_TEXTURE);
    b.push(0);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_SHADOWS_EMISSIVE_SAMP_BINDING);
    b.push(BIND_SAMPLER);
    b.push(0);
    // The light list (binding 14) + the sun's shadow map/sampler
    // (15/16) + the spot atlas tex/sampler (17/18, M2-T4/ADR-12 — the
    // engine pairs every texture binding with a sampler binding; the
    // state matches 16's) — the unbound map slots sample the pipeline's
    // white 1x1 fallback (depth 1.0 = fully lit, the sane no-shadow
    // identity).
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_SHADOWS_LIGHT_LIST_BINDING);
    b.push(BIND_STORAGE_BUFFER);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_SHADOWS_LIGHT_LIST_SIZE);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_SHADOWS_SHADOW_TEX_BINDING);
    b.push(BIND_TEXTURE);
    b.push(0);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_SHADOWS_SHADOW_SAMP_BINDING);
    b.push(BIND_SAMPLER);
    b.push(0);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_SHADOWS_SPOT_TEX_BINDING);
    b.push(BIND_TEXTURE);
    b.push(0);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_SHADOWS_SPOT_SAMP_BINDING);
    b.push(BIND_SAMPLER);
    b.push(0);
    return b;
}

// private: internal binding spec — pipeline creation feeds it.
/// The 'pbr_lights_ibl_shadows' variant's binding spec (M7-T2,
/// R-NF-1): mesh_pbr_lights_shadows_bindings()'s full list + the IBL
/// cube's tex/sampler pair (12/13) in ascending binding order — the
/// reflection carries every slot (0..18), so an unbound cube slot
/// samples the pipeline's 1x1 black-cube fallback (zero radiance, the
/// pbr_ibl identity contract). Flat (binding, kind, size) i64 triples.
fn mesh_pbr_lights_ibl_shadows_bindings() -> i64[>..] {
    var b: i64[>..] = [];
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_MATERIAL_UNIFORMS_BINDING);
    b.push(BIND_UNIFORM);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_MATERIAL_UNIFORMS_SIZE);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_FRAME_UNIFORMS_BINDING);
    b.push(BIND_UNIFORM);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_FRAME_UNIFORMS_SIZE);
    // Texture/sampler pairs, ascending binding order: albedo,
    // metal-rough, normal, occlusion, emissive, the IBL cube (12/13,
    // M1-T10's R-REN-4 slots) — then the light list + the shadow
    // atlases.
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_ALBEDO_TEX_BINDING);
    b.push(BIND_TEXTURE);
    b.push(0);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_ALBEDO_SAMP_BINDING);
    b.push(BIND_SAMPLER);
    b.push(0);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_METAL_ROUGH_TEX_BINDING);
    b.push(BIND_TEXTURE);
    b.push(0);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_METAL_ROUGH_SAMP_BINDING);
    b.push(BIND_SAMPLER);
    b.push(0);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_NORMAL_TEX_BINDING);
    b.push(BIND_TEXTURE);
    b.push(0);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_NORMAL_SAMP_BINDING);
    b.push(BIND_SAMPLER);
    b.push(0);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_OCCLUSION_TEX_BINDING);
    b.push(BIND_TEXTURE);
    b.push(0);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_OCCLUSION_SAMP_BINDING);
    b.push(BIND_SAMPLER);
    b.push(0);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_EMISSIVE_TEX_BINDING);
    b.push(BIND_TEXTURE);
    b.push(0);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_EMISSIVE_SAMP_BINDING);
    b.push(BIND_SAMPLER);
    b.push(0);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_ENV_CUBE_BINDING);
    b.push(BIND_TEXTURE_CUBE);
    b.push(0);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_ENV_CUBE_SAMP_BINDING);
    b.push(BIND_SAMPLER);
    b.push(0);
    // The light list (binding 14) + the sun's shadow map/sampler
    // (15/16) + the spot atlas tex/sampler (17/18) — the SHADOWS
    // variant's tail verbatim (the unbound map slots sample the
    // pipeline's white 1x1 fallback = fully lit, the no-shadow
    // identity).
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_LIGHT_LIST_BINDING);
    b.push(BIND_STORAGE_BUFFER);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_LIGHT_LIST_SIZE);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_SHADOW_TEX_BINDING);
    b.push(BIND_TEXTURE);
    b.push(0);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_SHADOW_SAMP_BINDING);
    b.push(BIND_SAMPLER);
    b.push(0);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_SPOT_TEX_BINDING);
    b.push(BIND_TEXTURE);
    b.push(0);
    b.push(render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_SPOT_SAMP_BINDING);
    b.push(BIND_SAMPLER);
    b.push(0);
    return b;
}

/// Create the mesh PBR pipeline with directional shadows (M2-T3a/b,
/// R-REN-6): the 'pbr_lights_shadows' variant — PBR_LIGHTS + SHADOWS.
/// The light list drives the direct term and the sun's cascaded shadow
/// atlas (bindings 15/16, written by shadow_depth_pipeline's pass)
/// darkens the directional lights carrying the shadow flag
/// (pos_dir.w); M2-T4 (ADR-12) adds the spot lights' shared atlas
/// (binding 17, scene::spot_shadow_pack) for the spots carrying the
/// flag + a slot index (spot_dir.w). The frame block grows the cascade
/// + spot data: draw_mesh's `frame` slice is this variant's reflected
/// 912 bytes (228 floats) — the standard 48 + shadow_vp[4] +
/// shadow_params[4] + shadow_splits + spot_vp[4] + spot_params[4] +
/// spot_tile[4], from the SAME scene::cascade_fit / spot_shadow_pack
/// results the shadow passes render with. Handle 0 on failure: error
/// set + logged.
/// Example:
///     var d = render::init(false, "");
///     var rp = render::RenderPass { .. };
///     var p = render::mesh_pipeline_lights_shadows(d, rp);
fn mesh_pipeline_lights_shadows(d: VkDevice&, rp: RenderPass&) -> Pipeline {
    var p = Pipeline { handle: 0, uniform_size: 0, error: [] };
    var b = mesh_pbr_lights_shadows_bindings();
    p.handle = eng_render_pipeline_mesh(
        d.handle, rp.handle,
        MESH_PBR_LIGHTS_SHADOWS_VERTEX_SPV,
        MESH_PBR_LIGHTS_SHADOWS_FRAGMENT_SPV,
        render_bindings::MESH_PBR_PBR_LIGHTS_SHADOWS_VERTEX_ENTRY,
        render_bindings::MESH_PBR_PBR_LIGHTS_SHADOWS_FRAGMENT_ENTRY,
        b, // (binding, kind, size) i64 triples; C reads len / 3
        render_bindings::MESH_PBR_PBR_LIGHTS_SHADOWS_WORLD_PUSH_SIZE,
        1, // engine mesh vertex input
        render_bindings::MESH_PBR_PBR_LIGHTS_SHADOWS_NORMAL_TEX_BINDING);
    if p.handle == 0 {
        p.error = last_error();
        log("mesh pipeline creation failed", p.error);
    }
    return p;
}

/// Create the R-NF-1 reference scene's mesh pipeline (M7-T2,
/// R-NF-1): the 'pbr_lights_ibl_shadows' variant — PBR_LIGHTS +
/// PBR_IBL + SHADOWS, the full permutation in one pipeline. The light
/// list (binding 14) drives the direct term, the prefiltered cube
/// (bindings 12/13, scene::cube_from_equirect's upload) adds the
/// split-sum ambient terms, and the sun's cascaded atlas (15/16) +
/// the spot atlas (17) darken the shadow-flagged lights — the same
/// cascade_fit / spot_shadow_pack results the shadow passes render
/// with. draw_mesh's texture/sampler lists carry EIGHT pairs in
/// ascending binding order (albedo, metal-rough, normal, occlusion,
/// emissive, env cube, shadow map, spot atlas); the `frame` slice is
/// the SHADOWS layout's reflected 912 bytes (228 floats). Handle 0 on
/// failure: error set + logged.
/// Example:
///     var d = render::init(false, "");
///     var rp = render::RenderPass { .. };
///     var p = render::mesh_pipeline_lights_ibl_shadows(d, rp);
fn mesh_pipeline_lights_ibl_shadows(d: VkDevice&, rp: RenderPass&) -> Pipeline {
    var p = Pipeline { handle: 0, uniform_size: 0, error: [] };
    var b = mesh_pbr_lights_ibl_shadows_bindings();
    p.handle = eng_render_pipeline_mesh(
        d.handle, rp.handle,
        MESH_PBR_LIGHTS_IBL_SHADOWS_VERTEX_SPV,
        MESH_PBR_LIGHTS_IBL_SHADOWS_FRAGMENT_SPV,
        render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_VERTEX_ENTRY,
        render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_FRAGMENT_ENTRY,
        b, // (binding, kind, size) i64 triples; C reads len / 3
        render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_WORLD_PUSH_SIZE,
        1, // engine mesh vertex input
        render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_NORMAL_TEX_BINDING);
    if p.handle == 0 {
        p.error = last_error();
        log("mesh pipeline creation failed", p.error);
    }
    return p;
}

/// mesh_pipeline_lights_ibl_shadows for BLEND materials (decals): same
/// shader and bindings, alpha-blended, no depth write, depth-biased.
/// Draw these after the opaque meshes in the same pass; they should not
/// be drawn into the shadow atlases. Handle 0 on failure.
/// Example:
///     var d = render::init(false, "");
///     var rp = render::RenderPass { .. };
///     var p = render::mesh_pipeline_lights_ibl_shadows_blend(d, rp);
fn mesh_pipeline_lights_ibl_shadows_blend(d: VkDevice&,
                                          rp: RenderPass&) -> Pipeline {
    var p = Pipeline { handle: 0, uniform_size: 0, error: [] };
    var b = mesh_pbr_lights_ibl_shadows_bindings();
    p.handle = eng_render_pipeline_mesh_blend(
        d.handle, rp.handle,
        MESH_PBR_LIGHTS_IBL_SHADOWS_VERTEX_SPV,
        MESH_PBR_LIGHTS_IBL_SHADOWS_FRAGMENT_SPV,
        render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_VERTEX_ENTRY,
        render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_FRAGMENT_ENTRY,
        b, // (binding, kind, size) i64 triples; C reads len / 3
        render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_WORLD_PUSH_SIZE,
        1, // engine mesh vertex input
        render_bindings::MESH_PBR_PBR_LIGHTS_IBL_SHADOWS_NORMAL_TEX_BINDING);
    if p.handle == 0 {
        p.error = last_error();
        log("blended mesh pipeline creation failed", p.error);
    }
    return p;
}

// === Directional shadow map (M2-T3a/b, R-REN-6) ===================================
//
// The depth-only pass that renders the shadow casters (the entities
// whose MeshRenderer.flags bit0 is set) into the sun's cascaded
// fit-to-view ortho atlas, which the pbr_lights_shadows variant
// samples. The three resources: a color-less render pass
// (render_pass_create_depth, above), a D32_SFLOAT texture
// (texture_create_depth, below) and a framebuffer over the texture's
// view (framebuffer_create_depth, above). The pass itself rides the
// mesh draw path — shadow_depth pipelines are created with
// eng_render_pipeline_mesh's shape (stub material UB + ShadowFrame
// block, engine vertex input, world push), drawn with draw_mesh's
// empty texture/sampler/light lists. M2-T3b: one render pass, one
// clear, and one draw group per cascade tile — set_viewport_scissor
// pins the tile between groups, each group draws with that cascade's
// ShadowFrame bytes (scene::cascade_fit's per-cascade vp/params).

// private: internal binding spec — pipeline creation feeds it.
/// The shadow_depth pass's binding spec: the two uniform buffers
/// (ADR-06's contract — the stub material block, unused, + the pass's
/// ShadowFrame block: shadow_vp + shadow_params, 80 bytes reflected),
/// no textures, no storage buffer. Flat (binding, kind, size) i64
/// triples.
fn shadow_depth_bindings() -> i64[>..] {
    var b: i64[>..] = [];
    b.push(render_bindings::SHADOW_DEPTH_DEFAULT_STUB_UNIFORMS_BINDING);
    b.push(BIND_UNIFORM);
    b.push(render_bindings::SHADOW_DEPTH_DEFAULT_STUB_UNIFORMS_SIZE);
    b.push(render_bindings::SHADOW_DEPTH_DEFAULT_FRAME_UNIFORMS_BINDING);
    b.push(BIND_UNIFORM);
    b.push(render_bindings::SHADOW_DEPTH_DEFAULT_FRAME_UNIFORMS_SIZE);
    return b;
}

/// Create the depth-only shadow pass pipeline (shadow_depth.slang,
/// variant 'default') on a depth-only render pass
/// (render_pass_create_depth). Draws through draw_mesh with: an empty
/// texture/sampler/light list, a 16-byte stub material slice, the
/// ShadowFrame block (20 floats — shadow_vp mat4 + shadow_params quad,
/// the SAME bytes mesh_pipeline_lights_shadows's frame block carries
/// for that cascade from one scene::cascade_fit — one ShadowFrame per
/// cascade draw, the per-tile viewport/scissor via
/// set_viewport_scissor), and the per-node world matrix.
/// normal_binding is -1 (the spec has no texture bindings). Handle 0 on
/// failure: error set + logged.
/// Example:
///     var d = render::init(false, "");
///     var rp_d = render::RenderPass { .. };
///     var p = render::shadow_depth_pipeline(d, rp_d);
fn shadow_depth_pipeline(d: VkDevice&, rp: RenderPass&) -> Pipeline {
    var p = Pipeline { handle: 0, uniform_size: 0, error: [] };
    var b = shadow_depth_bindings();
    p.handle = eng_render_pipeline_mesh(
        d.handle, rp.handle,
        SHADOW_DEPTH_VERTEX_SPV, SHADOW_DEPTH_FRAGMENT_SPV,
        render_bindings::SHADOW_DEPTH_DEFAULT_VERTEX_ENTRY,
        render_bindings::SHADOW_DEPTH_DEFAULT_FRAGMENT_ENTRY,
        b, // (binding, kind, size) i64 triples; C reads len / 3
        render_bindings::SHADOW_DEPTH_DEFAULT_WORLD_PUSH_SIZE,
        1, // engine mesh vertex input
        -1); // no texture bindings — nothing to name a flat-normal on
    if p.handle == 0 {
        p.error = last_error();
        log("shadow depth pipeline creation failed", p.error);
    }
    return p;
}

/// M2-T3a (R-REN-6): the sun's shadow map — a D32_SFLOAT depth texture
/// (single layer, no mips). No staging upload: the depth-only pass's
/// loadOp CLEAR initializes it, so texture_wait is an immediate no-op
/// and the handle wraps in an assets::Texture for the existing
/// wait/destroy helpers (is_cube 0, mip_levels 1). Returns 0 on failure
/// (logged). The texture must outlive the framebuffer built over it
/// (framebuffer_create_depth).
/// Example:
///     var d = render::init(false, "");
///     let map = render::texture_create_depth(d, 2048, 2048);
fn texture_create_depth(d: VkDevice&, width: i32, height: i32) -> u64 {
    let h = eng_render_texture_create_depth(d.handle, width, height);
    if h == 0 {
        log("depth texture creation failed", last_error());
    }
    return h;
}

/// M2-T5 (R-REN-7): an OFFSCREEN COLOR target texture — the post chain's
/// scene target (format = VK_FORMAT_R16G16B16A16_SFLOAT, 97: HDR scene
/// color) or LDR target (format = VK_FORMAT_R8G8B8A8_UNORM, 37: the
/// tonemap pass's linear output). COLOR_ATTACHMENT + SAMPLED usage,
/// sampled-image view, no staging upload (the offscreen pass's loadOp
/// CLEAR initializes it — texture_wait is an immediate no-op). Any other
/// format fails create (logged, returns 0). The texture must outlive the
/// framebuffer built over it (framebuffer_create_offscreen).
/// Example:
///     var d = render::init(false, "");
///     let hdr = render::texture_create_color(d, 256, 256, 97);
fn texture_create_color(d: VkDevice&, width: i32, height: i32,
                        format: i32) -> u64 {
    let h = eng_render_texture_create_color(d.handle, width, height, format);
    if h == 0 {
        log("color texture creation failed", last_error());
    }
    return h;
}

/// Reset the pipeline's per-frame draw-set cursor. Call once per frame,
/// before that frame's draw_mesh calls. A repeat call within the same
/// frame is ignored once the pipeline has drawn, so passes that share a
/// pipeline append to one budget (a frame exceeding it fails the draw
/// with a clear error).
/// Example:
///     var p = render::Pipeline { .. };
///     render::pipeline_new_frame(p);
fn pipeline_new_frame(p: Pipeline&) {
    if p.handle != 0 {
        eng_render_pipeline_new_frame(p.handle);
    }
}

/// One indexed draw of `mesh` through `p` (a mesh_pipeline). Records
/// into the frame command buffer: writes the draw's descriptor set
/// (material + frame uniform blocks, texture views, samplers), binds
/// pipeline + mesh buffers, pushes `world`, vkCmdDrawIndexed.
///   material: exactly MESH_PBR_DEFAULT_MATERIAL_UNIFORMS_SIZE/4 floats
///             (assets.goose's Material mirror fills these).
///   frame:    the pipeline variant's reflected frame block — 48 floats
///             (MESH_PBR_DEFAULT_FRAME_UNIFORMS_SIZE/4: view, proj,
///             light_dir, light_color, cam_pos, fog — std140, vec3s
///             padded to 16) for every variant except
///             pbr_lights_shadows, whose frame block grows the cascade
///             data (132 floats, 528 bytes — shadow_vp[4] +
///             shadow_params[4] + shadow_splits; M2-T3a/b).
///   textures: one handle per texture binding, in mesh_pbr_bindings()'
///             order (mesh_pbr_ibl_bindings() appends the env cube);
///             0 = the pipeline's fallback (identity under glTF
///             multiplication, ADR-06; the cube slot's black 1x1 cube =
///             zero IBL radiance). Nonzero handles must be waited
///             (texture_wait); a cube slot rejects a 2D handle and a
///             2D slot rejects a cubemap (ERR_BAD_ARG).
///   samplers: one handle per sampler binding; 0 = the default sampler.
///   world:    column-major mat4 as MESH_PBR_DEFAULT_WORLD_PUSH_SIZE/4
///             floats (mat.goose convention, matches the shader).
///   lights:   the storage-buffer block (M2-T1, R-REN-5): the per-view
///             light list — scene.goose's light_list_build output,
///             MESH_PBR_PBR_LIGHTS_LIGHT_LIST_SIZE/4 floats. Empty for
///             pipelines without a storage binding (default,
///             pbr_no_normal, pbr_ibl, shadow_depth); ERR_BAD_ARG
///             otherwise (size mismatch).
/// ENG_OK / ERR_BAD_ARG (bad handles, wrong sizes, outside the frame
/// window, draw-set budget exceeded, upload not waited; reason in
/// last_error).
/// Example:
///     var sc = render::Swapchain { .. };
///     var p = render::Pipeline { .. };
///     var mesh = assets::GpuMesh { .. };
///     var mat_floats: f32[>..] = [];
///     var frame_floats: f32[>..] = [];
///     var tex_handles: u64[>..] = [];
///     var samp_handles: u64[>..] = [];
///     var world_floats: f32[>..] = [];
///     render::draw_mesh(sc, p, mesh.handle, mat_floats, frame_floats,
///                       tex_handles, samp_handles, world_floats, []);
fn draw_mesh(sc: Swapchain&, p: Pipeline&, mesh: u64,
             material: const f32[:], frame: const f32[:],
             textures: const u64[:], samplers: const u64[:],
             world: const f32[:], lights: const f32[:]) -> i32 {
    if sc.handle == 0 || p.handle == 0 { return ERR_BAD_ARG; }
    return eng_render_draw_mesh(sc.handle, p.handle, mesh,
                                material, frame, textures, samplers, world,
                                lights);
}

// --- M2-T6 debug draws + frame stats (R-REN-9 partial) ----------------------------

// Mirror of C's EngRenderStats (flat i64 fields, DESIGN §6.3): the
// draw counters every recorded path feeds (mesh draws including the
// debug modes, sky + post draws, the M0 triangle path) since the last
// stats_reset() — the M6 profiler's data source.
struct RenderStats {
    draw_calls: i64, // recorded draw calls
    triangles:  i64, // rasterized triangles (solid draws only — the line modes contribute vertices, not triangles)
    vertices:   i64, // vertices processed (index counts; 24 per bounds box)
}

// M7-T2 (R-NF-2): the device-memory accounting's output (the C side's
// EngRenderMemoryStats, mirrored field-for-field). `bytes` is the
// cumulative device memory allocated since process start — a
// conservative peak bound, not a live total: vkFreeMemory is not
// hooked, and steady-state frames allocate no device memory by design
// (R-REN-11 — the uniform pools, the staging ring and the readback
// targets are all created up front), so a scene whose cumulative
// total fits a budget fits it with room to spare. Device-managed
// swapchain memory is not counted (vkAllocateMemory never sees it).
struct MemoryStats {
    bytes:       i64, // cumulative allocated device bytes
    allocations: i64, // cumulative allocation count
}

// draw_mesh_ex's modes (C's ENG_DRAW_*): the mesh's triangles (==
// draw_mesh), the mesh as wireframe (every triangle's edges as lines),
// the mesh's AABB box (12 line segments over the 8 corners), or the
// mesh's own index list drawn verbatim as line pairs (DRAW_LINES — the
// raw debug_lines primitive M4-T9 landed: upload line-segment geometry,
// each segment one index pair, and draw it with the mesh's world
// transform; physics::debug_draw's wireframes ride it). The debug modes
// rasterize through the pipeline's lazy LINE_LIST twin — the
// material/frame/light blocks and world push apply exactly as in
// draw_mesh (a bounds/line draw usually passes an emissive material so
// the overlay reads as a flat debug color).
const DRAW_SOLID:     i32 = 0;
const DRAW_WIREFRAME: i32 = 1;
const DRAW_BOUNDS:    i32 = 2;
const DRAW_LINES:     i32 = 3;

/// Debug-draw variant of draw_mesh (mode: DRAW_SOLID / DRAW_WIREFRAME
/// / DRAW_BOUNDS / DRAW_LINES). Same checks, same descriptor writes —
/// only the rasterized geometry differs. Counted by stats_get like
/// every draw.
/// Example:
///     var sc = render::Swapchain { .. };
///     var pipe = render::Pipeline { .. };
///     var s = render::default_settings();
///     var mesh: u64 = 0;
///     var mat: f32[>..] = [];
///     var frame: f32[>..] = [];
///     var tex: u64[>..] = [];
///     var samp: u64[>..] = [];
///     var world: f32[>..] = [];
///     var lights: f32[>..] = [];
///     let mode = if s.wireframe { render::DRAW_WIREFRAME } else { render::DRAW_SOLID };
///     render::draw_mesh_ex(sc, pipe, mesh, mode, mat, frame, tex, samp, world, lights);
fn draw_mesh_ex(sc: Swapchain&, p: Pipeline&, mesh: u64, mode: i32,
                material: const f32[:], frame: const f32[:],
                textures: const u64[:], samplers: const u64[:],
                world: const f32[:], lights: const f32[:]) -> i32 {
    if sc.handle == 0 || p.handle == 0 { return ERR_BAD_ARG; }
    return eng_render_draw_mesh_ex(sc.handle, p.handle, mesh, mode,
                                   material, frame, textures, samplers,
                                   world, lights);
}

/// Zero the frame stats counters — M6's profiler resets once per frame,
/// before the frame's draws (a test resets between its measurement
/// windows).
/// Example:
///     render::stats_reset();
fn stats_reset() {
    eng_render_stats_reset();
}

/// Copy the frame stats counters into `out` (draw calls / rasterized
/// triangles / vertices since the last stats_reset(); triangles only
/// count solid draws — the wireframe/bounds modes rasterize lines).
/// Example:
///     var st = render::RenderStats { draw_calls: 0, triangles: 0, vertices: 0 };
///     render::stats_get(st);
fn stats_get(out: RenderStats&) {
    eng_render_stats_get(out);
}

/// M7-T2 (R-NF-2): copy the cumulative device-memory accounting into
/// `out` — `bytes` is every vkAllocateMemory'd byte since process
/// start (the two central helpers + the direct image/depth sites), a
/// conservative peak bound: frees are not tracked, and steady-state
/// frames allocate no device memory by design (R-REN-11), so a scene
/// that fits a VRAM budget by this number fits it with room to spare.
/// Device-managed swapchain memory is not counted (the benchmark
/// records it separately). Never fails; the no-Vulkan build reports
/// zeros.
/// Example:
///     var ms = render::MemoryStats { bytes: 0, allocations: 0 };
///     render::memory_stats(ms);
///     print("vram budget: ", ms.bytes, " bytes in ", ms.allocations, " allocations");
fn memory_stats(out: MemoryStats&) {
    eng_render_memory_stats(out);
}

// === Skybox background pass (M1-T9, R-SKY-1/2) ====================================
//
// The same reflection-driven shape as the mesh path above, specialized
// for skybox.slang: one uniform buffer (the sky block — sky.goose packs
// it) + texture/sampler pairs, no vertex input, no push constants, and
// depth test + write pinned OFF in the C pipeline (the sky is the
// background, drawn first; the depth buffer survives it). The sky
// Environment itself (texture, rotation, intensity) lives in sky.goose;
// this module only knows the GPU side.

// private: internal binding spec — pipeline creation feeds it.
/// The skybox binding spec, built from the reflected tables: the sky
/// uniform buffer, then the texture/sampler pairs in binding order
/// (draw_sky pairs the handle lists with these in order — equirect
/// first, cubemap second). The cubemap slot is BIND_TEXTURE_CUBE
/// (M1-T10): draws validate cube/2D handle kinds, and an unbound slot
/// samples the pipeline's 1x1 white cube fallback (the sky path's
/// blank canvas, same role as its 2D white fallback). Flat
/// (binding, kind, size) i64 triples — the C API takes the flat form
/// because Goose structs are packed, not C structs.
fn skybox_bindings() -> i64[>..] {
    var b: i64[>..] = [];
    b.push(render_bindings::SKYBOX_DEFAULT_SKY_UNIFORMS_BINDING);
    b.push(BIND_UNIFORM);
    b.push(render_bindings::SKYBOX_DEFAULT_SKY_UNIFORMS_SIZE);
    b.push(render_bindings::SKYBOX_DEFAULT_ENV_TEX_BINDING);
    b.push(BIND_TEXTURE);
    b.push(0);
    b.push(render_bindings::SKYBOX_DEFAULT_ENV_SAMP_BINDING);
    b.push(BIND_SAMPLER);
    b.push(0);
    b.push(render_bindings::SKYBOX_DEFAULT_ENV_CUBE_BINDING);
    b.push(BIND_TEXTURE_CUBE);
    b.push(0);
    b.push(render_bindings::SKYBOX_DEFAULT_ENV_CUBE_SAMP_BINDING);
    b.push(BIND_SAMPLER);
    b.push(0);
    return b;
}

/// Create the skybox pipeline (skybox pass, variant 'default'): the
/// embedded SPIR-V above + the reflected binding tables. The pipeline
/// owns its fallbacks (white 1x1 + default linear clamp sampler,
/// ADR-06): draw_sky's handle 0 in a texture/sampler slot binds them.
/// handle == 0 on failure: error set + logged.
/// Example:
///     var d = render::init(false, "");
///     var rp = render::RenderPass { .. };
///     var p = render::sky_pipeline(d, rp);
fn sky_pipeline(d: VkDevice&, rp: RenderPass&) -> Pipeline {
    var p = Pipeline { handle: 0, uniform_size: 0, error: [] };
    var b = skybox_bindings();
    p.handle = eng_render_pipeline_sky(
        d.handle, rp.handle, SKYBOX_VERTEX_SPV, SKYBOX_FRAGMENT_SPV,
        render_bindings::SKYBOX_DEFAULT_VERTEX_ENTRY,
        render_bindings::SKYBOX_DEFAULT_FRAGMENT_ENTRY,
        b); // (binding, kind, size) i64 triples; C reads len / 3
    if p.handle == 0 {
        p.error = last_error();
        log("sky pipeline creation failed", p.error);
    }
    return p;
}

/// One full-screen sky draw through `p` (a sky_pipeline). Records into
/// the frame command buffer: writes the frame slot's sky block, updates
/// the slot's descriptor set, binds pipeline + set, vkCmdDraw(3). Draw
/// the sky FIRST in the frame (background: depth test + write are off,
/// so geometry drawn after it covers whatever it painted).
///   frame:    exactly SKYBOX_DEFAULT_SKY_UNIFORMS_SIZE/4 floats
///             (sky.goose's sky_frame() fills these).
///   textures: one handle per texture binding, in skybox_bindings()'
///             order (equirect, cubemap); 0 = the pipeline fallback
///             (white; the cube slot's is a white 1x1 cube). Nonzero
///             handles must be waited (texture_wait); a cube slot
///             rejects a 2D handle and vice versa (ERR_BAD_ARG).
///   samplers: one handle per sampler binding; 0 = the default sampler.
/// ENG_OK / ERR_BAD_ARG (bad handles, wrong sizes, outside the frame
/// window, upload not waited; reason in last_error).
/// Example:
///     var sc = render::Swapchain { .. };
///     var sky_p = render::Pipeline { .. };
///     var sky_frame_floats: f32[>..] = [];
///     var tex_handles: u64[>..] = [];
///     var samp_handles: u64[>..] = [];
///     render::draw_sky(sc, sky_p, sky_frame_floats, tex_handles,
///                      samp_handles);
fn draw_sky(sc: Swapchain&, p: Pipeline&, frame: const f32[:],
            textures: const u64[:], samplers: const u64[:]) -> i32 {
    if sc.handle == 0 || p.handle == 0 { return ERR_BAD_ARG; }
    return eng_render_draw_sky(sc.handle, p.handle, frame, textures, samplers);
}

// === HDR post chain (M2-T5, R-REN-7) ==========================================
//
// The tonemap + FXAA passes of DESIGN §8.1's chain (scene -> RGBA16F
// offscreen -> tonemap -> RGBA8 LDR -> FXAA -> present). Both passes are
// full-screen single-primitive draws with one uniform block + one
// texture/sampler pair and no depth — exactly the shape eng_render_
// pipeline_sky / eng_render_draw_sky build and record (the C names stay
// sky-shaped; the pipeline record's is_sky flag routes bind/draw
// validation — see eng_render.h). The resources around them (offscreen
// passes/targets/barriers) are the render_pass_create_offscreen /
// texture_create_color / framebuffer_create_offscreen /
// barrier_color_read family above.

// private: internal binding spec — pipeline creation feeds it.
/// The tonemap pass's binding spec, built from the reflected tables: the
/// post uniform block (exposure + curve, 16 bytes), then the HDR
/// texture/sampler pair in binding order (the scene's RGBA16F target).
/// Flat (binding, kind, size) i64 triples — the same form skybox_bindings
/// uses; eng_render_pipeline_sky reads len / 3.
fn post_tonemap_bindings() -> i64[>..] {
    var b: i64[>..] = [];
    b.push(render_bindings::POST_TONEMAP_DEFAULT_POST_UNIFORMS_BINDING);
    b.push(BIND_UNIFORM);
    b.push(render_bindings::POST_TONEMAP_DEFAULT_POST_UNIFORMS_SIZE);
    b.push(render_bindings::POST_TONEMAP_DEFAULT_HDR_TEX_BINDING);
    b.push(BIND_TEXTURE);
    b.push(0);
    b.push(render_bindings::POST_TONEMAP_DEFAULT_HDR_SAMP_BINDING);
    b.push(BIND_SAMPLER);
    b.push(0);
    return b;
}

// private: internal binding spec — pipeline creation feeds it.
/// The FXAA pass's binding spec: the post uniform block (enabled /
/// threshold / span_max / inv_res, 32 bytes), then the source
/// texture/sampler pair (the tonemap pass's LDR target).
fn post_fxaa_bindings() -> i64[>..] {
    var b: i64[>..] = [];
    b.push(render_bindings::POST_FXAA_DEFAULT_POST_UNIFORMS_BINDING);
    b.push(BIND_UNIFORM);
    b.push(render_bindings::POST_FXAA_DEFAULT_POST_UNIFORMS_SIZE);
    b.push(render_bindings::POST_FXAA_DEFAULT_SRC_TEX_BINDING);
    b.push(BIND_TEXTURE);
    b.push(0);
    b.push(render_bindings::POST_FXAA_DEFAULT_SRC_SAMP_BINDING);
    b.push(BIND_SAMPLER);
    b.push(0);
    return b;
}

/// The tonemap pass's pipeline (shaders/passes/post_tonemap.slang,
/// variant 'default'): created against the OFFSCREEN LDR pass
/// (render_pass_create_offscreen(d, 37, 0) — its color format becomes
/// the pipeline's attachment format). Full-screen triangle, depth off,
/// one UBO + one texture/sampler pair. handle == 0 on failure: error set
/// + logged.
/// Example:
///     var d = render::init(false, "");
///     var rp_ldr = render::RenderPass { .. };
///     var p = render::post_tonemap_pipeline(d, rp_ldr);
fn post_tonemap_pipeline(d: VkDevice&, rp: RenderPass&) -> Pipeline {
    var p = Pipeline { handle: 0, uniform_size: 0, error: [] };
    var b = post_tonemap_bindings();
    p.handle = eng_render_pipeline_sky(
        d.handle, rp.handle, POST_TONEMAP_VERTEX_SPV,
        POST_TONEMAP_FRAGMENT_SPV,
        render_bindings::POST_TONEMAP_DEFAULT_VERTEX_ENTRY,
        render_bindings::POST_TONEMAP_DEFAULT_FRAGMENT_ENTRY,
        b);
    if p.handle == 0 {
        p.error = last_error();
        log("post tonemap pipeline creation failed", p.error);
    }
    return p;
}

/// The FXAA pass's pipeline (shaders/passes/post_fxaa.slang, variant
/// 'default'): created against the PRESENT pass (render_pass_create —
/// the swapchain's format). Same shape as post_tonemap_pipeline.
/// Example:
///     var d = render::init(false, "");
///     var rp_present = render::RenderPass { .. };
///     var p = render::post_fxaa_pipeline(d, rp_present);
fn post_fxaa_pipeline(d: VkDevice&, rp: RenderPass&) -> Pipeline {
    var p = Pipeline { handle: 0, uniform_size: 0, error: [] };
    var b = post_fxaa_bindings();
    p.handle = eng_render_pipeline_sky(
        d.handle, rp.handle, POST_FXAA_VERTEX_SPV, POST_FXAA_FRAGMENT_SPV,
        render_bindings::POST_FXAA_DEFAULT_VERTEX_ENTRY,
        render_bindings::POST_FXAA_DEFAULT_FRAGMENT_ENTRY,
        b);
    if p.handle == 0 {
        p.error = last_error();
        log("post FXAA pipeline creation failed", p.error);
    }
    return p;
}

/// One full-screen post draw through a post pipeline (the tonemap or
/// FXAA pipeline above — same shape as draw_sky, so it rides
/// eng_render_draw_sky). Records into the frame command buffer: writes
/// the frame slot's post block, updates the slot's descriptor set, binds
/// pipeline + set, vkCmdDraw(3).
///   frame:    exactly the pass's reflected POST_*_UNIFORMS_SIZE/4
///             floats (tonemap: exposure @0, curve @4; FXAA: enabled
///             @0, threshold @4, span_max @8, inv_res @16..17).
///   textures: one handle per texture binding (the pass's source
///             target); must be waited (texture_wait) when nonzero —
///             offscreen targets never upload, so they need no wait.
///   samplers: one handle per sampler binding (the post chain's
///             linear+clamp sampler); 0 = the pipeline's default.
/// ENG_OK / ERR_BAD_ARG (bad handles, wrong sizes, outside the frame
/// window; reason in last_error).
/// Example:
///     var sc = render::Swapchain { .. };
///     var p = render::Pipeline { .. };
///     var post_frame_floats: f32[>..] = [];
///     var tex_handles: u64[>..] = [];
///     var samp_handles: u64[>..] = [];
///     render::draw_post(sc, p, post_frame_floats, tex_handles,
///                       samp_handles);
fn draw_post(sc: Swapchain&, p: Pipeline&, frame: const f32[:],
             textures: const u64[:], samplers: const u64[:]) -> i32 {
    if sc.handle == 0 || p.handle == 0 { return ERR_BAD_ARG; }
    return eng_render_draw_sky(sc.handle, p.handle, frame, textures, samplers);
}

// === Render settings & debug cvars (M2-T6, R-REN-9 partial) =======================
//
// The renderer's config-driven settings layer: one Settings struct the
// game loads from a config file's "render" section + CLI overrides —
// the SAME config.json engine.goose's load_config_file reads (that
// module knows nothing about render settings and ignores the section;
// the game passes the same path to both) — then wires the values into
// its per-frame calls:
//   * shadow_map_size / shadow_cascades / shadow_const_bias /
//     shadow_slope_scale  -> scene::shadow_fit / cascade_fit arguments
//   * light_budget         -> scene::light_list_build's budget
//   * fxaa / fxaa_threshold-> fxaa_frame's FXAA uniform block
//   * wireframe / bounds   -> draw_mesh_ex's mode (the debug draws)
//   * exposure             -> the tonemap pass's mode (0 = fixed, v1;
//     1 = adaptive is the v1.1 follow-up the plan parks it under —
//     accepted and round-tripped, no behavior change until then)
// The draw counters (stats_reset/stats_get above) always collect — no
// cvar gates them (the M6 profiler reads them per frame).
//
// settings_set/get are the runtime cvar layer M6's console will drive;
// settings_load_file/settings_apply_args are the persistent layers.
// Names are the canonical snake_case (the JSON keys); the CLI accepts
// kebab-case too (--shadow-map-size) plus bare toggles for the bools
// (--wireframe).

struct Settings {
    shadow_map_size:    i64,  // one cascade's shadow map tile edge (px)
    shadow_cascades:    i64,  // cascade count (1..4; 4 = the 2x2 atlas)
    shadow_const_bias:  f64,  // constant depth bias (world meters)
    shadow_slope_scale: f64,  // slope-scaled bias multiplier
    light_budget:       i64,  // punctual lights kept per view (<= 8, the shader's PBR_LIGHT_BUDGET)
    fxaa:               bool, // the FXAA post pass on/off
    fxaa_threshold:     f64,  // luma-contrast edge threshold (absolute, linear LDR; 0 AA's everything)
    exposure:           i64,  // 0 = fixed (v1); 1 = adaptive (v1.1 — accepted, no-op until then)
    wireframe:          bool, // debug: draw meshes as wireframe (draw_mesh_ex mode 1)
    bounds:             bool, // debug: draw each mesh's AABB box (mode 2, additive)
}

/// The defaults — the values the M2 tests pin (140's cascade tile +
/// biases, 144's FXAA threshold, the shader permutation's light
/// budget). A config file or CLI override replaces them key by key.
/// Example:
///     let s = render::default_settings();
fn default_settings() -> Settings {
    return Settings {
        shadow_map_size:   1024, shadow_cascades: 4,
        shadow_const_bias: 0.03, shadow_slope_scale: 0.06,
        light_budget:      8, fxaa: true, fxaa_threshold: 0.05,
        exposure:          0, wireframe: false, bounds: false,
    };
}

/// Set one cvar by name (the runtime layer; M6's console drives this).
/// Every cvar takes an f64 — the bools 0.0/1.0. Out-of-range values are
/// REJECTED (ERR_BAD_ARG, the setting unchanged): shadow_map_size
/// 1..16384, shadow_cascades 1..4, light_budget 0..8 (the shader
/// permutation's PBR_LIGHT_BUDGET cap), exposure 0..1, the bias/threshold
/// floats >= 0, the bools 0.0 or 1.0; the integer cvars reject
/// non-integer values. Unknown name: ERR_BAD_ARG.
/// Example:
///     var s = render::default_settings();
///     let ok = render::settings_set(s, "fxaa_threshold", 0.1) == 0;
fn settings_set(s: Settings&, name: const u8[:], value: f64) -> i32 {
    if name == "shadow_map_size" {
        let iv = value as i64;
        if iv != value || iv < 1 || iv > 16384 { return ERR_BAD_ARG; }
        s.shadow_map_size = iv;
        return 0;
    }
    if name == "shadow_cascades" {
        let iv = value as i64;
        if iv != value || iv < 1 || iv > 4 { return ERR_BAD_ARG; }
        s.shadow_cascades = iv;
        return 0;
    }
    if name == "shadow_const_bias" {
        if value < 0.0 { return ERR_BAD_ARG; }
        s.shadow_const_bias = value;
        return 0;
    }
    if name == "shadow_slope_scale" {
        if value < 0.0 { return ERR_BAD_ARG; }
        s.shadow_slope_scale = value;
        return 0;
    }
    if name == "light_budget" {
        let iv = value as i64;
        if iv != value || iv < 0 || iv > 8 { return ERR_BAD_ARG; }
        s.light_budget = iv;
        return 0;
    }
    if name == "fxaa" {
        if value != 0.0 && value != 1.0 { return ERR_BAD_ARG; }
        s.fxaa = value == 1.0;
        return 0;
    }
    if name == "fxaa_threshold" {
        if value < 0.0 { return ERR_BAD_ARG; }
        s.fxaa_threshold = value;
        return 0;
    }
    if name == "exposure" {
        let iv = value as i64;
        if iv != value || iv < 0 || iv > 1 { return ERR_BAD_ARG; }
        s.exposure = iv;
        return 0;
    }
    if name == "wireframe" {
        if value != 0.0 && value != 1.0 { return ERR_BAD_ARG; }
        s.wireframe = value == 1.0;
        return 0;
    }
    if name == "bounds" {
        if value != 0.0 && value != 1.0 { return ERR_BAD_ARG; }
        s.bounds = value == 1.0;
        return 0;
    }
    return ERR_BAD_ARG; // unknown cvar
}

/// Read one cvar by name into `out` (every cvar reads back as f64 —
/// the bools 0.0/1.0). ENG_OK / ERR_BAD_ARG (unknown name).
/// Example:
///     var s = render::default_settings();
///     var v = 0.0;
///     let ok = render::settings_get(s, "shadow_map_size", v) == 0;
fn settings_get(s: Settings&, name: const u8[:], out: f64&) -> i32 {
    if name == "shadow_map_size" { out = s.shadow_map_size; return 0; }
    if name == "shadow_cascades" { out = s.shadow_cascades; return 0; }
    if name == "shadow_const_bias" { out = s.shadow_const_bias; return 0; }
    if name == "shadow_slope_scale" { out = s.shadow_slope_scale; return 0; }
    if name == "light_budget" { out = s.light_budget; return 0; }
    if name == "fxaa" { out = if s.fxaa { 1.0 } else { 0.0 }; return 0; }
    if name == "fxaa_threshold" { out = s.fxaa_threshold; return 0; }
    if name == "exposure" { out = s.exposure; return 0; }
    if name == "wireframe" { out = if s.wireframe { 1.0 } else { 0.0 }; return 0; }
    if name == "bounds" { out = if s.bounds { 1.0 } else { 0.0 }; return 0; }
    return ERR_BAD_ARG; // unknown cvar
}

// private: the "render" section's per-key applier — settings_load's
// JSON walk routes every key through it.
// One "render" section key: a JSON true/false applies to the bool
// cvars, a number to every cvar; a missing key or a value settings_set
// rejects leaves the setting alone (a partially-applied section beats a
// hard failure for a debug knob).
fn settings_load_key(s: Settings&, sec: json::Node?, key: const u8[:]) {
    let n = json::member(sec, key);
    let b, bok = json::as_bool(n);
    if bok {
        settings_set(s, key, if b { 1.0 } else { 0.0 });
        return;
    }
    let f, fok = json::as_f64(n);
    if fok { settings_set(s, key, f); }
}

/// Load the config file's "render" section (the same JSON
/// engine.goose's load_config_file parses — its unknown-key tolerance
/// covers this section, and this module ignores the window/app keys).
/// Missing file or unparsable JSON: false, the settings keep their
/// current values (the caller's defaults or prior overrides). A file
/// without a "render" section: true (nothing to apply). Per-key
/// failures are skipped, not fatal (settings_load_key).
/// Example:
///     var s = render::default_settings();
///     guard render::settings_load_file(s, "config.json") else { return; }
fn settings_load_file(s: Settings&, path: const u8[:]) -> bool {
    var text: u8[>..] = [];
    if !read_file(path, text) { return false; }
    var doc:     json::Node[>..] = [];
    var decoded: u8[>..]         = [];
    let root, err = json::parse(text, doc, decoded);
    guard root else { return false; }
    let rs = json::member(root, "render");
    settings_load_key(s, rs, "shadow_map_size");
    settings_load_key(s, rs, "shadow_cascades");
    settings_load_key(s, rs, "shadow_const_bias");
    settings_load_key(s, rs, "shadow_slope_scale");
    settings_load_key(s, rs, "light_budget");
    settings_load_key(s, rs, "fxaa");
    settings_load_key(s, rs, "fxaa_threshold");
    settings_load_key(s, rs, "exposure");
    settings_load_key(s, rs, "wireframe");
    settings_load_key(s, rs, "bounds");
    return true;
}

/// Apply CLI overrides — the --key=value form engine.goose's
/// config_apply_args uses (kebab-case and snake_case keys both work;
/// the bare --fxaa/--wireframe/--bounds toggles set the bools true).
/// Unknown keys and unparsable values are ignored (the engine layer's
/// config_apply_arg is silent about unknown keys too — the game may
/// hand the full argv to both). Returns the count applied.
/// Example:
///     var s = render::default_settings();
///     let n = render::settings_apply_args(s, ["--fxaa_threshold=0.1"]);
fn settings_apply_args(s: Settings&, args: const (const u8[:])[:]) -> i64 {
    var n: i64 = 0;
    var i = 1; // args[0] is the program name (config_apply_args' convention)
    while i < args.len {
        n = n + settings_apply_arg(s, args[i]);
        i = i + 1;
    }
    return n;
}

// private: settings_apply_args' per-argument parser (--key=value onto
// the canonical cvar name).
fn settings_apply_arg(s: Settings&, arg: const u8[:]) -> i64 {
    if !starts_with(arg, "--") { return 0; } // positional: ignored here
    let body = arg[2..];
    let eq = find(body, "=");
    if eq >= 0 {
        var keybuf: u8[>..] = [];
        cvar_normalize(body[..eq], keybuf);
        let val, ok = parse_flt(body[eq + 1..]);
        if !ok { return 0; }
        return if settings_set(s, keybuf, val) == 0 { 1 } else { 0 };
    }
    // Bare toggles: the bool cvars only.
    var namebuf: u8[>..] = [];
    cvar_normalize(body, namebuf);
    if namebuf == "fxaa" || namebuf == "wireframe" || namebuf == "bounds" {
        return if settings_set(s, namebuf, 1.0) == 0 { 1 } else { 0 };
    }
    return 0;
}

// private: settings_apply_arg's kebab->snake key canonicalizer.
// The CLI's kebab-case onto the canonical snake_case cvar name
// (--shadow-map-size -> shadow_map_size; names carry no '-', so the
// mapping is the identity for already-snake keys). Caller-owned buffer
// (the json_escape pattern — a growable array can't outlive its
// function as a slice).
fn cvar_normalize(key: const u8[:], out: u8[>..]&) {
    var i = 0;
    while i < key.len {
        out.push(if key[i] == '-' { '_' } else { key[i] });
        i = i + 1;
    }
}

/// The FXAA pass's 8-float uniform block from the settings + the
/// viewport extent — the block post_fxaa.slang reflects (enabled @0,
/// threshold @4, span_max @8, _pad @12..15, inv_res @16..17, _pad
/// @24..31 — 32 bytes), i.e. exactly what draw_post's `frame` argument
/// wants. span_max is the console preset's 8 texels (not a cvar in v1);
/// enabled rides the fxaa cvar, threshold the fxaa_threshold one (the
/// shader defers its default to this layer — no hidden floor).
/// Example:
///     var s = render::default_settings();
///     var W: u32 = 1280;
///     var H: u32 = 720;
///     var fframe = render::fxaa_frame(s, W as i32, H as i32);
fn fxaa_frame(s: const Settings&, w: i32, h: i32) -> f32[8] {
    let en = if s.fxaa { 1.0 } else { 0.0 };
    return [en as f32, s.fxaa_threshold as f32, 8.0, 0.0,
            1.0 / w, 1.0 / h, 0.0, 0.0];
}

/// Framebuffer over swapchain image `image_index` at the swapchain's current
/// extent. handle == 0 on failure: error set + logged.
/// Example:
///     var d = render::init(false, "");
///     var rp = render::RenderPass { .. };
///     var sc = render::Swapchain { .. };
///     var idx: i32 = 0;
///     var fb = render::framebuffer_create(d, rp, sc, idx);
fn framebuffer_create(d: VkDevice&, rp: RenderPass&, sc: Swapchain&, image_index: i32) -> Framebuffer {
    var fb = Framebuffer { handle: 0, error: [] };
    fb.handle = eng_render_framebuffer_create(d.handle, rp.handle, sc.handle,
                                              image_index, sc.width, sc.height);
    if fb.handle == 0 {
        fb.error = last_error();
        log("framebuffer creation failed", fb.error);
    }
    return fb;
}

/// M2-T3a (R-REN-6): a framebuffer over a depth texture's own view (the
/// shadow-map pass renders into texture_create_depth's image instead of
/// a swapchain image). `rp` must be a depth-only pass
/// (render_pass_create_depth); the framebuffer owns NOTHING — the
/// attachment view belongs to the texture, so destroy the texture AFTER
/// the framebuffer. handle == 0 on failure: error set + logged.
/// Example:
///     var d = render::init(false, "");
///     var rp_d = render::RenderPass { .. };
///     var depth_tex: u64 = 0;
///     var fb = render::framebuffer_create_depth(d, rp_d, depth_tex, 2048, 2048);
fn framebuffer_create_depth(d: VkDevice&, rp: RenderPass&, texture: u64,
                            width: i32, height: i32) -> Framebuffer {
    var fb = Framebuffer { handle: 0, error: [] };
    fb.handle = eng_render_framebuffer_create_depth(d.handle, rp.handle,
                                                    texture, width, height);
    if fb.handle == 0 {
        fb.error = last_error();
        log("depth framebuffer creation failed", fb.error);
    }
    return fb;
}

/// M2-T5 (R-REN-7): a framebuffer over OFFSCREEN texture views — the
/// post chain's scene target (color_texture = a texture_create_color
/// RGBA16F handle + depth_texture = a texture_create_depth handle) or
/// LDR target (color only; depth_texture = 0). `rp` must be an
/// offscreen pass (render_pass_create_offscreen) and the texture formats
/// must match its attachments. Like framebuffer_create_depth the
/// framebuffer owns NOTHING — the views belong to the textures, so
/// destroy the textures AFTER the framebuffer. handle == 0 on failure:
/// error set + logged.
/// Example:
///     var d = render::init(false, "");
///     var rp = render::RenderPass { .. };
///     var hdr: u64 = 0;
///     var depth: u64 = 0;
///     var fb = render::framebuffer_create_offscreen(d, rp, hdr, depth, 256, 256);
fn framebuffer_create_offscreen(d: VkDevice&, rp: RenderPass&,
                                color_texture: u64, depth_texture: u64,
                                width: i32, height: i32) -> Framebuffer {
    var fb = Framebuffer { handle: 0, error: [] };
    fb.handle = eng_render_framebuffer_create_offscreen(d.handle, rp.handle,
                                                        color_texture,
                                                        depth_texture,
                                                        width, height);
    if fb.handle == 0 {
        fb.error = last_error();
        log("offscreen framebuffer creation failed", fb.error);
    }
    return fb;
}

/// Destroy a framebuffer; destroying twice is safe.
/// Example:
///     var fb = render::Framebuffer { .. };
///     render::framebuffer_destroy(fb);
fn framebuffer_destroy(fb: Framebuffer&) {
    if fb.handle != 0 {
        eng_render_framebuffer_destroy(fb.handle);
        fb.handle = 0;
    }
}

// === Dear ImGui overlay pass (M6-T1, R-EDIT-14, ADR-09) ========================
//
// The editor's ImGui draw data rides the engine's frame graph: the
// imgui.goose shim exports each draw command's vertex/index payload
// (eng_imgui_draw_cmd_*), the font atlas uploads through
// assets::texture_create, and imgui_draw records one command after
// transparents (R-REN-12). The pipeline shape (no uniforms, one
// texture+sampler pair, ImGui's 20-byte draw vertex, the pixel->NDC
// push constant, depth off, SRC_ALPHA blend) is eng_render.h's
// imgui section; the shader is shaders/passes/imgui.slang.

/// Create the Dear ImGui overlay pipeline (the imgui pass). The
/// pipeline owns its per-frames-in-flight vertex/index buffers (they
/// grow on demand) + one font-atlas descriptor set per slot — no
/// fallbacks: every draw needs a waited texture + sampler handle
/// (the Goose side owns the atlas lifecycle: imgui::font_atlas_* ->
/// assets::texture_create -> texture_wait). Handle 0 on failure:
/// error set + logged. Destroy with imgui_pipeline_destroy after
/// wait_idle (the engine's pipeline-destroy contract).
/// Example:
///     var d = render::init(false, "");
///     var rp = render::RenderPass { .. };
///     var p = render::imgui_pipeline(d, rp);
fn imgui_pipeline(d: VkDevice&, rp: RenderPass&) -> Pipeline {
    var p = Pipeline { handle: 0, uniform_size: 0, error: [] };
    p.handle = eng_render_imgui_pipeline_create(
        d.handle, rp.handle, IMGUI_VERTEX_SPV, IMGUI_FRAGMENT_SPV);
    if p.handle == 0 {
        p.error = last_error();
        log("imgui pipeline creation failed", p.error);
    }
    return p;
}

/// Destroy an ImGui overlay pipeline; destroying twice is safe. (The
/// generic pipeline_destroy targets the mesh/triangle table — this one
/// targets the imgui table, eng_render.h's separate handle space.)
/// Example:
///     var p = render::Pipeline { .. };
///     render::imgui_pipeline_destroy(p);
fn imgui_pipeline_destroy(p: Pipeline&) {
    if p.handle != 0 {
        eng_render_imgui_pipeline_destroy(p.handle);
        p.handle = 0;
    }
}

/// Record one ImGui draw command (eng_imgui_draw_cmd_*'s export):
/// verts = the command's payload (20-byte ImGui draw vertices,
/// screen-space pixels, y down), indices = u16 indices drawn verbatim
/// against the copied vertex buffer, texture/sampler = the font atlas
/// + its sampler (both nonzero + waited — no fallbacks), clip = the
/// command's clip rect in framebuffer pixels (w/h <= 0 skips the draw
/// — a fully culled command), vp = the framebuffer's pixel dimensions
/// (the pixel->NDC push constant). Records into the frame command
/// buffer (invalid outside the begin_frame/end_frame window).
/// Example:
///     var sc = render::Swapchain { .. };
///     var pipe = render::Pipeline { .. };
///     var cmd_verts: u8[>..] = [];
///     var cmd_idxs: u8[>..] = [];
///     var atlas_tex: u64 = 0;
///     var atlas_samp: u64 = 0;
///     var cx: i32 = 0;
///     var cy: i32 = 0;
///     var cw: i32 = 0;
///     var ch: i32 = 0;
///     var fb_w: i32 = 0;
///     var fb_h: i32 = 0;
///     render::imgui_draw(sc, pipe, cmd_verts, cmd_idxs, atlas_tex, atlas_samp,
///                        cx, cy, cw, ch, fb_w, fb_h);
fn imgui_draw(sc: Swapchain&, p: Pipeline&, verts: const u8[:],
              indices: const u8[:], texture: u64, sampler: u64,
              clip_x:  i32, clip_y: i32, clip_w: i32, clip_h: i32,
              vp_w: i32, vp_h: i32) -> i32 {
    if sc.handle == 0 || p.handle == 0 { return ERR_BAD_ARG; }
    // Avoid six adjacent i32 stack arguments: Darwin arm64 packs them
    // differently from the Goose runtime's machine-word slots.
    var rects: i64[6] = [clip_x, clip_y, clip_w, clip_h, vp_w, vp_h];
    return eng_render_imgui_draw_rects(sc.handle, p.handle, verts, indices,
                                       texture, sampler, rects[..]);
}

// --- Frame recording -------------------------------------------------------
//
// Recorded into the swapchain's frame command buffer between
// begin_frame/end_frame; every call returns ERR_BAD_ARG outside that
// window or on a bad handle (detail in last_error). The frame command
// buffer itself is ended + submitted by end_frame().

/// Begin the frame's render pass on `fb`: clear the color attachment to
/// (clear_r, clear_g, clear_b, clear_a) and set the dynamic viewport +
/// scissor to (x, y, width, height).
/// Example:
///     var sc = render::Swapchain { .. };
///     var rp = render::RenderPass { .. };
///     var fb = render::Framebuffer { .. };
///     var w: u32 = 1280;
///     var h: u32 = 720;
///     render::begin_pass(sc, rp, fb, 0, 0, w, h, 0.05, 0.05, 0.15, 1.0);
fn begin_pass(sc: Swapchain&, rp: RenderPass&, fb: Framebuffer&,
              x: i32, y: i32, width: u32, height: u32,
              clear_r: f32, clear_g: f32, clear_b: f32, clear_a: f32) -> i32 {
    if sc.handle == 0 { return ERR_BAD_ARG; }
    return eng_render_begin_pass(sc.handle, rp.handle, fb.handle,
                                 x, y, width, height,
                                 clear_r, clear_g, clear_b, clear_a);
}

/// M2-T3b (R-REN-6): re-pin the dynamic viewport + scissor to one
/// rectangle of the current framebuffer — the shadow atlas's cascade
/// tiles switch between draw groups inside one render pass (begin_pass
/// pins the full extent; this overrides per tile). 0 = ok, ERR_BAD_ARG
/// otherwise (error set; not logged — callers check the code).
/// Example:
///     var sc = render::Swapchain { .. };
///     render::set_viewport_scissor(sc, 1024, 0, 1024, 1024);
fn set_viewport_scissor(sc: Swapchain&, x: i32, y: i32, width: u32,
                        height: u32) -> i32 {
    if sc.handle == 0 { return ERR_BAD_ARG; }
    return eng_render_set_viewport_scissor(sc.handle, x, y, width, height);
}

/// Bind a pipeline (and its descriptor set, when it has one).
/// Example:
///     var sc = render::Swapchain { .. };
///     var p = render::Pipeline { .. };
///     render::bind_pipeline(sc, p);
fn bind_pipeline(sc: Swapchain&, p: Pipeline&) -> i32 {
    if sc.handle == 0 { return ERR_BAD_ARG; }
    return eng_render_bind_pipeline(sc.handle, p.handle);
}

/// Copy uniform data into the pipeline's set-0/binding-0 buffer; `data.len`
/// is in floats (the triangle pass wants exactly 4 — one vec4 color at
/// offset 0; see triangle_uniforms + the render_bindings tables). Returns
/// the number of floats copied; a short copy sets last_error.
/// Example:
///     var sc = render::Swapchain { .. };
///     var p = render::Pipeline { .. };
///     render::bind_uniform(sc, p, render::triangle_uniforms(1, 0, 0, 1));
fn bind_uniform(sc: Swapchain&, p: Pipeline&, data: const f32[:]) -> i64 {
    if sc.handle == 0 { return ERR_BAD_ARG; } // i32 widens to i64 implicitly
    return eng_render_bind_uniform(sc.handle, p.handle, data);
}

/// Draw `vertex_count` vertices (no vertex input: SV_VertexID-style passes;
/// one instance). The triangle pass draws 3.
/// Example:
///     var sc = render::Swapchain { .. };
///     render::draw(sc, 3);
fn draw(sc: Swapchain&, vertex_count: i32) -> i32 {
    if sc.handle == 0 { return ERR_BAD_ARG; }
    return eng_render_draw(sc.handle, vertex_count);
}

/// End the render pass begun by begin_pass() (the frame command buffer is
/// ended + submitted by eng_vk's end_frame, not here).
/// Example:
///     var sc = render::Swapchain { .. };
///     render::end_pass(sc);
fn end_pass(sc: Swapchain&) -> i32 {
    if sc.handle == 0 { return ERR_BAD_ARG; }
    return eng_render_end_pass(sc.handle);
}

/// M2-T3a (R-REN-6): record the shadow map's write -> read barrier on
/// the frame command buffer — everything recorded before it (the
/// depth-only shadow pass) becomes visible to the fragment shader stage
/// of everything after (the pass that samples the map). No layout
/// transition: the depth pass's finalLayout already left the attachment
/// SHADER_READ_ONLY_OPTIMAL. `texture` is texture_create_depth's handle.
/// Call between begin_frame/end_frame, after the depth pass's end_pass
/// and before the sampling pass begins. 0 = ok, ERR_BAD_ARG otherwise
/// (error set; not logged — callers check the code).
/// Example:
///     var sc = render::Swapchain { .. };
///     var map: u64 = 0;
///     render::barrier_depth_read(sc, map);
fn barrier_depth_read(sc: Swapchain&, texture: u64) -> i32 {
    if sc.handle == 0 { return ERR_BAD_ARG; }
    return eng_render_barrier_depth_read(sc.handle, texture);
}

/// M2-T5 (R-REN-7): the post chain's color-target write -> read barrier
/// — barrier_depth_read's shape verbatim (pure execution/memory
/// visibility, no layout transition: the offscreen pass's finalLayout
/// already left the attachment SHADER_READ_ONLY_OPTIMAL), COLOR aspect,
/// for texture_create_color handles (the scene's HDR target before the
/// tonemap pass samples it; the LDR target before the FXAA pass). Call
/// between begin_frame/end_frame, after the writing pass's end_pass and
/// before the sampling pass begins. 0 = ok, ERR_BAD_ARG otherwise
/// (error set; not logged — callers check the code).
/// Example:
///     var sc = render::Swapchain { .. };
///     var hdr: u64 = 0;
///     render::barrier_color_read(sc, hdr);
fn barrier_color_read(sc: Swapchain&, texture: u64) -> i32 {
    if sc.handle == 0 { return ERR_BAD_ARG; }
    return eng_render_barrier_color_read(sc.handle, texture);
}

/// The triangle pass's uniform data: one vec4 color at offset 0 (the
/// reflected std140 layout — render_bindings::TRIANGLE_DEFAULT_UNIFORMS_*;
/// 16 bytes = 4 floats). Linear color; the swapchain format decides whether
/// sRGB encoding happens on present.
/// Example:
///     var sc = render::Swapchain { .. };
///     var p = render::Pipeline { .. };
///     render::bind_uniform(sc, p, render::triangle_uniforms(1.0, 0.0, 0.0, 1.0));
fn triangle_uniforms(r: f32, g: f32, b: f32, a: f32) -> f32[4] {
    return [r, g, b, a];
}

// --- Readback / golden screenshot (M0-T11) ------------------------------------
//
// Copies a swapchain image into a host-visible staging buffer so a frame
// can be saved as a PPM — the M0 demo's golden screenshot (CI uploads it)
// and the headless-render verification. The flow mirrors the native
// test_render.c: create once, record() the copy into the frame's command
// buffer after the render pass (before end_frame), then after the loop
// wait_idle() + save_ppm(). Recording every frame is cheap (one image
// copy); the staging buffer simply keeps the most recent one.

extern fn eng_render_readback_create(device: u64, swapchain: u64, width: i32, height: i32) -> u64 = "eng_render_readback_create";
extern fn eng_render_readback_record(readback: u64, swapchain: u64, image_index: i32) -> i32 = "eng_render_readback_record";
extern fn eng_render_readback_save_ppm(readback: u64, path: const u8[:]) -> i32 = "eng_render_readback_save_ppm";
extern fn eng_render_readback_read(readback: u64, out: u8[:]) -> i32 = "eng_render_readback_read";
extern fn eng_render_readback_destroy(readback: u64) = "eng_render_readback_destroy";

// A readback target: host-visible staging buffer + persistent mapping.
// Destroy before the device it was created on (no cascade).
struct Readback {
    handle: u64,       // 0 = creation failed (see error)
    error:  u8[>..],   // "" on success; the failure reason otherwise
}

/// Create a readback target: a host-visible staging buffer of
/// width*height*4 bytes for `sc`'s images. handle == 0 on failure: error
/// set + logged. Create refuses swapchain formats outside the decode set
/// (RGBA8 / BGRA8 / A2B10G10R10 — save_ppm/readback_read decode those to
/// RGBA8 regardless of the swapchain format).
/// Example:
///     var d = render::init(false, "");
///     var sc = render::Swapchain { .. };
///     var rb = render::readback_create(d, sc, sc.width, sc.height);
fn readback_create(d: VkDevice&, sc: Swapchain&, width: i32, height: i32) -> Readback {
    var rb = Readback { handle: 0, error: [] };
    if sc.handle == 0 {
        rb.error = "no swapchain";
        return rb;
    }
    rb.handle = eng_render_readback_create(d.handle, sc.handle, width, height);
    if rb.handle == 0 {
        rb.error = last_error();
        log("readback creation failed", rb.error);
    }
    return rb;
}

/// Record this frame's readback of `sc`'s image `image_index` into the
/// frame's command buffer: barrier + copy image->staging + barrier back.
/// Call after the render pass, before end_frame. ENG_OK / ERR_BAD_ARG
/// (outside the frame window, bad handle, or index out of range).
/// Example:
///     var rb = render::Readback { .. };
///     var sc = render::Swapchain { .. };
///     var idx: i32 = 0;
///     render::readback_record(rb, sc, idx);
fn readback_record(rb: Readback&, sc: Swapchain&, image_index: i32) -> i32 {
    if rb.handle == 0 || sc.handle == 0 { return ERR_BAD_ARG; }
    return eng_render_readback_record(rb.handle, sc.handle, image_index);
}

/// After wait_idle(): write the staging buffer as a P6 PPM (RGB per
/// pixel, alpha dropped) to `path`. ENG_OK / ERR_BAD_ARG / ENG_ERR_CREATE
/// (file open/write failed; reason in last_error).
/// Example:
///     var rb = render::Readback { .. };
///     render::readback_save_ppm(rb, "golden.ppm");
fn readback_save_ppm(rb: Readback&, path: const u8[:]) -> i32 {
    if rb.handle == 0 { return ERR_BAD_ARG; }
    return eng_render_readback_save_ppm(rb.handle, path);
}

/// After wait_idle(): copy the staging buffer into `out` as RGBA8
/// (decoded per pixel regardless of the swapchain format; out.len
/// truncates to whole pixels, the return is the count written) for
/// in-Goose golden comparisons.
/// Negative return = error code (reason in last_error).
/// Example:
///     var rb = render::Readback { .. };
///     var pixels: u8[>..] = [];
///     render::readback_read(rb, pixels);
fn readback_read(rb: Readback&, out: u8[:]) -> i32 {
    if rb.handle == 0 { return ERR_BAD_ARG; }
    return eng_render_readback_read(rb.handle, out);
}

/// Destroy a readback target (unmap + free); destroying twice is safe.
/// Example:
///     var rb = render::Readback { .. };
///     render::readback_destroy(rb);
fn readback_destroy(rb: Readback&) {
    if rb.handle != 0 {
        eng_render_readback_destroy(rb.handle);
        rb.handle = 0;
    }
}

// --- Render graph (R-REN-2) ----------------------------------------------------
//
// The declarative frame graph: the frame's passes in execution order, the
// graph resources each pass reads/writes, and the explicit barriers
// between passes. R-REN-2 asks for "passes with declared inputs/outputs,
// automatic barrier inference or explicit barriers" — v1 takes the second
// clause literally: the recorder places explicit barriers (the shadow map's
// barrier_depth_read, M2-T3a; the scene color's barrier_color_read, M2-T5),
// and this declaration is the graph those barriers belong to.
// graph_validate() is the gate that keeps the declaration honest: it
// rejects passes touching UNDECLARED resources and reads that follow a
// write with no declared barrier in between — the two hazard classes that
// reach the GPU as corruption instead of an error.
//
// Granularity: frame-level resources (attachments, the shadow map, the
// font atlas). Per-draw sampled textures are pipeline inputs, not graph
// edges — the graph orders passes, it does not bind. Blending reads its
// destination implicitly (the blend unit), so a blending pass declares a
// write, not a read+write; write-write between ordered passes (opaque ->
// skybox -> transparent all into the scene color) is the normal shape, not
// a hazard.
//
// v1 does not EXECUTE the graph at runtime — frames are recorded directly,
// in this order (the examples and the pass functions). The declaration is
// the contract that order is checked against, and the data a future graph
// executor reads (v1.1 follow-up; the ordering clause of R-REN-2 is
// satisfied by the declared order + the explicit barriers).

// Resource kinds for graph_add_res.
const GR_COLOR: i32 = 0;    // color attachment / render target
const GR_DEPTH: i32 = 1;    // depth attachment
const GR_TEXTURE: i32 = 2;  // sampled texture (shadow map, atlas, ...)
const GR_BUFFER: i32 = 3;   // uniform / storage buffer

// graph_validate results (first failure wins; 0 = clean).
const GRAPH_OK: i32 = 0;
const GRAPH_UNDECLARED: i32 = 1;  // a pass reads/writes an id not in the table
const GRAPH_NO_BARRIER: i32 = 2;  // read-after-write, no barrier in between
const GRAPH_BAD_BARRIER: i32 = 3; // a barrier names an unknown resource/pass

/// The frame-graph declaration: a resource table (kind per id, -1 = empty),
/// the ordered pass list with declared read/write ids (flattened: pass p's
/// io slot s lives at pass_reads[p * 8 + s], 8 ids per direction), and the
/// explicit barriers ("after pass i, resource R was transitioned"). All
/// tables are fixed capacity (16 resources, 16 passes, 16 barriers); the
/// builders reject overflow rather than grow.
/// Example:
///     var g = render::graph_new();
struct Graph {
    res_kind:      i32[16] = [-1; 16],   // resource id -> kind (-1 = empty)
    pass_count:    i32 = 0,
    pass_read_n:   i32[16] = [0; 16],    // pass -> declared read count
    pass_write_n:  i32[16] = [0; 16],    // pass -> declared write count
    pass_reads:    i32[128] = [0; 128],  // flattened pass*8 + slot -> id
    pass_writes:   i32[128] = [0; 128],
    barrier_count: i32 = 0,
    barrier_after: i32[16] = [0; 16],    // barrier -> pass index it follows
    barrier_res:   i32[16] = [-1; 16],   // barrier -> resource it covers
}

/// An empty graph: every table zeroed, every resource slot empty (-1).
/// Example:
///     var g = render::graph_new();
///     // g.pass_count == 0, graph_validate(g) == render::GRAPH_OK
fn graph_new() -> Graph {
    return Graph {
        res_kind: [-1; 16], pass_count: 0,
        pass_read_n: [0; 16], pass_write_n: [0; 16],
        pass_reads: [0; 128], pass_writes: [0; 128],
        barrier_count: 0, barrier_after: [0; 16], barrier_res: [-1; 16],
    };
}

/// Declare resource `id` (0..15) with kind `kind` (GR_*). Returns 0; -1 on
/// an out-of-range id or kind, or an id already declared (ids are unique —
/// a re-declare would silently re-point every pass that names it).
/// Example:
///     var g = render::graph_new();
///     render::graph_add_res(g, 0, render::GR_TEXTURE);   // shadow map
fn graph_add_res(g: Graph&, id: i32, kind: i32) -> i32 {
    if id < 0 || id >= 16 { return -1; }
    if kind < GR_COLOR || kind > GR_BUFFER { return -1; }
    if g.res_kind[id] >= 0 { return -1; }
    g.res_kind[id] = kind;
    return 0;
}

/// Append a pass — the graph's execution order is declaration order — with
/// its declared read/write resource ids (the inputs/outputs of R-REN-2).
/// Returns the pass index; -1 if the graph is full or a list exceeds the 8
/// ids per direction. Ids are NOT checked here: an undeclared id is a
/// hazard graph_validate reports (GRAPH_UNDECLARED), not a builder error.
/// Example:
///     var g = render::graph_new();
///     var w: i32[1] = [0];
///     render::graph_add_pass(g, [], w);   // a pass writing resource 0
fn graph_add_pass(g: Graph&, reads: const i32[:], writes: const i32[:]) -> i32 {
    let p = g.pass_count;
    if p >= 16 { return -1; }
    if reads.len > 8 || writes.len > 8 { return -1; }
    g.pass_read_n[p] = reads.len as i32;
    g.pass_write_n[p] = writes.len as i32;
    var i: i32 = 0;
    while i < reads.len as i32 {
        g.pass_reads[p * 8 + i] = reads[i];
        i += 1;
    }
    i = 0;
    while i < writes.len as i32 {
        g.pass_writes[p * 8 + i] = writes[i];
        i += 1;
    }
    g.pass_count = p + 1;
    return p;
}

/// Declare an explicit barrier: after pass `after` completes, resource
/// `res` was transitioned (the engine's barrier_depth_read /
/// barrier_color_read placements). Returns 0; -1 if the barrier table is
/// full. Semantics (declared resource, real pass index) are graph_validate's
/// job — a barrier naming an unknown resource is a hazard (GRAPH_BAD_BARRIER),
/// not a builder error.
/// Example:
///     var g = render::graph_new();
///     render::graph_add_barrier(g, 0, 0);   // after pass 0, resource 0
fn graph_add_barrier(g: Graph&, after: i32, res: i32) -> i32 {
    let b = g.barrier_count;
    if b >= 16 { return -1; }
    g.barrier_after[b] = after;
    g.barrier_res[b] = res;
    g.barrier_count = b + 1;
    return 0;
}

/// Validate the declaration; returns GRAPH_OK or the first hazard found:
///   GRAPH_UNDECLARED — a pass reads/writes an id not in the resource
///     table (the undeclared-resource hazard the criterion names);
///   GRAPH_NO_BARRIER — pass j reads a resource an earlier pass wrote and
///     no barrier sits between the LAST such write and j (a stale read);
///   GRAPH_BAD_BARRIER — a barrier names an unknown resource or a pass
///     index outside [0, pass_count).
/// Pure — no device; the same checks a graph executor would run before
/// recording (test 222 pins each code).
/// Example:
///     let code = render::graph_validate(render::engine_graph());
///     // code == render::GRAPH_OK
fn graph_validate(g: Graph) -> i32 {
    // 1. Undeclared resources: every id a pass declares must be in the table.
    var p: i32 = 0;
    while p < g.pass_count {
        var s: i32 = 0;
        while s < g.pass_read_n[p] {
            let r = g.pass_reads[p * 8 + s];
            if r < 0 || r >= 16 || g.res_kind[r] < 0 { return GRAPH_UNDECLARED; }
            s += 1;
        }
        s = 0;
        while s < g.pass_write_n[p] {
            let r = g.pass_writes[p * 8 + s];
            if r < 0 || r >= 16 || g.res_kind[r] < 0 { return GRAPH_UNDECLARED; }
            s += 1;
        }
        p += 1;
    }
    // 2. Barriers must name a declared resource and a real pass.
    var b: i32 = 0;
    while b < g.barrier_count {
        let r = g.barrier_res[b];
        let a = g.barrier_after[b];
        if r < 0 || r >= 16 || g.res_kind[r] < 0 { return GRAPH_BAD_BARRIER; }
        if a < 0 || a >= g.pass_count { return GRAPH_BAD_BARRIER; }
        b += 1;
    }
    // 3. Read-after-write: a read must follow the LAST write of that
    //    resource with a declared barrier in between (a barrier after an
    //    EARLIER write does not cover a later one — the stale-read hazard).
    p = 0;
    while p < g.pass_count {
        var s: i32 = 0;
        while s < g.pass_read_n[p] {
            let r = g.pass_reads[p * 8 + s];
            var w = -1;   // last pass before p that writes r
            var q: i32 = 0;
            while q < p {
                var t: i32 = 0;
                while t < g.pass_write_n[q] {
                    if g.pass_writes[q * 8 + t] == r { w = q; }
                    t += 1;
                }
                q += 1;
            }
            if w >= 0 {
                var covered = false;
                var c: i32 = 0;
                while c < g.barrier_count {
                    if g.barrier_res[c] == r
                       && g.barrier_after[c] >= w
                       && g.barrier_after[c] < p { covered = true; }
                    c += 1;
                }
                if !covered { return GRAPH_NO_BARRIER; }
            }
            s += 1;
        }
        p += 1;
    }
    return GRAPH_OK;
}

/// The engine's v1 frame graph, declared: the pass order the recorder uses
/// (R-REN-2's ordering clause — shadow -> opaque PBR -> skybox ->
/// transparent -> post -> UI/editor; the depth prepass is optional and v1
/// folds depth into the opaque pass), the frame resources they touch, and
/// the two explicit barriers the recorder places (the shadow map's
/// write->read after the shadow pass, M2-T3a; the scene color's write->read
/// after transparent, M2-T5). graph_validate(engine_graph()) is GRAPH_OK —
/// test 222 pins that, so a future pass reorder that breaks a barrier
/// placement fails the gate instead of the GPU.
/// Example:
///     let g = render::engine_graph();
///     // graph_validate(g) == render::GRAPH_OK
fn engine_graph() -> Graph {
    var g = graph_new();
    // Frame resources.
    graph_add_res(g, 0, GR_TEXTURE);  // shadow map (depth texture)
    graph_add_res(g, 1, GR_COLOR);    // scene color (HDR offscreen target)
    graph_add_res(g, 2, GR_DEPTH);    // depth attachment (opaque writes it)
    graph_add_res(g, 3, GR_COLOR);    // backbuffer (swapchain image)
    graph_add_res(g, 4, GR_TEXTURE);  // font atlas (imgui overlay)
    // Ordered passes.
    graph_add_pass(g, [], [0]);       // 0 shadow: depth-only into the map
    graph_add_pass(g, [0], [1, 2]);   // 1 opaque PBR: samples the shadow map
    graph_add_pass(g, [], [1]);       // 2 skybox
    graph_add_pass(g, [], [1]);       // 3 transparent (blends into color)
    graph_add_pass(g, [1], [3]);      // 4 post: tonemap scene color -> backbuffer
    graph_add_pass(g, [4], [3]);      // 5 UI/editor: imgui overlay
    // Explicit barriers (the placements the recorder uses).
    graph_add_barrier(g, 0, 0);       // shadow map write->read
    graph_add_barrier(g, 3, 1);       // scene color write->read
    return g;
}
