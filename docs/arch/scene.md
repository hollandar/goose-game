# `scene` — architecture

The entity arena, built-in components, the transform hierarchy, the
world-transform system, scene serialize/load and prefab instantiation.

**Design (authoritative):** [DESIGN.md §10 — scene, ECS & data
design](../../DESIGN.md) (entities §10.1, built-in components §10.2,
game-owned components §10.3, serialization §10.5).
**API:** [docs/api/scene.md](../api/scene.md)

## Key points

- **Packed, generation-checked handles**: `Entity = u32` as
  `(index:22 | generation:10)`; every access checks the generation —
  stale handles are detectable errors, not UB (R-ENT-1). Arena of free
  lists, `slot_pool`-style.
- **Built-in components are engine-owned and fixed-size** (§10.2):
  Transform, MeshRenderer, Light, RigidBody, Name, Editor. Game-owned
  data rides the §10.3 block API (including the generic `Store<T>`
  container).
- **Pure Goose** — no shim, no native state; the module is heavily
  unit-tested (test/unit entity/component/hierarchy/store suites).
- **Serialization** (§10.5): scene files parse into `SceneRec`s;
  `prefab_instantiate` stamps a parsed scene at a transform.
- The world-transform system composes parent hierarchies; `dirty` flags
  gate recomposition.
