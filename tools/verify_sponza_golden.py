#!/usr/bin/env python3
"""verify_sponza_golden.py — structural gate for the M9 Sponza demo's render.

The demo (examples/07_sponza) is the M9-T9 exit criterion: Intel's 2022
Sponza (the sha256-pinned subset, tools/fetch_sponza.py) under the
lights_ibl_shadows pipeline — a directional sun with cascaded shadows,
seven warm KHR_lights_punctual lamps, IBL, distance fog, the full HDR
post chain (ACES -> FXAA) — walked on foot over Jolt colliders. The
headless CI runs the REDUCED tier (--tier=lo: the 1k texture set,
light_budget 4) and saves the last frame as golden.ppm (R-DEMO-6:
"headless CI runs the reduced tier").

Like verify_scene_golden.py / verify_lit_golden.py, the exact pixel
values depend on the cascade fits, the IBL mips, the GGX path, the ACES
matrices and the device, so this is a *structural* smoke test: it
asserts the render is coherent and carries the key M9 features, with
margins wide enough to be stable across Vulkan devices. The thresholds
below are calibrated against the reference golden (the lo tier on
llvmpipe) with >= 5x headroom; each gate prints its measured count.

What the reference frame looks like (the gate's calibration story): the
camera sits at the entrance end (11, 1.7, 0) looking down -X along the
nave; the colonnades frame the corridor on both sides (screen-left the
north row, screen-right the south row), the floor recedes to the far
doors ~10.5 m out, the entrance hall's ceiling band crosses the top.
The seven warm lamps pool on the stone (warm R-B > 30 dominates the
lit bands), the colonnade interiors fall to near-black (the deep
unlit zones), and the lamp cores carry the few saturated pixels (ACES
rolls off; a hard clip would not). The fog is faint (0.006 1/m — ~13%
blend at the west end): too subtle to gate robustly across devices, so
the percentile-shape gate carries it (a missing fog would lift p90/p99
toward the sky/ceiling values the bands below pin).

Gates (all must hold; each prints one line):
  1. valid P6 PPM, exact size when --width/--height are given;
  2. richness — many distinct sampled colors (PBR + IBL variation, not
     a flat clear) and a healthy mean luminance (not black, not blown);
  3. percentile shape — p50/p90/p99 in the bands the reference pins
     (the HDR->ACES distribution: dim stone median, mid lamp pools,
     bright lamp/sun highlights at p99);
  4. warm stone + lamp pools — R-B > 30 covers >= 7% of samples
     (the reference is ~38%: the warm lamps own the lit bands);
  5. deep unlit zones — mean < 12 covers >= 1% of samples (about 3%
     with the dirt decals alpha-blended, measured on an AMD GPU: the far
     doorways and window openings; the 37% once seen here was mostly the
     decals drawn as opaque black patches);
  6. the nave floor — the bottom band carries a healthy count of lit
     pixels (the floor recedes to the far doors; the lamps + sun land
     on it);
  7. no blowout — essentially no fully-saturated (255) pixels (the
     ACES rolloff; the lamp cores are the only candidates).

Usage:
  python3 tools/verify_sponza_golden.py golden.ppm
  python3 tools/verify_sponza_golden.py golden.ppm --width 1280 --height 720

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

    # --- gate 2: richness (PBR + IBL variation, not a flat clear) --------------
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
    if len(seen) < 8000:
        fail(f"only {len(seen)} distinct sampled colors (<8000) — the frame "
             f"looks flat (the PBR/IBL path is not shading)")
    if not (15.0 <= mean_lum <= 90.0):
        fail(f"mean luminance {mean_lum:.1f} outside [15, 90] — the frame is "
             f"essentially black or blown")
    ok(f"richness: {len(seen)} distinct colors, mean luminance {mean_lum:.1f} "
       f"(the scene is shaded, not a clear)")

    # --- gate 3: percentile shape (the HDR->ACES distribution) ------------------
    # p50 the dim stone median, p90 the mid lamp pools, p99 the bright
    # lamp/sun highlights. A missing fog lifts the far bands (p90/p99);
    # an ambient-only render collapses the spread.
    hist = [0] * 256
    for i in range(0, len(pixels), 3):
        r, g, b = pixels[i], pixels[i + 1], pixels[i + 2]
        hist[(r * 299 + g * 587 + b * 114) // 1000] += 1
    n = w * h
    acc = 0
    p50 = p90 = p99 = -1
    for v in range(256):
        acc += hist[v]
        if p50 < 0 and acc >= n * 0.50:
            p50 = v
        if p90 < 0 and acc >= n * 0.90:
            p90 = v
        if p99 < 0 and acc >= n * 0.99:
            p99 = v
    print(f"      percentiles: p50={p50} p90={p90} p99={p99}")
    if not (15 <= p50 <= 60):
        fail(f"p50 {p50} outside [15, 60] — the median stone band is wrong "
             f"(reference: 31)")
    if not (70 <= p90 <= 150):
        fail(f"p90 {p90} outside [70, 150] — the lamp-pool band is wrong "
             f"(reference: 99; a missing fog would lift it)")
    if p99 < 150:
        fail(f"p99 {p99} < 150 — the bright lamp/sun highlights are missing "
             f"(reference: 230)")
    ok(f"percentiles: p50={p50} p90={p90} p99={p99} (the reference shape: "
       f"dim stone, lamp pools, bright highlights)")

    # --- gates 4-5-7: warm stone, deep unlit zones, blowout (one pass) ----------
    warm = 0
    dark = 0
    sat = 0
    tot = 0
    for y in range(0, h, step):
        row = y * w * 3
        for x in range(0, w, step):
            i = row + x * 3
            r, g, b = pixels[i], pixels[i + 1], pixels[i + 2]
            tot += 1
            if r - b > 30:
                warm += 1
            if (r + g + b) / 3.0 < 12.0:
                dark += 1
            if r == 255 or g == 255 or b == 255:
                sat += 1
    warm_frac = warm / tot if tot else 0.0
    dark_frac = dark / tot if tot else 0.0
    sat_frac = sat / tot if tot else 0.0
    print(f"      warm (R-B>30): {warm_frac:.3%} · near-black (<12 mean): "
          f"{dark_frac:.3%} · saturated: {sat_frac:.4%}")
    if warm_frac < 0.07:
        fail(f"only {warm_frac:.3%} warm pixels (<7%) — the lamps' warm pools "
             f"are missing (reference: ~38%)")
    if dark_frac < 0.01:
        fail(f"only {dark_frac:.3%} near-black pixels (<1%) — the deep unlit "
             f"zones are erased (expected: ~3%)")
    if sat_frac > 0.005:
        fail(f"{sat_frac:.3%} of pixels are fully saturated (>0.5%) — the "
             f"tonemap is clipping instead of rolling off (reference: ~0.1%, "
             f"the lamp cores)")
    ok(f"color signatures: {warm_frac:.3%} warm + {dark_frac:.3%} near-black "
       f"+ {sat_frac:.4%} saturated (lamps own the lit bands, the colonnades "
       f"fall to black, ACES rolls off)")

    # --- gate 6: the nave floor band (bottom) -----------------------------------
    # The floor recedes to the far doors; the lamps + sun land on it. The
    # lit count (max-channel 40..220 — the shaded-stone band, not the
    # near-black colonnades, not the saturated lamp cores).
    fy0 = int(440 * sy)
    lit = 0
    for y in range(fy0, h):
        row = y * w * 3
        for x in range(w):
            i = row + x * 3
            if 40 <= max(pixels[i], pixels[i + 1], pixels[i + 2]) <= 220:
                lit += 1
    print(f"      floor band (y>={fy0}): {lit} lit pixels (max-channel 40..220)")
    if lit < 40000:
        fail(f"floor band has only {lit} lit pixels (<40000) — the lamps / "
             f"sun are not landing on the nave floor (reference: ~219k)")
    ok(f"floor: {lit} lit pixels in the floor band (the nave reads deep)")

    print("PASS  sponza golden is structurally sound")


if __name__ == "__main__":
    main()