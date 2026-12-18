// M4-T7 shim gate (PLAN.md M4-T7 "ray & shape casts" — the shim side,
// R-PHY-6): ray casts against fixture bodies hit at the expected
// fraction/distance with the surface normal and the user-data entity
// bridge; inside/miss/max-distance cases behave per the documented
// contract (convex solid: interior start = fraction 0); unnormalized
// directions normalize internally; the sphere/box/capsule casts and the
// point-overlap query hit the same fixtures; world_reset clears the
// targets (casts miss afterwards). Also pins the padding-free result
// layout the Goose mirror depends on.
//
// Plain C, no framework — a failed check aborts and ctest reports it.
// Pure CPU: runs under every preset (dev/ci/asan).
#include "check.h"
#include "eng_jolt.h"

#include <assert.h>  // static_assert (C11)
#include <stddef.h>  // offsetof
#include <stdbool.h> // bool
#include <stdio.h>
#include <math.h>

// The padding-free layout contract: physics.goose mirrors this struct
// field-for-field and passes it by reference, so the Goose struct and
// this one must be byte-identical.
static_assert(sizeof(eng_jolt_cast_result) == 48,
              "eng_jolt_cast_result must stay padding-free (48 bytes)");
static_assert(offsetof(eng_jolt_cast_result, body) == 0, "body leads");
static_assert(offsetof(eng_jolt_cast_result, user_data) == 8, "user_data at 8");
static_assert(offsetof(eng_jolt_cast_result, fraction) == 16, "fraction at 16");
static_assert(offsetof(eng_jolt_cast_result, distance) == 20, "distance at 20");
static_assert(offsetof(eng_jolt_cast_result, normal) == 24, "normal at 24");
static_assert(offsetof(eng_jolt_cast_result, position) == 36, "position at 36");

// Goose slice marshaling (eng_types.h): array parameters are { data, len }
// slices; these wrap the test's fixed arrays at the call.
#define F32(a)  ((EngF32Slice){ (a), (int64_t)sizeof(a) / sizeof((a)[0]) })

static const float k_ident[4] = { 0.0f, 0.0f, 0.0f, 1.0f };

static bool near(float a, float b, float tol)
{
    return fabsf(a - b) < tol;
}

// A world with the cast fixtures:
// - floor: 40x40 box, top face at y = 0
// - wall:  1x6x10 box, face at x = 4 (center x = 4.5)
// - ball:  radius-0.5 sphere at (0, 0.5, -6), user_data = 12345
static uint64_t world_with_fixtures(uint64_t sys, uint64_t *out_wall,
                                    uint64_t *out_ball)
{
    const uint64_t world = eng_jolt_world_create(sys, 256, 256, 256);
    CHECK(world != 0);

    static const float fhalf[3] = { 20.0f, 0.5f, 20.0f };
    static const float fpos[3]  = { 0.0f, -0.5f, 0.0f };
    CHECK(eng_jolt_body_create_box(world, F32(fhalf), F32(fpos),
                                   ENG_JOLT_MOTION_STATIC, NULL) != 0);

    static const float whalf[3] = { 0.5f, 3.0f, 5.0f };
    static const float wpos[3]  = { 4.5f, 3.0f, 0.0f };
    const uint64_t wall =
        eng_jolt_body_create_box(world, F32(whalf), F32(wpos),
                                 ENG_JOLT_MOTION_STATIC, NULL);
    CHECK(wall != 0);
    *out_wall = wall;

    eng_jolt_body_params p;
    eng_jolt_body_params_init(&p);
    p.user_data = 12345; // the entity bridge
    static const float bpos[3] = { 0.0f, 0.5f, -6.0f };
    const uint64_t ball =
        eng_jolt_body_create_sphere(world, 0.5f, F32(bpos),
                                    ENG_JOLT_MOTION_STATIC, &p);
    CHECK(ball != 0);
    *out_ball = ball;

    // One step so the broadphase sees everything before the queries.
    CHECK(eng_jolt_world_step(world, 1.0 / 60.0) == 0);
    return world;
}

// --- 1. ray casts --------------------------------------------------------------

static void test_ray(void)
{
    const uint64_t sys = eng_jolt_init();
    uint64_t wall, ball;
    const uint64_t world = world_with_fixtures(sys, &wall, &ball);

    // Head-on at the wall: origin (0,1,0), +x, 10 m. The wall's face is
    // at x = 4: distance 4, fraction 0.4, normal -x, position on the face.
    static const float o1[3] = { 0.0f, 1.0f, 0.0f };
    static const float dx[3] = { 1.0f, 0.0f, 0.0f };
    eng_jolt_cast_result hit;
    CHECK(eng_jolt_ray_cast(world, F32(o1), F32(dx), 10.0f, &hit) == 1);
    CHECK(hit.body == wall);
    CHECK(hit.user_data == 0); // the wall was created without params
    CHECK(near(hit.distance, 4.0f, 1e-3f));
    CHECK(near(hit.fraction, 0.4f, 1e-4f));
    CHECK(near(hit.normal[0], -1.0f, 1e-3f) && near(hit.normal[1], 0.0f, 1e-3f) &&
          near(hit.normal[2], 0.0f, 1e-3f));
    CHECK(near(hit.position[0], 4.0f, 1e-3f) && near(hit.position[1], 1.0f, 1e-3f));

    // Unnormalized direction: same hit (normalized internally).
    static const float dx10[3] = { 10.0f, 0.0f, 0.0f };
    eng_jolt_cast_result hit2;
    CHECK(eng_jolt_ray_cast(world, F32(o1), F32(dx10), 10.0f, &hit2) == 1);
    CHECK(near(hit2.distance, hit.distance, 1e-4f));
    CHECK(near(hit2.fraction, hit.fraction, 1e-5f));

    // The entity bridge: the ball carries user_data 12345.
    static const float oz[3] = { 0.0f, 0.5f, 0.0f };
    static const float dz[3] = { 0.0f, 0.0f, -1.0f };
    CHECK(eng_jolt_ray_cast(world, F32(oz), F32(dz), 10.0f, &hit) == 1);
    CHECK(hit.body == ball);
    CHECK(hit.user_data == 12345);
    CHECK(near(hit.distance, 5.5f, 1e-3f)); // ball surface at z = -5.5
    // Normal on the sphere points back at the ray origin (radial).
    CHECK(near(hit.normal[2], 1.0f, 1e-2f));

    // Miss: straight up, nothing above.
    static const float up[3] = { 0.0f, 1.0f, 0.0f };
    CHECK(eng_jolt_ray_cast(world, F32(o1), F32(up), 100.0f, &hit) == 0);
    CHECK(hit.body == 0 && hit.user_data == 0 && hit.distance == 0.0f &&
          hit.fraction == 0.0f); // the miss zero-fills

    // max_distance clamp: the wall is at 4 m, a 2 m ray misses.
    CHECK(eng_jolt_ray_cast(world, F32(o1), F32(dx), 2.0f, &hit) == 0);

    // Inside case (convex solid): a ray starting inside the wall hits at
    // fraction 0 (Jolt's documented behavior).
    static const float inside[3] = { 4.5f, 1.0f, 0.0f };
    CHECK(eng_jolt_ray_cast(world, F32(inside), F32(dx), 10.0f, &hit) == 1);
    CHECK(hit.body == wall);
    CHECK(near(hit.fraction, 0.0f, 1e-5f));
    CHECK(near(hit.distance, 0.0f, 1e-5f));

    // Refusals: zero direction, non-positive max_distance, short slices,
    // NULL out, bad world.
    static const float zero_d[3] = { 0.0f, 0.0f, 0.0f };
    CHECK(eng_jolt_ray_cast(world, F32(o1), F32(zero_d), 10.0f, &hit) == -1);
    CHECK(eng_jolt_ray_cast(world, F32(o1), F32(dx), 0.0f, &hit) == -1);
    CHECK(eng_jolt_ray_cast(world, F32(o1), F32(dx), -1.0f, &hit) == -1);
    static const float short_o[2] = { 0.0f, 1.0f };
    CHECK(eng_jolt_ray_cast(world, F32(short_o), F32(dx), 10.0f, &hit) == -1);
    CHECK(eng_jolt_ray_cast(world, F32(o1), F32(dx), 10.0f, NULL) == -1);
    CHECK(eng_jolt_ray_cast(0, F32(o1), F32(dx), 10.0f, &hit) == -1);

    // world_reset clears the targets: casts miss afterwards (R-PHY-9).
    eng_jolt_world_reset(world);
    CHECK(eng_jolt_ray_cast(world, F32(o1), F32(dx), 10.0f, &hit) == 0);

    eng_jolt_world_destroy(world);
    printf("  ray casts ok (hit/miss/inside/clamp/bridge/refusals/reset)\n");
}

// --- 2. shape casts -------------------------------------------------------------

static void test_shape_casts(void)
{
    const uint64_t sys = eng_jolt_init();
    uint64_t wall, ball;
    const uint64_t world = world_with_fixtures(sys, &wall, &ball);

    // Sphere cast at the wall: radius 0.3 from (0,1,0) toward +x stops
    // with its center 0.3 short of the face: x = 3.7.
    static const float o1[3] = { 0.0f, 1.0f, 0.0f };
    static const float dx[3] = { 1.0f, 0.0f, 0.0f };
    eng_jolt_cast_result hit;
    CHECK(eng_jolt_cast_sphere(world, F32(o1), 0.3f, F32(dx), 10.0f, &hit) == 1);
    CHECK(hit.body == wall);
    CHECK(near(hit.distance, 3.7f, 1e-3f));   // center at contact
    CHECK(near(hit.fraction, 0.37f, 1e-3f));
    CHECK(near(hit.position[0], 3.7f, 1e-3f)); // the center at contact
    CHECK(near(hit.normal[0], -1.0f, 1e-3f));  // the wall's face normal

    // Sphere cast misses upward.
    static const float up[3] = { 0.0f, 1.0f, 0.0f };
    CHECK(eng_jolt_cast_sphere(world, F32(o1), 0.3f, F32(up), 10.0f, &hit) == 0);

    // Sphere cast starting inside the wall: fraction 0 (solid).
    static const float inside[3] = { 4.5f, 1.0f, 0.0f };
    CHECK(eng_jolt_cast_sphere(world, F32(inside), 0.3f, F32(dx), 10.0f, &hit) == 1);
    CHECK(near(hit.fraction, 0.0f, 1e-5f));

    // Box cast: an asymmetric box (0.3 x 0.1 x 0.1 half-extents, long
    // along +x) from (0,1,0) toward +x — its 0.3 reach stops it at
    // x = 4 - 0.3 = 3.7.
    static const float bh[3] = { 0.3f, 0.1f, 0.1f };
    CHECK(eng_jolt_cast_box(world, F32(o1), F32(k_ident), F32(bh),
                            F32(dx), 10.0f, &hit) == 1);
    CHECK(hit.body == wall);
    CHECK(near(hit.distance, 3.7f, 1e-3f));

    // Same box rotated 90 degrees about +Y: its long axis now points
    // along z, so the reach toward +x drops to 0.1 and it stops at
    // x = 3.9. A rotation that was ignored would still report 3.7.
    static const float rot90[4] = { 0.0f, 0.70710678f, 0.0f, 0.70710678f };
    CHECK(eng_jolt_cast_box(world, F32(o1), F32(rot90), F32(bh),
                            F32(dx), 10.0f, &hit) == 1);
    CHECK(near(hit.distance, 3.9f, 2e-3f));

    // Capsule cast: vertical capsule (radius 0.2, half-height 0.5) at
    // (0,1,0) swept +x — radius stops it at x = 3.8.
    CHECK(eng_jolt_cast_capsule(world, F32(o1), 0.2f, 0.5f, F32(dx),
                                10.0f, &hit) == 1);
    CHECK(hit.body == wall);
    CHECK(near(hit.distance, 3.8f, 1e-3f));

    // Refusals: zero/negative dims, zero direction, bad rotation.
    CHECK(eng_jolt_cast_sphere(world, F32(o1), 0.0f, F32(dx), 10.0f, &hit) == -1);
    CHECK(eng_jolt_cast_capsule(world, F32(o1), 0.2f, 0.0f, F32(dx), 10.0f, &hit) == -1);
    static const float zero_d[3] = { 0.0f, 0.0f, 0.0f };
    CHECK(eng_jolt_cast_box(world, F32(o1), F32(k_ident), F32(bh),
                            F32(zero_d), 10.0f, &hit) == -1);
    static const float off_q[4] = { 0.0f, 0.0f, 0.0f, 2.0f };
    CHECK(eng_jolt_cast_box(world, F32(o1), F32(off_q), F32(bh),
                            F32(dx), 10.0f, &hit) == -1);
    CHECK(eng_jolt_cast_sphere(world, F32(o1), 0.3f, F32(dx), 10.0f, NULL) == -1);

    eng_jolt_world_destroy(world);
    printf("  shape casts ok (sphere/box/rotated-box/capsule + refusals)\n");
}

// --- 3. point overlap -------------------------------------------------------------

static void test_point_overlaps(void)
{
    const uint64_t sys = eng_jolt_init();
    uint64_t wall, ball;
    const uint64_t world = world_with_fixtures(sys, &wall, &ball);

    // Inside the wall -> overlap + the wall's user data (0 here).
    static const float in_wall[3] = { 4.5f, 1.0f, 0.0f };
    uint64_t ud = 999;
    CHECK(eng_jolt_point_overlaps(world, F32(in_wall), &ud) == 1);
    CHECK(ud == 0);

    // Inside the ball -> overlap + its user data (the entity bridge).
    static const float in_ball[3] = { 0.0f, 0.5f, -6.0f };
    CHECK(eng_jolt_point_overlaps(world, F32(in_ball), &ud) == 1);
    CHECK(ud == 12345);

    // Empty space above the floor -> no overlap.
    static const float air[3] = { 0.0f, 5.0f, 0.0f };
    CHECK(eng_jolt_point_overlaps(world, F32(air), &ud) == 0);
    CHECK(ud == 0); // cleared on a miss

    // The NULL out-param is allowed (a yes/no query).
    CHECK(eng_jolt_point_overlaps(world, F32(in_ball), NULL) == 1);

    // Refusals: short slice, bad world.
    static const float short_p[2] = { 0.0f, 1.0f };
    CHECK(eng_jolt_point_overlaps(world, F32(short_p), &ud) == -1);
    CHECK(eng_jolt_point_overlaps(0, F32(in_ball), &ud) == -1);

    eng_jolt_world_destroy(world);
    printf("  point overlap ok (inside/outside/bridge/refusals)\n");
}

int main(void)
{
    const uint64_t sys = eng_jolt_init();
    CHECK(sys == ENG_JOLT_SYSTEM_HANDLE);

    test_ray();
    test_shape_casts();
    test_point_overlaps();

    eng_jolt_shutdown();
    printf("test_jolt_casts ok\n");
    return 0;
}