#!/usr/bin/env python3
"""verify_sponza_run.py — log gate for the M9 Sponza demo's headless run.

The demo (examples/07_sponza, --tier=lo, headless) prints a deterministic
record; this gate parses it and asserts the three CI-visible contracts:

  1. R-DEMO-7's checkpoint probes — the PROBE lines (teleport-based:
     the demo teleports the character to each CP of the recorded route,
     settles on the fixed step, records position + ground state). The
     route below mirrors the demo's CP_X/CP_Z (examples/07_sponza/
     game.goose — keep the two in sync; the demo's PROBE_* comment
     records the bands' rationale) and the bands are the demo's own
     (PROBE_TOL / PROBE_Y_LO / PROBE_Y_HI — an independent copy here,
     so a demo-side regression cannot self-certify). PROBE_DONE carries
     the demo's own tally; both must agree.
  2. R-DEMO-9's audio summary — the AUDIO_SUMMARY line's DETERMINISTIC
     fields (06_audio's convention: backend/state/prop/shots/bed pinned;
     frames= rides the run — the null backend counts wall-clock frames —
     and the zone RMS values are phonon's stochastic diffuse sampling,
     informational, printed not pinned).
  3. The recorded occlusion walk — the 24-point occ walk series the
     design survey fixed (occluded at the spawn x=11 — the decal panels;
     clear x=10..-4; occluded again x=-5..-12 — the next bay's column;
     the bed clear throughout). phonon's binary raycast is the ground
     truth the audible path rides; the series is bit-identical across
     runs (verified twice — the c4 determinism check).

Plus the run's structural record: the acoustic bake's prim count, the
R-DEMO-8 scene round trip's reload line, the two scripted one-shots
(their frames are constants), the three reverb-zone drives (presence —
the RMS values are not pinned), and no FATAL line anywhere.

Usage:
  python3 tools/verify_sponza_run.py sponza_run.log

Exit code 0 = pass, 1 = fail.
"""

import argparse
import re
import sys

# The recorded checkpoint route (mirrors the demo's CP_X/CP_Z — keep in
# sync with examples/07_sponza/game.goose). Feet positions; the route is
# spawn -> down the nave to the west end -> back east along the south
# arcade (z=-2.0, the c4 survey's clear corridor between the column rows).
CP_X = [11.0, 6.0, 0.0, -6.0, -12.0, -6.0, 0.0, 6.0]
CP_Z = [0.0, 0.0, 0.0, 0.0, 0.0, -2.0, -2.0, -2.0]

# The bands (mirror the demo's PROBE_TOL / PROBE_Y_LO / PROBE_Y_HI):
# 5 cm of drift on the probed-clear route, the settle's y band (floor
# ~0; the shim's step_up 0.4 would mask a ledge up to 0.4), ground =
# GROUND_ON_GROUND (0).
TOL = 0.05
Y_LO = -0.10
Y_HI = 0.25

# The recorded occlusion series (the c4 survey, phonon-measured): occ =
# 0.0 (occluded) at the spawn x=11, 1.0 (clear) x=10..-4, 0.0 again
# x=-5..-12. The bed is clear throughout (occ_bed = 1.0).
def expected_occ(x):
    if x >= 11.0:
        return 0.0
    if x >= -4.0:
        return 1.0
    return 0.0


def fail(msg):
    print(f"FAIL  {msg}")
    sys.exit(1)


def ok(msg):
    print(f"ok    {msg}")


def main():
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")

    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("log", help="the demo's stdout log to verify")
    args = ap.parse_args()

    try:
        with open(args.log, "r", encoding="utf-8", errors="replace") as f:
            lines = f.read().splitlines()
    except OSError as e:
        fail(f"cannot read {args.log}: {e}")
    ok(f"{args.log}: {len(lines)} lines")

    # --- no FATAL anywhere (the demo exits non-zero on FATAL; this is
    # the belt-and-braces check for a FATAL that still exits 0) ---------
    for ln in lines:
        if "FATAL" in ln:
            fail(f"FATAL line in the run log: {ln.strip()}")
    ok("no FATAL line in the log")

    # --- the run's structural record -----------------------------------
    for needle, what in (
        ("acoustic scene: 11 prims", "the acoustic bake (columns + decals)"),
        ("scene reloaded from examples/07_sponza/sponza.scene",
         "the R-DEMO-8 round trip's reload"),
        ("oneshot: entrance (auto) frame=10", "the entrance one-shot"),
        ("oneshot: arcade (E's twin) frame=14", "the arcade one-shot"),
        ("reverb zone: entrance rms=", "the entrance reverb drive"),
        ("reverb zone: nave rms=", "the nave reverb drive"),
        ("reverb zone: west rms=", "the west reverb drive"),
    ):
        if not any(needle in ln for ln in lines):
            fail(f"missing {what}: no line contains {needle!r}")
    ok("structural record: acoustic bake + round trip + one-shots + "
       "reverb zones all present")

    # --- R-DEMO-7's checkpoint probes -----------------------------------
    probe_re = re.compile(
        r"^PROBE i=(\d+) x=(-?[\d.eE+-]+) y=(-?[\d.eE+-]+) "
        r"z=(-?[\d.eE+-]+) ground=(\d+) ok=(\d+)\s*$")
    probes = []
    for ln in lines:
        m = probe_re.match(ln)
        if m:
            probes.append((int(m.group(1)), float(m.group(2)),
                           float(m.group(3)), float(m.group(4)),
                           int(m.group(5)), int(m.group(6))))
    if len(probes) != len(CP_X):
        fail(f"found {len(probes)} PROBE lines, expected {len(CP_X)}")
    for (i, x, y, z, g, demo_ok), (cx, cz) in zip(probes, zip(CP_X, CP_Z)):
        if i != len(probes) - 1:
            pass  # order checked below via the index sequence
        if abs(x - cx) > TOL or abs(z - cz) > TOL:
            fail(f"PROBE i={i} drifted off the route: ({x}, {z}) vs CP "
                 f"({cx}, {cz}) — tolerance {TOL}")
        if not (Y_LO <= y <= Y_HI):
            fail(f"PROBE i={i} y={y} outside [{Y_LO}, {Y_HI}] — the settle "
                 f"did not land on the floor")
        if g != 0:
            fail(f"PROBE i={i} ground={g} != 0 (GROUND_ON_GROUND) — the "
                 f"character is not supported at this CP")
        if demo_ok != 1:
            fail(f"PROBE i={i} ok={demo_ok} — the demo's own band check "
                 f"failed at this CP")
    for (i, *_), expect in zip(probes, range(len(CP_X))):
        if i != expect:
            fail(f"PROBE lines out of order: expected i={expect}, got i={i}")
    ok(f"probes: {len(probes)} CPs on the recorded route (drift <= {TOL} m, "
       f"y in [{Y_LO}, {Y_HI}], ground=0, demo ok=1)")

    done_re = re.compile(r"^PROBE_DONE n=(\d+) ok=(\d+)\s*$")
    done = [done_re.match(ln) for ln in lines if ln.startswith("PROBE_DONE")]
    if len(done) != 1 or not done[0]:
        fail("missing/malformed PROBE_DONE line")
    if int(done[0].group(1)) != len(CP_X) or int(done[0].group(2)) != len(CP_X):
        fail(f"PROBE_DONE n={done[0].group(1)} ok={done[0].group(2)} — the "
             f"demo's own tally is not {len(CP_X)}/{len(CP_X)}")
    ok(f"PROBE_DONE n={done[0].group(1)} ok={done[0].group(2)}")

    # --- the recorded occlusion walk ------------------------------------
    walk_re = re.compile(
        r"^occ walk: x=(-?[\d.eE+-]+) occ=(-?[\d.eE+-]+) "
        r"occ_bed=(-?[\d.eE+-]+)\s*$")
    walk = []
    for ln in lines:
        m = walk_re.match(ln)
        if m:
            walk.append((float(m.group(1)), float(m.group(2)),
                         float(m.group(3))))
    expect_n = 24  # x=11 .. x=-12, 1 m/frame
    if len(walk) != expect_n:
        fail(f"found {len(walk)} occ walk lines, expected {expect_n}")
    for (x, occ, occ_bed), k in zip(walk, range(expect_n)):
        ex = 11.0 - k
        if abs(x - ex) > 1e-6:
            fail(f"occ walk step {k}: x={x} != {ex} — the walk's script "
                 f"drifted")
        if occ != expected_occ(ex):
            fail(f"occ walk x={x}: occ={occ} != {expected_occ(ex)} — the "
                 f"recorded occlusion transition changed (the survey's "
                 f"series: occluded at the spawn, clear mid-nave, occluded "
                 f"past the next bay)")
        if occ_bed != 1.0:
            fail(f"occ walk x={x}: occ_bed={occ_bed} != 1.0 — the bed is "
                 f"occluded (the survey: clear throughout the nave)")
    ok(f"occ walk: {expect_n} points, the recorded series exact "
       f"(occluded x=11, clear x=10..-4, occluded x=-5..-12, bed clear)")

    # --- R-DEMO-9's AUDIO_SUMMARY (the deterministic fields) ------------
    summary = [ln for ln in lines if ln.startswith("AUDIO_SUMMARY")]
    if len(summary) != 1:
        fail(f"found {len(summary)} AUDIO_SUMMARY lines, expected 1")
    fields = dict(re.findall(r"(\w+)=([\w.+-]+)", summary[0]))
    for key, want in (("backend", "null"), ("state", "running"),
                      ("prop", "on"), ("shots", "2"), ("bed", "on"),
                      ("occ_col", "0.0"), ("occ_bed", "1.0")):
        if key not in fields:
            fail(f"AUDIO_SUMMARY missing field {key}")
        if fields[key] != want:
            fail(f"AUDIO_SUMMARY {key}={fields[key]} != {want}")
    # The zone RMS values: printed (phonon's diffuse sampling varies run
    # to run — 06_audio's convention, never pinned), not gated.
    print(f"      zone rms (informational): entrance={fields.get('zone_entrance')} "
          f"nave={fields.get('zone_nave')} west={fields.get('zone_west')}")
    ok(f"AUDIO_SUMMARY: backend={fields['backend']} state={fields['state']} "
       f"prop={fields['prop']} shots={fields['shots']} bed={fields['bed']} "
       f"occ_col={fields['occ_col']} occ_bed={fields['occ_bed']}")

    print("PASS  sponza run log is sound (probes + audio + recorded series)")


if __name__ == "__main__":
    main()