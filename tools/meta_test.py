#!/usr/bin/env python3
"""meta_test.py — gate-injection meta-test (M7-T3, R-NF-3/5/8).

Proves the CI gates have teeth. For each gate this script injects a
known regression into the working tree, runs the gate's exact CI
command, and asserts it FAILS (non-zero exit). A gate that passes on
an injected regression is a gate that would let that class of
regression through to main — this script is how we know that isn't
the case (PLAN.md M7-T3 test criterion: "injected-regression branch
proves each gate fails when it should (meta-test)"; the injection runs
here against the working tree instead of a standing branch — same
proof, no branch to keep in sync).

Each case runs in three phases:
  1. baseline — the gate command on the clean tree must PASS (a gate
     that is already red proves nothing about the injection);
  2. injected — apply the regression, run the gate, it must FAIL;
  3. restore  — put every touched file back byte-for-byte (in-memory
     snapshots; no git dependency), plus a case-specific rebuild for
     gates that compile the tree (ctest, sanitizers).

Safety: the script never commits, never pushes, never deletes. Every
file it touches is restored from an in-memory copy in a finally block
(interrupted runs included). It records `git status --porcelain` at
start and end and fails if the end state differs — no new dirt may be
left behind. Generated artifacts the gates write (golden.ppm, build/,
build/test-results/) are gitignored and never show up there. Run it on
a quiet checkout: while a gate runs, the working tree temporarily
carries the injected regression.

Gates covered (the CI jobs that own them are cited per case):
  shader-drift   build_shaders.py --check   (linux: shader drift gate)
  shader-spv-drift build_shaders.py --check (linux: shader drift gate —
                                             committed shaders/spv/ leg)
  doc-lint       doc_lint.py                (linux: doc-lint gate)
  api-drift      gen_api.py --check         (linux: API docs drift gate)
  traceability   check_traceability.py      (linux: traceability gate —
                                             uncovered R-ID / dead proof
                                             link / stale census cases)
  goose-check    goose check <example>      (linux: goose check step)
  goose-suite    run_tests.py --filter      (linux: Goose test suite)
  ctest-core     ctest -R core              (linux: ctest step)
  golden-00      00_triangle run + verify_golden.py (linux: M0 demo)
  determinism-04 04_physics run + verify_physics_golden.py
                                                   (linux: M4 demo hash)
  asan-heap-oob  sanitizer build + ctest -R core (linux: ASan job)
  ubsan-overflow sanitizer build + ctest -R core (linux: ASan/UBSan job)

Not injectable, by design: the validation-layers-clean gate (the
--validation demo steps). Any product regression that trips a Vulkan
validation layer is UB-adjacent (misuse of handles/buffers the engine's
graceful-zero-handle convention deliberately prevents), so there is no
safe injection that produces a validation error instead of a crash.
Its teeth come from the demo's FATAL-on-error contract plus the ICD-noise
baseline (docs/checklists/m7-t3-ci-hardening.md).

Usage:
    python3 tools/meta_test.py                  # fast tier (default)
    python3 tools/meta_test.py --tier all       # fast + sanitizers
    python3 tools/meta_test.py --tier sanitizers
    python3 tools/meta_test.py --only golden-00
    python3 tools/meta_test.py --baseline-only  # phase 1 only
    python3 tools/meta_test.py --list

Exit 0 only when every selected case is PROVEN (baseline passes AND
the injected gate fails). Prereqs mirror the CI jobs: `goose` on PATH,
a Vulkan runtime (llvmpipe/lavapipe — the golden cases render; run
WITHOUT any LD_LIBRARY_PATH override so the software device is used),
python3 + cmake for the build cases (build/ci and build/asan-meta are
configured and built on demand).
"""

import argparse
import os
import shutil
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass, field
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
PY = sys.executable

# --- harness plumbing ---------------------------------------------------------


class InjectionError(RuntimeError):
    """An injection anchor did not match exactly once — the case's
    regression is stale (the file moved under it). Never guess."""


@dataclass
class Ctx:
    """Per-run context handed to every gate/restore hook."""
    tmp: Path                      # scratch dir for captured logs
    def run(self, cmd, env=None, timeout=900, stdout_to=None):
        """Run a gate command in the repo root; returns the exit code
        (124 on timeout). Output is captured; the harness prints the
        tail only when a case misbehaves. stdout_to tees stdout into a
        file (the determinism gates verify against a log file)."""
        merged = dict(os.environ)
        if env:
            merged.update(env)
        try:
            if stdout_to is not None:
                with open(stdout_to, "wb") as fh:
                    proc = subprocess.run(cmd, cwd=REPO, env=merged,
                                          stdout=fh, stderr=subprocess.PIPE,
                                          timeout=timeout)
                proc.stdout = ""
            else:
                proc = subprocess.run(cmd, cwd=REPO, env=merged,
                                      capture_output=True, text=True,
                                      timeout=timeout)
        except subprocess.TimeoutExpired:
            print(f"      TIMEOUT after {timeout}s: {' '.join(cmd)}")
            return 124
        except FileNotFoundError as e:
            print(f"      missing tool: {e}")
            return 127
        if not isinstance(getattr(proc, "stderr", None), str):
            proc.stderr = (proc.stderr or b"").decode("utf-8", "replace")
        ctx_out = (proc.stdout or "") + (proc.stderr or "")
        # Keep the tail for the report; gates are chatty on success.
        self.last_out = ctx_out
        return proc.returncode


@dataclass
class Case:
    name: str
    tier: str            # "fast" | "sanitizers"
    summary: str         # one line: what the injection does
    inject_note: str     # what to print under "inject:"
    paths: list          # files the injection touches (snapshot/restore)
    edits: list          # (path, old, new) — old must occur exactly once
    gate: object         # fn(ctx) -> exit code
    extra_files: list = field(default_factory=list)
    # (path, bytes) created during injection, removed on restore — for
    # gates that verify a directory's contents (shader-spv-drift)
    restore: object = None  # optional fn(ctx) — rebuild poisoned artifacts

# --- gate commands (mirror the CI steps exactly) ------------------------------


def gate_shader_drift(ctx: Ctx) -> int:
    # linux job: "Shader drift gate (generated tables vs committed)".
    return ctx.run([PY, "tools/build_shaders.py", "--check"])


def gate_doc_lint(ctx: Ctx) -> int:
    # linux job: "Doc-lint gate". CI adds --compile; a doc gap fails at
    # the structure stage before any example is compiled, so the plain
    # run proves the same verdict ~50x faster.
    return ctx.run([PY, "tools/doc_lint.py"])


def gate_api_drift(ctx: Ctx) -> int:
    # linux job: "API docs drift gate (docs/api vs module doc comments)".
    return ctx.run([PY, "tools/gen_api.py", "--check"])


def gate_check_boundary(ctx: Ctx) -> int:
    # linux job: "Boundary gate (public package surface: B1/B2/B3)".
    # Static text analysis (no compile, no run) — the whole-repo scan
    # costs under a second, so no --filter-style narrowing is needed.
    return ctx.run([PY, "tools/check_boundary.py"])


def gate_traceability(ctx: Ctx) -> int:
    # linux job: "Traceability gate (requirements -> proof matrix)".
    # Pure text analysis over REQUIREMENTS/PLAN/docs — sub-second.
    return ctx.run([PY, "tools/check_traceability.py"])


def gate_goose_check(ctx: Ctx) -> int:
    # linux job: "goose check (examples)" — one example is enough to
    # prove the gate; the loop over all of them adds no signal here.
    return ctx.run(["goose", "check", "examples/01_scene/game.goose"])


def gate_goose_suite(ctx: Ctx) -> int:
    # linux job: "Goose test suite". --filter keeps it to the one test
    # the injection breaks (run_tests.py matches the test dir name).
    return ctx.run([PY, "tools/run_tests.py", "--filter", "203_time"])


def _ensure_ci_build(ctx: Ctx) -> bool:
    """build/ci configured + built — ALWAYS rebuilt (incrementally),
    never just "if missing": the injection changes a .c file, and a
    stale binary would silently pass the gate (the bug this rebuild
    exists for). Configured on demand so the script works from a
    fresh clone."""
    cache = REPO / "build" / "ci" / "CMakeCache.txt"
    if not cache.exists():
        if ctx.run(["cmake", "--preset", "ci"], timeout=1800) != 0:
            return False
    return ctx.run(["cmake", "--build", "--preset", "ci", "-j", "4"],
                   timeout=1800) == 0


def gate_ctest_core(ctx: Ctx) -> int:
    # linux job: "ctest (native shim units)" — -R "^core$" keeps the
    # injection loop to the one test that covers the injected shim
    # (a bare -R core would also match jolt_core).
    if not _ensure_ci_build(ctx):
        return 99
    return ctx.run(["ctest", "--test-dir", "build/ci", "-R", "^core$",
                    "--output-on-failure"])


def restore_ci_build(ctx: Ctx) -> None:
    """Rebuild build/ci from the restored (clean) sources so a later
    gate never sees the injected object files."""
    if (REPO / "build" / "ci" / "CMakeCache.txt").exists():
        ctx.run(["cmake", "--build", "--preset", "ci", "-j", "4"],
                timeout=1800)


def gate_golden_00(ctx: Ctx) -> int:
    # linux job: "M0 demo — headless render + golden screenshot".
    if ctx.run(["goose", "run", "examples/00_triangle/game.goose"]) != 0:
        return 1
    return ctx.run([PY, "tools/verify_golden.py", "golden.ppm",
                    "--width", "1280", "--height", "720"])


def gate_determinism_04(ctx: Ctx) -> int:
    # linux job: "M4 demo — headless physics run + determinism hash".
    log = ctx.tmp / "physics_run.log"
    if ctx.run(["goose", "run", "examples/04_physics/game.goose"],
               stdout_to=str(log), timeout=1200) != 0:
        return 1
    return ctx.run([PY, "tools/verify_physics_golden.py", "golden.ppm",
                    str(log), "examples/04_physics/golden_hash.txt",
                    "--width", "1280", "--height", "720"])


# --- sanitizer tier -----------------------------------------------------------
#
# Both cases share one minimal sanitizer build (build/asan-meta): the
# same flags the linux job's ASan step uses (address+undefined, frame
# pointers), GLFW off (test_core needs no windowing), target test_core
# only. Leak detection stays OFF — the proof is that the sanitizers
# abort on the injected error, not on leak policy (the CI job owns
# leak policy with its suppressions file).

ASAN_META = "build/asan-meta"
ASAN_ENV = {
    "ASAN_OPTIONS": "detect_leaks=0",
    "UBSAN_OPTIONS": "halt_on_error=1:print_stacktrace=1",
}


def _ensure_asan_build(ctx: Ctx) -> bool:
    cache = REPO / ASAN_META / "CMakeCache.txt"
    if not cache.exists():
        cfg = ["cmake", "-S", ".", "-B", ASAN_META,
               "-DCMAKE_BUILD_TYPE=Debug",
               "-DCMAKE_C_FLAGS=-fsanitize=address,undefined "
               "-fno-omit-frame-pointer",
               "-DCMAKE_CXX_FLAGS=-fsanitize=address,undefined "
               "-fno-omit-frame-pointer",
               "-DCMAKE_EXE_LINKER_FLAGS=-fsanitize=address,undefined",
               "-DENGINE_BUILD_GLFW=OFF"]
        if ctx.run(cfg, timeout=2400) != 0:
            return False
    return ctx.run(["cmake", "--build", ASAN_META, "--target", "test_core",
                    "-j", "4"], timeout=2400) == 0


def _gate_sanitizer_ctest(ctx: Ctx) -> int:
    if not _ensure_asan_build(ctx):
        return 99
    # ^core$ — a bare -R core would also match jolt_core, whose binary
    # this minimal build (target test_core only) never produces.
    return ctx.run(["ctest", "--test-dir", ASAN_META, "-R", "^core$",
                    "--output-on-failure"], env=ASAN_ENV)


def gate_asan(ctx: Ctx) -> int:
    return _gate_sanitizer_ctest(ctx)


def gate_ubsan(ctx: Ctx) -> int:
    # Same build; the injected error is UBSan-only (the ASan runtime is
    # inert on it), halt_on_error=1 is what makes UBSan fail the test.
    return _gate_sanitizer_ctest(ctx)


def restore_asan_build(ctx: Ctx) -> None:
    if (REPO / ASAN_META / "CMakeCache.txt").exists():
        ctx.run(["cmake", "--build", ASAN_META, "--target", "test_core",
                 "-j", "4"], timeout=2400)

# --- the cases -----------------------------------------------------------------

CASES = [
    Case(
        name="shader-drift", tier="fast",
        summary="corrupt a committed binding-table value; the drift "
                "gate must reject the regenerated-vs-committed diff",
        inject_note='render_bindings.goose: IMGUI_DEFAULT_FRAGMENT_ENTRY '
                    '"fragMain" -> "fragMainX"',
        paths=["render_bindings.goose"],
        edits=[("render_bindings.goose",
                'const IMGUI_DEFAULT_FRAGMENT_ENTRY: u8[:] = "fragMain";',
                'const IMGUI_DEFAULT_FRAGMENT_ENTRY: u8[:] = "fragMainX";')],
        gate=gate_shader_drift,
    ),
    Case(
        name="shader-spv-drift", tier="fast",
        summary="leave a stale SPIR-V module in the committed shaders/spv/ "
                "tree; the drift gate must reject it (the spv/ leg added "
                "in M7-T4 — git-imported packages embed these bytes)",
        inject_note="shaders/spv/: drop zz_meta_test.spv (a leftover from "
                    "a renamed pass)",
        paths=["shaders/spv/zz_meta_test.spv"],
        edits=[],
        extra_files=[("shaders/spv/zz_meta_test.spv",
                      b"\x07\x23\x02\x03 stale meta-test artifact")],
        gate=gate_shader_drift,
    ),
    Case(
        name="doc-lint", tier="fast",
        summary="strip a public fn's doc comment; the doc-lint gate "
                "must report the gap",
        inject_note="camera.goose: remove the /// block above camera::name()",
        paths=["camera.goose"],
        edits=[("camera.goose",
                '/// Module name, for import verification and diagnostics.\n'
                '/// Example:\n'
                '///     let n = camera::name();\n'
                'fn name() -> u8[:] { "camera" }',
                'fn name() -> u8[:] { "camera" }')],
        gate=gate_doc_lint,
    ),
    Case(
        name="api-drift", tier="fast",
        summary="edit a generated docs/api page; the drift gate must "
                "reject committed-vs-regenerated drift",
        inject_note="docs/api/camera.md: perturb the GENERATED header line",
        paths=["docs/api/camera.md"],
        edits=[("docs/api/camera.md",
                "<!-- GENERATED by tools/gen_api.py",
                "<!-- GENERATED by tools/gen_apiX.py")],
        gate=gate_api_drift,
    ),
    Case(
        name="boundary-internal-import", tier="fast",
        summary="import an internal module from an example; the boundary "
                "gate must reject it (B1: render_bindings is "
                "engine-internal plumbing — a game builds from the public "
                "surface alone)",
        inject_note="examples/01_scene/game.goose: add "
                    "'import engine.render_bindings;'",
        paths=["examples/01_scene/game.goose"],
        edits=[("examples/01_scene/game.goose",
                'import engine from "../..";',
                'import engine.render_bindings;\n'
                'import engine from "../..";')],
        gate=gate_check_boundary,
    ),
    Case(
        name="boundary-private-ref", tier="fast",
        summary="reference a private symbol of another module; the "
                "boundary gate must reject it (B2: only public symbols "
                "cross the module boundary — the typed wrapper is the API)",
        inject_note="examples/01_scene/game.goose: call the private "
                    "scene::unlink_child() from main()",
        paths=["examples/01_scene/game.goose"],
        edits=[("examples/01_scene/game.goose",
                "fn main() {",
                "fn main() {\n"
                "    scene::unlink_child(0, 0);")],
        gate=gate_check_boundary,
    ),
    Case(
        name="boundary-dynamic-extern", tier="fast",
        summary="an extern fn signature carries a growable tail; the "
                "boundary gate must reject it (B3 / DESIGN C-3: only flat "
                "data crosses the native boundary)",
        inject_note="detmath.goose: add an extern fn with a u8[>..] "
                    "parameter",
        paths=["detmath.goose"],
        edits=[("detmath.goose",
                "fn atan2(y: f64, x: f64) -> f64 {",
                'extern fn eng_meta_bad(x: u8[>..]) -> i32 = "eng_meta_bad";\n'
                "\n"
                "fn atan2(y: f64, x: f64) -> f64 {")],
        gate=gate_check_boundary,
    ),
    Case(
        name="traceability-uncovered", tier="fast",
        summary="rename an R-ID's matrix row to an id REQUIREMENTS does "
                "not define; the coverage gate must reject the uncovered "
                "id and the phantom row (census counts unchanged — the "
                "failure is coverage's, not the drift check's)",
        inject_note="docs/traceability.md: R-LOOP-3 row -> R-LOOP-99",
        paths=["docs/traceability.md"],
        edits=[("docs/traceability.md",
                "| R-LOOP-3 | M5-T7 |",
                "| R-LOOP-99 | M5-T7 |")],
        gate=gate_traceability,
    ),
    Case(
        name="traceability-proof", tier="fast",
        summary="point a row's proof at a test that does not exist; the "
                "proof-link gate must reject the dead reference",
        inject_note="docs/traceability.md: R-LOOP-3 proof "
                    "test/unit/203_time -> test/unit/999_no_such",
        paths=["docs/traceability.md"],
        edits=[("docs/traceability.md",
                "test/unit/203_time (M5-T7)",
                "test/unit/999_no_such (M5-T7)")],
        gate=gate_traceability,
    ),
    Case(
        name="traceability-stale", tier="fast",
        summary="perturb the generated census total; the drift gate must "
                "reject committed-vs-regenerated mismatch",
        inject_note="docs/traceability.md: census total 129 -> 128",
        paths=["docs/traceability.md"],
        edits=[("docs/traceability.md",
                "| **total** | **129** |",
                "| **total** | **128** |")],
        gate=gate_traceability,
    ),
    Case(
        name="goose-check", tier="fast",
        summary="introduce a type error in an example; goose check must "
                "reject it",
        inject_note='examples/01_scene/game.goose: assign a string to an '
                    'i64 in main()',
        paths=["examples/01_scene/game.goose"],
        edits=[("examples/01_scene/game.goose",
                "fn main() {",
                'fn main() {\n'
                '    let meta_probe: i64 = "meta-test injected type error";')],
        gate=gate_goose_check,
    ),
    Case(
        name="goose-suite", tier="fast",
        summary="remove the negative-time-scale clamp; the 203_time "
                "unit test (via run_tests.py) must fail",
        inject_note="engine.goose: set_time_scale keeps negative scales "
                    "instead of clamping to 0",
        paths=["engine.goose"],
        edits=[("engine.goose",
                "fn set_time_scale(s: f64) {\n"
                "    g_time_scale = if s < 0.0 { 0.0 } else { s };\n"
                "}",
                "fn set_time_scale(s: f64) {\n"
                "    g_time_scale = s; // meta-test injection: clamp removed\n"
                "}"),],
        gate=gate_goose_suite,
    ),
    Case(
        name="ctest-core", tier="fast",
        summary="break eng_version()'s packing; the native ctest gate "
                "must fail",
        inject_note="src/core/eng_core.c: eng_version() returns patch+1",
        paths=["src/core/eng_core.c"],
        # Parenthesized so the injection compiles clean under
        # -Wall -Wextra -Werror (a bare `... | x + 1` trips
        # -Wparentheses): the gate must fail at the TEST, not the build.
        edits=[("src/core/eng_core.c",
                "           ((uint64_t)ENGINE_VERSION_PATCH);",
                "           (((uint64_t)ENGINE_VERSION_PATCH) + 1); "
                "// meta-test injection"),],
        gate=gate_ctest_core,
        restore=restore_ci_build,
    ),
    Case(
        name="golden-00", tier="fast",
        summary="turn the clear color red; the 00_triangle golden gate "
                "must reject the frame (top corners no longer clear-blue)",
        inject_note="examples/00_triangle/game.goose: clear color -> red",
        paths=["examples/00_triangle/game.goose"],
        edits=[("examples/00_triangle/game.goose",
                "const CLEAR_R: f32 = 0.05;",
                "const CLEAR_R: f32 = 0.9; // meta-test injection"),
               ("examples/00_triangle/game.goose",
                "const CLEAR_B: f32 = 0.15;",
                "const CLEAR_B: f32 = 0.05; // meta-test injection")],
        gate=gate_golden_00,
    ),
    Case(
        name="determinism-04", tier="fast",
        summary="remove the box shove; the 04_physics outcome gate "
                "must reject the reduced box displacement",
        inject_note="examples/04_physics/game.goose: suppress box impulse",
        paths=["examples/04_physics/game.goose"],
        edits=[("examples/04_physics/game.goose",
                "    let imp = 25.0 * (target - bvn) * 0.5;",
                "    let imp = 25.0 * (target - bvn) * 0.0; // meta-test injection")],
        gate=gate_determinism_04,
    ),
    Case(
        name="asan-heap-oob", tier="sanitizers",
        summary="write one byte past a 4-byte heap allocation in "
                "eng_version(); the ASan job must abort on it (R-NF-3)",
        inject_note="src/core/eng_core.c: eng_version() heap-overflows "
                    "a malloc(4) probe",
        paths=["src/core/eng_core.c"],
        edits=[("src/core/eng_core.c",
                "#include <time.h>",
                "#include <time.h>\n"
                "#include <stdlib.h> // meta-test injection"),
               ("src/core/eng_core.c",
                "uint64_t eng_version(void) {\n    return",
                "uint64_t eng_version(void) {\n"
                "    // META-TEST injection: 1-byte heap overflow past a\n"
                "    // 4-byte allocation — ASan must abort (R-NF-3 teeth).\n"
                "    uint8_t *meta_probe = (uint8_t *)malloc(4);\n"
                "    meta_probe[8] = 1;\n"
                "    free(meta_probe);\n"
                "    return")],
        gate=gate_asan,
        restore=restore_asan_build,
    ),
    Case(
        name="ubsan-overflow", tier="sanitizers",
        summary="signed integer overflow through a volatile in "
                "eng_version(); UBSan with halt_on_error=1 must abort "
                "(R-NF-3)",
        inject_note="src/core/eng_core.c: eng_version() overflows a "
                    "volatile int",
        paths=["src/core/eng_core.c"],
        edits=[("src/core/eng_core.c",
                "uint64_t eng_version(void) {\n    return",
                "uint64_t eng_version(void) {\n"
                "    // META-TEST injection: signed overflow through a\n"
                "    // volatile (defeats constant folding) — UBSan must\n"
                "    // abort with halt_on_error=1 (R-NF-3 teeth).\n"
                "    volatile int meta_ovf = 2147483647;\n"
                "    meta_ovf = meta_ovf + 1;\n"
                "    return")],
        gate=gate_ubsan,
        restore=restore_asan_build,
    ),
]

# --- injection / restore -------------------------------------------------------


def apply_edits(edits: list) -> dict:
    """Apply (path, old, new) edits; returns {path: original_bytes}.
    Every `old` must occur exactly once in its file — a stale anchor
    raises InjectionError rather than guessing (nothing is written).
    NOTE: the snapshot dict and the edited-bytes dict are separate —
    folding them into one would restore the injection instead of the
    original (the bug this comment exists for)."""
    originals = {}   # path -> pristine bytes (for restore)
    edited = {}      # path -> bytes to write (edits applied)
    for path, old, new in edits:
        if path not in originals:
            originals[path] = (REPO / path).read_bytes()
            edited[path] = originals[path]
        text = edited[path].decode("utf-8")
        n = text.count(old)
        if n != 1:
            raise InjectionError(
                f"{path}: injection anchor occurs {n}x (expected 1): "
                f"{old[:60]!r}...")
        edited[path] = text.replace(old, new, 1).encode("utf-8")
    for path, data in edited.items():
        (REPO / path).write_bytes(data)
    return originals


def restore(originals: dict) -> None:
    for path, data in originals.items():
        (REPO / path).write_bytes(data)

# --- the run -------------------------------------------------------------------


def git_status() -> str:
    proc = subprocess.run(["git", "status", "--porcelain"], cwd=REPO,
                          capture_output=True, text=True, timeout=60)
    return proc.stdout


def tail(text: str, n: int = 12) -> str:
    lines = [l for l in (text or "").splitlines() if l.strip()]
    return "\n".join("      | " + l for l in lines[-n:])


def run_case(case: Case, ctx: Ctx, baseline_only: bool) -> bool:
    print(f"== [{case.tier}] {case.name} — {case.summary}")
    print(f"   inject: {case.inject_note}")
    t0 = time.monotonic()

    # Phase 1: the gate must pass on the clean tree.
    rc = case.gate(ctx)
    dt = time.monotonic() - t0
    if rc != 0:
        print(f"   baseline: exit {rc} ({dt:.1f}s) — RED, the gate does "
              f"not pass on the clean tree; nothing to prove")
        print(tail(getattr(ctx, "last_out", "")))
        return False
    print(f"   baseline: exit 0 ({dt:.1f}s) ok")
    if baseline_only:
        return True

    # Phases 2+3: inject, the gate must fail, restore.
    t0 = time.monotonic()
    try:
        originals = apply_edits(case.edits)
    except InjectionError as e:
        print(f"   injected: ANCHOR STALE — {e}")
        return False
    try:
        for p, data in case.extra_files:
            (REPO / p).write_bytes(data)
        rc = case.gate(ctx)
        dt = time.monotonic() - t0
        if rc == 0:
            print(f"   injected: exit 0 ({dt:.1f}s) — NOT PROVEN, the "
                  f"gate passed on the injected regression!")
            print(tail(getattr(ctx, "last_out", "")))
            return False
        print(f"   injected: exit {rc} ({dt:.1f}s) — PROVEN")
        return True
    finally:
        for p, _ in case.extra_files:
            (REPO / p).unlink(missing_ok=True)
        restore(originals)
        if case.restore is not None:
            case.restore(ctx)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--tier", choices=["fast", "sanitizers", "all"],
                    default="fast", help="which cases to run (default: fast)")
    ap.add_argument("--only", metavar="NAME",
                    help="run a single case by name")
    ap.add_argument("--baseline-only", action="store_true",
                    help="run only the clean-tree baselines (no injection)")
    ap.add_argument("--list", action="store_true", help="list cases and exit")
    ap.add_argument("--skip-shader-build", action="store_true",
                    help="do not run build_shaders.py first (the goose "
                         "cases need shaders/spv/ current)")
    args = ap.parse_args()

    cases = [c for c in CASES
             if (args.only is None or c.name == args.only)
             and (args.tier == "all" or c.tier == args.tier)]
    if args.list:
        for c in cases:
            print(f"{c.tier}\t{c.name}\t{c.summary}")
        return 0
    if args.only and not cases:
        print(f"no case named {args.only!r}", file=sys.stderr)
        return 1
    if not cases:
        print("no cases selected", file=sys.stderr)
        return 1

    if shutil.which("goose") is None and any(
            c.name.startswith(("goose-", "golden-", "determinism-"))
            for c in cases):
        print("goose is not on PATH — the goose/golden cases cannot run",
              file=sys.stderr)
        return 1

    status_before = git_status()

    with tempfile.TemporaryDirectory(prefix="meta-test-") as tmp:
        ctx = Ctx(tmp=Path(tmp))
        # Shaders first (idempotent): the goose cases embed shaders/spv/
        # at Goose compile time, like run_tests.py does.
        if not args.skip_shader_build and not args.only:
            print("-- ensuring shaders/spv/ + render_bindings.goose are "
                  "current (build_shaders.py)")
            if ctx.run([PY, "tools/build_shaders.py"], timeout=1200) != 0:
                print("shader build failed — fix the tree first",
                      file=sys.stderr)
                return 1

        results = [(c, run_case(c, ctx, args.baseline_only)) for c in cases]

    proven = sum(1 for _, ok in results if ok)
    print()
    for c, ok in results:
        print(f"  {'PROVEN ' if ok else 'FAILED '} [{c.tier}] {c.name}")
    print(f"\nmeta-test: {proven}/{len(results)} cases proven"
          + (" (baselines only)" if args.baseline_only else ""))

    status_after = git_status()
    if status_before != status_after:
        print("\nWARNING: the working tree changed during the run —",
              file=sys.stderr)
        print(status_after, file=sys.stderr)
        return 1
    print("tree clean (git status unchanged)")
    return 0 if proven == len(results) else 1


if __name__ == "__main__":
    sys.exit(main())