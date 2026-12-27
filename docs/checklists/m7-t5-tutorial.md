# M7-T5 · Tutorial "build your first game" — record

M7-T5's work items and the verification this task ran. The deliverable
is `TUTORIAL.md` (repo root): a five-step guide from an empty directory
to a small game with an ECS world, a system, player input, and a
packaged executable — plus the companion code (`examples/tutorial/`),
five companion branches (`tutorial/step-1`…`step-5`), and the scripted
test criterion (`tools/verify_tutorial.py`).

## What the task adds

| Piece | File(s) | Notes |
|---|---|---|
| The guide | `TUTORIAL.md` | Step 0 (setup) + 5 steps — engine import + window / scene ECS / systems / actions / packaging — + Appendix A (making it visible: the render-pass map) + Appendix B (where next). Per step: the new code, the concepts, a run checkpoint, and the companion example where the idea lives grown-up. |
| The game | `examples/tutorial/game.goose`, `config.json` | The step-5 (final) state on main: lifecycle + 3-cube ECS + spin system + WASD/Space actions + config layering. CI's `goose check examples/*/game.goose` glob covers it automatically (linux + windows jobs). |
| Companion branches | `tutorial/step-1`…`tutorial/step-5` | Snapshot branches: each holds the repo state at that step's code (guide + `verify_tutorial.py` ride along, so a branch is self-contained). Based on the pre-tutorial commit; step-5's tree matches main's. |
| The scripted criterion | `tools/verify_tutorial.py` | Per branch: throwaway worktree → `goose check` + `goose build` → assert the executable. The PLAN's "each step's branch builds", scripted. |
| README | `README.md` | Doc table row + a pointer at the top of "Using the engine from your own game". |

## Design decisions

- **Path import, not git import** — the repo is private (maintainer
  decision, 2026-12-25), so the tutorial teaches the path form (clone +
  `import engine from "../.."` at the in-repo location; your own
  directory points at your clone). The git form stays documented in the
  README for when the repo goes public. *(Update 2026-12-27: the repo
  is now public — the README's git form fetches (the git-import gate
  is green) and the tutorial keeps the path form; see M7-T6's record.)*
- **"Brain" tutorial scope** — the PLAN's step list (import, scene,
  systems, actions, packaging) contains no rendering step, and the
  engine's draw contract is hand-built per example (~100 lines of pass/
  uniform glue even in the simplest mesh example). The tutorial
  therefore teaches the game architecture with terminal checkpoints
  (window + world dumps + spin/jump prints), and Appendix A maps
  rendering onto `00_triangle` → `02_lit` → `04_physics` → `05_game`
  instead of re-teaching it. If a rendering step is ever wanted, it
  slots in between steps 2 and 3.
- **Companion-branch model** — snapshot branches (not a living
  per-step history): each branch is the full repo at its step's code,
  cut from the pre-tutorial commit; main carries the final state +
  this record. Branches are frozen artifacts — the verify script is the
  gate, run at task time (below), not a standing CI job (a CI job
  re-proving frozen snapshots on every main push would cost ~12 min for
  little signal; main's final state IS CI-gated via the examples glob).
- **Goose lessons baked into the code** (each caught by `goose check`
  while writing): resizable arrays pass by reference with `&`
  (§4.1 out-parameters — the engine's own `store_set`/`pb_events_take`
  pattern; scalars too — `imgui.goose`'s `drag_float`); `i64` widens to
  `f64` implicitly (a redundant `as f64` is a warning — tutorials ship
  warning-free); `exit` is a builtin; `vec3`/`quat` types and `sin`/
  `cos` need no import in a game root file.

## Verification record (2026-12-25)

### Per-step (written incrementally; each verified before the next)

| Step | `goose check` | `goose build` | Notes |
|---|---|---|---|
| 1 — import + window | clean | OK (355K exe) | |
| 2 — scene ECS | clean | OK | world dump verified |
| 3 — spin system | clean | OK | after the `&` out-param fix + warning cleanup |
| 4 — actions | clean | OK | |
| 5 — packaging (final) | clean | OK | + xvfb smoke run: boots, prints the world, runs until killed |

### Branch sweep (`tools/verify_tutorial.py`, after the branches were cut)

| Branch | Result | Time |
|---|---|---|
| tutorial/step-1 | PASS | 149.0s |
| tutorial/step-2 | PASS | 142.9s |
| tutorial/step-3 | PASS | 150.1s |
| tutorial/step-4 | PASS | 152.6s |
| tutorial/step-5 | PASS | 156.2s |

**5/5 PASS — 751s total** (each branch's worktree build recompiles the
program against the cached engine package; a cold machine pays the
engine's native build once).

### Guide end-to-end

The PLAN's criterion offers "a fresh reviewer or scripted checklist";
this task took the scripted route (the sweep above + the per-step table
+ the in-guide checkpoints). A fresh-reviewer execution remains
available as a human pass — record it here when done:

- [ ] fresh reviewer ran TUTORIAL.md end-to-end (name, date): ____

### Repo gates

- doc_lint 782/782 unchanged (the tutorial is not a root module — the
  doc gate scans root `*.goose` only); `gen_api --check` up to date
  (no API change).
- CI: no workflow change needed — `examples/tutorial/game.goose` is
  covered by the existing `goose check examples/*/game.goose` steps
  (linux + windows jobs) on every push.

## Open items

- The five branches must be pushed together with main
  (`git push origin main tutorial/step-1 … tutorial/step-5` or
  `git push origin main 'refs/heads/tutorial/*'`) — until then the
  sweep only works on this machine.
- Fresh-reviewer guide run (above) — optional human pass.