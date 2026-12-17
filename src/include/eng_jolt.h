// Jolt physics shim (M4): C ABI over the pinned Jolt Physics 5.x build.
// R-PHY-1 / DESIGN.md §6.2 + §13: opaque u64 handles, flat C types — Goose
// code never sees C++ types.
//
// M4-T1 landed the version probe; M4-T2 (this slice) adds the spike surface
// that ports Jolt's HelloWorld through the shim — system/world lifecycle,
// box + sphere bodies (static/kinematic/dynamic), fixed-step stepping, and
// position/velocity/sleep queries. The full shim core (capsule/convex/
// trimesh shapes, mass/friction/restitution, layer masks + filters,
// character controller, casts, constraints, contact notifications) grows
// here per PLAN.md M4-T3..T8; ADR-06 tracks the surface plan.
//
// Handles: 0 is invalid everywhere. System handles come from eng_jolt_init;
// world handles from eng_jolt_world_create; body handles from the
// eng_jolt_body_create_* calls. Body handles are opaque — never decode them;
// they are only valid within the world they came from.
//
// Example — Jolt's HelloWorld through the shim (the M4-T2 spike scenario):
//   uint64_t sys   = eng_jolt_init();
//   uint64_t world = eng_jolt_world_create(sys, 1024, 1024, 1024);
//   const float half[3] = { 100.0f, 1.0f, 100.0f };  // floor half-extents
//   const float fpos[3] = { 0.0f, -1.0f, 0.0f };     // top face at y = 0
//   uint64_t floor = eng_jolt_body_create_box(world, half, fpos,
//                                              ENG_JOLT_MOTION_STATIC, 0);
//   const float spos[3] = { 0.0f, 2.0f, 0.0f };
//   uint64_t ball = eng_jolt_body_create_sphere(world, 0.5f, spos,
//                                                ENG_JOLT_MOTION_DYNAMIC, 42);
//   const float vel[3] = { 0.0f, -5.0f, 0.0f };
//   eng_jolt_body_set_linear_velocity(world, ball, vel);
//   while (eng_jolt_body_is_active(world, ball))     // until it sleeps
//       eng_jolt_world_step(world, 1.0 / 60.0);
//   eng_jolt_body_remove(world, ball);   eng_jolt_body_destroy(world, ball);
//   eng_jolt_body_remove(world, floor);  eng_jolt_body_destroy(world, floor);
//   eng_jolt_world_destroy(world);
//   eng_jolt_shutdown();
#ifndef ENG_JOLT_H
#define ENG_JOLT_H

#include <stdint.h>

// C ABI on both sides: this header is included from C (tests, Goose's
// generated glue) and from the C++ shim TU (src/physics/eng_jolt.cpp),
// which implements it with extern "C" linkage. First shim header with a
// C++ consumer — the guard is the convention the rest follow as they grow.
#ifdef __cplusplus
extern "C" {
#endif

// Major line of Jolt Physics the engine builds against (R-PHY-1). Lives in the
// header so the ctest and the shim's static_assert check the same constant —
// bumping the pin is a deliberate, build-visible change.
#define ENG_JOLT_REQUIRED_MAJOR 5

// Packed Jolt version of the library engine_native actually built:
// major<<32 | minor<<16 | patch (same scheme as eng_version()). Read from
// Jolt's JPH_VERSION_* macros, so it reports the truth about the pinned build
// rather than a hardcoded guess.
uint64_t eng_jolt_version(void);

// --- Lifecycle ---------------------------------------------------------------

// The only valid system handle while the shim is initialized. eng_jolt_init
// is idempotent (Jolt's type registration is process-global): calling it
// again returns the same handle.
#define ENG_JOLT_SYSTEM_HANDLE ((uint64_t)1)

// Initialize the Jolt runtime: default allocator hook, trace/assert
// callbacks, factory + type registration, and the job system (Jolt's own
// internal threads — DESIGN.md §13; Goose threads are not involved).
// Returns ENG_JOLT_SYSTEM_HANDLE, or 0 on failure. Call before any
// eng_jolt_world_create; pairs with eng_jolt_shutdown at engine teardown.
uint64_t eng_jolt_init(void);

// Tear down every world, join the job threads, unregister Jolt's types and
// drop the factory. No-op if not initialized. After this, eng_jolt_init
// starts fresh.
void eng_jolt_shutdown(void);

// --- World -------------------------------------------------------------------

// Create a physics world on `system` (must be a handle from eng_jolt_init).
// max_bodies/max_body_pairs/max_contacts size Jolt's pools — HelloWorld's
// "simple test" values (1024) are fine for tests; a real project wants
// ~65536. Returns a world handle, or 0 on failure (bad system handle, or
// max_bodies beyond Jolt's 24-bit body index limit).
//
// The layer configuration is baked in for now (HelloWorld's two layers:
// static geometry vs moving bodies); M4-T3 grows per-world layer/mask
// configuration.
uint64_t eng_jolt_world_create(uint64_t system, uint32_t max_bodies,
                               uint32_t max_body_pairs, uint32_t max_contacts);

// Destroy a world and all its bodies. The handle becomes invalid (stale
// handles on any eng_jolt_* call are safe no-ops).
void eng_jolt_world_destroy(uint64_t world);

// Advance the world by dt seconds. Collision steps are computed as one per
// 1/60 s of simulation time (HelloWorld's rule; larger deltas need more
// collision steps to stay stable) — M4-T5 owns the fixed-step accumulator
// that feeds this.
// Returns 0 on a clean step, a nonzero Jolt warning bit if a cache was full
// (contacts/pairs ignored — enlarge the pools), or -1 on an invalid handle.
int eng_jolt_world_step(uint64_t world, double dt);

// --- Bodies ------------------------------------------------------------------

// Motion types (mapped to Jolt's EMotionType + the shim's baked-in layers:
// static -> non-moving layer, kinematic/dynamic -> moving layer).
#define ENG_JOLT_MOTION_STATIC    ((uint32_t)0)
#define ENG_JOLT_MOTION_KINEMATIC ((uint32_t)1)
#define ENG_JOLT_MOTION_DYNAMIC   ((uint32_t)2)

// Create a box body. half_extents = the shape's half-sizes (Jolt's
// BoxShape convention), position = center of mass at creation. user_data
// round-trips to the body (the entity-id bridge, DESIGN.md §13).
// Returns a body handle, or 0 on failure (bad world/pointer, unknown
// motion type, or the body pool is full).
//
//   const float half[3] = { 0.5f, 0.5f, 0.5f };
//   const float pos[3]  = { 0.0f, 5.0f, 0.0f };
//   uint64_t crate = eng_jolt_body_create_box(world, half, pos,
//                                             ENG_JOLT_MOTION_DYNAMIC, entity_id);
uint64_t eng_jolt_body_create_box(uint64_t world, const float half_extents[3],
                                  const float position[3], uint32_t motion_type,
                                  uint64_t user_data);

// Create a sphere body (same contract as eng_jolt_body_create_box; radius
// must be > 0).
uint64_t eng_jolt_body_create_sphere(uint64_t world, float radius,
                                     const float position[3], uint32_t motion_type,
                                     uint64_t user_data);

// Set a body's linear velocity (m/s). No-op on invalid handles.
void eng_jolt_body_set_linear_velocity(uint64_t world, uint64_t body,
                                       const float velocity[3]);

// Is the body actively simulating (awake)? 1 = yes, 0 = no or invalid
// handle. HelloWorld's step loop runs `while (is_active)` — bodies sleep
// once at rest.
int eng_jolt_body_is_active(uint64_t world, uint64_t body);

// Write the body's center-of-mass position into position[3] (meters).
// Invalid handles leave the array zeroed.
void eng_jolt_body_get_position(uint64_t world, uint64_t body, float position[3]);

// Remove a body from the simulation (it keeps its state and could be
// re-added — M4-T3+ exposes re-add). No-op on invalid handles.
void eng_jolt_body_remove(uint64_t world, uint64_t body);

// Destroy a removed body; its handle is no longer valid. No-op on invalid
// handles. (Jolt requires remove before destroy — HelloWorld's teardown
// order, kept as two calls.)
void eng_jolt_body_destroy(uint64_t world, uint64_t body);

#ifdef __cplusplus
}
#endif

#endif // ENG_JOLT_H
