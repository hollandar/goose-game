// render — Vulkan device & queues, swapchain, frame graph and passes
// (shadow / opaque PBR / skybox / transparent / post / debug), materials,
// pipeline cache, GPU stats, debug draw.
// REQUIREMENTS R-REN-*; DESIGN.md §3/§9. M0-T6: the Vulkan device layer
// below (instance, device selection, logical device). Substance grows:
// swapchain M0-T7, shaders M0-T9, passes M1/M2.
namespace render;

import std;
import os;

/// Module name, for import verification and diagnostics.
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
    api_version: i32,        // raw VK version word (major<<22|minor<<12|patch)
    vendor_id: i32,
    device_id: i32,
    device_type: i32,        // 0 other, 1 integrated, 2 discrete, 3 virtual, 4 cpu
    graphics_family: i32,    // queue family index, -1 = none
    present_family: i32,     // -1 until a surface exists (M0-T7)
    compute_family: i32,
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

// The shim's last error message (physics error_into pattern: C copies up
// to the buffer's length, returns the full length).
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
    instance: u64,        // 0 = instance creation failed (see error)
    handle: u64,          // logical device; 0 = selection/creation failed
    api_version: i32,
    vendor_id: i32,
    device_id: i32,
    device_type: i32,     // 0 other, 1 integrated, 2 discrete, 3 virtual, 4 cpu
    graphics_family: i32, // queue family index, -1 = none
    present_family: i32,  // -1 until a surface exists (M0-T7)
    compute_family: i32,
    queue_family_count: i32,
    name_len: i32,        // full name length (-1 = failed; buffer may truncate)
    name: u8[256],        // physical device name bytes (no NUL written)
    error: u8[>..],       // "" on success; the failure reason otherwise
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
        instance: 0, handle: 0, api_version: 0, vendor_id: 0, device_id: 0,
        device_type: 0, graphics_family: -1, present_family: -1,
        compute_family: -1, queue_family_count: 0, name_len: -1,
        name: [0; 256], error: [],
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
        api_version: 0, vendor_id: 0, device_id: 0, device_type: 0,
        graphics_family: 0, present_family: 0, compute_family: 0,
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

/// Release a VkDevice (device first, then instance). Safe on a failed
/// device (handle == 0): no-op. Call once after the frame loop ends.
/// Example:
///     render::shutdown(d);
fn shutdown(d: VkDevice&) {
    if d.handle != 0 {
        eng_vk_device_destroy(d.handle);
        d.handle = 0;
    }
    if d.instance != 0 {
        eng_vk_instance_destroy(d.instance);
        d.instance = 0;
    }
}

// Physical devices visible to the instance (-1 = no instance). For the
// (M6) device picker UI; selection itself happens inside init().
fn physical_count(d: VkDevice&) -> i32 {
    if d.instance == 0 { return -1; }
    return eng_vk_physical_count(d.instance);
}

// Debug-messenger errors seen so far (0 when validation is off or the
// layer was unavailable). Tests gate on zero (M0-T7's swapchain test).
fn validation_errors(d: VkDevice&) -> i32 {
    if d.instance == 0 { return -1; }
    return eng_vk_validation_errors(d.instance);
}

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
const ERR_BAD_ARG: i32 = -2;
const ERR_OUT_OF_DATE: i32 = -7; // swapchain no longer matches the surface
const ERR_VK_CALL: i32 = -8;     // a vk* call failed (detail in last_error)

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
extern fn eng_vk_swapchain_info(swapchain: u64, out: SwapchainInfo&) -> i32 = "eng_vk_swapchain_info";

// Mirror of C's EngVkSwapchainInfo: flat 4-byte fields, matching order
// (DESIGN.md §6.3); filled through the T& out-param.
struct SwapchainInfo {
    width: i32,
    height: i32,
    image_count: i32,
    format: i32,       // VkFormat of the surface images
    color_space: i32,  // VkColorSpaceKHR
    present_mode: i32, // VK_PRESENT_MODE_* (MAILBOX preferred, FIFO fallback)
    suboptimal: i32,   // last acquire/present reported VK_SUBOPTIMAL_KHR
}

// A swapchain: handle + cached info + error (same conventions as
// VkDevice). Destroy before the device it was created on.
struct Swapchain {
    surface: u64,      // surface it lives on (0 = creation failed)
    handle: u64,       // 0 = creation failed (see error)
    width: i32,
    height: i32,
    image_count: i32,
    format: i32,
    color_space: i32,
    present_mode: i32,
    error: u8[>..],    // "" on success; the failure reason otherwise
}

/// 1 -> true when window-surface creation is compiled in (GLFW + Vulkan
/// loader both present); the headless stub window build and loader-less
/// machines get false. Gate surface_from_window on this.
/// Example:
///     if render::window_surface_supported() { ... }
fn window_surface_supported() -> bool {
    return eng_vk_window_surface_supported() == 1;
}

/// Surface from a platform window handle (platform::Window.handle). The
/// window must have been created BEFORE render::init (GLFW's required
/// instance extensions are enabled at instance creation). 0 = failure
/// (reason logged); last_error() carries the message.
/// Example:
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
fn surface_destroy(surface: u64) {
    eng_vk_surface_destroy(surface);
}

/// Create a swapchain on (d, surface) with the desired extent (clamped to
/// the surface's capabilities; format preference HDR -> RGBA8, sRGB color
/// space preferred). handle == 0 on failure: error set + logged, same
/// graceful convention as init().
/// Example:
///     var sc = render::swapchain_create(d, s, 1280, 720);
///     if sc.handle == 0 { print("no swapchain: ", sc.error); }
fn swapchain_create(d: VkDevice&, surface: u64, width: i32, height: i32) -> Swapchain {
    var sc = Swapchain {
        surface: surface, handle: 0, width: 0, height: 0, image_count: 0,
        format: 0, color_space: 0, present_mode: 0, error: [],
    };
    sc.handle = eng_vk_swapchain_create(d.instance, surface, d.handle, width, height);
    if sc.handle == 0 {
        sc.error = last_error();
        log("swapchain creation failed", sc.error);
        return sc;
    }
    var info = SwapchainInfo {
        width: 0, height: 0, image_count: 0, format: 0, color_space: 0,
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
        width: 0, height: 0, image_count: 0, format: 0, color_space: 0,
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
///     render::end_frame(sc, idx);
fn end_frame(sc: Swapchain&, image_index: i64) -> i32 {
    if sc.handle == 0 { return ERR_BAD_ARG; }
    return eng_vk_swapchain_end_frame(sc.handle, image_index);
}

/// Current swapchain info from the shim (zeroed when the handle is
/// invalid). The frame loop compares width/height against the window's
/// framebuffer size to decide recreation (M0-T8).
/// Example:
///     var info = render::info(sc);
fn info(sc: Swapchain&) -> SwapchainInfo {
    var out = SwapchainInfo {
        width: 0, height: 0, image_count: 0, format: 0, color_space: 0,
        present_mode: 0, suboptimal: 0,
    };
    if sc.handle == 0 { return out; }
    eng_vk_swapchain_info(sc.handle, out);
    return out;
}

/// Destroy the swapchain and invalidate the handle; destroying twice is
/// safe. Destroy it BEFORE the surface/device it lives on.
/// Example:
///     render::swapchain_destroy(sc);
fn swapchain_destroy(sc: Swapchain&) {
    if sc.handle != 0 {
        eng_vk_swapchain_destroy(sc.handle);
        sc.handle = 0;
    }
}
