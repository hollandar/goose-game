#!/usr/bin/env python3
"""gen_reflection.py — reflection JSON -> Goose binding tables (M0-T9).

Reads the merged reflection document written by tools/build_shaders.py
(shaders/reflection.json) and emits render_bindings.goose: the
reflection-driven binding tables (DESIGN.md §8.2) that Goose code uses to
fill uniform data and to size the C-side descriptor buffers. Runtime never
parses Slang sources; this table + the SPIR-V in shaders/spv/ are the
complete shader interface.

The output is committed; CI's drift gate (build_shaders.py --check)
regenerates it and diffs. Generation is deterministic: passes/variants in
document order (build_shaders sorts them), constants sorted within each
block, no timestamps.

Usage:
  python3 tools/gen_reflection.py --reflection shaders/reflection.json \
      --out render_bindings.goose
"""

import argparse
import json
import os
import sys

# slangc scalar type -> Goose type name (for comments; layout constants
# carry offsets/sizes, which is what code actually consumes).
SCALAR_TYPES = {
    "float32": "f32", "float64": "f64",
    "int32": "i32", "uint32": "u32",
    "int64": "i64", "uint64": "u64",
    "int16": "i16", "uint16": "u16",
    "int8": "i8", "uint8": "u8",
    "bool32": "bool",
}


def fail(msg):
    print(f"gen_reflection: {msg}", file=sys.stderr)
    sys.exit(1)


def ident(name):
    """Parameter/field name -> UPPER_SNAKE constant fragment."""
    out = []
    for ch in name:
        if ch.isalnum():
            out.append(ch.upper())
        else:
            out.append("_")
    return "".join(out).strip("_")


def type_desc(t):
    """Human-readable type description for comments."""
    kind = t.get("kind")
    if kind == "scalar":
        return SCALAR_TYPES.get(t.get("scalarType"), t.get("scalarType", "?"))
    if kind == "vector":
        base = type_desc(t.get("elementType", {}))
        return f"{base} x{t.get('elementCount', '?')}"
    if kind == "matrix":
        return f"matrix {t.get('rowCount', '?')}x{t.get('columnCount', '?')}"
    if kind == "struct":
        return f"struct {t.get('name', '?')}"
    return kind or "?"


def cb_uniform_size(ptype, name):
    """Uniform-block payload size (bytes) from a constantBuffer type's
    struct elementType (the parameter's own sizes count descriptor
    slots, not bytes)."""
    elem = ptype.get("elementType", {})
    if elem.get("kind") != "struct":
        fail(f"parameter {name!r}: constant buffer of non-struct type "
             f"{elem.get('kind')!r} (extend gen_reflection.py)")
    sizes = elem.get("sizes", [])
    size = next((s.get("value") for s in sizes if s.get("kind") == "uniform"),
                None)
    if size is None:
        fail(f"parameter {name!r}: no uniform size in reflection")
    return elem, size


def struct_payload_size(struct_type, name):
    """Payload size (bytes) of a struct type's reflected sizes list —
    the std430 total of a storage buffer's block (M2-T1: the slangc
    reflection reports it under sizes[0].kind == "uniform" for
    structured buffers too)."""
    sizes = struct_type.get("sizes", [])
    size = next((s.get("value") for s in sizes if s.get("kind") == "uniform"),
                None)
    if size is None:
        fail(f"parameter {name!r}: no payload size in reflection")
    return size


def emit_fields(out, prefix, elem, name):
    """The per-field offset/size table shared by constant buffers and
    storage buffers (slangc reports both field layouts the same way —
    binding.kind "uniform"). Array fields also carry elementStride, which
    the Goose-side packers need (light records at a fixed stride)."""
    for field in elem.get("fields", []):
        fb = field.get("binding", {})
        if fb.get("kind") != "uniform":
            fail(f"field {field.get('name')!r} of {name!r}: unsupported "
                 f"binding kind {fb.get('kind')!r}")
        fname = field["name"]
        offset = fb.get("offset")
        fsize = fb.get("size")
        ftype = type_desc(field.get("type", {}))
        out.append(f"// Field {fname!r}: offset {offset}, size {fsize}, "
                   f"{ftype}.")
        out.append(f"const {prefix}_{ident(name)}_{ident(fname)}_OFFSET: i64 "
                   f"= {offset};")
        out.append(f"const {prefix}_{ident(name)}_{ident(fname)}_SIZE: i64 "
                   f"= {fsize};")
        stride = fb.get("elementStride")
        if stride:
            out.append(f"const {prefix}_{ident(name)}_{ident(fname)}_STRIDE: "
                       f"i64 = {stride};")
        out.append("")


def emit_parameter(out, prefix, param):
    """Emit constants for one reflected parameter.

    Constant buffers get the full std140 field tables (M0-T9); push
    constants, sampled textures and samplers (M1-T7 mesh_pbr) get their
    binding index + payload size — the C-side pipeline takes the same
    layout from render.goose, so the tables are the whole interface."""
    name = param["name"]
    binding = param.get("binding", {})
    kind = binding.get("kind")
    ptype = param.get("type", {})
    tkind = ptype.get("kind")

    if kind == "pushConstantBuffer":
        # No descriptor slots: the payload size comes from the CB struct
        # (like constant buffers); the binding index is slang's push index.
        _, size = cb_uniform_size(ptype, name)
        pidx = binding.get("index", 0)
        out.append(f"// Push constant {name!r} — {size} bytes, all stages "
                   f"(push index {pidx}).")
        out.append(f"const {prefix}_{ident(name)}_PUSH_BINDING: i32 = {pidx};")
        out.append(f"const {prefix}_{ident(name)}_PUSH_SIZE: i64 = {size};")
        out.append("")
        return

    if kind != "descriptorTableSlot":
        fail(f"parameter {name!r}: unsupported binding kind {kind!r} "
             "(extend gen_reflection.py)")

    slot = binding.get("space", 0)
    bnum = binding.get("index", 0)

    if tkind == "resource":
        if ptype.get("baseShape") == "structuredBuffer":
            # Storage buffer (M2-T1's light list): binding index + payload
            # size (the std430 block) + the field offset/stride table —
            # the Goose-side packers fill the block from these.
            elem = ptype.get("resultType", {})
            if elem.get("kind") != "struct":
                fail(f"parameter {name!r}: storage buffer of non-struct type "
                     f"{elem.get('kind')!r} (extend gen_reflection.py)")
            size = struct_payload_size(elem, name)
            out.append(f"// Storage buffer {name!r} — descriptor set {slot}, "
                       f"binding {bnum}, {size} bytes (std430-padded).")
            out.append(f"const {prefix}_{ident(name)}_SET: i32 = {slot};")
            out.append(f"const {prefix}_{ident(name)}_BINDING: i32 = {bnum};")
            out.append(f"const {prefix}_{ident(name)}_SIZE: i64 = {size};")
            out.append("")
            emit_fields(out, prefix, elem, name)
            return
        # Sampled texture (M1-T7): the binding index is the whole Goose-
        # side interface — the C pipeline creates the descriptor layout,
        # draws pass texture handles.
        shape = ptype.get("baseShape", "?")
        out.append(f"// Texture {name!r} ({shape}) — descriptor set {slot}, "
                   f"binding {bnum}.")
        out.append(f"const {prefix}_{ident(name)}_SET: i32 = {slot};")
        out.append(f"const {prefix}_{ident(name)}_BINDING: i32 = {bnum};")
        out.append("")
        return

    if tkind == "samplerState":
        out.append(f"// Sampler {name!r} — descriptor set {slot}, "
                   f"binding {bnum}.")
        out.append(f"const {prefix}_{ident(name)}_SET: i32 = {slot};")
        out.append(f"const {prefix}_{ident(name)}_BINDING: i32 = {bnum};")
        out.append("")
        return

    if tkind != "constantBuffer":
        fail(f"parameter {name!r}: unsupported type kind {tkind!r} "
             "(extend gen_reflection.py)")

    elem, size = cb_uniform_size(ptype, name)

    # slangc binding: space = descriptor set, index = binding within it.
    # Block-level constants carry the parameter name (PASS_VARIANT_PARAM_
    # UNIFORMS_*, ADR-05's naming scheme): a pass may have several
    # constant buffers (mesh_pbr: material + frame) and the bare
    # UNIFORMS_* name would collide.
    out.append(f"// Uniform block {name!r} — descriptor set {slot}, "
               f"binding {bnum}, {size} bytes (std140-padded).")
    out.append(f"const {prefix}_{ident(name)}_UNIFORMS_SET: i32 = {slot};")
    out.append(f"const {prefix}_{ident(name)}_UNIFORMS_BINDING: i32 = {bnum};")
    out.append(f"const {prefix}_{ident(name)}_UNIFORMS_SIZE: i64 = {size};")
    out.append("")

    emit_fields(out, prefix, elem, name)


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--reflection", required=True,
                    help="merged reflection JSON (build_shaders.py output)")
    ap.add_argument("--out", required=True, help="Goose module to write")
    args = ap.parse_args()

    try:
        with open(args.reflection, encoding="utf-8") as f:
            doc = json.load(f)
    except (OSError, ValueError) as e:
        fail(f"cannot read {args.reflection}: {e}")

    out = []
    out.append("// render_bindings.goose — GENERATED by tools/gen_reflection.py")
    out.append("// from shaders/reflection.json. Do not edit; regenerate with")
    out.append("//   python3 tools/build_shaders.py")
    out.append("// (CI drift gate: build_shaders.py --check diffs this file.)")
    out.append("//")
    out.append("// Reflection-driven binding tables (DESIGN.md §8.2): uniform-")
    out.append("// block layouts (std140 offsets/sizes from slangc reflection)")
    out.append("// that Goose code uses to fill uniform data and to size the")
    out.append("// C-side descriptor buffers. Runtime never parses Slang")
    out.append("// sources; this table + the SPIR-V in shaders/spv/ are the")
    out.append("// complete shader interface.")
    out.append(f"// Generated from slangc {doc.get('slangc', '?')}.")
    out.append("namespace render_bindings;")
    out.append("")

    passes = doc.get("passes", {})
    if not passes:
        fail("reflection document has no passes")
    for pass_name, passdef in passes.items():
        prefix_pass = ident(pass_name)
        # Normalize path separators so output is identical on every
        # platform even if an older reflection.json carried backslashes.
        src = str(passdef.get("source", "?")).replace("\\", "/")
        out.append(f"// === pass: {pass_name} ({src}) " + "=" * 20)
        out.append("")
        for variant, vdef in passdef.get("variants", {}).items():
            stages = vdef.get("stages", {})
            prefix = f"{prefix_pass}_{ident(variant)}"
            if stages:
                stage_list = ", ".join(f"{s}={e}" for s, e in stages.items())
                out.append(f"// variant {variant!r}: stages {stage_list}.")
            else:
                # Reflection-only pass (M1-T6 material block): no entry
                # points, no SPIR-V — the parameter layout is the product.
                out.append(f"// variant {variant!r}: reflection-only "
                           "(no stages, no SPIR-V).")
            for stage, entry in stages.items():
                out.append(f"const {prefix}_{stage.upper()}_ENTRY: u8[:] "
                           f"= \"{entry}\";")
            out.append("")
            refl = vdef.get("reflection", {})
            params = refl.get("parameters", [])
            if not params:
                out.append(f"// (no reflected parameters in variant "
                           f"{variant!r})")
                out.append("")
            for param in params:
                emit_parameter(out, prefix, param)

    text = "\n".join(out).rstrip("\n") + "\n"
    tmp = args.out + ".tmp"
    # Explicit UTF-8 + LF: the template contains non-ASCII characters
    # (em dashes, section sign) and the committed file is LF — the
    # locale default (cp1252 + CRLF on Windows) would corrupt both.
    with open(tmp, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)
    os.replace(tmp, args.out)
    print(f"gen_reflection: wrote {args.out} "
          f"({len(passes)} pass(es), {os.path.getsize(args.out)} bytes)")


if __name__ == "__main__":
    main()