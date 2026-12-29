# M8-T6 · Non-functional acceptance & traceability matrix — record

M8-T6's work items and the verification this task ran. The task turns
the M7-T7 manual release audit into a generated, gated
requirements-to-proof matrix, gates the R-NF-2 GPU budget, re-verifies
the R-NF-4 fixed-input capture and the clean-clone workflow, and
records the final v1 status in REQUIREMENTS §17.

## The four test criteria (PLAN M8-T6)

| Criterion | Proof mechanism | Result (2026-12-29) |
|---|---|---|
| CI fails on an uncovered R-ID, missing proof link, or stale generated matrix | `tools/check_traceability.py` — CI step "Traceability gate"; three meta-test injection cases prove the teeth | gate clean: 129 R-IDs / 129 rows / census in sync / all proof links resolve; meta cases traceability-uncovered, traceability-proof, traceability-stale all PROVEN |
| The reference scene stays within the 2 GB GPU budget | `tools/verify_gpu_budget.py` — CI step "GPU memory budget gate (R-NF-2)" | 62.0 MiB of 2048 MiB on lavapipe (64,979,904 bytes, 41 allocations, zero runtime delta); §2 below |
| The fixed-input capture satisfies the physics golden contract | the standing M4 demo CI step (coarse movement PHYS_HASH plus tolerant physics-state checks vs `examples/04_physics/golden_hash.txt`); meta case determinism-04 removes the box shove | historical local re-run: PHYS_HASH `ad75bd185313bb5e` == the then-current golden; verify_physics_golden PASS; §3 below |
| The documented clean-clone workflow completes on the supported Linux preset | the standing CI job "Fresh-clone build (R-NF-6)" (`tools/verify_fresh_clone.py`, no build caches on purpose) + a local run on this commit | §4 below |

## Deliverables

| Artifact | File | What it is |
|---|---|---|
| Matrix gate | `tools/check_traceability.py` | coverage / proof-link / vocabulary / task-reference / census-freshness checks over REQUIREMENTS + PLAN + the matrix |
| GPU budget gate | `tools/verify_gpu_budget.py` | runs the R-NF-1 reference-scene bench, fails above 2 GiB; `--json` mode checks an existing result |
| Matrix closure | `docs/traceability.md` | 25 planned rows (§12A/§12B), generated census block, header/vocabulary/mapping updates, two row corrections |
| v1 status | `REQUIREMENTS.md` §17 | the final-v1-status subsection: matrix pointer, gate citation, dated snapshot counts |
| Meta-test cases | `tools/meta_test.py` | traceability-uncovered / -proof / -stale (fast tier) |
| CI steps | `.github/workflows/ci.yml` | "Traceability gate" + "GPU memory budget gate (R-NF-2)" |
| Release gate | `tools/release.py` | check_traceability joins the release-relevant gates |
| This record | `docs/checklists/m8-t6-acceptance.md` | the acceptance run |

## 1. The matrix gate

`tools/check_traceability.py` parses the three sources and gates five
things (the criterion's three, plus the consistency rules that keep the
matrix honest):

- **coverage** — every R-* id *defined* in REQUIREMENTS.md (the
  `- **R-X-N**` definition lines — 129 ids: 104 v0.1-scope + 25 M9
  scope) has exactly one row in the matrix; no phantom rows; every id
  is covered by ≥1 PLAN `Covers:` line (the M8-T3 closure edit extended
  M9-T7/T8/T9's Covers so the R-AUDIO/R-DEMO additions satisfy this);
  rows sit under their section's `### §N` heading.
- **proof links** — every verification cell is non-empty and every
  machine-resolvable link exists: `test/unit/` dirs (including the
  bare `NNN_name` shorthand), `examples/` dirs (including the
  `demo NN_name` form), `tools/ docs/ src/ shaders/` paths, root
  `*.goose` modules, ADR files, REQUIREMENTS sections and §18 items,
  checklists, root `.md` docs. deferred/descoped rows must cite their
  §18 record — the "explicit deferred/descoped decision" half of the
  work item.
- **vocabulary** — statuses are `met` / `met*` / `deferred` /
  `descoped` / `planned` (planned = M9-scope rows: PLAN task pointers
  today, delivery verification when M9 lands).
- **tasks** — every `M<n>-T<n>` token in a Task cell names a real PLAN
  task heading (suffixes included — M2-T3a/b). The task column is the
  curated *delivery history*: it may cite tasks whose Covers line does
  not list the id (M0-T2 created R-ARCH-1's module structure; M8-T4's
  Covers is the formal audit), so references are existence-checked and
  PLAN coverage is gated the other way. A row with no task token must
  carry a structural/pointer marker.
- **stale matrix** — the GENERATED census block must equal the
  regenerated one (`--write` regenerates; CI runs the check).

Deliberately NOT gated: bare commit hashes (CI checkouts are shallow —
they are reader provenance, not machine-checkable links there) and
ctest test names (resolving them needs a configured build; the ctest
suite itself is the proof those names cite).

**First-run corrections** (the gate earning its keep immediately):
R-REN-6's task cell read "M2-T2, M2-T2, M2-T4" — a duplicate plus a
task that does not cover the id → corrected to M2-T3a/T3b/T4 per
PLAN's Covers lines; R-EDIT-13's proof cited `test/unit/50_editor`,
which never existed → corrected to the honest citations (editor.goose
`layout_path` code path — the $XDG_CONFIG_HOME convention, verified by
the M8-T4 audit + manual runs — and test/unit/200_rebind for the
bindings file). `met*` escaping normalized (R-PHY-10, R-NF-4).

**Teeth proven** (meta_test, fast tier): traceability-uncovered (row id
renamed → uncovered + phantom, census untouched), traceability-proof
(dead `test/unit/999_no_such` reference), traceability-stale (census
total perturbed) — all three PROVEN; the injections restore
byte-for-byte, tree clean.

## 2. GPU budget measurement (R-NF-2)

| | |
|---|---|
| Date | 2026-12-29 |
| Device | lavapipe (Mesa 26.2.4, `VK_DRIVER_FILES=lvp_icd.json`) — the CI-realistic run |
| Hardware cross-reference | docs/perf/m7-t2.md: 65.0 MiB peak on the R9700 (same scene) — the engine-side counter agrees across devices, which is the point |
| Scene | the R-NF-1 reference scene: 200 skinned characters (~1.96M tris) + 8 shadow-casting props, IBL + shadows + post, 1920×1080 |
| Run | `tools/verify_gpu_budget.py` — `--frames=2 --warmup=0` (the budget is a setup-peak property; the measured frames prove the counter holds) |
| Result | **64,979,904 bytes = 62.0 MiB** of the 2048 MiB budget (33× under); 41 allocations; runtime delta **0 bytes** (steady-state churn zero — R-REN-11, suite-gated by test/unit/220_render_mem_loop); wall 2.6 s |
| Gate | CI step "GPU memory budget gate (R-NF-2)" — headless on lavapipe, seconds; `--json=PATH` checks a hardware run without re-measuring |

The measurement is `render::memory_stats` — the engine's cumulative
device-byte counter, a conservative peak bound — not a driver query,
so it is device-honest by construction (lavapipe and the hardware run
agree to within 3 MiB).

## 3. Physics capture (R-NF-4)

At the time of this record, the fixed-input capture was re-verified
locally: `goose run examples/04_physics/game.goose` (600 fixed
steps, scripted inputs) prints `PHYS_HASH ad75bd185313bb5e
dyn=5 contacts=0 pts=0`; `tools/verify_physics_golden.py` confirms the
stable metadata hash, tolerant character bounds, and structural frame
gate — PASS. The exact rigid-body poses are intentionally not part of
the cross-host contract because settling contacts can vary by ulps.
The current gate instead hashes coarse box/plank movement and checks
body rest heights; meta-test case determinism-04 suppresses the shove.

## 4. Clean-clone acceptance (R-NF-6)

The documented workflow (README "Build" → shaders → native preset →
demo → clean-cache `goose build examples/05_game` → path-import game)
is gated by the standing CI job **"Fresh-clone build (R-NF-6)"** — no
build caches on that job on purpose; it IS the clean-machine proof, and
it runs on every push including this task's.

Local run on this commit (2026-12-29, `tools/verify_fresh_clone.py`,
default mode — clones committed state, clean GOOSE_HOME):

**PASS — total 399 s** (R-NF-6 budgets 600 s on a 4-core machine;
this host has 12 threads). All six steps green: clone → shader build
+ drift check → native preset configure (11.8 s) + build (37.0 s) →
00_triangle demo run, golden.ppm lands (160.0 s) → `goose build
examples/05_game` from a **clean GOOSE_HOME** (157.0 s — the spec
criterion) → path-import game build (0.6 s). A clone carries committed
state only, so the run proves the tree is self-sufficient at the M8-T6
commits.

## Gate results (at the M8-T6 commits)

- `check_traceability.py` — clean: 129 R-IDs, 129 rows (25 planned),
  census in sync, all proof links resolve
- meta_test fast tier — **15/15 cases proven** (the three new
  traceability cases among them; tree clean after the run)
- `verify_gpu_budget.py` — within budget (62.0 MiB / 2048 MiB)
- demo 04 — stable PHYS_HASH and tolerant physics checks pass (local, above)
- gen_api / doc_lint / check_boundary — untouched (no module changes
  this task); `goose check` unaffected