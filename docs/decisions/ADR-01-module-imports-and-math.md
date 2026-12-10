# ADR-01: Module import semantics & the math stack

Status: **Accepted** — 2026-12-10 (task M0-T2)
Context: DESIGN.md §2 assumed the shipped `gfx` package pattern would
transfer cleanly to examples, and §19 left two items open: exact module
import semantics (item 1) and the engine's vector/matrix type source
(item 2 — `vec` package vs stdlib). Both were settled by experiment on
goose v2026.6 before writing any engine code on top of the assumption.

## Findings (verified)

1. **Bare imports resolve only two places**: beside the importing file
   (`<root file's dir>/name.goose`) and in the stdlib directory. They do
   *not* search an enclosing package. (Evidence: `examples/00_triangle/
   game.goose` with bare `import engine;` failed with "looked for
   examples/00_triangle/engine.goose, stdlib/engine.goose".)
2. **Package-relative sibling imports work for declared packages**: a
   root file declaring `import engine from "../..";` may then
   `import engine.scene;` and call `scene::name()`. (Evidence: the
   example prints `module: scene`.)
3. **Files at the package root** can bare-import siblings directly,
   because sibling resolution is file-adjacency. (Evidence: a temporary
   root-level `verify_imports.goose` imported all eight engine modules
   bare — `render scene assets anim physics input camera editor` — and
   ran.)
4. **Dotted namespaces are rejected** by the compiler
   (`namespace mylib.sub.helper;` → error), confirming flat module files
   with one top-level namespace each (the `gfx`/`audio`/`ui` pattern).
5. **`vec` is stdlib, not a network package**: `vec.goose` ships embedded
   in the compiler and is materialized into the install's stdlib dir on
   first use (`~/.local/goose/stdlib/vec.goose`); `~/.goose/pkg` stayed
   empty — fully offline. Stdlib `mat`/`quat` are documented as built
   "over vec's vectors", and `gfx`'s `import vec` is the same module.

## Decision 1 — module layout & import rules

- The engine package keeps **flat module files at the repo root**, each
  declaring its own top-level namespace (`engine`, `render`, `scene`,
  `assets`, `anim`, `physics`, `input`, `camera`, `editor`).
- **Examples and tests in subdirectories** declare the package by
  relative path and import siblings as `engine.<module>`:

  ```goose
  import engine from "../..";
  import engine.scene;
  ```

- **Root-level files** (tools, future root test harnesses) may bare-
  import siblings.
- DESIGN.md §2 and §5.4 corrected (they had claimed bare `import
  engine;` works from example subdirectories — it does not).

## Decision 2 — math stack

- The engine uses **stdlib `vec`, `mat`, `quat`, `math`** exclusively:
  no engine-local vector types, no extra package dependency.
- `mat`'s `float4x4` is documented as "laid out as a uniform block lays
  out GLSL's mat4" — aligned with our std140 uniform requirements
  (DESIGN §6.3); per-scene uniform structs are still generated with
  explicit padding from Slang reflection (M0-T9).
- Geometry additions planned in M1-T1 (AABB, Ray, Plane, Frustum) build
  on `float3`/`float4`/`float4x4`.

## Consequences

- The example template (`import engine from "../..";` + `engine.<m>`
  sibling imports) is established and documented in README.
- DESIGN §19 open items 1 and 2 are closed.
- Offline builds are safe: no engine dependency resolves over the
  network except the pinned FetchContent deps (Vulkan headers, GLFW),
  which CMake caches.
