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
