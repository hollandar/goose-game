#!/usr/bin/env python3
"""build_shaders.py — compile Slang passes to SPIR-V + reflection (M0-T9).

Pipeline (DESIGN.md §8.2, ADR-02):
  1. Resolve slangc, in order: --slang path (bare names resolve via
     PATH), tools/slang/bin/slangc(.exe), the pinned release for this
     platform fetched into tools/slang/ (gitignored, sha256-verified;
     Linux/Windows/macOS on x86_64 + aarch64/arm64), else a slangc on
     PATH with a warning (version unpinned — the drift gate flags any
     divergence the pin would have prevented).
  2. Compile every pass/variant/stage -> shaders/spv/<pass>__<variant>.<stage>.spv
     (SPIR-V is per-entry-point; the DESIGN's single-file sketch predates
     the per-stage reality of the slangc CLI).
  3. Emit shaders/reflection.json: slangc -reflection-json per variant,
     merged under our own pass/variant structure.
  4. Run tools/gen_reflection.py -> render_bindings.goose (committed).

--check: regenerate everything into a temp dir and verify the committed
artifacts against it (CI drift gate): render_bindings.goose by text
diff, shaders/spv/ byte-for-byte (committed since M7-T4 — git-imported
packages embed_file() it at consumer compile time, ADR-02 amendment).
reflection.json stays a gitignored build artifact (DESIGN §8.3).
Determinism: same slangc + same source => byte-identical outputs
(ADR-02).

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
import platform
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request
import zipfile

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SLANG_DIR = os.path.join(REPO, "tools", "slang")
SLANGC = os.path.join(SLANG_DIR, "bin",
                      "slangc.exe" if os.name == "nt" else "slangc")
SPV_DIR = os.path.join(REPO, "shaders", "spv")
REFLECTION_JSON = os.path.join(REPO, "shaders", "reflection.json")
BINDINGS_GOOSE = os.path.join(REPO, "render_bindings.goose")
GEN_REFLECTION = os.path.join(REPO, "tools", "gen_reflection.py")

# Pinned slangc release (ADR-02): bumping the version is an explicit,
# reviewable change — update the pin, regenerate, commit the new
# render_bindings.goose. Digests are the release's per-asset sha256
# values (GitHub-computed; verified again at fetch, so a wrong entry
# fails loudly rather than silently).
SLANG_VERSION = "2026.24"
SLANG_BASE_URL = ("https://github.com/shader-slang/slang/releases/download/"
                  f"v{SLANG_VERSION}/")
# (sys.platform, normalized arch) -> (asset, sha256)
SLANG_RELEASES = {
    ("linux", "x86_64"): (
        "slang-2026.24-linux-x86_64.tar.gz",
        "3fca796a0b71bee278f1cde48fd8fb4e3d18033dd62cd3e556a2661377dc5b47"),
    ("linux", "aarch64"): (
        "slang-2026.24-linux-aarch64.tar.gz",
        "d4512f1f9edf939980dd46dd42489aa60b7bce0bf8c93622922aab73108d06d3"),
    ("win32", "x86_64"): (
        "slang-2026.24-windows-x86_64.zip",
        "3866878c106ec82fae7cc2f5e000c588358c23f99f4a89032661085653ae2254"),
    ("win32", "aarch64"): (
        "slang-2026.24-windows-aarch64.zip",
        "801dd5fcd92fcd48e524632e3fc8c1eda7c9a29eb97c0d1634f52ce6a79c8ad1"),
    ("darwin", "x86_64"): (
        "slang-2026.24-macos-x86_64.tar.gz",
        "e6e072cb2eb208015ffad53522459516b08d56e7869d1f2a751da6b21dd9421d"),
    ("darwin", "aarch64"): (
        "slang-2026.24-macos-aarch64.tar.gz",
        "6cff7c443e2e670bf166d300501c9061ce7627685046be6951aecd22098c284b"),
}


def _platform_key():
    """(sys.platform, arch) normalized across OS spellings (AMD64 vs
    x86_64, ARM64 vs aarch64)."""
    machine = platform.machine().lower()
    arch = {"amd64": "x86_64", "arm64": "aarch64"}.get(machine, machine)
    return (sys.platform, arch)

# Pass manifest (M0-T9). Each pass lists its variants; each variant maps
# "stages" (stage -> entry point) and optionally "defines" (-D flags for
# every slangc invocation of the variant). New passes extend this list.
PASSES = [
    {
        "name": "triangle",
        # Forward slashes: this string lands verbatim in reflection.json
        # and in generated comments, so it must be identical on every
        # platform (os.path.join would emit backslashes on Windows).
        "source": "shaders/passes/triangle.slang",
        "variants": {
            "default": {"stages": {"vertex": "vertMain",
                                   "fragment": "fragMain"}},
        },
    },
    {
        "name": "material",
        "source": "shaders/passes/material.slang",
        # M1-T6: reflection-only pass — the declaration-only material
        # block has no entry point and produces no SPIR-V (slangc
        # errors E57004 on an empty module otherwise). The reflected
        # std140 layout is the single source of truth for the .mat
        # schema and assets.goose's flat block mirror (R-ASSET-7).
        "reflect_only": True,
        "variants": {
            "default": {"stages": {}},
        },
    },
    {
        "name": "mesh_pbr",
        # M1-T7: the mesh PBR pass (R-REN-3). pbr_no_normal is the PLAN's
        # "normals on/off" specialization (flat +Z, no tangent frame);
        # pbr_ibl (M1-T10, R-REN-4) adds the prefiltered-cubemap IBL
        # bindings 12/13 (PBR_IBL) — default + IBL, uniform blocks
        # unchanged so an unbound cube is the exact no-IBL identity.
        "source": "shaders/passes/mesh_pbr.slang",
        "variants": {
            "default": {"stages": {"vertex": "vertMain",
                                   "fragment": "fragMain"}},
            "pbr_no_normal": {
                "stages": {"vertex": "vertMain", "fragment": "fragMain"},
                "defines": ["PBR_NO_NORMAL"],
            },
            "pbr_ibl": {
                "stages": {"vertex": "vertMain", "fragment": "fragMain"},
                "defines": ["PBR_IBL"],
            },
            "pbr_lights": {
                # M2-T1 (R-REN-5): the per-view light-list variant —
                # binding 14 storage buffer + the loop over it. The
                # budget constant (PBR_LIGHT_BUDGET in the source,
                # overridable with -D) is the permutation's light budget.
                "stages": {"vertex": "vertMain", "fragment": "fragMain"},
                "defines": ["PBR_LIGHTS"],
            },
            "pbr_lights_ibl": {
                # M2-T2 (R-REN-5): the combined permutation — the light
                # list drives the direct term (PBR_LIGHTS, binding 14)
                # and the split-sum IBL terms add on top (PBR_IBL,
                # bindings 12/13). Same budget constant as pbr_lights.
                "stages": {"vertex": "vertMain", "fragment": "fragMain"},
                "defines": ["PBR_LIGHTS", "PBR_IBL"],
            },
            "pbr_lights_shadows": {
                # M2-T3a (R-REN-6): the light list + the sun's shadow map
                # (PBR_LIGHTS, binding 14 + SHADOWS, bindings 15/16);
                # M2-T3b grows the cascade data, M2-T4 (ADR-12) the spot
                # atlas (bindings 17/18) — the frame block is 912 bytes
                # (every other variant keeps 192).
                "stages": {"vertex": "vertMain", "fragment": "fragMain"},
                "defines": ["PBR_LIGHTS", "SHADOWS"],
            },
            "pbr_lights_ibl_shadows": {
                # M7-T2 (R-NF-1): the R-NF-1 reference scene's full
                # permutation — the light list drives the direct term
                # (PBR_LIGHTS, binding 14), the split-sum IBL terms add
                # on top (PBR_IBL, bindings 12/13) and the sun's cascade
                # atlas + the spot atlas darken the shadow-flagged
                # lights (SHADOWS, bindings 15..18; the 912-byte frame
                # block). The source's #ifdefs compose (the IBL block
                # reads NoV, light-independent; the shadow sampling sits
                # inside the light loop) — this variant only pins the
                # combination the scene needs; no shader logic changes.
                "stages": {"vertex": "vertMain", "fragment": "fragMain"},
                "defines": ["PBR_LIGHTS", "PBR_IBL", "SHADOWS"],
            },
            "pbr_skin": {
                # M3-T2 (R-ANIM-2): the GPU-skinning variant — SKINNING
                # swaps the vertex entry to vertMainSkin (JOINTS/WEIGHTS
                # at locations 4/5; the palette SSBO rides binding 14,
                # the light list's slot — SKINNING and PBR_LIGHTS are
                # never combined in a shipping variant). The fragment
                # stage and both uniform blocks are the default's, so an
                # identity palette reproduces the default variant
                # bit-for-bit (150_skinning pins the pixel equality).
                "stages": {"vertex": "vertMainSkin", "fragment": "fragMain"},
                "defines": ["SKINNING"],
            },
        },
    },
    {
        "name": "shadow_depth",
        # M2-T3a (R-REN-6): the depth-only shadow pass — casters into the
        # sun's ortho depth map. No color output (the fragment stage
        # exists only because eng_render_pipeline_mesh creates 2-stage
        # pipelines); rides the mesh draw path with a stub material UB
        # (ADR-06's 2-UB contract) + its own ShadowFrame block.
        "source": "shaders/passes/shadow_depth.slang",
        "variants": {
            "default": {"stages": {"vertex": "vertMain",
                                   "fragment": "fragMain"}},
        },
    },
    {
        "name": "skybox",
        # M1-T9: the skybox background pass (R-SKY-1/2). Full-screen
        # triangle, depth test + write off (eng_render_pipeline_sky),
        # equirect + cubemap sample paths (the cubemap texture import
        # itself arrives with M1-T10).
        "source": "shaders/passes/skybox.slang",
        "variants": {
            "default": {"stages": {"vertex": "vertMain",
                                   "fragment": "fragMain"}},
        },
    },
    {
        "name": "post_tonemap",
        # M2-T5 (R-REN-7): the HDR post chain's tonemap pass. Samples
        # the scene's RGBA16F target, applies fixed exposure + a
        # selectable curve (ACES / Reinhard / linear clamp), writes the
        # linear LDR target. Full-screen triangle riding the sky
        # pipeline shape (eng_render_pipeline_sky: one UBO + one
        # texture/sampler pair, depth off).
        "source": "shaders/passes/post_tonemap.slang",
        "variants": {
            "default": {"stages": {"vertex": "vertMain",
                                   "fragment": "fragMain"}},
        },
    },
    {
        "name": "post_fxaa",
        # M2-T5 (R-REN-7): the post chain's FXAA pass — the classic
        # console-preset FXAA over the tonemap pass's LDR target,
        # written to the swapchain. enabled = 0 is the exact center-sample
        # passthrough (the 144 test diffs an enabled/disabled pair).
        "source": "shaders/passes/post_fxaa.slang",
        "variants": {
            "default": {"stages": {"vertex": "vertMain",
                                   "fragment": "fragMain"}},
        },
    },
    {
        "name": "imgui",
        # M6-T1 (R-EDIT-14, ADR-09): the Dear ImGui overlay pass —
        # ImGui draw data (screen-space pixels) through the engine's
        # frame graph. Push-constant pixel->NDC transform + font-atlas
        # sample x vertex color (the reference Vulkan backend's shape);
        # eng_render_imgui_pipeline_create / _draw record it.
        "source": "shaders/passes/imgui.slang",
        "variants": {
            "default": {"stages": {"vertex": "vertMain",
                                   "fragment": "fragMain"}},
        },
    },
]


def fail(msg):
    print(f"build_shaders: {msg}", file=sys.stderr)
    sys.exit(1)


def resolve_slangc(cli_path):
    """Return (slangc_path, pinned). Resolution order: --slang (bare
    names resolve via PATH), tools/slang/bin/slangc(.exe), the pinned
    release fetch (platforms in SLANG_RELEASES), then a slangc on PATH
    with a warning (unpinned)."""
    if cli_path:
        if not os.access(cli_path, os.X_OK):
            # Bare names (e.g. --slang slangc) are a PATH request.
            resolved = shutil.which(cli_path)
            if not resolved:
                fail(f"--slang path is not executable: {cli_path}")
            return resolved, False
        return cli_path, False
    if os.access(SLANGC, os.X_OK):
        return SLANGC, True
    if _platform_key() in SLANG_RELEASES:
        fetch_slang()
        if not os.access(SLANGC, os.X_OK):
            fail(f"slangc still missing after fetch: {SLANGC}")
        return SLANGC, True
    # No pinned release for this platform: fall back to PATH. The version
    # is NOT sha256-verified (ADR-02's determinism assumption); the
    # --check drift gate flags whatever that costs.
    on_path = shutil.which("slangc.exe" if os.name == "nt" else "slangc")
    if on_path:
        print(f"build_shaders: WARNING — no pinned slangc for "
              f"{sys.platform}/{platform.machine()}; using {on_path} from "
              f"PATH (version unpinned — ADR-02 determinism not guaranteed)",
              file=sys.stderr)
        return on_path, False
    fail("no slangc found: put slangc on PATH, or pass --slang <path>")


def _archive_root(names):
    """The single top-level directory shared by all archive members, or
    "" when the archive is already flat (both slang release forms are)."""
    tops = {n.split("/")[0] for n in names if n}
    if len(tops) == 1:
        top = tops.pop()
        if all(n == top or n.startswith(top + "/") for n in names if n):
            return top
    return ""


def _keep_posix(rel):
    """What the Linux/macOS slangc needs at runtime: the binary + lib/
    (found via its bin/../lib rpath) + the license files."""
    return (rel == "bin/slangc"
            or rel.startswith("lib/")
            or rel in ("LICENSE", "README.md")
            or rel.startswith("LICENSES/"))


def _keep_windows(rel):
    """slangc.exe loads its DLLs (slang-compiler, slang-llvm, ...) and
    the precompiled standard-module library from bin/ at runtime — keep
    the whole directory. lib/ (import libs), cmake/, include/ and
    share/ (docs) are not needed to run it."""
    return (rel.startswith("bin/")
            or rel in ("LICENSE", "README.md")
            or rel.startswith(("LICENSES/", "third-party-notices/")))


def _extract(archive, dst, keep):
    """Extract archive members whose flat relative path satisfies keep(),
    stripping any shared top-level directory. Member names use '/' in
    both tar and zip archives; relpath normalizes to the host separator."""
    if archive.endswith(".zip"):
        with zipfile.ZipFile(archive) as zf:
            names = [n for n in zf.namelist() if n and not n.endswith("/")]
            root = _archive_root(names)
            for n in names:
                rel = os.path.relpath(n, root) if root else n
                if not keep(rel):
                    continue
                target = os.path.join(dst, rel)
                os.makedirs(os.path.dirname(target), exist_ok=True)
                with zf.open(n) as src, open(target, "wb") as out:
                    shutil.copyfileobj(src, out)
    else:
        with tarfile.open(archive) as tf:
            members = [m for m in tf.getmembers() if m.isfile()]
            root = _archive_root([m.name for m in members])
            for m in members:
                rel = os.path.relpath(m.name, root) if root else m.name
                if not keep(rel):
                    continue
                target = os.path.join(dst, rel)
                os.makedirs(os.path.dirname(target), exist_ok=True)
                with tf.extractfile(m) as src, open(target, "wb") as out:
                    shutil.copyfileobj(src, out)


def fetch_slang():
    """Download + verify + extract the pinned slangc release for this
    platform into tools/slang/."""
    key = _platform_key()
    if key not in SLANG_RELEASES:
        fail(f"no pinned slangc release for {sys.platform}/"
             f"{platform.machine()}")
    asset, sha = SLANG_RELEASES[key]
    print(f"build_shaders: fetching slangc v{SLANG_VERSION} ({asset}) ...")
    os.makedirs(SLANG_DIR, exist_ok=True)
    tmp = tempfile.mkdtemp(prefix="slang-fetch-")
    try:
        archive = os.path.join(tmp, asset)
        urllib.request.urlretrieve(SLANG_BASE_URL + asset, archive)
        h = hashlib.sha256()
        with open(archive, "rb") as f:
            for chunk in iter(lambda: f.read(1 << 20), b""):
                h.update(chunk)
        if h.hexdigest() != sha:
            fail(f"slangc archive sha256 mismatch:\n  expected {sha}\n"
                 f"  got      {h.hexdigest()}")
        keep = _keep_windows if os.name == "nt" else _keep_posix
        # Build the new tree as a SIBLING of SLANG_DIR, never inside it:
        # the swap renames SLANG_DIR aside, which would carry a nested
        # _new along with it (the old in-tree _new did exactly that and
        # died on the second replace). Sibling keeps both renames on one
        # filesystem, so rename(2) applies.
        dst = SLANG_DIR + "_new"
        if os.path.exists(dst):
            shutil.rmtree(dst)
        os.makedirs(dst)
        _extract(archive, dst, keep)
        if os.name != "nt":
            # Extraction writes through plain files; the binary needs its
            # exec bit back (zip entries carry no POSIX mode).
            os.chmod(os.path.join(dst, "bin", "slangc"), 0o755)
        # Swap in: old dir out of the way, new one in place. If the second
        # rename fails, restore the old tree rather than leaving nothing.
        old = SLANG_DIR + ".old"
        if os.path.exists(old):
            shutil.rmtree(old)
        if os.path.exists(SLANG_DIR):
            os.replace(SLANG_DIR, old)
        try:
            os.replace(dst, SLANG_DIR)
        except OSError:
            if os.path.exists(old) and not os.path.exists(SLANG_DIR):
                os.replace(old, SLANG_DIR)
            raise
        shutil.rmtree(old, ignore_errors=True)
        print(f"build_shaders: slangc v{SLANG_VERSION} installed in tools/slang/")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def slang_version_label(slangc, pinned):
    """Version string for the reflection doc's provenance comment (it
    lands in the committed render_bindings.goose, so the pinned path's
    label must stay byte-stable). Unpinned compilers report their own
    -version; a mismatch with the pin is worth shouting about."""
    if pinned:
        return f"v{SLANG_VERSION} (pinned)"
    ver = "unknown"
    try:
        r = subprocess.run([slangc, "-version"], capture_output=True,
                           text=True, timeout=30)
        if r.returncode == 0 and r.stdout.strip():
            ver = r.stdout.strip().splitlines()[0].strip()
    except (OSError, subprocess.SubprocessError):
        pass
    if ver != SLANG_VERSION:
        print(f"build_shaders: WARNING — PATH slangc reports {ver}, pin is "
              f"v{SLANG_VERSION}; artifacts may differ (drift gate will "
              f"catch it)", file=sys.stderr)
    if ver == "unknown":
        return "unknown version (PATH, unpinned)"
    return f"v{ver} (PATH, unpinned)"


def compile_pass(slangc, passdef, spv_dir, refl_dir):
    """Compile one pass's variants to spv_dir; reflection JSONs to refl_dir.

    Returns the pass's entry for the merged reflection document.
    """
    name = passdef["name"]
    src = os.path.join(REPO, passdef["source"])
    if not os.path.exists(src):
        fail(f"pass source missing: {src}")
    variants = {}
    for variant, vdef in sorted(passdef["variants"].items()):
        stages = vdef.get("stages", {})
        defines = vdef.get("defines", [])
        dargs = [f"-D{d}" for d in defines]
        spv_files = {}
        if passdef.get("reflect_only"):
            # Declaration-only source (M1-T6 material block): -no-codegen
            # reflects the global parameters without compiling a module —
            # no entry point, no SPIR-V (slangc errors E57004 on an empty
            # module otherwise; the reflection JSON is the whole product).
            refl_path = os.path.join(refl_dir, f"{name}.{variant}.json")
            r = subprocess.run(
                [slangc, "-target", "spirv", "-no-codegen", *dargs,
                 "-reflection-json", refl_path, src],
                capture_output=True, text=True)
            if r.returncode != 0:
                fail(f"{name}/{variant} reflection:\n{r.stdout}{r.stderr}")
            if r.stderr.strip():
                # slangc warns on stderr even on success; surface it.
                print(f"build_shaders: [{name}/{variant}] "
                      f"{r.stderr.strip()}", file=sys.stderr)
            with open(refl_path, encoding="utf-8") as f:
                refl = json.load(f)
            os.unlink(refl_path)
            variants[variant] = {"stages": {}, "spv": {}, "reflection": refl}
            continue
        for stage, entry in sorted(stages.items()):
            dest = os.path.join(spv_dir, f"{name}__{variant}.{stage}.spv")
            # -fvk-use-entrypoint-name: keep the source entry point's name
            # in OpEntryPoint (slangc defaults to "main" otherwise); the
            # pipeline's pName must match, and render_bindings.goose
            # carries these names.
            r = subprocess.run(
                [slangc, "-target", "spirv", "-stage", stage,
                 "-entry", entry, "-fvk-use-entrypoint-name", *dargs,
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
        # slangc compiles alongside). slangc requires an -o output even
        # for a reflection-only run — a throwaway path inside the temp
        # refl dir. NOT a NamedTemporaryFile: on Windows that holds the
        # file open while the subprocess runs and slangc's write is
        # denied (E00004); Linux's sharing rules hide the problem.
        stage, entry = sorted(stages.items())[0]
        refl_path = os.path.join(refl_dir, f"{name}.{variant}.json")
        throwaway_spv = os.path.join(refl_dir, f"{name}.{variant}.spv")
        r = subprocess.run(
            [slangc, "-target", "spirv", "-stage", stage, "-entry", entry,
             "-fvk-use-entrypoint-name", *dargs,
             "-reflection-json", refl_path, "-o", throwaway_spv, src],
            capture_output=True, text=True)
        if r.returncode != 0:
            fail(f"{name}/{variant} reflection:\n{r.stdout}{r.stderr}")
        with open(refl_path, encoding="utf-8") as f:
            refl = json.load(f)
        os.unlink(refl_path)

        variants[variant] = {
            "stages": dict(sorted(stages.items())),
            "spv": spv_files,
            "reflection": refl,
        }
    return {"source": passdef["source"], "variants": variants}


def build(spv_dir, slangc, version_label):
    """Compile all passes into spv_dir; return the merged reflection doc."""
    os.makedirs(spv_dir, exist_ok=True)
    refl_dir = tempfile.mkdtemp(prefix="shaders-refl-")
    try:
        doc = {"slangc": version_label, "passes": {}}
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
            slangc, pinned = resolve_slangc(args.slang)
            doc = build(os.path.join(tmp, "spv"), slangc,
                        slang_version_label(slangc, pinned))
            refl_path = os.path.join(tmp, "reflection.json")
            with open(refl_path, "w", encoding="utf-8") as f:
                json.dump(doc, f, indent=2, sort_keys=True)
            fresh_path = os.path.join(tmp, "render_bindings.goose")
            gen_bindings(refl_path, fresh_path)
            if not os.path.exists(BINDINGS_GOOSE):
                fail(f"{BINDINGS_GOOSE} missing — run build_shaders.py first")
            # Explicit UTF-8: the committed file contains non-ASCII
            # characters (em dashes, section sign); the locale default
            # (cp1252 on Windows) would misdecode it and fail the gate.
            with open(fresh_path, encoding="utf-8") as f:
                fresh = f.read()
            with open(BINDINGS_GOOSE, encoding="utf-8") as f:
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
            # M7-T4 (ADR-02 amendment): shaders/spv/ is committed —
            # git-imported packages embed_file() it at consumer compile
            # time — so byte-verify it too: every committed module must
            # match the regeneration, and no stale extra may linger (a
            # leftover from a renamed pass would otherwise ship).
            regen_spv = os.path.join(tmp, "spv")
            regen_names = (set(os.listdir(regen_spv))
                           if os.path.isdir(regen_spv) else set())
            committed_names = (set(os.listdir(SPV_DIR))
                               if os.path.isdir(SPV_DIR) else set())
            stale = sorted(committed_names - regen_names)
            missing = sorted(regen_names - committed_names)
            changed = []
            for name in sorted(committed_names & regen_names):
                with open(os.path.join(SPV_DIR, name), "rb") as fa:
                    a = fa.read()
                with open(os.path.join(regen_spv, name), "rb") as fb:
                    b = fb.read()
                if a != b:
                    changed.append(name)
            if stale or missing or changed:
                for label, names in (
                        ("stale — in shaders/spv/ but not regenerated",
                         stale),
                        ("missing — regenerated but not committed "
                         "(run build_shaders.py, commit the result)",
                         missing),
                        ("differs from the regeneration", changed)):
                    if names:
                        print("build_shaders: DRIFT — shaders/spv/ "
                              + label + ":\n  "
                              + "\n".join("  " + n for n in names),
                              file=sys.stderr)
                sys.exit(1)
            print("build_shaders: --check OK (no drift)")
        finally:
            shutil.rmtree(tmp, ignore_errors=True)
        return

    # Normal build: spv/ + reflection.json in the repo tree, then the Goose
    # module (committed; --check diffs it against this).
    slangc, pinned = resolve_slangc(args.slang)
    doc = build(SPV_DIR, slangc, slang_version_label(slangc, pinned))
    with open(REFLECTION_JSON, "w", encoding="utf-8") as f:
        json.dump(doc, f, indent=2, sort_keys=True)
    gen_bindings(REFLECTION_JSON, BINDINGS_GOOSE)
    n_spv = sum(len(v["spv"]) for p in doc["passes"].values()
                for v in p["variants"].values())
    print(f"build_shaders: {len(doc['passes'])} pass(es), {n_spv} SPIR-V "
          f"module(s) -> shaders/spv/, reflection.json + render_bindings.goose "
          f"regenerated (slangc {doc['slangc']})")


if __name__ == "__main__":
    main()