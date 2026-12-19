# ADR-07: Generic per-type component stores vs side tables

Status: **Accepted** — 2026-12-19 (task M5-T2)
Context: DESIGN §10.3 (game-owned components) defers the game-component
storage pattern to a spike: "The engine provides generic iteration helpers
(`scene::each_with<T>`) and a **spike (M5-T2)** to test whether per-type
generic stores can make this fully data-driven; if yes, upgrade; if no, side
tables are the documented pattern." DESIGN §19's open item #6 ("Per-type
generic component stores (upgrade path for §10.3)") is resolved here.
Requirements covered: R-ENT-2 (game-code `Script`/tag components) and R-ENT-5
(the ECS API usable from game Goose code). The research question M5-T2 poses:
**does monomorphized per-instantiation state work soundly in Goose?**

## Options

1. **Keep side tables** — document the hand-rolled pattern (DESIGN §10.3's
   `Pickup[>..]` parallel to an entity list, or `dictionary<u32, Pickup>`).
   The engine ships nothing new; every game re-implements entity keying,
   delete-staleness handling, and iteration.
2. **Upgrade to generic stores** — the engine ships a generic `Store<T>` with
   generation-validated set/get/remove/count/clear plus an `each_with<T>`
   iteration helper, instantiable over game-defined component structs.

## Findings (four spikes, Goose v2026.6)

- **S1 — per-instantiation state (same file).** `struct Store<T> { vals: T[>..] }`
  with `store_new/set/get` instantiated over two distinct structs: each
  instantiation owns its storage; a write to one is invisible to the other. ✓
- **S2 — globals are SHARED across instantiations.** A generic `fn which<T>()`
  that pushes to a module-level `g_shared` array: calling `which<i64>()` then
  `which<f64>()` pushes **twice into the same array** (len 2, not 1). Goose
  monomorphizes the body but shares module globals — the C++ template rule.
  **Consequence: a hidden per-type global registry is impossible; store state
  must live in a caller-owned value.** This single constraint shapes the whole
  API.
- **S3 — API shape + two Goose traps.** A slot-indexed store with a per-entry
  generation stamp (mirroring the arena) passes: stale entries unreachable,
  reused slots never alias, and `each_with` mutates components in place through
  `val&`. Two traps found the hard way:
  - *Resizable-field placement*: a struct cannot carry two resizable fields
    ("resizable field `vals` … must be the final field"). The store wraps
    `(stamp, val)` in a `StoreEntry<T>` so `Store<T>` holds exactly one
    resizable array.
  - *Callback binding*: the iteration callback `F` must be a **type parameter
    bound from the trailing block** (the stdlib `each<K, V, F>` shape).
    Declaring `F` as both a type parameter AND an untyped value parameter breaks
    the call's argument binding ("too few arguments: 1 given, 2 needed").
- **S4 — cross-module instantiation (the real case).** A game module defines
  its own `Pickup`/`Health` structs and instantiates the *engine* module's
  generic `Store<T>` over them: two independent stores, set/get round-trip.
  Generic functions monomorphize at the call site against the caller's concrete
  types, across module boundaries. ✓ (Exactly §10.3's game-component scenario.)
- Also verified: `default<T>()` zero-initializes a struct even without field
  defaults (so the store's growth path `StoreEntry<T> { stamp: 0, val:
  default<T>() }` is safe for any component type), and a multi-value return
  `(T, bool)` destructures cleanly (`let p, ok = store_get(...)`).

## Decision

**Upgrade.** The engine ships the generic stores in `scene` (`scene.goose`):
`Store<T>` / `StoreEntry<T>`, `store_new` / `store_set` / `store_get` /
`store_remove` / `store_count` / `store_clear`, and `each_with<T>`. Validation
reuses the arena's generation scheme (`entity_valid` / `entity_generation` /
`entity_pack`), so delete safety (R-ENT-1/7) and reuse-aliasing immunity extend
to game components for free. Side tables remain a valid lower-level fallback,
but **stores are the documented pattern** (§10.3 updated to match).

```goose
struct Pickup { value: i64 = 0, collected: bool = false }  // the game's own type
var pickups = scene::store_new<Pickup>();                  // caller-owned value
scene::store_set(pickups, entity, Pickup { value: 10 });   // generation-validated
let p, ok = scene::store_get(pickups, entity);             // (default, false) if stale
scene::each_with(pickups) { e, p => { p.collected = true; } };  // live-only walk, val&
```

## Consequences

- **Caller-owned state.** The game creates one `Store<T>` per component type and
  owns it as a plain value. S2 (globals shared) forces this:
  `store_new<Pickup>()` and `store_new<Health>()` are independent, and there is
  no hidden per-type registry. `scene::clear()` cannot reach a game's store
  variables — but it invalidates every handle, so all entries retire at once.
- **Delete safety is inherited.** A deleted entity's entries fail the stamp
  check (unreachable); a reused slot never aliases the previous occupant (S3).
  The game never sweeps: `each_with` / `store_count` skip stale entries, and
  reclamation is lazy (slot overwrite or `store_clear`).
- **`each_with` callback contract.** `F(handle, val&)` — `val` is a reference,
  mutated in place (the stdlib `each` convention). `F` must be a trailing-block
  type parameter (the S3 trap, documented at the definition in `scene.goose`).
- **Memory.** Stores are slot-indexed parallel to the arena; the array grows to
  the highest slot ever used and a stale entry holds its slot until reused or
  cleared — the same trade the engine's own component arrays make.
- **Test.** `test/unit/197_store` pins two-type independence, cross-module
  instantiation, delete safety, slot reuse, in-place mutation, and
  remove/clear/clear against the real arena. The four exploratory spikes were
  throwaway; this unit test is the permanent gate.
- **Re-evaluation trigger.** If Goose ever adds per-instantiation globals or
  type registration/reflection, a hidden per-type registry becomes possible and
  the caller-owned constraint could relax. Neither exists in v2026.6; until one
  does, caller-owned stores are the sound pattern.