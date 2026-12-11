// eng_assets.h — CPU asset decode shim (M1-T2, PLAN.md; R-ASSET-2).
//
// The assets half of the assets shim: image file decode via vendored
// stb_image (third_party/stb, v2.34) into RGBA8, FNV-1a pixel hashes for
// test goldens, and box-filter mipmap chain generation (DESIGN §11:
// "stb → RGBA8 (+ sRGB flag for albedo), mip chain via generator shim").
// Pure CPU — no Vulkan here; GPU upload is eng_render's texture API
// (staging ring + fence, R-ASSET-3), orchestrated from assets.goose.
//
// Conventions as everywhere (DESIGN.md §6): eng_ prefix, 1-based u64
// table handles (0 = failure + eng_last_error), flat C types at the
// boundary (EngStr / EngU8Slice from eng_types.h). Images and mip chains
// share one handle table (a chain's level 0 is a copy of the source).
//
// The sRGB distinction (R-ASSET-2) is NOT a decode step: stb hands back
// the file's encoded bytes either way; the flag travels to
// eng_render_texture_create, which picks VK_FORMAT_R8G8B8A8_SRGB
// (albedo — hardware decodes on sample) vs _UNORM (data maps).
#ifndef ENG_ASSETS_H
#define ENG_ASSETS_H

#include "eng_types.h"
#include <stdint.h>

// --- images -------------------------------------------------------------------

// Load an image file (PNG/JPEG/... — whatever stb_image decodes) as
// RGBA8. `path` is a Goose const u8[:] (not NUL-terminated). Returns a
// 1-based handle; 0 = failure (unreadable file / unknown format / decode
// error) with eng_last_error set.
uint64_t eng_image_load(EngStr path);

// Same from memory (Goose embed_file data) — identical decode, so the
// handle's pixels/hash match the path-loaded one for the same bytes.
uint64_t eng_image_load_mem(EngStr data);

// Dimensions and RGBA8 byte size (width*height*4; 0 for an invalid
// handle — call eng_last_error for the reason).
int32_t eng_image_width(uint64_t image);
int32_t eng_image_height(uint64_t image);
int64_t eng_image_bytes(uint64_t image);

// Copy the RGBA8 pixels into `out` (at most out.len bytes; returns the
// number copied — a short copy leaves the rest untouched). Invalid
// handle: 0 + eng_last_error.
int64_t eng_image_copy(uint64_t image, EngU8Slice out);

// FNV-1a 64-bit hash over the RGBA8 bytes — the ctest golden-value key
// (deterministic: stb is vendored, so decode output never moves under
// it). Invalid handle: 0.
uint64_t eng_image_hash(uint64_t image);

// Destroy an image (double-destroy / invalid handle: safe no-op).
void eng_image_destroy(uint64_t image);

// Live image + mip-chain slots in use (they share one table;
// diagnostic — M1-T4 registry unload tests).
int32_t eng_assets_live_count(void);

// --- mip chains ------------------------------------------------------------------

// Build the full mipmap chain for `image`: level 0 is a copy, each next
// level the 2x2 box-filter average of the one above (edges clamp — a
// single remaining texel is copied, an odd trailing row/column pairs
// with its neighbor). Level count = floor(log2(max(w, h))) + 1. Returns
// a handle to the chain (same table as images; destroy it like one),
// 0 = failure + eng_last_error.
uint64_t eng_image_gen_mips(uint64_t image);

// Chain queries. Level count / per-level dimensions; an invalid handle
// or level reports 0 (and sets eng_last_error for the query fns that
// can). `level` is 0-based.
int32_t eng_image_mip_count(uint64_t mips);
int32_t eng_image_mip_width(uint64_t mips, int32_t level);
int32_t eng_image_mip_height(uint64_t mips, int32_t level);
int64_t eng_image_mip_bytes(uint64_t mips, int32_t level); // w*h*4
// Total bytes of the whole chain (what eng_render_texture_create's
// `chain` slice must hold: levels concatenated, level 0 first).
int64_t eng_image_mip_total(uint64_t mips);

// Copy one level's RGBA8 bytes into `out` (same short-copy semantics as
// eng_image_copy). Invalid handle/level: 0 + eng_last_error.
int64_t eng_image_mip_copy(uint64_t mips, int32_t level, EngU8Slice out);

#endif // ENG_ASSETS_H
