// Jolt physics shim (M4): C ABI over the pinned Jolt Physics 5.x build.
// R-PHY-1 / R-PHY-3 / R-PHY-8 / R-PHY-10, DESIGN.md §6.2 + §13: opaque u64
// handles, flat C types — Goose code never sees C++ types.
//
// M4-T1 landed the version probe; M4-T2 ported Jolt's HelloWorld through
// the spike surface; M4-T3 grew the shim core: capsule / convex-hull /
// trimesh shapes, mass/inertia (shape-derived or explicit), damping,
// friction/restitution, configurable collision layers + filters
// (R-PHY-8), user-data (entity id) round-trip, state getters for the
// determinism gate (R-PHY-10), impulses and per-world gravity.
// M4-T4 makes the surface Goose-callable (the physics package's first
// consumer): float arrays cross as the eng_types.h { data, len } slices,
// eng_jolt_body_params is reordered padding-free so a Goose struct mirror
// is layout-identical, and world management grows set_transform /
// is_valid / body_count / world_reset (R-PHY-7/9).
// M4-T8 added constraints & joints; M4-T9 the contact readout (the
// debug overlay's manifolds) + the constraint anchor/enumeration
// readouts (R-EDIT-9). ADR-06 tracks the full plan.
//
// Handles: 0 is invalid everywhere. System handles come from eng_jolt_init;
// world handles from eng_jolt_world_create[_ex]; body handles from the
// eng_jolt_body_create_* calls; shape geometry is inline (no shape handles).
// Body handles are opaque — never decode them; they are only valid within
// the world they came from.
//
// Example — Jolt's HelloWorld through the shim (the M4-T2 spike scenario):
//   uint64_t sys   = eng_jolt_init();
//   uint64_t world = eng_jolt_world_create(sys, 1024, 1024, 1024);
//   float half[3] = { 100.0f, 1.0f, 100.0f };  // floor half-extents
//   float fpos[3] = { 0.0f, -1.0f, 0.0f };     // top face at y = 0
//   uint64_t floor = eng_jolt_body_create_box(world,
//       (EngF32Slice){ half, 3 }, (EngF32Slice){ fpos, 3 },
//       ENG_JOLT_MOTION_STATIC, NULL);
//   float spos[3] = { 0.0f, 2.0f, 0.0f };
//   eng_jolt_body_params ball_params;
//   eng_jolt_body_params_init(&ball_params);
//   ball_params.user_data = 42;                      // the entity-id bridge
//   uint64_t ball = eng_jolt_body_create_sphere(world, 0.5f,
//       (EngF32Slice){ spos, 3 }, ENG_JOLT_MOTION_DYNAMIC, &ball_params);
//   float vel[3] = { 0.0f, -5.0f, 0.0f };
//   eng_jolt_body_set_linear_velocity(world, ball, (EngF32Slice){ vel, 3 });
//   while (eng_jolt_body_is_active(world, ball))     // until it sleeps
//       eng_jolt_world_step(world, 1.0 / 60.0);
//   eng_jolt_body_remove(world, ball);   eng_jolt_body_destroy(world, ball);
//   eng_jolt_body_remove(world, floor);  eng_jolt_body_destroy(world, floor);
//   eng_jolt_world_destroy(world);
//   eng_jolt_shutdown();
#ifndef ENG_JOLT_H
#define ENG_JOLT_H

#include <stdint.h>

// Goose slice marshaling types (EngF32Slice / EngF32SliceMut /
// EngU32ConstSlice):
// a Goose `const f32[:]` / `f32[:]` / `const u32[:]` reaches C as
// { data, len }, never a bare pointer (eng_types.h, DESIGN.md §6.2-6.3 —
// the same pattern eng_render_bind_uniform and eng_window_poll_events
// use).
#include "eng_types.h"

// C ABI on both sides: this header is included from C (tests, Goose's
// generated glue) and from the C++ shim TU (src/physics/eng_jolt.cpp),
// which implements it with extern "C" linkage.
#ifdef __cplusplus
extern "C" {
#endif

// Major line of Jolt Physics the engine builds against (R-PHY-1). Lives in
// the header so the ctest and the shim's static_assert check the same
// constant — bumping the pin is a deliberate, build-visible change.
#define ENG_JOLT_REQUIRED_MAJOR 5

// Packed Jolt version of the library engine_native actually built:
// major<<32 | minor<<16 | patch (same scheme as eng_version()). Read from
// Jolt's JPH_VERSION_* macros, so it reports the truth about the pinned
// build rather than a hardcoded guess.
uint64_t eng_jolt_version(void);

// --- Lifecycle ---------------------------------------------------------------

// The only valid system handle while the shim is initialized. eng_jolt_init
// is idempotent (Jolt's type registration is process-global): calling it
// again returns the same handle.
#define ENG_JOLT_SYSTEM_HANDLE ((uint64_t)1)

// Initialization knobs (all optional; NULL / zeroed = defaults).
typedef struct eng_jolt_init_config {
    // Worker threads for Jolt's internal job system (DESIGN.md §13: Jolt's
    // own threads are allowed; Goose threads are not involved). <= 0 =
    // Jolt auto-detect (hardware_concurrency() - 1); > 0 = exact count.
    int32_t num_job_threads;
} eng_jolt_init_config;

// Initialize the Jolt runtime: default allocator hook, trace/assert
// callbacks, factory + type registration, and the job system. Returns
// ENG_JOLT_SYSTEM_HANDLE, or 0 on failure. Call before any
// eng_jolt_world_create; pairs with eng_jolt_shutdown at engine teardown.
//
//   uint64_t sys = eng_jolt_init();               // defaults
//   eng_jolt_init_config cfg = { 4 };             // 4 job threads
//   uint64_t sys = eng_jolt_init_with(&cfg);
uint64_t eng_jolt_init_with(const eng_jolt_init_config *config);
uint64_t eng_jolt_init(void);

// Tear down every world, join the job threads, unregister Jolt's types and
// drop the factory. No-op if not initialized. After this, eng_jolt_init
// starts fresh.
void eng_jolt_shutdown(void);

// --- Worlds ------------------------------------------------------------------

// Collision filter configuration (R-PHY-8: configurable layers/masks).
// Zeroed struct (= Jolt's HelloWorld defaults) means: 2 object layers
// (non-moving=0, moving=1), identity broadphase mapping, and the baked-in
// pair semantics (non-moving collides with moving only; moving with
// everything). All fields optional:
//
//   num_object_layers     2..64 object layers a body can belong to
//                         (>= 2: the motion-type default mapping uses
//                         layers 0 and 1). 0 = default (2).
//   num_broadphase_layers 1..64 broadphase (DBV) groups. 0 = default
//                         (= num_object_layers).
//   object_to_broadphase  [num_object_layers] broadphase layer per object
//                         layer; values must be < num_broadphase_layers.
//                         NULL = identity mapping (requires
//                         num_broadphase_layers >= num_object_layers).
//   can_collide           [num_object_layers * num_object_layers] row-major
//                         0/1 enable matrix for object-vs-object collision.
//                         NULL = the baked-in default pairs above.
typedef struct eng_jolt_filter_config {
    uint32_t              num_object_layers;
    uint32_t              num_broadphase_layers;
    const uint32_t       *object_to_broadphase;
    const uint32_t       *can_collide;
} eng_jolt_filter_config;

// Create a physics world on `system` (must be a handle from eng_jolt_init)
// with a custom filter configuration (`config` NULL = defaults above).
// max_bodies/max_body_pairs/max_contacts size Jolt's pools — HelloWorld's
// "simple test" values (1024) are fine for tests; a real project wants
// ~65536. Returns a world handle, or 0 on failure (bad system handle,
// max_bodies beyond Jolt's 24-bit body index limit, or an invalid config).
//
//   eng_jolt_filter_config fc = { 0 };            // defaults
//   uint64_t world = eng_jolt_world_create_ex(sys, 65536, 65536, 65536, &fc);
uint64_t eng_jolt_world_create_ex(uint64_t system, uint32_t max_bodies,
                                  uint32_t max_body_pairs, uint32_t max_contacts,
                                  const eng_jolt_filter_config *config);

// Same, with the default filter configuration.
uint64_t eng_jolt_world_create(uint64_t system, uint32_t max_bodies,
                               uint32_t max_body_pairs, uint32_t max_contacts);

// Destroy a world and all its bodies. The handle becomes invalid (stale
// handles on any eng_jolt_* call are safe no-ops).
void eng_jolt_world_destroy(uint64_t world);

// Set the world's gravity vector (m/s^2). Jolt's default is (0, -9.81, 0);
// tests and exotic worlds (moon gravity, zero-g) set their own. `gravity`
// is a 3-element slice { x, y, z }; shorter slices are rejected (no-op).
// No-op on invalid handles.
//
//   float g[3] = { 0.0f, -1.62f, 0.0f };         // the Moon
//   eng_jolt_world_set_gravity(world, (EngF32Slice){ g, 3 });
void eng_jolt_world_set_gravity(uint64_t world, EngF32Slice gravity);

// Advance the world by dt seconds (this is Jolt's Update: broadphase
// re-optimization after body changes, collision detection, solving, and
// integration — there is no separate "update" call). Collision steps are
// computed as one per 1/60 s of simulation time (HelloWorld's rule; larger
// deltas need more collision steps to stay stable) — M4-T5 owns the
// fixed-step accumulator that feeds this.
// Returns 0 on a clean step, a nonzero Jolt warning bit if a cache was full
// (contacts/pairs ignored — enlarge the pools), or -1 on an invalid handle.
int eng_jolt_world_step(uint64_t world, double dt);

// Number of bodies currently alive in the world (created through the shim
// and not yet destroyed). 0 on an invalid handle. The reset/leak gate:
// physics.goose's world_reset clears the registry and checks this hits 0
// (R-PHY-9).
uint32_t eng_jolt_world_body_count(uint64_t world);

// Destroy every body in the world (remove + destroy each, in creation
// order) — the editor "stop playing" / level-restart reset (R-PHY-9,
// DESIGN.md §13). The world itself survives (gravity, filters, pools);
// the next step re-optimizes an empty broadphase. No-op on invalid
// handles. Bodies created directly in C outside the shim's creators are
// not tracked — every engine body goes through eng_jolt_body_create_*.
void eng_jolt_world_reset(uint64_t world);

// --- Bodies ------------------------------------------------------------------

// Motion types (the shim's default layer mapping: static -> layer 0,
// kinematic/dynamic -> layer 1; override per body with params.layer).
#define ENG_JOLT_MOTION_STATIC    ((uint32_t)0)
#define ENG_JOLT_MOTION_KINEMATIC ((uint32_t)1)
#define ENG_JOLT_MOTION_DYNAMIC   ((uint32_t)2)

// Body creation parameters. Every field is optional — pass NULL to any
// eng_jolt_body_create_* for Jolt's defaults — and "unset" is spelled per
// field, because 0 is a meaningful value for several of them:
//
//   layer             < 0 (default): derive from motion type
//                     (static -> 0, kinematic/dynamic -> 1).
//                     0..num_object_layers-1: explicit layer (R-PHY-8);
//                     out of range -> the create call returns 0.
//   mass              kg, total mass. < 0 (default): derive from shape
//                     density x volume. > 0 with inertia unset: explicit
//                     mass, inertia scaled from density. Combined with an
//                     explicit inertia below: mass and inertia both as
//                     provided (R-PHY-3).
//   density           kg/m^3 for mass derivation; < 0 (default) = Jolt's
//                     1000. Applies to convex shapes (box/sphere/capsule/
//                     convex hull); ignored for trimeshes.
//   inertia[3]        diagonal inertia (Ixx, Iyy, Izz) about the center of
//                     mass, kg*m^2. All three > 0: used verbatim (requires
//                     mass > 0, else the create call returns 0). Mixed
//                     positive/negative: invalid, returns 0. Default
//                     (< 0): computed from density.
//   linear_damping    dv/dt = -c*v; < 0 (default) = Jolt's 0.05. 0 = none
//                     (exact-integration tests want this).
//   angular_damping   dw/dt = -c*w; < 0 (default) = Jolt's 0.05.
//   friction          dimensionless; < 0 (default) = Jolt's 0.2.
//   restitution       dimensionless; < 0 (default) = Jolt's 0.0.
//   user_data         opaque u64 that round-trips (the entity-id bridge,
//                     DESIGN.md §13); default 0.
//
// Field order is padding-free on every sane ABI (the u64 leads at offset 0,
// everything after is 4 bytes, total size 48): the Goose physics package
// mirrors this struct field-for-field (physics.goose JoltBodyParamsRaw) and
// passes it by reference, so the layouts must be byte-identical with no
// compiler-inserted padding to disagree about.
typedef struct eng_jolt_body_params {
    uint64_t  user_data;       // offset 0
    int32_t   layer;           // 8
    float     mass;            // 12
    float     density;         // 16
    float     inertia[3];      // 20..32
    float     linear_damping;  // 32
    float     angular_damping; // 36
    float     friction;        // 40
    float     restitution;     // 44
} eng_jolt_body_params;        // size 48, no padding anywhere

// Fill `p` with all-defaults (every field unset). Preferred over a braced
// initializer: field order is an implementation detail.
//
//   eng_jolt_body_params p;
//   eng_jolt_body_params_init(&p);
//   p.user_data = entity_id;
//   p.friction  = 0.8f;
void eng_jolt_body_params_init(eng_jolt_body_params *p);

// Create a box body. half_extents = a 3-element slice with the shape's
// half-sizes (Jolt's BoxShape convention; negative components -> the call
// returns 0), position = center of mass at creation (3-element slice).
// Returns a body handle, or 0 on failure (bad world/pointer/short slice,
// unknown motion type, invalid layer/params, or body pool full).
//
//   float half[3] = { 0.5f, 0.5f, 0.5f };
//   float pos[3]  = { 0.0f, 5.0f, 0.0f };
//   eng_jolt_body_params p;
//   eng_jolt_body_params_init(&p);
//   p.user_data = entity_id;
//   uint64_t crate = eng_jolt_body_create_box(world,
//       (EngF32Slice){ half, 3 }, (EngF32Slice){ pos, 3 },
//       ENG_JOLT_MOTION_DYNAMIC, &p);
uint64_t eng_jolt_body_create_box(uint64_t world, EngF32Slice half_extents,
                                  EngF32Slice position, uint32_t motion_type,
                                  const eng_jolt_body_params *params);

// Create a sphere body (same contract as eng_jolt_body_create_box; radius
// must be > 0).
uint64_t eng_jolt_body_create_sphere(uint64_t world, float radius,
                                     EngF32Slice position, uint32_t motion_type,
                                     const eng_jolt_body_params *params);

// Create a capsule body: a cylinder of half-height `half_height_of_cylinder`
// capped by hemispheres of `radius` (both must be > 0; total height =
// 2*half_height + 2*radius). The center of mass is the capsule's center.
uint64_t eng_jolt_body_create_capsule(uint64_t world, float half_height_of_cylinder,
                                      float radius, EngF32Slice position,
                                      uint32_t motion_type,
                                      const eng_jolt_body_params *params);

// Create a body from a convex hull of `num_points` points (3 floats each,
// local space; `points` must hold at least num_points*3 floats). Jolt
// computes the hull at creation; the points must form a valid 3D hull
// (>= 4 non-coplanar points — degenerate input traps in Jolt's hull
// algorithm, same as using Jolt directly).
//
//   static const float cube[24] = {           // 8 corners, +/- 0.5
//       -0.5f, -0.5f, -0.5f,  0.5f, -0.5f, -0.5f,
//        0.5f, -0.5f,  0.5f, -0.5f, -0.5f,  0.5f,
//       -0.5f,  0.5f, -0.5f,  0.5f,  0.5f, -0.5f,
//        0.5f,  0.5f,  0.5f, -0.5f,  0.5f,  0.5f };
//   float pos[3] = { 0.0f, 5.0f, 0.0f };
//   uint64_t rock = eng_jolt_body_create_convex_hull(world,
//       (EngF32Slice){ cube, 24 }, 8, (EngF32Slice){ pos, 3 },
//       ENG_JOLT_MOTION_DYNAMIC, NULL);
uint64_t eng_jolt_body_create_convex_hull(uint64_t world, EngF32Slice points,
                                          uint32_t num_points,
                                          EngF32Slice position,
                                          uint32_t motion_type,
                                          const eng_jolt_body_params *params);

// Create a body from a triangle mesh (trimesh): `vertices` (3 floats each,
// local space) and `indices` (3 vertex indices per triangle, u32 slice;
// every index must be < num_vertices, else 0). Winding decides the face
// normal (counter-clockwise = front). params.density is ignored (meshes
// carry no volume — give them an explicit mass).
//
//   static const float quad[12] = { -10,0,-10, 10,0,-10, 10,0,10, -10,0,10 };
//   static const uint32_t tris[6] = { 0, 2, 1,  0, 3, 2 };  // normal +y
//   float origin[3] = { 0.0f, 0.0f, 0.0f };
//   uint64_t ground = eng_jolt_body_create_trimesh(world,
//       (EngF32Slice){ quad, 12 }, 4, (EngU32ConstSlice){ tris, 6 }, 2,
//       (EngF32Slice){ origin, 3 }, ENG_JOLT_MOTION_STATIC, NULL);
uint64_t eng_jolt_body_create_trimesh(uint64_t world, EngF32Slice vertices,
                                      uint32_t num_vertices,
                                      EngU32ConstSlice indices, uint32_t num_indices,
                                      EngF32Slice position, uint32_t motion_type,
                                      const eng_jolt_body_params *params);

// Set a body's linear velocity (m/s; 3-element slice). No-op on invalid
// handles or short slices.
void eng_jolt_body_set_linear_velocity(uint64_t world, uint64_t body,
                                       EngF32Slice velocity);

// Set a body's angular velocity (rad/s; 3-element slice). No-op on invalid
// handles or short slices.
void eng_jolt_body_set_angular_velocity(uint64_t world, uint64_t body,
                                        EngF32Slice velocity);

// Set a body's center-of-mass position and rotation in one call (the
// teleport primitive — DESIGN.md §13 "scene -> body for teleports/edits").
// `position` is 3 floats (meters), `rotation` 4 floats as { x, y, z, w }
// (Jolt's component order, w last). The rotation must be normalized (the
// call returns 0 when |‖q‖ - 1| > 1e-3 instead of feeding Jolt a broken
// quaternion). Non-static bodies are activated, so a teleport wakes a
// sleeping body (velocities are NOT zeroed — zero them yourself when the
// teleport semantics call for it; physics.goose's body_teleport does).
// Works for every motion type (static bodies move without activating).
// Returns 1 on success, 0 on an invalid handle or bad slice/rotation.
//
//   float at[3] = { 3.0f, 2.0f, 0.0f };
//   float idq[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
//   eng_jolt_body_set_transform(world, crate,
//       (EngF32Slice){ at, 3 }, (EngF32Slice){ idq, 4 });
int eng_jolt_body_set_transform(uint64_t world, uint64_t body,
                                EngF32Slice position, EngF32Slice rotation);

// Apply an impulse (N*s) at the body's center of mass, waking it if asleep
// (Jolt applies it at the next step: dv = J/m for a dynamic body). Dynamic
// bodies only — static/kinematic bodies trap in Jolt, same as using Jolt
// directly. No-op on invalid handles or short slices.
//
//   float jump[3] = { 0.0f, 42.0f, 0.0f };   // a 2 kg body: +21 m/s
//   eng_jolt_body_apply_impulse(world, player,
//       (EngF32Slice){ jump, 3 });
void eng_jolt_body_apply_impulse(uint64_t world, uint64_t body,
                                 EngF32Slice impulse);

// Is the body actively simulating (awake)? 1 = yes, 0 = no or invalid
// handle. HelloWorld's step loop runs `while (is_active)` — bodies sleep
// once at rest.
int eng_jolt_body_is_active(uint64_t world, uint64_t body);

// Does the body handle still name a live body of this world? 1 = yes,
// 0 = no (invalid handle, destroyed body, or wrong world). The ECS-sync
// gate: physics.goose checks this after body removal / world reset to
// detect handle invalidation (R-PHY-7).
int eng_jolt_body_is_valid(uint64_t world, uint64_t body);

// Write the body's center-of-mass position (meters) into `out` (3 floats;
// the shim writes min(out.len, 3) and zero-fills the rest). Invalid handles
// leave the slice zeroed. Jolt stores positions in double precision; the
// f32 boundary rounds (M4-T5's interpolation may revisit the width).
void eng_jolt_body_get_position(uint64_t world, uint64_t body,
                                EngF32SliceMut out);

// Write the body's linear velocity (m/s; 3 floats) into `out`. Invalid
// handles leave the slice zeroed.
void eng_jolt_body_get_linear_velocity(uint64_t world, uint64_t body,
                                       EngF32SliceMut out);

// Write the body's angular velocity (rad/s; 3 floats) into `out`. Invalid
// handles leave the slice zeroed.
void eng_jolt_body_get_angular_velocity(uint64_t world, uint64_t body,
                                        EngF32SliceMut out);

// Write the body's rotation into `out` (4 floats) as { x, y, z, w }
// (Jolt's component order, w last). Invalid handles leave the slice
// zeroed.
void eng_jolt_body_get_rotation(uint64_t world, uint64_t body,
                                EngF32SliceMut out);

// Read the body's user data (the entity-id bridge). 0 on invalid handles.
uint64_t eng_jolt_body_get_user_data(uint64_t world, uint64_t body);

// Read a body's friction / restitution. Return 1 and write *out on success,
// 0 on an invalid handle (out untouched).
int eng_jolt_body_get_friction(uint64_t world, uint64_t body, float *out_friction);
int eng_jolt_body_get_restitution(uint64_t world, uint64_t body, float *out_restitution);

// Remove a body from the simulation (it keeps its state and could be
// re-added — M4-T3+ exposes re-add). No-op on invalid handles.
void eng_jolt_body_remove(uint64_t world, uint64_t body);

// Destroy a removed body; its handle is no longer valid. No-op on invalid
// handles. (Jolt requires remove before destroy — HelloWorld's teardown
// order, kept as two calls.)
void eng_jolt_body_destroy(uint64_t world, uint64_t body);

// --- Character controller (M4-T6; R-PHY-5) ---------------------------------
//
// Jolt's CharacterVirtual: a query-driven kinematic capsule (no rigid
// body — it is not part of the body simulation, it slides through the
// world with shape casts, walks stairs and sticks to floors). The
// application owns the velocity policy; eng_jolt_character_update runs
// Jolt's ExtendedUpdate (move + slide + WalkStairs + StickToFloor) and
// enforces the slope limit internally. Character handles are per-world
// slot handles (slot + 1, 0 = invalid; never reused — a stale handle
// resolves to nothing, the same rule as world handles).
//
// The character's position is its FEET: the capsule is wrapped so its
// bottom sits at the position (Jolt's samples' convention — a game
// spawns the character at ground level, and the camera module adds the
// eye offset on top).

// Ground states (mirrors JPH::CharacterBase::EGroundState; the numeric
// values are the enum's).
#define ENG_JOLT_GROUND_ON_GROUND      0 // supported by walkable ground
#define ENG_JOLT_GROUND_ON_STEEP       1 // on a slope too steep to walk (sliding)
#define ENG_JOLT_GROUND_NOT_SUPPORTED  2 // touching something, not supported (falling)
#define ENG_JOLT_GROUND_IN_AIR         3 // touching nothing

// Character creation params. Reordered padding-free like
// eng_jolt_body_params so a Goose struct mirror is layout-identical
// (pinned by test_jolt_character's static_asserts). Every field is a
// plain value — no sentinels: the defaults below are what
// eng_jolt_character_params_init writes, and create REFUSES anything
// out of range (no silent clamping).
typedef struct eng_jolt_character_params {
    float     radius;        // offset 0:  capsule radius (m, > 0 required)
    float     half_height;   // 4:         capsule cylinder half-height (m, >= 0; 0 = sphere)
    float     max_slope_deg; // 8:         slope limit (deg, 0..89; contacts steeper than
                             //            this do not support the character)
    float     step_up;       // 12:        auto-step max height (m, >= 0; 0 disables
                             //            WalkStairs — ledges block instead)
    float     stick_down;    // 16:        stick-to-floor probe distance (m, >= 0; 0
                             //            disables — the character leaves the ground
                             //            at crests instead of following it)
    float     mass;          // 20:        mass (kg, > 0): the ground-reaction impulse
                             //            the character applies to what it stands on
    uint64_t  user_data;     // 24:        the entity-id bridge (as body params)
} eng_jolt_character_params; // size 32, no padding anywhere

// Fill `p` with the sane defaults: radius 0.4, half-height 0.6 (a 2 m
// capsule), 40-degree slope limit, 0.4 m auto-step, 0.5 m stick-down,
// 70 kg (Jolt's CharacterVirtualSettings defaults, degrees for the
// slope), user data 0.
//
//   eng_jolt_character_params p;
//   eng_jolt_character_params_init(&p);
//   p.user_data = entity_id;
void eng_jolt_character_params_init(eng_jolt_character_params *p);

// Create a character in `world`: a capsule (radius, half_height) with
// its bottom at `position` (3-float slice), rotated by `rotation`
// (4-float slice, { x, y, z, w }, normalized within 1e-3 like bodies —
// usually identity or yaw-only). Returns a character handle, or 0 on
// any refusal (bad world/pointer/short slice, out-of-range params —
// radius/mass <= 0, half-height/step/stick < 0, slope outside 0..89).
//
//   eng_jolt_character_params p;
//   eng_jolt_character_params_init(&p);
//   uint64_t player = eng_jolt_character_create(world,
//       (EngF32Slice){ pos, 3 }, (EngF32Slice){ ident, 4 }, &p);
uint64_t eng_jolt_character_create(uint64_t world, EngF32Slice position,
                                   EngF32Slice rotation,
                                   const eng_jolt_character_params *params);

// Destroy a character; its handle is no longer valid. No-op on invalid
// handles. (CharacterVirtual is query-only — no remove-before-destroy
// dance like bodies.)
void eng_jolt_character_destroy(uint64_t world, uint64_t character);

// 1 when `character` is a live handle of `world`, 0 otherwise.
int eng_jolt_character_is_valid(uint64_t world, uint64_t character);

// Live character count of `world` (world_reset drops them all —
// R-PHY-9's "reset clears everything").
uint32_t eng_jolt_character_count(uint64_t world);

// Write the character's linear velocity (m/s; 3 floats) into `out`.
// Invalid handles leave the slice zeroed.
void eng_jolt_character_get_velocity(uint64_t world, uint64_t character,
                                     EngF32SliceMut out);

// Write the character's velocity (3 floats). No-op on invalid handles.
void eng_jolt_character_set_velocity(uint64_t world, uint64_t character,
                                     EngF32Slice velocity);

// Write the character's position (feet; 3 floats) into `out`. Invalid
// handles leave the slice zeroed.
void eng_jolt_character_get_position(uint64_t world, uint64_t character,
                                     EngF32SliceMut out);

// Teleport: set the position (3 floats), keep the velocity (zero it at
// the caller for teleport semantics — physics::character_teleport does).
// No-op on invalid handles.
void eng_jolt_character_set_position(uint64_t world, uint64_t character,
                                     EngF32Slice position);

// Write the character's rotation into `out` (4 floats, { x, y, z, w }).
// Invalid handles leave the slice zeroed.
void eng_jolt_character_get_rotation(uint64_t world, uint64_t character,
                                     EngF32SliceMut out);

// Set the character's rotation (4 floats, normalized within 1e-3 like
// bodies — refusals are silent no-ops here: rotation edits are not
// error paths). No-op on invalid handles.
void eng_jolt_character_set_rotation(uint64_t world, uint64_t character,
                                     EngF32Slice rotation);

// Read the character's user data (the entity-id bridge). 0 on invalid
// handles.
uint64_t eng_jolt_character_get_user_data(uint64_t world, uint64_t character);

// The ground state (an ENG_JOLT_GROUND_* value) of the character's last
// update. Invalid handles read ENG_JOLT_GROUND_IN_AIR.
int eng_jolt_character_get_ground_state(uint64_t world, uint64_t character);

// Write the ground normal under the character (3 floats; zero when there
// is no ground contact) into `out`. Invalid handles leave it zeroed.
void eng_jolt_character_get_ground_normal(uint64_t world, uint64_t character,
                                          EngF32SliceMut out);

// One movement update: Jolt's ExtendedUpdate — slide through the world
// at the current velocity (CancelVelocityTowardsSteepSlopes enforces
// the slope limit), WalkStairs over obstacles up to step_up, StickToFloor
// down to stick_down. `gravity` (3 floats) is used for the ground-
// reaction impulse and steep-slope sliding only: the CALLER owns the
// velocity integration (Jolt's documented pattern — physics::
// character_move implements it: gravity while airborne, jump-or-push
// while grounded). dt <= 0 is a no-op returning 0. Returns 0, or -1 on
// an invalid handle.
//
// Collision filtering: the character collides with EVERY body in the
// world (allow-all queries) — it is the client-side mover, outside the
// simulation's layer-filter scheme (R-PHY-8 governs body-vs-body).
int eng_jolt_character_update(uint64_t world, uint64_t character,
                              double dt, EngF32Slice gravity);

// --- Ray & shape casts (M4-T7; R-PHY-6) -------------------------------------
//
// Narrow-phase queries against the world's bodies: rays and swept convex
// shapes, plus a point-overlap test. Every result carries the hit body's
// handle, its user data (the entity-id bridge back to the ECS), the hit
// fraction + distance, the world-space surface normal and the hit point —
// everything interaction, camera collision and editor gizmos need.
//
// Casts see EVERY body in the world (allow-all queries, like the
// character controller): R-PHY-8's layer scheme governs body-vs-body
// collision, not queries. Characters have no body of their own
// (CharacterVirtual is query-only), so casts pass through them — a
// camera's sphere cast never collides with the player's own character.
//
// The result struct is padding-free (48 bytes) so a Goose struct mirror
// is layout-identical (pinned by test_jolt_casts's static_asserts).

// One cast hit (or the zeroed miss). `body` is the shim body handle
// (BodyID + 1; 0 = miss), `user_data` the hit body's user data,
// `fraction` the [0, 1] hit position along the cast, `distance` the hit
// distance in meters (fraction * cast length), `normal` the hit surface's
// world-space normal, `position` the world-space hit point (rays: the
// surface point; shape casts: the cast shape's center at contact — where
// a camera, for instance, should stop).
typedef struct eng_jolt_cast_result {
    uint64_t body;        // offset 0:  body handle; 0 = miss
    uint64_t user_data;   // 8:         the hit body's user data
    float    fraction;    // 16:        [0, 1] along the cast
    float    distance;    // 20:        meters
    float    normal[3];   // 24:        world-space surface normal
    float    position[3]; // 36:        world-space hit point
} eng_jolt_cast_result;   // size 48, no padding anywhere

// Ray cast from `origin` along `direction` (any nonzero length —
// normalized internally), up to `max_distance` meters. Returns 1 (hit;
// `out` filled), 0 (miss; `out` zeroed) or -1 (invalid args: bad world /
// NULL out / short slices / zero direction / max_distance <= 0).
//
// Convex shapes are solid: a ray starting inside one hits at fraction 0
// (Jolt's documented behavior). Mesh hits report the triangle normal.
//
//   eng_jolt_cast_result hit;
//   int r = eng_jolt_ray_cast(world, (EngF32Slice){ origin, 3 },
//                             (EngF32Slice){ dir, 3 }, 100.0f, &hit);
//   if (r == 1) { /* hit.body, hit.user_data, hit.distance, hit.normal */ }
int eng_jolt_ray_cast(uint64_t world, EngF32Slice origin, EngF32Slice direction,
                      float max_distance, eng_jolt_cast_result *out);

// Sphere cast: a sphere of `radius` (> 0) centered at `center`, swept
// along `direction` up to `max_distance` meters. Same return rules as
// eng_jolt_ray_cast; `position` is the sphere's center at contact.
//
//   eng_jolt_cast_result hit;
//   int r = eng_jolt_cast_sphere(world, (EngF32Slice){ eye, 3 }, 0.3f,
//                                (EngF32Slice){ look, 3 }, 2.0f, &hit);
int eng_jolt_cast_sphere(uint64_t world, EngF32Slice center, float radius,
                         EngF32Slice direction, float max_distance,
                         eng_jolt_cast_result *out);

// Box cast: an oriented box (`half_extents` all > 0, `rotation`
// normalized within 1e-3 like bodies) centered at `center`, swept along
// `direction`. Same return rules.
int eng_jolt_cast_box(uint64_t world, EngF32Slice center, EngF32Slice rotation,
                      EngF32Slice half_extents, EngF32Slice direction,
                      float max_distance, eng_jolt_cast_result *out);

// Capsule cast: a capsule (`radius` > 0, `half_height` > 0 — Jolt's
// CapsuleShape asserts both) centered at `center` (the cylinder's middle,
// the capsule's center of mass), axis along world +Y, swept along
// `direction`. Same return rules. (Rotated capsule casts are a future
// addition; the axis-aligned sweep covers the editor's volume checks.)
int eng_jolt_cast_capsule(uint64_t world, EngF32Slice center, float radius,
                          float half_height, EngF32Slice direction,
                          float max_distance, eng_jolt_cast_result *out);

// Point overlap (the close-overlap query): does any body's shape contain
// `point`? All shapes are treated as solid (Jolt's CollidePoint). Returns
// 1 (overlap; `out_user_data`, when not NULL, receives the first
// overlapping body's user data), 0 (nothing there) or -1 (invalid args).
// The editor's "what is under the cursor" and trigger-volume checks.
//
//   uint64_t entity = 0;
//   if (eng_jolt_point_overlaps(world, (EngF32Slice){ p, 3 }, &entity) == 1)
//       ... // entity is the body's user data
int eng_jolt_point_overlaps(uint64_t world, EngF32Slice point,
                            uint64_t *out_user_data);

// --- Constraints & joints (M4-T8; R-PHY-4) ------------------------------------
//
// Two-body constraints over the world's bodies: point-to-point (the
// anchor point locked — 3 DOF removed) and hinge (the anchor point
// locked + one free rotation axis). v1 minimum per R-PHY-4 (slider /
// cone / six-dof are later additions); limits, motors and friction are
// Jolt-side future work — v1 hinges are free-spinning and unlimited.
//
// Handles are per-world slots (slot + 1, never reused — the world-
// handle rule): stale handles are safe no-ops everywhere. Constraints
// live in the same allow-all world as casts and the character.
//
// Lifecycle (R-PHY-9): world_reset destroys every constraint. A
// constraint holds raw Body* pointers (Jolt's contract), so the shim
// never lets one dangle: destroying a body auto-destroys every
// constraint attached to it. Both bodies must be live handles of
// `world` and distinct; a constraint between two statics is inert
// (Jolt's IsActive needs at least one dynamic body) but legal.

// Point constraint: body1's and body2's constraint points coincide at
// `anchor` (world space — set both to the same point and the bodies
// stay placed how you want them; the usual choice is the contact
// point). Returns the constraint handle, or 0 on refusal (bad world /
// body / slice, same body twice).
//
//   uint64_t c = eng_jolt_constraint_create_point(world, anchor_body,
//                                                 ball, (EngF32Slice){ p, 3 });
uint64_t eng_jolt_constraint_create_point(uint64_t world, uint64_t body1,
                                          uint64_t body2, EngF32Slice anchor);

// Hinge constraint: same anchor lock as the point constraint, plus one
// free rotation axis (`axis`, any nonzero length — normalized
// internally; the angle-zero reference is derived perpendicular to it,
// so the rest angle is the relative orientation at creation). Returns
// the handle, or 0 on refusal (as above, plus a zero/degenerate axis).
//
//   uint64_t c = eng_jolt_constraint_create_hinge(world, plank, wall,
//                                                 (EngF32Slice){ p, 3 },
//                                                 (EngF32Slice){ axis, 3 });
uint64_t eng_jolt_constraint_create_hinge(uint64_t world, uint64_t body1,
                                          uint64_t body2, EngF32Slice anchor,
                                          EngF32Slice axis);

// Destroy a constraint (unlink from Jolt + free; the handle goes stale —
// safe no-ops everywhere). No-op on an invalid handle.
//
//   eng_jolt_constraint_destroy(world, c);
void eng_jolt_constraint_destroy(uint64_t world, uint64_t constraint);

// True when `constraint` is a live handle of `world` (0/1).
int eng_jolt_constraint_is_valid(uint64_t world, uint64_t constraint);

// Live constraint count of `world` (world_reset drops them all).
uint32_t eng_jolt_constraint_count(uint64_t world);

// Break force (the optional flag; R-PHY-4's breakable joints): the
// constraint snaps — auto-destroyed after the step that exceeds it —
// when a step's linear constraint impulse exceeds `force * dt`
// (Newton-seconds; Jolt exposes the solved Lagrange multiplier, the
// shim compares its length). `force` <= 0 (the default) = unbreakable.
// A broken constraint's handle goes stale (safe no-ops); the bodies
// fly free from the step it broke.
//
//   eng_jolt_constraint_set_break_force(world, c, 5000.0f); // 5 kN
void eng_jolt_constraint_set_break_force(uint64_t world, uint64_t constraint,
                                         float force);

// The hinge's rotation angle from the rest position (radians; the
// angle-zero reference is the creation orientation). 0 for point
// constraints and invalid handles. The gate for "hinge rotates about
// the expected axis".
//
//   float angle = eng_jolt_hinge_get_angle(world, c);
float eng_jolt_hinge_get_angle(uint64_t world, uint64_t constraint);

// --- Constraint readouts (M4-T9; R-EDIT-9) ------------------------------------
//
// The debug overlay's constraint surface: enumerate the live handles
// (the shim is the single source of truth — physics.goose keeps no
// constraint registry) and read each one's world-space anchor + hinge
// axis. The anchor is Jolt's own debug-draw readout: body1's
// center-of-mass transform applied to the constraint's body1-local
// point — the joint's CURRENT world position (it rides the bodies).

// One constraint's anchor readout. Field order is padding-free (the
// u64 handles lead; everything after is 4 bytes — offsets pinned by
// test_jolt_debug's static_asserts; the 4-byte tail pad to the 8-byte
// alignment never carries data). `anchor` is the world-space constraint
// point, `axis` the hinge's world-space rotation axis (zero for point
// constraints), `hinge` 1 for hinges / 0 for points.
typedef struct eng_jolt_constraint_anchor {
    uint64_t body1;      // offset 0:  the constraint's body handles
    uint64_t body2;      // 8:
    float    anchor[3];  // 16:        world-space anchor point
    float    axis[3];    // 28:        world hinge axis (zero = point)
    uint32_t hinge;      // 40:        1 = hinge, 0 = point
} eng_jolt_constraint_anchor; // 44 bytes of data (+4 tail pad)

// Write the `index`-th live constraint's handle (creation order, dead
// slots skipped) into *out_handle. 1 on success, 0 on an invalid world/
// pointer or an index beyond the live count (eng_jolt_constraint_count).
//
//   uint64_t h = 0;
//   uint32_t n = eng_jolt_constraint_count(world);
//   for (uint32_t i = 0; i < n; i++) {
//       if (eng_jolt_constraint_get_handle(world, i, &h)) { /* h */ }
//   }
int eng_jolt_constraint_get_handle(uint64_t world, uint32_t index,
                                   uint64_t *out_handle);

// Write `constraint`'s anchor readout into `out` (zeroed on refusal).
// 1 on success, 0 on an invalid world/handle/pointer. The readout is
// the joint's current world position — step the world first to see a
// moving constraint's anchor follow its bodies.
//
//   eng_jolt_constraint_anchor a;
//   if (eng_jolt_constraint_get_anchor(world, c, &a) == 1)
//       draw_marker(a.anchor, a.hinge ? a.axis : zero);
int eng_jolt_constraint_get_anchor(uint64_t world, uint64_t constraint,
                                   eng_jolt_constraint_anchor *out);

// --- Contacts (M4-T9; R-EDIT-9) ------------------------------------------------
//
// The contact manifolds Jolt reported during the LAST world_step, read
// back for the debug overlay: the contact points, the entity-id bridge
// (user data) and the manifold normal. Captured through a ContactListener
// the shim installs per world — Jolt fires OnContactAdded /
// OnContactPersisted for every ACTIVE manifold during Update, so the
// readout is "what collided in the last step". Two consequences of
// Jolt's listener contract, both documented here because the overlay
// shows them: contacts of fully-slept body pairs are not reported (an
// inactive pair stops producing callbacks), and the list is rebuilt
// every step (a manifold missing from the next step's callbacks is
// gone — no removal bookkeeping).
//
// Per-manifold point cap: ENG_JOLT_CONTACT_MAX_POINTS — the first N
// points of a wider manifold are kept (the simulation is unaffected;
// this is the overlay's readout, and real manifolds carry <= 4).

#define ENG_JOLT_CONTACT_MAX_POINTS 8

// One contact manifold of the last step. `body1`/`body2` are the shim
// body handles (BodyID + 1; Jolt sorts a pair by BodyID — body1's ID <
// body2's ID, manifold swapped along with it, so the normal/points stay
// consistent with the handles), `user_data1/2` the entity-id bridge, `normal` the world-
// space manifold normal (direction 1 -> 2), `penetration_depth` Jolt's
// penetration depth (negative = speculative), `points` the first
// `num_points` world-space contact points on body1's surface, and
// `num_points` how many are valid (<= ENG_JOLT_CONTACT_MAX_POINTS).
// Offsets pinned by test_jolt_debug's static_asserts.
typedef struct eng_jolt_contact {
    uint64_t body1;             // offset 0:  shim body handle
    uint64_t body2;             // 8:
    uint64_t user_data1;        // 16:        body1's user data
    uint64_t user_data2;        // 24:        body2's user data
    float    normal[3];         // 32:        world-space normal (1 -> 2)
    float    penetration_depth; // 44:
    float    points[ENG_JOLT_CONTACT_MAX_POINTS][3]; // 48: world points
    uint32_t num_points;        // 144:
} eng_jolt_contact;             // 148 bytes of data (+4 tail pad)

// Contact manifolds captured in `world`'s last step: 0 before the
// first step, after a world_reset, or on an invalid handle.
uint32_t eng_jolt_contact_count(uint64_t world);

// Write contact `index` into `out` (zeroed on refusal). 1 on success,
// 0 on an invalid world/pointer or an index beyond the count.
//
//   eng_jolt_contact c;
//   uint32_t n = eng_jolt_contact_count(world);
//   for (uint32_t i = 0; i < n; i++)
//       if (eng_jolt_contact_get(world, i, &c) == 1)
//           draw_crosses(c.points, c.num_points);
int eng_jolt_contact_get(uint64_t world, uint32_t index,
                         eng_jolt_contact *out);

#ifdef __cplusplus
}
#endif

#endif // ENG_JOLT_H
