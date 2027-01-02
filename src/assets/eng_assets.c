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

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h> // eng_fs_mtime (M6-T7's mtime-poll re-import)

#if defined(_WIN32)
// M7-T6 Windows sign-off: eng_fs_mtime needs sub-second mtime (the
// browser's poll re-imports on any change; 80_browser rewrote a box
// within the same second and the 1s-precision stat said "unchanged").
#include <windows.h> // GetFileAttributesExW (FILETIME: 100ns ticks)
#endif

// M9-T9 (R-DEMO-6): 64 -> 256 — Sponza's subset carries 72 textures
// (+ the sky fixture); the decoded-pixel cost stays proportional to
// what is actually loaded, not to the table size.
#define ENG_ASSETS_MAX_IMAGES 256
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

// eng_fs_mtime (M6-T7, R-ASSET-6): the file's st_mtim in ns. The
// poll's change signal — the hash compare + reload follows a change.
int64_t eng_fs_mtime(EngStr path) {
    if (path.len <= 0 || path.data == NULL) {
        eng__set_last_error("mtime path is empty");
        return -1;
    }
    // Goose strings are not NUL-terminated: copy into a bounded buffer
    // for stat (the same pattern eng_image_load uses for stdio).
    char cbuf[512];
    char* cpath = cbuf;
    if ((size_t)path.len >= sizeof(cbuf)) {
        cpath = (char*)malloc((size_t)path.len + 1);
        if (!cpath) {
            eng__set_last_error("path too long (allocation failed)");
            return -1;
        }
    }
    memcpy(cpath, path.data, (size_t)path.len);
    cpath[path.len] = '\0';

#if defined(_WIN32)
    // M7-T6 Windows sign-off: MSVC's stat keeps second precision only,
    // so a re-write within the same second looked unchanged to the
    // browser's mtime poll (80_browser's "FAIL poll: reloaded 1" —
    // deterministic on Windows, not a flake). GetFileAttributesExW's
    // FILETIME is 100ns ticks, matching the st_mtim granularity of the
    // POSIX path below (the epoch conversion is at the return).
    wchar_t wbuf[512];
    wchar_t* wpath = wbuf;
    int wn = MultiByteToWideChar(CP_UTF8, 0, cpath, -1, NULL, 0);
    if (wn > 0 && (size_t)wn <= sizeof(wbuf) / sizeof(wbuf[0])) {
        wn = MultiByteToWideChar(CP_UTF8, 0, cpath, -1, wbuf, wn);
    } else {
        wpath = (wchar_t*)malloc((size_t)(wn > 0 ? wn : 1) * sizeof(wchar_t));
        if (wpath) {
            wn = MultiByteToWideChar(CP_UTF8, 0, cpath, -1, wpath, wn);
        } else {
            wn = 0;
        }
    }
    WIN32_FILE_ATTRIBUTE_DATA fad;
    memset(&fad, 0, sizeof(fad)); // C4701: unused when wn <= 0
    int ok = (wn > 0) &&
             GetFileAttributesExW(wpath, GetFileExInfoStandard, &fad);
    char msg[600];
    if (!ok) {
        snprintf(msg, sizeof(msg), "stat failed for '%s'", cpath);
    }
    // FILETIME is 100ns ticks since 1601. Scale to the same Unix-epoch
    // ns the POSIX path returns: subtract the 1601->1970 offset first
    // (116444736000000000 ticks) — raw ticks × 100 would overflow
    // int64 (1.34e17 × 100 = 1.34e19 > 9.22e18) and wrap negative,
    // which the poll's m >= 0 guard then rejects (M7-T6: the first
    // attempt at this fix failed 80_browser exactly that way).
    ULARGE_INTEGER uli;
    uli.LowPart = fad.ftLastWriteTime.dwLowDateTime;
    uli.HighPart = fad.ftLastWriteTime.dwHighDateTime;
    int64_t result = ok
        ? ((int64_t)uli.QuadPart - 116444736000000000LL) * 100LL
        : -1;
    if (wpath != wbuf) free(wpath);
    if (cpath != cbuf) free(cpath);
    if (!ok) {
        eng__set_last_error(msg);
        return -1;
    }
    return result;
#else
    struct stat st;
    int rc = stat(cpath, &st);
    if (cpath != cbuf) free(cpath);
    if (rc != 0) {
        char msg[600];
        snprintf(msg, sizeof(msg), "stat failed for '%s'", cpath);
        eng__set_last_error(msg);
        return -1;
    }
#if defined(__APPLE__) && defined(__MACH__)
    // macOS: st_mtimespec (APFS keeps nanoseconds).
    return (int64_t)st.st_mtimespec.tv_sec * 1000000000LL
           + (int64_t)st.st_mtimespec.tv_nsec;
#else
    // POSIX.1-2008 (Linux glibc/musl): st_mtim carries the nanoseconds.
    return (int64_t)st.st_mtim.tv_sec * 1000000000LL
           + (int64_t)st.st_mtim.tv_nsec;
#endif
#endif
}

// eng_fs_size (M7-T6, Windows sign-off): the file's size in bytes — the
// browser watch's second change signal next to eng_fs_mtime. ReFS (the
// Windows dev drive) drops the mtime update on rapid successive
// overwrites ~50% of the time (reproducible with plain Win32 writes, no
// engine code), while the size update is synchronous — so a
// size-changing rewrite is always caught, and the touch-skip semantics
// (same size + same mtime = unchanged) hold. Same path dance and the
// same -1-on-failure convention as eng_fs_mtime.
int64_t eng_fs_size(EngStr path) {
    if (path.len <= 0 || path.data == NULL) {
        eng__set_last_error("size path is empty");
        return -1;
    }
    // Goose strings are not NUL-terminated: copy into a bounded buffer
    // for stat (the same pattern eng_fs_mtime uses).
    char cbuf[512];
    char* cpath = cbuf;
    if ((size_t)path.len >= sizeof(cbuf)) {
        cpath = (char*)malloc((size_t)path.len + 1);
        if (!cpath) {
            eng__set_last_error("path too long (allocation failed)");
            return -1;
        }
    }
    memcpy(cpath, path.data, (size_t)path.len);
    cpath[path.len] = '\0';

#if defined(_WIN32)
    // Same GetFileAttributesExW call eng_fs_mtime makes — it fills the
    // size fields too, so one stat serves both watch signals.
    wchar_t wbuf[512];
    wchar_t* wpath = wbuf;
    int wn = MultiByteToWideChar(CP_UTF8, 0, cpath, -1, NULL, 0);
    if (wn > 0 && (size_t)wn <= sizeof(wbuf) / sizeof(wbuf[0])) {
        wn = MultiByteToWideChar(CP_UTF8, 0, cpath, -1, wbuf, wn);
    } else {
        wpath = (wchar_t*)malloc((size_t)(wn > 0 ? wn : 1) * sizeof(wchar_t));
        if (wpath) {
            wn = MultiByteToWideChar(CP_UTF8, 0, cpath, -1, wpath, wn);
        } else {
            wn = 0;
        }
    }
    WIN32_FILE_ATTRIBUTE_DATA fad;
    memset(&fad, 0, sizeof(fad)); // C4701: unused when wn <= 0
    int ok = (wn > 0) &&
             GetFileAttributesExW(wpath, GetFileExInfoStandard, &fad);
    char msg[600];
    if (!ok) {
        snprintf(msg, sizeof(msg), "stat failed for '%s'", cpath);
    }
    int64_t result = ok
        ? ((int64_t)fad.nFileSizeHigh << 32) | (int64_t)fad.nFileSizeLow
        : -1;
    if (wpath != wbuf) free(wpath);
    if (cpath != cbuf) free(cpath);
    if (!ok) {
        eng__set_last_error(msg);
        return -1;
    }
    return result;
#else
    struct stat st;
    int rc = stat(cpath, &st);
    if (cpath != cbuf) free(cpath);
    if (rc != 0) {
        char msg[600];
        snprintf(msg, sizeof(msg), "stat failed for '%s'", cpath);
        eng__set_last_error(msg);
        return -1;
    }
    return (int64_t)st.st_size;
#endif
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

// --- equirectangular -> cubemap (M1-T10, R-REN-4) --------------------------------

// The engine's pinned equirect constants (skybox.slang pins the same
// literals; the CPU twin must agree with the shader's convention).
#define ENG_CUBE_INV_2PI 0.15915494309189535f // 1 / (2*pi)
#define ENG_CUBE_INV_PI  0.3183098861837907f  // 1 / pi

int64_t eng_image_cube_chain_bytes(int32_t face_size, int32_t mip_levels) {
    if (face_size <= 0 || mip_levels < 1 || mip_levels > 32) return 0;
    int64_t total = 0;
    for (int32_t lv = 0; lv < mip_levels; lv++) {
        int32_t lw = face_size >> lv;
        if (lw < 1) lw = 1;
        total += (int64_t)6 * lw * lw * 4;
    }
    return total;
}

// Byte offset of `level` within a cubemap chain: levels concatenated
// (level 0 first), each level 6 faces of lw*lw*4 bytes.
static int64_t eng_assets_cube_level_offset(int32_t face_size,
                                            int32_t level) {
    int64_t off = 0;
    for (int32_t i = 0; i < level; i++) {
        int32_t lw = face_size >> i;
        if (lw < 1) lw = 1;
        off += (int64_t)6 * lw * lw * 4;
    }
    return off;
}

// Face texel -> unit direction, the standard Vulkan cube-face table
// (verified against the spec; Vulkan layer order == GL, no y-flip):
// +X: d = (1, -tc, -sc);  -X: d = (-1, -tc, +sc);  +Y: d = (+sc, 1, +tc);
// -Y: d = (+sc, -1, -tc); +Z: d = (+sc, -tc, 1);   -Z: d = (-sc, -tc, -1).
// sc/tc are the face's [-1, 1] params from the texel center.
static void eng_assets_cube_dir(int32_t face, float sc, float tc,
                                float d[3]) {
    switch (face) {
    case 0:  d[0] =  1.0f; d[1] = -tc; d[2] = -sc; break; // +X
    case 1:  d[0] = -1.0f; d[1] = -tc; d[2] =  sc; break; // -X
    case 2:  d[0] =  sc;   d[1] =  1.0f; d[2] =  tc; break; // +Y
    case 3:  d[0] =  sc;   d[1] = -1.0f; d[2] = -tc; break; // -Y
    case 4:  d[0] =  sc;   d[1] = -tc; d[2] =  1.0f; break; // +Z
    default: d[0] = -sc;   d[1] = -tc; d[2] = -1.0f; break; // -Z
    }
    float inv = 1.0f / sqrtf(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
    d[0] *= inv; d[1] *= inv; d[2] *= inv;
}

// Bilinear sample of the equirect source at direction d, in the pinned
// convention (u = atan2(z, x)/(2*pi) + 0.5, v = acos(y)/pi) with the
// GPU sampler's texel-center convention: u wraps (REPEAT), v clamps
// (CLAMP_TO_EDGE), texel i covers [(i)/N, (i+1)/N) with its center at
// (i + 0.5)/N. Linear interpolation in 0..255 with round-half-up.
static void eng_assets_sample_equirect(const uint8_t* src, int32_t w,
                                       int32_t h, const float d[3],
                                       uint8_t out[4]) {
    float u = atan2f(d[2], d[0]) * ENG_CUBE_INV_2PI + 0.5f;
    float y = d[1] < -1.0f ? -1.0f : (d[1] > 1.0f ? 1.0f : d[1]);
    float v = acosf(y) * ENG_CUBE_INV_PI;
    if (u >= 1.0f) u -= 1.0f; // atan2(pi) edge; u < 0 impossible
    if (v < 0.0f) v = 0.0f;
    if (v > 1.0f) v = 1.0f;

    float fx = u * (float)w - 0.5f;
    float fy = v * (float)h - 0.5f;
    int32_t x0 = (int32_t)floorf(fx);
    int32_t y0 = (int32_t)floorf(fy);
    float sx = fx - (float)x0;
    float sy = fy - (float)y0;
    int32_t x0w = ((x0 % w) + w) % w;             // u wraps
    int32_t x1w = ((x0 + 1) % w + w) % w;
    int32_t y0c = y0 < 0 ? 0 : (y0 > h - 1 ? h - 1 : y0); // v clamps
    int32_t y1c = (y0 + 1) < 0 ? 0
                : ((y0 + 1) > h - 1 ? h - 1 : y0 + 1);
    for (int c = 0; c < 4; c++) {
        float p00 = (float)src[((int64_t)y0c * w + x0w) * 4 + c];
        float p10 = (float)src[((int64_t)y0c * w + x1w) * 4 + c];
        float p01 = (float)src[((int64_t)y1c * w + x0w) * 4 + c];
        float p11 = (float)src[((int64_t)y1c * w + x1w) * 4 + c];
        float top = p00 + (p10 - p00) * sx;
        float bot = p01 + (p11 - p01) * sx;
        float val = top + (bot - top) * sy;
        int iv = (int)(val + 0.5f);
        out[c] = (uint8_t)(iv < 0 ? 0 : (iv > 255 ? 255 : iv));
    }
}

int32_t eng_image_cube_from_equirect(uint64_t image, int32_t face_size,
                                     int32_t mip_levels, EngU8Slice out) {
    EngAsset* src = eng_assets_find(image);
    if (!src || src->kind != ENG_ASSET_IMG) {
        eng__set_last_error("invalid equirect image handle");
        return ENG_ERR_BAD_ARG;
    }
    if (face_size <= 0) {
        eng__set_last_error("cubemap face size must be positive");
        return ENG_ERR_BAD_ARG;
    }
    if (mip_levels < 1 || mip_levels > 32) {
        eng__set_last_error("mip_levels must be 1..32");
        return ENG_ERR_BAD_ARG;
    }
    int64_t need = eng_image_cube_chain_bytes(face_size, mip_levels);
    if (out.len != need) {
        char msg[160];
        snprintf(msg, sizeof(msg),
                 "cube out %lld != %lld bytes (%d^2 x %d faces x %d mips)",
                 (long long)out.len, (long long)need, face_size, mip_levels,
                 6);
        eng__set_last_error(msg);
        return ENG_ERR_BAD_ARG;
    }
    // Issue #2's defect class: a sized slice with a null data pointer.
    if (!out.data) {
        eng__set_last_error("cubemap out pointer is null");
        return ENG_ERR_BAD_ARG;
    }

    // Build the whole chain in a private buffer, then hand it over:
    // level 0 resamples the equirect source per face; levels 1+ are the
    // engine's 2x2 box filter (truncated division, edges clamp — same
    // semantics as eng_image_gen_mips) applied PER FACE. The filter
    // does not cross face boundaries: coarse levels can show hairline
    // seams where adjacent faces average different source regions
    // (documented v1 limitation).
    uint8_t* chain = (uint8_t*)malloc((size_t)need);
    if (!chain) {
        eng__set_last_error("cubemap chain allocation failed");
        return ENG_ERR_CREATE;
    }
    for (int32_t lv = 0; lv < mip_levels; lv++) {
        int32_t lw = face_size >> lv;
        if (lw < 1) lw = 1;
        int32_t pw = lv > 0 ? (face_size >> (lv - 1)) : face_size;
        if (pw < 1) pw = 1;
        uint8_t* cur = chain + eng_assets_cube_level_offset(face_size, lv);
        if (lv == 0) {
            // Resample: one texel per face direction.
            for (int32_t f = 0; f < 6; f++) {
                uint8_t* face = cur + (int64_t)f * lw * lw * 4;
                for (int32_t y = 0; y < lw; y++) {
                    float tc = 2.0f * ((float)y + 0.5f) / (float)lw - 1.0f;
                    for (int32_t x = 0; x < lw; x++) {
                        float sc =
                            2.0f * ((float)x + 0.5f) / (float)lw - 1.0f;
                        float d[3];
                        eng_assets_cube_dir(f, sc, tc, d);
                        eng_assets_sample_equirect(src->data, src->width,
                                                   src->height, d,
                                                   face + ((int64_t)y * lw + x) * 4);
                    }
                }
            }
        } else {
            // Per-face 2x2 box filter of the level above.
            for (int32_t f = 0; f < 6; f++) {
                const uint8_t* prev =
                    chain + eng_assets_cube_level_offset(face_size, lv - 1)
                          + (int64_t)f * pw * pw * 4;
                uint8_t* face = cur + (int64_t)f * lw * lw * 4;
                for (int32_t y = 0; y < lw; y++) {
                    int32_t sy0 = y * 2, sy1 = sy0 + 1;
                    if (sy1 > pw - 1) sy1 = pw - 1;
                    for (int32_t x = 0; x < lw; x++) {
                        int32_t sx0 = x * 2, sx1 = sx0 + 1;
                        if (sx1 > pw - 1) sx1 = pw - 1;
                        int32_t cnt = (sx1 - sx0 + 1) * (sy1 - sy0 + 1);
                        uint32_t sum[4] = { 0, 0, 0, 0 };
                        for (int32_t yy = sy0; yy <= sy1; yy++) {
                            for (int32_t xx = sx0; xx <= sx1; xx++) {
                                const uint8_t* p =
                                    prev + ((int64_t)yy * pw + xx) * 4;
                                for (int c = 0; c < 4; c++)
                                    sum[c] += p[c];
                            }
                        }
                        uint8_t* dst = face + ((int64_t)y * lw + x) * 4;
                        for (int c = 0; c < 4; c++)
                            dst[c] = (uint8_t)(sum[c] / (uint32_t)cnt);
                    }
                }
            }
        }
    }
    memcpy(out.data, chain, (size_t)need);
    free(chain);
    return ENG_OK;
}
