#!/usr/bin/env python3
"""release.py — cut an engine release (M7-T4, R-NF-6).

What it does:
  1. verifies the tree is releasable — `git status --porcelain` empty
     (a release must come from committed state; the git tag IS the
     artifact consumers fetch);
  2. reads the version from src/include/eng_core.h — the single source
     of truth (engine::version() reports the same bytes);
  3. runs the cheap release-relevant gates: the shader drift gate
     (build_shaders.py --check — proves the committed shaders/spv/ is
     current, which matters because git-imported packages embed it),
     doc-lint, and the API-docs drift gate;
  4. packages the engine: dist/goose-engine-v<maj>.<min>.tar.gz + .zip
     — the Goose package exactly as a git import fetches it (root
     modules + sidecar + CMakeLists + src/ + vendored deps +
     shaders/passes + shaders/spv + the regen tools), minus the
     repo-only parts (examples/, test/, docs/, .github/, PLAN/REQUIRE-
     MENTS/DESIGN). A path-import user extracts it and writes
     `import engine from "../engine";` — the top directory is
     deliberately version-independent so the line never changes;
  5. packages the sample game: dist/goose-sample-game-v<maj>.<min>
     .tar.gz + .zip — goose-sample-game/ holding engine/ +
     examples/05_game/ side by side, with the game's import line
     patched to "../../engine". 05_game's asset paths are CWD-relative
     ("examples/05_game/level.scene"), so the README's run line keeps
     the archive's own layout: extract, `cd goose-sample-game`,
     `goose run examples/05_game/game.goose`;
  6. writes dist/SHA256SUMS and prints the exact tag/push commands and
     the install lines users write.

It never tags and never pushes — those are git-state mutations the
releaser does deliberately; the printed commands are exact.

Tag scheme (see README "Releases"):
  v<major>.<minor> (e.g. v0.1) — an annotated tag tracking the minor
  line; patch releases move the tag (Goose's package docs: tags may
  move, pin a commit for reproducibility). The tag's major.minor must
  match ENGINE_VERSION_MAJOR/MINOR in eng_core.h.

Usage:
  python3 tools/release.py             # gates + archives + instructions
  python3 tools/release.py --skip-gates  # iteration only — no release
  python3 tools/release.py --out DIR   # archive destination (default dist/)
"""

import argparse
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tarfile
import zipfile
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
PY = sys.executable

ENGINE_TOP = "engine"          # archive top dir — version-independent on
SAMPLE_TOP = "goose-sample-game"  # purpose: the import line never changes
SAMPLE_GAME = "examples/05_game"
# 05_game's root-file import, in-repo form -> packaged form (engine/ is
# a sibling of examples/ one level up from the archive root).
SAMPLE_IMPORT_OLD = 'import engine from "../..";'
SAMPLE_IMPORT_NEW = 'import engine from "../../engine";'


def fail(msg: str) -> None:
    sys.stdout.flush()  # keep the stdout/stderr interleaving readable
    print(f"release: {msg}", file=sys.stderr)
    sys.exit(1)


def run(cmd, cwd=REPO):
    print(f"  $ {' '.join(cmd)}")
    r = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True)
    if r.returncode != 0:
        print((r.stdout or "") + (r.stderr or ""), file=sys.stderr)
        fail(f"command failed (exit {r.returncode}): {' '.join(cmd)}")
    return r.stdout


def read_version():
    """(major, minor, patch) from src/include/eng_core.h — the source of
    truth engine::version() reports."""
    text = (REPO / "src" / "include" / "eng_core.h").read_text()
    got = {}
    for part in ("MAJOR", "MINOR", "PATCH"):
        m = re.search(rf"#define ENGINE_VERSION_{part}\s+(\d+)", text)
        if not m:
            fail(f"ENGINE_VERSION_{part} not found in eng_core.h")
        got[part] = int(m.group(1))
    return got["MAJOR"], got["MINOR"], got["PATCH"]


def check_tree():
    """A release packages committed state — the tree must be clean."""
    r = subprocess.run(["git", "status", "--porcelain"], cwd=REPO,
                       capture_output=True, text=True)
    if r.returncode != 0:
        fail("git status failed")
    if r.stdout.strip():
        fail("working tree is not clean — commit (or stash) before "
             "releasing:\n" + r.stdout)
    branch = subprocess.run(["git", "rev-parse", "--abbrev-ref", "HEAD"],
                            cwd=REPO, capture_output=True, text=True).stdout.strip()
    if branch != "main":
        print(f"release: NOTE — releasing from '{branch}', not 'main' "
              "(the tag must land on the branch you push)")


def run_gates():
    """The release-relevant gates (cheap ones; the heavy suites are CI's
    job — a release from a green main is the normal path)."""
    print("gates:")
    run([PY, "tools/build_shaders.py", "--check"])
    run([PY, "tools/doc_lint.py"])
    run([PY, "tools/gen_api.py", "--check"])
    run([PY, "tools/check_traceability.py"])


def engine_files():
    """The engine package payload — everything a consumer's `goose
    build` touches, nothing repo-only. Mirrors what a git import
    fetches, minus examples/test/docs/CI (the sample archive ships the
    one example users need)."""
    files = []
    files += sorted(REPO.glob("*.goose"))          # entry + all modules
    files += [REPO / n for n in ("engine.build", "CMakeLists.txt",
                                 "README.md", "LICENSE")]
    for d in ("src", "third_party", "vendor"):     # shims + vendored deps
        root = REPO / d
        if not root.is_dir():
            fail(f"{d}/ missing — package layout changed?")
        files += sorted(p for p in root.rglob("*") if p.is_file())
    files += sorted((REPO / "shaders" / "passes").glob("*.slang"))
    files += sorted((REPO / "shaders" / "spv").glob("*.spv"))  # embedded!
    files += [REPO / "tools" / n for n in
              ("build_shaders.py", "gen_reflection.py")]  # regen flow
    for p in files:
        if not p.exists():
            fail(f"missing package file: {p.relative_to(REPO)}")
    return files


def sample_readme(version):
    return f"""# Sample game — engine v{version}

This archive is self-contained: the engine package (`engine/`) sits
beside the sample game (`examples/05_game/`), and the game's import
line points at it by path. Nothing to configure.

## Run it

From THIS directory (the game's asset paths are relative to it):

    goose run examples/05_game/game.goose

or build an executable first:

    goose build examples/05_game/game.goose && ./examples/05_game/game

Requirements: Goose v2026.6+ on PATH, git, CMake, a C compiler
(`goose toolchain` shows what it picks); a Vulkan runtime is used when
present, the run degrades gracefully without one. First build takes a
few minutes (fetches/builds Jolt + the engine's native layer under
`~/.goose`); later builds are cached.

## What it is

The M5 exit-criterion sample: a first-person character over the physics
stack, collectible pickups scored through the event bus, a
hinge-seesaw puzzle prop, an action-driven flashlight, a save/reload
world workflow, and the ImGui editor panels. The in-repo twin lives at
`examples/05_game` of https://github.com/hollandar/goose-game (see its
README for the git-import form of the engine dependency).
"""


def stage_sample(tmp: Path):
    """Assemble the sample archive tree: SAMPLE_TOP/{engine/,
    examples/05_game/, SAMPLE-README.md} with the game's import line
    patched (anchor must match exactly once — a release script must not
    guess)."""
    top = tmp / SAMPLE_TOP
    # The engine package rides along, so the sample is self-contained
    # (no git, no second download).
    shutil.copytree(tmp / ENGINE_TOP, top / "engine")
    game = top / SAMPLE_GAME / "game.goose"
    game.parent.mkdir(parents=True, exist_ok=True)
    src = (REPO / SAMPLE_GAME / "game.goose").read_text()
    n = src.count(SAMPLE_IMPORT_OLD)
    if n != 1:
        fail(f'{SAMPLE_GAME}/game.goose: import anchor occurs {n}x '
             f"(expected 1): {SAMPLE_IMPORT_OLD!r}")
    game.write_text(src.replace(SAMPLE_IMPORT_OLD, SAMPLE_IMPORT_NEW, 1))
    # The game embeds files by path (embed_file resolves relative to
    # game.goose's directory) — carry every referenced file into the
    # sample tree at the same relative location, so the archive
    # compiles as-is (05_game embeds a glTF fixture that lives under
    # test/ in the repo).
    for m in re.finditer(r'embed_file\(\s*"([^"]+)"\s*\)', src):
        rel = m.group(1)
        ef_src = REPO / SAMPLE_GAME / rel
        if not ef_src.is_file():
            fail(f'{SAMPLE_GAME}/game.goose embeds "{rel}" — not found '
                 f"at {ef_src}")
        dst = top / os.path.normpath(os.path.join(SAMPLE_GAME, rel))
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(ef_src, dst)
    for name in ("level.scene", "bindings.json", "config.json",
                 "golden_hash_linux.txt", "golden_hash_windows.txt"):
        p = REPO / SAMPLE_GAME / name
        if p.exists():
            (top / SAMPLE_GAME / name).write_bytes(p.read_bytes())
    (top / "SAMPLE-README.md").write_text(sample_readme(VERSION_STR))
    return top


def archive(tmp: Path, top_name: str, out_dir: Path, version: str):
    """tar.gz + zip of tmp/<top_name> into out_dir; returns the paths."""
    outs = []
    base = f"{'goose-engine' if top_name == ENGINE_TOP else 'goose-sample-game'}-v{version}"
    tgz = out_dir / f"{base}.tar.gz"
    with tarfile.open(tgz, "w:gz") as tf:
        for p in sorted((tmp / top_name).rglob("*")):
            if p.is_file():
                tf.add(p, arcname=str(p.relative_to(tmp)))
    zp = out_dir / f"{base}.zip"
    with zipfile.ZipFile(zp, "w", zipfile.ZIP_DEFLATED) as zf:
        for p in sorted((tmp / top_name).rglob("*")):
            if p.is_file():
                zf.write(p, arcname=str(p.relative_to(tmp)))
    outs += [tgz, zp]
    return outs


def sha256sums(paths, out_dir: Path):
    lines = []
    for p in sorted(paths):
        h = hashlib.sha256(p.read_bytes()).hexdigest()
        lines.append(f"{h}  {p.name}")
    sums = out_dir / "SHA256SUMS"
    sums.write_text("\n".join(lines) + "\n")
    return sums


def remote_import_url():
    """The git-import line's source, from origin: Goose's host form
    `github.com/<owner>/<repo>` (https or ssh origin URL, .git stripped)."""
    r = subprocess.run(["git", "remote", "get-url", "origin"], cwd=REPO,
                       capture_output=True, text=True)
    url = r.stdout.strip() if r.returncode == 0 else ""
    m = re.search(r"github\.com[:/](.+?)(?:\.git)?\s*$", url)
    return f"github.com/{m.group(1)}" if m else "<owner>/<repo>"


VERSION_STR = ""  # set in main() after the version read


def main():
    global VERSION_STR
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--out", default="dist", help="archive destination")
    ap.add_argument("--skip-gates", action="store_true",
                    help="do NOT run the gates (iteration only — a real "
                         "release runs them)")
    args = ap.parse_args()

    major, minor, patch = read_version()
    VERSION_STR = f"{major}.{minor}.{patch}"
    tag = f"v{major}.{minor}"
    out_dir = (REPO / args.out) if not os.path.isabs(args.out) else Path(args.out)
    print(f"release: engine v{VERSION_STR} — tag {tag}")

    check_tree()
    if not args.skip_gates:
        run_gates()
    else:
        print("release: NOTE — gates skipped (--skip-gates)")

    out_dir.mkdir(parents=True, exist_ok=True)
    import tempfile
    with tempfile.TemporaryDirectory(prefix="release-") as tmp:
        tmp = Path(tmp)

        # Engine archive: files under engine/ (version-independent top
        # dir — the consumer's import line never changes).
        rel = [p.relative_to(REPO) for p in engine_files()]
        eng_top = tmp / ENGINE_TOP
        for r in rel:
            dst = eng_top / r
            dst.parent.mkdir(parents=True, exist_ok=True)
            dst.write_bytes((REPO / r).read_bytes())
        archives = archive(tmp, ENGINE_TOP, out_dir,
                           f"{major}.{minor}")
        print(f"engine archive: {len(rel)} files")

        # Sample archive: engine/ + the patched sample game.
        stage_sample(tmp)
        archives += archive(tmp, SAMPLE_TOP, out_dir, f"{major}.{minor}")

    sums = sha256sums(archives, out_dir)

    imp = remote_import_url()
    print(f"""
release: done — {sums.relative_to(REPO)}

Tag and push (the tag is the artifact; push it together with main):
  git tag -a {tag} -m "engine v{VERSION_STR}"
  git push origin main {tag}

Users install the engine with either line (Goose package docs):
  import engine from "{imp}@{tag}";        // git — fetches the tag
  import engine from "../engine";          // path — extract goose-engine-{tag}.tar.gz
""")


if __name__ == "__main__":
    main()