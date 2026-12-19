#!/usr/bin/env python3
"""verify_lit_golden.py — structural gate for the M2 demo's lit render.

The demo (examples/02_lit) is the M2 exit criterion: a procedural testbed
(ground + backdrop wall + three box casters) under a directional sun with
cascaded shadows, a shadow-casting spot, and a warm unshadowed point fill,
through the full HDR post chain (RGBA16F -> ACES tonemap -> FXAA -> present).
It saves its last frame as golden.ppm.

Like verify_scene_golden.py, the exact pixel values depend on the cascade
fits, the GGX path, the ACES matrices and the device, so this is a
*structural* smoke test: it asserts the render is coherent and carries the
key M2 features, with margins wide enough to be stable across Vulkan
devices. The thresholds below are calibrated against the reference golden
with >= 5x headroom (each gate prints its measured count).

Orientation note (the engine's NDC convention — see verify_golden.py and
verify_scene_golden.py): in Vulkan NDC y = -1 is the TOP of the
framebuffer, and camera::projection emits Vulkan NDC (the flip_y_vulkan
fix over mat.goose's GL-convention projections), so the image is upright:
the top of the screen looks ABOVE the camera axis. The demo camera sits
at 1.7 m looking horizontally down -z, which puts the FLOOR band along
the BOTTOM of the image (rows ~440..720), the backdrop WALL across the
middle (rows ~160..440, facing +Z, away from the sun, so mostly dark),
and the (absent, black) sky along the TOP. The three boxes stand on the
floor in front of the wall; their sunlit TOPS land near the vertical
center (rows ~370..435), overlapping the wall band on screen. The region
gates below are written for that upright orientation.

Gates (all must hold; each prints one line):
  1. valid P6 PPM, exact size when --width/--height are given;
  2. richness — the frame is not a flat clear: many distinct sampled colors
     and a healthy mean luminance;
  3. sunlit floor — the floor band (bottom) carries a healthy count of lit
     pixels (the sun + spot + point all land on it);
  4. sun cast shadow — the box-3 shadow footprint on the floor is present:
     a healthy count of near-black pixels in its zone (the M2 headline
     feature; the spot/point do not reach that corner, so the cascade
     shadow alone drives it to black);
  5. warm point fill — the point light's warm pool on the left floor: a
     healthy count of R-B > 30 pixels (the point's color is warm);
  6. material color — the red and blue box tops are present: healthy counts
     of red-dominant and blue-dominant pixels in their zones (per-material
     albedo under the lights);
  7. no blowout — the ACES curve rolls off toward 1 without a hard clip:
     essentially no fully-saturated (255) pixels.

Usage:
  python3 tools/verify_lit_golden.py golden.ppm
  python3 tools/verify_lit_golden.py golden.ppm --width 1280 --height 720

Exit code 0 = pass, 1 = fail.
"""

import argparse
import sys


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

    # Work in a normalized 1280x720 coordinate frame so the region gates are
    # expressed in fixed pixels; a different-size render scales the region
    # bounds proportionally (the structural features scale with the viewport,
    # the color signatures and counts do not — the demo pins 1280x720).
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

    # --- gate 3: sunlit floor band along the bottom (upright orientation) ---
    # The floor (rows ~440..720) carries the sun + the spot/point pools; the
    # backdrop wall and the (absent) sky are above it and stay dark.
    fy0 = int(440 * sy)
    lit = 0
    for y in range(fy0, h):
        row = y * w * 3
        for x in range(w):
            i = row + x * 3
            m = max(pixels[i], pixels[i + 1], pixels[i + 2])
            if 40 <= m <= 220:
                lit += 1
    print(f"      floor band (y>={fy0}): {lit} lit pixels (max-channel 40..220)")
    if lit < 50000:
        fail(f"floor band has only {lit} lit pixels (<50000) — the sun / "
             f"punctual lights are not landing on the floor")
    ok(f"floor: {lit} lit pixels in the floor band (sun + spot + point present)")

    # --- gate 4: the sun's cascaded cast shadow (box-3 footprint) ------------
    # Box-3 (the small blue box, world (2.2, 0.4, -0.2)) casts toward +x/+z
    # (away from the sun at -z); its shadow footprint on the floor lands in
    # this zone. The spot pool (center-screen) and the point pool (left
    # floor) do not reach it, so the cascade shadow alone drives it to black.
    zx0, zx1, zy0, zy1 = box(800, 950, 440, 570)
    dark = 0
    for y in range(zy0, zy1):
        row = y * w * 3
        for x in range(zx0, zx1):
            i = row + x * 3
            if max(pixels[i], pixels[i + 1], pixels[i + 2]) < 10:
                dark += 1
    print(f"      shadow zone ({zx0}..{zx1}, {zy0}..{zy1}): {dark} near-black "
          f"pixels")
    if dark < 200:
        fail(f"shadow zone has only {dark} near-black pixels (<200) — the "
             f"sun's cascaded cast shadow is missing or mis-placed")
    ok(f"shadow: {dark} near-black pixels in the box-3 shadow footprint "
       f"(cascade shadow present)")

    # --- gate 5: the warm point-light pool on the left floor -----------------
    # The point light (world (-3, 1.2, 0.5), warm color) pools on the floor
    # to the camera's left; its R-B warmth separates it from the neutral
    # sunlit floor.
    wx0, wx1, wy0, wy1 = box(200, 450, 440, 600)
    warm = 0
    for y in range(wy0, wy1):
        row = y * w * 3
        for x in range(wx0, wx1):
            i = row + x * 3
            if pixels[i] - pixels[i + 2] > 30:  # R - B
                warm += 1
    print(f"      point-fill zone ({wx0}..{wx1}, {wy0}..{wy1}): {warm} warm "
          f"pixels (R-B>30)")
    if warm < 1000:
        fail(f"point-fill zone has only {warm} warm pixels (<1000) — the warm "
             f"point light is not pooling on the floor")
    ok(f"point fill: {warm} warm pixels in the left-floor pool")

    # --- gate 6: per-material albedo (the red and blue box tops) ------------
    # Box-2 (red, center) and box-3 (blue, right) carry saturated albedos;
    # their sunlit tops read red-dominant / blue-dominant. This proves the
    # material block drives the lighting per mesh, not a single flat color.
    rx0, rx1, ry0, ry1 = box(640, 760, 345, 390)
    red = 0
    for y in range(ry0, ry1):
        row = y * w * 3
        for x in range(rx0, rx1):
            i = row + x * 3
            r, g, b = pixels[i], pixels[i + 1], pixels[i + 2]
            if r > g + 40 and r > b + 40:
                red += 1
    bx0, bx1, by0, by1 = box(780, 870, 415, 455)
    blue = 0
    for y in range(by0, by1):
        row = y * w * 3
        for x in range(bx0, bx1):
            i = row + x * 3
            r, g, b = pixels[i], pixels[i + 1], pixels[i + 2]
            if b > r + 30:
                blue += 1
    print(f"      red-box zone: {red} red-dominant pixels · blue-box zone: "
          f"{blue} blue-dominant pixels")
    if red < 300:
        fail(f"red-box zone has only {red} red-dominant pixels (<300) — the "
             f"red box's albedo is not rendering")
    if blue < 300:
        fail(f"blue-box zone has only {blue} blue-dominant pixels (<300) — the "
             f"blue box's albedo is not rendering")
    ok(f"materials: {red} red-dominant + {blue} blue-dominant pixels on the "
       f"box tops (per-material albedo present)")

    # --- gate 7: no blowout (the ACES curve rolls off) -----------------------
    # ACES asymptotes toward 1 without a hard clip; a linear-clamp path (or a
    # blown exposure) would push highlight pixels to a full 255. Count the
    # saturated pixels over the whole frame — there should be essentially none.
    blow = 0
    total = 0
    max_ch = 0
    for y in range(0, h, step):
        row = y * w * 3
        for x in range(0, w, step):
            i = row + x * 3
            r, g, b = pixels[i], pixels[i + 1], pixels[i + 2]
            max_ch = max(max_ch, r, g, b)
            if r == 255 or g == 255 or b == 255:
                blow += 1
            total += 1
    blow_frac = blow / total if total else 0.0
    print(f"      blowout: {blow}/{total} saturated pixels ({blow_frac:.3%}), "
          f"max channel {max_ch}")
    if blow_frac > 0.0005:
        fail(f"{blow_frac:.3%} of pixels are fully saturated (>0.05%) — the "
             f"tonemap is clipping instead of rolling off (ACES not applied?)")
    ok(f"tonemap: {blow_frac:.3%} saturated pixels, max channel {max_ch} "
       f"(ACES rolloff, no blowout)")

    print("PASS  lit golden is structurally sound")


if __name__ == "__main__":
    main()
