// Engine Vulkan device shim — M0-T6 (PLAN.md; R-REN-1, R-PLAT-4).
//
// Scope (T6): instance (+ debug messenger when validation is asked for),
// physical device enumeration & selection (substring override, type-preference
// fallback), logical device, queue family info. Surface creation and the
// swapchain are M0-T7's (a surface is what makes present_family meaningful;
// until then present_family is -1).
//
// Conventions as everywhere (DESIGN.md §6): eng_vk_ prefix, opaque u64
// handles (1-based table indices, 0 = invalid), i32 returns (ENG_OK = 0,
// negative = error class), messages via eng_last_error().
//
// The Vulkan *loader* is an optional link: when CMake finds libvulkan the
// real implementation compiles in (ENGINE_HAS_VULKAN); otherwise every
// entry point takes a graceful no-loader path (ENG_ERR_NO_VULKAN + message)
// so programs and tests link and run on machines without a Vulkan runtime
// — the same machine-independence pattern as the headless window stub.
#ifndef ENG_VK_H
#define ENG_VK_H

#include "eng_types.h"
#include "eng_window.h" // error codes (ENG_OK, ENG_ERR_BAD_ARG, ...) + eng_last_error

#include <stdint.h>

// Error codes (extends eng_window.h's class space).
#define ENG_ERR_NO_VULKAN (-4) // loader not linked, or instance creation failed
#define ENG_ERR_NO_DEVICE (-5) // no physical device (no ICD / override mismatch)
#define ENG_ERR_NO_QUEUES (-6) // device lacks a graphics queue family

// Flat physical-device info. All fields 4 bytes, no pointers: the Goose
// mirror (render.goose, VkDeviceInfo) declares matching field order and is
// filled through a T& out-param (gfx screen_size_into pattern).
typedef struct EngVkDeviceInfo {
    uint32_t api_version;        // VK_VERSION_(MAJOR|MINOR|PATCH)(v)
    uint32_t vendor_id;
    uint32_t device_id;
    uint32_t device_type;        // 0 other, 1 integrated, 2 discrete, 3 virtual, 4 cpu
    int32_t  graphics_family;    // queue family index, -1 = none
    int32_t  present_family;     // -1 until a surface exists (M0-T7)
    int32_t  compute_family;     // -1 = none
    int32_t  queue_family_count; // families on the physical device
} EngVkDeviceInfo;

// --- Instance -------------------------------------------------------------------

// Create an instance. validation != 0 asks for the Khronos validation layer
// + a debug messenger; when the layer is unavailable the instance still
// comes up (graceful) and eng_last_error notes it. device selection happens
// at eng_vk_device_create. Returns a handle (0 = failure + eng_last_error).
uint64_t eng_vk_instance_create(int32_t validation);

// Destroy an instance (messenger first). Invalid handle: safe no-op.
void eng_vk_instance_destroy(uint64_t instance);

// Physical devices attached to the instance (0 without an ICD).
// ENG_ERR_BAD_ARG for an invalid handle.
int32_t eng_vk_physical_count(uint64_t instance);

// --- Device ---------------------------------------------------------------------

// Select a physical device and create a logical device with the graphics
// (and compute, when present) queue families. device_pref: empty = pick by
// device type (discrete > integrated > virtual > cpu > other, first with a
// graphics queue); non-empty = first device whose name contains it
// (substring, case-sensitive). Returns a handle (0 = failure +
// eng_last_error; no match names the preference in the message).
uint64_t eng_vk_device_create(uint64_t instance, EngStr device_pref);

// Destroy a device. Invalid handle: safe no-op.
void eng_vk_device_destroy(uint64_t device);

// Flat info about the device's physical device (fills out; ENG_OK /
// ENG_ERR_BAD_ARG).
int32_t eng_vk_device_info(uint64_t device, EngVkDeviceInfo* out);

// Copies the physical device's name into out (up to out.len bytes, no NUL
// written) and returns the full name length — Goose resizes to what fit
// (physics error_into pattern). ENG_ERR_BAD_ARG's length is reported as 0.
int64_t eng_vk_device_name(uint64_t device, EngU8Slice out);

// Debug-messenger errors seen on the instance so far (0 when no messenger:
// validation off, or the layer was unavailable). Lets tests gate on
// "zero validation errors" (M0-T7's swapchain test uses this).
int32_t eng_vk_validation_errors(uint64_t instance);

#endif // ENG_VK_H
