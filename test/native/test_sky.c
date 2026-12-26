// Sky pipeline test (M1-T9 + issue #2): eng_render_pipeline_sky create +
// draw_sky recording end to end, and the argument-validation contract of
// draw_sky's handle lists — a sized list with a null data pointer must
// fail with ENG_ERR_BAD_ARG (validated up front), not crash in the
// texture/sampler resolve loops (issue #2).
//
// The sky block here is the identity view-projection with the camera at
// the origin (a legal, if uninteresting, sky: every pixel samples the
// direction it looks); all handle lists are zero (the pipeline
// fallbacks), so no texture upload is needed — this test is about the
// pipeline's validation + recording paths, not the sky's math (the
// golden math lives in test/unit/99_skybox).
//
// Skips gracefully (exit 0) without a loader / device / headless
// surface. Needs the skybox SPIR-V (tools/build_shaders.py).
#define _POSIX_C_SOURCE 200809L
#include "check.h"
#include "eng_vk.h"
#include "eng_render.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef ENG_SHADER_DIR
#define ENG_SHADER_DIR "shaders/spv"
#endif

#define TEST_W 64
#define TEST_H 64

static EngStr engstr(const char* s) {
    EngStr r;
    r.data = s;
    r.len = (int64_t)strlen(s);
    return r;
}

static int read_file(const char* path, uint8_t** out, int64_t* out_len) {
    FILE* f = fopen(path, "rb");
    if (!f) return -1;
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (n < 0) { fclose(f); return -1; }
    uint8_t* buf = (uint8_t*)malloc((size_t)n);
    if (!buf) { fclose(f); return -1; }
    if (fread(buf, 1, (size_t)n, f) != (size_t)n) {
        free(buf); fclose(f); return -1;
    }
    fclose(f);
    *out = buf;
    *out_len = (int64_t)n;
    return 0;
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    uint64_t inst = eng_vk_instance_create(0);
    if (!inst) {
        printf("skip: no Vulkan instance (%s)\n", eng_last_error());
        return 0;
    }
    uint64_t dev = eng_vk_device_create(inst, engstr(""));
    if (!dev) {
        printf("skip: no Vulkan device (%s)\n", eng_last_error());
        eng_vk_instance_destroy(inst);
        return 0;
    }
    uint64_t surf = eng_vk_headless_surface_create(inst);
    if (!surf) {
        printf("skip: no headless surface (%s)\n", eng_last_error());
        eng_vk_device_destroy(dev);
        eng_vk_instance_destroy(inst);
        return 0;
    }
    uint64_t sc = eng_vk_swapchain_create(inst, surf, dev, TEST_W, TEST_H);
    if (!sc) {
        printf("skip: headless swapchain failed (%s)\n", eng_last_error());
        eng_vk_surface_destroy(surf);
        eng_vk_device_destroy(dev);
        eng_vk_instance_destroy(inst);
        return 0;
    }
    EngVkSwapchainInfo si;
    memset(&si, 0, sizeof(si));
    CHECK(eng_vk_swapchain_info(sc, &si) == ENG_OK);

    // --- SPIR-V (build_shaders.py output) -----------------------------------
    uint8_t *vert_spv = NULL, *frag_spv = NULL;
    int64_t vert_len = 0, frag_len = 0;
    char path[512];
    snprintf(path, sizeof(path), ENG_SHADER_DIR "/skybox__default.vertex.spv");
    if (read_file(path, &vert_spv, &vert_len) != 0) {
        printf("FAIL: %s missing — run: python3 tools/build_shaders.py\n", path);
        return 1;
    }
    snprintf(path, sizeof(path), ENG_SHADER_DIR "/skybox__default.fragment.spv");
    if (read_file(path, &frag_spv, &frag_len) != 0) {
        printf("FAIL: %s missing — run: python3 tools/build_shaders.py\n", path);
        return 1;
    }

    // --- render pass + sky pipeline ------------------------------------------
    // No depth attachment: the sky writes no depth; the test never draws
    // geometry. Binding spec = render_bindings.goose's SKYBOX_DEFAULT
    // tables: sky UB@0 (160 B), (texture, sampler) pairs @1/2 (equirect)
    // and @3/4 (cubemap) — 2 texture + 2 sampler bindings.
    uint64_t rp = eng_render_render_pass_create(dev, (int32_t)si.format, 0);
    CHECK(rp != 0);
    EngStr vert = { (char*)vert_spv, vert_len };
    EngStr frag = { (char*)frag_spv, frag_len };
    int64_t bindings[] = {
        0, ENG_RENDER_BIND_UNIFORM, 160,
        1, ENG_RENDER_BIND_TEXTURE, 0,   2, ENG_RENDER_BIND_SAMPLER, 0,
        3, ENG_RENDER_BIND_TEXTURE, 0,   4, ENG_RENDER_BIND_SAMPLER, 0,
    };
    EngI64Slice bspec = { bindings,
                          (int64_t)(sizeof(bindings) / sizeof(bindings[0])) };
    uint64_t pipe = eng_render_pipeline_sky(dev, rp, vert, frag,
                                             engstr("vertMain"),
                                             engstr("fragMain"), bspec);
    CHECK(pipe != 0);
    if (!pipe) { printf("FAIL: pipeline sky: %s\n", eng_last_error()); return 1; }

    // The sky block: identity inv_view_proj, zero rotation (columns =
    // identity), cam_pos (0,0,0), params (intensity 1, equirect path).
    // 40 floats = the reflected 160-byte block.
    float sky_blk[] = {
        1, 0, 0, 0,  0, 1, 0, 0,  0, 0, 1, 0,  0, 0, 0, 1,   // inv_view_proj
        1, 0, 0, 0,  0, 1, 0, 0,  0, 0, 1, 0,  0, 0, 0, 1,   // rotation
        0, 0, 0, 0,                                          // cam_pos (+pad)
        1, 0, 0, 0,                                          // params
    };
    CHECK(sizeof(sky_blk) == 160);
    EngF32Slice blk = { sky_blk, 40 };
    uint64_t tex0[] = { 0, 0 };   // (equirect, cubemap) — fallbacks
    uint64_t samp0[] = { 0, 0 };
    EngU64Slice tx = { tex0, 2 }, sp = { samp0, 2 };

    // --- one frame: the validation contract + a valid recording -------------
    int64_t fidx = eng_vk_swapchain_begin_frame(sc, 1000000000);
    CHECK(fidx >= 0);
    uint64_t fb = eng_render_framebuffer_create(dev, rp, sc, (int32_t)fidx,
                                                (int32_t)si.width,
                                                (int32_t)si.height);
    CHECK(fb != 0);
    CHECK(eng_render_begin_pass(sc, rp, fb, 0, 0, si.width, si.height,
                                0.0f, 0.0f, 0.0f, 1.0f) == ENG_OK);

    // Issue #2: sized handle lists with null data pointers must be
    // rejected up front (ENG_ERR_BAD_ARG + eng_last_error), not crash
    // indexing textures.data[i] / samplers.data[i] in the resolve loops.
    CHECK(eng_render_draw_sky(sc, pipe, blk,
                               (EngU64Slice) { NULL, 2 }, sp)
          == ENG_ERR_BAD_ARG);
    CHECK(strstr(eng_last_error(), "null") != NULL);
    CHECK(eng_render_draw_sky(sc, pipe, blk, tx,
                               (EngU64Slice) { NULL, 2 })
          == ENG_ERR_BAD_ARG);
    CHECK(strstr(eng_last_error(), "null") != NULL);
    // The documented contract still holds alongside: wrong sizes and a
    // null frame pointer are BAD_ARG too.
    CHECK(eng_render_draw_sky(sc, pipe, blk,
                               (EngU64Slice) { tex0, 1 }, sp)
          == ENG_ERR_BAD_ARG);
    CHECK(eng_render_draw_sky(sc, pipe, (EngF32Slice) { NULL, 40 }, tx, sp)
          == ENG_ERR_BAD_ARG);

    // Positive control: the same call with valid lists records fine
    // (the checks above must not reject a legal draw).
    CHECK(eng_render_draw_sky(sc, pipe, blk, tx, sp) == ENG_OK);
    CHECK(eng_render_end_pass(sc) == ENG_OK);
    CHECK(eng_vk_swapchain_end_frame(sc, fidx) == ENG_OK);
    CHECK(eng_vk_swapchain_wait_idle(sc, 1000000000) == ENG_OK);

    // --- cleanup ----------------------------------------------------------------
    eng_render_framebuffer_destroy(fb);
    eng_render_pipeline_destroy(pipe);
    eng_render_render_pass_destroy(rp);
    eng_vk_swapchain_destroy(sc);
    eng_vk_surface_destroy(surf);
    eng_vk_device_destroy(dev);
    eng_vk_instance_destroy(inst);
    free(vert_spv);
    free(frag_spv);
    printf("sky ok\n");
    return 0;
}