# ADR-08: Game reload workflow — process restart for code, in-process for the world

Status: **Accepted** — 2026-12-19 (task M5-T10)
Context: R-EXT-4 requires the editor's Play mode to "rebuild the game
package (or a designated game entry point) and hot-swap the world
without restarting the engine process, **where Goose tooling allows**.
Document the limits honestly." The research question M5-T10 poses:
**can a running engine process pick up edited game code, and if not,
what is the fastest honest iteration loop?**

## Options

1. **In-process code reload** — hot-swap game functions inside the
   running process (load a rebuilt shared library, re-register the
   game's callbacks with the live engine).
2. **Process restart for code** — rebuild the whole program and re-run
   it; world state crosses the restart through serialization only if
   the workflow asks for it.
3. **Interpreted game-logic layer** — R-EXT-7 explicitly descopes
   this for v1 (revisit only if reload limits prove painful).

## Findings (Goose v2026.6, this repo, measured on the dev machine)

- **F1 — whole-program compilation.** `goose run` transpiles the
  ENTIRE program (engine package + game) to C and compiles it with
  TinyCC in-process; `goose build` does the same with the system C
  compiler. There is no per-module object swap and no incremental
  unit recompile: a no-change rebuild costs the same as an edited one
  (measured: 1.69 s vs 1.67 s for 05_game).
- **F2 — no dynamic-load path.** Goose v1 has no dlopen/eval for Goose
  code. `goose build --shared` produces a library, but nothing on the
  Goose side can load one — there is no API to hand symbols to a
  running program.
- **F3 — callbacks are compile-time entities.** Function values cannot
  be stored (Goose §7.6; DESIGN §5.1) — the engine takes blocks as
  generic parameters at `run()`, and the frozen API (§5.5) is built on
  exactly that limit. Even with F2 solved, a running `engine::run()`
  has no mechanism to receive NEW callbacks: the block it is executing
  was bound at compile time.
- **F4 — the world IS hot-swappable in process, and already ships.**
  `scene::save()`/`load()` (versioned binary; test/unit/195), physics
  world reset + reload (M4), `input::load_bindings()` (M5-T5), the
  time services' reset (M5-T8) and `scene::clear()` cover every piece
  of world state. 01_scene exercises the full lifecycle in one run
  (build → save → clear → load → render). This is the feasible half of
  R-EXT-4 — and precisely what the editor's Play/Stop (M6-T2) is
  specified on: Play runs the game block against the current scene;
  Stop restores the pre-play snapshot (scene, physics via
  reset+reload, time). No new engine work is needed for it.
- **F5 — measured iteration costs** (dev machine: gcc 15.2.0, TinyCC
  via goose; warm native cache; the ONE-TIME cold native build —
  vendored deps compiled into `~/.goose/build`, ~712 MB — is
  **2 m 05 s**, paid once per machine):

  | Loop | 05_game (skeleton) | 01_scene (full render) |
  |---|---|---|
  | `goose check` (typecheck only) | 0.13 s | — |
  | `goose run` end-to-end (compile + run) | **0.73 s** (600 frames) | **1.57 s** (120-frame render) |
  | `goose build` (warm cache, gcc) | 1.7 s | 3.7 s |
  | built-binary run | 0.06 s | — |

  Notably `goose run` (TinyCC, in-process) is FASTER than a full
  `goose build` (gcc) at every program size measured — the iteration
  loop should use `goose run`, not build-then-run.

## Decision

**Game code reload = process restart; world reload = in process.**
R-EXT-4's "where Goose tooling allows" resolves honestly: the tooling
does NOT allow in-process code swap (F1–F3), and it fully allows
in-process world swap (F4). The recommended workflow:

- **Code iteration:** `tools/iterate.sh <game.goose>` — a thin wrapper
  around `goose run` (the fastest measured loop, F5) that reports
  wall time so the cost stays visible. **Iteration target: < 2 s
  end-to-end — met with margin (0.73 s / 1.57 s measured).**
- **World/level iteration inside a session:** scene save/load +
  subsystem resets, no restart — the editor Play/Stop semantics
  (M6-T2), built on shipped and tested paths (F4).
- **Profile/release builds:** `goose build` + run the binary directly
  (1.7–3.7 s build + 0.06 s run).
- **Editor save-time check:** `goose check` (0.13 s) — the LSP-fast
  path for typechecking without running.

## Consequences

- **Honest limit (documented in the editor UX, M6):** the editor's
  Play mode runs the code compiled at process start — picking up
  edited GAME CODE requires a restart (`tools/iterate.sh`). World
  state (scene, physics, bindings, time) hot-swaps in process. This
  is a Goose tooling limit, not an engine limit.
- **The one-time cold native build (~2 min) is the real new-machine
  tax**, not the iteration loop — worth stating in onboarding docs;
  the cache under `~/.goose/build` makes every later build sub-4 s.
- **M6-T2 (Play/Pause/Stop) needs no new engine API** — F4's paths are
  shipped and tested; Stop's "restore pre-play snapshot" is
  save-bytes + reload, exactly 01_scene's lifecycle.
- **Re-evaluation trigger:** if Goose ever adds shared-library loading
  with storable callbacks — or the R-EXT-7 data-driven logic layer is
  revisited — in-process code swap becomes possible and this ADR is
  superseded. Neither exists in v2026.6.
