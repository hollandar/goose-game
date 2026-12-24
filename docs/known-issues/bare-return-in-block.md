# Known issue · a bare `return` inside a block exits the enclosing function

**Status:** Goose language quirk (v2026.6), **not** an engine bug. A
workaround is applied where it matters (`tools/bench/bench.goose`). Runnable
demo carried alongside this note: [`demo.goose`](./demo.goose).

## Symptom

A block parameter — a compile-time function value, the form the engine's
frame loop uses (`engine::run() { dt => { ... } };`) — does **not** treat a
bare `return` (a plain `return;`, or a `guard cond else { return; }`) as
"return from the block" or "skip this iteration". The `return` unwinds to
**the function the block is written in**, skipping everything between:

- block written in a **helper** → the helper returns early (the rest of the
  helper is skipped); its caller carries on;
- block written in **`main`** → `main` returns and **the program ends**:
  exit code 0, no error, no stack trace, nothing — even under `--debug`. It
  looks like a clean, successful run.

Because frame loops are blocks written in `main`, an early `return` in a
game's frame block silently ends the whole game: the code after
`engine::run()` (summary, teardown, `engine::shutdown()`) never runs, and
the process still reports success. That combination — silent + exit 0 — is
what makes it easy to miss.

## Where this bit us

**M7-T2** (`tools/bench/bench.goose`): the benchmark frame block used
`return` to bail out early. The run's summary + teardown were skipped and
the process exited 0, which first read as "the bench silently produced no
output." Fixed by restructuring the block to never `return` (see below).

## Fixed in the tree

- `examples/02_lit/game.goose`'s frame block used to contain
  `if !rendered { return; }` (and an `idx` bounds guard) — the same
  shape, harmless only because the paths that reached it always had
  `rendered` true. **Fixed** by guarding the render section
  (`if rendered && idx >= 0 && idx < fbh.len { ... }`) so the block
  falls through instead of unwinding `main`. The normal render path is
  unchanged; 02_lit's CI golden + validation-clean gates pass.

## Workaround

Never `return` from a block. Express the early-out by **falling through** —
restructure with a flag / nested conditionals so control reaches the end of
the block naturally and the loop continues:

```goose
// WRONG — when the block is written in main, this ends the program:
engine::run() { dt => { if !ok { return; } /* ... */ } };

// RIGHT — fall through; the block always runs to its end:
engine::run() { dt => { if ok { /* the work */ } /* else: skip */ } };
```

`tools/bench/bench.goose` uses this pattern: an `alive` flag guards the
crowd loop instead of a `return`, so the frame block never unwinds.

## Repro

```
goose run docs/known-issues/demo.goose
```

Watch **section 4**: a block written literally in `main` whose `return`
ends the program mid-run (exit 0), so the lines after the block never
print. Sections 1–3 give the contrast (a normal-function `return` works),
the precise rule (a block in a helper exits only the helper — `main`
continues), and the workaround.

## Notes

- `guard cond else { return; }` inside a block has the same effect.
- Blocks that `return <value>` behave differently — they trip type-
  inference errors rather than the silent unwind. This note covers the
  bare-return case, which is the one that bites.
- The precise rule, verified against Goose v2026.6: a block's bare
  `return` targets the **lexical function the block literal appears in**,
  not the function that receives/invokes the block, and not the block
  itself.
