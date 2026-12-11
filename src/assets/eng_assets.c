// eng_assets.c — CPU asset decode shim (M1-T2; R-ASSET-2).
//
// stb_image (vendored, third_party/stb v2.34) decode to RGBA8 behind
// 1-based table handles, FNV-1a pixel hashes, and box-filter mip chain
// generation. Pure CPU: no Vulkan, no loader dependency — this shim
// builds and runs everywhere engine_native does. The implementation TU
// for stb is stb_impl.c (STB_IMAGE_IMPLEMENTATION lives there, compiled
// with warnings off so it never trips ENGINE_WERROR).
#include "eng_assets.h"

#include "eng_window.h" // eng__set_last_error (shared error slot)
#include "stb_image.h"  // declarations only (implementation: stb_impl.c)

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define ENG_ASSETS_MAX_IMAGES 64
#define ENG_ASSETS_MAX_MIPS   32 // floor(log2(2^31)) + 1 + slack

typedef enum { ENG_ASSET_IMG = 0, ENG_ASSET_MIPS = 1 } EngAssetKind;

typedef struct EngAsset {
    int32_t used;
    EngAssetKind kind;
    uint8_t* data; // IMG: RGBA8 pixels; MIPS: the whole chain, levels
                   // concatenated (level 0 first)
    int32_t width;  // IMG: w; MIPS: base w (level dims derive from it)
    int32_t height; // IMG: h; MIPS: base h
    int32_t mips;   // MIPS: level count (0 for IMG)
    int64_t bytes;  // data size
} EngAsset;

static EngAsset g_assets[ENG_ASSETS_MAX_IMAGES];

static EngAsset* eng_assets_find(uint64_t handle) {
    if (handle == 0 || handle > ENG_ASSETS_MAX_IMAGES) return NULL;
    EngAsset* a = &g_assets[handle - 1];
    return a->used ? a : NULL;
}

static int eng_assets_alloc_slot(void) {
    for (int i = 0; i < ENG_ASSETS_MAX_IMAGES; i++) {
        if (!g_assets[i].used) return i;
    }
    return -1;
}

// Mip level dimensions: max(1, base >> level) per axis (the standard
// halving; an odd trailing texel survives as a 1-px level).
static void eng_assets_level_dim(int32_t w, int32_t h, int32_t level,
                                 int32_t* lw, int32_t* lh) {
    *lw = w >> level; if (*lw < 1) *lw = 1;
    *lh = h >> level; if (*lh < 1) *lh = 1;
}

// Byte offset of `level` within a concatenated chain.
static int64_t eng_assets_level_offset(int32_t w, int32_t h, int32_t level) {
    int64_t off = 0;
    for (int32_t i = 0; i < level; i++) {
        int32_t lw, lh;
        eng_assets_level_dim(w, h, i, &lw, &lh);
        off += (int64_t)lw * lh * 4;
    }
    return off;
}

static int64_t eng_assets_chain_bytes(int32_t w, int32_t h, int32_t mips) {
    int64_t total = 0;
    for (int32_t i = 0; i < mips; i++) {
        int32_t lw, lh;
        eng_assets_level_dim(w, h, i, &lw, &lh);
        total += (int64_t)lw * lh * 4;
    }
    return total;
}

static int32_t eng_assets_mip_count(int32_t w, int32_t h) {
    int32_t m = w > h ? w : h;
    int32_t n = 1;
    while (m > 1) { m >>= 1; n++; }
    return n;
}

// FNV-1a 64 over the RGBA8 bytes (the ctest golden key).
static uint64_t eng_assets_hash(const uint8_t* p, int64_t n) {
    uint64_t h = 14695981039346656037ULL;
    for (int64_t i = 0; i < n; i++) {
        h ^= (uint64_t)p[i];
        h *= 1099511628211ULL;
    }
    return h;
}

// --- load -----------------------------------------------------------------------

static uint64_t eng_image_load_impl(EngStr data, const char* what) {
    if (data.len <= 0 || data.data == NULL) {
        eng__set_last_error("image data is empty");
        return 0;
    }
    int w = 0, h = 0, comp = 0;
    // Force 4 channels: stb expands grey/palette/RGB to RGBA8 (alpha 255
    // when the source has none), so every handle is uniformly RGBA8.
    unsigned char* px = stbi_load_from_memory((const unsigned char*)data.data,
                                              (int)data.len, &w, &h, &comp, 4);
    if (!px || w <= 0 || h <= 0) {
        const char* why = stbi_failure_reason();
        char msg[160];
        snprintf(msg, sizeof(msg), "%s: %s", what,
                 why ? why : "stb decode failed");
        eng__set_last_error(msg);
        if (px) stbi_image_free(px);
        return 0;
    }
    int slot = eng_assets_alloc_slot();
    if (slot < 0) {
        stbi_image_free(px);
        eng__set_last_error("image table full (ENG_ASSETS_MAX_IMAGES)");
        return 0;
    }
    EngAsset* a = &g_assets[slot];
    memset(a, 0, sizeof(*a));
    a->used = 1;
    a->kind = ENG_ASSET_IMG;
    a->data = px;
    a->width = w;
    a->height = h;
    a->bytes = (int64_t)w * h * 4;
    return (uint64_t)(slot + 1);
}

uint64_t eng_image_load(EngStr path) {
    if (path.len <= 0 || path.data == NULL) {
        eng__set_last_error("image path is empty");
        return 0;
    }
    // Goose strings are not NUL-terminated: copy into a bounded buffer
    // for stdio (same pattern as the swapchain/readback path args).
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
    if (cpath != cbuf) free(cpath);
    if (!f) {
        char msg[600];
        snprintf(msg, sizeof(msg), "cannot open image '%s'", cpath);
        eng__set_last_error(msg);
        return 0;
    }
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); eng__set_last_error("image seek failed"); return 0; }
    long size = ftell(f);
    if (size <= 0) { fclose(f); eng__set_last_error("image file is empty"); return 0; }
    rewind(f);
    unsigned char* buf = (unsigned char*)malloc((size_t)size);
    if (!buf) { fclose(f); eng__set_last_error("image file too large"); return 0; }
    if (fread(buf, 1, (size_t)size, f) != (size_t)size) {
        free(buf); fclose(f);
        eng__set_last_error("image read failed (short read)");
        return 0;
    }
    fclose(f);
    uint64_t img = eng_image_load_impl((EngStr){ (char*)buf, (int64_t)size },
                                       "image load");
    free(buf);
    return img;
}

uint64_t eng_image_load_mem(EngStr data) {
    return eng_image_load_impl(data, "image load (memory)");
}

int32_t eng_image_width(uint64_t image) {
    EngAsset* a = eng_assets_find(image);
    return a ? a->width : 0;
}

int32_t eng_image_height(uint64_t image) {
    EngAsset* a = eng_assets_find(image);
    return a ? a->height : 0;
}

int64_t eng_image_bytes(uint64_t image) {
    EngAsset* a = eng_assets_find(image);
    if (!a) { eng__set_last_error("invalid image handle"); return 0; }
    if (a->kind != ENG_ASSET_IMG) {
        eng__set_last_error("handle is a mip chain (use eng_image_mip_*)");
        return 0;
    }
    return a->bytes;
}

int64_t eng_image_copy(uint64_t image, EngU8Slice out) {
    EngAsset* a = eng_assets_find(image);
    if (!a) { eng__set_last_error("invalid image handle"); return 0; }
    if (a->kind != ENG_ASSET_IMG) {
        eng__set_last_error("handle is a mip chain (use eng_image_mip_copy)");
        return 0;
    }
    int64_t n = out.len < a->bytes ? out.len : a->bytes;
    if (n > 0 && out.data) memcpy(out.data, a->data, (size_t)n);
    return n;
}

uint64_t eng_image_hash(uint64_t image) {
    EngAsset* a = eng_assets_find(image);
    if (!a) { eng__set_last_error("invalid image handle"); return 0; }
    return eng_assets_hash(a->data, a->bytes);
}

void eng_image_destroy(uint64_t image) {
    if (image == 0 || image > ENG_ASSETS_MAX_IMAGES) return;
    EngAsset* a = &g_assets[image - 1];
    if (!a->used) return;
    if (a->kind == ENG_ASSET_IMG) stbi_image_free(a->data);
    else free(a->data);
    memset(a, 0, sizeof(*a));
}

int32_t eng_assets_live_count(void) {
    int32_t n = 0;
    for (int i = 0; i < ENG_ASSETS_MAX_IMAGES; i++) {
        if (g_assets[i].used) n++;
    }
    return n;
}

// --- mip chains --------------------------------------------------------------------

uint64_t eng_image_gen_mips(uint64_t image) {
    EngAsset* src = eng_assets_find(image);
    if (!src) { eng__set_last_error("invalid image handle"); return 0; }
    if (src->kind != ENG_ASSET_IMG) {
        eng__set_last_error("handle is already a mip chain");
        return 0;
    }
    int32_t mips = eng_assets_mip_count(src->width, src->height);
    if (mips > ENG_ASSETS_MAX_MIPS) {
        eng__set_last_error("mip chain too deep (ENG_ASSETS_MAX_MIPS)");
        return 0;
    }
    int64_t total = eng_assets_chain_bytes(src->width, src->height, mips);
    uint8_t* chain = (uint8_t*)malloc((size_t)total);
    if (!chain) { eng__set_last_error("mip chain allocation failed"); return 0; }

    // Level 0: the source pixels.
    memcpy(chain, src->data, (size_t)src->bytes);
    // Levels 1..: 2x2 box filter of the level above, source rectangle
    // clamped at the edges (a 1-px remainder averages with its neighbor;
    // division truncates — documented in the header, hand-computable
    // goldens rely on it).
    for (int32_t lv = 1; lv < mips; lv++) {
        int32_t pw, ph, cw, ch;
        eng_assets_level_dim(src->width, src->height, lv - 1, &pw, &ph);
        eng_assets_level_dim(src->width, src->height, lv, &cw, &ch);
        const uint8_t* prev = chain + eng_assets_level_offset(
            src->width, src->height, lv - 1);
        uint8_t* cur = chain + eng_assets_level_offset(
            src->width, src->height, lv);
        for (int32_t y = 0; y < ch; y++) {
            int32_t sy0 = y * 2, sy1 = sy0 + 1;
            if (sy1 > ph - 1) sy1 = ph - 1;
            for (int32_t x = 0; x < cw; x++) {
                int32_t sx0 = x * 2, sx1 = sx0 + 1;
                if (sx1 > pw - 1) sx1 = pw - 1;
                int32_t cnt = (sx1 - sx0 + 1) * (sy1 - sy0 + 1);
                uint32_t sum[4] = { 0, 0, 0, 0 };
                for (int32_t yy = sy0; yy <= sy1; yy++) {
                    for (int32_t xx = sx0; xx <= sx1; xx++) {
                        const uint8_t* p = prev + ((int64_t)yy * pw + xx) * 4;
                        for (int c = 0; c < 4; c++) sum[c] += p[c];
                    }
                }
                uint8_t* dst = cur + ((int64_t)y * cw + x) * 4;
                for (int c = 0; c < 4; c++) {
                    dst[c] = (uint8_t)(sum[c] / (uint32_t)cnt);
                }
            }
        }
    }

    int slot = eng_assets_alloc_slot();
    if (slot < 0) {
        free(chain);
        eng__set_last_error("image table full (ENG_ASSETS_MAX_IMAGES)");
        return 0;
    }
    EngAsset* a = &g_assets[slot];
    memset(a, 0, sizeof(*a));
    a->used = 1;
    a->kind = ENG_ASSET_MIPS;
    a->data = chain;
    a->width = src->width;
    a->height = src->height;
    a->mips = mips;
    a->bytes = total;
    return (uint64_t)(slot + 1);
}

int32_t eng_image_mip_count(uint64_t mips) {
    EngAsset* a = eng_assets_find(mips);
    if (!a || a->kind != ENG_ASSET_MIPS) {
        eng__set_last_error("invalid mip chain handle");
        return 0;
    }
    return a->mips;
}

int32_t eng_image_mip_width(uint64_t mips, int32_t level) {
    EngAsset* a = eng_assets_find(mips);
    if (!a || a->kind != ENG_ASSET_MIPS || level < 0 || level >= a->mips) {
        eng__set_last_error("invalid mip chain/level");
        return 0;
    }
    int32_t lw, lh;
    eng_assets_level_dim(a->width, a->height, level, &lw, &lh);
    return lw;
}

int32_t eng_image_mip_height(uint64_t mips, int32_t level) {
    EngAsset* a = eng_assets_find(mips);
    if (!a || a->kind != ENG_ASSET_MIPS || level < 0 || level >= a->mips) {
        eng__set_last_error("invalid mip chain/level");
        return 0;
    }
    int32_t lw, lh;
    eng_assets_level_dim(a->width, a->height, level, &lw, &lh);
    return lh;
}

int64_t eng_image_mip_bytes(uint64_t mips, int32_t level) {
    EngAsset* a = eng_assets_find(mips);
    if (!a || a->kind != ENG_ASSET_MIPS || level < 0 || level >= a->mips) {
        eng__set_last_error("invalid mip chain/level");
        return 0;
    }
    int32_t lw, lh;
    eng_assets_level_dim(a->width, a->height, level, &lw, &lh);
    return (int64_t)lw * lh * 4;
}

int64_t eng_image_mip_total(uint64_t mips) {
    EngAsset* a = eng_assets_find(mips);
    if (!a || a->kind != ENG_ASSET_MIPS) {
        eng__set_last_error("invalid mip chain handle");
        return 0;
    }
    return a->bytes;
}

int64_t eng_image_mip_copy(uint64_t mips, int32_t level, EngU8Slice out) {
    EngAsset* a = eng_assets_find(mips);
    if (!a || a->kind != ENG_ASSET_MIPS || level < 0 || level >= a->mips) {
        eng__set_last_error("invalid mip chain/level");
        return 0;
    }
    int64_t off = eng_assets_level_offset(a->width, a->height, level);
    int64_t n = eng_image_mip_bytes(mips, level);
    if (out.len < n) n = out.len;
    if (n > 0 && out.data) memcpy(out.data, a->data + off, (size_t)n);
    return n;
}
