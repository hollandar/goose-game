// Swapchain lifecycle test (M0-T7 + M0-T8, PLAN.md test criteria):
//   * headless offscreen variant (VK_EXT_headless_surface): swapchain
//     create/info, a few acquires, one recreate — no window system needed;
//     skipped gracefully when the loader/ICD does not expose the extension;
//   * windowed variant (GLFW + Vulkan build, under Xvfb on CI): window
//     FIRST (the instance must enable GLFW's required extensions), surface
//     from the window, 640x480 swapchain, info asserts, a 30-frame
//     acquire/present loop (out-of-date -> recreate), then a scripted
//     resize to 800x600 -> recreate at the new extent -> more frames;
//   * M0-T8 frames-in-flight: a fresh swapchain runs a 100-frame
//     begin_frame/end_frame loop (50 rotations of the K=2 slot ring,
//     fence gating exercised) plus the call-order guards (end without
//     begin, begin without end, bad image index);
//   * everywhere else (no loader, stub window backend, no display) the
//     graceful skip paths are exercised and must exit 0.
//
// Registered unconditionally; hard assertions only run where a runtime
// (loader + ICD + surface) actually exists. The final validation-error
// gate (zero errors) covers every lifecycle above, M0-T8 included.
#define _POSIX_C_SOURCE 199309L // nanosleep under strict -std=c11
#include "check.h"
#include "eng_vk.h"
#include "eng_vk_raw.h" // frame CB + image accessors for the transition barrier

#include <stdio.h>
#include <string.h>
#include <time.h>
#ifdef _WIN32
#include <windows.h> // Sleep for sleep_ms (nanosleep is POSIX-only)
#endif

// Build an EngStr (the { data, len } slice Goose's `const u8[:]` arrives
// as) from a C string literal — same helper shape as test_vk.c.
static EngStr engstr(const char* s) {
    EngStr r;
    r.data = s;
    r.len = (int64_t)strlen(s);
    return r;
}

static void sleep_ms(int ms) {
#ifdef _WIN32
    Sleep((DWORD)ms);
#else
    struct timespec ts;
    ts.tv_sec = ms / 1000;
    ts.tv_nsec = (long)(ms % 1000) * 1000 * 1000;
    nanosleep(&ts, NULL);
#endif
}

// Acquire + present one frame. Returns 1 when the frame was presented,
// 0 when the swapchain went out of date (caller must recreate), and
// hard-fails on any other error (a real failure, not a missing runtime).
static int present_one_frame(uint64_t sc, EngVkSwapchainInfo* si) {
    int64_t idx = eng_vk_swapchain_acquire(sc, 1000000000 /* 1s */);
    if (idx == ENG_ERR_OUT_OF_DATE) return 0;
    CHECK(idx >= 0);
    CHECK((uint64_t)idx < si->image_count);
    int32_t pr = eng_vk_swapchain_present(sc, idx);
    if (pr == ENG_ERR_OUT_OF_DATE) return 0;
    CHECK(pr == ENG_OK);
    return 1;
}

// Empty-frame transition: nothing rendered the acquired image, so it is
// still in UNDEFINED layout — present requires PRESENT_SRC
// (VUID-VkPresentInfoKHR-pImageIndices-01296; the validation layer, which
// CI's lavapipe image lacks, enforces it). The raw acquire/present path
// gets this transition from eng_vk_swapchain_present itself; the
// begin/end path's contract is that the caller records into the frame CB
// (the render-pass path gets it from the pass's finalLayout instead), so
// record it here via the raw frame-CB accessor.
static void record_transition_to_present(uint64_t sc, int64_t idx,
                                         int32_t fam) {
    VkCommandBuffer cb = eng_vk_raw_frame_cb(sc);
    VkImageMemoryBarrier b;
    memset(&b, 0, sizeof(b));
    b.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
    b.oldLayout = VK_IMAGE_LAYOUT_UNDEFINED;
    b.newLayout = VK_IMAGE_LAYOUT_PRESENT_SRC_KHR;
    // EXCLUSIVE image: src and dst must be equal unless both name valid
    // families for a transfer (VUID-VkImageMemoryBarrier-image-04069).
    // Single graphics family: fam -> fam, no ownership change.
    b.srcQueueFamilyIndex = (uint32_t)fam;
    b.dstQueueFamilyIndex = (uint32_t)fam;
    b.image = eng_vk_raw_image(sc, (int32_t)idx);
    b.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    b.subresourceRange.levelCount = 1;
    b.subresourceRange.layerCount = 1;
    vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,
                         VK_PIPELINE_STAGE_TRANSFER_BIT, 0,
                         0, NULL, 0, NULL, 1, &b);
}

// M0-T8 frames-in-flight variant of present_one_frame: begin_frame
// (fence-gated slot pick + acquire) then end_frame (submit + present).
// Same return contract: 1 presented, 0 out-of-date.
static int present_one_frame_fif(uint64_t sc, EngVkSwapchainInfo* si,
                                 int32_t fam) {
    int64_t idx = eng_vk_swapchain_begin_frame(sc, 1000000000 /* 1s */);
    if (idx == ENG_ERR_OUT_OF_DATE) return 0;
    CHECK(idx >= 0);
    CHECK((uint64_t)idx < si->image_count);
    record_transition_to_present(sc, idx, fam);
    int32_t pr = eng_vk_swapchain_end_frame(sc, idx);
    if (pr == ENG_ERR_OUT_OF_DATE) return 0;
    CHECK(pr == ENG_OK);
    return 1;
}

int main(void) {
    // --- bad handles are errors, not crashes (only meaningful with a
    // loader linked; without one every call returns ENG_ERR_NO_VULKAN). --
    EngVkSwapchainInfo si;
    memset(&si, 0, sizeof(si));

    uint64_t win = 0;
    if (eng_vk_window_surface_supported()) {
        // Window FIRST: eng_vk_instance_create enables GLFW's required
        // instance extensions (VK_KHR_surface + the platform surface
        // extension), which it can only do once a window exists.
        win = eng_window_create(640, 480, engstr("swapchain-test"));
        if (win == 0) {
            printf("skip: window create failed (%s)\n", eng_last_error());
            return 0;
        }
    }

    uint64_t inst = eng_vk_instance_create(1); // validation on: messenger gate below
    if (inst == 0) {
        if (win) eng_window_destroy(win);
        printf("skip: no Vulkan instance (%s)\n", eng_last_error());
        return 0;
    }

    int32_t phys = eng_vk_physical_count(inst);
    CHECK(phys >= 0);
    if (phys == 0) {
        printf("skip: no Vulkan ICD (instance ok, 0 physical devices)\n");
        if (win) eng_window_destroy(win);
        eng_vk_instance_destroy(inst);
        return 0;
    }

    uint64_t dev = eng_vk_device_create(inst, engstr(""));
    if (dev == 0) {
        printf("skip: no Vulkan device (%s)\n", eng_last_error());
        if (win) eng_window_destroy(win);
        eng_vk_instance_destroy(inst);
        return 0;
    }
    int32_t fam = eng_vk_raw_graphics_family(dev); // EXCLUSIVE barrier dst

    // Bad handles: now that a loader exists, these must be clean errors.
    CHECK(eng_vk_swapchain_info(0, &si) == ENG_ERR_BAD_ARG);
    CHECK(eng_vk_swapchain_acquire(0, -1) == ENG_ERR_BAD_ARG);
    CHECK(eng_vk_swapchain_present(0, 0) == ENG_ERR_BAD_ARG);
    CHECK(eng_vk_swapchain_begin_frame(0, -1) == ENG_ERR_BAD_ARG);
    CHECK(eng_vk_swapchain_end_frame(0, 0) == ENG_ERR_BAD_ARG);
    CHECK(eng_vk_swapchain_recreate(0, 1, 1) == ENG_ERR_BAD_ARG);
    CHECK(eng_vk_surface_create(inst, 9999) == 0); // invalid window handle

    // Validation-gate baseline (see the gate at the end): the loader
    // forwards ICD init failures as ERROR-severity debug messages, so a
    // machine with broken/absent-GPU ICDs (every non-lavapipe ICD on a
    // GPU-less box) already has a nonzero count after physical-device
    // enumeration. The gate is about the swapchain lifecycle, so compare
    // deltas against this point. Found by M0-T9 on a llvmpipe-only dev box.
    int32_t verr0 = eng_vk_validation_errors(inst);
    CHECK(verr0 >= 0);

    // --- headless offscreen variant (VK_EXT_headless_surface) ---------------
    uint64_t hsurf = eng_vk_headless_surface_create(inst);
    if (hsurf == 0) {
        printf("note: headless surface unavailable (%s)\n", eng_last_error());
    } else {
        uint64_t hsc = eng_vk_swapchain_create(inst, hsurf, dev, 320, 240);
        CHECK(hsc != 0);
        EngVkSwapchainInfo hi;
        memset(&hi, 0, sizeof(hi));
        CHECK(eng_vk_swapchain_info(hsc, &hi) == ENG_OK);
        CHECK(hi.width > 0 && hi.height > 0);
        CHECK(hi.image_count >= 1);
        CHECK(hi.format != 0);
        CHECK(hi.present_mode != 0);
        printf("headless swapchain: %ux%u x%u fmt=%u mode=%d\n",
               hi.width, hi.height, hi.image_count, hi.format, hi.present_mode);
        // Acquires (no present: offscreen surface, and M0-T7's criterion is
        // the acquire/recreate lifecycle here). Capped at the swapchain's
        // image count: with no present, acquired images never return, so
        // one more acquire than there are images fails (VK_NOT_READY on
        // headless surfaces — found by M0-T9 on llvmpipe's x4 swapchain).
        for (int i = 0; i < 5 && i < (int)hi.image_count; i++) {
            int64_t idx = eng_vk_swapchain_acquire(hsc, 1000000000);
            CHECK(idx >= 0);
            CHECK((uint64_t)idx < hi.image_count);
        }
        // Recreate in place (same handle), then verify the new extent.
        CHECK(eng_vk_swapchain_recreate(hsc, 640, 480) == ENG_OK);
        CHECK(eng_vk_swapchain_info(hsc, &hi) == ENG_OK);
        CHECK(hi.width > 0 && hi.height > 0);
        eng_vk_swapchain_destroy(hsc);
        eng_vk_swapchain_destroy(hsc); // double-destroy: safe no-op
        eng_vk_surface_destroy(hsurf);
        eng_vk_surface_destroy(hsurf); // double-destroy: safe no-op
    }

    // --- windowed variant ---------------------------------------------------
    if (win != 0) {
        uint64_t surf = eng_vk_surface_create(inst, win);
        if (surf == 0) {
            printf("note: window surface unavailable (%s)\n", eng_last_error());
        } else {
            uint64_t sc = eng_vk_swapchain_create(inst, surf, dev, 640, 480);
            CHECK(sc != 0);
            memset(&si, 0, sizeof(si));
            CHECK(eng_vk_swapchain_info(sc, &si) == ENG_OK);
            CHECK(si.width > 0 && si.height > 0);
            CHECK(si.image_count >= 1);
            CHECK(si.format != 0);
            CHECK(si.present_mode != 0);
            printf("window swapchain: %ux%u x%u fmt=%u mode=%d\n",
                   si.width, si.height, si.image_count, si.format, si.present_mode);

            // 30 frames presented (M0-T7 criterion). Out-of-date anywhere
            // in the cycle -> recreate and continue.
            int presented = 0;
            for (int attempt = 0; attempt < 300 && presented < 30; attempt++) {
                if (!present_one_frame(sc, &si)) {
                    CHECK(eng_vk_swapchain_recreate(sc, 640, 480) == ENG_OK);
                    CHECK(eng_vk_swapchain_info(sc, &si) == ENG_OK);
                    continue;
                }
                presented++;
            }
            CHECK(presented == 30);

            // Scripted resize -> out of date -> recreate at the new extent.
            // GLFW sizes windows in points and swapchains in pixels.
            int32_t before_w, before_h;
            CHECK(eng_window_framebuffer_size(win, &before_w, &before_h) == ENG_OK);
            CHECK(eng_window_resize(win, 800, 600) == ENG_OK);
            int32_t fw = 0, fh = 0;
            for (int i = 0; i < 200; i++) { // settle: Xvfb has no WM, so the
                eng_window_framebuffer_size(win, &fw, &fh); // resize lands
                if (fw == before_w * 5 / 4 && fh == before_h * 5 / 4) break;          // promptly
                sleep_ms(10);
            }
            CHECK(fw == before_w * 5 / 4 && fh == before_h * 5 / 4);
            CHECK(eng_vk_swapchain_recreate(sc, fw, fh) == ENG_OK);
            CHECK(eng_vk_swapchain_info(sc, &si) == ENG_OK);
            CHECK(si.width == (uint32_t)fw && si.height == (uint32_t)fh);
            printf("resized swapchain: %ux%u\n", si.width, si.height);

            // The new swapchain must present too.
            presented = 0;
            for (int attempt = 0; attempt < 100 && presented < 5; attempt++) {
                if (!present_one_frame(sc, &si)) {
                    CHECK(eng_vk_swapchain_recreate(sc, fw, fh) == ENG_OK);
                    CHECK(eng_vk_swapchain_info(sc, &si) == ENG_OK);
                    continue;
                }
                presented++;
            }
            CHECK(presented == 5);
            eng_vk_swapchain_destroy(sc); // M0-T8 section gets a fresh one

            // --- M0-T8: frames-in-flight begin/end loop ----------------------
            // Fresh swapchain (the standalone acquire/present path above and
            // the begin/end path must not share one). 100 frames = 50 full
            // rotations of the K=2 slot ring, so every frame's fence gating
            // is exercised; out-of-date anywhere -> recreate and continue.
            uint64_t sc2 = eng_vk_swapchain_create(inst, surf, dev, fw, fh);
            CHECK(sc2 != 0);
            EngVkSwapchainInfo fi;
            memset(&fi, 0, sizeof(fi));
            CHECK(eng_vk_swapchain_info(sc2, &fi) == ENG_OK);
            presented = 0;
            for (int attempt = 0; attempt < 1000 && presented < 100; attempt++) {
                if (!present_one_frame_fif(sc2, &fi, fam)) {
                    CHECK(eng_vk_swapchain_recreate(sc2, fw, fh) == ENG_OK);
                    CHECK(eng_vk_swapchain_info(sc2, &fi) == ENG_OK);
                    continue;
                }
                presented++;
            }
            CHECK(presented == 100); // PLAN M0-T8: 100-frame run

            // Call-order guards: end without begin, begin without end, and
            // a bad image index are all clean errors, not crashes.
            CHECK(eng_vk_swapchain_end_frame(sc2, 0) == ENG_ERR_BAD_ARG);
            int64_t gidx = eng_vk_swapchain_begin_frame(sc2, -1);
            CHECK(gidx >= 0 || gidx == ENG_ERR_OUT_OF_DATE);
            if (gidx >= 0) {
                CHECK(eng_vk_swapchain_begin_frame(sc2, -1) == ENG_ERR_BAD_ARG);
                CHECK(eng_vk_swapchain_end_frame(sc2, -1) == ENG_ERR_BAD_ARG);
                record_transition_to_present(sc2, gidx, fam); // it still presents
                CHECK(eng_vk_swapchain_end_frame(sc2, gidx) == ENG_OK);
            }

            eng_vk_swapchain_destroy(sc2);
            eng_vk_swapchain_destroy(sc2); // double-destroy: safe no-op
            eng_vk_surface_destroy(surf);
            eng_vk_surface_destroy(surf); // double-destroy: safe no-op
        }
        eng_window_destroy(win);
        eng_window_destroy(win); // double-destroy: safe no-op
    }

    // --- validation gate (M0-T7 criterion): a clean swapchain lifecycle
    // produces zero validation-layer errors. Without the layer installed
    // the messenger (and thus the counter) is absent, so this holds too.
    // ICD enumeration noise is baselined above (verr0); the gate is the
    // lifecycle delta.
    int32_t verr = eng_vk_validation_errors(inst);
    CHECK(verr >= verr0);
    printf("validation errors: %d (lifecycle delta %d)\n", verr, verr - verr0);
    CHECK(verr - verr0 == 0);

    eng_vk_device_destroy(dev);
    eng_vk_instance_destroy(inst);
    eng_window_term();
    printf("swapchain ok\n");
    return 0;
}
