#!/usr/bin/env python3
"""verify_golden.py — check the M0 demo's golden screenshot (M0-T11).

The demo (examples/00_triangle) saves its last frame as golden.ppm: a
red triangle (vertices top-left, top-right, bottom-center — exactly half
the viewport) on the dark-blue clear color. This verifier is the single
golden gate for both paths:

  * CI (lavapipe, headless): structural checks below — robust across
    Mesa versions and swapchain formats.
  * Real-GPU sign-off (docs/checklists/m0-t11-real-gpu.md): the same
    structural checks, tolerant of sRGB-encoded clear colors and of
    windowed runs whose framebuffer size differs from the configured one
    (Windows DPI scaling).

Modes:
  default   structural — valid P6 PPM, optional exact size, red-dominant
            center, clear top corners, upright orientation (apex up),
            ~50% red coverage, no stray pixels. Holds on any Vulkan
            device; edge-pixel coverage (Vulkan fill rule) may differ
            between drivers, so the base-edge corners are not asserted.
  --strict  the lavapipe reference golden, pixel-exact: every pixel is
            either exactly (255, 0, 0) or exactly (13, 13, 38), and the
            two counts are exactly equal. Reference comparisons only —
            real GPU color pipelines may encode the clear differently.

Orientation note: the triangle's apex vertex is NDC (0, -1), and in
Vulkan NDC y = -1 is the TOP of the framebuffer (unlike OpenGL) — so
the golden shows an upright triangle: apex at top center, base along
the bottom edge. That is correct rendering, not a flip.

Usage:
  python3 tools/verify_golden.py golden.ppm
  python3 tools/verify_golden.py golden.ppm --width 1280 --height 720
  python3 tools/verify_golden.py golden.ppm --strict

Exit code 0 = pass, 1 = fail (checks print one line each).
"""

import argparse
import sys

# The lavapipe reference golden (M0-T11): triangle uniform (1,0,0) and
# clear (0.05, 0.05, 0.15) land on UNORM channels as 255/0/0 and 13/13/38.
REF_RED = (255, 0, 0)
REF_CLEAR = (13, 13, 38)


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
    # Header: "P6" then whitespace-separated width/height/maxval, one
    # whitespace byte after maxval, then raw RGB. (# comments are legal
    # PPM but save_ppm never writes them — still skip them here.)
    pos, fields = 2, []
    while len(fields) < 3:
        while pos < len(data) and data[pos : pos + 1] in (b" ", b"\t", b"\n", b"\r"):
            pos += 1
        if pos < len(data) and data[pos : pos + 1] == b"#":
            while pos < len(data) and data[pos : pos + 1] not in (b"\n", b"\r"):
                pos += 1
            continue
        start = pos
        while pos < len(data) and data[pos : pos + 1] not in (b" ", b"\t", b"\n", b"\r"):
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


def is_red(c):
    """Red-dominant: the triangle color survives any encoding (1,0,0 ->
    255,0,0), so this is exact in practice; the margin only absorbs
    driver rounding."""
    return c[0] >= 200 and c[1] <= 60 and c[2] <= 60


def is_dark_blue(c):
    """Clear-color family: (13,13,38) unencoded or ~(63,63,108) sRGB-
    encoded — blue-dominant, none of the channels bright."""
    return c[2] > c[0] and c[2] > c[1] and c[0] <= 128 and c[2] <= 160


def main():
    # Windows consoles may default to a legacy code page (cp1252) that
    # cannot encode the ≈/· in the check lines — force UTF-8 so the tool
    # never dies mid-report on a sign-off machine (M0-T11 checklist runs
    # this on stock Windows).
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")

    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("ppm", nargs="?", default="golden.ppm",
                    help="PPM to verify (default: golden.ppm)")
    ap.add_argument("--width", type=int, default=0,
                    help="require this exact width (0 = any)")
    ap.add_argument("--height", type=int, default=0,
                    help="require this exact height (0 = any)")
    ap.add_argument("--strict", action="store_true",
                    help="pixel-exact lavapipe reference golden (see module docstring)")
    args = ap.parse_args()

    w, h, pixels = parse_ppm(args.ppm)
    ok(f"{args.ppm}: valid P6 PPM, {w}x{h}, {len(pixels)} bytes")

    if args.width and w != args.width:
        fail(f"width {w} != required {args.width}")
    if args.height and h != args.height:
        fail(f"height {h} != required {args.height}")
    if args.width or args.height:
        ok(f"size matches required {args.width or w}x{args.height or h}")

    if args.strict:
        red = clear = 0
        for i in range(0, len(pixels), 3):
            c = (pixels[i], pixels[i + 1], pixels[i + 2])
            if c == REF_RED:
                red += 1
            elif c == REF_CLEAR:
                clear += 1
            else:
                fail(f"strict: pixel ({(i // 3) % w},{(i // 3) // w}) = {c} "
                     f"is neither {REF_RED} nor {REF_CLEAR}")
        total = w * h
        if total % 2:
            fail(f"strict: {total} pixels is odd — cannot be exactly 50/50")
        if red != clear or red != total // 2:
            fail(f"strict: red {red} / clear {clear} != {total // 2} each")
        ok(f"strict: all {total} pixels exact, red {red} == clear {clear} == 50%")
        return

    # Structural checks — geometry + colors that hold on any Vulkan
    # device. The triangle is upright (apex at NDC (0,-1) = image top,
    # base along the image bottom edge), so:
    #   * the TOP corners are far outside the triangle (clear color),
    #   * the BOTTOM corners sit on the base edge — coverage there
    #     follows Vulkan's fill rule and may vary between drivers, so
    #     they are deliberately NOT asserted,
    #   * the top half holds ~12.5% of the red area, the bottom ~37.5%
    #     (orientation check, robust to edge-pixel rules).
    center = px(pixels, w, w // 2, h // 2)
    if not is_red(center):
        fail(f"center pixel ({w // 2},{h // 2}) = {center} is not red-dominant")
    ok(f"center pixel {center} is red-dominant (triangle covers viewport center)")

    for (x, y) in [(0, 0), (w - 1, 0)]:
        c = px(pixels, w, x, y)
        if not is_dark_blue(c):
            fail(f"apex-side corner ({x},{y}) = {c} is not dark-blue-dominant "
                 f"(clear color must survive outside the triangle)")
    ok(f"top corners are dark-blue-dominant (clear color: "
       f"{px(pixels, w, 0, 0)})")

    red = dark = other = top_red = bottom_red = 0
    half = h // 2
    for y in range(h):
        for x in range(w):
            c = px(pixels, w, x, y)
            if is_red(c):
                red += 1
                if y < half:
                    top_red += 1
                else:
                    bottom_red += 1
            elif is_dark_blue(c):
                dark += 1
            else:
                other += 1
    total = w * h
    ratio = red / total
    print(f"      coverage: red {red} ({ratio:.1%}) · clear {dark} ({dark / total:.1%})"
          f" · other {other}")
    if not (0.47 <= ratio <= 0.53):
        fail(f"red coverage {ratio:.1%} outside 47–53% (triangle must cover "
             f"exactly half the viewport)")
    ok(f"red coverage {ratio:.1%} ≈ 50% (triangle covers half the viewport)")
    if not (top_red * 2 <= bottom_red):
        fail(f"orientation: top-half red {top_red} vs bottom-half {bottom_red} "
             f"— triangle must be upright (apex up, ~1:3 top:bottom)")
    ok(f"orientation upright: top-half red {top_red} : bottom-half {bottom_red} "
       f"(≈ 1:3)")
    if other > total * 0.005:
        fail(f"{other} pixels ({other / total:.1%}) are neither red nor "
             f"clear — unexpected artifacts")
    ok("no stray pixels (>0.5% would mean artifacts)")


if __name__ == "__main__":
    main()
