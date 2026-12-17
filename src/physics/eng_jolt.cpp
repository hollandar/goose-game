// Jolt physics shim — M4-T1 version probe, M4-T2 spike surface, M4-T3 shim
// core (shapes, mass/inertia, damping, friction/restitution, configurable
// layers + filters, state getters, impulses, gravity). See eng_jolt.h for
// the API contract and worked examples. PLAN.md M4-T3; DESIGN.md §13;
// ADR-06 (surface plan).
//
// Jolt's headers arrive through Jolt's own PUBLIC include dir (plain -I —
// not -isystem). v5.7.0 is warning-clean under -Wall -Wextra -Werror, so
// the ENGINE_WERROR gate (ENGINE_SHIM_OBJECTS) passes today. If a future
// pin bump makes Jolt's headers noisy, move the Jolt-facing code into its
// own TU compiled warnings-off — the stb_impl/cgltf_impl pattern — rather
// than loosening the gate for shim code.
#include "eng_jolt.h"

#include <Jolt/Jolt.h>

// Version-check macro (R-PHY-1: "Jolt Physics 5.x"). If the pinned tag ever
// drifts off the 5.x line, fail the build here — not silently at runtime.
static_assert(JPH_VERSION_MAJOR == ENG_JOLT_REQUIRED_MAJOR,
              "R-PHY-1: the engine requires Jolt Physics 5.x. If this pin is "
              "ever bumped, update ENG_JOLT_REQUIRED_MAJOR (and "
              "PLAN/REQUIREMENTS) deliberately.");

// Jolt includes (Jolt.h first — Jolt's headers don't include it themselves).
#include <Jolt/RegisterTypes.h>
#include <Jolt/Core/Factory.h>
#include <Jolt/Core/Memory.h>
#include <Jolt/Core/TempAllocator.h>
#include <Jolt/Core/JobSystemThreadPool.h>
#include <Jolt/Physics/PhysicsSettings.h>
#include <Jolt/Physics/PhysicsSystem.h>
#include <Jolt/Physics/EActivation.h>
#include <Jolt/Physics/EPhysicsUpdateError.h>
#include <Jolt/Physics/Body/Body.h>
#include <Jolt/Physics/Body/BodyID.h>
#include <Jolt/Physics/Body/BodyCreationSettings.h>
#include <Jolt/Physics/Body/BodyInterface.h>
#include <Jolt/Physics/Body/BodyLock.h>
#include <Jolt/Physics/Body/MassProperties.h>
#include <Jolt/Physics/Body/MotionType.h>
#include <Jolt/Physics/Collision/Shape/BoxShape.h>
#include <Jolt/Physics/Collision/Shape/SphereShape.h>
#include <Jolt/Physics/Collision/Shape/CapsuleShape.h>
#include <Jolt/Physics/Collision/Shape/ConvexHullShape.h>
#include <Jolt/Physics/Collision/Shape/MeshShape.h>
#include <Jolt/Physics/Collision/ObjectLayer.h>
#include <Jolt/Physics/Collision/ObjectLayerPairFilterTable.h>
#include <Jolt/Physics/Collision/BroadPhase/BroadPhaseLayer.h>
#include <Jolt/Physics/Collision/BroadPhase/BroadPhaseLayerInterfaceTable.h>
#include <Jolt/Physics/Collision/BroadPhase/ObjectVsBroadPhaseLayerFilterTable.h>
#include <Jolt/Math/Mat44.h>

#include <cstdarg>
#include <cstdio>
#include <memory>
#include <thread>
#include <vector>

namespace {

// --- Shim-internal state ------------------------------------------------------

// Default object layers for the motion-type mapping (static -> 0,
// kinematic/dynamic -> 1). Worlds with custom filter configs still have
// layers 0/1 (num_object_layers >= 2 is enforced), so the mapping holds.
constexpr JPH::ObjectLayer cLayerNonMoving = 0;
constexpr JPH::ObjectLayer cLayerMoving    = 1;
constexpr uint32_t         cNumLayers      = 2;

// Shim cap on object/broadphase layers. Jolt itself goes to 255 (ObjectLayer
// is u8), but the filter tables and DBV groups stay sane well below that;
// the engine never needs more.
constexpr uint32_t cMaxShimLayers = 64;

// Jolt trace callback (printf-style, invoked from Jolt's code). Routed to
// stderr for now — there is no log shim yet; M5-T7's logging can re-point
// this at the PHYSICS category.
void eng_jolt_trace(const char *in_fmt, ...)
{
    std::fflush(stdout);
    va_list args;
    va_start(args, in_fmt);
    std::vfprintf(stderr, in_fmt, args);
    va_end(args);
    std::fputc('\n', stderr);
    std::fflush(stderr);
}

#ifdef JPH_ENABLE_ASSERTS
// Jolt assert callback. Printing and returning true makes JPH_ASSERT hit
// JPH_BREAKPOINT (__builtin_trap on GCC/Clang) — a Jolt invariant violation
// fails the ctest loudly instead of continuing in a corrupt state.
bool eng_jolt_assert_failed(const char *in_expr, const char *in_msg,
                            const char *in_file, JPH::uint in_line)
{
    std::fprintf(stderr, "Jolt assert %s:%u: (%s) %s\n",
                 in_file != nullptr ? in_file : "?", in_line,
                 in_expr != nullptr ? in_expr : "?",
                 in_msg  != nullptr ? in_msg  : "");
    return true;
}
#endif // JPH_ENABLE_ASSERTS

// One physics world's collision filter set (R-PHY-8). PhysicsSystem::Init
// stores references, so these live with the world and outlive every step.
//
// Construction order matters: ObjectVsBroadPhaseLayerFilterTable derives
// its filter bits from the pair filter + layer mapping AT CONSTRUCTION (a
// snapshot, not a live view) — configuring the tables afterwards silently
// disables all broadphase collision (the M4-T2 spike's first run fell
// through the floor). Hence the explicit ctor order here.
struct LayerConfig {
    JPH::BroadPhaseLayerInterfaceTable bp_layers;
    JPH::ObjectLayerPairFilterTable    pair_filter;
    std::unique_ptr<JPH::ObjectVsBroadPhaseLayerFilterTable> obj_vs_bp;

    // `cfg` is pre-validated by filter_config_valid; num_obj/num_bp are the
    // resolved dimensions.
    LayerConfig(const eng_jolt_filter_config *cfg, uint32_t num_obj, uint32_t num_bp)
        : bp_layers(num_obj, num_bp),
          pair_filter(num_obj)
    {
        for (uint32_t i = 0; i < num_obj; ++i) {
            const uint32_t bp = (cfg != nullptr && cfg->object_to_broadphase != nullptr)
                ? cfg->object_to_broadphase[i] : i; // identity
            bp_layers.MapObjectToBroadPhaseLayer(JPH::ObjectLayer(i),
                                                 JPH::BroadPhaseLayer(bp));
        }
        if (cfg != nullptr && cfg->can_collide != nullptr) {
            for (uint32_t a = 0; a < num_obj; ++a)
                for (uint32_t b = 0; b < num_obj; ++b)
                    if (cfg->can_collide[size_t(a) * num_obj + b] != 0)
                        pair_filter.EnableCollision(JPH::ObjectLayer(a),
                                                    JPH::ObjectLayer(b));
        } else {
            // Baked-in default (HelloWorld's semantics): non-moving
            // collides with moving only; moving collides with everything.
            pair_filter.EnableCollision(cLayerNonMoving, cLayerMoving);
            pair_filter.EnableCollision(cLayerMoving, cLayerMoving);
        }
        obj_vs_bp = std::make_unique<JPH::ObjectVsBroadPhaseLayerFilterTable>(
            bp_layers, num_bp, pair_filter, num_obj);
    }
};

// Validate a filter config and resolve the effective dimensions. NULL =
// all defaults (2 object layers, identity broadphase mapping, baked-in
// pair semantics). Returns false on anything the shim refuses (and the
// world_create_ex call fails with 0).
bool filter_config_valid(const eng_jolt_filter_config *cfg,
                         uint32_t *out_num_obj, uint32_t *out_num_bp)
{
    const uint32_t num_obj = (cfg != nullptr) ? cfg->num_object_layers : cNumLayers;
    uint32_t num_bp = (cfg != nullptr) ? cfg->num_broadphase_layers : 0;
    if (num_bp == 0)
        num_bp = num_obj; // default: one broadphase group per object layer

    if (num_obj < cNumLayers || num_obj > cMaxShimLayers)
        return false; // >= 2: the motion-type mapping uses layers 0/1
    if (num_bp < 1 || num_bp > cMaxShimLayers)
        return false;
    if (cfg != nullptr && cfg->object_to_broadphase == nullptr && num_bp < num_obj)
        return false; // identity mapping needs one broadphase layer per object layer
    if (cfg != nullptr && cfg->object_to_broadphase != nullptr) {
        for (uint32_t i = 0; i < num_obj; ++i)
            if (cfg->object_to_broadphase[i] >= num_bp)
                return false;
    }
    *out_num_obj = num_obj;
    *out_num_bp  = num_bp;
    return true;
}

// One physics world = one PhysicsSystem + its filters + per-step scratch
// allocator. Declaration order matters at destruction: temp_allocator and
// physics go away before layers (PhysicsSystem::Init stored references).
struct World {
    std::unique_ptr<LayerConfig>               layers;
    std::unique_ptr<JPH::PhysicsSystem>        physics;
    std::unique_ptr<JPH::TempAllocatorImpl>    temp_allocator;
    uint32_t num_object_layers = cNumLayers; // per-body layer validation
    bool     broadphase_dirty  = true;       // bodies added/removed since last step
};

// Process-wide singleton state. RegisterTypes/Factory are process-global
// in Jolt, so the system is too (DESIGN.md §13: eng_jolt_init creates the
// system + job system).
struct SystemState {
    bool initialized = false;
    std::unique_ptr<JPH::JobSystemThreadPool> jobs;
    // World handles = slot index + 1 (0 = invalid). Slots are never reused:
    // destroy nulls the slot, so stale world handles resolve to null.
    std::vector<std::unique_ptr<World>> worlds;
};

SystemState g_system;

World *world_resolve(uint64_t world)
{
    if (world == 0 || world > g_system.worlds.size())
        return nullptr;
    return g_system.worlds[world - 1].get();
}

// Body handles = Jolt BodyID (index + sequence number, uint32) + 1;
// 0 = invalid. The +1 keeps the first body's handle off the invalid value.
JPH::BodyID body_resolve(uint64_t body)
{
    if (body == 0 || body > 0xffffffffull)
        return JPH::BodyID();
    const JPH::uint32 id = (JPH::uint32)(body - 1);
    // BodyID's constructor asserts the broadphase bit is clear — refuse
    // anything that would trip it instead of asserting on a stale handle.
    if (id & JPH::BodyID::cBroadPhaseBit)
        return JPH::BodyID();
    return JPH::BodyID(id);
}

bool body_id_valid(const JPH::BodyID &id)
{
    return id != JPH::BodyID();
}

bool motion_to_jolt(uint32_t motion_type, JPH::EMotionType *out_motion)
{
    switch (motion_type) {
    case ENG_JOLT_MOTION_STATIC:    *out_motion = JPH::EMotionType::Static;    return true;
    case ENG_JOLT_MOTION_KINEMATIC: *out_motion = JPH::EMotionType::Kinematic; return true;
    case ENG_JOLT_MOTION_DYNAMIC:   *out_motion = JPH::EMotionType::Dynamic;   return true;
    default:                        return false;
    }
}

// Resolve a body's object layer: explicit (params.layer, validated against
// the world's filter config) or derived from the motion type.
bool resolve_layer(const World *w, const eng_jolt_body_params *params,
                   JPH::EMotionType motion, JPH::ObjectLayer *out_layer)
{
    if (params != nullptr && params->layer >= 0) {
        if (uint32_t(params->layer) >= w->num_object_layers)
            return false;
        *out_layer = JPH::ObjectLayer(params->layer);
        return true;
    }
    *out_layer = motion == JPH::EMotionType::Static ? cLayerNonMoving : cLayerMoving;
    return true;
}

// Shared tail of the body creators: apply params (user data, damping,
// friction/restitution, mass/inertia mode) to the settings, then
// CreateAndAddBody (HelloWorld's shorthand) and pack the BodyID into the
// handle. Static bodies are not activated; kinematic/dynamic are.
// Returns 0 when the params are invalid or the body pool is full.
uint64_t body_finalize(World *w, JPH::BodyCreationSettings &settings,
                       const eng_jolt_body_params *params, JPH::EMotionType motion)
{
    if (params != nullptr) {
        settings.mUserData = params->user_data;
        if (params->linear_damping  >= 0.0f) settings.mLinearDamping  = params->linear_damping;
        if (params->angular_damping >= 0.0f) settings.mAngularDamping = params->angular_damping;
        if (params->friction        >= 0.0f) settings.mFriction       = params->friction;
        if (params->restitution     >= 0.0f) settings.mRestitution    = params->restitution;

        // Mass/inertia (R-PHY-3): unset -> Jolt derives from density x
        // volume; mass only -> explicit mass, inertia scaled from density;
        // mass + full diagonal inertia -> both verbatim. Mixed inertia
        // (some components set, some not) and inertia without mass are
        // caller errors: refuse, don't guess.
        const bool has_mass    = params->mass > 0.0f;
        const bool any_inertia = params->inertia[0] > 0.0f || params->inertia[1] > 0.0f ||
                                 params->inertia[2] > 0.0f;
        const bool full_inertia = params->inertia[0] > 0.0f && params->inertia[1] > 0.0f &&
                                  params->inertia[2] > 0.0f;
        if (any_inertia && !full_inertia)
            return 0;
        if (full_inertia) {
            if (!has_mass)
                return 0;
            JPH::MassProperties mp;
            mp.mMass = params->mass;
            JPH::Mat44 inertia = JPH::Mat44::sZero();
            inertia.SetDiagonal3(JPH::Vec3(params->inertia[0], params->inertia[1],
                                           params->inertia[2]));
            mp.mInertia = inertia;
            settings.mMassPropertiesOverride = mp;
            settings.mOverrideMassProperties = JPH::EOverrideMassProperties::MassAndInertiaProvided;
        } else if (has_mass) {
            settings.mMassPropertiesOverride.mMass = params->mass;
            settings.mOverrideMassProperties = JPH::EOverrideMassProperties::CalculateInertia;
        }
    }

    const JPH::EActivation activation = motion == JPH::EMotionType::Static
        ? JPH::EActivation::DontActivate
        : JPH::EActivation::Activate;
    const JPH::BodyID id =
        w->physics->GetBodyInterface().CreateAndAddBody(settings, activation);
    if (!body_id_valid(id))
        return 0;
    w->broadphase_dirty = true;
    return (uint64_t)id.GetIndexAndSequenceNumber() + 1;
}

} // anonymous namespace

// Packed Jolt version of the library engine_native built, using the engine's
// major<<32 | minor<<16 | patch scheme (matches eng_version()). Reads the
// JPH_VERSION_* macros from the pinned headers, so it reports what was really
// compiled against. References no Jolt symbols — a compile-time probe.
extern "C" uint64_t eng_jolt_version(void) {
    return ((uint64_t)JPH_VERSION_MAJOR << 32) |
           ((uint64_t)JPH_VERSION_MINOR << 16) |
           (uint64_t)JPH_VERSION_PATCH;
}

uint64_t eng_jolt_init_with(const eng_jolt_init_config *config)
{
    if (g_system.initialized)
        return ENG_JOLT_SYSTEM_HANDLE; // idempotent (Jolt's registration is global)

    // HelloWorld's init sequence, in Jolt's required order: allocator hook
    // first, then the trace/assert callbacks, factory, type registration.
    JPH::RegisterDefaultAllocator();
    JPH::Trace = &eng_jolt_trace;
#ifdef JPH_ENABLE_ASSERTS
    JPH::AssertFailed = &eng_jolt_assert_failed;
#endif // JPH_ENABLE_ASSERTS
    JPH::Factory::sInstance = new JPH::Factory();
    JPH::RegisterTypes();

    // One job system for the whole shim (DESIGN.md §13: Jolt's own internal
    // threads are allowed; Goose threads are not involved). <= 0 threads in
    // the config = Jolt's auto-detect (hardware_concurrency() - 1).
    const int num_threads = (config != nullptr && config->num_job_threads > 0)
        ? config->num_job_threads : -1;
    g_system.jobs = std::make_unique<JPH::JobSystemThreadPool>(
        (JPH::uint)JPH::cMaxPhysicsJobs, (JPH::uint)JPH::cMaxPhysicsBarriers,
        num_threads);

    g_system.initialized = true;
    return ENG_JOLT_SYSTEM_HANDLE;
}

uint64_t eng_jolt_init(void)
{
    return eng_jolt_init_with(nullptr);
}

void eng_jolt_shutdown(void)
{
    if (!g_system.initialized)
        return;
    // Teardown mirrors init: worlds (and their bodies) first, then join the
    // job threads, then the global registrations.
    g_system.worlds.clear();
    g_system.jobs.reset();
    JPH::UnregisterTypes();
    delete JPH::Factory::sInstance;
    JPH::Factory::sInstance = nullptr;
    g_system.initialized = false;
}

uint64_t eng_jolt_world_create_ex(uint64_t system, uint32_t max_bodies,
                                  uint32_t max_body_pairs, uint32_t max_contacts,
                                  const eng_jolt_filter_config *config)
{
    if (system != ENG_JOLT_SYSTEM_HANDLE || !g_system.initialized)
        return 0;
    if (max_bodies == 0 || max_bodies > JPH::BodyID::cMaxBodyIndex + 1)
        return 0; // Jolt's body array is 24-bit indexed

    uint32_t num_obj = 0;
    uint32_t num_bp  = 0;
    if (!filter_config_valid(config, &num_obj, &num_bp))
        return 0;

    auto world = std::make_unique<World>();
    world->layers = std::make_unique<LayerConfig>(config, num_obj, num_bp);
    world->num_object_layers = num_obj;
    world->physics = std::make_unique<JPH::PhysicsSystem>();
    world->physics->Init(max_bodies, 0, max_body_pairs, max_contacts,
                         world->layers->bp_layers, *world->layers->obj_vs_bp,
                         world->layers->pair_filter);
    // 10 MB pre-allocated step scratch — HelloWorld's "typical value".
    world->temp_allocator = std::make_unique<JPH::TempAllocatorImpl>(10 * 1024 * 1024);

    g_system.worlds.push_back(std::move(world));
    return (uint64_t)g_system.worlds.size();
}

uint64_t eng_jolt_world_create(uint64_t system, uint32_t max_bodies,
                               uint32_t max_body_pairs, uint32_t max_contacts)
{
    return eng_jolt_world_create_ex(system, max_bodies, max_body_pairs,
                                    max_contacts, nullptr);
}

void eng_jolt_world_destroy(uint64_t world)
{
    if (world == 0 || world > g_system.worlds.size())
        return;
    // Null the slot; stale handles resolve to null (see world_resolve).
    g_system.worlds[world - 1].reset();
}

void eng_jolt_world_set_gravity(uint64_t world, const float gravity[3])
{
    World *w = world_resolve(world);
    if (w == nullptr || gravity == nullptr)
        return;
    w->physics->SetGravity(JPH::Vec3(gravity[0], gravity[1], gravity[2]));
}

int eng_jolt_world_step(uint64_t world, double dt)
{
    World *w = world_resolve(world);
    if (w == nullptr)
        return -1; // invalid handle

    // HelloWorld: optimize the broadphase once after bodies were added —
    // never every step. The shim tracks "bodies added since last step" and
    // does it automatically on the next step (batch semantics).
    if (w->broadphase_dirty) {
        w->physics->OptimizeBroadPhase();
        w->broadphase_dirty = false;
    }

    // One collision step per 1/60 s of simulation time (HelloWorld's rule;
    // larger deltas need more steps to stay stable). M4-T5 owns the
    // fixed-step accumulator that feeds this.
    const int collision_steps = dt >= 1.0 / 60.0 ? (int)(dt * 60.0 + 0.5) : 1;

    const JPH::EPhysicsUpdateError err = w->physics->Update(
        (float)dt, collision_steps, w->temp_allocator.get(), g_system.jobs.get());
    return (int)err; // 0 = clean; nonzero bits = Jolt warnings (caches full)
}

void eng_jolt_body_params_init(eng_jolt_body_params *p)
{
    if (p == nullptr)
        return;
    p->layer           = -1;   // derive from motion type
    p->mass            = -1.0f; // derive from density x volume
    p->density         = -1.0f; // Jolt default (1000 kg/m^3)
    p->inertia[0]      = -1.0f; // computed from density
    p->inertia[1]      = -1.0f;
    p->inertia[2]      = -1.0f;
    p->linear_damping  = -1.0f; // Jolt default (0.05)
    p->angular_damping = -1.0f; // Jolt default (0.05)
    p->friction        = -1.0f; // Jolt default (0.2)
    p->restitution     = -1.0f; // Jolt default (0.0)
    p->user_data       = 0;
}

uint64_t eng_jolt_body_create_box(uint64_t world, const float half_extents[3],
                                  const float position[3], uint32_t motion_type,
                                  const eng_jolt_body_params *params)
{
    World *w = world_resolve(world);
    if (w == nullptr || half_extents == nullptr || position == nullptr)
        return 0;
    if (half_extents[0] < 0.0f || half_extents[1] < 0.0f || half_extents[2] < 0.0f)
        return 0; // Jolt asserts on negative half-extents; refuse instead
    JPH::EMotionType motion;
    if (!motion_to_jolt(motion_type, &motion))
        return 0;
    JPH::ObjectLayer layer;
    if (!resolve_layer(w, params, motion, &layer))
        return 0;

    // BodyCreationSettings takes a Ref on the shape — the raw new() is
    // picked up by the settings/body (HelloWorld's pattern, no leak).
    JPH::BoxShape *shape =
        new JPH::BoxShape(JPH::Vec3(half_extents[0], half_extents[1], half_extents[2]));
    if (params != nullptr && params->density >= 0.0f)
        shape->SetDensity(params->density); // convex shapes carry the density

    JPH::BodyCreationSettings settings(
        shape, JPH::RVec3(position[0], position[1], position[2]),
        JPH::Quat::sIdentity(), motion, layer);
    return body_finalize(w, settings, params, motion);
}

uint64_t eng_jolt_body_create_sphere(uint64_t world, float radius,
                                     const float position[3], uint32_t motion_type,
                                     const eng_jolt_body_params *params)
{
    World *w = world_resolve(world);
    if (w == nullptr || position == nullptr || radius <= 0.0f)
        return 0;
    JPH::EMotionType motion;
    if (!motion_to_jolt(motion_type, &motion))
        return 0;
    JPH::ObjectLayer layer;
    if (!resolve_layer(w, params, motion, &layer))
        return 0;

    JPH::SphereShape *shape = new JPH::SphereShape(radius);
    if (params != nullptr && params->density >= 0.0f)
        shape->SetDensity(params->density);

    JPH::BodyCreationSettings settings(
        shape, JPH::RVec3(position[0], position[1], position[2]),
        JPH::Quat::sIdentity(), motion, layer);
    return body_finalize(w, settings, params, motion);
}

uint64_t eng_jolt_body_create_capsule(uint64_t world, float half_height_of_cylinder,
                                      float radius, const float position[3],
                                      uint32_t motion_type,
                                      const eng_jolt_body_params *params)
{
    World *w = world_resolve(world);
    if (w == nullptr || position == nullptr)
        return 0;
    if (half_height_of_cylinder <= 0.0f || radius <= 0.0f)
        return 0; // Jolt asserts on non-positive dims; refuse instead
    JPH::EMotionType motion;
    if (!motion_to_jolt(motion_type, &motion))
        return 0;
    JPH::ObjectLayer layer;
    if (!resolve_layer(w, params, motion, &layer))
        return 0;

    JPH::CapsuleShape *shape = new JPH::CapsuleShape(half_height_of_cylinder, radius);
    if (params != nullptr && params->density >= 0.0f)
        shape->SetDensity(params->density);

    JPH::BodyCreationSettings settings(
        shape, JPH::RVec3(position[0], position[1], position[2]),
        JPH::Quat::sIdentity(), motion, layer);
    return body_finalize(w, settings, params, motion);
}

uint64_t eng_jolt_body_create_convex_hull(uint64_t world, const float points[3],
                                          uint32_t num_points,
                                          const float position[3], uint32_t motion_type,
                                          const eng_jolt_body_params *params)
{
    World *w = world_resolve(world);
    if (w == nullptr || points == nullptr || position == nullptr)
        return 0;
    if (num_points < 4)
        return 0; // a hull needs >= 4 points; below that Jolt's algorithm degenerates
    JPH::EMotionType motion;
    if (!motion_to_jolt(motion_type, &motion))
        return 0;
    JPH::ObjectLayer layer;
    if (!resolve_layer(w, params, motion, &layer))
        return 0;

    std::vector<JPH::Vec3> pts(num_points);
    for (uint32_t i = 0; i < num_points; ++i)
        pts[i] = JPH::Vec3(points[3 * size_t(i)], points[3 * size_t(i) + 1],
                           points[3 * size_t(i) + 2]);

    // The settings create the hull lazily (BodyCreationSettings holds the
    // Ref); degenerate input traps in Jolt's hull code, same as using Jolt
    // directly — documented in the header.
    JPH::ConvexHullShapeSettings *shape_settings =
        new JPH::ConvexHullShapeSettings(pts.data(), (int)num_points);
    if (params != nullptr && params->density >= 0.0f)
        shape_settings->SetDensity(params->density);

    JPH::BodyCreationSettings settings(
        shape_settings, JPH::RVec3(position[0], position[1], position[2]),
        JPH::Quat::sIdentity(), motion, layer);
    return body_finalize(w, settings, params, motion);
}

uint64_t eng_jolt_body_create_trimesh(uint64_t world, const float vertices[3],
                                      uint32_t num_vertices,
                                      const uint32_t indices[3], uint32_t num_indices,
                                      const float position[3], uint32_t motion_type,
                                      const eng_jolt_body_params *params)
{
    World *w = world_resolve(world);
    if (w == nullptr || vertices == nullptr || indices == nullptr || position == nullptr)
        return 0;
    if (num_vertices < 3 || num_indices == 0)
        return 0;
    for (uint32_t t = 0; t < num_indices; ++t)
        for (uint32_t k = 0; k < 3; ++k)
            if (indices[3 * size_t(t) + k] >= num_vertices)
                return 0; // out-of-range index; refuse before Jolt reads it
    JPH::EMotionType motion;
    if (!motion_to_jolt(motion_type, &motion))
        return 0;
    JPH::ObjectLayer layer;
    if (!resolve_layer(w, params, motion, &layer))
        return 0;

    // VertexList is Jolt's Array<Float3> (packed, custom allocator) — not
    // std::vector, not Vec3.
    JPH::VertexList verts(num_vertices);
    for (uint32_t i = 0; i < num_vertices; ++i)
        verts[i] = JPH::Float3(vertices[3 * size_t(i)], vertices[3 * size_t(i) + 1],
                               vertices[3 * size_t(i) + 2]);
    JPH::IndexedTriangleList tris(num_indices);
    for (uint32_t t = 0; t < num_indices; ++t)
        tris[t] = JPH::IndexedTriangle(indices[3 * size_t(t)],
                                       indices[3 * size_t(t) + 1],
                                       indices[3 * size_t(t) + 2],
                                       0 /* material index */);

    // Density is ignored for meshes (no volume — give them an explicit mass).
    JPH::MeshShapeSettings *shape_settings =
        new JPH::MeshShapeSettings(verts, tris);

    JPH::BodyCreationSettings settings(
        shape_settings, JPH::RVec3(position[0], position[1], position[2]),
        JPH::Quat::sIdentity(), motion, layer);
    return body_finalize(w, settings, params, motion);
}

void eng_jolt_body_set_linear_velocity(uint64_t world, uint64_t body,
                                       const float velocity[3])
{
    World *w = world_resolve(world);
    const JPH::BodyID id = body_resolve(body);
    if (w == nullptr || velocity == nullptr || !body_id_valid(id))
        return;
    w->physics->GetBodyInterface().SetLinearVelocity(
        id, JPH::Vec3(velocity[0], velocity[1], velocity[2]));
}

void eng_jolt_body_set_angular_velocity(uint64_t world, uint64_t body,
                                        const float velocity[3])
{
    World *w = world_resolve(world);
    const JPH::BodyID id = body_resolve(body);
    if (w == nullptr || velocity == nullptr || !body_id_valid(id))
        return;
    w->physics->GetBodyInterface().SetAngularVelocity(
        id, JPH::Vec3(velocity[0], velocity[1], velocity[2]));
}

void eng_jolt_body_apply_impulse(uint64_t world, uint64_t body,
                                 const float impulse[3])
{
    World *w = world_resolve(world);
    const JPH::BodyID id = body_resolve(body);
    if (w == nullptr || impulse == nullptr || !body_id_valid(id))
        return;
    // BodyInterface::AddImpulse: center of mass, wakes the body, applied at
    // the next step (dv = J/m). Dynamic bodies only — Jolt asserts otherwise.
    w->physics->GetBodyInterface().AddImpulse(
        id, JPH::Vec3(impulse[0], impulse[1], impulse[2]));
}

int eng_jolt_body_is_active(uint64_t world, uint64_t body)
{
    World *w = world_resolve(world);
    const JPH::BodyID id = body_resolve(body);
    if (w == nullptr || !body_id_valid(id))
        return 0;
    return w->physics->GetBodyInterface().IsActive(id) ? 1 : 0;
}

void eng_jolt_body_get_position(uint64_t world, uint64_t body, float position[3])
{
    if (position == nullptr)
        return;
    position[0] = position[1] = position[2] = 0.0f; // invalid handles read as origin
    World *w = world_resolve(world);
    const JPH::BodyID id = body_resolve(body);
    if (w == nullptr || !body_id_valid(id))
        return;
    const JPH::RVec3 p =
        w->physics->GetBodyInterface().GetCenterOfMassPosition(id);
    position[0] = (float)p.GetX();
    position[1] = (float)p.GetY();
    position[2] = (float)p.GetZ();
}

void eng_jolt_body_get_linear_velocity(uint64_t world, uint64_t body,
                                       float velocity[3])
{
    if (velocity == nullptr)
        return;
    velocity[0] = velocity[1] = velocity[2] = 0.0f;
    World *w = world_resolve(world);
    const JPH::BodyID id = body_resolve(body);
    if (w == nullptr || !body_id_valid(id))
        return;
    const JPH::Vec3 v = w->physics->GetBodyInterface().GetLinearVelocity(id);
    velocity[0] = v.GetX();
    velocity[1] = v.GetY();
    velocity[2] = v.GetZ();
}

void eng_jolt_body_get_angular_velocity(uint64_t world, uint64_t body,
                                        float velocity[3])
{
    if (velocity == nullptr)
        return;
    velocity[0] = velocity[1] = velocity[2] = 0.0f;
    World *w = world_resolve(world);
    const JPH::BodyID id = body_resolve(body);
    if (w == nullptr || !body_id_valid(id))
        return;
    const JPH::Vec3 v = w->physics->GetBodyInterface().GetAngularVelocity(id);
    velocity[0] = v.GetX();
    velocity[1] = v.GetY();
    velocity[2] = v.GetZ();
}

void eng_jolt_body_get_rotation(uint64_t world, uint64_t body, float quaternion[4])
{
    if (quaternion == nullptr)
        return;
    quaternion[0] = quaternion[1] = quaternion[2] = quaternion[3] = 0.0f;
    World *w = world_resolve(world);
    const JPH::BodyID id = body_resolve(body);
    if (w == nullptr || !body_id_valid(id))
        return;
    const JPH::Quat q = w->physics->GetBodyInterface().GetRotation(id);
    quaternion[0] = q.GetX();
    quaternion[1] = q.GetY();
    quaternion[2] = q.GetZ();
    quaternion[3] = q.GetW(); // Jolt order: { x, y, z, w }
}

uint64_t eng_jolt_body_get_user_data(uint64_t world, uint64_t body)
{
    World *w = world_resolve(world);
    const JPH::BodyID id = body_resolve(body);
    if (w == nullptr || !body_id_valid(id))
        return 0;
    return w->physics->GetBodyInterface().GetUserData(id);
}

// Friction/restitution live on the Body (not the BodyInterface), so reads
// go through a body lock — the same pattern Jolt's own samples use.
int eng_jolt_body_get_friction(uint64_t world, uint64_t body, float *out_friction)
{
    if (out_friction == nullptr)
        return 0;
    World *w = world_resolve(world);
    const JPH::BodyID id = body_resolve(body);
    if (w == nullptr || !body_id_valid(id))
        return 0;
    JPH::BodyLockRead lock(w->physics->GetBodyLockInterface(), id);
    if (!lock.Succeeded())
        return 0;
    *out_friction = lock.GetBody().GetFriction();
    return 1;
}

int eng_jolt_body_get_restitution(uint64_t world, uint64_t body, float *out_restitution)
{
    if (out_restitution == nullptr)
        return 0;
    World *w = world_resolve(world);
    const JPH::BodyID id = body_resolve(body);
    if (w == nullptr || !body_id_valid(id))
        return 0;
    JPH::BodyLockRead lock(w->physics->GetBodyLockInterface(), id);
    if (!lock.Succeeded())
        return 0;
    *out_restitution = lock.GetBody().GetRestitution();
    return 1;
}

void eng_jolt_body_remove(uint64_t world, uint64_t body)
{
    World *w = world_resolve(world);
    const JPH::BodyID id = body_resolve(body);
    if (w == nullptr || !body_id_valid(id))
        return;
    w->physics->GetBodyInterface().RemoveBody(id);
    w->broadphase_dirty = true;
}

void eng_jolt_body_destroy(uint64_t world, uint64_t body)
{
    World *w = world_resolve(world);
    const JPH::BodyID id = body_resolve(body);
    if (w == nullptr || !body_id_valid(id))
        return;
    w->physics->GetBodyInterface().DestroyBody(id);
}
