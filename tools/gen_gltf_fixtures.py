#!/usr/bin/env python3
"""Regenerate the M1-T3 glTF fixtures in test/fixtures/gltf/.

The fixtures are COMMITTED (deterministic ground truth, no build-time
deps); this script documents exactly how they were made and regenerates
them byte-identically (pure stdlib: json + struct + zlib).

Contents — one scene, identical in boxy.glb (embedded buffer) and
boxy.gltf + boxy.bin (external buffer), so both container paths test the
same ground truth (test/native/test_gltf.c asserts it):

  nodes (3):   0 "Root"     T(1,2,3), children [1,2]
               1 "TriNode"  mesh 0
               2 "QuadNode" mesh 1, skin 0, S(2,2,2)
  meshes (2):  "TriMesh"   1 prim: POSITION(3) NORMAL(3) TEXCOORD_0(3),
                            u16 indices [0,1,2], material "Red"
               "QuadMesh"  1 prim: POSITION(4) TEXCOORD_0(4),
                            u16 indices [0,1,2,2,3,0], material "BlueTex"
  materials(2): "Red"     base (1,0,0,1), metallic 0, roughness 0.5
                "BlueTex" base (1,1,1,1), metallic 0, roughness 1.0,
                          baseColorTexture -> texture 0 -> image 0
  image (1):   glb: embedded bufferView (blue.png bytes), uri null
               gltf: uri "blue.png"
  skins (1):   "Skin", joints [1,2], identity inverse bind matrices
  anims (1):   "Anim": chan0 node1 translation, times [0,1,2],
                       values (0,0,0)(1,0,0)(2,0,0)
                       chan1 node2 rotation, times [0,1],
                       values (0,0,0,1)(0,0.8660254,0,0.5)

corrupt/ holds 10 mutated files (byte surgery on boxy.glb for the
container-level ones, JSON regeneration for the semantic ones). Every
one must make eng_gltf_load return 0 with an error set — never crash
(the ASan ctest leg is the regression gate; see ADR-03).
"""
import json
import os
import struct
import sys
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, os.pardir, "test", "fixtures", "gltf")
CORRUPT = os.path.join(OUT, "corrupt")

# --- minimal PNG writer (same pattern as tools/gen_fixtures.py) -------------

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


# --- binary buffer layout (computed; one accessor per view) -------------------

def f32(xs):
    return b"".join(struct.pack("<f", x) for x in xs)


def u16s(xs):
    return b"".join(struct.pack("<H", x) for x in xs)


IDENT4 = f32([1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1])

SQRT_HALF = 0.8660254037844386  # sin(60 deg); quaternion (0, s, 0, 0.5)

# target: 34962 ARRAY_BUFFER (attributes), 34963 ELEMENT_ARRAY_BUFFER
# (indices), None = no target (IBM / animation data).
SEGMENTS = [
    ("positionTri",  f32([0, 0, 0, 1, 0, 0, 0, 1, 0]),          34962),
    ("normalTri",    f32([0, 0, 1] * 3),                        34962),
    ("uvTri",        f32([0, 0, 1, 0, 0, 1]),                   34962),
    ("indexTri",     u16s([0, 1, 2]),                           34963),
    ("positionQuad", f32([0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0]), 34962),
    ("uvQuad",       f32([0, 0, 2, 0, 2, 2, 0, 2]),             34962),
    ("indexQuad",    u16s([0, 1, 2, 2, 3, 0]),                  34963),
    ("ibm",          IDENT4 * 2,                                None),
    ("times0",       f32([0, 1, 2]),                            None),
    ("values0",      f32([0, 0, 0, 1, 0, 0, 2, 0, 0]),          None),
    ("times1",       f32([0, 1]),                               None),
    ("values1",      f32([0, 0, 0, 1, 0, SQRT_HALF, 0, 0.5]),   None),
]


def align(n: int, a: int) -> int:
    return (n + a - 1) // a * a


def build_bin(blue_png: bytes):
    """Lay the buffer out: each segment aligned to its component size
    (4 for f32 views, 2 for the u16 index views), then the embedded
    image view. Returns (bytes, layout, image_off, image_len) where
    layout is a parallel list of (offset, length, target)."""
    buf = bytearray()
    layout = []
    for name, data, target in SEGMENTS:
        align_to = 2 if target == 34963 else 4
        off = align(len(buf), align_to)
        while len(buf) < off:
            buf.append(0)
        buf.extend(data)
        layout.append((off, len(data), target))
    image_off = align(len(buf), 4)
    while len(buf) < image_off:
        buf.append(0)
    buf.extend(blue_png)
    while len(buf) % 4:
        buf.append(0)
    return bytes(buf), layout, image_off, len(blue_png)


# --- the JSON document --------------------------------------------------------

def build_json(external: bool, bin_len: int, layout, image_off: int,
               image_len: int, mutate=None) -> dict:
    """mutate: optional fn(doc) for the semantic corrupt fixtures."""
    buffers = ({"uri": "boxy.bin", "byteLength": bin_len} if external
               else {"byteLength": bin_len})
    image = ({"uri": "blue.png", "mimeType": "image/png"} if external
             else {"bufferView": len(layout), "mimeType": "image/png"})
    doc = {
        "asset": {"version": "2.0", "generator": "goose-game gen_gltf_fixtures"},
        "scene": 0,
        "scenes": [{"name": "Scene", "nodes": [0]}],
        "nodes": [
            {"name": "Root", "translation": [1.0, 2.0, 3.0], "children": [1, 2]},
            {"name": "TriNode", "mesh": 0},
            {"name": "QuadNode", "mesh": 1, "skin": 0,
             "scale": [2.0, 2.0, 2.0]},
        ],
        "meshes": [
            {"name": "TriMesh", "primitives": [{
                "attributes": {"POSITION": 0, "NORMAL": 1, "TEXCOORD_0": 2},
                "indices": 3, "material": 0, "mode": 4}]},
            {"name": "QuadMesh", "primitives": [{
                "attributes": {"POSITION": 4, "TEXCOORD_0": 5},
                "indices": 6, "material": 1, "mode": 4}]},
        ],
        "materials": [
            {"name": "Red", "pbrMetallicRoughness": {
                "baseColorFactor": [1.0, 0.0, 0.0, 1.0],
                "metallicFactor": 0.0, "roughnessFactor": 0.5}},
            {"name": "BlueTex", "pbrMetallicRoughness": {
                "baseColorFactor": [1.0, 1.0, 1.0, 1.0],
                "metallicFactor": 0.0, "roughnessFactor": 1.0,
                "baseColorTexture": {"index": 0}}},
        ],
        "textures": [{"sampler": 0, "source": 0}],
        "samplers": [{"magFilter": 9729, "minFilter": 9729,
                      "wrapS": 10497, "wrapT": 10497}],
        "images": [image],
        "skins": [{"name": "Skin", "joints": [1, 2],
                   "inverseBindMatrices": 7, "skeleton": 1}],
        "animations": [{
            "name": "Anim",
            "samplers": [
                {"input": 8, "output": 9, "interpolation": "LINEAR"},
                {"input": 10, "output": 11, "interpolation": "LINEAR"}],
            "channels": [
                {"sampler": 0, "target": {"node": 1, "path": "translation"}},
                {"sampler": 1, "target": {"node": 2, "path": "rotation"}}],
        }],
        "accessors": [
            {"bufferView": 0, "byteOffset": 0, "componentType": 5126,
             "count": 3, "type": "VEC3"},
            {"bufferView": 1, "byteOffset": 0, "componentType": 5126,
             "count": 3, "type": "VEC3"},
            {"bufferView": 2, "byteOffset": 0, "componentType": 5126,
             "count": 3, "type": "VEC2"},
            {"bufferView": 3, "byteOffset": 0, "componentType": 5123,
             "count": 3, "type": "SCALAR"},
            {"bufferView": 4, "byteOffset": 0, "componentType": 5126,
             "count": 4, "type": "VEC3"},
            {"bufferView": 5, "byteOffset": 0, "componentType": 5126,
             "count": 4, "type": "VEC2"},
            {"bufferView": 6, "byteOffset": 0, "componentType": 5123,
             "count": 6, "type": "SCALAR"},
            {"bufferView": 7, "byteOffset": 0, "componentType": 5126,
             "count": 2, "type": "MAT4"},
            {"bufferView": 8, "byteOffset": 0, "componentType": 5126,
             "count": 3, "type": "SCALAR"},
            {"bufferView": 9, "byteOffset": 0, "componentType": 5126,
             "count": 3, "type": "VEC3"},
            {"bufferView": 10, "byteOffset": 0, "componentType": 5126,
             "count": 2, "type": "SCALAR"},
            {"bufferView": 11, "byteOffset": 0, "componentType": 5126,
             "count": 2, "type": "VEC4"},
        ],
        "bufferViews": [],
        "buffers": [buffers],
    }
    for off, ln, target in layout:
        bv = {"buffer": 0, "byteOffset": off, "byteLength": ln}
        if target is not None:
            bv["target"] = target
        doc["bufferViews"].append(bv)
    # The embedded image view (glb only): appended last, index len(layout).
    doc["bufferViews"].append({"buffer": 0, "byteOffset": image_off,
                               "byteLength": image_len})
    if mutate:
        mutate(doc)
    return doc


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


def main() -> int:
    os.makedirs(CORRUPT, exist_ok=True)

    # blue.png: 4x4 solid blue (the image both containers reference).
    blue = bytes((0, 0, 255, 255) * 16)
    write_png(os.path.join(OUT, "blue.png"), 4, 4, blue)

    # The binary buffer (with the embedded image view resolved).
    bin_bytes, layout, image_off, image_len = build_bin(blue)
    bin_len = len(bin_bytes)

    # --- clean fixtures -------------------------------------------------------
    doc_glb = build_json(False, bin_len, layout, image_off, image_len)
    glb = build_glb(dumps(doc_glb), bin_bytes)
    with open(os.path.join(OUT, "boxy.glb"), "wb") as f:
        f.write(glb)

    doc_gltf = build_json(True, bin_len, layout, image_off, image_len)
    with open(os.path.join(OUT, "boxy.gltf"), "wb") as f:
        f.write(dumps(doc_gltf))
    with open(os.path.join(OUT, "boxy.bin"), "wb") as f:
        f.write(bin_bytes)

    # --- corrupt fixtures (10) -------------------------------------------------
    def corrupt(name, data):
        with open(os.path.join(CORRUPT, name), "wb") as f:
            f.write(data)

    corrupt("corrupt_empty.glb", b"")
    corrupt("corrupt_truncated.glb", glb[:20])

    m = bytearray(glb)
    m[3] ^= 0x20                      # "glTF" -> "gltf"
    corrupt("corrupt_magic.glb", bytes(m))

    m = bytearray(glb)
    struct.pack_into("<I", m, 4, 3)   # GLB version 3
    corrupt("corrupt_version.glb", bytes(m))

    m = bytearray(glb)
    struct.pack_into("<I", m, 12, struct.unpack_from("<I", m, 12)[0] + 4096)
    corrupt("corrupt_jsonlen.glb", bytes(m))   # JSON chunk past EOF

    m = bytearray(glb)
    json_len = struct.unpack_from("<I", m, 12)[0]
    bin_len_field = 12 + 8 + json_len + 4
    struct.pack_into("<I", m, bin_len_field,
                     struct.unpack_from("<I", m, bin_len_field)[0] + 4096)
    corrupt("corrupt_chunklen.glb", bytes(m))  # BIN chunk past EOF

    m = bytearray(glb)
    m[20 + 100] = 0x00                # NUL inside the JSON text
    corrupt("corrupt_jsonbyte.glb", bytes(m))

    def mut_comp99(doc):
        doc["accessors"][0]["componentType"] = 99

    corrupt("corrupt_comp99.glb",
            build_glb(dumps(build_json(False, bin_len, layout, image_off, image_len, mut_comp99)),
                      bin_bytes))

    def mut_sparse(doc):
        # The CVE-2026-32845 class: a sparse count whose validation
        # arithmetic overflows. eng_gltf's pre-check rejects it before
        # cgltf_validate ever sees it (ADR-03).
        doc["accessors"][0]["sparse"] = {
            "count": 1 << 62,
            "indices": {"bufferView": 3, "byteOffset": 0,
                        "componentType": 5123},
            "values": {"bufferView": 0, "byteOffset": 0},
        }

    corrupt("corrupt_sparse.glb",
            build_glb(dumps(build_json(False, bin_len, layout, image_off, image_len, mut_sparse)),
                      bin_bytes))

    def mut_bvoob(doc):
        # cgltf does NOT bounds-check bufferView offsets against the
        # buffer (cgltf_buffer_view_data would hand back an OOB pointer);
        # eng_gltf's pre-check rejects it (ADR-03).
        doc["bufferViews"][0]["byteOffset"] = 1 << 30

    corrupt("corrupt_bvoob.glb",
            build_glb(dumps(build_json(False, bin_len, layout, image_off, image_len, mut_bvoob)),
                      bin_bytes))

    print("fixtures written to", os.path.normpath(OUT))
    print(f"  boxy.glb {len(glb)} B, boxy.gltf {len(dumps(doc_gltf))} B, "
          f"boxy.bin {bin_len} B")
    return 0


if __name__ == "__main__":
    sys.exit(main())
