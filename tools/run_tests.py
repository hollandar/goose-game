#!/usr/bin/env python3
"""Engine test runner (M0-T3, DESIGN.md §17).

Discovers Goose test programs under test/unit/*/ and test/integration/*/,
runs each with `goose run`, checks the exit status, compares stdout against
the test's expected.txt when present, and archives stdout/stderr logs plus
any PNG screenshots under build/test-results/<name>/.

A device-dependent test whose first stdout line starts with "SKIP"
(no Vulkan device / no headless surface on this machine) exits 0 and is
reported as a skip: pass-with-note, no expected.txt compare (M1-T7-R).

A test directory holds:
    game.goose     — the program (root file; may import the engine package)
    expected.txt   — optional; exact stdout to compare against
    *.png          — optional; archived as artifacts (golden-image compares
                     land with M1's screenshot tests)

Usage:
    python3 tools/run_tests.py [-v] [--filter SUBSTR] [--list]

Exits 0 when every test passes, 1 otherwise. Native shim units are ctest's
job (ctest --test-dir build/ci); this runner covers the Goose side.
"""

import argparse
import shutil
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RESULTS = ROOT / "build" / "test-results"
TIMEOUT_S = 300  # a Goose test that needs longer is a windowed test (Xvfb)


def discover(filter_substr: str | None) -> list[Path]:
    tests = sorted(p.parent for p in ROOT.glob("test/*/*/game.goose"))
    if filter_substr:
        tests = [t for t in tests if filter_substr in t.name]
    return tests


def run_one(test_dir: Path) -> tuple[str, str]:
    """Runs one test; status is "pass", "skip" or "fail" plus a detail."""
    name = test_dir.relative_to(ROOT / "test").as_posix().replace("/", "__")
    out_dir = RESULTS / name
    if out_dir.exists():
        shutil.rmtree(out_dir)
    out_dir.mkdir(parents=True)

    t0 = time.monotonic()
    try:
        proc = subprocess.run(
            ["goose", "run", str(test_dir / "game.goose")],
            cwd=ROOT, capture_output=True, text=True, timeout=TIMEOUT_S,
        )
    except subprocess.TimeoutExpired:
        return "fail", f"TIMEOUT after {TIMEOUT_S}s"
    dt = time.monotonic() - t0

    (out_dir / "stdout.txt").write_text(proc.stdout)
    (out_dir / "stderr.txt").write_text(proc.stderr)
    for png in sorted(test_dir.glob("*.png")):
        shutil.copy2(png, out_dir / png.name)

    if proc.returncode != 0:
        return "fail", f"exit {proc.returncode} ({dt:.1f}s)\n" + \
            "\n".join("  | " + l for l in proc.stderr.splitlines()[-15:])

    # SKIP contract (M1-T7-R): the test's device-dependent half could not
    # run here and said so on the first stdout line (exit 0). Report as a
    # skip — pass-with-note, expected.txt is not compared.
    lines = proc.stdout.strip().splitlines()
    if lines and lines[0].startswith("SKIP"):
        return "skip", f"{lines[0]} ({dt:.1f}s)"

    expected = test_dir / "expected.txt"
    if expected.exists():
        want = expected.read_text().rstrip("\n").splitlines()
        got = proc.stdout.rstrip("\n").splitlines()
        diff = []
        for i in range(max(len(want), len(got))):
            w = want[i] if i < len(want) else None
            g = got[i] if i < len(got) else None
            if w != g:
                diff.append(f"  line {i + 1}: want {w!r}, got {g!r}")
        if diff:
            return "fail", "stdout differs from expected.txt\n" + \
                "\n".join(diff[:10])

    return "pass", f"ok ({dt:.1f}s)"


def build_shaders() -> bool:
    """Ensure shaders/spv/ + render_bindings.goose are current before any
    Goose compile: render.goose embeds the triangle SPIR-V at compile time
    (embed_file), so a missing/stale spv/ breaks every test that imports the
    engine package. build_shaders.py is idempotent and fetches the pinned
    slangc on first run (tools/slang/, gitignored)."""
    try:
        proc = subprocess.run(
            [sys.executable, str(ROOT / "tools" / "build_shaders.py")],
            cwd=ROOT, capture_output=True, text=True, timeout=600,
        )
    except subprocess.TimeoutExpired:
        print("shader build timed out (600s)", file=sys.stderr)
        return False
    if proc.returncode != 0:
        print("shader build failed:\n" + proc.stdout + proc.stderr,
              file=sys.stderr)
        return False
    return True


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("-v", "--verbose", action="store_true",
                    help="print each test's stdout on success too")
    ap.add_argument("--filter", metavar="SUBSTR",
                    help="only run tests whose name contains SUBSTR")
    ap.add_argument("--list", action="store_true", help="list tests and exit")
    args = ap.parse_args()

    tests = discover(args.filter)
    if args.list:
        for t in tests:
            print(t.relative_to(ROOT))
        return 0
    if not tests:
        print("no tests found under test/", file=sys.stderr)
        return 1

    # Shaders first: embed_file reads shaders/spv/ at Goose compile time
    # (M0-T9). Fail fast with the build output instead of a wall of
    # import/compile errors from every engine-importing test.
    if not build_shaders():
        return 1

    passed = failed = skipped = 0
    for t in tests:
        status, detail = run_one(t)
        label = t.relative_to(ROOT)
        name = t.relative_to(ROOT / "test").as_posix().replace("/", "__")
        if status == "pass":
            passed += 1
            print(f"PASS {label} — {detail}")
            if args.verbose:
                for line in (RESULTS / name / "stdout.txt").read_text().splitlines():
                    print(f"  | {line}")
        elif status == "skip":
            skipped += 1
            print(f"SKIP {label} — {detail}")
        else:
            failed += 1
            print(f"FAIL {label} — {detail}")

    print(f"\n{passed} passed, {failed} failed, {skipped} skipped, "
          f"{passed + failed + skipped} total"
          f" · artifacts in {RESULTS.relative_to(ROOT)}/")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())