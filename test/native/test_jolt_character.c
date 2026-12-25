// M4-T6 shim gate (PLAN.md M4-T6 "character controller" — the shim
// side): CharacterVirtual creation + params, the velocity/position/
// ground-state round trips, the behaviors the Goose layer builds on
// (slope limit blocks/permits, auto-step over a ledge, no wall
// penetration), the reset lifecycle (R-PHY-9: reset clears characters
// too) and the slice-boundary refusals. Also pins the padding-free
// params layout the Goose mirror depends on.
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
#define GRAV (-9.81f)
#define PI_F 3.14159265358979f

// The padding-free layout contract: physics.goose mirrors this struct
// field-for-field and passes it by reference, so the Goose struct and
// this one must be byte-identical.
static_assert(sizeof(eng_jolt_character_params) == 32,
              "eng_jolt_character_params must stay padding-free (32 bytes)");
static_assert(offsetof(eng_jolt_character_params, radius) == 0, "radius leads");
static_assert(offsetof(eng_jolt_character_params, half_height) == 4, "half_height at 4");
static_assert(offsetof(eng_jolt_character_params, max_slope_deg) == 8, "slope at 8");
static_assert(offsetof(eng_jolt_character_params, step_up) == 12, "step_up at 12");
static_assert(offsetof(eng_jolt_character_params, stick_down) == 16, "stick at 16");
static_assert(offsetof(eng_jolt_character_params, mass) == 20, "mass at 20");
static_assert(offsetof(eng_jolt_character_params, user_data) == 24, "user_data at 24");

// Goose slice marshaling (eng_types.h): array parameters are { data, len }
// slices; these wrap the test's fixed arrays at the call.
#define F32(a)  ((EngF32Slice){ (a), (int64_t)sizeof(a) / sizeof((a)[0]) })
#define F32M(a) ((EngF32SliceMut){ (a), (int64_t)sizeof(a) / sizeof((a)[0]) })

static const float k_ident[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
static const float k_grav[3]  = { 0.0f, GRAV, 0.0f };

// A fresh world with a floor whose top face is at y = 0. Returns the
// world; *out_floor receives the floor body handle.
static uint64_t world_with_floor(uint64_t sys, uint64_t *out_floor)
{
    const uint64_t world = eng_jolt_world_create(sys, 256, 256, 256);
    CHECK(world != 0);
    static const float half[3] = { 20.0f, 0.5f, 20.0f };
    static const float pos[3]  = { 0.0f, -0.5f, 0.0f };
    const uint64_t floor =
        eng_jolt_body_create_box(world, F32(half), F32(pos), ENG_JOLT_MOTION_STATIC, NULL);
    CHECK(floor != 0);
    *out_floor = floor;
    // One step so the broadphase is built before the character's queries.
    CHECK(eng_jolt_world_step(world, DT) == 0);
    return world;
}

// --- 1. params init + lifecycle + refusals -----------------------------------

static void test_lifecycle(void)
{
    const uint64_t sys = eng_jolt_init();
    uint64_t floor;
    const uint64_t world = world_with_floor(sys, &floor);

    // Defaults: Jolt's CharacterVirtualSettings scale, degrees for the slope.
    eng_jolt_character_params p;
    eng_jolt_character_params_init(&p);
    CHECK(fabsf(p.radius - 0.4f) < 1e-6f);
    CHECK(fabsf(p.half_height - 0.6f) < 1e-6f);
    CHECK(fabsf(p.max_slope_deg - 40.0f) < 1e-6f);
    CHECK(fabsf(p.step_up - 0.4f) < 1e-6f);
    CHECK(fabsf(p.stick_down - 0.5f) < 1e-6f);
    CHECK(fabsf(p.mass - 70.0f) < 1e-6f);
    CHECK(p.user_data == 0);

    static const float pos[3] = { 1.0f, 2.0f, 3.0f };
    p.user_data = 77;
    const uint64_t ch = eng_jolt_character_create(world, F32(pos), F32(k_ident), &p);
    CHECK(ch != 0);
    CHECK(eng_jolt_character_is_valid(world, ch) == 1);
    CHECK(eng_jolt_character_count(world) == 1);
    CHECK(eng_jolt_character_get_user_data(world, ch) == 77);

    // Refusals: everything the header documents as refused.
    static const float short_pos[2] = { 0.0f, 0.0f };
    CHECK(eng_jolt_character_create(world, F32(short_pos), F32(k_ident), &p) == 0);
    CHECK(eng_jolt_character_create(world, F32(pos), F32(k_ident), NULL) == 0);
    eng_jolt_character_params bad;
    eng_jolt_character_params_init(&bad);
    bad.radius = 0.0f;
    CHECK(eng_jolt_character_create(world, F32(pos), F32(k_ident), &bad) == 0);
    eng_jolt_character_params_init(&bad);
    bad.mass = -1.0f;
    CHECK(eng_jolt_character_create(world, F32(pos), F32(k_ident), &bad) == 0);
    eng_jolt_character_params_init(&bad);
    bad.half_height = -0.1f;
    CHECK(eng_jolt_character_create(world, F32(pos), F32(k_ident), &bad) == 0);
    eng_jolt_character_params_init(&bad);
    bad.max_slope_deg = 90.0f;
    CHECK(eng_jolt_character_create(world, F32(pos), F32(k_ident), &bad) == 0);
    // A visibly-off quaternion is refused (the body set_transform gate).
    static const float off_q[4] = { 0.0f, 0.0f, 0.0f, 2.0f };
    CHECK(eng_jolt_character_create(world, F32(pos), F32(off_q), &p) == 0);
    CHECK(eng_jolt_character_count(world) == 1); // no refusals leaked a slot

    // Round trips: position (feet), velocity, rotation.
    float got[4];
    eng_jolt_character_get_position(world, ch, F32M(got));
    CHECK(fabsf(got[0] - 1.0f) < 1e-4f && fabsf(got[1] - 2.0f) < 1e-4f &&
          fabsf(got[2] - 3.0f) < 1e-4f);
    static const float vel[3] = { 1.5f, -2.5f, 0.5f };
    eng_jolt_character_set_velocity(world, ch, F32(vel));
    eng_jolt_character_get_velocity(world, ch, F32M(got));
    CHECK(fabsf(got[0] - 1.5f) < 1e-4f && fabsf(got[1] + 2.5f) < 1e-4f &&
          fabsf(got[2] - 0.5f) < 1e-4f);
    static const float s = 0.70710678f;
    // Literal in the initializer (C's static-initializer rule — MSVC
    // C2099 on a const-float; see the note in test_jolt_world.c).
    static const float yaw90[4] = { 0.0f, 0.70710678f, 0.0f, 0.70710678f }; // 90 deg about +Y
    eng_jolt_character_set_rotation(world, ch, F32(yaw90));
    eng_jolt_character_get_rotation(world, ch, F32M(got));
    CHECK(fabsf(got[1] - s) < 1e-4f && fabsf(got[3] - s) < 1e-4f);
    // A non-normalized rotation is a silent no-op (not an error path).
    eng_jolt_character_set_rotation(world, ch, F32(off_q));
    eng_jolt_character_get_rotation(world, ch, F32M(got));
    CHECK(fabsf(got[1] - s) < 1e-4f);

    // Teleport: set_position moves, keeps velocity (the caller zeroes it
    // for teleport semantics — physics::character_teleport).
    static const float at[3] = { -3.0f, 0.0f, 5.0f };
    eng_jolt_character_set_position(world, ch, F32(at));
    eng_jolt_character_get_position(world, ch, F32M(got));
    CHECK(fabsf(got[0] + 3.0f) < 1e-4f && fabsf(got[2] - 5.0f) < 1e-4f);
    eng_jolt_character_get_velocity(world, ch, F32M(got));
    CHECK(fabsf(got[0] - 1.5f) < 1e-4f); // velocity survived

    // Destroy: handle dies, count drops, stale handles are safe no-ops.
    eng_jolt_character_destroy(world, ch);
    CHECK(eng_jolt_character_is_valid(world, ch) == 0);
    CHECK(eng_jolt_character_count(world) == 0);
    eng_jolt_character_get_position(world, ch, F32M(got));
    CHECK(got[0] == 0.0f && got[1] == 0.0f && got[2] == 0.0f);
    CHECK(eng_jolt_character_update(world, ch, DT, F32(k_grav)) == -1);
    CHECK(eng_jolt_character_get_ground_state(world, ch) == ENG_JOLT_GROUND_IN_AIR);
    CHECK(eng_jolt_character_get_user_data(world, ch) == 0);

    // world_reset clears characters too (R-PHY-9).
    const uint64_t ch2 = eng_jolt_character_create(world, F32(pos), F32(k_ident), &p);
    CHECK(ch2 != 0);
    CHECK(eng_jolt_character_count(world) == 1);
    eng_jolt_world_reset(world);
    CHECK(eng_jolt_character_count(world) == 0);
    CHECK(eng_jolt_world_body_count(world) == 0);
    CHECK(eng_jolt_character_is_valid(world, ch2) == 0);
    // ... and the world still works afterwards.
    const uint64_t ch3 = eng_jolt_character_create(world, F32(pos), F32(k_ident), &p);
    CHECK(ch3 != 0);

    eng_jolt_world_destroy(world);
    printf("  lifecycle ok (defaults, refusals, round trips, reset clears)\n");
}

// --- 2. gravity fall lands on the ground --------------------------------------

static void test_fall_and_ground(void)
{
    const uint64_t sys = eng_jolt_init();
    uint64_t floor;
    const uint64_t world = world_with_floor(sys, &floor);

    eng_jolt_character_params p;
    eng_jolt_character_params_init(&p);
    static const float spawn[3] = { 0.0f, 1.5f, 0.0f }; // feet 1.5 m up
    const uint64_t ch = eng_jolt_character_create(world, F32(spawn), F32(k_ident), &p);
    CHECK(ch != 0);

    // The caller-owned velocity policy (Jolt's documented pattern):
    // integrate gravity, set, update — until supported.
    float vel[3] = { 0.0f, 0.0f, 0.0f };
    int landed = 0;
    for (int i = 0; i < 240 && !landed; i++) {
        vel[1] += GRAV * DT;
        eng_jolt_character_set_velocity(world, ch, F32(vel));
        CHECK(eng_jolt_character_update(world, ch, DT, F32(k_grav)) == 0);
        if (eng_jolt_character_get_ground_state(world, ch) == ENG_JOLT_GROUND_ON_GROUND)
            landed = 1;
    }
    CHECK(landed);
    float pos[3];
    eng_jolt_character_get_position(world, ch, F32M(pos));
    // Feet rest at the floor's top face (y = 0) within the character
    // padding + collision tolerance slop.
    CHECK(pos[1] > -0.05f && pos[1] < 0.1f);
    CHECK(fabsf(pos[0]) < 0.1f && fabsf(pos[2]) < 0.1f);

    // Ground normal points up; the state reads OnGround.
    float n[3];
    eng_jolt_character_get_ground_normal(world, ch, F32M(n));
    CHECK(n[1] > 0.99f && fabsf(n[0]) < 0.01f && fabsf(n[2]) < 0.01f);

    // A body simulates alongside (the character is query-only): a dynamic
    // sphere dropped next to it still falls under world_step.
    static const float spos[3] = { 3.0f, 2.0f, 0.0f };
    const uint64_t ball =
        eng_jolt_body_create_sphere(world, 0.5f, F32(spos), ENG_JOLT_MOTION_DYNAMIC, NULL);
    CHECK(ball != 0);
    for (int i = 0; i < 60; i++)
        CHECK(eng_jolt_world_step(world, DT) == 0);
    float bpos[4];
    eng_jolt_body_get_position(world, ball, F32M(bpos));
    CHECK(bpos[1] < 1.0f); // fell

    eng_jolt_world_destroy(world);
    printf("  fall + ground state ok (lands at y=0, normal up, bodies unaffected)\n");
}

// --- 3. slope limit: 30 degrees climbs, 45 degrees blocks ---------------------

// A ramp: a big box rotated `theta_deg` about +Z so its top face is the
// plane y = tan(theta) x (through the origin, rising toward +x). The
// center sits 0.5/cos(theta) below the origin (the box's top half-width).
static uint64_t add_ramp(uint64_t world, float theta_deg)
{
    const float th = theta_deg * (PI_F / 180.0f);
    static const float half[3] = { 20.0f, 0.5f, 20.0f };
    const float cy = -0.5f / cosf(th);
    const float pos[3] = { 0.0f, cy, 0.0f };
    // Rotation about +Z by theta: q = { 0, 0, sin(theta/2), cos(theta/2) }.
    const float h = th * 0.5f;
    const float rot[4] = { 0.0f, 0.0f, sinf(h), cosf(h) };
    const uint64_t ramp =
        eng_jolt_body_create_box(world, F32(half), F32(pos), ENG_JOLT_MOTION_STATIC, NULL);
    CHECK(ramp != 0);
    CHECK(eng_jolt_body_set_transform(world, ramp, F32(pos), F32(rot)) == 1);
    return ramp;
}

static void test_slope_limit(void)
{
    const uint64_t sys = eng_jolt_init();
    uint64_t floor;
    const uint64_t world = world_with_floor(sys, &floor);

    eng_jolt_character_params p;
    eng_jolt_character_params_init(&p);
    p.max_slope_deg = 40.0f; // between the two test slopes

    // 30 degrees: walkable. Spawn on the ramp surface at the origin,
    // walk +x for 1.5 s; the character climbs (y tracks tan(30) x).
    add_ramp(world, 30.0f);
    CHECK(eng_jolt_world_step(world, DT) == 0); // DBV sees the ramp
    static const float spawn[3] = { 0.0f, 0.0f, 0.0f };
    const uint64_t ch = eng_jolt_character_create(world, F32(spawn), F32(k_ident), &p);
    CHECK(ch != 0);
    float vel[3] = { 3.0f, 0.0f, 0.0f };
    int on_ground_all = 1;
    for (int i = 0; i < 90; i++) {
        vel[1] = GRAV * DT; // the grounded push: keep contact with the slope
        eng_jolt_character_set_velocity(world, ch, F32(vel));
        eng_jolt_character_update(world, ch, DT, F32(k_grav));
        if (eng_jolt_character_get_ground_state(world, ch) != ENG_JOLT_GROUND_ON_GROUND)
            on_ground_all = 0;
    }
    CHECK(on_ground_all); // never lost the slope
    float pos[3];
    eng_jolt_character_get_position(world, ch, F32M(pos));
    CHECK(pos[0] > 3.0f);                       // actually climbed
    const float surface_y = tanf(30.0f * (PI_F / 180.0f)) * pos[0];
    CHECK(pos[1] > surface_y - 0.2f && pos[1] < surface_y + 0.2f); // on the surface
    CHECK(pos[1] > 1.5f);                       // and well up the ramp

    eng_jolt_world_reset(world);

    // 45 degrees: too steep (limit 40). Same walk — the character must
    // NOT climb: it stays near the ramp base.
    add_ramp(world, 45.0f);
    CHECK(eng_jolt_world_step(world, DT) == 0);
    const uint64_t ch2 = eng_jolt_character_create(world, F32(spawn), F32(k_ident), &p);
    CHECK(ch2 != 0);
    for (int i = 0; i < 90; i++) {
        vel[0] = 3.0f;
        vel[1] = GRAV * DT;
        eng_jolt_character_set_velocity(world, ch2, F32(vel));
        eng_jolt_character_update(world, ch2, DT, F32(k_grav));
    }
    eng_jolt_character_get_position(world, ch2, F32M(pos));
    CHECK(pos[0] < 1.0f);  // barely advanced up the ramp
    CHECK(pos[1] < 0.6f);  // never climbed
    CHECK(pos[1] > -1.0f); // and did not sink through it

    eng_jolt_world_destroy(world);
    printf("  slope limit ok (30 deg climbs with the surface, 45 deg blocked)\n");
}

// --- 4. auto-step over a ledge -------------------------------------------------

static void test_auto_step(void)
{
    const uint64_t sys = eng_jolt_init();
    uint64_t floor;
    const uint64_t world = world_with_floor(sys, &floor);

    // A 0.2 m ledge: box top at y = 0.2, spanning x = 1..11.
    static const float lhalf[3] = { 5.0f, 0.1f, 5.0f };
    static const float lpos[3]  = { 6.0f, 0.1f, 0.0f };
    const uint64_t ledge =
        eng_jolt_body_create_box(world, F32(lhalf), F32(lpos), ENG_JOLT_MOTION_STATIC, NULL);
    CHECK(ledge != 0);
    CHECK(eng_jolt_world_step(world, DT) == 0);

    eng_jolt_character_params p;
    eng_jolt_character_params_init(&p);
    static const float spawn[3] = { 0.0f, 0.0f, 0.0f };

    // step_up 0.4 > 0.2: the character steps over the ledge and ends on
    // top of it.
    const uint64_t ch = eng_jolt_character_create(world, F32(spawn), F32(k_ident), &p);
    CHECK(ch != 0);
    float vel[3] = { 3.0f, GRAV * DT, 0.0f };
    for (int i = 0; i < 120; i++) {
        eng_jolt_character_set_velocity(world, ch, F32(vel));
        eng_jolt_character_update(world, ch, DT, F32(k_grav));
    }
    float pos[3];
    eng_jolt_character_get_position(world, ch, F32M(pos));
    CHECK(pos[0] > 3.0f);                    // past the ledge face (x = 1)
    CHECK(pos[1] > 0.1f && pos[1] < 0.4f);   // standing on the 0.2 m top
    CHECK(eng_jolt_character_get_ground_state(world, ch) == ENG_JOLT_GROUND_ON_GROUND);

    eng_jolt_world_reset(world);

    // step_up 0: the ledge blocks — the character stops at its face
    // (capsule radius 0.4 short of x = 1) and stays on the floor.
    eng_jolt_character_params_init(&p);
    p.step_up = 0.0f;
    const uint64_t ch2 = eng_jolt_character_create(world, F32(spawn), F32(k_ident), &p);
    CHECK(ch2 != 0);
    // Rebuild the fixture (reset cleared it).
    static const float fhalf[3] = { 20.0f, 0.5f, 20.0f };
    static const float fpos[3]  = { 0.0f, -0.5f, 0.0f };
    const uint64_t floor2 =
        eng_jolt_body_create_box(world, F32(fhalf), F32(fpos), ENG_JOLT_MOTION_STATIC, NULL);
    CHECK(floor2 != 0);
    const uint64_t ledge2 =
        eng_jolt_body_create_box(world, F32(lhalf), F32(lpos), ENG_JOLT_MOTION_STATIC, NULL);
    CHECK(ledge2 != 0);
    CHECK(eng_jolt_world_step(world, DT) == 0);
    for (int i = 0; i < 120; i++) {
        eng_jolt_character_set_velocity(world, ch2, F32(vel));
        eng_jolt_character_update(world, ch2, DT, F32(k_grav));
    }
    eng_jolt_character_get_position(world, ch2, F32M(pos));
    CHECK(pos[0] < 1.0f);              // stopped at the face
    CHECK(pos[0] > -0.5f);             // ... actually walked into it
    CHECK(pos[1] > -0.1f && pos[1] < 0.1f); // never rose

    eng_jolt_world_destroy(world);
    printf("  auto-step ok (0.2 m ledge climbed at step_up 0.4, blocked at 0)\n");
}

// --- 5. sprint: no wall penetration --------------------------------------------

static void test_no_wall_penetration(void)
{
    const uint64_t sys = eng_jolt_init();
    uint64_t floor;
    const uint64_t world = world_with_floor(sys, &floor);

    // A wall: face at x = 4.5, 6 m tall.
    static const float whalf[3] = { 0.5f, 3.0f, 5.0f };
    static const float wpos[3]  = { 5.0f, 3.0f, 0.0f };
    const uint64_t wall =
        eng_jolt_body_create_box(world, F32(whalf), F32(wpos), ENG_JOLT_MOTION_STATIC, NULL);
    CHECK(wall != 0);
    CHECK(eng_jolt_world_step(world, DT) == 0);

    eng_jolt_character_params p;
    eng_jolt_character_params_init(&p);
    static const float spawn[3] = { 0.0f, 0.0f, 0.0f };
    const uint64_t ch = eng_jolt_character_create(world, F32(spawn), F32(k_ident), &p);
    CHECK(ch != 0);

    // Sprint speed (10 m/s) for 2 s straight at the wall: 20 m of travel
    // must not put the capsule (radius 0.4) past the face.
    float vel[3] = { 10.0f, GRAV * DT, 0.0f };
    for (int i = 0; i < 120; i++) {
        eng_jolt_character_set_velocity(world, ch, F32(vel));
        eng_jolt_character_update(world, ch, DT, F32(k_grav));
    }
    float pos[3];
    eng_jolt_character_get_position(world, ch, F32M(pos));
    CHECK(pos[0] > 3.5f);              // reached the wall
    CHECK(pos[0] < 4.15f);             // capsule surface (x + 0.4) short of the face
    CHECK(pos[1] > -0.1f && pos[1] < 0.1f); // did not climb it

    // dt <= 0 is a no-op; an invalid handle refuses.
    CHECK(eng_jolt_character_update(world, ch, 0.0, F32(k_grav)) == 0);
    CHECK(eng_jolt_character_update(world, ch + 9999, DT, F32(k_grav)) == -1);
    // A short gravity slice refuses too.
    static const float short_g[2] = { 0.0f, -9.81f };
    CHECK(eng_jolt_character_update(world, ch, DT, F32(short_g)) == -1);

    eng_jolt_world_destroy(world);
    printf("  sprint ok (10 m/s into a wall: stopped, no penetration)\n");
}

int main(void)
{
    const uint64_t sys = eng_jolt_init();
    CHECK(sys == ENG_JOLT_SYSTEM_HANDLE);

    test_lifecycle();
    test_fall_and_ground();
    test_slope_limit();
    test_auto_step();
    test_no_wall_penetration();

    eng_jolt_shutdown();
    printf("test_jolt_character ok\n");
    return 0;
}