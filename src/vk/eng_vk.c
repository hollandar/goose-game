// Engine Vulkan device shim — M0-T6/T7 (PLAN.md; R-REN-1, R-PLAT-4).
//
// Two compile modes (CMakeLists.txt picks):
//   * ENGINE_HAS_VULKAN — the Vulkan loader (libvulkan) was found at
//     configure time; the real implementation below compiles in.
//   * otherwise — every entry point takes a graceful no-loader path
//     (ENG_ERR_NO_VULKAN + eng_last_error message), so programs and tests
//     link and run on machines without a Vulkan runtime. Same
//     machine-independence pattern as the headless window stub.
//
// On top of that, ENGINE_GLFW_VK (loader AND the GLFW target present)
// adds window surfaces via glfwCreateWindowSurface (M0-T7). Headless
// surfaces (VK_EXT_headless_surface) only need the loader.
//
// Main-thread only (engine.build sidecar), like every shim here.
#include "eng_vk.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef ENGINE_HAS_VULKAN
#include <vulkan/vulkan.h>
#endif

// GLFW's Vulkan integration (M0-T7): glfw3.h must see GLFW_INCLUDE_VULKAN
// before it pulls in the Vulkan types; eng_window_glfw.c compiles with
// GLFW_INCLUDE_NONE, this TU with the Vulkan flavor (per-TU defines).
// NOTE: GLFW 3.5.1's default-GL include branch does NOT check
// GLFW_INCLUDE_VULKAN — both defines are required to keep GL/gl.h out
// (verified against the pinned 3.5.1 header).
#if defined(ENGINE_HAS_VULKAN) && defined(ENGINE_GLFW_VK)
#define GLFW_INCLUDE_VULKAN
#define GLFW_INCLUDE_NONE
#include <GLFW/glfw3.h>
#endif

// eng_vk_raw.h carries the frames-in-flight constant shared with
// eng_render (per-frame uniform buffers / descriptor sets) and the raw
// accessor declarations implemented at the bottom of this file.
#include "eng_vk_raw.h"

#define ENG_VK_MAX_INSTANCES 4
#define ENG_VK_MAX_DEVICES   4
#define ENG_VK_MAX_PHYS      16 // physical devices probed per selection
#define ENG_VK_MAX_SURFACES  4
#define ENG_VK_MAX_SWAPCHAINS 8
#define ENG_VK_MAX_SC_IMAGES 16 // swapchain images stored per swapchain

// M0-T8: frames in flight (K = ENG_VK_FRAMES_IN_FLIGHT, eng_vk_raw.h).
// The CPU runs at most this many frames ahead of the GPU; each has its
// own acquire/present semaphore pair + fence so a slot can be reused the
// moment its fence signals. K=2 is the canonical choice (one frame
// rendering while the previous presents); see DESIGN §9.

// --- tables (1-based handles; 0 = invalid) --------------------------------------

typedef struct EngVkInstance {
    int32_t used;
#ifdef ENGINE_HAS_VULKAN
    VkInstance inst;
    int32_t validation;      // as requested at create
    int32_t messenger;       // debug messenger active
    int32_t error_count;     // messenger errors so far (validation gate)
    int32_t headless_ext;    // VK_EXT_headless_surface enabled at create
    PFN_vkDestroyDebugUtilsMessengerEXT destroy_messenger;
    VkDebugUtilsMessengerEXT messenger_ext;
#endif
} EngVkInstance;

typedef struct EngVkDevice {
    int32_t used;
    uint64_t inst_handle;    // owning instance (cascade on instance destroy)
#ifdef ENGINE_HAS_VULKAN
    VkDevice dev;
    VkPhysicalDevice pd;     // the selected physical device
    VkQueue queue;           // graphics queue (M1-T2: eng_render submits
                             // texture uploads outside the frame window)
    int32_t graphics_family; // -1 = none (cannot happen: selection requires it)
    int32_t compute_family;  // -1 = none
#endif
} EngVkDevice;

// M0-T7: surfaces and swapchains. Both tables cascade-destroy with their
// instance (vkDestroyInstance with live objects is a validation error).
typedef struct EngVkSurface {
    int32_t used;
    uint64_t inst_handle;
#ifdef ENGINE_HAS_VULKAN
    VkSurfaceKHR surf;
    int32_t headless;        // 1 = VK_EXT_headless_surface (no window)
#endif
} EngVkSurface;

typedef struct EngVkSwapchain {
    int32_t used;
    uint64_t inst_handle;
#ifdef ENGINE_HAS_VULKAN
    VkSwapchainKHR sc;
    VkDevice dev;            // owning logical device (destroy order)
    VkQueue queue;           // graphics queue (present target)
    VkSurfaceKHR surf;       // for recreate (extent/format re-query)
    VkPhysicalDevice pd;
    int32_t graphics_family;
    int32_t headless;        // 1 = VK_EXT_headless_surface (see begin_frame)
    VkSemaphore acquire_sem; // T7 acquire/present pair (empty submit path)
    VkSemaphore present_sem;
    // M0-T9: actual swapchain images (vkGetSwapchainImagesKHR at create +
    // recreate; info.image_count tracks the real count) and the frame
    // command-buffer machinery: one command pool + one primary command
    // buffer per frames-in-flight slot. begin_frame resets + begins the
    // slot's buffer (recording state); eng_render_* records into it;
    // end_frame ends + submits it.
    VkImage images[ENG_VK_MAX_SC_IMAGES];
    int32_t n_images;
    VkCommandPool cmd_pool;
    VkCommandBuffer frame_cb[ENG_VK_FRAMES_IN_FLIGHT];
    // M0-T8 frame-in-flight slots. K=2: the CPU runs at most two frames
    // ahead of the GPU. Each slot owns the semaphore pair + fence that
    // frame's acquire/submit/present use; reusing a slot K frames later is
    // gated on its fence having signalled (the GPU finished that frame),
    // so its command buffer (above) is free to reset + re-record.
    VkSemaphore frame_acquire_sem[ENG_VK_FRAMES_IN_FLIGHT];
    VkSemaphore frame_present_sem[ENG_VK_FRAMES_IN_FLIGHT];
    VkFence     frame_fence[ENG_VK_FRAMES_IN_FLIGHT];
    int32_t     frame_pending[ENG_VK_FRAMES_IN_FLIGHT]; // 1 = slot has an unwaited submit
    int32_t     frame_index;   // monotonically increasing; slot = % K
    int32_t     current_slot;  // slot begin_frame last selected (end_frame uses it)
    int32_t     current_image; // image index acquired for current_slot
    EngVkSwapchainInfo info; // last-known flat state (extent, format, ...)
    int32_t suboptimal;      // last acquire/present said SUBOPTIMAL
    // M6-T11 (R-EDIT-10): the GPU timestamp queries — two per
    // frames-in-flight slot (frame start + end; the pool outlives
    // recreates like the command pool does). begin_frame stamps the
    // start + resolves the slot's PREVIOUS frame (its fence was just
    // waited on, so the results are available — a pure CPU read, no
    // staging buffer, no extra submit; the value is K frames fresh,
    // the pipelining floor). end_frame stamps the end. ts_ok = 0 when
    // the device reports no timestamp support (timestampPeriod == 0)
    // or the pool creation failed — every read degrades to -1.
    VkQueryPool ts_pool;
    double      ts_period_ns;    // ns per timestamp tick (0 = unknown)
    int32_t     ts_ok;           // 1 = the pool is live
    int32_t     ts_valid[ENG_VK_FRAMES_IN_FLIGHT]; // slot stamped at least once
    int64_t     gpu_ns_resolved; // last begin_frame's resolved GPU ns (-1)
#endif
} EngVkSwapchain;

static EngVkInstance   g_inst[ENG_VK_MAX_INSTANCES];
static EngVkDevice     g_dev[ENG_VK_MAX_DEVICES];
static EngVkSurface    g_surf[ENG_VK_MAX_SURFACES];
static EngVkSwapchain  g_sc[ENG_VK_MAX_SWAPCHAINS];

#ifdef ENGINE_HAS_VULKAN

static EngVkInstance* eng_vk_find_inst(uint64_t handle) {
    if (handle == 0 || handle > ENG_VK_MAX_INSTANCES) return NULL;
    EngVkInstance* vi = &g_inst[handle - 1];
    return vi->used ? vi : NULL;
}

static EngVkDevice* eng_vk_find_dev(uint64_t handle) {
    if (handle == 0 || handle > ENG_VK_MAX_DEVICES) return NULL;
    EngVkDevice* vd = &g_dev[handle - 1];
    return vd->used ? vd : NULL;
}

static EngVkSurface* eng_vk_find_surf(uint64_t handle) {
    if (handle == 0 || handle > ENG_VK_MAX_SURFACES) return NULL;
    EngVkSurface* vs = &g_surf[handle - 1];
    return vs->used ? vs : NULL;
}

static EngVkSwapchain* eng_vk_find_sc(uint64_t handle) {
    if (handle == 0 || handle > ENG_VK_MAX_SWAPCHAINS) return NULL;
    EngVkSwapchain* vs = &g_sc[handle - 1];
    return vs->used ? vs : NULL;
}

// --- Vulkan-side helpers ---------------------------------------------------------

static const char* eng_vk_result_str(VkResult r) {
    switch (r) {
        case VK_SUCCESS:                        return "VK_SUCCESS";
        case VK_NOT_READY:                      return "VK_NOT_READY";
        case VK_TIMEOUT:                        return "VK_TIMEOUT";
        case VK_EVENT_SET:                      return "VK_EVENT_SET";
        case VK_EVENT_RESET:                    return "VK_EVENT_RESET";
        case VK_INCOMPLETE:                     return "VK_INCOMPLETE";
        case VK_ERROR_OUT_OF_HOST_MEMORY:       return "VK_ERROR_OUT_OF_HOST_MEMORY";
        case VK_ERROR_OUT_OF_DEVICE_MEMORY:     return "VK_ERROR_OUT_OF_DEVICE_MEMORY";
        case VK_ERROR_INITIALIZATION_FAILED:    return "VK_ERROR_INITIALIZATION_FAILED";
        case VK_ERROR_DEVICE_LOST:              return "VK_ERROR_DEVICE_LOST";
        case VK_ERROR_LAYER_NOT_PRESENT:        return "VK_ERROR_LAYER_NOT_PRESENT";
        case VK_ERROR_EXTENSION_NOT_PRESENT:    return "VK_ERROR_EXTENSION_NOT_PRESENT";
        case VK_ERROR_FEATURE_NOT_PRESENT:      return "VK_ERROR_FEATURE_NOT_PRESENT";
        case VK_ERROR_INCOMPATIBLE_DRIVER:      return "VK_ERROR_INCOMPATIBLE_DRIVER";
        case VK_ERROR_TOO_MANY_OBJECTS:         return "VK_ERROR_TOO_MANY_OBJECTS";
        case VK_ERROR_FORMAT_NOT_SUPPORTED:     return "VK_ERROR_FORMAT_NOT_SUPPORTED";
        case VK_ERROR_FRAGMENTED_POOL:          return "VK_ERROR_FRAGMENTED_POOL";
        case VK_ERROR_UNKNOWN:                  return "VK_ERROR_UNKNOWN";
        default: break;
    }
    static char buf[32]; // main-thread only
    snprintf(buf, sizeof(buf), "VkResult(%d)", (int)r);
    return buf;
}

static VKAPI_ATTR VkBool32 VKAPI_CALL eng_vk_messenger_cb(
    VkDebugUtilsMessageSeverityFlagBitsEXT severity,
    VkDebugUtilsMessageTypeFlagsEXT type,
    const VkDebugUtilsMessengerCallbackDataEXT* data,
    void* user_data) {
    (void)type;
    EngVkInstance* vi = (EngVkInstance*)user_data;
    if (severity >= VK_DEBUG_UTILS_MESSAGE_SEVERITY_ERROR_BIT_EXT) {
        vi->error_count++;
    }
    // Warnings and errors go to stderr; the engine log facade (M1) will
    // route these through the same channel.
    if (severity >= VK_DEBUG_UTILS_MESSAGE_SEVERITY_WARNING_BIT_EXT && data && data->pMessage) {
        fprintf(stderr, "[vulkan] %s\n", data->pMessage);
    }
    return VK_FALSE;
}

static int eng_vk_has_instance_layer(const char* name) {
    uint32_t n = 0;
    vkEnumerateInstanceLayerProperties(&n, NULL);
    static VkLayerProperties props[32]; // main-thread only; layer counts are small
    if (n > 32) n = 32;
    if (vkEnumerateInstanceLayerProperties(&n, props) != VK_SUCCESS) return 0;
    for (uint32_t i = 0; i < n; i++) {
        if (strcmp(props[i].layerName, name) == 0) return 1;
    }
    return 0;
}

static int eng_vk_has_instance_extension(const char* name) {
    uint32_t n = 0;
    if (vkEnumerateInstanceExtensionProperties(NULL, &n, NULL) != VK_SUCCESS
        || n == 0) {
        return 0;
    }
    // Enumerate the full count: a capped static buffer (the old 64-slot
    // version) gets VK_INCOMPLETE and can miss extensions beyond the cap.
    VkExtensionProperties* props =
        (VkExtensionProperties*)malloc((size_t)n * sizeof(*props));
    if (!props) return 0;
    VkResult r = vkEnumerateInstanceExtensionProperties(NULL, &n, props);
    int found = 0;
    if (r == VK_SUCCESS || r == VK_INCOMPLETE) {
        for (uint32_t i = 0; i < n; i++) {
            if (strcmp(props[i].extensionName, name) == 0) { found = 1; break; }
        }
    }
    free(props);
    return found;
}

// First family with the given flag, or -1.
static int32_t eng_vk_family_with(VkPhysicalDevice pd, VkQueueFlags flag) {
    uint32_t n = 0;
    vkGetPhysicalDeviceQueueFamilyProperties(pd, &n, NULL);
    static VkQueueFamilyProperties qfp[8]; // families are few in practice
    if (n == 0) return -1;
    if (n > 8) n = 8;
    vkGetPhysicalDeviceQueueFamilyProperties(pd, &n, qfp); // returns void
    for (uint32_t i = 0; i < n; i++) {
        if (qfp[i].queueFlags & flag) return (int32_t)i;
    }
    return -1;
}

#endif // ENGINE_HAS_VULKAN

// --- Instance ---------------------------------------------------------------------

uint64_t eng_vk_instance_create(int32_t validation) {
#ifndef ENGINE_HAS_VULKAN
    (void)validation;
    eng__set_last_error("Vulkan loader not linked (no libvulkan found at configure time)");
    return 0;
#else
    int slot = -1;
    for (int i = 0; i < ENG_VK_MAX_INSTANCES; i++) {
        if (!g_inst[i].used) { slot = i; break; }
    }
    if (slot < 0) {
        eng__set_last_error("instance table full (ENG_VK_MAX_INSTANCES)");
        return 0;
    }

    // Validation is best-effort: missing layer or extension degrades to a
    // note on stderr, never a failure (CI images vary).
    //
    // Extension list (M0-T7): VK_EXT_debug_utils when validation is asked
    // for and available; the GLFW-required platform surface extensions
    // (glfwGetRequiredInstanceExtensions — always includes VK_KHR_surface;
    // needed by glfwCreateWindowSurface, so the window must be created
    // before this call for GLFW to have probed its platform); and
    // VK_EXT_headless_surface for offscreen surfaces when the loader
    // exposes it.
    const char* exts[8];
    uint32_t ext_count = 0;
    int debug_ext_on = 0;
    if (validation && eng_vk_has_instance_extension(VK_EXT_DEBUG_UTILS_EXTENSION_NAME)) {
        exts[ext_count++] = VK_EXT_DEBUG_UTILS_EXTENSION_NAME;
        debug_ext_on = 1;
    } else if (validation) {
        fprintf(stderr,
            "[vulkan] validation requested but extension VK_EXT_debug_utils "
            "is absent — continuing without it\n");
    }
#if defined(ENGINE_GLFW_VK)
    {
        uint32_t glfw_count = 0;
        const char** glfw_exts = glfwGetRequiredInstanceExtensions(&glfw_count);
        for (uint32_t i = 0; i < glfw_count && ext_count < 8; i++) {
            exts[ext_count++] = glfw_exts[i];
        }
    }
#endif
    // VK_KHR_surface underpins every surface/swapchain query (formats,
    // capabilities, present modes, support) — including the headless
    // offscreen path, which needs no window system. GLFW's required list
    // already contains it when built with GLFW; add it only if absent, so
    // headless swapchains work on machines without X11/Wayland headers
    // (M0-T9: the offscreen render test's dev-machine path).
    int surface_on = 0;
    for (uint32_t i = 0; i < ext_count; i++) {
        if (strcmp(exts[i], VK_KHR_SURFACE_EXTENSION_NAME) == 0) { surface_on = 1; break; }
    }
    if (!surface_on && eng_vk_has_instance_extension(VK_KHR_SURFACE_EXTENSION_NAME)
        && ext_count < 8) {
        exts[ext_count++] = VK_KHR_SURFACE_EXTENSION_NAME;
    }
    int headless_on = 0;
    if (eng_vk_has_instance_extension(VK_EXT_HEADLESS_SURFACE_EXTENSION_NAME)
        && ext_count < 8) {
        exts[ext_count++] = VK_EXT_HEADLESS_SURFACE_EXTENSION_NAME;
        headless_on = 1;
    }

    // Validation layer (separate from extensions; best-effort as above).
    const char* layers[1] = { "VK_LAYER_KHRONOS_validation" };
    uint32_t layer_count = 0;
    if (validation && eng_vk_has_instance_layer(layers[0])) {
        layer_count = 1;
    } else if (validation) {
        fprintf(stderr,
            "[vulkan] validation requested but layer VK_LAYER_KHRONOS_validation "
            "is absent — continuing without it\n");
    }

    VkApplicationInfo app;
    memset(&app, 0, sizeof(app));
    app.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO;
    // The shaders are SPIR-V 1.5 (ADR-02), which needs Vulkan 1.2. A 1.0
    // loader lacks vkEnumerateInstanceVersion and rejects anything newer.
    app.apiVersion = VK_API_VERSION_1_0;
    PFN_vkEnumerateInstanceVersion enum_version =
        (PFN_vkEnumerateInstanceVersion)vkGetInstanceProcAddr(
            NULL, "vkEnumerateInstanceVersion");
    uint32_t loader_version = 0;
    if (enum_version && enum_version(&loader_version) == VK_SUCCESS &&
        loader_version >= VK_API_VERSION_1_1) {
        app.apiVersion = loader_version < VK_API_VERSION_1_2
                             ? loader_version : VK_API_VERSION_1_2;
    }

    VkInstanceCreateInfo ci;
    memset(&ci, 0, sizeof(ci));
    ci.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
    ci.pApplicationInfo = &app;
    ci.enabledLayerCount = layer_count;
    ci.ppEnabledLayerNames = layers;
    // The loader hides portability drivers such as MoltenVK unless opted in.
    if (ext_count < 8 && eng_vk_has_instance_extension(VK_KHR_PORTABILITY_ENUMERATION_EXTENSION_NAME)) {
        exts[ext_count++] = VK_KHR_PORTABILITY_ENUMERATION_EXTENSION_NAME;
        ci.flags |= VK_INSTANCE_CREATE_ENUMERATE_PORTABILITY_BIT_KHR;
    }
    if (ext_count < 8 && eng_vk_has_instance_extension(VK_KHR_GET_PHYSICAL_DEVICE_PROPERTIES_2_EXTENSION_NAME)) {
        exts[ext_count++] = VK_KHR_GET_PHYSICAL_DEVICE_PROPERTIES_2_EXTENSION_NAME;
    }
    ci.enabledExtensionCount = ext_count;
    ci.ppEnabledExtensionNames = exts;

    VkInstance inst = VK_NULL_HANDLE;
    VkResult r = vkCreateInstance(&ci, NULL, &inst);
    if (r != VK_SUCCESS) {
        char msg[128];
        snprintf(msg, sizeof(msg), "vkCreateInstance: %s", eng_vk_result_str(r));
        eng__set_last_error(msg);
        return 0;
    }

    EngVkInstance* vi = &g_inst[slot];
    memset(vi, 0, sizeof(*vi));
    vi->used = 1;
    vi->inst = inst;
    vi->validation = validation;
    vi->headless_ext = headless_on;

    if (debug_ext_on) {
        PFN_vkCreateDebugUtilsMessengerEXT create = (PFN_vkCreateDebugUtilsMessengerEXT)
            (intptr_t)vkGetInstanceProcAddr(inst, "vkCreateDebugUtilsMessengerEXT");
        if (create) {
            VkDebugUtilsMessengerCreateInfoEXT mci;
            memset(&mci, 0, sizeof(mci));
            mci.sType = VK_STRUCTURE_TYPE_DEBUG_UTILS_MESSENGER_CREATE_INFO_EXT;
            mci.messageSeverity = VK_DEBUG_UTILS_MESSAGE_SEVERITY_WARNING_BIT_EXT |
                                  VK_DEBUG_UTILS_MESSAGE_SEVERITY_ERROR_BIT_EXT;
            mci.messageType = VK_DEBUG_UTILS_MESSAGE_TYPE_GENERAL_BIT_EXT |
                              VK_DEBUG_UTILS_MESSAGE_TYPE_VALIDATION_BIT_EXT |
                              VK_DEBUG_UTILS_MESSAGE_TYPE_PERFORMANCE_BIT_EXT;
            mci.pfnUserCallback = eng_vk_messenger_cb;
            mci.pUserData = vi;
            VkDebugUtilsMessengerEXT m = VK_NULL_HANDLE;
            if (create(inst, &mci, NULL, &m) == VK_SUCCESS) {
                vi->messenger_ext = m;
                vi->messenger = 1;
                vi->destroy_messenger = (PFN_vkDestroyDebugUtilsMessengerEXT)
                    (intptr_t)vkGetInstanceProcAddr(inst, "vkDestroyDebugUtilsMessengerEXT");
            }
        }
    }
    return (uint64_t)(slot + 1);
#endif
}

void eng_vk_instance_destroy(uint64_t instance) {
#ifdef ENGINE_HAS_VULKAN
    EngVkInstance* vi = eng_vk_find_inst(instance);
    if (!vi) return; // invalid/double-destroy: safe no-op
    // Cascade: swapchains (need the device alive) -> devices -> surfaces ->
    // messenger -> instance.vkDestroyInstance with live objects is a
    // validation error, so tests that destroy explicitly still pass through
    // here as safe no-ops (the tables are already cleared).
    for (int i = 0; i < ENG_VK_MAX_SWAPCHAINS; i++) {
        if (g_sc[i].used && g_sc[i].inst_handle == instance) {
            if (g_sc[i].sc != VK_NULL_HANDLE) {
                vkDestroySwapchainKHR(g_sc[i].dev, g_sc[i].sc, NULL);
            }
            vkDestroySemaphore(g_sc[i].dev, g_sc[i].acquire_sem, NULL);
            vkDestroySemaphore(g_sc[i].dev, g_sc[i].present_sem, NULL);
            memset(&g_sc[i], 0, sizeof(g_sc[i]));
        }
    }
    for (int i = 0; i < ENG_VK_MAX_DEVICES; i++) {
        if (g_dev[i].used && g_dev[i].inst_handle == instance) {
            vkDestroyDevice(g_dev[i].dev, NULL);
            memset(&g_dev[i], 0, sizeof(g_dev[i]));
        }
    }
    for (int i = 0; i < ENG_VK_MAX_SURFACES; i++) {
        if (g_surf[i].used && g_surf[i].inst_handle == instance) {
            vkDestroySurfaceKHR(vi->inst, g_surf[i].surf, NULL);
            memset(&g_surf[i], 0, sizeof(g_surf[i]));
        }
    }
    if (vi->messenger && vi->destroy_messenger) {
        vi->destroy_messenger(vi->inst, vi->messenger_ext, NULL);
    }
    vkDestroyInstance(vi->inst, NULL);
#else
    (void)instance;
#endif
    if (instance >= 1 && instance <= ENG_VK_MAX_INSTANCES) {
        memset(&g_inst[instance - 1], 0, sizeof(g_inst[0]));
    }
}

int32_t eng_vk_physical_count(uint64_t instance) {
#ifndef ENGINE_HAS_VULKAN
    (void)instance;
    return ENG_ERR_NO_VULKAN;
#else
    EngVkInstance* vi = eng_vk_find_inst(instance);
    if (!vi) return ENG_ERR_BAD_ARG;
    uint32_t n = 0;
    vkEnumeratePhysicalDevices(vi->inst, &n, NULL);
    return (int32_t)n;
#endif
}

// --- Device -------------------------------------------------------------------------

uint64_t eng_vk_device_create(uint64_t instance, EngStr device_pref) {
#ifndef ENGINE_HAS_VULKAN
    (void)instance; (void)device_pref;
    eng__set_last_error("Vulkan loader not linked (no libvulkan found at configure time)");
    return 0;
#else
    EngVkInstance* vi = eng_vk_find_inst(instance);
    if (!vi) {
        eng__set_last_error("invalid instance handle");
        return 0;
    }

    uint32_t phys_count = 0;
    vkEnumeratePhysicalDevices(vi->inst, &phys_count, NULL);
    if (phys_count == 0) {
        eng__set_last_error("no Vulkan physical device (no ICD installed?)");
        return 0;
    }

    static VkPhysicalDevice phys[ENG_VK_MAX_PHYS]; // main-thread only
    uint32_t got = phys_count < ENG_VK_MAX_PHYS ? phys_count : ENG_VK_MAX_PHYS;
    if (vkEnumeratePhysicalDevices(vi->inst, &got, phys) != VK_SUCCESS) {
        eng__set_last_error("vkEnumeratePhysicalDevices failed on the second call");
        return 0;
    }

    // --- selection -------------------------------------------------------------
    int chosen = -1;
    int32_t gfx = -1;
    if (device_pref.data && device_pref.len > 0) {
        // Override: substring match against device names (the slice is not
        // NUL-terminated, so copy into a bounded buffer first).
        char pref[256];
        int64_t plen = device_pref.len < 255 ? device_pref.len : 255;
        memcpy(pref, device_pref.data, (size_t)plen);
        pref[plen] = '\0';
        for (uint32_t i = 0; i < got; i++) {
            VkPhysicalDeviceProperties p;
            vkGetPhysicalDeviceProperties(phys[i], &p);
            if (strstr(p.deviceName, pref) != NULL) {
                int32_t f = eng_vk_family_with(phys[i], VK_QUEUE_GRAPHICS_BIT);
                if (f >= 0) { chosen = (int)i; gfx = f; break; }
            }
        }
        if (chosen < 0) {
            char msg[384];
            snprintf(msg, sizeof(msg),
                     "no Vulkan device matching '%s' (%u probed, need a graphics queue)",
                     pref, got);
            eng__set_last_error(msg);
            return 0;
        }
    } else {
        // Fallback: type preference — discrete first, then integrated,
        // virtual, cpu, other; each must have a graphics queue.
        static const VkPhysicalDeviceType order[5] = {
            VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU,
            VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU,
            VK_PHYSICAL_DEVICE_TYPE_VIRTUAL_GPU,
            VK_PHYSICAL_DEVICE_TYPE_CPU,
            VK_PHYSICAL_DEVICE_TYPE_OTHER,
        };
        for (int t = 0; t < 5 && chosen < 0; t++) {
            for (uint32_t i = 0; i < got; i++) {
                VkPhysicalDeviceProperties p;
                vkGetPhysicalDeviceProperties(phys[i], &p);
                if (p.deviceType == order[t]) {
                    int32_t f = eng_vk_family_with(phys[i], VK_QUEUE_GRAPHICS_BIT);
                    if (f >= 0) { chosen = (int)i; gfx = f; break; }
                }
            }
        }
        if (chosen < 0) {
            eng__set_last_error("no Vulkan device with a graphics queue");
            return 0;
        }
    }

    int32_t compute = eng_vk_family_with(phys[chosen], VK_QUEUE_COMPUTE_BIT);

    // --- logical device (graphics + compute when distinct) -----------------------
    VkDeviceQueueCreateInfo qc[2];
    uint32_t qc_count = 0;
    const float prio = 1.0f;

    memset(&qc[qc_count], 0, sizeof(qc[0]));
    qc[qc_count].sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO;
    qc[qc_count].queueFamilyIndex = (uint32_t)gfx;
    qc[qc_count].queueCount = 1;
    qc[qc_count].pQueuePriorities = &prio;
    qc_count++;

    if (compute >= 0 && compute != gfx) {
        memset(&qc[qc_count], 0, sizeof(qc[0]));
        qc[qc_count].sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO;
        qc[qc_count].queueFamilyIndex = (uint32_t)compute;
        qc[qc_count].queueCount = 1;
        qc[qc_count].pQueuePriorities = &prio;
        qc_count++;
    }

    // VK_KHR_swapchain on the logical device: every swapchain (windowed or
    // headless) needs it — without it vkCreateSwapchainKHR hits a NULL
    // driver dispatch (M0-T9 fix; previously the device was created with no
    // extensions at all). Enable only when the physical device offers it.
    // NOTE: enumerate with the full count — a capped second call returns
    // VK_INCOMPLETE, and software devices (llvmpipe) expose far more than
    // a small fixed buffer holds.
    const char* dev_exts[2];
    uint32_t dev_ext_count = 0;
    {
        uint32_t n = 0;
        if (vkEnumerateDeviceExtensionProperties(phys[chosen], NULL, &n, NULL)
                == VK_SUCCESS && n > 0) {
            VkExtensionProperties* eps = (VkExtensionProperties*)malloc(
                (size_t)n * sizeof(*eps));
            if (eps) {
                VkResult r = vkEnumerateDeviceExtensionProperties(
                    phys[chosen], NULL, &n, eps);
                if (r == VK_SUCCESS || r == VK_INCOMPLETE) {
                    for (uint32_t i = 0; i < n; i++) {
                        if (strcmp(eps[i].extensionName,
                                   VK_KHR_SWAPCHAIN_EXTENSION_NAME) == 0) {
                            dev_exts[dev_ext_count++] = VK_KHR_SWAPCHAIN_EXTENSION_NAME;
                        } else if (strcmp(eps[i].extensionName, "VK_KHR_portability_subset") == 0) {
                            // Required when advertised. Header token is beta-gated.
                            dev_exts[dev_ext_count++] = "VK_KHR_portability_subset";
                        }
                    }
                }
                free(eps);
            }
        }
    }

    // samplerAnisotropy (M1-T2 samplers): enable only what the physical
    // device reports — everything else stays off exactly as before (the
    // field was NULL, i.e. no features enabled).
    VkPhysicalDeviceFeatures pd_feats;
    memset(&pd_feats, 0, sizeof(pd_feats));
    vkGetPhysicalDeviceFeatures(phys[chosen], &pd_feats);
    VkPhysicalDeviceFeatures dev_feats;
    memset(&dev_feats, 0, sizeof(dev_feats));
    dev_feats.samplerAnisotropy = pd_feats.samplerAnisotropy;

    VkDeviceCreateInfo dci;
    memset(&dci, 0, sizeof(dci));
    dci.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO;
    dci.queueCreateInfoCount = qc_count;
    dci.pQueueCreateInfos = qc;
    dci.enabledExtensionCount = dev_ext_count;
    dci.ppEnabledExtensionNames = dev_exts;
    dci.pEnabledFeatures = &dev_feats;

    VkDevice dev = VK_NULL_HANDLE;
    VkResult r = vkCreateDevice(phys[chosen], &dci, NULL, &dev);
    if (r != VK_SUCCESS) {
        char msg[128];
        snprintf(msg, sizeof(msg), "vkCreateDevice: %s", eng_vk_result_str(r));
        eng__set_last_error(msg);
        return 0;
    }

    int slot = -1;
    for (int i = 0; i < ENG_VK_MAX_DEVICES; i++) {
        if (!g_dev[i].used) { slot = i; break; }
    }
    if (slot < 0) {
        vkDestroyDevice(dev, NULL);
        eng__set_last_error("device table full (ENG_VK_MAX_DEVICES)");
        return 0;
    }

    EngVkDevice* vd = &g_dev[slot];
    memset(vd, 0, sizeof(*vd));
    vd->used = 1;
    vd->inst_handle = instance;
    vd->dev = dev;
    vd->pd = phys[chosen];
    vd->graphics_family = gfx;
    vd->compute_family = compute;
    // Graphics queue for submissions outside the frame window (eng_render's
    // texture-upload ring, M1-T2). Same family the swapchain presents on.
    vkGetDeviceQueue(dev, (uint32_t)gfx, 0, &vd->queue);
    return (uint64_t)(slot + 1);
#endif
}

void eng_vk_device_destroy(uint64_t device) {
#ifdef ENGINE_HAS_VULKAN
    EngVkDevice* vd = eng_vk_find_dev(device);
    if (!vd) return; // invalid/double-destroy: safe no-op
    vkDestroyDevice(vd->dev, NULL);
#else
    (void)device;
#endif
    if (device >= 1 && device <= ENG_VK_MAX_DEVICES) {
        memset(&g_dev[device - 1], 0, sizeof(g_dev[0]));
    }
}

int32_t eng_vk_device_info(uint64_t device, EngVkDeviceInfo* out) {
#ifndef ENGINE_HAS_VULKAN
    (void)device; (void)out;
    return ENG_ERR_NO_VULKAN;
#else
    EngVkDevice* vd = eng_vk_find_dev(device);
    if (!vd || !out) return ENG_ERR_BAD_ARG;

    VkPhysicalDeviceProperties p;
    vkGetPhysicalDeviceProperties(vd->pd, &p);
    out->api_version = p.apiVersion; // raw VK version word (major<<22|minor<<12|patch)
    out->vendor_id = p.vendorID;
    out->device_id = p.deviceID;
    out->device_type = (uint32_t)p.deviceType;
    out->graphics_family = vd->graphics_family;
    out->present_family = -1; // no surface until M0-T7
    out->compute_family = vd->compute_family;
    uint32_t n = 0;
    vkGetPhysicalDeviceQueueFamilyProperties(vd->pd, &n, NULL);
    out->queue_family_count = (int32_t)n;
    return ENG_OK;
#endif
}

int64_t eng_vk_device_name(uint64_t device, EngU8Slice out) {
#ifndef ENGINE_HAS_VULKAN
    (void)device; (void)out;
    return 0;
#else
    EngVkDevice* vd = eng_vk_find_dev(device);
    if (!vd) return 0;
    VkPhysicalDeviceProperties p;
    vkGetPhysicalDeviceProperties(vd->pd, &p);
    size_t full = strlen(p.deviceName);
    if (out.data) {
        size_t n = full < (size_t)out.len ? full : (size_t)out.len;
        if (n > 0) memcpy(out.data, p.deviceName, n);
    }
    return (int64_t)full;
#endif
}

int32_t eng_vk_validation_errors(uint64_t instance) {
#ifndef ENGINE_HAS_VULKAN
    (void)instance;
    return 0;
#else
    EngVkInstance* vi = eng_vk_find_inst(instance);
    return vi ? vi->error_count : ENG_ERR_BAD_ARG;
#endif
}

// --- Surface (M0-T7) -----------------------------------------------------------

int32_t eng_vk_window_surface_supported(void) {
#if defined(ENGINE_HAS_VULKAN) && defined(ENGINE_GLFW_VK)
    return 1;
#else
    return 0;
#endif
}

uint64_t eng_vk_surface_create(uint64_t instance, uint64_t window) {
#ifndef ENGINE_HAS_VULKAN
    (void)instance; (void)window;
    eng__set_last_error("Vulkan loader not linked (no libvulkan found at configure time)");
    return 0;
#elif !defined(ENGINE_GLFW_VK)
    (void)instance; (void)window;
    eng__set_last_error("window surfaces need the GLFW+Vulkan build "
                        "(ENGINE_GLFW_VK); use eng_vk_headless_surface_create");
    return 0;
#else
    EngVkInstance* vi = eng_vk_find_inst(instance);
    if (!vi) {
        eng__set_last_error("invalid instance handle");
        return 0;
    }
    GLFWwindow* win = (GLFWwindow*)eng_window_native(window);
    if (!win) {
        eng__set_last_error("window handle invalid, or the headless window "
                            "stub is linked (no native window to surface)");
        return 0;
    }
    int slot = -1;
    for (int i = 0; i < ENG_VK_MAX_SURFACES; i++) {
        if (!g_surf[i].used) { slot = i; break; }
    }
    if (slot < 0) {
        eng__set_last_error("surface table full (ENG_VK_MAX_SURFACES)");
        return 0;
    }
    VkSurfaceKHR surf = VK_NULL_HANDLE;
    VkResult r = glfwCreateWindowSurface(vi->inst, win, NULL, &surf);
    if (r != VK_SUCCESS) {
        char msg[128];
        snprintf(msg, sizeof(msg), "glfwCreateWindowSurface: %s", eng_vk_result_str(r));
        eng__set_last_error(msg);
        return 0;
    }
    EngVkSurface* vs = &g_surf[slot];
    memset(vs, 0, sizeof(*vs));
    vs->used = 1;
    vs->inst_handle = instance;
    vs->surf = surf;
    vs->headless = 0;
    return (uint64_t)(slot + 1);
#endif
}

uint64_t eng_vk_headless_surface_create(uint64_t instance) {
#ifndef ENGINE_HAS_VULKAN
    (void)instance;
    eng__set_last_error("Vulkan loader not linked (no libvulkan found at configure time)");
    return 0;
#else
    EngVkInstance* vi = eng_vk_find_inst(instance);
    if (!vi) {
        eng__set_last_error("invalid instance handle");
        return 0;
    }
    if (!vi->headless_ext) {
        eng__set_last_error("VK_EXT_headless_surface not enabled on this "
                            "instance (loader/ICD does not expose it)");
        return 0;
    }
    PFN_vkCreateHeadlessSurfaceEXT create =
        (PFN_vkCreateHeadlessSurfaceEXT)(intptr_t)
        vkGetInstanceProcAddr(vi->inst, "vkCreateHeadlessSurfaceEXT");
    if (!create) {
        eng__set_last_error("vkCreateHeadlessSurfaceEXT not exposed by the loader");
        return 0;
    }
    int slot = -1;
    for (int i = 0; i < ENG_VK_MAX_SURFACES; i++) {
        if (!g_surf[i].used) { slot = i; break; }
    }
    if (slot < 0) {
        eng__set_last_error("surface table full (ENG_VK_MAX_SURFACES)");
        return 0;
    }
    VkHeadlessSurfaceCreateInfoEXT ci;
    memset(&ci, 0, sizeof(ci));
    ci.sType = VK_STRUCTURE_TYPE_HEADLESS_SURFACE_CREATE_INFO_EXT;
    VkSurfaceKHR surf = VK_NULL_HANDLE;
    VkResult r = create(vi->inst, &ci, NULL, &surf);
    if (r != VK_SUCCESS) {
        char msg[128];
        snprintf(msg, sizeof(msg), "vkCreateHeadlessSurfaceEXT: %s", eng_vk_result_str(r));
        eng__set_last_error(msg);
        return 0;
    }
    EngVkSurface* vs = &g_surf[slot];
    memset(vs, 0, sizeof(*vs));
    vs->used = 1;
    vs->inst_handle = instance;
    vs->surf = surf;
    vs->headless = 1;
    return (uint64_t)(slot + 1);
#endif
}

void eng_vk_surface_destroy(uint64_t surface) {
#ifdef ENGINE_HAS_VULKAN
    EngVkSurface* vs = eng_vk_find_surf(surface);
    if (!vs) return; // invalid/double-destroy: safe no-op
    EngVkInstance* vi = eng_vk_find_inst(vs->inst_handle);
    if (vi) vkDestroySurfaceKHR(vi->inst, vs->surf, NULL);
#else
    (void)surface;
#endif
    if (surface >= 1 && surface <= ENG_VK_MAX_SURFACES) {
        memset(&g_surf[surface - 1], 0, sizeof(g_surf[0]));
    }
}

// --- Swapchain (M0-T7) ----------------------------------------------------------

#ifdef ENGINE_HAS_VULKAN

// Format preference: HDR-capable first (M0-T7 work item: "HDR-when-
// available fallback to RGBA8"), then 8-bit fallbacks. Per format, prefer
// the sRGB color space when the surface offers it (tonemapped output goes
// straight to the display); otherwise the first offered space.
static const VkFormat eng_vk_fmt_pref[] = {
#if defined(__APPLE__)
    // Metal's 8-bit BGRA matches the renderer's SDR readback contract.
    VK_FORMAT_B8G8R8A8_UNORM,
#else
    VK_FORMAT_A2B10G10R10_UNORM_PACK32, // 10-bit/channel HDR-capable
#endif
    VK_FORMAT_R8G8B8A8_UNORM,           // RGBA8 fallback
#ifndef __APPLE__
    VK_FORMAT_B8G8R8A8_UNORM,
#endif
};

static int eng_vk_pick_format(VkPhysicalDevice pd, VkSurfaceKHR surf,
                              VkFormat* out_fmt, VkColorSpaceKHR* out_cs) {
    uint32_t n = 0;
    vkGetPhysicalDeviceSurfaceFormatsKHR(pd, surf, &n, NULL);
    if (n == 0) return 0;
    // MoltenVK can expose many format/color-space combinations.
    VkSurfaceFormatKHR* formats = calloc(n, sizeof(*formats));
    if (!formats) return 0;
    if (vkGetPhysicalDeviceSurfaceFormatsKHR(pd, surf, &n, formats) != VK_SUCCESS || !n) {
        free(formats);
        return 0;
    }
    for (size_t p = 0; p < sizeof(eng_vk_fmt_pref) / sizeof(eng_vk_fmt_pref[0]); p++) {
        const VkSurfaceFormatKHR* first = NULL;
        for (uint32_t i = 0; i < n; i++) {
            if (formats[i].format != eng_vk_fmt_pref[p]) continue;
            if (formats[i].colorSpace == VK_COLOR_SPACE_SRGB_NONLINEAR_KHR) {
                *out_fmt = formats[i].format;
                *out_cs = formats[i].colorSpace;
                goto selected;
            }
            if (!first) first = &formats[i];
        }
        if (first) {
            *out_fmt = first->format;
            *out_cs = first->colorSpace;
            goto selected;
        }
    }
    // None preferred: take whatever the surface offers (sRGB first).
    for (uint32_t i = 0; i < n; i++) {
        if (formats[i].colorSpace == VK_COLOR_SPACE_SRGB_NONLINEAR_KHR) {
            *out_fmt = formats[i].format;
            *out_cs = formats[i].colorSpace;
            goto selected;
        }
    }
    *out_fmt = formats[0].format;
    *out_cs = formats[0].colorSpace;
selected:
    free(formats);
    return 1;
}

// MAILBOX preferred (tearing-free, lowest latency), FIFO fallback (the one
// mode every surface must offer).
static int eng_vk_pick_present_mode(VkPhysicalDevice pd, VkSurfaceKHR surf,
                                    VkPresentModeKHR* out) {
    uint32_t n = 0;
    vkGetPhysicalDeviceSurfacePresentModesKHR(pd, surf, &n, NULL);
    if (n == 0 || n > 8) return 0;
    VkPresentModeKHR modes[8];
    if (vkGetPhysicalDeviceSurfacePresentModesKHR(pd, surf, &n, modes) != VK_SUCCESS) return 0;
    static const VkPresentModeKHR want[2] = {
        VK_PRESENT_MODE_MAILBOX_KHR, VK_PRESENT_MODE_FIFO_KHR,
    };
    for (int i = 0; i < 2; i++) {
        for (uint32_t m = 0; m < n; m++) {
            if (modes[m] == want[i]) { *out = want[i]; return 1; }
        }
    }
    *out = modes[0];
    return 1;
}

static uint32_t eng_vk_clamp1(uint32_t v, uint32_t lo, uint32_t hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

// Shared by create + recreate: query capabilities, pick format/present
// mode, clamp the extent, create. `old` is handed to vkCreateSwapchainKHR
// (atomic transition on recreate; VK_NULL_HANDLE for the first create).
static VkResult eng_vk_build_swapchain(VkDevice dev, VkPhysicalDevice pd,
                                       int32_t gfx_family, VkSurfaceKHR surf,
                                       VkSwapchainKHR old, int32_t w, int32_t h,
                                       VkSwapchainKHR* out_sc,
                                       EngVkSwapchainInfo* out_info,
                                       VkImage* out_images,
                                       int32_t* out_n_images) {
    VkSurfaceCapabilitiesKHR cap;
    VkResult r = vkGetPhysicalDeviceSurfaceCapabilitiesKHR(pd, surf, &cap);
    if (r != VK_SUCCESS) return r;

    VkFormat fmt;
    VkColorSpaceKHR cs;
    if (!eng_vk_pick_format(pd, surf, &fmt, &cs)) return VK_ERROR_FORMAT_NOT_SUPPORTED;
    VkPresentModeKHR pm;
    if (!eng_vk_pick_present_mode(pd, surf, &pm)) return VK_ERROR_SURFACE_LOST_KHR;

    // Extent: fixed-size surfaces (currentExtent set) win; otherwise clamp
    // the request to the surface's min/max.
    VkExtent2D ext;
    if (cap.currentExtent.width != UINT32_MAX && cap.currentExtent.height != UINT32_MAX) {
        ext = cap.currentExtent;
    } else {
        ext.width = eng_vk_clamp1((uint32_t)w, cap.minImageExtent.width,
                                  cap.maxImageExtent.width);
        ext.height = eng_vk_clamp1((uint32_t)h, cap.minImageExtent.height,
                                   cap.maxImageExtent.height);
    }

    uint32_t count = cap.minImageCount;
    if (count < 1) count = 1;
    if (cap.maxImageCount > 0 && count > cap.maxImageCount) count = cap.maxImageCount;

    VkCompositeAlphaFlagBitsKHR alpha =
        (cap.supportedCompositeAlpha & VK_COMPOSITE_ALPHA_INHERIT_BIT_KHR)
            ? VK_COMPOSITE_ALPHA_INHERIT_BIT_KHR
            : VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR;

    VkSwapchainCreateInfoKHR ci;
    memset(&ci, 0, sizeof(ci));
    ci.sType = VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR;
    ci.surface = surf;
    ci.minImageCount = count;
    ci.imageFormat = fmt;
    ci.imageColorSpace = cs;
    ci.imageExtent = ext;
    ci.imageArrayLayers = 1;
    // COLOR_ATTACHMENT for rendering; TRANSFER_SRC for the M0-T9
    // readback path (copy the rendered image to a staging buffer). Both
    // are harmless on drivers that never read back.
    ci.imageUsage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT
                  | VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
    uint32_t fam = (uint32_t)gfx_family;
    // EXCLUSIVE + the one graphics family: the standard single-family
    // pattern. CONCURRENT is not an option — the spec requires
    // queueFamilyIndexCount > 1 for concurrent swapchains
    // (VUID-VkSwapchainCreateInfoKHR-imageSharingMode-01278, found by
    // test_swapchain's validation gate on a single-family Intel GPU
    // during M0-T11 sign-off). If M1 splits the present family from
    // graphics, EXCLUSIVE barriers carry the ownership transfer via
    // their queue-family indices.
    ci.imageSharingMode = VK_SHARING_MODE_EXCLUSIVE;
    ci.queueFamilyIndexCount = 1;
    ci.pQueueFamilyIndices = &fam;
    ci.preTransform = cap.currentTransform;
    ci.compositeAlpha = alpha;
    ci.presentMode = pm;
    ci.clipped = VK_TRUE;
    ci.oldSwapchain = old;

    r = vkCreateSwapchainKHR(dev, &ci, NULL, out_sc);
    if (r != VK_SUCCESS) return r;

    // Real image list: the requested count may be clamped by the driver,
    // and M0-T9's readback needs the actual VkImage handles anyway.
    uint32_t real_count = 0;
    r = vkGetSwapchainImagesKHR(dev, *out_sc, &real_count, NULL);
    if (r != VK_SUCCESS) return r;
    if (out_images && real_count > 0 &&
        (int32_t)real_count <= ENG_VK_MAX_SC_IMAGES) {
        r = vkGetSwapchainImagesKHR(dev, *out_sc, &real_count, out_images);
        if (r != VK_SUCCESS) return r;
        if (out_n_images) *out_n_images = (int32_t)real_count;
    } else {
        real_count = 0;
        if (out_n_images) *out_n_images = 0;
    }

    memset(out_info, 0, sizeof(*out_info));
    out_info->width = ext.width;
    out_info->height = ext.height;
    out_info->image_count = (int32_t)real_count;
    out_info->format = (uint32_t)fmt;
    out_info->color_space = (uint32_t)cs;
    out_info->present_mode = (int32_t)pm;
    out_info->suboptimal = 0;
    return VK_SUCCESS;
}

#endif // ENGINE_HAS_VULKAN

uint64_t eng_vk_swapchain_create(uint64_t instance, uint64_t surface,
                                 uint64_t device, int32_t width, int32_t height) {
#ifndef ENGINE_HAS_VULKAN
    (void)instance; (void)surface; (void)device; (void)width; (void)height;
    eng__set_last_error("Vulkan loader not linked (no libvulkan found at configure time)");
    return 0;
#else
    EngVkInstance* vi = eng_vk_find_inst(instance);
    if (!vi) {
        eng__set_last_error("invalid instance handle");
        return 0;
    }
    EngVkSurface* vs = eng_vk_find_surf(surface);
    if (!vs || vs->inst_handle != instance) {
        eng__set_last_error("invalid surface handle");
        return 0;
    }
    EngVkDevice* vd = eng_vk_find_dev(device);
    if (!vd || vd->inst_handle != instance) {
        eng__set_last_error("invalid device handle");
        return 0;
    }

    int slot = -1;
    for (int i = 0; i < ENG_VK_MAX_SWAPCHAINS; i++) {
        if (!g_sc[i].used) { slot = i; break; }
    }
    if (slot < 0) {
        eng__set_last_error("swapchain table full (ENG_VK_MAX_SWAPCHAINS)");
        return 0;
    }

    VkSwapchainKHR sc = VK_NULL_HANDLE;
    EngVkSwapchainInfo info;
    memset(&info, 0, sizeof(info));
    VkImage sc_images[ENG_VK_MAX_SC_IMAGES];
    int32_t sc_n_images = 0;
    VkResult r = eng_vk_build_swapchain(vd->dev, vd->pd, vd->graphics_family,
                                        vs->surf, VK_NULL_HANDLE,
                                        width, height, &sc, &info,
                                        sc_images, &sc_n_images);
    if (r != VK_SUCCESS) {
        char msg[128];
        snprintf(msg, sizeof(msg), "vkCreateSwapchainKHR: %s", eng_vk_result_str(r));
        eng__set_last_error(msg);
        return 0;
    }

    // Scratch for the frames-in-flight sync objects (M0-T8); moved into
    // the slot table on success, unwound on failure.
    struct {
        VkSemaphore aq[ENG_VK_FRAMES_IN_FLIGHT];
        VkSemaphore pr[ENG_VK_FRAMES_IN_FLIGHT];
        VkFence     fence[ENG_VK_FRAMES_IN_FLIGHT];
    } sc_slots;
    memset(&sc_slots, 0, sizeof(sc_slots));

    // Sync objects. Two groups:
    //   * the T7 acquire/present pair, used by the standalone acquire/
    //     present path (empty submit; kept so M0-T7's tests are unchanged);
    //   * K frames-in-flight slots (M0-T8), each an acquire/present
    //     semaphore pair + fence, used by begin_frame/end_frame.
    // Any failure unwinds everything created so far.
    VkSemaphore aq = VK_NULL_HANDLE, pr = VK_NULL_HANDLE;
    VkSemaphoreCreateInfo sci;
    memset(&sci, 0, sizeof(sci));
    sci.sType = VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO;
    r = vkCreateSemaphore(vd->dev, &sci, NULL, &aq);
    if (r == VK_SUCCESS) r = vkCreateSemaphore(vd->dev, &sci, NULL, &pr);

    VkFenceCreateInfo fci;
    memset(&fci, 0, sizeof(fci));
    fci.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO;
    for (int i = 0; r == VK_SUCCESS && i < ENG_VK_FRAMES_IN_FLIGHT; i++) {
        r = vkCreateSemaphore(vd->dev, &sci, NULL, &sc_slots.aq[i]);
        if (r == VK_SUCCESS) {
            r = vkCreateSemaphore(vd->dev, &sci, NULL, &sc_slots.pr[i]);
        }
        if (r == VK_SUCCESS) {
            r = vkCreateFence(vd->dev, &fci, NULL, &sc_slots.fence[i]);
        }
    }
    if (r != VK_SUCCESS) {
        if (aq != VK_NULL_HANDLE) vkDestroySemaphore(vd->dev, aq, NULL);
        if (pr != VK_NULL_HANDLE) vkDestroySemaphore(vd->dev, pr, NULL);
        for (int i = 0; i < ENG_VK_FRAMES_IN_FLIGHT; i++) {
            if (sc_slots.aq[i] != VK_NULL_HANDLE) {
                vkDestroySemaphore(vd->dev, sc_slots.aq[i], NULL);
            }
            if (sc_slots.pr[i] != VK_NULL_HANDLE) {
                vkDestroySemaphore(vd->dev, sc_slots.pr[i], NULL);
            }
            if (sc_slots.fence[i] != VK_NULL_HANDLE) {
                vkDestroyFence(vd->dev, sc_slots.fence[i], NULL);
            }
        }
        vkDestroySwapchainKHR(vd->dev, sc, NULL);
        char msg[128];
        snprintf(msg, sizeof(msg), "vkCreateSemaphore/Fence: %s",
                 eng_vk_result_str(r));
        eng__set_last_error(msg);
        return 0;
    }

    // M0-T9: command pool + one primary command buffer per frames-in-flight
    // slot. The pool outlives swapchain recreates (it references no
    // swapchain objects); buffers are reset + re-recorded every begin_frame.
    VkCommandPool cmd_pool = VK_NULL_HANDLE;
    VkCommandBuffer frame_cbs[ENG_VK_FRAMES_IN_FLIGHT];
    memset(frame_cbs, 0, sizeof(frame_cbs));
    {
        VkCommandPoolCreateInfo pci;
        memset(&pci, 0, sizeof(pci));
        pci.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO;
        pci.queueFamilyIndex = (uint32_t)vd->graphics_family;
        // RESET_COMMAND_BUFFER_BIT: begin_frame resets each slot's buffer
        // every frame (vkResetCommandBuffer is invalid — UB — without it).
        pci.flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT;
        r = vkCreateCommandPool(vd->dev, &pci, NULL, &cmd_pool);
        if (r == VK_SUCCESS) {
            VkCommandBufferAllocateInfo cai;
            memset(&cai, 0, sizeof(cai));
            cai.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO;
            cai.commandPool = cmd_pool;
            cai.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY;
            cai.commandBufferCount = ENG_VK_FRAMES_IN_FLIGHT;
            r = vkAllocateCommandBuffers(vd->dev, &cai, frame_cbs);
        }
    }
    if (r != VK_SUCCESS) {
        if (cmd_pool != VK_NULL_HANDLE) vkDestroyCommandPool(vd->dev, cmd_pool, NULL);
        if (aq != VK_NULL_HANDLE) vkDestroySemaphore(vd->dev, aq, NULL);
        if (pr != VK_NULL_HANDLE) vkDestroySemaphore(vd->dev, pr, NULL);
        for (int i = 0; i < ENG_VK_FRAMES_IN_FLIGHT; i++) {
            if (sc_slots.aq[i] != VK_NULL_HANDLE) {
                vkDestroySemaphore(vd->dev, sc_slots.aq[i], NULL);
            }
            if (sc_slots.pr[i] != VK_NULL_HANDLE) {
                vkDestroySemaphore(vd->dev, sc_slots.pr[i], NULL);
            }
            if (sc_slots.fence[i] != VK_NULL_HANDLE) {
                vkDestroyFence(vd->dev, sc_slots.fence[i], NULL);
            }
        }
        vkDestroySwapchainKHR(vd->dev, sc, NULL);
        char msg[128];
        snprintf(msg, sizeof(msg), "vkCreateCommandPool/CommandBuffers: %s",
                 eng_vk_result_str(r));
        eng__set_last_error(msg);
        return 0;
    }

    VkQueue queue;
    vkGetDeviceQueue(vd->dev, (uint32_t)vd->graphics_family, 0, &queue);

    EngVkSwapchain* vsc = &g_sc[slot];
    memset(vsc, 0, sizeof(*vsc));
    vsc->used = 1;
    vsc->inst_handle = instance;
    vsc->sc = sc;
    vsc->dev = vd->dev;
    vsc->queue = queue;
    vsc->surf = vs->surf;
    vsc->pd = vd->pd;
    vsc->graphics_family = vd->graphics_family;
    vsc->headless = vs->headless;
    vsc->acquire_sem = aq;
    vsc->present_sem = pr;
    for (int i = 0; i < ENG_VK_FRAMES_IN_FLIGHT; i++) {
        vsc->frame_acquire_sem[i] = sc_slots.aq[i];
        vsc->frame_present_sem[i] = sc_slots.pr[i];
        vsc->frame_fence[i] = sc_slots.fence[i];
        vsc->frame_cb[i] = frame_cbs[i];
    }
    for (int i = 0; i < sc_n_images; i++) vsc->images[i] = sc_images[i];
    vsc->n_images = sc_n_images;
    vsc->cmd_pool = cmd_pool;
    vsc->current_slot = -1;
    vsc->current_image = -1;
    vsc->info = info;
    // M6-T11: the GPU timestamp pool (R-EDIT-10). Best-effort: a device
    // without timestamp support (timestampPeriod == 0) or a failed pool
    // creation degrades to gpu_frame_ns() == -1 — the overlay shows
    // "n/a", nothing else changes. timestampPeriod is the spec's ns
    // tick (VkPhysicalDeviceLimits).
    vsc->gpu_ns_resolved = -1;
    {
        VkPhysicalDeviceProperties pdp;
        vkGetPhysicalDeviceProperties(vsc->pd, &pdp);
        if (pdp.limits.timestampPeriod > 0.0f) {
            VkQueryPoolCreateInfo qci;
            memset(&qci, 0, sizeof(qci));
            qci.sType = VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO;
            qci.queryType = VK_QUERY_TYPE_TIMESTAMP;
            qci.queryCount = 2 * ENG_VK_FRAMES_IN_FLIGHT;
            VkQueryPool qp = VK_NULL_HANDLE;
            if (vkCreateQueryPool(vd->dev, &qci, NULL, &qp) == VK_SUCCESS) {
                vsc->ts_pool = qp;
                vsc->ts_period_ns = (double)pdp.limits.timestampPeriod;
                vsc->ts_ok = 1;
            }
        }
    }
    return (uint64_t)(slot + 1);
#endif
}

void eng_vk_swapchain_destroy(uint64_t swapchain) {
#ifdef ENGINE_HAS_VULKAN
    EngVkSwapchain* vsc = eng_vk_find_sc(swapchain);
    if (!vsc) return; // invalid/double-destroy: safe no-op
    // Everything in flight first: the frame fences below only cover the
    // command submits, but end_frame's PRESENT is a separate queue
    // submission that waits on present_sem — an async present can still
    // reference the semaphores (and the swapchain's images) after its
    // fence signals (VUID-vkDestroySemaphore-semaphore-05149). WaitIdle
    // covers all queues including the presents; recreate() does the same.
    vkDeviceWaitIdle(vsc->dev);
    if (vsc->sc != VK_NULL_HANDLE) {
        vkDestroySwapchainKHR(vsc->dev, vsc->sc, NULL);
    }
    vkDestroySemaphore(vsc->dev, vsc->acquire_sem, NULL);
    vkDestroySemaphore(vsc->dev, vsc->present_sem, NULL);
    // M0-T8 frames-in-flight slots. A pending fence means the GPU may
    // still reference these objects — wait it out (bounded; a hang here
    // is a driver bug, not something destroy can fix).
    VkFence pending[ENG_VK_FRAMES_IN_FLIGHT];
    int npending = 0;
    for (int i = 0; i < ENG_VK_FRAMES_IN_FLIGHT; i++) {
        if (vsc->frame_pending[i]) pending[npending++] = vsc->frame_fence[i];
    }
    if (npending > 0) {
        vkWaitForFences(vsc->dev, (uint32_t)npending, pending, VK_TRUE,
                        1000000000ull); // 1 s; best-effort
    }
    for (int i = 0; i < ENG_VK_FRAMES_IN_FLIGHT; i++) {
        vkDestroySemaphore(vsc->dev, vsc->frame_acquire_sem[i], NULL);
        vkDestroySemaphore(vsc->dev, vsc->frame_present_sem[i], NULL);
        vkDestroyFence(vsc->dev, vsc->frame_fence[i], NULL);
    }
    // M0-T9: command pool (takes its command buffers with it). Pending
    // fences were waited on above, so no buffer is in flight.
    if (vsc->cmd_pool != VK_NULL_HANDLE) {
        vkDestroyCommandPool(vsc->dev, vsc->cmd_pool, NULL);
        vsc->cmd_pool = VK_NULL_HANDLE;
    }
    // M6-T11: the timestamp pool (its last frame's submit was waited on
    // above too — no query is in flight).
    if (vsc->ts_pool != VK_NULL_HANDLE) {
        vkDestroyQueryPool(vsc->dev, vsc->ts_pool, NULL);
        vsc->ts_pool = VK_NULL_HANDLE;
        vsc->ts_ok = 0;
    }
#else
    (void)swapchain;
#endif
    if (swapchain >= 1 && swapchain <= ENG_VK_MAX_SWAPCHAINS) {
        memset(&g_sc[swapchain - 1], 0, sizeof(g_sc[0]));
    }
}

int32_t eng_vk_swapchain_recreate(uint64_t swapchain, int32_t width, int32_t height) {
#ifndef ENGINE_HAS_VULKAN
    (void)swapchain; (void)width; (void)height;
    return ENG_ERR_NO_VULKAN;
#else
    EngVkSwapchain* vsc = eng_vk_find_sc(swapchain);
    if (!vsc) return ENG_ERR_BAD_ARG;

    // M0-T8: make sure no frames-in-flight work (command buffers recorded
    // between begin_frame/end_frame) still references the old swapchain
    // before it is retired. Cheap: recreate only happens on resize.
    vkDeviceWaitIdle(vsc->dev);
    vsc->current_slot = -1;
    vsc->current_image = -1;

    VkSwapchainKHR nsc = VK_NULL_HANDLE;
    EngVkSwapchainInfo info;
    memset(&info, 0, sizeof(info));
    VkImage sc_images[ENG_VK_MAX_SC_IMAGES];
    int32_t sc_n_images = 0;
    VkSwapchainKHR old = vsc->sc;
    VkResult r = eng_vk_build_swapchain(vsc->dev, vsc->pd, vsc->graphics_family,
                                        vsc->surf, old, width, height,
                                        &nsc, &info, sc_images, &sc_n_images);
    if (r != VK_SUCCESS) {
        // Old swapchain handover failed (some drivers refuse it after the
        // surface went away): destroy and create fresh.
        vkDestroySwapchainKHR(vsc->dev, old, NULL);
        old = VK_NULL_HANDLE;
        r = eng_vk_build_swapchain(vsc->dev, vsc->pd, vsc->graphics_family,
                                   vsc->surf, VK_NULL_HANDLE, width, height,
                                   &nsc, &info, sc_images, &sc_n_images);
        if (r != VK_SUCCESS) {
            char msg[128];
            snprintf(msg, sizeof(msg), "swapchain recreate failed: %s",
                     eng_vk_result_str(r));
            eng__set_last_error(msg);
            vsc->sc = VK_NULL_HANDLE; // slot stays allocated; calls error out
            return ENG_ERR_VK_CALL;
        }
    }
    if (old != VK_NULL_HANDLE) vkDestroySwapchainKHR(vsc->dev, old, NULL);
    vsc->sc = nsc;
    vsc->info = info;
    vsc->suboptimal = 0;
    // Refresh the image table (device was idle above, so no command buffer
    // references the old images; framebuffers built from them are the
    // caller's to rebuild — eng_render's are keyed by image handle).
    for (int i = 0; i < sc_n_images; i++) vsc->images[i] = sc_images[i];
    vsc->n_images = sc_n_images;
    return ENG_OK;
#endif
}

int64_t eng_vk_swapchain_acquire(uint64_t swapchain, int64_t timeout_ns) {
#ifndef ENGINE_HAS_VULKAN
    (void)swapchain; (void)timeout_ns;
    return ENG_ERR_NO_VULKAN;
#else
    EngVkSwapchain* vsc = eng_vk_find_sc(swapchain);
    if (!vsc || vsc->sc == VK_NULL_HANDLE) return ENG_ERR_BAD_ARG;
    uint32_t index = 0;
    VkResult r = vkAcquireNextImageKHR(vsc->dev, vsc->sc,
                                       timeout_ns < 0 ? UINT64_MAX
                                                      : (uint64_t)timeout_ns,
                                       vsc->acquire_sem, VK_NULL_HANDLE, &index);
    if (r == VK_SUBOPTIMAL_KHR) {
        // Still a valid image — present works, but recreate soon.
        vsc->suboptimal = 1;
        vsc->info.suboptimal = 1;
        return (int64_t)index;
    }
    if (r == VK_ERROR_OUT_OF_DATE_KHR) return ENG_ERR_OUT_OF_DATE;
    if (r != VK_SUCCESS) {
        char msg[128];
        snprintf(msg, sizeof(msg), "vkAcquireNextImageKHR: %s", eng_vk_result_str(r));
        eng__set_last_error(msg);
        return ENG_ERR_VK_CALL;
    }
    vsc->suboptimal = 0;
    vsc->info.suboptimal = 0;
    return (int64_t)index;
#endif
}

int32_t eng_vk_swapchain_present(uint64_t swapchain, int64_t image_index) {
#ifndef ENGINE_HAS_VULKAN
    (void)swapchain; (void)image_index;
    return ENG_ERR_NO_VULKAN;
#else
    EngVkSwapchain* vsc = eng_vk_find_sc(swapchain);
    if (!vsc || vsc->sc == VK_NULL_HANDLE) return ENG_ERR_BAD_ARG;
    if (image_index < 0 || (uint64_t)image_index >= vsc->info.image_count) {
        return ENG_ERR_BAD_ARG;
    }

    // The raw acquire->present path has no command-recording window (render
    // work rides begin_frame/end_frame), so the presented image is unrendered
    // by contract: a fresh acquire leaves it in UNDEFINED layout, while
    // present requires PRESENT_SRC (VUID-VkPresentInfoKHR-pImageIndices-
    // 01296 — found by test_swapchain's validation gate on a real driver).
    // Ride a one-shot layout-transition barrier in the submit that consumes
    // the acquire semaphore; the present semaphore then orders it before the
    // present. The barrier submit carries a fence so the temporary command
    // buffer is provably done before it goes back to the pool.
    VkFence fence = VK_NULL_HANDLE;
    VkCommandBuffer cb = VK_NULL_HANDLE;
    VkResult r = VK_SUCCESS;
    {
        VkFenceCreateInfo fi;
        memset(&fi, 0, sizeof(fi));
        fi.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO;
        r = vkCreateFence(vsc->dev, &fi, NULL, &fence);
    }
    if (r == VK_SUCCESS) {
        VkCommandBufferAllocateInfo ai;
        memset(&ai, 0, sizeof(ai));
        ai.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO;
        ai.commandPool = vsc->cmd_pool;
        ai.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY;
        ai.commandBufferCount = 1;
        r = vkAllocateCommandBuffers(vsc->dev, &ai, &cb);
    }
    if (r == VK_SUCCESS) {
        VkCommandBufferBeginInfo bi;
        memset(&bi, 0, sizeof(bi));
        bi.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
        bi.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
        r = vkBeginCommandBuffer(cb, &bi);
    }
    if (r == VK_SUCCESS) {
        VkImageMemoryBarrier b;
        memset(&b, 0, sizeof(b));
        b.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
        b.oldLayout = VK_IMAGE_LAYOUT_UNDEFINED;
        b.newLayout = VK_IMAGE_LAYOUT_PRESENT_SRC_KHR;
        // EXCLUSIVE image: src and dst must be equal unless both name
        // valid families for a transfer (VUID-VkImageMemoryBarrier-image-
        // 04069). Single graphics family — acquire leaves the image owned
        // by it, so fam -> fam is a no-op ownership-wise.
        b.srcQueueFamilyIndex = (uint32_t)vsc->graphics_family;
        b.dstQueueFamilyIndex = (uint32_t)vsc->graphics_family;
        b.image = vsc->images[image_index];
        b.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
        b.subresourceRange.levelCount = 1;
        b.subresourceRange.layerCount = 1;
        vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,
                             VK_PIPELINE_STAGE_TRANSFER_BIT, 0,
                             0, NULL, 0, NULL, 1, &b);
        r = vkEndCommandBuffer(cb);
    }
    if (r != VK_SUCCESS) {
        if (cb != VK_NULL_HANDLE) {
            vkFreeCommandBuffers(vsc->dev, vsc->cmd_pool, 1, &cb);
        }
        if (fence != VK_NULL_HANDLE) vkDestroyFence(vsc->dev, fence, NULL);
        char msg[128];
        snprintf(msg, sizeof(msg), "present barrier: %s", eng_vk_result_str(r));
        eng__set_last_error(msg);
        return ENG_ERR_VK_CALL;
    }

    // Submit: consume the acquire semaphore (wait stage TOP_OF_PIPE — valid
    // for any payload, required whenever waitSemaphoreCount != 0,
    // VUID-VkSubmitInfo-pWaitDstStageMask-parameter), carry the barrier,
    // produce the present semaphore's signal.
    VkPipelineStageFlags wait_stage = VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT;
    VkSubmitInfo si;
    memset(&si, 0, sizeof(si));
    si.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
    si.waitSemaphoreCount = 1;
    si.pWaitSemaphores = &vsc->acquire_sem;
    si.pWaitDstStageMask = &wait_stage;
    si.signalSemaphoreCount = 1;
    si.pSignalSemaphores = &vsc->present_sem;
    si.commandBufferCount = 1;
    si.pCommandBuffers = &cb;
    VkResult sr = vkQueueSubmit(vsc->queue, 1, &si, fence);

    int32_t out = ENG_OK;
    if (sr == VK_SUCCESS) {
        VkPresentInfoKHR pi;
        memset(&pi, 0, sizeof(pi));
        pi.sType = VK_STRUCTURE_TYPE_PRESENT_INFO_KHR;
        pi.waitSemaphoreCount = 1;
        pi.pWaitSemaphores = &vsc->present_sem;
        pi.swapchainCount = 1;
        pi.pSwapchains = &vsc->sc;
        uint32_t idx = (uint32_t)image_index;
        pi.pImageIndices = &idx;
        VkResult r2 = vkQueuePresentKHR(vsc->queue, &pi);
        if (r2 == VK_SUBOPTIMAL_KHR) {
            vsc->suboptimal = 1;
            vsc->info.suboptimal = 1;
        } else if (r2 == VK_ERROR_OUT_OF_DATE_KHR) {
            out = ENG_ERR_OUT_OF_DATE;
        } else if (r2 != VK_SUCCESS) {
            char msg[128];
            snprintf(msg, sizeof(msg), "vkQueuePresentKHR: %s",
                     eng_vk_result_str(r2));
            eng__set_last_error(msg);
            out = ENG_ERR_VK_CALL;
        }
    } else {
        char msg[128];
        snprintf(msg, sizeof(msg), "vkQueueSubmit: %s", eng_vk_result_str(sr));
        eng__set_last_error(msg);
        out = ENG_ERR_VK_CALL;
    }

    // Retire the temporary command buffer. Only wait the fence when the
    // submit actually queued work — an unsignaled fence would hang.
    if (sr == VK_SUCCESS) {
        vkWaitForFences(vsc->dev, 1, &fence, VK_TRUE, UINT64_MAX);
    }
    vkDestroyFence(vsc->dev, fence, NULL);
    vkFreeCommandBuffers(vsc->dev, vsc->cmd_pool, 1, &cb);
    return out;
#endif
}

int64_t eng_vk_swapchain_begin_frame(uint64_t swapchain, int64_t timeout_ns) {
#ifndef ENGINE_HAS_VULKAN
    (void)swapchain; (void)timeout_ns;
    return ENG_ERR_NO_VULKAN;
#else
    EngVkSwapchain* vsc = eng_vk_find_sc(swapchain);
    if (!vsc || vsc->sc == VK_NULL_HANDLE) return ENG_ERR_BAD_ARG;
    if (vsc->current_slot >= 0) {
        // Previous frame never ended — its slot is still mid-flight.
        eng__set_last_error("begin_frame before end_frame");
        return ENG_ERR_BAD_ARG;
    }

    int slot = (int)(vsc->frame_index % ENG_VK_FRAMES_IN_FLIGHT);

    // Gate slot reuse: the GPU must have finished the frame that used this
    // slot K frames ago (its fence signals when that submit completes).
    // Only slots with an unwaited submit need the wait; a fresh fence is
    // unsignaled but never executed, so waiting on it would hang.
    if (vsc->frame_pending[slot]) {
        VkResult w = vkWaitForFences(vsc->dev, 1, &vsc->frame_fence[slot],
                                     VK_TRUE,
                                     timeout_ns < 0 ? UINT64_MAX
                                                    : (uint64_t)timeout_ns);
        if (w == VK_TIMEOUT) {
            eng__set_last_error("frame fence timeout (GPU not keeping up)");
            return ENG_ERR_VK_CALL;
        }
        if (w != VK_SUCCESS) {
            char msg[128];
            snprintf(msg, sizeof(msg), "vkWaitForFences: %s",
                     eng_vk_result_str(w));
            eng__set_last_error(msg);
            return ENG_ERR_VK_CALL;
        }
        vkResetFences(vsc->dev, 1, &vsc->frame_fence[slot]);
        vsc->frame_pending[slot] = 0;
    }

    uint32_t index = 0;
    // Headless workaround (lavapipe/Mesa 26.2): vkQueueSubmit SEGFAULTS
    // inside lavapipe when it waits on a binary semaphore signalled by
    // vkAcquireNextImageKHR (reproduced with raw Vulkan; the same pattern
    // works on real drivers and windowed surfaces). Headless surfaces are
    // a Mesa extension used only by the offscreen tests, and their acquire
    // is synchronous, so skip the acquire semaphore entirely there:
    // acquire with VK_NULL_HANDLE, and end_frame omits the wait. Windowed
    // paths keep the standard semaphore pattern.
    VkSemaphore acq_sem = vsc->headless ? VK_NULL_HANDLE
                                        : vsc->frame_acquire_sem[slot];
    VkResult r = vkAcquireNextImageKHR(vsc->dev, vsc->sc,
                                       timeout_ns < 0 ? UINT64_MAX
                                                      : (uint64_t)timeout_ns,
                                       acq_sem,
                                       VK_NULL_HANDLE, &index);
    vsc->current_slot = slot;
    vsc->current_image = (int32_t)index;
    vsc->frame_index++;
    if (r == VK_SUBOPTIMAL_KHR) {
        // Still a valid frame — proceed; the caller should recreate soon.
        vsc->suboptimal = 1;
        vsc->info.suboptimal = 1;
    } else if (r == VK_ERROR_OUT_OF_DATE_KHR) {
        vsc->current_slot = -1; // no frame to end; caller recreates
        vsc->current_image = -1;
        return ENG_ERR_OUT_OF_DATE;
    } else if (r != VK_SUCCESS) {
        vsc->current_slot = -1;
        vsc->current_image = -1;
        char msg[128];
        snprintf(msg, sizeof(msg), "vkAcquireNextImageKHR: %s",
                 eng_vk_result_str(r));
        eng__set_last_error(msg);
        return ENG_ERR_VK_CALL;
    } else {
        vsc->suboptimal = 0;
        vsc->info.suboptimal = 0;
    }

    // M0-T9: the slot's fence gated reuse above, so this command buffer is
    // free: reset it (initial state) and begin recording. eng_render_* and
    // any caller-with-raw-CB code records into it until end_frame ends +
    // submits it. ONE_TIME_SUBMIT: the buffer is reset every frame.
    VkResult rr = vkResetCommandBuffer(vsc->frame_cb[slot], 0);
    if (rr == VK_SUCCESS) {
        VkCommandBufferBeginInfo bi;
        memset(&bi, 0, sizeof(bi));
        bi.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
        bi.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
        rr = vkBeginCommandBuffer(vsc->frame_cb[slot], &bi);
    }
    if (rr != VK_SUCCESS) {
        vsc->current_slot = -1;
        vsc->current_image = -1;
        char msg[128];
        snprintf(msg, sizeof(msg), "vkReset/BeginCommandBuffer: %s",
                 eng_vk_result_str(rr));
        eng__set_last_error(msg);
        return ENG_ERR_VK_CALL;
    }
    // M6-T11: resolve the slot's previous frame's GPU timestamps (its
    // fence was waited on above — the submit completed, so the results
    // are available: a non-blocking CPU read), then stamp THIS frame's
    // start. The previous frame's queries are the slot's last submit's
    // (frame K ago) — the pipelining floor's freshness.
    if (vsc->ts_ok) {
        if (vsc->ts_valid[slot]) {
            uint64_t ts[2] = { 0, 0 };
            if (vkGetQueryPoolResults(vsc->dev, vsc->ts_pool,
                    (uint32_t)(slot * 2), 2, sizeof(ts), ts,
                    sizeof(uint64_t), VK_QUERY_RESULT_64_BIT)
                    == VK_SUCCESS) {
                vsc->gpu_ns_resolved =
                    (int64_t)((double)(ts[1] - ts[0]) * vsc->ts_period_ns);
            }
        }
        // VUID-vkCmdWriteTimestamp-None-00830: every query must be reset
        // before its first use AND between uses. The slot's fence was
        // waited on above (the previous submit is complete, its results
        // just read), so resetting the pair here is legal and covers the
        // first frame and the K-frame reuse alike. The SDK's validation
        // layer (which the CI lavapipe image lacks) flagged the missing
        // reset in the M7-T6 Windows sign-off — test_swapchain's
        // zero-validation-error gate then failed on it.
        vkCmdResetQueryPool(vsc->frame_cb[slot], vsc->ts_pool,
                            (uint32_t)(slot * 2), 2);
        vkCmdWriteTimestamp(vsc->frame_cb[slot],
                            VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,
                            vsc->ts_pool, (uint32_t)(slot * 2));
    }
    return (int64_t)index;
#endif
}

// M6-T11 (R-EDIT-10): the GPU frame time in nanoseconds — the most
// recent begin_frame's resolved timestamp pair (the frame K ago, the
// pipelining floor's freshness). -1 = unsupported / not yet resolved /
// bad handle (the overlay shows "n/a"; callers must not treat it as an
// error).
int64_t eng_vk_swapchain_gpu_frame_ns(uint64_t swapchain) {
#ifndef ENGINE_HAS_VULKAN
    (void)swapchain;
    return -1;
#else
    EngVkSwapchain* vsc = eng_vk_find_sc(swapchain);
    if (!vsc || vsc->sc == VK_NULL_HANDLE) return -1;
    return vsc->gpu_ns_resolved;
#endif
}

int32_t eng_vk_swapchain_end_frame(uint64_t swapchain, int64_t image_index) {
#ifndef ENGINE_HAS_VULKAN
    (void)swapchain; (void)image_index;
    return ENG_ERR_NO_VULKAN;
#else
    EngVkSwapchain* vsc = eng_vk_find_sc(swapchain);
    if (!vsc || vsc->sc == VK_NULL_HANDLE) return ENG_ERR_BAD_ARG;
    int slot = vsc->current_slot;
    if (slot < 0) {
        eng__set_last_error("end_frame without begin_frame");
        return ENG_ERR_BAD_ARG;
    }
    if (image_index < 0 || (uint64_t)image_index >= vsc->info.image_count) {
        return ENG_ERR_BAD_ARG;
    }

    // Submit: wait this slot's acquire semaphore (windowed only — headless
    // skips it, see begin_frame), signal its present semaphore, signal its
    // fence. M0-T9: end the frame command buffer
    // (recorded between begin_frame/end_frame by eng_render_* or raw-CB
    // callers) and submit it — the empty-submit era is over; the fence
    // cadence still gates slot reuse either way. Everything rides the
    // single graphics queue, so queue order keeps the binary semaphores'
    // signal/consume pairing intact across K-frame reuse (standard
    // frames-in-flight pattern).
    // M6-T11: stamp the frame's end — BOTTOM_OF_PIPE runs it after every
    // command recorded in the frame's CB (all passes), so the pair
    // brackets the GPU's frame work (present latency excluded, by
    // design: this is the render time, not the display's).
    if (vsc->ts_ok) {
        vkCmdWriteTimestamp(vsc->frame_cb[slot],
                            VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT,
                            vsc->ts_pool, (uint32_t)(slot * 2 + 1));
        vsc->ts_valid[slot] = 1;
    }
    VkResult re = vkEndCommandBuffer(vsc->frame_cb[slot]);
    if (re != VK_SUCCESS) {
        vsc->current_slot = -1;
        vsc->current_image = -1;
        char msg[128];
        snprintf(msg, sizeof(msg), "vkEndCommandBuffer: %s",
                 eng_vk_result_str(re));
        eng__set_last_error(msg);
        return ENG_ERR_VK_CALL;
    }
    VkSubmitInfo si;
    memset(&si, 0, sizeof(si));
    si.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
    VkPipelineStageFlags wait_stage = VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT;
    if (!vsc->headless) {
        // Headless workaround (see begin_frame): no acquire semaphore was
        // used, and lavapipe segfaults in vkQueueSubmit when it waits on
        // one. Signal-only submits + present-wait are proven to work.
        si.waitSemaphoreCount = 1;
        si.pWaitSemaphores = &vsc->frame_acquire_sem[slot];
        // Required whenever waitSemaphoreCount != 0
        // (VUID-VkSubmitInfo-pWaitDstStageMask-parameter). TOP_OF_PIPE:
        // the frame CB's content is unknown here (render pass, transfers,
        // or nothing), and the earliest stage is safe for all of them.
        si.pWaitDstStageMask = &wait_stage;
    }
    si.signalSemaphoreCount = 1;
    si.pSignalSemaphores = &vsc->frame_present_sem[slot];
    si.commandBufferCount = 1;
    si.pCommandBuffers = &vsc->frame_cb[slot];
    VkResult r = vkQueueSubmit(vsc->queue, 1, &si, vsc->frame_fence[slot]);
    if (r != VK_SUCCESS) {
        char msg[128];
        snprintf(msg, sizeof(msg), "vkQueueSubmit: %s", eng_vk_result_str(r));
        eng__set_last_error(msg);
        return ENG_ERR_VK_CALL;
    }
    vsc->frame_pending[slot] = 1;

    VkPresentInfoKHR pi;
    memset(&pi, 0, sizeof(pi));
    pi.sType = VK_STRUCTURE_TYPE_PRESENT_INFO_KHR;
    pi.waitSemaphoreCount = 1;
    pi.pWaitSemaphores = &vsc->frame_present_sem[slot];
    pi.swapchainCount = 1;
    pi.pSwapchains = &vsc->sc;
    uint32_t idx = (uint32_t)image_index;
    pi.pImageIndices = &idx;
    r = vkQueuePresentKHR(vsc->queue, &pi);
    vsc->current_slot = -1; // frame done; a second end_frame would error
    vsc->current_image = -1;
    if (r == VK_SUBOPTIMAL_KHR) {
        vsc->suboptimal = 1;
        vsc->info.suboptimal = 1;
        return ENG_OK;
    }
    if (r == VK_ERROR_OUT_OF_DATE_KHR) return ENG_ERR_OUT_OF_DATE;
    if (r != VK_SUCCESS) {
        char msg[128];
        snprintf(msg, sizeof(msg), "vkQueuePresentKHR: %s",
                 eng_vk_result_str(r));
        eng__set_last_error(msg);
        return ENG_ERR_VK_CALL;
    }
    return ENG_OK;
#endif
}

int32_t eng_vk_swapchain_info(uint64_t swapchain, EngVkSwapchainInfo* out) {
#ifndef ENGINE_HAS_VULKAN
    (void)swapchain; (void)out;
    return ENG_ERR_NO_VULKAN;
#else
    EngVkSwapchain* vsc = eng_vk_find_sc(swapchain);
    if (!vsc || !out) return ENG_ERR_BAD_ARG;
    *out = vsc->info;
    out->suboptimal = vsc->suboptimal;
    return ENG_OK;
#endif
}

// M0-T9: wait until every submitted frame of this swapchain has completed
// (all pending fences signalled). Used by the offscreen readback test and
// any caller that needs the GPU done before touching rendered output.
int32_t eng_vk_swapchain_wait_idle(uint64_t swapchain, int64_t timeout_ns) {
#ifndef ENGINE_HAS_VULKAN
    (void)swapchain; (void)timeout_ns;
    return ENG_ERR_NO_VULKAN;
#else
    EngVkSwapchain* vsc = eng_vk_find_sc(swapchain);
    if (!vsc || vsc->sc == VK_NULL_HANDLE) return ENG_ERR_BAD_ARG;
    VkFence pending[ENG_VK_FRAMES_IN_FLIGHT];
    int npending = 0;
    for (int i = 0; i < ENG_VK_FRAMES_IN_FLIGHT; i++) {
        if (vsc->frame_pending[i]) pending[npending++] = vsc->frame_fence[i];
    }
    if (npending == 0) return ENG_OK;
    VkResult r = vkWaitForFences(vsc->dev, (uint32_t)npending, pending,
                                 VK_TRUE,
                                 timeout_ns < 0 ? UINT64_MAX
                                                : (uint64_t)timeout_ns);
    if (r == VK_TIMEOUT) {
        eng__set_last_error("wait_idle: frame fence timeout");
        return ENG_ERR_VK_CALL;
    }
    if (r != VK_SUCCESS) {
        char msg[128];
        snprintf(msg, sizeof(msg), "vkWaitForFences: %s", eng_vk_result_str(r));
        eng__set_last_error(msg);
        return ENG_ERR_VK_CALL;
    }
    for (int i = 0; i < ENG_VK_FRAMES_IN_FLIGHT; i++) {
        vsc->frame_pending[i] = 0;
    }
    // begin_frame only resets fences still marked pending, so reset here
    // or the slot's next submit gets a signalled fence.
    vkResetFences(vsc->dev, (uint32_t)npending, pending);
    return ENG_OK;
#endif
}

// --- Raw accessors (M0-T9; declared in eng_vk_raw.h) --------------------------
//
// Cross-shim plumbing for eng_render.c and the native tests: Vulkan
// objects eng_vk owns, exposed as-is. Not part of the Goose-facing API
// (the u64-handle eng_render_* functions are); callers must respect
// eng_vk's lifetimes (objects die with their instance/swapchain/device).

#ifdef ENGINE_HAS_VULKAN

VkDevice eng_vk_raw_device(uint64_t device) {
    EngVkDevice* vd = eng_vk_find_dev(device);
    return vd ? vd->dev : VK_NULL_HANDLE;
}

VkPhysicalDevice eng_vk_raw_physical(uint64_t device) {
    EngVkDevice* vd = eng_vk_find_dev(device);
    return vd ? vd->pd : VK_NULL_HANDLE;
}

int32_t eng_vk_raw_graphics_family(uint64_t device) {
    EngVkDevice* vd = eng_vk_find_dev(device);
    return vd ? vd->graphics_family : -1;
}

// The device's graphics queue (M1-T2): eng_render submits texture-upload
// command buffers outside the swapchain frame window (eng_vk owns the
// frame submits). VK_NULL_HANDLE when the device handle is invalid.
VkQueue eng_vk_raw_queue(uint64_t device) {
    EngVkDevice* vd = eng_vk_find_dev(device);
    return vd ? vd->queue : VK_NULL_HANDLE;
}

int32_t eng_vk_raw_image_count(uint64_t swapchain) {
    EngVkSwapchain* vsc = eng_vk_find_sc(swapchain);
    return vsc ? vsc->n_images : 0;
}

VkImage eng_vk_raw_image(uint64_t swapchain, int32_t index) {
    EngVkSwapchain* vsc = eng_vk_find_sc(swapchain);
    if (!vsc || index < 0 || index >= vsc->n_images) return VK_NULL_HANDLE;
    return vsc->images[index];
}

// The current frame's command buffer: valid (in recording state) between
// begin_frame and end_frame; VK_NULL_HANDLE outside that window.
VkCommandBuffer eng_vk_raw_frame_cb(uint64_t swapchain) {
    EngVkSwapchain* vsc = eng_vk_find_sc(swapchain);
    if (!vsc || vsc->current_slot < 0) return VK_NULL_HANDLE;
    return vsc->frame_cb[vsc->current_slot];
}

// The in-flight frame slot begin_frame last selected (-1 outside the
// frame window). eng_render keys per-slot uniform buffers + descriptor
// sets by it (issue #1 P1); begin_frame waits the slot's fence before
// reselecting it, so a slot's state is reused only once its previous
// frame completed.
int32_t eng_vk_raw_frame_slot(uint64_t swapchain) {
    EngVkSwapchain* vsc = eng_vk_find_sc(swapchain);
    return vsc ? vsc->current_slot : -1;
}

// The swapchain's frame counter (see eng_vk_raw.h): begin_frame
// increments it after selecting the slot, so it is constant across one
// frame's recording window and unique per frame.
int64_t eng_vk_raw_frame_index(uint64_t swapchain) {
    EngVkSwapchain* vsc = eng_vk_find_sc(swapchain);
    if (!vsc || vsc->sc == VK_NULL_HANDLE) return -1;
    return vsc->frame_index;
}

#endif // ENGINE_HAS_VULKAN
