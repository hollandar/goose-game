// Jolt physics shim — M4-T1 version probe, M4-T2 spike surface, M4-T3 shim
// core (shapes, mass/inertia, damping, friction/restitution, configurable
// layers + filters, state getters, impulses, gravity), M4-T4 Goose
// boundary (float arrays as eng_types.h slices, padding-free params struct)
// + world management (set_transform, is_valid, body_count, world_reset).
// See eng_jolt.h for the API contract and worked examples. PLAN.md
// M4-T3/T4; DESIGN.md §13; ADR-06 (surface plan).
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
#include <Jolt/Physics/Collision/Shape/RotatedTranslatedShape.h>
#include <Jolt/Physics/Collision/ShapeFilter.h>
#include <Jolt/Physics/Collision/ObjectLayer.h>
#include <Jolt/Physics/Collision/ObjectLayerPairFilterTable.h>
#include <Jolt/Physics/Collision/BroadPhase/BroadPhaseLayer.h>
#include <Jolt/Physics/Collision/BroadPhase/BroadPhaseLayerInterfaceTable.h>
#include <Jolt/Physics/Collision/BroadPhase/ObjectVsBroadPhaseLayerFilterTable.h>
#include <Jolt/Physics/Character/CharacterVirtual.h>
#include <Jolt/Physics/Collision/ContactListener.h>
#include <Jolt/Physics/Constraints/PointConstraint.h>
#include <Jolt/Physics/Constraints/HingeConstraint.h>
#include <Jolt/Physics/Collision/NarrowPhaseQuery.h>
#include <Jolt/Physics/Collision/RayCast.h>
#include <Jolt/Physics/Collision/CastResult.h>
#include <Jolt/Physics/Collision/ShapeCast.h>
#include <Jolt/Physics/Collision/CollidePointResult.h>
#include <Jolt/Physics/Collision/CollisionCollectorImpl.h>
#include <Jolt/Math/Mat44.h>
#include <Jolt/Math/Math.h>

#include <algorithm>
#include <cmath>
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <memory>
#include <mutex>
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
                                                 JPH::BroadPhaseLayer(JPH::BroadPhaseLayer::Type(bp)));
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

struct World;

// M4-T9 contact capture: the shim's per-world ContactListener. Jolt
// fires OnContactAdded / OnContactPersisted for every ACTIVE manifold
// during PhysicsSystem::Update — from multiple job threads at once
// (serialized per body pair, concurrent across pairs; Jolt's documented
// contract), so the capture list is mutex-guarded. world_step clears the
// list before each Update and the callbacks refill it: after the step it
// holds exactly the step's active manifolds ("what collided in the last
// step"). OnContactRemoved is deliberately NOT overridden — the rebuild
// makes removal bookkeeping unnecessary (a manifold missing from the
// next step's callbacks is gone), and contacts of fully-slept pairs
// stop being reported (Jolt stops callbacking inactive pairs).
// capture() is defined below World (it needs the full type).
struct ShimContactListener : public JPH::ContactListener {
    World *world; // the owning world (outlives the listener — ~World detaches)

    explicit ShimContactListener(World *inWorld) : world(inWorld) {}

    // The settings parameter is Jolt's out-param for contact overrides;
    // the capture listener accepts every contact as-is (unnamed: it is
    // deliberately untouched).
    void OnContactAdded(const JPH::Body &inBody1, const JPH::Body &inBody2,
                        const JPH::ContactManifold &inManifold,
                        JPH::ContactSettings &) override
    {
        capture(inBody1, inBody2, inManifold);
    }

    void OnContactPersisted(const JPH::Body &inBody1, const JPH::Body &inBody2,
                            const JPH::ContactManifold &inManifold,
                            JPH::ContactSettings &) override
    {
        capture(inBody1, inBody2, inManifold);
    }

private:
    void capture(const JPH::Body &inBody1, const JPH::Body &inBody2,
                 const JPH::ContactManifold &inManifold);
};

// One physics world = one PhysicsSystem + its filters + per-step scratch
// allocator. Declaration order matters at destruction: temp_allocator and
// physics go away before layers (PhysicsSystem::Init stored references).
struct World {
    std::unique_ptr<LayerConfig>               layers;
    std::unique_ptr<JPH::PhysicsSystem>        physics;
    std::unique_ptr<JPH::TempAllocatorImpl>    temp_allocator;
    uint32_t num_object_layers = cNumLayers; // per-body layer validation
    bool     broadphase_dirty  = true;       // bodies added/removed since last step
    // M8-T5/R-PHY-9: the creation parameters, kept for world_reset's
    // PhysicsSystem + scratch-allocator recreate (a reset must leave a
    // bit-identical world to a fresh create — see the reset's comment).
    uint32_t init_max_bodies   = 0;
    uint32_t init_max_pairs    = 0;
    uint32_t init_max_contacts = 0;
    // Live shim-created body handles (BodyID + 1), creation order. Feeds
    // body_count / world_reset / is_valid (R-PHY-9). Linear search is fine
    // at editor scale; revisit only if profiling says otherwise.
    std::vector<uint64_t> live_bodies;
    // Live characters (M4-T6): one record per slot, handle = slot + 1,
    // destroy nulls the slot (never reused — stale handles resolve to
    // null, the world-handle rule). The capsule shape is refcounted by
    // the CharacterVirtual itself; the rec carries the per-update
    // ExtendedUpdateSettings the create params pinned.
    struct CharacterRec {
        std::unique_ptr<JPH::CharacterVirtual> character;
        float step_up   = 0.0f; // auto-step max height (0 disables)
        float stick_down = 0.0f; // stick-to-floor probe distance (0 disables)
    };
    std::vector<std::unique_ptr<CharacterRec>> characters;
    // Live constraints (M4-T8): one record per slot, handle = slot + 1,
    // destroy nulls the slot (never reused — the world-handle rule). The
    // record owns the constraint (Jolt's ConstraintManager unlinks on
    // Remove but does not delete — the caller owns); the body handles
    // record the cascade: destroying a body destroys its constraints
    // (a constraint holds raw Body* pointers, Jolt's contract).
    struct ConstraintRec {
        // Raw, NON-owning: after AddConstraint Jolt owns the constraint
        // (the ConstraintManager stores a Ref<Constraint> that AddRefs;
        // RemoveConstraint Release's it, and RefTarget::Release deletes at
        // zero). The record only tracks it for the cascade + readouts.
        JPH::Constraint *constraint = nullptr;
        uint64_t body1 = 0;          // the shim handles (cascade + docs)
        uint64_t body2 = 0;
        float    break_force = 0.0f; // N; <= 0 = unbreakable (the default)
        bool     hinge = false;      // the angle readout + lambda downcast
    };
    std::vector<std::unique_ptr<ConstraintRec>> constraints;

    // M4-T9 contact capture (R-EDIT-9's overlay readout): the last
    // step's active manifolds, rebuilt every step (world_step clears
    // before Update; the ShimContactListener refills from Jolt's
    // callbacks — which come from job threads, hence the mutex).
    // Declared last so it (and the listener) die before the
    // PhysicsSystem; ~World detaches the listener regardless.
    struct ContactRec {
        uint64_t body1 = 0;          // shim handles (BodyID + 1)
        uint64_t body2 = 0;
        uint64_t user_data1 = 0;     // the entity-id bridge
        uint64_t user_data2 = 0;
        float    normal[3] = { 0.0f, 0.0f, 0.0f }; // world space (1 -> 2)
        float    penetration_depth = 0.0f;
        float    points[ENG_JOLT_CONTACT_MAX_POINTS][3] = {}; // world, on body1
        uint32_t num_points = 0;
    };
    std::mutex              contact_mutex;
    std::vector<ContactRec> contacts;
    std::unique_ptr<ShimContactListener> listener;

    ~World()
    {
        // Detach the contact listener BEFORE the PhysicsSystem dies:
        // Jolt stores a raw pointer. Callbacks only fire during Update
        // (which never runs on a dying world), but a dangling listener
        // pointer inside a destroyed system is one stray Update away
        // from UB — the detach is free insurance for both teardown
        // paths (world_destroy and shutdown's worlds.clear()).
        if (physics != nullptr)
            physics->SetContactListener(nullptr);
    }
};

// Unlink the constraint in slot i and null the slot (handles are never
// reused). Jolt owns it: RemoveConstraint Release's the ConstraintManager's
// Ref, and RefTarget::Release deletes the constraint at zero — so this must
// NOT delete it again. Only the bookkeeping record is freed here.
void constraint_remove_at(World *w, size_t i)
{
    std::unique_ptr<World::ConstraintRec> &slot = w->constraints[i];
    if (slot == nullptr)
        return;
    // Release's Jolt's reference, which deletes the constraint at zero.
    w->physics->RemoveConstraint(slot->constraint);
    slot.reset(); // free the bookkeeping record only (no constraint delete)
}

// ShimContactListener::capture — one active manifold of the step in
// flight. Runs on a Jolt job thread (several at once, serialized per
// body pair): the mutex guards the capture list; the body reads are
// Jolt's documented callback-legal ones (GetID/GetUserData, no locking
// interface). The world-space points are the manifold's base offset +
// the body1-relative points (Jolt's GetWorldSpaceContactPointOn1),
// capped at ENG_JOLT_CONTACT_MAX_POINTS — the overlay's readout, and
// real manifolds carry <= 4 points.
void ShimContactListener::capture(const JPH::Body &inBody1,
                                  const JPH::Body &inBody2,
                                  const JPH::ContactManifold &inManifold)
{
    std::lock_guard<std::mutex> lock(world->contact_mutex);
    World::ContactRec r;
    // Shim body handle = the packed BodyID + 1 (body_resolve's inverse;
    // the broadphase bit is never set on simulated bodies).
    r.body1 = (uint64_t)inBody1.GetID().GetIndexAndSequenceNumber() + 1;
    r.body2 = (uint64_t)inBody2.GetID().GetIndexAndSequenceNumber() + 1;
    r.user_data1 = inBody1.GetUserData();
    r.user_data2 = inBody2.GetUserData();
    const JPH::Vec3 n = inManifold.mWorldSpaceNormal;
    r.normal[0] = n.GetX();
    r.normal[1] = n.GetY();
    r.normal[2] = n.GetZ();
    r.penetration_depth = inManifold.mPenetrationDepth;
    const uint32_t cap = ENG_JOLT_CONTACT_MAX_POINTS;
    const uint32_t npts =
        (uint32_t)inManifold.mRelativeContactPointsOn1.size();
    r.num_points = npts < cap ? npts : cap;
    for (uint32_t i = 0; i < r.num_points; ++i) {
        const JPH::RVec3 p =
            inManifold.mBaseOffset + inManifold.mRelativeContactPointsOn1[i];
        r.points[i][0] = (float)p.GetX();
        r.points[i][1] = (float)p.GetY();
        r.points[i][2] = (float)p.GetZ();
    }
    world->contacts.push_back(std::move(r));
}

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

// --- Goose slice marshaling (M4-T4) ---------------------------------------
//
// A Goose `const f32[:]` / `f32[:]` arrives as an eng_types.h { data, len }
// slice. Input convention: the slice must hold at least `n` elements
// (extras ignored); output convention: zero-fill the caller's whole slice,
// then write min(len, n) elements. Null/short inputs are refusals, never
// reads past the end.

// Does `s` carry at least `n` readable floats?
bool f32_slice_ok(EngF32Slice s, int64_t n)
{
    return s.data != nullptr && s.len >= n;
}

// Read the first 3 floats of `s` as a JPH::Vec3 (caller checked f32_slice_ok).
JPH::Vec3 vec3_of(EngF32Slice s)
{
    return JPH::Vec3(s.data[0], s.data[1], s.data[2]);
}

// Read the first 4 floats of `s` as { x, y, z, w } (caller checked
// f32_slice_ok). Jolt's component order, w last.
JPH::Quat quat_of(EngF32Slice s)
{
    return JPH::Quat(s.data[0], s.data[1], s.data[2], s.data[3]);
}

// Is `q` normalized enough for Jolt's rotation math? SetPositionAndRotation
// feeds the quaternion straight into the body (no renormalization), so a
// visibly-off quaternion is refused at the boundary instead.
bool quat_normalized(EngF32Slice s)
{
    const double x = s.data[0], y = s.data[1], z = s.data[2], w = s.data[3];
    const double len_sq = x * x + y * y + z * z + w * w;
    // |‖q‖ - 1| <= 1e-3 covers f32 round-trips of authored rotations.
    return std::fabs(std::sqrt(len_sq) - 1.0) <= 1e-3;
}

// Zero-fill the caller's whole slice, then copy min(len, n) floats from
// `src` (the get_* pattern: invalid handles read as zeros).
void f32_fill(EngF32SliceMut out, int64_t n, const float *src)
{
    for (int64_t i = 0; i < out.len; ++i)
        out.data[i] = 0.0f;
    const int64_t n_copy = out.len < n ? out.len : n;
    for (int64_t i = 0; i < n_copy; ++i)
        out.data[i] = src[i];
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
    const uint64_t handle = (uint64_t)id.GetIndexAndSequenceNumber() + 1;
    w->live_bodies.push_back(handle); // body_count / world_reset / is_valid
    w->broadphase_dirty = true;
    return handle;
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

// M8-T5: the per-step scratch size from the world's contact pool. The
// dominant per-step temp allocation Jolt makes is the contact-constraint
// buffer: max_contacts x cMaxConstraintSize bytes (ContactConstraint-
// Manager::PrepareConstraintBuffer). cMaxConstraintSize is Jolt-private
// — 504 bytes at the v5.7.0 pin — so the per-constraint size is a
// documented constant here (rounded up to 512); the 65536-contact world
// in test/unit/180_physics is the regression gate if a pin bump outgrows
// the headroom. The 3x covers the rest of the step (the body-pair buffer
// is 16384 x 8 B, plus island-builder links and solver scratch — Jolt's
// own samples run their pools at ~30% of a fixed 32 MB). The 10 MB floor
// keeps HelloWorld-scale worlds at HelloWorld's scratch. world_reset's
// recreate (R-PHY-9) reuses this so a reset world's scratch matches a
// fresh world's byte-for-byte.
static uint64_t temp_allocator_bytes(uint32_t max_contacts)
{
    constexpr uint64_t c_per_constraint_bytes = 512;
    return std::max<uint64_t>(
        10ull * 1024 * 1024,
        (uint64_t)max_contacts * c_per_constraint_bytes * 3 + (1ull << 20));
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
    world->init_max_bodies   = max_bodies;
    world->init_max_pairs    = max_body_pairs;
    world->init_max_contacts = max_contacts;
    world->physics = std::make_unique<JPH::PhysicsSystem>();
    world->physics->Init(max_bodies, 0, max_body_pairs, max_contacts,
                         world->layers->bp_layers, *world->layers->obj_vs_bp,
                         world->layers->pair_filter);
    // Per-step scratch scales with the world's pools — the formula lives
    // in temp_allocator_bytes() above (world_reset's recreate reuses it
    // so a reset world's scratch matches a fresh world's byte-for-byte).
    world->temp_allocator =
        std::make_unique<JPH::TempAllocatorImpl>(
            (size_t)temp_allocator_bytes(max_contacts));

    // M4-T9: the contact-capture listener (the debug overlay's manifold
    // readout). Jolt stores a raw pointer — ~World detaches it before
    // the PhysicsSystem dies.
    world->listener = std::make_unique<ShimContactListener>(world.get());
    world->physics->SetContactListener(world->listener.get());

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

void eng_jolt_world_set_gravity(uint64_t world, EngF32Slice gravity)
{
    World *w = world_resolve(world);
    if (w == nullptr || !f32_slice_ok(gravity, 3))
        return;
    w->physics->SetGravity(vec3_of(gravity));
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

    // M4-T9: the contact readout is per-step — drop the last step's
    // capture; the listener refills it during Update (OnContactAdded /
    // OnContactPersisted fire per active manifold).
    {
        std::lock_guard<std::mutex> lock(w->contact_mutex);
        w->contacts.clear();
    }

    const JPH::EPhysicsUpdateError err = w->physics->Update(
        (float)dt, collision_steps, w->temp_allocator.get(), g_system.jobs.get());

    // Break forces (M4-T8, the optional flag): after the solve, a
    // constraint whose linear Lagrange multiplier (the impulse the
    // solver applied this update — Jolt exposes it per constraint)
    // exceeded break_force * dt snaps: unlink + free, the handle goes
    // stale (safe no-ops), the bodies fly free from here. Point and
    // hinge both expose the point part's lambda; the rotation parts'
    // impulses are v1-out (the linear load is what snaps joints).
    if (!w->constraints.empty()) {
        const float budget = (float)dt; // impulse budget per Newton-second
        for (size_t i = 0; i < w->constraints.size(); ) {
            World::ConstraintRec *rec = w->constraints[i].get();
            if (rec == nullptr) { ++i; continue; } // a destroyed slot
            if (rec->break_force > 0.0f) {
                JPH::Vec3 lambda = rec->hinge
                    ? ((JPH::HingeConstraint *)rec->constraint)->GetTotalLambdaPosition()
                    : ((JPH::PointConstraint *)rec->constraint)->GetTotalLambdaPosition();
                const float limit = rec->break_force * budget;
                if (lambda.LengthSq() > limit * limit) {
                    constraint_remove_at(w, i);
                    continue; // the slot nulled; the handle is stale now
                }
            }
            ++i;
        }
    }
    return (int)err; // 0 = clean; nonzero bits = Jolt warnings (caches full)
}

uint32_t eng_jolt_world_body_count(uint64_t world)
{
    const World *w = world_resolve(world);
    return w != nullptr ? (uint32_t)w->live_bodies.size() : 0;
}

void eng_jolt_world_reset(uint64_t world)
{
    World *w = world_resolve(world);
    if (w == nullptr)
        return;
    // Constraints first (R-PHY-9): they hold raw Body* pointers (Jolt's
    // contract), so every one of them must go before any body does.
    for (size_t i = 0; i < w->constraints.size(); ++i)
        constraint_remove_at(w, i);
    w->constraints.clear();
    // Snapshot: body_destroy mutates live_bodies as it goes. Jolt's
    // teardown order is remove-then-destroy (HelloWorld), kept per body.
    const std::vector<uint64_t> snapshot = w->live_bodies;
    for (uint64_t handle : snapshot) {
        const JPH::BodyID id = body_resolve(handle);
        if (!body_id_valid(id))
            continue;
        w->physics->GetBodyInterface().RemoveBody(id);
        w->physics->GetBodyInterface().DestroyBody(id);
    }
    w->live_bodies.clear();
    w->broadphase_dirty = true; // the next step re-optimizes an empty DBV
    // Characters too (R-PHY-9: reset clears everything). They are
    // query-only — no system registration to unwind, just drop them.
    for (auto &rec : w->characters)
        rec.reset();
    // M4-T9: the contact readout clears with everything else (the last
    // step's manifolds name bodies that no longer exist).
    {
        std::lock_guard<std::mutex> lock(w->contact_mutex);
        w->contacts.clear();
    }

    // M8-T5/R-PHY-9: recreate the PhysicsSystem + scratch allocator so
    // the post-reset world is BIT-IDENTICAL to a fresh create. Destroying
    // every body leaves residual internals behind — the DBV's tree shape,
    // the body-slot free lists, the contact containers — and they survive
    // into the next run, perturbing the float ordering of the first
    // contacts (the reset-and-replay gate test/unit/219 measured exactly
    // this divergence at the first floor contact; a fresh world hashes
    // identically, a reused one did not). Everything the world owns
    // outside the system survives by contract (layers/filters, the world
    // handle); gravity is read back before the swap and re-applied after,
    // and the listener is re-registered (Jolt stores a raw pointer;
    // ~World's detach still covers teardown).
    const JPH::Vec3 gravity = w->physics->GetGravity();
    w->physics->SetContactListener(nullptr);
    w->physics.reset();
    w->temp_allocator.reset();
    w->physics = std::make_unique<JPH::PhysicsSystem>();
    w->physics->Init(w->init_max_bodies, 0, w->init_max_pairs,
                     w->init_max_contacts, w->layers->bp_layers,
                     *w->layers->obj_vs_bp, w->layers->pair_filter);
    w->temp_allocator = std::make_unique<JPH::TempAllocatorImpl>(
        (size_t)temp_allocator_bytes(w->init_max_contacts));
    w->physics->SetContactListener(w->listener.get());
    w->physics->SetGravity(gravity);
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

uint64_t eng_jolt_body_create_box(uint64_t world, EngF32Slice half_extents,
                                  EngF32Slice position, uint32_t motion_type,
                                  const eng_jolt_body_params *params)
{
    World *w = world_resolve(world);
    if (w == nullptr || !f32_slice_ok(half_extents, 3) || !f32_slice_ok(position, 3))
        return 0;
    if (half_extents.data[0] < 0.0f || half_extents.data[1] < 0.0f ||
        half_extents.data[2] < 0.0f)
        return 0; // Jolt asserts on negative half-extents; refuse instead
    JPH::EMotionType motion;
    if (!motion_to_jolt(motion_type, &motion))
        return 0;
    JPH::ObjectLayer layer;
    if (!resolve_layer(w, params, motion, &layer))
        return 0;

    // BodyCreationSettings takes a Ref on the shape — the raw new() is
    // picked up by the settings/body (HelloWorld's pattern, no leak).
    JPH::BoxShape *shape = new JPH::BoxShape(JPH::Vec3(
        half_extents.data[0], half_extents.data[1], half_extents.data[2]));
    if (params != nullptr && params->density >= 0.0f)
        shape->SetDensity(params->density); // convex shapes carry the density

    JPH::BodyCreationSettings settings(
        shape, JPH::RVec3(position.data[0], position.data[1], position.data[2]),
        JPH::Quat::sIdentity(), motion, layer);
    return body_finalize(w, settings, params, motion);
}

uint64_t eng_jolt_body_create_sphere(uint64_t world, float radius,
                                     EngF32Slice position, uint32_t motion_type,
                                     const eng_jolt_body_params *params)
{
    World *w = world_resolve(world);
    if (w == nullptr || !f32_slice_ok(position, 3) || radius <= 0.0f)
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
        shape, JPH::RVec3(position.data[0], position.data[1], position.data[2]),
        JPH::Quat::sIdentity(), motion, layer);
    return body_finalize(w, settings, params, motion);
}

uint64_t eng_jolt_body_create_capsule(uint64_t world, float half_height_of_cylinder,
                                      float radius, EngF32Slice position,
                                      uint32_t motion_type,
                                      const eng_jolt_body_params *params)
{
    World *w = world_resolve(world);
    if (w == nullptr || !f32_slice_ok(position, 3))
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
        shape, JPH::RVec3(position.data[0], position.data[1], position.data[2]),
        JPH::Quat::sIdentity(), motion, layer);
    return body_finalize(w, settings, params, motion);
}

uint64_t eng_jolt_body_create_convex_hull(uint64_t world, EngF32Slice points,
                                          uint32_t num_points,
                                          EngF32Slice position,
                                          uint32_t motion_type,
                                          const eng_jolt_body_params *params)
{
    World *w = world_resolve(world);
    if (w == nullptr || !f32_slice_ok(position, 3))
        return 0;
    if (num_points < 4)
        return 0; // a hull needs >= 4 points; below that Jolt's algorithm degenerates
    if (!f32_slice_ok(points, int64_t(num_points) * 3))
        return 0; // the slice must hold every point
    JPH::EMotionType motion;
    if (!motion_to_jolt(motion_type, &motion))
        return 0;
    JPH::ObjectLayer layer;
    if (!resolve_layer(w, params, motion, &layer))
        return 0;

    std::vector<JPH::Vec3> pts(num_points);
    for (uint32_t i = 0; i < num_points; ++i)
        pts[i] = JPH::Vec3(points.data[3 * size_t(i)], points.data[3 * size_t(i) + 1],
                           points.data[3 * size_t(i) + 2]);

    // The settings create the hull lazily (BodyCreationSettings holds the
    // Ref); degenerate input traps in Jolt's hull code, same as using Jolt
    // directly — documented in the header.
    JPH::ConvexHullShapeSettings *shape_settings =
        new JPH::ConvexHullShapeSettings(pts.data(), (int)num_points);
    if (params != nullptr && params->density >= 0.0f)
        shape_settings->SetDensity(params->density);

    JPH::BodyCreationSettings settings(
        shape_settings, JPH::RVec3(position.data[0], position.data[1], position.data[2]),
        JPH::Quat::sIdentity(), motion, layer);
    return body_finalize(w, settings, params, motion);
}

uint64_t eng_jolt_body_create_trimesh(uint64_t world, EngF32Slice vertices,
                                      uint32_t num_vertices,
                                      EngU32ConstSlice indices, uint32_t num_indices,
                                      EngF32Slice position, uint32_t motion_type,
                                      const eng_jolt_body_params *params)
{
    World *w = world_resolve(world);
    if (w == nullptr || !f32_slice_ok(position, 3))
        return 0;
    if (num_vertices < 3 || num_indices == 0)
        return 0;
    if (!f32_slice_ok(vertices, int64_t(num_vertices) * 3) ||
        indices.data == nullptr || indices.len < int64_t(num_indices) * 3)
        return 0; // the slices must hold every vertex / triangle corner
    for (uint32_t t = 0; t < num_indices; ++t)
        for (uint32_t k = 0; k < 3; ++k)
            if (indices.data[3 * size_t(t) + k] >= num_vertices)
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
        verts[i] = JPH::Float3(vertices.data[3 * size_t(i)],
                               vertices.data[3 * size_t(i) + 1],
                               vertices.data[3 * size_t(i) + 2]);
    JPH::IndexedTriangleList tris(num_indices);
    for (uint32_t t = 0; t < num_indices; ++t)
        tris[t] = JPH::IndexedTriangle(indices.data[3 * size_t(t)],
                                       indices.data[3 * size_t(t) + 1],
                                       indices.data[3 * size_t(t) + 2],
                                       0 /* material index */);

    // Density is ignored for meshes (no volume — give them an explicit mass).
    JPH::MeshShapeSettings *shape_settings =
        new JPH::MeshShapeSettings(verts, tris);

    JPH::BodyCreationSettings settings(
        shape_settings,
        JPH::RVec3(position.data[0], position.data[1], position.data[2]),
        JPH::Quat::sIdentity(), motion, layer);
    return body_finalize(w, settings, params, motion);
}

void eng_jolt_body_set_linear_velocity(uint64_t world, uint64_t body,
                                       EngF32Slice velocity)
{
    World *w = world_resolve(world);
    const JPH::BodyID id = body_resolve(body);
    if (w == nullptr || !f32_slice_ok(velocity, 3) || !body_id_valid(id))
        return;
    w->physics->GetBodyInterface().SetLinearVelocity(id, vec3_of(velocity));
}

void eng_jolt_body_set_angular_velocity(uint64_t world, uint64_t body,
                                        EngF32Slice velocity)
{
    World *w = world_resolve(world);
    const JPH::BodyID id = body_resolve(body);
    if (w == nullptr || !f32_slice_ok(velocity, 3) || !body_id_valid(id))
        return;
    w->physics->GetBodyInterface().SetAngularVelocity(id, vec3_of(velocity));
}

int eng_jolt_body_set_transform(uint64_t world, uint64_t body,
                                EngF32Slice position, EngF32Slice rotation)
{
    World *w = world_resolve(world);
    const JPH::BodyID id = body_resolve(body);
    if (w == nullptr || !body_id_valid(id))
        return 0;
    if (!f32_slice_ok(position, 3) || !f32_slice_ok(rotation, 4) ||
        !quat_normalized(rotation))
        return 0; // bad slice or a visibly-off quaternion: refuse, don't guess
    // One body lock for both halves (SetPositionAndRotation is Jolt's
    // combined setter); Activate wakes sleeping non-static bodies so a
    // teleport is observable on the next step (statics move without it).
    w->physics->GetBodyInterface().SetPositionAndRotation(
        id, JPH::RVec3(position.data[0], position.data[1], position.data[2]),
        quat_of(rotation), JPH::EActivation::Activate);
    return 1;
}

void eng_jolt_body_apply_impulse(uint64_t world, uint64_t body,
                                 EngF32Slice impulse)
{
    World *w = world_resolve(world);
    const JPH::BodyID id = body_resolve(body);
    if (w == nullptr || !f32_slice_ok(impulse, 3) || !body_id_valid(id))
        return;
    // BodyInterface::AddImpulse: center of mass, wakes the body, applied at
    // the next step (dv = J/m). Dynamic bodies only — Jolt asserts otherwise.
    w->physics->GetBodyInterface().AddImpulse(id, vec3_of(impulse));
}

int eng_jolt_body_is_active(uint64_t world, uint64_t body)
{
    World *w = world_resolve(world);
    const JPH::BodyID id = body_resolve(body);
    if (w == nullptr || !body_id_valid(id))
        return 0;
    return w->physics->GetBodyInterface().IsActive(id) ? 1 : 0;
}

int eng_jolt_body_is_valid(uint64_t world, uint64_t body)
{
    const World *w = world_resolve(world);
    if (w == nullptr || body == 0 || body > 0xffffffffull)
        return 0;
    // live_bodies stores public handles (BodyID + 1) — compare as-is.
    for (uint64_t live : w->live_bodies)
        if (live == body)
            return 1;
    return 0; // never created, already destroyed, or a forged handle
}

void eng_jolt_body_get_position(uint64_t world, uint64_t body,
                                EngF32SliceMut out)
{
    float xyz[3] = { 0.0f, 0.0f, 0.0f }; // invalid handles read as origin
    World *w = world_resolve(world);
    const JPH::BodyID id = body_resolve(body);
    if (w != nullptr && body_id_valid(id)) {
        const JPH::RVec3 p =
            w->physics->GetBodyInterface().GetCenterOfMassPosition(id);
        xyz[0] = (float)p.GetX();
        xyz[1] = (float)p.GetY();
        xyz[2] = (float)p.GetZ();
    }
    f32_fill(out, 3, xyz);
}

void eng_jolt_body_get_linear_velocity(uint64_t world, uint64_t body,
                                       EngF32SliceMut out)
{
    float v[3] = { 0.0f, 0.0f, 0.0f };
    World *w = world_resolve(world);
    const JPH::BodyID id = body_resolve(body);
    if (w != nullptr && body_id_valid(id)) {
        const JPH::Vec3 lv = w->physics->GetBodyInterface().GetLinearVelocity(id);
        v[0] = lv.GetX();
        v[1] = lv.GetY();
        v[2] = lv.GetZ();
    }
    f32_fill(out, 3, v);
}

void eng_jolt_body_get_angular_velocity(uint64_t world, uint64_t body,
                                        EngF32SliceMut out)
{
    float v[3] = { 0.0f, 0.0f, 0.0f };
    World *w = world_resolve(world);
    const JPH::BodyID id = body_resolve(body);
    if (w != nullptr && body_id_valid(id)) {
        const JPH::Vec3 av = w->physics->GetBodyInterface().GetAngularVelocity(id);
        v[0] = av.GetX();
        v[1] = av.GetY();
        v[2] = av.GetZ();
    }
    f32_fill(out, 3, v);
}

void eng_jolt_body_get_rotation(uint64_t world, uint64_t body,
                                EngF32SliceMut out)
{
    float q[4] = { 0.0f, 0.0f, 0.0f, 0.0f };
    World *w = world_resolve(world);
    const JPH::BodyID id = body_resolve(body);
    if (w != nullptr && body_id_valid(id)) {
        const JPH::Quat rq = w->physics->GetBodyInterface().GetRotation(id);
        q[0] = rq.GetX();
        q[1] = rq.GetY();
        q[2] = rq.GetZ();
        q[3] = rq.GetW(); // Jolt order: { x, y, z, w }
    }
    f32_fill(out, 4, q);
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
    // Cascade (M4-T8): a constraint holds a raw Body* (Jolt's contract) —
    // never let one dangle. Every constraint on this body dies with it
    // (the handles go stale: safe no-ops everywhere).
    for (size_t i = 0; i < w->constraints.size(); ++i) {
        World::ConstraintRec *rec = w->constraints[i].get();
        if (rec != nullptr && (rec->body1 == body || rec->body2 == body))
            constraint_remove_at(w, i);
    }
    w->physics->GetBodyInterface().DestroyBody(id);
    // Drop the tracking entry (is_valid/body_count/world_reset read it) and
    // flag the broadphase: a destroyed body must leave the DBV on the next
    // step's re-optimization.
    auto it = std::find(w->live_bodies.begin(), w->live_bodies.end(), body);
    if (it != w->live_bodies.end())
        w->live_bodies.erase(it);
    w->broadphase_dirty = true;
}

// --- Character controller (M4-T6; R-PHY-5) ---------------------------------

// Resolve a character handle to its record; nullptr on anything stale
// (slot nulled on destroy, handles never reused — the world-handle rule).
World::CharacterRec *character_resolve(World *w, uint64_t character)
{
    if (w == nullptr || character == 0 || character > w->characters.size())
        return nullptr;
    return w->characters[character - 1].get();
}

// The character object behind a handle (nullptr when stale).
JPH::CharacterVirtual *character_of(World *w, uint64_t character)
{
    World::CharacterRec *rec = character_resolve(w, character);
    return rec != nullptr ? rec->character.get() : nullptr;
}

void eng_jolt_character_params_init(eng_jolt_character_params *p)
{
    if (p == nullptr)
        return;
    p->radius        = 0.4f;   // a 0.8 m-wide capsule
    p->half_height   = 0.6f;   // 2.0 m tall in total
    p->max_slope_deg = 40.0f;
    p->step_up       = 0.4f;
    p->stick_down    = 0.5f;
    p->mass          = 70.0f;  // Jolt's CharacterVirtualSettings default
    p->user_data     = 0;
}

uint64_t eng_jolt_character_create(uint64_t world, EngF32Slice position,
                                   EngF32Slice rotation,
                                   const eng_jolt_character_params *params)
{
    World *w = world_resolve(world);
    if (w == nullptr || params == nullptr)
        return 0;
    if (!f32_slice_ok(position, 3) || !f32_slice_ok(rotation, 4))
        return 0;
    if (!quat_normalized(rotation))
        return 0; // same normalization gate as body set_transform
    if (params->radius <= 0.0f || params->mass <= 0.0f)
        return 0;
    if (params->half_height < 0.0f || params->step_up < 0.0f ||
        params->stick_down < 0.0f)
        return 0;
    if (params->max_slope_deg < 0.0f || params->max_slope_deg > 89.0f)
        return 0;

    // The capsule's bottom at the character position (Jolt's samples'
    // convention — spawn at ground level): wrap it in an up-translation
    // of radius + half-height. The RotatedTranslatedShapeSettings refs
    // the capsule; the CharacterVirtual refs the wrapper (its
    // CharacterBase::mShape is a RefConst), so nobody dangles.
    JPH::RotatedTranslatedShapeSettings wrapped(
        JPH::Vec3(0.0f, params->radius + params->half_height, 0.0f),
        JPH::Quat::sIdentity(),
        new JPH::CapsuleShape(params->half_height, params->radius));
    const auto result = wrapped.Create();
    if (result.HasError())
        return 0; // identity rotation + positive dims cannot fail; refuse anyway
    const JPH::RefConst<JPH::Shape> shape = result.Get();

    JPH::CharacterVirtualSettings settings;
    settings.mShape = shape;
    settings.mMass = params->mass;
    settings.mMaxSlopeAngle = JPH::DegreesToRadians(params->max_slope_deg);

    auto rec = std::make_unique<World::CharacterRec>();
    rec->character = std::make_unique<JPH::CharacterVirtual>(
        &settings,
        JPH::RVec3(position.data[0], position.data[1], position.data[2]),
        quat_of(rotation), params->user_data, w->physics.get());
    rec->step_up = params->step_up;
    rec->stick_down = params->stick_down;
    w->characters.push_back(std::move(rec));
    return (uint64_t)w->characters.size(); // slot + 1; 0 stays invalid
}

void eng_jolt_character_destroy(uint64_t world, uint64_t character)
{
    World *w = world_resolve(world);
    if (w == nullptr || character == 0 || character > w->characters.size())
        return;
    w->characters[character - 1].reset(); // null the slot; never reused
}

int eng_jolt_character_is_valid(uint64_t world, uint64_t character)
{
    return character_resolve(world_resolve(world), character) != nullptr ? 1 : 0;
}

uint32_t eng_jolt_character_count(uint64_t world)
{
    World *w = world_resolve(world);
    if (w == nullptr)
        return 0;
    uint32_t n = 0;
    for (const auto &rec : w->characters)
        if (rec != nullptr)
            ++n;
    return n;
}

void eng_jolt_character_get_velocity(uint64_t world, uint64_t character,
                                     EngF32SliceMut out)
{
    JPH::CharacterVirtual *c =
        character_of(world_resolve(world), character);
    float v[3] = { 0.0f, 0.0f, 0.0f };
    if (c != nullptr) {
        const JPH::Vec3 vel = c->GetLinearVelocity();
        v[0] = vel.GetX(); v[1] = vel.GetY(); v[2] = vel.GetZ();
    }
    f32_fill(out, 3, v);
}

void eng_jolt_character_set_velocity(uint64_t world, uint64_t character,
                                     EngF32Slice velocity)
{
    JPH::CharacterVirtual *c =
        character_of(world_resolve(world), character);
    if (c == nullptr || !f32_slice_ok(velocity, 3))
        return;
    c->SetLinearVelocity(vec3_of(velocity));
}

void eng_jolt_character_get_position(uint64_t world, uint64_t character,
                                     EngF32SliceMut out)
{
    JPH::CharacterVirtual *c =
        character_of(world_resolve(world), character);
    float p[3] = { 0.0f, 0.0f, 0.0f };
    if (c != nullptr) {
        const JPH::RVec3 pos = c->GetPosition();
        p[0] = (float)pos.GetX(); p[1] = (float)pos.GetY(); p[2] = (float)pos.GetZ();
    }
    f32_fill(out, 3, p);
}

void eng_jolt_character_set_position(uint64_t world, uint64_t character,
                                     EngF32Slice position)
{
    JPH::CharacterVirtual *c =
        character_of(world_resolve(world), character);
    if (c == nullptr || !f32_slice_ok(position, 3))
        return;
    c->SetPosition(JPH::RVec3(position.data[0], position.data[1],
                              position.data[2]));
}

void eng_jolt_character_get_rotation(uint64_t world, uint64_t character,
                                     EngF32SliceMut out)
{
    JPH::CharacterVirtual *c =
        character_of(world_resolve(world), character);
    float r[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
    if (c != nullptr) {
        const JPH::Quat q = c->GetRotation();
        r[0] = q.GetX(); r[1] = q.GetY(); r[2] = q.GetZ(); r[3] = q.GetW();
    }
    f32_fill(out, 4, r);
}

void eng_jolt_character_set_rotation(uint64_t world, uint64_t character,
                                     EngF32Slice rotation)
{
    JPH::CharacterVirtual *c =
        character_of(world_resolve(world), character);
    if (c == nullptr || !f32_slice_ok(rotation, 4) || !quat_normalized(rotation))
        return; // rotation edits are not error paths: silent refusal
    c->SetRotation(quat_of(rotation));
}

uint64_t eng_jolt_character_get_user_data(uint64_t world, uint64_t character)
{
    JPH::CharacterVirtual *c =
        character_of(world_resolve(world), character);
    return c != nullptr ? c->GetUserData() : 0;
}

int eng_jolt_character_get_ground_state(uint64_t world, uint64_t character)
{
    JPH::CharacterVirtual *c =
        character_of(world_resolve(world), character);
    if (c == nullptr)
        return ENG_JOLT_GROUND_IN_AIR;
    return (int)c->GetGroundState();
}

void eng_jolt_character_get_ground_normal(uint64_t world, uint64_t character,
                                          EngF32SliceMut out)
{
    JPH::CharacterVirtual *c =
        character_of(world_resolve(world), character);
    float n[3] = { 0.0f, 0.0f, 0.0f };
    if (c != nullptr) {
        const JPH::Vec3 gn = c->GetGroundNormal();
        n[0] = gn.GetX(); n[1] = gn.GetY(); n[2] = gn.GetZ();
    }
    f32_fill(out, 3, n);
}

int eng_jolt_character_update(uint64_t world, uint64_t character,
                              double dt, EngF32Slice gravity)
{
    World *w = world_resolve(world);
    World::CharacterRec *rec = character_resolve(w, character);
    if (rec == nullptr || !f32_slice_ok(gravity, 3))
        return -1;
    if (dt <= 0.0)
        return 0;

    // ExtendedUpdate: slide at the current velocity (slope limit enforced
    // internally via CancelVelocityTowardsSteepSlopes), then WalkStairs
    // over obstacles up to step_up, then StickToFloor down to stick_down.
    // The zero-vector settings disable the respective phase (Jolt's
    // documented "can be zero to turn off").
    JPH::CharacterVirtual::ExtendedUpdateSettings settings;
    settings.mStickToFloorStepDown = JPH::Vec3(0.0f, -rec->stick_down, 0.0f);
    settings.mWalkStairsStepUp = JPH::Vec3(0.0f, rec->step_up, 0.0f);

    // Allow-all queries (documented at the declaration): the character is
    // the client-side mover, outside the simulation's layer scheme. The
    // default-constructed filters collide with everything.
    JPH::BroadPhaseLayerFilter bp_all;
    JPH::ObjectLayerFilter    obj_all;
    JPH::BodyFilter           body_all;
    JPH::ShapeFilter          shape_all;
    rec->character->ExtendedUpdate((float)dt, vec3_of(gravity), settings,
                                   bp_all, obj_all, body_all, shape_all,
                                   *w->temp_allocator);
    return 0;
}

// --- Ray & shape casts (M4-T7; R-PHY-6) -------------------------------------

// Zero a cast result (the miss contract: every field cleared).
static void cast_result_zero(eng_jolt_cast_result *out)
{
    out->body = 0;
    out->user_data = 0;
    out->fraction = 0.0f;
    out->distance = 0.0f;
    out->normal[0] = out->normal[1] = out->normal[2] = 0.0f;
    out->position[0] = out->position[1] = out->position[2] = 0.0f;
}

// RVec3 from a checked 3-float slice (the shim's double-precision
// position convention — Jolt's R* types).
static JPH::RVec3 rvec3_of(EngF32Slice s)
{
    return JPH::RVec3(s.data[0], s.data[1], s.data[2]);
}

// Unit direction from a checked slice; false on a zero/NaN direction
// (`!(len > 0)` catches both — a degenerate direction has no cast).
static bool cast_dir_unit(EngF32Slice s, JPH::Vec3 *out)
{
    if (!f32_slice_ok(s, 3))
        return false;
    const JPH::Vec3 v(s.data[0], s.data[1], s.data[2]);
    const float len = v.Length();
    if (!(len > 0.0f))
        return false;
    *out = v / len;
    return true;
}

// Run a shape cast with allow-all filters (the character controller's
// rule: casts see every body; R-PHY-8 governs body-vs-body, not queries)
// and report the closest hit into *out. `shape` must outlive the call
// (the cast does not retain it). base_offset is zero, so Jolt's results
// are world-space (its documented "zero to get results in world
// position"). Returns 1 (hit) / 0 (miss); arg validation is the
// callers' job.
static int shape_cast_run(World *w, const JPH::Shape *shape,
                          const JPH::RMat44 &start, const JPH::Vec3 &full,
                          float max_distance, eng_jolt_cast_result *out)
{
    const JPH::RShapeCast cast(shape, JPH::Vec3::sOne(), start, full);
    const JPH::ShapeCastSettings settings; // defaults: no shadow faces, no shallow mode
    JPH::ClosestHitCollisionCollector<JPH::CastShapeCollector> collector;
    const JPH::BroadPhaseLayerFilter bp_all;
    const JPH::ObjectLayerFilter    obj_all;
    const JPH::BodyFilter           body_all;
    const JPH::ShapeFilter          shape_all;
    w->physics->GetNarrowPhaseQuery().CastShape(
        cast, settings, JPH::RVec3::sZero(), collector,
        bp_all, obj_all, body_all, shape_all);
    if (!collector.HadHit())
        return 0;

    const JPH::ShapeCastResult &r = collector.mHit;
    out->body = (uint64_t)r.mBodyID2.GetIndexAndSequenceNumber() + 1;
    out->fraction = r.mFraction;
    out->distance = r.mFraction * max_distance;
    // position: the cast shape's center at contact (start translation +
    // fraction * direction) — where a camera, for instance, should stop.
    const JPH::RVec3 center = start.GetTranslation();
    const JPH::RVec3 pos = center + JPH::RVec3(full) * r.mFraction;
    out->position[0] = (float)pos.GetX();
    out->position[1] = (float)pos.GetY();
    out->position[2] = (float)pos.GetZ();
    // normal: the hit surface at the contact point on the hit shape.
    JPH::BodyLockRead lock(w->physics->GetBodyLockInterface(), r.mBodyID2);
    if (lock.Succeeded()) {
        out->user_data = lock.GetBody().GetUserData();
        const JPH::Vec3 n = lock.GetBody().GetWorldSpaceSurfaceNormal(
            r.mSubShapeID2, JPH::RVec3(r.mContactPointOn2));
        out->normal[0] = n.GetX();
        out->normal[1] = n.GetY();
        out->normal[2] = n.GetZ();
    }
    return 1;
}

int eng_jolt_ray_cast(uint64_t world, EngF32Slice origin, EngF32Slice direction,
                      float max_distance, eng_jolt_cast_result *out)
{
    World *w = world_resolve(world);
    if (w == nullptr || out == nullptr)
        return -1;
    cast_result_zero(out);
    if (!f32_slice_ok(origin, 3) || !(max_distance > 0.0f))
        return -1;
    JPH::Vec3 dir;
    if (!cast_dir_unit(direction, &dir))
        return -1;
    const JPH::Vec3 full = dir * max_distance;
    const JPH::RVec3 o = rvec3_of(origin);

    JPH::RayCastResult hit;
    hit.Reset(); // fraction = 1 + eps, no body — only better hits are reported
    const JPH::BroadPhaseLayerFilter bp_all;
    const JPH::ObjectLayerFilter    obj_all;
    const JPH::BodyFilter           body_all;
    if (!w->physics->GetNarrowPhaseQuery().CastRay(
            JPH::RRayCast(o, full), hit, bp_all, obj_all, body_all))
        return 0;

    out->body = (uint64_t)hit.mBodyID.GetIndexAndSequenceNumber() + 1;
    out->fraction = hit.mFraction;
    out->distance = hit.mFraction * max_distance;
    const JPH::RVec3 p = o + JPH::RVec3(full) * hit.mFraction;
    out->position[0] = (float)p.GetX();
    out->position[1] = (float)p.GetY();
    out->position[2] = (float)p.GetZ();
    JPH::BodyLockRead lock(w->physics->GetBodyLockInterface(), hit.mBodyID);
    if (lock.Succeeded()) {
        out->user_data = lock.GetBody().GetUserData();
        const JPH::Vec3 n =
            lock.GetBody().GetWorldSpaceSurfaceNormal(hit.mSubShapeID2, p);
        out->normal[0] = n.GetX();
        out->normal[1] = n.GetY();
        out->normal[2] = n.GetZ();
    }
    return 1;
}

int eng_jolt_cast_sphere(uint64_t world, EngF32Slice center, float radius,
                         EngF32Slice direction, float max_distance,
                         eng_jolt_cast_result *out)
{
    World *w = world_resolve(world);
    if (w == nullptr || out == nullptr)
        return -1;
    cast_result_zero(out);
    if (!f32_slice_ok(center, 3) || !(radius > 0.0f) || !(max_distance > 0.0f))
        return -1;
    JPH::Vec3 dir;
    if (!cast_dir_unit(direction, &dir))
        return -1;
    const JPH::SphereShape shape(radius);
    return shape_cast_run(w, &shape, JPH::RMat44::sTranslation(rvec3_of(center)),
                          dir * max_distance, max_distance, out);
}

int eng_jolt_cast_box(uint64_t world, EngF32Slice center, EngF32Slice rotation,
                      EngF32Slice half_extents, EngF32Slice direction,
                      float max_distance, eng_jolt_cast_result *out)
{
    World *w = world_resolve(world);
    if (w == nullptr || out == nullptr)
        return -1;
    cast_result_zero(out);
    if (!f32_slice_ok(center, 3) || !f32_slice_ok(rotation, 4) ||
        !f32_slice_ok(half_extents, 3) || !quat_normalized(rotation))
        return -1;
    if (!(half_extents.data[0] > 0.0f) || !(half_extents.data[1] > 0.0f) ||
        !(half_extents.data[2] > 0.0f) || !(max_distance > 0.0f))
        return -1;
    JPH::Vec3 dir;
    if (!cast_dir_unit(direction, &dir))
        return -1;
    const JPH::BoxShape shape(
        JPH::Vec3(half_extents.data[0], half_extents.data[1],
                  half_extents.data[2]));
    const JPH::RMat44 start = JPH::RMat44::sRotationTranslation(
        quat_of(rotation), rvec3_of(center));
    return shape_cast_run(w, &shape, start, dir * max_distance, max_distance,
                          out);
}

int eng_jolt_cast_capsule(uint64_t world, EngF32Slice center, float radius,
                          float half_height, EngF32Slice direction,
                          float max_distance, eng_jolt_cast_result *out)
{
    World *w = world_resolve(world);
    if (w == nullptr || out == nullptr)
        return -1;
    cast_result_zero(out);
    // Jolt's CapsuleShape asserts both dims > 0 — refuse up front.
    if (!f32_slice_ok(center, 3) || !(radius > 0.0f) ||
        !(half_height > 0.0f) || !(max_distance > 0.0f))
        return -1;
    JPH::Vec3 dir;
    if (!cast_dir_unit(direction, &dir))
        return -1;
    const JPH::CapsuleShape shape(half_height, radius);
    return shape_cast_run(w, &shape, JPH::RMat44::sTranslation(rvec3_of(center)),
                          dir * max_distance, max_distance, out);
}

int eng_jolt_point_overlaps(uint64_t world, EngF32Slice point,
                            uint64_t *out_user_data)
{
    World *w = world_resolve(world);
    if (w == nullptr || !f32_slice_ok(point, 3))
        return -1;
    if (out_user_data != nullptr)
        *out_user_data = 0;
    const JPH::BroadPhaseLayerFilter bp_all;
    const JPH::ObjectLayerFilter    obj_all;
    const JPH::BodyFilter           body_all;
    const JPH::ShapeFilter          shape_all;
    JPH::AnyHitCollisionCollector<JPH::CollidePointCollector> collector;
    w->physics->GetNarrowPhaseQuery().CollidePoint(
        rvec3_of(point), collector, bp_all, obj_all, body_all, shape_all);
    if (!collector.HadHit())
        return 0;
    if (out_user_data != nullptr) {
        JPH::BodyLockRead lock(w->physics->GetBodyLockInterface(),
                               collector.mHit.mBodyID);
        if (lock.Succeeded())
            *out_user_data = lock.GetBody().GetUserData();
    }
    return 1;
}

// --- Constraints & joints (M4-T8; R-PHY-4) -----------------------------------

// Resolve a constraint handle to its record; nullptr on anything stale
// (slot nulled on destroy, handles never reused — the world-handle rule).
World::ConstraintRec *constraint_resolve(World *w, uint64_t constraint)
{
    if (w == nullptr || constraint == 0 || constraint > w->constraints.size())
        return nullptr;
    return w->constraints[constraint - 1].get();
}

// The creators' shared validation: both handles live in THIS world
// (handles are world-scoped — a foreign handle would resolve to a valid
// BodyID naming another world's body) and are distinct. The BodyIDs come
// back for the locks.
bool constraint_bodies_ok(World *w, uint64_t body1, uint64_t body2,
                          JPH::BodyID *out1, JPH::BodyID *out2)
{
    const JPH::BodyID id1 = body_resolve(body1);
    const JPH::BodyID id2 = body_resolve(body2);
    if (!body_id_valid(id1) || !body_id_valid(id2) || id1 == id2)
        return false;
    if (std::find(w->live_bodies.begin(), w->live_bodies.end(), body1) ==
            w->live_bodies.end() ||
        std::find(w->live_bodies.begin(), w->live_bodies.end(), body2) ==
            w->live_bodies.end())
        return false;
    *out1 = id1;
    *out2 = id2;
    return true;
}

uint64_t eng_jolt_constraint_create_point(uint64_t world, uint64_t body1,
                                          uint64_t body2, EngF32Slice anchor)
{
    World *w = world_resolve(world);
    if (w == nullptr || !f32_slice_ok(anchor, 3))
        return 0;
    JPH::BodyID id1, id2;
    if (!constraint_bodies_ok(w, body1, body2, &id1, &id2))
        return 0;

    // BodyInterface::CreateConstraint is Jolt's sanctioned construction
    // path: it takes the two body write locks itself via a single
    // BodyLockMultiWrite (a deadlock-free ordering — two separate
    // BodyLockWrite's of the same priority trip Jolt's lock-order
    // assert) and hands back the constructed constraint. The constraint
    // stores Body* pointers (Jolt's contract); the body_destroy cascade
    // keeps them from dangling. The caller adds it to the system.
    JPH::PointConstraintSettings settings; // WorldSpace (the default)
    settings.mPoint1 = JPH::RVec3(anchor.data[0], anchor.data[1], anchor.data[2]);
    settings.mPoint2 = settings.mPoint1; // coincident: the anchor IS the joint
    JPH::TwoBodyConstraint *c =
        w->physics->GetBodyInterface().CreateConstraint(&settings, id1, id2);
    w->physics->AddConstraint(c);

    auto rec = std::make_unique<World::ConstraintRec>();
    rec->constraint = c; // Jolt owns it now (AddConstraint AddRefs a Ref)
    rec->body1 = body1;
    rec->body2 = body2;
    w->constraints.push_back(std::move(rec));
    return (uint64_t)w->constraints.size(); // slot + 1; 0 stays invalid
}

uint64_t eng_jolt_constraint_create_hinge(uint64_t world, uint64_t body1,
                                          uint64_t body2, EngF32Slice anchor,
                                          EngF32Slice axis)
{
    World *w = world_resolve(world);
    if (w == nullptr || !f32_slice_ok(anchor, 3) || !f32_slice_ok(axis, 3))
        return 0;
    JPH::BodyID id1, id2;
    if (!constraint_bodies_ok(w, body1, body2, &id1, &id2))
        return 0;
    JPH::Vec3 a(axis.data[0], axis.data[1], axis.data[2]);
    const float len = a.Length();
    if (!(len > 0.0f))
        return 0; // zero/NaN axis: no hinge without an axis
    a = a / len;

    // The angle-zero reference: Jolt needs a normal axis perpendicular to
    // the hinge axis (both bodies' normals align at angle 0). Take the
    // world axis least aligned with the hinge axis — the cross is then
    // far from degenerate (|a| components <= 1/sqrt(3) each) — and cross.
    const float ax = fabsf(a.GetX()), ay = fabsf(a.GetY()), az = fabsf(a.GetZ());
    const JPH::Vec3 ref = (ax <= ay && ax <= az) ? JPH::Vec3::sAxisX()
                        : (ay <= az)             ? JPH::Vec3::sAxisY()
                                                 : JPH::Vec3::sAxisZ();
    JPH::Vec3 n = a.Cross(ref);
    n = n / n.Length();

    // CreateConstraint like the point creator (single deadlock-free
    // multi-lock, constructed constraint handed back).
    JPH::HingeConstraintSettings settings; // WorldSpace (the default)
    const JPH::RVec3 p(anchor.data[0], anchor.data[1], anchor.data[2]);
    settings.mPoint1 = settings.mPoint2 = p;
    settings.mHingeAxis1 = settings.mHingeAxis2 = a;
    settings.mNormalAxis1 = settings.mNormalAxis2 = n;
    // Limits default free (-pi..pi), motor off, friction 0: v1 hinges are
    // free-spinning and unlimited (limits/motors are Jolt-side future work).
    JPH::TwoBodyConstraint *c =
        w->physics->GetBodyInterface().CreateConstraint(&settings, id1, id2);
    w->physics->AddConstraint(c);

    auto rec = std::make_unique<World::ConstraintRec>();
    rec->constraint = c; // Jolt owns it now (AddConstraint AddRefs a Ref)
    rec->body1 = body1;
    rec->body2 = body2;
    rec->hinge = true;
    w->constraints.push_back(std::move(rec));
    return (uint64_t)w->constraints.size(); // slot + 1; 0 stays invalid
}

void eng_jolt_constraint_destroy(uint64_t world, uint64_t constraint)
{
    World *w = world_resolve(world);
    if (w == nullptr || constraint == 0 || constraint > w->constraints.size())
        return;
    if (w->constraints[constraint - 1] == nullptr)
        return; // already destroyed (or broken): stale handles are no-ops
    constraint_remove_at(w, constraint - 1);
}

int eng_jolt_constraint_is_valid(uint64_t world, uint64_t constraint)
{
    return constraint_resolve(world_resolve(world), constraint) != nullptr ? 1 : 0;
}

uint32_t eng_jolt_constraint_count(uint64_t world)
{
    const World *w = world_resolve(world);
    if (w == nullptr)
        return 0;
    uint32_t n = 0;
    for (const auto &rec : w->constraints)
        if (rec != nullptr)
            ++n;
    return n;
}

void eng_jolt_constraint_set_break_force(uint64_t world, uint64_t constraint,
                                         float force)
{
    World::ConstraintRec *rec = constraint_resolve(world_resolve(world), constraint);
    if (rec != nullptr)
        rec->break_force = force; // <= 0: unbreakable (the default)
}

float eng_jolt_hinge_get_angle(uint64_t world, uint64_t constraint)
{
    World::ConstraintRec *rec = constraint_resolve(world_resolve(world), constraint);
    if (rec == nullptr || !rec->hinge)
        return 0.0f; // point constraints and stale handles read 0
    return ((JPH::HingeConstraint *)rec->constraint)->GetCurrentAngle();
}

// --- Constraint readouts (M4-T9; R-EDIT-9) -----------------------------------

int eng_jolt_constraint_get_handle(uint64_t world, uint32_t index,
                                   uint64_t *out_handle)
{
    World *w = world_resolve(world);
    if (w == nullptr || out_handle == nullptr)
        return 0;
    // Creation order, dead slots skipped (handles are slot + 1 and
    // never reused — a nulled slot simply isn't enumerated).
    uint32_t seen = 0;
    for (size_t i = 0; i < w->constraints.size(); ++i) {
        if (w->constraints[i] == nullptr)
            continue;
        if (seen == index) {
            *out_handle = (uint64_t)i + 1;
            return 1;
        }
        ++seen;
    }
    return 0; // index beyond the live count
}

int eng_jolt_constraint_get_anchor(uint64_t world, uint64_t constraint,
                                   eng_jolt_constraint_anchor *out)
{
    if (out == nullptr)
        return 0;
    memset(out, 0, sizeof(*out)); // refusals leave the readout zeroed
    World *w = world_resolve(world);
    World::ConstraintRec *rec = constraint_resolve(w, constraint);
    if (w == nullptr || rec == nullptr)
        return 0;

    out->body1 = rec->body1;
    out->body2 = rec->body2;
    out->hinge = rec->hinge ? 1u : 0u;

    // Jolt's own debug-draw readout (PointConstraint/HingeConstraint::
    // DrawConstraint): the world anchor = body1's center-of-mass
    // transform applied to the constraint's body1-local point — the
    // joint's CURRENT world position (it rides the bodies). The body
    // is alive by construction (the destroy cascade never leaves a
    // constraint holding a dead body).
    const JPH::BodyID id1 = body_resolve(rec->body1);
    if (!body_id_valid(id1))
        return 0;
    const JPH::RMat44 t1 =
        w->physics->GetBodyInterface().GetCenterOfMassTransform(id1);

    JPH::Vec3 local_point;
    JPH::Vec3 local_axis(0.0f, 0.0f, 0.0f);
    if (rec->hinge) {
        JPH::HingeConstraint *c = (JPH::HingeConstraint *)rec->constraint;
        local_point = c->GetLocalSpacePoint1();
        local_axis  = c->GetLocalSpaceHingeAxis1();
    } else {
        local_point =
            ((JPH::PointConstraint *)rec->constraint)->GetLocalSpacePoint1();
    }

    const JPH::RVec3 anchor = t1 * local_point;
    out->anchor[0] = (float)anchor.GetX();
    out->anchor[1] = (float)anchor.GetY();
    out->anchor[2] = (float)anchor.GetZ();

    if (rec->hinge) {
        // The axis endpoint method (Jolt's DrawConstraint): a point
        // half a meter along the local axis, through the same
        // transform; the world axis = the normalized difference (the
        // transform's translation cancels — this is its rotation part).
        const JPH::RVec3 end = t1 * (local_point + 0.5f * local_axis);
        JPH::Vec3 d((float)(end.GetX() - anchor.GetX()),
                    (float)(end.GetY() - anchor.GetY()),
                    (float)(end.GetZ() - anchor.GetZ()));
        const float len = d.Length();
        if (len > 1e-9f) {
            d = d / len;
            out->axis[0] = d.GetX();
            out->axis[1] = d.GetY();
            out->axis[2] = d.GetZ();
        }
    }
    return 1;
}

// --- Contacts (M4-T9; R-EDIT-9) ------------------------------------------------

uint32_t eng_jolt_contact_count(uint64_t world)
{
    World *w = world_resolve(world);
    if (w == nullptr)
        return 0;
    std::lock_guard<std::mutex> lock(w->contact_mutex);
    return (uint32_t)w->contacts.size();
}

int eng_jolt_contact_get(uint64_t world, uint32_t index,
                         eng_jolt_contact *out)
{
    if (out == nullptr)
        return 0;
    memset(out, 0, sizeof(*out)); // refusals leave the readout zeroed
    World *w = world_resolve(world);
    if (w == nullptr)
        return 0;
    std::lock_guard<std::mutex> lock(w->contact_mutex);
    if (index >= w->contacts.size())
        return 0;
    const World::ContactRec &r = w->contacts[index];
    out->body1 = r.body1;
    out->body2 = r.body2;
    out->user_data1 = r.user_data1;
    out->user_data2 = r.user_data2;
    out->normal[0] = r.normal[0];
    out->normal[1] = r.normal[1];
    out->normal[2] = r.normal[2];
    out->penetration_depth = r.penetration_depth;
    for (uint32_t i = 0; i < r.num_points; ++i) {
        out->points[i][0] = r.points[i][0];
        out->points[i][1] = r.points[i][1];
        out->points[i][2] = r.points[i][2];
    }
    out->num_points = r.num_points;
    return 1;
}
