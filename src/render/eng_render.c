// eng_render.c — pipeline creation + frame pass recording (M0-T9).
//
// Thin render shim (DESIGN.md §6.1): PSOs from SPIR-V, render passes,
// framebuffers, and pass recording into the swapchain's frame command
// buffer (eng_vk owns its lifecycle: begin_frame resets + begins,
// end_frame ends + submits). SPIR-V arrives whole (embed_file-bundled on
// the Goose side, file-read on the native test side); uniform-block
// layouts come from the build-time reflection tables — nothing here
// parses shader sources (DESIGN.md §8.2).
//
// M0-T9 scope notes:
//   * One uniform buffer at set 0 / binding 0 is hardcoded (the triangle
//     pass's shape); uniform_size comes from the generated tables. The
//     M1+ pass system generalizes from the same reflection data.
//   * Render passes are present-ready (finalLayout PRESENT_SRC_KHR);
//     readback copies need their own barrier (test_render.c shows it).
//   * No vertex input state beyond an empty one (SV_VertexID passes);
//     dynamic viewport/scissor; no depth state when depth_format == 0.
//
// Main-thread only (engine.build sidecar), like every shim here.
#include "eng_render.h"
#include "eng_vk.h" // error codes (ENG_ERR_NO_VULKAN/... — the no-loader stubs below use them)
#include "eng_vk_raw.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef ENGINE_HAS_VULKAN
#include <vulkan/vulkan.h>
#endif

// --- tables (1-based handles; 0 = invalid) -----------------------------------

#define ENG_RENDER_MAX_RPS    8
#define ENG_RENDER_MAX_FBS    16
#define ENG_RENDER_MAX_PIPES  16
#define ENG_RENDER_MAX_RB     4

typedef struct EngRenderPass {
    int32_t used;
#ifdef ENGINE_HAS_VULKAN
    VkRenderPass rp;
    VkDevice dev; // owning device (destroy ordering)
    int32_t color_format;
    int32_t depth_format;
#endif
} EngRenderPass;

typedef struct EngRenderFramebuffer {
    int32_t used;
#ifdef ENGINE_HAS_VULKAN
    VkFramebuffer fb;
    VkImageView view; // attachment view: must outlive the framebuffer
    VkDevice dev;     // owning device (destroy ordering)
    VkRenderPass rp;
#endif
} EngRenderFramebuffer;

typedef struct EngRenderPipeline {
    int32_t used;
#ifdef ENGINE_HAS_VULKAN
    VkPipeline pipe;
    VkPipelineLayout layout;
    VkDescriptorSetLayout set_layout; // VK_NULL_HANDLE when uniform_size == 0
    VkDescriptorPool pool;
    VkDescriptorSet set;
    VkBuffer uniform_buf;
    VkDeviceMemory uniform_mem;
    void* uniform_mapped;  // persistent CPU mapping (uniform writes)
    int64_t uniform_size;
    VkDevice dev;          // owning device (destroy order)
#endif
} EngRenderPipeline;

// M0-T11: readback target — a host-visible staging buffer the frame's
// command buffer copies a swapchain image into (golden screenshot). The
// mapping stays live from create to destroy; save_ppm reads it after the
// caller waited the swapchain idle.
typedef struct EngRenderReadback {
    int32_t used;
#ifdef ENGINE_HAS_VULKAN
    VkDevice dev;
    VkBuffer buf;
    VkDeviceMemory mem;
    void* mapped;          // persistent host mapping (save_ppm reads it)
    VkDeviceSize size;     // width*height*4 (RGBA8 source)
    int32_t width, height;
    uint32_t family;       // graphics queue family (readback barriers)
#endif
} EngRenderReadback;

static EngRenderPass        g_rp[ENG_RENDER_MAX_RPS];
static EngRenderFramebuffer g_fb[ENG_RENDER_MAX_FBS];
static EngRenderPipeline    g_pipe[ENG_RENDER_MAX_PIPES];
static EngRenderReadback    g_rb[ENG_RENDER_MAX_RB];

#ifndef ENGINE_HAS_VULKAN

#define ENG_RENDER_NO_VULKAN_RET(type, val) \
    eng__set_last_error("Vulkan loader not linked (no libvulkan found at " \
                        "configure time)"); \
    return (val);

uint64_t eng_render_render_pass_create(uint64_t device, int32_t color_format,
                                       int32_t depth_format) {
    (void)device; (void)color_format; (void)depth_format;
    ENG_RENDER_NO_VULKAN_RET(uint64_t, 0)
}
void eng_render_render_pass_destroy(uint64_t render_pass) { (void)render_pass; }

uint64_t eng_render_pipeline_create(uint64_t device, uint64_t render_pass,
                                    EngStr vert_spv, EngStr frag_spv,
                                    int64_t uniform_size) {
    (void)device; (void)render_pass; (void)vert_spv; (void)frag_spv;
    (void)uniform_size;
    ENG_RENDER_NO_VULKAN_RET(uint64_t, 0)
}
void eng_render_pipeline_destroy(uint64_t pipeline) { (void)pipeline; }

uint64_t eng_render_framebuffer_create(uint64_t device, uint64_t render_pass,
                                       uint64_t swapchain, int32_t image_index,
                                       int32_t width, int32_t height) {
    (void)device; (void)render_pass; (void)swapchain; (void)image_index;
    (void)width; (void)height;
    ENG_RENDER_NO_VULKAN_RET(uint64_t, 0)
}
void eng_render_framebuffer_destroy(uint64_t framebuffer) { (void)framebuffer; }

int32_t eng_render_begin_pass(uint64_t swapchain, uint64_t render_pass,
                              uint64_t framebuffer, int32_t x, int32_t y,
                              uint32_t width, uint32_t height,
                              float clear_r, float clear_g, float clear_b,
                              float clear_a) {
    (void)swapchain; (void)render_pass; (void)framebuffer; (void)x; (void)y;
    (void)width; (void)height; (void)clear_r; (void)clear_g; (void)clear_b;
    (void)clear_a;
    ENG_RENDER_NO_VULKAN_RET(int32_t, ENG_ERR_NO_VULKAN)
}
int32_t eng_render_bind_pipeline(uint64_t swapchain, uint64_t pipeline) {
    (void)swapchain; (void)pipeline;
    ENG_RENDER_NO_VULKAN_RET(int32_t, ENG_ERR_NO_VULKAN)
}
int64_t eng_render_bind_uniform(uint64_t swapchain, uint64_t pipeline,
                                EngF32Slice data) {
    (void)swapchain; (void)pipeline; (void)data;
    eng__set_last_error("Vulkan loader not linked (no libvulkan found at "
                        "configure time)");
    return ENG_ERR_NO_VULKAN;
}
int32_t eng_render_draw(uint64_t swapchain, int32_t vertex_count) {
    (void)swapchain; (void)vertex_count;
    ENG_RENDER_NO_VULKAN_RET(int32_t, ENG_ERR_NO_VULKAN)
}
int32_t eng_render_end_pass(uint64_t swapchain) {
    (void)swapchain;
    ENG_RENDER_NO_VULKAN_RET(int32_t, ENG_ERR_NO_VULKAN)
}
uint64_t eng_render_readback_create(uint64_t device, uint64_t swapchain,
                                    int32_t width, int32_t height) {
    (void)device; (void)swapchain; (void)width; (void)height;
    ENG_RENDER_NO_VULKAN_RET(uint64_t, 0)
}
int32_t eng_render_readback_record(uint64_t readback, uint64_t swapchain,
                                   int32_t image_index) {
    (void)readback; (void)swapchain; (void)image_index;
    ENG_RENDER_NO_VULKAN_RET(int32_t, ENG_ERR_NO_VULKAN)
}
int32_t eng_render_readback_save_ppm(uint64_t readback, EngStr path) {
    (void)readback; (void)path;
    ENG_RENDER_NO_VULKAN_RET(int32_t, ENG_ERR_NO_VULKAN)
}
void eng_render_readback_destroy(uint64_t readback) { (void)readback; }

#else // ENGINE_HAS_VULKAN

// --- helpers ------------------------------------------------------------------

static const char* eng_render_result_str(VkResult r) {
    switch (r) {
        case VK_SUCCESS: return "VK_SUCCESS";
        case VK_NOT_READY: return "VK_NOT_READY";
        case VK_TIMEOUT: return "VK_TIMEOUT";
        case VK_EVENT_SET: return "VK_EVENT_SET";
        case VK_EVENT_RESET: return "VK_EVENT_RESET";
        case VK_INCOMPLETE: return "VK_INCOMPLETE";
        case VK_ERROR_OUT_OF_HOST_MEMORY: return "VK_ERROR_OUT_OF_HOST_MEMORY";
        case VK_ERROR_OUT_OF_DEVICE_MEMORY: return "VK_ERROR_OUT_OF_DEVICE_MEMORY";
        case VK_ERROR_INITIALIZATION_FAILED: return "VK_ERROR_INITIALIZATION_FAILED";
        case VK_ERROR_DEVICE_LOST: return "VK_ERROR_DEVICE_LOST";
        case VK_ERROR_MEMORY_MAP_FAILED: return "VK_ERROR_MEMORY_MAP_FAILED";
        case VK_ERROR_LAYER_NOT_PRESENT: return "VK_ERROR_LAYER_NOT_PRESENT";
        case VK_ERROR_EXTENSION_NOT_PRESENT: return "VK_ERROR_EXTENSION_NOT_PRESENT";
        case VK_ERROR_FEATURE_NOT_PRESENT: return "VK_ERROR_FEATURE_NOT_PRESENT";
        case VK_ERROR_INCOMPATIBLE_DRIVER: return "VK_ERROR_INCOMPATIBLE_DRIVER";
        case VK_ERROR_TOO_MANY_OBJECTS: return "VK_ERROR_TOO_MANY_OBJECTS";
        case VK_ERROR_FORMAT_NOT_SUPPORTED: return "VK_ERROR_FORMAT_NOT_SUPPORTED";
        case VK_ERROR_FRAGMENTED_POOL: return "VK_ERROR_FRAGMENTED_POOL";
        case VK_ERROR_UNKNOWN: return "VK_ERROR_UNKNOWN";
        case VK_ERROR_VALIDATION_FAILED_EXT: return "VK_ERROR_VALIDATION_FAILED_EXT";
        case VK_ERROR_INVALID_EXTERNAL_HANDLE: return "VK_ERROR_INVALID_EXTERNAL_HANDLE";
        case VK_ERROR_INVALID_OPAQUE_CAPTURE_ADDRESS: return "VK_ERROR_INVALID_OPAQUE_CAPTURE_ADDRESS";
        default: break;
    }
    // Unknown code (extension results, negatives): include the number so
    // the message is actionable. Main-thread-only shim: static buffer OK.
    static char buf[32];
    snprintf(buf, sizeof(buf), "VkResult(%d)", (int)r);
    return buf;
}

static EngRenderPass* eng_render_find_rp(uint64_t handle) {
    if (handle == 0 || handle > ENG_RENDER_MAX_RPS) return NULL;
    EngRenderPass* p = &g_rp[handle - 1];
    return p->used ? p : NULL;
}

static EngRenderFramebuffer* eng_render_find_fb(uint64_t handle) {
    if (handle == 0 || handle > ENG_RENDER_MAX_FBS) return NULL;
    EngRenderFramebuffer* p = &g_fb[handle - 1];
    return p->used ? p : NULL;
}

static EngRenderPipeline* eng_render_find_pipe(uint64_t handle) {
    if (handle == 0 || handle > ENG_RENDER_MAX_PIPES) return NULL;
    EngRenderPipeline* p = &g_pipe[handle - 1];
    return p->used ? p : NULL;
}

static EngRenderReadback* eng_render_find_rb(uint64_t handle) {
    if (handle == 0 || handle > ENG_RENDER_MAX_RB) return NULL;
    EngRenderReadback* r = &g_rb[handle - 1];
    return r->used ? r : NULL;
}

// The frame command buffer eng_vk began for this swapchain, or NULL with
// an error set (caller is outside begin_frame/end_frame, or bad handle).
static VkCommandBuffer eng_render_frame_cb(uint64_t swapchain,
                                           const char** why) {
    VkCommandBuffer cb = eng_vk_raw_frame_cb(swapchain);
    if (!cb) {
        *why = "no frame command buffer (call between begin_frame/end_frame, "
               "with a valid swapchain)";
        return NULL;
    }
    return cb;
}

// --- render pass ---------------------------------------------------------------

uint64_t eng_render_render_pass_create(uint64_t device, int32_t color_format,
                                       int32_t depth_format) {
    VkDevice dev = eng_vk_raw_device(device);
    if (!dev) {
        eng__set_last_error("invalid device handle");
        return 0;
    }
    int slot = -1;
    for (int i = 0; i < ENG_RENDER_MAX_RPS; i++) {
        if (!g_rp[i].used) { slot = i; break; }
    }
    if (slot < 0) {
        eng__set_last_error("render pass table full (ENG_RENDER_MAX_RPS)");
        return 0;
    }

    VkAttachmentDescription atts[2];
    uint32_t att_count = 0;
    memset(atts, 0, sizeof(atts));
    // Color: cleared every pass, stored, present-ready at the end.
    atts[att_count].format = (VkFormat)color_format;
    atts[att_count].samples = VK_SAMPLE_COUNT_1_BIT;
    atts[att_count].loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR;
    atts[att_count].storeOp = VK_ATTACHMENT_STORE_OP_STORE;
    atts[att_count].stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
    atts[att_count].stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;
    atts[att_count].initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
    atts[att_count].finalLayout = VK_IMAGE_LAYOUT_PRESENT_SRC_KHR;
    att_count++;
    if (depth_format != 0) {
        atts[att_count].format = (VkFormat)depth_format;
        atts[att_count].samples = VK_SAMPLE_COUNT_1_BIT;
        atts[att_count].loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR;
        atts[att_count].storeOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;
        atts[att_count].stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
        atts[att_count].stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;
        atts[att_count].initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
        atts[att_count].finalLayout = VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL;
        att_count++;
    }

    VkSubpassDescription sub = {0};
    sub.pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS;
    VkAttachmentReference color_ref = {0};
    color_ref.attachment = 0;
    color_ref.layout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
    sub.colorAttachmentCount = 1;
    sub.pColorAttachments = &color_ref;
    VkAttachmentReference depth_ref = {0};
    if (depth_format != 0) {
        depth_ref.attachment = 1;
        depth_ref.layout = VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL;
        sub.pDepthStencilAttachment = &depth_ref;
    }

    VkRenderPassCreateInfo rpci;
    memset(&rpci, 0, sizeof(rpci));
    rpci.sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO;
    rpci.attachmentCount = att_count;
    rpci.pAttachments = atts;
    rpci.subpassCount = 1;
    rpci.pSubpasses = &sub;
    VkRenderPass rp = VK_NULL_HANDLE;
    VkResult r = vkCreateRenderPass(dev, &rpci, NULL, &rp);
    if (r != VK_SUCCESS) {
        char msg[128];
        snprintf(msg, sizeof(msg), "vkCreateRenderPass: %s",
                 eng_render_result_str(r));
        eng__set_last_error(msg);
        return 0;
    }

    EngRenderPass* p = &g_rp[slot];
    memset(p, 0, sizeof(*p));
    p->used = 1;
    p->rp = rp;
    p->dev = dev;
    p->color_format = color_format;
    p->depth_format = depth_format;
    return (uint64_t)(slot + 1);
}

void eng_render_render_pass_destroy(uint64_t render_pass) {
    EngRenderPass* p = eng_render_find_rp(render_pass);
    if (!p) return; // invalid/double-destroy: safe no-op
    vkDestroyRenderPass(p->dev, p->rp, NULL);
    memset(p, 0, sizeof(*p));
}

// --- framebuffer ----------------------------------------------------------------

uint64_t eng_render_framebuffer_create(uint64_t device, uint64_t render_pass,
                                       uint64_t swapchain, int32_t image_index,
                                       int32_t width, int32_t height) {
    VkDevice dev = eng_vk_raw_device(device);
    EngRenderPass* rp = eng_render_find_rp(render_pass);
    if (!dev || !rp) {
        eng__set_last_error("invalid device or render pass handle");
        return 0;
    }
    VkImage image = eng_vk_raw_image(swapchain, image_index);
    if (image == VK_NULL_HANDLE) {
        eng__set_last_error("invalid swapchain/image index");
        return 0;
    }
    if (width <= 0 || height <= 0) {
        eng__set_last_error("framebuffer extent must be positive");
        return 0;
    }
    int slot = -1;
    for (int i = 0; i < ENG_RENDER_MAX_FBS; i++) {
        if (!g_fb[i].used) { slot = i; break; }
    }
    if (slot < 0) {
        eng__set_last_error("framebuffer table full (ENG_RENDER_MAX_FBS)");
        return 0;
    }

    VkImageView view;
    {
        VkImageViewCreateInfo vi;
        memset(&vi, 0, sizeof(vi));
        vi.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO;
        vi.image = (VkImage)image;
        vi.viewType = VK_IMAGE_VIEW_TYPE_2D;
        vi.format = (VkFormat)rp->color_format;
        vi.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
        vi.subresourceRange.baseMipLevel = 0;
        vi.subresourceRange.levelCount = 1;
        vi.subresourceRange.baseArrayLayer = 0;
        vi.subresourceRange.layerCount = 1;
        VkResult r = vkCreateImageView(dev, &vi, NULL, &view);
        if (r != VK_SUCCESS) {
            char msg[128];
            snprintf(msg, sizeof(msg), "vkCreateImageView: %s",
                     eng_render_result_str(r));
            eng__set_last_error(msg);
            return 0;
        }
    }

    VkFramebuffer fb = VK_NULL_HANDLE;
    {
        VkFramebufferCreateInfo fi;
        memset(&fi, 0, sizeof(fi));
        fi.sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO;
        fi.renderPass = rp->rp;
        fi.attachmentCount = 1;
        fi.pAttachments = &view;
        fi.width = (uint32_t)width;
        fi.height = (uint32_t)height;
        fi.layers = 1;
        VkResult r = vkCreateFramebuffer(dev, &fi, NULL, &fb);
        if (r != VK_SUCCESS) {
            vkDestroyImageView(dev, view, NULL);
            char msg[128];
            snprintf(msg, sizeof(msg), "vkCreateFramebuffer: %s",
                     eng_render_result_str(r));
            eng__set_last_error(msg);
            return 0;
        }
    }

    // The view outlives nothing by itself: a framebuffer stores the raw
    // attachment handles, so the view must stay alive until the framebuffer
    // is destroyed (Vulkan does no reference counting). It is stored in the
    // slot and destroyed by eng_render_framebuffer_destroy.
    EngRenderFramebuffer* p = &g_fb[slot];
    memset(p, 0, sizeof(*p));
    p->used = 1;
    p->fb = fb;
    p->view = view;
    p->dev = dev;
    p->rp = rp->rp;
    return (uint64_t)(slot + 1);
}

void eng_render_framebuffer_destroy(uint64_t framebuffer) {
    EngRenderFramebuffer* p = eng_render_find_fb(framebuffer);
    if (!p) return; // invalid/double-destroy: safe no-op
    vkDestroyFramebuffer(p->dev, p->fb, NULL);
    vkDestroyImageView(p->dev, p->view, NULL); // view dies with its framebuffer
    memset(p, 0, sizeof(*p));
}

// Allocate + bind + persistently map a host-visible buffer: host-visible
// (the uniform buffers are CPU-written every frame via eng_render_bind_uniform;
// the M0-T11 staging buffer is CPU-read after wait_idle), host-coherent
// when the device offers it. `device` is the eng_vk u64 handle (the raw
// surface exposes the physical device for memory-type queries).
// Returns VK_SUCCESS or a VkResult error.
static VkResult eng_render_alloc_uniform_mem(uint64_t device, VkDevice dev,
                                             VkBuffer buf, int64_t size,
                                             VkDeviceMemory* out_mem,
                                             void** out_mapped) {
    VkPhysicalDevice pd = eng_vk_raw_physical(device);
    if (pd == VK_NULL_HANDLE) return VK_ERROR_INITIALIZATION_FAILED;
    VkPhysicalDeviceMemoryProperties mp;
    vkGetPhysicalDeviceMemoryProperties(pd, &mp);
    VkMemoryRequirements req;
    vkGetBufferMemoryRequirements(dev, buf, &req);

    uint32_t chosen = UINT32_MAX;
    uint32_t coherent = UINT32_MAX;
    for (uint32_t i = 0; i < mp.memoryTypeCount; i++) {
        if ((req.memoryTypeBits & (1u << i)) == 0) continue;
        if (!(mp.memoryTypes[i].propertyFlags & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT))
            continue;
        if (chosen == UINT32_MAX) chosen = i;
        if (mp.memoryTypes[i].propertyFlags & VK_MEMORY_PROPERTY_HOST_COHERENT_BIT) {
            coherent = i;
            break;
        }
    }
    if (chosen == UINT32_MAX) return VK_ERROR_MEMORY_MAP_FAILED;
    if (coherent == UINT32_MAX) coherent = chosen;

    VkMemoryAllocateInfo ai;
    memset(&ai, 0, sizeof(ai));
    ai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
    ai.allocationSize = req.size;
    ai.memoryTypeIndex = coherent;
    VkDeviceMemory mem = VK_NULL_HANDLE;
    VkResult r = vkAllocateMemory(dev, &ai, NULL, &mem);
    if (r != VK_SUCCESS) return r;
    r = vkBindBufferMemory(dev, buf, mem, 0);
    if (r != VK_SUCCESS) {
        vkFreeMemory(dev, mem, NULL);
        return r;
    }
    void* mapped = NULL;
    r = vkMapMemory(dev, mem, 0, (VkDeviceSize)size, 0, &mapped);
    if (r != VK_SUCCESS) {
        vkFreeMemory(dev, mem, NULL);
        return r;
    }
    *out_mem = mem;
    *out_mapped = mapped;
    return VK_SUCCESS;
}

// --- pipeline --------------------------------------------------------------------

uint64_t eng_render_pipeline_create(uint64_t device, uint64_t render_pass,
                                    EngStr vert_spv, EngStr frag_spv,
                                    int64_t uniform_size) {
    VkDevice dev = eng_vk_raw_device(device);
    EngRenderPass* rp = eng_render_find_rp(render_pass);
    if (!dev || !rp) {
        eng__set_last_error("invalid device or render pass handle");
        return 0;
    }
    if (!vert_spv.data || vert_spv.len <= 0 || !frag_spv.data ||
        frag_spv.len <= 0) {
        eng__set_last_error("empty SPIR-V stage");
        return 0;
    }
    if (uniform_size < 0 || (uniform_size % 4) != 0) {
        eng__set_last_error("uniform_size must be a non-negative multiple of 4");
        return 0;
    }
    int slot = -1;
    for (int i = 0; i < ENG_RENDER_MAX_PIPES; i++) {
        if (!g_pipe[i].used) { slot = i; break; }
    }
    if (slot < 0) {
        eng__set_last_error("pipeline table full (ENG_RENDER_MAX_PIPES)");
        return 0;
    }

    EngRenderPipeline* p = &g_pipe[slot];
    memset(p, 0, sizeof(*p));
    p->used = 1;
    p->dev = dev;
    p->uniform_size = uniform_size;

    VkShaderModule vert_mod = VK_NULL_HANDLE, frag_mod = VK_NULL_HANDLE;
    VkResult r = VK_SUCCESS;

    // Shader modules (SPIR-V must be word-aligned; slangc emits aligned).
    {
        VkShaderModuleCreateInfo ci;
        memset(&ci, 0, sizeof(ci));
        ci.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO;
        ci.codeSize = (size_t)vert_spv.len;
        ci.pCode = (const uint32_t*)vert_spv.data;
        r = vkCreateShaderModule(dev, &ci, NULL, &vert_mod);
    }
    if (r == VK_SUCCESS) {
        VkShaderModuleCreateInfo ci;
        memset(&ci, 0, sizeof(ci));
        ci.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO;
        ci.codeSize = (size_t)frag_spv.len;
        ci.pCode = (const uint32_t*)frag_spv.data;
        r = vkCreateShaderModule(dev, &ci, NULL, &frag_mod);
    }
    if (r != VK_SUCCESS) {
        if (vert_mod != VK_NULL_HANDLE) vkDestroyShaderModule(dev, vert_mod, NULL);
        char msg[160];
        snprintf(msg, sizeof(msg),
                 "vkCreateShaderModule: %s (SPIR-V corrupt or wrong stage?)",
                 eng_render_result_str(r));
        eng__set_last_error(msg);
        memset(p, 0, sizeof(*p));
        return 0;
    }

    // Entry points: M0-T9 hardcodes the triangle pass's names (the only
    // pass that exists); the M1+ pass system takes them from the generated
    // reflection tables (render_bindings.goose carries them per stage).
    VkPipelineShaderStageCreateInfo stages[2] = {{0}, {0}};
    stages[0].sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
    stages[0].stage = VK_SHADER_STAGE_VERTEX_BIT;
    stages[0].module = vert_mod;
    stages[0].pName = "vertMain";
    stages[1].sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
    stages[1].stage = VK_SHADER_STAGE_FRAGMENT_BIT;
    stages[1].module = frag_mod;
    stages[1].pName = "fragMain";

    // Descriptor set: one uniform buffer at set 0 / binding 0 (M0-T9
    // hardcoded shape; M1+ generalizes from the reflection tables).
    VkDescriptorSetLayout set_layout = VK_NULL_HANDLE;
    VkPipelineLayout layout = VK_NULL_HANDLE;
    VkDescriptorPool pool = VK_NULL_HANDLE;
    VkDescriptorSet set = VK_NULL_HANDLE;
    VkBuffer uniform_buf = VK_NULL_HANDLE;
    VkDeviceMemory uniform_mem = VK_NULL_HANDLE;
    void* uniform_mapped = NULL;
    if (uniform_size > 0) {
        VkDescriptorSetLayoutBinding sldb = {0};
        sldb.binding = 0;
        sldb.descriptorType = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER;
        sldb.descriptorCount = 1;
        sldb.stageFlags = VK_SHADER_STAGE_FRAGMENT_BIT;
        VkDescriptorSetLayoutCreateInfo slci;
        memset(&slci, 0, sizeof(slci));
        slci.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO;
        slci.bindingCount = 1;
        slci.pBindings = &sldb;
        r = vkCreateDescriptorSetLayout(dev, &slci, NULL, &set_layout);

        if (r == VK_SUCCESS) {
            VkPipelineLayoutCreateInfo plci;
            memset(&plci, 0, sizeof(plci));
            plci.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
            plci.setLayoutCount = 1;
            plci.pSetLayouts = &set_layout;
            r = vkCreatePipelineLayout(dev, &plci, NULL, &layout);
        }
        if (r == VK_SUCCESS) {
            VkDescriptorPoolSize dps = {0};
            dps.type = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER;
            dps.descriptorCount = 1;
            VkDescriptorPoolCreateInfo dpci;
            memset(&dpci, 0, sizeof(dpci));
            dpci.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO;
            dpci.maxSets = 1;
            dpci.poolSizeCount = 1;
            dpci.pPoolSizes = &dps;
            r = vkCreateDescriptorPool(dev, &dpci, NULL, &pool);
        }
        if (r == VK_SUCCESS) {
            VkDescriptorSetAllocateInfo dsai;
            memset(&dsai, 0, sizeof(dsai));
            dsai.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO;
            dsai.descriptorPool = pool;
            dsai.descriptorSetCount = 1;
            dsai.pSetLayouts = &set_layout;
            r = vkAllocateDescriptorSets(dev, &dsai, &set);
        }
        if (r == VK_SUCCESS) {
            VkBufferCreateInfo bci;
            memset(&bci, 0, sizeof(bci));
            bci.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
            bci.size = (VkDeviceSize)uniform_size;
            bci.usage = VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT
                      | VK_BUFFER_USAGE_TRANSFER_DST_BIT;
            r = vkCreateBuffer(dev, &bci, NULL, &uniform_buf);
        }
        if (r == VK_SUCCESS) {
            r = eng_render_alloc_uniform_mem(device, dev, uniform_buf,
                                             uniform_size, &uniform_mem,
                                             &uniform_mapped);
        }
        if (r == VK_SUCCESS) {
            VkWriteDescriptorSet wd = {0};
            wd.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
            wd.dstSet = set;
            wd.dstBinding = 0;
            wd.descriptorCount = 1;
            wd.descriptorType = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER;
            VkDescriptorBufferInfo bi = {0};
            bi.buffer = uniform_buf;
            bi.range = VK_WHOLE_SIZE;
            wd.pBufferInfo = &bi;
            vkUpdateDescriptorSets(dev, 1, &wd, 0, NULL);
        }
    } else {
        // No uniforms: empty pipeline layout.
        VkPipelineLayoutCreateInfo plci;
        memset(&plci, 0, sizeof(plci));
        plci.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
        r = vkCreatePipelineLayout(dev, &plci, NULL, &layout);
    }

    if (r != VK_SUCCESS) {
        if (uniform_mapped) vkUnmapMemory(dev, uniform_mem);
        if (uniform_mem != VK_NULL_HANDLE) vkFreeMemory(dev, uniform_mem, NULL);
        if (uniform_buf != VK_NULL_HANDLE) vkDestroyBuffer(dev, uniform_buf, NULL);
        if (pool != VK_NULL_HANDLE) vkDestroyDescriptorPool(dev, pool, NULL);
        if (layout != VK_NULL_HANDLE) vkDestroyPipelineLayout(dev, layout, NULL);
        if (set_layout != VK_NULL_HANDLE) {
            vkDestroyDescriptorSetLayout(dev, set_layout, NULL);
        }
        vkDestroyShaderModule(dev, vert_mod, NULL);
        vkDestroyShaderModule(dev, frag_mod, NULL);
        char msg[160];
        snprintf(msg, sizeof(msg), "pipeline create (descriptor/layout): %s",
                 eng_render_result_str(r));
        eng__set_last_error(msg);
        memset(p, 0, sizeof(*p));
        return 0;
    }

    // Vertex input: none (SV_VertexID passes). Empty state is always legal.
    VkPipelineVertexInputStateCreateInfo vi = {0};
    vi.sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO;
    VkPipelineInputAssemblyStateCreateInfo ia = {0};
    ia.sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO;
    ia.topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST;
    VkPipelineViewportStateCreateInfo vp = {0};
    vp.sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO;
    vp.viewportCount = 1;
    vp.scissorCount = 1;
    VkPipelineRasterizationStateCreateInfo rs = {0};
    rs.sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO;
    rs.polygonMode = VK_POLYGON_MODE_FILL;
    rs.cullMode = VK_CULL_MODE_NONE; // M0-T9: winding-agnostic
    rs.frontFace = VK_FRONT_FACE_COUNTER_CLOCKWISE;
    rs.lineWidth = 1.0f;
    VkPipelineMultisampleStateCreateInfo ms = {0};
    ms.sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO;
    ms.rasterizationSamples = VK_SAMPLE_COUNT_1_BIT;
    VkPipelineColorBlendAttachmentState blend_att = {0};
    blend_att.colorWriteMask = VK_COLOR_COMPONENT_R_BIT | VK_COLOR_COMPONENT_G_BIT
                             | VK_COLOR_COMPONENT_B_BIT | VK_COLOR_COMPONENT_A_BIT;
    VkPipelineColorBlendStateCreateInfo cb = {0};
    cb.sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO;
    cb.attachmentCount = 1;
    cb.pAttachments = &blend_att;
    VkDynamicState dyn_states[] = { VK_DYNAMIC_STATE_VIEWPORT,
                                    VK_DYNAMIC_STATE_SCISSOR };
    VkPipelineDynamicStateCreateInfo dyn = {0};
    dyn.sType = VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO;
    dyn.dynamicStateCount = 2;
    dyn.pDynamicStates = dyn_states;

    VkGraphicsPipelineCreateInfo pci;
    memset(&pci, 0, sizeof(pci));
    pci.sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO;
    pci.stageCount = 2;
    pci.pStages = stages;
    pci.pVertexInputState = &vi;
    pci.pInputAssemblyState = &ia;
    pci.pViewportState = &vp;
    pci.pRasterizationState = &rs;
    pci.pMultisampleState = &ms;
    pci.pColorBlendState = &cb;
    pci.pDynamicState = &dyn;
    pci.layout = layout;
    pci.renderPass = rp->rp;
    pci.subpass = 0;
    r = vkCreateGraphicsPipelines(dev, VK_NULL_HANDLE, 1, &pci, NULL, &p->pipe);
    if (r != VK_SUCCESS) {
        if (uniform_mapped) vkUnmapMemory(dev, uniform_mem);
        if (uniform_mem != VK_NULL_HANDLE) vkFreeMemory(dev, uniform_mem, NULL);
        if (uniform_buf != VK_NULL_HANDLE) vkDestroyBuffer(dev, uniform_buf, NULL);
        if (pool != VK_NULL_HANDLE) vkDestroyDescriptorPool(dev, pool, NULL);
        if (layout != VK_NULL_HANDLE) vkDestroyPipelineLayout(dev, layout, NULL);
        if (set_layout != VK_NULL_HANDLE) {
            vkDestroyDescriptorSetLayout(dev, set_layout, NULL);
        }
        vkDestroyShaderModule(dev, vert_mod, NULL);
        vkDestroyShaderModule(dev, frag_mod, NULL);
        char msg[160];
        snprintf(msg, sizeof(msg), "vkCreateGraphicsPipelines: %s",
                 eng_render_result_str(r));
        eng__set_last_error(msg);
        memset(p, 0, sizeof(*p));
        return 0;
    }
    vkDestroyShaderModule(dev, vert_mod, NULL);
    vkDestroyShaderModule(dev, frag_mod, NULL);

    p->layout = layout;
    p->set_layout = set_layout;
    p->pool = pool;
    p->set = set;
    p->uniform_buf = uniform_buf;
    p->uniform_mem = uniform_mem;
    p->uniform_mapped = uniform_mapped;
    return (uint64_t)(slot + 1);
}

void eng_render_pipeline_destroy(uint64_t pipeline) {
    EngRenderPipeline* p = eng_render_find_pipe(pipeline);
    if (!p) return;
    VkDevice dev = p->dev;
    if (p->uniform_mapped) vkUnmapMemory(dev, p->uniform_mem);
    if (p->uniform_mem != VK_NULL_HANDLE) vkFreeMemory(dev, p->uniform_mem, NULL);
    if (p->uniform_buf != VK_NULL_HANDLE) vkDestroyBuffer(dev, p->uniform_buf, NULL);
    if (p->pool != VK_NULL_HANDLE) vkDestroyDescriptorPool(dev, p->pool, NULL);
    if (p->layout != VK_NULL_HANDLE) vkDestroyPipelineLayout(dev, p->layout, NULL);
    if (p->set_layout != VK_NULL_HANDLE) {
        vkDestroyDescriptorSetLayout(dev, p->set_layout, NULL);
    }
    vkDestroyPipeline(dev, p->pipe, NULL);
    memset(p, 0, sizeof(*p));
}

// --- frame recording --------------------------------------------------------------

int32_t eng_render_begin_pass(uint64_t swapchain, uint64_t render_pass,
                              uint64_t framebuffer, int32_t x, int32_t y,
                              uint32_t width, uint32_t height,
                              float clear_r, float clear_g, float clear_b,
                              float clear_a) {
    const char* why = NULL;
    VkCommandBuffer cb = eng_render_frame_cb(swapchain, &why);
    EngRenderPass* rp = eng_render_find_rp(render_pass);
    EngRenderFramebuffer* fb = eng_render_find_fb(framebuffer);
    if (!cb || !rp || !fb) {
        eng__set_last_error(!cb ? why : "invalid render pass/framebuffer handle");
        return ENG_ERR_BAD_ARG;
    }
    if (width == 0 || height == 0) {
        eng__set_last_error("pass extent must be positive");
        return ENG_ERR_BAD_ARG;
    }

    VkClearValue clear;
    memset(&clear, 0, sizeof(clear));
    clear.color.float32[0] = clear_r;
    clear.color.float32[1] = clear_g;
    clear.color.float32[2] = clear_b;
    clear.color.float32[3] = clear_a;
    VkRenderPassBeginInfo bi;
    memset(&bi, 0, sizeof(bi));
    bi.sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO;
    bi.renderPass = rp->rp;
    bi.framebuffer = fb->fb;
    bi.renderArea.offset.x = x;
    bi.renderArea.offset.y = y;
    bi.renderArea.extent.width = width;
    bi.renderArea.extent.height = height;
    bi.clearValueCount = 1;
    bi.pClearValues = &clear;
    vkCmdBeginRenderPass(cb, &bi, VK_SUBPASS_CONTENTS_INLINE);

    VkViewport viewport;
    viewport.x = (float)x;
    viewport.y = (float)y;
    viewport.width = (float)width;
    viewport.height = (float)height;
    viewport.minDepth = 0.0f;
    viewport.maxDepth = 1.0f;
    vkCmdSetViewport(cb, 0, 1, &viewport);
    VkRect2D scissor;
    scissor.offset.x = x;
    scissor.offset.y = y;
    scissor.extent.width = width;
    scissor.extent.height = height;
    vkCmdSetScissor(cb, 0, 1, &scissor);
    return ENG_OK;
}

int32_t eng_render_bind_pipeline(uint64_t swapchain, uint64_t pipeline) {
    const char* why = NULL;
    VkCommandBuffer cb = eng_render_frame_cb(swapchain, &why);
    EngRenderPipeline* p = eng_render_find_pipe(pipeline);
    if (!cb || !p) {
        eng__set_last_error(!cb ? why : "invalid pipeline handle");
        return ENG_ERR_BAD_ARG;
    }
    vkCmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, p->pipe);
    if (p->set != VK_NULL_HANDLE) {
        vkCmdBindDescriptorSets(cb, VK_PIPELINE_BIND_POINT_GRAPHICS,
                                p->layout, 0, 1, &p->set, 0, NULL);
    }
    return ENG_OK;
}

int64_t eng_render_bind_uniform(uint64_t swapchain, uint64_t pipeline,
                                EngF32Slice data) {
    (void)swapchain; // CPU-side copy: no frame CB needed
    EngRenderPipeline* p = eng_render_find_pipe(pipeline);
    if (!p) {
        eng__set_last_error("invalid pipeline handle");
        return ENG_ERR_BAD_ARG;
    }
    if (!p->uniform_mapped || p->uniform_size <= 0) {
        eng__set_last_error("pipeline has no uniform buffer");
        return ENG_ERR_BAD_ARG;
    }
    if (!data.data || data.len <= 0) {
        eng__set_last_error("null/empty uniform data");
        return ENG_ERR_BAD_ARG;
    }
    int64_t bytes = data.len * (int64_t)sizeof(float);
    int64_t cap = p->uniform_size;
    int64_t n = bytes < cap ? bytes : cap;
    memcpy(p->uniform_mapped, data.data, (size_t)n);
    if (bytes > cap) {
        char msg[128];
        snprintf(msg, sizeof(msg),
                 "uniform data %lld bytes > block size %lld (truncated)",
                 (long long)bytes, (long long)cap);
        eng__set_last_error(msg);
    }
    return data.len; // floats copied (truncated to what fit)
}

int32_t eng_render_draw(uint64_t swapchain, int32_t vertex_count) {
    const char* why = NULL;
    VkCommandBuffer cb = eng_render_frame_cb(swapchain, &why);
    if (!cb) {
        eng__set_last_error(why);
        return ENG_ERR_BAD_ARG;
    }
    if (vertex_count <= 0) {
        eng__set_last_error("vertex_count must be positive");
        return ENG_ERR_BAD_ARG;
    }
    vkCmdDraw(cb, (uint32_t)vertex_count, 1, 0, 0);
    return ENG_OK;
}

int32_t eng_render_end_pass(uint64_t swapchain) {
    const char* why = NULL;
    VkCommandBuffer cb = eng_render_frame_cb(swapchain, &why);
    if (!cb) {
        eng__set_last_error(why);
        return ENG_ERR_BAD_ARG;
    }
    vkCmdEndRenderPass(cb);
    return ENG_OK;
}

// --- readback / golden screenshot (M0-T11) ------------------------------------

// MSVC flags the plain strerror as deprecated (C4996) and the shims build
// /W4 /WX; strerror_s is MSVC-only (Annex K is optional elsewhere), so
// wrap per platform. The engine is main-thread only (file header), so the
// static buffer is safe.
static const char* eng__strerror_local(int err) {
#ifdef _MSC_VER
    static char buf[64];
    if (strerror_s(buf, sizeof(buf), err) != 0) return "unknown error";
    return buf;
#else
    return strerror(err);
#endif
}

uint64_t eng_render_readback_create(uint64_t device, uint64_t swapchain,
                                    int32_t width, int32_t height) {
    VkDevice dev = eng_vk_raw_device(device);
    if (!dev) {
        eng__set_last_error("invalid device handle");
        return 0;
    }
    if (eng_vk_raw_image(swapchain, 0) == VK_NULL_HANDLE) {
        eng__set_last_error("invalid swapchain handle");
        return 0;
    }
    if (width <= 0 || height <= 0) {
        eng__set_last_error("readback extent must be positive");
        return 0;
    }
    int slot = -1;
    for (int i = 0; i < ENG_RENDER_MAX_RB; i++) {
        if (!g_rb[i].used) { slot = i; break; }
    }
    if (slot < 0) {
        eng__set_last_error("readback table full (ENG_RENDER_MAX_RB)");
        return 0;
    }

    VkBuffer buf = VK_NULL_HANDLE;
    {
        VkBufferCreateInfo bi;
        memset(&bi, 0, sizeof(bi));
        bi.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
        bi.size = (VkDeviceSize)width * (VkDeviceSize)height * 4; // RGBA8 source
        bi.usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT;
        bi.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
        VkResult r = vkCreateBuffer(dev, &bi, NULL, &buf);
        if (r != VK_SUCCESS) {
            char msg[128];
            snprintf(msg, sizeof(msg), "vkCreateBuffer: %s",
                     eng_render_result_str(r));
            eng__set_last_error(msg);
            return 0;
        }
    }

    // Host-visible staging memory + persistent mapping (same selection as
    // the uniform buffers: coherent preferred, first visible as fallback).
    VkDeviceMemory mem = VK_NULL_HANDLE;
    void* mapped = NULL;
    VkResult r = eng_render_alloc_uniform_mem(device, dev, buf,
                                              (int64_t)width * height * 4,
                                              &mem, &mapped);
    if (r != VK_SUCCESS) {
        vkDestroyBuffer(dev, buf, NULL);
        char msg[128];
        snprintf(msg, sizeof(msg), "staging allocation: %s",
                 eng_render_result_str(r));
        eng__set_last_error(msg);
        return 0;
    }

    int32_t fam = eng_vk_raw_graphics_family(device);
    if (fam < 0) {
        vkUnmapMemory(dev, mem);
        vkFreeMemory(dev, mem, NULL);
        vkDestroyBuffer(dev, buf, NULL);
        eng__set_last_error("device has no graphics queue family");
        return 0;
    }

    EngRenderReadback* p = &g_rb[slot];
    memset(p, 0, sizeof(*p));
    p->used = 1;
    p->dev = dev;
    p->buf = buf;
    p->mem = mem;
    p->mapped = mapped;
    p->size = (VkDeviceSize)width * (VkDeviceSize)height * 4;
    p->width = width;
    p->height = height;
    p->family = (uint32_t)fam;
    return (uint64_t)(slot + 1);
}

int32_t eng_render_readback_record(uint64_t readback, uint64_t swapchain,
                                   int32_t image_index) {
    EngRenderReadback* p = eng_render_find_rb(readback);
    if (!p) {
        eng__set_last_error("invalid readback handle");
        return ENG_ERR_BAD_ARG;
    }
    const char* why = NULL;
    VkCommandBuffer cb = eng_render_frame_cb(swapchain, &why);
    if (!cb) {
        eng__set_last_error(why);
        return ENG_ERR_BAD_ARG;
    }
    VkImage img = eng_vk_raw_image(swapchain, image_index);
    if (img == VK_NULL_HANDLE) {
        eng__set_last_error("invalid swapchain/image index");
        return ENG_ERR_BAD_ARG;
    }

    // EXCLUSIVE-sharing swapchain image (single graphics family — see
    // eng_vk.c's swapchain create): oldLayout != UNDEFINED, so the barrier
    // names the owning family for src and dst (no ownership transfer).
    // PRESENT_SRC is the render pass's finalLayout, so the first barrier
    // is present-ready -> transfer-src; the copy goes to the staging
    // buffer, then the image goes back for end_frame's present.
    uint32_t fam = p->family;
    VkImageMemoryBarrier b1;
    memset(&b1, 0, sizeof(b1));
    b1.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
    b1.dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT;
    b1.oldLayout = VK_IMAGE_LAYOUT_PRESENT_SRC_KHR;
    b1.newLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
    b1.image = img;
    b1.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    b1.subresourceRange.levelCount = 1;
    b1.subresourceRange.layerCount = 1;
    b1.srcQueueFamilyIndex = fam;
    b1.dstQueueFamilyIndex = fam;
    vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,
                         VK_PIPELINE_STAGE_TRANSFER_BIT, 0,
                         0, NULL, 0, NULL, 1, &b1);
    VkBufferImageCopy region;
    memset(&region, 0, sizeof(region));
    region.imageSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    region.imageSubresource.layerCount = 1;
    region.imageExtent.width = (uint32_t)p->width;
    region.imageExtent.height = (uint32_t)p->height;
    region.imageExtent.depth = 1;
    vkCmdCopyImageToBuffer(cb, img, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                           p->buf, 1, &region);
    VkImageMemoryBarrier b2;
    memset(&b2, 0, sizeof(b2));
    b2.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
    b2.srcAccessMask = VK_ACCESS_TRANSFER_READ_BIT;
    b2.oldLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
    b2.newLayout = VK_IMAGE_LAYOUT_PRESENT_SRC_KHR;
    b2.image = img;
    b2.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    b2.subresourceRange.levelCount = 1;
    b2.subresourceRange.layerCount = 1;
    b2.srcQueueFamilyIndex = fam;
    b2.dstQueueFamilyIndex = fam;
    vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TRANSFER_BIT,
                         VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, 0,
                         0, NULL, 0, NULL, 1, &b2);
    return ENG_OK;
}

int32_t eng_render_readback_save_ppm(uint64_t readback, EngStr path) {
    EngRenderReadback* p = eng_render_find_rb(readback);
    if (!p) {
        eng__set_last_error("invalid readback handle");
        return ENG_ERR_BAD_ARG;
    }
    if (!path.data || path.len <= 0 || path.len >= 512) {
        eng__set_last_error("output path must be 1..511 bytes");
        return ENG_ERR_BAD_ARG;
    }
    // Goose strings are not NUL-terminated (EngStr slice): copy into a
    // bounded buffer, the GLFW backend's title pattern.
    char path_buf[512];
    memcpy(path_buf, path.data, (size_t)path.len);
    path_buf[path.len] = '\0';

    // P6 PPM: the staging buffer is RGBA8 (the M0 swapchain format
    // preference); alpha is dropped. The mapping has been live since
    // create — the caller guarantees the recorded copy completed
    // (eng_vk_swapchain_wait_idle) before reading it here.
    FILE* f = fopen(path_buf, "wb");
    if (!f) {
        char msg[832]; // path (<= 511) + strerror + prose
        snprintf(msg, sizeof(msg), "cannot open '%s' for writing: %s",
                 path_buf, eng__strerror_local(errno));
        eng__set_last_error(msg);
        return ENG_ERR_CREATE;
    }
    if (fprintf(f, "P6\n%d %d\n255\n", p->width, p->height) < 0 ||
        ferror(f)) {
        fclose(f);
        eng__set_last_error("PPM header write failed");
        return ENG_ERR_CREATE;
    }
    size_t row_bytes = (size_t)p->width * 3;
    uint8_t* row = (uint8_t*)malloc(row_bytes ? row_bytes : 1);
    if (!row) {
        fclose(f);
        eng__set_last_error("out of memory (PPM row buffer)");
        return ENG_ERR_CREATE;
    }
    const uint8_t* px = (const uint8_t*)p->mapped;
    for (int32_t y = 0; y < p->height; y++) {
        const uint8_t* src = px + (size_t)y * (size_t)p->width * 4;
        for (int32_t x = 0; x < p->width; x++) {
            row[(size_t)x * 3 + 0] = src[(size_t)x * 4 + 0];
            row[(size_t)x * 3 + 1] = src[(size_t)x * 4 + 1];
            row[(size_t)x * 3 + 2] = src[(size_t)x * 4 + 2];
        }
        if (fwrite(row, 1, row_bytes, f) != row_bytes) {
            free(row);
            fclose(f);
            eng__set_last_error("PPM pixel write failed");
            return ENG_ERR_CREATE;
        }
    }
    free(row);
    if (fclose(f) != 0) {
        eng__set_last_error("PPM close failed");
        return ENG_ERR_CREATE;
    }
    return ENG_OK;
}

void eng_render_readback_destroy(uint64_t readback) {
    EngRenderReadback* p = eng_render_find_rb(readback);
    if (!p) return; // invalid/double-destroy: safe no-op
    vkUnmapMemory(p->dev, p->mem);
    vkFreeMemory(p->dev, p->mem, NULL);
    vkDestroyBuffer(p->dev, p->buf, NULL);
    memset(p, 0, sizeof(*p));
}

#endif // ENGINE_HAS_VULKAN