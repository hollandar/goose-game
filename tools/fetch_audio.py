#!/usr/bin/env python3
"""fetch_audio.py — the pinned Steam Audio (phonon) fetch (M9-T1).

ADR-14 (M8-T2) pinned Steam Audio 4.8.1 as the v0.2 spatialization
backend: Apache-2.0, prebuilt per-platform binaries, the core C API
(`ipl*`) for spatialization + baking, no middleware/editor-plugin
dependence. This tool is the fetch half of that decision, on the
slangc precedent (tools/build_shaders.py): a pinned release, sha256-
verified at download, extracted into a gitignored tools/steamaudio/
tree. phonon is never built from source in our flow — the prebuilt
avoids the source-build dependency stack (flatbuffers/zlib/libmysofa/
pffft/Embree, ADR-14).

The release is ONE cross-platform zip (181 MB); extraction keeps only
what this platform needs:
    steamaudio/include/**          phonon.h, phonon_interfaces.h,
                                   phonon_version.h
    steamaudio/lib/<platform>/**   linux-x64: libphonon.so
                                   windows-x64: phonon.lib/.dll
                                   (+ GPUUtilities.dll, TrueAudioNext.dll)
                                   osx: libphonon.dylib + phonon.bundle

A VERSION marker file is written LAST (it is the commit marker: an
interrupted fetch leaves no VERSION, so --check fails and the next run
re-fetches). The marker doubles as the CI cache-key input — see the
~/.goose cache key in .github/workflows/ci.yml, which hashes it so a
goose build cache configured before the fetch can never go stale after
it.

Usage:
    python3 tools/fetch_audio.py             # fetch + verify + extract
    python3 tools/fetch_audio.py --check     # verify presence + version
    python3 tools/fetch_audio.py --zip PATH  # extract a local archive
                                             # (still sha256-verified)
    python3 tools/fetch_audio.py --force     # re-extract over an
                                             # existing tree

Exit 0 on success; 1 on any failure (sha mismatch, missing platform,
--check on a missing/stale tree).
"""

import argparse
import hashlib
import os
import platform
import shutil
import sys
import tempfile
import urllib.request
import zipfile
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
AUDIO_DIR = REPO / "tools" / "steamaudio"

# Pinned release (ADR-14): bumping the version is an explicit, reviewable
# change — verify the new zip against upstream, update the digest here,
# and re-run the M9-T1 spike (the API surface is pinned in ADR-15).
AUDIO_VERSION = "4.8.1"
AUDIO_URL = ("https://github.com/ValveSoftware/steam-audio/releases/"
             f"download/v{AUDIO_VERSION}/steamaudio_{AUDIO_VERSION}.zip")
AUDIO_SHA256 = ("4a0aa5ec1176f38f0b0993a37c2259d9e86f27e22d5e24f83"
                "ec4c3cb9a1d5449")


def fail(msg):
    print(f"fetch_audio: {msg}", file=sys.stderr)
    sys.exit(1)


def _platform_lib_dir():
    """The release's per-platform lib directory for this machine, or a
    failure naming the gap (ADR-14's platform matrix: Linux ARM64 is not
    listed upstream — moot for R-NF-5, which budgets x86-64 Linux)."""
    system = sys.platform
    arch = platform.machine().lower()
    if system == "linux":
        if arch in ("x86_64", "amd64"):
            return "linux-x64"
        fail(f"no pinned Steam Audio build for linux/{arch} (upstream "
             f"does not list Linux ARM64 — ADR-14; R-NF-5's matrix is "
             f"x86-64 Linux)")
    if system == "win32":
        if arch in ("x86_64", "amd64"):
            return "windows-x64"
        fail(f"no pinned Steam Audio build for windows/{arch}")
    if system == "darwin":
        # One universal-ish osx tree (libphonon.dylib + phonon.bundle);
        # arm64 carries the #581 HRTF caveat + workaround (ADR-14).
        return "osx"
    fail(f"unsupported platform {system}/{arch}")


def _verify_sha256(archive):
    h = hashlib.sha256()
    with open(archive, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    got = h.hexdigest()
    if got != AUDIO_SHA256:
        fail(f"Steam Audio archive sha256 mismatch:\n"
             f"  expected {AUDIO_SHA256}\n"
             f"  got      {got}")


def _extract(archive, dst, lib_dir):
    """Extract include/** + lib/<lib_dir>/** from the release zip,
    stripping the shared steamaudio/ top-level directory."""
    prefix_include = "steamaudio/include/"
    prefix_lib = f"steamaudio/lib/{lib_dir}/"
    n = 0
    with zipfile.ZipFile(archive) as z:
        for info in z.infolist():
            name = info.filename
            if info.is_dir():
                continue
            if not (name.startswith(prefix_include)
                    or name.startswith(prefix_lib)):
                continue
            rel = name[len("steamaudio/"):]
            target = dst / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            with z.open(info) as src, open(target, "wb") as out:
                shutil.copyfileobj(src, out)
            n += 1
    if n == 0:
        fail(f"archive {archive} contains neither include/ nor "
             f"lib/{lib_dir}/ — not the Steam Audio release zip?")


def _fetched_ok():
    """True when the tree is present, complete, and version-matched."""
    version_file = AUDIO_DIR / "VERSION"
    try:
        if version_file.read_text().strip() != AUDIO_VERSION:
            return False
    except OSError:
        return False
    if not (AUDIO_DIR / "include" / "phonon.h").is_file():
        return False
    lib_dir = _platform_lib_dir()
    libs = {"linux-x64": ["libphonon.so"],
            "windows-x64": ["phonon.lib", "phonon.dll"],
            "osx": ["libphonon.dylib"]}[lib_dir]
    return all((AUDIO_DIR / "lib" / lib_dir / name).is_file()
               for name in libs)


def main():
    ap = argparse.ArgumentParser(
        description="Pinned Steam Audio (phonon) fetch (M9-T1, ADR-14)")
    ap.add_argument("--check", action="store_true",
                    help="verify the tree is present + version-matched; "
                         "exit 1 otherwise (fetch nothing)")
    ap.add_argument("--zip", type=Path, default=None,
                    help="use a local archive instead of downloading "
                         "(still sha256-verified)")
    ap.add_argument("--force", action="store_true",
                    help="re-extract even when the tree looks complete")
    args = ap.parse_args()

    if args.check:
        if _fetched_ok():
            print(f"fetch_audio: OK — Steam Audio {AUDIO_VERSION} in "
                  f"{AUDIO_DIR.relative_to(REPO)}")
            return 0
        fail(f"Steam Audio {AUDIO_VERSION} not fetched (or stale) in "
             f"{AUDIO_DIR.relative_to(REPO)} — run "
             f"python3 tools/fetch_audio.py")

    lib_dir = _platform_lib_dir()

    if args.zip is not None:
        archive = args.zip
        if not archive.is_file():
            fail(f"--zip path does not exist: {archive}")
    else:
        if _fetched_ok() and not args.force:
            print(f"fetch_audio: Steam Audio {AUDIO_VERSION} already "
                  f"fetched in {AUDIO_DIR.relative_to(REPO)} "
                  f"(--force to re-extract)")
            return 0
        print(f"fetch_audio: downloading Steam Audio {AUDIO_VERSION} "
              f"(181 MB) ...")
        tmp = tempfile.mkdtemp(prefix="steamaudio-fetch-")
        archive = str(Path(tmp) / f"steamaudio_{AUDIO_VERSION}.zip")
        try:
            urllib.request.urlretrieve(AUDIO_URL, archive)
            _verify_sha256(archive)
            _install(archive, lib_dir, force=args.force)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)
        return 0

    # --zip mode: verify, then install (the pin is the point — a local
    # archive is held to the same digest as a downloaded one).
    _verify_sha256(archive)
    _install(archive, lib_dir, force=args.force)
    return 0


def _install(archive, lib_dir, force):
    if _fetched_ok() and not force:
        print(f"fetch_audio: Steam Audio {AUDIO_VERSION} already fetched "
              f"in {AUDIO_DIR.relative_to(REPO)} (--force to re-extract)")
        return
    if AUDIO_DIR.exists():
        shutil.rmtree(AUDIO_DIR)
    AUDIO_DIR.mkdir(parents=True)
    _extract(archive, AUDIO_DIR, lib_dir)
    # VERSION is written LAST: it is the commit marker (an interrupted
    # fetch leaves no VERSION, so --check fails and the next run
    # re-fetches) and the CI cache-key input.
    (AUDIO_DIR / "VERSION").write_text(AUDIO_VERSION + "\n")
    n_files = sum(1 for p in AUDIO_DIR.rglob("*") if p.is_file())
    print(f"fetch_audio: Steam Audio {AUDIO_VERSION} extracted to "
          f"{AUDIO_DIR.relative_to(REPO)} ({n_files} files, "
          f"lib/{lib_dir})")
    if sys.platform == "win32":
        # M9-T8 portability pass: MSVC has no rpath — the loader finds
        # phonon.dll beside the executable or on PATH. CMake-built tests
        # get the POST_BUILD copy automatically (CMakeLists.txt); a
        # Goose-built program needs the lib dir on PATH (or the DLLs
        # beside the goose sidecar) — docs/arch/audio.md.
        print("fetch_audio: Windows DLL placement — phonon.dll must be "
              "beside each executable or on PATH. CMake-built tests get "
              "it automatically; for Goose-built programs add "
              f"{(AUDIO_DIR / 'lib' / lib_dir)} to PATH (or copy the "
              "DLLs beside the goose sidecar) — docs/arch/audio.md "
              "'Portability & deployment'.")


if __name__ == "__main__":
    sys.exit(main())