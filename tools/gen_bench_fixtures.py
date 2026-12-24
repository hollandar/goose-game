#!/usr/bin/env python3
"""Regenerate the M7-T2 benchmark fixture in test/fixtures/gltf/.

The fixture is COMMITTED (deterministic ground truth, no build-time
deps); this script documents exactly how it was made and regenerates it
byte-identically (pure stdlib: json + struct; the GLB writer helpers are
imported from gen_anim_fixtures).

M7-T2 (bench_char.glb) — the R-NF-1 reference scene's skinned character:
a UV sphere bound to a 32-joint spine, ~9,800 tris so 200 of them stay
inside R-NF-1's 2M-triangle ceiling (200 * 9800 = 1,960,000).

  geometry: 100 segments x 50 rings, radius 0.8 centered at the origin.
            Vertex order: north pole (0), rings i=1..49 (100 verts each,
            theta = 2*pi*j/100, x = R sin(phi) sin(theta),
            y = R cos(phi), z = R sin(phi) cos(theta)), south pole
            (4901). Normals = pos / R. Winding (CCW seen from outside,
            the engine's front face): top fan (pole, r1[j], r1[j+1]);
            band quads (a, c, b) + (b, c, d) with a=P(i,j), b=P(i,j+1),
            c=P(i+1,j), d=P(i+1,j+1); bottom fan REVERSED
            (pole, r49[j+1], r49[j]) — the apex sits below the ring
            there, so the same index order would face inward.
            Tris: 100 + 48*200 + 100 = 9800. Verts: 2 + 49*100 = 4902.

  rig:      32-joint spine, node 0 "Root" carries the mesh + skin and
            owns the chain; nodes 1..32 are the joints (Joint0..Joint31,
            chain 1->2->...->32), joint j (0-based) at
            y = -0.775 + 0.05*j (the 1.55 m column inside the sphere).
            IBMs are ALL identity and the joint nodes carry no TRS, so
            the bind pose is exact (skin.glb's convention — the palette
            at t=0 is the identity). Hard binding: every vertex weights
            1.0 to its nearest joint by y (poles clamp to the end
            joints), JOINTS_0 ubyte VEC4 / WEIGHTS_0 float VEC4
            (skin.glb's attribute types).

  clip:     "Breathe" — 32 channels (one per joint), node translation,
            LINEAR, sharing ONE times accessor [0, 0.5, 1.0, 1.5, 2.0]
            and ONE output VEC3 accessor (0, 0.02*s, 0) with
            s = [0, 1, 0, -1, 0]: a 2 s y-wobble that is exactly 0 at
            both ends (loops cleanly) and moves every joint, so the
            bench's per-frame pose_at_into + skeleton_palette churn is
            exercised on all 32 palette slots. Duration 2.0.

  Accessor order: 0 ibm (32 MAT4), 1 times (5 SCALAR), 2 breathe out
            (5 VEC3, shared by all 32 samplers), 3 pos (4902 VEC3),
            4 nrm (4902 VEC3), 5 joints (4902 VEC4 ubyte), 6 weights
            (4902 VEC4 float), 7 indices (29400 u32).

Ground truth for tools/bench + test/unit/216:
            skeleton_joint_count == 32, clip "Breathe" duration 2.0,
            32 tracks (all translation, all LINEAR), bind pose exact
            identity, palette(t=0) identity.

Run:  python3 tools/gen_bench_fixtures.py   (from the repo root)
"""

import math
import os
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from gen_anim_fixtures import (OUT, ROOT, build_bin_mixed, build_glb,
                               dumps, f32, u8s, u32s)

# --- the sphere + rig constants (the module docstring's ground truth) ---------

SEGMENTS = 100          # theta steps around the vertical axis
RINGS = 50              # phi steps pole to pole (RINGS - 1 quads)
RADIUS = 0.8
JOINTS = 32             # the spine's joint count
JOINT_Y0 = -0.775       # joint 0's y
JOINT_DY = 0.05         # joint spacing
BREATHE_AMP = 0.02      # the clip's wobble amplitude

TRIS = 2 * SEGMENTS * (RINGS - 1)            # 9800
VERTS = 2 + (RINGS - 1) * SEGMENTS           # 4902


def ring_base(i: int) -> int:
    """The first vertex index of ring i (1 <= i <= RINGS-1)."""
    return 1 + (i - 1) * SEGMENTS


def sphere_verts():
    """(positions, normals) — the docstring's parameterization."""
    pos = []
    for i in range(RINGS + 1):
        phi = math.pi * i / RINGS
        if i == 0 or i == RINGS:
            pos.append((0.0, RADIUS * math.cos(phi), 0.0))
            continue
        for j in range(SEGMENTS):
            theta = 2.0 * math.pi * j / SEGMENTS
            sp = math.sin(phi)
            pos.append((RADIUS * sp * math.sin(theta),
                        RADIUS * math.cos(phi),
                        RADIUS * sp * math.cos(theta)))
    nrm = [(p[0] / RADIUS, p[1] / RADIUS, p[2] / RADIUS) for p in pos]
    return pos, nrm


def sphere_indices():
    """The winding scheme from the module docstring (CCW from outside)."""
    idx = []
    # Top fan: (pole, r1[j], r1[j+1]).
    b1 = ring_base(1)
    for j in range(SEGMENTS):
        idx.append((0, b1 + j, b1 + (j + 1) % SEGMENTS))
    # Band quads between rings i and i+1: (a, c, b) + (b, c, d).
    for i in range(1, RINGS - 1):
        ra = ring_base(i)
        rb = ring_base(i + 1)
        for j in range(SEGMENTS):
            jn = (j + 1) % SEGMENTS
            a, b = ra + j, ra + jn
            c, d = rb + j, rb + jn
            idx.append((a, c, b))
            idx.append((b, c, d))
    # Bottom fan, REVERSED: (pole, r49[j+1], r49[j]).
    b49 = ring_base(RINGS - 1)
    for j in range(SEGMENTS):
        idx.append((VERTS - 1, b49 + (j + 1) % SEGMENTS, b49 + j))
    assert len(idx) == TRIS, len(idx)
    return idx


def joint_of_y(y: float) -> int:
    """The nearest spine joint's 0-based index (poles clamp)."""
    j = round((y - JOINT_Y0) / JOINT_DY)
    if j < 0:
        return 0
    if j >= JOINTS:
        return JOINTS - 1
    return j


def bench_segments():
    """bench_char.glb's buffer: the docstring's segment order."""
    pos, nrm = sphere_verts()
    idx = sphere_indices()
    joints = []
    weights = []
    for p in pos:
        j = joint_of_y(p[1])
        joints.append((j, 0, 0, 0))
        weights.append((1.0, 0.0, 0.0, 0.0))
    ibm = struct.pack("<16f", 1, 0, 0, 0, 0, 1, 0, 0,
                      0, 0, 1, 0, 0, 0, 0, 1) * JOINTS
    times = f32([0.0, 0.5, 1.0, 1.5, 2.0])
    out = f32([0.0, 0.0, 0.0,
               0.0, BREATHE_AMP, 0.0,
               0.0, 0.0, 0.0,
               0.0, -BREATHE_AMP, 0.0,
               0.0, 0.0, 0.0])
    return [
        (ibm, 4),
        (times, 4),
        (out, 4),
        (f32([c for v in pos for c in v]), 4),
        (f32([c for v in nrm for c in v]), 4),
        (u8s([c for v in joints for c in v]), 1),
        (f32([c for v in weights for c in v]), 4),
        (u32s([i for t in idx for i in t]), 4),
    ]


def bench_json(bin_len: int, layout) -> dict:
    """The bench_char.glb document (the docstring's accessor order)."""
    nodes = [{"name": "Root", "children": [1], "mesh": 0, "skin": 0}]
    for j in range(JOINTS):
        node = {"name": "Joint%d" % j}
        if j + 2 <= JOINTS:
            node["children"] = [j + 2]
        nodes.append(node)
    doc = {
        "asset": {"version": "2.0",
                  "generator": "goose-game gen_bench_fixtures"},
        "scene": 0,
        "scenes": [{"name": "Scene", "nodes": [0]}],
        "nodes": nodes,
        "meshes": [{"name": "Sphere", "primitives": [{
            "attributes": {"POSITION": 3, "NORMAL": 4,
                           "JOINTS_0": 5, "WEIGHTS_0": 6},
            "indices": 7,
        }]}],
        "skins": [{"name": "SpineRig", "joints": list(range(1, JOINTS + 1)),
                   "inverseBindMatrices": 0, "skeleton": 1}],
        "animations": [{
            "name": "Breathe",
            "samplers": [{"input": 1, "output": 2,
                          "interpolation": "LINEAR"}] * JOINTS,
            "channels": [{"sampler": s,
                          "target": {"node": s + 1,
                                     "path": "translation"}}
                         for s in range(JOINTS)],
        }],
        "accessors": [
            {"bufferView": 0, "byteOffset": 0, "componentType": 5126,
             "count": JOINTS, "type": "MAT4"},
            {"bufferView": 1, "byteOffset": 0, "componentType": 5126,
             "count": 5, "type": "SCALAR"},
            {"bufferView": 2, "byteOffset": 0, "componentType": 5126,
             "count": 5, "type": "VEC3"},
            {"bufferView": 3, "byteOffset": 0, "componentType": 5126,
             "count": VERTS, "type": "VEC3"},
            {"bufferView": 4, "byteOffset": 0, "componentType": 5126,
             "count": VERTS, "type": "VEC3"},
            {"bufferView": 5, "byteOffset": 0, "componentType": 5121,
             "count": VERTS, "type": "VEC4"},
            {"bufferView": 6, "byteOffset": 0, "componentType": 5126,
             "count": VERTS, "type": "VEC4"},
            {"bufferView": 7, "byteOffset": 0, "componentType": 5125,
             "count": TRIS * 3, "type": "SCALAR"},
        ],
        "bufferViews": [],
        "buffers": [{"byteLength": bin_len}],
    }
    for off, ln in layout:
        doc["bufferViews"].append({"buffer": 0, "byteOffset": off,
                                   "byteLength": ln})
    return doc


def write(path: str, data: bytes) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)
    print("wrote %s (%d bytes)" % (os.path.relpath(path, ROOT),
                                   len(data)))


def main() -> int:
    buf, layout = build_bin_mixed(bench_segments())
    write(os.path.join(OUT, "bench_char.glb"),
          build_glb(dumps(bench_json(len(buf), layout)), buf))
    print("bench_char.glb: %d tris x 200 chars = %d (R-NF-1 ceiling "
          "2,000,000)" % (TRIS, TRIS * 200))
    return 0


if __name__ == "__main__":
    sys.exit(main())
