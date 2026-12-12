#!/usr/bin/env python3
"""Generate test/fixtures/sky_equirect.png — the M1-T9 skybox golden fixture.

A 64x32 equirectangular gradient (row 0 = zenith, row 31 = nadir):

    R = r / 31          vertical gradient (zenith 0 -> nadir 1)
    G = (c + 0.5) / 64  horizontal gradient (texel-center u; the u seam
                        at c=63 -> c=0 is the wrap test)
    B = 128             constant
    A = 255             opaque

The skybox unit test samples the DECODED bytes (assets::image_pixels), so
the formula above only documents the fixture — the reference and the GPU
always agree on the same bytes. Uploaded UNORM (srgb=false): the sampled
values are the raw bytes, no transfer decode (the HDR/sRGB sky path
arrives with M1-T10's IBL chain).

Pure-stdlib PNG writer (zlib + crc32) — no imaging dependency, so the
fixture is reproducible byte-for-byte on every platform:

    python3 tools/gen_sky_fixture.py
"""

import struct
import sys
import zlib

W, H = 64, 32


def chunk(tag: bytes, data: bytes) -> bytes:
    return (struct.pack(">I", len(data)) + tag + data
            + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF))


def main() -> int:
    rows = []
    for r in range(H):
        row = bytearray([0])  # filter: none
        for c in range(W):
            rr = round(255 * r / (H - 1))
            gg = round(255 * (c + 0.5) / W)
            row += bytes([rr, gg, 128, 255])
        rows.append(bytes(row))
    png = (b"\x89PNG\r\n\x1a\n"
           + chunk(b"IHDR", struct.pack(">IIBBBBB", W, H, 8, 6, 0, 0, 0))
           + chunk(b"IDAT", zlib.compress(b"".join(rows), 9))
           + chunk(b"IEND", b""))
    out = "test/fixtures/sky_equirect.png"
    with open(out, "wb") as f:
        f.write(png)
    print(f"wrote {out} ({len(png)} bytes, {W}x{H})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
