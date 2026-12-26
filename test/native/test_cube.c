// Cubemap test (M1-T10, R-REN-4): the equirect -> cubemap CPU
// conversion + the cubemap texture API + cube/2D binding-kind
// validation on both draw paths.
//
// The CPU half (eng_image_cube_from_equirect) runs everywhere — it is
// pure C over the decoded fixture. The golden source is tiny.png (1x1,
// (200, 100, 50, 255) per tools/gen_fixtures.py): EVERY texel of every
// face samples that one constant color, so the conversion is exact —
// no atan2f/acosf tolerance needed here (the directional mapping is
// verified end-to-end by the 100_ibl Goose test's sky-cubemap-vs-
// equirect comparison, tolerance-based by nature).
//
// The GPU half: cubemap upload + readback round-trip (byte-exact for
// the constant source, plus a level-distinct chain that pins the
// level-major upload layout), the chain-size/null-pointer validation
// contract (issue #2's defect class), cube/2D handle-kind rejection on
// draw_sky AND draw_mesh, and the M1-T10 identity golden: an UNBOUND
// pbr_ibl pipeline reproduces the default pipeline's pixels
// byte-for-byte (the 1x1 black cube fallback = zero IBL radiance).
//
// Skips the GPU half gracefully (exit 0) without a loader / device /
// headless surface. Needs mesh_pbr + skybox SPIR-V (build_shaders.py).
#define _POSIX_C_SOURCE 200809L
#include "check.h"
#include "eng_vk.h"
#include "eng_render.h"
#include "eng_assets.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef ENG_SHADER_DIR
#define ENG_SHADER_DIR "shaders/spv"
#endif
#ifndef ENG_FIXTURE_DIR
#define ENG_FIXTURE_DIR "test/fixtures"
#endif

#define TEST_W 64
#define TEST_H 64

// The conversion golden: 8x8 faces, 4 mip levels (8, 4, 2, 1).
#define FACE 8
#define MIPS 4
// 6 faces x (64 + 16 + 4 + 1) texels x 4 bytes — hand-computed.
#define CHAIN_BYTES (6 * (64 + 16 + 4 + 1) * 4)

static const uint8_t TINY_RGB[4] = { 200, 100, 50, 255 };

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

// Every byte of `buf` equals the matching byte of the 4-byte constant
// `c` (repeating) — the constant-source golden check.
static int all_constant(const uint8_t* buf, int64_t n) {
    for (int64_t i = 0; i < n; i++) {
        if (buf[i] != TINY_RGB[i & 3]) return 0;
    }
    return 1;
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);

    // --- CPU half: the equirect -> cubemap conversion (no Vulkan) --------
    CHECK(eng_image_cube_chain_bytes(FACE, MIPS) == CHAIN_BYTES);
    CHECK(eng_image_cube_chain_bytes(0, MIPS) == 0);
    CHECK(eng_image_cube_chain_bytes(FACE, 0) == 0);
    CHECK(eng_image_cube_chain_bytes(FACE, 33) == 0);

    char path[512];
    snprintf(path, sizeof(path), ENG_FIXTURE_DIR "/tiny.png");
    uint64_t img = eng_image_load((EngStr){ path, (int64_t)strlen(path) });
    CHECK(img != 0);
    CHECK(eng_image_width(img) == 1 && eng_image_height(img) == 1);

    // Constant source -> every face texel of every level is the source
    // color, byte-exact (bilinear + box filter of one constant are
    // exact; division 200/1, 100/1, 50/1 truncate to themselves).
    uint8_t chain[CHAIN_BYTES];
    CHECK(eng_image_cube_from_equirect(img, FACE, MIPS,
                                       (EngU8Slice){ chain, CHAIN_BYTES })
          == ENG_OK);
    CHECK(all_constant(chain, CHAIN_BYTES));

    // Validation contract.
    CHECK(eng_image_cube_from_equirect(0, FACE, MIPS,
                                       (EngU8Slice){ chain, CHAIN_BYTES })
          == ENG_ERR_BAD_ARG);
    CHECK(eng_image_cube_from_equirect(img, 0, MIPS,
                                       (EngU8Slice){ chain, CHAIN_BYTES })
          == ENG_ERR_BAD_ARG);
    CHECK(eng_image_cube_from_equirect(img, FACE, 0,
                                       (EngU8Slice){ chain, CHAIN_BYTES })
          == ENG_ERR_BAD_ARG);
    CHECK(eng_image_cube_from_equirect(img, FACE, 33,
                                       (EngU8Slice){ chain, CHAIN_BYTES })
          == ENG_ERR_BAD_ARG);
    CHECK(eng_image_cube_from_equirect(img, FACE, MIPS,
                                       (EngU8Slice){ chain, CHAIN_BYTES - 4 })
          == ENG_ERR_BAD_ARG);
    // Issue #2's defect class: sized slice, null pointer.
    CHECK(eng_image_cube_from_equirect(img, FACE, MIPS,
                                       (EngU8Slice){ NULL, CHAIN_BYTES })
          == ENG_ERR_BAD_ARG);
    CHECK(strstr(eng_last_error(), "null") != NULL);
    eng_image_destroy(img);

    // --- GPU half ------------------------------------------------------------
    uint64_t inst = eng_vk_instance_create(0);
    if (!inst) {
        printf("cube cpu ok (skip: no Vulkan instance — %s)\n",
               eng_last_error());
        return 0;
    }
    uint64_t dev = eng_vk_device_create(inst, engstr(""));
    if (!dev) {
        printf("cube cpu ok (skip: no Vulkan device — %s)\n",
               eng_last_error());
        eng_vk_instance_destroy(inst);
        return 0;
    }
    uint64_t surf = eng_vk_headless_surface_create(inst);
    if (!surf) {
        printf("cube cpu ok (skip: no headless surface — %s)\n",
               eng_last_error());
        eng_vk_device_destroy(dev);
        eng_vk_instance_destroy(inst);
        return 0;
    }
    uint64_t sc = eng_vk_swapchain_create(inst, surf, dev, TEST_W, TEST_H);
    if (!sc) {
        printf("cube cpu ok (skip: headless swapchain failed — %s)\n",
               eng_last_error());
        eng_vk_surface_destroy(surf);
        eng_vk_device_destroy(dev);
        eng_vk_instance_destroy(inst);
        return 0;
    }
    EngVkSwapchainInfo si;
    memset(&si, 0, sizeof(si));
    CHECK(eng_vk_swapchain_info(sc, &si) == ENG_OK);

    // A 2D texture with the same constant color (for the kind-mismatch
    // checks): 8x8, 1 level.
    uint8_t flat2d[8 * 8 * 4];
    for (int i = 0; i < 8 * 8; i++) memcpy(flat2d + i * 4, TINY_RGB, 4);
    uint64_t tex2d = eng_render_texture_create(dev, 8, 8, 0, 1,
                                               (EngU8Slice){ flat2d,
                                                             (int64_t)sizeof(flat2d) });
    CHECK(tex2d != 0);
    CHECK(eng_render_texture_wait(tex2d) == ENG_OK);

    // Cubemap upload of the converted chain (UNORM — environment
    // radiance is linear data) + readback round-trip, byte-exact.
    // Rebuild the chain (the CPU half's buffer is still in scope, but
    // the upload path deserves its own explicit call).
    snprintf(path, sizeof(path), ENG_FIXTURE_DIR "/tiny.png");
    img = eng_image_load((EngStr){ path, (int64_t)strlen(path) });
    CHECK(img != 0);
    CHECK(eng_image_cube_from_equirect(img, FACE, MIPS,
                                       (EngU8Slice){ chain, CHAIN_BYTES })
          == ENG_OK);
    eng_image_destroy(img);
    uint64_t cubemap = eng_render_texture_create_cube(dev, FACE, 0, MIPS,
                                                      (EngU8Slice){ chain,
                                                                    CHAIN_BYTES });
    CHECK(cubemap != 0);
    if (!cubemap) { printf("FAIL: create_cube: %s\n", eng_last_error()); return 1; }
    CHECK(eng_render_texture_wait(cubemap) == ENG_OK);

    // Level 0: 6 faces x 8x8x4; level 3: 6 x 1x1x4. Constant color.
    uint8_t rb0[6 * 8 * 8 * 4];
    CHECK(eng_render_texture_readback(cubemap, 0,
                                      (EngU8Slice){ rb0, (int64_t)sizeof(rb0) })
          == ENG_OK);
    CHECK(all_constant(rb0, (int64_t)sizeof(rb0)));
    uint8_t rb3[6 * 1 * 1 * 4];
    CHECK(eng_render_texture_readback(cubemap, 3,
                                      (EngU8Slice){ rb3, (int64_t)sizeof(rb3) })
          == ENG_OK);
    CHECK(all_constant(rb3, (int64_t)sizeof(rb3)));
    // A 2D-sized buffer for a cubemap level is a contract violation.
    CHECK(eng_render_texture_readback(cubemap, 0,
                                      (EngU8Slice){ rb0, 8 * 8 * 4 })
          == ENG_ERR_BAD_ARG);
    // Issue #2's defect class on the readback path.
    CHECK(eng_render_texture_readback(cubemap, 0,
                                      (EngU8Slice){ NULL, (int64_t)sizeof(rb0) })
          == ENG_ERR_BAD_ARG);

    // Level-distinct round-trip: the constant chain above cannot see a
    // wrong LEVEL OFFSET (every level looks identical) — the upload maps
    // chain level lv to image mip lv (level-major, 6 faces per level),
    // and a miscomputed offset would read level lv's bytes from inside
    // level 0's data. This chain gives each level a distinct constant
    // color; every readback level must match its own color byte-exact.
    {
        uint8_t lchain[CHAIN_BYTES];
        int64_t off = 0;
        for (int32_t lv = 0; lv < MIPS; lv++) {
            int32_t lw = FACE >> lv; if (lw < 1) lw = 1;
            int64_t lsz = (int64_t)6 * lw * lw * 4;
            uint8_t col[4] = { (uint8_t)(10 + 60 * lv),
                               (uint8_t)(240 - 60 * lv), 128, 255 };
            for (int64_t i = 0; i < lsz; i++) lchain[off + i] = col[i & 3];
            off += lsz;
        }
        uint64_t lcube = eng_render_texture_create_cube(dev, FACE, 0, MIPS,
                                                        (EngU8Slice){ lchain,
                                                                      CHAIN_BYTES });
        CHECK(lcube != 0);
        if (!lcube) {
            printf("FAIL: create_cube (level-distinct): %s\n",
                   eng_last_error());
            return 1;
        }
        CHECK(eng_render_texture_wait(lcube) == ENG_OK);
        uint8_t rb[6 * FACE * FACE * 4]; // the largest level (L0)
        off = 0;
        for (int32_t lv = 0; lv < MIPS; lv++) {
            int32_t lw = FACE >> lv; if (lw < 1) lw = 1;
            int64_t lsz = (int64_t)6 * lw * lw * 4;
            uint8_t col[4] = { (uint8_t)(10 + 60 * lv),
                               (uint8_t)(240 - 60 * lv), 128, 255 };
            CHECK(eng_render_texture_readback(lcube, lv,
                              (EngU8Slice){ rb, lsz }) == ENG_OK);
            int bad = 0;
            for (int64_t i = 0; i < lsz; i++) {
                if (rb[i] != col[i & 3]) { bad = 1; break; }
            }
            CHECK(!bad);
            off += lsz;
        }
        CHECK(off == CHAIN_BYTES);
        eng_render_texture_destroy(lcube);
    }

    // create_cube validation: wrong chain size, null data pointer.
    CHECK(eng_render_texture_create_cube(dev, FACE, 0, MIPS,
                                         (EngU8Slice){ chain, CHAIN_BYTES - 4 })
          == 0);
    CHECK(strstr(eng_last_error(), "chain size") != NULL);
    CHECK(eng_render_texture_create_cube(dev, FACE, 0, MIPS,
                                         (EngU8Slice){ NULL, CHAIN_BYTES })
          == 0);
    CHECK(strstr(eng_last_error(), "null") != NULL);
    // The same null-pointer guard on the 2D path (fixed alongside).
    CHECK(eng_render_texture_create(dev, 8, 8, 0, 1,
                                    (EngU8Slice){ NULL, 8 * 8 * 4 }) == 0);
    CHECK(strstr(eng_last_error(), "null") != NULL);

    // --- sky pipeline: cube/2D kind validation -------------------------------
    uint8_t *sky_vert = NULL, *sky_frag = NULL;
    int64_t sky_vlen = 0, sky_flen = 0;
    snprintf(path, sizeof(path), ENG_SHADER_DIR "/skybox__default.vertex.spv");
    CHECK(read_file(path, &sky_vert, &sky_vlen) == 0);
    snprintf(path, sizeof(path), ENG_SHADER_DIR "/skybox__default.fragment.spv");
    CHECK(read_file(path, &sky_frag, &sky_flen) == 0);
    uint64_t rp = eng_render_render_pass_create(dev, (int32_t)si.format, 0);
    CHECK(rp != 0);
    // The same spec render.goose's skybox_bindings() builds: sky UB@0
    // (160 B), (tex, samp) @1/2 equirect, (CUBE, samp) @3/4.
    int64_t sky_bindings[] = {
        0, ENG_RENDER_BIND_UNIFORM, 160,
        1, ENG_RENDER_BIND_TEXTURE, 0,   2, ENG_RENDER_BIND_SAMPLER, 0,
        3, ENG_RENDER_BIND_TEXTURE_CUBE, 0, 4, ENG_RENDER_BIND_SAMPLER, 0,
    };
    uint64_t sky_pipe = eng_render_pipeline_sky(
        dev, rp,
        (EngStr){ (char*)sky_vert, sky_vlen },
        (EngStr){ (char*)sky_frag, sky_flen },
        engstr("vertMain"), engstr("fragMain"),
        (EngI64Slice){ sky_bindings,
                       (int64_t)(sizeof(sky_bindings) / sizeof(sky_bindings[0])) });
    CHECK(sky_pipe != 0);
    if (!sky_pipe) { printf("FAIL: sky pipeline: %s\n", eng_last_error()); return 1; }
    float sky_blk[] = {
        1, 0, 0, 0,  0, 1, 0, 0,  0, 0, 1, 0,  0, 0, 0, 1,
        1, 0, 0, 0,  0, 1, 0, 0,  0, 0, 1, 0,  0, 0, 0, 1,
        0, 0, 0, 0,
        1, 0, 0, 0,
    };
    CHECK(sizeof(sky_blk) == 160);

    int64_t fidx = eng_vk_swapchain_begin_frame(sc, 1000000000);
    CHECK(fidx >= 0);
    uint64_t fb = eng_render_framebuffer_create(dev, rp, sc, (int32_t)fidx,
                                                (int32_t)si.width,
                                                (int32_t)si.height);
    CHECK(fb != 0);
    CHECK(eng_render_begin_pass(sc, rp, fb, 0, 0, si.width, si.height,
                                0.0f, 0.0f, 0.0f, 1.0f) == ENG_OK);
    // A cubemap in the equirect slot, a 2D texture in the cube slot:
    // both rejected (a 2D view sampled as TextureCube — or the reverse —
    // is undefined behavior the validation layers would only catch at
    // draw time).
    uint64_t sky_tex_mismatch[] = { cubemap, 0 };
    uint64_t sky_samp[] = { 0, 0 };
    CHECK(eng_render_draw_sky(sc, sky_pipe, (EngF32Slice){ sky_blk, 40 },
                              (EngU64Slice){ sky_tex_mismatch, 2 },
                              (EngU64Slice){ sky_samp, 2 })
          == ENG_ERR_BAD_ARG);
    CHECK(strstr(eng_last_error(), "2D") != NULL);
    uint64_t sky_tex_mismatch2[] = { 0, tex2d };
    CHECK(eng_render_draw_sky(sc, sky_pipe, (EngF32Slice){ sky_blk, 40 },
                              (EngU64Slice){ sky_tex_mismatch2, 2 },
                              (EngU64Slice){ sky_samp, 2 })
          == ENG_ERR_BAD_ARG);
    CHECK(strstr(eng_last_error(), "cubemap") != NULL);
    // Legal: both real textures; then both unbound (the white cube +
    // white 2D fallbacks) — both record.
    uint64_t sky_tex_ok[] = { tex2d, cubemap };
    CHECK(eng_render_draw_sky(sc, sky_pipe, (EngF32Slice){ sky_blk, 40 },
                              (EngU64Slice){ sky_tex_ok, 2 },
                              (EngU64Slice){ sky_samp, 2 }) == ENG_OK);
    uint64_t sky_tex_none[] = { 0, 0 };
    CHECK(eng_render_draw_sky(sc, sky_pipe, (EngF32Slice){ sky_blk, 40 },
                              (EngU64Slice){ sky_tex_none, 2 },
                              (EngU64Slice){ sky_samp, 2 }) == ENG_OK);
    CHECK(eng_render_end_pass(sc) == ENG_OK);
    CHECK(eng_vk_swapchain_end_frame(sc, fidx) == ENG_OK);
    CHECK(eng_vk_swapchain_wait_idle(sc, 1000000000) == ENG_OK);
    eng_render_framebuffer_destroy(fb);

    // --- mesh pipeline: the unbound-pbr_ibl identity + kind validation ------
    uint8_t *mp_vert = NULL, *mp_frag = NULL, *ibl_vert = NULL, *ibl_frag = NULL;
    int64_t mp_vlen = 0, mp_flen = 0, ibl_vlen = 0, ibl_flen = 0;
    snprintf(path, sizeof(path), ENG_SHADER_DIR "/mesh_pbr__default.vertex.spv");
    CHECK(read_file(path, &mp_vert, &mp_vlen) == 0);
    snprintf(path, sizeof(path), ENG_SHADER_DIR "/mesh_pbr__default.fragment.spv");
    CHECK(read_file(path, &mp_frag, &mp_flen) == 0);
    snprintf(path, sizeof(path), ENG_SHADER_DIR "/mesh_pbr__pbr_ibl.vertex.spv");
    CHECK(read_file(path, &ibl_vert, &ibl_vlen) == 0);
    snprintf(path, sizeof(path), ENG_SHADER_DIR "/mesh_pbr__pbr_ibl.fragment.spv");
    CHECK(read_file(path, &ibl_frag, &ibl_flen) == 0);

    // Default variant's spec (render_bindings' MESH_PBR_DEFAULT tables).
    int64_t def_bindings[] = {
        0, ENG_RENDER_BIND_UNIFORM, 64,
        1, ENG_RENDER_BIND_UNIFORM, 192,
        2, ENG_RENDER_BIND_TEXTURE, 0,   3, ENG_RENDER_BIND_SAMPLER, 0,
        4, ENG_RENDER_BIND_TEXTURE, 0,   5, ENG_RENDER_BIND_SAMPLER, 0,
        6, ENG_RENDER_BIND_TEXTURE, 0,   7, ENG_RENDER_BIND_SAMPLER, 0,
        8, ENG_RENDER_BIND_TEXTURE, 0,   9, ENG_RENDER_BIND_SAMPLER, 0,
        10, ENG_RENDER_BIND_TEXTURE, 0, 11, ENG_RENDER_BIND_SAMPLER, 0,
    };
    uint64_t pipe_def = eng_render_pipeline_mesh(
        dev, rp,
        (EngStr){ (char*)mp_vert, mp_vlen },
        (EngStr){ (char*)mp_frag, mp_flen },
        engstr("vertMain"), engstr("fragMain"),
        (EngI64Slice){ def_bindings,
                       (int64_t)(sizeof(def_bindings) / sizeof(def_bindings[0])) },
        64, 1, 6);
    CHECK(pipe_def != 0);
    if (!pipe_def) { printf("FAIL: default mesh pipeline: %s\n", eng_last_error()); return 1; }

    // pbr_ibl variant's spec: the same + the env cube (BIND_TEXTURE_CUBE)
    // + sampler at 12/13 (render.goose's mesh_pbr_ibl_bindings()).
    int64_t ibl_bindings[] = {
        0, ENG_RENDER_BIND_UNIFORM, 64,
        1, ENG_RENDER_BIND_UNIFORM, 192,
        2, ENG_RENDER_BIND_TEXTURE, 0,   3, ENG_RENDER_BIND_SAMPLER, 0,
        4, ENG_RENDER_BIND_TEXTURE, 0,   5, ENG_RENDER_BIND_SAMPLER, 0,
        6, ENG_RENDER_BIND_TEXTURE, 0,   7, ENG_RENDER_BIND_SAMPLER, 0,
        8, ENG_RENDER_BIND_TEXTURE, 0,   9, ENG_RENDER_BIND_SAMPLER, 0,
        10, ENG_RENDER_BIND_TEXTURE, 0, 11, ENG_RENDER_BIND_SAMPLER, 0,
        12, ENG_RENDER_BIND_TEXTURE_CUBE, 0, 13, ENG_RENDER_BIND_SAMPLER, 0,
    };
    uint64_t pipe_ibl = eng_render_pipeline_mesh(
        dev, rp,
        (EngStr){ (char*)ibl_vert, ibl_vlen },
        (EngStr){ (char*)ibl_frag, ibl_flen },
        engstr("vertMain"), engstr("fragMain"),
        (EngI64Slice){ ibl_bindings,
                       (int64_t)(sizeof(ibl_bindings) / sizeof(ibl_bindings[0])) },
        64, 1, 6);
    CHECK(pipe_ibl != 0);
    if (!pipe_ibl) { printf("FAIL: ibl mesh pipeline: %s\n", eng_last_error()); return 1; }

    // The same quad test_pbr_mesh draws (z=0, normal +z, tangent +x).
    float verts[] = {
        -0.5f, -0.5f, 0.0f,  0.0f, 0.0f, 1.0f,  1.0f, 0.0f, 0.0f, 1.0f,  0.0f, 0.0f,
         0.5f, -0.5f, 0.0f,  0.0f, 0.0f, 1.0f,  1.0f, 0.0f, 0.0f, 1.0f,  1.0f, 0.0f,
         0.5f,  0.5f, 0.0f,  0.0f, 0.0f, 1.0f,  1.0f, 0.0f, 0.0f, 1.0f,  1.0f, 1.0f,
        -0.5f,  0.5f, 0.0f,  0.0f, 0.0f, 1.0f,  1.0f, 0.0f, 0.0f, 1.0f,  0.0f, 1.0f,
    };
    uint32_t idx[] = { 0, 1, 2, 0, 2, 3 };
    uint64_t mesh = eng_render_mesh_create(
        dev, (EngF32Slice){ verts, (int64_t)(sizeof(verts) / sizeof(verts[0])) },
        4, (EngU32Slice){ idx, 6 }, 6);
    CHECK(mesh != 0);
    CHECK(eng_render_mesh_wait(mesh) == ENG_OK);

    float mat[] = { 0.75f, 0.25f, 0.2f, 1.0f,
                    0.0f, 0.45f, 0.0f, 0.0f,
                    0.0f, 0.0f, 0.0f, 0.0f,
                    1.0f, 1.0f, 0.0f, 0.0f };
    const double PI = 3.14159265358979323846;
    const double f = 1.0 / tan(50.0 * (PI / 180.0) * 0.5);
    float frame[] = {
        1, 0, 0, 0,  0, 1, 0, 0,  0, 0, 1, 0,  0, 0, -3, 1,
        f, 0, 0, 0,  0, f, 0, 0,  0, 0, 100.0 / (0.1 - 100.0), -1.0,
            0, 0, 0.1 * 100.0 / (0.1 - 100.0), 0,
        0, 0, 1, 0,
        PI, PI, PI, 0,
        0, 0, 3, 0,
        0, 0, 0, 0,
    };
    CHECK(sizeof(frame) == 192);
    float world[] = { 1, 0, 0, 0,  0, 1, 0, 0,  0, 0, 1, 0,  0, 0, 0, 1 };
    EngF32Slice mg = { mat, 16 }, fr = { frame, 48 }, wg = { world, 16 };
    uint64_t tex5[] = { 0, 0, 0, 0, 0 };
    uint64_t samp5[] = { 0, 0, 0, 0, 0 };
    uint64_t tex6[] = { 0, 0, 0, 0, 0, 0 }; // + the env cube slot
    uint64_t samp6[] = { 0, 0, 0, 0, 0, 0 };

    uint64_t rb_a = eng_render_readback_create(dev, sc, (int32_t)si.width,
                                               (int32_t)si.height);
    uint64_t rb_b = eng_render_readback_create(dev, sc, (int32_t)si.width,
                                               (int32_t)si.height);
    CHECK(rb_a != 0 && rb_b != 0);

    // Frame 1: the default pipeline.
    fidx = eng_vk_swapchain_begin_frame(sc, 1000000000);
    CHECK(fidx >= 0);
    uint64_t fb1 = eng_render_framebuffer_create(dev, rp, sc, (int32_t)fidx,
                                                 (int32_t)si.width,
                                                 (int32_t)si.height);
    CHECK(fb1 != 0);
    CHECK(eng_render_begin_pass(sc, rp, fb1, 0, 0, si.width, si.height,
                                0.0f, 0.0f, 0.0f, 1.0f) == ENG_OK);
    eng_render_pipeline_new_frame(pipe_def);
    CHECK(eng_render_draw_mesh(sc, pipe_def, mesh, mg, fr,
                               (EngU64Slice){ tex5, 5 },
                               (EngU64Slice){ samp5, 5 }, wg,
                               (EngF32Slice){ NULL, 0 }) == ENG_OK);
    CHECK(eng_render_end_pass(sc) == ENG_OK);
    CHECK(eng_render_readback_record(rb_a, sc, (int32_t)fidx) == ENG_OK);
    CHECK(eng_vk_swapchain_end_frame(sc, fidx) == ENG_OK);
    CHECK(eng_vk_swapchain_wait_idle(sc, 1000000000) == ENG_OK);

    // Frame 2: the pbr_ibl pipeline, everything unbound. First the
    // kind-validation contract (a failed draw records nothing), then the
    // legal draw whose pixels must equal frame 1's byte-for-byte.
    fidx = eng_vk_swapchain_begin_frame(sc, 1000000000);
    CHECK(fidx >= 0);
    uint64_t fb2 = eng_render_framebuffer_create(dev, rp, sc, (int32_t)fidx,
                                                 (int32_t)si.width,
                                                 (int32_t)si.height);
    CHECK(fb2 != 0);
    CHECK(eng_render_begin_pass(sc, rp, fb2, 0, 0, si.width, si.height,
                                0.0f, 0.0f, 0.0f, 1.0f) == ENG_OK);
    eng_render_pipeline_new_frame(pipe_ibl);
    // A cubemap in a 2D slot (the normal slot, list index 2): rejected.
    uint64_t mesh_tex_cube_in_2d[] = { 0, 0, cubemap, 0, 0, 0 };
    CHECK(eng_render_draw_mesh(sc, pipe_ibl, mesh, mg, fr,
                               (EngU64Slice){ mesh_tex_cube_in_2d, 6 },
                               (EngU64Slice){ samp6, 6 }, wg,
                               (EngF32Slice){ NULL, 0 })
          == ENG_ERR_BAD_ARG);
    CHECK(strstr(eng_last_error(), "2D") != NULL);
    // A 2D texture in the cube slot (list index 5): rejected.
    uint64_t mesh_tex_2d_in_cube[] = { 0, 0, 0, 0, 0, tex2d };
    CHECK(eng_render_draw_mesh(sc, pipe_ibl, mesh, mg, fr,
                               (EngU64Slice){ mesh_tex_2d_in_cube, 6 },
                               (EngU64Slice){ samp6, 6 }, wg,
                               (EngF32Slice){ NULL, 0 })
          == ENG_ERR_BAD_ARG);
    CHECK(strstr(eng_last_error(), "cubemap") != NULL);
    // The identity draw: all six slots unbound (black cube fallback).
    CHECK(eng_render_draw_mesh(sc, pipe_ibl, mesh, mg, fr,
                               (EngU64Slice){ tex6, 6 },
                               (EngU64Slice){ samp6, 6 }, wg,
                               (EngF32Slice){ NULL, 0 }) == ENG_OK);
    CHECK(eng_render_end_pass(sc) == ENG_OK);
    CHECK(eng_render_readback_record(rb_b, sc, (int32_t)fidx) == ENG_OK);
    CHECK(eng_vk_swapchain_end_frame(sc, fidx) == ENG_OK);
    CHECK(eng_vk_swapchain_wait_idle(sc, 1000000000) == ENG_OK);

    uint8_t px_a[TEST_W * TEST_H * 4];
    uint8_t px_b[TEST_W * TEST_H * 4];
    CHECK(eng_render_readback_read(rb_a,
          (EngU8Slice){ px_a, (int64_t)sizeof(px_a) }) == (int32_t)sizeof(px_a));
    CHECK(eng_render_readback_read(rb_b,
          (EngU8Slice){ px_b, (int64_t)sizeof(px_b) }) == (int32_t)sizeof(px_b));
    // M1-T10's identity golden: unbound pbr_ibl == default, exactly.
    // (The shader adds 0.0 radiance — IEEE-exact — and the rest of the
    // pipeline is the same SPIR-V modulo the #ifdef block.)
    CHECK(memcmp(px_a, px_b, sizeof(px_a)) == 0);
    // And the quad is actually lit (the identity is not two blank frames).
    const uint8_t* mid = px_a + (TEST_H / 2 * TEST_W + TEST_W / 2) * 4;
    CHECK(mid[0] > 100);

    // --- cleanup --------------------------------------------------------------
    eng_render_readback_destroy(rb_a);
    eng_render_readback_destroy(rb_b);
    eng_render_mesh_destroy(mesh);
    eng_render_pipeline_destroy(pipe_ibl);
    eng_render_pipeline_destroy(pipe_def);
    eng_render_pipeline_destroy(sky_pipe);
    eng_render_texture_destroy(cubemap);
    eng_render_texture_destroy(tex2d);
    eng_render_framebuffer_destroy(fb1);
    eng_render_framebuffer_destroy(fb2);
    eng_render_render_pass_destroy(rp);
    eng_vk_swapchain_destroy(sc);
    eng_vk_surface_destroy(surf);
    eng_vk_device_destroy(dev);
    eng_vk_instance_destroy(inst);
    free(sky_vert); free(sky_frag);
    free(mp_vert); free(mp_frag);
    free(ibl_vert); free(ibl_frag);
    printf("cube ok\n");
    return 0;
}