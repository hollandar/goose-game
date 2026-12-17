#!/usr/bin/env python3
"""Regenerate the M3 animation fixtures in test/fixtures/gltf/.

The fixtures are COMMITTED (deterministic ground truth, no build-time
deps); this script documents exactly how they were made and regenerates
them byte-identically (pure stdlib: json + struct).

M3-T1 (anim.glb + badrig/) — a skeleton-only scene (no meshes), identical
ground truth in every variant, so the tests can tell engine-side
validation apart from C-side load failures:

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

M3-T2 (skin.glb + stress64.glb) — the GPU-skinning fixtures: the same
rig geometry with a skinned mesh (POSITION/NORMAL + JOINTS_0 ubyte /
WEIGHTS_0 float attributes) and the Walk clip, plus a 64-joint stress
rig (R-ANIM-2's budget edge). skin.glb's IBMs are ALL identity and its
joint nodes carry no TRS, so the bind pose is exact and hand-computable:
the palette at t=0 is the identity, and the palette at t=0.5 moves the
Spine-weighted vertices by exactly (0, 1, 0) (Walk ch0's mid keyframe).
The mesh's weights are exact (1/0 and 0.5/0.5), which makes the
identity-palette skinning render bit-equal the static bind-pose render
(the 150_skinning pixel-equality test).

Files written:
  anim.glb                    the valid M3-T1 fixture (embedded buffer).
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
  skin.glb                    M3-T2: the 5-bone rig + a skinned quad
                              (mesh 0 on node 0 "Armature", skin 0):
                                verts (-1,-1,0) (1,-1,0) (1,1,0) (-1,1,0),
                                normals +Z, no TANGENT (the vertex-normal
                                fallback path), zero UVs;
                                JOINTS_0 (VEC4 ubyte): v0,v1 -> Hip (0),
                                v2 -> Hip+Spine (0,1), v3 -> Spine (1);
                                WEIGHTS_0 (VEC4 float): (1,0,0,0),
                                (1,0,0,0), (0.5,0.5,0,0), (0,1,0,0);
                                indices [0,1,2, 0,2,3];
                                the Walk animation (same 4 channels as
                                anim.glb — ch3's unbound Armature track
                                included).
                              Ground truth for test/unit/150_skinning:
                                palette(t=0)   = identity (64 slots);
                                palette(t=0.5) = identity except slot 1
                                (Spine) = translation(0,1,0);
                                skinning with the t=0 palette renders
                                bit-identically to the static mesh.
  stress64.glb                M3-T2: the 64-bone budget edge — nodes
                              1..64 "J0".."J63" chained under root
                              "Root" (node 0), one skin (joints [1..64],
                              all-identity IBMs) and a quad whose left
                              edge (v0,v3) weights joint 0 and right
                              edge (v1,v2) weights joint 63. No
                              animation: the test drives the palette by
                              hand (slot 63 = translation(3,0,0) must
                              move the right edge exactly 3 units).

M3-T3 (cubic.glb) — the CUBICSPLINE fixture: the M3-T1 rig (all-identity
IBMs; pose evaluation never touches IBMs) with a two-channel "Cubic"
clip, every value hand-computable from the glTF 2.0 spec Appendix C.5
hermite  v = (2t³-3t²+1)v_k + t_d(t³-2t²+t)b_k + (-2t³+3t²)v_{k+1}
+ t_d(t³-t²)a_{k+1}  (t = normalized segment time, t_d = key delta):

  ch0 node 2 "Spine"  translation CUBICSPLINE, times [0, 2]:
       key0: in (0,0,0)  value (0,0,0)  out (1,0,0)
       key1: in (1,0,0)  value (2,0,0)  out (0,0,0)
       => x(t) = t exactly (the tangents cancel the endpoint blend to a
       ramp). The t_d factor is pinned: dropping it would give
       x(0.5) = 0.40625 instead of 0.5.
  ch1 node 3 "Head"   rotation    CUBICSPLINE, times [0, 1]:
       key0: in (0,0,0,0)  value (0,0,0,1)                   out (0,0,0,0)
       key1: in (0,0,0,0)  value (0,0.7071068,0,0.7071068)   out (0,0,0,0)
       => zero tangents: the hermite degenerates to a smoothstep blend
       (ease-in-out), then normalize (the spec's quaternion rule); at
       t=0.5 smoothstep is exactly 0.5, so that sample is the
       22.5deg-about-Y quaternion (0, 0.3826834, 0, 0.9238795).

Ground truth for test/unit/155_playback:
       clip "Cubic": 2 tracks, duration 2.0, joints [1, 2], interps
       CUBICSPLINE, comps 9/12; pose_at(0.5) Spine x == 0.5, Head ==
       22.5deg Y; pose_at(2) Spine x == 2.0.

M3-T8 (char.glb) — the M3 demo fixture (examples/03_anim): skin.glb's
rig + quad + Walk channels VERBATIM, plus an "Idle" clip:

  anims (2):   0 "Walk" — exactly skin.glb's Walk (the engine's
               skinned-draw ground truth, unchanged).
               1 "Idle" — 1 channel: node 2 "Spine" translation
                  LINEAR, 5 keys: times [0, 0.5, 1.0, 1.5, 2.0],
                  values (0,0,0)(0,0.12,0)(0,0,0)(0,0.12,0)(0,0,0)
                  — a 1 Hz breath, exactly 0 at t=0 and every whole
                  second. Duration 2.0 (the last key).

  Why the zeros matter: the demo's state machine cuts Idle<->Walk
  immediately (blend 0), and both clips hold the bind pose at t=0 —
  the demo schedules its speed changes so every cut lands on a zero
  (Idle@1.0 -> Walk@0, Walk@2.0 -> Idle@0), making the cuts invisible
  and the golden frames (bind / walk peak / idle breath) hand-
  computable.

  Accessor order: 0 ibm, 1-8 Walk times/values (skin.glb's), 9-10
  Idle times/values, 11 pos, 12 nrm, 13 joints (VEC4 ubyte),
  14 weights (VEC4 float), 15 indices (u32). The mesh + weights are
  skin.glb's, so the bind-pose render is skin.glb's ground truth.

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


# --- M3-T2 fixtures: skin.glb + stress64.glb -----------------------------------

def u8s(xs):
    return struct.pack("<%dB" % len(xs), *xs)


def u32s(xs):
    return struct.pack("<%dI" % len(xs), *xs)


def build_bin_mixed(segments):
    """Lay out (data, alignment) segments; returns (bytes, layout) with
    layout a parallel list of (offset, length). Unlike build_bin (which
    assumes all-f32 segments) this takes the JOINTS_0 ubyte / index u32
    segments M3-T2's meshes need."""
    buf = bytearray()
    layout = []
    for data, a in segments:
        off = align(len(buf), a)
        while len(buf) < off:
            buf.append(0)
        buf.extend(data)
        layout.append((off, len(data)))
    while len(buf) % 4:
        buf.append(0)
    return bytes(buf), layout


# The shared quad: 2x2 in the XY plane facing +Z, no TANGENT (the PBR
# pass's vertex-normal fallback), zero UVs. Exact weights (1/0, 0.5/0.5)
# keep the identity-palette skinning render bit-equal to the static one.
QUAD_VERTS = [(-1.0, -1.0, 0.0), (1.0, -1.0, 0.0),
              (1.0, 1.0, 0.0), (-1.0, 1.0, 0.0)]
QUAD_NRM = [(0.0, 0.0, 1.0)] * 4
QUAD_IDX = [0, 1, 2, 0, 2, 3]


def _flat3(verts):
    return f32([c for v in verts for c in v])


def _flat4(rows):
    return f32([c for v in rows for c in v])


def skin_segments():
    """skin.glb's buffer: 5 identity IBMs + the Walk channels (the same
    bytes as anim.glb's) + the skinned quad's attributes."""
    segs = [(IDENT4 * 5, 4)]
    # Walk's times/values verbatim from the M3-T1 segments (indices 1..8).
    for _name, data, _t in SEGMENTS[1:]:
        segs.append((data, 4))
    segs += [
        (_flat3(QUAD_VERTS), 4),
        (_flat3(QUAD_NRM), 4),
        # v0,v1 -> Hip (0); v2 -> Hip+Spine (0,1); v3 -> Spine (1).
        (u8s([0, 0, 0, 0,  0, 0, 0, 0,
              0, 1, 0, 0,  1, 0, 0, 0]), 1),
        (_flat4([(1, 0, 0, 0), (1, 0, 0, 0),
                 (0.5, 0.5, 0, 0), (0, 1, 0, 0)]), 4),
        (u32s(QUAD_IDX), 4),
    ]
    return segs


def skin_json(bin_len, layout):
    """The skin.glb document: the M3-T1 rig (identity node TRS, identity
    IBMs — the bind pose is exact) + mesh 0 on node 0 + the Walk clip.
    Accessor order: 0 ibm, 1-8 Walk times/values, 9 pos, 10 nrm,
    11 joints (VEC4 ubyte), 12 weights (VEC4 float), 13 indices (u32)."""
    doc = {
        "asset": {"version": "2.0", "generator": "goose-game gen_anim_fixtures"},
        "scene": 0,
        "scenes": [{"name": "Scene", "nodes": [0]}],
        "nodes": [
            {"name": "Armature", "children": [1], "mesh": 0, "skin": 0},
            {"name": "Hip", "children": [2, 4]},
            {"name": "Spine", "children": [3]},
            {"name": "Head"},
            {"name": "L_Wing", "children": [5]},
            {"name": "L_WingTip"},
        ],
        "meshes": [{"name": "Quad", "primitives": [{
            "attributes": {"POSITION": 9, "NORMAL": 10,
                           "JOINTS_0": 11, "WEIGHTS_0": 12},
            "indices": 13,
        }]}],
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
            {"bufferView": 9, "byteOffset": 0, "componentType": 5126,
             "count": 4, "type": "VEC3"},
            {"bufferView": 10, "byteOffset": 0, "componentType": 5126,
             "count": 4, "type": "VEC3"},
            {"bufferView": 11, "byteOffset": 0, "componentType": 5121,
             "count": 4, "type": "VEC4"},
            {"bufferView": 12, "byteOffset": 0, "componentType": 5126,
             "count": 4, "type": "VEC4"},
            {"bufferView": 13, "byteOffset": 0, "componentType": 5125,
             "count": 6, "type": "SCALAR"},
        ],
        "bufferViews": [],
        "buffers": [{"byteLength": bin_len}],
    }
    for off, ln in layout:
        doc["bufferViews"].append({"buffer": 0, "byteOffset": off,
                                   "byteLength": ln})
    return doc


# The Idle clip (M3-T8): Spine translation, a 1 Hz breath that is
# exactly 0 at t=0 and every whole second — the demo's Idle<->Walk cuts
# land on those zeros (both clips hold the bind pose there), so they are
# invisible and the golden frames stay hand-computable.
IDLE_TIMES = f32([0, 0.5, 1.0, 1.5, 2.0])
IDLE_VALUES = f32([0, 0, 0,  0, 0.12, 0,
                   0, 0, 0,  0, 0.12, 0,
                   0, 0, 0])


def char_segments():
    """char.glb's buffer (M3-T8's demo fixture): skin.glb's segments
    verbatim + the Idle channel between the Walk channels and the mesh
    attributes (accessors 9-10; the mesh attributes shift to 11-15)."""
    segs = skin_segments()
    segs[9:9] = [(IDLE_TIMES, 4), (IDLE_VALUES, 4)]
    return segs


def char_json(bin_len, layout):
    """The char.glb document: skin_json's document + the Idle animation
    (index 1 — Walk stays index 0, the fixtures' convention) and the
    mesh attribute accessors shifted by the two inserted Idle ones."""
    doc = skin_json(bin_len, layout)
    doc["animations"].append({
        "name": "Idle",
        "samplers": [
            {"input": 9, "output": 10, "interpolation": "LINEAR"},
        ],
        "channels": [
            {"sampler": 0, "target": {"node": 2, "path": "translation"}},
        ],
    })
    acc = doc["accessors"]
    acc[9:9] = [
        {"bufferView": 9, "byteOffset": 0, "componentType": 5126,
         "count": 5, "type": "SCALAR"},
        {"bufferView": 10, "byteOffset": 0, "componentType": 5126,
         "count": 5, "type": "VEC3"},
    ]
    # skin_json's mesh accessors (pos 9, nrm 10, joints 11, weights 12,
    # indices 13) shift by the two inserted ones.
    for a in acc[11:]:
        a["bufferView"] += 2
    prim = doc["meshes"][0]["primitives"][0]
    prim["attributes"] = {"POSITION": 11, "NORMAL": 12,
                          "JOINTS_0": 13, "WEIGHTS_0": 14}
    prim["indices"] = 15
    return doc


def stress_segments():
    """stress64.glb's buffer: 64 identity IBMs + the quad. No animation."""
    return [
        (IDENT4 * 64, 4),
        (_flat3(QUAD_VERTS), 4),
        (_flat3(QUAD_NRM), 4),
        # Left edge (v0, v3) -> joint 0; right edge (v1, v2) -> joint 63.
        (u8s([0, 0, 0, 0,  63, 0, 0, 0,
              63, 0, 0, 0,  0, 0, 0, 0]), 1),
        (_flat4([(1, 0, 0, 0)] * 4), 4),
        (u32s(QUAD_IDX), 4),
    ]


def stress_json(bin_len, layout):
    """The stress64.glb document: 64 chained joints (J0..J63 under the
    Root node), one all-identity-IBM skin, and the quad. Accessor order:
    0 ibm, 1 pos, 2 nrm, 3 joints, 4 weights, 5 indices."""
    nodes = [{"name": "Root", "children": [1], "mesh": 0, "skin": 0}]
    for k in range(64):
        node = {"name": "J%d" % k}
        if k < 63:
            node["children"] = [k + 2]
        nodes.append(node)
    doc = {
        "asset": {"version": "2.0", "generator": "goose-game gen_anim_fixtures"},
        "scene": 0,
        "scenes": [{"name": "Scene", "nodes": [0]}],
        "nodes": nodes,
        "meshes": [{"name": "Quad", "primitives": [{
            "attributes": {"POSITION": 1, "NORMAL": 2,
                           "JOINTS_0": 3, "WEIGHTS_0": 4},
            "indices": 5,
        }]}],
        "skins": [{"name": "Stress", "joints": list(range(1, 65)),
                   "inverseBindMatrices": 0, "skeleton": 1}],
        "accessors": [
            {"bufferView": 0, "byteOffset": 0, "componentType": 5126,
             "count": 64, "type": "MAT4"},
            {"bufferView": 1, "byteOffset": 0, "componentType": 5126,
             "count": 4, "type": "VEC3"},
            {"bufferView": 2, "byteOffset": 0, "componentType": 5126,
             "count": 4, "type": "VEC3"},
            {"bufferView": 3, "byteOffset": 0, "componentType": 5121,
             "count": 4, "type": "VEC4"},
            {"bufferView": 4, "byteOffset": 0, "componentType": 5126,
             "count": 4, "type": "VEC4"},
            {"bufferView": 5, "byteOffset": 0, "componentType": 5125,
             "count": 6, "type": "SCALAR"},
        ],
        "bufferViews": [],
        "buffers": [{"byteLength": bin_len}],
    }
    for off, ln in layout:
        doc["bufferViews"].append({"buffer": 0, "byteOffset": off,
                                   "byteLength": ln})
    return doc


# --- M3-T3 fixture: cubic.glb (CUBICSPLINE) -------------------------------------

def cubic_segments():
    """cubic.glb's buffer: 5 identity IBMs + the two CUBICSPLINE
    channels (in/value/out tangent triples per key — glTF Appendix C.5).
    Ground truth (hermite, t_d-scaled tangents): ch0's ramp x(t) = t,
    ch1's zero tangents smoothstep-blend + normalize to 22.5deg Y at
    t=0.5 (smoothstep(0.5) = 0.5 coincides with a lerp there)."""
    return [
        (IDENT4 * 5, 4),
        # ch0 times [0, 2]
        (f32([0, 2]), 4),
        # ch0 values: key0 (in 0,0,0 | val 0,0,0 | out 1,0,0),
        #             key1 (in 1,0,0 | val 2,0,0 | out 0,0,0)
        (f32([0, 0, 0,  0, 0, 0,  1, 0, 0,
              1, 0, 0,  2, 0, 0,  0, 0, 0]), 4),
        # ch1 times [0, 1]
        (f32([0, 1]), 4),
        # ch1 values: key0 (in 0000 | val 0,0,0,1 | out 0000),
        #             key1 (in 0000 | val 0,s,0,s | out 0000),
        #             s = 0.7071068 (90deg about Y, rounded like anim.glb)
        (f32([0, 0, 0, 0,  0, 0, 0, 1,  0, 0, 0, 0,
              0, 0, 0, 0,  0, 0.7071068, 0, 0.7071068,  0, 0, 0, 0]), 4),
    ]


def cubic_json(bin_len, layout):
    """The cubic.glb document: the M3-T1 rig + the Cubic clip. Accessor
    order: 0 ibm, 1 ch0 times, 2 ch0 values (VEC3 x6), 3 ch1 times,
    4 ch1 values (VEC4 x6)."""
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
            "name": "Cubic",
            "samplers": [
                {"input": 1, "output": 2, "interpolation": "CUBICSPLINE"},
                {"input": 3, "output": 4, "interpolation": "CUBICSPLINE"},
            ],
            "channels": [
                {"sampler": 0, "target": {"node": 2, "path": "translation"}},
                {"sampler": 1, "target": {"node": 3, "path": "rotation"}},
            ],
        }],
        "accessors": [
            {"bufferView": 0, "byteOffset": 0, "componentType": 5126,
             "count": 5, "type": "MAT4"},
            {"bufferView": 1, "byteOffset": 0, "componentType": 5126,
             "count": 2, "type": "SCALAR"},
            {"bufferView": 2, "byteOffset": 0, "componentType": 5126,
             "count": 6, "type": "VEC3"},
            {"bufferView": 3, "byteOffset": 0, "componentType": 5126,
             "count": 2, "type": "SCALAR"},
            {"bufferView": 4, "byteOffset": 0, "componentType": 5126,
             "count": 6, "type": "VEC4"},
        ],
        "bufferViews": [],
        "buffers": [{"byteLength": bin_len}],
    }
    for off, ln in layout:
        doc["bufferViews"].append({"buffer": 0, "byteOffset": off,
                                   "byteLength": ln})
    return doc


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

    # M3-T2: the GPU-skinning fixtures (mixed-type segments: JOINTS_0 is
    # ubyte, the index buffer u32 — build_bin's all-f32 assumption ends
    # here).
    sbuf, slayout = build_bin_mixed(skin_segments())
    write(os.path.join(OUT, "skin.glb"),
          build_glb(dumps(skin_json(len(sbuf), slayout)), sbuf))
    xbuf, xlayout = build_bin_mixed(stress_segments())
    write(os.path.join(OUT, "stress64.glb"),
          build_glb(dumps(stress_json(len(xbuf), xlayout)), xbuf))

    # M3-T3: the CUBICSPLINE fixture (hand-computable hermite ground
    # truth — see the module docstring and test/unit/155_playback).
    cbuf, clayout = build_bin_mixed(cubic_segments())
    write(os.path.join(OUT, "cubic.glb"),
          build_glb(dumps(cubic_json(len(cbuf), clayout)), cbuf))

    # M3-T8: the demo fixture — skin.glb's rig + quad + Walk verbatim,
    # plus the Idle clip (examples/03_anim's state machine drives
    # Idle/Walk from a scripted speed signal; see the module docstring).
    hbuf, hlayout = build_bin_mixed(char_segments())
    write(os.path.join(OUT, "char.glb"),
          build_glb(dumps(char_json(len(hbuf), hlayout)), hbuf))
    return 0


if __name__ == "__main__":
    sys.exit(main())
