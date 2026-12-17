// Jolt physics shim (M4): C ABI over the pinned Jolt Physics 5.x build.
// R-PHY-1 / R-PHY-3 / R-PHY-8 / R-PHY-10, DESIGN.md §6.2 + §13: opaque u64
// handles, flat C types — Goose code never sees C++ types.
//
// M4-T1 landed the version probe; M4-T2 ported Jolt's HelloWorld through
// the spike surface; M4-T3 (this slice) grows the shim core: capsule /
// convex-hull / trimesh shapes, mass/inertia (shape-derived or explicit),
// damping, friction/restitution, configurable collision layers + filters
// (R-PHY-8), user-data (entity id) round-trip, state getters for the
// determinism gate (R-PHY-10), impulses and per-world gravity.
// The rest of the surface (character controller, casts, constraints,
// contact notifications) lands per PLAN.md M4-T4..T9; ADR-06 tracks the
// full plan.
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
//   const float half[3] = { 100.0f, 1.0f, 100.0f };  // floor half-extents
//   const float fpos[3] = { 0.0f, -1.0f, 0.0f };     // top face at y = 0
//   uint64_t floor = eng_jolt_body_create_box(world, half, fpos,
//                                              ENG_JOLT_MOTION_STATIC, NULL);
//   const float spos[3] = { 0.0f, 2.0f, 0.0f };
//   eng_jolt_body_params ball_params;
//   eng_jolt_body_params_init(&ball_params);
//   ball_params.user_data = 42;                      // the entity-id bridge
//   uint64_t ball = eng_jolt_body_create_sphere(world, 0.5f, spos,
//                                                ENG_JOLT_MOTION_DYNAMIC,
//                                                &ball_params);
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
// tests and exotic worlds (moon gravity, zero-g) set their own. No-op on
// invalid handles.
//
//   const float g[3] = { 0.0f, -1.62f, 0.0f };   // the Moon
//   eng_jolt_world_set_gravity(world, g);
void eng_jolt_world_set_gravity(uint64_t world, const float gravity[3]);

// Advance the world by dt seconds (this is Jolt's Update: broadphase
// re-optimization after body changes, collision detection, solving, and
// integration — there is no separate "update" call). Collision steps are
// computed as one per 1/60 s of simulation time (HelloWorld's rule; larger
// deltas need more collision steps to stay stable) — M4-T5 owns the
// fixed-step accumulator that feeds this.
// Returns 0 on a clean step, a nonzero Jolt warning bit if a cache was full
// (contacts/pairs ignored — enlarge the pools), or -1 on an invalid handle.
int eng_jolt_world_step(uint64_t world, double dt);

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
typedef struct eng_jolt_body_params {
    int32_t   layer;
    float     mass;
    float     density;
    float     inertia[3];
    float     linear_damping;
    float     angular_damping;
    float     friction;
    float     restitution;
    uint64_t  user_data;
} eng_jolt_body_params;

// Fill `p` with all-defaults (every field unset). Preferred over a braced
// initializer: field order is an implementation detail.
//
//   eng_jolt_body_params p;
//   eng_jolt_body_params_init(&p);
//   p.user_data = entity_id;
//   p.friction  = 0.8f;
void eng_jolt_body_params_init(eng_jolt_body_params *p);

// Create a box body. half_extents = the shape's half-sizes (Jolt's BoxShape
// convention; negative components -> the call returns 0), position = center
// of mass at creation. Returns a body handle, or 0 on failure (bad world/
// pointer, unknown motion type, invalid layer/params, or body pool full).
//
//   const float half[3] = { 0.5f, 0.5f, 0.5f };
//   const float pos[3]  = { 0.0f, 5.0f, 0.0f };
//   eng_jolt_body_params p;
//   eng_jolt_body_params_init(&p);
//   p.user_data = entity_id;
//   uint64_t crate = eng_jolt_body_create_box(world, half, pos,
//                                             ENG_JOLT_MOTION_DYNAMIC, &p);
uint64_t eng_jolt_body_create_box(uint64_t world, const float half_extents[3],
                                  const float position[3], uint32_t motion_type,
                                  const eng_jolt_body_params *params);

// Create a sphere body (same contract as eng_jolt_body_create_box; radius
// must be > 0).
uint64_t eng_jolt_body_create_sphere(uint64_t world, float radius,
                                     const float position[3], uint32_t motion_type,
                                     const eng_jolt_body_params *params);

// Create a capsule body: a cylinder of half-height `half_height_of_cylinder`
// capped by hemispheres of `radius` (both must be > 0; total height =
// 2*half_height + 2*radius). The center of mass is the capsule's center.
uint64_t eng_jolt_body_create_capsule(uint64_t world, float half_height_of_cylinder,
                                      float radius, const float position[3],
                                      uint32_t motion_type,
                                      const eng_jolt_body_params *params);

// Create a body from a convex hull of `num_points` points (3 floats each,
// local space). Jolt computes the hull at creation; the points must form a
// valid 3D hull (>= 4 non-coplanar points — degenerate input traps in
// Jolt's hull algorithm, same as using Jolt directly).
//
//   static const float cube[24] = {           // 8 corners, +/- 0.5
//       -0.5f, -0.5f, -0.5f,  0.5f, -0.5f, -0.5f,
//        0.5f, -0.5f,  0.5f, -0.5f, -0.5f,  0.5f,
//       -0.5f,  0.5f, -0.5f,  0.5f,  0.5f, -0.5f,
//        0.5f,  0.5f,  0.5f, -0.5f,  0.5f,  0.5f };
//   uint64_t rock = eng_jolt_body_create_convex_hull(world, cube, 8, pos,
//                                                    ENG_JOLT_MOTION_DYNAMIC, NULL);
uint64_t eng_jolt_body_create_convex_hull(uint64_t world, const float points[3],
                                          uint32_t num_points,
                                          const float position[3], uint32_t motion_type,
                                          const eng_jolt_body_params *params);

// Create a body from a triangle mesh (trimesh): `num_vertices` vertices
// (3 floats each, local space) and `num_indices` triangles (3 vertex
// indices each; every index must be < num_vertices, else 0). Winding
// decides the face normal (counter-clockwise = front). params.density is
// ignored (meshes carry no volume — give them an explicit mass).
//
//   static const float quad[12] = { -10,0,-10, 10,0,-10, 10,0,10, -10,0,10 };
//   static const uint32_t tris[6] = { 0, 2, 1,  0, 3, 2 };  // normal +y
//   uint64_t ground = eng_jolt_body_create_trimesh(world, quad, 4, tris, 2,
//                              origin, ENG_JOLT_MOTION_STATIC, NULL);
uint64_t eng_jolt_body_create_trimesh(uint64_t world, const float vertices[3],
                                      uint32_t num_vertices,
                                      const uint32_t indices[3], uint32_t num_indices,
                                      const float position[3], uint32_t motion_type,
                                      const eng_jolt_body_params *params);

// Set a body's linear velocity (m/s). No-op on invalid handles.
void eng_jolt_body_set_linear_velocity(uint64_t world, uint64_t body,
                                       const float velocity[3]);

// Set a body's angular velocity (rad/s). No-op on invalid handles.
void eng_jolt_body_set_angular_velocity(uint64_t world, uint64_t body,
                                        const float velocity[3]);

// Apply an impulse (N*s) at the body's center of mass, waking it if asleep
// (Jolt applies it at the next step: dv = J/m for a dynamic body). Dynamic
// bodies only — static/kinematic bodies trap in Jolt, same as using Jolt
// directly. No-op on invalid handles.
//
//   const float jump[3] = { 0.0f, 42.0f, 0.0f };   // a 2 kg body: +21 m/s
//   eng_jolt_body_apply_impulse(world, player, jump);
void eng_jolt_body_apply_impulse(uint64_t world, uint64_t body,
                                 const float impulse[3]);

// Is the body actively simulating (awake)? 1 = yes, 0 = no or invalid
// handle. HelloWorld's step loop runs `while (is_active)` — bodies sleep
// once at rest.
int eng_jolt_body_is_active(uint64_t world, uint64_t body);

// Write the body's center-of-mass position into position[3] (meters).
// Invalid handles leave the array zeroed.
void eng_jolt_body_get_position(uint64_t world, uint64_t body, float position[3]);

// Write the body's linear velocity into velocity[3] (m/s). Invalid handles
// leave the array zeroed.
void eng_jolt_body_get_linear_velocity(uint64_t world, uint64_t body,
                                       float velocity[3]);

// Write the body's angular velocity into velocity[3] (rad/s). Invalid
// handles leave the array zeroed.
void eng_jolt_body_get_angular_velocity(uint64_t world, uint64_t body,
                                        float velocity[3]);

// Write the body's rotation into quaternion[4] as { x, y, z, w } (Jolt's
// component order, w last). Invalid handles leave the array zeroed.
void eng_jolt_body_get_rotation(uint64_t world, uint64_t body, float quaternion[4]);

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

#ifdef __cplusplus
}
#endif

#endif // ENG_JOLT_H
