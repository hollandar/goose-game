#!/usr/bin/env python3
"""verify_sample_golden.py — structural gate for the M5 sample game.

The sample level (examples/05_game) is the M5 exit criterion: a small
playable scene (FP character, three collectible pickups, a hinge-seesaw
puzzle prop, an action-driven flashlight) runs a 600-frame scripted
determinism gauntlet headless and saves one golden frame — the
frame-600 state, after the win and the seesaw kick.

The gate is a deterministic gameplay-state hash (PLAN M5-T11's test
criterion: "600 frames, zero asserts, deterministic seed scenario
hash"): the game hashes the score, flashlight state, win state, and
director phase, then prints one SAMPLE_HASH line. Dynamic rigid-body
poses are checked separately with tolerant bounds because the marble and
plank begin in contact and can differ by ulps between physics hosts.

Like verify_physics_golden.py, the golden frame itself is a *structural*
smoke test (the exact pixel values depend on the device). The scene
carries lights (a warm directional sun + the camera-riding flashlight),
so the outputs are shaded albedos, not exact emissives — each family is
a hue predicate with wide bands. The reference run (1280x720, lavapipe)
counts: cool floor ~303k, warm lit (wall + flashlight pool) ~85k,
plank green ~32k, pedestal/post red ~3.6k, marble cyan ~0.7k. The
families only catch a missing/occluded body:

  * the scene is visible — a healthy count of non-black pixels (the
    background sky is black above the floor's far edge),
  * the families are present: the cool sun-lit floor, the warm lit
    surfaces (the north wall + the flashlight's pool on the floor —
    the light path's proof), the green plank, the red pedestal/post,
    the cyan marble (small and far — the kick's payoff),
  * the log carries no FATAL/FAIL,
  * exactly one SAMPLE_HASH line, 16 lowercase hex chars, equal to the
    committed golden hash.

Usage:
  python3 tools/verify_sample_golden.py sample_golden.ppm sample_run.log \
      examples/05_game/golden_hash.txt
  python3 tools/verify_sample_golden.py ... --width 1280 --height 720

Exit code 0 = pass, 1 = fail.
"""

import argparse
import re
import sys


def fail(msg):
    print(f"FAIL  {msg}")
    sys.exit(1)


def ok(msg):
    print(f"ok    {msg}")


def parse_ppm(path):
    """Read a P6 PPM; return (w, h, pixels) with pixels a bytes of RGB."""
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


# The scene's color families under the sun + flashlight (the shaded
# albedos — the hue is the family's identity; wide bands for edge-AA
# and device variation). First match wins, in this order (the specific
# hues before the broad floor/warm ones).
def is_plank(r, g, b):
    # the seesaw plank's green (0.30, 0.68, 0.33 albedo)
    return g >= 120 and g > r + 50 and g > b + 50


def is_marble(r, g, b):
    # the marble's cyan (0.25, 0.75, 0.85 albedo) — small and far
    return b >= 170 and b > r + 80 and g >= 140


def is_red(r, g, b):
    # the pedestal (0.62, 0.30, 0.24) + post (0.50, 0.20, 0.18) reds
    return r >= 120 and r > g + 50 and r > b + 70


def is_floor(r, g, b):
    # the cool sun-lit floor (0.42, 0.44, 0.48 albedo — b over r)
    return 80 <= r <= 160 and b > r + 8 and b > g + 2


def is_warm(r, g, b):
    # the warm lit surfaces: the north wall (0.55, 0.52, 0.50 albedo
    # under the warm sun) + the flashlight's pool on the floor (the
    # warm point light over the cool albedo — r over b either way)
    return r >= 190 and g >= 170 and b >= 150 and r > b


FAMILIES = (("plank green", is_plank), ("marble cyan", is_marble),
            ("pedestal/post red", is_red), ("floor cool", is_floor),
            ("warm lit", is_warm))

# The minimum per-family pixel counts (the reference run's counts are
# 3x-800x these; the floors only catch a missing/occluded body).
FLOOR_MIN = 100000
FAMILY_MIN = 100

HASH_RE = re.compile(r"^SAMPLE_HASH ([0-9a-f]{16})(?: |$)", re.MULTILINE)
PHYS_RE = re.compile(
    r"^SAMPLE_PHYS marble ([^ ]+) ([^ ]+) ([^ ]+) "
    r"plank ([^ ]+) ([^ ]+) ([^ ]+) plank_rot_z ([^ ]+) "
    r"feet ([^ ]+) ([^ ]+) ([^ ]+) phase ([0-9-]+)$",
    re.MULTILINE,
)


def main():
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")

    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("ppm", help="the frame-600 golden PPM")
    ap.add_argument("log", help="the game's captured stdout (hash + FATAL gates)")
    ap.add_argument("golden", help="the committed hash file "
                    "(examples/05_game/golden_hash.txt)")
    ap.add_argument("--width", type=int, default=0,
                    help="require this exact width (0 = any)")
    ap.add_argument("--height", type=int, default=0,
                    help="require this exact height (0 = any)")
    args = ap.parse_args()

    # Gate 1: the golden PPM is a valid frame of the expected size.
    w, h, px = parse_ppm(args.ppm)
    if args.width and w != args.width:
        fail(f"{args.ppm}: width {w} != {args.width}")
    if args.height and h != args.height:
        fail(f"{args.ppm}: height {h} != {args.height}")
    ok(f"ppm: valid P6 {w}x{h}")

    # Gate 2: the scene is visible — a healthy non-black count (the
    # floor + the props fill a large share; the sky above the floor's
    # far edge stays background, so the frame is ~half non-black; a
    # black or near-black frame means the render produced nothing).
    nonblack = sum(1 for i in range(0, len(px), 3)
                   if px[i] or px[i + 1] or px[i + 2])
    total = w * h
    if not (0.2 * total <= nonblack <= 0.9 * total):
        fail(f"{args.ppm}: non-black count {nonblack}/{total} outside "
             f"[20%, 90%] — the scene is missing or the clear leaked")
    ok(f"scene visible: {nonblack}/{total} non-black pixels")

    # Gate 3: the color families are present (the shaded albedos —
    # the hues are the families' identity under the sun + flashlight).
    counts = {name: 0 for name, _ in FAMILIES}
    for i in range(0, len(px), 3):
        r, g, b = px[i], px[i + 1], px[i + 2]
        for name, pred in FAMILIES:
            if pred(r, g, b):
                counts[name] += 1
                break
    if counts["floor cool"] < FLOOR_MIN:
        fail(f"{args.ppm}: floor pixels {counts['floor cool']} < {FLOOR_MIN} "
             f"— the floor slab is missing")
    for name, _ in FAMILIES:
        if counts[name] < FAMILY_MIN:
            fail(f"{args.ppm}: {name} pixels {counts[name]} < {FAMILY_MIN} "
                 f"— the family is missing from the frame")
    ok("colors present: " + ", ".join(f"{n} {c}" for n, c in counts.items()))

    # Gate 4: the log is clean — no FATAL/FAIL anywhere.
    try:
        with open(args.log, "r", encoding="utf-8", errors="replace") as f:
            log = f.read()
    except OSError as e:
        fail(f"cannot read {args.log}: {e}")
    for ln in log.splitlines():
        if ln.startswith("FATAL") or " FAIL " in ln or ln.startswith("FAIL"):
            fail(f"the run reported a failure: {ln!r}")
    ok("log clean: no FATAL/FAIL lines")

    # Gate 5: the gameplay-state hash — exactly one SAMPLE_HASH line,
    # whose 16 hex chars equal the committed golden.
    hashes = HASH_RE.findall(log)
    if len(hashes) != 1:
        fail(f"expected exactly one SAMPLE_HASH line, found {len(hashes)}")
    try:
        with open(args.golden, "r", encoding="utf-8") as f:
            golden = f.read().strip()
    except OSError as e:
        fail(f"cannot read {args.golden}: {e}")
    if hashes[0] != golden:
        fail(f"hash mismatch: run {hashes[0]} != golden {golden} — the "
             f"the gameplay outcome changed")
    ok(f"SAMPLE_HASH matches golden: {hashes[0]}")

    # Gate 6: tolerant physics behavior. The exact rigid-body poses are
    # intentionally not hashed: the marble starts in contact with the
    # plank, so tiny solver differences are expected and amplified.
    physics = PHYS_RE.findall(log)
    if len(physics) != 1:
        fail(f"expected exactly one SAMPLE_PHYS line, found {len(physics)}")
    vals = [float(v) for v in physics[0][:-1]]
    marble_x, _, marble_z = vals[0], vals[1], vals[2]
    plank_rot_z = vals[6]
    feet_x, _, feet_z = vals[7], vals[8], vals[9]
    phase = int(physics[0][-1])
    marble_dx = marble_x - (-4.3)
    marble_dz = marble_z - (-3.0)
    if marble_dx * marble_dx + marble_dz * marble_dz < 0.64:
        fail("marble did not move far enough for the seesaw interaction")
    if abs(plank_rot_z) < 0.0005:
        fail("plank did not visibly rotate")
    if not (-6.5 <= feet_x <= -3.5 and -4.5 <= feet_z <= -1.5):
        fail(f"character feet outside expected payoff area: "
             f"({feet_x}, {feet_z})")
    if phase != 5:
        fail(f"director did not reach settle phase: {phase}")
    ok("physics behavior within tolerant bounds")

    print("PASS  M5 sample golden + tolerant physics checks are sound")


if __name__ == "__main__":
    main()