#!/usr/bin/env python3
"""Regenerate the M3-T1 animation fixtures in test/fixtures/gltf/.

The fixtures are COMMITTED (deterministic ground truth, no build-time
deps); this script documents exactly how they were made and regenerates
them byte-identically (pure stdlib: json + struct).

Contents — a skeleton-only scene (no meshes; M3-T2 adds the skinned
mesh + JOINTS_0/WEIGHTS_0 attributes), identical ground truth in every
variant, so the tests can tell engine-side validation apart from C-side
load failures:

  nodes (6):   0 "Armature"   scene root, children [1]
               1 "Hip"        joint 0, children [2, 4]
               2 "Spine"      joint 1, children [3]
               3 "Head"       joint 2
               4 "L_Wing"     joint 3, children [5]
               5 "L_WingTip"  joint 4

  skins (1):   "Rig", joints [1,2,3,4,5], skeleton 1.
               IBMs (MAT4, column-major): identity for joints 0,1,2,4;
               joint 3 (L_Wing) = translation(1,2,3) — exercises the
               non-identity path (elements 12,13,14).

  anims (1):   "Walk", 4 channels:
               ch0 node 2 "Spine"      translation  LINEAR  3 keys
                   times [0, 0.5, 1.0], values (0,0,0)(0,1,0)(0,0,0)
               ch1 node 3 "Head"       rotation     LINEAR  2 keys
                   times [0, 1.0], values (0,0,0,1)(0,0.7071068,0,0.7071068)
                   (~90 deg about Y; sin/cos 45 rounded, tests use slack)
               ch2 node 1 "Hip"        scale        STEP    2 keys
                   times [0, 2.0], values (1,1,1)(2,2,2)
               ch3 node 0 "Armature"   translation  LINEAR  2 keys
                   times [0, 1.5], values (0,0,0)(3,0,0)
                   — Armature is NOT a joint: the unbound-track path.

  Ground truth for test/unit/85_anim:
               5 bones, names Hip/Spine/Head/L_Wing/L_WingTip,
               parents [-1, 0, 1, 0, 3], joint nodes [1,2,3,4,5];
               clip "Walk": 4 tracks, duration 2.0 (max last key),
               track joints [1, 2, 0, -1], paths trs/rot/scale/trs,
               interps LINEAR/LINEAR/STEP/LINEAR.

Files written:
  anim.glb                    the valid fixture (embedded buffer).
  badrig/orphan_joint.glb     node 5 detached from the scene graph
                              (L_Wing loses its child) but still in
                              skin.joints — the C layer loads it fine;
                              anim::skeleton_load must reject it as an
                              orphan joint (node not reachable from any
                              scene root).
  badrig/short_ibm.glb        IBM accessor count 3 < 5 joints — the C
                              loader rejects it ("inverseBindMatrices
                              count < joints"), so gltf_load_mem fails
                              cleanly (handle 0 + last_error).

Run:  python3 tools/gen_anim_fixtures.py   (from the repo root)
"""

import json
import os
import struct
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "test", "fixtures", "gltf")
BADRIG = os.path.join(OUT, "badrig")


# --- binary buffer layout (computed; one accessor per view) -------------------

def f32(xs):
    return b"".join(struct.pack("<f", x) for x in xs)


IDENT4 = f32([1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1])
# translation(1,2,3), column-major: elements 12,13,14.
IBM_WING = f32([1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 1, 2, 3, 1])

SEGMENTS = [
    ("ibm",     IDENT4 * 3 + IBM_WING + IDENT4,             None),
    ("times0",  f32([0, 0.5, 1.0]),                         None),
    ("values0", f32([0, 0, 0, 0, 1, 0, 0, 0, 0]),           None),
    ("times1",  f32([0, 1.0]),                              None),
    ("values1", f32([0, 0, 0, 1, 0, 0.7071068, 0, 0.7071068]), None),
    ("times2",  f32([0, 2.0]),                              None),
    ("values2", f32([1, 1, 1, 2, 2, 2]),                    None),
    ("times3",  f32([0, 1.5]),                              None),
    ("values3", f32([0, 0, 0, 3, 0, 0]),                    None),
]


def align(n: int, a: int) -> int:
    return (n + a - 1) // a * a


def build_bin() -> tuple[bytes, list]:
    """Lay the buffer out: every segment is f32 data, 4-aligned.
    Returns (bytes, layout) with layout a parallel list of
    (offset, length)."""
    buf = bytearray()
    layout = []
    for _name, data, _target in SEGMENTS:
        off = align(len(buf), 4)
        while len(buf) < off:
            buf.append(0)
        buf.extend(data)
        layout.append((off, len(data)))
    while len(buf) % 4:
        buf.append(0)
    return bytes(buf), layout


# --- the JSON document --------------------------------------------------------

def build_json(bin_len: int, layout, mutate=None) -> dict:
    """mutate: optional fn(doc) for the badrig fixtures."""
    doc = {
        "asset": {"version": "2.0", "generator": "goose-game gen_anim_fixtures"},
        "scene": 0,
        "scenes": [{"name": "Scene", "nodes": [0]}],
        "nodes": [
            {"name": "Armature", "children": [1]},
            {"name": "Hip", "children": [2, 4]},
            {"name": "Spine", "children": [3]},
            {"name": "Head"},
            {"name": "L_Wing", "children": [5]},
            {"name": "L_WingTip"},
        ],
        "skins": [{"name": "Rig", "joints": [1, 2, 3, 4, 5],
                   "inverseBindMatrices": 0, "skeleton": 1}],
        "animations": [{
            "name": "Walk",
            "samplers": [
                {"input": 1, "output": 2, "interpolation": "LINEAR"},
                {"input": 3, "output": 4, "interpolation": "LINEAR"},
                {"input": 5, "output": 6, "interpolation": "STEP"},
                {"input": 7, "output": 8, "interpolation": "LINEAR"},
            ],
            "channels": [
                {"sampler": 0, "target": {"node": 2, "path": "translation"}},
                {"sampler": 1, "target": {"node": 3, "path": "rotation"}},
                {"sampler": 2, "target": {"node": 1, "path": "scale"}},
                {"sampler": 3, "target": {"node": 0, "path": "translation"}},
            ],
        }],
        "accessors": [
            {"bufferView": 0, "byteOffset": 0, "componentType": 5126,
             "count": 5, "type": "MAT4"},
            {"bufferView": 1, "byteOffset": 0, "componentType": 5126,
             "count": 3, "type": "SCALAR"},
            {"bufferView": 2, "byteOffset": 0, "componentType": 5126,
             "count": 3, "type": "VEC3"},
            {"bufferView": 3, "byteOffset": 0, "componentType": 5126,
             "count": 2, "type": "SCALAR"},
            {"bufferView": 4, "byteOffset": 0, "componentType": 5126,
             "count": 2, "type": "VEC4"},
            {"bufferView": 5, "byteOffset": 0, "componentType": 5126,
             "count": 2, "type": "SCALAR"},
            {"bufferView": 6, "byteOffset": 0, "componentType": 5126,
             "count": 2, "type": "VEC3"},
            {"bufferView": 7, "byteOffset": 0, "componentType": 5126,
             "count": 2, "type": "SCALAR"},
            {"bufferView": 8, "byteOffset": 0, "componentType": 5126,
             "count": 2, "type": "VEC3"},
        ],
        "bufferViews": [],
        "buffers": [{"byteLength": bin_len}],
    }
    for off, ln in layout:
        doc["bufferViews"].append({"buffer": 0, "byteOffset": off,
                                   "byteLength": ln})
    if mutate:
        mutate(doc)
    return doc


def _orphan(doc) -> None:
    """Detached joint: L_Wing keeps no children, so node 5 (L_WingTip,
    joint 4) is unreachable from the scene root — but still in
    skin.joints. Parses fine; the engine must call it an orphan."""
    del doc["nodes"][4]["children"]


def _short_ibm(doc) -> None:
    """IBM accessor covers 3 of the 5 joints: the C loader rejects
    count < joints, so the document fails to load cleanly."""
    doc["accessors"][0]["count"] = 3
    doc["bufferViews"][0]["byteLength"] = 3 * 64


def dumps(doc) -> bytes:
    return json.dumps(doc, separators=(",", ":"), sort_keys=False).encode()


# --- GLB container -------------------------------------------------------------

def build_glb(json_bytes: bytes, bin_bytes: bytes) -> bytes:
    def pad(b, fill):
        while len(b) % 4:
            b += fill
        return b
    json_chunk = pad(json_bytes, b" ")
    bin_chunk = pad(bin_bytes, b"\x00")
    out = struct.pack("<III", 0x46546C67, 2,
                      12 + 8 + len(json_chunk) + 8 + len(bin_chunk))
    out += struct.pack("<II", len(json_chunk), 0x4E4F534A) + json_chunk
    out += struct.pack("<II", len(bin_chunk), 0x004E4942) + bin_chunk
    return out


def write(path: str, data: bytes) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)
    print(f"wrote {os.path.relpath(path, ROOT)} ({len(data)} bytes)")


def main() -> int:
    buf, layout = build_bin()
    write(os.path.join(OUT, "anim.glb"),
          build_glb(dumps(build_json(len(buf), layout)), buf))
    write(os.path.join(BADRIG, "orphan_joint.glb"),
          build_glb(dumps(build_json(len(buf), layout, _orphan)), buf))
    write(os.path.join(BADRIG, "short_ibm.glb"),
          build_glb(dumps(build_json(len(buf), layout, _short_ibm)), buf))
    return 0


if __name__ == "__main__":
    sys.exit(main())
