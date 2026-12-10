// Engine Vulkan device shim — M0-T6 (PLAN.md; R-REN-1, R-PLAT-4).
//
// Two compile modes (CMakeLists.txt picks):
//   * ENGINE_HAS_VULKAN — the Vulkan loader (libvulkan) was found at
//     configure time; the real implementation below compiles in.
//   * otherwise — every entry point takes a graceful no-loader path
//     (ENG_ERR_NO_VULKAN + eng_last_error message), so programs and tests
//     link and run on machines without a Vulkan runtime. Same
//     machine-independence pattern as the headless window stub.
//
// Main-thread only (engine.build sidecar), like every shim here.
#include "eng_vk.h"

#include <stdio.h>
#include <string.h>

#ifdef ENGINE_HAS_VULKAN
#include <vulkan/vulkan.h>
#endif

#define ENG_VK_MAX_INSTANCES 4
#define ENG_VK_MAX_DEVICES   4
#define ENG_VK_MAX_PHYS      16 // physical devices probed per selection

// --- tables (1-based handles; 0 = invalid) --------------------------------------

typedef struct EngVkInstance {
    int32_t used;
#ifdef ENGINE_HAS_VULKAN
    VkInstance inst;
    int32_t validation;      // as requested at create
    int32_t messenger;       // debug messenger active
    int32_t error_count;     // messenger errors so far (validation gate)
    PFN_vkDestroyDebugUtilsMessengerEXT destroy_messenger;
    VkDebugUtilsMessengerEXT messenger_ext;
#endif
} EngVkInstance;

typedef struct EngVkDevice {
    int32_t used;
#ifdef ENGINE_HAS_VULKAN
    VkDevice dev;
    VkPhysicalDevice pd;     // the selected physical device
    int32_t graphics_family; // -1 = none (cannot happen: selection requires it)
    int32_t compute_family;  // -1 = none
#endif
} EngVkDevice;

static EngVkInstance g_inst[ENG_VK_MAX_INSTANCES];
static EngVkDevice   g_dev[ENG_VK_MAX_DEVICES];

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
    vkEnumerateInstanceExtensionProperties(NULL, &n, NULL);
    static VkExtensionProperties props[64]; // main-thread only
    if (n > 64) n = 64;
    if (vkEnumerateInstanceExtensionProperties(NULL, &n, props) != VK_SUCCESS) return 0;
    for (uint32_t i = 0; i < n; i++) {
        if (strcmp(props[i].extensionName, name) == 0) return 1;
    }
    return 0;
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
    const char* layers[1] = { "VK_LAYER_KHRONOS_validation" };
    const char* exts[1]   = { VK_EXT_DEBUG_UTILS_EXTENSION_NAME };
    uint32_t layer_count = 0, ext_count = 0;
    if (validation) {
        int layer_ok = eng_vk_has_instance_layer(layers[0]);
        int ext_ok = eng_vk_has_instance_extension(exts[0]);
        if (layer_ok) layer_count = 1;
        if (ext_ok) ext_count = 1;
        if (!layer_ok || !ext_ok) {
            fprintf(stderr,
                "[vulkan] validation requested but %s — continuing without it\n",
                !layer_ok ? "layer VK_LAYER_KHRONOS_validation is absent"
                          : "extension VK_EXT_debug_utils is absent");
        }
    }

    VkApplicationInfo app;
    memset(&app, 0, sizeof(app));
    app.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO;
    app.apiVersion = VK_API_VERSION_1_0;

    VkInstanceCreateInfo ci;
    memset(&ci, 0, sizeof(ci));
    ci.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
    ci.pApplicationInfo = &app;
    ci.enabledLayerCount = layer_count;
    ci.ppEnabledLayerNames = layers;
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

    if (layer_count && ext_count) {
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

    VkDeviceCreateInfo dci;
    memset(&dci, 0, sizeof(dci));
    dci.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO;
    dci.queueCreateInfoCount = qc_count;
    dci.pQueueCreateInfos = qc;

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
    vd->dev = dev;
    vd->pd = phys[chosen];
    vd->graphics_family = gfx;
    vd->compute_family = compute;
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
