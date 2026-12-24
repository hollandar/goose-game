---
name: gooselang
description: >
  Write, read, debug, and build Goose language code (.goose files) — both
  this repo's game engine and standalone Goose programs. Use whenever work
  touches .goose files, the goose CLI (run/build/check/format/fetch), Goose
  namespaces or modules, `extern fn` FFI bindings against C, the engine
  modules (engine.goose, render.goose, scene.goose, assets.goose, anim.goose,
  physics.goose, input.goose, camera.goose, editor.goose), Goose's
  stack-based memory model, or Goose compiler/test errors. Also use when
  translating C/C++/Rust patterns into Goose or reviewing Goose code, even
  if the user doesn't say "Goose" but mentions engine modules, .build
  sidecars, or the test harness.
---

# The Goose Language

Goose (v2026.6, compiler at `~/.local/bin/goose`, install at `~/.local/goose`)
is a memory-safe systems language with syntax familiar to C and Rust
programmers. The one fact that explains everything else about it:

**There is no heap.** No allocator, no GC, no reference counting, no
destructors, no `unsafe`, no lifetime annotations. Every dynamic value lives
inline on compiler-managed data stacks. Growing an array advances a pointer
and memory is freed when its scope ends; references into a growing array stay
valid. The compiler infers what every reference is rooted at and rejects
references that could outlive their owners.

Practical consequences you will hit constantly:

- Dynamic values are written with resizable tails: `u8[>..]` (grow),
  `T[>..]` (grow), `T[n]` (fixed), `T[:]` (slice/view), `T&` (reference —
  used for in/out params).
- Strings are byte arrays (`u8`), not a separate type. `print` concatenates;
  `format(out, ...)` appends formatted text to a `u8[>..]`.
- Functions take references with `&` for out-params instead of returning
  tuples: `fn framebuffer_size(w: Window&, out_w: i32&, out_h: i32&) -> bool`.
- Control flow is C-like; `if`/`match` are also expressions:
  `let x = if cond { 1 } else { 0 };`
- Blocks are compile-time function values passed as generic params:
  `engine::run() { dt => { ... } };` — the engine's frame-loop sugar.
  (Careful: a `return` inside a block exits the *enclosing function*, not
  the block — see Common pitfalls.)
- `guard expr else { ... }` for early exit; `return ... from` for
  long-distance returns (errors).
- Scalars: `i8..i64`, `u8..u64`, `f32`, `f64`, `bool`. Explicit sizes only —
  there is no platform-dependent `int`.

## Verify, don't remember

Goose is young and its docs are authoritative — never guess syntax from
memory or from C/Rust habits. The loop for any nontrivial Goose code:

1. Write the code.
2. `goose check file.goose` — parse + typecheck, runs nothing. Fast; use it
   as the inner loop and in CI.
3. `goose run file.goose` — compile and execute.
4. `goose format file.goose` — rewrite in the standard layout before
   committing.

When a compile error names a line you don't understand, the error messages
are good — read them fully before restructuring.

## Where the depth lives

Official docs are installed at `~/.local/goose/docs/` (~26k lines). Read the
relevant section instead of guessing; `references/docs-map.md` in this skill
maps every doc to its topics and sections so you can jump straight in.
Also useful:

- `~/.local/goose/samples/` — 35 runnable programs (`01_tour.goose` …
  `35_coro_server.goose`); grep them for any idiom you need.
- `goose help <command>`, `goose help c`, `goose help internals`,
  `goose help --man`.
- `~/.local/goose/stdlib/*.goose` — the actual stdlib source (`std`, `vec`,
  `mat`, `quat`, `math`, `os`, `json`, `csv`, `binary`, `base64`, `regex`,
  `ffi`, `exception`, `dictionary`, `slot_pool`, `slice_pool`).

The one doc to read before writing any novel Goose: the tutorial
(`docs/tutorial.md`, 20 sections) or the reference chapter for your topic
(`docs/reference.md`, 24 chapters). The C++/Rust translation guide
(`docs/Goose for C++ and Rust Programmers Translating Common Patterns.md`)
is the right entry point when porting existing code.

## Toolchain quick reference

| Command | What it does |
|---|---|
| `goose run f.goose` / `goose f.goose` | compile + run in-process |
| `goose build f.goose` | build executable (or shared lib) via C compiler + cmake |
| `goose check f.goose` | parse + typecheck only |
| `goose format f.goose` | standard layout rewrite |
| `goose fetch` | fetch declared packages |
| `goose toolchain` | report C compiler / cmake / git / GOOSE_HOME |
| `goose lsp` | editor LSP server |

Flags: `-O0|-O1|-O2` (default -O2), `--debug` (overflow/range/tag checks
that name the failing source line), `-g` (debugger build), `--stats`,
`--color when|always|never`, `-- args...` (program arguments).
Env: `GOOSE_HOME` (default `~/.goose` — fetched packages, build
intermediates), `GOOSE_CC`, `GOOSE_STDLIB`, `GOOSE_PROGRESS`.

## This repo: the engine package

The game engine is a Goose package rooted here. Full conventions — FFI
patterns, struct mirroring, test harness details, build wiring — are in
`references/project.md`; read it before writing engine code or FFI. The
essentials:

**Layout.** Flat module files at the repo root, one top-level namespace
each: `engine`, `render`, `scene`, `assets`, `anim`, `physics`, `input`,
`camera`, `editor` (dotted namespaces are rejected by the compiler).
Native C shims live in `src/` (headers in `src/include/`), bundled by the
`engine.build` sidecar (`cmake_target = "engine_native"`,
`main_thread_only = true`).

**Imports** (ADR-01, `docs/decisions/`): bare imports resolve only beside
the root file and in the stdlib dir. So:

- Root-level files: bare `import render;` works.
- Examples/tests in subdirectories: declare the package, then import
  siblings through it:

  ```goose
  import engine from "../..";
  import engine.scene;
  ```

**Math** is stdlib-only: `vec`, `mat`, `quat`, `math` (ADR-01 decision 2).
No engine-local vector types. `mat`'s `float4x4` is uniform-block layout.

**Engine calls are main-thread only** (window, Vulkan submission, physics
stepping) — `engine.build` sets `main_thread_only = true` to match.

**Lifecycle shape** every game/example follows:

```goose
guard engine::init(cfg) else { return; }
engine::run() { dt => { /* per-frame logic */ } };
engine::shutdown();
```

**Tests.** Goose suites: `test/unit/<nn_name>/game.goose` (+ optional
`expected.txt` — exact stdout compared). Deterministic stdout only;
`exit(1)` on failure. Run everything: `python3 tools/run_tests.py`
(`--filter`, `--list`, `-v`). Native shim units: `ctest --test-dir
build/ci`. Tests must pass headless — the window layer has a stub backend,
and Vulkan failure degrades gracefully to window-only mode.

**Docs to consult for engine work:** `DESIGN.md` (architecture, §-numbered
and referenced by code comments), `PLAN.md` (task breakdown M0…M6),
`REQUIREMENTS.md` (R-* requirement IDs), `docs/decisions/` (ADRs). Code
comments cite these (§6.2, M0-T8, R-LOOP-1) — follow that style: explain
*why*, cite the design section or task.

## Common pitfalls (verified in this repo)

- **Bare import from a subdirectory fails** — use the package-declaration
  form above. The error message lists the two dirs it searched.
- **Globals initialize in declaration order** — a global whose initializer
  calls a function must be declared *after* everything it depends on
  (`engine.goose` declares the accumulator before the frame-loop state that
  uses `acc_new`).
- **FFI structs must mirror C layout exactly** — fixed-size, no pointers,
  same field order/widths (`EngEventRaw` mirrors C's `EngEvent` field for
  field). Array fields inside mirror structs must be fixed `T[k]`, never
  static-capacity `T[..k]` (the latter adds a length-metadata byte that
  shifts every later field). Arrays cross the boundary as slices
  (`T[:]` arrives at C as {data, len}; C fills up to len and returns how
  many it used).
- **Handle convention**: `0` means invalid/absent; every function tolerates
  a zero handle and fails gracefully rather than crashing.
- **A bare `return` inside a block does NOT return from the block** — it
  returns from *the function the block is written in*, unwinding any calls
  in between. A frame loop written in `main`
  (`engine::run() { dt => { ... return; ... } }`) therefore ends the whole
  program on an early `return` — exit 0, silently, even under `--debug`;
  in a helper it ends just that helper. `guard ... else { return; }`
  behaves the same. Never `return` from a block — fall through / use a
  flag. See `docs/known-issues/bare-return-in-block.md` (and its
  `demo.goose`).
- **Arithmetic happens at the operands' own width — there is no promotion
  to `int`.** `u8 + u8` is an 8-bit add that wraps; mixing same-width
  signed/unsigned (or `u64` with anything signed) is a compile error asking
  for an explicit `as` cast. Unconstrained literals are `i64`. (Reference
  ch. 3.)
- **Float-exact test values**: for deterministic assertions use rates whose
  reciprocals are exact doubles (64 Hz, 16 Hz), or sequences that provably
  don't drift — see `test/unit/40_accumulator/game.goose`.
- **`goose format` after editing**, and `goose check` before running the
  suite — CI runs both.
