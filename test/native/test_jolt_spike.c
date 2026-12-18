// Jolt HelloWorld port through the eng_jolt_* C shim (M4-T2 spike,
// PLAN.md: "Spike binary simulates HelloWorld scenario via chosen shim").
// Plain C, no framework — a failed check aborts and ctest reports it.
//
// Scenario (Jolt's HelloWorld/HelloWorld.cpp, v5.7.0, through the shim):
//   * static floor: box half-extents (100, 1, 100) centered at y = -1, so
//     the top face sits at y = 0 (HelloWorld's floor),
//   * dynamic sphere: radius 0.5 at (0, 2, 0) with initial velocity
//     (0, -5, 0) (HelloWorld's bouncing ball),
//   * stepped at 1/60 until the sphere goes inactive — HelloWorld's loop
//     condition — bounded here by a step cap so a broken shim fails the
//     test instead of hanging it.
//
// Asserts: the sphere starts at y = 2, gravity moves it, it comes to rest
// on the floor top (center y ~= radius), it sleeps, and two identical runs
// agree bit-for-bit (the determinism seed for M4-T3's state-hash gate:
// same job system, same step order, no wall clock inside Jolt). Invalid
// handles (0) must be safe no-ops.
//
// Pure CPU: no Vulkan, no display — runs under every preset (dev/ci/asan),
// so the shim + Jolt also get exercised under ASan/UBSan.
#include "check.h"
#include "eng_jolt.h"

#include <stdio.h>

// Goose slice marshaling (eng_types.h): the shim's array parameters are
// { data, len } slices; these wrap the test's fixed arrays at the call.
#define F32(a)  ((EngF32Slice){ (a), (int64_t)sizeof(a) / sizeof((a)[0]) })
#define F32M(a) ((EngF32SliceMut){ (a), (int64_t)sizeof(a) / sizeof((a)[0]) })
#define U32(a)  ((EngU32ConstSlice){ (a), (int64_t)sizeof(a) / sizeof((a)[0]) })

#define HELLO_WORLD_MAX_STEPS 1000

// One HelloWorld run: returns the step count the sphere needed to sleep;
// *final_y gets its resting height. Fresh world per run (the determinism
// check runs the whole scenario twice).
static int run_hello_world(uint64_t system, float *final_y)
{
    const uint64_t world = eng_jolt_world_create(system, 1024, 1024, 1024);
    CHECK(world != 0);

    // Floor: half-extents (100, 1, 100) at y = -1 -> top face at y = 0.
    static const float half[3]       = { 100.0f, 1.0f, 100.0f };
    static const float floor_pos[3]  = { 0.0f, -1.0f, 0.0f };
    const uint64_t floor = eng_jolt_body_create_box(world, F32(half), F32(floor_pos),
                                                    ENG_JOLT_MOTION_STATIC, NULL);
    CHECK(floor != 0);

    // Sphere: radius 0.5 at (0, 2, 0), dynamic, user data = 42 (the
    // entity-id bridge — round-trip is asserted in M4-T3's core test, set
    // here so the creation path is exercised).
    static const float sphere_pos[3] = { 0.0f, 2.0f, 0.0f };
    eng_jolt_body_params sphere_params;
    eng_jolt_body_params_init(&sphere_params);
    sphere_params.user_data = 42;
    const uint64_t sphere = eng_jolt_body_create_sphere(world, 0.5f, F32(sphere_pos),
                                                        ENG_JOLT_MOTION_DYNAMIC,
                                                        &sphere_params);
    CHECK(sphere != 0);
    static const float vel[3] = { 0.0f, -5.0f, 0.0f };
    eng_jolt_body_set_linear_velocity(world, sphere, F32(vel));

    // HelloWorld's loop: step until the body sleeps.
    float pos[3];
    eng_jolt_body_get_position(world, sphere, F32M(pos));
    CHECK(pos[1] > 1.9f); // starts at y = 2, before the first step

    int steps = 0;
    int fell  = 0;
    while (eng_jolt_body_is_active(world, sphere)) {
        CHECK(++steps < HELLO_WORLD_MAX_STEPS); // sleep guard: fail, don't hang
        CHECK(eng_jolt_world_step(world, 1.0 / 60.0) == 0); // clean step
        eng_jolt_body_get_position(world, sphere, F32M(pos));
        if (pos[1] < 1.9f)
            fell = 1;
    }
    CHECK(fell);    // gravity actually moved it
    CHECK(steps > 1);
    *final_y = pos[1];

    // HelloWorld's teardown: remove + destroy both bodies, then the world.
    eng_jolt_body_remove(world, sphere);
    eng_jolt_body_destroy(world, sphere);
    eng_jolt_body_remove(world, floor);
    eng_jolt_body_destroy(world, floor);
    eng_jolt_world_destroy(world);
    return steps;
}

int main(void)
{
    const uint64_t system = eng_jolt_init();
    CHECK(system == ENG_JOLT_SYSTEM_HANDLE);
    CHECK(eng_jolt_init() == ENG_JOLT_SYSTEM_HANDLE); // idempotent

    // Run 1: the HelloWorld scenario.
    float y1 = 0.0f;
    const int steps1 = run_hello_world(system, &y1);
    // Resting sphere: floor top y = 0, radius 0.5 -> center at ~0.5
    // (band covers contact softness / solver penetration tolerance).
    CHECK(y1 > 0.4f && y1 < 0.6f);
    CHECK(steps1 > 0 && steps1 < 600);

    // Run 2: identical scenario, fresh world -> bit-identical result
    // (determinism seed for M4-T3's state-hash gate).
    float y2 = 0.0f;
    const int steps2 = run_hello_world(system, &y2);
    CHECK(y1 == y2);
    CHECK(steps1 == steps2);

    // Invalid handles are safe no-ops (0 = invalid everywhere).
    CHECK(eng_jolt_body_is_active(0, 0) == 0);
    eng_jolt_body_remove(0, 0);
    eng_jolt_body_destroy(0, 0);
    eng_jolt_world_destroy(0);
    CHECK(eng_jolt_world_create(0, 1024, 1024, 1024) == 0); // bad system

    eng_jolt_shutdown();
    eng_jolt_shutdown(); // idempotent

    // The T1 version gate lives on inside the spike.
    CHECK((eng_jolt_version() >> 32) == ENG_JOLT_REQUIRED_MAJOR);

    printf("test_jolt_spike ok (HelloWorld port: sphere rested at y=%.4f "
           "after %d steps, identical across two runs)\n", y1, steps1);
    return 0;
}
