# Package boundaries — architecture

The engine ships as **one Goose package** rooted at the repository root.
This page records the public surface a game builds against, the
subsystem import rules that keep modules narrow, how those rules are
enforced, and the canonical game build. It is the M8-T4 closure of the
narrow-module rule: the audit that mapped the boundary, the static gate
that enforces it, and the record of what crosses it.

**Design (authoritative):** [DESIGN.md §3 — module map](../../DESIGN.md),
[ADR-01 — module import semantics](../decisions/ADR-01-module-imports-and-math.md),
[ADR-07 — generic component stores](../decisions/ADR-07-generic-component-stores.md),
DESIGN constraint C-3 (flat values at the native boundary).
**Enforcement:** [`tools/check_boundary.py`](../../tools/check_boundary.py)
(CI gate) · per-module privacy: [`tools/doc_lint.py`](../../tools/doc_lint.py).

## The public surface

Each root-level `.goose` file is one flat module declaring one top-level
namespace (ADR-01: dotted namespaces are rejected by the compiler, so the
package is a flat file set, not a tree). A game reaches a module through
the package import:

```goose
import engine from "../..";   // the package root (a path or a git tag)
import engine.scene;          // then qualified access: scene::entity_new()
```

| Visibility | Modules |
|---|---|
| **Public** (the game-facing API) | `engine`, `render`, `scene`, `assets`, `anim`, `physics`, `input`, `camera`, `editor` — the nine DESIGN §3 namespaces — plus the support modules `sky`, `imgui`, `profiler`, `geometry`, `detmath` |
| **Internal** (engine plumbing) | `render_bindings` — the generated std140 reflection tables. It has its own drift gate and exists so the native side and the Goose side agree on struct layout; a game has no use for it. Root modules may import it (`render`/`scene`/`assets`/`sky` do); game code may not |

Privacy *within* a public module is the `// private:` marker convention
(doc_lint's rule — a `// private:` comment above a declaration, or a
`// === … (private) … ===` section header). Only unmarked symbols are
public; `extern fn` is the raw binding layer and is private by
convention — the typed wrapper above it is the API. Top-level `var`
(the `g_*` arena/state convention) is never public.

## Subsystem import graph (the narrow-module rule)

The recorded coupling, from `check_boundary.py --stats` (M8-T4 audit).
The graph is a DAG — no engine module imports `editor`, and nothing
cycles:

| Module | Imports (engine modules only) |
|---|---|
| `detmath`, `geometry`, `profiler` | — (leaves: pure math / pure stats) |
| `render` | `render_bindings` |
| `sky` | `render_bindings` |
| `engine` | `render` (the engine owns the frame path over the renderer) |
| `scene` | `engine`, `geometry`, `render_bindings` |
| `assets` | `engine`, `geometry`, `render_bindings` |
| `imgui` | `engine` |
| `input` | `engine` |
| `physics` | `engine`, `render`, `scene` |
| `camera` | `detmath`, `physics` |
| `anim` | `assets` |
| `editor` | all of the above (the integration shell — the one wide module by design; it composes the subsystems, and ADR-11 compiles it out of shipping builds) |

Each leaf-to-shell edge is one dependency; no module reaches *through*
another to a third (e.g. `camera` talks to `physics`, never to
`physics`'s internals). Stdlib modules (`std`, `vec`, `mat`, `quat`,
`math`, `json`, `os`, …) are out of scope — they are not the engine
package.

## What crosses the boundary

Two rules, both enforced statically (below):

1. **Public symbols only.** A cross-module `mod::sym` reference must
   resolve to a public symbol of that module (the marker rules above).
   A reference to another module's `extern fn`, a `// private:` fn, or
   `g_*` state is a violation — the typed wrapper is the API.
2. **Flat values at the native boundary** (R-EXT-5, DESIGN C-3). Every
   `extern fn` signature carries only flat data: scalars, `bool`,
   slices (`T[:]`), fixed arrays (`T[k]`), mirror-struct types, and `&`
   on those flat types — the compiler-managed FFI in/out-param pattern
   (`i32&`, `const JoltBodyParamsRaw&`; a mirror struct is fixed-size
   flat data, the reference cannot escape its scope). Rejected:
   growable tails (`T[>..]`) and static-capacity arrays (`T[..k]`) —
   the dynamic-value shapes C-3 keeps out of native code, and the FFI
   layout pitfall (`T[..k]` shifts the struct layout). No `thread_fn`
   appears in any engine module (`engine.build` is
   `main_thread_only`; C-3 forbids references crossing thread queues).

## Enforcement

Goose has no compiler-level module visibility (no `internal`/`export`
modifier — ADR-01 settled the import semantics, not visibility), so the
boundary is enforced by a static gate:

- **`tools/check_boundary.py`** — whole-repo text analysis, no compile,
  no run (under a second). Three rejection rules:
  - **B1** internal imports: game-side code (`examples/`) must not
    import an internal module. (`test/` is the repo's verification
    harness and legitimately inspects internals — the drift tests check
    `render_bindings` against the engine's own constants.)
  - **B2** cross-module privacy: every `mod::sym` reference resolves to
    a public symbol; `extern fn` / private / `g_*` references are
    rejected. Privacy is imported from `doc_lint.py` so the convention
    has one definition.
  - **B3** flat native signatures: the C-3 shapes above, repo-wide.
- **Meta-test cases** (`tools/meta_test.py`): one injection per rule —
  an internal import, a private reference, a dynamic extern — each
  proving the gate rejects it (the gate's teeth, proven on every run).
- **CI**: the "Boundary gate (public package surface)" step runs the
  checker on every push, beside the doc-lint and API-drift gates.

One rule was audited and deliberately **not** enforced: *import
presence* (every `mod::` reference has a matching import). Qualified
access to a sibling module resolves through the package import without a
local dotted import (ADR-01 finding 2), so import presence is not
compile-required and rejecting its absence would false-positive. The
`--stats` summary is the coupling record instead: coupling stays visible
in the import block, and the graph above is generated from it.

## The canonical game build

A game is a Goose program outside the package that imports it by path
or by git tag (R-EXT-2; the fresh-clone gate proves the git-tag path):

- **By path** (development, the [TUTORIAL](../../TUTORIAL.md) pattern):
  `import engine from "../..";` beside the game's root file, then
  `import engine.<module>;` per subsystem. `goose run game.goose` /
  `goose build game.goose`.
- **By git tag** (distribution, the README pattern): the game declares
  the package as a dependency pinned to the `v0.1` tag; the anonymous
  clone + compile is the fresh-clone CI job
  (`tools/verify_fresh_clone.py`).

The game builds against the public surface alone — B1 is the gate that
keeps it that way. `engine.build` declares `main_thread_only = true` and
`cmake_options = ["ENGINE_BUILD_TESTS=OFF"]`, so a game build never
pulls the engine's test tree.

## Registered systems & components

The engine registers two extension points a game builds on; both are
plain Goose, no runtime registration table (Goose stores no function
values):

- **The frame hook** — `engine::run() { dt => { … } }`
  ([engine.goose](../../engine.goose)): the engine owns window,
  swapchain, timing and the fixed-step clock; the game's block is called
  once per rendered frame with the frame delta (R-ARCH-3, R-LOOP-*).
  The fixed-step hook is a *pull*, not a registration: read
  `last_fixed_steps()` / `fixed_alpha()` at the top of the block and
  hand them to `physics::tick` — the engine never imports `physics`.
- **Systems as functions over stores** — `scene::each_with<T, F>(store)`
  ([ADR-07](../decisions/ADR-07-generic-component-stores.md)): a system
  is a plain function over a `Store<T>`; there is no inheritance and no
  component-registration step. The built-in component set
  (`Transform`, `MeshRenderer`, `Light`, `RigidBody`, `Name`) is fixed —
  each is a plain-data struct with `*_get` / `*_set` / `*_remove`
  accessors and a `component_mask` query — and games add behaviour as
  systems over those stores plus their own `Store<T>` for game data
  (R-ENT-5, R-EXT-3; `examples/05_game` is the worked example).