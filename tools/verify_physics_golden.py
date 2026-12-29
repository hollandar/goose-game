#!/usr/bin/env python3
"""verify_physics_golden.py — structural gate for the M4 demo (04_physics).

The demo is the M4 exit criterion: the physics playground (a dynamic
crate stack, a pushable box, a hinged plank, a first-person character
over the CharacterVirtual controller) runs a 600-step scripted
determinism gauntlet headless and saves one golden frame — the
frame-600 state.

The gate hashes coarse box and plank movement outcomes and checks
character and body positions with tolerant bounds. Exact rigid-body
poses can vary between physics hosts while still satisfying the same
behavioral contract.

Like verify_anim_golden.py and friends, the golden frame itself is a
*structural* smoke test (the exact pixel values depend on the device):

  * the scene is visible — a healthy count of non-black pixels (the
    floor slab fills the lower frame; the corners stay background),
  * the five body colors are present (zero lights -> the shader's
    output is the emissive exactly, 144's invariant — the colors are
    deterministic, so all five families are checked, with wide bands
    for edge-AA variation): the grey floor, the orange crates, the blue
    push box, the green plank, the red post/bracket,
  * the log carries no FATAL/FAIL,
  * exactly one PHYS_HASH line, 16 lowercase hex chars, equal to the
    committed golden hash.

Usage:
  python3 tools/verify_physics_golden.py golden.ppm physics_run.log \
      examples/04_physics/golden_hash.txt
  python3 tools/verify_physics_golden.py ... --width 1280 --height 720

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


# The five body colors of the demo (mat_color's emissive slots — zero
# lights make the output the emissive exactly). Each family is a pixel
# predicate with wide margins for edge-AA variation; the reference run
# (1280x720, lavapipe) counts: floor ~333k, crates ~33k, push box
# ~6.9k, plank ~3.0k, post/bracket ~4.2k.
def is_floor(r, g, b):
    return (60 <= r <= 130 and 60 <= g <= 130 and 70 <= b <= 150
            and abs(r - g) <= 12 and b >= r - 6)


def is_crate(r, g, b):
    return 150 <= r <= 255 and 80 <= g <= 170 and b <= 90 and r > g + 40


def is_push(r, g, b):
    return 150 <= b <= 255 and b > r + 60 and g > 60 and r <= 120


def is_plank(r, g, b):
    return 110 <= g <= 230 and g > r + 40 and g > b + 40


def is_post(r, g, b):
    return 110 <= r <= 230 and r > g + 50 and r > b + 50 and g <= 110


FAMILIES = (("floor", is_floor), ("crates", is_crate),
            ("push box", is_push), ("plank", is_plank),
            ("post/bracket", is_post))

# The minimum per-family pixel counts (the reference run's counts are
# 10x-3000x these; the floors only catch a missing/occluded body).
FLOOR_MIN = 100000
FAMILY_MIN = 100

HASH_RE = re.compile(r"^PHYS_HASH ([0-9a-f]{16})(?: |$)", re.MULTILINE)
STATE_RE = re.compile(
    r"^PHYS_STATE char=(\S+) (\S+) (\S+) "
    r"crates_y=(\S+) (\S+) (\S+) box_y=(\S+) "
    r"box_move2=(\S+) plank_move2=(\S+)$", re.MULTILINE)


def verify_state(log):
    states = STATE_RE.findall(log)
    if len(states) != 1:
        fail(f"expected exactly one PHYS_STATE line, found {len(states)}")
    try:
        x, y, z, c0, c1, c2, box, box_move2, plank_move2 = map(float, states[0])
    except ValueError:
        fail("invalid PHYS_STATE number")
    if not (-1.0 <= x <= 1.0 and -1.0 <= y <= 1.0 and 2.0 <= z <= 4.0):
        fail(f"character outside expected settle area: ({x}, {y}, {z})")
    if not (0.2 <= c0 <= 0.65 and 0.7 <= c1 <= 1.5
            and 1.4 <= c2 <= 2.3 and 0.3 <= box <= 0.8):
        fail(f"dynamic bodies outside expected rest heights: "
             f"crates=({c0}, {c1}, {c2}) box={box}")
    # Squared peak displacements: box > 4 m, plank > 0.5 m.
    if not (16.0 < box_move2 < 256.0 and 0.25 < plank_move2 < 16.0):
        fail(f"box or plank movement outside expected bounds: "
             f"box_move2={box_move2} plank_move2={plank_move2}")


def main():
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")

    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("ppm", help="the frame-600 golden PPM")
    ap.add_argument("log", help="the demo's captured stdout (hash + FATAL gates)")
    ap.add_argument("golden", help="the committed hash file "
                    "(examples/04_physics/golden_hash.txt)")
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
    # floor slab + the bodies fill a large share of the frame; a black
    # or near-black frame means the render produced nothing).
    nonblack = sum(1 for i in range(0, len(px), 3)
                   if px[i] or px[i + 1] or px[i + 2])
    total = w * h
    if not (0.2 * total <= nonblack <= 0.9 * total):
        fail(f"{args.ppm}: non-black count {nonblack}/{total} outside "
             f"[20%, 90%] — the scene is missing or the clear leaked")
    ok(f"scene visible: {nonblack}/{total} non-black pixels")

    # Gate 3: the five body colors are present (the deterministic
    # emissive colors — zero lights -> output = emissive exactly).
    counts = {name: 0 for name, _ in FAMILIES}
    for i in range(0, len(px), 3):
        r, g, b = px[i], px[i + 1], px[i + 2]
        for name, pred in FAMILIES:
            if pred(r, g, b):
                counts[name] += 1
                break
    if counts["floor"] < FLOOR_MIN:
        fail(f"{args.ppm}: floor pixels {counts['floor']} < {FLOOR_MIN} "
             f"— the floor slab is missing")
    for name, _ in FAMILIES[1:]:
        if counts[name] < FAMILY_MIN:
            fail(f"{args.ppm}: {name} pixels {counts[name]} < {FAMILY_MIN} "
                 f"— the body is missing from the frame")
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

    # Gate 5: coarse movement outcomes.
    hashes = HASH_RE.findall(log)
    if len(hashes) != 1:
        fail(f"expected exactly one PHYS_HASH line, found {len(hashes)}")
    try:
        with open(args.golden, "r", encoding="utf-8") as f:
            golden = f.read().strip()
    except OSError as e:
        fail(f"cannot read {args.golden}: {e}")
    if hashes[0] != golden:
        fail(f"hash mismatch: run {hashes[0]} != golden {golden} — the "
             f"gameplay run changed")
    ok(f"PHYS_HASH matches golden: {hashes[0]}")

    # Gate 6: tolerant character and dynamic-body behavior.
    verify_state(log)
    ok("physics behavior within tolerant bounds")

    print("PASS  M4 demo golden + tolerant physics checks are sound")


if __name__ == "__main__":
    main()