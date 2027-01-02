// eng_gltf.c — glTF 2.0 import shim (M1-T3; R-ASSET-1).
//
// Vendored cgltf (third_party/cgltf, pinned commit — ADR-03) parses
// .glb/.gltf; this file turns the parse tree into flat, engine-owned
// descriptors behind 1-based table handles (same conventions as
// eng_assets.c: 0 = failure + eng_last_error, flat { data, len }
// slices at the boundary). cgltf's memory is freed inside the load
// call, so a doc handle owns only plain engine allocations.
//
// Malformed input never crashes. Defense in depth (ADR-03):
//   1. cgltf_parse (container + JSON),
//   2. engine pre-validation — bufferView bounds (cgltf does NOT check
//      view offset/size against the buffer; cgltf_buffer_view_data
//      would hand back an OOB pointer), sparse-accessor rejection
//      (CVE-2026-32845 class), Draco/meshopt rejection (no decoders),
//   3. cgltf_validate (semantic cross-checks),
//   4. flatten — only over data the checks above cleared.
// The 10-file fuzz gate (test/fixtures/gltf/corrupt/) under ASan is
// the regression test for all of this.
#include "eng_gltf.h"

#include "eng_window.h" // eng__set_last_error (shared error slot)
#include "cgltf.h"      // declarations only (implementation: cgltf_impl.c)

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define ENG_GLTF_MAX_DOCS 64

// --- flattened doc ------------------------------------------------------------

typedef struct {
    int64_t vert_count;   // POSITION accessor count (0 = no POSITION)
    int64_t index_count;  // 0 = non-indexed
    int32_t material;     // material index, -1 = none
    int32_t attr_count;
    int32_t* attr_sem;    // ENG_GLTF_ATTR_* codes (-1 = unknown semantic)
    int32_t* attr_comp;   // components per attribute (cgltf_num_components)
    int64_t* attr_off;    // float offset of each attribute in attr_data
    int64_t* attr_n;      // float count per attribute (comp * accessor count)
    float*   attr_data;   // concatenated dense attribute floats
    uint32_t* indices;    // index_count entries, NULL when non-indexed
} EngGltfPrim;

typedef struct {
    int32_t prim_start;   // index into the doc's flat prim table
    int32_t prim_count;
} EngGltfMesh;

typedef struct {
    int32_t parent;       // node index, -1 = root
    int32_t mesh;         // mesh index, -1 = none
    int32_t skin;         // skin index, -1 = none
    int32_t child_start;  // index into node_child_idx
    int32_t child_count;
    float transform[16];  // local TRS, column-major
} EngGltfNode;

typedef struct {
    int32_t root_start;   // index into node_child_idx (roots are nodes)
    int32_t root_count;
} EngGltfScene;

typedef struct {
    int32_t joint_start;  // index into skin_joint_idx (node indices)
    int32_t joint_count;
    int64_t ibm_start;    // float offset into ibm_pool (16 floats/joint)
} EngGltfSkin;

typedef struct {
    int32_t node;         // target node index
    int32_t path;         // ENG_GLTF_PATH_*
    int32_t interp;       // ENG_GLTF_INTERP_*
    int64_t keys;         // keyframe count
    int64_t times_start;  // float offset into anim_pool (keys floats)
    int64_t values_start; // float offset into anim_pool
    int64_t values_n;     // raw output floats (cubicspline: 3x per key)
} EngGltfChan;

typedef struct {
    int32_t chan_start;   // index into the doc's flat chan table
    int32_t chan_count;
} EngGltfAnim;

typedef struct {
    float pbr[9];         // base[4] + metallic + roughness + emissive[3]
    int32_t alpha_mode;   // 0 opaque, 1 mask, 2 blend
    int32_t tex_start;    // index into mat_tex (packed entries)
    int32_t tex_count;
} EngGltfMat;

typedef struct {
    char* uri;            // NULL = embedded (bufferView) image
} EngGltfImage;

typedef struct {
    int32_t used;
    int32_t mesh_count, prim_count, material_count, node_count;
    int32_t scene_count, skin_count, anim_count, image_count;
    EngGltfMesh* meshes;
    EngGltfPrim* prims;
    EngGltfMat* mats;
    EngGltfNode* nodes;
    EngGltfScene* scenes;
    EngGltfSkin* skins;
    EngGltfAnim* anims;
    EngGltfChan* chans;
    EngGltfImage* images;
    int32_t* node_child_idx; // child node indices, then scene roots
    int32_t* skin_joint_idx; // joint node indices
    int64_t* mat_tex;        // packed (slot << 32) | image index (-1 = none)
    float* ibm_pool;         // 16 floats per joint, column-major
    float* anim_pool;        // channel times + values, concatenated
    char** mesh_names;       // NUL-terminated copies (NULL = unnamed)
    char** mat_names;
    char** node_names;
    char** skin_names;
    char** anim_names;
} EngGltfDoc;

static EngGltfDoc g_gltf[ENG_GLTF_MAX_DOCS];

static EngGltfDoc* eng_gltf_find(uint64_t doc) {
    if (doc == 0 || doc > ENG_GLTF_MAX_DOCS) return NULL;
    EngGltfDoc* d = &g_gltf[doc - 1];
    return d->used ? d : NULL;
}

static int eng_gltf_alloc_slot(void) {
    for (int i = 0; i < ENG_GLTF_MAX_DOCS; i++) {
        if (!g_gltf[i].used) return i;
    }
    return -1;
}

// Free every allocation in a (possibly partially filled) doc; safe on
// a memset(0) doc and safe to call again afterwards (all NULL).
static void eng_gltf_doc_free(EngGltfDoc* d) {
    if (!d) return;
    free(d->meshes); free(d->mats); free(d->nodes);
    free(d->scenes); free(d->skins); free(d->anims); free(d->chans);
    free(d->node_child_idx); free(d->skin_joint_idx); free(d->mat_tex);
    free(d->ibm_pool); free(d->anim_pool);
    // Per-prim sub-allocations first — the prim table itself last.
    if (d->prims) {
        for (int i = 0; i < d->prim_count; i++) {
            free(d->prims[i].attr_sem); free(d->prims[i].attr_comp);
            free(d->prims[i].attr_off); free(d->prims[i].attr_n);
            free(d->prims[i].attr_data); free(d->prims[i].indices);
        }
        free(d->prims);
    }
    if (d->mesh_names) {
        for (int i = 0; i < d->mesh_count; i++) free(d->mesh_names[i]);
    }
    if (d->mat_names) {
        for (int i = 0; i < d->material_count; i++) free(d->mat_names[i]);
    }
    if (d->node_names) {
        for (int i = 0; i < d->node_count; i++) free(d->node_names[i]);
    }
    if (d->skin_names) {
        for (int i = 0; i < d->skin_count; i++) free(d->skin_names[i]);
    }
    if (d->anim_names) {
        for (int i = 0; i < d->anim_count; i++) free(d->anim_names[i]);
    }
    free(d->mesh_names); free(d->mat_names); free(d->node_names);
    free(d->skin_names); free(d->anim_names);
    if (d->images) {
        for (int i = 0; i < d->image_count; i++) free(d->images[i].uri);
        free(d->images);
    }
    memset(d, 0, sizeof(*d));
}

// --- small helpers -------------------------------------------------------------

static char* eng_gltf_dup_str(const char* s) {
    if (!s) return NULL;
    size_t n = strlen(s) + 1;
    char* c = (char*)malloc(n);
    if (c) memcpy(c, s, n);
    return c;
}

static int32_t eng_gltf_attr_semantic(const cgltf_attribute* a) {
    switch (a->type) {
    case cgltf_attribute_type_position: return ENG_GLTF_ATTR_POSITION;
    case cgltf_attribute_type_normal:   return ENG_GLTF_ATTR_NORMAL;
    case cgltf_attribute_type_tangent:  return ENG_GLTF_ATTR_TANGENT;
    case cgltf_attribute_type_texcoord: return a->index < 48 ? 3 + a->index : -1;
    case cgltf_attribute_type_color:    return a->index < 48 ? 100 + a->index : -1;
    case cgltf_attribute_type_joints:   return a->index < 48 ? 150 + a->index : -1;
    case cgltf_attribute_type_weights:  return a->index < 48 ? 200 + a->index : -1;
    default:                            return -1; // custom / invalid
    }
}

static const char* eng_gltf_result_msg(cgltf_result r) {
    switch (r) {
    case cgltf_result_data_too_short:  return "data too short";
    case cgltf_result_unknown_format:  return "unknown format (not glTF 2.0 / bad container)";
    case cgltf_result_invalid_json:    return "invalid JSON";
    case cgltf_result_invalid_gltf:    return "invalid glTF structure";
    case cgltf_result_invalid_options: return "invalid parse options";
    case cgltf_result_file_not_found:  return "external buffer file not found";
    case cgltf_result_io_error:        return "I/O error reading external buffer";
    case cgltf_result_out_of_memory:   return "out of memory";
    case cgltf_result_legacy_gltf:     return "legacy glTF (v1) is not supported";
    default:                           return "parse failed";
    }
}

// Index of `ptr` among `n` array elements of `elem` bytes each (cgltf
// gives pointers, Goose needs indices). Linear — load-time only.
static int32_t eng_gltf_index_of(const void* arr, cgltf_size n,
                                 cgltf_size elem, const void* ptr) {
    const char* a = (const char*)arr;
    for (cgltf_size i = 0; i < n; i++) {
        if (a + i * elem == (const char*)ptr) return (int32_t)i;
    }
    return -1;
}

// Copy-out: at most `dst_len` elements of `elem_size` bytes; returns
// the count copied. A null/empty destination is an error (the caller
// cannot tell "empty" from "failed" otherwise).
static int64_t eng_gltf_copy(void* dst, const void* src, int64_t n,
                             int64_t elem_size, int64_t dst_len) {
    if (!dst || !src || dst_len <= 0) {
        eng__set_last_error("glTF copy-out: null or empty destination");
        return 0;
    }
    int64_t n_copy = n < dst_len ? n : dst_len;
    memcpy(dst, src, (size_t)n_copy * (size_t)elem_size);
    return n_copy;
}

// Copy a NUL-terminated string into an EngU8Slice (0 bytes when the
// element is unnamed — not an error).
static int64_t eng_gltf_copy_str(const char* s, EngU8Slice out) {
    if (!s) return 0;
    if (!out.data || out.len <= 0) {
        eng__set_last_error("glTF copy-out: null or empty destination");
        return 0;
    }
    size_t n = strlen(s);
    size_t c = n < (size_t)out.len ? n : (size_t)out.len;
    memcpy(out.data, s, c);
    return (int64_t)c;
}

// --- pre-validation (before cgltf_validate / any data access) ------------------

// Returns 0 = OK, -1 = rejected (eng_last_error set).
static int eng_gltf_prevalidate(cgltf_data* g) {
    char msg[256];

    // 1. bufferViews must lie inside their buffer. cgltf does NOT
    //    check this: cgltf_buffer_view_data would return
    //    buffer->data + an out-of-range offset and every later read is
    //    OOB. (ADR-03.) Overflow-safe: a hostile byteOffset/byteLength
    //    pair could still wrap 64-bit arithmetic.
    for (cgltf_size i = 0; i < g->buffers_count; i++) {
        cgltf_buffer* b = &g->buffers[i];
        for (cgltf_size j = 0; j < g->buffer_views_count; j++) {
            cgltf_buffer_view* v = &g->buffer_views[j];
            if (v->buffer != b) continue;
            unsigned long long end = (unsigned long long)v->offset +
                                     (unsigned long long)v->size;
            if ((unsigned long long)b->size < end) {
                snprintf(msg, sizeof(msg),
                         "bufferView %llu (offset %llu + size %llu) extends "
                         "past buffer %llu (size %llu)",
                         (unsigned long long)j, (unsigned long long)v->offset,
                         (unsigned long long)v->size, (unsigned long long)i,
                         (unsigned long long)b->size);
                eng__set_last_error(msg);
                return -1;
            }
        }
    }

    // 2. Sparse accessors: rejected outright. (a) CVE-2026-32845 class:
    //    validation arithmetic over sparse counts overflows; (b) index
    //    reads (cgltf_accessor_read_index) do not apply sparse data, so
    //    partial support would be a correctness trap. Revisit with a
    //    real sparse reader in v1.1 (ADR-03).
    for (cgltf_size i = 0; i < g->accessors_count; i++) {
        if (g->accessors[i].is_sparse) {
            snprintf(msg, sizeof(msg),
                     "accessor %llu is sparse (unsupported in M1-T3)",
                     (unsigned long long)i);
            eng__set_last_error(msg);
            return -1;
        }
    }

    // 3. Compressed geometry: no decoder vendored (ADR-03; v1.1).
    for (cgltf_size i = 0; i < g->buffer_views_count; i++) {
        if (g->buffer_views[i].has_meshopt_compression) {
            snprintf(msg, sizeof(msg),
                     "bufferView %llu uses KHR_meshopt_compression "
                     "(no decoder vendored)", (unsigned long long)i);
            eng__set_last_error(msg);
            return -1;
        }
    }
    for (cgltf_size i = 0; i < g->meshes_count; i++) {
        for (cgltf_size j = 0; j < g->meshes[i].primitives_count; j++) {
            cgltf_primitive* p = &g->meshes[i].primitives[j];
            if (p->has_draco_mesh_compression) {
                snprintf(msg, sizeof(msg),
                         "mesh %llu primitive %llu uses KHR_draco_mesh_"
                         "compression (no decoder vendored)",
                         (unsigned long long)i, (unsigned long long)j);
                eng__set_last_error(msg);
                return -1;
            }
            // (meshopt lives on bufferViews — checked above.)
        }
    }
    return 0;
}

// --- flatten --------------------------------------------------------------------

#define FAIL(...) do { snprintf(msg, sizeof(msg), __VA_ARGS__); \
                       eng__set_last_error(msg); return -1; } while (0)

// Turns a parsed + pre-validated cgltf_data into engine-owned arrays.
// On failure returns -1 with eng_last_error set; the caller frees the
// (partially filled) doc. `g` stays alive until the caller's last use
// (GLB bin data points into the caller's input buffer).
static int eng_gltf_flatten(cgltf_data* g, EngGltfDoc* d) {
    char msg[256];

    d->mesh_count = (int32_t)g->meshes_count;
    d->material_count = (int32_t)g->materials_count;
    d->node_count = (int32_t)g->nodes_count;
    d->scene_count = (int32_t)g->scenes_count;
    d->skin_count = (int32_t)g->skins_count;
    d->anim_count = (int32_t)g->animations_count;
    d->image_count = (int32_t)g->images_count;

    int64_t prim_total = 0;
    for (cgltf_size i = 0; i < g->meshes_count; i++) {
        prim_total += (int64_t)g->meshes[i].primitives_count;
    }
    d->prim_count = (int32_t)prim_total;

    int64_t child_total = 0;
    for (cgltf_size i = 0; i < g->nodes_count; i++) {
        child_total += (int64_t)g->nodes[i].children_count;
    }
    int64_t root_total = 0;
    for (cgltf_size i = 0; i < g->scenes_count; i++) {
        root_total += (int64_t)g->scenes[i].nodes_count;
    }
    int64_t chan_total = 0;
    for (cgltf_size i = 0; i < g->animations_count; i++) {
        chan_total += (int64_t)g->animations[i].channels_count;
    }
    int64_t joint_total = 0;
    for (cgltf_size i = 0; i < g->skins_count; i++) {
        joint_total += (int64_t)g->skins[i].joints_count;
    }
    int64_t tex_total = 0;
    for (cgltf_size i = 0; i < g->materials_count; i++) {
        const cgltf_material* m = &g->materials[i];
        tex_total += (m->pbr_metallic_roughness.base_color_texture.texture != NULL)
                   + (m->pbr_metallic_roughness.metallic_roughness_texture.texture != NULL)
                   + (m->normal_texture.texture != NULL)
                   + (m->occlusion_texture.texture != NULL)
                   + (m->emissive_texture.texture != NULL);
    }

#define ALLOC(field, type, n) do { \
        if ((n) > 0) { \
            d->field = (type*)calloc((size_t)(n), sizeof(type)); \
            if (!d->field) FAIL("out of memory (" #field ")"); \
        } \
    } while (0)

    ALLOC(meshes, EngGltfMesh, d->mesh_count);
    ALLOC(prims, EngGltfPrim, d->prim_count);
    ALLOC(mats, EngGltfMat, d->material_count);
    ALLOC(nodes, EngGltfNode, d->node_count);
    ALLOC(scenes, EngGltfScene, d->scene_count);
    ALLOC(skins, EngGltfSkin, d->skin_count);
    ALLOC(anims, EngGltfAnim, d->anim_count);
    ALLOC(chans, EngGltfChan, chan_total);
    ALLOC(images, EngGltfImage, d->image_count);
    ALLOC(node_child_idx, int32_t, child_total + root_total);
    ALLOC(skin_joint_idx, int32_t, joint_total);
    ALLOC(mat_tex, int64_t, tex_total);
#undef ALLOC

    // --- names -----------------------------------------------------------------
    if (d->mesh_count) {
        d->mesh_names = (char**)calloc((size_t)d->mesh_count, sizeof(char*));
        if (!d->mesh_names) FAIL("out of memory (mesh names)");
        for (cgltf_size i = 0; i < g->meshes_count; i++) {
            d->mesh_names[i] = eng_gltf_dup_str(g->meshes[i].name);
            if (g->meshes[i].name && !d->mesh_names[i]) FAIL("out of memory (mesh name)");
        }
    }
    if (d->material_count) {
        d->mat_names = (char**)calloc((size_t)d->material_count, sizeof(char*));
        if (!d->mat_names) FAIL("out of memory (material names)");
        for (cgltf_size i = 0; i < g->materials_count; i++) {
            d->mat_names[i] = eng_gltf_dup_str(g->materials[i].name);
            if (g->materials[i].name && !d->mat_names[i]) FAIL("out of memory (material name)");
        }
    }
    if (d->node_count) {
        d->node_names = (char**)calloc((size_t)d->node_count, sizeof(char*));
        if (!d->node_names) FAIL("out of memory (node names)");
        for (cgltf_size i = 0; i < g->nodes_count; i++) {
            d->node_names[i] = eng_gltf_dup_str(g->nodes[i].name);
            if (g->nodes[i].name && !d->node_names[i]) FAIL("out of memory (node name)");
        }
    }
    if (d->skin_count) {
        d->skin_names = (char**)calloc((size_t)d->skin_count, sizeof(char*));
        if (!d->skin_names) FAIL("out of memory (skin names)");
        for (cgltf_size i = 0; i < g->skins_count; i++) {
            d->skin_names[i] = eng_gltf_dup_str(g->skins[i].name);
            if (g->skins[i].name && !d->skin_names[i]) FAIL("out of memory (skin name)");
        }
    }
    if (d->anim_count) {
        d->anim_names = (char**)calloc((size_t)d->anim_count, sizeof(char*));
        if (!d->anim_names) FAIL("out of memory (anim names)");
        for (cgltf_size i = 0; i < g->animations_count; i++) {
            d->anim_names[i] = eng_gltf_dup_str(g->animations[i].name);
            if (g->animations[i].name && !d->anim_names[i]) FAIL("out of memory (anim name)");
        }
    }

    // --- node tree (parent/child indices; DESIGN §11's iterative walk) --------
    int32_t cursor = 0;
    for (cgltf_size i = 0; i < g->nodes_count; i++) {
        cgltf_node* n = &g->nodes[i];
        d->nodes[i].parent = n->parent
            ? (int32_t)cgltf_node_index(g, n->parent) : -1;
        d->nodes[i].mesh = n->mesh
            ? eng_gltf_index_of(g->meshes, g->meshes_count, sizeof(cgltf_mesh), n->mesh)
            : -1;
        d->nodes[i].skin = n->skin
            ? eng_gltf_index_of(g->skins, g->skins_count, sizeof(cgltf_skin), n->skin)
            : -1;
        d->nodes[i].child_start = cursor;
        d->nodes[i].child_count = (int32_t)n->children_count;
        for (cgltf_size j = 0; j < n->children_count; j++) {
            d->node_child_idx[cursor++] = (int32_t)cgltf_node_index(g, n->children[j]);
        }
        cgltf_node_transform_local(n, d->nodes[i].transform);
    }

    // --- scenes (roots append after the child table) ----------------------------
    for (cgltf_size i = 0; i < g->scenes_count; i++) {
        cgltf_scene* s = &g->scenes[i];
        d->scenes[i].root_start = cursor;
        d->scenes[i].root_count = (int32_t)s->nodes_count;
        for (cgltf_size j = 0; j < s->nodes_count; j++) {
            d->node_child_idx[cursor++] = (int32_t)cgltf_node_index(g, s->nodes[j]);
        }
    }

    // --- primitives ---------------------------------------------------------------
    {
        int32_t p = 0;
        for (cgltf_size mi = 0; mi < g->meshes_count; mi++) {
            d->meshes[mi].prim_start = p;
            d->meshes[mi].prim_count = (int32_t)g->meshes[mi].primitives_count;
            for (cgltf_size pi = 0; pi < g->meshes[mi].primitives_count; pi++, p++) {
                cgltf_primitive* prim = &g->meshes[mi].primitives[pi];
                EngGltfPrim* fp = &d->prims[p];
                fp->material = prim->material
                    ? eng_gltf_index_of(g->materials, g->materials_count,
                                        sizeof(cgltf_material), prim->material)
                    : -1;

                const cgltf_accessor* pos = cgltf_find_accessor(
                    prim, cgltf_attribute_type_position, 0);
                fp->vert_count = pos ? (int64_t)pos->count : 0;

                if (prim->indices) {
                    fp->index_count = (int64_t)prim->indices->count;
                    fp->indices = (uint32_t*)malloc(
                        (size_t)fp->index_count * sizeof(uint32_t));
                    if (!fp->indices) FAIL("out of memory (indices)");
                    for (int64_t k = 0; k < fp->index_count; k++) {
                        fp->indices[k] = (uint32_t)cgltf_accessor_read_index(
                            prim->indices, (cgltf_size)k);
                    }
                }

                fp->attr_count = (int32_t)prim->attributes_count;
                if (fp->attr_count) {
                    fp->attr_sem = (int32_t*)malloc((size_t)fp->attr_count * sizeof(int32_t));
                    fp->attr_comp = (int32_t*)malloc((size_t)fp->attr_count * sizeof(int32_t));
                    fp->attr_off = (int64_t*)malloc((size_t)fp->attr_count * sizeof(int64_t));
                    fp->attr_n = (int64_t*)malloc((size_t)fp->attr_count * sizeof(int64_t));
                    if (!fp->attr_sem || !fp->attr_comp || !fp->attr_off || !fp->attr_n) {
                        FAIL("out of memory (attr metadata)");
                    }
                    int64_t total_floats = 0;
                    for (int32_t ai = 0; ai < fp->attr_count; ai++) {
                        cgltf_attribute* a = &prim->attributes[ai];
                        int64_t comps = (int64_t)cgltf_num_components(a->data->type);
                        fp->attr_sem[ai] = eng_gltf_attr_semantic(a);
                        fp->attr_comp[ai] = (int32_t)comps;
                        fp->attr_off[ai] = total_floats;
                        fp->attr_n[ai] = (int64_t)a->data->count * comps;
                        total_floats += fp->attr_n[ai];
                    }
                    fp->attr_data = (float*)calloc(
                        (size_t)(total_floats > 0 ? total_floats : 1),
                        sizeof(float));
                    if (!fp->attr_data) FAIL("out of memory (attribute data)");
                    for (int32_t ai = 0; ai < fp->attr_count; ai++) {
                        cgltf_attribute* a = &prim->attributes[ai];
                        cgltf_accessor_unpack_floats(a->data,
                                                     fp->attr_data + fp->attr_off[ai],
                                                     (cgltf_size)fp->attr_n[ai]);
                    }
                }
            }
        }
    }

    // --- materials -------------------------------------------------------------------
    {
        int64_t t = 0;
        for (cgltf_size i = 0; i < g->materials_count; i++) {
            cgltf_material* m = &g->materials[i];
            EngGltfMat* fm = &d->mats[i];
            // cgltf fills glTF defaults (base 1,1,1,1; metallic/rough 1).
            memcpy(fm->pbr, m->pbr_metallic_roughness.base_color_factor,
                   4 * sizeof(float));
            fm->pbr[4] = m->pbr_metallic_roughness.metallic_factor;
            fm->pbr[5] = m->pbr_metallic_roughness.roughness_factor;
            memcpy(fm->pbr + 6, m->emissive_factor, 3 * sizeof(float));
            fm->alpha_mode = (int32_t)m->alpha_mode;

            const cgltf_texture_view* slots[5];
            slots[ENG_GLTF_TEX_BASE_COLOR] =
                &m->pbr_metallic_roughness.base_color_texture;
            slots[ENG_GLTF_TEX_METALLIC_ROUGH] =
                &m->pbr_metallic_roughness.metallic_roughness_texture;
            slots[ENG_GLTF_TEX_NORMAL] = &m->normal_texture;
            slots[ENG_GLTF_TEX_OCCLUSION] = &m->occlusion_texture;
            slots[ENG_GLTF_TEX_EMISSIVE] = &m->emissive_texture;
            fm->tex_start = (int32_t)t;
            fm->tex_count = 0;
            for (int s = 0; s < 5; s++) {
                if (!slots[s]->texture) continue;
                int32_t img = slots[s]->texture->image
                    ? eng_gltf_index_of(g->images, g->images_count,
                                        sizeof(cgltf_image),
                                        slots[s]->texture->image)
                    : -1;
                // Low word carries the image index as u32 (-1 = none).
                d->mat_tex[t++] = ((int64_t)(uint32_t)s << 32) |
                                  (int64_t)(uint32_t)img;
                fm->tex_count++;
            }
        }
    }

    // --- images -----------------------------------------------------------------------
    for (cgltf_size i = 0; i < g->images_count; i++) {
        d->images[i].uri = eng_gltf_dup_str(g->images[i].uri);
        if (g->images[i].uri && !d->images[i].uri) FAIL("out of memory (image uri)");
    }

    // --- skins ----------------------------------------------------------------------------
    {
        int64_t ibm_total = 0;
        for (cgltf_size i = 0; i < g->skins_count; i++) {
            ibm_total += (int64_t)g->skins[i].joints_count * 16;
        }
        if (ibm_total) {
            d->ibm_pool = (float*)malloc((size_t)ibm_total * sizeof(float));
            if (!d->ibm_pool) FAIL("out of memory (inverse bind matrices)");
        }
        int32_t j = 0;
        int64_t ibm = 0;
        for (cgltf_size i = 0; i < g->skins_count; i++) {
            cgltf_skin* s = &g->skins[i];
            EngGltfSkin* fs = &d->skins[i];
            fs->joint_start = j;
            fs->joint_count = (int32_t)s->joints_count;
            for (cgltf_size k = 0; k < s->joints_count; k++) {
                if (!s->joints[k]) {
                    FAIL("skin %llu joint %llu is NULL",
                         (unsigned long long)i, (unsigned long long)k);
                }
                d->skin_joint_idx[j++] = (int32_t)cgltf_node_index(g, s->joints[k]);
            }
            fs->ibm_start = ibm;
            if (s->inverse_bind_matrices) {
                if ((int64_t)s->inverse_bind_matrices->count <
                    (int64_t)s->joints_count) {
                    FAIL("skin %llu inverseBindMatrices count %llu < joints %llu",
                         (unsigned long long)i,
                         (unsigned long long)s->inverse_bind_matrices->count,
                         (unsigned long long)s->joints_count);
                }
                cgltf_accessor_unpack_floats(s->inverse_bind_matrices,
                                             d->ibm_pool + ibm,
                                             (cgltf_size)((int64_t)s->joints_count * 16));
            } else {
                // No IBM accessor: identity per joint (glTF convention).
                for (int64_t k = 0; k < (int64_t)s->joints_count; k++) {
                    float* m = d->ibm_pool + ibm + k * 16;
                    memset(m, 0, 16 * sizeof(float));
                    m[0] = m[5] = m[10] = m[15] = 1.0f;
                }
            }
            ibm += (int64_t)s->joints_count * 16;
        }
    }

    // --- animations ------------------------------------------------------------------------
    {
        // Float pool size first (times + raw output floats per channel).
        int64_t pool_total = 0;
        for (cgltf_size i = 0; i < g->animations_count; i++) {
            for (cgltf_size c = 0; c < g->animations[i].channels_count; c++) {
                cgltf_animation_sampler* smp = g->animations[i].channels[c].sampler;
                if (!smp || !smp->input || !smp->output) {
                    FAIL("animation %llu channel %llu missing sampler data",
                         (unsigned long long)i, (unsigned long long)c);
                }
                pool_total += (int64_t)smp->input->count +
                    (int64_t)smp->output->count *
                    (int64_t)cgltf_num_components(smp->output->type);
            }
        }
        if (pool_total) {
            d->anim_pool = (float*)malloc((size_t)pool_total * sizeof(float));
            if (!d->anim_pool) FAIL("out of memory (animation pool)");
        }
        int32_t ch = 0;
        int64_t pool = 0;
        for (cgltf_size i = 0; i < g->animations_count; i++) {
            cgltf_animation* a = &g->animations[i];
            d->anims[i].chan_start = ch;
            d->anims[i].chan_count = (int32_t)a->channels_count;
            for (cgltf_size c = 0; c < a->channels_count; c++, ch++) {
                cgltf_animation_channel* channel = &a->channels[c];
                cgltf_animation_sampler* smp = channel->sampler;
                EngGltfChan* fc = &d->chans[ch];
                fc->node = channel->target_node
                    ? (int32_t)cgltf_node_index(g, channel->target_node) : -1;
                switch (channel->target_path) {
                case cgltf_animation_path_type_translation: fc->path = ENG_GLTF_PATH_TRANSLATION; break;
                case cgltf_animation_path_type_rotation:    fc->path = ENG_GLTF_PATH_ROTATION; break;
                case cgltf_animation_path_type_scale:       fc->path = ENG_GLTF_PATH_SCALE; break;
                case cgltf_animation_path_type_weights:     fc->path = ENG_GLTF_PATH_WEIGHTS; break;
                default: fc->path = -1; break;
                }
                switch (smp->interpolation) {
                case cgltf_interpolation_type_linear:      fc->interp = ENG_GLTF_INTERP_LINEAR; break;
                case cgltf_interpolation_type_step:        fc->interp = ENG_GLTF_INTERP_STEP; break;
                case cgltf_interpolation_type_cubic_spline: fc->interp = ENG_GLTF_INTERP_CUBICSPLINE; break;
                default: fc->interp = -1; break;
                }
                fc->keys = (int64_t)smp->input->count;
                fc->times_start = pool;
                cgltf_accessor_unpack_floats(smp->input, d->anim_pool + pool,
                                             (cgltf_size)smp->input->count);
                pool += (int64_t)smp->input->count;
                fc->values_start = pool;
                int64_t vn = (int64_t)smp->output->count *
                             (int64_t)cgltf_num_components(smp->output->type);
                fc->values_n = vn;
                cgltf_accessor_unpack_floats(smp->output, d->anim_pool + pool,
                                             (cgltf_size)vn);
                pool += vn;
            }
        }
    }

#undef FAIL
    return 0;
}

// --- load / destroy -----------------------------------------------------------------

// Shared by eng_gltf_load (file) and eng_gltf_load_mem. `gltf_path`
// resolves .gltf external buffer URIs relative to the file's directory
// (NULL = memory load: only self-contained files work).
static uint64_t eng_gltf_load_impl(EngStr data, const char* gltf_path,
                                   const char* what) {
    if (data.len <= 0 || data.data == NULL) {
        eng__set_last_error("glTF data is empty");
        return 0;
    }
    cgltf_data* g = NULL;
    cgltf_options opts;
    memset(&opts, 0, sizeof(opts));
    cgltf_result r = cgltf_parse(&opts, (const void*)data.data,
                                 (cgltf_size)data.len, &g);
    if (r != cgltf_result_success) {
        // cgltf_parse frees its own data on every failure path.
        char msg[256];
        snprintf(msg, sizeof(msg), "%s: %s", what, eng_gltf_result_msg(r));
        eng__set_last_error(msg);
        return 0;
    }
    if (eng_gltf_prevalidate(g) != 0) {
        cgltf_free(g);
        return 0;
    }
    r = cgltf_load_buffers(&opts, g, gltf_path);
    if (r != cgltf_result_success) {
        char msg[256];
        snprintf(msg, sizeof(msg), "%s: %s", what, eng_gltf_result_msg(r));
        eng__set_last_error(msg);
        cgltf_free(g);
        return 0;
    }
    r = cgltf_validate(g);
    if (r != cgltf_result_success) {
        char msg[256];
        snprintf(msg, sizeof(msg), "%s: cgltf_validate: %s", what,
                 eng_gltf_result_msg(r));
        eng__set_last_error(msg);
        cgltf_free(g);
        return 0;
    }
    int slot = eng_gltf_alloc_slot();
    if (slot < 0) {
        cgltf_free(g);
        eng__set_last_error("glTF table full (ENG_GLTF_MAX_DOCS)");
        return 0;
    }
    EngGltfDoc* d = &g_gltf[slot];
    memset(d, 0, sizeof(*d));
    if (eng_gltf_flatten(g, d) != 0) {
        cgltf_free(g);
        eng_gltf_doc_free(d);
        return 0;
    }
    cgltf_free(g);
    d->used = 1;
    return (uint64_t)(slot + 1);
}

uint64_t eng_gltf_load(EngStr path) {
    if (path.len <= 0 || path.data == NULL) {
        eng__set_last_error("glTF path is empty");
        return 0;
    }
    // Goose strings are not NUL-terminated: copy into a bounded buffer
    // (same pattern as eng_image_load). cgltf resolves .gltf external
    // buffers against this path, so it must outlive the load.
    char cbuf[512];
    char* cpath = cbuf;
    if ((size_t)path.len >= sizeof(cbuf)) {
        cpath = (char*)malloc((size_t)path.len + 1);
        if (!cpath) {
            eng__set_last_error("path too long (allocation failed)");
            return 0;
        }
    }
    memcpy(cpath, path.data, (size_t)path.len);
    cpath[path.len] = '\0';

    FILE* f = fopen(cpath, "rb");
    if (!f) {
        char msg[600];
        snprintf(msg, sizeof(msg), "cannot open glTF '%s'", cpath);
        eng__set_last_error(msg);
        if (cpath != cbuf) free(cpath);
        return 0;
    }
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); eng__set_last_error("glTF seek failed"); if (cpath != cbuf) free(cpath); return 0; }
    long size = ftell(f);
    if (size <= 0) { fclose(f); eng__set_last_error("glTF file is empty"); if (cpath != cbuf) free(cpath); return 0; }
    rewind(f);
    char* buf = (char*)malloc((size_t)size);
    if (!buf) {
        fclose(f);
        eng__set_last_error("glTF file too large");
        if (cpath != cbuf) free(cpath);
        return 0;
    }
    if (fread(buf, 1, (size_t)size, f) != (size_t)size) {
        free(buf); fclose(f);
        eng__set_last_error("glTF read failed (short read)");
        if (cpath != cbuf) free(cpath);
        return 0;
    }
    fclose(f);
    uint64_t doc = eng_gltf_load_impl((EngStr){ buf, (int64_t)size },
                                      cpath, "glTF load");
    free(buf);
    if (cpath != cbuf) free(cpath);
    return doc;
}

uint64_t eng_gltf_load_mem(EngStr data) {
    return eng_gltf_load_impl(data, NULL, "glTF load (memory)");
}

void eng_gltf_destroy(uint64_t doc) {
    EngGltfDoc* d = eng_gltf_find(doc);
    if (!d) return; // invalid / already destroyed: safe no-op
    eng_gltf_doc_free(d);
}

int32_t eng_gltf_live_count(void) {
    int32_t n = 0;
    for (int i = 0; i < ENG_GLTF_MAX_DOCS; i++) {
        if (g_gltf[i].used) n++;
    }
    return n;
}

// --- counts ---------------------------------------------------------------------

int32_t eng_gltf_mesh_count(uint64_t doc) {
    EngGltfDoc* d = eng_gltf_find(doc);
    return d ? d->mesh_count : 0;
}
int32_t eng_gltf_prim_count(uint64_t doc, int32_t mesh) {
    EngGltfDoc* d = eng_gltf_find(doc);
    if (!d || mesh < 0 || mesh >= d->mesh_count) return 0;
    return d->meshes[mesh].prim_count;
}
int32_t eng_gltf_material_count(uint64_t doc) {
    EngGltfDoc* d = eng_gltf_find(doc);
    return d ? d->material_count : 0;
}
int32_t eng_gltf_node_count(uint64_t doc) {
    EngGltfDoc* d = eng_gltf_find(doc);
    return d ? d->node_count : 0;
}
int32_t eng_gltf_scene_count(uint64_t doc) {
    EngGltfDoc* d = eng_gltf_find(doc);
    return d ? d->scene_count : 0;
}
int32_t eng_gltf_skin_count(uint64_t doc) {
    EngGltfDoc* d = eng_gltf_find(doc);
    return d ? d->skin_count : 0;
}
int32_t eng_gltf_anim_count(uint64_t doc) {
    EngGltfDoc* d = eng_gltf_find(doc);
    return d ? d->anim_count : 0;
}
int32_t eng_gltf_image_count(uint64_t doc) {
    EngGltfDoc* d = eng_gltf_find(doc);
    return d ? d->image_count : 0;
}

// --- names / URIs ----------------------------------------------------------------

int64_t eng_gltf_mesh_name(uint64_t doc, int32_t mesh, EngU8Slice out) {
    EngGltfDoc* d = eng_gltf_find(doc);
    if (!d || mesh < 0 || mesh >= d->mesh_count) {
        eng__set_last_error("invalid mesh index");
        return 0;
    }
    return eng_gltf_copy_str(d->mesh_names[mesh], out);
}
int64_t eng_gltf_material_name(uint64_t doc, int32_t mat, EngU8Slice out) {
    EngGltfDoc* d = eng_gltf_find(doc);
    if (!d || mat < 0 || mat >= d->material_count) {
        eng__set_last_error("invalid material index");
        return 0;
    }
    return eng_gltf_copy_str(d->mat_names[mat], out);
}
int64_t eng_gltf_node_name(uint64_t doc, int32_t node, EngU8Slice out) {
    EngGltfDoc* d = eng_gltf_find(doc);
    if (!d || node < 0 || node >= d->node_count) {
        eng__set_last_error("invalid node index");
        return 0;
    }
    return eng_gltf_copy_str(d->node_names[node], out);
}
int64_t eng_gltf_skin_name(uint64_t doc, int32_t skin, EngU8Slice out) {
    EngGltfDoc* d = eng_gltf_find(doc);
    if (!d || skin < 0 || skin >= d->skin_count) {
        eng__set_last_error("invalid skin index");
        return 0;
    }
    return eng_gltf_copy_str(d->skin_names[skin], out);
}
int64_t eng_gltf_anim_name(uint64_t doc, int32_t anim, EngU8Slice out) {
    EngGltfDoc* d = eng_gltf_find(doc);
    if (!d || anim < 0 || anim >= d->anim_count) {
        eng__set_last_error("invalid anim index");
        return 0;
    }
    return eng_gltf_copy_str(d->anim_names[anim], out);
}
int64_t eng_gltf_image_uri(uint64_t doc, int32_t image, EngU8Slice out) {
    EngGltfDoc* d = eng_gltf_find(doc);
    if (!d || image < 0 || image >= d->image_count) {
        eng__set_last_error("invalid image index");
        return 0;
    }
    // Embedded images (bufferView, no URI) copy 0 bytes — not an error.
    return eng_gltf_copy_str(d->images[image].uri, out);
}

// --- meshes / primitives ------------------------------------------------------------

static const EngGltfPrim* eng_gltf_find_prim(EngGltfDoc* d, int32_t mesh,
                                             int32_t prim) {
    if (!d || mesh < 0 || mesh >= d->mesh_count) return NULL;
    const EngGltfMesh* m = &d->meshes[mesh];
    if (prim < 0 || prim >= m->prim_count) return NULL;
    return &d->prims[m->prim_start + prim];
}

int64_t eng_gltf_prim_vert_count(uint64_t doc, int32_t mesh, int32_t prim) {
    const EngGltfPrim* p = eng_gltf_find_prim(eng_gltf_find(doc), mesh, prim);
    return p ? p->vert_count : 0;
}
int64_t eng_gltf_prim_index_count(uint64_t doc, int32_t mesh, int32_t prim) {
    const EngGltfPrim* p = eng_gltf_find_prim(eng_gltf_find(doc), mesh, prim);
    return p ? p->index_count : 0;
}
int32_t eng_gltf_prim_material(uint64_t doc, int32_t mesh, int32_t prim) {
    const EngGltfPrim* p = eng_gltf_find_prim(eng_gltf_find(doc), mesh, prim);
    return p ? p->material : -1;
}

int64_t eng_gltf_prim_indices(uint64_t doc, int32_t mesh, int32_t prim,
                              EngU32Slice out) {
    const EngGltfPrim* p = eng_gltf_find_prim(eng_gltf_find(doc), mesh, prim);
    if (!p) {
        eng__set_last_error("invalid mesh/prim index");
        return 0;
    }
    return eng_gltf_copy(out.data, p->indices, p->index_count,
                         sizeof(uint32_t), out.len);
}

int32_t eng_gltf_prim_attr_count(uint64_t doc, int32_t mesh, int32_t prim) {
    const EngGltfPrim* p = eng_gltf_find_prim(eng_gltf_find(doc), mesh, prim);
    return p ? p->attr_count : 0;
}
int32_t eng_gltf_prim_attr_semantic(uint64_t doc, int32_t mesh, int32_t prim,
                                    int32_t attr) {
    const EngGltfPrim* p = eng_gltf_find_prim(eng_gltf_find(doc), mesh, prim);
    if (!p || attr < 0 || attr >= p->attr_count) return -1;
    return p->attr_sem[attr];
}
int32_t eng_gltf_prim_attr_components(uint64_t doc, int32_t mesh,
                                      int32_t prim, int32_t attr) {
    const EngGltfPrim* p = eng_gltf_find_prim(eng_gltf_find(doc), mesh, prim);
    if (!p || attr < 0 || attr >= p->attr_count) return -1;
    return p->attr_comp[attr];
}
int64_t eng_gltf_prim_attr_floats(uint64_t doc, int32_t mesh, int32_t prim,
                                  int32_t attr) {
    const EngGltfPrim* p = eng_gltf_find_prim(eng_gltf_find(doc), mesh, prim);
    if (!p || attr < 0 || attr >= p->attr_count) return 0;
    return p->attr_n[attr];
}
int64_t eng_gltf_prim_attr_data(uint64_t doc, int32_t mesh, int32_t prim,
                                int32_t attr, EngF32SliceMut out) {
    const EngGltfPrim* p = eng_gltf_find_prim(eng_gltf_find(doc), mesh, prim);
    if (!p || attr < 0 || attr >= p->attr_count) {
        eng__set_last_error("invalid prim/attr index");
        return 0;
    }
    return eng_gltf_copy(out.data, p->attr_data + p->attr_off[attr],
                         p->attr_n[attr], sizeof(float), out.len);
}

// --- materials ----------------------------------------------------------------------

int64_t eng_gltf_material_pbr(uint64_t doc, int32_t mat, EngF32SliceMut out) {
    EngGltfDoc* d = eng_gltf_find(doc);
    if (!d || mat < 0 || mat >= d->material_count) {
        eng__set_last_error("invalid material index");
        return 0;
    }
    return eng_gltf_copy(out.data, d->mats[mat].pbr, 9, sizeof(float),
                         out.len);
}

int32_t eng_gltf_material_alpha_mode(uint64_t doc, int32_t mat) {
    EngGltfDoc* d = eng_gltf_find(doc);
    if (!d || mat < 0 || mat >= d->material_count) return 0;
    return d->mats[mat].alpha_mode;
}

int32_t eng_gltf_material_tex_count(uint64_t doc, int32_t mat) {
    EngGltfDoc* d = eng_gltf_find(doc);
    if (!d || mat < 0 || mat >= d->material_count) return 0;
    return d->mats[mat].tex_count;
}
int64_t eng_gltf_material_tex(uint64_t doc, int32_t mat, int32_t i) {
    EngGltfDoc* d = eng_gltf_find(doc);
    if (!d || mat < 0 || mat >= d->material_count) return -1;
    const EngGltfMat* fm = &d->mats[mat];
    if (i < 0 || i >= fm->tex_count) return -1;
    return d->mat_tex[fm->tex_start + i];
}

// --- node tree ------------------------------------------------------------------------

int32_t eng_gltf_node_parent(uint64_t doc, int32_t node) {
    EngGltfDoc* d = eng_gltf_find(doc);
    if (!d || node < 0 || node >= d->node_count) return -1;
    return d->nodes[node].parent;
}
int32_t eng_gltf_node_child_count(uint64_t doc, int32_t node) {
    EngGltfDoc* d = eng_gltf_find(doc);
    if (!d || node < 0 || node >= d->node_count) return 0;
    return d->nodes[node].child_count;
}
int32_t eng_gltf_node_child(uint64_t doc, int32_t node, int32_t i) {
    EngGltfDoc* d = eng_gltf_find(doc);
    if (!d || node < 0 || node >= d->node_count) return -1;
    const EngGltfNode* n = &d->nodes[node];
    if (i < 0 || i >= n->child_count) return -1;
    return d->node_child_idx[n->child_start + i];
}
int32_t eng_gltf_node_mesh(uint64_t doc, int32_t node) {
    EngGltfDoc* d = eng_gltf_find(doc);
    if (!d || node < 0 || node >= d->node_count) return -1;
    return d->nodes[node].mesh;
}
int32_t eng_gltf_node_skin(uint64_t doc, int32_t node) {
    EngGltfDoc* d = eng_gltf_find(doc);
    if (!d || node < 0 || node >= d->node_count) return -1;
    return d->nodes[node].skin;
}
int64_t eng_gltf_node_transform(uint64_t doc, int32_t node,
                                EngF32SliceMut out) {
    EngGltfDoc* d = eng_gltf_find(doc);
    if (!d || node < 0 || node >= d->node_count) {
        eng__set_last_error("invalid node index");
        return 0;
    }
    return eng_gltf_copy(out.data, d->nodes[node].transform, 16,
                         sizeof(float), out.len);
}

int32_t eng_gltf_scene_root_count(uint64_t doc, int32_t scene) {
    EngGltfDoc* d = eng_gltf_find(doc);
    if (!d || scene < 0 || scene >= d->scene_count) return 0;
    return d->scenes[scene].root_count;
}
int32_t eng_gltf_scene_root(uint64_t doc, int32_t scene, int32_t i) {
    EngGltfDoc* d = eng_gltf_find(doc);
    if (!d || scene < 0 || scene >= d->scene_count) return -1;
    const EngGltfScene* s = &d->scenes[scene];
    if (i < 0 || i >= s->root_count) return -1;
    return d->node_child_idx[s->root_start + i];
}

// --- skins ------------------------------------------------------------------------------

int32_t eng_gltf_skin_joint_count(uint64_t doc, int32_t skin) {
    EngGltfDoc* d = eng_gltf_find(doc);
    if (!d || skin < 0 || skin >= d->skin_count) return 0;
    return d->skins[skin].joint_count;
}
int32_t eng_gltf_skin_joint(uint64_t doc, int32_t skin, int32_t i) {
    EngGltfDoc* d = eng_gltf_find(doc);
    if (!d || skin < 0 || skin >= d->skin_count) return -1;
    const EngGltfSkin* s = &d->skins[skin];
    if (i < 0 || i >= s->joint_count) return -1;
    return d->skin_joint_idx[s->joint_start + i];
}
int64_t eng_gltf_skin_ibm(uint64_t doc, int32_t skin, int32_t joint,
                          EngF32SliceMut out) {
    EngGltfDoc* d = eng_gltf_find(doc);
    if (!d || skin < 0 || skin >= d->skin_count) {
        eng__set_last_error("invalid skin index");
        return 0;
    }
    const EngGltfSkin* s = &d->skins[skin];
    if (joint < 0 || joint >= s->joint_count) {
        eng__set_last_error("invalid joint index");
        return 0;
    }
    return eng_gltf_copy(out.data, d->ibm_pool + s->ibm_start +
                         (int64_t)joint * 16, 16, sizeof(float), out.len);
}

// --- animations ---------------------------------------------------------------------------

int32_t eng_gltf_anim_chan_count(uint64_t doc, int32_t anim) {
    EngGltfDoc* d = eng_gltf_find(doc);
    if (!d || anim < 0 || anim >= d->anim_count) return 0;
    return d->anims[anim].chan_count;
}
static const EngGltfChan* eng_gltf_find_chan(EngGltfDoc* d, int32_t anim,
                                             int32_t chan) {
    if (!d || anim < 0 || anim >= d->anim_count) return NULL;
    const EngGltfAnim* a = &d->anims[anim];
    if (chan < 0 || chan >= a->chan_count) return NULL;
    return &d->chans[a->chan_start + chan];
}
int32_t eng_gltf_anim_chan_node(uint64_t doc, int32_t anim, int32_t chan) {
    const EngGltfChan* c = eng_gltf_find_chan(eng_gltf_find(doc), anim, chan);
    return c ? c->node : -1;
}
int32_t eng_gltf_anim_chan_path(uint64_t doc, int32_t anim, int32_t chan) {
    const EngGltfChan* c = eng_gltf_find_chan(eng_gltf_find(doc), anim, chan);
    return c ? c->path : -1;
}
int32_t eng_gltf_anim_chan_interp(uint64_t doc, int32_t anim, int32_t chan) {
    const EngGltfChan* c = eng_gltf_find_chan(eng_gltf_find(doc), anim, chan);
    return c ? c->interp : -1;
}
int64_t eng_gltf_anim_keys(uint64_t doc, int32_t anim, int32_t chan) {
    const EngGltfChan* c = eng_gltf_find_chan(eng_gltf_find(doc), anim, chan);
    return c ? c->keys : 0;
}
int64_t eng_gltf_anim_values_count(uint64_t doc, int32_t anim, int32_t chan) {
    const EngGltfChan* c = eng_gltf_find_chan(eng_gltf_find(doc), anim, chan);
    return c ? c->values_n : 0;
}
int64_t eng_gltf_anim_times(uint64_t doc, int32_t anim, int32_t chan,
                            EngF32SliceMut out) {
    const EngGltfChan* c = eng_gltf_find_chan(eng_gltf_find(doc), anim, chan);
    if (!c) {
        eng__set_last_error("invalid anim/chan index");
        return 0;
    }
    EngGltfDoc* d = eng_gltf_find(doc);
    return eng_gltf_copy(out.data, d->anim_pool + c->times_start, c->keys,
                         sizeof(float), out.len);
}
int64_t eng_gltf_anim_values(uint64_t doc, int32_t anim, int32_t chan,
                             EngF32SliceMut out) {
    const EngGltfChan* c = eng_gltf_find_chan(eng_gltf_find(doc), anim, chan);
    if (!c) {
        eng__set_last_error("invalid anim/chan index");
        return 0;
    }
    EngGltfDoc* d = eng_gltf_find(doc);
    return eng_gltf_copy(out.data, d->anim_pool + c->values_start,
                         c->values_n, sizeof(float), out.len);
}
