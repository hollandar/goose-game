// M4-T9 shim gate (PLAN.md M4-T9 "physics debug draw" — the shim side,
// R-EDIT-9): the debug overlay's readout surface. The PLAN criteria this
// feeds: body shapes, contact points and constraint anchors rendered
// through the debug_lines pass — the geometry comes from these readouts:
//   - contact capture: a per-world ContactListener records the last
//     step's active manifolds (points, handles, the user-data entity-id
//     bridge, normal, penetration); the readout clears per step and on
//     world_reset; a no-contact world reads 0; refusals are safe;
//   - constraint readouts: live-handle enumeration (creation order, dead
//     slots skipped) + each constraint's world anchor (body1's COM
//     transform x its body1-local point — Jolt's own debug-draw pattern)
//     and hinge axis; the anchor rides the bodies (a moved body1 moves
//     the anchor with no step).
// Plus the struct layouts the Goose mirrors depend on (pinned with
// _Static_asserts — the header documents the offsets).
//
// Plain C, no framework — a failed check aborts and ctest reports it.
// Pure CPU: runs under every preset (dev/ci/asan).
#include "check.h"
#include "eng_jolt.h"

#include <math.h>
#include <stddef.h>
#include <stdio.h>

#define F32(a)  ((EngF32Slice){ (a), (int64_t)sizeof(a) / sizeof((a)[0]) })
#define F32M(a) ((EngF32SliceMut){ (a), (int64_t)sizeof(a) / sizeof((a)[0]) })

static int near(float a, float b, float tol)
{
    return fabsf(a - b) < tol;
}

// --- 0. the mirror layouts (the header pins the offsets; Goose structs
//        must stay byte-identical — a drift here is an FFI trap) -----------

_Static_assert(offsetof(eng_jolt_contact, body1) == 0, "contact.body1");
_Static_assert(offsetof(eng_jolt_contact, body2) == 8, "contact.body2");
_Static_assert(offsetof(eng_jolt_contact, user_data1) == 16, "contact.user_data1");
_Static_assert(offsetof(eng_jolt_contact, user_data2) == 24, "contact.user_data2");
_Static_assert(offsetof(eng_jolt_contact, normal) == 32, "contact.normal");
_Static_assert(offsetof(eng_jolt_contact, penetration_depth) == 44, "contact.penetration_depth");
_Static_assert(offsetof(eng_jolt_contact, points) == 48, "contact.points");
_Static_assert(offsetof(eng_jolt_contact, num_points) == 144, "contact.num_points");
_Static_assert(sizeof(eng_jolt_contact) >= 148, "contact size");

_Static_assert(offsetof(eng_jolt_constraint_anchor, body1) == 0, "anchor.body1");
_Static_assert(offsetof(eng_jolt_constraint_anchor, body2) == 8, "anchor.body2");
_Static_assert(offsetof(eng_jolt_constraint_anchor, anchor) == 16, "anchor.anchor");
_Static_assert(offsetof(eng_jolt_constraint_anchor, axis) == 28, "anchor.axis");
_Static_assert(offsetof(eng_jolt_constraint_anchor, hinge) == 40, "anchor.hinge");

// --- 1. contact capture ------------------------------------------------------

static void test_contact_capture(void)
{
    const uint64_t sys = eng_jolt_init();
    CHECK(sys == ENG_JOLT_SYSTEM_HANDLE);
    const uint64_t world = eng_jolt_world_create(sys, 256, 256, 256);
    CHECK(world != 0);

    // The fixture: a static floor box (top face at y = 0.5, user data 101)
    // and a dynamic ball (r 0.5, dropped from y = 3, user data 202).
    static const float fhalf[3] = { 5.0f, 0.5f, 5.0f };
    static const float fpos[3]  = { 0.0f, 0.0f, 0.0f };
    eng_jolt_body_params pf;
    eng_jolt_body_params_init(&pf);
    pf.user_data = 101;
    const uint64_t floor =
        eng_jolt_body_create_box(world, F32(fhalf), F32(fpos),
                                 ENG_JOLT_MOTION_STATIC, &pf);
    CHECK(floor != 0);

    static const float bpos[3] = { 0.0f, 3.0f, 0.0f };
    eng_jolt_body_params pb;
    eng_jolt_body_params_init(&pb);
    pb.user_data = 202;
    const uint64_t ball =
        eng_jolt_body_create_sphere(world, 0.5f, F32(bpos),
                                    ENG_JOLT_MOTION_DYNAMIC, &pb);
    CHECK(ball != 0);

    // Nothing has collided yet — the readout is empty before the first step.
    CHECK(eng_jolt_contact_count(world) == 0);
    eng_jolt_contact c;
    CHECK(eng_jolt_contact_get(world, 0, &c) == 0); // index beyond the count
    CHECK(c.num_points == 0 && c.body1 == 0 && c.body2 == 0); // zeroed refusal

    // Step until the ball reaches the floor (about 38 steps of free fall;
    // the loop breaks at first contact, far inside the sleep window).
    int found = 0;
    for (int step = 1; step <= 600 && !found; ++step) {
        CHECK(eng_jolt_world_step(world, 1.0 / 60.0) == 0);
        if (eng_jolt_contact_count(world) > 0)
            found = 1;
    }
    CHECK(found);

    CHECK(eng_jolt_contact_get(world, 0, &c) == 1);
    // Jolt sorts a pair by BodyID (body1's ID < body2's ID — the manifold
    // is swapped along with it, so the normal/points stay consistent);
    // the shim handle IS BodyID + 1, so handle order == BodyID order.
    // The user-data bridge round-trips per body (the entity-id link the
    // overlay draws).
    CHECK((c.body1 == floor && c.body2 == ball) ||
          (c.body1 == ball && c.body2 == floor));
    CHECK(c.body1 < c.body2);
    CHECK((c.body1 == floor && c.user_data1 == 101 && c.user_data2 == 202) ||
          (c.body1 == ball && c.user_data1 == 202 && c.user_data2 == 101));
    CHECK(c.num_points >= 1);
    CHECK(c.num_points <= ENG_JOLT_CONTACT_MAX_POINTS);

    // The normal is unit length and points from body1 toward body2 (the
    // direction that moves body 2 out of the collision — Jolt's
    // documented manifold semantics).
    const float nlen = sqrtf(c.normal[0] * c.normal[0] + c.normal[1] * c.normal[1] +
                             c.normal[2] * c.normal[2]);
    CHECK(near(nlen, 1.0f, 0.01f));
    float p1[3], p2[3];
    eng_jolt_body_get_position(world, c.body1, F32M(p1));
    eng_jolt_body_get_position(world, c.body2, F32M(p2));
    const float dx = p2[0] - p1[0], dy = p2[1] - p1[1], dz = p2[2] - p1[2];
    const float dlen = sqrtf(dx * dx + dy * dy + dz * dz);
    CHECK((c.normal[0] * dx + c.normal[1] * dy + c.normal[2] * dz) / dlen > 0.9f);

    // The points sit on the contact patch: at the floor's top face
    // (y ~ 0.5 — the ball's bottom and the floor's top coincide there)
    // near the fixture's axis.
    for (uint32_t i = 0; i < c.num_points; ++i) {
        CHECK(c.points[i][1] > 0.3f && c.points[i][1] < 0.8f);
        CHECK(fabsf(c.points[i][0]) < 1.0f);
        CHECK(fabsf(c.points[i][2]) < 1.0f);
    }

    // The manifold persists: the next step re-reports it (OnContactPersisted).
    CHECK(eng_jolt_world_step(world, 1.0 / 60.0) == 0);
    CHECK(eng_jolt_contact_count(world) >= 1);

    // Refusals: an out-of-range index and a bad world handle leave the
    // readout zeroed and report 0.
    CHECK(eng_jolt_contact_get(world, 999, &c) == 0);
    CHECK(c.num_points == 0 && c.body1 == 0);
    CHECK(eng_jolt_contact_count(999) == 0);
    CHECK(eng_jolt_contact_get(999, 0, &c) == 0);
    CHECK(c.num_points == 0);

    // world_reset clears the readout with everything else.
    eng_jolt_world_reset(world);
    CHECK(eng_jolt_contact_count(world) == 0);

    // A world that never collides reads 0 (the empty-world case).
    const uint64_t lone =
        eng_jolt_body_create_sphere(world, 0.5f, F32(bpos),
                                    ENG_JOLT_MOTION_DYNAMIC, NULL);
    CHECK(lone != 0);
    for (int step = 0; step < 60; ++step)
        CHECK(eng_jolt_world_step(world, 1.0 / 60.0) == 0); // 1 s of free fall
    CHECK(eng_jolt_contact_count(world) == 0);

    eng_jolt_world_destroy(world);
    printf("  contact capture ok (manifold, bridge, normal, persist, reset)\n");
}

// --- 2. constraint enumeration + anchor readout ------------------------------

static void test_constraint_readout(void)
{
    const uint64_t sys = eng_jolt_init();
    CHECK(sys == ENG_JOLT_SYSTEM_HANDLE);
    const uint64_t world = eng_jolt_world_create(sys, 256, 256, 256);
    CHECK(world != 0);

    // The T8 fixture pair: a static anchor box at (0, 2, 0) (half 0.5) and
    // two dynamic balls pinned to it — one by a point constraint at
    // (3, 4, 0), one by a hinge about +X at (-3, 4, 0).
    static const float ahalf[3] = { 0.5f, 0.5f, 0.5f };
    static const float apos[3]  = { 0.0f, 2.0f, 0.0f };
    const uint64_t anchor =
        eng_jolt_body_create_box(world, F32(ahalf), F32(apos),
                                 ENG_JOLT_MOTION_STATIC, NULL);
    CHECK(anchor != 0);

    static const float b1[3] = { 3.0f, 4.0f, 0.0f };
    const uint64_t ball1 =
        eng_jolt_body_create_sphere(world, 0.5f, F32(b1),
                                    ENG_JOLT_MOTION_DYNAMIC, NULL);
    CHECK(ball1 != 0);
    static const float b2[3] = { -3.0f, 4.0f, 0.0f };
    const uint64_t ball2 =
        eng_jolt_body_create_sphere(world, 0.5f, F32(b2),
                                    ENG_JOLT_MOTION_DYNAMIC, NULL);
    CHECK(ball2 != 0);

    static const float anch1[3] = { 3.0f, 4.0f, 0.0f };
    const uint64_t cp =
        eng_jolt_constraint_create_point(world, anchor, ball1, F32(anch1));
    CHECK(cp != 0);
    static const float anch2[3] = { -3.0f, 4.0f, 0.0f };
    static const float axis[3]  = { 1.0f, 0.0f, 0.0f };
    const uint64_t ch =
        eng_jolt_constraint_create_hinge(world, anchor, ball2, F32(anch2),
                                         F32(axis));
    CHECK(ch != 0);

    // Enumeration: creation order, live handles, index beyond the count
    // refuses (and the shim is the single source of truth — Goose keeps
    // no constraint registry).
    CHECK(eng_jolt_constraint_count(world) == 2);
    uint64_t h = 0;
    CHECK(eng_jolt_constraint_get_handle(world, 0, &h) == 1);
    const uint64_t h0 = h;
    CHECK(eng_jolt_constraint_get_handle(world, 1, &h) == 1);
    const uint64_t h1 = h;
    CHECK(h0 != h1);
    CHECK((h0 == cp && h1 == ch) || (h0 == ch && h1 == cp));
    CHECK(eng_jolt_constraint_get_handle(world, 2, &h) == 0); // beyond the count

    // The point anchor: body1's COM transform x its body1-local point —
    // at rest exactly the creation point (Jolt derives the local point
    // from it). hinge = 0, axis zero.
    eng_jolt_constraint_anchor a;
    CHECK(eng_jolt_constraint_get_anchor(world, cp, &a) == 1);
    CHECK(a.body1 == anchor);
    CHECK(a.body2 == ball1);
    CHECK(a.hinge == 0);
    CHECK(near(a.anchor[0], 3.0f, 0.01f));
    CHECK(near(a.anchor[1], 4.0f, 0.01f));
    CHECK(near(a.anchor[2], 0.0f, 0.01f));
    CHECK(a.axis[0] == 0.0f && a.axis[1] == 0.0f && a.axis[2] == 0.0f);

    // The hinge anchor: same readout, hinge = 1, and the world axis is
    // the local +X through body1's (identity) rotation.
    CHECK(eng_jolt_constraint_get_anchor(world, ch, &a) == 1);
    CHECK(a.body1 == anchor);
    CHECK(a.body2 == ball2);
    CHECK(a.hinge == 1);
    CHECK(near(a.anchor[0], -3.0f, 0.01f));
    CHECK(near(a.anchor[1], 4.0f, 0.01f));
    CHECK(fabsf(a.axis[0]) > 0.99f); // the axis line (sign = Jolt's choice)
    CHECK(fabsf(a.axis[1]) < 0.01f);
    CHECK(fabsf(a.axis[2]) < 0.01f);

    // The anchor rides the bodies: move body1 (the static box) +2 in x
    // and the readout follows with NO step — it is the live transform,
    // exactly what the debug overlay draws.
    static const float moved[3] = { 2.0f, 2.0f, 0.0f };
    static const float idq[4]   = { 0.0f, 0.0f, 0.0f, 1.0f };
    CHECK(eng_jolt_body_set_transform(world, anchor, F32(moved),
                                      F32(idq)) == 1);
    CHECK(eng_jolt_constraint_get_anchor(world, cp, &a) == 1);
    CHECK(near(a.anchor[0], 5.0f, 0.01f)); // 3 + 2: the anchor moved with the body
    CHECK(near(a.anchor[1], 4.0f, 0.01f));

    // Destroy one constraint: the count drops, only the survivor is
    // enumerated (dead slots are skipped, never enumerated).
    eng_jolt_constraint_destroy(world, cp);
    CHECK(eng_jolt_constraint_count(world) == 1);
    CHECK(eng_jolt_constraint_get_handle(world, 0, &h) == 1);
    CHECK(h == ch);
    CHECK(eng_jolt_constraint_get_handle(world, 1, &h) == 0);

    // Refusals: bad world / stale handle / null pointer — 0, readout zeroed.
    CHECK(eng_jolt_constraint_get_anchor(999, ch, &a) == 0);
    CHECK(a.hinge == 0 && a.anchor[0] == 0.0f && a.body1 == 0);
    CHECK(eng_jolt_constraint_get_anchor(world, 999, &a) == 0); // stale
    CHECK(a.body2 == 0);
    CHECK(eng_jolt_constraint_get_anchor(world, ch, NULL) == 0);
    CHECK(eng_jolt_constraint_get_handle(999, 0, &h) == 0);
    CHECK(eng_jolt_constraint_get_handle(world, 0, NULL) == 0);

    eng_jolt_world_destroy(world);
    printf("  constraint readout ok (enumerate, anchor rides bodies, axis)\n");
}

int main(void)
{
    const uint64_t sys = eng_jolt_init();
    CHECK(sys == ENG_JOLT_SYSTEM_HANDLE);

    test_contact_capture();
    test_constraint_readout();

    eng_jolt_shutdown();
    printf("test_jolt_debug ok\n");
    return 0;
}
