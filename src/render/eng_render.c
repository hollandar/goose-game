// eng_render.c — pipeline creation + frame pass recording (M0-T9).
//
// Thin render shim (DESIGN.md §6.1): PSOs from SPIR-V, render passes,
// framebuffers, and pass recording into the swapchain's frame command
// buffer (eng_vk owns its lifecycle: begin_frame resets + begins,
// end_frame ends + submits). SPIR-V arrives whole (embed_file-bundled on
// the Goose side, file-read on the native test side); uniform-block
// layouts come from the build-time reflection tables — nothing here
// parses shader sources (DESIGN.md §8.2).
//
// M0-T9 scope notes:
//   * One uniform buffer at set 0 / binding 0 is hardcoded (the triangle
//     pass's shape); uniform_size comes from the generated tables. The
//     M1+ pass system generalizes from the same reflection data.
//   * Render passes are present-ready (finalLayout PRESENT_SRC_KHR);
//     readback copies need their own barrier (test_render.c shows it).
//   * No vertex input state beyond an empty one (SV_VertexID passes);
//     dynamic viewport/scissor; depth state (test + write, LESS) when
//     the render pass has a depth_format (issue #1 P1), none otherwise.
//
// Issue #1 (PBR review) remediation, M1-T7-R:
//   * Uniform buffers + descriptor sets are per-frames-in-flight (the
//     swapchain's frame slot via eng_vk_raw_frame_slot): a frame's CPU-
//     side uniform writes and descriptor updates never touch the sets
//     another in-flight frame is still using; eng_vk's begin_frame waits
//     the slot's fence before reselecting it, which is the reuse gate.
//   * Uniform slices are padded to minUniformBufferOffsetAlignment
//     (raw size strides are invalid on devices requiring more).
//   * Framebuffers own their depth attachment when the render pass has
//     one; begin_pass clears depth to 1.0 alongside the color clear.
//
// Main-thread only (engine.build sidecar), like every shim here.

// MSVC: the ENG_DBG_* getenv gates below trip C4996 (getenv ->
// _dupenv_s) under /W4 /WX; this TU opts out of the CRT deprecation
// warnings (the gates are debug-only and stay).
#if defined(_MSC_VER) && !defined(_CRT_SECURE_NO_WARNINGS)
#define _CRT_SECURE_NO_WARNINGS
#endif

#include "eng_render.h"

#include "eng_vk.h" // error codes (ENG_ERR_NO_VULKAN/... — the no-loader stubs below use them)
#include "eng_vk_raw.h"

#include <errno.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>


#ifdef ENGINE_HAS_VULKAN
#include <vulkan/vulkan.h>
#endif

int32_t eng_render_imgui_draw_rects(uint64_t swapchain, uint64_t pipeline,
                                    EngU8Slice verts, EngU8Slice indices,
                                    uint64_t texture, uint64_t sampler,
                                    EngI64Slice rects) {
    if (!rects.data || rects.len != 6) {
        eng__set_last_error("imgui draw: expected six clip and framebuffer values");
        return ENG_ERR_BAD_ARG;
    }
    const int64_t* r = rects.data;
    return eng_render_imgui_draw(swapchain, pipeline, verts, indices, texture, sampler,
                                 (int32_t)r[0], (int32_t)r[1], (int32_t)r[2],
                                 (int32_t)r[3], (int32_t)r[4], (int32_t)r[5]);
}

// --- tables (1-based handles; 0 = invalid) -----------------------------------

#define ENG_RENDER_MAX_RPS    8
#define ENG_RENDER_MAX_FBS    16
#define ENG_RENDER_MAX_PIPES  16
#define ENG_RENDER_MAX_RB     4
#define ENG_RENDER_MAX_TEX    128
#define ENG_RENDER_MAX_SAMPLERS 16
// M1-T5: per-primitive GPU meshes (vertex + index buffer pairs).
// M9-T9 (R-DEMO-6): 64 -> 512 — Sponza's base scene is 115 meshes /
// 405 primitives; the glTF walk uploads one GPU mesh per distinct
// (mesh, prim) pair (deduped across instances).
#define ENG_RENDER_MAX_MESHES 512
// M1-T2: staging ring for texture uploads (R-ASSET-3). Each slot owns a
// host-visible buffer + command buffer + fence; uploads rotate through
// the slots, so K textures can be in flight before any fence is waited.
#define ENG_RENDER_STAGING_SLOTS 4

typedef struct EngRenderPass {
    int32_t used;
#ifdef ENGINE_HAS_VULKAN
    VkRenderPass rp;
    VkDevice dev; // owning device (destroy ordering)
    int32_t color_format;
    int32_t depth_format;
    // M2-T5: the pass flavor — 0 present-ready (render_pass_create:
    // color ends PRESENT_SRC), 1 depth-only (create_depth), 2 offscreen
    // (create_offscreen: color ends SHADER_READ_ONLY, sampled by the
    // next pass). The framebuffer creators validate against it (the
    // attachment kinds must match the views they borrow).
    int32_t kind;
#endif
} EngRenderPass;

typedef struct EngRenderFramebuffer {
    int32_t used;
#ifdef ENGINE_HAS_VULKAN
    VkFramebuffer fb;
    VkImageView view; // attachment view: must outlive the framebuffer
    VkDevice dev;     // owning device (destroy ordering)
    VkRenderPass rp;
    // Depth attachment (issue #1 P1): owned by the framebuffer when the
    // render pass has a depth_format — image + memory + view, all torn
    // down with it. VK_NULL_HANDLE for color-only passes.
    VkImage depth_img;
    VkDeviceMemory depth_mem;
    VkImageView depth_view;
#endif
} EngRenderFramebuffer;

typedef struct EngRenderPipeline {
    int32_t used;
#ifdef ENGINE_HAS_VULKAN
    VkPipeline pipe;
    VkPipelineLayout layout;
    VkDescriptorSetLayout set_layout; // VK_NULL_HANDLE when uniform_size == 0
    VkDescriptorPool pool;
    // Per-frames-in-flight descriptor sets + uniform slices (issue #1
    // P1): the triangle pass uses one set per slot (bind_pipeline /
    // bind_uniform pick it via eng_vk_raw_frame_slot), the mesh pass one
    // set per (slot, draw). A slot's state is reused only after
    // eng_vk's begin_frame waited its fence.
    VkDescriptorSet sets[ENG_VK_FRAMES_IN_FLIGHT];
    VkBuffer uniform_buf;     // ENG_VK_FRAMES_IN_FLIGHT x uniform_slice
    VkDeviceMemory uniform_mem;
    void* uniform_mapped;     // persistent CPU mapping (uniform writes)
    int64_t uniform_size;     // payload bytes (shader block size)
    int64_t uniform_slice;    // per-slot stride, alignment-padded
    VkDevice dev;             // owning device (destroy order)

    // M1-T7 mesh pass (eng_render_pipeline_mesh): per-draw descriptor
    // sets over two uniform-buffer pools (material + frame slices at
    // the (slot, cursor) offset), fallback textures + sampler, push-
    // constant range, engine mesh vertex input.
    int32_t is_mesh;
    int32_t mat_binding;      // first uniform binding (per-draw material)
    int32_t frame_binding;    // second uniform binding (per-frame frame)
    int64_t mat_size, frame_size;   // payload bytes
    int64_t mat_slice, frame_slice; // per-draw strides, alignment-padded
    int32_t tex_bind[ENG_RENDER_MAX_BINDINGS]; // texture bindings, order
    int32_t tex_cube[ENG_RENDER_MAX_BINDINGS]; // parallel: 1 = cubemap slot
    int32_t samp_bind[ENG_RENDER_MAX_BINDINGS]; // sampler bindings, order
    int32_t n_tex, n_samp;
    int32_t normal_binding;   // flat-normal fallback's texture binding
    int64_t push_size;
    VkPushConstantRange push_range; // kept alive through layout create
    int32_t has_vertex_input;
    int32_t alpha_blend;      // decal state (eng_render_mesh_blend)
    // [frame slot][draw cursor]: ENG_VK_FRAMES_IN_FLIGHT x
    // ENG_RENDER_MAX_DRAW_SETS sets, one flat allocation.
    VkDescriptorSet dset[ENG_VK_FRAMES_IN_FLIGHT][ENG_RENDER_MAX_DRAW_SETS];
    VkBuffer mat_pool;        // SLOTS x MAX_DRAW_SETS x mat_slice, mapped
    VkDeviceMemory mat_pool_mem;
    void* mat_pool_map;
    VkBuffer frame_pool;      // SLOTS x MAX_DRAW_SETS x frame_slice, mapped
    VkDeviceMemory frame_pool_mem;
    void* frame_pool_map;
    // M2-T1 (R-REN-5): the storage-buffer path (the per-view light
    // list). At most one ENG_RENDER_BIND_STORAGE_BUFFER per mesh
    // pipeline; zero-sized when the spec has none (draw_mesh then
    // requires an empty `lights`). Same per-(slot, cursor) slicing as
    // mat/frame pools, but SSBO alignment (minStorageBufferOffsetAlignment).
    int32_t light_binding;    // -1 when the spec has no storage binding
    int64_t light_size;       // payload bytes (std430 block)
    int64_t light_slice;      // per-draw stride, alignment-padded
    VkBuffer light_pool;      // SLOTS x MAX_DRAW_SETS x light_slice, mapped
    VkDeviceMemory light_pool_mem;
    void* light_pool_map;
    int32_t cursor[ENG_VK_FRAMES_IN_FLIGHT]; // per-slot draw cursors
    int32_t reset_requested;  // pipeline_new_frame; applied by the next draw
    uint64_t drawn_swapchain; // the last draw's swapchain + frame index
    int64_t drawn_frame;
    // M2-T6 debug draws (eng_render_draw_mesh_ex modes 1/2): the mesh
    // pipeline's LINE_LIST twin — same layout + shader modules, input
    // assembly LINE_LIST instead of TRIANGLE_LIST. Created lazily on
    // the first debug draw (a pipeline that never draws in debug mode
    // never pays for it); the shader modules stay alive from
    // pipeline_mesh for the twin's sake and die with the pipeline.
    uint64_t rp;                    // the pipeline's render pass handle
    VkShaderModule vert_mod, frag_mod;
    char vert_entry[64];            // NUL-terminated (the twin's pName)
    char frag_entry[64];
    VkPipeline wire_pipe;           // 0 until the first debug draw
    VkImage fb_white, fb_flat;          // 1x1 fallback textures
    VkDeviceMemory fb_white_mem, fb_flat_mem;
    VkImageView fb_white_view, fb_flat_view;
    // M1-T10: 1x1 cubemap fallback for ENG_RENDER_BIND_TEXTURE_CUBE slots
    // (created only when the spec has cube bindings — black for the mesh
    // path = zero IBL radiance = the exact no-IBL identity; white for the
    // sky path = the same "blank canvas" as its 2D fallback).
    VkImage fb_cube;
    VkDeviceMemory fb_cube_mem;
    VkImageView fb_cube_view;
    VkSampler fb_sampler;                // default linear clamp sampler

    // M1-T9 sky pass (eng_render_pipeline_sky): one uniform buffer
    // (per-slot slices) + the per-slot descriptor sets in sets[] (one
    // sky draw per frame — no per-draw cursor). tex_bind/samp_bind and
    // the fb_white/fb_sampler fallbacks are shared with the mesh path.
    int32_t is_sky;
    int32_t sky_binding;                 // the uniform binding
    int64_t sky_size;                    // payload bytes
    int64_t sky_slice;                   // per-slot stride, alignment-padded
    VkBuffer sky_pool;                   // SLOTS x sky_slice, mapped
    VkDeviceMemory sky_pool_mem;
    void* sky_pool_map;
#endif
} EngRenderPipeline;

// M0-T11: readback target — a host-visible staging buffer the frame's
// command buffer copies a swapchain image into (golden screenshot). The
// mapping stays live from create to destroy; save_ppm reads it after the
// caller waited the swapchain idle.
typedef struct EngRenderReadback {
    int32_t used;
#ifdef ENGINE_HAS_VULKAN
    VkDevice dev;
    VkBuffer buf;
    VkDeviceMemory mem;
    void* mapped;          // persistent host mapping (save_ppm reads it)
    VkDeviceSize size;     // width*height*4 (every decodable format is 32 b/texel)
    int32_t width, height;
    uint32_t family;       // graphics queue family (readback barriers)
    VkFormat fmt;          // swapchain format (save_ppm/read decode per pixel)
#endif
} EngRenderReadback;

// M1-T2: GPU texture + the staging ring slot its upload runs on. The
// slot persists (buffer/mem/cb/fence created on first use, kept for the
// process); `pending` tracks the in-flight upload, `tex` the 1-based
// texture handle that owns it (wait/destroy look it up). M1-T5: meshes
// upload through the same ring (`mesh` owner field).
typedef struct EngRenderStaging {
    int32_t used;          // slot allocated (buffer exists)
    int32_t pending;       // upload submitted, fence not yet waited
    int64_t tex;           // owning texture handle (1-based), 0 = free
    int64_t mesh;          // owning mesh handle (1-based), 0 = free (M1-T5)
#ifdef ENGINE_HAS_VULKAN
    VkBuffer buf;
    VkDeviceMemory mem;
    void* mapped;          // persistent host mapping
    int64_t cap;           // mapped buffer capacity (bytes)
    VkCommandPool pool;
    VkCommandBuffer cb;
    VkFence fence;
#endif
} EngRenderStaging;

// M1-T2: texture record. `slot` is the staging slot the upload ran on
// (-1 before any upload — cannot happen: create always uploads).
typedef struct EngRenderTexture {
    int32_t used;
    int32_t pending;       // upload fence not yet waited
    int32_t slot;          // staging ring index
#ifdef ENGINE_HAS_VULKAN
    uint64_t device;       // eng_vk handle (memory-type + queue queries)
    VkDevice dev;
    VkImage img;
    VkImageView view;      // sampled-image view (M1-T7 descriptor writes)
    VkDeviceMemory mem;
    VkFormat format;
    int32_t width, height, mip_levels, srgb;
    int32_t is_cube;       // M1-T10: created via _create_cube (the draw
                           // paths validate BIND_TEXTURE_CUBE slots and
                           // reject a cube in a BIND_TEXTURE slot)
#endif
} EngRenderTexture;

typedef struct EngRenderSampler {
    int32_t used;
#ifdef ENGINE_HAS_VULKAN
    VkSampler s;
    VkDevice dev;
#endif
} EngRenderSampler;

// M1-T5: mesh record — one glTF primitive's vertex + index buffer pair.
// `slot` is the staging ring slot the upload ran on (create always
// uploads, so a fresh mesh always has one).
typedef struct EngRenderMesh {
    int32_t used;
    int32_t pending;       // upload fence not yet waited
    int32_t slot;          // staging ring index
    int64_t vert_count;
    int64_t index_count;
#ifdef ENGINE_HAS_VULKAN
    uint64_t device;       // eng_vk handle (memory-type + queue queries)
    VkDevice dev;
    VkBuffer vbo, ibo;
    VkDeviceMemory vbo_mem, ibo_mem;
    // M3-T2 GPU skinning (eng_render_mesh_create_skin): the optional
    // per-vertex skin-attribute buffer (vertex binding 1 of a
    // vertex_input == 2 pipeline: {joints:4, weights:4} f32,
    // ENG_RENDER_MESH_SKIN_FLOATS per vertex) + the 8 zero-filled
    // AABB-corner entries the debug draws index past vert_count (the
    // skinning vertex stage's zero-weight fallback passes those through
    // unskinned). VK_NULL_HANDLE when the mesh was created without
    // skin data.
    VkBuffer skin_vbo;
    VkDeviceMemory skin_mem;
    // M2-T6 debug geometry (eng_render_draw_mesh_ex): the wireframe
    // edge index buffer (every triangle expanded to its three edges —
    // LINE_LIST pairs) + the AABB box edge index buffer (12 segments
    // over the 8 corners mesh_create appends to the vertex buffer, at
    // indices vert_count..vert_count+7). wf_index_count = 3 per
    // complete triangle (a partial trailing triangle has no edges).
    VkBuffer wf_ibo, bnd_ibo;
    VkDeviceMemory wf_ibo_mem, bnd_ibo_mem;
    int64_t wf_index_count;
#endif
} EngRenderMesh;

static EngRenderPass        g_rp[ENG_RENDER_MAX_RPS];
static EngRenderFramebuffer g_fb[ENG_RENDER_MAX_FBS];
static EngRenderPipeline    g_pipe[ENG_RENDER_MAX_PIPES];
static EngRenderReadback    g_rb[ENG_RENDER_MAX_RB];
static EngRenderStaging     g_stage[ENG_RENDER_STAGING_SLOTS];
static EngRenderTexture     g_tex[ENG_RENDER_MAX_TEX];
static EngRenderSampler     g_samp[ENG_RENDER_MAX_SAMPLERS];
static EngRenderMesh        g_mesh[ENG_RENDER_MAX_MESHES];
// M1-T2: staging-ring round-robin cursor (next slot to hand out).
static int32_t g_stage_cursor = 0;

// M6-T1 (R-EDIT-14, ADR-09): the ImGui overlay pipeline record — its
// own table (the mesh/triangle pipeline record's uniform-slice shape
// does not fit: this pipeline's per-slot state is texture+sampler
// descriptor sets + vertex/index buffers). Per-frames-in-flight
// throughout (issue #1 P1's pattern): eng_vk's begin_frame fence-gates
// slot reuse, so a frame's CPU-side writes (buffer memcpy + descriptor
// update) never touch an in-flight frame's state — no staging ring, no
// per-frame fence wait. The buffers are host-visible coherent (the
// uniform buffers' memory selection).
//
// M6-T3: one frame records many imgui draw commands (menu bar, panels,
// the viewport image, ...) — each with its own vertices, indices and
// texture. Three pieces of per-slot state make that work, all reset on
// the first draw of each frame that selects the slot (the epoch check
// in eng_render_imgui_draw compares eng_vk's frame counter):
//   * Append cursors (used_v/used_i): each command's payload is
//     appended at the slot buffer's cursor and its draw recorded with
//     that offset (vkCmdDrawIndexed's firstIndex/vertexOffset). (The
//     M6-T1 shape — one memcpy at offset 0 per command — left every
//     draw of a multi-command frame executing with the last command's
//     vertices.)
//   * Retired-buffer history (vhist/ihist): a mid-frame grow recreates
//     the slot's buffer, but the frame's earlier draws still reference
//     the old pair — grow retires it into the history instead of
//     destroying it; the history is swept at the slot's next frame
//     reset (begin_frame fence-waited the slot's previous frame, so
//     nothing references a swept entry).
//   * Texture-set cache (tcache): every distinct (texture, sampler)
//     pair of the frame gets its own descriptor set from the enlarged
//     pool, so commands with different textures no longer overwrite
//     each other's binding (vkUpdateDescriptorSets is host-side
//     immediate — one set per slot meant the frame's last write won
//     for every draw). Commands sharing a texture share the set (same
//     content). Per-slot for the buffers' reason: an in-flight frame's
//     sets must not be rewritten by the next frame's draws.
#define ENG_IMGUI_MAX_TEX 64 // distinct (texture, sampler) sets per slot
#define ENG_IMGUI_HIST 16    // retired-buffer depth (grows per frame)

#ifdef ENGINE_HAS_VULKAN
typedef struct {
    VkBuffer buf;
    VkDeviceMemory mem;
    void* map; // kept for the unmap on retire/sweep
} EngRenderImguiBuf;

typedef struct {
    uint64_t tex;  // engine texture handle
    uint64_t samp; // engine sampler handle
    int32_t set;   // index into the slot's set array
} EngRenderImguiTexRef;
#endif

typedef struct EngRenderImguiPipe {
    int32_t used;
#ifdef ENGINE_HAS_VULKAN
    VkPipeline pipe;
    VkPipelineLayout layout;
    VkDescriptorSetLayout set_layout;
    VkDescriptorPool pool;
    VkDescriptorSet sets[ENG_VK_FRAMES_IN_FLIGHT][ENG_IMGUI_MAX_TEX];
    VkBuffer vbo[ENG_VK_FRAMES_IN_FLIGHT];
    VkBuffer ibo[ENG_VK_FRAMES_IN_FLIGHT];
    VkDeviceMemory vbo_mem[ENG_VK_FRAMES_IN_FLIGHT];
    VkDeviceMemory ibo_mem[ENG_VK_FRAMES_IN_FLIGHT];
    void* vbo_map[ENG_VK_FRAMES_IN_FLIGHT];  // persistent CPU mappings
    void* ibo_map[ENG_VK_FRAMES_IN_FLIGHT];
    int64_t vbo_cap[ENG_VK_FRAMES_IN_FLIGHT]; // mapped capacity (bytes)
    int64_t ibo_cap[ENG_VK_FRAMES_IN_FLIGHT];
    int64_t used_v[ENG_VK_FRAMES_IN_FLIGHT]; // vertex append cursor (bytes)
    int64_t used_i[ENG_VK_FRAMES_IN_FLIGHT]; // index append cursor (bytes)
    int64_t epoch[ENG_VK_FRAMES_IN_FLIGHT];  // frame counter at last reset
    EngRenderImguiTexRef tcache[ENG_VK_FRAMES_IN_FLIGHT][ENG_IMGUI_MAX_TEX];
    int32_t tcache_n[ENG_VK_FRAMES_IN_FLIGHT];
    EngRenderImguiBuf vhist[ENG_VK_FRAMES_IN_FLIGHT][ENG_IMGUI_HIST];
    EngRenderImguiBuf ihist[ENG_VK_FRAMES_IN_FLIGHT][ENG_IMGUI_HIST];
    int32_t vhist_n[ENG_VK_FRAMES_IN_FLIGHT];
    int32_t ihist_n[ENG_VK_FRAMES_IN_FLIGHT];
    uint64_t device; // eng_vk device handle (memory-type queries on grow)
    VkDevice dev;    // owning device (destroy ordering)
#endif
} EngRenderImguiPipe;

static EngRenderImguiPipe g_imgui_pipe[ENG_RENDER_MAX_IMGUI_PIPES];

// --- Swapchain pixel decode (real-GPU sign-off, M0-T11) -------------------------
//
// The swapchain format preference (eng_vk.c) does not always hand the
// readback an 8-bit surface: AMD's driver offers the preferred
// VK_FORMAT_A2B10G10R10_UNORM_PACK32 (fmt 64), which lavapipe/Intel never
// did — and vkCmdCopyImageToBuffer copies RAW texels, so save_ppm/read
// interpreting the staging as RGBA8 turned the (0.05,0.05,0.15) clear
// color into (51,204,144) green in golden.ppm. All three preference
// formats are 32 bits/texel (the staging buffer stays w*h*4); only the
// byte interpretation differs, so save_ppm/readback_read decode per pixel
// here. VkFormat values are spec-ABI-stable; the static asserts keep the
// numbers honest wherever vulkan.h is in the build.
#define ENG_RB_FMT_RGBA8       37u // VK_FORMAT_R8G8B8A8_UNORM
#define ENG_RB_FMT_BGRA8       44u // VK_FORMAT_B8G8R8A8_UNORM
#define ENG_RB_FMT_A2B10G10R10 64u // VK_FORMAT_A2B10G10R10_UNORM_PACK32

#ifdef ENGINE_HAS_VULKAN
_Static_assert(VK_FORMAT_R8G8B8A8_UNORM == ENG_RB_FMT_RGBA8,
               "VkFormat enum moved — update ENG_RB_FMT_RGBA8");
_Static_assert(VK_FORMAT_B8G8R8A8_UNORM == ENG_RB_FMT_BGRA8,
               "VkFormat enum moved — update ENG_RB_FMT_BGRA8");
_Static_assert(VK_FORMAT_A2B10G10R10_UNORM_PACK32 == ENG_RB_FMT_A2B10G10R10,
               "VkFormat enum moved — update ENG_RB_FMT_A2B10G10R10");
#endif

int eng_render_rb_fmt_supported(uint32_t fmt) {
    return fmt == ENG_RB_FMT_RGBA8 || fmt == ENG_RB_FMT_BGRA8 ||
           fmt == ENG_RB_FMT_A2B10G10R10;
}

void eng_render_decode_pixel(uint32_t fmt, const uint8_t src[4],
                             uint8_t out_rgba[4]) {
    switch (fmt) {
    case ENG_RB_FMT_BGRA8:
        out_rgba[0] = src[2];
        out_rgba[1] = src[1];
        out_rgba[2] = src[0];
        out_rgba[3] = src[3];
        break;
    case ENG_RB_FMT_A2B10G10R10: {
        // Packed little-endian (every Vulkan host in practice): R in
        // bits 0-9, G 10-19, B 20-29, A 30-31. 10-bit -> 8-bit is
        // round-to-nearest; the 2-bit alpha scales x85 (0/85/170/255).
        uint32_t v = (uint32_t)src[0] | ((uint32_t)src[1] << 8) |
                     ((uint32_t)src[2] << 16) | ((uint32_t)src[3] << 24);
        uint32_t r = v & 0x3FFu;
        uint32_t g = (v >> 10) & 0x3FFu;
        uint32_t b = (v >> 20) & 0x3FFu;
        out_rgba[0] = (uint8_t)((r * 255u + 511u) / 1023u);
        out_rgba[1] = (uint8_t)((g * 255u + 511u) / 1023u);
        out_rgba[2] = (uint8_t)((b * 255u + 511u) / 1023u);
        out_rgba[3] = (uint8_t)((v >> 30) * 85u);
        break;
    }
    default: // ENG_RB_FMT_RGBA8 — byte-identical pass-through (create
             // rejects anything outside the supported set)
        out_rgba[0] = src[0];
        out_rgba[1] = src[1];
        out_rgba[2] = src[2];
        out_rgba[3] = src[3];
        break;
    }
}

#ifndef ENGINE_HAS_VULKAN

#define ENG_RENDER_NO_VULKAN_RET(type, val) \
    eng__set_last_error("Vulkan loader not linked (no libvulkan found at " \
                        "configure time)"); \
    return (val);

uint64_t eng_render_render_pass_create(uint64_t device, int32_t color_format,
                                       int32_t depth_format) {
    (void)device; (void)color_format; (void)depth_format;
    ENG_RENDER_NO_VULKAN_RET(uint64_t, 0)
}
void eng_render_render_pass_destroy(uint64_t render_pass) { (void)render_pass; }
uint64_t eng_render_render_pass_create_depth(uint64_t device,
                                             int32_t depth_format) {
    (void)device; (void)depth_format;
    ENG_RENDER_NO_VULKAN_RET(uint64_t, 0)
}
uint64_t eng_render_render_pass_create_offscreen(uint64_t device,
                                                 int32_t color_format,
                                                 int32_t depth_format) {
    (void)device; (void)color_format; (void)depth_format;
    ENG_RENDER_NO_VULKAN_RET(uint64_t, 0)
}

uint64_t eng_render_pipeline_create(uint64_t device, uint64_t render_pass,
                                    EngStr vert_spv, EngStr frag_spv,
                                    int64_t uniform_size) {
    (void)device; (void)render_pass; (void)vert_spv; (void)frag_spv;
    (void)uniform_size;
    ENG_RENDER_NO_VULKAN_RET(uint64_t, 0)
}
void eng_render_pipeline_destroy(uint64_t pipeline) { (void)pipeline; }

uint64_t eng_render_framebuffer_create(uint64_t device, uint64_t render_pass,
                                       uint64_t swapchain, int32_t image_index,
                                       int32_t width, int32_t height) {
    (void)device; (void)render_pass; (void)swapchain; (void)image_index;
    (void)width; (void)height;
    ENG_RENDER_NO_VULKAN_RET(uint64_t, 0)
}
void eng_render_framebuffer_destroy(uint64_t framebuffer) { (void)framebuffer; }
uint64_t eng_render_framebuffer_create_depth(uint64_t device,
                                             uint64_t render_pass,
                                             uint64_t texture,
                                             int32_t width, int32_t height) {
    (void)device; (void)render_pass; (void)texture;
    (void)width; (void)height;
    ENG_RENDER_NO_VULKAN_RET(uint64_t, 0)
}
uint64_t eng_render_framebuffer_create_offscreen(uint64_t device,
                                                 uint64_t render_pass,
                                                 uint64_t color_texture,
                                                 uint64_t depth_texture,
                                                 int32_t width, int32_t height) {
    (void)device; (void)render_pass; (void)color_texture;
    (void)depth_texture; (void)width; (void)height;
    ENG_RENDER_NO_VULKAN_RET(uint64_t, 0)
}

int32_t eng_render_begin_pass(uint64_t swapchain, uint64_t render_pass,
                              uint64_t framebuffer, int32_t x, int32_t y,
                              uint32_t width, uint32_t height,
                              float clear_r, float clear_g, float clear_b,
                              float clear_a) {
    (void)swapchain; (void)render_pass; (void)framebuffer; (void)x; (void)y;
    (void)width; (void)height; (void)clear_r; (void)clear_g; (void)clear_b;
    (void)clear_a;
    ENG_RENDER_NO_VULKAN_RET(int32_t, ENG_ERR_NO_VULKAN)
}
int32_t eng_render_set_viewport_scissor(uint64_t swapchain, int32_t x,
                                        int32_t y, uint32_t width,
                                        uint32_t height) {
    (void)swapchain; (void)x; (void)y; (void)width; (void)height;
    ENG_RENDER_NO_VULKAN_RET(int32_t, ENG_ERR_NO_VULKAN)
}
int32_t eng_render_bind_pipeline(uint64_t swapchain, uint64_t pipeline) {
    (void)swapchain; (void)pipeline;
    ENG_RENDER_NO_VULKAN_RET(int32_t, ENG_ERR_NO_VULKAN)
}
int64_t eng_render_bind_uniform(uint64_t swapchain, uint64_t pipeline,
                                EngF32Slice data) {
    (void)swapchain; (void)pipeline; (void)data;
    eng__set_last_error("Vulkan loader not linked (no libvulkan found at "
                        "configure time)");
    return ENG_ERR_NO_VULKAN;
}
int32_t eng_render_draw(uint64_t swapchain, int32_t vertex_count) {
    (void)swapchain; (void)vertex_count;
    ENG_RENDER_NO_VULKAN_RET(int32_t, ENG_ERR_NO_VULKAN)
}
uint64_t eng_render_pipeline_mesh(uint64_t device, uint64_t render_pass,
                                  EngStr vert_spv, EngStr frag_spv,
                                  EngStr vert_entry, EngStr frag_entry,
                                  EngI64Slice bindings,
                                  int64_t push_size, int64_t vertex_input,
                                  int32_t normal_binding) {
    (void)device; (void)render_pass; (void)vert_spv; (void)frag_spv;
    (void)vert_entry; (void)frag_entry; (void)bindings;
    (void)push_size; (void)vertex_input; (void)normal_binding;
    ENG_RENDER_NO_VULKAN_RET(uint64_t, 0)
}
uint64_t eng_render_pipeline_mesh_blend(uint64_t device, uint64_t render_pass,
                                        EngStr vert_spv, EngStr frag_spv,
                                        EngStr vert_entry, EngStr frag_entry,
                                        EngI64Slice bindings,
                                        int64_t push_size,
                                        int64_t vertex_input,
                                        int32_t normal_binding) {
    return eng_render_pipeline_mesh(device, render_pass, vert_spv, frag_spv,
        vert_entry, frag_entry, bindings, push_size, vertex_input,
        normal_binding);
}
void eng_render_pipeline_new_frame(uint64_t pipeline) { (void)pipeline; }
int32_t eng_render_draw_mesh(uint64_t swapchain, uint64_t pipeline,
                             uint64_t mesh, EngF32Slice material,
                             EngF32Slice frame, EngU64Slice textures,
                             EngU64Slice samplers, EngF32Slice world,
                             EngF32Slice lights) {
    (void)swapchain; (void)pipeline; (void)mesh; (void)material; (void)frame;
    (void)textures; (void)samplers; (void)world; (void)lights;
    ENG_RENDER_NO_VULKAN_RET(int32_t, ENG_ERR_NO_VULKAN)
}
int32_t eng_render_draw_mesh_ex(uint64_t swapchain, uint64_t pipeline,
                                uint64_t mesh, int32_t mode,
                                EngF32Slice material, EngF32Slice frame,
                                EngU64Slice textures,
                                EngU64Slice samplers, EngF32Slice world,
                                EngF32Slice lights) {
    (void)swapchain; (void)pipeline; (void)mesh; (void)mode;
    (void)material; (void)frame; (void)textures; (void)samplers;
    (void)world; (void)lights;
    ENG_RENDER_NO_VULKAN_RET(int32_t, ENG_ERR_NO_VULKAN)
}
uint64_t eng_render_pipeline_sky(uint64_t device, uint64_t render_pass,
                                 EngStr vert_spv, EngStr frag_spv,
                                 EngStr vert_entry, EngStr frag_entry,
                                 EngI64Slice bindings) {
    (void)device; (void)render_pass; (void)vert_spv; (void)frag_spv;
    (void)vert_entry; (void)frag_entry; (void)bindings;
    ENG_RENDER_NO_VULKAN_RET(uint64_t, 0)
}
int32_t eng_render_draw_sky(uint64_t swapchain, uint64_t pipeline,
                            EngF32Slice frame, EngU64Slice textures,
                            EngU64Slice samplers) {
    (void)swapchain; (void)pipeline; (void)frame;
    (void)textures; (void)samplers;
    ENG_RENDER_NO_VULKAN_RET(int32_t, ENG_ERR_NO_VULKAN)
}
int32_t eng_render_end_pass(uint64_t swapchain) {
    (void)swapchain;
    ENG_RENDER_NO_VULKAN_RET(int32_t, ENG_ERR_NO_VULKAN)
}
uint64_t eng_render_readback_create(uint64_t device, uint64_t swapchain,
                                    int32_t width, int32_t height) {
    (void)device; (void)swapchain; (void)width; (void)height;
    ENG_RENDER_NO_VULKAN_RET(uint64_t, 0)
}
int32_t eng_render_readback_record(uint64_t readback, uint64_t swapchain,
                                   int32_t image_index) {
    (void)readback; (void)swapchain; (void)image_index;
    ENG_RENDER_NO_VULKAN_RET(int32_t, ENG_ERR_NO_VULKAN)
}
int32_t eng_render_readback_save_ppm(uint64_t readback, EngStr path) {
    (void)readback; (void)path;
    ENG_RENDER_NO_VULKAN_RET(int32_t, ENG_ERR_NO_VULKAN)
}
int32_t eng_render_readback_read(uint64_t readback, EngU8Slice out) {
    (void)readback; (void)out;
    ENG_RENDER_NO_VULKAN_RET(int32_t, ENG_ERR_NO_VULKAN)
}
void eng_render_readback_destroy(uint64_t readback) { (void)readback; }

uint64_t eng_render_texture_create(uint64_t device, int32_t width,
                                   int32_t height, int32_t srgb,
                                   int32_t mip_levels, EngU8Slice chain) {
    (void)device; (void)width; (void)height; (void)srgb; (void)mip_levels;
    (void)chain;
    ENG_RENDER_NO_VULKAN_RET(uint64_t, 0)
}
uint64_t eng_render_texture_create_cube(uint64_t device, int32_t size,
                                        int32_t srgb, int32_t mip_levels,
                                        EngU8Slice chain) {
    (void)device; (void)size; (void)srgb; (void)mip_levels; (void)chain;
    ENG_RENDER_NO_VULKAN_RET(uint64_t, 0)
}
uint64_t eng_render_texture_create_depth(uint64_t device, int32_t width,
                                         int32_t height) {
    (void)device; (void)width; (void)height;
    ENG_RENDER_NO_VULKAN_RET(uint64_t, 0)
}
uint64_t eng_render_texture_create_color(uint64_t device, int32_t width,
                                         int32_t height, int32_t format) {
    (void)device; (void)width; (void)height; (void)format;
    ENG_RENDER_NO_VULKAN_RET(uint64_t, 0)
}
int32_t eng_render_barrier_depth_read(uint64_t swapchain, uint64_t texture) {
    (void)swapchain; (void)texture;
    ENG_RENDER_NO_VULKAN_RET(int32_t, ENG_ERR_NO_VULKAN)
}
int32_t eng_render_barrier_color_read(uint64_t swapchain, uint64_t texture) {
    (void)swapchain; (void)texture;
    ENG_RENDER_NO_VULKAN_RET(int32_t, ENG_ERR_NO_VULKAN)
}
int32_t eng_render_texture_wait(uint64_t texture) {
    (void)texture;
    ENG_RENDER_NO_VULKAN_RET(int32_t, ENG_ERR_NO_VULKAN)
}
int32_t eng_render_texture_fence_done(uint64_t texture) {
    (void)texture;
    return 0;
}
int32_t eng_render_texture_readback(uint64_t texture, int32_t level,
                                    EngU8Slice out) {
    (void)texture; (void)level; (void)out;
    ENG_RENDER_NO_VULKAN_RET(int32_t, ENG_ERR_NO_VULKAN)
}
void eng_render_texture_destroy(uint64_t texture) { (void)texture; }
int32_t eng_render_texture_live_count(void) {
    int32_t n = 0;
    for (int i = 0; i < ENG_RENDER_MAX_TEX; i++) {
        if (g_tex[i].used) n++;
    }
    return n;
}

uint64_t eng_render_mesh_create(uint64_t device, EngF32Slice verts,
                                int64_t vert_count, EngU32Slice indices,
                                int64_t index_count) {
    (void)device; (void)verts; (void)vert_count; (void)indices;
    (void)index_count;
    ENG_RENDER_NO_VULKAN_RET(uint64_t, 0)
}
uint64_t eng_render_mesh_create_skin(uint64_t device, EngF32Slice verts,
                                     int64_t vert_count,
                                     EngU32Slice indices,
                                     int64_t index_count,
                                     EngF32Slice skin) {
    (void)device; (void)verts; (void)vert_count; (void)indices;
    (void)index_count; (void)skin;
    ENG_RENDER_NO_VULKAN_RET(uint64_t, 0)
}
int32_t eng_render_mesh_wait(uint64_t mesh) {
    (void)mesh;
    ENG_RENDER_NO_VULKAN_RET(int32_t, ENG_ERR_NO_VULKAN)
}
int32_t eng_render_mesh_fence_done(uint64_t mesh) {
    (void)mesh;
    return 0;
}
int32_t eng_render_mesh_readback(uint64_t mesh, EngF32SliceMut verts,
                                 EngU32Slice indices) {
    (void)mesh; (void)verts; (void)indices;
    ENG_RENDER_NO_VULKAN_RET(int32_t, ENG_ERR_NO_VULKAN)
}
void eng_render_mesh_destroy(uint64_t mesh) { (void)mesh; }
int32_t eng_render_mesh_live_count(void) {
    int32_t n = 0;
    for (int i = 0; i < ENG_RENDER_MAX_MESHES; i++) {
        if (g_mesh[i].used) n++;
    }
    return n;
}

uint64_t eng_render_sampler_create(uint64_t device, int32_t min_filter,
                                   int32_t mag_filter, int32_t wrap_u,
                                   int32_t wrap_v, int32_t aniso) {
    (void)device; (void)min_filter; (void)mag_filter; (void)wrap_u;
    (void)wrap_v; (void)aniso;
    ENG_RENDER_NO_VULKAN_RET(uint64_t, 0)
}
int32_t eng_render_sampler_aniso_max(uint64_t device) {
    (void)device;
    return 0;
}
void eng_render_sampler_destroy(uint64_t sampler) { (void)sampler; }
void eng_render_staging_destroy(uint64_t device) { (void)device; }

// M2-T6: the stats counters never move without Vulkan (no draws are
// ever recorded on the no-loader path).
void eng_render_stats_reset(void) {}
void eng_render_stats_get(EngRenderStats* out) {
    if (out) {
        out->draw_calls = 0;
        out->triangles = 0;
        out->vertices = 0;
    }
}

// M7-T2: the memory counters never move without Vulkan (no device
// memory is ever allocated on the no-loader path).
void eng_render_memory_stats(EngRenderMemoryStats* out) {
    if (out) {
        out->bytes = 0;
        out->allocations = 0;
    }
}

// M6-T1: the ImGui overlay pass needs Vulkan (its buffers + descriptor
// sets are GPU objects); the no-loader path refuses like every other
// create/draw here.
uint64_t eng_render_imgui_pipeline_create(uint64_t device,
                                          uint64_t render_pass,
                                          EngStr vert_spv, EngStr frag_spv) {
    (void)device; (void)render_pass; (void)vert_spv; (void)frag_spv;
    ENG_RENDER_NO_VULKAN_RET(uint64_t, 0)
}
void eng_render_imgui_pipeline_destroy(uint64_t pipeline) { (void)pipeline; }
int32_t eng_render_imgui_draw(uint64_t swapchain, uint64_t pipeline,
                              EngU8Slice verts, EngU8Slice indices,
                              uint64_t texture, uint64_t sampler,
                              int32_t clip_x, int32_t clip_y,
                              int32_t clip_w, int32_t clip_h,
                              int32_t vp_w, int32_t vp_h) {
    (void)swapchain; (void)pipeline; (void)verts; (void)indices;
    (void)texture; (void)sampler; (void)clip_x; (void)clip_y;
    (void)clip_w; (void)clip_h; (void)vp_w; (void)vp_h;
    ENG_RENDER_NO_VULKAN_RET(int32_t, ENG_ERR_BAD_ARG)
}

#else // ENGINE_HAS_VULKAN

// --- helpers ------------------------------------------------------------------

static const char* eng_render_result_str(VkResult r) {
    switch (r) {
        case VK_SUCCESS: return "VK_SUCCESS";
        case VK_NOT_READY: return "VK_NOT_READY";
        case VK_TIMEOUT: return "VK_TIMEOUT";
        case VK_EVENT_SET: return "VK_EVENT_SET";
        case VK_EVENT_RESET: return "VK_EVENT_RESET";
        case VK_INCOMPLETE: return "VK_INCOMPLETE";
        case VK_ERROR_OUT_OF_HOST_MEMORY: return "VK_ERROR_OUT_OF_HOST_MEMORY";
        case VK_ERROR_OUT_OF_DEVICE_MEMORY: return "VK_ERROR_OUT_OF_DEVICE_MEMORY";
        case VK_ERROR_INITIALIZATION_FAILED: return "VK_ERROR_INITIALIZATION_FAILED";
        case VK_ERROR_DEVICE_LOST: return "VK_ERROR_DEVICE_LOST";
        case VK_ERROR_MEMORY_MAP_FAILED: return "VK_ERROR_MEMORY_MAP_FAILED";
        case VK_ERROR_LAYER_NOT_PRESENT: return "VK_ERROR_LAYER_NOT_PRESENT";
        case VK_ERROR_EXTENSION_NOT_PRESENT: return "VK_ERROR_EXTENSION_NOT_PRESENT";
        case VK_ERROR_FEATURE_NOT_PRESENT: return "VK_ERROR_FEATURE_NOT_PRESENT";
        case VK_ERROR_INCOMPATIBLE_DRIVER: return "VK_ERROR_INCOMPATIBLE_DRIVER";
        case VK_ERROR_TOO_MANY_OBJECTS: return "VK_ERROR_TOO_MANY_OBJECTS";
        case VK_ERROR_FORMAT_NOT_SUPPORTED: return "VK_ERROR_FORMAT_NOT_SUPPORTED";
        case VK_ERROR_FRAGMENTED_POOL: return "VK_ERROR_FRAGMENTED_POOL";
        case VK_ERROR_UNKNOWN: return "VK_ERROR_UNKNOWN";
        case VK_ERROR_VALIDATION_FAILED_EXT: return "VK_ERROR_VALIDATION_FAILED_EXT";
        case VK_ERROR_INVALID_EXTERNAL_HANDLE: return "VK_ERROR_INVALID_EXTERNAL_HANDLE";
        case VK_ERROR_INVALID_OPAQUE_CAPTURE_ADDRESS: return "VK_ERROR_INVALID_OPAQUE_CAPTURE_ADDRESS";
        default: break;
    }
    // Unknown code (extension results, negatives): include the number so
    // the message is actionable. Main-thread-only shim: static buffer OK.
    static char buf[32];
    snprintf(buf, sizeof(buf), "VkResult(%d)", (int)r);
    return buf;
}

static EngRenderPass* eng_render_find_rp(uint64_t handle) {
    if (handle == 0 || handle > ENG_RENDER_MAX_RPS) return NULL;
    EngRenderPass* p = &g_rp[handle - 1];
    return p->used ? p : NULL;
}

static EngRenderFramebuffer* eng_render_find_fb(uint64_t handle) {
    if (handle == 0 || handle > ENG_RENDER_MAX_FBS) return NULL;
    EngRenderFramebuffer* p = &g_fb[handle - 1];
    return p->used ? p : NULL;
}

static EngRenderPipeline* eng_render_find_pipe(uint64_t handle) {
    if (handle == 0 || handle > ENG_RENDER_MAX_PIPES) return NULL;
    EngRenderPipeline* p = &g_pipe[handle - 1];
    return p->used ? p : NULL;
}

static EngRenderReadback* eng_render_find_rb(uint64_t handle) {
    if (handle == 0 || handle > ENG_RENDER_MAX_RB) return NULL;
    EngRenderReadback* r = &g_rb[handle - 1];
    return r->used ? r : NULL;
}

static EngRenderTexture* eng_render_find_tex(uint64_t handle) {
    if (handle == 0 || handle > ENG_RENDER_MAX_TEX) return NULL;
    EngRenderTexture* t = &g_tex[handle - 1];
    return t->used ? t : NULL;
}

static EngRenderMesh* eng_render_find_mesh(uint64_t handle) {
    if (handle == 0 || handle > ENG_RENDER_MAX_MESHES) return NULL;
    EngRenderMesh* m = &g_mesh[handle - 1];
    return m->used ? m : NULL;
}

static EngRenderSampler* eng_render_find_samp(uint64_t handle) {
    if (handle == 0 || handle > ENG_RENDER_MAX_SAMPLERS) return NULL;
    EngRenderSampler* s = &g_samp[handle - 1];
    return s->used ? s : NULL;
}

// The frame command buffer eng_vk began for this swapchain, or NULL with
// an error set (caller is outside begin_frame/end_frame, or bad handle).
static VkCommandBuffer eng_render_frame_cb(uint64_t swapchain,
                                           const char** why) {
    VkCommandBuffer cb = eng_vk_raw_frame_cb(swapchain);
    if (!cb) {
        *why = "no frame command buffer (call between begin_frame/end_frame, "
               "with a valid swapchain)";
        return NULL;
    }
    return cb;
}

// --- render pass ---------------------------------------------------------------

uint64_t eng_render_render_pass_create(uint64_t device, int32_t color_format,
                                       int32_t depth_format) {
    VkDevice dev = eng_vk_raw_device(device);
    if (!dev) {
        eng__set_last_error("invalid device handle");
        return 0;
    }
    int slot = -1;
    for (int i = 0; i < ENG_RENDER_MAX_RPS; i++) {
        if (!g_rp[i].used) { slot = i; break; }
    }
    if (slot < 0) {
        eng__set_last_error("render pass table full (ENG_RENDER_MAX_RPS)");
        return 0;
    }

    VkAttachmentDescription atts[2];
    uint32_t att_count = 0;
    memset(atts, 0, sizeof(atts));
    // Color: cleared every pass, stored, present-ready at the end.
    atts[att_count].format = (VkFormat)color_format;
    atts[att_count].samples = VK_SAMPLE_COUNT_1_BIT;
    atts[att_count].loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR;
    atts[att_count].storeOp = VK_ATTACHMENT_STORE_OP_STORE;
    atts[att_count].stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
    atts[att_count].stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;
    atts[att_count].initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
    atts[att_count].finalLayout = VK_IMAGE_LAYOUT_PRESENT_SRC_KHR;
    att_count++;
    if (depth_format != 0) {
        atts[att_count].format = (VkFormat)depth_format;
        atts[att_count].samples = VK_SAMPLE_COUNT_1_BIT;
        atts[att_count].loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR;
        atts[att_count].storeOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;
        atts[att_count].stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
        atts[att_count].stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;
        atts[att_count].initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
        atts[att_count].finalLayout = VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL;
        att_count++;
    }

    VkSubpassDescription sub = {0};
    sub.pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS;
    VkAttachmentReference color_ref = {0};
    color_ref.attachment = 0;
    color_ref.layout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
    sub.colorAttachmentCount = 1;
    sub.pColorAttachments = &color_ref;
    VkAttachmentReference depth_ref = {0};
    if (depth_format != 0) {
        depth_ref.attachment = 1;
        depth_ref.layout = VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL;
        sub.pDepthStencilAttachment = &depth_ref;
    }

    VkRenderPassCreateInfo rpci;
    memset(&rpci, 0, sizeof(rpci));
    rpci.sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO;
    rpci.attachmentCount = att_count;
    rpci.pAttachments = atts;
    rpci.subpassCount = 1;
    rpci.pSubpasses = &sub;
    VkRenderPass rp = VK_NULL_HANDLE;
    VkResult r = vkCreateRenderPass(dev, &rpci, NULL, &rp);
    if (r != VK_SUCCESS) {
        char msg[128];
        snprintf(msg, sizeof(msg), "vkCreateRenderPass: %s",
                 eng_render_result_str(r));
        eng__set_last_error(msg);
        return 0;
    }

    EngRenderPass* p = &g_rp[slot];
    memset(p, 0, sizeof(*p));
    p->used = 1;
    p->rp = rp;
    p->dev = dev;
    p->color_format = color_format;
    p->depth_format = depth_format;
    p->kind = 0; // present-ready
    return (uint64_t)(slot + 1);
}

void eng_render_render_pass_destroy(uint64_t render_pass) {
    EngRenderPass* p = eng_render_find_rp(render_pass);
    if (!p) return; // invalid/double-destroy: safe no-op
    vkDestroyRenderPass(p->dev, p->rp, NULL);
    memset(p, 0, sizeof(*p));
}

// M2-T3a (R-REN-6): the depth-only shadow pass. No color attachment —
// the single depth attachment is cleared every pass (loadOp CLEAR, 1.0)
// and left SHADER_READ_ONLY at the end (finalLayout), the layout the
// PBR SHADOWS variants sample it in (eng_render_draw_mesh writes the
// descriptor with the same layout). The shadow-map texture that backs
// the pass's framebuffer is created by eng_render_texture_create_depth.
uint64_t eng_render_render_pass_create_depth(uint64_t device,
                                             int32_t depth_format) {
    VkDevice dev = eng_vk_raw_device(device);
    if (!dev) {
        eng__set_last_error("invalid device handle");
        return 0;
    }
    int slot = -1;
    for (int i = 0; i < ENG_RENDER_MAX_RPS; i++) {
        if (!g_rp[i].used) { slot = i; break; }
    }
    if (slot < 0) {
        eng__set_last_error("render pass table full (ENG_RENDER_MAX_RPS)");
        return 0;
    }

    VkAttachmentDescription att;
    memset(&att, 0, sizeof(att));
    att.format = (VkFormat)depth_format;
    att.samples = VK_SAMPLE_COUNT_1_BIT;
    att.loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR;
    att.storeOp = VK_ATTACHMENT_STORE_OP_STORE;
    att.stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
    att.stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;
    att.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
    att.finalLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;

    VkSubpassDescription sub;
    memset(&sub, 0, sizeof(sub));
    sub.pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS;
    VkAttachmentReference depth_ref;
    memset(&depth_ref, 0, sizeof(depth_ref));
    depth_ref.attachment = 0;
    depth_ref.layout = VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL;
    sub.pDepthStencilAttachment = &depth_ref;

    VkRenderPassCreateInfo rpci;
    memset(&rpci, 0, sizeof(rpci));
    rpci.sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO;
    rpci.attachmentCount = 1;
    rpci.pAttachments = &att;
    rpci.subpassCount = 1;
    rpci.pSubpasses = &sub;
    VkRenderPass rp = VK_NULL_HANDLE;
    VkResult r = vkCreateRenderPass(dev, &rpci, NULL, &rp);
    if (r != VK_SUCCESS) {
        char msg[128];
        snprintf(msg, sizeof(msg), "vkCreateRenderPass (depth-only): %s",
                 eng_render_result_str(r));
        eng__set_last_error(msg);
        return 0;
    }

    EngRenderPass* p = &g_rp[slot];
    memset(p, 0, sizeof(*p));
    p->used = 1;
    p->rp = rp;
    p->dev = dev;
    p->color_format = 0; // none — eng_render_begin_pass keys off this
    p->depth_format = depth_format;
    p->kind = 1; // depth-only
    return (uint64_t)(slot + 1);
}

// M2-T5 (R-REN-7): the HDR post chain's offscreen pass — color
// attachment (color_format) + optional depth, both cleared every pass,
// the color one ending SHADER_READ_ONLY_OPTIMAL (finalLayout): the next
// pass SAMPLES the target (the tonemap pass reads the scene's HDR
// color), which PRESENT_SRC would not allow. The scene target backs
// with a texture_create_color RGBA16F + a texture_create_depth D32 via
// framebuffer_create_offscreen; the LDR target is color-only.
uint64_t eng_render_render_pass_create_offscreen(uint64_t device,
                                                 int32_t color_format,
                                                 int32_t depth_format) {
    VkDevice dev = eng_vk_raw_device(device);
    if (!dev) {
        eng__set_last_error("invalid device handle");
        return 0;
    }
    int slot = -1;
    for (int i = 0; i < ENG_RENDER_MAX_RPS; i++) {
        if (!g_rp[i].used) { slot = i; break; }
    }
    if (slot < 0) {
        eng__set_last_error("render pass table full (ENG_RENDER_MAX_RPS)");
        return 0;
    }

    VkAttachmentDescription atts[2];
    uint32_t att_count = 0;
    memset(atts, 0, sizeof(atts));
    // Color: cleared every pass, stored, SHADER_READ_ONLY at the end
    // (the post chain samples it — barrier_color_read covers the
    // write -> read visibility).
    atts[att_count].format = (VkFormat)color_format;
    atts[att_count].samples = VK_SAMPLE_COUNT_1_BIT;
    atts[att_count].loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR;
    atts[att_count].storeOp = VK_ATTACHMENT_STORE_OP_STORE;
    atts[att_count].stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
    atts[att_count].stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;
    atts[att_count].initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
    atts[att_count].finalLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    att_count++;
    if (depth_format != 0) {
        // Depth: same recipe as render_pass_create's (never sampled by
        // the post chain — DONT_CARE store, attachment-optimal end).
        atts[att_count].format = (VkFormat)depth_format;
        atts[att_count].samples = VK_SAMPLE_COUNT_1_BIT;
        atts[att_count].loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR;
        atts[att_count].storeOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;
        atts[att_count].stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
        atts[att_count].stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;
        atts[att_count].initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
        atts[att_count].finalLayout =
            VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL;
        att_count++;
    }

    VkSubpassDescription sub = {0};
    sub.pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS;
    VkAttachmentReference color_ref = {0};
    color_ref.attachment = 0;
    color_ref.layout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
    sub.colorAttachmentCount = 1;
    sub.pColorAttachments = &color_ref;
    VkAttachmentReference depth_ref = {0};
    if (depth_format != 0) {
        depth_ref.attachment = 1;
        depth_ref.layout = VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL;
        sub.pDepthStencilAttachment = &depth_ref;
    }

    VkRenderPassCreateInfo rpci;
    memset(&rpci, 0, sizeof(rpci));
    rpci.sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO;
    rpci.attachmentCount = att_count;
    rpci.pAttachments = atts;
    rpci.subpassCount = 1;
    rpci.pSubpasses = &sub;
    VkRenderPass rp = VK_NULL_HANDLE;
    VkResult r = vkCreateRenderPass(dev, &rpci, NULL, &rp);
    if (r != VK_SUCCESS) {
        char msg[128];
        snprintf(msg, sizeof(msg), "vkCreateRenderPass (offscreen): %s",
                 eng_render_result_str(r));
        eng__set_last_error(msg);
        return 0;
    }

    EngRenderPass* p = &g_rp[slot];
    memset(p, 0, sizeof(*p));
    p->used = 1;
    p->rp = rp;
    p->dev = dev;
    p->color_format = color_format;
    p->depth_format = depth_format;
    p->kind = 2; // offscreen
    return (uint64_t)(slot + 1);
}

// --- framebuffer ----------------------------------------------------------------

// Aspect mask a framebuffer depth view needs for `format`: the depth-
// stencil combos carry both aspects, pure-depth formats depth only (a
// mismatched mask is a validation error). The engine picks its depth
// formats, so the handful that exist is enough.
static VkImageAspectFlags eng_render_depth_aspects(int32_t format) {
    switch (format) {
        case 129: // VK_FORMAT_D24_UNORM_S8_UINT
        case 130: // VK_FORMAT_D32_SFLOAT_S8_UINT
            return VK_IMAGE_ASPECT_DEPTH_BIT | VK_IMAGE_ASPECT_STENCIL_BIT;
        default:
            return VK_IMAGE_ASPECT_DEPTH_BIT;
    }
}

// M7-T2 (R-NF-2): the device-memory accounting counters — every
// successful vkAllocateMemory in the Vulkan section adds its
// allocationSize here (the two central helpers + the direct
// image/depth sites); the public reader is eng_render_memory_stats.
// Monotonic by design (vkFreeMemory is not hooked — see eng_render.h's
// note); recording is single-threaded, so flat globals are the honest
// scope (the same argument as g_stats).
static int64_t g_mem_bytes = 0;
static int64_t g_mem_allocations = 0;

// private: account one successful allocation (size in bytes).
static void eng_render_mem_track(int64_t size) {
    g_mem_bytes += size;
    g_mem_allocations += 1;
}

uint64_t eng_render_framebuffer_create(uint64_t device, uint64_t render_pass,
                                       uint64_t swapchain, int32_t image_index,
                                       int32_t width, int32_t height) {
    VkDevice dev = eng_vk_raw_device(device);
    EngRenderPass* rp = eng_render_find_rp(render_pass);
    if (!dev || !rp) {
        eng__set_last_error("invalid device or render pass handle");
        return 0;
    }
    // M2-T5: the swapchain-image views this creates carry the pass's
    // color format — only meaningful for a present-ready pass (the
    // offscreen/depth flavors attach texture views instead).
    if (rp->kind != 0) {
        eng__set_last_error("framebuffer_create needs a present-ready "
                            "render pass (eng_render_render_pass_create)");
        return 0;
    }
    VkImage image = eng_vk_raw_image(swapchain, image_index);
    if (image == VK_NULL_HANDLE) {
        eng__set_last_error("invalid swapchain/image index");
        return 0;
    }
    if (width <= 0 || height <= 0) {
        eng__set_last_error("framebuffer extent must be positive");
        return 0;
    }
    int slot = -1;
    for (int i = 0; i < ENG_RENDER_MAX_FBS; i++) {
        if (!g_fb[i].used) { slot = i; break; }
    }
    if (slot < 0) {
        eng__set_last_error("framebuffer table full (ENG_RENDER_MAX_FBS)");
        return 0;
    }

    VkImageView view;
    {
        VkImageViewCreateInfo vi;
        memset(&vi, 0, sizeof(vi));
        vi.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO;
        vi.image = (VkImage)image;
        vi.viewType = VK_IMAGE_VIEW_TYPE_2D;
        vi.format = (VkFormat)rp->color_format;
        vi.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
        vi.subresourceRange.baseMipLevel = 0;
        vi.subresourceRange.levelCount = 1;
        vi.subresourceRange.baseArrayLayer = 0;
        vi.subresourceRange.layerCount = 1;
        VkResult r = vkCreateImageView(dev, &vi, NULL, &view);
        if (r != VK_SUCCESS) {
            char msg[128];
            snprintf(msg, sizeof(msg), "vkCreateImageView: %s",
                     eng_render_result_str(r));
            eng__set_last_error(msg);
            return 0;
        }
    }

    // Depth attachment (issue #1 P1): when the render pass declares one,
    // the framebuffer owns a depth image + view for it. Per-framebuffer
    // (one per swapchain image), device-local-preferred memory, torn
    // down with the framebuffer. Color-only passes skip all of it.
    VkImage depth_img = VK_NULL_HANDLE;
    VkDeviceMemory depth_mem = VK_NULL_HANDLE;
    VkImageView depth_view = VK_NULL_HANDLE;
    VkImageView fb_views[2];
    fb_views[0] = view;
    uint32_t fb_att_count = 1;
    if (rp->depth_format != 0) {
        VkImageCreateInfo ii;
        memset(&ii, 0, sizeof(ii));
        ii.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO;
        ii.imageType = VK_IMAGE_TYPE_2D;
        ii.extent = (VkExtent3D){ (uint32_t)width, (uint32_t)height, 1 };
        ii.mipLevels = 1;
        ii.arrayLayers = 1;
        ii.format = (VkFormat)rp->depth_format;
        ii.tiling = VK_IMAGE_TILING_OPTIMAL;
        ii.usage = VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT;
        ii.samples = VK_SAMPLE_COUNT_1_BIT;
        ii.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
        ii.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
        VkResult r = vkCreateImage(dev, &ii, NULL, &depth_img);
        if (r != VK_SUCCESS) {
            vkDestroyImageView(dev, view, NULL);
            char msg[128];
            snprintf(msg, sizeof(msg), "vkCreateImage (depth): %s",
                      eng_render_result_str(r));
            eng__set_last_error(msg);
            return 0;
        }
        VkPhysicalDevice pd = eng_vk_raw_physical(device);
        VkPhysicalDeviceMemoryProperties mp;
        vkGetPhysicalDeviceMemoryProperties(pd, &mp);
        VkMemoryRequirements req;
        vkGetImageMemoryRequirements(dev, depth_img, &req);
        uint32_t chosen = UINT32_MAX;
        for (uint32_t i = 0; i < mp.memoryTypeCount; i++) {
            if ((req.memoryTypeBits & (1u << i)) == 0) continue;
            if (mp.memoryTypes[i].propertyFlags
                    & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) {
                chosen = i;
                break;
            }
        }
        if (chosen == UINT32_MAX) {
            for (uint32_t i = 0; i < mp.memoryTypeCount; i++) {
                if ((req.memoryTypeBits & (1u << i)) == 0) continue;
                if (mp.memoryTypes[i].propertyFlags
                        & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT) {
                    chosen = i;
                    break;
                }
            }
        }
        if (chosen == UINT32_MAX) {
            vkDestroyImage(dev, depth_img, NULL);
            vkDestroyImageView(dev, view, NULL);
            eng__set_last_error("no memory type for the depth attachment");
            return 0;
        }
        VkMemoryAllocateInfo ai;
        memset(&ai, 0, sizeof(ai));
        ai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
        ai.allocationSize = req.size;
        ai.memoryTypeIndex = chosen;
        r = vkAllocateMemory(dev, &ai, NULL, &depth_mem);
        if (r != VK_SUCCESS) {
            vkDestroyImage(dev, depth_img, NULL);
            vkDestroyImageView(dev, view, NULL);
            char msg[128];
            snprintf(msg, sizeof(msg), "vkAllocateMemory (depth): %s",
                      eng_render_result_str(r));
            eng__set_last_error(msg);
            return 0;
        }
        eng_render_mem_track((int64_t)ai.allocationSize);
        r = vkBindImageMemory(dev, depth_img, depth_mem, 0);
        if (r != VK_SUCCESS) {
            vkFreeMemory(dev, depth_mem, NULL);
            vkDestroyImage(dev, depth_img, NULL);
            vkDestroyImageView(dev, view, NULL);
            char msg[128];
            snprintf(msg, sizeof(msg), "vkBindImageMemory (depth): %s",
                      eng_render_result_str(r));
            eng__set_last_error(msg);
            return 0;
        }
        VkImageViewCreateInfo vi;
        memset(&vi, 0, sizeof(vi));
        vi.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO;
        vi.image = depth_img;
        vi.viewType = VK_IMAGE_VIEW_TYPE_2D;
        vi.format = (VkFormat)rp->depth_format;
        vi.subresourceRange.aspectMask =
            eng_render_depth_aspects(rp->depth_format);
        vi.subresourceRange.baseMipLevel = 0;
        vi.subresourceRange.levelCount = 1;
        vi.subresourceRange.baseArrayLayer = 0;
        vi.subresourceRange.layerCount = 1;
        r = vkCreateImageView(dev, &vi, NULL, &depth_view);
        if (r != VK_SUCCESS) {
            vkFreeMemory(dev, depth_mem, NULL);
            vkDestroyImage(dev, depth_img, NULL);
            vkDestroyImageView(dev, view, NULL);
            char msg[128];
            snprintf(msg, sizeof(msg), "vkCreateImageView (depth): %s",
                      eng_render_result_str(r));
            eng__set_last_error(msg);
            return 0;
        }
        // Attachment order matches the render pass: color 0, depth 1.
        fb_views[1] = depth_view;
        fb_att_count = 2;
    }

    VkFramebuffer fb = VK_NULL_HANDLE;
    {
        VkFramebufferCreateInfo fi;
        memset(&fi, 0, sizeof(fi));
        fi.sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO;
        fi.renderPass = rp->rp;
        fi.attachmentCount = fb_att_count;
        fi.pAttachments = fb_views;
        fi.width = (uint32_t)width;
        fi.height = (uint32_t)height;
        fi.layers = 1;
        VkResult r = vkCreateFramebuffer(dev, &fi, NULL, &fb);
        if (r != VK_SUCCESS) {
            if (depth_view != VK_NULL_HANDLE) {
                vkDestroyImageView(dev, depth_view, NULL);
            }
            if (depth_mem != VK_NULL_HANDLE) vkFreeMemory(dev, depth_mem, NULL);
            if (depth_img != VK_NULL_HANDLE) vkDestroyImage(dev, depth_img, NULL);
            vkDestroyImageView(dev, view, NULL);
            char msg[128];
            snprintf(msg, sizeof(msg), "vkCreateFramebuffer: %s",
                     eng_render_result_str(r));
            eng__set_last_error(msg);
            return 0;
        }
    }

    // The views outlive nothing by themselves: a framebuffer stores the
    // raw attachment handles, so they must stay alive until the
    // framebuffer is destroyed (Vulkan does no reference counting). They
    // are stored in the slot and destroyed by eng_render_framebuffer_destroy.
    EngRenderFramebuffer* p = &g_fb[slot];
    memset(p, 0, sizeof(*p));
    p->used = 1;
    p->fb = fb;
    p->view = view;
    p->dev = dev;
    p->rp = rp->rp;
    p->depth_img = depth_img;
    p->depth_mem = depth_mem;
    p->depth_view = depth_view;
    return (uint64_t)(slot + 1);
}

void eng_render_framebuffer_destroy(uint64_t framebuffer) {
    EngRenderFramebuffer* p = eng_render_find_fb(framebuffer);
    if (!p) return; // invalid/double-destroy: safe no-op
    vkDestroyFramebuffer(p->dev, p->fb, NULL);
    // view dies with its framebuffer — except the depth-only framebuffers
    // (M2-T3a), whose attachment view belongs to the texture (NULL here).
    if (p->view != VK_NULL_HANDLE) {
        vkDestroyImageView(p->dev, p->view, NULL);
    }
    // Depth attachment (issue #1 P1): owned by the framebuffer.
    if (p->depth_view != VK_NULL_HANDLE) {
        vkDestroyImageView(p->dev, p->depth_view, NULL);
    }
    if (p->depth_mem != VK_NULL_HANDLE) vkFreeMemory(p->dev, p->depth_mem, NULL);
    if (p->depth_img != VK_NULL_HANDLE) vkDestroyImage(p->dev, p->depth_img, NULL);
    memset(p, 0, sizeof(*p));
}

// M2-T3a (R-REN-6): a framebuffer over a depth texture's own view — the
// shadow-map pass renders into an eng_render_texture_create_depth image
// instead of a swapchain image. The render pass must be a depth-only
// one (eng_render_render_pass_create_depth: no color attachment, one
// depth attachment). The framebuffer owns NOTHING here: the attachment
// view belongs to the texture (p->view stays NULL; the destroy above is
// a no-op for it), so the texture must outlive the framebuffer.
uint64_t eng_render_framebuffer_create_depth(uint64_t device,
                                             uint64_t render_pass,
                                             uint64_t texture,
                                             int32_t width, int32_t height) {
    VkDevice dev = eng_vk_raw_device(device);
    EngRenderPass* rp = eng_render_find_rp(render_pass);
    if (!dev || !rp) {
        eng__set_last_error("invalid device or render pass handle");
        return 0;
    }
    if (rp->color_format != 0 || rp->depth_format == 0) {
        eng__set_last_error("framebuffer_create_depth needs a depth-only "
                            "render pass (eng_render_render_pass_create_depth)");
        return 0;
    }
    if (width <= 0 || height <= 0) {
        eng__set_last_error("framebuffer extent must be positive");
        return 0;
    }
    EngRenderTexture* t = eng_render_find_tex(texture);
    if (!t) {
        eng__set_last_error("invalid texture handle");
        return 0;
    }
    if (t->is_cube) {
        eng__set_last_error("framebuffer_create_depth needs a 2D texture");
        return 0;
    }
    int slot = -1;
    for (int i = 0; i < ENG_RENDER_MAX_FBS; i++) {
        if (!g_fb[i].used) { slot = i; break; }
    }
    if (slot < 0) {
        eng__set_last_error("framebuffer table full (ENG_RENDER_MAX_FBS)");
        return 0;
    }

    VkFramebuffer fb = VK_NULL_HANDLE;
    VkImageView fb_views[1] = { t->view };
    {
        VkFramebufferCreateInfo fi;
        memset(&fi, 0, sizeof(fi));
        fi.sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO;
        fi.renderPass = rp->rp;
        fi.attachmentCount = 1;
        fi.pAttachments = fb_views;
        fi.width = (uint32_t)width;
        fi.height = (uint32_t)height;
        fi.layers = 1;
        VkResult r = vkCreateFramebuffer(dev, &fi, NULL, &fb);
        if (r != VK_SUCCESS) {
            char msg[128];
            snprintf(msg, sizeof(msg), "vkCreateFramebuffer (depth): %s",
                     eng_render_result_str(r));
            eng__set_last_error(msg);
            return 0;
        }
    }

    EngRenderFramebuffer* p = &g_fb[slot];
    memset(p, 0, sizeof(*p));
    p->used = 1;
    p->fb = fb;
    p->view = VK_NULL_HANDLE; // the texture owns its view (see above)
    p->dev = dev;
    p->rp = rp->rp;
    return (uint64_t)(slot + 1);
}

// M2-T5 (R-REN-7): a framebuffer over OFFSCREEN texture views — the
// post chain's scene target (RGBA16F color + D32 depth) or LDR target
// (color only). Same borrow-the-view contract as
// framebuffer_create_depth: the framebuffer owns NOTHING (p->view stays
// NULL), so the textures must outlive it. The render pass must be an
// offscreen one and the texture formats must match its attachments.
uint64_t eng_render_framebuffer_create_offscreen(uint64_t device,
                                                 uint64_t render_pass,
                                                 uint64_t color_texture,
                                                 uint64_t depth_texture,
                                                 int32_t width, int32_t height) {
    VkDevice dev = eng_vk_raw_device(device);
    EngRenderPass* rp = eng_render_find_rp(render_pass);
    if (!dev || !rp) {
        eng__set_last_error("invalid device or render pass handle");
        return 0;
    }
    if (rp->kind != 2) {
        eng__set_last_error("framebuffer_create_offscreen needs an "
                            "offscreen render pass "
                            "(eng_render_render_pass_create_offscreen)");
        return 0;
    }
    if (width <= 0 || height <= 0) {
        eng__set_last_error("framebuffer extent must be positive");
        return 0;
    }
    EngRenderTexture* ct = eng_render_find_tex(color_texture);
    if (!ct) {
        eng__set_last_error("invalid color texture handle");
        return 0;
    }
    if (ct->is_cube || ct->format != (VkFormat)rp->color_format) {
        eng__set_last_error("color texture is not a 2D target of the "
                            "render pass's color format "
                            "(eng_render_texture_create_color)");
        return 0;
    }
    EngRenderTexture* dt = NULL;
    if (rp->depth_format != 0) {
        if (depth_texture == 0) {
            eng__set_last_error("render pass has a depth attachment; "
                                "depth_texture is required");
            return 0;
        }
        dt = eng_render_find_tex(depth_texture);
        if (!dt) {
            eng__set_last_error("invalid depth texture handle");
            return 0;
        }
        if (dt->is_cube || dt->format != (VkFormat)rp->depth_format) {
            eng__set_last_error("depth texture is not a 2D target of the "
                                "render pass's depth format "
                                "(eng_render_texture_create_depth)");
            return 0;
        }
    } else if (depth_texture != 0) {
        eng__set_last_error("render pass has no depth attachment; "
                            "depth_texture must be 0");
        return 0;
    }
    int slot = -1;
    for (int i = 0; i < ENG_RENDER_MAX_FBS; i++) {
        if (!g_fb[i].used) { slot = i; break; }
    }
    if (slot < 0) {
        eng__set_last_error("framebuffer table full (ENG_RENDER_MAX_FBS)");
        return 0;
    }

    VkFramebuffer fb = VK_NULL_HANDLE;
    VkImageView fb_views[2];
    fb_views[0] = ct->view;
    uint32_t fb_att_count = 1;
    if (dt) {
        fb_views[1] = dt->view;
        fb_att_count = 2;
    }
    {
        VkFramebufferCreateInfo fi;
        memset(&fi, 0, sizeof(fi));
        fi.sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO;
        fi.renderPass = rp->rp;
        fi.attachmentCount = fb_att_count;
        fi.pAttachments = fb_views;
        fi.width = (uint32_t)width;
        fi.height = (uint32_t)height;
        fi.layers = 1;
        VkResult r = vkCreateFramebuffer(dev, &fi, NULL, &fb);
        if (r != VK_SUCCESS) {
            char msg[128];
            snprintf(msg, sizeof(msg), "vkCreateFramebuffer (offscreen): %s",
                     eng_render_result_str(r));
            eng__set_last_error(msg);
            return 0;
        }
    }

    EngRenderFramebuffer* p = &g_fb[slot];
    memset(p, 0, sizeof(*p));
    p->used = 1;
    p->fb = fb;
    p->view = VK_NULL_HANDLE; // the textures own their views (see above)
    p->dev = dev;
    p->rp = rp->rp;
    return (uint64_t)(slot + 1);
}

// Round `v` up to a multiple of `a` (a > 0).
static int64_t eng_render_align_up(int64_t v, int64_t a) {
    return (v + a - 1) / a * a;
}

// minUniformBufferOffsetAlignment of the device (issue #1 P1: uniform
// buffer slices are offset into their pool, and every offset must honor
// it — raw block-size strides are invalid where the limit is larger).
// Falls back to 16 (the smallest value the limit can take per spec) when
// the physical device is unreachable.
static int64_t eng_render_ubo_align(uint64_t device) {
    VkPhysicalDevice pd = eng_vk_raw_physical(device);
    if (pd == VK_NULL_HANDLE) return 16;
    VkPhysicalDeviceProperties props;
    memset(&props, 0, sizeof(props));
    vkGetPhysicalDeviceProperties(pd, &props);
    int64_t a = (int64_t)props.limits.minUniformBufferOffsetAlignment;
    return a > 0 ? a : 16;
}

// minStorageBufferOffsetAlignment of the device (M2-T1: the light-list
// pool slices are offset into their pool like the uniform pools, and
// every offset must honor the SSBO limit). Falls back to 16 when the
// physical device is unreachable.
static int64_t eng_render_ssbo_align(uint64_t device) {
    VkPhysicalDevice pd = eng_vk_raw_physical(device);
    if (pd == VK_NULL_HANDLE) return 16;
    VkPhysicalDeviceProperties props;
    memset(&props, 0, sizeof(props));
    vkGetPhysicalDeviceProperties(pd, &props);
    int64_t a = (int64_t)props.limits.minStorageBufferOffsetAlignment;
    return a > 0 ? a : 16;
}

// Allocate + bind + persistently map a host-visible buffer: host-visible
// (the uniform buffers are CPU-written every frame via eng_render_bind_uniform;
// the M0-T11 staging buffer is CPU-read after wait_idle), host-coherent
// when the device offers it. `device` is the eng_vk u64 handle (the raw
// surface exposes the physical device for memory-type queries).
// Returns VK_SUCCESS or a VkResult error.
static VkResult eng_render_alloc_uniform_mem(uint64_t device, VkDevice dev,
                                             VkBuffer buf, int64_t size,
                                             VkDeviceMemory* out_mem,
                                             void** out_mapped) {
    VkPhysicalDevice pd = eng_vk_raw_physical(device);
    if (pd == VK_NULL_HANDLE) return VK_ERROR_INITIALIZATION_FAILED;
    VkPhysicalDeviceMemoryProperties mp;
    vkGetPhysicalDeviceMemoryProperties(pd, &mp);
    VkMemoryRequirements req;
    vkGetBufferMemoryRequirements(dev, buf, &req);

    uint32_t chosen = UINT32_MAX;
    uint32_t coherent = UINT32_MAX;
    for (uint32_t i = 0; i < mp.memoryTypeCount; i++) {
        if ((req.memoryTypeBits & (1u << i)) == 0) continue;
        if (!(mp.memoryTypes[i].propertyFlags & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT))
            continue;
        if (chosen == UINT32_MAX) chosen = i;
        if (mp.memoryTypes[i].propertyFlags & VK_MEMORY_PROPERTY_HOST_COHERENT_BIT) {
            coherent = i;
            break;
        }
    }
    if (chosen == UINT32_MAX) return VK_ERROR_MEMORY_MAP_FAILED;
    if (coherent == UINT32_MAX) coherent = chosen;

    VkMemoryAllocateInfo ai;
    memset(&ai, 0, sizeof(ai));
    ai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
    ai.allocationSize = req.size;
    ai.memoryTypeIndex = coherent;
    VkDeviceMemory mem = VK_NULL_HANDLE;
    VkResult r = vkAllocateMemory(dev, &ai, NULL, &mem);
    if (r != VK_SUCCESS) return r;
    eng_render_mem_track((int64_t)ai.allocationSize);
    r = vkBindBufferMemory(dev, buf, mem, 0);
    if (r != VK_SUCCESS) {
        vkFreeMemory(dev, mem, NULL);
        return r;
    }
    void* mapped = NULL;
    r = vkMapMemory(dev, mem, 0, (VkDeviceSize)size, 0, &mapped);
    if (r != VK_SUCCESS) {
        vkFreeMemory(dev, mem, NULL);
        return r;
    }
    *out_mem = mem;
    *out_mapped = mapped;
    return VK_SUCCESS;
}

// M1-T5: device-local-preferred buffer memory (any host-visible type as
// fallback — software devices report unified heaps anyway), bound but
// NOT mapped. Same selection the texture image uses inline; the mesh
// buffers are GPU-side (the staging ring carries the upload), unlike
// the host-visible allocations above.
static VkResult eng_render_alloc_dev_mem(uint64_t device, VkDevice dev,
                                         VkBuffer buf,
                                         VkDeviceMemory* out_mem) {
    VkPhysicalDevice pd = eng_vk_raw_physical(device);
    if (pd == VK_NULL_HANDLE) return VK_ERROR_INITIALIZATION_FAILED;
    VkMemoryRequirements req;
    vkGetBufferMemoryRequirements(dev, buf, &req);
    VkPhysicalDeviceMemoryProperties mp;
    vkGetPhysicalDeviceMemoryProperties(pd, &mp);
    uint32_t chosen = UINT32_MAX;
    for (uint32_t i = 0; i < mp.memoryTypeCount; i++) {
        if ((req.memoryTypeBits & (1u << i)) == 0) continue;
        if (mp.memoryTypes[i].propertyFlags
                & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) {
            chosen = i;
            break;
        }
    }
    if (chosen == UINT32_MAX) {
        for (uint32_t i = 0; i < mp.memoryTypeCount; i++) {
            if ((req.memoryTypeBits & (1u << i)) == 0) continue;
            if (mp.memoryTypes[i].propertyFlags
                    & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT) {
                chosen = i;
                break;
            }
        }
    }
    if (chosen == UINT32_MAX) return VK_ERROR_MEMORY_MAP_FAILED;
    VkMemoryAllocateInfo ai;
    memset(&ai, 0, sizeof(ai));
    ai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
    ai.allocationSize = req.size;
    ai.memoryTypeIndex = chosen;
    VkDeviceMemory mem = VK_NULL_HANDLE;
    VkResult r = vkAllocateMemory(dev, &ai, NULL, &mem);
    if (r != VK_SUCCESS) return r;
    eng_render_mem_track((int64_t)ai.allocationSize);
    r = vkBindBufferMemory(dev, buf, mem, 0);
    if (r != VK_SUCCESS) {
        vkFreeMemory(dev, mem, NULL);
        return r;
    }
    *out_mem = mem;
    return VK_SUCCESS;
}

// --- pipeline --------------------------------------------------------------------

uint64_t eng_render_pipeline_create(uint64_t device, uint64_t render_pass,
                                    EngStr vert_spv, EngStr frag_spv,
                                    int64_t uniform_size) {
    VkDevice dev = eng_vk_raw_device(device);
    EngRenderPass* rp = eng_render_find_rp(render_pass);
    if (!dev || !rp) {
        eng__set_last_error("invalid device or render pass handle");
        return 0;
    }
    if (!vert_spv.data || vert_spv.len <= 0 || !frag_spv.data ||
        frag_spv.len <= 0) {
        eng__set_last_error("empty SPIR-V stage");
        return 0;
    }
    if (uniform_size < 0 || (uniform_size % 4) != 0) {
        eng__set_last_error("uniform_size must be a non-negative multiple of 4");
        return 0;
    }
    int slot = -1;
    for (int i = 0; i < ENG_RENDER_MAX_PIPES; i++) {
        if (!g_pipe[i].used) { slot = i; break; }
    }
    if (slot < 0) {
        eng__set_last_error("pipeline table full (ENG_RENDER_MAX_PIPES)");
        return 0;
    }

    EngRenderPipeline* p = &g_pipe[slot];
    memset(p, 0, sizeof(*p));
    p->used = 1;
    p->dev = dev;
    p->uniform_size = uniform_size;

    VkShaderModule vert_mod = VK_NULL_HANDLE, frag_mod = VK_NULL_HANDLE;
    VkResult r = VK_SUCCESS;

    // Shader modules (SPIR-V must be word-aligned; slangc emits aligned).
    {
        VkShaderModuleCreateInfo ci;
        memset(&ci, 0, sizeof(ci));
        ci.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO;
        ci.codeSize = (size_t)vert_spv.len;
        ci.pCode = (const uint32_t*)vert_spv.data;
        r = vkCreateShaderModule(dev, &ci, NULL, &vert_mod);
    }
    if (r == VK_SUCCESS) {
        VkShaderModuleCreateInfo ci;
        memset(&ci, 0, sizeof(ci));
        ci.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO;
        ci.codeSize = (size_t)frag_spv.len;
        ci.pCode = (const uint32_t*)frag_spv.data;
        r = vkCreateShaderModule(dev, &ci, NULL, &frag_mod);
    }
    if (r != VK_SUCCESS) {
        if (vert_mod != VK_NULL_HANDLE) vkDestroyShaderModule(dev, vert_mod, NULL);
        char msg[160];
        snprintf(msg, sizeof(msg),
                 "vkCreateShaderModule: %s (SPIR-V corrupt or wrong stage?)",
                 eng_render_result_str(r));
        eng__set_last_error(msg);
        memset(p, 0, sizeof(*p));
        return 0;
    }

    // Entry points: M0-T9 hardcodes the triangle pass's names (the only
    // pass that exists); the M1+ pass system takes them from the generated
    // reflection tables (render_bindings.goose carries them per stage).
    VkPipelineShaderStageCreateInfo stages[2] = {{0}, {0}};
    stages[0].sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
    stages[0].stage = VK_SHADER_STAGE_VERTEX_BIT;
    stages[0].module = vert_mod;
    stages[0].pName = "vertMain";
    stages[1].sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
    stages[1].stage = VK_SHADER_STAGE_FRAGMENT_BIT;
    stages[1].module = frag_mod;
    stages[1].pName = "fragMain";

    // Descriptor set: one uniform buffer at set 0 / binding 0 (M0-T9
    // hardcoded shape; M1+ generalizes from the reflection tables).
    // Issue #1 P1: one descriptor set + one uniform slice per
    // frames-in-flight slot — bind_pipeline/bind_uniform index them by
    // eng_vk_raw_frame_slot, so an in-flight frame's buffer is never
    // rewritten by the next frame's CPU-side updates.
    VkDescriptorSetLayout set_layout = VK_NULL_HANDLE;
    VkPipelineLayout layout = VK_NULL_HANDLE;
    VkDescriptorPool pool = VK_NULL_HANDLE;
    VkDescriptorSet sets[ENG_VK_FRAMES_IN_FLIGHT];
    memset(sets, 0, sizeof(sets));
    VkBuffer uniform_buf = VK_NULL_HANDLE;
    VkDeviceMemory uniform_mem = VK_NULL_HANDLE;
    void* uniform_mapped = NULL;
    int64_t uniform_slice = eng_render_align_up(uniform_size,
                                                eng_render_ubo_align(device));
    if (uniform_size > 0) {
        VkDescriptorSetLayoutBinding sldb = {0};
        sldb.binding = 0;
        sldb.descriptorType = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER;
        sldb.descriptorCount = 1;
        sldb.stageFlags = VK_SHADER_STAGE_FRAGMENT_BIT;
        VkDescriptorSetLayoutCreateInfo slci;
        memset(&slci, 0, sizeof(slci));
        slci.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO;
        slci.bindingCount = 1;
        slci.pBindings = &sldb;
        r = vkCreateDescriptorSetLayout(dev, &slci, NULL, &set_layout);

        if (r == VK_SUCCESS) {
            VkPipelineLayoutCreateInfo plci;
            memset(&plci, 0, sizeof(plci));
            plci.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
            plci.setLayoutCount = 1;
            plci.pSetLayouts = &set_layout;
            r = vkCreatePipelineLayout(dev, &plci, NULL, &layout);
        }
        if (r == VK_SUCCESS) {
            VkDescriptorPoolSize dps = {0};
            dps.type = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER;
            dps.descriptorCount = ENG_VK_FRAMES_IN_FLIGHT;
            VkDescriptorPoolCreateInfo dpci;
            memset(&dpci, 0, sizeof(dpci));
            dpci.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO;
            dpci.maxSets = ENG_VK_FRAMES_IN_FLIGHT;
            dpci.poolSizeCount = 1;
            dpci.pPoolSizes = &dps;
            r = vkCreateDescriptorPool(dev, &dpci, NULL, &pool);
        }
        if (r == VK_SUCCESS) {
            VkDescriptorSetLayout layouts[ENG_VK_FRAMES_IN_FLIGHT];
            for (int32_t s = 0; s < ENG_VK_FRAMES_IN_FLIGHT; s++) {
                layouts[s] = set_layout;
            }
            VkDescriptorSetAllocateInfo dsai;
            memset(&dsai, 0, sizeof(dsai));
            dsai.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO;
            dsai.descriptorPool = pool;
            dsai.descriptorSetCount = ENG_VK_FRAMES_IN_FLIGHT;
            dsai.pSetLayouts = layouts;
            r = vkAllocateDescriptorSets(dev, &dsai, sets);
        }
        if (r == VK_SUCCESS) {
            VkBufferCreateInfo bci;
            memset(&bci, 0, sizeof(bci));
            bci.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
            // One alignment-padded slice per frames-in-flight slot.
            bci.size = (VkDeviceSize)(ENG_VK_FRAMES_IN_FLIGHT * uniform_slice);
            bci.usage = VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT
                      | VK_BUFFER_USAGE_TRANSFER_DST_BIT;
            r = vkCreateBuffer(dev, &bci, NULL, &uniform_buf);
        }
        if (r == VK_SUCCESS) {
            r = eng_render_alloc_uniform_mem(device, dev, uniform_buf,
                                             ENG_VK_FRAMES_IN_FLIGHT
                                                 * uniform_slice,
                                             &uniform_mem, &uniform_mapped);
        }
        if (r == VK_SUCCESS) {
            // One descriptor per slot, pointing at its slice.
            VkDescriptorBufferInfo bi = {0};
            bi.buffer = uniform_buf;
            bi.range = (VkDeviceSize)uniform_size;
            for (int32_t s = 0; s < ENG_VK_FRAMES_IN_FLIGHT; s++) {
                VkWriteDescriptorSet wd = {0};
                wd.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
                wd.dstSet = sets[s];
                wd.dstBinding = 0;
                wd.descriptorCount = 1;
                wd.descriptorType = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER;
                bi.offset = (VkDeviceSize)s * (VkDeviceSize)uniform_slice;
                wd.pBufferInfo = &bi;
                vkUpdateDescriptorSets(dev, 1, &wd, 0, NULL);
            }
        }
    } else {
        // No uniforms: empty pipeline layout.
        VkPipelineLayoutCreateInfo plci;
        memset(&plci, 0, sizeof(plci));
        plci.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
        r = vkCreatePipelineLayout(dev, &plci, NULL, &layout);
    }

    if (r != VK_SUCCESS) {
        if (uniform_mapped) vkUnmapMemory(dev, uniform_mem);
        if (uniform_mem != VK_NULL_HANDLE) vkFreeMemory(dev, uniform_mem, NULL);
        if (uniform_buf != VK_NULL_HANDLE) vkDestroyBuffer(dev, uniform_buf, NULL);
        if (pool != VK_NULL_HANDLE) vkDestroyDescriptorPool(dev, pool, NULL);
        if (layout != VK_NULL_HANDLE) vkDestroyPipelineLayout(dev, layout, NULL);
        if (set_layout != VK_NULL_HANDLE) {
            vkDestroyDescriptorSetLayout(dev, set_layout, NULL);
        }
        vkDestroyShaderModule(dev, vert_mod, NULL);
        vkDestroyShaderModule(dev, frag_mod, NULL);
        char msg[160];
        snprintf(msg, sizeof(msg), "pipeline create (descriptor/layout): %s",
                 eng_render_result_str(r));
        eng__set_last_error(msg);
        memset(p, 0, sizeof(*p));
        return 0;
    }

    // Vertex input: none (SV_VertexID passes). Empty state is always legal.
    VkPipelineVertexInputStateCreateInfo vi = {0};
    vi.sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO;
    VkPipelineInputAssemblyStateCreateInfo ia = {0};
    ia.sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO;
    ia.topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST;
    VkPipelineViewportStateCreateInfo vp = {0};
    vp.sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO;
    vp.viewportCount = 1;
    vp.scissorCount = 1;
    VkPipelineRasterizationStateCreateInfo rs = {0};
    rs.sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO;
    rs.polygonMode = VK_POLYGON_MODE_FILL;
    rs.cullMode = VK_CULL_MODE_NONE; // M0-T9: winding-agnostic
    rs.frontFace = VK_FRONT_FACE_COUNTER_CLOCKWISE;
    rs.lineWidth = 1.0f;
    VkPipelineMultisampleStateCreateInfo ms = {0};
    ms.sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO;
    ms.rasterizationSamples = VK_SAMPLE_COUNT_1_BIT;
    VkPipelineColorBlendAttachmentState blend_att = {0};
    blend_att.colorWriteMask = VK_COLOR_COMPONENT_R_BIT | VK_COLOR_COMPONENT_G_BIT
                             | VK_COLOR_COMPONENT_B_BIT | VK_COLOR_COMPONENT_A_BIT;
    VkPipelineColorBlendStateCreateInfo cb = {0};
    cb.sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO;
    cb.attachmentCount = 1;
    cb.pAttachments = &blend_att;
    // Depth (issue #1 P1): test + write, LESS, when the render pass has a
    // depth attachment — none for color-only passes (the triangle pass).
    VkPipelineDepthStencilStateCreateInfo ds = {0};
    ds.sType = VK_STRUCTURE_TYPE_PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO;
    ds.depthTestEnable = VK_TRUE;
    ds.depthWriteEnable = VK_TRUE;
    ds.depthCompareOp = VK_COMPARE_OP_LESS;
    VkDynamicState dyn_states[] = { VK_DYNAMIC_STATE_VIEWPORT,
                                    VK_DYNAMIC_STATE_SCISSOR };
    VkPipelineDynamicStateCreateInfo dyn = {0};
    dyn.sType = VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO;
    dyn.dynamicStateCount = 2;
    dyn.pDynamicStates = dyn_states;

    VkGraphicsPipelineCreateInfo pci;
    memset(&pci, 0, sizeof(pci));
    pci.sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO;
    pci.stageCount = 2;
    pci.pStages = stages;
    pci.pVertexInputState = &vi;
    pci.pInputAssemblyState = &ia;
    pci.pViewportState = &vp;
    pci.pRasterizationState = &rs;
    pci.pMultisampleState = &ms;
    pci.pColorBlendState = &cb;
    pci.pDepthStencilState = (rp->depth_format != 0) ? &ds : NULL;
    pci.pDynamicState = &dyn;
    pci.layout = layout;
    pci.renderPass = rp->rp;
    pci.subpass = 0;
    r = vkCreateGraphicsPipelines(dev, VK_NULL_HANDLE, 1, &pci, NULL, &p->pipe);
    if (r != VK_SUCCESS) {
        if (uniform_mapped) vkUnmapMemory(dev, uniform_mem);
        if (uniform_mem != VK_NULL_HANDLE) vkFreeMemory(dev, uniform_mem, NULL);
        if (uniform_buf != VK_NULL_HANDLE) vkDestroyBuffer(dev, uniform_buf, NULL);
        if (pool != VK_NULL_HANDLE) vkDestroyDescriptorPool(dev, pool, NULL);
        if (layout != VK_NULL_HANDLE) vkDestroyPipelineLayout(dev, layout, NULL);
        if (set_layout != VK_NULL_HANDLE) {
            vkDestroyDescriptorSetLayout(dev, set_layout, NULL);
        }
        vkDestroyShaderModule(dev, vert_mod, NULL);
        vkDestroyShaderModule(dev, frag_mod, NULL);
        char msg[160];
        snprintf(msg, sizeof(msg), "vkCreateGraphicsPipelines: %s",
                 eng_render_result_str(r));
        eng__set_last_error(msg);
        memset(p, 0, sizeof(*p));
        return 0;
    }
    vkDestroyShaderModule(dev, vert_mod, NULL);
    vkDestroyShaderModule(dev, frag_mod, NULL);

    p->layout = layout;
    p->set_layout = set_layout;
    p->pool = pool;
    memcpy(p->sets, sets, sizeof(sets));
    p->uniform_buf = uniform_buf;
    p->uniform_mem = uniform_mem;
    p->uniform_mapped = uniform_mapped;
    p->uniform_slice = uniform_slice;
    return (uint64_t)(slot + 1);
}

void eng_render_pipeline_destroy(uint64_t pipeline) {
    EngRenderPipeline* p = eng_render_find_pipe(pipeline);
    if (!p) return;
    VkDevice dev = p->dev;
    if (p->is_mesh) {
        // M1-T7 mesh pass: pools + fallbacks (descriptor sets belong to
        // the pool — destroying it frees them).
        if (p->mat_pool_map) vkUnmapMemory(dev, p->mat_pool_mem);
        if (p->mat_pool_mem != VK_NULL_HANDLE) vkFreeMemory(dev, p->mat_pool_mem, NULL);
        if (p->mat_pool != VK_NULL_HANDLE) vkDestroyBuffer(dev, p->mat_pool, NULL);
        if (p->frame_pool_map) vkUnmapMemory(dev, p->frame_pool_mem);
        if (p->frame_pool_mem != VK_NULL_HANDLE) vkFreeMemory(dev, p->frame_pool_mem, NULL);
        if (p->frame_pool != VK_NULL_HANDLE) vkDestroyBuffer(dev, p->frame_pool, NULL);
        if (p->light_pool_map) vkUnmapMemory(dev, p->light_pool_mem);
        if (p->light_pool_mem != VK_NULL_HANDLE) vkFreeMemory(dev, p->light_pool_mem, NULL);
        if (p->light_pool != VK_NULL_HANDLE) vkDestroyBuffer(dev, p->light_pool, NULL);
        if (p->fb_white_view != VK_NULL_HANDLE) vkDestroyImageView(dev, p->fb_white_view, NULL);
        if (p->fb_flat_view != VK_NULL_HANDLE) vkDestroyImageView(dev, p->fb_flat_view, NULL);
        if (p->fb_cube_view != VK_NULL_HANDLE) vkDestroyImageView(dev, p->fb_cube_view, NULL);
        if (p->fb_white != VK_NULL_HANDLE) vkDestroyImage(dev, p->fb_white, NULL);
        if (p->fb_flat != VK_NULL_HANDLE) vkDestroyImage(dev, p->fb_flat, NULL);
        if (p->fb_cube != VK_NULL_HANDLE) vkDestroyImage(dev, p->fb_cube, NULL);
        if (p->fb_white_mem != VK_NULL_HANDLE) vkFreeMemory(dev, p->fb_white_mem, NULL);
        if (p->fb_flat_mem != VK_NULL_HANDLE) vkFreeMemory(dev, p->fb_flat_mem, NULL);
        if (p->fb_cube_mem != VK_NULL_HANDLE) vkFreeMemory(dev, p->fb_cube_mem, NULL);
        if (p->fb_sampler != VK_NULL_HANDLE) vkDestroySampler(dev, p->fb_sampler, NULL);
    }
    if (p->is_sky) {
        // M1-T9 sky pass: the uniform pool + the white/sampler
        // fallbacks (descriptor sets belong to the pool — destroying it
        // frees them; fb_flat is unused by this path). fb_cube (M1-T10)
        // exists only when the spec declares cube bindings.
        if (p->sky_pool_map) vkUnmapMemory(dev, p->sky_pool_mem);
        if (p->sky_pool_mem != VK_NULL_HANDLE) vkFreeMemory(dev, p->sky_pool_mem, NULL);
        if (p->sky_pool != VK_NULL_HANDLE) vkDestroyBuffer(dev, p->sky_pool, NULL);
        if (p->fb_white_view != VK_NULL_HANDLE) vkDestroyImageView(dev, p->fb_white_view, NULL);
        if (p->fb_cube_view != VK_NULL_HANDLE) vkDestroyImageView(dev, p->fb_cube_view, NULL);
        if (p->fb_white != VK_NULL_HANDLE) vkDestroyImage(dev, p->fb_white, NULL);
        if (p->fb_cube != VK_NULL_HANDLE) vkDestroyImage(dev, p->fb_cube, NULL);
        if (p->fb_white_mem != VK_NULL_HANDLE) vkFreeMemory(dev, p->fb_white_mem, NULL);
        if (p->fb_cube_mem != VK_NULL_HANDLE) vkFreeMemory(dev, p->fb_cube_mem, NULL);
        if (p->fb_sampler != VK_NULL_HANDLE) vkDestroySampler(dev, p->fb_sampler, NULL);
    }
    if (p->uniform_mapped) vkUnmapMemory(dev, p->uniform_mem);
    if (p->uniform_mem != VK_NULL_HANDLE) vkFreeMemory(dev, p->uniform_mem, NULL);
    if (p->uniform_buf != VK_NULL_HANDLE) vkDestroyBuffer(dev, p->uniform_buf, NULL);
    if (p->pool != VK_NULL_HANDLE) vkDestroyDescriptorPool(dev, p->pool, NULL);
    if (p->layout != VK_NULL_HANDLE) vkDestroyPipelineLayout(dev, p->layout, NULL);
    if (p->set_layout != VK_NULL_HANDLE) {
        vkDestroyDescriptorSetLayout(dev, p->set_layout, NULL);
    }
    // M2-T6: the debug twin + the shader modules it was built from
    // (mesh pipelines only — zero elsewhere, NULL-safe).
    if (p->wire_pipe != VK_NULL_HANDLE) vkDestroyPipeline(dev, p->wire_pipe, NULL);
    if (p->vert_mod != VK_NULL_HANDLE) vkDestroyShaderModule(dev, p->vert_mod, NULL);
    if (p->frag_mod != VK_NULL_HANDLE) vkDestroyShaderModule(dev, p->frag_mod, NULL);
    vkDestroyPipeline(dev, p->pipe, NULL);
    memset(p, 0, sizeof(*p));
}

// --- M1-T7 mesh pipeline + indexed draws ---------------------------------------

// One 1x1 fallback texture (ADR-06): synchronous one-time upload with a
// private command pool + fence (creation-time only — the staging ring
// stays for the async asset path). The image stays SHADER_READ_ONLY;
// the caller owns img/mem/view until it destroys them. `cube` (M1-T10)
// builds a 6-face 1x1 cubemap instead (all faces the same color — the
// IBL/sky cube fallbacks are color-constant, so face order is
// irrelevant to them); the source buffer carries 6 texels.
static VkResult eng_render_make_fallback(uint64_t device, VkDevice dev,
                                         VkFormat format,
                                         const uint8_t rgba[4],
                                         int32_t cube,
                                         VkImage* out_img,
                                         VkDeviceMemory* out_mem,
                                         VkImageView* out_view) {
    VkResult r;
    VkImage img = VK_NULL_HANDLE;
    VkDeviceMemory mem = VK_NULL_HANDLE;
    VkImageView view = VK_NULL_HANDLE;
    VkBuffer buf = VK_NULL_HANDLE;
    VkDeviceMemory bmem = VK_NULL_HANDLE;
    void* bmap = NULL;
    VkCommandPool cpool = VK_NULL_HANDLE;
    VkCommandBuffer cb = VK_NULL_HANDLE;
    VkFence fence = VK_NULL_HANDLE;
    int32_t fam = eng_vk_raw_graphics_family(device);
    if (fam < 0) return VK_ERROR_INITIALIZATION_FAILED;

    VkImageCreateInfo ii;
    memset(&ii, 0, sizeof(ii));
    ii.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO;
    ii.imageType = VK_IMAGE_TYPE_2D;
    ii.extent = (VkExtent3D){ 1, 1, 1 };
    ii.mipLevels = 1;
    ii.arrayLayers = cube ? 6 : 1;
    if (cube) ii.flags = VK_IMAGE_CREATE_CUBE_COMPATIBLE_BIT;
    ii.format = format;
    ii.tiling = VK_IMAGE_TILING_OPTIMAL;
    ii.usage = VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_SAMPLED_BIT;
    ii.samples = VK_SAMPLE_COUNT_1_BIT;
    ii.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
    ii.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
    r = vkCreateImage(dev, &ii, NULL, &img);
    if (r != VK_SUCCESS) goto fail;

    VkPhysicalDevice pd = eng_vk_raw_physical(device);
    VkPhysicalDeviceMemoryProperties mp;
    vkGetPhysicalDeviceMemoryProperties(pd, &mp);
    VkMemoryRequirements req;
    vkGetImageMemoryRequirements(dev, img, &req);
    uint32_t chosen = UINT32_MAX;
    for (uint32_t i = 0; i < mp.memoryTypeCount; i++) {
        if ((req.memoryTypeBits & (1u << i)) == 0) continue;
        if (mp.memoryTypes[i].propertyFlags
                & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) { chosen = i; break; }
    }
    if (chosen == UINT32_MAX) {
        for (uint32_t i = 0; i < mp.memoryTypeCount; i++) {
            if ((req.memoryTypeBits & (1u << i)) == 0) continue;
            if (mp.memoryTypes[i].propertyFlags
                    & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT) { chosen = i; break; }
        }
    }
    if (chosen == UINT32_MAX) { r = VK_ERROR_MEMORY_MAP_FAILED; goto fail; }
    VkMemoryAllocateInfo ai;
    memset(&ai, 0, sizeof(ai));
    ai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
    ai.allocationSize = req.size;
    ai.memoryTypeIndex = chosen;
    r = vkAllocateMemory(dev, &ai, NULL, &mem);
    if (r != VK_SUCCESS) goto fail;
    eng_render_mem_track((int64_t)ai.allocationSize);
    r = vkBindImageMemory(dev, img, mem, 0);
    if (r != VK_SUCCESS) goto fail;

    VkBufferCreateInfo bci;
    memset(&bci, 0, sizeof(bci));
    bci.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
    bci.size = cube ? 24 : 4; // 6 faces x 1 texel x 4 bytes for a cube
    bci.usage = VK_BUFFER_USAGE_TRANSFER_SRC_BIT;
    r = vkCreateBuffer(dev, &bci, NULL, &buf);
    if (r != VK_SUCCESS) goto fail;
    r = eng_render_alloc_uniform_mem(device, dev, buf, bci.size, &bmem, &bmap);
    if (r != VK_SUCCESS) goto fail;
    // (uint8_t*) cast: void* arithmetic is a GNU extension MSVC rejects.
    for (int32_t f = 0; f < (cube ? 6 : 1); f++) memcpy((uint8_t*)bmap + f * 4, rgba, 4);

    VkCommandPoolCreateInfo cpi;
    memset(&cpi, 0, sizeof(cpi));
    cpi.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO;
    cpi.queueFamilyIndex = (uint32_t)fam;
    r = vkCreateCommandPool(dev, &cpi, NULL, &cpool);
    if (r != VK_SUCCESS) goto fail;
    VkCommandBufferAllocateInfo cai;
    memset(&cai, 0, sizeof(cai));
    cai.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO;
    cai.commandPool = cpool;
    cai.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY;
    cai.commandBufferCount = 1;
    r = vkAllocateCommandBuffers(dev, &cai, &cb);
    if (r != VK_SUCCESS) goto fail;
    VkCommandBufferBeginInfo bi;
    memset(&bi, 0, sizeof(bi));
    bi.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
    bi.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
    r = vkBeginCommandBuffer(cb, &bi);
    if (r != VK_SUCCESS) goto fail;

    uint32_t ufam = (uint32_t)fam;
    VkImageMemoryBarrier b;
    memset(&b, 0, sizeof(b));
    b.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
    b.dstAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
    b.oldLayout = VK_IMAGE_LAYOUT_UNDEFINED;
    b.newLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
    b.image = img;
    b.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    b.subresourceRange.levelCount = 1;
    b.subresourceRange.layerCount = cube ? 6 : 1;
    b.srcQueueFamilyIndex = ufam;
    b.dstQueueFamilyIndex = ufam;
    vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,
                         VK_PIPELINE_STAGE_TRANSFER_BIT, 0,
                         0, NULL, 0, NULL, 1, &b);
    VkBufferImageCopy region;
    memset(&region, 0, sizeof(region));
    region.imageSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    // One region for all faces: the source buffer is face-major 4-byte
    // texels, so layerCount 6 reads them in order (+X first).
    region.imageSubresource.layerCount = cube ? 6 : 1;
    region.imageExtent = (VkExtent3D){ 1, 1, 1 };
    vkCmdCopyBufferToImage(cb, buf, img, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
                           1, &region);
    memset(&b, 0, sizeof(b));
    b.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
    b.srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
    b.dstAccessMask = VK_ACCESS_SHADER_READ_BIT;
    b.oldLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
    b.newLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    b.image = img;
    b.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    b.subresourceRange.levelCount = 1;
    b.subresourceRange.layerCount = cube ? 6 : 1;
    b.srcQueueFamilyIndex = ufam;
    b.dstQueueFamilyIndex = ufam;
    vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TRANSFER_BIT,
                         VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT, 0,
                         0, NULL, 0, NULL, 1, &b);
    r = vkEndCommandBuffer(cb);
    if (r != VK_SUCCESS) goto fail;

    VkFenceCreateInfo fci;
    memset(&fci, 0, sizeof(fci));
    fci.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO;
    r = vkCreateFence(dev, &fci, NULL, &fence);
    if (r != VK_SUCCESS) goto fail;
    VkSubmitInfo si;
    memset(&si, 0, sizeof(si));
    si.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
    si.commandBufferCount = 1;
    si.pCommandBuffers = &cb;
    r = vkQueueSubmit(eng_vk_raw_queue(device), 1, &si, fence);
    if (r != VK_SUCCESS) goto fail;
    VkResult w = vkWaitForFences(dev, 1, &fence, VK_TRUE, UINT64_MAX);
    if (w != VK_SUCCESS) { r = w; goto fail; }

    VkImageViewCreateInfo vi;
    memset(&vi, 0, sizeof(vi));
    vi.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO;
    vi.image = img;
    vi.viewType = cube ? VK_IMAGE_VIEW_TYPE_CUBE : VK_IMAGE_VIEW_TYPE_2D;
    vi.format = format;
    vi.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    vi.subresourceRange.levelCount = 1;
    vi.subresourceRange.layerCount = cube ? 6 : 1;
    r = vkCreateImageView(dev, &vi, NULL, &view);
    if (r != VK_SUCCESS) goto fail;

    if (bmap) vkUnmapMemory(dev, bmem);
    if (bmem != VK_NULL_HANDLE) vkFreeMemory(dev, bmem, NULL);
    if (buf != VK_NULL_HANDLE) vkDestroyBuffer(dev, buf, NULL);
    if (fence != VK_NULL_HANDLE) vkDestroyFence(dev, fence, NULL);
    if (cpool != VK_NULL_HANDLE) vkDestroyCommandPool(dev, cpool, NULL);
    *out_img = img;
    *out_mem = mem;
    *out_view = view;
    return VK_SUCCESS;

fail:
    if (view != VK_NULL_HANDLE) vkDestroyImageView(dev, view, NULL);
    if (img != VK_NULL_HANDLE) vkDestroyImage(dev, img, NULL);
    if (mem != VK_NULL_HANDLE) vkFreeMemory(dev, mem, NULL);
    if (bmap) vkUnmapMemory(dev, bmem);
    if (bmem != VK_NULL_HANDLE) vkFreeMemory(dev, bmem, NULL);
    if (buf != VK_NULL_HANDLE) vkDestroyBuffer(dev, buf, NULL);
    if (fence != VK_NULL_HANDLE) vkDestroyFence(dev, fence, NULL);
    if (cpool != VK_NULL_HANDLE) vkDestroyCommandPool(dev, cpool, NULL);
    return r;
}

// The engine mesh vertex input state, shared by eng_render_pipeline_mesh
// and the wireframe twin's copy of it (M2-T6's "verbatim" comment):
//   vertex_input 1 = binding 0, the 48-byte interleaved mesh format
//     {pos3@loc0, nrm3@loc1, tan4@loc2, uv2@loc3};
//   vertex_input 2 (M3-T2, R-ANIM-2) adds binding 1, the 32-byte skin
//     format {joints4@loc4, weights4@loc5} that
//     eng_render_mesh_create_skin uploads.
// The caller owns the arrays (vbd[2], vad[6]); counts/pointers are set
// here. vertex_input 0 leaves the state empty (SV_VertexID passes).
static void eng_render_mesh_vi(int32_t vertex_input,
                               VkPipelineVertexInputStateCreateInfo* vi,
                               VkVertexInputBindingDescription* vbd,
                               VkVertexInputAttributeDescription* vad) {
    memset(vi, 0, sizeof(*vi));
    vi->sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO;
    memset(vbd, 0, 2 * sizeof(*vbd));
    memset(vad, 0, 6 * sizeof(*vad));
    if (vertex_input > 0) {
        vbd[0].binding = 0;
        vbd[0].stride = (uint32_t)(ENG_RENDER_MESH_VERTEX_FLOATS * 4);
        vbd[0].inputRate = VK_VERTEX_INPUT_RATE_VERTEX;
        vad[0].location = 0; vad[0].binding = 0;
        vad[0].format = VK_FORMAT_R32G32B32_SFLOAT; vad[0].offset = 0;
        vad[1].location = 1; vad[1].binding = 0;
        vad[1].format = VK_FORMAT_R32G32B32_SFLOAT; vad[1].offset = 12;
        vad[2].location = 2; vad[2].binding = 0;
        vad[2].format = VK_FORMAT_R32G32B32A32_SFLOAT; vad[2].offset = 24;
        vad[3].location = 3; vad[3].binding = 0;
        vad[3].format = VK_FORMAT_R32G32_SFLOAT; vad[3].offset = 40;
        vi->vertexBindingDescriptionCount = 1;
        vi->pVertexBindingDescriptions = vbd;
        vi->vertexAttributeDescriptionCount = 4;
        vi->pVertexAttributeDescriptions = vad;
    }
    if (vertex_input == 2) {
        vbd[1].binding = 1;
        vbd[1].stride = (uint32_t)(ENG_RENDER_MESH_SKIN_FLOATS * 4);
        vbd[1].inputRate = VK_VERTEX_INPUT_RATE_VERTEX;
        vad[4].location = 4; vad[4].binding = 1;
        vad[4].format = VK_FORMAT_R32G32B32A32_SFLOAT; vad[4].offset = 0;
        vad[5].location = 5; vad[5].binding = 1;
        vad[5].format = VK_FORMAT_R32G32B32A32_SFLOAT; vad[5].offset = 16;
        vi->vertexBindingDescriptionCount = 2;
        vi->vertexAttributeDescriptionCount = 6;
    }
}

// Blended decals (glTF alphaMode BLEND): source-alpha over the opaque
// scene. Depth is tested but not written, and biased toward the camera so
// geometry coplanar with its wall does not z-fight. Destination alpha is
// kept as the opaque pass left it.
static void eng_render_mesh_blend(VkPipelineRasterizationStateCreateInfo* rs,
                                  VkPipelineColorBlendAttachmentState* att,
                                  VkPipelineDepthStencilStateCreateInfo* ds) {
    rs->depthBiasEnable = VK_TRUE;
    rs->depthBiasConstantFactor = -4.0f;
    rs->depthBiasSlopeFactor = -1.0f;
    att->blendEnable = VK_TRUE;
    att->srcColorBlendFactor = VK_BLEND_FACTOR_SRC_ALPHA;
    att->dstColorBlendFactor = VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA;
    att->colorBlendOp = VK_BLEND_OP_ADD;
    att->srcAlphaBlendFactor = VK_BLEND_FACTOR_ZERO;
    att->dstAlphaBlendFactor = VK_BLEND_FACTOR_ONE;
    att->alphaBlendOp = VK_BLEND_OP_ADD;
    ds->depthWriteEnable = VK_FALSE;
    ds->depthCompareOp = VK_COMPARE_OP_LESS_OR_EQUAL;
}

static uint64_t eng_render_pipeline_mesh_impl(
        uint64_t device, uint64_t render_pass, EngStr vert_spv,
        EngStr frag_spv, EngStr vert_entry, EngStr frag_entry,
        EngI64Slice bindings, int64_t push_size, int64_t vertex_input,
        int32_t normal_binding, int32_t alpha_blend) {
    VkDevice dev = eng_vk_raw_device(device);
    EngRenderPass* rp = eng_render_find_rp(render_pass);
    if (!dev || !rp) {
        eng__set_last_error("invalid device or render pass");
        return 0;
    }
    if (!vert_spv.data || vert_spv.len <= 0 ||
        !frag_spv.data || frag_spv.len <= 0) {
        eng__set_last_error("empty SPIR-V stage");
        return 0;
    }
    if (!vert_entry.data || vert_entry.len <= 0 ||
        !frag_entry.data || frag_entry.len <= 0) {
        eng__set_last_error("empty entry-point name");
        return 0;
    }
    // The spec is a flat (binding, kind, size) i64 triple array riding
    // as one slice (Goose marshals slices as { data, len } structs).
    int64_t binding_count = bindings.len / 3;
    if (bindings.len % 3 != 0) {
        eng__set_last_error("binding spec length is not a multiple of 3");
        return 0;
    }
    if (binding_count < 0 || binding_count > ENG_RENDER_MAX_BINDINGS) {
        eng__set_last_error("binding_count out of range");
        return 0;
    }
    if (binding_count > 0 && !bindings.data) {
        eng__set_last_error("bindings null with nonzero binding_count");
        return 0;
    }
    if (push_size < 0 || vertex_input < 0 || vertex_input > 2) {
        eng__set_last_error("push_size/vertex_input out of range");
        return 0;
    }

    // Binding validation: kinds sane, uniform sizes positive multiples
    // of 4, exactly two uniform buffers (material = lower binding index,
    // frame = higher — the draw_mesh convention), at most one storage
    // buffer (M2-T1's light list — draw_mesh's `lights` rides it), and
    // normal_binding (when set) naming one of the texture bindings.
    int n_ub = 0, n_tex = 0, n_samp = 0;
    int32_t ub_bindings[2] = { -1, -1 };
    int32_t b_binding[ENG_RENDER_MAX_BINDINGS];
    int32_t b_kind[ENG_RENDER_MAX_BINDINGS];
    int64_t b_size[ENG_RENDER_MAX_BINDINGS];
    int32_t light_binding = -1; // M2-T1: at most one storage binding
    int64_t light_size = 0;
    for (int32_t i = 0; i < binding_count; i++) {
        b_binding[i] = (int32_t)bindings.data[3 * i];
        b_kind[i] = (int32_t)bindings.data[3 * i + 1];
        b_size[i] = bindings.data[3 * i + 2];
        if (b_binding[i] < 0 || b_binding[i] >= ENG_RENDER_MAX_BINDINGS) {
            eng__set_last_error("binding index out of range");
            return 0;
        }
        if (b_kind[i] == ENG_RENDER_BIND_UNIFORM) {
            if (b_size[i] <= 0 || (b_size[i] % 4) != 0) {
                eng__set_last_error("uniform binding size must be a positive multiple of 4");
                return 0;
            }
            if (n_ub < 2) ub_bindings[n_ub] = b_binding[i];
            n_ub++;
        } else if (b_kind[i] == ENG_RENDER_BIND_TEXTURE ||
                   b_kind[i] == ENG_RENDER_BIND_TEXTURE_CUBE) {
            n_tex++;
        } else if (b_kind[i] == ENG_RENDER_BIND_SAMPLER) {
            n_samp++;
        } else if (b_kind[i] == ENG_RENDER_BIND_STORAGE_BUFFER) {
            if (b_size[i] <= 0 || (b_size[i] % 4) != 0) {
                eng__set_last_error("storage binding size must be a positive multiple of 4");
                return 0;
            }
            if (light_binding >= 0) {
                eng__set_last_error("mesh pipeline allows at most one "
                                    "storage binding (the light list)");
                return 0;
            }
            light_binding = b_binding[i];
            light_size = b_size[i];
        } else {
            eng__set_last_error("unknown binding kind");
            return 0;
        }
    }
    if (n_ub != 2) {
        eng__set_last_error("mesh pipeline needs exactly two uniform buffers "
                            "(material + frame; ADR-06)");
        return 0;
    }
    int32_t mat_binding = ub_bindings[0] < ub_bindings[1]
                             ? ub_bindings[0] : ub_bindings[1];
    int32_t frame_binding = mat_binding == ub_bindings[0]
                                ? ub_bindings[1] : ub_bindings[0];
    int64_t mat_size = 0, frame_size = 0;
    for (int32_t i = 0; i < binding_count; i++) {
        if (b_binding[i] == mat_binding) mat_size = b_size[i];
        if (b_binding[i] == frame_binding) frame_size = b_size[i];
    }
    if (normal_binding >= 0) {
        int found = 0;
        for (int32_t i = 0; i < binding_count; i++) {
            if (b_binding[i] == normal_binding &&
                b_kind[i] == ENG_RENDER_BIND_TEXTURE) {
                found = 1;
                break;
            }
        }
        if (!found) {
            eng__set_last_error("normal_binding is not a texture binding");
            return 0;
        }
    }

    int slot = -1;
    for (int i = 0; i < ENG_RENDER_MAX_PIPES; i++) {
        if (!g_pipe[i].used) { slot = i; break; }
    }
    if (slot < 0) {
        eng__set_last_error("pipeline table full (ENG_RENDER_MAX_PIPES)");
        return 0;
    }
    EngRenderPipeline* p = &g_pipe[slot];
    memset(p, 0, sizeof(*p));
    p->used = 1;
    p->dev = dev;
    p->is_mesh = 1;
    p->light_binding = light_binding; // -1 when the spec has none
    p->light_size = light_size;
    p->mat_binding = mat_binding;
    p->frame_binding = frame_binding;
    p->mat_size = mat_size;
    p->frame_size = frame_size;
    p->normal_binding = normal_binding;
    p->push_size = push_size;
    p->has_vertex_input = (int32_t)vertex_input;
    p->alpha_blend = alpha_blend;
    {
        int ti = 0, si = 0;
        for (int32_t i = 0; i < binding_count; i++) {
            if (b_kind[i] == ENG_RENDER_BIND_TEXTURE ||
                b_kind[i] == ENG_RENDER_BIND_TEXTURE_CUBE) {
                p->tex_bind[ti] = b_binding[i];
                p->tex_cube[ti] = (b_kind[i] == ENG_RENDER_BIND_TEXTURE_CUBE);
                ti++;
            } else if (b_kind[i] == ENG_RENDER_BIND_SAMPLER) {
                p->samp_bind[si++] = b_binding[i];
            }
        }
        p->n_tex = ti;
        p->n_samp = si;
    }
    if (p->n_tex != p->n_samp) {
        // Not fatal by itself (a pass could share samplers), but the
        // draw_mesh API pairs them per binding order — keep them equal.
        eng__set_last_error("texture and sampler binding counts differ");
        memset(p, 0, sizeof(*p));
        return 0;
    }

    VkResult r = VK_SUCCESS;
    VkShaderModule vert_mod = VK_NULL_HANDLE, frag_mod = VK_NULL_HANDLE;
    VkDescriptorSetLayout set_layout = VK_NULL_HANDLE;
    VkPipelineLayout layout = VK_NULL_HANDLE;
    VkDescriptorPool pool = VK_NULL_HANDLE;
    VkBuffer mat_pool = VK_NULL_HANDLE, frame_pool = VK_NULL_HANDLE;
    VkDeviceMemory mat_pool_mem = VK_NULL_HANDLE, frame_pool_mem = VK_NULL_HANDLE;
    void* mat_pool_map = NULL;
    void* frame_pool_map = NULL;
    VkBuffer light_pool = VK_NULL_HANDLE;
    VkDeviceMemory light_pool_mem = VK_NULL_HANDLE;
    void* light_pool_map = NULL;

    // Shader modules + entry points (names from the desc: the
    // render_bindings *_ENTRY tables). sType is mandatory (issue #1 P1:
    // the WIP left it zero — invalid create info).
    {
        VkShaderModuleCreateInfo ci;
        memset(&ci, 0, sizeof(ci));
        ci.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO;
        ci.codeSize = (size_t)vert_spv.len;
        ci.pCode = (const uint32_t*)vert_spv.data;
        r = vkCreateShaderModule(dev, &ci, NULL, &vert_mod);
    }
    if (r == VK_SUCCESS) {
        VkShaderModuleCreateInfo ci;
        memset(&ci, 0, sizeof(ci));
        ci.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO;
        ci.codeSize = (size_t)frag_spv.len;
        ci.pCode = (const uint32_t*)frag_spv.data;
        r = vkCreateShaderModule(dev, &ci, NULL, &frag_mod);
    }
    if (r != VK_SUCCESS) {
        if (vert_mod != VK_NULL_HANDLE) vkDestroyShaderModule(dev, vert_mod, NULL);
        if (frag_mod != VK_NULL_HANDLE) vkDestroyShaderModule(dev, frag_mod, NULL);
        char msg[160];
        snprintf(msg, sizeof(msg),
                 "vkCreateShaderModule: %s (SPIR-V corrupt or wrong stage?)",
                 eng_render_result_str(r));
        eng__set_last_error(msg);
        memset(p, 0, sizeof(*p));
        return 0;
    }
    char vert_name[64], frag_name[64];
    if (vert_entry.len >= (int64_t)sizeof(vert_name) ||
        frag_entry.len >= (int64_t)sizeof(frag_name)) {
        vkDestroyShaderModule(dev, vert_mod, NULL);
        vkDestroyShaderModule(dev, frag_mod, NULL);
        eng__set_last_error("entry-point name too long");
        memset(p, 0, sizeof(*p));
        return 0;
    }
    memcpy(vert_name, vert_entry.data, (size_t)vert_entry.len);
    vert_name[vert_entry.len] = '\0';
    memcpy(frag_name, frag_entry.data, (size_t)frag_entry.len);
    frag_name[frag_entry.len] = '\0';

    VkPipelineShaderStageCreateInfo stages[2] = {{0}, {0}};
    stages[0].sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
    stages[0].stage = VK_SHADER_STAGE_VERTEX_BIT;
    stages[0].module = vert_mod;
    stages[0].pName = vert_name;
    stages[1].sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
    stages[1].stage = VK_SHADER_STAGE_FRAGMENT_BIT;
    stages[1].module = frag_mod;
    stages[1].pName = frag_name;

    // Descriptor set layout: one binding per desc entry, declared for
    // both stages (the safe direction — see the section comment).
    {
        VkDescriptorSetLayoutBinding slbs[ENG_RENDER_MAX_BINDINGS];
        memset(slbs, 0, sizeof(slbs));
        for (int32_t i = 0; i < binding_count; i++) {
            slbs[i].binding = (uint32_t)b_binding[i];
            // A cubemap slot is a SAMPLED_IMAGE descriptor too — the
            // image VIEW's type (CUBE vs 2D) is what makes it one.
            slbs[i].descriptorType =
                b_kind[i] == ENG_RENDER_BIND_UNIFORM
                    ? VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER
                : b_kind[i] == ENG_RENDER_BIND_SAMPLER
                    ? VK_DESCRIPTOR_TYPE_SAMPLER
                : b_kind[i] == ENG_RENDER_BIND_STORAGE_BUFFER
                    ? VK_DESCRIPTOR_TYPE_STORAGE_BUFFER
                    : VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE;
            slbs[i].descriptorCount = 1;
            slbs[i].stageFlags = VK_SHADER_STAGE_VERTEX_BIT
                               | VK_SHADER_STAGE_FRAGMENT_BIT;
        }
        VkDescriptorSetLayoutCreateInfo slci;
        memset(&slci, 0, sizeof(slci));
        slci.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO;
        slci.bindingCount = (uint32_t)binding_count;
        slci.pBindings = slbs;
        r = vkCreateDescriptorSetLayout(dev, &slci, NULL, &set_layout);
    }

    // Pipeline layout: set 0 + the push-constant range (both stages).
    // The range lives in the pipeline struct (issue #1 P1 flagged the
    // stack-local pointer's lifetime): vkCreatePipelineLayout copies
    // it, but a member removes the dangling-pointer class entirely.
    if (r == VK_SUCCESS) {
        VkPipelineLayoutCreateInfo plci;
        memset(&plci, 0, sizeof(plci));
        plci.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
        plci.setLayoutCount = 1;
        plci.pSetLayouts = &set_layout;
        if (push_size > 0) {
            memset(&p->push_range, 0, sizeof(p->push_range));
            p->push_range.stageFlags = VK_SHADER_STAGE_VERTEX_BIT
                                     | VK_SHADER_STAGE_FRAGMENT_BIT;
            p->push_range.offset = 0;
            p->push_range.size = (uint32_t)push_size;
            plci.pPushConstantRanges = &p->push_range;
            plci.pushConstantRangeCount = 1;
        }
        r = vkCreatePipelineLayout(dev, &plci, NULL, &layout);
    }

    // Descriptor pool + the draw sets: one set per (frame slot, draw) —
    // issue #1 P1: a frame's sets are never reused by another in-flight
    // frame; eng_vk's begin_frame waits the slot's fence before that
    // slot comes back around.
    const int32_t total_sets =
        ENG_VK_FRAMES_IN_FLIGHT * ENG_RENDER_MAX_DRAW_SETS;
    if (r == VK_SUCCESS) {
        VkDescriptorPoolSize dps[4];
        int nd = 0;
        dps[nd].type = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER;
        dps[nd].descriptorCount = (uint32_t)(2 * total_sets);
        nd++;
        if (p->light_size > 0) {
            dps[nd].type = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
            dps[nd].descriptorCount = (uint32_t)total_sets;
            nd++;
        }
        if (n_tex > 0) {
            dps[nd].type = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE;
            dps[nd].descriptorCount = (uint32_t)(n_tex * total_sets);
            nd++;
        }
        if (n_samp > 0) {
            dps[nd].type = VK_DESCRIPTOR_TYPE_SAMPLER;
            dps[nd].descriptorCount = (uint32_t)(n_samp * total_sets);
            nd++;
        }
        VkDescriptorPoolCreateInfo dpci;
        memset(&dpci, 0, sizeof(dpci));
        dpci.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO;
        dpci.maxSets = (uint32_t)total_sets;
        dpci.poolSizeCount = (uint32_t)nd;
        dpci.pPoolSizes = dps;
        r = vkCreateDescriptorPool(dev, &dpci, NULL, &pool);
    }
    if (r == VK_SUCCESS) {
        // pSetLayouts is an array of descriptorSetCount handles (the
        // same layout repeated), not one handle's address.
        VkDescriptorSetLayout layouts[ENG_VK_FRAMES_IN_FLIGHT
                                      * ENG_RENDER_MAX_DRAW_SETS];
        for (int32_t i = 0; i < total_sets; i++) {
            layouts[i] = set_layout;
        }
        VkDescriptorSetAllocateInfo dsai;
        memset(&dsai, 0, sizeof(dsai));
        dsai.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO;
        dsai.descriptorPool = pool;
        dsai.descriptorSetCount = (uint32_t)total_sets;
        dsai.pSetLayouts = layouts;
        // p->dset is [slot][draw] and contiguous: slot s's sets start
        // at s * ENG_RENDER_MAX_DRAW_SETS (draw_mesh indexes the same
        // way).
        r = vkAllocateDescriptorSets(dev, &dsai, (VkDescriptorSet*)p->dset);
    }

    // Uniform-buffer pools: one host-visible buffer each, sliced per
    // (frame slot, draw). Slices are padded to minUniformBufferOffset-
    // Alignment (issue #1 P1: raw mat_size/frame_size strides are
    // invalid where the device's limit is larger); with padded strides
    // every (slot * MAX_DRAW_SETS + cursor) * slice offset is aligned.
    int64_t ubo_align = eng_render_ubo_align(device);
    int64_t mat_slice = eng_render_align_up(mat_size, ubo_align);
    int64_t frame_slice = eng_render_align_up(frame_size, ubo_align);
    int64_t mat_pool_size =
        (int64_t)ENG_VK_FRAMES_IN_FLIGHT * ENG_RENDER_MAX_DRAW_SETS * mat_slice;
    int64_t frame_pool_size =
        (int64_t)ENG_VK_FRAMES_IN_FLIGHT * ENG_RENDER_MAX_DRAW_SETS * frame_slice;
    if (r == VK_SUCCESS) {
        VkBufferCreateInfo bci;
        memset(&bci, 0, sizeof(bci));
        bci.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
        bci.size = (VkDeviceSize)mat_pool_size;
        bci.usage = VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT;
        r = vkCreateBuffer(dev, &bci, NULL, &mat_pool);
    }
    if (r == VK_SUCCESS) {
        r = eng_render_alloc_uniform_mem(device, dev, mat_pool,
                                         mat_pool_size,
                                         &mat_pool_mem, &mat_pool_map);
    }
    if (r == VK_SUCCESS) {
        VkBufferCreateInfo bci;
        memset(&bci, 0, sizeof(bci));
        bci.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
        bci.size = (VkDeviceSize)frame_pool_size;
        bci.usage = VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT;
        r = vkCreateBuffer(dev, &bci, NULL, &frame_pool);
    }
    if (r == VK_SUCCESS) {
        r = eng_render_alloc_uniform_mem(device, dev, frame_pool,
                                         frame_pool_size,
                                         &frame_pool_mem, &frame_pool_map);
    }
    // M2-T1: the light-list storage pool (only when the spec has a
    // storage binding). Same [slot][draw] slicing as mat/frame, but
    // SSBO-aligned slices (minStorageBufferOffsetAlignment can exceed
    // the UBO limit).
    int64_t light_slice = 0;
    if (r == VK_SUCCESS && p->light_size > 0) {
        light_slice = eng_render_align_up(p->light_size,
                                          eng_render_ssbo_align(device));
        int64_t light_pool_size =
            (int64_t)ENG_VK_FRAMES_IN_FLIGHT * ENG_RENDER_MAX_DRAW_SETS
            * light_slice;
        VkBufferCreateInfo bci;
        memset(&bci, 0, sizeof(bci));
        bci.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
        bci.size = (VkDeviceSize)light_pool_size;
        bci.usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT;
        r = vkCreateBuffer(dev, &bci, NULL, &light_pool);
    }
    if (r == VK_SUCCESS && light_pool != VK_NULL_HANDLE) {
        r = eng_render_alloc_uniform_mem(device, dev, light_pool,
                                         (int64_t)ENG_VK_FRAMES_IN_FLIGHT
                                         * ENG_RENDER_MAX_DRAW_SETS
                                         * light_slice,
                                         &light_pool_mem, &light_pool_map);
    }

    // Fallbacks (ADR-06): white sRGB 1x1 (identity for albedo/metal-
    // rough/occlusion/emissive under glTF multiplication) + flat-normal
    // UNORM 1x1 (128,128,255 ~ (0.5,0.5,1): tangent-space (0,0,1),
    // identity for the normal slot) + one default linear clamp sampler.
    if (r == VK_SUCCESS) {
        static const uint8_t white[4] = { 255, 255, 255, 255 };
        r = eng_render_make_fallback(device, dev, VK_FORMAT_R8G8B8A8_SRGB,
                                     white, 0, &p->fb_white, &p->fb_white_mem,
                                     &p->fb_white_view);
    }
    if (r == VK_SUCCESS) {
        static const uint8_t flatn[4] = { 128, 128, 255, 255 };
        r = eng_render_make_fallback(device, dev, VK_FORMAT_R8G8B8A8_UNORM,
                                     flatn, 0, &p->fb_flat, &p->fb_flat_mem,
                                     &p->fb_flat_view);
    }
    // M1-T10: cube slots get a 1x1 BLACK cube (UNORM — IBL radiance is
    // linear data, not albedo): zero radiance makes an unbound IBL slot
    // the exact identity (the 100_ibl test pins unbound pbr_ibl == the
    // default variant, byte-for-byte).
    int32_t has_cube = 0;
    for (int32_t i = 0; i < p->n_tex && !has_cube; i++) has_cube = p->tex_cube[i];
    if (r == VK_SUCCESS && has_cube) {
        static const uint8_t black[4] = { 0, 0, 0, 255 };
        r = eng_render_make_fallback(device, dev, VK_FORMAT_R8G8B8A8_UNORM,
                                     black, 1, &p->fb_cube, &p->fb_cube_mem,
                                     &p->fb_cube_view);
    }
    if (r == VK_SUCCESS) {
        VkSamplerCreateInfo sci;
        memset(&sci, 0, sizeof(sci));
        sci.sType = VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO;
        sci.magFilter = VK_FILTER_LINEAR;
        sci.minFilter = VK_FILTER_LINEAR;
        sci.mipmapMode = VK_SAMPLER_MIPMAP_MODE_NEAREST;
        sci.addressModeU = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
        sci.addressModeV = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
        sci.addressModeW = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
        sci.borderColor = VK_BORDER_COLOR_FLOAT_OPAQUE_BLACK;
        sci.minLod = 0.0f;
        sci.maxLod = 1.0f;
        r = vkCreateSampler(dev, &sci, NULL, &p->fb_sampler);
    }

    if (r != VK_SUCCESS) {
        if (mat_pool_map) vkUnmapMemory(dev, mat_pool_mem);
        if (mat_pool_mem != VK_NULL_HANDLE) vkFreeMemory(dev, mat_pool_mem, NULL);
        if (mat_pool != VK_NULL_HANDLE) vkDestroyBuffer(dev, mat_pool, NULL);
        if (frame_pool_map) vkUnmapMemory(dev, frame_pool_mem);
        if (frame_pool_mem != VK_NULL_HANDLE) vkFreeMemory(dev, frame_pool_mem, NULL);
        if (frame_pool != VK_NULL_HANDLE) vkDestroyBuffer(dev, frame_pool, NULL);
        if (light_pool_map) vkUnmapMemory(dev, light_pool_mem);
        if (light_pool_mem != VK_NULL_HANDLE) vkFreeMemory(dev, light_pool_mem, NULL);
        if (light_pool != VK_NULL_HANDLE) vkDestroyBuffer(dev, light_pool, NULL);
        if (p->fb_white_view != VK_NULL_HANDLE) vkDestroyImageView(dev, p->fb_white_view, NULL);
        if (p->fb_flat_view != VK_NULL_HANDLE) vkDestroyImageView(dev, p->fb_flat_view, NULL);
        if (p->fb_cube_view != VK_NULL_HANDLE) vkDestroyImageView(dev, p->fb_cube_view, NULL);
        if (p->fb_white != VK_NULL_HANDLE) vkDestroyImage(dev, p->fb_white, NULL);
        if (p->fb_flat != VK_NULL_HANDLE) vkDestroyImage(dev, p->fb_flat, NULL);
        if (p->fb_cube != VK_NULL_HANDLE) vkDestroyImage(dev, p->fb_cube, NULL);
        if (p->fb_white_mem != VK_NULL_HANDLE) vkFreeMemory(dev, p->fb_white_mem, NULL);
        if (p->fb_flat_mem != VK_NULL_HANDLE) vkFreeMemory(dev, p->fb_flat_mem, NULL);
        if (p->fb_cube_mem != VK_NULL_HANDLE) vkFreeMemory(dev, p->fb_cube_mem, NULL);
        if (pool != VK_NULL_HANDLE) vkDestroyDescriptorPool(dev, pool, NULL);
        if (layout != VK_NULL_HANDLE) vkDestroyPipelineLayout(dev, layout, NULL);
        if (set_layout != VK_NULL_HANDLE) {
            vkDestroyDescriptorSetLayout(dev, set_layout, NULL);
        }
        vkDestroyShaderModule(dev, vert_mod, NULL);
        vkDestroyShaderModule(dev, frag_mod, NULL);
        char msg[160];
        snprintf(msg, sizeof(msg), "mesh pipeline create: %s",
                 eng_render_result_str(r));
        eng__set_last_error(msg);
        memset(p, 0, sizeof(*p));
        return 0;
    }

    // Pipeline state: the triangle pass's fixed state (fill, no cull,
    // dynamic viewport/scissor, no blend) + depth state when the render
    // pass has one (issue #1 P1) + the engine mesh vertex input (the
    // shared helper: binding 0's 48-byte mesh format, plus binding 1's
    // skin attributes at vertex_input 2 — M3-T2, R-ANIM-2).
    VkPipelineVertexInputStateCreateInfo vi;
    VkVertexInputBindingDescription vbd[2];
    VkVertexInputAttributeDescription vad[6];
    eng_render_mesh_vi((int32_t)vertex_input, &vi, vbd, vad);
    VkPipelineInputAssemblyStateCreateInfo ia = {0};
    ia.sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO;
    ia.topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST;
    VkPipelineViewportStateCreateInfo vp = {0};
    vp.sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO;
    vp.viewportCount = 1;
    vp.scissorCount = 1;
    VkPipelineRasterizationStateCreateInfo rs = {0};
    rs.sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO;
    rs.polygonMode = VK_POLYGON_MODE_FILL;
    rs.cullMode = VK_CULL_MODE_NONE; // winding-agnostic (M0-T9 convention)
    rs.frontFace = VK_FRONT_FACE_COUNTER_CLOCKWISE;
    rs.lineWidth = 1.0f;
    VkPipelineMultisampleStateCreateInfo ms = {0};
    ms.sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO;
    ms.rasterizationSamples = VK_SAMPLE_COUNT_1_BIT;
    VkPipelineColorBlendAttachmentState blend_att = {0};
    blend_att.colorWriteMask = VK_COLOR_COMPONENT_R_BIT | VK_COLOR_COMPONENT_G_BIT
                             | VK_COLOR_COMPONENT_B_BIT | VK_COLOR_COMPONENT_A_BIT;
    VkPipelineColorBlendStateCreateInfo cbstate = {0};
    cbstate.sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO;
    // Depth-only passes (M2-T3a's shadow map) have no color attachment:
    // the blend state's attachment count must not exceed the render
    // pass's color attachment count, so it goes to 0 there.
    cbstate.attachmentCount = (rp->color_format != 0) ? 1 : 0;
    cbstate.pAttachments = &blend_att;
    // Depth (issue #1 P1): test + write, LESS, when the render pass has
    // a depth attachment. This is the actual fix for "rear triangles
    // overwrite the lit front" — culling alone would not resolve
    // intersecting objects, so the winding-agnostic no-cull convention
    // stays and depth does the work.
    VkPipelineDepthStencilStateCreateInfo ds = {0};
    ds.sType = VK_STRUCTURE_TYPE_PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO;
    ds.depthTestEnable = VK_TRUE;
    ds.depthWriteEnable = VK_TRUE;
    ds.depthCompareOp = VK_COMPARE_OP_LESS;
    VkDynamicState dyn_states[] = { VK_DYNAMIC_STATE_VIEWPORT,
                                    VK_DYNAMIC_STATE_SCISSOR };
    VkPipelineDynamicStateCreateInfo dyn = {0};
    dyn.sType = VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO;
    dyn.dynamicStateCount = 2;
    dyn.pDynamicStates = dyn_states;

    VkGraphicsPipelineCreateInfo pci;
    memset(&pci, 0, sizeof(pci));
    pci.sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO;
    pci.stageCount = 2;
    pci.pStages = stages;
    pci.pVertexInputState = &vi;
    pci.pInputAssemblyState = &ia;
    pci.pViewportState = &vp;
    pci.pRasterizationState = &rs;
    pci.pMultisampleState = &ms;
    pci.pColorBlendState = &cbstate;
    pci.pDepthStencilState = (rp->depth_format != 0) ? &ds : NULL;
    pci.pDynamicState = &dyn;
    pci.layout = layout;
    pci.renderPass = rp->rp;
    pci.subpass = 0;
    if (alpha_blend) eng_render_mesh_blend(&rs, &blend_att, &ds);
    r = vkCreateGraphicsPipelines(dev, VK_NULL_HANDLE, 1, &pci, NULL, &p->pipe);
    if (r != VK_SUCCESS) {
        vkDestroyShaderModule(dev, vert_mod, NULL);
        vkDestroyShaderModule(dev, frag_mod, NULL);
        if (mat_pool_map) vkUnmapMemory(dev, mat_pool_mem);
        if (mat_pool_mem != VK_NULL_HANDLE) vkFreeMemory(dev, mat_pool_mem, NULL);
        if (mat_pool != VK_NULL_HANDLE) vkDestroyBuffer(dev, mat_pool, NULL);
        if (frame_pool_map) vkUnmapMemory(dev, frame_pool_mem);
        if (frame_pool_mem != VK_NULL_HANDLE) vkFreeMemory(dev, frame_pool_mem, NULL);
        if (frame_pool != VK_NULL_HANDLE) vkDestroyBuffer(dev, frame_pool, NULL);
        if (light_pool_map) vkUnmapMemory(dev, light_pool_mem);
        if (light_pool_mem != VK_NULL_HANDLE) vkFreeMemory(dev, light_pool_mem, NULL);
        if (light_pool != VK_NULL_HANDLE) vkDestroyBuffer(dev, light_pool, NULL);
        if (p->fb_white_view != VK_NULL_HANDLE) vkDestroyImageView(dev, p->fb_white_view, NULL);
        if (p->fb_flat_view != VK_NULL_HANDLE) vkDestroyImageView(dev, p->fb_flat_view, NULL);
        if (p->fb_white != VK_NULL_HANDLE) vkDestroyImage(dev, p->fb_white, NULL);
        if (p->fb_flat != VK_NULL_HANDLE) vkDestroyImage(dev, p->fb_flat, NULL);
        if (p->fb_white_mem != VK_NULL_HANDLE) vkFreeMemory(dev, p->fb_white_mem, NULL);
        if (p->fb_flat_mem != VK_NULL_HANDLE) vkFreeMemory(dev, p->fb_flat_mem, NULL);
        if (p->fb_sampler != VK_NULL_HANDLE) vkDestroySampler(dev, p->fb_sampler, NULL);
        if (pool != VK_NULL_HANDLE) vkDestroyDescriptorPool(dev, pool, NULL);
        if (layout != VK_NULL_HANDLE) vkDestroyPipelineLayout(dev, layout, NULL);
        if (set_layout != VK_NULL_HANDLE) {
            vkDestroyDescriptorSetLayout(dev, set_layout, NULL);
        }
        char msg[160];
        snprintf(msg, sizeof(msg), "vkCreateGraphicsPipelines: %s",
                 eng_render_result_str(r));
        eng__set_last_error(msg);
        memset(p, 0, sizeof(*p));
        return 0;
    }

    // M2-T6: the shader modules stay alive for the lazily-created
    // LINE_LIST twin (eng_render_draw_mesh_ex modes 1/2) and die with
    // the pipeline; the render pass handle feeds the twin's depth/blend
    // state (same attachment kinds as the main pipeline).
    p->vert_mod = vert_mod;
    p->frag_mod = frag_mod;
    p->rp = render_pass;
    memcpy(p->vert_entry, vert_name, sizeof(p->vert_entry));
    memcpy(p->frag_entry, frag_name, sizeof(p->frag_entry));
    p->layout = layout;
    p->set_layout = set_layout;
    p->pool = pool;
    p->mat_pool = mat_pool;
    p->mat_pool_mem = mat_pool_mem;
    p->mat_pool_map = mat_pool_map;
    p->frame_pool = frame_pool;
    p->frame_pool_mem = frame_pool_mem;
    p->frame_pool_map = frame_pool_map;
    p->light_pool = light_pool;
    p->light_pool_mem = light_pool_mem;
    p->light_pool_map = light_pool_map;
    p->light_slice = light_slice;
    p->mat_slice = mat_slice;
    p->frame_slice = frame_slice;
    return (uint64_t)(slot + 1);
}

uint64_t eng_render_pipeline_mesh(uint64_t device, uint64_t render_pass,
                                  EngStr vert_spv, EngStr frag_spv,
                                  EngStr vert_entry, EngStr frag_entry,
                                  EngI64Slice bindings,
                                  int64_t push_size, int64_t vertex_input,
                                  int32_t normal_binding) {
    return eng_render_pipeline_mesh_impl(device, render_pass, vert_spv,
        frag_spv, vert_entry, frag_entry, bindings, push_size, vertex_input,
        normal_binding, 0);
}

uint64_t eng_render_pipeline_mesh_blend(uint64_t device, uint64_t render_pass,
                                        EngStr vert_spv, EngStr frag_spv,
                                        EngStr vert_entry, EngStr frag_entry,
                                        EngI64Slice bindings,
                                        int64_t push_size,
                                        int64_t vertex_input,
                                        int32_t normal_binding) {
    return eng_render_pipeline_mesh_impl(device, render_pass, vert_spv,
        frag_spv, vert_entry, frag_entry, bindings, push_size, vertex_input,
        normal_binding, 1);
}

void eng_render_pipeline_new_frame(uint64_t pipeline) {
    EngRenderPipeline* p = eng_render_find_pipe(pipeline);
    if (!p) return; // invalid handle: no-op (draw_mesh reports it)
    // Deferred to the next draw, which knows the frame: a second reset
    // inside one recording would rewind onto descriptor sets and uniform
    // slices the command buffer already references.
    p->reset_requested = 1;
}

// --- M2-T6 debug draws (R-REN-9: wireframe + bounds modes) ----------------------

// Frame stats (eng_render_stats_reset/get): flat process-wide counters
// (recording is single-threaded — see eng_render.h's note). M6's
// profiler resets once per frame and reads after the frame's draws.
static EngRenderStats g_stats = { 0, 0, 0 };

void eng_render_stats_reset(void) {
    g_stats.draw_calls = 0;
    g_stats.triangles = 0;
    g_stats.vertices = 0;
}

void eng_render_stats_get(EngRenderStats* out) {
    if (out) *out = g_stats;
}

// M7-T2 (R-NF-2): the device-memory counters (eng_render.h's note —
// monotonic cumulative-allocated, a conservative peak bound).
void eng_render_memory_stats(EngRenderMemoryStats* out) {
    if (out) {
        out->bytes = g_mem_bytes;
        out->allocations = g_mem_allocations;
    }
}

// The mesh pipeline's LINE_LIST twin (eng_render_draw_mesh_ex modes
// 1/2): same pipeline layout, shader modules and descriptor sets as
// the main pipeline — input assembly LINE_LIST instead of
// TRIANGLE_LIST is the ONLY state difference (topology is pipeline
// state, not draw state). Created lazily on the first debug draw; a
// pipeline that never draws in debug mode never pays for it. The depth
// + blend state mirrors the main pipeline's (the render pass's
// attachment kinds decide — same rp handle).
static VkResult eng_render_wire_twin(EngRenderPipeline* p) {
    if (p->wire_pipe != VK_NULL_HANDLE) return VK_SUCCESS;
    VkDevice dev = p->dev;
    EngRenderPass* rp = eng_render_find_rp(p->rp);
    if (!rp) return VK_ERROR_INITIALIZATION_FAILED;

    // The engine mesh vertex layout (the shared helper — pipeline_mesh's
    // state verbatim, skin binding included at vertex_input 2: the twin
    // draws the same buffers, and the skin buffer's 8 zero-filled corner
    // entries keep the debug geometry's skin attributes in bounds).
    VkPipelineVertexInputStateCreateInfo vi;
    VkVertexInputBindingDescription vbd[2];
    VkVertexInputAttributeDescription vad[6];
    eng_render_mesh_vi(p->has_vertex_input, &vi, vbd, vad);
    VkPipelineInputAssemblyStateCreateInfo ia = {0};
    ia.sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO;
    ia.topology = VK_PRIMITIVE_TOPOLOGY_LINE_LIST; // the one difference
    VkPipelineViewportStateCreateInfo vp = {0};
    vp.sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO;
    vp.viewportCount = 1;
    vp.scissorCount = 1;
    VkPipelineRasterizationStateCreateInfo rs = {0};
    rs.sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO;
    rs.polygonMode = VK_POLYGON_MODE_FILL; // lines: polygon mode is moot
    rs.cullMode = VK_CULL_MODE_NONE;       // winding-agnostic, as main
    rs.frontFace = VK_FRONT_FACE_COUNTER_CLOCKWISE;
    rs.lineWidth = 1.0f;
    VkPipelineMultisampleStateCreateInfo ms = {0};
    ms.sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO;
    ms.rasterizationSamples = VK_SAMPLE_COUNT_1_BIT;
    VkPipelineColorBlendAttachmentState blend_att = {0};
    blend_att.colorWriteMask = VK_COLOR_COMPONENT_R_BIT | VK_COLOR_COMPONENT_G_BIT
                             | VK_COLOR_COMPONENT_B_BIT | VK_COLOR_COMPONENT_A_BIT;
    VkPipelineColorBlendStateCreateInfo cbstate = {0};
    cbstate.sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO;
    cbstate.attachmentCount = (rp->color_format != 0) ? 1 : 0;
    cbstate.pAttachments = &blend_att;
    VkPipelineDepthStencilStateCreateInfo ds = {0};
    ds.sType = VK_STRUCTURE_TYPE_PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO;
    ds.depthTestEnable = VK_TRUE;
    ds.depthWriteEnable = VK_TRUE;
    ds.depthCompareOp = VK_COMPARE_OP_LESS;
    VkDynamicState dyn_states[] = { VK_DYNAMIC_STATE_VIEWPORT,
                                    VK_DYNAMIC_STATE_SCISSOR };
    VkPipelineDynamicStateCreateInfo dyn = {0};
    dyn.sType = VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO;
    dyn.dynamicStateCount = 2;
    dyn.pDynamicStates = dyn_states;

    VkPipelineShaderStageCreateInfo stages[2] = {{0}, {0}};
    stages[0].sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
    stages[0].stage = VK_SHADER_STAGE_VERTEX_BIT;
    stages[0].module = p->vert_mod;
    stages[0].pName = p->vert_entry;
    stages[1].sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
    stages[1].stage = VK_SHADER_STAGE_FRAGMENT_BIT;
    stages[1].module = p->frag_mod;
    stages[1].pName = p->frag_entry;
    VkGraphicsPipelineCreateInfo pci;
    memset(&pci, 0, sizeof(pci));
    pci.sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO;
    pci.stageCount = 2;
    pci.pStages = stages;
    pci.pVertexInputState = &vi;
    pci.pInputAssemblyState = &ia;
    pci.pViewportState = &vp;
    pci.pRasterizationState = &rs;
    pci.pMultisampleState = &ms;
    pci.pColorBlendState = &cbstate;
    pci.pDepthStencilState = (rp->depth_format != 0) ? &ds : NULL;
    pci.pDynamicState = &dyn;
    pci.layout = p->layout;
    pci.renderPass = rp->rp;
    pci.subpass = 0;
    if (p->alpha_blend) eng_render_mesh_blend(&rs, &blend_att, &ds);
    return vkCreateGraphicsPipelines(dev, VK_NULL_HANDLE, 1, &pci, NULL,
                                     &p->wire_pipe);
}

// M2-T6: eng_render_draw_mesh's body, with the debug-draw mode. The
// geometry selection happens at record time (below); every other check
// and write is shared. eng_render_draw_mesh == mode ENG_DRAW_SOLID.
static int32_t eng_render_draw_mesh_mode(uint64_t swapchain,
                                         uint64_t pipeline, uint64_t mesh,
                                         int32_t mode,
                                         EngF32Slice material,
                                         EngF32Slice frame,
                                         EngU64Slice textures,
                                         EngU64Slice samplers,
                                         EngF32Slice world,
                                         EngF32Slice lights) {
    if (mode != ENG_DRAW_SOLID && mode != ENG_DRAW_WIREFRAME &&
        mode != ENG_DRAW_BOUNDS && mode != ENG_DRAW_LINES) {
        eng__set_last_error("draw mode out of range "
                            "(ENG_DRAW_SOLID/WIREFRAME/BOUNDS/LINES)");
        return ENG_ERR_BAD_ARG;
    }
    const char* why = NULL;
    VkCommandBuffer cb = eng_render_frame_cb(swapchain, &why);
    EngRenderPipeline* p = eng_render_find_pipe(pipeline);
    if (!cb || !p) {
        eng__set_last_error(!cb ? why : "invalid pipeline handle");
        return ENG_ERR_BAD_ARG;
    }
    if (!p->is_mesh) {
        eng__set_last_error("pipeline is not a mesh pipeline "
                            "(eng_render_pipeline_mesh)");
        return ENG_ERR_BAD_ARG;
    }
    EngRenderMesh* m = eng_render_find_mesh(mesh);
    if (!m) {
        eng__set_last_error("invalid mesh handle");
        return ENG_ERR_BAD_ARG;
    }
    if (m->pending) {
        eng__set_last_error("mesh upload not waited (eng_render_mesh_wait)");
        return ENG_ERR_BAD_ARG;
    }
    if (m->index_count <= 0) {
        eng__set_last_error("mesh has no indices");
        return ENG_ERR_BAD_ARG;
    }
    if (p->has_vertex_input == 2 && !m->skin_vbo) {
        eng__set_last_error("pipeline expects skin attributes; mesh has "
                            "no skin buffer (eng_render_mesh_create_skin)");
        return ENG_ERR_BAD_ARG;
    }
    if (mode == ENG_DRAW_WIREFRAME && m->wf_index_count <= 0) {
        eng__set_last_error("mesh has no wireframe indices "
                            "(no complete triangle in the index list)");
        return ENG_ERR_BAD_ARG;
    }
    if (!material.data || material.len * 4 != p->mat_size) {
        char msg[160];
        snprintf(msg, sizeof(msg),
                 "material floats %lld != block size %lld bytes",
                 (long long)(material.data ? material.len : 0),
                 (long long)p->mat_size);
        eng__set_last_error(msg);
        return ENG_ERR_BAD_ARG;
    }
    if (!frame.data || frame.len * 4 != p->frame_size) {
        char msg[160];
        snprintf(msg, sizeof(msg),
                 "frame floats %lld != block size %lld bytes",
                 (long long)(frame.data ? frame.len : 0),
                 (long long)p->frame_size);
        eng__set_last_error(msg);
        return ENG_ERR_BAD_ARG;
    }
    if (textures.len != p->n_tex || samplers.len != p->n_samp) {
        eng__set_last_error("texture/sampler handle list size != binding count");
        return ENG_ERR_BAD_ARG;
    }
    // Issue #2 (same class as draw_sky's): a sized list with a null
    // data pointer must fail here, not crash in the resolve loops
    // below (a zero-length list is fine — nothing to index).
    if ((textures.len != 0 && !textures.data) ||
        (samplers.len != 0 && !samplers.data)) {
        eng__set_last_error("texture/sampler handle list pointer is null");
        return ENG_ERR_BAD_ARG;
    }
    if (p->push_size > 0) {
        if (!world.data || world.len * 4 != p->push_size) {
            eng__set_last_error("world floats != push-constant size");
            return ENG_ERR_BAD_ARG;
        }
    } else if (world.data) {
        eng__set_last_error("pipeline has no push constants; world must be empty");
        return ENG_ERR_BAD_ARG;
    }
    // M2-T1 (R-REN-5): the storage-buffer block (the per-view light
    // list). Pipelines with a storage binding require the exact block
    // (light_size bytes); those without require an empty list. len is
    // authoritative (a zero-length list may carry any data pointer).
    if (p->light_size > 0) {
        if (!lights.data || lights.len * 4 != p->light_size) {
            char msg[160];
            snprintf(msg, sizeof(msg),
                     "light-list floats %lld != block size %lld bytes",
                     (long long)(lights.data ? lights.len : 0),
                     (long long)p->light_size);
            eng__set_last_error(msg);
            return ENG_ERR_BAD_ARG;
        }
    } else if (lights.len != 0) {
        eng__set_last_error("pipeline has no storage binding; lights must be empty");
        return ENG_ERR_BAD_ARG;
    }
    // The frame slot this draw's sets + uniform slices live on (issue
    // #1 P1): the frame window is open (cb checked above), but query it
    // explicitly — the slot indexes every per-frame resource below.
    int32_t slot = eng_vk_raw_frame_slot(swapchain);
    if (slot < 0 || slot >= ENG_VK_FRAMES_IN_FLIGHT) {
        eng__set_last_error("draw_mesh outside the frame window");
        return ENG_ERR_BAD_ARG;
    }
    // Apply a pending new_frame. The CPU records frames in order, so the
    // slot being recorded had its cursor consumed by a frame begin_frame
    // has since waited for (issue #1 P1).
    int64_t frame_index = eng_vk_raw_frame_index(swapchain);
    if (p->reset_requested) {
        if (p->drawn_swapchain != swapchain || p->drawn_frame != frame_index) {
            for (int32_t s = 0; s < ENG_VK_FRAMES_IN_FLIGHT; s++) {
                p->cursor[s] = 0;
            }
        }
        p->reset_requested = 0;
    }
    p->drawn_swapchain = swapchain;
    p->drawn_frame = frame_index;
    if (p->cursor[slot] >= ENG_RENDER_MAX_DRAW_SETS) {
        char msg[128];
        snprintf(msg, sizeof(msg),
                 "draw-set budget exceeded (%d per frame per slot; "
                 "eng_render_pipeline_new_frame per frame)",
                 ENG_RENDER_MAX_DRAW_SETS);
        eng__set_last_error(msg);
        return ENG_ERR_BAD_ARG;
    }
    int32_t cursor = p->cursor[slot];
    VkDescriptorSet dset = p->dset[slot][cursor];
    // Pool layout: [slot][draw], alignment-padded slices.
    int64_t mat_off = ((int64_t)slot * ENG_RENDER_MAX_DRAW_SETS + cursor)
                      * p->mat_slice;
    int64_t frame_off = ((int64_t)slot * ENG_RENDER_MAX_DRAW_SETS + cursor)
                        * p->frame_slice;
    int64_t light_off = ((int64_t)slot * ENG_RENDER_MAX_DRAW_SETS + cursor)
                        * p->light_slice;

    // Resolve texture views + samplers (0 = the pipeline fallbacks).
    // M1-T10: cube slots resolve to the cube fallback and validate that
    // a nonzero handle really is a cubemap (and vice versa) — a 2D view
    // sampled as TextureCube (or the reverse) is undefined behavior the
    // validation layers would only catch at draw time.
    VkDescriptorImageInfo tinfo[ENG_RENDER_MAX_BINDINGS];
    VkDescriptorImageInfo sinfo[ENG_RENDER_MAX_BINDINGS];
    memset(tinfo, 0, sizeof(tinfo));
    memset(sinfo, 0, sizeof(sinfo));
    for (int32_t i = 0; i < p->n_tex; i++) {
        uint64_t h = textures.data[i];
        if (h == 0) {
            tinfo[i].imageView = p->tex_cube[i]
                                     ? p->fb_cube_view
                                     : (p->normal_binding == p->tex_bind[i])
                                           ? p->fb_flat_view : p->fb_white_view;
        } else {
            EngRenderTexture* t = eng_render_find_tex(h);
            if (!t) {
                eng__set_last_error("invalid texture handle in draw list");
                return ENG_ERR_BAD_ARG;
            }
            if (t->pending) {
                eng__set_last_error("texture upload not waited "
                                    "(eng_render_texture_wait)");
                return ENG_ERR_BAD_ARG;
            }
            if (t->is_cube != p->tex_cube[i]) {
                eng__set_last_error(p->tex_cube[i]
                    ? "binding expects a cubemap; handle is a 2D texture"
                    : "binding expects a 2D texture; handle is a cubemap");
                return ENG_ERR_BAD_ARG;
            }
            tinfo[i].imageView = t->view;
        }
        tinfo[i].imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    }
    for (int32_t i = 0; i < p->n_samp; i++) {
        uint64_t h = samplers.data[i];
        if (h == 0) {
            sinfo[i].sampler = p->fb_sampler;
        } else {
            EngRenderSampler* s = eng_render_find_samp(h);
            if (!s) {
                eng__set_last_error("invalid sampler handle in draw list");
                return ENG_ERR_BAD_ARG;
            }
            sinfo[i].sampler = s->s;
        }
    }

    // Write the draw's descriptor set: material + frame uniform buffers
    // (this slot's slices of the two pools), texture views, samplers —
    // one vkUpdateDescriptorSets. The buffer writes are host-side before
    // end_frame's submit, into the frame slot's own state (issue #1 P1):
    // an in-flight frame's slot is never touched, and this slot comes
    // back around only after eng_vk's begin_frame waited its fence.
    VkWriteDescriptorSet writes[3 + 2 * ENG_RENDER_MAX_BINDINGS];
    // Zero-init: every field we don't set below (dstArrayElement in
    // particular) must be 0 — stack garbage there makes the driver index
    // descriptors at a wild offset (segfault inside vkUpdateDescriptorSets).
    memset(writes, 0, sizeof(writes));
    int nw = 0;
    // mbi/fbi/lbi live at function scope: writes[] holds pointers into
    // them until the vkUpdateDescriptorSets below — a block-scoped
    // descriptor-info variable leaves vkUpdateDescriptorSets reading a
    // dead stack slot (garbage VkBuffer handle -> segfault in the driver).
    VkDescriptorBufferInfo mbi, fbi, lbi;
    memset(&mbi, 0, sizeof(mbi));
    mbi.buffer = p->mat_pool;
    mbi.offset = (VkDeviceSize)mat_off;
    mbi.range = (VkDeviceSize)p->mat_size;
    memset(&fbi, 0, sizeof(fbi));
    fbi.buffer = p->frame_pool;
    fbi.offset = (VkDeviceSize)frame_off;
    fbi.range = (VkDeviceSize)p->frame_size;
    memset(&lbi, 0, sizeof(lbi));
    lbi.buffer = p->light_pool;
    lbi.offset = (VkDeviceSize)light_off;
    lbi.range = (VkDeviceSize)p->light_size;
    memcpy((char*)p->mat_pool_map + (size_t)mat_off,
           material.data, (size_t)p->mat_size);
    memcpy((char*)p->frame_pool_map + (size_t)frame_off,
           frame.data, (size_t)p->frame_size);
    if (p->light_size > 0) {
        memcpy((char*)p->light_pool_map + (size_t)light_off,
               lights.data, (size_t)p->light_size);
    }

    writes[nw].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
    writes[nw].dstSet = dset;
    writes[nw].dstBinding = (uint32_t)p->mat_binding;
    writes[nw].descriptorType = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER;
    writes[nw].descriptorCount = 1;
    writes[nw].pBufferInfo = &mbi;
    nw++;
    writes[nw].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
    writes[nw].dstSet = dset;
    writes[nw].dstBinding = (uint32_t)p->frame_binding;
    writes[nw].descriptorType = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER;
    writes[nw].descriptorCount = 1;
    writes[nw].pBufferInfo = &fbi;
    nw++;
    if (p->light_size > 0) {
        // M2-T1: the storage-buffer block (light list) — this draw's
        // slice of the light pool, same (slot, cursor) indexing.
        writes[nw].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
        writes[nw].dstSet = dset;
        writes[nw].dstBinding = (uint32_t)p->light_binding;
        writes[nw].descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
        writes[nw].descriptorCount = 1;
        writes[nw].pBufferInfo = &lbi;
        nw++;
    }
    for (int32_t i = 0; i < (getenv("ENG_DBG_NOTEX") ? 0 : p->n_tex); i++) {
        writes[nw].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
        writes[nw].dstSet = dset;
        writes[nw].dstBinding = (uint32_t)p->tex_bind[i];
        writes[nw].descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE;
        writes[nw].descriptorCount = 1;
        writes[nw].pImageInfo = &tinfo[i];
        nw++;
    }
    for (int32_t i = 0; i < (getenv("ENG_DBG_NOSAMP") ? 0 : p->n_samp); i++) {
        writes[nw].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
        writes[nw].dstSet = dset;
        writes[nw].dstBinding = (uint32_t)p->samp_bind[i];
        writes[nw].descriptorType = VK_DESCRIPTOR_TYPE_SAMPLER;
        writes[nw].descriptorCount = 1;
        writes[nw].pImageInfo = &sinfo[i];
        nw++;
    }
    vkUpdateDescriptorSets(p->dev, (uint32_t)nw, &writes[0], 0, NULL);

    // Record the draw. The debug modes rasterize lines through the
    // pipeline's LINE_LIST twin (created lazily; the shader modules it
    // needs stayed alive from pipeline_mesh); the geometry is the
    // wireframe edge list (mode 1), the AABB box (mode 2) or the mesh's
    // own index list as line pairs (mode 3, the raw debug_lines
    // primitive) — all over the same vertex buffer, so the vertex state
    // is untouched.
    VkPipeline pipe = p->pipe;
    if (mode != ENG_DRAW_SOLID) {
        VkResult tr = eng_render_wire_twin(p);
        if (tr != VK_SUCCESS) {
            char msg[160];
            snprintf(msg, sizeof(msg), "wireframe twin: %s",
                     eng_render_result_str(tr));
            eng__set_last_error(msg);
            return ENG_ERR_VK_CALL;
        }
        pipe = p->wire_pipe;
    }
    vkCmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, pipe);
    if (p->has_vertex_input) {
        VkBuffer vb = m->vbo;
        VkDeviceSize voff = 0;
        vkCmdBindVertexBuffers(cb, 0, 1, &vb, &voff);
        if (p->has_vertex_input == 2) {
            // M3-T2 (R-ANIM-2): binding 1 = the skin-attribute buffer
            // (validated above: a skin-input pipeline's mesh always has
            // one; the 8 zero-filled corner entries cover the debug
            // geometry's extra vertices).
            VkBuffer sb = m->skin_vbo;
            vkCmdBindVertexBuffers(cb, 1, 1, &sb, &voff);
        }
        VkBuffer ib = m->ibo;
        if (mode == ENG_DRAW_WIREFRAME) ib = m->wf_ibo;
        if (mode == ENG_DRAW_BOUNDS) ib = m->bnd_ibo;
        vkCmdBindIndexBuffer(cb, ib, 0, VK_INDEX_TYPE_UINT32);
    }
    vkCmdBindDescriptorSets(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, p->layout,
                            0, 1, &dset, 0, NULL);
    if (p->push_size > 0) {
        vkCmdPushConstants(cb, p->layout,
                           VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT,
                           0, (uint32_t)p->push_size, world.data);
    }
    uint32_t idx_count = (uint32_t)m->index_count;
    if (mode == ENG_DRAW_WIREFRAME) idx_count = (uint32_t)m->wf_index_count;
    if (mode == ENG_DRAW_BOUNDS) idx_count = 24; // the 12 box edges
    vkCmdDrawIndexed(cb, idx_count, 1, 0, 0, 0);
    // M2-T6 stats (R-REN-9's draw counters — the M6 profiler's data):
    // every recorded draw counts; triangles only from solid draws (the
    // line modes rasterize vertices and draw calls, not triangles).
    g_stats.draw_calls += 1;
    g_stats.vertices += (mode == ENG_DRAW_BOUNDS)
                            ? 24
                            : (mode == ENG_DRAW_WIREFRAME
                                   ? m->wf_index_count
                                   : m->index_count);
    if (mode == ENG_DRAW_SOLID) g_stats.triangles += m->index_count / 3;
    p->cursor[slot] = cursor + 1;
    return ENG_OK;
}

int32_t eng_render_draw_mesh(uint64_t swapchain, uint64_t pipeline,
                             uint64_t mesh, EngF32Slice material,
                             EngF32Slice frame, EngU64Slice textures,
                             EngU64Slice samplers, EngF32Slice world,
                             EngF32Slice lights) {
    return eng_render_draw_mesh_mode(swapchain, pipeline, mesh,
                                     ENG_DRAW_SOLID, material, frame,
                                     textures, samplers, world, lights);
}

int32_t eng_render_draw_mesh_ex(uint64_t swapchain, uint64_t pipeline,
                                uint64_t mesh, int32_t mode,
                                EngF32Slice material, EngF32Slice frame,
                                EngU64Slice textures,
                                EngU64Slice samplers, EngF32Slice world,
                                EngF32Slice lights) {
    return eng_render_draw_mesh_mode(swapchain, pipeline, mesh, mode,
                                     material, frame, textures, samplers,
                                     world, lights);
}

// --- M1-T9 sky pipeline + full-screen draws ---------------------------------------

uint64_t eng_render_pipeline_sky(uint64_t device, uint64_t render_pass,
                                 EngStr vert_spv, EngStr frag_spv,
                                 EngStr vert_entry, EngStr frag_entry,
                                 EngI64Slice bindings) {
    VkDevice dev = eng_vk_raw_device(device);
    EngRenderPass* rp = eng_render_find_rp(render_pass);
    if (!dev || !rp) {
        eng__set_last_error("invalid device or render pass");
        return 0;
    }
    if (!vert_spv.data || vert_spv.len <= 0 ||
        !frag_spv.data || frag_spv.len <= 0) {
        eng__set_last_error("empty SPIR-V stage");
        return 0;
    }
    if (!vert_entry.data || vert_entry.len <= 0 ||
        !frag_entry.data || frag_entry.len <= 0) {
        eng__set_last_error("empty entry-point name");
        return 0;
    }
    // Same flat (binding, kind, size) i64 triple spec as the mesh path.
    int64_t binding_count = bindings.len / 3;
    if (bindings.len % 3 != 0) {
        eng__set_last_error("binding spec length is not a multiple of 3");
        return 0;
    }
    if (binding_count < 1 || binding_count > ENG_RENDER_MAX_BINDINGS) {
        eng__set_last_error("binding_count out of range");
        return 0;
    }
    if (!bindings.data) {
        eng__set_last_error("bindings null with nonzero binding_count");
        return 0;
    }

    // Validation: exactly one uniform buffer (the sky block) + matching
    // texture/sampler counts (draw_sky pairs the handle lists with them
    // in binding order, like draw_mesh).
    int n_ub = 0, n_tex = 0, n_samp = 0;
    int32_t ub_binding = -1;
    int64_t ub_size = 0;
    int32_t b_binding[ENG_RENDER_MAX_BINDINGS];
    int32_t b_kind[ENG_RENDER_MAX_BINDINGS];
    int64_t b_size[ENG_RENDER_MAX_BINDINGS];
    for (int32_t i = 0; i < binding_count; i++) {
        b_binding[i] = (int32_t)bindings.data[3 * i];
        b_kind[i] = (int32_t)bindings.data[3 * i + 1];
        b_size[i] = bindings.data[3 * i + 2];
        if (b_binding[i] < 0 || b_binding[i] >= ENG_RENDER_MAX_BINDINGS) {
            eng__set_last_error("binding index out of range");
            return 0;
        }
        if (b_kind[i] == ENG_RENDER_BIND_UNIFORM) {
            if (b_size[i] <= 0 || (b_size[i] % 4) != 0) {
                eng__set_last_error("uniform binding size must be a positive multiple of 4");
                return 0;
            }
            if (n_ub >= 1) {
                eng__set_last_error("sky pipeline takes exactly one uniform "
                                    "buffer (the sky block)");
                return 0;
            }
            ub_binding = b_binding[i];
            ub_size = b_size[i];
            n_ub++;
        } else if (b_kind[i] == ENG_RENDER_BIND_TEXTURE ||
                   b_kind[i] == ENG_RENDER_BIND_TEXTURE_CUBE) {
            n_tex++;
        } else if (b_kind[i] == ENG_RENDER_BIND_SAMPLER) {
            n_samp++;
        } else {
            eng__set_last_error("unknown binding kind");
            return 0;
        }
    }
    if (n_ub != 1) {
        eng__set_last_error("sky pipeline needs exactly one uniform buffer");
        return 0;
    }
    if (n_tex != n_samp) {
        eng__set_last_error("texture and sampler binding counts differ");
        return 0;
    }

    int slot = -1;
    for (int i = 0; i < ENG_RENDER_MAX_PIPES; i++) {
        if (!g_pipe[i].used) { slot = i; break; }
    }
    if (slot < 0) {
        eng__set_last_error("pipeline table full (ENG_RENDER_MAX_PIPES)");
        return 0;
    }
    EngRenderPipeline* p = &g_pipe[slot];
    memset(p, 0, sizeof(*p));
    p->used = 1;
    p->dev = dev;
    p->is_sky = 1;
    p->sky_binding = ub_binding;
    p->sky_size = ub_size;
    {
        int ti = 0, si = 0;
        for (int32_t i = 0; i < binding_count; i++) {
            if (b_kind[i] == ENG_RENDER_BIND_TEXTURE ||
                b_kind[i] == ENG_RENDER_BIND_TEXTURE_CUBE) {
                p->tex_bind[ti] = b_binding[i];
                p->tex_cube[ti] = (b_kind[i] == ENG_RENDER_BIND_TEXTURE_CUBE);
                ti++;
            } else if (b_kind[i] == ENG_RENDER_BIND_SAMPLER) {
                p->samp_bind[si++] = b_binding[i];
            }
        }
        p->n_tex = ti;
        p->n_samp = si;
    }

    VkResult r = VK_SUCCESS;
    VkShaderModule vert_mod = VK_NULL_HANDLE, frag_mod = VK_NULL_HANDLE;
    VkDescriptorSetLayout set_layout = VK_NULL_HANDLE;
    VkPipelineLayout layout = VK_NULL_HANDLE;
    VkDescriptorPool pool = VK_NULL_HANDLE;
    VkBuffer sky_pool = VK_NULL_HANDLE;
    VkDeviceMemory sky_pool_mem = VK_NULL_HANDLE;
    void* sky_pool_map = NULL;

    // Shader modules + entry points (the render_bindings *_ENTRY names).
    {
        VkShaderModuleCreateInfo ci;
        memset(&ci, 0, sizeof(ci));
        ci.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO;
        ci.codeSize = (size_t)vert_spv.len;
        ci.pCode = (const uint32_t*)vert_spv.data;
        r = vkCreateShaderModule(dev, &ci, NULL, &vert_mod);
    }
    if (r == VK_SUCCESS) {
        VkShaderModuleCreateInfo ci;
        memset(&ci, 0, sizeof(ci));
        ci.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO;
        ci.codeSize = (size_t)frag_spv.len;
        ci.pCode = (const uint32_t*)frag_spv.data;
        r = vkCreateShaderModule(dev, &ci, NULL, &frag_mod);
    }
    if (r != VK_SUCCESS) {
        if (vert_mod != VK_NULL_HANDLE) vkDestroyShaderModule(dev, vert_mod, NULL);
        if (frag_mod != VK_NULL_HANDLE) vkDestroyShaderModule(dev, frag_mod, NULL);
        char msg[160];
        snprintf(msg, sizeof(msg),
                 "vkCreateShaderModule: %s (SPIR-V corrupt or wrong stage?)",
                 eng_render_result_str(r));
        eng__set_last_error(msg);
        memset(p, 0, sizeof(*p));
        return 0;
    }
    char vert_name[64], frag_name[64];
    if (vert_entry.len >= (int64_t)sizeof(vert_name) ||
        frag_entry.len >= (int64_t)sizeof(frag_name)) {
        vkDestroyShaderModule(dev, vert_mod, NULL);
        vkDestroyShaderModule(dev, frag_mod, NULL);
        eng__set_last_error("entry-point name too long");
        memset(p, 0, sizeof(*p));
        return 0;
    }
    memcpy(vert_name, vert_entry.data, (size_t)vert_entry.len);
    vert_name[vert_entry.len] = '\0';
    memcpy(frag_name, frag_entry.data, (size_t)frag_entry.len);
    frag_name[frag_entry.len] = '\0';

    VkPipelineShaderStageCreateInfo stages[2] = {{0}, {0}};
    stages[0].sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
    stages[0].stage = VK_SHADER_STAGE_VERTEX_BIT;
    stages[0].module = vert_mod;
    stages[0].pName = vert_name;
    stages[1].sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
    stages[1].stage = VK_SHADER_STAGE_FRAGMENT_BIT;
    stages[1].module = frag_mod;
    stages[1].pName = frag_name;

    // Descriptor set layout: one binding per spec entry, declared for
    // both stages (the mesh path's safe-direction convention).
    {
        VkDescriptorSetLayoutBinding slbs[ENG_RENDER_MAX_BINDINGS];
        memset(slbs, 0, sizeof(slbs));
        for (int32_t i = 0; i < binding_count; i++) {
            slbs[i].binding = (uint32_t)b_binding[i];
            // A cubemap slot is a SAMPLED_IMAGE descriptor too (the
            // image view's type is what makes it one — mesh path note).
            slbs[i].descriptorType =
                b_kind[i] == ENG_RENDER_BIND_UNIFORM
                    ? VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER
                : b_kind[i] == ENG_RENDER_BIND_SAMPLER
                    ? VK_DESCRIPTOR_TYPE_SAMPLER
                    : VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE;
            slbs[i].descriptorCount = 1;
            slbs[i].stageFlags = VK_SHADER_STAGE_VERTEX_BIT
                               | VK_SHADER_STAGE_FRAGMENT_BIT;
        }
        VkDescriptorSetLayoutCreateInfo slci;
        memset(&slci, 0, sizeof(slci));
        slci.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO;
        slci.bindingCount = (uint32_t)binding_count;
        slci.pBindings = slbs;
        r = vkCreateDescriptorSetLayout(dev, &slci, NULL, &set_layout);
    }

    // Pipeline layout: set 0 only (the sky pass has no push constants).
    if (r == VK_SUCCESS) {
        VkPipelineLayoutCreateInfo plci;
        memset(&plci, 0, sizeof(plci));
        plci.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
        plci.setLayoutCount = 1;
        plci.pSetLayouts = &set_layout;
        r = vkCreatePipelineLayout(dev, &plci, NULL, &layout);
    }

    // Descriptor pool: one set per frames-in-flight slot (the sky is one
    // draw per frame — no per-draw cursor; sets[] holds them).
    const int32_t total_sets = ENG_VK_FRAMES_IN_FLIGHT;
    if (r == VK_SUCCESS) {
        VkDescriptorPoolSize dps[3];
        int nd = 0;
        dps[nd].type = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER;
        dps[nd].descriptorCount = (uint32_t)total_sets;
        nd++;
        if (n_tex > 0) {
            dps[nd].type = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE;
            dps[nd].descriptorCount = (uint32_t)(n_tex * total_sets);
            nd++;
        }
        if (n_samp > 0) {
            dps[nd].type = VK_DESCRIPTOR_TYPE_SAMPLER;
            dps[nd].descriptorCount = (uint32_t)(n_samp * total_sets);
            nd++;
        }
        VkDescriptorPoolCreateInfo dpci;
        memset(&dpci, 0, sizeof(dpci));
        dpci.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO;
        dpci.maxSets = (uint32_t)total_sets;
        dpci.poolSizeCount = (uint32_t)nd;
        dpci.pPoolSizes = dps;
        r = vkCreateDescriptorPool(dev, &dpci, NULL, &pool);
    }
    if (r == VK_SUCCESS) {
        VkDescriptorSetLayout layouts[ENG_VK_FRAMES_IN_FLIGHT];
        for (int32_t i = 0; i < total_sets; i++) {
            layouts[i] = set_layout;
        }
        VkDescriptorSetAllocateInfo dsai;
        memset(&dsai, 0, sizeof(dsai));
        dsai.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO;
        dsai.descriptorPool = pool;
        dsai.descriptorSetCount = (uint32_t)total_sets;
        dsai.pSetLayouts = layouts;
    r = vkAllocateDescriptorSets(dev, &dsai, p->sets);
    }

    // Uniform-buffer pool: SLOTS x sky_slice host-visible slices (the
    // stride is padded to minUniformBufferOffsetAlignment like the mesh
    // pools, so every slot offset is aligned).
    int64_t ubo_align = eng_render_ubo_align(device);
    int64_t sky_slice = eng_render_align_up(ub_size, ubo_align);
    int64_t sky_pool_size = (int64_t)ENG_VK_FRAMES_IN_FLIGHT * sky_slice;
    if (r == VK_SUCCESS) {
        VkBufferCreateInfo bci;
        memset(&bci, 0, sizeof(bci));
        bci.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
        bci.size = (VkDeviceSize)sky_pool_size;
        bci.usage = VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT;
        r = vkCreateBuffer(dev, &bci, NULL, &sky_pool);
    }
    if (r == VK_SUCCESS) {
        r = eng_render_alloc_uniform_mem(device, dev, sky_pool,
                                         sky_pool_size,
                                         &sky_pool_mem, &sky_pool_map);
    }

    // Fallbacks (ADR-06): white sRGB 1x1 for empty texture slots + the
    // default linear clamp sampler for empty sampler slots. M1-T10:
    // cube bindings (the skybox cubemap path) get a 1x1 WHITE cube —
    // the same blank-canvas identity as the 2D fallback.
    if (r == VK_SUCCESS) {
        static const uint8_t white[4] = { 255, 255, 255, 255 };
        r = eng_render_make_fallback(device, dev, VK_FORMAT_R8G8B8A8_SRGB,
                                     white, 0, &p->fb_white, &p->fb_white_mem,
                                     &p->fb_white_view);
    }
    int32_t has_cube = 0;
    for (int32_t i = 0; i < p->n_tex && !has_cube; i++) has_cube = p->tex_cube[i];
    if (r == VK_SUCCESS && has_cube) {
        static const uint8_t white[4] = { 255, 255, 255, 255 };
        r = eng_render_make_fallback(device, dev, VK_FORMAT_R8G8B8A8_SRGB,
                                     white, 1, &p->fb_cube, &p->fb_cube_mem,
                                     &p->fb_cube_view);
    }
    if (r == VK_SUCCESS) {
        VkSamplerCreateInfo sci;
        memset(&sci, 0, sizeof(sci));
        sci.sType = VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO;
        sci.magFilter = VK_FILTER_LINEAR;
        sci.minFilter = VK_FILTER_LINEAR;
        sci.mipmapMode = VK_SAMPLER_MIPMAP_MODE_NEAREST;
        sci.addressModeU = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
        sci.addressModeV = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
        sci.addressModeW = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
        sci.borderColor = VK_BORDER_COLOR_FLOAT_OPAQUE_BLACK;
        sci.minLod = 0.0f;
        sci.maxLod = 1.0f;
        r = vkCreateSampler(dev, &sci, NULL, &p->fb_sampler);
    }

    // Initial per-slot descriptor writes: UBO -> the slot's slice,
    // textures -> the fallback (2D white, or the white cube for cube
    // slots), samplers -> the default sampler.
    // draw_sky rewrites the image/sampler entries per draw (the UBO
    // entry is static — the slice contents are what change).
    if (r == VK_SUCCESS) {
        VkWriteDescriptorSet writes[1 + 2 * ENG_RENDER_MAX_BINDINGS];
        memset(writes, 0, sizeof(writes));
        VkDescriptorBufferInfo bi;
        memset(&bi, 0, sizeof(bi));
        bi.buffer = sky_pool;
        bi.range = (VkDeviceSize)ub_size;
        VkDescriptorImageInfo ti;
        memset(&ti, 0, sizeof(ti));
        ti.imageView = p->fb_white_view;
        ti.imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
        VkDescriptorImageInfo tinfo_cube;
        memset(&tinfo_cube, 0, sizeof(tinfo_cube));
        tinfo_cube.imageView = p->fb_cube_view;
        tinfo_cube.imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
        VkDescriptorImageInfo si;
        memset(&si, 0, sizeof(si));
        si.sampler = p->fb_sampler;
        for (int32_t s = 0; s < total_sets; s++) {
            int nw = 0;
            bi.offset = (VkDeviceSize)s * (VkDeviceSize)sky_slice;
            writes[nw].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
            writes[nw].dstSet = p->sets[s];
            writes[nw].dstBinding = (uint32_t)ub_binding;
            writes[nw].descriptorType = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER;
            writes[nw].descriptorCount = 1;
            writes[nw].pBufferInfo = &bi;
            nw++;
            for (int32_t i = 0; i < p->n_tex; i++) {
                writes[nw].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
                writes[nw].dstSet = p->sets[s];
                writes[nw].dstBinding = (uint32_t)p->tex_bind[i];
                writes[nw].descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE;
                writes[nw].descriptorCount = 1;
                writes[nw].pImageInfo = p->tex_cube[i] ? &tinfo_cube : &ti;
                nw++;
            }
            for (int32_t i = 0; i < p->n_samp; i++) {
                writes[nw].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
                writes[nw].dstSet = p->sets[s];
                writes[nw].dstBinding = (uint32_t)p->samp_bind[i];
                writes[nw].descriptorType = VK_DESCRIPTOR_TYPE_SAMPLER;
                writes[nw].descriptorCount = 1;
                writes[nw].pImageInfo = &si;
                nw++;
            }
            vkUpdateDescriptorSets(dev, (uint32_t)nw, &writes[0], 0, NULL);
        }
    }

    // Pipeline state: the triangle pass's fixed state (fill, no cull,
    // dynamic viewport/scissor, no blend, no vertex input) with depth
    // test + write pinned OFF regardless of the render pass's depth
    // attachment — the sky is the background (R-SKY-1: depth-write off;
    // the 99_skybox golden pins that the depth buffer survives it).
    VkPipelineVertexInputStateCreateInfo vi = {0};
    vi.sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO;
    VkPipelineInputAssemblyStateCreateInfo ia = {0};
    ia.sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO;
    ia.topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST;
    VkPipelineViewportStateCreateInfo vp = {0};
    vp.sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO;
    vp.viewportCount = 1;
    vp.scissorCount = 1;
    VkPipelineRasterizationStateCreateInfo rs = {0};
    rs.sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO;
    rs.polygonMode = VK_POLYGON_MODE_FILL;
    rs.cullMode = VK_CULL_MODE_NONE; // winding-agnostic (M0-T9 convention)
    rs.frontFace = VK_FRONT_FACE_COUNTER_CLOCKWISE;
    rs.lineWidth = 1.0f;
    VkPipelineMultisampleStateCreateInfo ms = {0};
    ms.sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO;
    ms.rasterizationSamples = VK_SAMPLE_COUNT_1_BIT;
    VkPipelineColorBlendAttachmentState blend_att = {0};
    blend_att.colorWriteMask = VK_COLOR_COMPONENT_R_BIT | VK_COLOR_COMPONENT_G_BIT
                             | VK_COLOR_COMPONENT_B_BIT | VK_COLOR_COMPONENT_A_BIT;
    VkPipelineColorBlendStateCreateInfo cbstate = {0};
    cbstate.sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO;
    cbstate.attachmentCount = 1;
    cbstate.pAttachments = &blend_att;
    VkPipelineDepthStencilStateCreateInfo ds = {0};
    ds.sType = VK_STRUCTURE_TYPE_PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO;
    ds.depthTestEnable = VK_FALSE;  // background: always drawn
    ds.depthWriteEnable = VK_FALSE; // R-SKY-1: the depth buffer survives
    VkDynamicState dyn_states[] = { VK_DYNAMIC_STATE_VIEWPORT,
                                    VK_DYNAMIC_STATE_SCISSOR };
    VkPipelineDynamicStateCreateInfo dyn = {0};
    dyn.sType = VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO;
    dyn.dynamicStateCount = 2;
    dyn.pDynamicStates = dyn_states;

    VkGraphicsPipelineCreateInfo pci;
    memset(&pci, 0, sizeof(pci));
    pci.sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO;
    pci.stageCount = 2;
    pci.pStages = stages;
    pci.pVertexInputState = &vi;
    pci.pInputAssemblyState = &ia;
    pci.pViewportState = &vp;
    pci.pRasterizationState = &rs;
    pci.pMultisampleState = &ms;
    pci.pColorBlendState = &cbstate;
    pci.pDepthStencilState = &ds;
    pci.pDynamicState = &dyn;
    pci.layout = layout;
    pci.renderPass = rp->rp;
    pci.subpass = 0;
    r = vkCreateGraphicsPipelines(dev, VK_NULL_HANDLE, 1, &pci, NULL, &p->pipe);
    vkDestroyShaderModule(dev, vert_mod, NULL);
    vkDestroyShaderModule(dev, frag_mod, NULL);
    if (r != VK_SUCCESS) {
        if (sky_pool_map) vkUnmapMemory(dev, sky_pool_mem);
        if (sky_pool_mem != VK_NULL_HANDLE) vkFreeMemory(dev, sky_pool_mem, NULL);
        if (sky_pool != VK_NULL_HANDLE) vkDestroyBuffer(dev, sky_pool, NULL);
        if (p->fb_white_view != VK_NULL_HANDLE) vkDestroyImageView(dev, p->fb_white_view, NULL);
        if (p->fb_cube_view != VK_NULL_HANDLE) vkDestroyImageView(dev, p->fb_cube_view, NULL);
        if (p->fb_white != VK_NULL_HANDLE) vkDestroyImage(dev, p->fb_white, NULL);
        if (p->fb_cube != VK_NULL_HANDLE) vkDestroyImage(dev, p->fb_cube, NULL);
        if (p->fb_white_mem != VK_NULL_HANDLE) vkFreeMemory(dev, p->fb_white_mem, NULL);
        if (p->fb_cube_mem != VK_NULL_HANDLE) vkFreeMemory(dev, p->fb_cube_mem, NULL);
        if (p->fb_sampler != VK_NULL_HANDLE) vkDestroySampler(dev, p->fb_sampler, NULL);
        if (pool != VK_NULL_HANDLE) vkDestroyDescriptorPool(dev, pool, NULL);
        if (layout != VK_NULL_HANDLE) vkDestroyPipelineLayout(dev, layout, NULL);
        if (set_layout != VK_NULL_HANDLE) {
            vkDestroyDescriptorSetLayout(dev, set_layout, NULL);
        }
        char msg[160];
        snprintf(msg, sizeof(msg), "sky pipeline create: %s",
                 eng_render_result_str(r));
        eng__set_last_error(msg);
        memset(p, 0, sizeof(*p));
        return 0;
    }

    p->layout = layout;
    p->set_layout = set_layout;
    p->pool = pool;
    p->sky_pool = sky_pool;
    p->sky_pool_mem = sky_pool_mem;
    p->sky_pool_map = sky_pool_map;
    p->sky_slice = sky_slice;
    return (uint64_t)(slot + 1);
}

int32_t eng_render_draw_sky(uint64_t swapchain, uint64_t pipeline,
                            EngF32Slice frame, EngU64Slice textures,
                            EngU64Slice samplers) {
    const char* why = NULL;
    VkCommandBuffer cb = eng_render_frame_cb(swapchain, &why);
    EngRenderPipeline* p = eng_render_find_pipe(pipeline);
    if (!cb || !p) {
        eng__set_last_error(!cb ? why : "invalid pipeline handle");
        return ENG_ERR_BAD_ARG;
    }
    if (!p->is_sky) {
        eng__set_last_error("pipeline is not a sky pipeline "
                            "(eng_render_pipeline_sky)");
        return ENG_ERR_BAD_ARG;
    }
    if (!frame.data || frame.len * 4 != p->sky_size) {
        char msg[160];
        snprintf(msg, sizeof(msg),
                 "sky floats %lld != block size %lld bytes",
                 (long long)(frame.data ? frame.len : 0),
                 (long long)p->sky_size);
        eng__set_last_error(msg);
        return ENG_ERR_BAD_ARG;
    }
    if (textures.len != p->n_tex || samplers.len != p->n_samp) {
        eng__set_last_error("texture/sampler handle list size != binding count");
        return ENG_ERR_BAD_ARG;
    }
    // Issue #2: a sized list with a null data pointer must fail here,
    // not crash in the resolve loops below (a zero-length list is fine —
    // nothing to index).
    if ((textures.len != 0 && !textures.data) ||
        (samplers.len != 0 && !samplers.data)) {
        eng__set_last_error("texture/sampler handle list pointer is null");
        return ENG_ERR_BAD_ARG;
    }
    // The frame slot this draw's set + uniform slice live on (issue
    // #1 P1): the frame window is open (cb checked above), but query it
    // explicitly — the slot indexes every per-frame resource below.
    int32_t slot = eng_vk_raw_frame_slot(swapchain);
    if (slot < 0 || slot >= ENG_VK_FRAMES_IN_FLIGHT) {
        eng__set_last_error("draw_sky outside the frame window");
        return ENG_ERR_BAD_ARG;
    }

    // Resolve texture views + samplers (0 = the pipeline fallbacks),
    // exactly like draw_mesh — cube slots included (M1-T10: white cube
    // fallback + cube/2D handle-kind validation).
    VkDescriptorImageInfo tinfo[ENG_RENDER_MAX_BINDINGS];
    VkDescriptorImageInfo sinfo[ENG_RENDER_MAX_BINDINGS];
    memset(tinfo, 0, sizeof(tinfo));
    memset(sinfo, 0, sizeof(sinfo));
    for (int32_t i = 0; i < p->n_tex; i++) {
        uint64_t h = textures.data[i];
        if (h == 0) {
            tinfo[i].imageView = p->tex_cube[i] ? p->fb_cube_view
                                                : p->fb_white_view;
        } else {
            EngRenderTexture* t = eng_render_find_tex(h);
            if (!t) {
                eng__set_last_error("invalid texture handle in draw list");
                return ENG_ERR_BAD_ARG;
            }
            if (t->pending) {
                eng__set_last_error("texture upload not waited "
                                    "(eng_render_texture_wait)");
                return ENG_ERR_BAD_ARG;
            }
            if (t->is_cube != p->tex_cube[i]) {
                eng__set_last_error(p->tex_cube[i]
                    ? "binding expects a cubemap; handle is a 2D texture"
                    : "binding expects a 2D texture; handle is a cubemap");
                return ENG_ERR_BAD_ARG;
            }
            tinfo[i].imageView = t->view;
        }
        tinfo[i].imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    }
    for (int32_t i = 0; i < p->n_samp; i++) {
        uint64_t h = samplers.data[i];
        if (h == 0) {
            sinfo[i].sampler = p->fb_sampler;
        } else {
            EngRenderSampler* s = eng_render_find_samp(h);
            if (!s) {
                eng__set_last_error("invalid sampler handle in draw list");
                return ENG_ERR_BAD_ARG;
            }
            sinfo[i].sampler = s->s;
        }
    }

    // Write this slot's uniform slice + descriptor set (the UBO entry
    // is rewritten too — idempotent, and it keeps the write list one
    // block). Host-side before end_frame's submit, into the frame
    // slot's own state (issue #1 P1): an in-flight frame's slot is
    // never touched, and this slot comes back around only after
    // eng_vk's begin_frame waited its fence.
    memcpy((char*)p->sky_pool_map + (size_t)slot * (size_t)p->sky_slice,
           frame.data, (size_t)p->sky_size);
    VkWriteDescriptorSet writes[1 + 2 * ENG_RENDER_MAX_BINDINGS];
    memset(writes, 0, sizeof(writes));
    int nw = 0;
    VkDescriptorBufferInfo bi;
    memset(&bi, 0, sizeof(bi));
    bi.buffer = p->sky_pool;
    bi.offset = (VkDeviceSize)slot * (VkDeviceSize)p->sky_slice;
    bi.range = (VkDeviceSize)p->sky_size;
    writes[nw].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
    writes[nw].dstSet = p->sets[slot];
    writes[nw].dstBinding = (uint32_t)p->sky_binding;
    writes[nw].descriptorType = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER;
    writes[nw].descriptorCount = 1;
    writes[nw].pBufferInfo = &bi;
    nw++;
    for (int32_t i = 0; i < p->n_tex; i++) {
        writes[nw].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
        writes[nw].dstSet = p->sets[slot];
        writes[nw].dstBinding = (uint32_t)p->tex_bind[i];
        writes[nw].descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE;
        writes[nw].descriptorCount = 1;
        writes[nw].pImageInfo = &tinfo[i];
        nw++;
    }
    for (int32_t i = 0; i < p->n_samp; i++) {
        writes[nw].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
        writes[nw].dstSet = p->sets[slot];
        writes[nw].dstBinding = (uint32_t)p->samp_bind[i];
        writes[nw].descriptorType = VK_DESCRIPTOR_TYPE_SAMPLER;
        writes[nw].descriptorCount = 1;
        writes[nw].pImageInfo = &sinfo[i];
        nw++;
    }
    vkUpdateDescriptorSets(p->dev, (uint32_t)nw, &writes[0], 0, NULL);

    // Record the draw: bind pipeline + the slot's set, full-screen
    // triangle (the pass expands SV_VulkanVertexID — no vertex buffers).
    vkCmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, p->pipe);
    vkCmdBindDescriptorSets(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, p->layout,
                            0, 1, &p->sets[slot], 0, NULL);
    vkCmdDraw(cb, 3, 1, 0, 0);
    // M2-T6 stats: the screen-covering triangle is one draw / one tri.
    g_stats.draw_calls += 1;
    g_stats.triangles += 1;
    g_stats.vertices += 3;
    return ENG_OK;
}

// --- frame recording --------------------------------------------------------------

int32_t eng_render_begin_pass(uint64_t swapchain, uint64_t render_pass,
                              uint64_t framebuffer, int32_t x, int32_t y,
                              uint32_t width, uint32_t height,
                              float clear_r, float clear_g, float clear_b,
                              float clear_a) {
    const char* why = NULL;
    VkCommandBuffer cb = eng_render_frame_cb(swapchain, &why);
    EngRenderPass* rp = eng_render_find_rp(render_pass);
    EngRenderFramebuffer* fb = eng_render_find_fb(framebuffer);
    if (!cb || !rp || !fb) {
        eng__set_last_error(!cb ? why : "invalid render pass/framebuffer handle");
        return ENG_ERR_BAD_ARG;
    }
    if (width == 0 || height == 0) {
        eng__set_last_error("pass extent must be positive");
        return ENG_ERR_BAD_ARG;
    }

    // Clear values in attachment order: the color clear first when the
    // pass has one, then the depth clear (issue #1 P1) whenever the
    // render pass declares a depth attachment. The depth-only passes
    // (M2-T3a's shadow map) carry no color attachment — their single
    // clear value is the depth one (the color args go unused).
    VkClearValue clears[2];
    memset(clears, 0, sizeof(clears));
    uint32_t clear_count = 0;
    if (rp->color_format != 0) {
        clears[clear_count].color.float32[0] = clear_r;
        clears[clear_count].color.float32[1] = clear_g;
        clears[clear_count].color.float32[2] = clear_b;
        clears[clear_count].color.float32[3] = clear_a;
        clear_count++;
    }
    if (rp->depth_format != 0) {
        clears[clear_count].depthStencil.depth = 1.0f;
        clears[clear_count].depthStencil.stencil = 0;
        clear_count++;
    }
    VkRenderPassBeginInfo bi;
    memset(&bi, 0, sizeof(bi));
    bi.sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO;
    bi.renderPass = rp->rp;
    bi.framebuffer = fb->fb;
    bi.renderArea.offset.x = x;
    bi.renderArea.offset.y = y;
    bi.renderArea.extent.width = width;
    bi.renderArea.extent.height = height;
    bi.clearValueCount = clear_count;
    bi.pClearValues = clears;
    vkCmdBeginRenderPass(cb, &bi, VK_SUBPASS_CONTENTS_INLINE);

    VkViewport viewport;
    viewport.x = (float)x;
    viewport.y = (float)y;
    viewport.width = (float)width;
    viewport.height = (float)height;
    viewport.minDepth = 0.0f;
    viewport.maxDepth = 1.0f;
    vkCmdSetViewport(cb, 0, 1, &viewport);
    VkRect2D scissor;
    scissor.offset.x = x;
    scissor.offset.y = y;
    scissor.extent.width = width;
    scissor.extent.height = height;
    vkCmdSetScissor(cb, 0, 1, &scissor);
    return ENG_OK;
}

// M2-T3b (R-REN-6): the cascade tiles of the shadow atlas. One render
// pass renders all cascades (one clear covers the whole attachment —
// loadOp CLEAR ignores the scissor, so per-tile clears in separate
// passes would wipe each other); between the draw groups this re-pins
// the dynamic viewport + scissor to one tile. Both are dynamic state in
// every pipeline here, so recording is all it takes.
int32_t eng_render_set_viewport_scissor(uint64_t swapchain, int32_t x,
                                        int32_t y, uint32_t width,
                                        uint32_t height) {
    const char* why = NULL;
    VkCommandBuffer cb = eng_render_frame_cb(swapchain, &why);
    if (!cb) {
        eng__set_last_error(why);
        return ENG_ERR_BAD_ARG;
    }
    if (width == 0 || height == 0) {
        eng__set_last_error("viewport/scissor extent must be positive");
        return ENG_ERR_BAD_ARG;
    }
    VkViewport viewport;
    viewport.x = (float)x;
    viewport.y = (float)y;
    viewport.width = (float)width;
    viewport.height = (float)height;
    viewport.minDepth = 0.0f;
    viewport.maxDepth = 1.0f;
    vkCmdSetViewport(cb, 0, 1, &viewport);
    VkRect2D scissor;
    scissor.offset.x = x;
    scissor.offset.y = y;
    scissor.extent.width = width;
    scissor.extent.height = height;
    vkCmdSetScissor(cb, 0, 1, &scissor);
    return ENG_OK;
}

int32_t eng_render_bind_pipeline(uint64_t swapchain, uint64_t pipeline) {
    const char* why = NULL;
    VkCommandBuffer cb = eng_render_frame_cb(swapchain, &why);
    EngRenderPipeline* p = eng_render_find_pipe(pipeline);
    if (!cb || !p) {
        eng__set_last_error(!cb ? why : "invalid pipeline handle");
        return ENG_ERR_BAD_ARG;
    }
    if (p->is_sky) {
        eng__set_last_error("sky pipeline: use eng_render_draw_sky "
                            "(it binds + draws in one call)");
        return ENG_ERR_BAD_ARG;
    }
    vkCmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, p->pipe);
    if (p->sets[0] != VK_NULL_HANDLE) {
        // Per-frames-in-flight set (issue #1 P1): the frame window is
        // open (cb checked above), so the slot is valid.
        int32_t slot = eng_vk_raw_frame_slot(swapchain);
        if (slot < 0) slot = 0;
        vkCmdBindDescriptorSets(cb, VK_PIPELINE_BIND_POINT_GRAPHICS,
                                p->layout, 0, 1, &p->sets[slot], 0, NULL);
    }
    return ENG_OK;
}

int64_t eng_render_bind_uniform(uint64_t swapchain, uint64_t pipeline,
                                EngF32Slice data) {
    // Frame-window dependent (issue #1 P1): the write lands in the
    // current in-flight slot's uniform slice, matching the descriptor
    // set bind_pipeline binds. Outside the window there is no slot to
    // write — a stale guess could clobber an in-flight frame.
    int32_t slot = eng_vk_raw_frame_slot(swapchain);
    EngRenderPipeline* p = eng_render_find_pipe(pipeline);
    if (!p) {
        eng__set_last_error("invalid pipeline handle");
        return ENG_ERR_BAD_ARG;
    }
    if (p->is_sky) {
        eng__set_last_error("sky pipeline: use eng_render_draw_sky "
                            "(it writes the block + draws in one call)");
        return ENG_ERR_BAD_ARG;
    }
    if (slot < 0) {
        eng__set_last_error("bind_uniform outside the frame window "
                            "(after begin_frame, before end_frame)");
        return ENG_ERR_BAD_ARG;
    }
    if (!p->uniform_mapped || p->uniform_size <= 0) {
        eng__set_last_error("pipeline has no uniform buffer");
        return ENG_ERR_BAD_ARG;
    }
    if (!data.data || data.len <= 0) {
        eng__set_last_error("null/empty uniform data");
        return ENG_ERR_BAD_ARG;
    }
    int64_t bytes = data.len * (int64_t)sizeof(float);
    int64_t cap = p->uniform_size;
    int64_t n = bytes < cap ? bytes : cap;
    memcpy((char*)p->uniform_mapped
               + (size_t)slot * (size_t)p->uniform_slice,
           data.data, (size_t)n);
    if (bytes > cap) {
        char msg[128];
        snprintf(msg, sizeof(msg),
                 "uniform data %lld bytes > block size %lld (truncated)",
                 (long long)bytes, (long long)cap);
        eng__set_last_error(msg);
    }
    return data.len; // floats copied (truncated to what fit)
}

int32_t eng_render_draw(uint64_t swapchain, int32_t vertex_count) {
    const char* why = NULL;
    VkCommandBuffer cb = eng_render_frame_cb(swapchain, &why);
    if (!cb) {
        eng__set_last_error(why);
        return ENG_ERR_BAD_ARG;
    }
    if (vertex_count <= 0) {
        eng__set_last_error("vertex_count must be positive");
        return ENG_ERR_BAD_ARG;
    }
    vkCmdDraw(cb, (uint32_t)vertex_count, 1, 0, 0);
    // M2-T6 stats (same counting as the mesh path: the pass's triangles
    // are vertex_count / 3 when it draws a triangle list).
    g_stats.draw_calls += 1;
    g_stats.vertices += vertex_count;
    g_stats.triangles += vertex_count / 3;
    return ENG_OK;
}

int32_t eng_render_end_pass(uint64_t swapchain) {
    const char* why = NULL;
    VkCommandBuffer cb = eng_render_frame_cb(swapchain, &why);
    if (!cb) {
        eng__set_last_error(why);
        return ENG_ERR_BAD_ARG;
    }
    vkCmdEndRenderPass(cb);
    return ENG_OK;
}

// --- readback / golden screenshot (M0-T11) ------------------------------------

// MSVC flags the plain strerror as deprecated (C4996) and the shims build
// /W4 /WX; strerror_s is MSVC-only (Annex K is optional elsewhere), so
// wrap per platform. The engine is main-thread only (file header), so the
// static buffer is safe.
static const char* eng__strerror_local(int err) {
#ifdef _MSC_VER
    static char buf[64];
    if (strerror_s(buf, sizeof(buf), err) != 0) return "unknown error";
    return buf;
#else
    return strerror(err);
#endif
}

uint64_t eng_render_readback_create(uint64_t device, uint64_t swapchain,
                                    int32_t width, int32_t height) {
    VkDevice dev = eng_vk_raw_device(device);
    if (!dev) {
        eng__set_last_error("invalid device handle");
        return 0;
    }
    if (eng_vk_raw_image(swapchain, 0) == VK_NULL_HANDLE) {
        eng__set_last_error("invalid swapchain handle");
        return 0;
    }
    // The swapchain format decides how save_ppm/read decode the raw texel
    // copy (eng_render_decode_pixel); a format outside the decode set
    // would yield garbage, so refuse it up front instead.
    EngVkSwapchainInfo sinfo;
    if (eng_vk_swapchain_info(swapchain, &sinfo) != ENG_OK) {
        eng__set_last_error("readback: swapchain info query failed");
        return 0;
    }
    if (!eng_render_rb_fmt_supported(sinfo.format)) {
        char msg[96];
        snprintf(msg, sizeof(msg),
                 "readback: unsupported swapchain format %u (decode set: "
                 "RGBA8 / BGRA8 / A2B10G10R10)", sinfo.format);
        eng__set_last_error(msg);
        return 0;
    }
    if (width <= 0 || height <= 0) {
        eng__set_last_error("readback extent must be positive");
        return 0;
    }
    int slot = -1;
    for (int i = 0; i < ENG_RENDER_MAX_RB; i++) {
        if (!g_rb[i].used) { slot = i; break; }
    }
    if (slot < 0) {
        eng__set_last_error("readback table full (ENG_RENDER_MAX_RB)");
        return 0;
    }

    VkBuffer buf = VK_NULL_HANDLE;
    {
        VkBufferCreateInfo bi;
        memset(&bi, 0, sizeof(bi));
        bi.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
        bi.size = (VkDeviceSize)width * (VkDeviceSize)height * 4; // RGBA8 source
        bi.usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT;
        bi.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
        VkResult r = vkCreateBuffer(dev, &bi, NULL, &buf);
        if (r != VK_SUCCESS) {
            char msg[128];
            snprintf(msg, sizeof(msg), "vkCreateBuffer: %s",
                     eng_render_result_str(r));
            eng__set_last_error(msg);
            return 0;
        }
    }

    // Host-visible staging memory + persistent mapping (same selection as
    // the uniform buffers: coherent preferred, first visible as fallback).
    VkDeviceMemory mem = VK_NULL_HANDLE;
    void* mapped = NULL;
    VkResult r = eng_render_alloc_uniform_mem(device, dev, buf,
                                              (int64_t)width * height * 4,
                                              &mem, &mapped);
    if (r != VK_SUCCESS) {
        vkDestroyBuffer(dev, buf, NULL);
        char msg[128];
        snprintf(msg, sizeof(msg), "staging allocation: %s",
                 eng_render_result_str(r));
        eng__set_last_error(msg);
        return 0;
    }

    int32_t fam = eng_vk_raw_graphics_family(device);
    if (fam < 0) {
        vkUnmapMemory(dev, mem);
        vkFreeMemory(dev, mem, NULL);
        vkDestroyBuffer(dev, buf, NULL);
        eng__set_last_error("device has no graphics queue family");
        return 0;
    }

    EngRenderReadback* p = &g_rb[slot];
    memset(p, 0, sizeof(*p));
    p->used = 1;
    p->dev = dev;
    p->buf = buf;
    p->mem = mem;
    p->mapped = mapped;
    p->size = (VkDeviceSize)width * (VkDeviceSize)height * 4;
    p->width = width;
    p->height = height;
    p->family = (uint32_t)fam;
    p->fmt = (VkFormat)sinfo.format;
    return (uint64_t)(slot + 1);
}

int32_t eng_render_readback_record(uint64_t readback, uint64_t swapchain,
                                   int32_t image_index) {
    EngRenderReadback* p = eng_render_find_rb(readback);
    if (!p) {
        eng__set_last_error("invalid readback handle");
        return ENG_ERR_BAD_ARG;
    }
    const char* why = NULL;
    VkCommandBuffer cb = eng_render_frame_cb(swapchain, &why);
    if (!cb) {
        eng__set_last_error(why);
        return ENG_ERR_BAD_ARG;
    }
    VkImage img = eng_vk_raw_image(swapchain, image_index);
    if (img == VK_NULL_HANDLE) {
        eng__set_last_error("invalid swapchain/image index");
        return ENG_ERR_BAD_ARG;
    }

    // EXCLUSIVE-sharing swapchain image (single graphics family — see
    // eng_vk.c's swapchain create): oldLayout != UNDEFINED, so the barrier
    // names the owning family for src and dst (no ownership transfer).
    // PRESENT_SRC is the render pass's finalLayout, so the first barrier
    // is present-ready -> transfer-src; the copy goes to the staging
    // buffer, then the image goes back for end_frame's present.
    uint32_t fam = p->family;
    VkImageMemoryBarrier b1;
    memset(&b1, 0, sizeof(b1));
    b1.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
    b1.dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT;
    b1.oldLayout = VK_IMAGE_LAYOUT_PRESENT_SRC_KHR;
    b1.newLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
    b1.image = img;
    b1.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    b1.subresourceRange.levelCount = 1;
    b1.subresourceRange.layerCount = 1;
    b1.srcQueueFamilyIndex = fam;
    b1.dstQueueFamilyIndex = fam;
    vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,
                         VK_PIPELINE_STAGE_TRANSFER_BIT, 0,
                         0, NULL, 0, NULL, 1, &b1);
    VkBufferImageCopy region;
    memset(&region, 0, sizeof(region));
    region.imageSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    region.imageSubresource.layerCount = 1;
    region.imageExtent.width = (uint32_t)p->width;
    region.imageExtent.height = (uint32_t)p->height;
    region.imageExtent.depth = 1;
    vkCmdCopyImageToBuffer(cb, img, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                           p->buf, 1, &region);
    VkImageMemoryBarrier b2;
    memset(&b2, 0, sizeof(b2));
    b2.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
    b2.srcAccessMask = VK_ACCESS_TRANSFER_READ_BIT;
    b2.oldLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
    b2.newLayout = VK_IMAGE_LAYOUT_PRESENT_SRC_KHR;
    b2.image = img;
    b2.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    b2.subresourceRange.levelCount = 1;
    b2.subresourceRange.layerCount = 1;
    b2.srcQueueFamilyIndex = fam;
    b2.dstQueueFamilyIndex = fam;
    vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TRANSFER_BIT,
                         VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, 0,
                         0, NULL, 0, NULL, 1, &b2);
    return ENG_OK;
}

int32_t eng_render_readback_save_ppm(uint64_t readback, EngStr path) {
    EngRenderReadback* p = eng_render_find_rb(readback);
    if (!p) {
        eng__set_last_error("invalid readback handle");
        return ENG_ERR_BAD_ARG;
    }
    if (!path.data || path.len <= 0 || path.len >= 512) {
        eng__set_last_error("output path must be 1..511 bytes");
        return ENG_ERR_BAD_ARG;
    }
    // Goose strings are not NUL-terminated (EngStr slice): copy into a
    // bounded buffer, the GLFW backend's title pattern.
    char path_buf[512];
    memcpy(path_buf, path.data, (size_t)path.len);
    path_buf[path.len] = '\0';

    // P6 PPM: the staging buffer holds RAW swapchain texels (32 bits each
    // for every decodable format); eng_render_decode_pixel turns them into
    // RGBA8 here and the alpha is dropped. The mapping has been live since
    // create — the caller guarantees the recorded copy completed
    // (eng_vk_swapchain_wait_idle) before reading it here.
    FILE* f = fopen(path_buf, "wb");
    if (!f) {
        char msg[832]; // path (<= 511) + strerror + prose
        snprintf(msg, sizeof(msg), "cannot open '%s' for writing: %s",
                 path_buf, eng__strerror_local(errno));
        eng__set_last_error(msg);
        return ENG_ERR_CREATE;
    }
    if (fprintf(f, "P6\n%d %d\n255\n", p->width, p->height) < 0 ||
        ferror(f)) {
        fclose(f);
        eng__set_last_error("PPM header write failed");
        return ENG_ERR_CREATE;
    }
    size_t row_bytes = (size_t)p->width * 3;
    uint8_t* row = (uint8_t*)malloc(row_bytes ? row_bytes : 1);
    if (!row) {
        fclose(f);
        eng__set_last_error("out of memory (PPM row buffer)");
        return ENG_ERR_CREATE;
    }
    const uint8_t* px = (const uint8_t*)p->mapped;
    for (int32_t y = 0; y < p->height; y++) {
        const uint8_t* src = px + (size_t)y * (size_t)p->width * 4;
        for (int32_t x = 0; x < p->width; x++) {
            uint8_t rgba[4];
            eng_render_decode_pixel((uint32_t)p->fmt, src + (size_t)x * 4,
                                    rgba);
            row[(size_t)x * 3 + 0] = rgba[0];
            row[(size_t)x * 3 + 1] = rgba[1];
            row[(size_t)x * 3 + 2] = rgba[2];
        }
        if (fwrite(row, 1, row_bytes, f) != row_bytes) {
            free(row);
            fclose(f);
            eng__set_last_error("PPM pixel write failed");
            return ENG_ERR_CREATE;
        }
    }
    free(row);
    if (fclose(f) != 0) {
        eng__set_last_error("PPM close failed");
        return ENG_ERR_CREATE;
    }
    return ENG_OK;
}

// Copy the staging buffer into `out` (M1-T7: pixel access for in-Goose
// golden comparisons). Same contract as save_ppm: call after end_frame +
// eng_vk_swapchain_wait_idle; the mapping has been live since create.
int32_t eng_render_readback_read(uint64_t readback, EngU8Slice out) {
    EngRenderReadback* p = eng_render_find_rb(readback);
    if (!p) {
        eng__set_last_error("invalid readback handle");
        return ENG_ERR_BAD_ARG;
    }
    if (!out.data || out.len <= 0) {
        eng__set_last_error("output slice must be non-empty");
        return ENG_ERR_BAD_ARG;
    }
    // Pixel-granular decode to RGBA8 (the swapchain format may be 10-bit
    // packed — eng_render_decode_pixel); out.len truncates to whole pixels.
    size_t px = (size_t)p->size / 4;
    size_t out_px = (size_t)out.len / 4;
    size_t npx = out_px < px ? out_px : px;
    const uint8_t* src = (const uint8_t*)p->mapped;
    for (size_t i = 0; i < npx; i++) {
        eng_render_decode_pixel((uint32_t)p->fmt, src + i * 4,
                                out.data + i * 4);
    }
    return (int32_t)(npx * 4);
}

void eng_render_readback_destroy(uint64_t readback) {
    EngRenderReadback* p = eng_render_find_rb(readback);
    if (!p) return; // invalid/double-destroy: safe no-op
    vkUnmapMemory(p->dev, p->mem);
    vkFreeMemory(p->dev, p->mem, NULL);
    vkDestroyBuffer(p->dev, p->buf, NULL);
    memset(p, 0, sizeof(*p));
}

// --- textures & samplers (M1-T2) --------------------------------------------------

// Mip level dimensions: max(1, base >> level) per axis (same rule as
// eng_assets' chain generator — the two must agree byte for byte).
static void eng_render_tex_dim(int32_t w, int32_t h, int32_t level,
                               int32_t* lw, int32_t* lh) {
    *lw = w >> level; if (*lw < 1) *lw = 1;
    *lh = h >> level; if (*lh < 1) *lh = 1;
}

// Byte offset of `level` in the concatenated chain layout (level 0
// first), and the total chain size for `mips` levels.
static int64_t eng_render_chain_offset(int32_t w, int32_t h, int32_t level) {
    int64_t off = 0;
    for (int32_t i = 0; i < level; i++) {
        int32_t lw, lh;
        eng_render_tex_dim(w, h, i, &lw, &lh);
        off += (int64_t)lw * lh * 4;
    }
    return off;
}

static int64_t eng_render_chain_bytes(int32_t w, int32_t h, int32_t mips) {
    return eng_render_chain_offset(w, h, mips);
}

// M1-T10: cubemap chain bytes — the 2D chain x 6 faces (levels still
// concatenated, level 0 first; within a level the 6 faces in Vulkan
// layer order +X, -X, +Y, -Y, +Z, -Z). Square faces only.
static int64_t eng_render_cube_chain_bytes(int32_t size, int32_t mips) {
    return 6 * eng_render_chain_bytes(size, size, mips);
}

static int32_t eng_render_wait_fence(VkDevice dev, VkFence fence) {
    VkResult r = vkWaitForFences(dev, 1, &fence, VK_TRUE, UINT64_MAX);
    if (r != VK_SUCCESS) {
        char msg[128];
        snprintf(msg, sizeof(msg), "vkWaitForFences: %s",
                 eng_render_result_str(r));
        eng__set_last_error(msg);
        return ENG_ERR_VK_CALL;
    }
    return ENG_OK;
}

// Error-message helper for the readback's goto-chain (fills + sets
// eng_last_error from a VkResult).
static void eng_render_vk_err(char* msg, size_t cap, const char* what,
                              VkResult r) {
    snprintf(msg, cap, "%s: %s", what, eng_render_result_str(r));
    eng__set_last_error(msg);
}

// Give the staging slot its persistent resources (buffer/mem/pool/cb/
// fence), sized to at least `need` bytes. Called only when the slot is
// not pending (acquire's contract), so tearing down an undersized
// buffer is safe. eng_render_alloc_uniform_mem picks host-visible
// memory (coherent preferred) and maps `need` bytes of it.
static VkResult eng_render_stage_ensure(int32_t slot, uint64_t device,
                                        VkDevice dev, int64_t need) {
    EngRenderStaging* s = &g_stage[slot];
    if (s->used && s->cap >= need) return VK_SUCCESS;
    if (s->used) {
        vkUnmapMemory(dev, s->mem);
        vkFreeMemory(dev, s->mem, NULL);
        vkDestroyBuffer(dev, s->buf, NULL);
        s->used = 0;
    }

    VkBufferCreateInfo bi;
    memset(&bi, 0, sizeof(bi));
    bi.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
    bi.size = (VkDeviceSize)need;
    bi.usage = VK_BUFFER_USAGE_TRANSFER_SRC_BIT;
    bi.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
    VkResult r = vkCreateBuffer(dev, &bi, NULL, &s->buf);
    if (r != VK_SUCCESS) return r;

    VkDeviceMemory mem = VK_NULL_HANDLE;
    void* mapped = NULL;
    r = eng_render_alloc_uniform_mem(device, dev, s->buf, need,
                                     &mem, &mapped);
    if (r != VK_SUCCESS) {
        vkDestroyBuffer(dev, s->buf, NULL);
        s->buf = VK_NULL_HANDLE;
        return r;
    }

    if (!s->pool) {
        int32_t fam = eng_vk_raw_graphics_family(device);
        if (fam < 0) {
            vkUnmapMemory(dev, mem);
            vkFreeMemory(dev, mem, NULL);
            vkDestroyBuffer(dev, s->buf, NULL);
            s->buf = VK_NULL_HANDLE;
            return VK_ERROR_INITIALIZATION_FAILED;
        }
        VkCommandPoolCreateInfo ci;
        memset(&ci, 0, sizeof(ci));
        ci.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO;
        ci.queueFamilyIndex = (uint32_t)fam;
        // RESET_COMMAND_BUFFER_BIT: the upload path resets the slot's
        // buffer before re-recording (vkResetCommandBuffer is invalid —
        // UB — without it; same pattern as eng_vk's frame pool).
        ci.flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT;
        r = vkCreateCommandPool(dev, &ci, NULL, &s->pool);
        if (r != VK_SUCCESS) {
            vkUnmapMemory(dev, mem);
            vkFreeMemory(dev, mem, NULL);
            vkDestroyBuffer(dev, s->buf, NULL);
            s->buf = VK_NULL_HANDLE;
            return r;
        }
    }
    if (!s->cb) {
        VkCommandBufferAllocateInfo ai;
        memset(&ai, 0, sizeof(ai));
        ai.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO;
        ai.commandPool = s->pool;
        ai.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY;
        ai.commandBufferCount = 1;
        r = vkAllocateCommandBuffers(dev, &ai, &s->cb);
        if (r != VK_SUCCESS) return r;
    }
    if (!s->fence) {
        VkFenceCreateInfo fi;
        memset(&fi, 0, sizeof(fi));
        fi.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO;
        r = vkCreateFence(dev, &fi, NULL, &s->fence);
        if (r != VK_SUCCESS) return r;
    }

    s->used = 1;
    s->mem = mem;
    s->mapped = mapped;
    s->cap = need;
    return VK_SUCCESS;
}

// Acquire a staging slot for an upload of `need` bytes: round-robin from
// the cursor; a pending slot is waited first (its texture's pending flag
// clears too), so the ring is only "async" up to K textures in flight.
//
// Every loop path returns (wait/ensure failure or the acquired slot),
// and ENG_RENDER_STAGING_SLOTS > 0, so the loop-exit tail is
// unreachable — it exists so the function cannot fall off its end (UB)
// if the slot count ever changes. MSVC's C4702 (unreachable code) is
// silenced for the loop + tail below; the pragma is MSVC-only.
#if defined(_MSC_VER)
#pragma warning(push)
#pragma warning(disable : 4702)
#endif
static EngRenderStaging* eng_render_stage_acquire(uint64_t device,
                                                  VkDevice dev, int64_t need,
                                                  VkResult* err) {
    for (int32_t i = 0; i < ENG_RENDER_STAGING_SLOTS; i++) {
        int32_t slot = (g_stage_cursor + i) % ENG_RENDER_STAGING_SLOTS;
        EngRenderStaging* s = &g_stage[slot];
        if (s->pending) {
            if (eng_render_wait_fence(dev, s->fence) != ENG_OK) {
                *err = VK_ERROR_INITIALIZATION_FAILED;
                return NULL;
            }
            s->pending = 0;
            if (s->tex != 0) {
                EngRenderTexture* ot = eng_render_find_tex((uint64_t)s->tex);
                if (ot) ot->pending = 0;
                s->tex = 0;
            }
            if (s->mesh != 0) {
                EngRenderMesh* om = eng_render_find_mesh((uint64_t)s->mesh);
                if (om) om->pending = 0;
                s->mesh = 0;
            }
        }
        VkResult r = eng_render_stage_ensure(slot, device, dev, need);
        if (r != VK_SUCCESS) { *err = r; return NULL; }
        g_stage_cursor = (slot + 1) % ENG_RENDER_STAGING_SLOTS;
        return s;
    }
    // Unreachable tail (see the function's comment): keeps the function
    // from falling off its end if ENG_RENDER_STAGING_SLOTS ever changes.
    *err = VK_ERROR_INITIALIZATION_FAILED;
    return NULL;
}
#if defined(_MSC_VER)
#pragma warning(pop)
#endif

// Tear down the staging ring for `device` — render::shutdown's last step
// before eng_vk_device_destroy. The ring is process-wide static state
// with no per-slot destroy API (the slots' pool/cb/fence/buffer/memory
// would otherwise outlive the device: vkDestroyDevice sees live children
// — validation OBJ ERROR — and a later device recreate would reuse stale
// handles). Pending uploads are waited first so their fences are safe to
// destroy. Invalid device handle: no-op (nothing of ours can exist).
void eng_render_staging_destroy(uint64_t device) {
    VkDevice dev = eng_vk_raw_device(device);
    if (!dev) return;
    for (int32_t i = 0; i < ENG_RENDER_STAGING_SLOTS; i++) {
        EngRenderStaging* s = &g_stage[i];
        if (!s->used) continue;
        if (s->pending && s->fence != VK_NULL_HANDLE) {
            vkWaitForFences(dev, 1, &s->fence, VK_TRUE, UINT64_MAX);
        }
        if (s->fence != VK_NULL_HANDLE) vkDestroyFence(dev, s->fence, NULL);
        if (s->pool != VK_NULL_HANDLE) vkDestroyCommandPool(dev, s->pool, NULL);
        if (s->mapped != NULL) vkUnmapMemory(dev, s->mem);
        if (s->buf != VK_NULL_HANDLE) vkDestroyBuffer(dev, s->buf, NULL);
        if (s->mem != VK_NULL_HANDLE) vkFreeMemory(dev, s->mem, NULL);
        s->used = 0;
        s->pending = 0;
        s->tex = 0;
        s->mesh = 0;
        s->buf = VK_NULL_HANDLE;
        s->mem = VK_NULL_HANDLE;
        s->mapped = NULL;
        s->cap = 0;
        s->pool = VK_NULL_HANDLE;
        s->cb = VK_NULL_HANDLE;
        s->fence = VK_NULL_HANDLE;
    }
    g_stage_cursor = 0;
}

// M1-T10: the shared upload body — the 2D and cubemap paths differ
// only in the image's flags/layers, the copy regions and the view's
// type (every difference branches on `cube` below). Callers validate
// their arguments first (extent, mip count, exact chain size, non-null
// data — the wrappers below); `width == height` for a cube.
static uint64_t eng_render_texture_create_impl(uint64_t device,
                                               int32_t width, int32_t height,
                                               int32_t cube, int32_t srgb,
                                               int32_t mip_levels,
                                               EngU8Slice chain) {
    VkDevice dev = eng_vk_raw_device(device);
    if (!dev) {
        eng__set_last_error("invalid device handle");
        return 0;
    }
    int64_t need = cube ? eng_render_cube_chain_bytes(width, mip_levels)
                        : eng_render_chain_bytes(width, height, mip_levels);
    int slot = -1;
    for (int i = 0; i < ENG_RENDER_MAX_TEX; i++) {
        if (!g_tex[i].used) { slot = i; break; }
    }
    if (slot < 0) {
        eng__set_last_error("texture table full (ENG_RENDER_MAX_TEX)");
        return 0;
    }

    VkFormat format = srgb ? VK_FORMAT_R8G8B8A8_SRGB
                           : VK_FORMAT_R8G8B8A8_UNORM;

    // Staging slot (round-robin; waits a pending one only when the ring
    // wraps — see eng_render_stage_acquire).
    VkResult sr = VK_SUCCESS;
    EngRenderStaging* st = eng_render_stage_acquire(device, dev, need, &sr);
    if (!st) {
        char msg[160];
        snprintf(msg, sizeof(msg), "staging slot: %s",
                 eng_render_result_str(sr));
        eng__set_last_error(msg);
        return 0;
    }
    // The upload source: the caller's chain bytes into the slot's
    // persistent host-visible mapping (coherent-preferred, so no flush
    // needed before the submit below).
    memcpy(st->mapped, chain.data, (size_t)need);

    // The image itself: optimal-tilled, sampled + transfer, EXCLUSIVE
    // sharing (single graphics family, like the swapchain images).
    VkImage img = VK_NULL_HANDLE;
    VkDeviceMemory mem = VK_NULL_HANDLE;
    {
        VkImageCreateInfo ii;
        memset(&ii, 0, sizeof(ii));
        ii.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO;
        ii.imageType = VK_IMAGE_TYPE_2D;
        ii.extent = (VkExtent3D){ (uint32_t)width, (uint32_t)height, 1 };
        ii.mipLevels = (uint32_t)mip_levels;
        ii.arrayLayers = cube ? 6 : 1;
        if (cube) ii.flags = VK_IMAGE_CREATE_CUBE_COMPATIBLE_BIT;
        ii.format = format;
        ii.tiling = VK_IMAGE_TILING_OPTIMAL;
        ii.usage = VK_IMAGE_USAGE_TRANSFER_SRC_BIT
                 | VK_IMAGE_USAGE_TRANSFER_DST_BIT
                 | VK_IMAGE_USAGE_SAMPLED_BIT;
        ii.samples = VK_SAMPLE_COUNT_1_BIT;
        ii.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
        ii.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
        VkResult r = vkCreateImage(dev, &ii, NULL, &img);
        if (r != VK_SUCCESS) {
            char msg[160];
            snprintf(msg, sizeof(msg), "vkCreateImage: %s",
                     eng_render_result_str(r));
            eng__set_last_error(msg);
            return 0;
        }

        // Device-local preferred (sampling bandwidth); any visible type
        // as fallback (software devices report unified heaps anyway).
        VkPhysicalDevice pd = eng_vk_raw_physical(device);
        VkMemoryRequirements req;
        vkGetImageMemoryRequirements(dev, img, &req);
        VkPhysicalDeviceMemoryProperties mp;
        vkGetPhysicalDeviceMemoryProperties(pd, &mp);
        uint32_t chosen = UINT32_MAX;
        for (uint32_t i = 0; i < mp.memoryTypeCount; i++) {
            if ((req.memoryTypeBits & (1u << i)) == 0) continue;
            if (mp.memoryTypes[i].propertyFlags
                    & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) {
                chosen = i;
                break;
            }
        }
        if (chosen == UINT32_MAX) {
            for (uint32_t i = 0; i < mp.memoryTypeCount; i++) {
                if ((req.memoryTypeBits & (1u << i)) == 0) continue;
                if (mp.memoryTypes[i].propertyFlags
                        & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT) {
                    chosen = i;
                    break;
                }
            }
        }
        if (chosen == UINT32_MAX) {
            vkDestroyImage(dev, img, NULL);
            eng__set_last_error("no suitable memory type for texture image");
            return 0;
        }
        VkMemoryAllocateInfo ai;
        memset(&ai, 0, sizeof(ai));
        ai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
        ai.allocationSize = req.size;
        ai.memoryTypeIndex = chosen;
        r = vkAllocateMemory(dev, &ai, NULL, &mem);
        if (r != VK_SUCCESS) {
            vkDestroyImage(dev, img, NULL);
            char msg[160];
            snprintf(msg, sizeof(msg), "vkAllocateMemory: %s",
                     eng_render_result_str(r));
            eng__set_last_error(msg);
            return 0;
        }
        eng_render_mem_track((int64_t)ai.allocationSize);
        r = vkBindImageMemory(dev, img, mem, 0);
        if (r != VK_SUCCESS) {
            vkFreeMemory(dev, mem, NULL);
            vkDestroyImage(dev, img, NULL);
            char msg[160];
            snprintf(msg, sizeof(msg), "vkBindImageMemory: %s",
                     eng_render_result_str(r));
            eng__set_last_error(msg);
            return 0;
        }
    }

    // Record the upload: UNDEFINED -> TRANSFER_DST, one copy per level
    // (chain offsets), then TRANSFER_DST -> SHADER_READ_ONLY for the
    // whole mip range. EXCLUSIVE image on the single graphics family:
    // barriers name the family for src+dst (no ownership transfer),
    // same convention as the readback barriers above.
    uint32_t fam = (uint32_t)eng_vk_raw_graphics_family(device);
    vkResetCommandBuffer(st->cb, 0);
    VkCommandBufferBeginInfo bi;
    memset(&bi, 0, sizeof(bi));
    bi.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
    bi.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
    VkResult r = vkBeginCommandBuffer(st->cb, &bi);
    if (r != VK_SUCCESS) {
        vkFreeMemory(dev, mem, NULL);
        vkDestroyImage(dev, img, NULL);
        char msg[160];
        snprintf(msg, sizeof(msg), "vkBeginCommandBuffer: %s",
                 eng_render_result_str(r));
        eng__set_last_error(msg);
        return 0;
    }

    VkImageMemoryBarrier b;
    memset(&b, 0, sizeof(b));
    b.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
    b.dstAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
    b.oldLayout = VK_IMAGE_LAYOUT_UNDEFINED;
    b.newLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
    b.image = img;
    b.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    b.subresourceRange.levelCount = (uint32_t)mip_levels;
    b.subresourceRange.layerCount = cube ? 6 : 1;
    b.srcQueueFamilyIndex = fam;
    b.dstQueueFamilyIndex = fam;
    vkCmdPipelineBarrier(st->cb, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,
                         VK_PIPELINE_STAGE_TRANSFER_BIT, 0,
                         0, NULL, 0, NULL, 1, &b);

    // One copy region per (level[, face]): a cube's chain is level-
    // major with the 6 faces of each level consecutive (Vulkan layer
    // order +X, -X, +Y, -Y, +Z, -Z), so a face's buffer offset is the
    // level offset plus face * lw*lh*4.
    for (int32_t lv = 0; lv < mip_levels; lv++) {
        int32_t lw, lh;
        eng_render_tex_dim(width, height, lv, &lw, &lh);
        // A cube chain is level-major with 6 faces per level, so its
        // level offset is the 2D chain offset scaled by the face count
        // (eng_render_chain_offset alone omits the faces).
        // A cube chain is level-major with 6 faces per level, so its
        // level offset is the 2D chain offset scaled by the face count
        // (eng_render_chain_offset alone omits the faces).
        int64_t level_off = (int64_t)(cube ? 6 : 1)
                            * eng_render_chain_offset(width, height, lv);
        int32_t n_faces = cube ? 6 : 1;
        for (int32_t f = 0; f < n_faces; f++) {
            VkBufferImageCopy region;
            memset(&region, 0, sizeof(region));
            region.bufferOffset =
                (VkDeviceSize)(level_off + (int64_t)f * lw * lh * 4);
            region.imageSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
            region.imageSubresource.mipLevel = (uint32_t)lv;
            region.imageSubresource.baseArrayLayer = cube ? (uint32_t)f : 0;
            region.imageSubresource.layerCount = 1;
            region.imageExtent = (VkExtent3D){ (uint32_t)lw, (uint32_t)lh, 1 };
            vkCmdCopyBufferToImage(st->cb, st->buf, img,
                                   VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
                                   1, &region);
        }
    }

    memset(&b, 0, sizeof(b));
    b.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
    b.srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
    b.dstAccessMask = VK_ACCESS_SHADER_READ_BIT;
    b.oldLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
    b.newLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    b.image = img;
    b.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    b.subresourceRange.levelCount = (uint32_t)mip_levels;
    b.subresourceRange.layerCount = cube ? 6 : 1;
    b.srcQueueFamilyIndex = fam;
    b.dstQueueFamilyIndex = fam;
    vkCmdPipelineBarrier(st->cb, VK_PIPELINE_STAGE_TRANSFER_BIT,
                         VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT, 0,
                         0, NULL, 0, NULL, 1, &b);

    r = vkEndCommandBuffer(st->cb);
    if (r != VK_SUCCESS) {
        vkFreeMemory(dev, mem, NULL);
        vkDestroyImage(dev, img, NULL);
        char msg[160];
        snprintf(msg, sizeof(msg), "vkEndCommandBuffer: %s",
                 eng_render_result_str(r));
        eng__set_last_error(msg);
        return 0;
    }

    // Submit on the graphics queue with the slot's fence — async: the
    // caller waits via eng_render_texture_wait before sampling or
    // destroying (R-ASSET-3).
    vkResetFences(dev, 1, &st->fence);
    VkSubmitInfo si;
    memset(&si, 0, sizeof(si));
    si.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
    si.commandBufferCount = 1;
    si.pCommandBuffers = &st->cb;
    r = vkQueueSubmit(eng_vk_raw_queue(device), 1, &si, st->fence);
    if (r != VK_SUCCESS) {
        vkFreeMemory(dev, mem, NULL);
        vkDestroyImage(dev, img, NULL);
        char msg[160];
        snprintf(msg, sizeof(msg), "vkQueueSubmit: %s",
                 eng_render_result_str(r));
        eng__set_last_error(msg);
        return 0;
    }

    st->pending = 1;
    st->tex = (uint64_t)(slot + 1);

    // Sampled-image view (M1-T7 descriptor writes): created after the
    // submit so a failure can wait the fence instead of tearing down an
    // in-flight image (the texture_destroy pending pattern).
    VkImageView view = VK_NULL_HANDLE;
    {
        VkImageViewCreateInfo vi;
        memset(&vi, 0, sizeof(vi));
        vi.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO;
        vi.image = img;
        vi.viewType = cube ? VK_IMAGE_VIEW_TYPE_CUBE : VK_IMAGE_VIEW_TYPE_2D;
        vi.format = format;
        vi.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
        vi.subresourceRange.levelCount = (uint32_t)mip_levels;
        vi.subresourceRange.layerCount = cube ? 6 : 1;
        r = vkCreateImageView(dev, &vi, NULL, &view);
    }
    if (r != VK_SUCCESS) {
        vkWaitForFences(dev, 1, &st->fence, VK_TRUE, UINT64_MAX);
        st->pending = 0;
        st->tex = 0;
        vkDestroyImage(dev, img, NULL);
        vkFreeMemory(dev, mem, NULL);
        char msg[160];
        snprintf(msg, sizeof(msg), "vkCreateImageView: %s",
                 eng_render_result_str(r));
        eng__set_last_error(msg);
        return 0;
    }

    EngRenderTexture* t = &g_tex[slot];
    memset(t, 0, sizeof(*t));
    t->used = 1;
    t->pending = 1;
    // The STAGING-ring slot (st), not the texture-table index: wait /
    // destroy / readback look the fence up through g_stage[t->slot].
    // Recording the table index here waits the wrong fence whenever a
    // table slot is reused after a destroy (mesh_create had the same bug
    // until M1-T5's test caught it).
    t->slot = (int32_t)(st - g_stage);
    t->device = device;
    t->dev = dev;
    t->img = img;
    t->view = view;
    t->mem = mem;
    t->format = format;
    t->width = width;
    t->height = height;
    t->mip_levels = mip_levels;
    t->srgb = srgb;
    t->is_cube = cube;
    return (uint64_t)(slot + 1);
}

uint64_t eng_render_texture_create(uint64_t device, int32_t width,
                                   int32_t height, int32_t srgb,
                                   int32_t mip_levels, EngU8Slice chain) {
    if (width <= 0 || height <= 0) {
        eng__set_last_error("texture extent must be positive");
        return 0;
    }
    if (mip_levels < 1 || mip_levels > 32) {
        eng__set_last_error("mip_levels must be 1..32");
        return 0;
    }
    int64_t need = eng_render_chain_bytes(width, height, mip_levels);
    if (chain.len != need) {
        char msg[160];
        snprintf(msg, sizeof(msg),
                 "chain size %lld != %lld bytes for %dx%d x %d mip levels "
                 "(levels concatenated, level 0 first)",
                 (long long)chain.len, (long long)need, width, height,
                 mip_levels);
        eng__set_last_error(msg);
        return 0;
    }
    // Issue #2's defect class (a sized slice with a null data pointer):
    // the upload memcpy below would read from NULL — reject up front.
    if (need > 0 && !chain.data) {
        eng__set_last_error("texture chain pointer is null");
        return 0;
    }
    return eng_render_texture_create_impl(device, width, height, 0, srgb,
                                          mip_levels, chain);
}

uint64_t eng_render_texture_create_cube(uint64_t device, int32_t size,
                                        int32_t srgb, int32_t mip_levels,
                                        EngU8Slice chain) {
    if (size <= 0) {
        eng__set_last_error("cubemap face size must be positive");
        return 0;
    }
    if (mip_levels < 1 || mip_levels > 32) {
        eng__set_last_error("mip_levels must be 1..32");
        return 0;
    }
    int64_t need = eng_render_cube_chain_bytes(size, mip_levels);
    if (chain.len != need) {
        char msg[160];
        snprintf(msg, sizeof(msg),
                 "cube chain size %lld != %lld bytes (%d^2 x %d faces x %d "
                 "mips, Vulkan face order)",
                 (long long)chain.len, (long long)need, size, mip_levels,
                 6);
        eng__set_last_error(msg);
        return 0;
    }
    if (need > 0 && !chain.data) {
        eng__set_last_error("cubemap chain pointer is null");
        return 0;
    }
    return eng_render_texture_create_impl(device, size, size, 1, srgb,
                                          mip_levels, chain);
}

// M2-T3a (R-REN-6): a depth texture for the shadow pass — D32_SFLOAT,
// depth-attachment writes + sampled reads, no mips, single layer. No
// staging upload: the shadow pass's loadOp CLEAR initializes the image
// (initialLayout UNDEFINED), so `pending` stays 0 and wait/destroy skip
// the staging ring (texture_wait is idempotent on pending == 0). The
// sampled-image view carries the DEPTH aspect; eng_render_draw_mesh's
// texture slots bind it like any 2D handle (is_cube 0), and the layout
// it is sampled in (SHADER_READ_ONLY) is the depth-only render pass's
// finalLayout.
uint64_t eng_render_texture_create_depth(uint64_t device, int32_t width,
                                         int32_t height) {
    VkDevice dev = eng_vk_raw_device(device);
    if (!dev) {
        eng__set_last_error("invalid device handle");
        return 0;
    }
    if (width <= 0 || height <= 0) {
        eng__set_last_error("depth texture extent must be positive");
        return 0;
    }
    int slot = -1;
    for (int i = 0; i < ENG_RENDER_MAX_TEX; i++) {
        if (!g_tex[i].used) { slot = i; break; }
    }
    if (slot < 0) {
        eng__set_last_error("texture table full (ENG_RENDER_MAX_TEX)");
        return 0;
    }

    VkImage img = VK_NULL_HANDLE;
    VkDeviceMemory mem = VK_NULL_HANDLE;
    VkImageView view = VK_NULL_HANDLE;
    {
        VkImageCreateInfo ii;
        memset(&ii, 0, sizeof(ii));
        ii.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO;
        ii.imageType = VK_IMAGE_TYPE_2D;
        ii.extent = (VkExtent3D){ (uint32_t)width, (uint32_t)height, 1 };
        ii.mipLevels = 1;
        ii.arrayLayers = 1;
        ii.format = VK_FORMAT_D32_SFLOAT;
        ii.tiling = VK_IMAGE_TILING_OPTIMAL;
        ii.usage = VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT
                 | VK_IMAGE_USAGE_SAMPLED_BIT;
        ii.samples = VK_SAMPLE_COUNT_1_BIT;
        ii.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
        ii.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
        VkResult r = vkCreateImage(dev, &ii, NULL, &img);
        if (r != VK_SUCCESS) {
            char msg[160];
            snprintf(msg, sizeof(msg), "vkCreateImage (depth texture): %s",
                     eng_render_result_str(r));
            eng__set_last_error(msg);
            return 0;
        }

        // Device-local preferred, any visible fallback (the texture
        // upload's memory-type choice).
        VkPhysicalDevice pd = eng_vk_raw_physical(device);
        VkMemoryRequirements req;
        vkGetImageMemoryRequirements(dev, img, &req);
        VkPhysicalDeviceMemoryProperties mp;
        vkGetPhysicalDeviceMemoryProperties(pd, &mp);
        uint32_t chosen = UINT32_MAX;
        for (uint32_t i = 0; i < mp.memoryTypeCount; i++) {
            if ((req.memoryTypeBits & (1u << i)) == 0) continue;
            if (mp.memoryTypes[i].propertyFlags
                    & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) {
                chosen = i;
                break;
            }
        }
        if (chosen == UINT32_MAX) {
            for (uint32_t i = 0; i < mp.memoryTypeCount; i++) {
                if ((req.memoryTypeBits & (1u << i)) == 0) continue;
                if (mp.memoryTypes[i].propertyFlags
                        & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT) {
                    chosen = i;
                    break;
                }
            }
        }
        if (chosen == UINT32_MAX) {
            vkDestroyImage(dev, img, NULL);
            eng__set_last_error("no suitable memory type for depth texture");
            return 0;
        }
        VkMemoryAllocateInfo ai;
        memset(&ai, 0, sizeof(ai));
        ai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
        ai.allocationSize = req.size;
        ai.memoryTypeIndex = chosen;
        r = vkAllocateMemory(dev, &ai, NULL, &mem);
        if (r != VK_SUCCESS) {
            char msg[160];
            snprintf(msg, sizeof(msg), "vkAllocateMemory (depth texture): %s",
                     eng_render_result_str(r));
            eng__set_last_error(msg);
            vkDestroyImage(dev, img, NULL);
            return 0;
        }
        eng_render_mem_track((int64_t)ai.allocationSize);
        r = vkBindImageMemory(dev, img, mem, 0);
        if (r != VK_SUCCESS) {
            char msg[160];
            snprintf(msg, sizeof(msg), "vkBindImageMemory (depth texture): %s",
                     eng_render_result_str(r));
            eng__set_last_error(msg);
            vkFreeMemory(dev, mem, NULL);
            vkDestroyImage(dev, img, NULL);
            return 0;
        }

        // Sampled-image view: DEPTH aspect (a mismatched mask is a
        // validation error — eng_render_depth_aspects' rule).
        VkImageViewCreateInfo vi;
        memset(&vi, 0, sizeof(vi));
        vi.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO;
        vi.image = img;
        vi.viewType = VK_IMAGE_VIEW_TYPE_2D;
        vi.format = VK_FORMAT_D32_SFLOAT;
        vi.subresourceRange.aspectMask = VK_IMAGE_ASPECT_DEPTH_BIT;
        vi.subresourceRange.levelCount = 1;
        vi.subresourceRange.layerCount = 1;
        r = vkCreateImageView(dev, &vi, NULL, &view);
        if (r != VK_SUCCESS) {
            char msg[160];
            snprintf(msg, sizeof(msg),
                     "vkCreateImageView (depth texture): %s",
                     eng_render_result_str(r));
            eng__set_last_error(msg);
            vkFreeMemory(dev, mem, NULL);
            vkDestroyImage(dev, img, NULL);
            return 0;
        }
    }

    EngRenderTexture* t = &g_tex[slot];
    memset(t, 0, sizeof(*t));
    t->used = 1;
    t->pending = 0; // never uploaded — see the function comment
    t->slot = -1;   // no staging slot (wait/destroy key off pending)
    t->device = device;
    t->dev = dev;
    t->img = img;
    t->view = view;
    t->mem = mem;
    t->format = VK_FORMAT_D32_SFLOAT;
    t->width = width;
    t->height = height;
    t->mip_levels = 1;
    t->srgb = 0;
    t->is_cube = 0;
    return (uint64_t)(slot + 1);
}

// M2-T5 (R-REN-7): the post chain's offscreen COLOR target — the scene's
// HDR color (VK_FORMAT_R16G16B16A16_SFLOAT, 97) or the tonemap pass's
// LDR output (VK_FORMAT_R8G8B8A8_UNORM, 37). Same no-upload shape as
// texture_create_depth (the offscreen pass's loadOp CLEAR initializes
// it — wait/fence are immediate no-ops); COLOR_ATTACHMENT + SAMPLED
// usage, sampled-image view, COLOR aspect. The render pass that draws
// it is render_pass_create_offscreen; the pass after it samples it
// through barrier_color_read.
uint64_t eng_render_texture_create_color(uint64_t device, int32_t width,
                                         int32_t height, int32_t format) {
    VkDevice dev = eng_vk_raw_device(device);
    if (!dev) {
        eng__set_last_error("invalid device handle");
        return 0;
    }
    if (width <= 0 || height <= 0) {
        eng__set_last_error("color texture extent must be positive");
        return 0;
    }
    // The post chain's two target formats — anything else is a caller
    // error (the pass + framebuffer validation key off these).
    if (format != 97 && format != 37) {
        char msg[128];
        snprintf(msg, sizeof(msg),
                 "texture_create_color: format %d not supported (want "
                 "R16G16B16A16_SFLOAT = 97 or R8G8B8A8_UNORM = 37)",
                 format);
        eng__set_last_error(msg);
        return 0;
    }
    int slot = -1;
    for (int i = 0; i < ENG_RENDER_MAX_TEX; i++) {
        if (!g_tex[i].used) { slot = i; break; }
    }
    if (slot < 0) {
        eng__set_last_error("texture table full (ENG_RENDER_MAX_TEX)");
        return 0;
    }

    VkImage img = VK_NULL_HANDLE;
    VkDeviceMemory mem = VK_NULL_HANDLE;
    VkImageView view = VK_NULL_HANDLE;
    {
        VkImageCreateInfo ii;
        memset(&ii, 0, sizeof(ii));
        ii.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO;
        ii.imageType = VK_IMAGE_TYPE_2D;
        ii.extent = (VkExtent3D){ (uint32_t)width, (uint32_t)height, 1 };
        ii.mipLevels = 1;
        ii.arrayLayers = 1;
        ii.format = (VkFormat)format;
        ii.tiling = VK_IMAGE_TILING_OPTIMAL;
        ii.usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT
                 | VK_IMAGE_USAGE_SAMPLED_BIT;
        ii.samples = VK_SAMPLE_COUNT_1_BIT;
        ii.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
        ii.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
        VkResult r = vkCreateImage(dev, &ii, NULL, &img);
        if (r != VK_SUCCESS) {
            char msg[160];
            snprintf(msg, sizeof(msg), "vkCreateImage (color texture): %s",
                     eng_render_result_str(r));
            eng__set_last_error(msg);
            return 0;
        }

        // Device-local preferred, any visible fallback (the depth
        // texture's memory-type choice).
        VkPhysicalDevice pd = eng_vk_raw_physical(device);
        VkMemoryRequirements req;
        vkGetImageMemoryRequirements(dev, img, &req);
        VkPhysicalDeviceMemoryProperties mp;
        vkGetPhysicalDeviceMemoryProperties(pd, &mp);
        uint32_t chosen = UINT32_MAX;
        for (uint32_t i = 0; i < mp.memoryTypeCount; i++) {
            if ((req.memoryTypeBits & (1u << i)) == 0) continue;
            if (mp.memoryTypes[i].propertyFlags
                    & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) {
                chosen = i;
                break;
            }
        }
        if (chosen == UINT32_MAX) {
            for (uint32_t i = 0; i < mp.memoryTypeCount; i++) {
                if ((req.memoryTypeBits & (1u << i)) == 0) continue;
                if (mp.memoryTypes[i].propertyFlags
                        & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT) {
                    chosen = i;
                    break;
                }
            }
        }
        if (chosen == UINT32_MAX) {
            vkDestroyImage(dev, img, NULL);
            eng__set_last_error("no suitable memory type for color texture");
            return 0;
        }
        VkMemoryAllocateInfo ai;
        memset(&ai, 0, sizeof(ai));
        ai.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
        ai.allocationSize = req.size;
        ai.memoryTypeIndex = chosen;
        r = vkAllocateMemory(dev, &ai, NULL, &mem);
        if (r != VK_SUCCESS) {
            char msg[160];
            snprintf(msg, sizeof(msg), "vkAllocateMemory (color texture): %s",
                     eng_render_result_str(r));
            eng__set_last_error(msg);
            vkDestroyImage(dev, img, NULL);
            return 0;
        }
        eng_render_mem_track((int64_t)ai.allocationSize);
        r = vkBindImageMemory(dev, img, mem, 0);
        if (r != VK_SUCCESS) {
            char msg[160];
            snprintf(msg, sizeof(msg), "vkBindImageMemory (color texture): %s",
                     eng_render_result_str(r));
            eng__set_last_error(msg);
            vkFreeMemory(dev, mem, NULL);
            vkDestroyImage(dev, img, NULL);
            return 0;
        }

        // Sampled-image view: COLOR aspect (the post passes sample it;
        // the drawing pass's attachment reference uses the same view).
        VkImageViewCreateInfo vi;
        memset(&vi, 0, sizeof(vi));
        vi.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO;
        vi.image = img;
        vi.viewType = VK_IMAGE_VIEW_TYPE_2D;
        vi.format = (VkFormat)format;
        vi.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
        vi.subresourceRange.levelCount = 1;
        vi.subresourceRange.layerCount = 1;
        r = vkCreateImageView(dev, &vi, NULL, &view);
        if (r != VK_SUCCESS) {
            char msg[160];
            snprintf(msg, sizeof(msg),
                     "vkCreateImageView (color texture): %s",
                     eng_render_result_str(r));
            eng__set_last_error(msg);
            vkFreeMemory(dev, mem, NULL);
            vkDestroyImage(dev, img, NULL);
            return 0;
        }
    }

    EngRenderTexture* t = &g_tex[slot];
    memset(t, 0, sizeof(*t));
    t->used = 1;
    t->pending = 0; // never uploaded — see the function comment
    t->slot = -1;   // no staging slot (wait/destroy key off pending)
    t->device = device;
    t->dev = dev;
    t->img = img;
    t->view = view;
    t->mem = mem;
    t->format = (VkFormat)format;
    t->width = width;
    t->height = height;
    t->mip_levels = 1;
    t->srgb = 0; // linear targets — the tonemap output is linear, the
                 // swapchain format decides the encode on store
    t->is_cube = 0;
    return (uint64_t)(slot + 1);
}

// M2-T3a (R-REN-6): the shadow map's write -> read dependency. The
// depth-only pass wrote the D32 image (its finalLayout leaves the
// attachment SHADER_READ_ONLY_OPTIMAL); the pass after it samples that
// image. No layout transition happens here — the barrier is pure
// execution/memory visibility: everything recorded before it (the depth
// pass) becomes visible to the fragment shader stage of everything
// recorded after it. `texture` is an eng_render_texture_create_depth
// handle; call between begin_frame/end_frame, after the depth pass's
// end_pass and before the sampling pass begins.
int32_t eng_render_barrier_depth_read(uint64_t swapchain, uint64_t texture) {
    const char* why = NULL;
    VkCommandBuffer cb = eng_render_frame_cb(swapchain, &why);
    if (!cb) {
        eng__set_last_error(why);
        return ENG_ERR_BAD_ARG;
    }
    EngRenderTexture* t = eng_render_find_tex(texture);
    if (!t || t->format != VK_FORMAT_D32_SFLOAT) {
        eng__set_last_error("barrier_depth_read needs a depth texture "
                            "(eng_render_texture_create_depth)");
        return ENG_ERR_BAD_ARG;
    }
    int32_t fam = eng_vk_raw_graphics_family(t->device);
    if (fam < 0) {
        eng__set_last_error("no graphics queue family");
        return ENG_ERR_BAD_ARG;
    }
    VkImageMemoryBarrier b;
    memset(&b, 0, sizeof(b));
    b.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
    b.srcAccessMask = VK_ACCESS_MEMORY_WRITE_BIT;
    b.dstAccessMask = VK_ACCESS_SHADER_READ_BIT;
    b.oldLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    b.newLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    b.image = t->img;
    b.subresourceRange.aspectMask = VK_IMAGE_ASPECT_DEPTH_BIT;
    b.subresourceRange.levelCount = 1;
    b.subresourceRange.layerCount = 1;
    b.srcQueueFamilyIndex = (uint32_t)fam;
    b.dstQueueFamilyIndex = (uint32_t)fam;
    vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
                         VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT, 0,
                         0, NULL, 0, NULL, 1, &b);
    return ENG_OK;
}

// M2-T5 (R-REN-7): the post chain's color-target write -> read
// dependency — barrier_depth_read's shape verbatim (pure execution/
// memory visibility, no layout transition: the offscreen pass's
// finalLayout leaves the attachment SHADER_READ_ONLY_OPTIMAL), COLOR
// aspect, for texture_create_color handles (the HDR scene target before
// the tonemap pass samples it, the LDR target before the FXAA pass).
int32_t eng_render_barrier_color_read(uint64_t swapchain, uint64_t texture) {
    const char* why = NULL;
    VkCommandBuffer cb = eng_render_frame_cb(swapchain, &why);
    if (!cb) {
        eng__set_last_error(why);
        return ENG_ERR_BAD_ARG;
    }
    EngRenderTexture* t = eng_render_find_tex(texture);
    if (!t || (t->format != VK_FORMAT_R16G16B16A16_SFLOAT &&
               t->format != VK_FORMAT_R8G8B8A8_UNORM)) {
        eng__set_last_error("barrier_color_read needs a color target "
                            "(eng_render_texture_create_color)");
        return ENG_ERR_BAD_ARG;
    }
    int32_t fam = eng_vk_raw_graphics_family(t->device);
    if (fam < 0) {
        eng__set_last_error("no graphics queue family");
        return ENG_ERR_BAD_ARG;
    }
    VkImageMemoryBarrier b;
    memset(&b, 0, sizeof(b));
    b.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
    b.srcAccessMask = VK_ACCESS_MEMORY_WRITE_BIT;
    b.dstAccessMask = VK_ACCESS_SHADER_READ_BIT;
    b.oldLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    b.newLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    b.image = t->img;
    b.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    b.subresourceRange.levelCount = 1;
    b.subresourceRange.layerCount = 1;
    b.srcQueueFamilyIndex = (uint32_t)fam;
    b.dstQueueFamilyIndex = (uint32_t)fam;
    vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,
                         VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT, 0,
                         0, NULL, 0, NULL, 1, &b);
    return ENG_OK;
}

int32_t eng_render_texture_wait(uint64_t texture) {
    EngRenderTexture* t = eng_render_find_tex(texture);
    if (!t) {
        eng__set_last_error("invalid texture handle");
        return ENG_ERR_BAD_ARG;
    }
    if (!t->pending) return ENG_OK; // already waited (idempotent)
    EngRenderStaging* s = &g_stage[t->slot];
    int32_t r = eng_render_wait_fence(t->dev, s->fence);
    if (r != ENG_OK) return r;
    t->pending = 0;
    s->pending = 0;
    s->tex = 0;
    return ENG_OK;
}

int32_t eng_render_texture_fence_done(uint64_t texture) {
    EngRenderTexture* t = eng_render_find_tex(texture);
    return (t && !t->pending) ? 1 : 0;
}

int32_t eng_render_texture_readback(uint64_t texture, int32_t level,
                                    EngU8Slice out) {
    EngRenderTexture* t = eng_render_find_tex(texture);
    if (!t) {
        eng__set_last_error("invalid texture handle");
        return ENG_ERR_BAD_ARG;
    }
    if (level < 0 || level >= t->mip_levels) {
        eng__set_last_error("mip level out of range");
        return ENG_ERR_BAD_ARG;
    }
    int32_t lw, lh;
    eng_render_tex_dim(t->width, t->height, level, &lw, &lh);
    // M1-T10: a cubemap returns all 6 faces of the level (Vulkan layer
    // order +X, -X, +Y, -Y, +Z, -Z), one face after another.
    int64_t need = (int64_t)lw * lh * 4 * (t->is_cube ? 6 : 1);
    if (out.len != need) {
        char msg[160];
        snprintf(msg, sizeof(msg),
                 "readback buffer %lld != %lld bytes for level %d",
                 (long long)out.len, (long long)need, level);
        eng__set_last_error(msg);
        return ENG_ERR_BAD_ARG;
    }
    // Issue #2's defect class: a sized slice with a null data pointer —
    // the copy-out memcpy below would write to NULL.
    if (need > 0 && !out.data) {
        eng__set_last_error("readback out pointer is null");
        return ENG_ERR_BAD_ARG;
    }

    // A pending upload must complete first (the image is not readable
    // until its fence signals).
    if (t->pending) {
        EngRenderStaging* s = &g_stage[t->slot];
        int32_t wr = eng_render_wait_fence(t->dev, s->fence);
        if (wr != ENG_OK) return wr;
        t->pending = 0;
        s->pending = 0;
        s->tex = 0;
    }

    // One-shot host-visible staging buffer + pool + cb + fence: submit,
    // wait, copy out, tear down. (Blocking by design — readback is a
    // test/debug path, not a per-frame one.)
    VkDevice dev = t->dev;
    VkBuffer buf = VK_NULL_HANDLE;
    VkDeviceMemory mem = VK_NULL_HANDLE;
    void* mapped = NULL;
    VkCommandPool pool = VK_NULL_HANDLE;
    VkCommandBuffer cb = VK_NULL_HANDLE;
    VkFence fence = VK_NULL_HANDLE;
    int32_t ret = ENG_ERR_VK_CALL;
    char msg[160] = "";

    {
        VkBufferCreateInfo bi;
        memset(&bi, 0, sizeof(bi));
        bi.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
        bi.size = (VkDeviceSize)need;
        bi.usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT;
        bi.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
        VkResult r = vkCreateBuffer(dev, &bi, NULL, &buf);
        if (r != VK_SUCCESS) {
            eng_render_vk_err(msg, sizeof(msg), "readback buffer", r);
            goto done;
        }
        r = eng_render_alloc_uniform_mem(t->device, dev, buf, need,
                                         &mem, &mapped);
        if (r != VK_SUCCESS) {
            eng_render_vk_err(msg, sizeof(msg), "readback staging", r);
            goto done;
        }

        int32_t fam_i = eng_vk_raw_graphics_family(t->device);
        if (fam_i < 0) {
            eng__set_last_error("device has no graphics queue family");
            goto done;
        }
        uint32_t fam = (uint32_t)fam_i;
        {
            VkCommandPoolCreateInfo ci;
            memset(&ci, 0, sizeof(ci));
            ci.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO;
            ci.queueFamilyIndex = fam;
            VkResult r2 = vkCreateCommandPool(dev, &ci, NULL, &pool);
            if (r2 != VK_SUCCESS) {
                eng_render_vk_err(msg, sizeof(msg), "readback pool", r2);
                goto done;
            }
        }
        {
            VkCommandBufferAllocateInfo ai;
            memset(&ai, 0, sizeof(ai));
            ai.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO;
            ai.commandPool = pool;
            ai.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY;
            ai.commandBufferCount = 1;
            VkResult r2 = vkAllocateCommandBuffers(dev, &ai, &cb);
            if (r2 != VK_SUCCESS) {
                eng_render_vk_err(msg, sizeof(msg), "readback cb", r2);
                goto done;
            }
        }
        {
            VkFenceCreateInfo fi;
            memset(&fi, 0, sizeof(fi));
            fi.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO;
            VkResult r2 = vkCreateFence(dev, &fi, NULL, &fence);
            if (r2 != VK_SUCCESS) {
                eng_render_vk_err(msg, sizeof(msg), "readback fence", r2);
                goto done;
            }
        }

        VkCommandBufferBeginInfo bi2;
        memset(&bi2, 0, sizeof(bi2));
        bi2.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
        bi2.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
        r = vkBeginCommandBuffer(cb, &bi2);
        if (r != VK_SUCCESS) {
            eng_render_vk_err(msg, sizeof(msg), "readback begin", r);
            goto done;
        }

        VkImageMemoryBarrier b;
        memset(&b, 0, sizeof(b));
        b.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
        b.srcAccessMask = VK_ACCESS_SHADER_READ_BIT;
        b.dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT;
        b.oldLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
        b.newLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
        b.image = t->img;
        b.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
        b.subresourceRange.baseMipLevel = (uint32_t)level;
        b.subresourceRange.levelCount = 1;
        b.subresourceRange.layerCount = t->is_cube ? 6 : 1;
        b.srcQueueFamilyIndex = fam;
        b.dstQueueFamilyIndex = fam;
        vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT,
                             VK_PIPELINE_STAGE_TRANSFER_BIT, 0,
                             0, NULL, 0, NULL, 1, &b);

        VkBufferImageCopy region;
        memset(&region, 0, sizeof(region));
        region.imageSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
        region.imageSubresource.mipLevel = (uint32_t)level;
        region.imageSubresource.layerCount = t->is_cube ? 6 : 1;
        region.imageExtent = (VkExtent3D){ (uint32_t)lw, (uint32_t)lh, 1 };
        vkCmdCopyImageToBuffer(cb, t->img,
                               VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                               buf, 1, &region);

        memset(&b, 0, sizeof(b));
        b.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER;
        b.srcAccessMask = VK_ACCESS_TRANSFER_READ_BIT;
        b.dstAccessMask = VK_ACCESS_SHADER_READ_BIT;
        b.oldLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
        b.newLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
        b.image = t->img;
        b.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
        b.subresourceRange.baseMipLevel = (uint32_t)level;
        b.subresourceRange.levelCount = 1;
        b.subresourceRange.layerCount = t->is_cube ? 6 : 1;
        b.srcQueueFamilyIndex = fam;
        b.dstQueueFamilyIndex = fam;
        vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TRANSFER_BIT,
                             VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT, 0,
                             0, NULL, 0, NULL, 1, &b);

        r = vkEndCommandBuffer(cb);
        if (r != VK_SUCCESS) {
            eng_render_vk_err(msg, sizeof(msg), "readback end", r);
            goto done;
        }

        VkSubmitInfo si;
        memset(&si, 0, sizeof(si));
        si.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
        si.commandBufferCount = 1;
        si.pCommandBuffers = &cb;
        r = vkQueueSubmit(eng_vk_raw_queue(t->device), 1, &si, fence);
        if (r != VK_SUCCESS) {
            eng_render_vk_err(msg, sizeof(msg), "readback submit", r);
            goto done;
        }

        r = vkWaitForFences(dev, 1, &fence, VK_TRUE, UINT64_MAX);
        if (r != VK_SUCCESS) {
            eng_render_vk_err(msg, sizeof(msg), "readback wait", r);
            goto done;
        }

        memcpy(out.data, mapped, (size_t)need);
        ret = ENG_OK;
    }

done:
    if (ret != ENG_OK && msg[0] == '\0') {
        // A goto'd error without its own message: name the failing call
        // generically (the per-step messages above cover the rest).
        eng__set_last_error("texture readback failed");
    }
    if (fence != VK_NULL_HANDLE) vkDestroyFence(dev, fence, NULL);
    if (cb != VK_NULL_HANDLE) vkFreeCommandBuffers(dev, pool, 1, &cb);
    if (pool != VK_NULL_HANDLE) vkDestroyCommandPool(dev, pool, NULL);
    if (mapped) vkUnmapMemory(dev, mem);
    if (mem != VK_NULL_HANDLE) vkFreeMemory(dev, mem, NULL);
    if (buf != VK_NULL_HANDLE) vkDestroyBuffer(dev, buf, NULL);
    return ret;
}

void eng_render_texture_destroy(uint64_t texture) {
    EngRenderTexture* t = eng_render_find_tex(texture);
    if (!t) return; // invalid/double-destroy: safe no-op
    if (t->pending) {
        // Best-effort wait: destroying an image with a pending upload
        // would be a use-after-free on the GPU side.
        EngRenderStaging* s = &g_stage[t->slot];
        vkWaitForFences(t->dev, 1, &s->fence, VK_TRUE, UINT64_MAX);
        s->pending = 0;
        s->tex = 0;
    }
    vkDestroyImageView(t->dev, t->view, NULL);
    vkDestroyImage(t->dev, t->img, NULL);
    vkFreeMemory(t->dev, t->mem, NULL);
    memset(t, 0, sizeof(*t));
}

int32_t eng_render_texture_live_count(void) {
    int32_t n = 0;
    for (int i = 0; i < ENG_RENDER_MAX_TEX; i++) {
        if (g_tex[i].used) n++;
    }
    return n;
}

// --- Meshes (M1-T5, R-ASSET-3/5, ADR-04) -----------------------------------------
//
// Per-primitive vertex + index buffers, uploaded through the texture
// staging ring (same slots, same fence pattern — async: wait before
// use). The copies need no barriers: two independent buffer-to-buffer
// copies in one submit, the staging mapping written coherently by the
// host (the texture path's assumption).

// The shared upload core (M3-T2): `skin` empty/zero-length = the plain
// mesh; vert_count * ENG_RENDER_MESH_SKIN_FLOATS floats = the skinned
// variant. eng_render_mesh_create / eng_render_mesh_create_skin are the
// two public faces.
static uint64_t eng_render_mesh_create_impl(uint64_t device,
                                            EngF32Slice verts,
                                            int64_t vert_count,
                                            EngU32Slice indices,
                                            int64_t index_count,
                                            EngF32Slice skin) {
    VkDevice dev = eng_vk_raw_device(device);
    if (!dev) {
        eng__set_last_error("invalid device handle");
        return 0;
    }
    if (!verts.data || !indices.data) {
        eng__set_last_error("null vertex/index data");
        return 0;
    }
    if (vert_count <= 0) {
        eng__set_last_error("vert_count must be positive");
        return 0;
    }
    if (verts.len != vert_count * ENG_RENDER_MESH_VERTEX_FLOATS) {
        char msg[160];
        snprintf(msg, sizeof(msg),
                 "vertex data %lld floats != %lld (vert_count %lld x %d "
                 "interleaved floats {pos3,nrm3,tan3,uv2})",
                 (long long)verts.len,
                 (long long)(vert_count * ENG_RENDER_MESH_VERTEX_FLOATS),
                 (long long)vert_count, ENG_RENDER_MESH_VERTEX_FLOATS);
        eng__set_last_error(msg);
        return 0;
    }
    if (index_count <= 0) {
        eng__set_last_error("index_count must be positive");
        return 0;
    }
    if (indices.len != index_count) {
        char msg[160];
        snprintf(msg, sizeof(msg), "index data %lld != index_count %lld",
                 (long long)indices.len, (long long)index_count);
        eng__set_last_error(msg);
        return 0;
    }
    for (int64_t i = 0; i < index_count; i++) {
        if (indices.data[i] >= (uint32_t)vert_count) {
            char msg[160];
            snprintf(msg, sizeof(msg),
                     "index %lld (%u) out of range (vert_count %lld)",
                     (long long)i, indices.data[i], (long long)vert_count);
            eng__set_last_error(msg);
            return 0;
        }
    }
    // M3-T2 (R-ANIM-2): the skin attributes are optional (len is
    // authoritative — a zero-length list may carry any data pointer);
    // when present they must cover exactly vert_count vertices (the 8
    // AABB-corner entries the debug draws index are zero-filled at
    // upload, so the skinning stage's bind-pose fallback covers them).
    int64_t skin_len = skin.len;
    if (skin_len != 0 &&
        (skin_len != vert_count * ENG_RENDER_MESH_SKIN_FLOATS ||
         !skin.data)) {
        char msg[160];
        snprintf(msg, sizeof(msg),
                 "skin data %lld floats != %lld (vert_count %lld x %d "
                 "{joints4, weights4})",
                 (long long)skin_len,
                 (long long)(vert_count * ENG_RENDER_MESH_SKIN_FLOATS),
                 (long long)vert_count, ENG_RENDER_MESH_SKIN_FLOATS);
        eng__set_last_error(msg);
        return 0;
    }

    // M2-T6 debug geometry (eng_render_draw_mesh_ex modes 1/2), built
    // CPU-side here so the debug draws need no extra API:
    //   * the wireframe edge indices — every COMPLETE triangle expands
    //     to its three edges (a,b / b,c / c,a — LINE_LIST pairs); a
    //     partial trailing triangle (index_count % 3 != 0) has no
    //     wireframe (wf_count stays 0 and mode 1 reports it).
    //   * the AABB box — the 8 corners appended to the vertex upload
    //     (at indices vert_count..vert_count+7 of the SAME buffer;
    //     outward-radial normals so the PBR vertex stage's normalize()
    //     never sees a zero vector, zero tangent = the shader's
    //     vertex-normal fallback) + the 12 edge segments over them.
    int64_t tri_count = index_count / 3;
    int64_t wf_count = tri_count * 6; // 3 edges x 2 indices per triangle
    uint32_t* wf = NULL;
    if (wf_count > 0) {
        wf = (uint32_t*)malloc((size_t)wf_count * sizeof(uint32_t));
        if (!wf) {
            eng__set_last_error("wireframe index alloc failed");
            return 0;
        }
        for (int64_t t = 0; t < tri_count; t++) {
            uint32_t a = indices.data[t * 3];
            uint32_t b = indices.data[t * 3 + 1];
            uint32_t c = indices.data[t * 3 + 2];
            wf[t * 6]     = a; wf[t * 6 + 1] = b;
            wf[t * 6 + 2] = b; wf[t * 6 + 3] = c;
            wf[t * 6 + 4] = c; wf[t * 6 + 5] = a;
        }
    }
    float amin[3], amax[3];
    for (int k = 0; k < 3; k++) {
        amin[k] = verts.data[k];
        amax[k] = verts.data[k];
    }
    for (int64_t i = 1; i < vert_count; i++) {
        const float* v = verts.data + i * ENG_RENDER_MESH_VERTEX_FLOATS;
        for (int k = 0; k < 3; k++) {
            if (v[k] < amin[k]) amin[k] = v[k];
            if (v[k] > amax[k]) amax[k] = v[k];
        }
    }
    float corners[8 * ENG_RENDER_MESH_VERTEX_FLOATS];
    float center[3];
    for (int k = 0; k < 3; k++) center[k] = (amin[k] + amax[k]) * 0.5f;
    for (int k = 0; k < 8; k++) {
        float* c = corners + k * ENG_RENDER_MESH_VERTEX_FLOATS;
        c[0] = (k & 1) ? amax[0] : amin[0]; // bit 1 = +x
        c[1] = (k & 2) ? amax[1] : amin[1]; // bit 2 = +y
        c[2] = (k & 4) ? amax[2] : amin[2]; // bit 4 = +z
        float d[3] = { c[0] - center[0], c[1] - center[1], c[2] - center[2] };
        float dl = sqrtf(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
        if (dl > 1e-9f) { d[0] /= dl; d[1] /= dl; d[2] /= dl; }
        else { d[0] = 0.0f; d[1] = 0.0f; d[2] = 1.0f; } // zero-extent AABB
        c[3] = d[0]; c[4] = d[1]; c[5] = d[2];
        c[6] = 0.0f; c[7] = 0.0f; c[8] = 0.0f; c[9] = 0.0f; // tangent
        c[10] = 0.0f; c[11] = 0.0f;                          // uv
    }
    // The 12 box edges over the 8 corners (bottom ring, top ring,
    // verticals — every corner appears in exactly 3 edges).
    static const uint32_t box_edges[24] = {
        0, 1, 1, 3, 3, 2, 2, 0,   // z-min ring
        4, 5, 5, 7, 7, 6, 6, 4,   // z-max ring
        0, 4, 1, 5, 2, 6, 3, 7,   // verticals
    };
    uint32_t bnd[24];
    for (int i = 0; i < 24; i++) {
        bnd[i] = (uint32_t)vert_count + box_edges[i];
    }

    int slot = -1;
    for (int i = 0; i < ENG_RENDER_MAX_MESHES; i++) {
        if (!g_mesh[i].used) { slot = i; break; }
    }
    if (slot < 0) {
        eng__set_last_error("mesh table full (ENG_RENDER_MAX_MESHES)");
        return 0;
    }

    int64_t vbytes = verts.len * 4;   // f32
    int64_t cbytes = (int64_t)sizeof(corners); // f32 AABB corners
    int64_t ibytes = indices.len * 4; // u32
    int64_t wfbytes = wf_count * 4;   // u32 wireframe edges
    int64_t bndbytes = (int64_t)sizeof(bnd); // u32 box edges
    // M3-T2: the skin attributes + the 8 zero-filled AABB-corner entries
    // after them (the debug draws index the vertex buffer past
    // vert_count; the skinning stage's zero-weight fallback passes those
    // through unskinned). Staging layout: [verts | corners | indices |
    // wf | bnd | skin].
    int64_t skinbytes = (skin_len > 0)
        ? (vert_count + 8) * ENG_RENDER_MESH_SKIN_FLOATS * 4 : 0;
    int64_t need = vbytes + cbytes + ibytes + wfbytes + bndbytes + skinbytes;

    // Staging slot (round-robin, same ring as textures): verts, then
    // the AABB corners, indices, wireframe edges, box edges and (M3-T2)
    // the skin attributes, into the slot's persistent host-visible
    // mapping.
    VkResult sr = VK_SUCCESS;
    EngRenderStaging* st = eng_render_stage_acquire(device, dev, need, &sr);
    if (!st) {
        if (wf) free(wf);
        char msg[160];
        snprintf(msg, sizeof(msg), "staging slot: %s",
                 eng_render_result_str(sr));
        eng__set_last_error(msg);
        return 0;
    }
    memcpy(st->mapped, verts.data, (size_t)vbytes);
    memcpy((uint8_t*)st->mapped + vbytes, corners, (size_t)cbytes);
    memcpy((uint8_t*)st->mapped + vbytes + cbytes, indices.data,
           (size_t)ibytes);
    if (wf_count > 0) {
        memcpy((uint8_t*)st->mapped + vbytes + cbytes + ibytes, wf,
               (size_t)wfbytes);
    }
    memcpy((uint8_t*)st->mapped + vbytes + cbytes + ibytes + wfbytes, bnd,
           (size_t)bndbytes);
    if (skinbytes > 0) {
        uint8_t* skin_at = (uint8_t*)st->mapped + vbytes + cbytes +
                           ibytes + wfbytes + bndbytes;
        memcpy(skin_at, skin.data, (size_t)(skin_len * 4));
        // The 8 corner entries: zero weights = the skinning stage's
        // bind-pose fallback. The staging mapping is persistent (the
        // ring reuses slots), so the tail is zeroed explicitly.
        memset(skin_at + (size_t)(skin_len * 4), 0,
               (size_t)(8 * ENG_RENDER_MESH_SKIN_FLOATS * 4));
    }
    free(wf); // the staging mapping owns the copies from here on

    VkBuffer vbo = VK_NULL_HANDLE, ibo = VK_NULL_HANDLE;
    VkBuffer wf_ibo = VK_NULL_HANDLE, bnd_ibo = VK_NULL_HANDLE;
    VkBuffer skin_vbo = VK_NULL_HANDLE;
    VkDeviceMemory vmem = VK_NULL_HANDLE, imem = VK_NULL_HANDLE;
    VkDeviceMemory wf_mem = VK_NULL_HANDLE, bnd_mem = VK_NULL_HANDLE;
    VkDeviceMemory skin_mem = VK_NULL_HANDLE;
    VkBufferCreateInfo bi;
    memset(&bi, 0, sizeof(bi));
    bi.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
    bi.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
    bi.size = (VkDeviceSize)(vbytes + cbytes); // verts + AABB corners
    bi.usage = VK_BUFFER_USAGE_VERTEX_BUFFER_BIT
             | VK_BUFFER_USAGE_TRANSFER_SRC_BIT
             | VK_BUFFER_USAGE_TRANSFER_DST_BIT;
    VkResult r = vkCreateBuffer(dev, &bi, NULL, &vbo);
    if (r == VK_SUCCESS) {
        bi.size = (VkDeviceSize)ibytes;
        bi.usage = VK_BUFFER_USAGE_INDEX_BUFFER_BIT
                 | VK_BUFFER_USAGE_TRANSFER_SRC_BIT
                 | VK_BUFFER_USAGE_TRANSFER_DST_BIT;
        r = vkCreateBuffer(dev, &bi, NULL, &ibo);
    }
    if (r == VK_SUCCESS && wf_count > 0) {
        bi.size = (VkDeviceSize)wfbytes;
        r = vkCreateBuffer(dev, &bi, NULL, &wf_ibo);
    }
    if (r == VK_SUCCESS) {
        bi.size = (VkDeviceSize)bndbytes;
        r = vkCreateBuffer(dev, &bi, NULL, &bnd_ibo);
    }
    if (r == VK_SUCCESS && skinbytes > 0) {
        // M3-T2: the skin-attribute buffer (vertex binding 1 of a
        // vertex_input == 2 pipeline).
        bi.size = (VkDeviceSize)skinbytes;
        bi.usage = VK_BUFFER_USAGE_VERTEX_BUFFER_BIT
                 | VK_BUFFER_USAGE_TRANSFER_SRC_BIT
                 | VK_BUFFER_USAGE_TRANSFER_DST_BIT;
        r = vkCreateBuffer(dev, &bi, NULL, &skin_vbo);
    }
    if (r == VK_SUCCESS) r = eng_render_alloc_dev_mem(device, dev, vbo, &vmem);
    if (r == VK_SUCCESS) r = eng_render_alloc_dev_mem(device, dev, ibo, &imem);
    if (r == VK_SUCCESS && wf_count > 0) {
        r = eng_render_alloc_dev_mem(device, dev, wf_ibo, &wf_mem);
    }
    if (r == VK_SUCCESS) r = eng_render_alloc_dev_mem(device, dev, bnd_ibo, &bnd_mem);
    if (r == VK_SUCCESS && skinbytes > 0) {
        r = eng_render_alloc_dev_mem(device, dev, skin_vbo, &skin_mem);
    }

    if (r == VK_SUCCESS) {
        vkResetCommandBuffer(st->cb, 0);
        VkCommandBufferBeginInfo binfo;
        memset(&binfo, 0, sizeof(binfo));
        binfo.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
        binfo.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
        r = vkBeginCommandBuffer(st->cb, &binfo);
    }
    if (r == VK_SUCCESS) {
        VkBufferCopy c;
        memset(&c, 0, sizeof(c));
        c.size = (VkDeviceSize)(vbytes + cbytes); // verts + corners contiguous
        vkCmdCopyBuffer(st->cb, st->buf, vbo, 1, &c);
        memset(&c, 0, sizeof(c));
        // indices sit after the verts AND the AABB corners (M2-T6's
        // staging layout: [verts | corners | indices | wf | bnd],
        // M3-T2 appends the skin attributes).
        c.srcOffset = (VkDeviceSize)(vbytes + cbytes);
        c.size = (VkDeviceSize)ibytes;
        vkCmdCopyBuffer(st->cb, st->buf, ibo, 1, &c);
        if (wf_count > 0) {
            memset(&c, 0, sizeof(c));
            c.srcOffset = (VkDeviceSize)(vbytes + cbytes + ibytes);
            c.size = (VkDeviceSize)wfbytes;
            vkCmdCopyBuffer(st->cb, st->buf, wf_ibo, 1, &c);
        }
        memset(&c, 0, sizeof(c));
        c.srcOffset = (VkDeviceSize)(vbytes + cbytes + ibytes + wfbytes);
        c.size = (VkDeviceSize)bndbytes;
        vkCmdCopyBuffer(st->cb, st->buf, bnd_ibo, 1, &c);
        if (skinbytes > 0) {
            memset(&c, 0, sizeof(c));
            c.srcOffset = (VkDeviceSize)(vbytes + cbytes + ibytes +
                                         wfbytes + bndbytes);
            c.size = (VkDeviceSize)skinbytes;
            vkCmdCopyBuffer(st->cb, st->buf, skin_vbo, 1, &c);
        }
        r = vkEndCommandBuffer(st->cb);
    }

    // Submit on the graphics queue with the slot's fence — async: the
    // caller waits via eng_render_mesh_wait before drawing or destroying
    // (R-ASSET-3, same contract as textures).
    if (r == VK_SUCCESS) {
        vkResetFences(dev, 1, &st->fence);
        VkSubmitInfo si;
        memset(&si, 0, sizeof(si));
        si.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
        si.commandBufferCount = 1;
        si.pCommandBuffers = &st->cb;
        r = vkQueueSubmit(eng_vk_raw_queue(device), 1, &si, st->fence);
    }

    if (r != VK_SUCCESS) {
        if (ibo != VK_NULL_HANDLE) vkDestroyBuffer(dev, ibo, NULL);
        if (vbo != VK_NULL_HANDLE) vkDestroyBuffer(dev, vbo, NULL);
        if (bnd_ibo != VK_NULL_HANDLE) vkDestroyBuffer(dev, bnd_ibo, NULL);
        if (wf_ibo != VK_NULL_HANDLE) vkDestroyBuffer(dev, wf_ibo, NULL);
        if (skin_vbo != VK_NULL_HANDLE) vkDestroyBuffer(dev, skin_vbo, NULL);
        if (imem != VK_NULL_HANDLE) vkFreeMemory(dev, imem, NULL);
        if (vmem != VK_NULL_HANDLE) vkFreeMemory(dev, vmem, NULL);
        if (bnd_mem != VK_NULL_HANDLE) vkFreeMemory(dev, bnd_mem, NULL);
        if (wf_mem != VK_NULL_HANDLE) vkFreeMemory(dev, wf_mem, NULL);
        if (skin_mem != VK_NULL_HANDLE) vkFreeMemory(dev, skin_mem, NULL);
        char msg[160];
        snprintf(msg, sizeof(msg), "mesh upload: %s",
                 eng_render_result_str(r));
        eng__set_last_error(msg);
        return 0;
    }

    st->pending = 1;
    st->mesh = (uint64_t)(slot + 1);
    EngRenderMesh* m = &g_mesh[slot];
    memset(m, 0, sizeof(*m));
    m->used = 1;
    m->pending = 1;
    // The STAGING-ring slot (st), not the mesh-table index — see the
    // matching comment in eng_render_texture_create.
    m->slot = (int32_t)(st - g_stage);
    m->vert_count = vert_count;
    m->index_count = index_count;
    m->device = device;
    m->dev = dev;
    m->vbo = vbo;
    m->ibo = ibo;
    m->vbo_mem = vmem;
    m->ibo_mem = imem;
    // M2-T6 debug geometry (the corners live in the vbo's tail).
    m->wf_ibo = wf_ibo;
    m->wf_ibo_mem = wf_mem;
    m->wf_index_count = wf_count;
    m->bnd_ibo = bnd_ibo;
    m->bnd_ibo_mem = bnd_mem;
    // M3-T2 skin attributes (VK_NULL_HANDLE for the plain mesh_create).
    m->skin_vbo = skin_vbo;
    m->skin_mem = skin_mem;
    return (uint64_t)(slot + 1);
}

uint64_t eng_render_mesh_create(uint64_t device, EngF32Slice verts,
                                int64_t vert_count, EngU32Slice indices,
                                int64_t index_count) {
    EngF32Slice none;
    none.data = NULL;
    none.len = 0;
    return eng_render_mesh_create_impl(device, verts, vert_count, indices,
                                       index_count, none);
}

uint64_t eng_render_mesh_create_skin(uint64_t device, EngF32Slice verts,
                                     int64_t vert_count,
                                     EngU32Slice indices,
                                     int64_t index_count,
                                     EngF32Slice skin) {
    return eng_render_mesh_create_impl(device, verts, vert_count, indices,
                                       index_count, skin);
}

int32_t eng_render_mesh_wait(uint64_t mesh) {
    EngRenderMesh* m = eng_render_find_mesh(mesh);
    if (!m) {
        eng__set_last_error("invalid mesh handle");
        return ENG_ERR_BAD_ARG;
    }
    if (!m->pending) return ENG_OK; // already waited (idempotent)
    EngRenderStaging* s = &g_stage[m->slot];
    int32_t r = eng_render_wait_fence(m->dev, s->fence);
    if (r != ENG_OK) return r;
    m->pending = 0;
    s->pending = 0;
    s->mesh = 0;
    return ENG_OK;
}

int32_t eng_render_mesh_fence_done(uint64_t mesh) {
    EngRenderMesh* m = eng_render_find_mesh(mesh);
    return (m && !m->pending) ? 1 : 0;
}

int32_t eng_render_mesh_readback(uint64_t mesh, EngF32SliceMut verts,
                                 EngU32Slice indices) {
    EngRenderMesh* m = eng_render_find_mesh(mesh);
    if (!m) {
        eng__set_last_error("invalid mesh handle");
        return ENG_ERR_BAD_ARG;
    }
    if (!verts.data || !indices.data) {
        eng__set_last_error("null output buffers");
        return ENG_ERR_BAD_ARG;
    }
    int64_t vneed = m->vert_count * ENG_RENDER_MESH_VERTEX_FLOATS;
    if (verts.len != vneed) {
        char msg[160];
        snprintf(msg, sizeof(msg),
                 "vertex output %lld floats != %lld (vert_count %lld x %d)",
                 (long long)verts.len, (long long)vneed,
                 (long long)m->vert_count, ENG_RENDER_MESH_VERTEX_FLOATS);
        eng__set_last_error(msg);
        return ENG_ERR_BAD_ARG;
    }
    if (indices.len != m->index_count) {
        char msg[160];
        snprintf(msg, sizeof(msg), "index output %lld != %lld",
                 (long long)indices.len, (long long)m->index_count);
        eng__set_last_error(msg);
        return ENG_ERR_BAD_ARG;
    }
    int64_t vbytes = vneed * 4;
    int64_t ibytes = m->index_count * 4;
    int64_t need = vbytes + ibytes;

    // A pending upload must complete first (the buffers are not readable
    // until its fence signals).
    if (m->pending) {
        EngRenderStaging* s = &g_stage[m->slot];
        int32_t wr = eng_render_wait_fence(m->dev, s->fence);
        if (wr != ENG_OK) return wr;
        m->pending = 0;
        s->pending = 0;
        s->mesh = 0;
    }

    // One-shot host-visible staging buffer + pool + cb + fence: submit,
    // wait, copy out, tear down. (Blocking by design — readback is a
    // test/debug path, not a per-frame one.) Same skeleton as the
    // texture readback; no barriers — buffer-to-buffer copies in one
    // submit, independent of each other.
    VkDevice dev = m->dev;
    VkBuffer buf = VK_NULL_HANDLE;
    VkDeviceMemory mem = VK_NULL_HANDLE;
    void* mapped = NULL;
    VkCommandPool pool = VK_NULL_HANDLE;
    VkCommandBuffer cb = VK_NULL_HANDLE;
    VkFence fence = VK_NULL_HANDLE;
    int32_t ret = ENG_ERR_VK_CALL;
    char msg[160] = "";

    {
        VkBufferCreateInfo bi;
        memset(&bi, 0, sizeof(bi));
        bi.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
        bi.size = (VkDeviceSize)need;
        bi.usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT;
        bi.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
        VkResult r = vkCreateBuffer(dev, &bi, NULL, &buf);
        if (r != VK_SUCCESS) {
            eng_render_vk_err(msg, sizeof(msg), "readback buffer", r);
            goto done;
        }
        r = eng_render_alloc_uniform_mem(m->device, dev, buf, need,
                                         &mem, &mapped);
        if (r != VK_SUCCESS) {
            eng_render_vk_err(msg, sizeof(msg), "readback staging", r);
            goto done;
        }

        int32_t fam_i = eng_vk_raw_graphics_family(m->device);
        if (fam_i < 0) {
            eng__set_last_error("device has no graphics queue family");
            goto done;
        }
        uint32_t fam = (uint32_t)fam_i;
        {
            VkCommandPoolCreateInfo ci;
            memset(&ci, 0, sizeof(ci));
            ci.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO;
            ci.queueFamilyIndex = fam;
            VkResult r2 = vkCreateCommandPool(dev, &ci, NULL, &pool);
            if (r2 != VK_SUCCESS) {
                eng_render_vk_err(msg, sizeof(msg), "readback pool", r2);
                goto done;
            }
        }
        {
            VkCommandBufferAllocateInfo ai;
            memset(&ai, 0, sizeof(ai));
            ai.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO;
            ai.commandPool = pool;
            ai.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY;
            ai.commandBufferCount = 1;
            VkResult r2 = vkAllocateCommandBuffers(dev, &ai, &cb);
            if (r2 != VK_SUCCESS) {
                eng_render_vk_err(msg, sizeof(msg), "readback cb", r2);
                goto done;
            }
        }
        {
            VkFenceCreateInfo fi;
            memset(&fi, 0, sizeof(fi));
            fi.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO;
            VkResult r2 = vkCreateFence(dev, &fi, NULL, &fence);
            if (r2 != VK_SUCCESS) {
                eng_render_vk_err(msg, sizeof(msg), "readback fence", r2);
                goto done;
            }
        }

        VkCommandBufferBeginInfo bi2;
        memset(&bi2, 0, sizeof(bi2));
        bi2.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
        bi2.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
        r = vkBeginCommandBuffer(cb, &bi2);
        if (r != VK_SUCCESS) {
            eng_render_vk_err(msg, sizeof(msg), "readback begin", r);
            goto done;
        }

        VkBufferCopy c;
        memset(&c, 0, sizeof(c));
        c.size = (VkDeviceSize)vbytes;
        vkCmdCopyBuffer(cb, m->vbo, buf, 1, &c);
        memset(&c, 0, sizeof(c));
        c.dstOffset = (VkDeviceSize)vbytes;
        c.size = (VkDeviceSize)ibytes;
        vkCmdCopyBuffer(cb, m->ibo, buf, 1, &c);

        r = vkEndCommandBuffer(cb);
        if (r != VK_SUCCESS) {
            eng_render_vk_err(msg, sizeof(msg), "readback end", r);
            goto done;
        }

        VkSubmitInfo si;
        memset(&si, 0, sizeof(si));
        si.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
        si.commandBufferCount = 1;
        si.pCommandBuffers = &cb;
        r = vkQueueSubmit(eng_vk_raw_queue(m->device), 1, &si, fence);
        if (r != VK_SUCCESS) {
            eng_render_vk_err(msg, sizeof(msg), "readback submit", r);
            goto done;
        }

        r = vkWaitForFences(dev, 1, &fence, VK_TRUE, UINT64_MAX);
        if (r != VK_SUCCESS) {
            eng_render_vk_err(msg, sizeof(msg), "readback wait", r);
            goto done;
        }

        memcpy(verts.data, mapped, (size_t)vbytes);
        memcpy(indices.data, (uint8_t*)mapped + vbytes, (size_t)ibytes);
        ret = ENG_OK;
    }

done:
    if (ret != ENG_OK && msg[0] == '\0') {
        // A goto'd error without its own message: name the failing call
        // generically (the per-step messages above cover the rest).
        eng__set_last_error("mesh readback failed");
    }
    if (fence != VK_NULL_HANDLE) vkDestroyFence(dev, fence, NULL);
    if (cb != VK_NULL_HANDLE) vkFreeCommandBuffers(dev, pool, 1, &cb);
    if (pool != VK_NULL_HANDLE) vkDestroyCommandPool(dev, pool, NULL);
    if (mapped) vkUnmapMemory(dev, mem);
    if (mem != VK_NULL_HANDLE) vkFreeMemory(dev, mem, NULL);
    if (buf != VK_NULL_HANDLE) vkDestroyBuffer(dev, buf, NULL);
    return ret;
}

void eng_render_mesh_destroy(uint64_t mesh) {
    EngRenderMesh* m = eng_render_find_mesh(mesh);
    if (!m) return; // invalid/double-destroy: safe no-op
    if (m->pending) {
        // Best-effort wait: destroying buffers with a pending upload
        // would be a use-after-free on the GPU side.
        EngRenderStaging* s = &g_stage[m->slot];
        vkWaitForFences(m->dev, 1, &s->fence, VK_TRUE, UINT64_MAX);
        s->pending = 0;
        s->mesh = 0;
    }
    vkDestroyBuffer(m->dev, m->vbo, NULL);
    vkDestroyBuffer(m->dev, m->ibo, NULL);
    vkFreeMemory(m->dev, m->vbo_mem, NULL);
    vkFreeMemory(m->dev, m->ibo_mem, NULL);
    // M2-T6 debug geometry (NULL-safe when the mesh had no wireframe).
    vkDestroyBuffer(m->dev, m->wf_ibo, NULL);
    vkFreeMemory(m->dev, m->wf_ibo_mem, NULL);
    vkDestroyBuffer(m->dev, m->bnd_ibo, NULL);
    vkFreeMemory(m->dev, m->bnd_ibo_mem, NULL);
    // M3-T2 skin attributes (NULL-safe for the plain mesh_create).
    vkDestroyBuffer(m->dev, m->skin_vbo, NULL);
    vkFreeMemory(m->dev, m->skin_mem, NULL);
    memset(m, 0, sizeof(*m));
}

int32_t eng_render_mesh_live_count(void) {
    int32_t n = 0;
    for (int i = 0; i < ENG_RENDER_MAX_MESHES; i++) {
        if (g_mesh[i].used) n++;
    }
    return n;
}

uint64_t eng_render_sampler_create(uint64_t device, int32_t min_filter,
                                   int32_t mag_filter, int32_t wrap_u,
                                   int32_t wrap_v, int32_t aniso) {
    VkDevice dev = eng_vk_raw_device(device);
    if (!dev) {
        eng__set_last_error("invalid device handle");
        return 0;
    }
    if ((min_filter != ENG_TEX_FILTER_NEAREST &&
         min_filter != ENG_TEX_FILTER_LINEAR) ||
        (mag_filter != ENG_TEX_FILTER_NEAREST &&
         mag_filter != ENG_TEX_FILTER_LINEAR)) {
        eng__set_last_error("sampler filters must be nearest(0)/linear(1)");
        return 0;
    }
    if (wrap_u < ENG_TEX_WRAP_REPEAT || wrap_u > ENG_TEX_WRAP_CLAMP_TO_EDGE ||
        wrap_v < ENG_TEX_WRAP_REPEAT || wrap_v > ENG_TEX_WRAP_CLAMP_TO_EDGE) {
        eng__set_last_error("sampler wrap modes must be 0..2");
        return 0;
    }
    if (aniso < 1) {
        eng__set_last_error("sampler aniso must be >= 1");
        return 0;
    }

    VkPhysicalDevice pd = eng_vk_raw_physical(device);
    VkPhysicalDeviceFeatures feats;
    memset(&feats, 0, sizeof(feats));
    vkGetPhysicalDeviceFeatures(pd, &feats);

    // aniso 1 = off (no feature needed); > 1 needs samplerAnisotropy
    // (eng_vk enables it when the physical device reports it) and is
    // clamped to the device's maxSamplerAnisotropy.
    VkBool32 aniso_enable = VK_FALSE;
    float aniso_factor = 1.0f;
    if (aniso > 1) {
        if (!feats.samplerAnisotropy) {
            eng__set_last_error(
                "samplerAnisotropy not supported by this device");
            return 0;
        }
        VkPhysicalDeviceProperties props;
        memset(&props, 0, sizeof(props));
        vkGetPhysicalDeviceProperties(pd, &props);
        float cap = props.limits.maxSamplerAnisotropy;
        float want = (float)aniso;
        aniso_factor = want < cap ? want : cap;
        aniso_enable = VK_TRUE;
    }

    VkSamplerCreateInfo ci;
    memset(&ci, 0, sizeof(ci));
    ci.sType = VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO;
    ci.magFilter = mag_filter == ENG_TEX_FILTER_LINEAR
                       ? VK_FILTER_LINEAR : VK_FILTER_NEAREST;
    ci.minFilter = min_filter == ENG_TEX_FILTER_LINEAR
                       ? VK_FILTER_LINEAR : VK_FILTER_NEAREST;
    ci.addressModeU = wrap_u == ENG_TEX_WRAP_REPEAT
                          ? VK_SAMPLER_ADDRESS_MODE_REPEAT
                          : (wrap_u == ENG_TEX_WRAP_MIRRORED_REPEAT
                                 ? VK_SAMPLER_ADDRESS_MODE_MIRRORED_REPEAT
                                 : VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE);
    ci.addressModeV = wrap_v == ENG_TEX_WRAP_REPEAT
                          ? VK_SAMPLER_ADDRESS_MODE_REPEAT
                          : (wrap_v == ENG_TEX_WRAP_MIRRORED_REPEAT
                                 ? VK_SAMPLER_ADDRESS_MODE_MIRRORED_REPEAT
                                 : VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE);
    ci.addressModeW = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE; // 2D: unused
    ci.minLod = 0.0f;
    ci.maxLod = VK_LOD_CLAMP_NONE;
    ci.borderColor = VK_BORDER_COLOR_FLOAT_TRANSPARENT_BLACK;
    ci.unnormalizedCoordinates = VK_FALSE;
    ci.anisotropyEnable = aniso_enable;
    ci.maxAnisotropy = aniso_factor;

    VkSampler s = VK_NULL_HANDLE;
    VkResult r = vkCreateSampler(dev, &ci, NULL, &s);
    if (r != VK_SUCCESS) {
        char msg[160];
        snprintf(msg, sizeof(msg), "vkCreateSampler: %s",
                 eng_render_result_str(r));
        eng__set_last_error(msg);
        return 0;
    }
    int slot = -1;
    for (int i = 0; i < ENG_RENDER_MAX_SAMPLERS; i++) {
        if (!g_samp[i].used) { slot = i; break; }
    }
    if (slot < 0) {
        vkDestroySampler(dev, s, NULL);
        eng__set_last_error("sampler table full (ENG_RENDER_MAX_SAMPLERS)");
        return 0;
    }
    EngRenderSampler* p = &g_samp[slot];
    memset(p, 0, sizeof(*p));
    p->used = 1;
    p->s = s;
    p->dev = dev;
    return (uint64_t)(slot + 1);
}

int32_t eng_render_sampler_aniso_max(uint64_t device) {
    VkPhysicalDevice pd = eng_vk_raw_physical(device);
    if (pd == VK_NULL_HANDLE) return 0;
    VkPhysicalDeviceFeatures feats;
    memset(&feats, 0, sizeof(feats));
    vkGetPhysicalDeviceFeatures(pd, &feats);
    if (!feats.samplerAnisotropy) return 0;
    VkPhysicalDeviceProperties props;
    memset(&props, 0, sizeof(props));
    vkGetPhysicalDeviceProperties(pd, &props);
    int32_t m = (int32_t)props.limits.maxSamplerAnisotropy;
    return m > 0 ? m : 0;
}

void eng_render_sampler_destroy(uint64_t sampler) {
    EngRenderSampler* p = eng_render_find_samp(sampler);
    if (!p) return; // invalid/double-destroy: safe no-op
    vkDestroySampler(p->dev, p->s, NULL);
    memset(p, 0, sizeof(*p));
}

// --- Dear ImGui overlay pass (M6-T1, R-EDIT-14, ADR-09) -------------------------
//
// See eng_render.h's section comment for the pipeline shape and the
// per-frames-in-flight state model. The record + table live with the
// other shim records (top of this file).

static EngRenderImguiPipe* eng_render_find_imgui_pipe(uint64_t handle) {
    if (handle == 0 || handle > ENG_RENDER_MAX_IMGUI_PIPES) return NULL;
    EngRenderImguiPipe* p = &g_imgui_pipe[handle - 1];
    return p->used ? p : NULL;
}

// ImGui's draw vertex: {pos2 f32, uv2 f32, col u32 RGBA} — 20 bytes,
// the vendored ImDrawVert's layout (imgui.h; IMGUI_OVERRIDE_DRAWVERT_
// STRUCT_LAYOUT is not set). The shader's locations 0/1/2 (pos/uv/col)
// pin the same order (shaders/passes/imgui.slang).
#define ENG_IMGUI_VERT_STRIDE 20

// The pixel->NDC push constant (shaders/passes/imgui.slang's ImguiPush:
// scale2 + translate2, 16 bytes — the reference Vulkan backend's
// contract).
typedef struct {
    float scale[2];
    float translate[2];
} EngRenderImguiPush;

// Sweep the slot's retired-buffer history (M6-T3): called at the
// slot's frame reset (eng_render_imgui_draw's epoch check) and at
// pipeline destroy. begin_frame fence-waited the slot's previous frame,
// so nothing references a retired entry anymore.
static void eng_render_imgui_sweep(EngRenderImguiPipe* p, int32_t slot,
                                   int32_t which) {
    VkDevice dev = p->dev;
    EngRenderImguiBuf* hist = which ? p->ihist[slot] : p->vhist[slot];
    int32_t* n = which ? &p->ihist_n[slot] : &p->vhist_n[slot];
    for (int32_t k = 0; k < *n; k++) {
        if (hist[k].buf != VK_NULL_HANDLE) {
            vkDestroyBuffer(dev, hist[k].buf, NULL);
        }
        if (hist[k].mem != VK_NULL_HANDLE) {
            if (hist[k].map != NULL) vkUnmapMemory(dev, hist[k].mem);
            vkFreeMemory(dev, hist[k].mem, NULL);
        }
    }
    *n = 0;
}

// Grow (or first-create) one slot's vertex or index buffer to hold
// `need` bytes total (the frame's appended-so-far cursor plus the
// command about to append). Policy: max(need, 2x the old capacity,
// 64 KiB floor) — UI frames are small and steady, so the floor +
// doubling keep the steady state at one allocation per slot.
//
// M6-T3: a grow can happen mid-frame, and the frame's earlier draws
// still reference the slot's current buffer — so the old pair is
// retired into the slot's history instead of destroyed here (the
// history is swept at the slot's next frame reset; begin_frame
// fence-gates slot reuse, so nothing references a swept entry by then,
// the record's comment). The frame's appended data is copied into the
// new buffer before the swap (the remaining commands append there).
// On failure the old buffers stay (the draw fails with the error;
// nothing is leaked or half-swapped).
static int32_t eng_render_imgui_grow(uint64_t device, EngRenderImguiPipe* p,
                                     int32_t slot, int32_t which,
                                     int64_t need) {
    VkDevice dev = p->dev;
    VkBuffer* buf = which ? &p->ibo[slot] : &p->vbo[slot];
    VkDeviceMemory* mem = which ? &p->ibo_mem[slot] : &p->vbo_mem[slot];
    void** map = which ? &p->ibo_map[slot] : &p->vbo_map[slot];
    int64_t* cap = which ? &p->ibo_cap[slot] : &p->vbo_cap[slot];
    EngRenderImguiBuf* hist = which ? p->ihist[slot] : p->vhist[slot];
    int32_t* hist_n = which ? &p->ihist_n[slot] : &p->vhist_n[slot];
    int64_t used = which ? p->used_i[slot] : p->used_v[slot];

    // History full: ENG_IMGUI_HIST grows within one frame (with the
    // doubling policy that takes a >2^16x UI-data spike) — fail clean
    // rather than retire over a live entry.
    if (*hist_n >= ENG_IMGUI_HIST) {
        eng__set_last_error("imgui buffer grow: history full (too many "
                            "grows in one frame)");
        return ENG_ERR_BAD_ARG;
    }

    int64_t size = need;
    if (size < *cap * 2) size = *cap * 2;
    if (size < 65536) size = 65536;

    VkBufferCreateInfo bi;
    memset(&bi, 0, sizeof(bi));
    bi.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
    bi.size = (VkDeviceSize)size;
    // The usage bit must match the buffer's role: an index buffer bound
    // without VK_BUFFER_USAGE_INDEX_BUFFER_BIT is undefined behavior at
    // vkCmdBindIndexBuffer (lavapipe crashes on it — M6-T1).
    bi.usage = which ? VK_BUFFER_USAGE_INDEX_BUFFER_BIT
                     : VK_BUFFER_USAGE_VERTEX_BUFFER_BIT;
    bi.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
    VkBuffer nbuf = VK_NULL_HANDLE;
    VkResult r = vkCreateBuffer(dev, &bi, NULL, &nbuf);
    VkDeviceMemory nmem = VK_NULL_HANDLE;
    void* nmap = NULL;
    if (r == VK_SUCCESS) {
        r = eng_render_alloc_uniform_mem(device, dev, nbuf, size, &nmem, &nmap);
    }
    if (r != VK_SUCCESS) {
        if (nmem != VK_NULL_HANDLE) vkFreeMemory(dev, nmem, NULL);
        if (nbuf != VK_NULL_HANDLE) vkDestroyBuffer(dev, nbuf, NULL);
        char msg[128];
        snprintf(msg, sizeof(msg), "imgui %s buffer grow: %s",
                 which ? "index" : "vertex", eng_render_result_str(r));
        eng__set_last_error(msg);
        return ENG_ERR_BAD_ARG;
    }
    // The frame's appended data moves to the new buffer (this frame's
    // recorded draws keep referencing the old pair at their offsets;
    // the remaining commands append here).
    if (used > 0 && *map != NULL) memcpy(nmap, *map, (size_t)used);
    // Retire the old pair (this frame's earlier draws still reference
    // it; the sweep frees it at the slot's next frame reset).
    if (*buf != VK_NULL_HANDLE) {
        hist[*hist_n].buf = *buf;
        hist[*hist_n].mem = *mem;
        hist[*hist_n].map = *map;
        (*hist_n)++;
    }
    *buf = nbuf;
    *mem = nmem;
    *map = nmap;
    *cap = size;
    return ENG_OK;
}

uint64_t eng_render_imgui_pipeline_create(uint64_t device,
                                          uint64_t render_pass,
                                          EngStr vert_spv, EngStr frag_spv) {
    VkDevice dev = eng_vk_raw_device(device);
    EngRenderPass* rp = eng_render_find_rp(render_pass);
    if (!dev || !rp) {
        eng__set_last_error("invalid device or render pass handle");
        return 0;
    }
    if (!vert_spv.data || vert_spv.len <= 0 || !frag_spv.data ||
        frag_spv.len <= 0) {
        eng__set_last_error("empty SPIR-V stage");
        return 0;
    }
    int32_t slot = -1;
    for (int32_t i = 0; i < ENG_RENDER_MAX_IMGUI_PIPES; i++) {
        if (!g_imgui_pipe[i].used) { slot = i; break; }
    }
    if (slot < 0) {
        eng__set_last_error("imgui pipeline table full "
                            "(ENG_RENDER_MAX_IMGUI_PIPES)");
        return 0;
    }

    EngRenderImguiPipe* p = &g_imgui_pipe[slot];
    memset(p, 0, sizeof(*p));
    p->used = 1;
    p->device = device;
    p->dev = dev;

    VkShaderModule vert_mod = VK_NULL_HANDLE, frag_mod = VK_NULL_HANDLE;
    VkResult r = VK_SUCCESS;

    // Shader modules (SPIR-V must be word-aligned; slangc emits aligned).
    {
        VkShaderModuleCreateInfo ci;
        memset(&ci, 0, sizeof(ci));
        ci.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO;
        ci.codeSize = (size_t)vert_spv.len;
        ci.pCode = (const uint32_t*)vert_spv.data;
        r = vkCreateShaderModule(dev, &ci, NULL, &vert_mod);
    }
    if (r == VK_SUCCESS) {
        VkShaderModuleCreateInfo ci;
        memset(&ci, 0, sizeof(ci));
        ci.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO;
        ci.codeSize = (size_t)frag_spv.len;
        ci.pCode = (const uint32_t*)frag_spv.data;
        r = vkCreateShaderModule(dev, &ci, NULL, &frag_mod);
    }
    if (r != VK_SUCCESS) {
        if (vert_mod != VK_NULL_HANDLE) vkDestroyShaderModule(dev, vert_mod, NULL);
        char msg[160];
        snprintf(msg, sizeof(msg),
                 "vkCreateShaderModule: %s (SPIR-V corrupt or wrong stage?)",
                 eng_render_result_str(r));
        eng__set_last_error(msg);
        memset(p, 0, sizeof(*p));
        return 0;
    }

    // Entry points: the imgui pass's fixed names (render_bindings'
    // imgui/default stage — vertMain/fragMain, like every pass).
    VkPipelineShaderStageCreateInfo stages[2] = {{0}, {0}};
    stages[0].sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
    stages[0].stage = VK_SHADER_STAGE_VERTEX_BIT;
    stages[0].module = vert_mod;
    stages[0].pName = "vertMain";
    stages[1].sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
    stages[1].stage = VK_SHADER_STAGE_FRAGMENT_BIT;
    stages[1].module = frag_mod;
    stages[1].pName = "fragMain";

    // Descriptor set layout: binding 0 the font atlas (sampled image),
    // binding 1 its sampler — both fragment stage (the mesh pipeline's
    // "declared for both stages" rule is overkill here: the shader
    // samples in the fragment stage only, and the layout matches).
    VkDescriptorSetLayoutBinding sldb[2] = {{0}, {0}};
    sldb[0].binding = 0;
    sldb[0].descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE;
    sldb[0].descriptorCount = 1;
    sldb[0].stageFlags = VK_SHADER_STAGE_FRAGMENT_BIT;
    sldb[1].binding = 1;
    sldb[1].descriptorType = VK_DESCRIPTOR_TYPE_SAMPLER;
    sldb[1].descriptorCount = 1;
    sldb[1].stageFlags = VK_SHADER_STAGE_FRAGMENT_BIT;
    VkDescriptorSetLayoutCreateInfo slci;
    memset(&slci, 0, sizeof(slci));
    slci.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO;
    slci.bindingCount = 2;
    slci.pBindings = sldb;
    r = vkCreateDescriptorSetLayout(dev, &slci, NULL, &p->set_layout);

    // Pipeline layout: set 0 + the 16-byte pixel->NDC push constant
    // (vertex stage — the transform runs there).
    if (r == VK_SUCCESS) {
        VkPushConstantRange pcr;
        memset(&pcr, 0, sizeof(pcr));
        pcr.stageFlags = VK_SHADER_STAGE_VERTEX_BIT;
        pcr.offset = 0;
        pcr.size = sizeof(EngRenderImguiPush);
        VkPipelineLayoutCreateInfo plci;
        memset(&plci, 0, sizeof(plci));
        plci.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
        plci.setLayoutCount = 1;
        plci.pSetLayouts = &p->set_layout;
        plci.pushConstantRangeCount = 1;
        plci.pPushConstantRanges = &pcr;
        r = vkCreatePipelineLayout(dev, &plci, NULL, &p->layout);
    }

    // Descriptor pool: ENG_IMGUI_MAX_TEX sets per frames-in-flight
    // slot (M6-T3: one set per distinct (texture, sampler) pair the
    // frame's commands bind — the record's comment). Issue #1 P1's
    // pattern still holds: the sets are written host-side at record
    // time, and a slot's state is reused only after begin_frame
    // waited its fence.
    if (r == VK_SUCCESS) {
        VkDescriptorPoolSize dps[2];
        memset(dps, 0, sizeof(dps));
        dps[0].type = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE;
        dps[0].descriptorCount =
            ENG_VK_FRAMES_IN_FLIGHT * ENG_IMGUI_MAX_TEX;
        dps[1].type = VK_DESCRIPTOR_TYPE_SAMPLER;
        dps[1].descriptorCount =
            ENG_VK_FRAMES_IN_FLIGHT * ENG_IMGUI_MAX_TEX;
        VkDescriptorPoolCreateInfo dpci;
        memset(&dpci, 0, sizeof(dpci));
        dpci.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO;
        dpci.maxSets = ENG_VK_FRAMES_IN_FLIGHT * ENG_IMGUI_MAX_TEX;
        dpci.poolSizeCount = 2;
        dpci.pPoolSizes = dps;
    r = vkCreateDescriptorPool(dev, &dpci, NULL, &p->pool);
    }
    if (r == VK_SUCCESS) {
        // pSetLayouts is an array of descriptorSetCount layout handles —
        // one per set (the triangle path's pattern). Passing &set_layout
        // would let the driver read the struct's next field as set 1's
        // layout: a garbage reference that crashes at pool/set destroy
        // (the M6-T1 crash hunt).
        VkDescriptorSetLayout layouts[ENG_IMGUI_MAX_TEX];
        for (int32_t k = 0; k < ENG_IMGUI_MAX_TEX; k++) {
            layouts[k] = p->set_layout;
        }
        VkDescriptorSetAllocateInfo dsai;
        memset(&dsai, 0, sizeof(dsai));
        dsai.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO;
        dsai.descriptorPool = p->pool;
        dsai.descriptorSetCount = ENG_IMGUI_MAX_TEX;
        dsai.pSetLayouts = layouts;
        for (int32_t s = 0; s < ENG_VK_FRAMES_IN_FLIGHT; s++) {
            r = vkAllocateDescriptorSets(dev, &dsai, p->sets[s]);
            if (r != VK_SUCCESS) break;
        }
    }

    // Vertex input: binding 0, ImGui's 20-byte draw vertex — pos at
    // location 0 (R32G32_SFLOAT), uv at 1, col at 2 (R8G8B8A8_UNORM,
    // normalized: ImGui's RGBA bytes arrive as 0..1 floats; the
    // shader multiplies them straight through).
    VkVertexInputBindingDescription vibd;
    memset(&vibd, 0, sizeof(vibd));
    vibd.binding = 0;
    vibd.stride = ENG_IMGUI_VERT_STRIDE;
    vibd.inputRate = VK_VERTEX_INPUT_RATE_VERTEX;
    VkVertexInputAttributeDescription viad[3];
    memset(viad, 0, sizeof(viad));
    viad[0].location = 0;
    viad[0].binding = 0;
    viad[0].format = VK_FORMAT_R32G32_SFLOAT;
    viad[0].offset = 0; // pos
    viad[1].location = 1;
    viad[1].binding = 0;
    viad[1].format = VK_FORMAT_R32G32_SFLOAT;
    viad[1].offset = 8; // uv
    viad[2].location = 2;
    viad[2].binding = 0;
    viad[2].format = VK_FORMAT_R8G8B8A8_UNORM;
    viad[2].offset = 16; // col

    VkPipelineVertexInputStateCreateInfo vis;
    memset(&vis, 0, sizeof(vis));
    vis.sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO;
    vis.vertexBindingDescriptionCount = 1;
    vis.pVertexBindingDescriptions = &vibd;
    vis.vertexAttributeDescriptionCount = 3;
    vis.pVertexAttributeDescriptions = viad;

    VkPipelineInputAssemblyStateCreateInfo ias;
    memset(&ias, 0, sizeof(ias));
    ias.sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO;
    ias.topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST;

    VkPipelineViewportStateCreateInfo vps;
    memset(&vps, 0, sizeof(vps));
    vps.sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO;
    vps.viewportCount = 1;
    vps.scissorCount = 1; // dynamic (begin_pass sets the viewport; the
                          // draw sets its own scissor — the clip rect)

    VkPipelineRasterizationStateCreateInfo ras;
    memset(&ras, 0, sizeof(ras));
    ras.sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO;
    ras.polygonMode = VK_POLYGON_MODE_FILL;
    ras.cullMode = VK_CULL_MODE_NONE; // UI quads wind either way
    ras.frontFace = VK_FRONT_FACE_COUNTER_CLOCKWISE;
    ras.lineWidth = 1.0f;

    VkPipelineMultisampleStateCreateInfo ms;
    memset(&ms, 0, sizeof(ms));
    ms.sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO;
    ms.rasterizationSamples = VK_SAMPLE_COUNT_1_BIT;

    // Depth test + write OFF (the overlay composites over everything;
    // R-EDIT-14's overlay pass). Blend: imgui_impl_vulkan's attachment
    // state — SRC_ALPHA / ONE_MINUS_SRC_ALPHA color, ONE /
    // ONE_MINUS_SRC_ALPHA alpha (ImGui's non-premultiplied vertex
    // colors over the atlas's coverage alpha).
    VkPipelineColorBlendAttachmentState cbs;
    memset(&cbs, 0, sizeof(cbs));
    cbs.blendEnable = VK_TRUE;
    cbs.srcColorBlendFactor = VK_BLEND_FACTOR_SRC_ALPHA;
    cbs.dstColorBlendFactor = VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA;
    cbs.colorBlendOp = VK_BLEND_OP_ADD;
    cbs.srcAlphaBlendFactor = VK_BLEND_FACTOR_ONE;
    cbs.dstAlphaBlendFactor = VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA;
    cbs.alphaBlendOp = VK_BLEND_OP_ADD;
    cbs.colorWriteMask = VK_COLOR_COMPONENT_R_BIT | VK_COLOR_COMPONENT_G_BIT |
                         VK_COLOR_COMPONENT_B_BIT | VK_COLOR_COMPONENT_A_BIT;
    VkPipelineColorBlendStateCreateInfo cbsi;
    memset(&cbsi, 0, sizeof(cbsi));
    cbsi.sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO;
    cbsi.attachmentCount = 1;
    cbsi.pAttachments = &cbs;

    VkDynamicState dyn_states[] = { VK_DYNAMIC_STATE_VIEWPORT,
                                    VK_DYNAMIC_STATE_SCISSOR };
    VkPipelineDynamicStateCreateInfo dsi;
    memset(&dsi, 0, sizeof(dsi));
    dsi.sType = VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO;
    dsi.dynamicStateCount = 2;
    dsi.pDynamicStates = dyn_states;

    // No depth-stencil state (the pass may still carry a depth
    // attachment — the pipeline simply does not touch it).
    VkGraphicsPipelineCreateInfo pci;
    memset(&pci, 0, sizeof(pci));
    pci.sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO;
    pci.stageCount = 2;
    pci.pStages = stages;
    pci.pVertexInputState = &vis;
    pci.pInputAssemblyState = &ias;
    pci.pViewportState = &vps;
    pci.pRasterizationState = &ras;
    pci.pMultisampleState = &ms;
    pci.pColorBlendState = &cbsi;
    pci.pDynamicState = &dsi;
    pci.layout = p->layout;
    pci.renderPass = rp->rp;
    pci.subpass = 0;
    if (r == VK_SUCCESS) {
        r = vkCreateGraphicsPipelines(dev, VK_NULL_HANDLE, 1, &pci, NULL,
                                      &p->pipe);
    }

    vkDestroyShaderModule(dev, vert_mod, NULL);
    vkDestroyShaderModule(dev, frag_mod, NULL);

    if (r != VK_SUCCESS) {
        if (p->pool != VK_NULL_HANDLE) vkDestroyDescriptorPool(dev, p->pool, NULL);
        if (p->layout != VK_NULL_HANDLE) vkDestroyPipelineLayout(dev, p->layout, NULL);
        if (p->set_layout != VK_NULL_HANDLE) {
            vkDestroyDescriptorSetLayout(dev, p->set_layout, NULL);
        }
        char msg[160];
        snprintf(msg, sizeof(msg), "imgui pipeline: %s",
                 eng_render_result_str(r));
        eng__set_last_error(msg);
        memset(p, 0, sizeof(*p));
        return 0;
    }
    return (uint64_t)(slot + 1);
}

void eng_render_imgui_pipeline_destroy(uint64_t pipeline) {
    EngRenderImguiPipe* p = eng_render_find_imgui_pipe(pipeline);
    if (!p) return; // invalid/double-destroy: safe no-op
    VkDevice dev = p->dev;
    // Destroy after wait_idle (the engine's pipeline contract): a slot's
    // buffers may still be bound by an in-flight frame otherwise.
    for (int32_t s = 0; s < ENG_VK_FRAMES_IN_FLIGHT; s++) {
        // The retired history first (M6-T3): mid-frame grows leave
        // buffers the frame's recorded draws referenced.
        eng_render_imgui_sweep(p, s, 0);
        eng_render_imgui_sweep(p, s, 1);
        if (p->vbo[s] != VK_NULL_HANDLE) vkDestroyBuffer(dev, p->vbo[s], NULL);
        if (p->vbo_mem[s] != VK_NULL_HANDLE) {
            if (p->vbo_map[s] != NULL) vkUnmapMemory(dev, p->vbo_mem[s]);
            vkFreeMemory(dev, p->vbo_mem[s], NULL);
        }
        if (p->ibo[s] != VK_NULL_HANDLE) vkDestroyBuffer(dev, p->ibo[s], NULL);
        if (p->ibo_mem[s] != VK_NULL_HANDLE) {
            if (p->ibo_map[s] != NULL) vkUnmapMemory(dev, p->ibo_mem[s]);
            vkFreeMemory(dev, p->ibo_mem[s], NULL);
        }
    }
    // Destroy order mirrors the mesh pipeline's (eng_render_pipeline_
    // destroy): the descriptor pool first — destroying it frees the
    // sets, which must die before the layout they were created with —
    // then the layouts, the pipeline last. (Destroying the layout
    // before the pool left lavapipe dereferencing a dead set-layout
    // reference at vkDestroyDevice — the M6-T1 crash hunt.)
    if (p->pool != VK_NULL_HANDLE) vkDestroyDescriptorPool(dev, p->pool, NULL);
    if (p->layout != VK_NULL_HANDLE) vkDestroyPipelineLayout(dev, p->layout, NULL);
    if (p->set_layout != VK_NULL_HANDLE) {
        vkDestroyDescriptorSetLayout(dev, p->set_layout, NULL);
    }
    if (p->pipe != VK_NULL_HANDLE) vkDestroyPipeline(dev, p->pipe, NULL);
    memset(p, 0, sizeof(*p));
}

int32_t eng_render_imgui_draw(uint64_t swapchain, uint64_t pipeline,
                              EngU8Slice verts, EngU8Slice indices,
                              uint64_t texture, uint64_t sampler,
                              int32_t clip_x, int32_t clip_y,
                              int32_t clip_w, int32_t clip_h,
                              int32_t vp_w, int32_t vp_h) {
    EngRenderImguiPipe* p = eng_render_find_imgui_pipe(pipeline);
    if (!p) {
        eng__set_last_error("invalid imgui pipeline handle");
        return ENG_ERR_BAD_ARG;
    }
    if ((verts.len % ENG_IMGUI_VERT_STRIDE) != 0 ||
        (verts.len > 0 && verts.data == NULL)) {
        eng__set_last_error("imgui draw: vertex payload must be a multiple "
                            "of the 20-byte draw vertex");
        return ENG_ERR_BAD_ARG;
    }
    if ((indices.len % 2) != 0 || (indices.len > 0 && indices.data == NULL)) {
        eng__set_last_error("imgui draw: index payload must be u16 pairs");
        return ENG_ERR_BAD_ARG;
    }
    if (vp_w <= 0 || vp_h <= 0) {
        eng__set_last_error("imgui draw: framebuffer dimensions must be > 0");
        return ENG_ERR_BAD_ARG;
    }
    // A fully culled list (clip w/h <= 0) is a clean skip — ImGui
    // emits those; recording nothing for them is the whole point.
    if (clip_w <= 0 || clip_h <= 0) return ENG_OK;

    // The font atlas + sampler: nonzero, 2D, waited (the mesh draws'
    // handle contract — this pipeline has no fallbacks).
    EngRenderTexture* t = eng_render_find_tex(texture);
    if (!t) {
        eng__set_last_error("invalid texture handle in imgui draw");
        return ENG_ERR_BAD_ARG;
    }
    if (t->pending) {
        eng__set_last_error("texture upload not waited "
                            "(eng_render_texture_wait)");
        return ENG_ERR_BAD_ARG;
    }
    if (t->is_cube) {
        eng__set_last_error("imgui draw expects a 2D texture; handle is a "
                            "cubemap");
        return ENG_ERR_BAD_ARG;
    }
    EngRenderSampler* s = eng_render_find_samp(sampler);
    if (!s) {
        eng__set_last_error("invalid sampler handle in imgui draw");
        return ENG_ERR_BAD_ARG;
    }

    const char* why;
    VkCommandBuffer cb = eng_render_frame_cb(swapchain, &why);
    if (!cb) {
        eng__set_last_error(why);
        return ENG_ERR_BAD_ARG;
    }
    int32_t slot = eng_vk_raw_frame_slot(swapchain);
    if (slot < 0) {
        eng__set_last_error("imgui draw: no current frame slot");
        return ENG_ERR_BAD_ARG;
    }

    // Per-frame state reset (M6-T3): the first draw of this frame for
    // this slot — reset the append cursors, sweep the retired history
    // (begin_frame fence-waited the slot's previous frame, so nothing
    // references those entries), and clear the texture-set cache.
    int64_t epoch = eng_vk_raw_frame_index(swapchain);
    if (p->epoch[slot] != epoch) {
        p->epoch[slot] = epoch;
        p->used_v[slot] = 0;
        p->used_i[slot] = 0;
        p->tcache_n[slot] = 0;
        eng_render_imgui_sweep(p, slot, 0);
        eng_render_imgui_sweep(p, slot, 1);
    }

    int64_t vbytes = verts.len;
    int64_t ibytes = indices.len;
    if (p->used_v[slot] + vbytes > p->vbo_cap[slot] &&
        eng_render_imgui_grow(p->device, p, slot, 0,
                              p->used_v[slot] + vbytes) != ENG_OK) {
        return ENG_ERR_BAD_ARG; // grow set the error
    }
    if (p->used_i[slot] + ibytes > p->ibo_cap[slot] &&
        eng_render_imgui_grow(p->device, p, slot, 1,
                              p->used_i[slot] + ibytes) != ENG_OK) {
        return ENG_ERR_BAD_ARG;
    }
    // CPU-side write into the slot's host-visible buffers at this
    // command's append offset (M6-T3: the frame's commands append, each
    // draw recorded with its offset). Issue #1 P1's pattern: the slot
    // was fence-gated at begin_frame, so no in-flight frame reads them
    // — no staging ring, no fence wait.
    int64_t voff = p->used_v[slot];
    int64_t ioff = p->used_i[slot];
    if (vbytes > 0) {
        memcpy((char*)p->vbo_map[slot] + voff, verts.data, (size_t)vbytes);
    }
    if (ibytes > 0) {
        memcpy((char*)p->ibo_map[slot] + ioff, indices.data, (size_t)ibytes);
    }
    p->used_v[slot] += vbytes;
    p->used_i[slot] += ibytes;

    // The slot's descriptor set for this command's texture (M6-T3):
    // the frame's cache maps (texture, sampler) -> set, so commands
    // with different textures no longer overwrite each other's
    // binding (vkUpdateDescriptorSets is host-side immediate — the
    // M6-T1 one-set-per-slot shape left every draw sampling the
    // frame's last-written texture). Commands sharing a texture share
    // the set (same content; written once).
    int32_t ti = -1;
    for (int32_t k = 0; k < p->tcache_n[slot]; k++) {
        if (p->tcache[slot][k].tex == texture &&
            p->tcache[slot][k].samp == sampler) {
            ti = k;
            break;
        }
    }
    if (ti < 0) {
        if (p->tcache_n[slot] >= ENG_IMGUI_MAX_TEX) {
            eng__set_last_error("imgui draw: too many distinct textures "
                                "in one frame");
            return ENG_ERR_BAD_ARG;
        }
        ti = p->tcache_n[slot];
        VkDescriptorImageInfo tinfo;
        memset(&tinfo, 0, sizeof(tinfo));
        tinfo.sampler = s->s;
        tinfo.imageView = t->view;
        tinfo.imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
        VkDescriptorImageInfo sinfo;
        memset(&sinfo, 0, sizeof(sinfo));
        sinfo.sampler = s->s;
        VkWriteDescriptorSet writes[2];
        memset(writes, 0, sizeof(writes));
        writes[0].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
        writes[0].dstSet = p->sets[slot][ti];
        writes[0].dstBinding = 0;
        writes[0].dstArrayElement = 0;
        writes[0].descriptorCount = 1;
        writes[0].descriptorType = VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE;
        writes[0].pImageInfo = &tinfo;
        writes[1].sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET;
        writes[1].dstSet = p->sets[slot][ti];
        writes[1].dstBinding = 1;
        writes[1].dstArrayElement = 0;
        writes[1].descriptorCount = 1;
        writes[1].descriptorType = VK_DESCRIPTOR_TYPE_SAMPLER;
        writes[1].pImageInfo = &sinfo;
        vkUpdateDescriptorSets(p->dev, 2, writes, 0, NULL);
        p->tcache[slot][ti].tex = texture;
        p->tcache[slot][ti].samp = sampler;
        p->tcache[slot][ti].set = ti;
        p->tcache_n[slot]++;
    }

    // Record: bind, push the pixel->NDC transform, scissor to the
    // list's clip rect, indexed draw (u16 — ImDrawIdx's default) at
    // this command's append offsets (M6-T3).
    vkCmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, p->pipe);
    vkCmdBindDescriptorSets(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, p->layout,
                            0, 1, &p->sets[slot][ti], 0, NULL);
    // Both buffers bind at offset 0; the command's append offsets go
    // through vkCmdDrawIndexed's firstIndex/vertexOffset only (their
    // semantics are unambiguous — the bind offsets' interaction with
    // them is not worth the doubt).
    VkDeviceSize zero = 0;
    vkCmdBindVertexBuffers(cb, 0, 1, &p->vbo[slot], &zero);
    vkCmdBindIndexBuffer(cb, p->ibo[slot], 0, VK_INDEX_TYPE_UINT16);
    EngRenderImguiPush pc;
    pc.scale[0] = 2.0f / (float)vp_w;
    pc.scale[1] = 2.0f / (float)vp_h;
    pc.translate[0] = -1.0f;
    pc.translate[1] = -1.0f;
    vkCmdPushConstants(cb, p->layout, VK_SHADER_STAGE_VERTEX_BIT, 0,
                       sizeof(pc), &pc);
    VkRect2D scissor;
    memset(&scissor, 0, sizeof(scissor));
    // The clip rect clamped to the framebuffer: a scissor outside the
    // render area is undefined behavior (and ImGui's floor/ceil-outward
    // clip can reach past the edge for an edge-docked window). A rect
    // fully outside is a clean skip (nothing visible to draw).
    int32_t x0 = clip_x < 0 ? 0 : clip_x;
    int32_t y0 = clip_y < 0 ? 0 : clip_y;
    int32_t x1 = clip_x + clip_w > vp_w ? vp_w : clip_x + clip_w;
    int32_t y1 = clip_y + clip_h > vp_h ? vp_h : clip_y + clip_h;
    if (x1 <= x0 || y1 <= y0) return ENG_OK;
    scissor.offset.x = x0;
    scissor.offset.y = y0;
    scissor.extent.width = (uint32_t)(x1 - x0);
    scissor.extent.height = (uint32_t)(y1 - y0);
    vkCmdSetScissor(cb, 0, 1, &scissor);
    uint32_t idx_count = (uint32_t)(ibytes / 2);
    // firstIndex/vertexOffset select this command's appended slice:
    // the index offset counts u16s, the vertex offset counts 20-byte
    // draw vertices (M6-T3).
    vkCmdDrawIndexed(cb, idx_count, 1, (uint32_t)(ioff / 2),
                     (uint32_t)(voff / ENG_IMGUI_VERT_STRIDE), 1);
    return ENG_OK;
}

#endif // ENGINE_HAS_VULKAN