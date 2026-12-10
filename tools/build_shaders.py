#!/usr/bin/env python3
"""build_shaders.py — compile Slang passes to SPIR-V + reflection (M0-T9).

Pipeline (DESIGN.md §8.2, ADR-02):
  1. Resolve slangc: tools/slang/bin/slangc, or fetch the pinned release
     into tools/slang/ (gitignored) with sha256 verification.
  2. Compile every pass/variant/stage -> shaders/spv/<pass>__<variant>.<stage>.spv
     (SPIR-V is per-entry-point; the DESIGN's single-file sketch predates
     the per-stage reality of the slangc CLI).
  3. Emit shaders/reflection.json: slangc -reflection-json per variant,
     merged under our own pass/variant structure.
  4. Run tools/gen_reflection.py -> render_bindings.goose (committed).

--check: regenerate everything into a temp dir and diff the generated Goose
module against the committed one (CI drift gate; spv/ + reflection.json are
gitignored build artifacts, DESIGN §8.3, so the Goose module is the
diffable baseline). Determinism: same slangc + same source => byte-identical
Goose module (ADR-02).

Usage:
  python3 tools/build_shaders.py            # build (fetch slangc if needed)
  python3 tools/build_shaders.py --check    # drift gate, no repo writes
  python3 tools/build_shaders.py --slang /path/to/slangc
"""

import argparse
import difflib
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SLANG_DIR = os.path.join(REPO, "tools", "slang")
SLANGC = os.path.join(SLANG_DIR, "bin", "slangc")
SPV_DIR = os.path.join(REPO, "shaders", "spv")
REFLECTION_JSON = os.path.join(REPO, "shaders", "reflection.json")
BINDINGS_GOOSE = os.path.join(REPO, "render_bindings.goose")
GEN_REFLECTION = os.path.join(REPO, "tools", "gen_reflection.py")

# Pinned slangc release (ADR-02): bumping the version is an explicit,
# reviewable change — update the pin, regenerate, commit the new
# render_bindings.goose.
SLANG_VERSION = "2026.23.1"
SLANG_URL = (
    "https://github.com/shader-slang/slang/releases/download/"
    f"v{SLANG_VERSION}/slang-{SLANG_VERSION}-linux-x86_64.tar.gz"
)
SLANG_SHA256 = "2f62c0dec237609f810f9a0cdec8c1ee70e84c272a98d51f351773ff0657fdea"

# Pass manifest (M0-T9). Each pass lists its variants; each variant maps
# stage -> entry point. New passes (M1: mesh_pbr, ...) extend this list.
PASSES = [
    {
        "name": "triangle",
        "source": os.path.join("shaders", "passes", "triangle.slang"),
        "variants": {
            "default": {"vertex": "vertMain", "fragment": "fragMain"},
        },
    },
]


def fail(msg):
    print(f"build_shaders: {msg}", file=sys.stderr)
    sys.exit(1)


def resolve_slangc(cli_path):
    """Return the slangc path, fetching the pinned release if needed."""
    if cli_path:
        if not os.access(cli_path, os.X_OK):
            fail(f"--slang path is not executable: {cli_path}")
        return cli_path
    if os.access(SLANGC, os.X_OK):
        return SLANGC
    fetch_slang()
    if not os.access(SLANGC, os.X_OK):
        fail(f"slangc still missing after fetch: {SLANGC}")
    return SLANGC


def fetch_slang():
    """Download + verify + extract the pinned slangc release (linux-x86_64)."""
    if sys.platform != "linux" or os.uname().machine != "x86_64":
        fail("no pinned slangc for this platform; set --slang or install "
             "slangc manually (see tools/build_shaders.py header)")
    print(f"build_shaders: fetching slangc v{SLANG_VERSION} ...")
    os.makedirs(SLANG_DIR, exist_ok=True)
    tmp = tempfile.mkdtemp(prefix="slang-fetch-")
    try:
        tarball = os.path.join(tmp, "slang.tar.gz")
        urllib.request.urlretrieve(SLANG_URL, tarball)
        h = hashlib.sha256()
        with open(tarball, "rb") as f:
            for chunk in iter(lambda: f.read(1 << 20), b""):
                h.update(chunk)
        if h.hexdigest() != SLANG_SHA256:
            fail(f"slangc tarball sha256 mismatch:\n  expected {SLANG_SHA256}\n"
                 f"  got      {h.hexdigest()}")
        # Extract only what the compiler needs at runtime: bin/slangc,
        # lib/ (slangc finds it via its bin/../lib rpath) and the licenses.
        with tarfile.open(tarball) as tf:
            root = os.path.commonpath([m.name for m in tf.getmembers()])
            keep = []
            for m in tf.getmembers():
                rel = os.path.relpath(m.name, root)
                if rel == "bin/slangc" or rel.startswith("lib/") \
                        or rel in ("LICENSE", "README.md") \
                        or rel.startswith("LICENSES/"):
                    keep.append(m)
            tf.extractall(tmp, members=keep)
        dst = os.path.join(SLANG_DIR, "_new")
        if os.path.exists(dst):
            shutil.rmtree(dst)
        os.makedirs(dst)
        for part in ("bin", "lib", "LICENSE", "README.md", "LICENSES"):
            src = os.path.join(tmp, part)
            if os.path.isdir(src):
                shutil.copytree(src, os.path.join(dst, part))
            elif os.path.isfile(src):
                shutil.copy2(src, os.path.join(dst, part))
        os.chmod(os.path.join(dst, "bin", "slangc"), 0o755)
        # Swap in: old dir out of the way, new one in place.
        old = SLANG_DIR + ".old"
        if os.path.exists(old):
            shutil.rmtree(old)
        os.replace(SLANG_DIR, old)
        os.replace(dst, SLANG_DIR)
        shutil.rmtree(old, ignore_errors=True)
        print(f"build_shaders: slangc v{SLANG_VERSION} installed in tools/slang/")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def slang_version():
    # slangc has no --version flag; the pin (sha256-verified at fetch) is
    # the version that produced the artifacts.
    return f"v{SLANG_VERSION} (pinned)"


def compile_pass(slangc, passdef, spv_dir, refl_dir):
    """Compile one pass's variants to spv_dir; reflection JSONs to refl_dir.

    Returns the pass's entry for the merged reflection document.
    """
    name = passdef["name"]
    src = os.path.join(REPO, passdef["source"])
    if not os.path.exists(src):
        fail(f"pass source missing: {src}")
    variants = {}
    for variant, stages in sorted(passdef["variants"].items()):
        spv_files = {}
        for stage, entry in sorted(stages.items()):
            dest = os.path.join(spv_dir, f"{name}__{variant}.{stage}.spv")
            # -fvk-use-entrypoint-name: keep the source entry point's name
            # in OpEntryPoint (slangc defaults to "main" otherwise); the
            # pipeline's pName must match, and render_bindings.goose
            # carries these names.
            r = subprocess.run(
                [slangc, "-target", "spirv", "-stage", stage,
                 "-entry", entry, "-fvk-use-entrypoint-name",
                 "-o", dest, src],
                capture_output=True, text=True)
            if r.returncode != 0:
                fail(f"{name}/{variant}/{stage}:\n{r.stdout}{r.stderr}")
            if r.stderr.strip():
                # slangc warns on stderr even on success; surface it.
                print(f"build_shaders: [{name}/{variant}/{stage}] "
                      f"{r.stderr.strip()}", file=sys.stderr)
            spv_files[stage] = os.path.basename(dest)

        # Reflection: one slangc invocation per variant (global parameters
        # are stage-independent; the entry point only picks the module
        # slangc compiles alongside). Compile to a throwaway .spv.
        stage, entry = sorted(stages.items())[0]
        refl_path = os.path.join(refl_dir, f"{name}.{variant}.json")
        with tempfile.NamedTemporaryFile(suffix=".spv") as t:
            r = subprocess.run(
                [slangc, "-target", "spirv", "-stage", stage, "-entry", entry,
                 "-fvk-use-entrypoint-name",
                 "-reflection-json", refl_path, "-o", t.name, src],
                capture_output=True, text=True)
            if r.returncode != 0:
                fail(f"{name}/{variant} reflection:\n{r.stdout}{r.stderr}")
        with open(refl_path) as f:
            refl = json.load(f)
        os.unlink(refl_path)

        variants[variant] = {
            "stages": dict(sorted(stages.items())),
            "spv": spv_files,
            "reflection": refl,
        }
    return {"source": passdef["source"], "variants": variants}


def build(spv_dir, slangc):
    """Compile all passes into spv_dir; return the merged reflection doc."""
    os.makedirs(spv_dir, exist_ok=True)
    refl_dir = tempfile.mkdtemp(prefix="shaders-refl-")
    try:
        doc = {"slangc": slang_version(), "passes": {}}
        for passdef in PASSES:
            doc["passes"][passdef["name"]] = compile_pass(
                slangc, passdef, spv_dir, refl_dir)
        return doc
    finally:
        shutil.rmtree(refl_dir, ignore_errors=True)


def gen_bindings(reflection_path, out_path):
    r = subprocess.run([sys.executable, GEN_REFLECTION,
                        "--reflection", reflection_path, "--out", out_path],
                       capture_output=True, text=True)
    if r.returncode != 0:
        fail(f"gen_reflection failed:\n{r.stdout}{r.stderr}")


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--check", action="store_true",
                    help="drift gate: regenerate in a temp dir and diff the "
                         "generated render_bindings.goose against the "
                         "committed one (no repo writes)")
    ap.add_argument("--slang", default=None,
                    help="use this slangc instead of tools/slang/bin/slangc")
    args = ap.parse_args()

    if args.check:
        tmp = tempfile.mkdtemp(prefix="shaders-check-")
        try:
            doc = build(os.path.join(tmp, "spv"), resolve_slangc(args.slang))
            refl_path = os.path.join(tmp, "reflection.json")
            with open(refl_path, "w") as f:
                json.dump(doc, f, indent=2, sort_keys=True)
            fresh_path = os.path.join(tmp, "render_bindings.goose")
            gen_bindings(refl_path, fresh_path)
            if not os.path.exists(BINDINGS_GOOSE):
                fail(f"{BINDINGS_GOOSE} missing — run build_shaders.py first")
            with open(fresh_path) as f:
                fresh = f.read()
            with open(BINDINGS_GOOSE) as f:
                committed = f.read()
            if fresh != committed:
                diff = "".join(difflib.unified_diff(
                    committed.splitlines(keepends=True),
                    fresh.splitlines(keepends=True),
                    fromfile="committed/render_bindings.goose",
                    tofile="regenerated/render_bindings.goose"))
                print("build_shaders: DRIFT — render_bindings.goose is stale "
                      "(shader source or slangc changed):\n" + diff,
                      file=sys.stderr)
                sys.exit(1)
            print("build_shaders: --check OK (no drift)")
        finally:
            shutil.rmtree(tmp, ignore_errors=True)
        return

    # Normal build: spv/ + reflection.json in the repo tree, then the Goose
    # module (committed; --check diffs it against this).
    slangc = resolve_slangc(args.slang)
    doc = build(SPV_DIR, slangc)
    with open(REFLECTION_JSON, "w") as f:
        json.dump(doc, f, indent=2, sort_keys=True)
    gen_bindings(REFLECTION_JSON, BINDINGS_GOOSE)
    n_spv = sum(len(v["spv"]) for p in doc["passes"].values()
                for v in p["variants"].values())
    print(f"build_shaders: {len(doc['passes'])} pass(es), {n_spv} SPIR-V "
          f"module(s) -> shaders/spv/, reflection.json + render_bindings.goose "
          f"regenerated (slangc {doc['slangc']})")


if __name__ == "__main__":
    main()