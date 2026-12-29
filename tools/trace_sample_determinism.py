#!/usr/bin/env python3
"""Find the first divergent frame in repeated headless 05_game runs."""

from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys


TRACE_RE = re.compile(r"^TRACE (.+)$", re.MULTILINE)


def run_once() -> dict[int, str]:
    env = os.environ.copy()
    env["GOOSE_SAMPLE_TRACE"] = "1"
    proc = subprocess.run(
        ["goose", "run", "examples/05_game/game.goose"],
        text=True,
        capture_output=True,
        env=env,
        check=False,
    )
    if proc.returncode != 0:
        sys.stderr.write(proc.stdout)
        sys.stderr.write(proc.stderr)
        raise SystemExit(f"goose run failed with exit code {proc.returncode}")
    trace = {}
    for payload in TRACE_RE.findall(proc.stdout):
        fields = payload.split()
        if not fields:
            continue
        trace[int(fields[0])] = payload
    if not trace:
        raise SystemExit("no TRACE lines found; set GOOSE_SAMPLE_TRACE=1")
    return trace


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--runs", type=int, default=5)
    args = parser.parse_args()
    if args.runs < 2:
        parser.error("--runs must be at least 2")

    baseline = run_once()
    print(f"baseline: {len(baseline)} traced frames")
    for run in range(2, args.runs + 1):
        current = run_once()
        frames = sorted(set(baseline) | set(current))
        for frame in frames:
            if baseline.get(frame) != current.get(frame):
                print(f"first divergence: run {run}, frame {frame}")
                print(f"  baseline: {baseline.get(frame, '<missing>')}")
                print(f"  run {run}: {current.get(frame, '<missing>')}")
                return 1
        print(f"run {run}: identical")
    print("PASS: all traced runs are identical")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
