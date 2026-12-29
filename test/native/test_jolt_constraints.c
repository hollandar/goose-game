// M4-T8 shim gate (PLAN.md M4-T8 "constraints & joints" — the shim side,
// R-PHY-4): point-to-point and hinge constraints over the fixture pair
// (static anchor box + dynamic ball). The PLAN criteria:
//   - the constrained body remains attached under gravity + impulse
//     (distance probe < tolerance over 300 steps, a 2000 N·s kick mid-way);
//   - the hinge rotates about the expected axis (the angle readout grows,
//     the orbit keeps its radius and plane, the angular velocity keeps
//     only its hinge-axis component);
// plus the break force (the optional flag: a loaded constraint snaps,
// the handle goes stale, the body falls free — point AND hinge paths),
// the lifecycle (destroy/valid/count, world_reset clears, body_destroy
// cascades), the refusals and the static-static inert case.
//
// Plain C, no framework — a failed check aborts and ctest reports it.
// Pure CPU: runs under every preset (dev/ci/asan).
#include "check.h"
#include "eng_jolt.h"

#include <math.h>
#include <stdio.h>

#define F32(a)  ((EngF32Slice){ (a), (int64_t)sizeof(a) / sizeof((a)[0]) })
#define F32M(a) ((EngF32SliceMut){ (a), (int64_t)sizeof(a) / sizeof((a)[0]) })

static int near(float a, float b, float tol)
{
    return fabsf(a - b) < tol;
}

// The fixture pair: a static anchor box at (0, 2, 0) (half 0.5) and a
// dynamic ball (r 0.5, ~524 kg at Jolt's 1000 kg/m^3) at `ball_pos`.
// The anchor point the callers pass is wherever they want the joint.
static uint64_t world_create_pair(const float *ball_pos, uint64_t *out_anchor,
                                  uint64_t *out_ball)
{
    const uint64_t sys = eng_jolt_init();
    CHECK(sys == ENG_JOLT_SYSTEM_HANDLE);
    const uint64_t world = eng_jolt_world_create(sys, 256, 256, 256);
    CHECK(world != 0);

    static const float ahalf[3] = { 0.5f, 0.5f, 0.5f };
    static const float apos[3]  = { 0.0f, 2.0f, 0.0f };
    const uint64_t anchor =
        eng_jolt_body_create_box(world, F32(ahalf), F32(apos),
                                 ENG_JOLT_MOTION_STATIC, NULL);
    CHECK(anchor != 0);

    float bp[3] = { ball_pos[0], ball_pos[1], ball_pos[2] };
    const uint64_t ball =
        eng_jolt_body_create_sphere(world, 0.5f, F32(bp),
                                    ENG_JOLT_MOTION_DYNAMIC, NULL);
    CHECK(ball != 0);

    *out_anchor = anchor;
    *out_ball = ball;
    return world;
}

// --- 1. the point constraint holds under gravity + impulse ----------------------

static void test_point_hold(void)
{
    uint64_t anchor, ball;
    static const float bpos[3] = { 3.0f, 4.0f, 0.0f }; // clear of the box
    const uint64_t world = world_create_pair(bpos, &anchor, &ball);

    // The anchor point: the ball's center — the constraint pins it there
    // (body1's point at the same world location is fixed: body1 is static).
    static const float anch[3] = { 3.0f, 4.0f, 0.0f };
    const uint64_t c =
        eng_jolt_constraint_create_point(world, anchor, ball, F32(anch));
    CHECK(c != 0);
    CHECK(eng_jolt_constraint_is_valid(world, c) == 1);
    CHECK(eng_jolt_constraint_count(world) == 1);

    // 300 steps under gravity; the distance probe every 10. A 2000 N·s
    // kick (~3.8 m/s on a 524 kg ball) at step 150: the solver cancels
    // it before integration — the ball never leaves the anchor.
    float pos[3];
    for (int step = 1; step <= 300; ++step) {
        if (step == 150) {
            static const float kick[3] = { 2000.0f, 0.0f, 0.0f };
            eng_jolt_body_apply_impulse(world, ball, F32(kick));
        }
        CHECK(eng_jolt_world_step(world, 1.0 / 60.0) == 0);
        if (step % 10 == 0) {
            eng_jolt_body_get_position(world, ball, F32M(pos));
            const float dx = pos[0] - 3.0f, dy = pos[1] - 4.0f,
                        dz = pos[2] - 0.0f;
            const float dist = sqrtf(dx * dx + dy * dy + dz * dz);
            CHECK(dist < 0.1f); // the attachment holds
            CHECK(eng_jolt_constraint_count(world) == 1); // unbreakable by default
        }
    }

    eng_jolt_world_destroy(world);
    printf("  point constraint holds (300 steps, gravity + 2000 N-s kick)\n");
}

// --- 2. the hinge rotates about the expected axis --------------------------------

static void test_hinge_axis(void)
{
    uint64_t anchor, ball;
    // The ball 2 m from the hinge point (clear of the anchor box), the
    // hinge axis vertical: the orbit is horizontal, so gravity torques
    // the rotation not at all (its torque has no y component) — the
    // spin stays clean.
    static const float bpos[3] = { 2.0f, 2.0f, 0.0f };
    const uint64_t world = world_create_pair(bpos, &anchor, &ball);

    static const float anch[3] = { 0.0f, 2.0f, 0.0f }; // the box's center
    static const float axis[3] = { 0.0f, 1.0f, 0.0f };
    const uint64_t c =
        eng_jolt_constraint_create_hinge(world, anchor, ball, F32(anch), F32(axis));
    CHECK(c != 0);
    CHECK(near(eng_jolt_hinge_get_angle(world, c), 0.0f, 1e-3f)); // rest at creation

    // Spin about the hinge axis. The ball's center sits 2 m off the axis,
    // so a pure spin is INCONSISTENT with the pinned anchor point (the
    // material point on the axis would have to move): the orbital motion
    // needs the matching center velocity v = ω × (center − anchor) =
    // (0,3,0) × (2,0,0) = (0,0,−6). Set both and the ball is already on
    // the constraint manifold — it orbits cleanly instead of the solver
    // projecting the rotation away. An off-axis ω component would be
    // killed by the hinge (only the axis component survives).
    static const float spin[3]  = { 0.0f, 3.0f, 0.0f };
    static const float orbit[3] = { 0.0f, 0.0f, -6.0f };
    eng_jolt_body_set_angular_velocity(world, ball, F32(spin));
    eng_jolt_body_set_linear_velocity(world, ball, F32(orbit));

    for (int step = 1; step <= 60; ++step)
        CHECK(eng_jolt_world_step(world, 1.0 / 60.0) == 0);

    // The angle grew (it is rotating about the axis).
    const float angle = eng_jolt_hinge_get_angle(world, c);
    CHECK(fabsf(angle) > 0.5f);

    // The orbit: the radius from the hinge point is preserved and the
    // plane stays horizontal — a rotation about any other axis (or no
    // constraint at all: gravity would drop the ball) fails these.
    float pos[3];
    eng_jolt_body_get_position(world, ball, F32M(pos));
    const float dx = pos[0] - 0.0f, dy = pos[1] - 2.0f, dz = pos[2] - 0.0f;
    const float radius = sqrtf(dx * dx + dy * dy + dz * dz);
    CHECK(near(radius, 2.0f, 0.1f));
    CHECK(fabsf(dy) < 0.1f);
    CHECK(fabsf(pos[0] - 2.0f) + fabsf(pos[2]) > 0.5f); // moved along the circle

    // The angular velocity kept its hinge-axis component only (Jolt's
    // 0.05 default damping trims 3 rad/s to ~2.85 over the second).
    float w[3];
    eng_jolt_body_get_angular_velocity(world, ball, F32M(w));
    CHECK(fabsf(w[0]) < 0.2f && fabsf(w[2]) < 0.2f);
    CHECK(w[1] > 2.4f && w[1] < 3.2f);

    eng_jolt_world_destroy(world);
    printf("  hinge rotates about the axis (angle grows, orbit clean, w kept)\n");
}

// --- 3. the break force (the optional flag) --------------------------------------

static void test_break_force(void)
{
    // Point constraint: a loaded joint snaps on the first step, the body
    // falls free from here.
    {
        uint64_t anchor, ball;
        static const float bpos[3] = { 3.0f, 4.0f, 0.0f }; // falls clear of the box
        const uint64_t world = world_create_pair(bpos, &anchor, &ball);

        static const float anch[3] = { 3.0f, 4.0f, 0.0f };
        const uint64_t c =
            eng_jolt_constraint_create_point(world, anchor, ball, F32(anch));
        CHECK(c != 0);

        // 10 N break force: the ball's weight (~5134 N) snaps it on the
        // first step — the gravity impulse (~85.6 N·s) far exceeds
        // 10 N * 1/60 s. The handle goes stale (safe no-ops).
        eng_jolt_constraint_set_break_force(world, c, 10.0f);
        CHECK(eng_jolt_world_step(world, 1.0 / 60.0) == 0);
        CHECK(eng_jolt_constraint_count(world) == 0);
        CHECK(eng_jolt_constraint_is_valid(world, c) == 0);

        // The ball falls free (~4.9 m in the next second).
        float pos[3];
        eng_jolt_body_get_position(world, ball, F32M(pos));
        const float y0 = pos[1];
        for (int step = 0; step < 60; ++step)
            CHECK(eng_jolt_world_step(world, 1.0 / 60.0) == 0);
        eng_jolt_body_get_position(world, ball, F32M(pos));
        CHECK(pos[1] < y0 - 2.0f);

        // Break force on stale/invalid handles: no-ops.
        eng_jolt_constraint_set_break_force(world, c, 100.0f);
        eng_jolt_constraint_set_break_force(0, c, 100.0f);

        eng_jolt_world_destroy(world);
    }

    // Hinge constraint: the lambda downcast differs from the point's, so
    // the hinge break path gets its own check (fresh fixture, ball at rest
    // with its center on the hinge point: gravity loads the point part).
    {
        uint64_t anchor, ball;
        static const float bpos[3] = { 3.0f, 4.0f, 0.0f };
        const uint64_t world = world_create_pair(bpos, &anchor, &ball);

        static const float anch[3] = { 3.0f, 4.0f, 0.0f };
        static const float axis[3] = { 0.0f, 1.0f, 0.0f };
        const uint64_t h =
            eng_jolt_constraint_create_hinge(world, anchor, ball,
                                             F32(anch), F32(axis));
        CHECK(h != 0);
        eng_jolt_constraint_set_break_force(world, h, 1.0f);
        CHECK(eng_jolt_world_step(world, 1.0 / 60.0) == 0);
        CHECK(eng_jolt_constraint_count(world) == 0);
        CHECK(eng_jolt_constraint_is_valid(world, h) == 0);

        eng_jolt_world_destroy(world);
    }
    printf("  break force snaps loaded constraints (point + hinge), ball falls free\n");
}

// --- 4. lifecycle & refusals --------------------------------------------------------

static void test_lifecycle(void)
{
    const uint64_t sys = eng_jolt_init();
    CHECK(sys == ENG_JOLT_SYSTEM_HANDLE);
    const uint64_t world = eng_jolt_world_create(sys, 256, 256, 256);
    CHECK(world != 0);

    static const float half[3] = { 0.5f, 0.5f, 0.5f };
    static const float apos[3] = { 0.0f, 2.0f, 0.0f };

    // A second world with its own body: the foreign-handle refusal.
    const uint64_t world2 = eng_jolt_world_create(sys, 256, 256, 256);
    CHECK(world2 != 0);
    const uint64_t foreign =
        eng_jolt_body_create_box(world2, F32(half), F32(apos),
                                 ENG_JOLT_MOTION_STATIC, NULL);
    CHECK(foreign != 0);

    // Bodies of THIS world: a static anchor box + a dynamic ball.
    const uint64_t anchor =
        eng_jolt_body_create_box(world, F32(half), F32(apos),
                                 ENG_JOLT_MOTION_STATIC, NULL);
    CHECK(anchor != 0);
    float bp[3] = { 3.0f, 4.0f, 0.0f };
    const uint64_t ball =
        eng_jolt_body_create_sphere(world, 0.5f, F32(bp),
                                    ENG_JOLT_MOTION_DYNAMIC, NULL);
    CHECK(ball != 0);

    // Two constraints (one point, one hinge): count 2, both valid, distinct.
    static const float anch[3] = { 3.0f, 4.0f, 0.0f };
    static const float axis[3] = { 0.0f, 1.0f, 0.0f };
    const uint64_t c1 =
        eng_jolt_constraint_create_point(world, anchor, ball, F32(anch));
    const uint64_t c2 =
        eng_jolt_constraint_create_hinge(world, anchor, ball, F32(anch), F32(axis));
    CHECK(c1 != 0 && c2 != 0 && c1 != c2);
    CHECK(eng_jolt_constraint_count(world) == 2);

    // Angle readout: 0 for the point constraint, ~0 for the fresh hinge,
    // 0 for invalid/stale handles.
    CHECK(eng_jolt_hinge_get_angle(world, c1) == 0.0f);
    CHECK(near(eng_jolt_hinge_get_angle(world, c2), 0.0f, 1e-3f));
    CHECK(eng_jolt_hinge_get_angle(world, 0) == 0.0f);
    CHECK(eng_jolt_hinge_get_angle(world, 9999) == 0.0f);

    // Destroy: the handle goes stale (safe no-ops), the count drops. A
    // double destroy and destroy-on-invalid are no-ops.
    eng_jolt_constraint_destroy(world, c1);
    CHECK(eng_jolt_constraint_is_valid(world, c1) == 0);
    CHECK(eng_jolt_constraint_count(world) == 1);
    eng_jolt_constraint_destroy(world, c1);
    eng_jolt_constraint_destroy(world, 0);
    eng_jolt_constraint_destroy(0, c2);
    CHECK(eng_jolt_constraint_count(world) == 1); // c2 still live

    // world_reset drops every constraint (R-PHY-9) and every body.
    eng_jolt_world_reset(world);
    CHECK(eng_jolt_constraint_count(world) == 0);
    CHECK(eng_jolt_world_body_count(world) == 0);

    // Foreign-handle refusal, against the empty reset world. The reset
    // recreates the PhysicsSystem (R-PHY-9's bit-identical-world rule), so
    // the handle space restarts — a reset world IS a fresh world and a
    // foreign handle's value can coincide with a local one (the per-world
    // handle contract: a handle only means anything inside the world it is
    // passed to). The one state where a foreign handle is guaranteed
    // non-live is before any local body exists. Two distinct world2 bodies
    // clear the resolve + same-body gates and then die on the live_bodies
    // membership test — the refusal this check guards.
    const uint64_t f2 =
        eng_jolt_body_create_box(world2, F32(half), F32(apos),
                                 ENG_JOLT_MOTION_STATIC, NULL);
    CHECK(f2 != 0);
    CHECK(eng_jolt_constraint_create_point(world, foreign, f2, F32(anch)) == 0);
    CHECK(eng_jolt_constraint_count(world) == 0); // still refused

    // Fresh bodies after the reset (the old ones are gone).
    const uint64_t s1 =
        eng_jolt_body_create_box(world, F32(half), F32(apos),
                                 ENG_JOLT_MOTION_STATIC, NULL);
    CHECK(s1 != 0);
    float bp2[3] = { 3.0f, 4.0f, 0.0f };
    const uint64_t s2 =
        eng_jolt_body_create_sphere(world, 0.5f, F32(bp2),
                                    ENG_JOLT_MOTION_DYNAMIC, NULL);
    CHECK(s2 != 0);

    // Refusals: bad world, invalid/same bodies, short slices, zero/NaN
    // axis. (The foreign-handle refusal is above, against the empty reset
    // world — see the handle-restart note there.)
    CHECK(eng_jolt_constraint_create_point(0, s1, s2, F32(anch)) == 0);
    CHECK(eng_jolt_constraint_create_point(world, 0, s2, F32(anch)) == 0);
    CHECK(eng_jolt_constraint_create_point(world, s1, 0, F32(anch)) == 0);
    CHECK(eng_jolt_constraint_create_point(world, s2, s2, F32(anch)) == 0);
    static const float short_a[2] = { 0.0f, 0.0f };
    CHECK(eng_jolt_constraint_create_point(world, s1, s2,
                                           F32(short_a)) == 0);
    static const float zero_axis[3] = { 0.0f, 0.0f, 0.0f };
    static const float nan_axis[3] = { NAN, 0.0f, 0.0f };
    CHECK(eng_jolt_constraint_create_hinge(world, s1, s2, F32(anch),
                                           F32(zero_axis)) == 0);
    CHECK(eng_jolt_constraint_create_hinge(world, s1, s2, F32(anch),
                                           F32(nan_axis)) == 0);
    CHECK(eng_jolt_constraint_create_hinge(world, s1, s2, F32(short_a),
                                           F32(axis)) == 0);
    CHECK(eng_jolt_constraint_create_hinge(world, s2, s2, F32(anch),
                                           F32(axis)) == 0);
    CHECK(eng_jolt_constraint_count(world) == 0); // all refused

    // body_destroy cascades: the constraint on a destroyed body dies with
    // it (a constraint holds a raw Body* — never let one dangle), the
    // other body survives, and stepping stays clean (no dangling solve).
    const uint64_t c3 =
        eng_jolt_constraint_create_point(world, s1, s2, F32(anch));
    CHECK(c3 != 0);
    eng_jolt_body_remove(world, s1); // Jolt's teardown order: remove first
    eng_jolt_body_destroy(world, s1);
    CHECK(eng_jolt_constraint_is_valid(world, c3) == 0);
    CHECK(eng_jolt_constraint_count(world) == 0);
    CHECK(eng_jolt_body_is_valid(world, s2) == 1); // the other body lives
    CHECK(eng_jolt_world_step(world, 1.0 / 60.0) == 0); // no dangling solve

    // Static-static: legal but inert (Jolt's IsActive needs a dynamic
    // body) — the constraint is created and steps cleanly.
    const uint64_t s3 =
        eng_jolt_body_create_box(world, F32(half), F32(apos),
                                 ENG_JOLT_MOTION_STATIC, NULL);
    CHECK(s3 != 0);
    const uint64_t s4 =
        eng_jolt_body_create_box(world, F32(half), F32(apos),
                                 ENG_JOLT_MOTION_STATIC, NULL);
    CHECK(s4 != 0);
    const uint64_t c4 =
        eng_jolt_constraint_create_point(world, s3, s4, F32(anch));
    CHECK(c4 != 0);
    CHECK(eng_jolt_constraint_count(world) == 1);
    CHECK(eng_jolt_world_step(world, 1.0 / 60.0) == 0); // inert, no crash

    eng_jolt_world_destroy(world);
    eng_jolt_world_destroy(world2);
    printf("  lifecycle ok (destroy/reset/cascade, refusals, static-static)\n");
}

int main(void)
{
    const uint64_t sys = eng_jolt_init();
    CHECK(sys == ENG_JOLT_SYSTEM_HANDLE);

    test_point_hold();
    test_hinge_axis();
    test_break_force();
    test_lifecycle();

    eng_jolt_shutdown();
    printf("test_jolt_constraints ok\n");
    return 0;
}
