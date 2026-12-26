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

// --- file utilities -----------------------------------------------------------

// The file's last-modified time in nanoseconds since the epoch
// (st_mtim; st_mtime * 1e9 where nanosecond mtimes are unavailable).
// The editor's mtime-poll re-import (M6-T7, R-ASSET-6) watches it: a
// changed mtime triggers the hash compare + reload. -1 = no such file
// or stat failed (eng_last_error set).
int64_t eng_fs_mtime(EngStr path);

// The file's size in bytes (st_size; nFileSizeHigh<<32|nFileSizeLow on
// Windows). The watch's second change signal (M7-T6, Windows sign-off):
// ReFS drops the mtime update on rapid successive overwrites (~50% of
// writes in the 80_browser pattern — reproducible with plain Win32, no
// engine involved), but the size update is synchronous, so a
// size-changing rewrite is never missed while the touch-skip semantics
// (same size + same mtime = unchanged) hold. -1 = no such file or stat
// failed (eng_last_error set).
int64_t eng_fs_size(EngStr path);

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

// --- equirectangular -> cubemap (M1-T10, R-REN-4) -------------------------------

// Total bytes of the cubemap chain eng_image_cube_from_equirect writes:
// 6 faces x sum over levels of lw*lw*4, lw = max(1, face_size >> level).
// The same face_size/mip_levels bounds the conversion enforces.
int64_t eng_image_cube_chain_bytes(int32_t face_size, int32_t mip_levels);

// Resample an equirectangular environment `image` (an ENG_ASSET_IMG
// handle, e.g. a 2:1 fixture) into a square-face cubemap mip chain in
// `out`. The layout is exactly what eng_render_texture_create_cube
// expects: levels concatenated (level 0 first), and within each level
// the 6 faces in Vulkan layer order (+X, -X, +Y, -Y, +Z, -Z), each
// face lw*lw*4 bytes. `out.len` must equal
// eng_image_cube_chain_bytes(face_size, mip_levels) exactly and
// out.data must be non-null.
//
// The equirect convention is the engine's pinned one (skybox.slang /
// sky.goose / the 99_skybox reference): u = atan2(d.z, d.x)/(2*pi) +
// 0.5, v = acos(d.y)/pi — row 0 = zenith; u wraps (REPEAT), v clamps
// (CLAMP_TO_EDGE). Each face texel maps to its face direction (the
// standard Vulkan cube table), normalizes, and bilinear-samples the
// source at the GPU's texel-center convention. Levels 1+ are the
// engine's 2x2 box filter (same truncated-division semantics as
// eng_image_gen_mips) applied PER FACE — the filter does not cross
// face boundaries, so coarse levels can show hairline seams where
// adjacent faces average different source regions (documented v1
// limitation; a spherical-filter prefilter arrives with the IBL
// work's follow-up, not here).
//
// ENG_OK / ENG_ERR_BAD_ARG (bad handle/extent/level count/size/null
// data) / ENG_ERR_CREATE (allocation failed); detail via eng_last_error.
int32_t eng_image_cube_from_equirect(uint64_t image, int32_t face_size,
                                     int32_t mip_levels, EngU8Slice out);

#endif // ENG_ASSETS_H
