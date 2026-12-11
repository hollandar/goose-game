// Assets shim test (M1-T2, PLAN.md test criteria): decode the fixture
// PNGs/JPEG via eng_image_load -> dimension + pixel-hash equality, plus
// the hand-computed texel/mip goldens (tools/gen_fixtures.py documents
// the fixture contents; every value below is derived there, including
// the truncated box-filter averages). Also exercises the graceful error
// paths (missing file, invalid handles, double destroy).
//
// Pure CPU: no Vulkan, no display — runs everywhere engine_native does.
#include "check.h"
#include "eng_assets.h"
#include "eng_window.h" // eng_last_error

#include <stdio.h>
#include <string.h>

#ifndef ENG_FIXTURE_DIR
#error "ENG_FIXTURE_DIR not defined (CMake sets it)"
#endif

// FNV-1a 64 goldens — PNGs are lossless, so these are exactly the
// source-pixel hashes from tools/gen_fixtures.py (verified by an
// independent zlib round-trip there). photo.jpg is lossy: its golden
// comes from the vendored stb decode (pinned => stable).
#define HASH_QUAD     0x322671253DAA54F5ULL
#define HASH_GRADIENT 0xF962ECED9E3DA325ULL
#define HASH_TINY     0x3C2EBA0381B8BF5AULL
#define HASH_PHOTO    0x6DA08C1A6D4955BEULL

static uint64_t load_fixture(const char* name) {
    char path[512];
    snprintf(path, sizeof(path), ENG_FIXTURE_DIR "/%s", name);
    uint64_t img = eng_image_load((EngStr){ path, (int64_t)strlen(path) });
    if (img == 0) {
        fprintf(stderr, "FAIL: cannot load %s: %s\n", name,
                eng_last_error());
        abort();
    }
    return img;
}

// Copy the whole image out; aborts on a short copy.
static void copy_all(uint64_t img, unsigned char* out, int64_t n) {
    int64_t got = eng_image_copy(img, (EngU8Slice){ out, n });
    CHECK(got == n);
}

int main(void) {
    // --- quad.png: 4x4, four 2x2 quadrants (hand-computed) --------------
    {
        uint64_t img = load_fixture("quad.png");
        CHECK(eng_image_width(img) == 4);
        CHECK(eng_image_height(img) == 4);
        CHECK(eng_image_bytes(img) == 64);
        CHECK(eng_image_hash(img) == HASH_QUAD);
        unsigned char px[64];
        copy_all(img, px, 64);
        // Row 0: red red green green; row 3: blue blue yellow yellow.
        CHECK(px[0] == 255 && px[1] == 0 && px[2] == 0 && px[3] == 255);
        CHECK(px[4 * 4 + 0] == 255 && px[4 * 4 + 1] == 0);   // (1,0) red
        // (3,0) green, (0,3) blue, (3,3) yellow — index = (y*4+x)*4.
        CHECK(px[(0 * 4 + 3) * 4 + 0] == 0 && px[(0 * 4 + 3) * 4 + 1] == 255
              && px[(0 * 4 + 3) * 4 + 2] == 0);
        CHECK(px[(3 * 4 + 0) * 4 + 0] == 0 && px[(3 * 4 + 0) * 4 + 1] == 0
              && px[(3 * 4 + 0) * 4 + 2] == 255);
        CHECK(px[(3 * 4 + 3) * 4 + 0] == 255
              && px[(3 * 4 + 3) * 4 + 1] == 255
              && px[(3 * 4 + 3) * 4 + 2] == 0);
        eng_image_destroy(img);
        eng_image_destroy(img); // double-destroy: safe no-op
    }

    // --- gradient.png: 16x16, r=16x g=16y b=128 a=255 -------------------
    {
        uint64_t img = load_fixture("gradient.png");
        CHECK(eng_image_width(img) == 16);
        CHECK(eng_image_height(img) == 16);
        CHECK(eng_image_hash(img) == HASH_GRADIENT);
        unsigned char px[16 * 16 * 4];
        copy_all(img, px, sizeof(px));
        for (int y = 0; y < 16; y++) {
            for (int x = 0; x < 16; x++) {
                const unsigned char* p = px + (y * 16 + x) * 4;
                CHECK(p[0] == (unsigned char)(x * 16));
                CHECK(p[1] == (unsigned char)(y * 16));
                CHECK(p[2] == 128);
                CHECK(p[3] == 255);
            }
        }
        eng_image_destroy(img);
    }

    // --- tiny.png: 1x1 edge case -----------------------------------------
    {
        uint64_t img = load_fixture("tiny.png");
        CHECK(eng_image_width(img) == 1);
        CHECK(eng_image_height(img) == 1);
        CHECK(eng_image_bytes(img) == 4);
        CHECK(eng_image_hash(img) == HASH_TINY);
        unsigned char px[4];
        copy_all(img, px, 4);
        CHECK(px[0] == 200 && px[1] == 100 && px[2] == 50 && px[3] == 255);
        eng_image_destroy(img);
    }

    // --- photo.jpg: R-ASSET-2's JPEG leg ---------------------------------
    {
        uint64_t img = load_fixture("photo.jpg");
        CHECK(eng_image_width(img) == 16);
        CHECK(eng_image_height(img) == 16);
        CHECK(eng_image_bytes(img) == 1024);
        printf("photo.jpg hash: 0x%016llX\n",
               (unsigned long long)eng_image_hash(img));
        CHECK(eng_image_hash(img) == HASH_PHOTO);
        // JPEG has no alpha: stb's 4-channel expansion fills 255.
        unsigned char px[1024];
        copy_all(img, px, sizeof(px));
        for (int i = 0; i < 256; i++) CHECK(px[i * 4 + 3] == 255);
        eng_image_destroy(img);
    }

    // --- load_mem == load (same bytes, same handle semantics) ------------
    {
        char path[512];
        snprintf(path, sizeof(path), ENG_FIXTURE_DIR "/quad.png");
        FILE* f = fopen(path, "rb");
        CHECK(f != NULL);
        unsigned char buf[256];
        size_t n = fread(buf, 1, sizeof(buf), f);
        fclose(f);
        CHECK(n > 8);
        uint64_t mem = eng_image_load_mem((EngStr){ (char*)buf, (int64_t)n });
        CHECK(mem != 0);
        CHECK(eng_image_hash(mem) == eng_image_hash(load_fixture("quad.png")));
        eng_image_destroy(mem);
    }

    // --- mip chains --------------------------------------------------------
    {
        // gradient: 5 levels (16, 8, 4, 2, 1); per-level texel formula
        // (truncated box filter): level L (x, y) =
        //   (16*2^L*x + 8*(2^L-1), 16*2^L*y + 8*(2^L-1), 128, 255).
        uint64_t img = load_fixture("gradient.png");
        uint64_t mips = eng_image_gen_mips(img);
        eng_image_destroy(img);
        CHECK(mips != 0);
        CHECK(eng_image_mip_count(mips) == 5);
        CHECK(eng_image_mip_total(mips) == 1024 + 256 + 64 + 16 + 4);
        static const int dims[5][2] = { { 16, 16 }, { 8, 8 }, { 4, 4 },
                                        { 2, 2 }, { 1, 1 } };
        for (int lv = 0; lv < 5; lv++) {
            CHECK(eng_image_mip_width(mips, lv) == dims[lv][0]);
            CHECK(eng_image_mip_height(mips, lv) == dims[lv][1]);
            CHECK(eng_image_mip_bytes(mips, lv) ==
                  (int64_t)dims[lv][0] * dims[lv][1] * 4);
            int64_t nb = eng_image_mip_bytes(mips, lv);
            unsigned char px[1024];
            CHECK(nb <= (int64_t)sizeof(px));
            CHECK(eng_image_mip_copy(mips, lv, (EngU8Slice){ px, nb }) == nb);
            int step = 1 << lv;      // 2^L
            int off = 8 * (step - 1); // 8*(2^L - 1)
            for (int y = 0; y < dims[lv][1]; y++) {
                for (int x = 0; x < dims[lv][0]; x++) {
                    const unsigned char* p = px + (y * dims[lv][0] + x) * 4;
                    CHECK(p[0] == (unsigned char)(16 * step * x + off));
                    CHECK(p[1] == (unsigned char)(16 * step * y + off));
                    CHECK(p[2] == 128);
                    CHECK(p[3] == 255);
                }
            }
        }
        // Short copy: only the first byte comes back.
        unsigned char one[1];
        CHECK(eng_image_mip_copy(mips, 0, (EngU8Slice){ one, 1 }) == 1);
        // A chain is not an image: eng_image_bytes refuses it.
        CHECK(eng_image_bytes(mips) == 0);
        CHECK(strlen(eng_last_error()) > 0);
        eng_image_destroy(mips);
    }
    {
        // quad: 3 levels; level 1 = the quadrant colors (2x2 blocks map
        // 1:1 onto quadrants), level 2 = truncated average of all four:
        // (255+0+0+255)/4 = 127, (0+255+255+0)/4 = 127, (0+0+255+0)/4 = 63.
        uint64_t img = load_fixture("quad.png");
        uint64_t mips = eng_image_gen_mips(img);
        eng_image_destroy(img);
        CHECK(eng_image_mip_count(mips) == 3);
        CHECK(eng_image_mip_total(mips) == 64 + 16 + 4);
        unsigned char px[64];
        CHECK(eng_image_mip_copy(mips, 1, (EngU8Slice){ px, 16 }) == 16);
        CHECK(px[0] == 255 && px[1] == 0 && px[2] == 0);          // red
        CHECK(px[4 + 0] == 0 && px[4 + 1] == 255);                // green
        CHECK(px[8 + 2] == 255 && px[8 + 0] == 0);                // blue
        CHECK(px[12 + 0] == 255 && px[12 + 1] == 255);            // yellow
        CHECK(eng_image_mip_copy(mips, 2, (EngU8Slice){ px, 4 }) == 4);
        CHECK(px[0] == 127 && px[1] == 127 && px[2] == 63
              && px[3] == 255);
        eng_image_destroy(mips);
    }
    {
        // tiny: a 1x1 image has exactly one level.
        uint64_t img = load_fixture("tiny.png");
        uint64_t mips = eng_image_gen_mips(img);
        eng_image_destroy(img);
        CHECK(eng_image_mip_count(mips) == 1);
        CHECK(eng_image_mip_total(mips) == 4);
        unsigned char px[4];
        CHECK(eng_image_mip_copy(mips, 0, (EngU8Slice){ px, 4 }) == 4);
        CHECK(px[0] == 200 && px[1] == 100 && px[2] == 50 && px[3] == 255);
        eng_image_destroy(mips);
    }

    // --- error paths ---------------------------------------------------------
    {
        char missing[512];
        snprintf(missing, sizeof(missing), ENG_FIXTURE_DIR "/no-such-file.png");
        uint64_t bad = eng_image_load((EngStr){ missing, (int64_t)strlen(missing) });
        CHECK(bad == 0);
        CHECK(strlen(eng_last_error()) > 0);

        CHECK(eng_image_load((EngStr){ NULL, 0 }) == 0);
        CHECK(eng_image_load_mem((EngStr){ NULL, 0 }) == 0);

        // Garbage bytes: stb rejects, no crash (ASan-clean in CI).
        static unsigned char junk[16] = { 'n', 'o',  't', 'a', 'p',
                                          'n', 'g',  0,   1,   2,
                                          3,   4,   5,   6,   7,
                                          8 };
        CHECK(eng_image_load_mem((EngStr){ (char*)junk, 16 }) == 0);
        CHECK(strlen(eng_last_error()) > 0);

        // Invalid handles everywhere.
        CHECK(eng_image_width(999) == 0);
        CHECK(eng_image_height(0) == 0);
        CHECK(eng_image_bytes(999) == 0);
        unsigned char b[4];
        CHECK(eng_image_copy(999, (EngU8Slice){ b, 4 }) == 0);
        CHECK(eng_image_hash(0) == 0);
        CHECK(eng_image_gen_mips(999) == 0);
        CHECK(eng_image_mip_count(999) == 0);
        CHECK(eng_image_mip_width(999, 0) == 0);
        CHECK(eng_image_mip_total(0) == 0);
        CHECK(eng_image_mip_copy(999, 0, (EngU8Slice){ b, 4 }) == 0);
        // Out-of-range level on a valid chain.
        uint64_t img = load_fixture("tiny.png");
        uint64_t mips = eng_image_gen_mips(img);
        eng_image_destroy(img);
        CHECK(eng_image_mip_copy(mips, 5, (EngU8Slice){ b, 4 }) == 0);
        CHECK(eng_image_mip_copy(mips, -1, (EngU8Slice){ b, 4 }) == 0);
        eng_image_destroy(mips);

        eng_image_destroy(999); // safe no-op
    }

    printf("assets ok\n");
    return 0;
}
