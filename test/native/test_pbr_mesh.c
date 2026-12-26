// Mesh pipeline test (M1-T7, PLAN.md): the indexed-draw path end to end —
// eng_render_mesh_create + wait, eng_render_pipeline_mesh (reflection
// binding spec, fallbacks, push constants, vertex input), per-draw
// descriptor sets via eng_render_draw_mesh (two materials, one mesh),
// readback_read pixel asserts.
//
// Scene: a quad on z=0 (normal +z, tangent +x, w=+1) drawn twice —
// gold (0.75,0.25,0.2)/rough 0.45 at x=-0.9 and white/rough 1 at x=+0.9,
// camera (0,0,3) fov 50°, light (0,0,1) color PI (diffuse ~ albedo at
// the quad centers). All texture slots are handle 0 (the pipeline's
// fallbacks), so the reference is factor-only GGX.
//
// Skips gracefully (exit 0) without a loader / device / headless
// surface. Needs the mesh_pbr SPIR-V (tools/build_shaders.py).
#define _POSIX_C_SOURCE 200809L
#include "check.h"
#include "eng_vk.h"
#include "eng_render.h"
#include "eng_vk_raw.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef ENG_SHADER_DIR
#define ENG_SHADER_DIR "shaders/spv"
#endif

#define TEST_W 128
#define TEST_H 128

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
    printf("pbr mesh: %ux%u x%u fmt=%u\n", si.width, si.height,
           si.image_count, si.format);

    // --- SPIR-V (build_shaders.py output) -----------------------------------
    uint8_t *vert_spv = NULL, *frag_spv = NULL;
    int64_t vert_len = 0, frag_len = 0;
    char path[512];
    snprintf(path, sizeof(path), ENG_SHADER_DIR "/mesh_pbr__default.vertex.spv");
    if (read_file(path, &vert_spv, &vert_len) != 0) {
        printf("FAIL: %s missing — run: python3 tools/build_shaders.py\n", path);
        return 1;
    }
    snprintf(path, sizeof(path), ENG_SHADER_DIR "/mesh_pbr__default.fragment.spv");
    if (read_file(path, &frag_spv, &frag_len) != 0) {
        printf("FAIL: %s missing — run: python3 tools/build_shaders.py\n", path);
        return 1;
    }

    // --- render pass + mesh pipeline ------------------------------------------
    uint64_t rp = eng_render_render_pass_create(dev, (int32_t)si.format, 0);
    CHECK(rp != 0);
    EngStr vert = { (char*)vert_spv, vert_len };
    EngStr frag = { (char*)frag_spv, frag_len };
    // mesh_pbr's reflected layout (render_bindings.goose): material UB@0
    // (64 B), frame UB@1 (192 B — view/proj + light + cam_pos + the
    // M1-T9 fog vec4), (texture, sampler) pairs @2..11, world push
    // constant (64 B), normal texture at binding 6.
    int64_t bindings[] = {
        0, ENG_RENDER_BIND_UNIFORM, 64,
        1, ENG_RENDER_BIND_UNIFORM, 192,
        2, ENG_RENDER_BIND_TEXTURE, 0,   3, ENG_RENDER_BIND_SAMPLER, 0,
        4, ENG_RENDER_BIND_TEXTURE, 0,   5, ENG_RENDER_BIND_SAMPLER, 0,
        6, ENG_RENDER_BIND_TEXTURE, 0,   7, ENG_RENDER_BIND_SAMPLER, 0,
        8, ENG_RENDER_BIND_TEXTURE, 0,   9, ENG_RENDER_BIND_SAMPLER, 0,
        10, ENG_RENDER_BIND_TEXTURE, 0, 11, ENG_RENDER_BIND_SAMPLER, 0,
    };
    EngI64Slice bspec = { bindings, (int64_t)(sizeof(bindings) / sizeof(bindings[0])) };
    uint64_t pipe = eng_render_pipeline_mesh(dev, rp, vert, frag,
                                             engstr("vertMain"),
                                             engstr("fragMain"),
                                             bspec, 64, 1, 6);
    CHECK(pipe != 0);
    if (!pipe) { printf("FAIL: pipeline mesh: %s\n", eng_last_error()); return 1; }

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

    // --- one frame: two draws, one mesh, per-draw sets ------------------------
    int64_t fidx = eng_vk_swapchain_begin_frame(sc, 1000000000);
    CHECK(fidx >= 0);
    uint64_t fb = eng_render_framebuffer_create(dev, rp, sc, (int32_t)fidx,
                                                (int32_t)si.width,
                                                (int32_t)si.height);
    CHECK(fb != 0);
    // Black clear (format-interpretation-agnostic background).
    CHECK(eng_render_begin_pass(sc, rp, fb, 0, 0, si.width, si.height,
                                0.0f, 0.0f, 0.0f, 1.0f) == ENG_OK);
    eng_render_pipeline_new_frame(pipe);

    // Material: base_color@0..3, metal_rough@4..5, emissive@8..10,
    // tiling@12..13, offset@14..15 (64 B std140 block).
    float mat_gold[] = { 0.75f, 0.25f, 0.2f, 1.0f,
                         0.0f, 0.45f, 0.0f, 0.0f,
                         0.0f, 0.0f, 0.0f, 0.0f,
                         1.0f, 1.0f, 0.0f, 0.0f };
    float mat_white[] = { 1.0f, 1.0f, 1.0f, 1.0f,
                          0.0f, 1.0f, 0.0f, 0.0f,
                          0.0f, 0.0f, 0.0f, 0.0f,
                          1.0f, 1.0f, 0.0f, 0.0f };
    // Frame: view@0..15 (camera (0,0,3) -> origin), proj@16..31
    // (fov 50°, aspect 1, 0.1..100), light_dir@32..34, light_color@36..38,
    // cam_pos@40..42, fog@44..47 (rgb 0, density 0 = fog off; the 192 B
    // block's vec3s pad to 16).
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
    // World: translate * scale (column-major flat).
    float world_gold[] = { 0.7f, 0, 0, 0,  0, 0.7f, 0, 0,  0, 0, 0.7f, 0,
                           -0.9f, 0, 0, 1 };
    float world_white[] = { 0.7f, 0, 0, 0,  0, 0.7f, 0, 0,  0, 0, 0.7f, 0,
                            0.9f, 0, 0, 1 };
    EngF32Slice mg = { mat_gold, 16 }, mw = { mat_white, 16 };
    EngF32Slice fr = { frame, 48 };
    EngF32Slice wg = { world_gold, 16 }, ww = { world_white, 16 };
    uint64_t tex0[] = { 0, 0, 0, 0, 0 };
    uint64_t samp0[] = { 0, 0, 0, 0, 0 };
    EngU64Slice tx = { tex0, 5 }, sp = { samp0, 5 };
    EngF32Slice nolights = { NULL, 0 };
    CHECK(eng_render_draw_mesh(sc, pipe, mesh, mg, fr, tx, sp, wg,
                               nolights) == ENG_OK);
    CHECK(eng_render_draw_mesh(sc, pipe, mesh, mw, fr, tx, sp, ww,
                               nolights) == ENG_OK);
    // Issue #2: a sized handle list with a null data pointer must fail
    // with ENG_ERR_BAD_ARG (validated up front), not crash in the
    // resolve loops.
    CHECK(eng_render_draw_mesh(sc, pipe, mesh, mg, fr,
                               (EngU64Slice) { NULL, 5 }, sp, wg, nolights)
          == ENG_ERR_BAD_ARG);
    CHECK(eng_render_draw_mesh(sc, pipe, mesh, mg, fr, tx,
                               (EngU64Slice) { NULL, 5 }, wg, nolights)
          == ENG_ERR_BAD_ARG);
    CHECK(eng_render_end_pass(sc) == ENG_OK);
    CHECK(eng_render_readback_record(rb, sc, (int32_t)fidx) == ENG_OK);
    CHECK(eng_vk_swapchain_end_frame(sc, fidx) == ENG_OK);
    CHECK(eng_vk_swapchain_wait_idle(sc, 1000000000) == ENG_OK);

    // --- readback + asserts ----------------------------------------------------
    uint8_t px[TEST_W * TEST_H * 4];
    EngU8Slice out = { px, (int64_t)sizeof(px) };
    CHECK(eng_render_readback_read(rb, out) == (int32_t)sizeof(px));

    // Quad centers: NDC x = ±0.9 * f / 3 ≈ ±0.643 → px ≈ 23 / 105, py 64.
    // (Vulkan NDC y=+1 is the top row; both quads straddle y=0.)
    const uint8_t* gold_px = px + (64 * TEST_W + 23) * 4;
    const uint8_t* white_px = px + (64 * TEST_W + 105) * 4;
    printf("gold px=(%u,%u,%u,%u) white px=(%u,%u,%u,%u)\n",
           gold_px[0], gold_px[1], gold_px[2], gold_px[3],
           white_px[0], white_px[1], white_px[2], white_px[3]);

    // White quad: diffuse ~ albedo (white) under the PI-scaled light —
    // bright under any format/encoding interpretation.
    CHECK(white_px[0] >= 200 && white_px[1] >= 200 && white_px[2] >= 200);
    // Gold quad: red-dominant (albedo 0.75/0.25/0.2), clearly lit.
    CHECK(gold_px[0] >= 150);
    CHECK(gold_px[0] > gold_px[1] && gold_px[1] >= gold_px[2]);
    // Background corner stays the black clear.
    const uint8_t* corner = px + 0;
    CHECK(corner[0] == 0 && corner[1] == 0 && corner[2] == 0);

    // --- cleanup ----------------------------------------------------------------
    eng_render_readback_destroy(rb);
    eng_render_mesh_destroy(mesh);
    eng_render_pipeline_destroy(pipe);
    eng_render_framebuffer_destroy(fb);
    eng_render_render_pass_destroy(rp);
    eng_vk_swapchain_destroy(sc);
    eng_vk_surface_destroy(surf);
    eng_vk_device_destroy(dev);
    eng_vk_instance_destroy(inst);
    free(vert_spv);
    free(frag_spv);
    printf("pbr mesh ok\n");
    return 0;
}
