#!/usr/bin/env python3
"""verify_fresh_clone.py — the M7-T4 test criteria, scripted.

PLAN M7-T4 test: "Fresh-clone build follows README exactly (scripted
where possible); `goose build examples/05_game` works from clean
cache." Plus the install-instructions verification: "path import + git
import verified from a clean machine" (R-NF-6: no manual dependency
hunting — every dependency here is fetched by the tools, none by hand).

Default mode — steps against a FRESH CLONE of this repo (a clone
carries committed state only, so a green run proves the tree is
self-sufficient):

  1. clone          git clone <repo> <tmp>/engine-clone
  2. shaders        python3 tools/build_shaders.py (the README shader
                    step; proves the pinned-slangc fetch from scratch)
                    then --check (the drift gate, on the fresh tree)
  3. native         cmake --preset dev && cmake --build --preset dev
                    (README "Build" §1 — the standalone native build)
   3c. audio gate   ctest -R audio (M9-T8's CI fixture): the clone
                    carries no tools/steamaudio (phonon is the opt-in
                    fetch, gitignored), so this is the FALLBACK shape's
                    audio suite on Linux — the degradation R-AUDIO-13
                    requires, gated on a clean machine (the windows job
                    gates audio_spatial on its fallback shape; the linux
                    job's ctest gates the phonon shape)
  4. demo           goose run examples/00_triangle/game.goose (README
                    §2 — headless; golden.ppm must land)
  5. clean-cache    GOOSE_HOME=<fresh empty dir> goose build
     build             examples/05_game/game.goose — the spec criterion:
                    no cached packages, runtime or native parts; the
                    executable must appear beside the root file
  6. path import    a game OUTSIDE the repo declaring
                    `import engine from "../engine-clone";` — goose
                    build (the install instructions' path form)

--git-import URL@REF mode — step 7 alone, its own clean GOOSE_HOME:
a game declaring `import engine from "URL@REF";` — goose build. This
is the git form of the install instructions; locally URL can be a
file:// bare repo (the fetch-and-build mechanics proof); CI points it
at the real github URL once the release tag is on origin (ci.yml gates
the step on `git ls-remote --tags`).

Exit 0 only when every selected step passes. The script leaves the
repo untouched (all writes land in temp dirs; --keep keeps them for
inspection). Run it on a quiet tree — the clone reflects COMMITTED
state, so uncommitted work is (correctly) invisible to it.

Timing note: R-NF-6 budgets a fresh clone at <= 10 min on a 4-core
machine; this script prints per-step and total wall time so CI can
annotate it. The gate is correctness (the build succeeds following the
README); the budget is tracked, not hard-failed (FetchContent network
variance would make a strict cut flaky).
"""

import argparse
import os
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
PY = sys.executable

MYGAME = """// M7-T4 path-import smoke (tools/verify_fresh_clone.py step 6).
import engine from "{engine_rel}";

fn main() {{
    guard engine::init(engine::default_config()) else {{ return; }}
    engine::shutdown();
}}
"""

GITGAME = """// M7-T4 git-import gate (tools/verify_fresh_clone.py --git-import).
import engine from "{source}";

fn main() {{
    guard engine::init(engine::default_config()) else {{ return; }}
    engine::shutdown();
}}
"""


def fail(step: str, r) -> None:
    out = ((r.stdout or "") + (r.stderr or "")).strip().splitlines()
    print(f"FAIL: {step} (exit {r.returncode})")
    for line in out[-15:]:
        print(f"  | {line}")
    sys.exit(1)


def step(name: str, cmd, cwd, env=None, timeout=2400):
    """Run one verification step; returns the exit code (124 timeout)."""
    t0 = time.monotonic()
    print(f"== {name}")
    print(f"   $ (cwd={cwd}) {' '.join(cmd)}")
    merged = dict(os.environ)
    if env:
        merged.update(env)
    try:
        r = subprocess.run(cmd, cwd=str(cwd), env=merged,
                           capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        print(f"FAIL: {name} — timeout after {timeout}s")
        sys.exit(1)
    except FileNotFoundError as e:
        print(f"FAIL: {name} — missing tool: {e}")
        sys.exit(1)
    dt = time.monotonic() - t0
    if r.returncode != 0:
        fail(name, r)
    tail = [l for l in (r.stdout or "").strip().splitlines() if l.strip()]
    for line in tail[-3:]:
        print(f"   | {line}")
    print(f"   ok ({dt:.1f}s)")
    return dt


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--repo", default=str(REPO),
                    help="repo to clone (default: this repo's root)")
    ap.add_argument("--git-import", metavar="URL@REF",
                    help="run ONLY the git-import step against this "
                         "source (e.g. file:///tmp/x.git@v0.1 or a "
                         "github.com/owner/repo@v0.1 URL)")
    ap.add_argument("--keep", action="store_true",
                    help="keep the temp dirs (prints the path)")
    args = ap.parse_args()

    for tool in ("git", "goose", "cmake"):
        if shutil.which(tool) is None:
            print(f"{tool} is not on PATH — this script needs it",
                  file=sys.stderr)
            return 1

    tmp = Path(tempfile.mkdtemp(prefix="fresh-clone-"))
    total_t0 = time.monotonic()
    print(f"fresh-clone verify — temp dir: {tmp}"
          + ("" if not args.keep else " (kept: --keep)"))

    if args.git_import:
        # Step 7 only: the git form of the install instructions, from a
        # clean GOOSE_HOME (clean-machine proof).
        gamedir = tmp / "gitgame"
        gamedir.mkdir()
        (gamedir / "game.goose").write_text(
            GITGAME.format(source=args.git_import))
        gh = tmp / "gh-git"
        t0 = time.monotonic()
        r = subprocess.run(["goose", "build", "game.goose"],
                           cwd=str(gamedir),
                           env={**os.environ, "GOOSE_HOME": str(gh)},
                           capture_output=True, text=True, timeout=2400)
        dt = time.monotonic() - t0
        if r.returncode != 0:
            fail("7. git-import build", r)
        exe = gamedir / "game"
        if not exe.exists():
            print(f"FAIL: git-import built no executable at {exe}")
            sys.exit(1)
        print(f"   ok — {args.git_import} fetched + built ({dt:.1f}s)")
    else:
        # Steps 1-6: the README walkthrough from a fresh clone.
        clone = tmp / "engine-clone"
        step("1. fresh clone (committed state only)",
             ["git", "clone", os.path.abspath(args.repo), str(clone)],
             tmp, timeout=600)

        step("2. shader build + drift gate (README shader step)",
             [PY, "tools/build_shaders.py"], clone)
        step("2b. shader drift gate (--check)",
             [PY, "tools/build_shaders.py", "--check"], clone)

        step("3. native build (README Build §1)",
             ["cmake", "--preset", "dev"], clone, timeout=1200)
        step("3b. native build",
             ["cmake", "--build", "--preset", "dev", "-j", "4"], clone,
             timeout=1800)

        # M9-T8's CI fixture: the fallback-shape audio suite. The clone
        # carries no tools/steamaudio (gitignored — phonon is the opt-in
        # fetch), so the dev-preset build above is the FALLBACK shape and
        # this gates R-AUDIO-13's degradation on a clean Linux machine
        # (the linux job's ctest gates the phonon shape; the windows job
        # gates audio_spatial on its fallback shape). The test binaries
        # are already built (step 3b) — this is seconds, not minutes.
        step("3c. fallback-shape audio gate (no phonon — R-AUDIO-13)",
             ["ctest", "--test-dir", "build/dev", "-R", "audio",
              "--output-on-failure"], clone, timeout=600)

        step("4. demo run (README Build §2 — headless)",
             ["goose", "run", "examples/00_triangle/game.goose"], clone)
        if not (clone / "golden.ppm").exists():
            print(f"FAIL: demo produced no golden.ppm in {clone}")
            return 1

        gh_clean = tmp / "gh-clean"
        step("5. goose build 05_game — CLEAN GOOSE_HOME (spec criterion)",
             ["goose", "build", "examples/05_game/game.goose"], clone,
             env={"GOOSE_HOME": str(gh_clean)}, timeout=2400)
        exe = clone / "examples" / "05_game" / "game"
        if not exe.exists():
            print(f"FAIL: clean-cache build produced no {exe}")
            return 1

        mygame = tmp / "mygame"
        mygame.mkdir()
        (mygame / "game.goose").write_text(MYGAME.format(
            engine_rel="../engine-clone"))
        step("6. path-import game build (install instructions, path form)",
             ["goose", "build", "game.goose"], mygame,
             env={"GOOSE_HOME": str(gh_clean)}, timeout=2400)
        if not (mygame / "game").exists():
            print(f"FAIL: path-import build produced no {mygame}/game")
            return 1

    total = time.monotonic() - total_t0
    print(f"\nfresh-clone verify: PASS (total {total:.0f}s"
          + (" — R-NF-6 budget: 600s" if not args.git_import else "")
          + ")")
    if not args.keep:
        shutil.rmtree(tmp, ignore_errors=True)
    else:
        print(f"artifacts kept at {tmp}")
    return 0


if __name__ == "__main__":
    sys.exit(main())