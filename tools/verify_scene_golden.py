#!/usr/bin/env python3
"""verify_scene_golden.py — structural gate for the M1 demo's scene render.

The demo (examples/01_scene) walks a fixture room (floor, four walls, a
placard, crates, a pillar) under an equirect sky + IBL and saves its last
frame as golden.ppm. Unlike verify_golden.py (the M0 triangle, which can be
checked almost pixel-exactly), the scene has hundreds of shaded pixels whose
exact values depend on the IBL mips and the GGX path, so this is a *structural*
smoke test: it asserts the render is coherent and carries the expected key
features, with margins wide enough to be stable across Vulkan devices.

Orientation note (the engine's pinned NDC convention — see verify_golden.py
and the 99_skybox header): in Vulkan NDC y = -1 is the TOP of the framebuffer,
and mat.goose's perspective is the OpenGL-style positive-fy matrix, so the top
of the screen looks BELOW the camera axis (dir.y < 0) and the bottom looks up.
For this room that means the open-ceiling sky sits along the BOTTOM edge, the
floor-ish band along the TOP, and the placard (mounted below the 1.7 m eye
axis) lands slightly ABOVE the vertical center. The region gates below are
written for that pinned orientation; they are a statement of the convention,
not of a "natural" up-is-up image.

Gates (all must hold; each prints one line):
  1. valid P6 PPM, exact size when --width/--height are given;
  2. richness — the frame is not a flat clear: many distinct sampled colors
     and a healthy mean luminance;
  3. sky — the bottom band carries the equirect fixture's signature: a large
     fraction of pixels at the fixture's constant blue (B ~ 128) and a strong
     left-to-right G ramp (the fixture's azimuth gradient);
  4. placard — the warm two-color checker on the north wall is present: a
     healthy count of R-B > 40 pixels in the center band;
  5. wall — the green-ish north wall band is present: a healthy count of
     green-dominant pixels between the placard and the wall's lower edge.

Usage:
  python3 tools/verify_scene_golden.py golden.ppm
  python3 tools/verify_scene_golden.py golden.ppm --width 1280 --height 720

Exit code 0 = pass, 1 = fail.
"""

import argparse
import sys

# The equirect sky fixture (test/fixtures/sky_equirect.png) is uploaded UNORM:
# R = row (zenith->nadir) ramp, G = column (azimuth) ramp 2..253, B = 128 const.
# The bottom-of-screen sky (looking up, per the pinned convention) therefore
# clusters around B = 128 with G sweeping left->right.
SKY_B_LO, SKY_B_HI = 116, 140


def fail(msg):
    print(f"FAIL  {msg}")
    sys.exit(1)


def ok(msg):
    print(f"ok    {msg}")


def parse_ppm(path):
    """Read a P6 PPM; return (w, h, pixels) with pixels a bytearray of RGB."""
    try:
        with open(path, "rb") as f:
            data = f.read()
    except OSError as e:
        fail(f"cannot read {path}: {e}")
    if data[:2] != b"P6":
        fail(f"{path}: not a P6 PPM (magic {data[:2]!r})")
    pos, fields = 2, []
    while len(fields) < 3:
        while pos < len(data) and data[pos:pos + 1] in (b" ", b"\t", b"\n", b"\r"):
            pos += 1
        if pos < len(data) and data[pos:pos + 1] == b"#":
            while pos < len(data) and data[pos:pos + 1] not in (b"\n", b"\r"):
                pos += 1
            continue
        start = pos
        while pos < len(data) and data[pos:pos + 1] not in (b" ", b"\t", b"\n", b"\r"):
            pos += 1
        if start == pos:
            fail(f"{path}: truncated header")
        fields.append(int(data[start:pos]))
    pos += 1  # single whitespace byte after maxval
    w, h, maxv = fields
    if maxv != 255:
        fail(f"{path}: maxval {maxv} != 255")
    if w <= 0 or h <= 0:
        fail(f"{path}: non-positive size {w}x{h}")
    pixels = data[pos:]
    if len(pixels) != w * h * 3:
        fail(f"{path}: pixel data {len(pixels)} bytes != {w}x{h}x3 = {w * h * 3}")
    return w, h, pixels


def px(pixels, w, x, y):
    i = (y * w + x) * 3
    return (pixels[i], pixels[i + 1], pixels[i + 2])


def main():
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")

    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("ppm", nargs="?", default="golden.ppm",
                    help="PPM to verify (default: golden.ppm)")
    ap.add_argument("--width", type=int, default=0,
                    help="require this exact width (0 = any)")
    ap.add_argument("--height", type=int, default=0,
                    help="require this exact height (0 = any)")
    args = ap.parse_args()

    w, h, pixels = parse_ppm(args.ppm)
    ok(f"{args.ppm}: valid P6 PPM, {w}x{h}, {len(pixels)} bytes")

    if args.width and w != args.width:
        fail(f"width {w} != required {args.width}")
    if args.height and h != args.height:
        fail(f"height {h} != required {args.height}")
    if args.width or args.height:
        ok(f"size matches required {args.width or w}x{args.height or h}")

    # Work in a normalized 1280x720 coordinate frame so the region gates below
    # are expressed in fixed pixels; if the render is a different size, scale
    # the region bounds proportionally (the structural features scale with the
    # viewport, the color signatures do not).
    sx, sy = w / 1280.0, h / 720.0

    def box(x0, x1, y0, y1):
        return (int(x0 * sx), int(x1 * sx), int(y0 * sy), int(y1 * sy))

    # --- gate 2: richness (not a flat clear) --------------------------------
    seen = set()
    lum_sum = 0
    lum_n = 0
    step = 2
    for y in range(0, h, step):
        row = y * w * 3
        for x in range(0, w, step):
            i = row + x * 3
            r, g, b = pixels[i], pixels[i + 1], pixels[i + 2]
            seen.add((r, g, b))
            lum_sum += (r + g + b) / 3.0
            lum_n += 1
    mean_lum = lum_sum / lum_n
    print(f"      richness: {len(seen)} distinct sampled colors, "
          f"mean luminance {mean_lum:.1f}")
    if len(seen) < 64:
        fail(f"only {len(seen)} distinct sampled colors — frame looks flat/clear")
    if mean_lum <= 20.0:
        fail(f"mean luminance {mean_lum:.1f} <= 20 — frame is essentially black")
    ok(f"richness: {len(seen)} distinct colors, mean luminance {mean_lum:.1f} "
       f"(scene is shaded, not a clear color)")

    # --- gate 3: sky band along the bottom (pinned orientation) -------------
    y0 = int(620 * sy)
    n = sky = 0
    g_left_sum = g_right_sum = g_left_n = g_right_n = 0
    xl, xr = int(427 * sx), int(853 * sx)  # left/right third boundaries
    for y in range(y0, h):
        row = y * w * 3
        for x in range(w):
            i = row + x * 3
            r, g, b = pixels[i], pixels[i + 1], pixels[i + 2]
            n += 1
            if SKY_B_LO <= b <= SKY_B_HI:
                sky += 1
            if x < xl:
                g_left_sum += g
                g_left_n += 1
            elif x > xr:
                g_right_sum += g
                g_right_n += 1
    sky_frac = sky / n if n else 0.0
    g_left = g_left_sum / g_left_n if g_left_n else 0.0
    g_right = g_right_sum / g_right_n if g_right_n else 0.0
    g_ramp = abs(g_right - g_left)
    print(f"      sky band (y>={y0}): {sky_frac:.1%} at B~128, "
          f"G ramp left->right {g_left:.0f}->{g_right:.0f} (|Δ|={g_ramp:.0f})")
    if sky_frac < 0.50:
        fail(f"bottom band only {sky_frac:.1%} sky-blue (B~128) — the equirect "
             f"sky is not rendering along the bottom edge")
    if g_ramp <= 20.0:
        fail(f"bottom-band G ramp |Δ|={g_ramp:.0f} <= 20 — the sky's azimuth "
             f"gradient is missing (flat sky texel?)")
    ok(f"sky band: {sky_frac:.1%} sky-blue with a {g_ramp:.0f}-wide G azimuth "
       f"ramp (equirect sky present)")

    # --- gate 4: placard warm checker in the center band --------------------
    x0, x1, py0, py1 = box(560, 780, 300, 430)
    warm = 0
    for y in range(py0, py1):
        row = y * w * 3
        for x in range(x0, x1):
            i = row + x * 3
            if pixels[i] - pixels[i + 2] > 40:  # R - B
                warm += 1
    print(f"      placard box ({x0}..{x1}, {py0}..{py1}): {warm} warm pixels "
          f"(R-B>40)")
    if warm < 1000:
        fail(f"placard box has only {warm} warm pixels (<1000) — the textured "
             f"checker placard is missing or mis-positioned")
    ok(f"placard: {warm} warm checker pixels in the center band")

    # --- gate 5: green north-wall band --------------------------------------
    wx0, wx1, wy0, wy1 = box(480, 1080, 280, 440)
    green = 0
    for y in range(wy0, wy1):
        row = y * w * 3
        for x in range(wx0, wx1):
            i = row + x * 3
            r, g, b = pixels[i], pixels[i + 1], pixels[i + 2]
            if g > r + 10 and g >= b:
                green += 1
    print(f"      wall box ({wx0}..{wx1}, {wy0}..{wy1}): {green} green-dominant "
          f"pixels")
    if green < 3000:
        fail(f"wall band has only {green} green-dominant pixels (<3000) — the "
             f"north wall is not shading as expected")
    ok(f"wall: {green} green-dominant pixels in the north-wall band")

    print("PASS  scene golden is structurally sound")


if __name__ == "__main__":
    main()
