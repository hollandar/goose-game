// eng_vk_raw.h — internal cross-shim accessors (M0-T9).
//
// Vulkan objects eng_vk owns, exposed as-is for eng_render.c and the
// native tests. NOT part of the Goose-facing API (that's the u64-handle
// eng_render_* surface); requires the Vulkan headers. Callers must
// respect eng_vk's lifetimes: these handles die with their
// instance/swapchain/device, and eng_vk_raw_frame_cb is only valid
// between eng_vk_swapchain_begin_frame and eng_vk_swapchain_end_frame.
#ifndef ENG_VK_RAW_H
#define ENG_VK_RAW_H

#include <vulkan/vulkan.h>
#include <stdint.h>

// eng_vk's frames-in-flight depth (M0-T8): the number of swapchain frame
// slots, each with its own command buffer + fence. eng_render keys its
// per-frame uniform buffers and descriptor sets by eng_vk_raw_frame_slot
// (issue #1 P1: descriptor reuse race), so it must match eng_vk's value.
#define ENG_VK_FRAMES_IN_FLIGHT 2

// Logical device handle (VK_NULL_HANDLE when invalid).
VkDevice eng_vk_raw_device(uint64_t device);

// The selected physical device (VK_NULL_HANDLE when invalid) — for memory
// type queries (eng_render's uniform-buffer allocation).
VkPhysicalDevice eng_vk_raw_physical(uint64_t device);

// The selected graphics queue family index (-1 when invalid) — the family
// eng_vk submits to and stamped into swapchain image barriers (eng_render's
// readback barriers use it as src/dst queue family).
int32_t eng_vk_raw_graphics_family(uint64_t device);

// The device's graphics queue (M1-T2) — for eng_render's submissions
// outside the frame window (texture-upload staging ring). The family
// matches eng_vk_raw_graphics_family.
VkQueue eng_vk_raw_queue(uint64_t device);

// Swapchain images (M0-T9): count + handle by index.
int32_t eng_vk_raw_image_count(uint64_t swapchain);
VkImage eng_vk_raw_image(uint64_t swapchain, int32_t index);

// The current frame's command buffer (recording state between
// begin_frame/end_frame; VK_NULL_HANDLE outside that window).
VkCommandBuffer eng_vk_raw_frame_cb(uint64_t swapchain);

// The in-flight frame slot index (0..ENG_VK_FRAMES_IN_FLIGHT-1) the
// swapchain's begin_frame last selected, or -1 outside the frame window
// (issue #1 P1): eng_render indexes its per-slot uniform buffers +
// descriptor sets by it, so a slot's state is only reused after
// begin_frame waited that slot's fence.
int32_t eng_vk_raw_frame_slot(uint64_t swapchain);

// The swapchain's monotonically increasing frame counter (begin_frame
// increments it; slot = index % ENG_VK_FRAMES_IN_FLIGHT), or -1 for an
// invalid swapchain. Constant within one begin/end frame window —
// eng_render's imgui path keys its per-slot frame state (vertex-append
// cursors, retired-buffer history, texture-set cache) by it: a slot's
// state resets on the first draw of each frame that selects it.
int64_t eng_vk_raw_frame_index(uint64_t swapchain);

#endif // ENG_VK_RAW_H