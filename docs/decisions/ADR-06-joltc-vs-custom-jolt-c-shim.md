# ADR-06: JoltC vs custom Jolt C shim

Status: **Accepted** — 2026-12-18 (task M4-T2)
Context: R-PHY-1 ("Integrate Jolt Physics 5.x behind a C shim — `extern
"C"` wrappers over the JoltC-style API, *or a purpose-built shim if
JoltC's coverage is insufficient*"), DESIGN §13's shim model (`eng_jolt_*`
with opaque handles; the shim owns the Jolt objects; `user data = entity
id` bridges contacts/casts back to the ECS), and risk §18.1 ("JoltC
coverage is 'work in progress' … Decision point: spike in M4 week 1").
M4-T1 landed the raw-Jolt build foundation (pinned v5.7.0 via FetchContent,
Jolt's own `Build/` CMake); this ADR decides what is built on top of it.

## Options

1. **JoltC** — an existing C binding of Jolt behind our `eng_jolt_*`
   layer. Two independent repos carry the name (neither forks the
   other); both were checked:
   - `SecondHalfGames/JoltC` — the repo REQUIREMENTS.md §References
     cites. Tracks Jolt **5.6.0** ("Update to Jolt Physics 5.6.0" in
     history), **no tags/releases**, continuous corrective + additive
     API churn (const-ness fixes, 32-bit ARM alignment static_assert
     fixes, new exposures per downstream request).
   - `amerkoleci/joltc` — tracks Jolt **v5.7.0**, 173 commits, **no
     tags**, MIT, real GoogleTest suite, ~20 contributors, ~424 KB
     single-TU `joltc.cpp` + ~210 KB header. Verified API churn:
     commit `6ffc8da` *"[BREAKING CHANGE] Removed JPH_Init,
     JPH_Shutdown, expose methods called in Init/Shutdown …"* — and the
     destroy-API design flip-flopped twice (`b0544cb` removed
     `JPH_*_Destroy`, `b6057a0` brought them back). README gates new
     feature work behind sponsorship.
2. **Custom shim** — our own `eng_jolt_*` C ABI written directly against
   raw Jolt (the T1 foundation).
3. **Port the physics into Goose** — rejected without a spike: Jolt is
   the C++ simulation library itself; "porting" means reimplementing a
   rigid-body solver, the opposite of R-PHY-1's intent. (Same shape of
   rejection as ADR-03's option 3.)

## Findings (verified against the repos + the spike)

1. **JoltC would not remove the `eng_jolt_*` layer — it would only
   outsource its bottom half.** JoltC is a 1:1 C binding of Jolt's C++
   API (same surface, same names, same churn). DESIGN §13 still needs
   an engine-facing layer on top regardless: opaque handles, the
   `user data = entity id` bridge, fixed-step integration (R-PHY-2),
   ECS sync, scene-bus contact events. So adopting JoltC means taking
   on a SHA-pinned, tag-less, churning dependency for exactly the part
   with the weakest guarantees — while still writing and owning the
   engine-facing half.
2. **Writing the binding directly against Jolt is cheap.** The M4-T2
   spike ports Jolt's HelloWorld through a custom shim: 410 lines of
   C++ (`src/physics/eng_jolt.cpp`) + 159 lines of header covering
   init (allocator/types/factory/job system), world lifecycle, box +
   sphere bodies (static/kinematic/dynamic), fixed-step stepping with
   automatic broadphase optimization, position/velocity/sleep queries,
   and teardown. The spike passes bit-deterministically (two identical
   runs agree exactly) on all three presets, dev/ci/asan — the
   determinism seed M4-T3's state-hash gate builds on.
3. **Direct integration surfaces Jolt's real gotchas once, in our
   code, documented.** Two found while writing the spike, both of
   which a 1:1 binding would have hidden and then leaked anyway:
   - `ObjectVsBroadPhaseLayerFilterTable` derives its filter bits from
     the pair filter + layer mapping **at construction** (a snapshot,
     not a live view) — configuring the tables afterwards silently
     disables all broadphase collision (the spike's first run fell
     through the floor; the shim's `LayerConfig` now constructs in the
     right order, with the trap documented).
   - Jolt's library is built `-fno-rtti -fno-exceptions`
     (`CPP_RTTI_ENABLED/OFF`); any TU that instantiates Jolt's inline
     header code must match or linking fails on missing typeinfo —
     UBSan's vptr data under the asan preset makes the references
     explicit. The shim TU carries the matching flags
     (`-fno-rtti -fno-exceptions` / `/GR-`), documented in CMake.
4. **The needed surface is all first-class Jolt C++ API** — verified
   while writing the spike and surveying the rest: `CharacterBody`
   (T6), `BodyInterface::CastRay/CastShape` (T7), the
   `TwoBodyConstraint` family (T8), `ContactListener` (notifications),
   table filters (T3 config). Nothing in the required surface depends
   on a binding layer existing.

## Surface table (needed list → where it lands)

| Surface | Jolt v5.7.0 API | Task |
|---|---|---|
| init: allocator, types, factory | `RegisterDefaultAllocator`, `RegisterTypes`, `Factory` | T2 spike ✓; job-thread config T3 ✓ |
| job system + per-step scratch | `JobSystemThreadPool`, `TempAllocatorImpl` | T2 spike ✓ |
| world create/step/teardown | `PhysicsSystem::Init/Update/OptimizeBroadPhase` | T2 spike ✓; gravity setter T3 ✓ |
| bodies: static/kinematic/dynamic | `BodyInterface::CreateAndAddBody/Remove/Destroy` | T2 spike ✓ (box + sphere) |
| mass/inertia, damping | `EOverrideMassProperties` + `MassProperties`; damping settings fields | T3 ✓ |
| shapes: capsule/convex/trimesh | `CapsuleShape` direct; hull/mesh via `ShapeSettings` family | T3 ✓ |
| friction/restitution | per-body `mFriction`/`mRestitution` (per-shape `PhysicsMaterial` regions deferred until a consumer needs them) | T3 ✓ |
| layers/masks + filters (configurable) | per-world `eng_jolt_filter_config` at creation (table filters; HelloWorld's config is the default), per-body `params.layer` | T3 ✓ |
| user-data (entity id) round-trip | `mUserData` / `BodyInterface::GetUserData` | set at T2; gated in T3 ✓ |
| impulses, state getters | `BodyInterface::AddImpulse`, velocity/rotation getters, lock-read material getters | T3 ✓ |
| Goose-callable boundary | float arrays as eng_types.h `{ data, len }` slices; `eng_jolt_body_params` reordered padding-free for the byte-identical Goose mirror (`JoltBodyParamsRaw`, layout pinned by test_jolt_world's static_asserts) | T4 ✓ (breaking to the T3 surface; C tests take slice macros) |
| teleport / ECS sync support | `BodyInterface::SetPositionAndRotation` (+ `EActivation::Activate`, quat-normalization gate at the boundary) as `eng_jolt_body_set_transform`; `eng_jolt_body_is_valid` (R-PHY-7 gate); `eng_jolt_world_body_count` + `eng_jolt_world_reset` (R-PHY-9, tracked via the shim's `live_bodies` list) | T4 ✓ |
| character controller | `CharacterBody`/`CharacterBase` | T6 |
| ray & shape casts | `BodyInterface::CastRay/CastShape` | T7 |
| constraints/joints (hinged/slider/cone…) | `TwoBodyConstraint` family | T8 |
| contact notifications → scene bus | `ContactListener` wiring | T3+ (DESIGN §13) |
| physics debug draw | `DebugRenderer` | T9 |

## Decision

**Custom `eng_jolt_*` shim over raw Jolt v5.7.0** (the T1 foundation).
JoltC is dropped — both repos. R-PHY-1's "purpose-built shim" branch is
the one taken; risk §18.1 and DESIGN open item #8 close with this ADR.

## Consequences

- We own the binding layer: a Jolt pin bump is our problem, mitigated by
  the pinned tag, the `ENG_JOLT_REQUIRED_MAJOR` static_assert (build
  fails on a major-line drift), and the ctest surface (`jolt`,
  `jolt_spike` — the spike binary is a permanent regression gate, not
  throwaway code).
- The shim's TU-flag requirement (`-fno-rtti -fno-exceptions` to match
  Jolt's build config) is documented in CMakeLists; every future
  Jolt-facing TU needs it.
- The `LayerConfig` construction-order trap is documented in the shim
  source; T3's configurable layers must preserve the ordering.
- **Re-evaluation trigger for JoltC**: it would ship tagged releases
  *and* a stable API *and* the engine-facing need shrank to a thin
  binding. None holds today; the first two are upstream's call, the
  third is contradicted by DESIGN §13 (ECS sync, fixed step, scene bus
  are engine behavior no binding provides).
