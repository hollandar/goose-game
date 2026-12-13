// M2-T1 (PLAN.md): the 'pbr_lights' pipeline end to end in native C —
// the binding-14 storage-buffer light list, eng_render_draw_mesh's
// trailing lights slice, and the shader's light loop. This is the
// Goose-free regression test for the storage path (test/unit/120_lights
// covers the scene-side builder + golden draw).
//
// Scene: a white quad on z=0, camera (0,0,3) fov 50°, drawn twice:
//   frame 1 — light block with count = 0: the PBR_LIGHTS variant lights
//             from the list only (the frame block's light_dir/color are
//             ignored under the define), so the quad stays black;
//   frame 2 — count = 1, a white point light (intensity 2, range 5) at
//             (0,0,1.5): the quad center gets ~0.29 linear (inverse-
//             square 1/1.5^2 x range window), i.e. clearly lit under
//             either linear or sRGB output interpretation.
// Each frame's result is read back via eng_render_readback_record (the
// staging buffer is re-recorded per frame) and asserted.
//
// Skips gracefully (exit 0) without a loader / device / headless
// surface. Needs the mesh_pbr SPIR-V (tools/build_shaders.py).
#define _POSIX_C_SOURCE 199309L
#include "check.h"
#include "eng_vk.h"
#include "eng_render.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef ENG_SHADER_DIR
#define ENG_SHADER_DIR "shaders/spv"
#endif

#define TEST_W 128
#define TEST_H 128

// The reflected pbr_lights light-list block (render_bindings.goose):
// 544 bytes — count f32 @0, pad, lights[8] @32, 64 B stride.
#define LIGHT_BLOCK_FLOATS 136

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

// One full frame: begin -> framebuffer -> pass -> draw the quad with the
// given light block -> end_pass -> record the readback -> submit -> idle.
// Returns ENG_OK / negative; fidx is echoed for the readback record.
static int draw_frame(uint64_t dev, uint64_t sc, uint64_t rp, uint64_t pipe,
                      uint64_t mesh, uint64_t rb, EngF32Slice mw,
                      EngF32Slice fr, EngF32Slice wq, EngU64Slice tx,
                      EngU64Slice sp, EngF32Slice lights, int32_t w,
                      int32_t h, int64_t* out_fidx) {
    int64_t fidx = eng_vk_swapchain_begin_frame(sc, 1000000000);
    if (fidx < 0) return ENG_ERR_BAD_ARG;
    uint64_t fb = eng_render_framebuffer_create(dev, rp, sc, (int32_t)fidx, w, h);
    if (!fb) return ENG_ERR_BAD_ARG;
    // Black clear (format-interpretation-agnostic background).
    if (eng_render_begin_pass(sc, rp, fb, 0, 0, w, h,
                              0.0f, 0.0f, 0.0f, 1.0f) != ENG_OK) {
        eng_render_framebuffer_destroy(fb);
        return ENG_ERR_BAD_ARG;
    }
    eng_render_pipeline_new_frame(pipe);
    if (eng_render_draw_mesh(sc, pipe, mesh, mw, fr, tx, sp, wq, lights)
        != ENG_OK) {
        eng_render_end_pass(sc);
        eng_render_framebuffer_destroy(fb);
        return ENG_ERR_BAD_ARG;
    }
    if (eng_render_end_pass(sc) != ENG_OK) {
        eng_render_framebuffer_destroy(fb);
        return ENG_ERR_BAD_ARG;
    }
    if (eng_render_readback_record(rb, sc, (int32_t)fidx) != ENG_OK) {
        eng_render_framebuffer_destroy(fb);
        return ENG_ERR_BAD_ARG;
    }
    if (eng_vk_swapchain_end_frame(sc, fidx) != ENG_OK) {
        eng_render_framebuffer_destroy(fb);
        return ENG_ERR_BAD_ARG;
    }
    if (eng_vk_swapchain_wait_idle(sc, 1000000000) != ENG_OK) {
        eng_render_framebuffer_destroy(fb);
        return ENG_ERR_BAD_ARG;
    }
    eng_render_framebuffer_destroy(fb);
    *out_fidx = fidx;
    return ENG_OK;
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
    snprintf(path, sizeof(path), ENG_SHADER_DIR "/mesh_pbr__pbr_lights.vertex.spv");
    if (read_file(path, &vert_spv, &vert_len) != 0) {
        printf("FAIL: %s missing — run: python3 tools/build_shaders.py\n", path);
        return 1;
    }
    snprintf(path, sizeof(path), ENG_SHADER_DIR "/mesh_pbr__pbr_lights.fragment.spv");
    if (read_file(path, &frag_spv, &frag_len) != 0) {
        printf("FAIL: %s missing — run: python3 tools/build_shaders.py\n", path);
        return 1;
    }

    // --- render pass + lights pipeline ----------------------------------------
    uint64_t rp = eng_render_render_pass_create(dev, (int32_t)si.format, 0);
    CHECK(rp != 0);
    EngStr vert = { (char*)vert_spv, vert_len };
    EngStr frag = { (char*)frag_spv, frag_len };
    // The default binding spec + the light-list storage buffer (14).
    int64_t bindings[] = {
        0, ENG_RENDER_BIND_UNIFORM, 64,
        1, ENG_RENDER_BIND_UNIFORM, 192,
        2, ENG_RENDER_BIND_TEXTURE, 0,   3, ENG_RENDER_BIND_SAMPLER, 0,
        4, ENG_RENDER_BIND_TEXTURE, 0,   5, ENG_RENDER_BIND_SAMPLER, 0,
        6, ENG_RENDER_BIND_TEXTURE, 0,   7, ENG_RENDER_BIND_SAMPLER, 0,
        8, ENG_RENDER_BIND_TEXTURE, 0,   9, ENG_RENDER_BIND_SAMPLER, 0,
        10, ENG_RENDER_BIND_TEXTURE, 0,  11, ENG_RENDER_BIND_SAMPLER, 0,
        14, ENG_RENDER_BIND_STORAGE_BUFFER, 544,
    };
    EngI64Slice bspec = { bindings, (int64_t)(sizeof(bindings) / sizeof(bindings[0])) };
    uint64_t pipe = eng_render_pipeline_mesh(dev, rp, vert, frag,
                                             engstr("vertMain"),
                                             engstr("fragMain"),
                                             bspec, 64, 1, 6);
    if (!pipe) { printf("FAIL: pipeline mesh: %s\n", eng_last_error()); return 1; }
    CHECK(pipe != 0);

    // --- quad mesh (48 B/vertex: pos3 nrm3 tan4 uv2) --------------------------
    float verts[] = {
        // pos             nrm           tan             uv
        -0.5f, -0.5f, 0.0f,  0.0f, 0.0f, 1.0f,  1.0f, 0.0f, 0.0f, 1.0f,  0.0f, 0.0f,
         0.5f, -0.5f, 0.0f,  0.0f, 0.0f, 1.0f,  1.0f, 0.0f, 0.0f, 1.0f,  1.0f, 0.0f,
         0.5f,  0.5f, 0.0f,  0.0f, 0.0f, 1.0f,  1.0f, 0.0f, 0.0f, 1.0f,  1.0f, 1.0f,
        -0.5f,  0.5f, 0.0f,  0.0f, 0.0f, 1.0f,  1.0f, 0.0f, 0.0f, 1.0f,  0.0f, 1.0f,
    };
    uint32_t idx[] = { 0, 1, 2, 0, 2, 3 };
    EngF32Slice vs = { verts, (int64_t)(sizeof(verts) / sizeof(verts[0])) };
    EngU32Slice is = { idx, (int64_t)(sizeof(idx) / sizeof(idx[0])) };
    uint64_t mesh = eng_render_mesh_create(dev, vs, 4, is, 6);
    CHECK(mesh != 0);
    CHECK(eng_render_mesh_wait(mesh) == ENG_OK);

    uint64_t rb = eng_render_readback_create(dev, sc, (int32_t)si.width,
                                             (int32_t)si.height);
    CHECK(rb != 0);

    // --- material + frame (same as test_pbr_mesh) -----------------------------
    float mat_white[] = { 1.0f, 1.0f, 1.0f, 1.0f,
                          0.0f, 1.0f, 0.0f, 0.0f,
                          0.0f, 0.0f, 0.0f, 0.0f,
                          1.0f, 1.0f, 0.0f, 0.0f };
    const double PI = 3.14159265358979323846;
    const double f = 1.0 / tan(50.0 * (PI / 180.0) * 0.5);
    float frame[] = {
        1, 0, 0, 0,  0, 1, 0, 0,  0, 0, 1, 0,  0, 0, -3, 1,   // view
        f, 0, 0, 0,  0, f, 0, 0,  0, 0, 100.0 / (0.1 - 100.0), -1.0,
            0, 0, 0.1 * 100.0 / (0.1 - 100.0), 0,               // proj
        0, 0, 1, 0,                                             // light_dir
        PI, PI, PI, 0,                                          // light_color
        0, 0, 3, 0,                                             // cam_pos
        0, 0, 0, 0,                                             // fog (off)
    };
    CHECK(sizeof(frame) == 192);
    float world[] = { 1, 0, 0, 0,  0, 1, 0, 0,  0, 0, 1, 0,  0, 0, 0, 1 };
    EngF32Slice mw = { mat_white, 16 };
    EngF32Slice fr = { frame, 48 };
    EngF32Slice wq = { world, 16 };
    uint64_t tex0[] = { 0, 0, 0, 0, 0 };
    uint64_t samp0[] = { 0, 0, 0, 0, 0 };
    EngU64Slice tx = { tex0, 5 }, sp = { samp0, 5 };

    // The light block: count @float 0, records @float 8 (32 B), 64 B
    // stride — scene.goose's light_list_build layout.
    float block[LIGHT_BLOCK_FLOATS];
    memset(block, 0, sizeof(block));
    EngF32Slice lb = { block, LIGHT_BLOCK_FLOATS };

    uint8_t px[TEST_W * TEST_H * 4];
    EngU8Slice out = { px, (int64_t)sizeof(px) };
    const uint8_t* center = px + (64 * TEST_W + 64) * 4;
    const uint8_t* corner = px + 0;

    // --- frame 1: count = 0 -> the quad stays unlit (black) --------------------
    CHECK(draw_frame(dev, sc, rp, pipe, mesh, rb, mw, fr, wq, tx, sp, lb,
                     (int32_t)si.width, (int32_t)si.height, &(int64_t){0})
          == ENG_OK);
    CHECK(eng_render_readback_read(rb, out) == (int32_t)sizeof(px));
    printf("frame1 (count=0) center px=(%u,%u,%u,%u)\n",
           center[0], center[1], center[2], center[3]);
    CHECK(center[0] == 0 && center[1] == 0 && center[2] == 0);
    CHECK(corner[0] == 0 && corner[1] == 0 && corner[2] == 0);

    // --- frame 2: count = 1, one point light at the quad -----------------------
    memset(block, 0, sizeof(block));
    block[0] = 1.0f;                 // count
    float* rec = block + 8;          // first record
    rec[0] = 0.0f; rec[1] = 0.0f; rec[2] = 1.5f;  // pos_dir = pos (point)
    rec[4] = 1.0f; rec[5] = 1.0f; rec[6] = 1.0f;  // color white
    rec[7] = 2.0f;                                  // intensity
    rec[8] = 5.0f;                                 // params.x range
    rec[9] = 1.0f;                                 // params.y kind = point
    CHECK(draw_frame(dev, sc, rp, pipe, mesh, rb, mw, fr, wq, tx, sp, lb,
                     (int32_t)si.width, (int32_t)si.height, &(int64_t){0})
          == ENG_OK);
    CHECK(eng_render_readback_read(rb, out) == (int32_t)sizeof(px));
    printf("frame2 (count=1) center px=(%u,%u,%u,%u)\n",
           center[0], center[1], center[2], center[3]);
    // ~0.29 linear at the center: >= 40 under either interpretation
    // (linear ~74, sRGB ~146), with margin for encoding differences.
    CHECK(center[0] >= 40 && center[1] >= 40 && center[2] >= 40);
    CHECK(corner[0] == 0 && corner[1] == 0 && corner[2] == 0);

    // --- cleanup ----------------------------------------------------------------
    eng_render_readback_destroy(rb);
    eng_render_mesh_destroy(mesh);
    eng_render_pipeline_destroy(pipe);
    eng_render_render_pass_destroy(rp);
    eng_vk_swapchain_destroy(sc);
    eng_vk_surface_destroy(surf);
    eng_vk_device_destroy(dev);
    eng_vk_instance_destroy(inst);
    free(vert_spv);
    free(frag_spv);
    printf("pbr lights ok\n");
    return 0;
}