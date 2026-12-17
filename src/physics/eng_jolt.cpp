// Jolt physics shim — M4-T1 version probe + M4-T2 spike surface (the
// HelloWorld port). See eng_jolt.h for the API contract and a worked
// example. PLAN.md M4-T2/T3; DESIGN.md §13.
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
#include <Jolt/Physics/Body/MotionType.h>
#include <Jolt/Physics/Collision/Shape/BoxShape.h>
#include <Jolt/Physics/Collision/Shape/SphereShape.h>
#include <Jolt/Physics/Collision/ObjectLayer.h>
#include <Jolt/Physics/Collision/ObjectLayerPairFilterTable.h>
#include <Jolt/Physics/Collision/BroadPhase/BroadPhaseLayer.h>
#include <Jolt/Physics/Collision/BroadPhase/BroadPhaseLayerInterfaceTable.h>
#include <Jolt/Physics/Collision/BroadPhase/ObjectVsBroadPhaseLayerFilterTable.h>

#include <cstdarg>
#include <cstdio>
#include <memory>
#include <thread>
#include <vector>

namespace {

// --- Shim-internal state ------------------------------------------------------

// The two object layers baked into the shim (HelloWorld's configuration):
// static geometry vs everything that moves. M4-T3 grows layer/mask config.
constexpr JPH::ObjectLayer cLayerNonMoving = 0;
constexpr JPH::ObjectLayer cLayerMoving    = 1;
constexpr uint32_t         cNumLayers      = 2;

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

// One physics world = one PhysicsSystem + its per-step scratch allocator.
// The temp allocator is per world: Jolt's Update borrows it for the
// duration of a step and it is not safe to share across concurrent steps.
struct World {
    std::unique_ptr<JPH::PhysicsSystem>     physics;
    std::unique_ptr<JPH::TempAllocatorImpl> temp_allocator;
    bool broadphase_dirty = true; // bodies added/removed since last step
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

bool motion_to_jolt(uint32_t motion_type, JPH::EMotionType *out_motion,
                    JPH::ObjectLayer *out_layer)
{
    switch (motion_type) {
    case ENG_JOLT_MOTION_STATIC:
        *out_motion = JPH::EMotionType::Static;    *out_layer = cLayerNonMoving; return true;
    case ENG_JOLT_MOTION_KINEMATIC:
        *out_motion = JPH::EMotionType::Kinematic; *out_layer = cLayerMoving;    return true;
    case ENG_JOLT_MOTION_DYNAMIC:
        *out_motion = JPH::EMotionType::Dynamic;   *out_layer = cLayerMoving;    return true;
    default:
        return false;
    }
}

// The shim's baked-in layer configuration (HelloWorld's two layers).
// PhysicsSystem::Init stores references to these, so they must outlive
// every world — one function-local static, constructed once.
//
// Construction order matters: ObjectVsBroadPhaseLayerFilterTable derives
// its filter bits from the pair filter + layer mapping AT CONSTRUCTION
// (a snapshot, not a live view), so the mapping and the enabled pairs
// must be in place before it is built. Hence the explicit ctor order
// here instead of three loose statics. M4-T3 grows per-world config.
struct LayerConfig {
    JPH::BroadPhaseLayerInterfaceTable bp_layers;
    JPH::ObjectLayerPairFilterTable    pair_filter;
    std::unique_ptr<JPH::ObjectVsBroadPhaseLayerFilterTable> obj_vs_bp;

    LayerConfig()
        : bp_layers(cNumLayers, cNumLayers),
          pair_filter(cNumLayers)
    {
        // Semantics are HelloWorld's: non-moving collides with moving only;
        // moving collides with everything.
        bp_layers.MapObjectToBroadPhaseLayer(cLayerNonMoving, JPH::BroadPhaseLayer(0));
        bp_layers.MapObjectToBroadPhaseLayer(cLayerMoving, JPH::BroadPhaseLayer(1));
        pair_filter.EnableCollision(cLayerNonMoving, cLayerMoving);
        pair_filter.EnableCollision(cLayerMoving, cLayerMoving);
        obj_vs_bp = std::make_unique<JPH::ObjectVsBroadPhaseLayerFilterTable>(
            bp_layers, cNumLayers, pair_filter, cNumLayers);
    }
};

const LayerConfig &layer_config()
{
    static const LayerConfig config;
    return config;
}

// Shared tail of the body creators: CreateAndAddBody (HelloWorld's
// shorthand), pack the BodyID into the handle. Static bodies are not
// activated; kinematic/dynamic are. Returns 0 when the body pool is full.
uint64_t body_create_and_pack(World *w, const JPH::BodyCreationSettings &settings,
                              JPH::EMotionType motion)
{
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

uint64_t eng_jolt_init(void)
{
    if (g_system.initialized)
        return ENG_JOLT_SYSTEM_HANDLE; // idempotent (Jolt's registration is global)

    // HelloWorld's init sequence, in Jolt's required order: allocator hook
    // first, then the trace/assert callbacks, factory, type registration.
    JPH::RegisterDefaultAllocator();
    JPH::Trace = &eng_jolt_trace;
#ifdef JPH_ENABLE_ASSERTS
    JPH::AssertFailed = &eng_jolt_assert_failed;
#endif
    JPH::Factory::sInstance = new JPH::Factory();
    JPH::RegisterTypes();

    // One job system for the whole shim (DESIGN.md §13: Jolt's own internal
    // threads are allowed; Goose threads are not involved).
    // hardware_concurrency() can report 0 — Jolt reads -1 as "auto-detect",
    // so the -1 here lands on the safe branch.
    const int num_threads = (int)std::thread::hardware_concurrency() - 1;
    g_system.jobs = std::make_unique<JPH::JobSystemThreadPool>(
        (JPH::uint)JPH::cMaxPhysicsJobs, (JPH::uint)JPH::cMaxPhysicsBarriers,
        num_threads);

    g_system.initialized = true;
    return ENG_JOLT_SYSTEM_HANDLE;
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

uint64_t eng_jolt_world_create(uint64_t system, uint32_t max_bodies,
                               uint32_t max_body_pairs, uint32_t max_contacts)
{
    if (system != ENG_JOLT_SYSTEM_HANDLE || !g_system.initialized)
        return 0;
    if (max_bodies == 0 || max_bodies > JPH::BodyID::cMaxBodyIndex + 1)
        return 0; // Jolt's body array is 24-bit indexed

    const LayerConfig &layers = layer_config(); // configured once, in order

    auto world = std::make_unique<World>();
    world->physics = std::make_unique<JPH::PhysicsSystem>();
    world->physics->Init(max_bodies, 0, max_body_pairs, max_contacts,
                         layers.bp_layers, *layers.obj_vs_bp, layers.pair_filter);
    // 10 MB pre-allocated step scratch — HelloWorld's "typical value".
    world->temp_allocator = std::make_unique<JPH::TempAllocatorImpl>(10 * 1024 * 1024);

    g_system.worlds.push_back(std::move(world));
    return (uint64_t)g_system.worlds.size();
}

void eng_jolt_world_destroy(uint64_t world)
{
    if (world == 0 || world > g_system.worlds.size())
        return;
    // Null the slot; stale handles resolve to null (see world_resolve).
    g_system.worlds[world - 1].reset();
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

uint64_t eng_jolt_body_create_box(uint64_t world, const float half_extents[3],
                                  const float position[3], uint32_t motion_type,
                                  uint64_t user_data)
{
    World *w = world_resolve(world);
    if (w == nullptr || half_extents == nullptr || position == nullptr)
        return 0;
    JPH::EMotionType motion;
    JPH::ObjectLayer layer;
    if (!motion_to_jolt(motion_type, &motion, &layer))
        return 0;

    // BodyCreationSettings takes a Ref on the shape — the raw new() is
    // picked up by the settings/body (HelloWorld's pattern, no leak).
    JPH::BodyCreationSettings settings(
        new JPH::BoxShape(JPH::Vec3(half_extents[0], half_extents[1],
                                    half_extents[2])),
        JPH::RVec3(position[0], position[1], position[2]),
        JPH::Quat::sIdentity(), motion, layer);
    settings.mUserData = user_data; // entity-id bridge (DESIGN.md §13)

    return body_create_and_pack(w, settings, motion);
}

uint64_t eng_jolt_body_create_sphere(uint64_t world, float radius,
                                     const float position[3], uint32_t motion_type,
                                     uint64_t user_data)
{
    World *w = world_resolve(world);
    if (w == nullptr || position == nullptr || radius <= 0.0f)
        return 0;
    JPH::EMotionType motion;
    JPH::ObjectLayer layer;
    if (!motion_to_jolt(motion_type, &motion, &layer))
        return 0;

    JPH::BodyCreationSettings settings(
        new JPH::SphereShape(radius),
        JPH::RVec3(position[0], position[1], position[2]),
        JPH::Quat::sIdentity(), motion, layer);
    settings.mUserData = user_data;

    return body_create_and_pack(w, settings, motion);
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
