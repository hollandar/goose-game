# M7-T7 · v0.1 release checklist & retrospective — record

M7-T7's work items and the verification this task ran. The task closes
the milestone: every R-* requirement dispositioned (met / deferred /
explicitly descoped), DESIGN §19's open items all closed or carried
with owners, the traceability matrix committed, and the release
procedure + notes prepared for the tag move.

## Deliverables

| Artifact | File | What it is |
|---|---|---|
| Traceability matrix | `docs/traceability.md` | All 104 R-IDs → task → verification (test/demo/ADR/record) → v0.1 status, plus the carried/deferred/descoped ledger with owners and triggers |
| §19 close-out | `DESIGN.md` §19 | Items 4/5/7 struck through by ADR-09/03/10 (resolved at their spikes, never marked); items 3 (public name) and 10 (ECS storage density) carried with owner + trigger |
| Release notes | `docs/release-notes-v0.1.md` | User-facing v0.1.0 notes: contents, install, platform support, known limitations, verification summary |
| README | `README.md` | Doc-table row for the matrix |

## How the audit ran

- **Task column:** derived mechanically from PLAN.md's `**Covers:**`
  lines (script-parsed; ranges `1..3` and slash-continuations
  `2/4/5` expanded). 84 of 104 R-IDs map directly to tasks.
- **The 20 unmapped ids** were each dispositioned against evidence in
  the tree, not assumed: code checks (`world_reset` in physics.goose,
  `config_apply_arg` in engine.goose, `prefab_instantiate` in
  scene.goose, the gamepad-deferred note at input.goose:71, the
  staging-ring async uploads in assets.goose, device-local/host-visible
  in src/render/eng_render.c), test inventory (ctest + test/unit),
  ADRs, and the checklist records. None is orphaned.
- **One correction during the audit:** R-EDIT-7 initially recorded as
  "hot-reload shipped" — ADR-10 actually invokes the requirement's
  *fallback branch* for v1 (build-time recompile + editor restart; the
  live-preview promise is material parameters via M6-T8). The matrix
  records met\* with the live shader-source clause carried to v1.1,
  scoped by the spike.

## Status summary (v0.1)

| Status | Count | Ids |
|---|---|---|
| met | 93 | — |
| met\* (delivered on the requirement's stated terms; sub-item carried) | 4 | R-ASSET-8, R-CAM-3, R-REN-2, R-EDIT-7 |
| deferred (owner + trigger recorded) | 4 | R-PHY-10 + R-NF-4 (determinism redesign), R-INP-6 (gamepad), R-CAM-5 (shake API) |
| descoped (explicit per requirement text) | 3 | R-ANIM-8 (IK), R-EXT-7 (logic layer), R-SKY-3 (procedural sky) |

Statuses live in the matrix, not inline in REQUIREMENTS.md: the
requirements doc is the adopted spec and stays as written; the matrix
is the single source of disposition (recorded as this task's reading
of "update statuses").

## §19 close-out

Ten items: 1/2/6/8/9 were already struck through (ADR-01/07/06/02);
4/5/7 struck through by this task (ADR-09 hand-rolled ImGui shim;
ADR-03 vendored cgltf; ADR-10 fallback branch); 3 (public name —
still `engine`; a rename is a breaking import-line change) and 10
(ECS storage density — no problem at v0.1 scale; ADR-07 keeps both
paths open) carried with owners. Nothing in §19 is unowned.

## Release procedure (the tag move)

`v0.1` exists at `223da74` (M7-T4) and is **15 commits stale** — it
predates the depth-attachment fix (`e0f2866`), the Windows sign-off
fixes (`e47e1a2`), the macOS rendering fixes (`ece0bee`), and the
tutorial (`bc40c77`). The scheme (README "Releases") sanctions moving
the minor-line tag, and the git-import gate distributes `@v0.1` to the
public — so the tag must move for the release to ship the fixed state.
`tools/release.py` never tags or pushes itself; the printed commands
are the release:

```bash
python3 tools/release.py          # gates + dist/ archives + SHA256SUMS + exact commands
git tag -a -f v0.1 -m "engine v0.1.0" && git push origin main && git push -f origin v0.1
# optional: GitHub Release from docs/release-notes-v0.1.md
```

The fresh-clone gate re-runs on the moved tag and re-proves the
git-import form end-to-end.

## Retrospective (M0–M7, 82 tasks, 12 ADRs)

**What the process caught.** The per-task test criteria and committed
records turned this release audit into generation, not reconstruction.
The gates earned their keep: the doc-example compile gate caught the
seven non-compiling examples the macOS record shipped (`0ec160f`);
the fresh-clone gate caught the gitignored SPIR-V that would have
broken every git import (M7-T4); the Windows job caught the QPC
overflow and timestamp bugs; the macOS sign-off caught Retina scaling
and the depth-format overdraw; the ASan/UBSan job exists because
R-NF-3 demanded it and it has stayed green.

**What the process learned.** The M4 golden-hash gate turned out to be
a runner lottery — two libm IFUNC variants in the GitHub runner pool,
green/red/green on byte-identical functional code (M7-T6 record,
update 2026-12-27). A golden-identity gate whose signal depends on
which machine the scheduler picks is not a reliable gate; the
determinism-vs-golden redesign is the first backlog item. Relatedly,
the nightly agent review failed 14 nights straight on a Copilot CLI
argument-parsing change (positional file arg → "Invalid command
format"); the fix was to reproduce the CLI locally and test its actual
interface. Pin-and-test external tool surfaces, not just their
documented ones.

**Decisions at spikes kept the design honest.** Twelve ADRs, each
taken at the task that needed the answer (import model, SPIR-V target,
glTF shim, material schema, Jolt shim, generic stores, reload
workflow, ImGui binding, Slang hot-reload, editor exclusion, spot
atlas). Eight of §19's ten items closed by ADR alone; the two that
remain are carried with owners and triggers rather than left open.

**Where v0.1 stands.** 93/104 requirements met outright, 4 met on
their stated terms with scoped sub-items carried, 4 deferred with
owners, 3 descoped by the requirement text itself. The ledger in
`docs/traceability.md` is the v0.1 → v0.1.1 worklist.
