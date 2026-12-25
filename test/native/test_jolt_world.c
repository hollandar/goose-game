// M4-T4 shim gate (PLAN.md M4-T4 "physics Goose wrapper & ECS sync" —
// the shim side): set_transform teleports (position + rotation, wakes
// non-static bodies), is_valid detects handle invalidation (R-PHY-7's
// gate), body_count + world_reset clear every body (R-PHY-9), and the
// Goose slice boundary refuses short/invalid inputs instead of reading
// past the end. Also pins the padding-free params layout the Goose
// mirror depends on.
//
// Plain C, no framework — a failed check aborts and ctest reports it.
// Pure CPU: runs under every preset (dev/ci/asan).
#include "check.h"
#include "eng_jolt.h"

#include <assert.h>  // static_assert (C11)
#include <stddef.h>  // offsetof
#include <stdio.h>
#include <math.h>

#define DT (1.0 / 60.0)

// The padding-free layout contract: physics.goose mirrors this struct
// field-for-field (JoltBodyParamsRaw) and passes it by reference, so the
// Goose struct and this one must be byte-identical. Any compiler that
// pads differently fails here, not silently at runtime.
static_assert(sizeof(eng_jolt_body_params) == 48,
              "eng_jolt_body_params must stay padding-free (48 bytes)");
static_assert(offsetof(eng_jolt_body_params, user_data) == 0, "user_data leads");
static_assert(offsetof(eng_jolt_body_params, layer) == 8, "layer at 8");
static_assert(offsetof(eng_jolt_body_params, mass) == 12, "mass at 12");
static_assert(offsetof(eng_jolt_body_params, density) == 16, "density at 16");
static_assert(offsetof(eng_jolt_body_params, inertia) == 20, "inertia at 20");
static_assert(offsetof(eng_jolt_body_params, linear_damping) == 32, "lin damp at 32");
static_assert(offsetof(eng_jolt_body_params, angular_damping) == 36, "ang damp at 36");
static_assert(offsetof(eng_jolt_body_params, friction) == 40, "friction at 40");
static_assert(offsetof(eng_jolt_body_params, restitution) == 44, "restitution at 44");

// Goose slice marshaling (eng_types.h): the shim's array parameters are
// { data, len } slices; these wrap the test's fixed arrays at the call.
#define F32(a)  ((EngF32Slice){ (a), (int64_t)sizeof(a) / sizeof((a)[0]) })
#define F32M(a) ((EngF32SliceMut){ (a), (int64_t)sizeof(a) / sizeof((a)[0]) })
#define U32(a)  ((EngU32ConstSlice){ (a), (int64_t)sizeof(a) / sizeof((a)[0]) })

// --- 1. set_transform: teleport position + rotation, wake semantics -----------

static void test_set_transform(void)
{
    const uint64_t sys = eng_jolt_init();
    const uint64_t world = eng_jolt_world_create(sys, 64, 64, 64);
    CHECK(world != 0);

    static const float zero_g[3] = { 0.0f, 0.0f, 0.0f };
    eng_jolt_world_set_gravity(world, F32(zero_g));

    static const float half[3] = { 0.5f, 0.5f, 0.5f };
    static const float pos[3]  = { 0.0f, 0.0f, 0.0f };
    const uint64_t box =
        eng_jolt_body_create_box(world, F32(half), F32(pos), ENG_JOLT_MOTION_DYNAMIC, NULL);
    CHECK(box != 0);

    // Teleport to (3, 2, -1) with a 90-degree rotation about +Z:
    // q = { x: 0, y: 0, z: sin(45), w: cos(45) }.
    static const float at[3] = { 3.0f, 2.0f, -1.0f };
    const float s = 0.70710678f; // sin/cos(pi/4)
    // The initializer spells the constant out: C's static initializers
    // take literal constants only (MSVC C2099 on a const-float; gcc
    // accepts it as an extension — M7-T6's windows pass).
    static const float rot[4] = { 0.0f, 0.0f, 0.70710678f, 0.70710678f };
    CHECK(eng_jolt_body_set_transform(world, box, F32(at), F32(rot)) == 1);

    float got[3], q[4];
    eng_jolt_body_get_position(world, box, F32M(got));
    CHECK(fabsf(got[0] - 3.0f) < 1e-4f && fabsf(got[1] - 2.0f) < 1e-4f &&
          fabsf(got[2] + 1.0f) < 1e-4f);
    eng_jolt_body_get_rotation(world, box, F32M(q));
    CHECK(fabsf(q[0]) < 1e-4f && fabsf(q[1]) < 1e-4f &&
          fabsf(q[2] - s) < 1e-4f && fabsf(q[3] - s) < 1e-4f);

    // The teleport activated the body: one step under gravity moves it
    // (y drops by g*dt^2 after the velocity kick), x/z stay put.
    static const float g[3] = { 0.0f, -10.0f, 0.0f };
    eng_jolt_world_set_gravity(world, F32(g));
    CHECK(eng_jolt_world_step(world, DT) == 0);
    eng_jolt_body_get_position(world, box, F32M(got));
    CHECK(got[1] < 2.0f && got[1] > 1.9f); // fell a hair
    CHECK(fabsf(got[0] - 3.0f) < 1e-3f && fabsf(got[2] + 1.0f) < 1e-3f);

    // Static bodies teleport too — without activating.
    static const float spos[3] = { 7.0f, 7.0f, 7.0f };
    const uint64_t shelf =
        eng_jolt_body_create_box(world, F32(half), F32(spos), ENG_JOLT_MOTION_STATIC, NULL);
    CHECK(shelf != 0);
    static const float moved[3] = { -4.0f, 1.0f, 2.0f };
    CHECK(eng_jolt_body_set_transform(world, shelf, F32(moved), F32(rot)) == 1);
    CHECK(eng_jolt_body_is_active(world, shelf) == 0); // statics never wake
    eng_jolt_body_get_position(world, shelf, F32M(got));
    CHECK(fabsf(got[0] + 4.0f) < 1e-4f && fabsf(got[1] - 1.0f) < 1e-4f);

    eng_jolt_world_destroy(world);
    printf("  set_transform ok (teleport + rotation, wakes dynamics, statics move)\n");
}

// --- 2. Rotation validation: the quaternion gate -------------------------------

static void test_set_transform_validation(void)
{
    const uint64_t sys = eng_jolt_init();
    const uint64_t world = eng_jolt_world_create(sys, 64, 64, 64);
    CHECK(world != 0);

    static const float half[3] = { 0.5f, 0.5f, 0.5f };
    static const float pos[3]  = { 0.0f, 0.0f, 0.0f };
    const uint64_t box =
        eng_jolt_body_create_box(world, F32(half), F32(pos), ENG_JOLT_MOTION_DYNAMIC, NULL);
    CHECK(box != 0);

    static const float at[3] = { 1.0f, 1.0f, 1.0f };
    static const float zero_q[4] = { 0.0f, 0.0f, 0.0f, 0.0f };   // not a rotation
    static const float big_q[4]  = { 0.0f, 0.0f, 1.0f, 1.0f };   // length sqrt(2)
    CHECK(eng_jolt_body_set_transform(world, box, F32(at), F32(zero_q)) == 0);
    CHECK(eng_jolt_body_set_transform(world, box, F32(at), F32(big_q)) == 0);

    // A slightly-off quaternion (f32 round-trip territory) is accepted:
    // |‖q‖ - 1| = ~5e-8 here, well inside the 1e-3 gate.
    static const float near_q[4] = { 0.0f, 0.0f, 0.70710677f, 0.70710677f };
    CHECK(eng_jolt_body_set_transform(world, box, F32(at), F32(near_q)) == 1);

    // Short slices refuse (the body did not move to the refused targets).
    static const float short_pos[2] = { 1.0f, 2.0f };
    static const float rot[4] = { 0.0f, 0.0f, 0.70710678f, 0.70710678f };
    CHECK(eng_jolt_body_set_transform(world, box, F32(short_pos), F32(rot)) == 0);
    float got[3];
    eng_jolt_body_get_position(world, box, F32M(got));
    CHECK(fabsf(got[0] - 1.0f) < 1e-4f && fabsf(got[1] - 1.0f) < 1e-4f);

    // Invalid handles / worlds: refused, never crash.
    CHECK(eng_jolt_body_set_transform(world, 0, F32(at), F32(rot)) == 0);
    CHECK(eng_jolt_body_set_transform(0, box, F32(at), F32(rot)) == 0);
    CHECK(eng_jolt_body_set_transform(999, 999, F32(at), F32(rot)) == 0);

    eng_jolt_world_destroy(world);
    printf("  set_transform validation ok (bad quaternions + short slices refused)\n");
}

// --- 3. is_valid + body_count + world_reset (R-PHY-7/9) -------------------------

static void test_validity_count_reset(void)
{
    const uint64_t sys = eng_jolt_init();
    const uint64_t world = eng_jolt_world_create(sys, 64, 64, 64);
    CHECK(world != 0);

    CHECK(eng_jolt_world_body_count(world) == 0);

    // A mixed population: static box, dynamic sphere, kinematic capsule,
    // static trimesh — every shape path + every motion type.
    static const float half[3] = { 0.5f, 0.5f, 0.5f };
    static const float big_half[3] = { 20.0f, 1.0f, 20.0f };
    static const float origin[3] = { 0.0f, 0.0f, 0.0f };
    static const float verts[12] = {
        -10.0f, 0.0f, -10.0f,  10.0f, 0.0f, -10.0f,
         10.0f, 0.0f,  10.0f, -10.0f, 0.0f,  10.0f };
    static const uint32_t tris[6] = { 0, 2, 1,  0, 3, 2 };

    const uint64_t box =
        eng_jolt_body_create_box(world, F32(big_half), F32(origin), ENG_JOLT_MOTION_STATIC, NULL);
    const uint64_t ball =
        eng_jolt_body_create_sphere(world, 0.5f, F32(origin), ENG_JOLT_MOTION_DYNAMIC, NULL);
    const uint64_t cap =
        eng_jolt_body_create_capsule(world, 0.5f, 0.3f, F32(origin), ENG_JOLT_MOTION_KINEMATIC, NULL);
    const uint64_t mesh =
        eng_jolt_body_create_trimesh(world, F32(verts), 4, U32(tris), 2, F32(origin),
                                     ENG_JOLT_MOTION_STATIC, NULL);
    CHECK(box != 0 && ball != 0 && cap != 0 && mesh != 0);
    CHECK(eng_jolt_world_body_count(world) == 4);

    // Every live handle validates; forged / zero handles do not.
    CHECK(eng_jolt_body_is_valid(world, box) == 1);
    CHECK(eng_jolt_body_is_valid(world, ball) == 1);
    CHECK(eng_jolt_body_is_valid(world, cap) == 1);
    CHECK(eng_jolt_body_is_valid(world, mesh) == 1);
    CHECK(eng_jolt_body_is_valid(world, 0) == 0);
    CHECK(eng_jolt_body_is_valid(world, 999) == 0);
    CHECK(eng_jolt_body_is_valid(0, box) == 0);
    CHECK(eng_jolt_body_is_valid(999, 999) == 0);

    // Destroy one: its handle invalidates, the count drops, the rest stay.
    eng_jolt_body_remove(world, ball);
    eng_jolt_body_destroy(world, ball);
    CHECK(eng_jolt_body_is_valid(world, ball) == 0);
    CHECK(eng_jolt_world_body_count(world) == 3);
    CHECK(eng_jolt_body_is_valid(world, box) == 1);

    // Reset: every remaining body dies, the world survives, steps still run.
    eng_jolt_world_reset(world);
    CHECK(eng_jolt_world_body_count(world) == 0);
    CHECK(eng_jolt_body_is_valid(world, box) == 0);
    CHECK(eng_jolt_body_is_valid(world, cap) == 0);
    CHECK(eng_jolt_body_is_valid(world, mesh) == 0);
    CHECK(eng_jolt_world_step(world, DT) == 0); // empty world steps clean

    // The world is reusable after a reset (editor Stop -> Play again).
    const uint64_t again =
        eng_jolt_body_create_sphere(world, 0.5f, F32(origin), ENG_JOLT_MOTION_DYNAMIC, NULL);
    CHECK(again != 0);
    CHECK(eng_jolt_world_body_count(world) == 1);
    CHECK(eng_jolt_body_is_active(world, again) == 1);

    // Reset on an empty world / invalid handles: no-ops, never crash.
    eng_jolt_world_reset(world);
    CHECK(eng_jolt_world_body_count(world) == 0);
    eng_jolt_world_reset(0);
    eng_jolt_world_reset(999);

    eng_jolt_world_destroy(world);
    CHECK(eng_jolt_world_body_count(world) == 0); // stale world reads as empty
    printf("  validity + count + reset ok (4-body population, reset clears all)\n");
}

// --- 4. Slice boundary: short inputs refuse everywhere ---------------------------

static void test_slice_validation(void)
{
    const uint64_t sys = eng_jolt_init();
    const uint64_t world = eng_jolt_world_create(sys, 64, 64, 64);
    CHECK(world != 0);

    // Creators with short position / geometry slices refuse.
    static const float half[3] = { 0.5f, 0.5f, 0.5f };
    static const float short2[2] = { 0.0f, 0.0f };
    static const float pos[3]  = { 0.0f, 5.0f, 0.0f };
    CHECK(eng_jolt_body_create_box(world, F32(half), F32(short2), ENG_JOLT_MOTION_DYNAMIC, NULL) == 0);
    CHECK(eng_jolt_body_create_sphere(world, 0.5f, F32(short2), ENG_JOLT_MOTION_DYNAMIC, NULL) == 0);
    CHECK(eng_jolt_body_create_capsule(world, 0.5f, 0.3f, F32(short2), ENG_JOLT_MOTION_DYNAMIC, NULL) == 0);
    CHECK(eng_jolt_world_body_count(world) == 0); // nothing half-created

    // Null slices refuse (the C-side equivalent of a missing argument).
    const EngF32Slice null_slice = { NULL, 0 };
    CHECK(eng_jolt_body_create_box(world, null_slice, null_slice, ENG_JOLT_MOTION_DYNAMIC, NULL) == 0);
    eng_jolt_world_set_gravity(world, null_slice);
    const uint64_t dummy =
        eng_jolt_body_create_box(world, F32(half), F32(pos), ENG_JOLT_MOTION_DYNAMIC, NULL);
    CHECK(dummy != 0);
    eng_jolt_body_set_linear_velocity(world, dummy, null_slice); // no-op
    eng_jolt_body_apply_impulse(world, dummy, null_slice);       // no-op
    CHECK(eng_jolt_world_body_count(world) == 1);

    // A longer slice than needed reads the first N and ignores the rest.
    static const float long_g[4] = { 0.0f, -5.0f, 0.0f, 99.0f };
    eng_jolt_world_set_gravity(world, (EngF32Slice){ long_g, 4 });
    eng_jolt_body_remove(world, dummy);
    eng_jolt_body_destroy(world, dummy);

    // Output slices: an oversized slice zero-fills everything past the
    // value (the get_* contract), a short one gets only what fits.
    float big[6];
    for (int i = 0; i < 6; i++) big[i] = 7.0f;
    eng_jolt_body_get_position(0, 0, (EngF32SliceMut){ big, 6 });
    CHECK(big[0] == 0.0f && big[5] == 0.0f); // invalid handle: all zeros

    const uint64_t ball2 =
        eng_jolt_body_create_sphere(world, 0.5f, F32(pos), ENG_JOLT_MOTION_DYNAMIC, NULL);
    CHECK(ball2 != 0);
    static const float at[3] = { 1.5f, 2.5f, 3.5f };
    static const float idq[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
    CHECK(eng_jolt_body_set_transform(world, ball2, F32(at), F32(idq)) == 1);
    float tight[2] = { 9.0f, 9.0f };
    eng_jolt_body_get_position(world, ball2, (EngF32SliceMut){ tight, 2 });
    CHECK(fabsf(tight[0] - 1.5f) < 1e-4f && fabsf(tight[1] - 2.5f) < 1e-4f);

    eng_jolt_world_destroy(world);
    printf("  slice validation ok (short/null refused, oversize zero-filled)\n");
}

int main(void)
{
    const uint64_t sys = eng_jolt_init();
    CHECK(sys == ENG_JOLT_SYSTEM_HANDLE);

    test_set_transform();
    test_set_transform_validation();
    test_validity_count_reset();
    test_slice_validation();

    eng_jolt_shutdown();
    printf("test_jolt_world ok\n");
    return 0;
}
