// Readback pixel-decode test (real-GPU sign-off, M0-T11): the swapchain
// readback decodes the format-preference set to RGBA8.
//
// Found on the AMD RX 7800 XT host: the driver offers the preferred
// VK_FORMAT_A2B10G10R10_UNORM_PACK32 (fmt 64) surface format — lavapipe
// and the Intel UHD 620 only ever offered 8-bit — and save_ppm/read
// interpreted the raw packed bytes as RGBA8, turning the (0.05,0.05,0.15)
// clear color into (51,204,144) green in golden.ppm. Pinned here CPU-only
// (no device, no display — runs everywhere, like test_assets).
#include "check.h"
#include "eng_render.h"

#include <stdio.h>
#include <string.h>

// VkFormat values (vulkan_core.h) of the swapchain preference set; the
// engine's static asserts pin them to the enums (no vulkan.h needed here).
#define FMT_RGBA8       37 // VK_FORMAT_R8G8B8A8_UNORM
#define FMT_BGRA8       44 // VK_FORMAT_B8G8R8A8_UNORM
#define FMT_A2B10G10R10 64 // VK_FORMAT_A2B10G10R10_UNORM_PACK32

static void dec(uint32_t fmt, const uint8_t src[4], const uint8_t want[4]) {
    uint8_t got[4] = {0xAA, 0xBB, 0xCC, 0xDD};
    eng_render_decode_pixel(fmt, src, got);
    CHECK(memcmp(got, want, 4) == 0);
}

int main(void) {
    // Decode set: the three preference formats, nothing else.
    CHECK(eng_render_rb_fmt_supported(FMT_RGBA8));
    CHECK(eng_render_rb_fmt_supported(FMT_BGRA8));
    CHECK(eng_render_rb_fmt_supported(FMT_A2B10G10R10));
    CHECK(!eng_render_rb_fmt_supported(0));
    CHECK(!eng_render_rb_fmt_supported(36));
    CHECK(!eng_render_rb_fmt_supported(63));

    // RGBA8: byte-identical pass-through (alpha included).
    const uint8_t s1[4] = {0x11, 0x22, 0x33, 0x44};
    dec(FMT_RGBA8, s1, s1);

    // BGRA8: R/B swap, alpha kept.
    const uint8_t w2[4] = {0x33, 0x22, 0x11, 0x44};
    dec(FMT_BGRA8, s1, w2);

    // A2B10G10R10 — little-endian pack: R bits 0-9, G 10-19, B 20-29,
    // A 30-31. Extremes and the round-to-nearest midpoint pair.
    const uint8_t zero[4] = {0x00, 0x00, 0x00, 0x00}; // all channels 0
    dec(FMT_A2B10G10R10, zero, (const uint8_t[]){0, 0, 0, 0});
    const uint8_t ones[4] = {0xFF, 0xFF, 0xFF, 0xFF}; // R=G=B=1023, A=3
    dec(FMT_A2B10G10R10, ones, (const uint8_t[]){255, 255, 255, 255});
    // R=511 -> 127, G=512 -> 128 (0x801FF = 511 | 512<<10).
    const uint8_t mid[4] = {0xFF, 0x01, 0x08, 0x00};
    dec(FMT_A2B10G10R10, mid, (const uint8_t[]){127, 128, 0, 0});

    // The sign-off bug pixel: the demo's clear color (0.05,0.05,0.15,1)
    // stored as R10=G10=51, B10=153, A=3 packs to 0xC990CC33 = bytes
    // 33 CC 90 C9. Read as RGBA8 that misread gave the (51,204,144)
    // green; decoded it must be (13,13,38,255) — the same 8-bit values
    // the lavapipe RGBA8 path stores (round(0.05*255)=13, round(0.15*255)=38).
    const uint8_t bug[4] = {0x33, 0xCC, 0x90, 0xC9};
    dec(FMT_A2B10G10R10, bug, (const uint8_t[]){13, 13, 38, 255});

    printf("test_readback ok (decode set + RGBA8/BGRA8/A2B10G10R10 goldens)\n");
    return 0;
}