#!/usr/bin/env python3
"""verify_tutorial.py — the M7-T5 test criterion, scripted.

PLAN M7-T5 test: "Guide executed end-to-end (by a fresh reviewer or
scripted checklist); each step's branch builds."

For each companion branch tutorial/step-1 .. tutorial/step-5: create a
throwaway worktree at the branch, run `goose check` + `goose build` on
examples/tutorial/game.goose there, and assert the executable. The
engine package is byte-identical across the branches (content-keyed
cache), so only the tutorial program recompiles — the whole sweep is a
couple of minutes with a warm cache, and the worktrees keep the branches
themselves untouched.

The guide's end-to-end execution is the fresh-reviewer half of the
criterion (interactive: run each step, hit the checkpoints in
TUTORIAL.md); this script is the scripted half (every branch builds).
docs/checklists/m7-t5-tutorial.md records both.

Usage:
  python3 tools/verify_tutorial.py            # all five branches
  python3 tools/verify_tutorial.py --keep     # keep the worktrees
  python3 tools/verify_tutorial.py step-2     # just one branch
"""

import argparse
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
PY = sys.executable

BRANCHES = [f"tutorial/step-{n}" for n in range(1, 6)]
GAME = "examples/tutorial/game.goose"


def run(cmd, cwd):
    r = subprocess.run(cmd, cwd=str(cwd), capture_output=True, text=True)
    return r


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--keep", action="store_true",
                    help="keep the worktrees (prints their paths)")
    ap.add_argument("steps", nargs="*", choices=[f"step-{n}" for n in
                                                 range(1, 6)],
                    help="verify only these steps (default: all)")
    args = ap.parse_args()

    branches = ([f"tutorial/{s}" for s in args.steps] if args.steps
                else BRANCHES)

    for tool in ("git", "goose"):
        if shutil.which(tool) is None:
            print(f"{tool} is not on PATH — this script needs it",
                  file=sys.stderr)
            return 1

    # The branches must exist locally (they ship with the repo once
    # pushed; a fresh clone needs them fetched):
    #   git fetch origin 'refs/heads/tutorial/*:refs/heads/tutorial/*'
    missing = [b for b in branches
               if run(["git", "rev-parse", "--verify", b], REPO).returncode
               != 0]
    if missing:
        print("missing branches: " + ", ".join(missing), file=sys.stderr)
        print("a fresh clone needs them fetched:", file=sys.stderr)
        print("  git fetch origin "
              "'refs/heads/tutorial/*:refs/heads/tutorial/*'",
              file=sys.stderr)
        return 1

    tmp = Path(tempfile.mkdtemp(prefix="tutorial-verify-"))
    results = []
    total_t0 = time.monotonic()
    try:
        for branch in branches:
            name = branch.rsplit("/", 1)[-1]
            wt = tmp / name
            t0 = time.monotonic()
            print(f"== {branch}")
            r = run(["git", "worktree", "add", "--detach", str(wt),
                     branch], REPO)
            if r.returncode != 0:
                print((r.stdout + r.stderr).strip(), file=sys.stderr)
                results.append((branch, False, "worktree add failed"))
                continue
            try:
                # Compile check first (fast, precise errors), then the
                # real criterion: the executable.
                for cmd, label in ((["goose", "check", GAME], "check"),
                                   (["goose", "build", GAME], "build")):
                    r = run(cmd, wt)
                    if r.returncode != 0:
                        out = ((r.stdout or "") + (r.stderr or "")).strip()
                        print(f"   {label} FAILED:\n" +
                              "\n".join("   | " + l for l in
                                        out.splitlines()[-12:]),
                              file=sys.stderr)
                        results.append((branch, False, f"{label} failed"))
                        break
                else:
                    exe = wt / "examples" / "tutorial" / "game"
                    if not exe.exists():
                        results.append((branch, False, "no executable"))
                        print(f"   FAIL: no executable at {exe}",
                              file=sys.stderr)
                    else:
                        dt = time.monotonic() - t0
                        results.append((branch, True, f"{dt:.1f}s"))
                        print(f"   ok — check + build ({dt:.1f}s)")
            finally:
                if not args.keep:
                    run(["git", "worktree", "remove", "--force", str(wt)],
                        REPO)
                else:
                    print(f"   kept: {wt}")
    finally:
        if not args.keep:
            shutil.rmtree(tmp, ignore_errors=True)
        # Prune worktree bookkeeping the removals may have left behind.
        run(["git", "worktree", "prune"], REPO)

    total = time.monotonic() - total_t0
    print(f"\n{'branch':18s} {'result'}")
    for branch, ok, note in results:
        print(f"{branch:18s} {'PASS' if ok else 'FAIL':4s}  {note}")
    ok_all = all(ok for _, ok, _ in results)
    print(f"\nverify_tutorial: {'PASS' if ok_all else 'FAIL'} "
          f"({total:.0f}s total)")
    return 0 if ok_all else 1


if __name__ == "__main__":
    sys.exit(main())