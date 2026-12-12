// Mesh GPU import test (M1-T5, PLAN.md test criteria): the staging-ring
// upload path for vertex + index buffers — create -> wait -> readback
// round-trips the exact bytes, the live-count diagnostic tracks the
// table, and every invalid argument / handle path returns a clean error
// (never a crash; ASan is the regression gate).
//
// The create/wait/destroy cycles deliberately interleave (destroy one
// mesh, create the next): table-slot reuse after a destroy is exactly
// what caught the staging-slot mixup in eng_render (the object table
// index is not the staging-ring slot — see the t->slot/m->slot comments
// in eng_render.c). Keep the cycles interleaved.
//
// Needs a Vulkan device (lavapipe on CI, llvmpipe locally); skips
// gracefully without one — the test never fails just for lacking a
// runtime. No swapchain, no shaders: meshes are buffer plumbing only
// (the vertex-input draw path lands with M1-T7, ADR-04).
#define _POSIX_C_SOURCE 199309L
#include "check.h"
#include "eng_vk.h"
#include "eng_render.h"
#include "eng_window.h" // eng_last_error

#include <stdio.h>
#include <string.h>

#define VFLOATS ENG_RENDER_MESH_VERTEX_FLOATS // 12

static EngStr engstr(const char* s) {
    EngStr r;
    r.data = s;
    r.len = (int64_t)strlen(s);
    return r;
}

// A recognizable 3-vertex mesh: vertex i carries pos (i, 2i, 3i),
// nrm (0.25, 0.5, 0.75), tan (i+1, i+2, i+3), uv (0.1i, 0.2i) — every
// slot of the interleaved layout distinct, so a readback that shuffles
// or zeroes a field cannot pass.
static void fill_verts(float* out, int32_t base) {
    for (int v = 0; v < 3; v++) {
        float* p = out + v * VFLOATS;
        p[0] = (float)(v + base);      // pos
        p[1] = (float)(2 * v + base);
        p[2] = (float)(3 * v + base);
        p[3] = 0.25f;                  // nrm
        p[4] = 0.5f;
        p[5] = 0.75f;
        p[6] = (float)(v + 1 + base);  // tan
        p[7] = (float)(v + 2 + base);
        p[8] = (float)(v + 3 + base);
        p[9] = 0.1f * v;               // uv
        p[10] = 0.2f * v;
    }
}

int main(void) {
    // Unbuffered: a crash mid-test must not swallow the progress prints.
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

    CHECK(eng_render_mesh_live_count() == 0);

    // --- round-trip: create -> wait -> readback == source bytes -----------
    {
        static float verts[3 * VFLOATS];
        fill_verts(verts, 0);
        static uint32_t indices[6] = { 0, 1, 2, 2, 1, 0 };
        uint64_t m = eng_render_mesh_create(
            dev, (EngF32Slice){ verts, (int64_t)(3 * VFLOATS) }, 3,
            (EngU32Slice){ indices, 6 }, 6);
        CHECK(m != 0);
        CHECK(eng_render_mesh_live_count() == 1);
        CHECK(eng_render_mesh_wait(m) == ENG_OK);
        CHECK(eng_render_mesh_wait(m) == ENG_OK); // idempotent
        CHECK(eng_render_mesh_fence_done(m) == 1);

        static float rb_v[3 * VFLOATS];
        static uint32_t rb_i[6];
        CHECK(eng_render_mesh_readback(
                  m, (EngF32SliceMut){ rb_v, (int64_t)(3 * VFLOATS) },
                  (EngU32Slice){ rb_i, 6 }) == ENG_OK);
        CHECK(memcmp(rb_v, verts, sizeof(verts)) == 0);
        CHECK(memcmp(rb_i, indices, sizeof(indices)) == 0);

        // Destroy: double-destroy is a safe no-op; the slot frees.
        eng_render_mesh_destroy(m);
        CHECK(eng_render_mesh_live_count() == 0);
        eng_render_mesh_destroy(m);
    }

    // --- two meshes coexist, readbacks stay independent ---------------------
    {
        static float va[3 * VFLOATS], vb[3 * VFLOATS];
        fill_verts(va, 0);
        fill_verts(vb, 10);
        static uint32_t idx[3] = { 2, 1, 0 };
        uint64_t a = eng_render_mesh_create(
            dev, (EngF32Slice){ va, (int64_t)(3 * VFLOATS) }, 3,
            (EngU32Slice){ idx, 3 }, 3);
        uint64_t b = eng_render_mesh_create(
            dev, (EngF32Slice){ vb, (int64_t)(3 * VFLOATS) }, 3,
            (EngU32Slice){ idx, 3 }, 3);
        CHECK(a != 0 && b != 0 && a != b);
        CHECK(eng_render_mesh_live_count() == 2);
        CHECK(eng_render_mesh_wait(a) == ENG_OK);
        CHECK(eng_render_mesh_wait(b) == ENG_OK);
        static float ra[3 * VFLOATS], rb2[3 * VFLOATS];
        static uint32_t ri[3];
        CHECK(eng_render_mesh_readback(
                  b, (EngF32SliceMut){ rb2, (int64_t)(3 * VFLOATS) },
                  (EngU32Slice){ ri, 3 }) == ENG_OK);
        CHECK(memcmp(rb2, vb, sizeof(vb)) == 0);
        CHECK(memcmp(ri, idx, sizeof(idx)) == 0);
        CHECK(eng_render_mesh_readback(
                  a, (EngF32SliceMut){ ra, (int64_t)(3 * VFLOATS) },
                  (EngU32Slice){ ri, 3 }) == ENG_OK);
        CHECK(memcmp(ra, va, sizeof(va)) == 0);
        eng_render_mesh_destroy(a);
        eng_render_mesh_destroy(b);
        CHECK(eng_render_mesh_live_count() == 0);
    }

    // --- error paths: clean errors, never a crash ----------------------------
    {
        static float verts[3 * VFLOATS];
        fill_verts(verts, 0);
        static uint32_t indices[3] = { 0, 1, 2 };
        EngF32Slice v = { verts, (int64_t)(3 * VFLOATS) };
        EngU32Slice i = { indices, 3 };

        CHECK(eng_render_mesh_create(0, v, 3, i, 3) == 0); // no device
        CHECK(strlen(eng_last_error()) > 0);
        CHECK(eng_render_mesh_create(dev, v, 0, i, 3) == 0); // no verts
        CHECK(eng_render_mesh_create(dev, v, 3, i, 0) == 0); // no indices
        EngF32Slice shortv = { verts, (int64_t)(3 * VFLOATS) - 1 };
        CHECK(eng_render_mesh_create(dev, shortv, 3, i, 3) == 0);
        EngU32Slice shorti = { indices, 2 };
        CHECK(eng_render_mesh_create(dev, v, 3, shorti, 3) == 0);
        EngU32Slice longi = { indices, 4 };
        CHECK(eng_render_mesh_create(dev, v, 3, longi, 3) == 0);
        static uint32_t oob[3] = { 0, 1, 3 }; // 3 >= vert_count 3
        CHECK(eng_render_mesh_create(dev, v, 3,
                                     (EngU32Slice){ oob, 3 }, 3) == 0);
        CHECK(strlen(eng_last_error()) > 0);
        EngF32Slice nullv = { NULL, (int64_t)(3 * VFLOATS) };
        CHECK(eng_render_mesh_create(dev, nullv, 3, i, 3) == 0);
        CHECK(eng_render_mesh_live_count() == 0); // nothing leaked in

        // Invalid handles: errors / no-ops, not crashes.
        CHECK(eng_render_mesh_wait(999) == ENG_ERR_BAD_ARG);
        CHECK(eng_render_mesh_fence_done(999) == 0);
        static float dummy[VFLOATS];
        static uint32_t dummyi[1];
        CHECK(eng_render_mesh_readback(
                  999, (EngF32SliceMut){ dummy, VFLOATS },
                  (EngU32Slice){ dummyi, 1 }) == ENG_ERR_BAD_ARG);
        eng_render_mesh_destroy(999); // safe no-op
    }

    // --- wrong-size readback outputs on a real mesh --------------------------
    // (Also the third create-after-destroy cycle: the table slot recycles
    // while the staging ring moves on — the regression this test exists for.)
    {
        static float verts[3 * VFLOATS];
        fill_verts(verts, 0);
        static uint32_t indices[3] = { 0, 1, 2 };
        EngF32Slice v = { verts, (int64_t)(3 * VFLOATS) };
        EngU32Slice i = { indices, 3 };
        uint64_t m = eng_render_mesh_create(dev, v, 3, i, 3);
        CHECK(m != 0);
        CHECK(eng_render_mesh_wait(m) == ENG_OK);
        static float wrongv[VFLOATS]; // 1 vertex, mesh has 3
        static float dummy[VFLOATS];
        static uint32_t dummyi[2];
        CHECK(eng_render_mesh_readback(
                  m, (EngF32SliceMut){ wrongv, VFLOATS },
                  (EngU32Slice){ dummyi, 1 }) == ENG_ERR_BAD_ARG);
        CHECK(eng_render_mesh_readback(
                  m, (EngF32SliceMut){ dummy, 3 * VFLOATS },
                  (EngU32Slice){ dummyi, 2 }) == ENG_ERR_BAD_ARG);
        eng_render_mesh_destroy(m);
        CHECK(eng_render_mesh_live_count() == 0);
    }

    eng_vk_device_destroy(dev);
    eng_vk_instance_destroy(inst);
    CHECK(eng_render_mesh_live_count() == 0);
    printf("mesh ok\n");
    return 0;
}
