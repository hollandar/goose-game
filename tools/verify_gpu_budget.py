#!/usr/bin/env python3
"""verify_gpu_budget.py — the R-NF-2 memory-budget gate (M8-T6).

PLAN M8-T6 test criterion: "the reference scene stays within the 2 GB
GPU budget." The reference scene is R-NF-1's: the 200-skinned-character
crowd that tools/bench/bench.goose builds (the committed bench fixture,
~1.96M tris + 8 shadow-casting props + IBL/shadow/post passes at 1080p).

The measurement is render::memory_stats — the engine's cumulative
device-byte counter, a conservative peak bound (steady-state frames
allocate nothing: R-REN-11 / test/unit/220_render_mem_loop gate zero
churn in-suite). It is engine bookkeeping, not a driver query, so the
number is honest on any Vulkan device — llvmpipe/lavapipe included —
which is what makes the check CI-able.

Default mode: run the bench (--frames=2 --warmup=0 — the budget is a
setup-peak property; the measured frames only prove the counter holds)
and check vram_bytes <= 2 GiB. --json=PATH checks an existing bench
result instead (a hardware run that should not re-measure).

Usage:
    python3 tools/verify_gpu_budget.py                      # run + check
    python3 tools/verify_gpu_budget.py --json PATH          # check only
    python3 tools/verify_gpu_budget.py --budget-bytes N     # override ceiling

Exit 0 = within budget; 1 = over budget / bench failed / JSON malformed.
"""

import argparse
import json
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
BENCH = REPO / "tools" / "bench" / "bench.goose"
DEFAULT_JSON = REPO / "build" / "bench-budget.json"
# R-NF-2: "reference scene fits in <= 2 GB GPU memory". GiB — the
# generous reading; the measured peak (docs/perf/m7-t2.md: 65.0 MiB)
# is ~33x under either reading, so the unit choice is not load-bearing.
BUDGET_BYTES = 2 * 1024 * 1024 * 1024


def fail(msg: str) -> int:
    print(f"FAIL {msg}")
    return 1


def check_json(path: Path, budget: int) -> int:
    try:
        data = json.loads(path.read_text())
    except (OSError, ValueError) as e:
        return fail(f"cannot read bench JSON {path}: {e}")
    for key in ("vram_bytes", "chars", "mode"):
        if key not in data:
            return fail(f"bench JSON {path} lacks '{key}' — not a bench "
                        f"result?")
    vram = int(data["vram_bytes"])
    mib = vram / (1024 * 1024)
    print(f"device mode: {data['mode']} · {data['chars']} chars · "
          f"{data['width']}x{data['height']} · "
          f"{data['frames']} frames (+{data['warmup']} warmup)")
    print(f"peak device memory: {vram} bytes ({mib:.1f} MiB) · budget "
          f"{budget} bytes ({budget / (1024 * 1024):.0f} MiB)")
    if vram > budget:
        return fail(f"R-NF-2 budget exceeded: {mib:.1f} MiB > "
                    f"{budget / (1024 * 1024):.0f} MiB")
    print(f"R-NF-2: within budget ({mib:.1f} MiB of "
          f"{budget / (1024 * 1024):.0f} MiB)")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(
        description="R-NF-2 GPU-memory budget gate (M8-T6)")
    ap.add_argument("--json", type=Path, default=None,
                    help="check an existing bench result instead of "
                         "running the bench")
    ap.add_argument("--budget-bytes", type=int, default=BUDGET_BYTES,
                    help=f"ceiling in bytes (default {BUDGET_BYTES})")
    ap.add_argument("--frames", type=int, default=2,
                    help="measured frames for the run (default 2)")
    ap.add_argument("--warmup", type=int, default=0,
                    help="warmup frames for the run (default 0)")
    args = ap.parse_args()

    if args.json is not None:
        return check_json(args.json, args.budget_bytes)

    DEFAULT_JSON.parent.mkdir(parents=True, exist_ok=True)
    cmd = ["goose", "run", str(BENCH), "--",
           f"--frames={args.frames}", f"--warmup={args.warmup}",
           f"--json={DEFAULT_JSON}"]
    print("running:", " ".join(cmd))
    proc = subprocess.run(cmd, cwd=REPO, timeout=3600)
    if proc.returncode != 0:
        return fail(f"bench exited {proc.returncode}")
    return check_json(DEFAULT_JSON, args.budget_bytes)


if __name__ == "__main__":
    sys.exit(main())