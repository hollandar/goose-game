# `engine` — architecture

Config, init/shutdown, the `run()` frame loop, time services, the logging
facade and the version string — the entry module every game program
imports.

**Design (authoritative):** [DESIGN.md §4 — the engine entry
module](../../DESIGN.md), [§5 — public API & extension
model](../../DESIGN.md), [§16 — threading & performance
model](../../DESIGN.md).
**API:** [docs/api/engine.md](../api/engine.md)

## Key points

- **The frame loop owns time.** `run()` calls the game's block once per
  rendered frame; the engine ticks fixed-step physics (60 Hz accumulator,
  R-PHY-2) *before* the block and interpolates render transforms after.
  Time-scale and pause are engine state the block may query/modify
  (§4).
- **Blocks, not registrations** (§5.1): a game is a `main()`-style
  program — the engine calls it; the game never registers callbacks with
  the loop.
- **Graceful startup**: `init(cfg) -> bool` — false + logged reason on
  failure; the game exits cleanly, it does not trap.
- **Pure Goose above the shims**: engine.goose drives the window/Vulkan
  shims (`eng_*` C API, §6); no Goose threads — native shims may run
  their own internal threads (Jolt's job system, §16).
- The public surface is the M5-T9 freeze candidate — the API freeze
  checklist is §5.5.
