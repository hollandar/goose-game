// eng_gltf.h — glTF 2.0 import shim (M1-T3, PLAN.md; R-ASSET-1).
//
// The model half of the assets shim: vendored cgltf (third_party/cgltf,
// MIT, pinned commit — see ADR-03) parses .glb/.gltf into flat C
// descriptors that Goose copies out through { data, len } slices
// (eng_types.h). Everything is flattened at load time — node tree
// (parent/child indices, no pointer chasing; DESIGN §11's "iterative
// walk"), primitive attribute/index arrays, material PBR factors +
// texture slots, skin joints + inverse bind matrices, animation
// channel times/values — and cgltf's own memory is freed before the
// call returns, so a doc handle owns plain engine allocations.
//
// Malformed input never crashes: cgltf_parse + an engine-side
// pre-validation (bufferView bounds, sparse-accessor overflow caps —
// the CVE-2026-32845 class cgltf itself does not check; ADR-03) +
// cgltf_validate turn every bad file into handle 0 + eng_last_error.
// The ctest fuzz leg (test/fixtures/gltf/corrupt/, 10 mutated files)
// is the regression gate under ASan.
//
// Compressed primitives (KHR_draco_mesh_compression,
// KHR_meshopt_compression) are REJECTED at load: no decoder is vendored
// (ADR-03; v1.1 revisit).
//
// Conventions as everywhere (DESIGN.md §6): eng_ prefix, 1-based u64
// table handles (0 = failure + eng_last_error), flat C types at the
// boundary. Query bounds violations report 0/-1/empty (and set
// eng_last_error where a copy was expected).
#ifndef ENG_GLTF_H
#define ENG_GLTF_H

#include "eng_types.h"
#include <stdint.h>

// --- semantic / code constants ------------------------------------------------

// Attribute semantics (eng_gltf_prim_attr_semantic). TEXCOORD_i maps to
// 3+i, COLOR_i to 100+i, JOINTS_i to 150+i, WEIGHTS_i to 200+i (i < 48
// each — no collisions); anything cgltf could not map (custom attrs,
// out-of-range indices) reports -1. The shim still exposes count and
// data for those; Goose ignores semantics it does not know.
#define ENG_GLTF_ATTR_POSITION  0
#define ENG_GLTF_ATTR_NORMAL    1
#define ENG_GLTF_ATTR_TANGENT   2
// #define ENG_GLTF_ATTR_TEXCOORD(i) (3 + (i))  etc. — documented, not
// used in C.

// Animation channel target paths (eng_gltf_anim_chan_path).
#define ENG_GLTF_PATH_TRANSLATION 0
#define ENG_GLTF_PATH_ROTATION    1
#define ENG_GLTF_PATH_SCALE       2
#define ENG_GLTF_PATH_WEIGHTS     3

// Animation interpolation (eng_gltf_anim_chan_interp).
#define ENG_GLTF_INTERP_LINEAR      0
#define ENG_GLTF_INTERP_STEP        1
#define ENG_GLTF_INTERP_CUBICSPLINE 2

// Material texture slots. eng_gltf_material_tex packs one into an i64:
// (slot << 32) | image index.
#define ENG_GLTF_TEX_BASE_COLOR     0
#define ENG_GLTF_TEX_METALLIC_ROUGH 1
#define ENG_GLTF_TEX_NORMAL         2
#define ENG_GLTF_TEX_OCCLUSION      3
#define ENG_GLTF_TEX_EMISSIVE       4

// --- doc lifecycle -------------------------------------------------------------

// Load a .glb or .gltf file. For .gltf, external buffers (and data:
// URIs) resolve relative to the file's own directory. Returns a 1-based
// handle; 0 = failure (unreadable / bad container / invalid JSON /
// invalid glTF / unsupported extension) with eng_last_error set.
uint64_t eng_gltf_load(EngStr path);

// Same from memory — self-contained files only (.glb, or .gltf with
// data:-URI buffers); a .gltf referencing a sibling file fails with
// eng_last_error (no directory to resolve against).
uint64_t eng_gltf_load_mem(EngStr data);

// Destroy a doc (double-destroy / invalid handle: safe no-op).
void eng_gltf_destroy(uint64_t doc);

// Live doc slots in use (diagnostic: editor asset browser, registry
// unload tests — M1-T4).
int32_t eng_gltf_live_count(void);

// --- counts ---------------------------------------------------------------------

int32_t eng_gltf_mesh_count(uint64_t doc);
int32_t eng_gltf_prim_count(uint64_t doc, int32_t mesh);
int32_t eng_gltf_material_count(uint64_t doc);
int32_t eng_gltf_node_count(uint64_t doc);
int32_t eng_gltf_scene_count(uint64_t doc);
int32_t eng_gltf_skin_count(uint64_t doc);
int32_t eng_gltf_anim_count(uint64_t doc);
int32_t eng_gltf_image_count(uint64_t doc);

// --- names / URIs ----------------------------------------------------------------

// Copy a name/URI into `out` (at most out.len bytes; returns the number
// copied — 0 for an unnamed element or a failure). Embedded images
// (bufferView, no URI) copy 0 bytes.
int64_t eng_gltf_mesh_name(uint64_t doc, int32_t mesh, EngU8Slice out);
int64_t eng_gltf_material_name(uint64_t doc, int32_t mat, EngU8Slice out);
int64_t eng_gltf_node_name(uint64_t doc, int32_t node, EngU8Slice out);
int64_t eng_gltf_skin_name(uint64_t doc, int32_t skin, EngU8Slice out);
int64_t eng_gltf_anim_name(uint64_t doc, int32_t anim, EngU8Slice out);
int64_t eng_gltf_image_uri(uint64_t doc, int32_t image, EngU8Slice out);

// --- meshes / primitives ------------------------------------------------------------

// Vertex count (the POSITION accessor's count; 0 when the primitive has
// no POSITION) and index count (0 = no indices / non-indexed).
int64_t eng_gltf_prim_vert_count(uint64_t doc, int32_t mesh, int32_t prim);
int64_t eng_gltf_prim_index_count(uint64_t doc, int32_t mesh, int32_t prim);
// Material index, -1 = none / invalid.
int32_t eng_gltf_prim_material(uint64_t doc, int32_t mesh, int32_t prim);

// Copy the primitive's indices as u32 (at most out.len elements; returns
// the count copied). Invalid: 0 + eng_last_error.
int64_t eng_gltf_prim_indices(uint64_t doc, int32_t mesh, int32_t prim,
                              EngU32Slice out);

// Attributes: semantic codes above; data is vert_count * components
// floats, dense (stride/normalization/sparse resolved at load).
int32_t eng_gltf_prim_attr_count(uint64_t doc, int32_t mesh, int32_t prim);
int32_t eng_gltf_prim_attr_semantic(uint64_t doc, int32_t mesh, int32_t prim,
                                    int32_t attr);
int32_t eng_gltf_prim_attr_components(uint64_t doc, int32_t mesh,
                                      int32_t prim, int32_t attr);
// Float count of one attribute (components * accessor count).
int64_t eng_gltf_prim_attr_floats(uint64_t doc, int32_t mesh, int32_t prim,
                                  int32_t attr);
int64_t eng_gltf_prim_attr_data(uint64_t doc, int32_t mesh, int32_t prim,
                                int32_t attr, EngF32SliceMut out);

// --- materials ----------------------------------------------------------------------

// PBR metallic-roughness factors: 9 floats —
// [0..3] baseColorFactor, [4] metallicFactor, [5] roughnessFactor,
// [6..8] emissiveFactor. (A material without pbrMetallicRoughness
// reports the glTF defaults: base (1,1,1,1), metallic 1, roughness 1,
// emissive 0.) Invalid: 0 + eng_last_error.
int64_t eng_gltf_material_pbr(uint64_t doc, int32_t mat, EngF32SliceMut out);

// glTF alphaMode: 0 = OPAQUE (also for an invalid index), 1 = MASK,
// 2 = BLEND.
int32_t eng_gltf_material_alpha_mode(uint64_t doc, int32_t mat);

// Texture slots: count, then packed (slot << 32) | image index entries
// (-1 = invalid). See the ENG_GLTF_TEX_* codes.
int32_t eng_gltf_material_tex_count(uint64_t doc, int32_t mat);
int64_t eng_gltf_material_tex(uint64_t doc, int32_t mat, int32_t i);

// --- node tree (flattened; walk with child_count/child) ------------------------------

int32_t eng_gltf_node_parent(uint64_t doc, int32_t node);   // -1 root/invalid
int32_t eng_gltf_node_child_count(uint64_t doc, int32_t node);
int32_t eng_gltf_node_child(uint64_t doc, int32_t node, int32_t i);
int32_t eng_gltf_node_mesh(uint64_t doc, int32_t node);     // -1 none
int32_t eng_gltf_node_skin(uint64_t doc, int32_t node);     // -1 none
// Local transform: 16 floats, column-major (same layout as cgltf's and
// the stdlib mat module). Invalid: 0 + eng_last_error.
int64_t eng_gltf_node_transform(uint64_t doc, int32_t node,
                                EngF32SliceMut out);

// Scene roots (a doc with no scenes reports 0 scenes).
int32_t eng_gltf_scene_root_count(uint64_t doc, int32_t scene);
int32_t eng_gltf_scene_root(uint64_t doc, int32_t scene, int32_t i);

// --- skins ------------------------------------------------------------------------------

int32_t eng_gltf_skin_joint_count(uint64_t doc, int32_t skin);
int32_t eng_gltf_skin_joint(uint64_t doc, int32_t skin, int32_t i); // node idx
// One joint's inverse bind matrix: 16 floats, column-major. A skin
// without inverseBindMatrices reports identities. Invalid: 0 + error.
int64_t eng_gltf_skin_ibm(uint64_t doc, int32_t skin, int32_t joint,
                          EngF32SliceMut out);

// --- animations ---------------------------------------------------------------------------

int32_t eng_gltf_anim_chan_count(uint64_t doc, int32_t anim);
int32_t eng_gltf_anim_chan_node(uint64_t doc, int32_t anim, int32_t chan);
int32_t eng_gltf_anim_chan_path(uint64_t doc, int32_t anim, int32_t chan);
int32_t eng_gltf_anim_chan_interp(uint64_t doc, int32_t anim, int32_t chan);
// Keyframe count, then the channel's times (keys floats) and values
// (the raw output accessor's floats: LINEAR translation/scale 3 and
// rotation 4 per key, weights n-targets per key; CUBICSPLINE carries
// in/value/out triples — 3x the per-key count. The consumer slices.)
// Invalid: 0/-1 + error.
int64_t eng_gltf_anim_keys(uint64_t doc, int32_t anim, int32_t chan);
// Raw output float count of a channel (what eng_gltf_anim_values copies).
int64_t eng_gltf_anim_values_count(uint64_t doc, int32_t anim, int32_t chan);
int64_t eng_gltf_anim_times(uint64_t doc, int32_t anim, int32_t chan,
                            EngF32SliceMut out);
int64_t eng_gltf_anim_values(uint64_t doc, int32_t anim, int32_t chan,
                             EngF32SliceMut out);

#endif // ENG_GLTF_H
