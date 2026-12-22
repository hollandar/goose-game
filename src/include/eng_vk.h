// Engine Vulkan device shim — M0-T6/T7 (PLAN.md; R-REN-1, R-PLAT-4).
//
// Scope: instance (+ debug messenger when validation is asked for),
// physical device enumeration & selection (substring override, type-preference
// fallback), logical device, queue family info (M0-T6); window + headless
// surfaces and the swapchain lifecycle — create/recreate, acquire/present
// with semaphores, out-of-date handling (M0-T7). present_family in the
// device info stays -1: the swapchain presents on the graphics family
// (single-family devices; lavapipe included).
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
#define ENG_ERR_OUT_OF_DATE (-7) // swapchain out of date (resize) — recreate
#define ENG_ERR_VK_CALL (-8)     // a vk* call failed (detail in eng_last_error)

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

// --- Surface (M0-T7) ----------------------------------------------------------

// 1 when window-surface creation is compiled in (GLFW + Vulkan loader
// both present), 0 otherwise (headless stub window, or no loader). Callers
// gate on this before eng_vk_surface_create.
int32_t eng_vk_window_surface_supported(void);

// Surface from a window-shim handle (eng_window_create's u64). Only with
// ENGINE_GLFW_VK compiled in; the window must already exist (create the
// window first — GLFW needs its platform extensions enabled at instance
// creation, which eng_vk_instance_create does when built with GLFW).
// Returns a handle (0 = failure + eng_last_error).
uint64_t eng_vk_surface_create(uint64_t instance, uint64_t window);

// Offscreen surface via VK_EXT_headless_surface (enabled at instance
// creation when the ICD/loader exposes it; 0 + message when not). No
// window system needed — the CI "headless offscreen variant".
uint64_t eng_vk_headless_surface_create(uint64_t instance);

// Destroy a surface (window or headless). Invalid handle: safe no-op.
void eng_vk_surface_destroy(uint64_t surface);

// --- Swapchain (M0-T7) ----------------------------------------------------------

// Flat swapchain description (fills EngVkSwapchainInfo via out-param).
typedef struct EngVkSwapchainInfo {
    uint32_t width;         // extent after surface-capability clamping
    uint32_t height;
    uint32_t image_count;   // acquired images in rotation
    uint32_t format;        // VkFormat of the surface images
    uint32_t color_space;   // VkColorSpaceKHR
    int32_t  present_mode;  // VK_PRESENT_MODE_* (MAILBOX preferred, FIFO fallback)
    int32_t  suboptimal;    // last acquire/present reported VK_SUBOPTIMAL_KHR
} EngVkSwapchainInfo;

// Create a swapchain on (instance, surface) with the logical device's
// graphics queue. width/height are the desired extent (clamped to the
// surface's currentExtent / min-max). Format preference: HDR first
// (B10G11R11R11A1, A2B10G11R10), then RGBA8-class fallbacks; sRGB color
// space preferred when offered. Returns a handle (0 = failure + message).
uint64_t eng_vk_swapchain_create(uint64_t instance, uint64_t surface,
                                 uint64_t device, int32_t width, int32_t height);

// Destroy a swapchain (semaphores included). Invalid handle: safe no-op.
void eng_vk_swapchain_destroy(uint64_t swapchain);

// Recreate in place (same handle): new extent, old swapchain handed to
// vkCreateSwapchainKHR as oldSwapchain. ENG_OK / error codes.
int32_t eng_vk_swapchain_recreate(uint64_t swapchain, int32_t width, int32_t height);

// Acquire the next image (timeout_ns; negative = infinite). Returns the
// image index (>= 0; VK_SUBOPTIMAL_KHR still yields a valid index — check
// eng_vk_swapchain_info's suboptimal flag) or ENG_ERR_OUT_OF_DATE when
// the swapchain no longer matches the surface (resize — recreate), or
// another negative error code.
int64_t eng_vk_swapchain_acquire(uint64_t swapchain, int64_t timeout_ns);

// Present one acquired image. Sync per frame (no command buffers yet,
// M0-T8 adds them): an empty submit waits the acquire semaphore and
// signals the present semaphore, then the queue presents waiting on it.
// ENG_OK / ENG_ERR_OUT_OF_DATE (recreate) / ENG_ERR_BAD_ARG / other.
int32_t eng_vk_swapchain_present(uint64_t swapchain, int64_t image_index);

// M0-T8 frames-in-flight pair (K = ENG_VK_FRAMES_IN_FLIGHT = 2 slots,
// each with its own acquire/present semaphores + fence). begin_frame
// picks the next slot, waits its fence when that slot still has unwaited
// GPU work (gating CPU-ahead-of-GPU at K frames), acquires an image,
// signals the slot's acquire semaphore, and resets + begins recording the
// slot's frame command buffer (M0-T9). Record into it via eng_render_* (or
// eng_vk_raw_frame_cb); end_frame ends the buffer, submits it waiting on
// the slot's acquire semaphore, signals the slot's fence and present
// semaphore, and presents.
// Call begin_frame exactly once per frame, then end_frame with the index
// begin_frame returned; a begin without an end (or the reverse) is an
// ENG_ERR_BAD_ARG. Do not mix with the standalone acquire/present pair
// above on the same swapchain. Returns: begin_frame — image index (>= 0;
// SUBOPTIMAL still yields one, check the info flag), ENG_ERR_OUT_OF_DATE
// (recreate), or another error; end_frame — ENG_OK /
// ENG_ERR_OUT_OF_DATE / ENG_ERR_BAD_ARG / other.
int64_t eng_vk_swapchain_begin_frame(uint64_t swapchain, int64_t timeout_ns);
int32_t eng_vk_swapchain_end_frame(uint64_t swapchain, int64_t image_index);

// M6-T11 (R-EDIT-10): the GPU frame time in nanoseconds — the most
// recent begin_frame's resolved timestamp pair (the frame K frames ago,
// the pipelining floor's freshness; the timestamp pool brackets each
// frame's command-buffer recording). -1 = the device reports no
// timestamp support, the pair is not resolved yet, or the handle is
// bad — never an error to the caller (the profiler overlay shows
// "n/a"). Graceful by design: swapchain creation never fails over it.
int64_t eng_vk_swapchain_gpu_frame_ns(uint64_t swapchain);

// Wait until every submitted frame of this swapchain has completed (all
// pending fences signalled; M0-T9). ENG_OK / ENG_ERR_BAD_ARG /
// ENG_ERR_VK_CALL (timeout included, with eng_last_error).
int32_t eng_vk_swapchain_wait_idle(uint64_t swapchain, int64_t timeout_ns);

// Flat info (fills out; ENG_OK / ENG_ERR_BAD_ARG).
int32_t eng_vk_swapchain_info(uint64_t swapchain, EngVkSwapchainInfo* out);

#endif // ENG_VK_H
