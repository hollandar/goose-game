// M4-T3 shim core gate (PLAN.md: "gravity drop height after N steps within
// tolerance of analytic; trimesh vs box resting contact stable (no jitter
// over 300 steps); determinism: identical scenario twice -> identical state
// hash; ASan/UBSan clean"). Plus the R-PHY-3/R-PHY-8 round-trips:
// user-data, friction/restitution, mass (via impulse), configurable
// layers + filters, and input validation.
//
// Plain C, no framework — a failed check aborts and ctest reports it.
// Pure CPU: runs under every preset (dev/ci/asan); the asan preset
// exercises the shim + Jolt under ASan/UBSan.
#include "check.h"
#include "eng_jolt.h"

#include <stdio.h>
#include <string.h>
#include <math.h>

// Goose slice marshaling (eng_types.h): the shim's array parameters are
// { data, len } slices; these wrap the test's fixed arrays at the call.
#define F32(a)  ((EngF32Slice){ (a), (int64_t)sizeof(a) / sizeof((a)[0]) })
#define F32M(a) ((EngF32SliceMut){ (a), (int64_t)sizeof(a) / sizeof((a)[0]) })
#define U32(a)  ((EngU32ConstSlice){ (a), (int64_t)sizeof(a) / sizeof((a)[0]) })

#define DT (1.0 / 60.0)

// --- FNV-1a state hash (the R-PHY-10 determinism gate) -----------------------

static uint64_t hash_bytes(uint64_t h, const void *data, size_t n)
{
    const unsigned char *b = (const unsigned char *)data;
    for (size_t i = 0; i < n; i++) {
        h ^= b[i];
        h *= 1099511628211ULL;
    }
    return h;
}

static uint64_t hash_floats(uint64_t h, const float *f, int n)
{
    return hash_bytes(h, f, (size_t)n * sizeof(float));
}

// --- 1. Gravity drop vs analytic (R-PHY-3 stepping is exact) -----------------

// Jolt integrates symplectically (PhysicsSystem: gravity/drag updates the
// velocity first, then delta_pos = velocity * dt moves the body), so with
// zero damping the discrete trajectory is exactly
//   v_n = g * n * dt
//   y_n = y_0 + g * dt^2 * n(n+1)/2
// (MotionProperties drag is a no-op at c = 0.)
static void test_gravity_analytic(void)
{
    const uint64_t sys = eng_jolt_init();
    const uint64_t world = eng_jolt_world_create(sys, 64, 64, 64);
    CHECK(world != 0);

    // Own gravity, so the test doesn't couple to Jolt's default.
    static const float g[3] = { 0.0f, -20.0f, 0.0f };
    eng_jolt_world_set_gravity(world, F32(g));

    eng_jolt_body_params p;
    eng_jolt_body_params_init(&p);
    p.linear_damping  = 0.0f; // exact discrete integration
    p.angular_damping = 0.0f;

    static const float half[3] = { 0.5f, 0.5f, 0.5f };
    static const float pos[3]  = { 0.0f, 50.0f, 0.0f };
    const uint64_t box =
        eng_jolt_body_create_box(world, F32(half), F32(pos), ENG_JOLT_MOTION_DYNAMIC, &p);
    CHECK(box != 0);

    const int n = 30;
    for (int i = 0; i < n; i++)
        CHECK(eng_jolt_world_step(world, DT) == 0);

    CHECK(eng_jolt_body_is_active(world, box) == 1); // still falling
    const float y_expected = 50.0f + (-20.0f) * DT * DT * (float)(n * (n + 1) / 2);
    const float v_expected = -20.0f * n * DT;
    float y[3], v[3];
    eng_jolt_body_get_position(world, box, F32M(y));
    CHECK(y[1] > y_expected - 0.01f && y[1] < y_expected + 0.01f);
    eng_jolt_body_get_linear_velocity(world, box, F32M(v));
    CHECK(v[1] > v_expected - 0.01f && v[1] < v_expected + 0.01f);

    eng_jolt_world_destroy(world);
    printf("  gravity analytic ok (y=%.4f, v=%.4f after %d steps)\n", y[1], v[1], n);
}

// --- 2. Trimesh vs box resting contact: stable over 300 steps ----------------

static void test_trimesh_rest_stable(void)
{
    const uint64_t sys = eng_jolt_init();
    const uint64_t world = eng_jolt_world_create(sys, 64, 64, 64);
    CHECK(world != 0);

    // Flat 20x20 trimesh ground at y = 0, normals +y (CCW from above).
    static const float verts[12] = {
        -10.0f, 0.0f, -10.0f,  10.0f, 0.0f, -10.0f,
         10.0f, 0.0f,  10.0f, -10.0f, 0.0f,  10.0f };
    static const uint32_t tris[6] = { 0, 2, 1,  0, 3, 2 };
    static const float origin[3] = { 0.0f, 0.0f, 0.0f };
    const uint64_t ground = eng_jolt_body_create_trimesh(
        world, F32(verts), 4, U32(tris), 2, F32(origin), ENG_JOLT_MOTION_STATIC, NULL);
    CHECK(ground != 0);

    eng_jolt_body_params p;
    eng_jolt_body_params_init(&p);
    p.friction    = 0.6f;
    p.restitution = 0.0f;

    static const float half[3] = { 0.5f, 0.5f, 0.5f };
    static const float bpos[3] = { 0.0f, 3.0f, 0.0f };
    const uint64_t box =
        eng_jolt_body_create_box(world, F32(half), F32(bpos), ENG_JOLT_MOTION_DYNAMIC, &p);
    CHECK(box != 0);

    float prev[3], cur[3];
    eng_jolt_body_get_position(world, box, F32M(prev));
    float max_jitter_sq = 0.0f;
    for (int i = 1; i <= 300; i++) {
        CHECK(eng_jolt_world_step(world, DT) == 0);
        eng_jolt_body_get_position(world, box, F32M(cur));
        CHECK(cur[1] > -1.0f); // no tunneling through the mesh
        if (i >= 60) {
            // Landing happens around step ~43 (2.5 m of fall); from step
            // 60 on the box is in contact — settling oscillations and any
            // solver jitter show up here, before sleep makes it trivial.
            const float dx = cur[0] - prev[0];
            const float dy = cur[1] - prev[1];
            const float dz = cur[2] - prev[2];
            const float sq = dx * dx + dy * dy + dz * dz;
            if (sq > max_jitter_sq)
                max_jitter_sq = sq;
        }
        if (i > 150) {
            // Settled phase (~2.5 s in): the box must sit still, resting
            // on the mesh at center y ~= half-extent (0.5) +- solver slop.
            CHECK(cur[1] > 0.4f && cur[1] < 0.6f);
        }
        memcpy(prev, cur, sizeof(prev));
    }
    CHECK(max_jitter_sq < 0.002f * 0.002f); // no jitter since landing

    eng_jolt_body_remove(world, box);
    eng_jolt_body_destroy(world, box);
    eng_jolt_body_remove(world, ground);
    eng_jolt_body_destroy(world, ground);
    eng_jolt_world_destroy(world);
    printf("  trimesh rest stable ok (max jitter %.6f m since landing)\n",
           sqrtf(max_jitter_sq));
}

// --- 3. Determinism: identical scenario twice -> identical state hash --------

// Every shape path + every motion type + explicit mass/inertia + angular
// dynamics, hashed (position, linear velocity, angular velocity, rotation)
// after every step. Two fresh runs in the same process must agree exactly —
// the R-PHY-10 gate (no wall-clock dependence inside the shim).
static uint64_t run_determinism_scenario(uint64_t sys)
{
    const uint64_t world = eng_jolt_world_create(sys, 128, 256, 256);
    CHECK(world != 0);

    static const float origin[3] = { 0.0f, 0.0f, 0.0f };
    static const float big_half[3] = { 50.0f, 1.0f, 50.0f };
    static const float floor_pos[3] = { 0.0f, -1.0f, 0.0f };
    const uint64_t floor = eng_jolt_body_create_box(
        world, F32(big_half), F32(floor_pos), ENG_JOLT_MOTION_STATIC, NULL);
    CHECK(floor != 0);

    // Tumbler: explicit mass + explicit diagonal inertia
    // (MassAndInertiaProvided path), spun up so the inertia tensor is
    // exercised by contacts, not just stored.
    static const float box_half[3] = { 0.5f, 0.5f, 0.5f };
    static const float box_pos[3] = { 0.0f, 5.0f, 0.0f };
    eng_jolt_body_params bp;
    eng_jolt_body_params_init(&bp);
    bp.mass = 3.0f;
    bp.inertia[0] = bp.inertia[1] = bp.inertia[2] = 0.25f;
    bp.friction = 0.5f;
    const uint64_t tumbler =
        eng_jolt_body_create_box(world, F32(box_half), F32(box_pos), ENG_JOLT_MOTION_DYNAMIC, &bp);
    CHECK(tumbler != 0);
    static const float spin[3] = { 2.0f, 0.0f, 1.0f };
    eng_jolt_body_set_angular_velocity(world, tumbler, F32(spin));
    static const float drift[3] = { 1.0f, 0.0f, 0.0f };
    eng_jolt_body_set_linear_velocity(world, tumbler, F32(drift));

    // Roller: sphere with horizontal velocity -> friction spins it up.
    static const float sphere_pos[3] = { 3.0f, 3.0f, 0.0f };
    eng_jolt_body_params sp;
    eng_jolt_body_params_init(&sp);
    sp.friction = 0.5f;
    const uint64_t roller = eng_jolt_body_create_sphere(
        world, 0.4f, F32(sphere_pos), ENG_JOLT_MOTION_DYNAMIC, &sp);
    CHECK(roller != 0);
    static const float roll_vel[3] = { 2.0f, 0.0f, 1.5f };
    eng_jolt_body_set_linear_velocity(world, roller, F32(roll_vel));

    // Capsule: falls, lands on an end cap, may tip.
    static const float capsule_pos[3] = { -3.0f, 4.0f, 0.0f };
    const uint64_t capsule = eng_jolt_body_create_capsule(
        world, 0.5f, 0.3f, F32(capsule_pos), ENG_JOLT_MOTION_DYNAMIC, NULL);
    CHECK(capsule != 0);

    // Convex hull (cube points) dropped flat.
    static const float cube[24] = {
        -0.5f, -0.5f, -0.5f,  0.5f, -0.5f, -0.5f,
         0.5f, -0.5f,  0.5f, -0.5f, -0.5f,  0.5f,
        -0.5f,  0.5f, -0.5f,  0.5f,  0.5f, -0.5f,
         0.5f,  0.5f,  0.5f, -0.5f,  0.5f,  0.5f };
    static const float hull_pos[3] = { 2.0f, 6.0f, -3.0f };
    const uint64_t hull = eng_jolt_body_create_convex_hull(
        world, F32(cube), 8, F32(hull_pos), ENG_JOLT_MOTION_DYNAMIC, NULL);
    CHECK(hull != 0);

    // Kinematic patroller: motion-type mapping + velocity integration.
    static const float small_half[3] = { 0.3f, 0.3f, 0.3f };
    static const float patrol_pos[3] = { 0.0f, 2.0f, -6.0f };
    const uint64_t patroller = eng_jolt_body_create_box(
        world, F32(small_half), F32(patrol_pos), ENG_JOLT_MOTION_KINEMATIC, NULL);
    CHECK(patroller != 0);
    static const float patrol_vel[3] = { 1.5f, 0.0f, 0.0f };
    eng_jolt_body_set_linear_velocity(world, patroller, F32(patrol_vel));

    const uint64_t bodies[6] = { floor, tumbler, roller, capsule, hull, patroller };

    uint64_t h = 1469598103934665603ULL; // FNV-1a offset basis
    for (int step = 0; step < 300; step++) {
        CHECK(eng_jolt_world_step(world, DT) == 0);
        for (int b = 0; b < 6; b++) {
            float v3[3], q4[4];
            eng_jolt_body_get_position(world, bodies[b], F32M(v3));
            h = hash_floats(h, v3, 3);
            eng_jolt_body_get_linear_velocity(world, bodies[b], F32M(v3));
            h = hash_floats(h, v3, 3);
            eng_jolt_body_get_angular_velocity(world, bodies[b], F32M(v3));
            h = hash_floats(h, v3, 3);
            eng_jolt_body_get_rotation(world, bodies[b], F32M(q4));
            h = hash_floats(h, q4, 4);
        }
    }

    for (int b = 0; b < 6; b++) {
        eng_jolt_body_remove(world, bodies[b]);
        eng_jolt_body_destroy(world, bodies[b]);
    }
    eng_jolt_world_destroy(world);
    return h;
}

static void test_determinism_hash(void)
{
    const uint64_t sys = eng_jolt_init();
    const uint64_t h1 = run_determinism_scenario(sys);
    const uint64_t h2 = run_determinism_scenario(sys);
    CHECK(h1 == h2);                              // R-PHY-10
    CHECK(h1 != 1469598103934665603ULL);          // it actually hashed something
    printf("  determinism hash ok (0x%016llx, identical across two 300-step runs)\n",
           (unsigned long long)h1);
}

// --- 4. Params round-trips: user data, friction/restitution, mass ------------

static void test_params_roundtrip(void)
{
    const uint64_t sys = eng_jolt_init();
    const uint64_t world = eng_jolt_world_create(sys, 64, 64, 64);
    CHECK(world != 0);

    static const float half[3] = { 0.5f, 0.5f, 0.5f };
    static const float pos[3]  = { 0.0f, 10.0f, 0.0f };

    eng_jolt_body_params p;
    eng_jolt_body_params_init(&p);
    p.user_data   = 0xDEADBEEFCAFEULL;
    p.friction    = 0.7f;
    p.restitution = 0.3f;
    p.mass        = 4.0f; // explicit mass; inertia from density
    p.linear_damping  = 0.0f; // the impulse gate below wants exact dv = J/m
    p.angular_damping = 0.0f;
    const uint64_t box =
        eng_jolt_body_create_box(world, F32(half), F32(pos), ENG_JOLT_MOTION_DYNAMIC, &p);
    CHECK(box != 0);
    CHECK(eng_jolt_body_get_user_data(world, box) == 0xDEADBEEFCAFEULL);
    float f = 0.0f, r = 0.0f;
    CHECK(eng_jolt_body_get_friction(world, box, &f) == 1);
    CHECK(f == 0.7f);
    CHECK(eng_jolt_body_get_restitution(world, box, &r) == 1);
    CHECK(r == 0.3f);

    // NULL params -> zeros + Jolt's defaults.
    static const float pos2[3] = { 5.0f, 10.0f, 0.0f };
    const uint64_t box2 =
        eng_jolt_body_create_box(world, F32(half), F32(pos2), ENG_JOLT_MOTION_DYNAMIC, NULL);
    CHECK(box2 != 0);
    CHECK(eng_jolt_body_get_user_data(world, box2) == 0);
    CHECK(eng_jolt_body_get_friction(world, box2, &f) == 1);
    CHECK(f == 0.2f); // Jolt's default

    // Mass gate (R-PHY-3): a center-of-mass impulse on a dynamic body in
    // zero gravity gives dv = J/m exactly — no contacts, no solver slop.
    static const float zero_g[3] = { 0.0f, 0.0f, 0.0f };
    eng_jolt_world_set_gravity(world, F32(zero_g));
    static const float impulse[3] = { 8.0f, 0.0f, 0.0f }; // 8 N*s / 4 kg
    eng_jolt_body_apply_impulse(world, box, F32(impulse));
    CHECK(eng_jolt_world_step(world, DT) == 0);
    float v[3];
    eng_jolt_body_get_linear_velocity(world, box, F32M(v));
    CHECK(v[0] > 1.999f && v[0] < 2.001f);

    eng_jolt_world_destroy(world);
    printf("  params roundtrip ok (user data, friction/restitution, dv=J/m)\n");
}

// --- 5. Layers + filters (R-PHY-8): per-body layer, enable mask, bp mapping --

static void test_layers_filters(void)
{
    const uint64_t sys = eng_jolt_init();

    static const float big_half[3] = { 50.0f, 1.0f, 50.0f };
    static const float floor_pos[3] = { 0.0f, -1.0f, 0.0f };
    static const float sphere_pos[3] = { 0.0f, 2.0f, 0.0f };
    float pos[3];

    // World A: two layers, but the (0,1) pair disabled -> the ball on
    // layer 1 falls straight through the floor on layer 0.
    uint32_t no_collide[4] = { 0, 0, 0, 0 };
    eng_jolt_filter_config fc = { 0 };
    fc.num_object_layers = 2;
    fc.can_collide = no_collide;
    const uint64_t wa = eng_jolt_world_create_ex(sys, 64, 64, 64, &fc);
    CHECK(wa != 0);
    eng_jolt_body_params fp;
    eng_jolt_body_params_init(&fp);
    fp.layer = 0;
    const uint64_t floor_a =
        eng_jolt_body_create_box(wa, F32(big_half), F32(floor_pos), ENG_JOLT_MOTION_STATIC, &fp);
    CHECK(floor_a != 0);
    eng_jolt_body_params bp;
    eng_jolt_body_params_init(&bp);
    bp.layer = 1;
    const uint64_t ball_a =
        eng_jolt_body_create_sphere(wa, 0.5f, F32(sphere_pos), ENG_JOLT_MOTION_DYNAMIC, &bp);
    CHECK(ball_a != 0);
    for (int i = 0; i < 120; i++)
        CHECK(eng_jolt_world_step(wa, DT) == 0);
    eng_jolt_body_get_position(wa, ball_a, F32M(pos));
    CHECK(pos[1] < -10.0f); // fell through: the mask says no collision
    eng_jolt_world_destroy(wa);

    // World B: same bodies, (0,1) enabled -> the ball rests on the floor.
    uint32_t collide[4] = { 0, 1, 1, 0 };
    fc.can_collide = collide;
    const uint64_t wb = eng_jolt_world_create_ex(sys, 64, 64, 64, &fc);
    CHECK(wb != 0);
    fp.layer = 0;
    const uint64_t floor_b =
        eng_jolt_body_create_box(wb, F32(big_half), F32(floor_pos), ENG_JOLT_MOTION_STATIC, &fp);
    CHECK(floor_b != 0);
    bp.layer = 1;
    const uint64_t ball_b =
        eng_jolt_body_create_sphere(wb, 0.5f, F32(sphere_pos), ENG_JOLT_MOTION_DYNAMIC, &bp);
    CHECK(ball_b != 0);
    for (int i = 0; i < 120; i++)
        CHECK(eng_jolt_world_step(wb, DT) == 0);
    eng_jolt_body_get_position(wb, ball_b, F32M(pos));
    CHECK(pos[1] > 0.4f && pos[1] < 0.6f); // rested: floor top + radius

    // World C: custom broadphase mapping (both object layers -> one
    // broadphase group). Filtering is unchanged; the mapping is a DBV
    // performance grouping, and it must not break collision.
    uint32_t one_bp[2] = { 0, 0 };
    eng_jolt_filter_config cc = { 0 };
    cc.num_object_layers = 2;
    cc.num_broadphase_layers = 1;
    cc.object_to_broadphase = one_bp;
    cc.can_collide = collide;
    const uint64_t wc = eng_jolt_world_create_ex(sys, 64, 64, 64, &cc);
    CHECK(wc != 0);
    const uint64_t floor_c =
        eng_jolt_body_create_box(wc, F32(big_half), F32(floor_pos), ENG_JOLT_MOTION_STATIC, &fp);
    CHECK(floor_c != 0);
    const uint64_t ball_c =
        eng_jolt_body_create_sphere(wc, 0.5f, F32(sphere_pos), ENG_JOLT_MOTION_DYNAMIC, &bp);
    CHECK(ball_c != 0);
    for (int i = 0; i < 120; i++)
        CHECK(eng_jolt_world_step(wc, DT) == 0);
    eng_jolt_body_get_position(wc, ball_c, F32M(pos));
    CHECK(pos[1] > 0.4f && pos[1] < 0.6f);
    eng_jolt_world_destroy(wc);

    // A layer beyond the world's config refuses the body.
    eng_jolt_body_params bad;
    eng_jolt_body_params_init(&bad);
    bad.layer = 2; // >= num_object_layers
    CHECK(eng_jolt_body_create_sphere(wb, 0.5f, F32(sphere_pos),
                                      ENG_JOLT_MOTION_DYNAMIC, &bad) == 0);

    // Invalid filter configs refuse the world.
    eng_jolt_filter_config bad1 = { 0 };
    bad1.num_object_layers = 1; // < 2: the motion-type mapping needs 0/1
    CHECK(eng_jolt_world_create_ex(sys, 64, 64, 64, &bad1) == 0);
    bad1.num_object_layers = 99; // > the shim's 64-layer cap
    CHECK(eng_jolt_world_create_ex(sys, 64, 64, 64, &bad1) == 0);
    bad1.num_object_layers = 4;
    bad1.num_broadphase_layers = 2; // identity mapping needs num_bp >= num_obj
    CHECK(eng_jolt_world_create_ex(sys, 64, 64, 64, &bad1) == 0);
    uint32_t bad_map[2] = { 0, 5 }; // 5 >= num_broadphase_layers
    bad1.num_object_layers = 2;
    bad1.object_to_broadphase = bad_map;
    CHECK(eng_jolt_world_create_ex(sys, 64, 64, 64, &bad1) == 0);

    eng_jolt_world_destroy(wb);
    printf("  layers + filters ok (mask disables collision, mapping preserved it)\n");
}

// --- 6. Validation: bad input is refused, invalid handles are no-ops ---------

static void test_validation(void)
{
    const uint64_t sys = eng_jolt_init();
    const uint64_t world = eng_jolt_world_create(sys, 64, 64, 64);
    CHECK(world != 0);

    static const float pos[3]  = { 0.0f, 5.0f, 0.0f };
    static const float half[3] = { 0.5f, 0.5f, 0.5f };
    static const float bad_half[3] = { -0.5f, 0.5f, 0.5f };

    // Bad shape dimensions / geometry.
    CHECK(eng_jolt_body_create_box(world, F32(bad_half), F32(pos), ENG_JOLT_MOTION_DYNAMIC, NULL) == 0);
    CHECK(eng_jolt_body_create_sphere(world, 0.0f, F32(pos), ENG_JOLT_MOTION_DYNAMIC, NULL) == 0);
    CHECK(eng_jolt_body_create_capsule(world, 0.0f, 0.3f, F32(pos), ENG_JOLT_MOTION_DYNAMIC, NULL) == 0);
    CHECK(eng_jolt_body_create_capsule(world, 0.5f, -0.3f, F32(pos), ENG_JOLT_MOTION_DYNAMIC, NULL) == 0);
    static const float hull3[9] = { 0.0f, 0.0f, 0.0f,  1.0f, 0.0f, 0.0f,  0.0f, 1.0f, 0.0f };
    CHECK(eng_jolt_body_create_convex_hull(world, F32(hull3), 3, F32(pos), ENG_JOLT_MOTION_DYNAMIC, NULL) == 0);
    static const float verts3[9] = { 0.0f, 0.0f, 0.0f,  1.0f, 0.0f, 0.0f,  0.0f, 1.0f, 0.0f };
    static const uint32_t oob[3] = { 0, 1, 7 }; // 7 >= 3 vertices
    CHECK(eng_jolt_body_create_trimesh(world, F32(verts3), 3, U32(oob), 1, F32(pos), ENG_JOLT_MOTION_STATIC, NULL) == 0);
    CHECK(eng_jolt_body_create_trimesh(world, F32(verts3), 2, U32(oob), 1, F32(pos), ENG_JOLT_MOTION_STATIC, NULL) == 0);

    // Bad motion type.
    CHECK(eng_jolt_body_create_box(world, F32(half), F32(pos), 7, NULL) == 0);

    // Bad mass/inertia params (R-PHY-3): mixed diagonal, inertia without mass.
    eng_jolt_body_params p;
    eng_jolt_body_params_init(&p);
    p.mass = 5.0f;
    p.inertia[0] = 1.0f; p.inertia[1] = -1.0f; p.inertia[2] = 1.0f;
    CHECK(eng_jolt_body_create_box(world, F32(half), F32(pos), ENG_JOLT_MOTION_DYNAMIC, &p) == 0);
    eng_jolt_body_params_init(&p);
    p.inertia[0] = p.inertia[1] = p.inertia[2] = 0.1f; // mass unset
    CHECK(eng_jolt_body_create_box(world, F32(half), F32(pos), ENG_JOLT_MOTION_DYNAMIC, &p) == 0);

    // Valid hull + trimesh do exist (the rejects above are about input,
    // not missing shapes).
    static const float cube[24] = {
        -0.5f, -0.5f, -0.5f,  0.5f, -0.5f, -0.5f,
         0.5f, -0.5f,  0.5f, -0.5f, -0.5f,  0.5f,
        -0.5f,  0.5f, -0.5f,  0.5f,  0.5f, -0.5f,
         0.5f,  0.5f,  0.5f, -0.5f,  0.5f,  0.5f };
    CHECK(eng_jolt_body_create_convex_hull(world, F32(cube), 8, F32(pos), ENG_JOLT_MOTION_DYNAMIC, NULL) != 0);
    static const float quad[12] = {
        -10.0f, 0.0f, -10.0f,  10.0f, 0.0f, -10.0f,
         10.0f, 0.0f,  10.0f, -10.0f, 0.0f,  10.0f };
    static const uint32_t tris[6] = { 0, 2, 1,  0, 3, 2 };
    static const float origin[3] = { 0.0f, 0.0f, 0.0f };
    CHECK(eng_jolt_body_create_trimesh(world, F32(quad), 4, U32(tris), 2, F32(origin),
                                       ENG_JOLT_MOTION_STATIC, NULL) != 0);

    // Invalid handles: safe no-ops / zero reads everywhere.
    float v3[3], q4[4], f = 1.0f;
    eng_jolt_body_get_position(0, 0, F32M(v3));
    CHECK(v3[0] == 0.0f && v3[1] == 0.0f && v3[2] == 0.0f);
    eng_jolt_body_get_rotation(999, 999, F32M(q4));
    CHECK(q4[0] == 0.0f && q4[3] == 0.0f);
    CHECK(eng_jolt_body_get_user_data(0, 0) == 0);
    CHECK(eng_jolt_body_get_friction(0, 0, &f) == 0);
    CHECK(eng_jolt_body_get_restitution(0, 0, &f) == 0);
    CHECK(eng_jolt_body_is_active(999, 999) == 0);
    CHECK(eng_jolt_world_step(0, DT) == -1);
    eng_jolt_body_apply_impulse(0, 0, F32(v3));
    eng_jolt_body_set_angular_velocity(0, 0, F32(v3));
    eng_jolt_world_set_gravity(0, F32(v3));

    // Destroyed worlds invalidate their handles.
    eng_jolt_world_destroy(world);
    CHECK(eng_jolt_world_step(world, DT) == -1);
    CHECK(eng_jolt_body_is_active(world, 1) == 0);
    CHECK(eng_jolt_body_create_box(world, F32(half), F32(pos), ENG_JOLT_MOTION_DYNAMIC, NULL) == 0);

    printf("  validation ok (bad shapes/params/motion refused, stale handles inert)\n");
}

int main(void)
{
    const uint64_t sys = eng_jolt_init();
    CHECK(sys == ENG_JOLT_SYSTEM_HANDLE);

    test_gravity_analytic();
    test_trimesh_rest_stable();
    test_determinism_hash();
    test_params_roundtrip();
    test_layers_filters();
    test_validation();

    eng_jolt_shutdown();
    printf("test_jolt_core ok\n");
    return 0;
}
