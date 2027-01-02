// glTF shim test (M1-T3, PLAN.md test criteria): ground truth for
// boxy.glb + boxy.gltf/.bin (the same scene through both container
// paths — tools/gen_gltf_fixtures.py documents every value below),
// load_mem equivalence, the 10 mutated corrupt fixtures (clean error
// returns, never a crash — ASan is the regression gate; ADR-03), and
// the error paths (missing file, invalid handles, double destroy).
//
// Pure CPU: no Vulkan, no display — runs everywhere engine_native does.
#include "check.h"
#include "eng_gltf.h"
#include "eng_window.h" // eng_last_error

#include <stdio.h>
#include <string.h>

#ifndef ENG_GLTF_FIXTURE_DIR
#error "ENG_GLTF_FIXTURE_DIR not defined (CMake sets it)"
#endif

static uint64_t load_fixture(const char* name) {
    char path[512];
    snprintf(path, sizeof(path), ENG_GLTF_FIXTURE_DIR "/%s", name);
    uint64_t doc = eng_gltf_load((EngStr){ path, (int64_t)strlen(path) });
    if (doc == 0) {
        fprintf(stderr, "FAIL: cannot load %s: %s\n", name,
                eng_last_error());
        abort();
    }
    return doc;
}

// Copy exactly n elements out; aborts on a short copy.
static void copy_f32(uint64_t doc, int32_t mesh, int32_t prim, int32_t attr,
                     float* out, int64_t n) {
    int64_t got = eng_gltf_prim_attr_data(doc, mesh, prim, attr,
                                          (EngF32SliceMut){ out, n });
    CHECK(got == n);
}

static float f32_near(float a, float b) {
    float d = a - b;
    return d < 0 ? -d : d;
}

// The one scene both containers must produce (gen_gltf_fixtures.py).
// `embedded`: image is a bufferView (uri copies 0 bytes) vs the .gltf's
// "blue.png" URI.
static void check_scene(uint64_t doc, int embedded) {
    // --- counts ----------------------------------------------------------------
    CHECK(eng_gltf_mesh_count(doc) == 2);
    CHECK(eng_gltf_prim_count(doc, 0) == 1);
    CHECK(eng_gltf_prim_count(doc, 1) == 1);
    CHECK(eng_gltf_material_count(doc) == 2);
    CHECK(eng_gltf_node_count(doc) == 3);
    CHECK(eng_gltf_scene_count(doc) == 1);
    CHECK(eng_gltf_skin_count(doc) == 1);
    CHECK(eng_gltf_anim_count(doc) == 1);
    CHECK(eng_gltf_image_count(doc) == 1);

    // --- names -------------------------------------------------------------------
    {
        char buf[64];
        CHECK(eng_gltf_mesh_name(doc, 0, (EngU8Slice){ (uint8_t*)buf, 16 }) == 7);
        CHECK(memcmp(buf, "TriMesh", 7) == 0);
        CHECK(eng_gltf_mesh_name(doc, 1, (EngU8Slice){ (uint8_t*)buf, 16 }) == 8);
        CHECK(memcmp(buf, "QuadMesh", 8) == 0);
        CHECK(eng_gltf_node_name(doc, 0, (EngU8Slice){ (uint8_t*)buf, 16 }) == 4);
        CHECK(memcmp(buf, "Root", 4) == 0);
        CHECK(eng_gltf_node_name(doc, 1, (EngU8Slice){ (uint8_t*)buf, 16 }) == 7);
        CHECK(memcmp(buf, "TriNode", 7) == 0);
        CHECK(eng_gltf_node_name(doc, 2, (EngU8Slice){ (uint8_t*)buf, 16 }) == 8);
        CHECK(memcmp(buf, "QuadNode", 8) == 0);
        CHECK(eng_gltf_material_name(doc, 0, (EngU8Slice){ (uint8_t*)buf, 16 }) == 3);
        CHECK(memcmp(buf, "Red", 3) == 0);
        CHECK(eng_gltf_material_name(doc, 1, (EngU8Slice){ (uint8_t*)buf, 16 }) == 7);
        CHECK(memcmp(buf, "BlueTex", 7) == 0);
        CHECK(eng_gltf_skin_name(doc, 0, (EngU8Slice){ (uint8_t*)buf, 16 }) == 4);
        CHECK(memcmp(buf, "Skin", 4) == 0);
        CHECK(eng_gltf_anim_name(doc, 0, (EngU8Slice){ (uint8_t*)buf, 16 }) == 4);
        CHECK(memcmp(buf, "Anim", 4) == 0);
        // Image: embedded => no URI (0 bytes, not an error); .gltf => "blue.png".
        int64_t n = eng_gltf_image_uri(doc, 0, (EngU8Slice){ (uint8_t*)buf, 16 });
        if (embedded) {
            CHECK(n == 0);
        } else {
            CHECK(n == 8);
            CHECK(memcmp(buf, "blue.png", 8) == 0);
        }
    }

    // --- node tree ------------------------------------------------------------------
    CHECK(eng_gltf_node_parent(doc, 0) == -1);
    CHECK(eng_gltf_node_parent(doc, 1) == 0);
    CHECK(eng_gltf_node_parent(doc, 2) == 0);
    CHECK(eng_gltf_node_child_count(doc, 0) == 2);
    CHECK(eng_gltf_node_child(doc, 0, 0) == 1);
    CHECK(eng_gltf_node_child(doc, 0, 1) == 2);
    CHECK(eng_gltf_node_child_count(doc, 1) == 0);
    CHECK(eng_gltf_node_child_count(doc, 2) == 0);
    CHECK(eng_gltf_node_mesh(doc, 0) == -1);
    CHECK(eng_gltf_node_mesh(doc, 1) == 0);
    CHECK(eng_gltf_node_mesh(doc, 2) == 1);
    CHECK(eng_gltf_node_skin(doc, 2) == 0);
    CHECK(eng_gltf_node_skin(doc, 1) == -1);
    CHECK(eng_gltf_scene_root_count(doc, 0) == 1);
    CHECK(eng_gltf_scene_root(doc, 0, 0) == 0);

    // Transforms: Root T(1,2,3), QuadNode S(2,2,2) — column-major.
    {
        float m[16];
        CHECK(eng_gltf_node_transform(doc, 0, (EngF32SliceMut){ m, 16 }) == 16);
        static const float root[16] = { 1, 0, 0, 0,  0, 1, 0, 0,
                                        0, 0, 1, 0,  1, 2, 3, 1 };
        for (int i = 0; i < 16; i++) CHECK(m[i] == root[i]);
        CHECK(eng_gltf_node_transform(doc, 2, (EngF32SliceMut){ m, 16 }) == 16);
        static const float quad[16] = { 2, 0, 0, 0,  0, 2, 0, 0,
                                        0, 0, 2, 0,  0, 0, 0, 1 };
        for (int i = 0; i < 16; i++) CHECK(m[i] == quad[i]);
    }

    // --- meshes / primitives -----------------------------------------------------------
    // TriMesh: POSITION(3) NORMAL(3) TEXCOORD_0(3), u16 [0,1,2], material Red.
    CHECK(eng_gltf_prim_vert_count(doc, 0, 0) == 3);
    CHECK(eng_gltf_prim_index_count(doc, 0, 0) == 3);
    CHECK(eng_gltf_prim_material(doc, 0, 0) == 0);
    CHECK(eng_gltf_prim_attr_count(doc, 0, 0) == 3);
    {
        float pos[9], nrm[9], uv[6];
        uint32_t idx[3];
        // Attribute order follows the JSON: POSITION, NORMAL, TEXCOORD_0.
        CHECK(eng_gltf_prim_attr_semantic(doc, 0, 0, 0) == ENG_GLTF_ATTR_POSITION);
        CHECK(eng_gltf_prim_attr_semantic(doc, 0, 0, 1) == ENG_GLTF_ATTR_NORMAL);
        CHECK(eng_gltf_prim_attr_semantic(doc, 0, 0, 2) == 3); // TEXCOORD_0
        CHECK(eng_gltf_prim_attr_components(doc, 0, 0, 0) == 3);
        CHECK(eng_gltf_prim_attr_components(doc, 0, 0, 2) == 2);
        copy_f32(doc, 0, 0, 0, pos, 9);
        copy_f32(doc, 0, 0, 1, nrm, 9);
        copy_f32(doc, 0, 0, 2, uv, 6);
        static const float gpos[9] = { 0, 0, 0,  1, 0, 0,  0, 1, 0 };
        static const float gnrm[9] = { 0, 0, 1,  0, 0, 1,  0, 0, 1 };
        static const float guv[6]  = { 0, 0,  1, 0,  0, 1 };
        for (int i = 0; i < 9; i++) { CHECK(pos[i] == gpos[i]); CHECK(nrm[i] == gnrm[i]); }
        for (int i = 0; i < 6; i++) CHECK(uv[i] == guv[i]);
        CHECK(eng_gltf_prim_indices(doc, 0, 0, (EngU32Slice){ idx, 3 }) == 3);
        CHECK(idx[0] == 0 && idx[1] == 1 && idx[2] == 2);
    }
    // QuadMesh: POSITION(4) TEXCOORD_0(4), u16 [0,1,2,2,3,0], material BlueTex.
    CHECK(eng_gltf_prim_vert_count(doc, 1, 0) == 4);
    CHECK(eng_gltf_prim_index_count(doc, 1, 0) == 6);
    CHECK(eng_gltf_prim_material(doc, 1, 0) == 1);
    CHECK(eng_gltf_prim_attr_count(doc, 1, 0) == 2);
    {
        float pos[12], uv[8];
        uint32_t idx[6];
        CHECK(eng_gltf_prim_attr_semantic(doc, 1, 0, 0) == ENG_GLTF_ATTR_POSITION);
        CHECK(eng_gltf_prim_attr_semantic(doc, 1, 0, 1) == 3); // TEXCOORD_0
        copy_f32(doc, 1, 0, 0, pos, 12);
        copy_f32(doc, 1, 0, 1, uv, 8);
        static const float gpos[12] = { 0, 0, 0,  1, 0, 0,  1, 1, 0,  0, 1, 0 };
        static const float guv[8]  = { 0, 0,  2, 0,  2, 2,  0, 2 };
        for (int i = 0; i < 12; i++) CHECK(pos[i] == gpos[i]);
        for (int i = 0; i < 8; i++) CHECK(uv[i] == guv[i]);
        CHECK(eng_gltf_prim_indices(doc, 1, 0, (EngU32Slice){ idx, 6 }) == 6);
        static const uint32_t gidx[6] = { 0, 1, 2, 2, 3, 0 };
        for (int i = 0; i < 6; i++) CHECK(idx[i] == gidx[i]);
    }

    // --- materials ------------------------------------------------------------------------
    {
        float pbr[9];
        CHECK(eng_gltf_material_pbr(doc, 0, (EngF32SliceMut){ pbr, 9 }) == 9);
        static const float red[9] = { 1, 0, 0, 1,  0, 0.5f,  0, 0, 0 };
        for (int i = 0; i < 9; i++) CHECK(pbr[i] == red[i]);
        CHECK(eng_gltf_material_pbr(doc, 1, (EngF32SliceMut){ pbr, 9 }) == 9);
        static const float blue[9] = { 1, 1, 1, 1,  0, 1.0f,  0, 0, 0 };
        for (int i = 0; i < 9; i++) CHECK(pbr[i] == blue[i]);
        // Red has no textures; BlueTex has baseColor -> image 0.
        CHECK(eng_gltf_material_tex_count(doc, 0) == 0);
        CHECK(eng_gltf_material_tex_count(doc, 1) == 1);
        int64_t tex = eng_gltf_material_tex(doc, 1, 0);
        CHECK((int32_t)(tex >> 32) == ENG_GLTF_TEX_BASE_COLOR);
        CHECK((uint32_t)(tex & 0xFFFFFFFFu) == 0); // image 0
    }

    // --- skin ------------------------------------------------------------------------------
    CHECK(eng_gltf_skin_joint_count(doc, 0) == 2);
    CHECK(eng_gltf_skin_joint(doc, 0, 0) == 1);
    CHECK(eng_gltf_skin_joint(doc, 0, 1) == 2);
    {
        float ibm[16];
        CHECK(eng_gltf_skin_ibm(doc, 0, 0, (EngF32SliceMut){ ibm, 16 }) == 16);
        for (int i = 0; i < 16; i++) {
            float want = (i % 5 == 0) ? 1.0f : 0.0f; // identity
            CHECK(ibm[i] == want);
        }
        CHECK(eng_gltf_skin_ibm(doc, 0, 1, (EngF32SliceMut){ ibm, 16 }) == 16);
        CHECK(ibm[0] == 1.0f && ibm[5] == 1.0f && ibm[10] == 1.0f
              && ibm[15] == 1.0f);
    }

    // --- animation ---------------------------------------------------------------------------
    CHECK(eng_gltf_anim_chan_count(doc, 0) == 2);
    // chan0: node 1 translation, LINEAR, 3 keys.
    CHECK(eng_gltf_anim_chan_node(doc, 0, 0) == 1);
    CHECK(eng_gltf_anim_chan_path(doc, 0, 0) == ENG_GLTF_PATH_TRANSLATION);
    CHECK(eng_gltf_anim_chan_interp(doc, 0, 0) == ENG_GLTF_INTERP_LINEAR);
    CHECK(eng_gltf_anim_keys(doc, 0, 0) == 3);
    {
        float times[3], vals[9];
        CHECK(eng_gltf_anim_times(doc, 0, 0, (EngF32SliceMut){ times, 3 }) == 3);
        CHECK(eng_gltf_anim_values(doc, 0, 0, (EngF32SliceMut){ vals, 9 }) == 9);
        CHECK(times[0] == 0.0f && times[1] == 1.0f && times[2] == 2.0f);
        static const float gvals[9] = { 0, 0, 0,  1, 0, 0,  2, 0, 0 };
        for (int i = 0; i < 9; i++) CHECK(vals[i] == gvals[i]);
    }
    // chan1: node 2 rotation, LINEAR, 2 keys.
    CHECK(eng_gltf_anim_chan_node(doc, 0, 1) == 2);
    CHECK(eng_gltf_anim_chan_path(doc, 0, 1) == ENG_GLTF_PATH_ROTATION);
    CHECK(eng_gltf_anim_chan_interp(doc, 0, 1) == ENG_GLTF_INTERP_LINEAR);
    CHECK(eng_gltf_anim_keys(doc, 0, 1) == 2);
    {
        float times[2], vals[8];
        CHECK(eng_gltf_anim_times(doc, 0, 1, (EngF32SliceMut){ times, 2 }) == 2);
        CHECK(eng_gltf_anim_values(doc, 0, 1, (EngF32SliceMut){ vals, 8 }) == 8);
        CHECK(times[0] == 0.0f && times[1] == 1.0f);
        CHECK(vals[0] == 0.0f && vals[1] == 0.0f && vals[2] == 0.0f
              && vals[3] == 1.0f);
        CHECK(f32_near(vals[4], 0.0f) < 1e-6f);
        CHECK(f32_near(vals[5], 0.8660254f) < 1e-6f);
        CHECK(vals[6] == 0.0f && f32_near(vals[7], 0.5f) < 1e-6f);
    }

    // --- short / partial copies ---------------------------------------------------------------
    {
        float one[1];
        CHECK(eng_gltf_prim_attr_data(doc, 0, 0, 0, (EngF32SliceMut){ one, 1 }) == 1);
        CHECK(one[0] == 0.0f);
        uint32_t two[2];
        CHECK(eng_gltf_prim_indices(doc, 0, 0, (EngU32Slice){ two, 2 }) == 2);
        CHECK(two[0] == 0 && two[1] == 1);
    }
}

// The 10 mutated fixtures (gen_gltf_fixtures.py): every one must fail
// cleanly — handle 0 + eng_last_error set, never a crash.
static const char* const kCorrupt[] = {
    "corrupt/corrupt_empty.glb",    // zero bytes
    "corrupt/corrupt_truncated.glb",// header cut off at 20 bytes
    "corrupt/corrupt_magic.glb",    // "glTF" -> "gltf"
    "corrupt/corrupt_version.glb",  // GLB version 3
    "corrupt/corrupt_jsonlen.glb",  // JSON chunk length past EOF
    "corrupt/corrupt_chunklen.glb", // BIN chunk length past EOF
    "corrupt/corrupt_jsonbyte.glb", // NUL byte inside the JSON text
    "corrupt/corrupt_comp99.glb",   // accessor componentType 99
    "corrupt/corrupt_sparse.glb",   // sparse accessor, overflow-class count
    "corrupt/corrupt_bvoob.glb",    // bufferView offset past the buffer
};

int main(void) {
    // --- boxy.glb: embedded-buffer ground truth --------------------------------
    {
        uint64_t doc = load_fixture("boxy.glb");
        check_scene(doc, 1 /* embedded image */);
        eng_gltf_destroy(doc);
        eng_gltf_destroy(doc); // double-destroy: safe no-op
    }

    // --- boxy.gltf + boxy.bin: external-buffer ground truth --------------------
    {
        uint64_t doc = load_fixture("boxy.gltf");
        check_scene(doc, 0 /* "blue.png" URI */);
        eng_gltf_destroy(doc);
    }

    // --- load_mem(boxy.glb bytes) == load(boxy.glb) ------------------------------
    {
        char path[512];
        snprintf(path, sizeof(path), ENG_GLTF_FIXTURE_DIR "/boxy.glb");
        FILE* f = fopen(path, "rb");
        CHECK(f != NULL);
        static unsigned char buf[8192];
        size_t n = fread(buf, 1, sizeof(buf), f);
        fclose(f);
        CHECK(n > 1024);
        uint64_t mem = eng_gltf_load_mem((EngStr){ (char*)buf, (int64_t)n });
        CHECK(mem != 0);
        uint64_t glb = load_fixture("boxy.glb");
        CHECK(eng_gltf_mesh_count(mem) == eng_gltf_mesh_count(glb));
        CHECK(eng_gltf_anim_count(mem) == 1);
        CHECK(eng_gltf_node_count(mem) == 3);
        eng_gltf_destroy(mem);
        eng_gltf_destroy(glb);
    }

    // --- load_mem of the .gltf: external buffer has no directory to resolve
    // against -> clean error (the .gltf path above covers the real flow).
    {
        char path[512];
        snprintf(path, sizeof(path), ENG_GLTF_FIXTURE_DIR "/boxy.gltf");
        FILE* f = fopen(path, "rb");
        CHECK(f != NULL);
        static unsigned char buf[8192];
        size_t n = fread(buf, 1, sizeof(buf), f);
        fclose(f);
        uint64_t mem = eng_gltf_load_mem((EngStr){ (char*)buf, (int64_t)n });
        CHECK(mem == 0);
        CHECK(strlen(eng_last_error()) > 0);
    }

    // --- corrupt fuzz gate (10 mutated fixtures) ----------------------------------
    for (unsigned i = 0; i < sizeof(kCorrupt) / sizeof(kCorrupt[0]); i++) {
        char path[512];
        snprintf(path, sizeof(path), ENG_GLTF_FIXTURE_DIR "/%s", kCorrupt[i]);
        uint64_t doc = eng_gltf_load((EngStr){ path, (int64_t)strlen(path) });
        CHECK(doc == 0);
        CHECK(strlen(eng_last_error()) > 0);
        printf("corrupt %s -> %s\n", kCorrupt[i], eng_last_error());
    }

    // --- alphaMode ------------------------------------------------------------------------
    {
        static const char json[] =
            "{\"asset\":{\"version\":\"2.0\"},\"materials\":"
            "[{},{\"alphaMode\":\"MASK\"},{\"alphaMode\":\"BLEND\"}]}";
        uint64_t doc = eng_gltf_load_mem(
            (EngStr){ (char*)json, (int64_t)strlen(json) });
        CHECK(doc != 0);
        CHECK(eng_gltf_material_alpha_mode(doc, 0) == 0);
        CHECK(eng_gltf_material_alpha_mode(doc, 1) == 1);
        CHECK(eng_gltf_material_alpha_mode(doc, 2) == 2);
        CHECK(eng_gltf_material_alpha_mode(doc, 3) == 0);
        eng_gltf_destroy(doc);
    }

    // --- error paths --------------------------------------------------------------------
    {
        char missing[512];
        snprintf(missing, sizeof(missing),
                 ENG_GLTF_FIXTURE_DIR "/no-such-file.glb");
        CHECK(eng_gltf_load((EngStr){ missing, (int64_t)strlen(missing) }) == 0);
        CHECK(strlen(eng_last_error()) > 0);

        CHECK(eng_gltf_load((EngStr){ NULL, 0 }) == 0);
        CHECK(eng_gltf_load_mem((EngStr){ NULL, 0 }) == 0);

        // Garbage bytes: bad container, no crash.
        static unsigned char junk[16] = { 'n', 'o',  't', 'a', 'g', 'l',
                                          'T', 'F',  0,   1,   2,   3,
                                          4,   5,   6,   7 };
        CHECK(eng_gltf_load_mem((EngStr){ (char*)junk, 16 }) == 0);
        CHECK(strlen(eng_last_error()) > 0);

        // Invalid handles everywhere.
        CHECK(eng_gltf_mesh_count(999) == 0);
        CHECK(eng_gltf_prim_count(0, 0) == 0);
        CHECK(eng_gltf_material_count(999) == 0);
        CHECK(eng_gltf_node_count(999) == 0);
        CHECK(eng_gltf_scene_count(999) == 0);
        CHECK(eng_gltf_skin_count(999) == 0);
        CHECK(eng_gltf_anim_count(999) == 0);
        CHECK(eng_gltf_image_count(999) == 0);
        char buf[16];
        CHECK(eng_gltf_mesh_name(999, 0, (EngU8Slice){ (uint8_t*)buf, 16 }) == 0);
        CHECK(eng_gltf_mesh_name(1, 9, (EngU8Slice){ (uint8_t*)buf, 16 }) == 0);
        CHECK(eng_gltf_node_name(999, 0, (EngU8Slice){ (uint8_t*)buf, 16 }) == 0);
        CHECK(eng_gltf_material_name(999, 0, (EngU8Slice){ (uint8_t*)buf, 16 }) == 0);
        CHECK(eng_gltf_skin_name(999, 0, (EngU8Slice){ (uint8_t*)buf, 16 }) == 0);
        CHECK(eng_gltf_anim_name(999, 0, (EngU8Slice){ (uint8_t*)buf, 16 }) == 0);
        CHECK(eng_gltf_image_uri(999, 0, (EngU8Slice){ (uint8_t*)buf, 16 }) == 0);
        CHECK(eng_gltf_prim_vert_count(999, 0, 0) == 0);
        CHECK(eng_gltf_prim_index_count(999, 0, 0) == 0);
        CHECK(eng_gltf_prim_material(999, 0, 0) == -1);
        CHECK(eng_gltf_prim_attr_count(999, 0, 0) == 0);
        CHECK(eng_gltf_prim_attr_semantic(999, 0, 0, 0) == -1);
        CHECK(eng_gltf_prim_attr_components(999, 0, 0, 0) == -1);
        CHECK(eng_gltf_prim_attr_floats(999, 0, 0, 0) == 0);
        float fbuf[16];
        CHECK(eng_gltf_prim_attr_data(999, 0, 0, 0,
                                      (EngF32SliceMut){ fbuf, 16 }) == 0);
        CHECK(eng_gltf_prim_indices(999, 0, 0,
                                    (EngU32Slice){ (uint32_t*)fbuf, 16 }) == 0);
        CHECK(eng_gltf_material_pbr(999, 0, (EngF32SliceMut){ fbuf, 9 }) == 0);
        CHECK(eng_gltf_material_tex_count(999, 0) == 0);
        CHECK(eng_gltf_material_tex(999, 0, 0) == -1);
        CHECK(eng_gltf_node_parent(999, 0) == -1);
        CHECK(eng_gltf_node_child_count(999, 0) == 0);
        CHECK(eng_gltf_node_child(999, 0, 0) == -1);
        CHECK(eng_gltf_node_mesh(999, 0) == -1);
        CHECK(eng_gltf_node_skin(999, 0) == -1);
        CHECK(eng_gltf_node_transform(999, 0,
                                      (EngF32SliceMut){ fbuf, 16 }) == 0);
        CHECK(eng_gltf_scene_root_count(999, 0) == 0);
        CHECK(eng_gltf_scene_root(999, 0, 0) == -1);
        CHECK(eng_gltf_skin_joint_count(999, 0) == 0);
        CHECK(eng_gltf_skin_joint(999, 0, 0) == -1);
        CHECK(eng_gltf_skin_ibm(999, 0, 0,
                                (EngF32SliceMut){ fbuf, 16 }) == 0);
        CHECK(eng_gltf_anim_chan_count(999, 0) == 0);
        CHECK(eng_gltf_anim_chan_node(999, 0, 0) == -1);
        CHECK(eng_gltf_anim_chan_path(999, 0, 0) == -1);
        CHECK(eng_gltf_anim_chan_interp(999, 0, 0) == -1);
        CHECK(eng_gltf_anim_keys(999, 0, 0) == 0);
        CHECK(eng_gltf_anim_values_count(999, 0, 0) == 0);
        CHECK(eng_gltf_anim_times(999, 0, 0,
                                  (EngF32SliceMut){ fbuf, 16 }) == 0);
        CHECK(eng_gltf_anim_values(999, 0, 0,
                                   (EngF32SliceMut){ fbuf, 16 }) == 0);
        // Out-of-range indices on a valid doc.
        uint64_t doc = load_fixture("boxy.glb");
        CHECK(eng_gltf_prim_vert_count(doc, 5, 0) == 0);
        CHECK(eng_gltf_prim_indices(doc, 0, 5,
                                    (EngU32Slice){ (uint32_t*)fbuf, 16 }) == 0);
        CHECK(eng_gltf_material_pbr(doc, 5, (EngF32SliceMut){ fbuf, 9 }) == 0);
        CHECK(eng_gltf_node_transform(doc, 9,
                                      (EngF32SliceMut){ fbuf, 16 }) == 0);
        CHECK(eng_gltf_skin_ibm(doc, 0, 9,
                                (EngF32SliceMut){ fbuf, 16 }) == 0);
        CHECK(eng_gltf_anim_values(doc, 0, 9,
                                   (EngF32SliceMut){ fbuf, 16 }) == 0);
        eng_gltf_destroy(doc);

        eng_gltf_destroy(999); // safe no-op
    }

    // --- live-count diagnostic (M1-T4): tracks the doc table exactly ----
    {
        int32_t base = eng_gltf_live_count();
        CHECK(base == 0); // every doc above was destroyed
        uint64_t a = load_fixture("boxy.glb");
        uint64_t b = load_fixture("boxy.gltf");
        CHECK(eng_gltf_live_count() == base + 2);
        eng_gltf_destroy(a);
        CHECK(eng_gltf_live_count() == base + 1);
        eng_gltf_destroy(b);
        CHECK(eng_gltf_live_count() == base);
    }

    printf("gltf ok\n");
    return 0;
}
