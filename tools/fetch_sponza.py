#!/usr/bin/env python3
"""fetch_sponza.py — the M9-T9 Sponza subset: authoring + fetch.

R-DEMO-2 (REQUIREMENTS §12B): the demo's assets are a BUILD-TIME fetch,
not a repo commit — a reduced subset authored once by a recorded script
from Intel's package, sha256-pinned, and re-hosted as a release asset of
this repository; CI fetches it with caching. The 3.71 GB Intel package
(main_sponza.zip) is never committed nor CI-fetched; the fresh-clone
budget (R-NF-6) is unaffected (the fetch is on-demand).

The selected variant (M8-T3's record, §12B's provenance table): Intel's
2022 Sponza — the only variant with a clear owner license (CC BY 4.0 +
Intel's personal/educational preface, credits_license.txt in the
package), and it ships glTF from the licensor. Attribution + license +
the modifications note (CC BY 4.0 §3) ship IN the subset
(SPONZA-PROVENANCE.md + credits_license.txt) — R-DEMO-1.

What the subset is (authored from main_sponza.zip's base package — the
add-ons (curtains/ivy/trees/candles) are separate packages and are not
in v0.2):

    subset/
      NewSponza_Main_glTF_003.gltf   UNMODIFIED from Intel (byte-identical,
                                     sha256-pinned; references textures/...)
      NewSponza_Main_glTF_003.bin    UNMODIFIED geometry buffer (shared)
      NewSponza_Main_1k.gltf         DERIVED: the same JSON with
                                     images[].uri "textures/" ->
                                     "textures1k/" (the reduced tier)
      textures/*.png                 72 textures rescaled 4096^2 -> 2048^2
                                     (the R-DEMO-2 ceiling; PNG kept — the
                                     source format, no conversion caveat)
      textures1k/*.png               the same 72 at 1024^2 (the reduced
                                     tier — R-DEMO-4's quality tiers;
                                     R-DEMO-6: headless CI runs it)
      credits_license.txt            UNMODIFIED (the full CC BY 4.0 text +
                                     Intel's preface)
      SPONZA-PROVENANCE.md           attribution + modifications note +
                                     every pin (script-generated)
      manifest.json                  per-file sha256 + sizes + tooling pins

Modes:
    python3 tools/fetch_sponza.py --author          author from Intel's
                                                    package (downloads
                                                    3.99 GB unless --zip)
    python3 tools/fetch_sponza.py --author --zip PATH
                                                    author from a local
                                                    copy of main_sponza.zip
                                                    (still sha256-verified)
    python3 tools/fetch_sponza.py --check           verify the tree +
                                                    marker + manifest hashes
    python3 tools/fetch_sponza.py --force           re-author over an
                                                    existing tree
    python3 tools/fetch_sponza.py                   fetch the re-hosted
                                                    release asset (the CI
                                                    path) — needs the
                                                    asset published; see
                                                    ASSET_URL below

The VERSION marker is written LAST (the fetch_audio.py convention: an
interrupted authoring leaves no marker, so --check fails and the next
run re-authors). Authoring also writes sponza-subset.zip next to the
tree — the release-asset candidate for the maintainer to upload.

Exit 0 on success; 1 on any failure (sha mismatch, unexpected texture
dims, missing files, --check on a missing/stale tree).
"""

import argparse
import hashlib
import json
import multiprocessing
import os
import shutil
import sys
import tempfile
import urllib.request
import zipfile
from datetime import date
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
SPONZA_DIR = REPO / "tools" / "sponza"
SUBSET_DIR = SPONZA_DIR / "subset"

# --- The pinned source (M8-T3's selection; §12B's provenance table) -----
# Intel's Sample Library, "Sponza Base Scene" (main_sponza.zip). The
# digest + size are recorded independently by two downstream projects
# (pmndrs/gi sources.json, AdaEngine's receipt) — both match the file
# this script downloads and verifies.
SOURCE_URL = "https://cdrdv2.intel.com/v1/dl/getContent/830833"
SOURCE_NAME = "main_sponza.zip"
SOURCE_BYTES = 3987608266
SOURCE_SHA256 = ("b8bb853884ab1566b3beb35666bd09882a4e0dc16661e"
                 "4684e103792cf0229b9")
# The glTF entry inside the zip — pinned so extraction can verify it
# picked the right file (the zip also carries .max/.usd/.fbx variants).
GLTF_ENTRY = "main_sponza/NewSponza_Main_glTF_003.gltf"
GLTF_SHA256 = ("e04c4c540c74bdddcbd3f590a85c14119bfd5839702246a"
               "23b3a737c0cce2400")
BIN_ENTRY = "main_sponza/NewSponza_Main_glTF_003.bin"
CREDITS_ENTRY = "main_sponza/credits_license.txt"

# --- The re-hosted release asset (the CI path) ---------------------------
# R-DEMO-2: the subset is re-hosted as a release asset of this repo and
# CI fetches it with caching. The asset does not exist until the
# maintainer publishes it (the sponza-subset.zip authoring writes is the
# candidate); until then this mode fails by name. At publish time:
# upload the zip as a release asset, then set URL + SHA256 here.
ASSET_URL = None  # e.g. https://github.com/hollandar/goose-game/releases/download/v0.2/sponza-subset.zip
ASSET_SHA256 = None

# Texture tiers: the R-DEMO-2 ceiling (2048) and the reduced tier
# (R-DEMO-4/R-DEMO-6 — headless CI runs it). Sources are 4096^2 (the
# package's 4k textures); anything else fails by name (pin drift).
TIERS = {2048: "textures", 1024: "textures1k"}
SOURCE_DIM = 4096

SUBSET_VERSION = "1"


def fail(msg):
    print(f"fetch_sponza: {msg}", file=sys.stderr)
    sys.exit(1)


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def _rescale_one(job):
    """One texture: load the 4k source, write both tiers. Returns the
    per-tier (name, bytes, sha256) triples. Multiprocessing-safe: pure
    file I/O + PIL, no shared state. Raises (not sys.exit) so the pool
    propagates the failure to the parent."""
    from PIL import Image
    src, out2k, out1k, name = job
    im = Image.open(src)
    if im.size != (SOURCE_DIM, SOURCE_DIM):
        raise RuntimeError(
            f"{name}: expected {SOURCE_DIM}^2, got {im.size[0]}x{im.size[1]} "
            "(the pinned package's textures are 4k — pin drift)")
    if im.mode not in ("RGB", "RGBA"):
        raise RuntimeError(f"{name}: unexpected mode {im.mode} "
                           "(expected RGB/RGBA)")
    out = {}
    for dim, directory in TIERS.items():
        target = Path(out2k if dim == 2048 else out1k)
        target.mkdir(parents=True, exist_ok=True)
        p = target / name
        resized = im.resize((dim, dim), Image.LANCZOS)
        resized.save(p, optimize=True)
        out[dim] = (name, p.stat().st_size, sha256_file(p))
    im.close()
    return out


def _download(url, dest):
    print(f"fetch_sponza: downloading {url} ...")
    req = urllib.request.Request(url, headers={"User-Agent": "goose-engine/m9-t9"})
    with urllib.request.urlopen(req) as r, open(dest, "wb") as f:
        shutil.copyfileobj(r, f, 1 << 20)
    return Path(dest)


def _verify_zip(zip_path):
    size = zip_path.stat().st_size
    if size != SOURCE_BYTES:
        fail(f"{SOURCE_NAME}: {size} bytes, pinned {SOURCE_BYTES} "
             "(wrong file or a truncated download)")
    print("fetch_sponza: verifying sha256 ...")
    digest = sha256_file(zip_path)
    if digest != SOURCE_SHA256:
        fail(f"{SOURCE_NAME}: sha256 {digest} != pinned {SOURCE_SHA256}")
    print(f"fetch_sponza: {SOURCE_NAME} verified ({size} bytes)")


def author(zip_path):
    """Author the subset from a verified main_sponza.zip."""
    try:
        from PIL import Image  # noqa: F401 — version recorded below
    except ImportError:
        fail("Pillow is required for authoring (pip install pillow)")
    import PIL
    if SUBSET_DIR.exists():
        fail(f"{SUBSET_DIR} exists — pass --force to re-author")

    print("fetch_sponza: extracting the glTF set ...")
    with zipfile.ZipFile(zip_path) as z:
        # The zip's own CRC checks run on extraction.
        for entry in (GLTF_ENTRY, BIN_ENTRY, CREDITS_ENTRY):
            z.extract(entry, SPONZA_DIR / "_work")
        # The texture list comes from the glTF itself — the package
        # carries unreferenced maps too (98 texture files, 72 used).
        gltf = json.loads((SPONZA_DIR / "_work" / GLTF_ENTRY).read_text())
        uris = [img["uri"] for img in gltf.get("images", [])]
        if not uris:
            fail("the glTF references no images — wrong entry?")
        for uri in uris:
            z.extract("main_sponza/" + uri, SPONZA_DIR / "_work")

    work = SPONZA_DIR / "_work"
    gltf_src = work / GLTF_ENTRY
    digest = sha256_file(gltf_src)
    if digest != GLTF_SHA256:
        fail(f"glTF entry sha256 {digest} != pinned {GLTF_SHA256} "
             "(pin drift — the package changed under us)")
    print(f"fetch_sponza: glTF entry verified ({gltf_src.stat().st_size} bytes)")

    # Rescale every referenced texture into both tiers (parallel — the
    # 144 rescales are the authoring's long pole).
    print(f"fetch_sponza: rescaling {len(uris)} textures "
          f"(4096^2 -> {max(TIERS)}^2 + {min(TIERS)}^2) ...")
    jobs = [(str(work / "main_sponza" / u), str(SUBSET_DIR / TIERS[2048]),
             str(SUBSET_DIR / TIERS[1024]), Path(u).name) for u in uris]
    tier_files = {2048: {}, 1024: {}}
    with multiprocessing.Pool(min(12, os.cpu_count() or 1)) as pool:
        try:
            for out in pool.imap_unordered(_rescale_one, jobs):
                # NB: do NOT shadow `digest` here — the manifest records
                # the glTF's pin (verified above); an earlier draft's
                # loop variable clobbered it (check() caught it).
                for dim, (name, size, file_digest) in out.items():
                    tier_files[dim][name] = {"bytes": size,
                                             "sha256": file_digest}
        except RuntimeError as e:
            pool.terminate()
            fail(str(e))
    print(f"fetch_sponza: {len(tier_files[2048])} textures per tier")

    # Assemble the subset (the rescale workers may already have created
    # the tier dirs — and thus this dir — via their own mkdirs).
    SUBSET_DIR.mkdir(parents=True, exist_ok=True)
    shutil.copy2(gltf_src, SUBSET_DIR / Path(GLTF_ENTRY).name)
    shutil.copy2(work / BIN_ENTRY, SUBSET_DIR / Path(BIN_ENTRY).name)
    shutil.copy2(work / CREDITS_ENTRY, SUBSET_DIR / Path(CREDITS_ENTRY).name)

    # The reduced tier's glTF: the same JSON, images[].uri rewritten.
    # The only change; recorded in the manifest + provenance.
    gltf_1k = json.loads(gltf_src.read_text())
    n_rewritten = 0
    for img in gltf_1k.get("images", []):
        uri = img.get("uri", "")
        if uri.startswith("textures/"):
            img["uri"] = "textures1k/" + uri[len("textures/"):]
            n_rewritten += 1
    if n_rewritten != len(uris):
        fail(f"rewrote {n_rewritten} of {len(uris)} image uris — "
             "unexpected uri layout")
    gltf_1k_path = SUBSET_DIR / "NewSponza_Main_1k.gltf"
    gltf_1k_path.write_text(json.dumps(gltf_1k, separators=(",", ":"),
                                       ensure_ascii=False))

    # The manifest — every pin, the tooling, the source record.
    manifest = {
        "subset_version": SUBSET_VERSION,
        "authored": date.today().isoformat(),
        "authored_by": "tools/fetch_sponza.py (M9-T9)",
        "source": {
            "url": SOURCE_URL, "file": SOURCE_NAME,
            "bytes": SOURCE_BYTES, "sha256": SOURCE_SHA256,
        },
        "gltf": {"file": Path(GLTF_ENTRY).name,
                 "bytes": gltf_src.stat().st_size, "sha256": digest,
                 "unmodified_from_source": True},
        "bin": {"file": Path(BIN_ENTRY).name,
                "bytes": (SUBSET_DIR / Path(BIN_ENTRY).name).stat().st_size,
                "sha256": sha256_file(SUBSET_DIR / Path(BIN_ENTRY).name)},
        "derived_gltf": {"file": gltf_1k_path.name,
                         "bytes": gltf_1k_path.stat().st_size,
                         "sha256": sha256_file(gltf_1k_path),
                         "change": f"images[].uri 'textures/' -> "
                                   f"'textures1k/' ({n_rewritten} uris); "
                                   "nothing else"},
        "tiers": {str(dim): {"dir": directory, "count": len(tier_files[dim]),
                             "files": tier_files[dim]}
                  for dim, directory in TIERS.items()},
        "tooling": {"python": sys.version.split()[0],
                    "pillow": PIL.__version__,
                    "resample": "LANCZOS", "png_optimize": True},
    }
    (SUBSET_DIR / "manifest.json").write_text(
        json.dumps(manifest, indent=1) + "\n")

    _write_provenance(manifest)

    # The release-asset candidate (R-DEMO-2: the maintainer uploads it).
    zip_out = SPONZA_DIR / "sponza-subset.zip"
    print(f"fetch_sponza: writing {zip_out.name} ...")
    with zipfile.ZipFile(zip_out, "w", zipfile.ZIP_DEFLATED,
                         compresslevel=6) as z:
        for p in sorted(SUBSET_DIR.rglob("*")):
            if p.is_file():
                z.write(p, p.relative_to(SUBSET_DIR))

    # The VERSION marker LAST (the commit marker — an interrupted
    # authoring leaves no marker).
    manifest_hash = sha256_file(SUBSET_DIR / "manifest.json")[:16]
    (SPONZA_DIR / "VERSION").write_text(
        f"sponza-subset v{SUBSET_VERSION} · manifest {manifest_hash} · "
        f"authored {date.today().isoformat()} · "
        f"pillow {PIL.__version__}\n")

    shutil.rmtree(work)
    total = sum(f["bytes"] for t in manifest["tiers"].values()
                for f in t["files"].values())
    print(f"fetch_sponza: subset authored — {total / 1e6:.0f} MB of textures "
          f"+ geometry; marker + zip written")


def _write_provenance(manifest):
    """SPONZA-PROVENANCE.md — R-DEMO-1: every distributed copy carries
    the attribution, the license (credits_license.txt ships alongside),
    and the modifications note (CC BY 4.0 §3)."""
    src = manifest["source"]
    lines = [
        "# Sponza subset — provenance & license (M9-T9)",
        "",
        "**Asset:** Sponza 2022 Scene (\"Sponza Base Scene\") — commissioned",
        "by Frank Meinl, sponsored by Anton Kaplanyan. Intel Sample Library.",
        "",
        "**License:** CC BY 4.0 + Intel's preface (\"For personal use and",
        "educational use. Limited commercial use for marketing and print",
        "purposes.\"). The full license text ships UNMODIFIED as",
        "`credits_license.txt` in this subset. Demo assets are licensed for",
        "engine demo/educational use only; the engine's license (MITNC-1.1)",
        "does not extend them to downstream commercial games.",
        "",
        "**Source (pinned):**",
        f"- {src['file']} — {src['url']}",
        f"- {src['bytes']:,} bytes · sha256 `{src['sha256']}`",
        f"- glTF entry `{manifest['gltf']['file']}` — {manifest['gltf']['bytes']:,} bytes ·",
        f"  sha256 `{manifest['gltf']['sha256']}` (UNMODIFIED from the source)",
        "",
        "**Modifications (CC BY 4.0 §3 note):**",
        "- Subset reduction: base geometry only (the curtains/ivy/trees/",
        "  candles add-ons are separate packages — not in v0.2). The 72",
        "  textures the glTF references ship; the package's unreferenced",
        "  maps do not.",
        "- Texture rescale: 4096² → 2048² (the R-DEMO-2 ceiling) and →",
        "  1024² (the reduced tier), LANCZOS, PNG kept (the source format).",
        "  Geometry is untouched.",
        "- `NewSponza_Main_1k.gltf` is derived: the source JSON with",
        "  `images[].uri` rewritten `textures/` → `textures1k/`; nothing",
        "  else changed.",
        "",
        "**Rejected variants** (the record lives in REQUIREMENTS §12B's",
        "provenance table, maintained by M8-T3): the 2002 original (no",
        "clear license), the 2010 rebuild (unclear current terms), the",
        "2016 Crytek/Khronos glTF lineage (contested redistribution —",
        "Khronos issue #172). Intel's 2022 variant is the only one with a",
        "clear owner license from the licensor.",
        "",
        f"**This copy:** authored {manifest['authored']} by",
        f"`{manifest['authored_by']}` · subset v{manifest['subset_version']}",
        "· tooling: " + ", ".join(f"{k} {v}" for k, v in
                                   manifest["tooling"].items()),
        "",
        "Per-file pins: `manifest.json`. Re-authoring on a different",
        "Pillow version produces equivalent but not byte-identical",
        "textures — the manifest pins THIS run's output; a re-author is an",
        "explicit, recorded act (bump the pins here + in the script).",
        "",
    ]
    (SUBSET_DIR / "SPONZA-PROVENANCE.md").write_text("\n".join(lines))


def check():
    """Verify the tree: marker present, every manifest file present and
    hash-matching."""
    marker = SPONZA_DIR / "VERSION"
    if not marker.exists():
        fail(f"{marker} missing — run --author (or --from-asset once the "
             "release asset is published)")
    manifest_path = SUBSET_DIR / "manifest.json"
    if not manifest_path.exists():
        fail("manifest.json missing — the tree is incomplete; re-author")
    manifest = json.loads(manifest_path.read_text())
    bad = 0
    for entry in (manifest["gltf"], manifest["bin"],
                  manifest["derived_gltf"]):
        p = SUBSET_DIR / entry["file"]
        if not p.exists() or p.stat().st_size != entry["bytes"] \
                or sha256_file(p) != entry["sha256"]:
            print(f"fetch_sponza: MISMATCH {entry['file']}", file=sys.stderr)
            bad += 1
    for tier in manifest["tiers"].values():
        for name, f in tier["files"].items():
            p = SUBSET_DIR / tier["dir"] / name
            if not p.exists() or p.stat().st_size != f["bytes"] \
                    or sha256_file(p) != f["sha256"]:
                print(f"fetch_sponza: MISMATCH {tier['dir']}/{name}",
                      file=sys.stderr)
                bad += 1
    for required in ("credits_license.txt", "SPONZA-PROVENANCE.md"):
        if not (SUBSET_DIR / required).exists():
            print(f"fetch_sponza: MISMATCH {required} missing",
                  file=sys.stderr)
            bad += 1
    if bad:
        fail(f"{bad} file(s) mismatched — re-author (--force)")
    print(f"fetch_sponza: subset OK — {marker.read_text().strip()}")


def from_asset(url, sha256):
    """The CI path: fetch the re-hosted release asset, verify, extract."""
    if not url or not sha256:
        fail("the release asset is not published yet — R-DEMO-2's re-host "
             "is a maintainer-side release step: author the subset "
             "(--author), upload sponza-subset.zip as a release asset of "
             "this repo, then set ASSET_URL + ASSET_SHA256 in this script")
    if SUBSET_DIR.exists():
        fail(f"{SUBSET_DIR} exists — remove it first")
    with tempfile.TemporaryDirectory() as td:
        dest = _download(url, Path(td) / "sponza-subset.zip")
        digest = sha256_file(dest)
        if digest != sha256:
            fail(f"release asset sha256 {digest} != pinned {sha256}")
        SUBSET_DIR.mkdir(parents=True)
        with zipfile.ZipFile(dest) as z:
            z.extractall(SUBSET_DIR)
    # The marker the fetch-side writes (the asset zip itself carries the
    # manifest; the marker is this tree's commit stamp — the same
    # convention as author()).
    manifest_hash = sha256_file(SUBSET_DIR / "manifest.json")[:16]
    manifest = json.loads((SUBSET_DIR / "manifest.json").read_text())
    (SPONZA_DIR / "VERSION").write_text(
        f"sponza-subset v{manifest['subset_version']} · manifest "
        f"{manifest_hash} · authored {manifest['authored']} · release "
        f"asset fetch\n")
    check()


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--author", action="store_true",
                    help="author the subset from Intel's package "
                         "(downloads 3.99 GB unless --zip)")
    ap.add_argument("--zip", metavar="PATH",
                    help="author from a local main_sponza.zip "
                         "(sha256-verified either way)")
    ap.add_argument("--check", action="store_true",
                    help="verify presence + manifest hashes")
    ap.add_argument("--force", action="store_true",
                    help="re-author over an existing tree")
    ap.add_argument("--from-asset", nargs="?", const="default",
                    metavar="URL",
                    help="fetch the re-hosted release asset (the CI "
                         "path; needs ASSET_URL/ASSET_SHA256 set)")
    args = ap.parse_args()

    if args.check:
        check()
        return
    if args.from_asset is not None:
        from_asset(ASSET_URL, ASSET_SHA256)
        return
    if args.author or args.zip:
        if args.force and SUBSET_DIR.exists():
            shutil.rmtree(SUBSET_DIR)
            shutil.rmtree(SPONZA_DIR / "_work", ignore_errors=True)
            (SPONZA_DIR / "VERSION").unlink(missing_ok=True)
        SPONZA_DIR.mkdir(parents=True, exist_ok=True)
        if args.zip:
            zip_path = Path(args.zip)
            if not zip_path.exists():
                fail(f"--zip: {zip_path} not found")
        else:
            # The 3.99 GB package is transient: temp dir, removed after.
            # /tmp on this host is tmpfs (30G) — enough for zip + work.
            with tempfile.TemporaryDirectory() as td:
                zip_path = _download(SOURCE_URL, Path(td) / SOURCE_NAME)
                _verify_zip(zip_path)
                author(zip_path)
                return
        _verify_zip(zip_path)
        author(zip_path)
        return
    ap.print_help()


if __name__ == "__main__":
    main()