#!/usr/bin/env python3
"""verify_anim_golden.py — structural gate for the M3 demo (03_anim).

The demo is the M3 exit criterion: char.glb's Idle/Walk clips on a state
machine driven by a scripted speed signal, rendered through the GPU
skin pipeline, with the clip markers routed into the scene event bus and
dispatched to the placeholder footstep hook. It saves three golden frames
headless — t0 = the bind pose, mid = the walk bounce peak, late = the
idle breath peak — plus a stdout trace of the state cuts and the
footsteps.

Like verify_scene_golden.py and verify_lit_golden.py, the exact pixel
values depend on the device, so this is a *structural* smoke test with
margins wide enough to be stable across Vulkan devices:

  * the character quad is visible (the frame block's fixed light lands
    NoL = 1 on its face; the PBR diffuse comes out mid-grey ~79/255),
  * the background is pure black (the quad is centered; the corners are
    always background),
  * the three frames differ pairwise well past noise — the animation is
    provably progressing (the walk peak shears the quad ~1 unit, the
    breath ~0.12),
  * the trace matches the fixed-step timeline EXACTLY: the machine
    advances at a fixed 1/60 step keyed to the frame count, so the state
    cuts (frames 60/180) and the footsteps (75/135) are exact integers,
    not ranges. (The step markers sit at 0.24/1.24 — clear of the exact
    quarter/half boundaries — because the f32 playhead accumulates dt
    with rounding; see the demo's clip_add_marker note.)

Gates (all must hold; each prints one line):
  1. three valid P6 PPMs, exact size when --width/--height are given;
  2. the quad is visible — a healthy count of grey pixels in every frame;
  3. the background is black — all four 8x8 corner blocks are pure black;
  4. the frames differ pairwise — t0 vs mid, mid vs late and t0 vs late
     each clear a threshold with >= 4x headroom (calibrated against the
     reference run: 17621 / 15600 / 2021);
  5. the trace — exactly the four expected lines, in order, nothing else
     (the log argument; omit it to skip the trace gates).

Usage:
  python3 tools/verify_anim_golden.py golden_t0.ppm golden_mid.ppm \
      golden_late.ppm anim_run.log
  python3 tools/verify_anim_golden.py ... --width 1280 --height 720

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


# The fixed-step timeline's exact trace (the demo's header pins it; the
# frame numbers are integers because the machine advances at a fixed
# 1/60 step keyed to the frame count).
EXPECTED_TRACE = [
    "trace: state idle -> walk (frame=60)",
    "trace: footstep step (frame=75)",
    "trace: footstep step (frame=135)",
    "trace: state walk -> idle (frame=180)",
]


def main():
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")

    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("t0", help="the bind-pose golden (frame 0)")
    ap.add_argument("mid", help="the walk-peak golden (frame 90)")
    ap.add_argument("late", help="the idle-breath-peak golden (frame 210)")
    ap.add_argument("log", nargs="?", default="",
                    help="the demo's captured stdout (trace gates; omitted = skipped)")
    ap.add_argument("--width", type=int, default=0,
                    help="require this exact width (0 = any)")
    ap.add_argument("--height", type=int, default=0,
                    help="require this exact height (0 = any)")
    args = ap.parse_args()

    frames = []
    for path in (args.t0, args.mid, args.late):
        w, h, px = parse_ppm(path)
        if args.width and w != args.width:
            fail(f"{path}: width {w} != {args.width}")
        if args.height and h != args.height:
            fail(f"{path}: height {h} != {args.height}")
        frames.append((path, w, h, px))
    ok(f"ppm: 3 valid P6 frames ({frames[0][1]}x{frames[0][2]})")

    w, h = frames[0][1], frames[0][2]
    for p, fw, fh, _ in frames[1:]:
        if (fw, fh) != (w, h):
            fail(f"{p}: size {fw}x{fh} != {w}x{h}")

    # Gate 2: the quad is visible — grey pixels (the PBR diffuse under
    # the fixed frame-block light lands ~79/255; the band 40..120 is the
    # quad, wide margins for device AA variation).
    for path, _, _, px in frames:
        grey = sum(1 for i in range(0, len(px), 3)
                   if 40 <= px[i] <= 120
                   and 40 <= px[i + 1] <= 120
                   and 40 <= px[i + 2] <= 120)
        if not (50000 <= grey <= 300000):
            fail(f"{path}: quad grey count {grey} outside [50000, 300000] "
                 f"(the character is missing or blown out)")
        ok(f"quad visible: {path} — {grey} grey pixels")

    # Gate 3: the background is pure black — the quad is centered, so
    # the corners are always background (the clear color).
    for path, _, _, px in frames:
        for cx, cy in ((0, 0), (w - 8, 0), (0, h - 8), (w - 8, h - 8)):
            for y in range(cy, cy + 8):
                for x in range(cx, cx + 8):
                    i = (y * w + x) * 3
                    if px[i] or px[i + 1] or px[i + 2]:
                        fail(f"{path}: corner ({cx},{cy}) is not black — "
                             f"the background leaked into the frame")
    ok("background black: all four corner blocks pure black")

    # Gate 4: the frames differ pairwise — the animation is provably
    # progressing (reference run: t0-mid 17621, mid-late 15600,
    # t0-late 2021; thresholds keep >= 4x headroom).
    def diff(a, b):
        n = 0
        for i in range(0, len(a), 3):
            if (abs(a[i] - b[i]) > 10 or abs(a[i + 1] - b[i + 1]) > 10
                    or abs(a[i + 2] - b[i + 2]) > 10):
                n += 1
        return n

    t0, mid, late = frames[0][3], frames[1][3], frames[2][3]
    pairs = (("t0 vs mid", diff(t0, mid), 3000),
             ("mid vs late", diff(mid, late), 3000),
             ("t0 vs late", diff(t0, late), 400))
    for name, n, floor in pairs:
        if n < floor:
            fail(f"{name}: {n} differing pixels < {floor} — the animation "
                 f"is not progressing (a stale golden?)")
        ok(f"frames differ: {name} — {n} pixels (floor {floor})")

    # Gate 5: the trace — exactly the expected four lines, in order.
    if args.log:
        try:
            with open(args.log, "r", encoding="utf-8", errors="replace") as f:
                lines = f.read().splitlines()
        except OSError as e:
            fail(f"cannot read {args.log}: {e}")
        trace = [ln for ln in lines if ln.startswith("trace:")]
        if trace != EXPECTED_TRACE:
            fail(f"trace mismatch:\n  got:      {trace}\n  expected: {EXPECTED_TRACE}")
        ok(f"trace exact: {len(trace)} lines (state cuts 60/180, "
           f"footsteps 75/135)")
    else:
        print("skip  trace gates (no log argument)")

    print("PASS  M3 demo goldens + trace are sound")


if __name__ == "__main__":
    main()
