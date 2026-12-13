#!/usr/bin/env python3
"""Regenerate the M1-T12 room fixtures in test/fixtures/gltf/.

The fixtures are COMMITTED (deterministic ground truth, no build-time
deps); this script documents exactly how they were made and regenerates
them byte-identically (pure stdlib: json + struct + zlib + math).

Contents — the M1 demo's walkable room (examples/01_scene):

  A 12x12 m room, y-up, walls 3 m tall, NO ceiling (the sky + IBL show
  above the wall line — the demo's skybox/IBL visibility):

  meshes (4):  FloorMesh    12x12 quad at y=0, normal +y
               WallMesh     4 inward-facing quads (N z=-6 / S z=+6 /
                            E x=+6 / W x=-6), 0..3 m tall
               CrateMesh    unit cube centered at origin (+-0.5),
                            24 verts (per-face normals), 36 indices
               PlacardMesh  1.6x1.0 quad in the z=0 plane, normal +z,
                            UVs 0..1 (the TEXTURED model's geometry)
  nodes (8):   0 "Room"     identity, children [1..7]
               1 "Floor"    mesh 0
               2 "Walls"    mesh 1
               3 "Crate1"   mesh 2, T(-2.5, 0.6, -2.0), yaw -20 deg
               4 "Crate2"   mesh 2, T(2.8, 0.65, -3.5), yaw 35, S 1.3
               5 "Crate3"   mesh 2, T(0.5, 0.45, 3.8), yaw 70, S 0.9
               6 "Pillar"   mesh 2, T(2.0, 1.5, -1.0), S(0.6, 3.0, 0.6)
               7 "Placard"  mesh 3, T(-3.0, 1.5, -5.9) (faces +z)

The demo's golden camera (examples/01_scene) stands at (-3, 1.7, 4.5)
looking down -z: the placard sits dead center on the north wall, the
pillars frame the mid-ground, crates scatter the floor, and the sky
shows above the 3 m wall line — the structural gates of
tools/verify_scene_golden.py assume this pose.
  materials(5): FloorMat  (0.42,0.44,0.48) r0.9 · WallMat (0.78,0.74,0.68)
               r0.85 · CrateMat (0.55,0.36,0.20) r0.8 · PillarMat
               (0.62,0.62,0.64) r0.6 · PlacardMat white r0.7 +
               baseColorTexture -> texture 0 -> image 0 (room_tex.png)

  The crate/pillar nodes carry yaw rotations and (non-uniform) scales:
  the demo decomposes the composed node matrices back into scene
  Transforms (pos/quat/scale), so the fixture exercises that path.

Container form: room.gltf + room.bin + room_tex.png (EXTERNAL buffer
and image — the demo resolves the image URI relative to the .gltf, and
the shim's embedded-image path has no byte-extraction API). boxy.gltf
already covers the embedded forms (test/native/test_gltf.c).

room_tex.png: 64x64 RGBA, 8x8 cells of 8 px, two warm colors — the
checker the placard samples (and the golden screenshot's texture gate).

Usage:
  python3 tools/gen_room_fixture.py
"""

import json
import math
import os
import struct
import sys
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, os.pardir, "test", "fixtures", "gltf")

# --- minimal PNG writer (same pattern as gen_fixtures.py) -------------------

def _chunk(tag: bytes, data: bytes) -> bytes:
    return (struct.pack(">I", len(data)) + tag + data
            + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF))


def write_png(path: str, w: int, h: int, pixels: bytes) -> None:
    assert len(pixels) == w * h * 4
    raw = b"".join(b"\x00" + pixels[y * w * 4:(y + 1) * w * 4]
                   for y in range(h))
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)
    with open(path, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n"
                + _chunk(b"IHDR", ihdr)
                + _chunk(b"IDAT", zlib.compress(raw, 9))
                + _chunk(b"IEND", b""))


def checker_png(w: int = 64, h: int = 64, cell: int = 8):
    """8x8-cell checker, two warm colors (the placard's texture)."""
    ca = (232, 180, 84, 255)   # warm sandstone
    cb = (92, 62, 44, 255)     # dark umber
    px = bytearray()
    for y in range(h):
        for x in range(w):
            px += bytes(ca if ((x // cell) + (y // cell)) % 2 == 0 else cb)
    return bytes(px)


# --- geometry -----------------------------------------------------------------

def quad(cx, cy, cz, u, v, n, su, sv):
    """One centered quad: center + half-axes u,v (vec3) + normal.
    Returns (verts, uv) — 4 verts, UVs (0,0)(1,0)(1,1)(0,1)."""
    vs = []
    for a, b in ((-1, -1), (1, -1), (1, 1), (-1, 1)):
        vs.append([cx + u[0] * a * su + v[0] * b * sv,
                   cy + u[1] * a * su + v[1] * b * sv,
                   cz + u[2] * a * su + v[2] * b * sv])
    uv = [(0, 0), (1, 0), (1, 1), (0, 1)]
    return vs, uv


def cube_mesh():
    """Unit cube centered at origin: 24 verts (per-face normals), 36 idx."""
    verts, uvs, idx, norms = [], [], [], []
    faces = [
        ((0.5, 0, 0), (0, 0, 1), (0, 1, 0), (1, 0, 0)),    # +x
        ((-0.5, 0, 0), (0, 0, -1), (0, 1, 0), (1, 0, 0)),  # -x
        ((0, 0.5, 0), (1, 0, 0), (0, 0, 1), (0, 1, 0)),    # +y
        ((0, -0.5, 0), (1, 0, 0), (0, 0, -1), (0, 1, 0)),  # -y
        ((0, 0, 0.5), (1, 0, 0), (0, 1, 0), (0, 0, 1)),    # +z
        ((0, 0, -0.5), (-1, 0, 0), (0, 1, 0), (0, 0, -1)), # -z
    ]
    for c, u, v, n in faces:
        base = len(verts)
        for a, b in ((-1, -1), (1, -1), (1, 1), (-1, 1)):
            verts.append([c[0] + u[0] * a * 0.5 + v[0] * b * 0.5,
                          c[1] + u[1] * a * 0.5 + v[1] * b * 0.5,
                          c[2] + u[2] * a * 0.5 + v[2] * b * 0.5])
            uvs.append(((a + 1) / 2, (b + 1) / 2))
            norms.append(list(n))
        idx += [base, base + 1, base + 2, base, base + 2, base + 3]
    return verts, uvs, idx, norms


def walls_mesh():
    """Four inward-facing wall quads, 0..3 m tall, room half-size 6."""
    H = 6.0  # half extent
    quads = [
        ((0, 1.5, -H), (1, 0, 0), (0, 1, 0), (0, 0, 1)),  # N, faces +z
        ((0, 1.5, H), (1, 0, 0), (0, 1, 0), (0, 0, -1)),  # S, faces -z
        ((H, 1.5, 0), (0, 0, 1), (0, 1, 0), (-1, 0, 0)),  # E, faces -x
        ((-H, 1.5, 0), (0, 0, 1), (0, 1, 0), (1, 0, 0)),  # W, faces +x
    ]
    verts, uvs, idx, norms = [], [], [], []
    for c, u, v, n in quads:
        base = len(verts)
        vs, uvs_q = quad(c[0], c[1], c[2], u, v, n, H, 1.5)
        verts += vs
        uvs += uvs_q
        norms += [n] * 4
        idx += [base, base + 1, base + 2, base, base + 2, base + 3]
    return verts, uvs, idx, norms


def floor_mesh():
    H = 6.0
    vs, uv = quad(0, 0, 0, (1, 0, 0), (0, 0, 1), (0, 1, 0), H, H)
    return vs, uv, [0, 1, 2, 0, 2, 3], [(0, 1, 0)] * 4


def placard_mesh():
    vs, uv = quad(0, 0, 0, (1, 0, 0), (0, 1, 0), (0, 0, 1), 0.8, 0.5)
    return vs, uv, [0, 1, 2, 0, 2, 3], [(0, 0, 1)] * 4


# --- binary buffer layout (computed; one accessor per view) -------------------

def f32(xs):
    return b"".join(struct.pack("<f", x) for x in xs)


def u16s(xs):
    return b"".join(struct.pack("<H", x) for x in xs)


def align(n: int, a: int) -> int:
    return (n + a - 1) // a * a


MESHES = [
    ("FloorMesh", floor_mesh()),
    ("WallMesh", walls_mesh()),
    ("CrateMesh", cube_mesh()),
    ("PlacardMesh", placard_mesh()),
]


def build_segments():
    """One (name, data, target) segment per accessor, in mesh order."""
    segs = []
    for name, (verts, uvs, idx, norms) in MESHES:
        pos = [c for v in verts for c in v]
        nrm = [c for n in norms for c in n]
        uv = [c for t in uvs for c in t]
        segs.append((f"pos{name}", f32(pos), 34962))
        segs.append((f"nrm{name}", f32(nrm), 34962))
        segs.append((f"uv{name}", f32(uv), 34962))
        segs.append((f"idx{name}", u16s(idx), 34963))
    return segs


def build_bin(segs):
    buf = bytearray()
    layout = []
    for name, data, target in segs:
        off = align(len(buf), 2 if target == 34963 else 4)
        while len(buf) < off:
            buf.append(0)
        buf.extend(data)
        layout.append((off, len(data), target))
    return bytes(buf), layout


def pos_min_max(verts):
    xs = [v[0] for v in verts]
    ys = [v[1] for v in verts]
    zs = [v[2] for v in verts]
    return ([min(xs), min(ys), min(zs)], [max(xs), max(ys), max(zs)])


# --- the JSON document ---------------------------------------------------------

def yaw_quat(deg):
    h = math.radians(deg) / 2
    return [0.0, math.sin(h), 0.0, math.cos(h)]


def build_json(bin_len: int, layout):
    nodes = [
        {"name": "Room", "children": [1, 2, 3, 4, 5, 6, 7]},
        {"name": "Floor", "mesh": 0},
        {"name": "Walls", "mesh": 1},
        {"name": "Crate1", "mesh": 2,
         "translation": [-2.5, 0.6, -2.0], "rotation": yaw_quat(-20)},
        {"name": "Crate2", "mesh": 2,
         "translation": [2.8, 0.65, -3.5], "rotation": yaw_quat(35),
         "scale": [1.3, 1.3, 1.3]},
        {"name": "Crate3", "mesh": 2,
         "translation": [0.5, 0.45, 3.8], "rotation": yaw_quat(70),
         "scale": [0.9, 0.9, 0.9]},
        {"name": "Pillar", "mesh": 2,
         "translation": [2.0, 1.5, -1.0], "scale": [0.6, 3.0, 0.6]},
        {"name": "Placard", "mesh": 3, "translation": [-3.0, 1.5, -5.9]},
    ]
    meshes = []
    acc = []
    view = 0
    # Mesh i draws with material [0,1,2,4][i] — the placard (mesh 3) is
    # the textured one (material 4); the shell meshes map 1:1.
    mesh_material = [0, 1, 2, 4]
    for mi, (name, (verts, uvs, idx, norms)) in enumerate(MESHES):
        meshes.append({"name": name, "primitives": [{
            "attributes": {"POSITION": len(acc), "NORMAL": len(acc) + 1,
                           "TEXCOORD_0": len(acc) + 2},
            "indices": len(acc) + 3, "material": mesh_material[mi],
            "mode": 4}]})
        mn, mx = pos_min_max(verts)
        acc.append({"bufferView": view, "byteOffset": 0,
                    "componentType": 5126, "count": len(verts),
                    "type": "VEC3", "min": mn, "max": mx})
        acc.append({"bufferView": view + 1, "byteOffset": 0,
                    "componentType": 5126, "count": len(verts),
                    "type": "VEC3"})
        acc.append({"bufferView": view + 2, "byteOffset": 0,
                    "componentType": 5126, "count": len(uvs),
                    "type": "VEC2"})
        acc.append({"bufferView": view + 3, "byteOffset": 0,
                    "componentType": 5123, "count": len(idx),
                    "type": "SCALAR"})
        view += 4
    materials = [
        {"name": "FloorMat", "pbrMetallicRoughness": {
            "baseColorFactor": [0.42, 0.44, 0.48, 1.0],
            "metallicFactor": 0.0, "roughnessFactor": 0.9}},
        {"name": "WallMat", "pbrMetallicRoughness": {
            "baseColorFactor": [0.78, 0.74, 0.68, 1.0],
            "metallicFactor": 0.0, "roughnessFactor": 0.85}},
        {"name": "CrateMat", "pbrMetallicRoughness": {
            "baseColorFactor": [0.55, 0.36, 0.20, 1.0],
            "metallicFactor": 0.0, "roughnessFactor": 0.8}},
        {"name": "PillarMat", "pbrMetallicRoughness": {
            "baseColorFactor": [0.62, 0.62, 0.64, 1.0],
            "metallicFactor": 0.0, "roughnessFactor": 0.6}},
        {"name": "PlacardMat", "pbrMetallicRoughness": {
            "baseColorFactor": [1.0, 1.0, 1.0, 1.0],
            "metallicFactor": 0.0, "roughnessFactor": 0.7,
            "baseColorTexture": {"index": 0}}},
    ]
    buffer_views = []
    for i, (off, length, target) in enumerate(layout):
        bv = {"buffer": 0, "byteOffset": off, "byteLength": length}
        if target is not None:
            bv["target"] = target
        buffer_views.append(bv)
    return {
        "asset": {"version": "2.0", "generator": "goose-game gen_room_fixture"},
        "scene": 0,
        "scenes": [{"name": "RoomScene", "nodes": [0]}],
        "nodes": nodes,
        "meshes": meshes,
        "materials": materials,
        "textures": [{"sampler": 0, "source": 0}],
        "samplers": [{"magFilter": 9729, "minFilter": 9987,
                      "wrapS": 10497, "wrapT": 10497}],
        "images": [{"uri": "room_tex.png", "mimeType": "image/png"}],
        "accessors": acc,
        "bufferViews": buffer_views,
        "buffers": [{"uri": "room.bin", "byteLength": bin_len}],
    }


def self_check(doc: dict, bin_len: int) -> None:
    """cgltf_validate's bounds classes, pre-flight: every bufferView
    inside the buffer, every accessor inside its view."""
    comp = {5126: 4, 5123: 2}
    ncomp = {"SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4, "MAT4": 16}
    for i, bv in enumerate(doc["bufferViews"]):
        assert bv["byteOffset"] + bv["byteLength"] <= bin_len, \
            f"bufferView {i} extends past the buffer"
    for i, acc in enumerate(doc["accessors"]):
        need = comp[acc["componentType"]] * ncomp[acc["type"]] * acc["count"]
        bv = doc["bufferViews"][acc["bufferView"]]
        assert acc["byteOffset"] + need <= bv["byteLength"], \
            f"accessor {i} does not fit its bufferView"


def main() -> int:
    tex = checker_png()
    write_png(os.path.join(OUT, "room_tex.png"), 64, 64, tex)
    segs = build_segments()
    bin_bytes, layout = build_bin(segs)
    with open(os.path.join(OUT, "room.bin"), "wb") as f:
        f.write(bin_bytes)
    doc = build_json(len(bin_bytes), layout)
    self_check(doc, len(bin_bytes))
    text = json.dumps(doc, indent=2) + "\n"
    with open(os.path.join(OUT, "room.gltf"), "w") as f:
        f.write(text)
    print(f"room_tex.png  {len(tex)} px bytes")
    print(f"room.bin      {len(bin_bytes)} bytes ({len(layout)} views)")
    print(f"room.gltf     {len(text)} bytes")
    return 0


if __name__ == "__main__":
    sys.exit(main())