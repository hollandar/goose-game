#!/usr/bin/env python3
"""Regenerate the M1-T2 texture fixtures in test/fixtures/.

The fixtures are COMMITTED (deterministic goldens, no build-time deps);
this script documents exactly how they were made and regenerates them
byte-identically (PNG part is pure stdlib; the JPEG needs Pillow, which
is only needed when regenerating — CI never runs this).

Contents (all hand-computable, see test/native/test_assets.c):

  quad.png     4x4 RGBA, four 2x2 quadrants: red / green / blue / yellow.
               Mips: 3 levels (4, 2, 1); level 1 = the quadrant colors,
               level 2 = (127, 127, 63, 255) (truncated averages).
  gradient.png 16x16 RGBA, r = 16x, g = 16y, b = 128, a = 255.
               Mips: 5 levels (16..1); level L texel (x, y) =
               (16*2^L*x + 8*(2^L-1), 16*2^L*y + 8*(2^L-1), 128, 255)
               (truncated box-filter averages).
  tiny.png     1x1 RGBA (200, 100, 50, 255) — the 1-level edge case.
  photo.jpg    16x16 baseline JPEG (lossy: its golden hash comes from
               the vendored stb decode, not from these source pixels).
"""
import os
import struct
import sys
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
FIXTURES = os.path.join(HERE, os.pardir, "test", "fixtures")


# --- minimal PNG writer (8-bit RGBA, no filtering, zlib IDAT) -----------------

def _chunk(tag: bytes, data: bytes) -> bytes:
    return (struct.pack(">I", len(data)) + tag + data
            + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF))


def write_png(path: str, w: int, h: int, pixels: bytes) -> None:
    """pixels: w*h*4 RGBA bytes, row-major, row 0 = top."""
    assert len(pixels) == w * h * 4
    raw = b"".join(b"\x00" + pixels[y * w * 4:(y + 1) * w * 4]
                   for y in range(h))
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)  # 8-bit, color 6
    with open(path, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n"
                + _chunk(b"IHDR", ihdr)
                + _chunk(b"IDAT", zlib.compress(raw, 9))
                + _chunk(b"IEND", b""))


def quad_pixels() -> bytes:
    out = bytearray()
    for y in range(4):
        for x in range(4):
            if x < 2 and y < 2:
                out += bytes((255, 0, 0, 255))     # red
            elif x >= 2 and y < 2:
                out += bytes((0, 255, 0, 255))     # green
            elif x < 2 and y >= 2:
                out += bytes((0, 0, 255, 255))     # blue
            else:
                out += bytes((255, 255, 0, 255))   # yellow
    return bytes(out)


def gradient_pixels() -> bytes:
    out = bytearray()
    for y in range(16):
        for x in range(16):
            out += bytes((x * 16, y * 16, 128, 255))
    return bytes(out)


def tiny_pixels() -> bytes:
    return bytes((200, 100, 50, 255))


def main() -> int:
    os.makedirs(FIXTURES, exist_ok=True)
    write_png(os.path.join(FIXTURES, "quad.png"), 4, 4, quad_pixels())
    write_png(os.path.join(FIXTURES, "gradient.png"), 16, 16,
              gradient_pixels())
    write_png(os.path.join(FIXTURES, "tiny.png"), 1, 1, tiny_pixels())

    jpg = os.path.join(FIXTURES, "photo.jpg")
    try:
        from PIL import Image
    except ImportError:
        print("note: Pillow not available — keeping the committed "
              "photo.jpg as-is (PNGs regenerated)")
        return 0
    # A deterministic 16x16 diagonal-ish gradient; baseline JPEG, q=90.
    px = bytearray()
    for y in range(16):
        for x in range(16):
            px += bytes(((x * 16) & 0xFF, (y * 16) & 0xFF,
                         (x * y * 8) & 0xFF, 255))
    img = Image.frombytes("RGBA", (16, 16), bytes(px)).convert("RGB")
    img.save(jpg, "JPEG", quality=90, optimize=False)
    print("fixtures written to", os.path.normpath(FIXTURES))
    return 0


if __name__ == "__main__":
    sys.exit(main())
