// Audio backend spike (M9-T1, PLAN.md: "A native spike creates/destroys
// the backend, renders a deterministic impulse through HRTF and stereo
// fallback paths, reports occlusion/reflection/reverb results for a
// fixture scene, and loads a version-matched bake").
//
// One binary, two suites (the shim always compiles — GLFW/eng_vk
// pattern):
//   * phonon suite — eng_audio_backend() == PHONON (tools/fetch_audio.py
//     has run): the full M9-T1 scenario against the real backend,
//   * fallback suite — otherwise: the explicit degradation R-AUDIO-13
//     requires (every create fails with ENG_AUDIO_STATUS_NO_BACKEND,
//     renders report the same status, no crashes).
//
// Fixture scene: a floor quad (y = 0) + a two-sided wall at z = -2.5
// between the listener (origin, identity basis — camera.goose's yaw-0
// axes) and the source at (0, 1.5, -5). Raycast occlusion is binary in
// phonon (direct_simulator.cpp: 0.0 occluded / 1.0 clear), so the
// occlusion assertions are exact, not tolerance-based.
//
// Determinism (R-AUDIO-15): propagation readouts are asserted for exact
// values where phonon guarantees them (binary occlusion) and for
// orderings where physics does (L/R energy, attenuation monotonicity).
// Render determinism is proven across fresh effect instances (bit-identical
// impulses) — never by hashing samples across processes (phonon picks its
// SIMD level per CPU; ADR-13 keeps audio out of the golden path anyway).
//
// Pure CPU + headless: no device, no display — runs under every preset
// (dev/ci/asan); the ASan job fetches phonon, so the shim-around-phonon
// promise of ADR-14 is exercised there too.
#include "check.h"
#include "eng_audio.h"

#include <math.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>

// Layout pin (M9-T4 c2): eng_audio_sim_params is mirrored by Goose
// structs (audio.goose's EngAudioSimParamsRaw / SimParams) — the mirror
// must be layout-identical: nine plain values, f32s first, no padding
// anywhere (the eng_jolt_character_params contract, pinned here).
_Static_assert(sizeof(eng_audio_sim_params) == 36,
               "eng_audio_sim_params must stay 36 bytes");
_Static_assert(offsetof(eng_audio_sim_params, max_duration) == 0, "offset 0");
_Static_assert(offsetof(eng_audio_sim_params, irradiance_min_distance) == 4,
               "offset 4");
_Static_assert(offsetof(eng_audio_sim_params, max_order) == 8, "offset 8");
_Static_assert(offsetof(eng_audio_sim_params, max_num_sources) == 12,
               "offset 12");
_Static_assert(offsetof(eng_audio_sim_params, max_num_rays) == 16,
               "offset 16");
_Static_assert(offsetof(eng_audio_sim_params, num_diffuse_samples) == 20,
               "offset 20");
_Static_assert(offsetof(eng_audio_sim_params, max_num_occlusion_samples) == 24,
               "offset 24");
_Static_assert(offsetof(eng_audio_sim_params, ray_batch_size) == 28,
               "offset 28");
_Static_assert(offsetof(eng_audio_sim_params, num_bounces) == 32,
               "offset 32");

// Layout pin (M9-T5 c3): the bake-params structs are mirrored by Goose
// structs when the bake commands land (M9-T5 c4) — same padding-free
// contract as eng_audio_sim_params (f32s first, then i32s, no padding).
_Static_assert(sizeof(eng_audio_reflections_bake_params) == 64,
               "reflections bake params must stay 64 bytes");
_Static_assert(offsetof(eng_audio_reflections_bake_params,
                        simulated_duration) == 0, "offset 0");
_Static_assert(offsetof(eng_audio_reflections_bake_params,
                        saved_duration) == 4, "offset 4");
_Static_assert(offsetof(eng_audio_reflections_bake_params,
                        irradiance_min_distance) == 8, "offset 8");
_Static_assert(offsetof(eng_audio_reflections_bake_params, endpoint) == 12,
               "offset 12");
_Static_assert(offsetof(eng_audio_reflections_bake_params, order) == 28,
               "offset 28");
_Static_assert(offsetof(eng_audio_reflections_bake_params, num_rays) == 32,
               "offset 32");
_Static_assert(offsetof(eng_audio_reflections_bake_params,
                        num_diffuse_samples) == 36, "offset 36");
_Static_assert(offsetof(eng_audio_reflections_bake_params, num_bounces) == 40,
               "offset 40");
_Static_assert(offsetof(eng_audio_reflections_bake_params,
                        ray_batch_size) == 44, "offset 44");
_Static_assert(offsetof(eng_audio_reflections_bake_params,
                        bake_batch_size) == 48, "offset 48");
_Static_assert(offsetof(eng_audio_reflections_bake_params,
                        num_threads) == 52, "offset 52");
_Static_assert(offsetof(eng_audio_reflections_bake_params, variation) == 56,
               "offset 56");
_Static_assert(offsetof(eng_audio_reflections_bake_params, bake_flags) == 60,
               "offset 60");

_Static_assert(sizeof(eng_audio_path_bake_params) == 24,
               "path bake params must stay 24 bytes");
_Static_assert(offsetof(eng_audio_path_bake_params, radius) == 0,
               "offset 0");
_Static_assert(offsetof(eng_audio_path_bake_params, threshold) == 4,
               "offset 4");
_Static_assert(offsetof(eng_audio_path_bake_params, vis_range) == 8,
               "offset 8");
_Static_assert(offsetof(eng_audio_path_bake_params, path_range) == 12,
               "offset 12");
_Static_assert(offsetof(eng_audio_path_bake_params, num_samples) == 16,
               "offset 16");
_Static_assert(offsetof(eng_audio_path_bake_params, num_threads) == 20,
               "offset 20");

// The pinned Steam Audio version (fetch_audio.py + ADR-14/15): the test
// is the pin gate — bumping the fetch without bumping this fails here.
#define EXPECTED_PHONON_VERSION ((4u << 16) | (8u << 8) | 1u)

#define SAMPLE_RATE 48000
#define FRAME_SIZE  1024

// --- 0. the mirror layouts (the header pins the offsets; audio.goose's
//        EngAudioDirectRaw/EngAudioReflectionRaw must stay byte-identical
//        — a drift here is an FFI trap, the test_jolt_debug pattern) -----

_Static_assert(offsetof(EngAudioDirectOutputs, occlusion) == 0,
               "direct.occlusion");
_Static_assert(offsetof(EngAudioDirectOutputs, distance_attenuation) == 4,
               "direct.distance_attenuation");
_Static_assert(offsetof(EngAudioDirectOutputs, air_absorption) == 8,
               "direct.air_absorption");
_Static_assert(offsetof(EngAudioDirectOutputs, directivity) == 20,
               "direct.directivity");
_Static_assert(sizeof(EngAudioDirectOutputs) == 24,
               "sizeof(EngAudioDirectOutputs)");

_Static_assert(offsetof(EngAudioReflectionOutputs, valid) == 0,
               "reflections.valid");
_Static_assert(offsetof(EngAudioReflectionOutputs, num_channels) == 4,
               "reflections.num_channels");
_Static_assert(offsetof(EngAudioReflectionOutputs, ir_size) == 8,
               "reflections.ir_size");
_Static_assert(sizeof(EngAudioReflectionOutputs) == 12,
               "sizeof(EngAudioReflectionOutputs)");

// Mean-square energy of one plane of `num_samples` floats.
static double plane_energy(const float* plane, int64_t num_samples)
{
    double sum = 0.0;
    for (int64_t i = 0; i < num_samples; i++)
        sum += (double)plane[i] * (double)plane[i];
    return sum / (double)num_samples;
}

// One impulse: sample 0 = 1.0, the rest zero.
static void make_impulse(float* buf, int64_t num_samples)
{
    memset(buf, 0, (size_t)num_samples * sizeof(float));
    buf[0] = 1.0f;
}

// --- Fixture scene -------------------------------------------------------------------

// Floor: y = 0, x/z in [-10, 10]. Two triangles, CCW seen from above
// (+y) — phonon's winding convention.
static const float kFloorVerts[12] = {
    -10.0f, 0.0f, -10.0f,
     10.0f, 0.0f, -10.0f,
     10.0f, 0.0f,  10.0f,
    -10.0f, 0.0f,  10.0f,
};
static const int32_t kFloorTris[6] = { 0, 1, 2,  0, 2, 3 };

// Wall: x in [-3, 3], y in [0, 3], z = -2.5 — between listener and
// source. FOUR triangles (front + back): phonon's occlusion raycast is
// face-culling-agnostic for a two-sided sheet only if both windings are
// present; this keeps the fixture convention-independent.
static const float kWallVerts[12] = {
    -3.0f, 0.0f, -2.5f,
     3.0f, 0.0f, -2.5f,
     3.0f, 3.0f, -2.5f,
    -3.0f, 3.0f, -2.5f,
};
static const int32_t kWallTris[12] = {
    0, 1, 2,  0, 2, 3,   // front (+z, toward the listener)
    2, 1, 0,  3, 2, 0,   // back (-z)
};

// One material: drywall-ish absorption, mid scattering, lowish
// transmission. Layout: absorption[3], scattering, transmission[3].
static const float kMat[7] = {
    0.05f, 0.03f, 0.02f,   // absorption (500 Hz / 1 kHz / 2 kHz)
    0.5f,                  // scattering
    0.30f, 0.20f, 0.10f,   // transmission
};

// Listener at the origin, identity basis (yaw-0 camera axes); source in
// front at -z (phonon + engine share forward = -z, camera.goose).
static const float kListenerRight[3] = { 1, 0, 0 };
static const float kListenerUp[3]    = { 0, 1, 0 };
static const float kListenerAhead[3] = { 0, 0, -1 };
static const float kListenerPos[3]   = { 0, 1.5f, 0 };
static const float kSourceBlocked[3] = { 0, 1.5f, -5 };   // behind the wall
static const float kSourceClear[3]   = { 0, 1.5f, 5 };    // behind listener
static const float kSourceNear[3]    = { 2, 1.5f, 0 };    // 2 m, clear line
static const float kSourceFar[3]     = { 8, 1.5f, 0 };    // 8 m, clear line

// --- phonon suite ---------------------------------------------------------------------

static void run_phonon_suite(void)
{
    printf("[phonon] Steam Audio %u.%u.%u\n",
           (unsigned int)(eng_audio_version() >> 16),
           (unsigned int)((eng_audio_version() >> 8) & 0xFF),
           (unsigned int)(eng_audio_version() & 0xFF));
    CHECK(eng_audio_version() == EXPECTED_PHONON_VERSION);

    // --- lifecycle: create/destroy the backend --------------------------------
    const uint64_t ctx = eng_audio_init(SAMPLE_RATE, FRAME_SIZE);
    CHECK(ctx != 0);
    CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_OK);

    // Invalid handles are safe no-ops (the eng_jolt_* rule).
    CHECK(eng_audio_scene_create(0) == 0);
    CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_HANDLE);
    eng_audio_scene_commit(0);
    eng_audio_sim_commit(0);
    eng_audio_shutdown(0);  // no-op

    // --- fixture scene ----------------------------------------------------------
    const uint64_t scene = eng_audio_scene_create(ctx);
    CHECK(scene != 0);

    // Floor + wall in one mesh (two materials would be nicer; one
    // material keeps the fixture minimal — R-AUDIO-5's material
    // plumbing is exercised by the arrays themselves).
    float verts[24];
    int32_t tris[18];
    memcpy(verts, kFloorVerts, sizeof(kFloorVerts));
    memcpy(verts + 12, kWallVerts, sizeof(kWallVerts));
    memcpy(tris, kFloorTris, sizeof(kFloorTris));
    // Wall triangles index vertices 4..7.
    tris[6] = 4; tris[7] = 5; tris[8] = 6;
    tris[9] = 4; tris[10] = 6; tris[11] = 7;
    tris[12] = 6; tris[13] = 5; tris[14] = 4;
    tris[15] = 7; tris[16] = 6; tris[17] = 4;
    int32_t mat_ids[6];  // one material index per triangle
    for (int i = 0; i < 6; i++)
        mat_ids[i] = 0;
    const uint64_t mesh = eng_audio_mesh_add(scene,
                                             (EngF32Slice){ verts, 24 },
                                             (EngI32Slice){ tris, 18 },
                                             (EngF32Slice){ kMat, 7 },
                                             (EngI32Slice){ mat_ids, 6 });
    CHECK(mesh != 0);
    eng_audio_scene_commit(scene);

    // --- simulator + source -------------------------------------------------------
    const uint64_t sim = eng_audio_sim_create(ctx, scene, 1);
    CHECK(sim != 0);
    const uint64_t src = eng_audio_source_create(sim);
    CHECK(src != 0);
    eng_audio_sim_set_listener(sim, (EngF32Slice){ kListenerRight, 3 },
                               (EngF32Slice){ kListenerUp, 3 },
                               (EngF32Slice){ kListenerAhead, 3 },
                               (EngF32Slice){ kListenerPos, 3 });

    // Occlusion WITH the wall in the path: raycast occlusion is binary
    // (phonon direct_simulator.cpp) — expect exactly 0.0 (fully
    // occluded; 1 = clear per phonon's convention).
    eng_audio_source_set(sim, src, (EngF32Slice){ kSourceBlocked, 3 });
    eng_audio_sim_commit(sim);
    eng_audio_sim_run_direct(sim);
    EngAudioDirectOutputs blocked;
    eng_audio_source_get_direct(sim, src, &blocked);
    CHECK(blocked.occlusion == 0.0f);
    CHECK(blocked.distance_attenuation > 0.0f);
    CHECK(blocked.distance_attenuation <= 1.0f);

    // Occlusion WITHOUT geometry in the path: exactly 1.0 (clear).
    eng_audio_source_set(sim, src, (EngF32Slice){ kSourceClear, 3 });
    eng_audio_sim_commit(sim);
    eng_audio_sim_run_direct(sim);
    EngAudioDirectOutputs clear;
    eng_audio_source_get_direct(sim, src, &clear);
    CHECK(clear.occlusion == 1.0f);

    // Distance attenuation is monotonic in distance (DEFAULT model:
    // inverse distance, no attenuation within 1 m — exact values are
    // phonon-internal; the ordering is the contract).
    eng_audio_source_set(sim, src, (EngF32Slice){ kSourceNear, 3 });
    eng_audio_sim_commit(sim);
    eng_audio_sim_run_direct(sim);
    EngAudioDirectOutputs near_out;
    eng_audio_source_get_direct(sim, src, &near_out);
    eng_audio_source_set(sim, src, (EngF32Slice){ kSourceFar, 3 });
    eng_audio_sim_commit(sim);
    eng_audio_sim_run_direct(sim);
    EngAudioDirectOutputs far_out;
    eng_audio_source_get_direct(sim, src, &far_out);
    CHECK(near_out.distance_attenuation > far_out.distance_attenuation);
    printf("[phonon] occlusion: wall=%.3f clear=%.3f | attenuation: "
           "2m=%.3f 8m=%.3f\n",
           blocked.occlusion, clear.occlusion,
           near_out.distance_attenuation, far_out.distance_attenuation);

    // --- reflections + reverb -------------------------------------------------------
    // Source back behind the wall for the reflection run (the fixture's
    // interesting case: reflections through/around the occluder).
    eng_audio_source_set(sim, src, (EngF32Slice){ kSourceBlocked, 3 });
    eng_audio_sim_commit(sim);
    eng_audio_sim_run_reflections(sim);
    EngAudioReflectionOutputs refl;
    eng_audio_source_get_reflections(sim, src, &refl);
    CHECK(refl.valid == 1);
    CHECK(refl.num_channels == 4);  // order 1 -> (1+1)^2

    // Reverb render: the simulation IR convolved with an impulse = the
    // IR itself (order-1 Ambisonics, 4 planes). Geometry exists, so the
    // early window carries energy.
    const uint64_t rev = eng_audio_reverb_create(ctx, SAMPLE_RATE,
                                                 FRAME_SIZE, 2.0f, 1);
    CHECK(rev != 0);
    float impulse[FRAME_SIZE];
    make_impulse(impulse, FRAME_SIZE);
    float amb[4 * FRAME_SIZE];
    memset(amb, 0, sizeof(amb));
    CHECK(eng_audio_reverb_render(rev, sim, src,
                                  (EngF32Slice){ impulse, FRAME_SIZE },
                                  (EngF32SliceMut){ amb, 4 * FRAME_SIZE })
          == ENG_AUDIO_STATUS_OK);
    double amb_energy = 0.0;
    for (int c = 0; c < 4; c++)
        amb_energy += plane_energy(amb + (int64_t)c * FRAME_SIZE, FRAME_SIZE);
    CHECK(amb_energy > 0.0);

    // Decode Ambisonics -> stereo (binaural through the HRTF): finite,
    // non-zero.
    float stereo[2 * FRAME_SIZE];
    memset(stereo, 0, sizeof(stereo));
    CHECK(eng_audio_reverb_decode(rev,
                                  (EngF32Slice){ amb, 4 * FRAME_SIZE },
                                  (EngF32SliceMut){ stereo, 2 * FRAME_SIZE })
          == ENG_AUDIO_STATUS_OK);
    double rev_lr = plane_energy(stereo, FRAME_SIZE)
                    + plane_energy(stereo + FRAME_SIZE, FRAME_SIZE);
    CHECK(isfinite(rev_lr));
    printf("[phonon] reflections: IR valid (4ch x %d) | reverb amb RMS=%.6f "
           "-> stereo RMS=%.6f\n",
           refl.ir_size, sqrt(amb_energy / 4.0), sqrt(rev_lr / 2.0));

    // --- decode rotation (M9-T5 c2, R-AUDIO-8/9) --------------------------------
    // The world-fixed decode: the listener's basis rotates the decoded
    // stereo. Fixtures: the real order-1 reverb amb above, plus a W-only
    // (omnidirectional) order-1 signal and synthetic higher-order ones.
    {
        // 90-degree yaw about up: identity right (1,0,0) -> (0,0,-1),
        // ahead (0,0,-1) -> (-1,0,0) (right x up = -ahead, the identity
        // basis's convention).
        static const float kYaw90[9] = {
            0.0f, 0.0f, -1.0f,   // right
            0.0f, 1.0f,  0.0f,   // up
            -1.0f, 0.0f,  0.0f,  // ahead
        };
        float stereo_id[2 * FRAME_SIZE], stereo_rot[2 * FRAME_SIZE];

        // The sensitivity fixture is a synthetic DIRECTIONAL order-1
        // field (first-order channels carry deterministic energy; the
        // real reverb amb above is W-dominated — a diffuse field barely
        // moves under rotation). Any first-order energy is directional:
        // rotating the listener MUST change the binaural decode.
        float dir_amb[4 * FRAME_SIZE];
        memset(dir_amb, 0, sizeof(dir_amb));
        for (int32_t c = 1; c < 4; c++) {
            for (int64_t i = 0; i < FRAME_SIZE; i++)
                dir_amb[c * FRAME_SIZE + i] =
                    (float)((c * 31 + i * 17) % 100) / 100.0f - 0.5f;
        }

        // Fresh instance per decode: the decode effect carries
        // convolution state, so every compared decode runs with clean
        // single-Apply semantics (the established cross-instance
        // reproducibility pattern).
        const uint64_t rev_id = eng_audio_reverb_create(ctx, SAMPLE_RATE,
                                                        FRAME_SIZE, 2.0f, 1);
        const uint64_t rev_rot = eng_audio_reverb_create(ctx, SAMPLE_RATE,
                                                         FRAME_SIZE, 2.0f, 1);
        CHECK(rev_id != 0 && rev_rot != 0);
        CHECK(eng_audio_reverb_decode(rev_id,
                                      (EngF32Slice){ dir_amb, 4 * FRAME_SIZE },
                                      (EngF32SliceMut){ stereo_id,
                                                        2 * FRAME_SIZE })
              == ENG_AUDIO_STATUS_OK);
        CHECK(eng_audio_reverb_decode_ex(rev_rot,
                                         (EngF32Slice){ dir_amb,
                                                        4 * FRAME_SIZE },
                                         (EngF32SliceMut){ stereo_rot,
                                                           2 * FRAME_SIZE },
                                         (EngF32Slice){ kYaw90, 9 })
              == ENG_AUDIO_STATUS_OK);
        // The orientation is APPLIED: the rotated decode differs from
        // the identity decode (the fixture's field is directional — a
        // real reverb render, not a synthetic W-only one).
        double rot_diff = 0.0;
        for (int64_t i = 0; i < 2 * FRAME_SIZE; i++) {
            double d = fabs((double)stereo_rot[i] - (double)stereo_id[i]);
            if (d > rot_diff)
                rot_diff = d;
        }
        CHECK(rot_diff > 1e-4);

        // Cross-instance reproducibility (R-AUDIO-15's pattern: the
        // decode effect carries convolution state, so bit-identity is
        // proven across FRESH instances — same params, same input,
        // same orientation).
        const uint64_t rev2 = eng_audio_reverb_create(ctx, SAMPLE_RATE,
                                                      FRAME_SIZE, 2.0f, 1);
        CHECK(rev2 != 0);
        float stereo_rot2[2 * FRAME_SIZE];
        CHECK(eng_audio_reverb_decode_ex(rev2,
                                         (EngF32Slice){ dir_amb,
                                                        4 * FRAME_SIZE },
                                         (EngF32SliceMut){ stereo_rot2,
                                                           2 * FRAME_SIZE },
                                         (EngF32Slice){ kYaw90, 9 })
              == ENG_AUDIO_STATUS_OK);
        CHECK(memcmp(stereo_rot, stereo_rot2, sizeof(stereo_rot)) == 0);
        eng_audio_reverb_destroy(rev2);

        // W-only (omnidirectional) order-1 field: the L/R balance is
        // rotation-invariant (a pure-W field has no direction to
        // rotate). Tolerance band — the binaural HRTF is not perfectly
        // symmetric.
        float w_amb[4 * FRAME_SIZE];
        memset(w_amb, 0, sizeof(w_amb));
        for (int64_t i = 0; i < FRAME_SIZE; i++)
            w_amb[i] = (float)i / (float)FRAME_SIZE;  // deterministic ramp
        float w_id[2 * FRAME_SIZE], w_rot[2 * FRAME_SIZE];
        const uint64_t rev_w_id = eng_audio_reverb_create(ctx, SAMPLE_RATE,
                                                          FRAME_SIZE, 2.0f, 1);
        const uint64_t rev_w_rot = eng_audio_reverb_create(ctx, SAMPLE_RATE,
                                                           FRAME_SIZE, 2.0f, 1);
        CHECK(rev_w_id != 0 && rev_w_rot != 0);
        CHECK(eng_audio_reverb_decode(rev_w_id,
                                      (EngF32Slice){ w_amb, 4 * FRAME_SIZE },
                                      (EngF32SliceMut){ w_id,
                                                        2 * FRAME_SIZE })
              == ENG_AUDIO_STATUS_OK);
        CHECK(eng_audio_reverb_decode_ex(rev_w_rot,
                                         (EngF32Slice){ w_amb,
                                                        4 * FRAME_SIZE },
                                         (EngF32SliceMut){ w_rot,
                                                           2 * FRAME_SIZE },
                                         (EngF32Slice){ kYaw90, 9 })
              == ENG_AUDIO_STATUS_OK);
        for (int k = 0; k < 2; k++) {
            const float* buf = (k == 0) ? w_id : w_rot;
            double el = plane_energy(buf, FRAME_SIZE);
            double er = plane_energy(buf + FRAME_SIZE, FRAME_SIZE);
            CHECK(el > 0.0 && er > 0.0);
            double imbalance = fabs(el - er) / (el + er);
            CHECK(imbalance < 0.15);  // omnidirectional: L ~ R
        }

        // Higher orders through the raised ceiling: order 2 (9 planes)
        // and order 3 (16 planes) decode synthetic fields. (The old
        // 8-channel cap refused order 2 — M9-T5 c2 raised it to the
        // binaural-decode ceiling.) Order 4 is REFUSED: phonon 4.8.1's
        // decode effect crashes at order 4 (infinite recursion -> stack
        // overflow, verified; the reflection/render path is fine there),
        // so the shim refuses the buffer instead of crashing into it.
        const uint64_t rev_o2 = eng_audio_reverb_create(ctx, SAMPLE_RATE,
                                                        FRAME_SIZE, 2.0f, 2);
        const uint64_t rev_o3 = eng_audio_reverb_create(ctx, SAMPLE_RATE,
                                                        FRAME_SIZE, 2.0f, 3);
        const uint64_t rev_o4 = eng_audio_reverb_create(ctx, SAMPLE_RATE,
                                                        FRAME_SIZE, 2.0f, 4);
        CHECK(rev_o2 != 0 && rev_o3 != 0 && rev_o4 != 0);
        float amb9[9 * FRAME_SIZE], amb16[16 * FRAME_SIZE];
        float amb25[25 * FRAME_SIZE];
        float st9[2 * FRAME_SIZE], st16[2 * FRAME_SIZE], st25[2 * FRAME_SIZE];
        for (int i = 0; i < 9 * FRAME_SIZE; i++)
            amb9[i] = (float)((i * 37) % 100) / 100.0f - 0.5f;
        for (int i = 0; i < 16 * FRAME_SIZE; i++)
            amb16[i] = (float)((i * 41) % 100) / 100.0f - 0.5f;
        for (int i = 0; i < 25 * FRAME_SIZE; i++)
            amb25[i] = (float)((i * 53) % 100) / 100.0f - 0.5f;
        CHECK(eng_audio_reverb_decode_ex(rev_o2,
                                         (EngF32Slice){ amb9, 9 * FRAME_SIZE },
                                         (EngF32SliceMut){ st9,
                                                           2 * FRAME_SIZE },
                                         (EngF32Slice){ kYaw90, 9 })
              == ENG_AUDIO_STATUS_OK);
        CHECK(eng_audio_reverb_decode_ex(rev_o3,
                                         (EngF32Slice){ amb16,
                                                        16 * FRAME_SIZE },
                                         (EngF32SliceMut){ st16,
                                                           2 * FRAME_SIZE },
                                         (EngF32Slice){ kYaw90, 9 })
              == ENG_AUDIO_STATUS_OK);
        CHECK(eng_audio_reverb_decode_ex(rev_o4,
                                         (EngF32Slice){ amb25,
                                                        25 * FRAME_SIZE },
                                         (EngF32SliceMut){ st25,
                                                           2 * FRAME_SIZE },
                                         (EngF32Slice){ kYaw90, 9 })
              == ENG_AUDIO_STATUS_INVALID_ARG);
        double e9 = plane_energy(st9, FRAME_SIZE)
                    + plane_energy(st9 + FRAME_SIZE, FRAME_SIZE);
        double e16 = plane_energy(st16, FRAME_SIZE)
                     + plane_energy(st16 + FRAME_SIZE, FRAME_SIZE);
        CHECK(isfinite(e9) && e9 > 0.0);
        CHECK(isfinite(e16) && e16 > 0.0);
        // The channel count must still match the handle: 9 planes into
        // the order-1 reverb is a mismatch, refused.
        CHECK(eng_audio_reverb_decode_ex(rev,
                                         (EngF32Slice){ amb9, 9 * FRAME_SIZE },
                                         (EngF32SliceMut){ st9,
                                                           2 * FRAME_SIZE },
                                         (EngF32Slice){ kYaw90, 9 })
              == ENG_AUDIO_STATUS_INVALID_ARG);
        // Orientation validation: wrong length / NULL data refused.
        float short_orient[8] = { 0 };
        CHECK(eng_audio_reverb_decode_ex(rev,
                                         (EngF32Slice){ amb, 4 * FRAME_SIZE },
                                         (EngF32SliceMut){ stereo_id,
                                                           2 * FRAME_SIZE },
                                         (EngF32Slice){ short_orient, 8 })
              == ENG_AUDIO_STATUS_INVALID_ARG);
        CHECK(eng_audio_reverb_decode_ex(rev,
                                         (EngF32Slice){ amb, 4 * FRAME_SIZE },
                                         (EngF32SliceMut){ stereo_id,
                                                           2 * FRAME_SIZE },
                                         (EngF32Slice){ NULL, 0 })
              == ENG_AUDIO_STATUS_INVALID_ARG);
        eng_audio_reverb_destroy(rev_id);
        eng_audio_reverb_destroy(rev_rot);
        eng_audio_reverb_destroy(rev_w_id);
        eng_audio_reverb_destroy(rev_w_rot);
        eng_audio_reverb_destroy(rev_o2);
        eng_audio_reverb_destroy(rev_o3);
        eng_audio_reverb_destroy(rev_o4);
        printf("[phonon] decode rotation: orientation applied (rotated != "
               "identity), cross-instance bit-identical, W-only L~R under "
               "rotation, order 2/3 decode + order 4 refused (phonon "
               "order-4 decode bug)\n");
    }

    // --- frame-size guards (M9-T5 c2, phonon 4.8.1 overrun classes) ------------
    // Three shapes refuse instead of corrupting memory (verified with
    // ASan canary probes during c2's bring-up): (1) creation below the
    // engine's 1024-sample frame — phonon's convolution reflection
    // SEGVs at <= 512 (and under); (2) render applied with numSamples <
    // the frame — phonon over-reads the input; (3) decode applied with
    // numSamples < the frame — phonon writes frameSize + numSamples
    // floats into the output, smashing whatever follows the buffer.
    CHECK(eng_audio_reverb_create(ctx, SAMPLE_RATE, FRAME_SIZE / 2, 2.0f,
                                  1) == 0);
    CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_ARG);
    CHECK(eng_audio_reverb_create(ctx, SAMPLE_RATE, FRAME_SIZE - 1, 2.0f,
                                  1) == 0);
    CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_ARG);
    float short_in[FRAME_SIZE / 2], short_amb[4 * (FRAME_SIZE / 2)];
    float short_st[2 * (FRAME_SIZE / 2)];
    memset(short_in, 0, sizeof(short_in));
    memset(short_amb, 0, sizeof(short_amb));
    memset(short_st, 0, sizeof(short_st));
    CHECK(eng_audio_reverb_render(rev, sim, src,
                                  (EngF32Slice){ short_in, FRAME_SIZE / 2 },
                                  (EngF32SliceMut){ short_amb,
                                                    4 * (FRAME_SIZE / 2) })
          == ENG_AUDIO_STATUS_INVALID_ARG);
    CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_ARG);
    CHECK(eng_audio_reverb_decode(rev,
                                  (EngF32Slice){ short_amb,
                                                 4 * (FRAME_SIZE / 2) },
                                  (EngF32SliceMut){ short_st,
                                                    2 * (FRAME_SIZE / 2) })
          == ENG_AUDIO_STATUS_INVALID_ARG);
    CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_ARG);
    static const float kIdent9[9] = { 1.0f,  0.0f,  0.0f,   // right
                                      0.0f,  1.0f,  0.0f,   // up
                                      0.0f,  0.0f, -1.0f };  // ahead
    CHECK(eng_audio_reverb_decode_ex(rev,
                                     (EngF32Slice){ short_amb,
                                                    4 * (FRAME_SIZE / 2) },
                                     (EngF32SliceMut){ short_st,
                                                       2 * (FRAME_SIZE / 2) },
                                     (EngF32Slice){ kIdent9, 9 })
          == ENG_AUDIO_STATUS_INVALID_ARG);
    CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_ARG);
    printf("[phonon] frame guards: create <1024 refused, render/decode "
           "short blocks refused (phonon overrun classes)\n");

    eng_audio_reverb_destroy(rev);

    // --- deterministic impulse renders: HRTF + stereo ------------------------------
    // Source to the LEFT (-x): direction listener->source = (-1, 0, 0).
    // Both paths must put more energy in the left plane.
    static const float kLeftDir[3] = { -1.0f, 0.0f, 0.0f };

    // Fresh bundle per render: the effect carries convolution state, so
    // bit-identity is proven across instances (same binary, same input,
    // same params — R-AUDIO-15's reproducibility for gameplay readouts).
    const uint64_t fx_a = eng_audio_effects_create(ctx, SAMPLE_RATE,
                                                   FRAME_SIZE);
    const uint64_t fx_b = eng_audio_effects_create(ctx, SAMPLE_RATE,
                                                   FRAME_SIZE);
    CHECK(fx_a != 0 && fx_b != 0);

    float hr_a[2 * FRAME_SIZE], hr_b[2 * FRAME_SIZE];
    memset(hr_a, 0, sizeof(hr_a));
    memset(hr_b, 0, sizeof(hr_b));
    CHECK(eng_audio_render_binaural(fx_a, (EngF32Slice){ kLeftDir, 3 }, 1.0f,
                                    (EngF32Slice){ impulse, FRAME_SIZE },
                                    (EngF32SliceMut){ hr_a, 2 * FRAME_SIZE })
          == ENG_AUDIO_STATUS_OK);
    CHECK(eng_audio_render_binaural(fx_b, (EngF32Slice){ kLeftDir, 3 }, 1.0f,
                                    (EngF32Slice){ impulse, FRAME_SIZE },
                                    (EngF32SliceMut){ hr_b, 2 * FRAME_SIZE })
          == ENG_AUDIO_STATUS_OK);
    // Bit-identical across fresh instances.
    CHECK(memcmp(hr_a, hr_b, sizeof(hr_a)) == 0);
    double e_l = plane_energy(hr_a, FRAME_SIZE);
    double e_r = plane_energy(hr_a + FRAME_SIZE, FRAME_SIZE);
    CHECK(e_l > e_r);  // left-ear dominance (HRTF ILD)
    printf("[phonon] binaural (left source): L=%.6f R=%.6f (L>R), "
           "double-render bit-identical\n", e_l, e_r);

    float st_a[2 * FRAME_SIZE], st_b[2 * FRAME_SIZE];
    memset(st_a, 0, sizeof(st_a));
    memset(st_b, 0, sizeof(st_b));
    CHECK(eng_audio_render_stereo(fx_a, (EngF32Slice){ kLeftDir, 3 }, 1.0f,
                                  (EngF32Slice){ impulse, FRAME_SIZE },
                                  (EngF32SliceMut){ st_a, 2 * FRAME_SIZE })
          == ENG_AUDIO_STATUS_OK);
    CHECK(eng_audio_render_stereo(fx_b, (EngF32Slice){ kLeftDir, 3 }, 1.0f,
                                  (EngF32Slice){ impulse, FRAME_SIZE },
                                  (EngF32SliceMut){ st_b, 2 * FRAME_SIZE })
          == ENG_AUDIO_STATUS_OK);
    CHECK(memcmp(st_a, st_b, sizeof(st_a)) == 0);
    double s_l = plane_energy(st_a, FRAME_SIZE);
    double s_r = plane_energy(st_a + FRAME_SIZE, FRAME_SIZE);
    CHECK(s_l > s_r);  // stereo pan: left louder
    printf("[phonon] stereo (left source): L=%.6f R=%.6f (L>R), "
           "double-render bit-identical\n", s_l, s_r);

    // Direct-effect gain mapping, end to end: occlusion 0 = fully
    // occluded -> silence; 1 = clear -> unity pass-through. (This is
    // also the executable record of phonon's occlusion convention.)
    //
    // phonon's GainEffect is stateful: the FIRST apply on an instance
    // scales exactly by the gain; later applies interpolate from the
    // previous gain over kNumInterpolationFrames (4) frames (click
    // smoothing — gain_effect.cpp). So each case gets a fresh direct
    // effect (fx_a's and fx_b's were untouched by the panning/binaural
    // renders above) and asserts on that exact first frame.
    static const float kAir[3] = { 1.0f, 1.0f, 1.0f };
    float dir_out[FRAME_SIZE];
    memset(dir_out, 0xAA, sizeof(dir_out));  // poison: must be overwritten
    CHECK(eng_audio_render_direct(fx_a, 1.0f, (EngF32Slice){ kAir, 3 },
                                  1.0f, 0.0f, ENG_AUDIO_DIRECT_APPLY_OCCLUSION,
                                  (EngF32Slice){ impulse, FRAME_SIZE },
                                  (EngF32SliceMut){ dir_out, FRAME_SIZE })
          == ENG_AUDIO_STATUS_OK);
    CHECK(plane_energy(dir_out, FRAME_SIZE) == 0.0);  // fully occluded
    memset(dir_out, 0, sizeof(dir_out));
    CHECK(eng_audio_render_direct(fx_b, 1.0f, (EngF32Slice){ kAir, 3 },
                                  1.0f, 1.0f, ENG_AUDIO_DIRECT_APPLY_OCCLUSION,
                                  (EngF32Slice){ impulse, FRAME_SIZE },
                                  (EngF32SliceMut){ dir_out, FRAME_SIZE })
          == ENG_AUDIO_STATUS_OK);
    CHECK(dir_out[0] == 1.0f);  // clear: unity pass-through (first frame)

    eng_audio_effects_destroy(fx_a);
    eng_audio_effects_destroy(fx_b);

    // --- versioned bake: save -> load -> version gate ------------------------------
    const uint64_t batch = eng_audio_probe_batch_create(ctx);
    CHECK(batch != 0);
    const float p1[3] = { 0, 1.5f, 0 };
    const float p2[3] = { 3, 1.5f, 0 };
    const float p3[3] = { -3, 1.5f, 0 };
    eng_audio_probe_batch_add_probe(batch, (EngF32Slice){ p1, 3 }, 0.5f);
    eng_audio_probe_batch_add_probe(batch, (EngF32Slice){ p2, 3 }, 0.5f);
    eng_audio_probe_batch_add_probe(batch, (EngF32Slice){ p3, 3 }, 0.5f);
    eng_audio_probe_batch_commit(batch);
    CHECK(eng_audio_probe_batch_num_probes(batch) == 3);

    uint8_t blob[65536];
    const uint64_t blob_len = eng_audio_bake_save(
        batch, (EngU8Slice){ blob, (int64_t)sizeof(blob) });
    CHECK(blob_len > sizeof(EngAudioBakeHeader));
    EngAudioBakeHeader header;
    memcpy(&header, blob, sizeof(header));
    CHECK(header.magic == ENG_AUDIO_BAKE_MAGIC);
    CHECK(header.format_version == ENG_AUDIO_BAKE_VERSION);
    CHECK(header.phonon_version == (uint32_t)EXPECTED_PHONON_VERSION);
    CHECK(header.has_hash_block == 1);  // v2: the block is always present
    CHECK(header.payload_size == blob_len - sizeof(EngAudioBakeHeader));

    // Version-matched load: round-trips the probes.
    const uint64_t batch2 = eng_audio_bake_load(
        ctx, (EngU8ConstSlice){ blob, (int64_t)blob_len });
    CHECK(batch2 != 0);
    CHECK(eng_audio_probe_batch_num_probes(batch2) == 3);
    // Baked data attaches to the simulator without crashing (the layer
    // wiring is M9-T5's; the handle path is proven here).
    eng_audio_sim_add_baked(sim, batch2);

    // M9-T5 c5: the runtime combination (R-AUDIO-7) — the loaded batch
    // attached above, then the simulator RUNS. This is the exact shape
    // that segfaulted inside iplSimulatorRunReflections until bake_load
    // grew its post-load iplProbeBatchCommit (phonon 4.8.1: a loaded
    // batch carries an unfinalized internal state — characterized by
    // the c5 design probe; a freshly built batch never needs it because
    // the caller's own probe_add/commit sequence finalizes it).
    eng_audio_sim_run_reflections(sim);
    EngAudioReflectionOutputs baked_refl;
    eng_audio_source_get_reflections(sim, src, &baked_refl);
    CHECK(baked_refl.valid);
    CHECK(baked_refl.num_channels == 4);
    CHECK(baked_refl.ir_size > 0);
    // The dynamic direct path is pure raycasting: the baked field never
    // touches it — the occlusion goldens hold EXACTLY with the batch
    // attached (R-AUDIO-7's "combine baked results with dynamic
    // occlusion").
    eng_audio_source_set(sim, src, (EngF32Slice){ kSourceBlocked, 3 });
    eng_audio_sim_commit(sim);
    eng_audio_sim_run_direct(sim);
    EngAudioDirectOutputs baked_blocked;
    eng_audio_source_get_direct(sim, src, &baked_blocked);
    CHECK(baked_blocked.occlusion == 0.0f);
    eng_audio_source_set(sim, src, (EngF32Slice){ kSourceClear, 3 });
    eng_audio_sim_commit(sim);
    eng_audio_sim_run_direct(sim);
    EngAudioDirectOutputs baked_clear;
    eng_audio_source_get_direct(sim, src, &baked_clear);
    CHECK(baked_clear.occlusion == 1.0f);
    // The render path still consumes the sim's IR with the batch
    // attached (one render per run: each run_reflections produces one
    // consumable generation).
    const uint64_t rev_baked = eng_audio_reverb_create(ctx, SAMPLE_RATE,
                                                       FRAME_SIZE, 2.0f, 1);
    CHECK(rev_baked != 0);
    float baked_amb[4 * FRAME_SIZE];
    memset(baked_amb, 0, sizeof(baked_amb));
    CHECK(eng_audio_reverb_render(rev_baked, sim, src,
                                  (EngF32Slice){ impulse, FRAME_SIZE },
                                  (EngF32SliceMut){ baked_amb,
                                                    4 * FRAME_SIZE })
          == ENG_AUDIO_STATUS_OK);
    CHECK(plane_energy(baked_amb, 4 * FRAME_SIZE) > 0.0);
    eng_audio_reverb_destroy(rev_baked);

    // Version gate: a foreign container revision or a different phonon
    // is rejected with VERSION_MISMATCH, never misread.
    uint8_t bad[65536];
    memcpy(bad, blob, (size_t)blob_len);
    EngAudioBakeHeader* bh = (EngAudioBakeHeader*)(void*)bad;
    bh->format_version = ENG_AUDIO_BAKE_VERSION + 1;
    CHECK(eng_audio_bake_load(ctx, (EngU8ConstSlice){ bad,
                                                      (int64_t)blob_len })
          == 0);
    CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_VERSION_MISMATCH);
    bh->format_version = ENG_AUDIO_BAKE_VERSION;
    bh->phonon_version = EXPECTED_PHONON_VERSION - 1;
    CHECK(eng_audio_bake_load(ctx, (EngU8ConstSlice){ bad,
                                                      (int64_t)blob_len })
          == 0);
    CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_VERSION_MISMATCH);
    bh->phonon_version = (uint32_t)EXPECTED_PHONON_VERSION;
    bh->magic = 0xDEADBEEFu;
    CHECK(eng_audio_bake_load(ctx, (EngU8ConstSlice){ bad,
                                                      (int64_t)blob_len })
          == 0);
    CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_ARG);

    // Truncated container: rejected, not read past the end.
    CHECK(eng_audio_bake_load(ctx, (EngU8ConstSlice){ blob, 8 }) == 0);
    CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_ARG);

    const uint64_t invalid_sizes[] = {
        0, header.payload_size + 1, (uint64_t)INT64_MAX,
        UINT64_MAX - sizeof(EngAudioBakeHeader) + 1, UINT64_MAX
    };
    for (size_t i = 0; i < sizeof(invalid_sizes) / sizeof(invalid_sizes[0]); i++) {
        EngAudioBakeHeader malformed = header;
        malformed.payload_size = invalid_sizes[i];
        memcpy(bad, &malformed, sizeof(malformed));
        CHECK(eng_audio_bake_load(ctx, (EngU8ConstSlice){ bad,
                                                          (int64_t)blob_len })
              == 0);
        CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_ARG);
    }

    printf("[phonon] bake: %llu bytes saved, %llu probes round-tripped, "
           "version gate rejects foreign format/phonon/magic\n",
           (unsigned long long)blob_len,
           (unsigned long long)eng_audio_probe_batch_num_probes(batch2));

    // --- bake orchestration (M9-T5 c3): probe generation, both bakers,
    // progress + cancel, container v2's hash block -----------------------
    {
        // Generation: uniform-floor grid over an AABB inside the fixture
        // scene. Deterministic for a fixed scene + params (the probe
        // count is the engine-visible surface; phonon's grid placement
        // is exact — proven headlessly during M9-T5 c3's design probe).
        const float gmin[3] = { -8.0f, 0.0f, -8.0f };
        const float gmax[3] = { 8.0f, 4.0f, 8.0f };
        const EngF32Slice gmin_s = { gmin, 3 };
        const EngF32Slice gmax_s = { gmax, 3 };
        const uint64_t gbatch = eng_audio_probe_batch_create(ctx);
        CHECK(gbatch != 0);
        const uint64_t generated = eng_audio_probe_batch_generate(
            gbatch, scene, gmin_s, gmax_s, 4.0f, 1.5f);
        CHECK(generated > 0);
        CHECK(eng_audio_probe_batch_num_probes(gbatch) == generated);
        const uint64_t gbatch2 = eng_audio_probe_batch_create(ctx);
        CHECK(gbatch2 != 0);
        CHECK(eng_audio_probe_batch_generate(gbatch2, scene, gmin_s, gmax_s,
                                             4.0f, 1.5f) == generated);
        // Refusals (refuse, never clamp): inverted axis, zero spacing,
        // negative height, short slice, bad handle.
        CHECK(eng_audio_probe_batch_generate(gbatch, scene, gmax_s, gmin_s,
                                             4.0f, 1.5f) == 0);
        CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_ARG);
        CHECK(eng_audio_probe_batch_generate(gbatch, scene, gmin_s, gmax_s,
                                             0.0f, 1.5f) == 0);
        CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_ARG);
        CHECK(eng_audio_probe_batch_generate(gbatch, scene, gmin_s, gmax_s,
                                             4.0f, -1.0f) == 0);
        CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_ARG);
        const float gshort[2] = { 0.0f, 0.0f };
        CHECK(eng_audio_probe_batch_generate(gbatch, scene,
                                             (EngF32Slice){ gshort, 2 },
                                             gmax_s, 4.0f, 1.5f) == 0);
        CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_ARG);
        CHECK(eng_audio_probe_batch_generate(0, scene, gmin_s, gmax_s,
                                             4.0f, 1.5f) == 0);
        CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_HANDLE);
        // height 0 is the contract's floor (probes on the floor plane);
        // generation appends, so gbatch2 grows by one grid.
        CHECK(eng_audio_probe_batch_generate(gbatch2, scene, gmin_s, gmax_s,
                                             4.0f, 0.0f) > 0);

        // Progress before any bake: 0.
        CHECK(eng_audio_bake_progress(gbatch) == 0.0f);

        // Reflections bake: small budget (the init defaults' field values
        // are pinned in main(); the bake itself stays cheap — the spike
        // runs under every preset).
        eng_audio_reflections_bake_params bp;
        eng_audio_reflections_bake_params_init(&bp);
        bp.simulated_duration = 0.5f;
        bp.saved_duration = 0.25f;
        bp.num_rays = 16;
        bp.num_diffuse_samples = 0;
        bp.num_bounces = 1;
        bp.bake_batch_size = 2;
        CHECK(eng_audio_bake_reflections(gbatch, scene, &bp)
              == ENG_AUDIO_STATUS_OK);
        CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_OK);
        CHECK(eng_audio_bake_progress(gbatch) == 1.0f);
        // Refusals: every range in the header's list (the shim verifies
        // the layer's size after phonon's void bake — a silent no-data
        // bake surfaces as INIT_FAILED).
        bp.order = 5;
        CHECK(eng_audio_bake_reflections(gbatch, scene, &bp)
              != ENG_AUDIO_STATUS_OK);
        CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_ARG);
        bp.order = 1;
        bp.num_rays = 0;
        CHECK(eng_audio_bake_reflections(gbatch, scene, &bp)
              != ENG_AUDIO_STATUS_OK);
        CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_ARG);
        bp.num_rays = 16;
        bp.variation = ENG_AUDIO_BAKE_VARIATION_DYNAMIC;
        CHECK(eng_audio_bake_reflections(gbatch, scene, &bp)
              != ENG_AUDIO_STATUS_OK);
        CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_ARG);
        bp.variation = ENG_AUDIO_BAKE_VARIATION_REVERB;
        bp.bake_flags = 0;
        CHECK(eng_audio_bake_reflections(gbatch, scene, &bp)
              != ENG_AUDIO_STATUS_OK);
        CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_ARG);
        bp.bake_flags = ENG_AUDIO_BAKE_FLAGS_CONVOLUTION;
        bp.saved_duration = 1.0f;  // > simulated (0.5)
        CHECK(eng_audio_bake_reflections(gbatch, scene, &bp)
              != ENG_AUDIO_STATUS_OK);
        CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_ARG);
        bp.saved_duration = 0.25f;
        bp.irradiance_min_distance = -1.0f;
        CHECK(eng_audio_bake_reflections(gbatch, scene, &bp)
              != ENG_AUDIO_STATUS_OK);
        CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_ARG);
        bp.irradiance_min_distance = 1.0f;
        // STATICSOURCE without an endpoint sphere: refused (the layer
        // needs the fixed endpoint to mean anything).
        bp.variation = ENG_AUDIO_BAKE_VARIATION_STATICSOURCE;
        CHECK(eng_audio_bake_reflections(gbatch, scene, &bp)
              != ENG_AUDIO_STATUS_OK);
        CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_ARG);
        bp.variation = ENG_AUDIO_BAKE_VARIATION_REVERB;
        CHECK(eng_audio_bake_reflections(0, scene, &bp)
              != ENG_AUDIO_STATUS_OK);
        CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_HANDLE);

        // Pathing bake (DYNAMIC probe pairs; the variation is fixed).
        eng_audio_path_bake_params pp;
        eng_audio_path_bake_params_init(&pp);
        CHECK(eng_audio_bake_pathing(gbatch, scene, &pp)
              == ENG_AUDIO_STATUS_OK);
        CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_OK);
        CHECK(eng_audio_bake_progress(gbatch) == 1.0f);
        pp.radius = 0.0f;
        CHECK(eng_audio_bake_pathing(gbatch, scene, &pp)
              != ENG_AUDIO_STATUS_OK);
        CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_ARG);
        pp.radius = 0.5f;
        pp.threshold = 1.5f;
        CHECK(eng_audio_bake_pathing(gbatch, scene, &pp)
              != ENG_AUDIO_STATUS_OK);
        CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_ARG);
        pp.threshold = 0.5f;
        pp.num_samples = 0;
        CHECK(eng_audio_bake_pathing(gbatch, scene, &pp)
              != ENG_AUDIO_STATUS_OK);
        CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_ARG);
        pp.num_samples = 2;
        CHECK(eng_audio_bake_pathing(0, scene, &pp)
              != ENG_AUDIO_STATUS_OK);
        CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_HANDLE);

        // Idle cancel: a benign no-op; a bad handle: INVALID_HANDLE.
        CHECK(eng_audio_bake_cancel(ctx) == ENG_AUDIO_STATUS_OK);
        CHECK(eng_audio_bake_cancel(0) != ENG_AUDIO_STATUS_OK);
        CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_HANDLE);

        // Container v2: the hash block round-trips (the stale-detection
        // payload c4's bake commands consume).
        eng_audio_probe_batch_commit(gbatch);
        uint8_t hblob[65536];
        const uint64_t hlen = eng_audio_bake_save_ex(
            gbatch, 0x0123456789abcdefULL, 0xfedcba9876543210ULL,
            0x7777777777777777ULL,
            (EngU8Slice){ hblob, (int64_t)sizeof(hblob) });
        CHECK(hlen > sizeof(EngAudioBakeHeader)
                    + ENG_AUDIO_BAKE_HASH_BLOCK_SIZE);
        EngAudioBakeHeader hheader;
        memcpy(&hheader, hblob, sizeof(hheader));
        CHECK(hheader.magic == ENG_AUDIO_BAKE_MAGIC);
        CHECK(hheader.format_version == ENG_AUDIO_BAKE_VERSION);
        CHECK(hheader.has_hash_block == 1);
        CHECK(hheader.payload_size
              == hlen - sizeof(EngAudioBakeHeader));
        const uint64_t hbatch = eng_audio_bake_load(
            ctx, (EngU8ConstSlice){ hblob, (int64_t)hlen });
        CHECK(hbatch != 0);
        uint64_t hs = 99, hm = 99, ht = 99;
        eng_audio_bake_get_hashes(hbatch, &hs, &hm, &ht);
        CHECK(hs == 0x0123456789abcdefULL);
        CHECK(hm == 0xfedcba9876543210ULL);
        CHECK(ht == 0x7777777777777777ULL);
        // The baked layers survive the round-trip (sizes proven during
        // the design probe; the handle path rides on the section above).
        CHECK(eng_audio_probe_batch_num_probes(hbatch)
              == eng_audio_probe_batch_num_probes(gbatch));
        // The zero-hash convenience: not-provided sentinels round-trip
        // as zeros, and a created (never-loaded) batch reads zeros too.
        const uint64_t zlen = eng_audio_bake_save(
            gbatch, (EngU8Slice){ hblob, (int64_t)sizeof(hblob) });
        CHECK(zlen > 0);
        const uint64_t zbatch = eng_audio_bake_load(
            ctx, (EngU8ConstSlice){ hblob, (int64_t)zlen });
        CHECK(zbatch != 0);
        hs = 99; hm = 99; ht = 99;
        eng_audio_bake_get_hashes(zbatch, &hs, &hm, &ht);
        CHECK(hs == 0 && hm == 0 && ht == 0);
        hs = 99; hm = 99; ht = 99;
        eng_audio_bake_get_hashes(gbatch, &hs, &hm, &ht);
        CHECK(hs == 0 && hm == 0 && ht == 0);
        // v2 gate battery: a v1-shaped blob (format 1, no block) is
        // VERSION_MISMATCH — the gate forces the re-bake, by design; a
        // v2 header without the block is corrupt; a block-only
        // payload_size is corrupt too.
        uint8_t v1[65536];
        memcpy(v1, hblob, (size_t)hlen);
        EngAudioBakeHeader* vh = (EngAudioBakeHeader*)(void*)v1;
        vh->format_version = 1;
        vh->has_hash_block = 0;
        CHECK(eng_audio_bake_load(ctx, (EngU8ConstSlice){ v1,
                                                           (int64_t)hlen })
              == 0);
        CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_VERSION_MISMATCH);
        vh->format_version = ENG_AUDIO_BAKE_VERSION;
        vh->has_hash_block = 0;
        CHECK(eng_audio_bake_load(ctx, (EngU8ConstSlice){ v1,
                                                           (int64_t)hlen })
              == 0);
        CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_ARG);
        vh->has_hash_block = 1;
        vh->payload_size = ENG_AUDIO_BAKE_HASH_BLOCK_SIZE;
        CHECK(eng_audio_bake_load(ctx, (EngU8ConstSlice){ v1,
                                                           (int64_t)hlen })
              == 0);
        CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_ARG);

        printf("[phonon] bake orchestration: %llu probes generated "
               "(deterministic), reflections+pathing baked, progress "
               "pinned, v2 hash block round-trips\n",
               (unsigned long long)generated);

        eng_audio_probe_batch_destroy(gbatch);
        eng_audio_probe_batch_destroy(gbatch2);
        eng_audio_probe_batch_destroy(hbatch);
        eng_audio_probe_batch_destroy(zbatch);
    }

    // --- mesh array lifetime (M9-T4 c1): the caller may free the input
    // arrays as soon as mesh_add returns -------------------------------
    // phonon.h does not document whether iplStaticMeshCreate copies the
    // input arrays, and the engine's contract is the conservative one
    // (ADR-15 §2): the arrays must stay valid until the mesh is destroyed.
    // The shim owns that copy — this section proves the contract from the
    // caller's side: the same floor+wall fixture, built from malloc'd
    // arrays that are freed BEFORE the commit. The readouts must still be
    // the exact fixture values (occlusion is binary). Under ASan, a
    // pre-copy shape is a heap-use-after-free here.
    {
        const uint64_t scene2 = eng_audio_scene_create(ctx);
        CHECK(scene2 != 0);

        float* t_verts = (float*)malloc(sizeof(float) * 24);
        int32_t* t_tris = (int32_t*)malloc(sizeof(int32_t) * 18);
        float* t_mats = (float*)malloc(sizeof(float) * 7);
        int32_t* t_ids = (int32_t*)malloc(sizeof(int32_t) * 6);
        CHECK(t_verts != NULL && t_tris != NULL && t_mats != NULL &&
              t_ids != NULL);
        memcpy(t_verts, kFloorVerts, sizeof(kFloorVerts));
        memcpy(t_verts + 12, kWallVerts, sizeof(kWallVerts));
        memcpy(t_tris, kFloorTris, sizeof(kFloorTris));
        // Wall triangles index vertices 4..7 (same as the main fixture).
        t_tris[6] = 4; t_tris[7] = 5; t_tris[8] = 6;
        t_tris[9] = 4; t_tris[10] = 6; t_tris[11] = 7;
        t_tris[12] = 6; t_tris[13] = 5; t_tris[14] = 4;
        t_tris[15] = 7; t_tris[16] = 6; t_tris[17] = 4;
        memcpy(t_mats, kMat, sizeof(kMat));
        for (int i = 0; i < 6; i++)
            t_ids[i] = 0;

        const uint64_t mesh2 = eng_audio_mesh_add(scene2,
                                                  (EngF32Slice){ t_verts, 24 },
                                                  (EngI32Slice){ t_tris, 18 },
                                                  (EngF32Slice){ t_mats, 7 },
                                                  (EngI32Slice){ t_ids, 6 });
        CHECK(mesh2 != 0);

        // Free the caller's arrays before the commit — from here the data
        // must outlive this point (the mesh slot's copy owns it).
        free(t_verts);
        free(t_tris);
        free(t_mats);
        free(t_ids);

        eng_audio_scene_commit(scene2);
        const uint64_t sim2 = eng_audio_sim_create(ctx, scene2, 1);
        CHECK(sim2 != 0);
        const uint64_t src2 = eng_audio_source_create(sim2);
        CHECK(src2 != 0);
        eng_audio_sim_set_listener(sim2, (EngF32Slice){ kListenerRight, 3 },
                                   (EngF32Slice){ kListenerUp, 3 },
                                   (EngF32Slice){ kListenerAhead, 3 },
                                   (EngF32Slice){ kListenerPos, 3 });

        // Same fixture, same exact values as the main scene section: the
        // wall is still there, and the data survived the free.
        eng_audio_source_set(sim2, src2, (EngF32Slice){ kSourceBlocked, 3 });
        eng_audio_sim_commit(sim2);
        eng_audio_sim_run_direct(sim2);
        EngAudioDirectOutputs out2;
        eng_audio_source_get_direct(sim2, src2, &out2);
        CHECK(out2.occlusion == 0.0f);
        eng_audio_source_set(sim2, src2, (EngF32Slice){ kSourceClear, 3 });
        eng_audio_sim_commit(sim2);
        eng_audio_sim_run_direct(sim2);
        eng_audio_source_get_direct(sim2, src2, &out2);
        CHECK(out2.occlusion == 1.0f);

        eng_audio_source_destroy(sim2, src2);
        eng_audio_scene_destroy(scene2);  // sweeps mesh2 (sim2 at shutdown)
        printf("[phonon] mesh lifetime: freed-before-commit arrays still "
               "occlude (blocked=0.0, clear=1.0)\n");
    }

    // --- mesh release (M9-T4 c4): release detaches + frees -----------------------
    // The per-mesh release API: the mesh stops propagating (the
    // Remove-before-Release detach — a Release alone would leave the
    // scene's reference propagating), the slot-owned copies are freed
    // (LSan is the pin: a leak here fails the ASan gate), the handle
    // dies, and the slot is reusable. The move-geometry pattern is
    // release + re-add + commit (phonon's static meshes are immutable).
    {
        const uint64_t scene3 = eng_audio_scene_create(ctx);
        CHECK(scene3 != 0);

        int32_t wall_ids[4];  // one material index per triangle
        for (int i = 0; i < 4; i++)
            wall_ids[i] = 0;
        const uint64_t wall = eng_audio_mesh_add(scene3,
                                                 (EngF32Slice){ kWallVerts, 12 },
                                                 (EngI32Slice){ kWallTris, 12 },
                                                 (EngF32Slice){ kMat, 7 },
                                                 (EngI32Slice){ wall_ids, 4 });
        CHECK(wall != 0);
        eng_audio_scene_commit(scene3);

        const uint64_t sim3 = eng_audio_sim_create(ctx, scene3, 1);
        CHECK(sim3 != 0);
        const uint64_t src3 = eng_audio_source_create(sim3);
        CHECK(src3 != 0);
        eng_audio_sim_set_listener(sim3, (EngF32Slice){ kListenerRight, 3 },
                                   (EngF32Slice){ kListenerUp, 3 },
                                   (EngF32Slice){ kListenerAhead, 3 },
                                   (EngF32Slice){ kListenerPos, 3 });
        eng_audio_source_set(sim3, src3, (EngF32Slice){ kSourceBlocked, 3 });
        eng_audio_sim_commit(sim3);
        eng_audio_sim_run_direct(sim3);
        EngAudioDirectOutputs r3;
        eng_audio_source_get_direct(sim3, src3, &r3);
        CHECK(r3.occlusion == 0.0f);  // the wall occludes

        // Release + commit: the mesh stops occluding.
        eng_audio_mesh_release(wall);
        eng_audio_scene_commit(scene3);
        eng_audio_sim_commit(sim3);
        eng_audio_sim_run_direct(sim3);
        eng_audio_source_get_direct(sim3, src3, &r3);
        CHECK(r3.occlusion == 1.0f);

        // Double release: the handle is dead — a silent no-op (the
        // destroy-family convention), never a double free.
        eng_audio_mesh_release(wall);
        eng_audio_mesh_release(wall);

        // Slot reuse: re-add the wall at the same position — the freed
        // slot is reusable and the new mesh occludes again (the move
        // pattern's second half: release + mesh_add + commit).
        const uint64_t wall2 = eng_audio_mesh_add(scene3,
                                                  (EngF32Slice){ kWallVerts, 12 },
                                                  (EngI32Slice){ kWallTris, 12 },
                                                  (EngF32Slice){ kMat, 7 },
                                                  (EngI32Slice){ wall_ids, 4 });
        CHECK(wall2 != 0);
        eng_audio_scene_commit(scene3);
        eng_audio_sim_commit(sim3);
        eng_audio_sim_run_direct(sim3);
        eng_audio_source_get_direct(sim3, src3, &r3);
        CHECK(r3.occlusion == 0.0f);

        eng_audio_source_destroy(sim3, src3);
        // scene_destroy sweeps the scene's meshes (c4): wall2's slot
        // dies with the scene; a release on the swept handle is a
        // silent no-op (and the scene slot can never be reused under
        // a live mesh slot — the detach would target the wrong scene).
        eng_audio_scene_destroy(scene3);
        eng_audio_mesh_release(wall2);
        printf("[phonon] mesh release: release stops occlusion (0.0 -> 1.0), "
               "double/post-destroy release are no-ops, slot reusable\n");
    }

    // --- Sim params (M9-T4 c2) ------------------------------------------------
    // Defaults reproduce the pre-parameterization simulator's goldens
    // end-to-end (create_ex with the defaults is sim_create's exact
    // path), custom budgets are honored (the readout's dimensions
    // follow them), and out-of-range params are refused, not clamped.
    {
        eng_audio_sim_params dp;
        eng_audio_sim_params_init(&dp);
        const uint64_t sim_d = eng_audio_sim_create_ex(ctx, scene, 1, &dp);
        CHECK(sim_d != 0);
        const uint64_t src_d = eng_audio_source_create(sim_d);
        CHECK(src_d != 0);
        eng_audio_sim_set_listener(sim_d, (EngF32Slice){ kListenerRight, 3 },
                                   (EngF32Slice){ kListenerUp, 3 },
                                   (EngF32Slice){ kListenerAhead, 3 },
                                   (EngF32Slice){ kListenerPos, 3 });
        eng_audio_source_set(sim_d, src_d, (EngF32Slice){ kSourceBlocked, 3 });
        eng_audio_sim_commit(sim_d);
        eng_audio_sim_run_direct(sim_d);
        EngAudioDirectOutputs od;
        eng_audio_source_get_direct(sim_d, src_d, &od);
        CHECK(od.occlusion == 0.0f);
        eng_audio_source_set(sim_d, src_d, (EngF32Slice){ kSourceClear, 3 });
        eng_audio_sim_commit(sim_d);
        eng_audio_sim_run_direct(sim_d);
        eng_audio_source_get_direct(sim_d, src_d, &od);
        CHECK(od.occlusion == 1.0f);

        // Custom budgets: a 1 s window, order 0, fewer rays, 4 bounces.
        // The binary raycast occlusion is IR-budget-independent, so the
        // goldens still hold — and the reflections readout reports the
        // CUSTOM dimensions ((0+1)^2 = 1 channel, ceil(1.0 s * rate)).
        eng_audio_sim_params cp;
        eng_audio_sim_params_init(&cp);
        cp.max_duration = 1.0f;
        cp.max_order = 0;
        cp.max_num_rays = 32;
        cp.num_bounces = 4;
        const uint64_t sim_c = eng_audio_sim_create_ex(ctx, scene, 1, &cp);
        CHECK(sim_c != 0);
        const uint64_t src_c = eng_audio_source_create(sim_c);
        CHECK(src_c != 0);
        eng_audio_sim_set_listener(sim_c, (EngF32Slice){ kListenerRight, 3 },
                                   (EngF32Slice){ kListenerUp, 3 },
                                   (EngF32Slice){ kListenerAhead, 3 },
                                   (EngF32Slice){ kListenerPos, 3 });
        eng_audio_source_set(sim_c, src_c, (EngF32Slice){ kSourceBlocked, 3 });
        eng_audio_sim_commit(sim_c);
        eng_audio_sim_run_direct(sim_c);
        eng_audio_source_get_direct(sim_c, src_c, &od);
        CHECK(od.occlusion == 0.0f);
        EngAudioReflectionOutputs ro;
        eng_audio_source_get_reflections(sim_c, src_c, &ro);
        CHECK(ro.num_channels == 1);
        CHECK(ro.ir_size == (int)ceilf(1.0f * (float)SAMPLE_RATE));

        // Refusals (never clamped): each out-of-range field -> 0 +
        // INVALID_ARG. Validation runs before slot_alloc, so nothing
        // leaks.
        eng_audio_sim_params bad;
        eng_audio_sim_params_init(&bad);
        bad.max_duration = -1.0f;
        CHECK(eng_audio_sim_create_ex(ctx, scene, 1, &bad) == 0);
        CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_ARG);
        eng_audio_sim_params_init(&bad);
        bad.max_order = 5;
        CHECK(eng_audio_sim_create_ex(ctx, scene, 1, &bad) == 0);
        CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_ARG);
        eng_audio_sim_params_init(&bad);
        bad.max_num_sources = 0;
        CHECK(eng_audio_sim_create_ex(ctx, scene, 1, &bad) == 0);
        CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_ARG);
        eng_audio_sim_params_init(&bad);
        bad.ray_batch_size = 0;
        CHECK(eng_audio_sim_create_ex(ctx, scene, 1, &bad) == 0);
        CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_ARG);
        eng_audio_sim_params_init(&bad);
        bad.num_bounces = -1;
        CHECK(eng_audio_sim_create_ex(ctx, scene, 1, &bad) == 0);
        CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_INVALID_ARG);

        // NULL params = the defaults' path (sim_create's shape).
        CHECK(eng_audio_sim_create_ex(ctx, scene, 1, NULL) != 0);

        eng_audio_source_destroy(sim_d, src_d);
        eng_audio_source_destroy(sim_c, src_c);
        printf("[phonon] sim params: defaults reproduce the goldens, custom "
               "budgets honored, refusals bounded\n");
    }

    // --- budgets (M9-T4 c5): the minimum budget -----------------------------
    // The T4 spec's "quality/path/update budgets ... remain bounded":
    // the MINIMUM budget (every count at its validation floor) still
    // occludes and reports its dimensions — bounded work, valid output.
    // (The runtime-reinit half of c5 — the lifecycle as the reinit
    // path — runs AFTER the main ctx's teardown below: phonon leaks
    // process-global state if a second context is created while one is
    // alive, so the engine's reinit is sequential, one context at a
    // time, and so is the test.)
    {
        // Minimum budget: duration 0.5 s, order 0, 1 ray, 0 diffuse
        // samples, 1 occlusion sample, 1 source, batch 1, 0 bounces —
        // every field at its validation floor. The binary raycast
        // occlusion is budget-independent; the readout reports the
        // floor dimensions ((0+1)^2 = 1 channel, ceil(0.5 s * rate)).
        eng_audio_sim_params mb;
        eng_audio_sim_params_init(&mb);
        mb.max_duration = 0.5f;
        mb.irradiance_min_distance = 0.0f;
        mb.max_order = 0;
        mb.max_num_sources = 1;
        mb.max_num_rays = 1;
        mb.num_diffuse_samples = 0;
        mb.max_num_occlusion_samples = 1;
        mb.ray_batch_size = 1;
        mb.num_bounces = 0;
        const uint64_t sim_m = eng_audio_sim_create_ex(ctx, scene, 1, &mb);
        CHECK(sim_m != 0);
        const uint64_t src_m = eng_audio_source_create(sim_m);
        CHECK(src_m != 0);
        eng_audio_sim_set_listener(sim_m, (EngF32Slice){ kListenerRight, 3 },
                                   (EngF32Slice){ kListenerUp, 3 },
                                   (EngF32Slice){ kListenerAhead, 3 },
                                   (EngF32Slice){ kListenerPos, 3 });
        eng_audio_source_set(sim_m, src_m,
                             (EngF32Slice){ kSourceBlocked, 3 });
        eng_audio_sim_commit(sim_m);
        eng_audio_sim_run_direct(sim_m);
        EngAudioDirectOutputs om;
        eng_audio_source_get_direct(sim_m, src_m, &om);
        CHECK(om.occlusion == 0.0f);
        eng_audio_source_set(sim_m, src_m, (EngF32Slice){ kSourceClear, 3 });
        eng_audio_sim_commit(sim_m);
        eng_audio_sim_run_direct(sim_m);
        eng_audio_source_get_direct(sim_m, src_m, &om);
        CHECK(om.occlusion == 1.0f);
        EngAudioReflectionOutputs rm;
        eng_audio_source_get_reflections(sim_m, src_m, &rm);
        CHECK(rm.num_channels == 1);
        CHECK(rm.ir_size == (int)ceilf(0.5f * (float)SAMPLE_RATE));
        eng_audio_source_destroy(sim_m, src_m);
        printf("[phonon] budgets: minimum budget occludes and reports the "
               "floor dimensions\n");
    }

    eng_audio_probe_batch_destroy(batch);
    eng_audio_probe_batch_destroy(batch2);
    eng_audio_source_destroy(sim, src);
    eng_audio_sim_commit(sim);  // no crash after source removal
    eng_audio_scene_destroy(scene);
    eng_audio_shutdown(ctx);  // the main ctx is gone — from here on, ONE
                              // context at a time (the reinit below)

    // --- runtime backend reinit (M9-T4 c5) --------------------------------
    // The lifecycle IS the runtime reinit path (shutdown + init, no
    // hidden state surviving). phonon keeps process-global state that
    // leaks when a second context is created while one is alive
    // (verified under LSan: concurrent init leaks 72 B, sequential is
    // clean) — so the engine's reinit is SEQUENTIAL, one context at a
    // time, and so is this test. Eight sequential cycles each rebuild
    // the fixture and reproduce the occlusion goldens; under ASan+LSan
    // a cycle that leaves anything behind fails the gate. Then a
    // reinit at a different rate feeds the NEW rate to the sim.
    for (int cycle = 0; cycle < 8; cycle++) {
        const uint64_t rctx = eng_audio_init(SAMPLE_RATE, FRAME_SIZE);
        CHECK(rctx != 0);
        const uint64_t rscene = eng_audio_scene_create(rctx);
        CHECK(rscene != 0);
        float rverts[24];
        int32_t rtris[18];
        int32_t rids[6];
        memcpy(rverts, kFloorVerts, sizeof(kFloorVerts));
        memcpy(rverts + 12, kWallVerts, sizeof(kWallVerts));
        memcpy(rtris, kFloorTris, sizeof(kFloorTris));
        rtris[6] = 4; rtris[7] = 5; rtris[8] = 6;
        rtris[9] = 4; rtris[10] = 6; rtris[11] = 7;
        rtris[12] = 6; rtris[13] = 5; rtris[14] = 4;
        rtris[15] = 7; rtris[16] = 6; rtris[17] = 4;
        for (int i = 0; i < 6; i++)
            rids[i] = 0;
        const uint64_t rmesh = eng_audio_mesh_add(rscene,
                                                  (EngF32Slice){ rverts, 24 },
                                                  (EngI32Slice){ rtris, 18 },
                                                  (EngF32Slice){ kMat, 7 },
                                                  (EngI32Slice){ rids, 6 });
        CHECK(rmesh != 0);
        eng_audio_scene_commit(rscene);
        const uint64_t rsim = eng_audio_sim_create(rctx, rscene, 1);
        CHECK(rsim != 0);
        const uint64_t rsrc = eng_audio_source_create(rsim);
        CHECK(rsrc != 0);
        eng_audio_sim_set_listener(rsim, (EngF32Slice){ kListenerRight, 3 },
                                   (EngF32Slice){ kListenerUp, 3 },
                                   (EngF32Slice){ kListenerAhead, 3 },
                                   (EngF32Slice){ kListenerPos, 3 });
        eng_audio_source_set(rsim, rsrc, (EngF32Slice){ kSourceBlocked, 3 });
        eng_audio_sim_commit(rsim);
        eng_audio_sim_run_direct(rsim);
        EngAudioDirectOutputs ro;
        eng_audio_source_get_direct(rsim, rsrc, &ro);
        CHECK(ro.occlusion == 0.0f);  // every cycle, the same golden
        eng_audio_source_destroy(rsim, rsrc);
        eng_audio_scene_destroy(rscene);  // sweeps rmesh (c4)
        eng_audio_shutdown(rctx);         // the reinit boundary
    }

    // Rate-change reinit: a new context at 44100 feeds 44100 to the
    // sim — the readout's ir_size follows the NEW rate.
    {
        const uint64_t rctx2 = eng_audio_init(44100, 1024);
        CHECK(rctx2 != 0);
        const uint64_t rscene2 = eng_audio_scene_create(rctx2);
        CHECK(rscene2 != 0);
        int32_t rid4[4];
        for (int i = 0; i < 4; i++)
            rid4[i] = 0;
        const uint64_t rmesh2 = eng_audio_mesh_add(rscene2,
                                                   (EngF32Slice){ kWallVerts, 12 },
                                                   (EngI32Slice){ kWallTris, 12 },
                                                   (EngF32Slice){ kMat, 7 },
                                                   (EngI32Slice){ rid4, 4 });
        CHECK(rmesh2 != 0);
        eng_audio_scene_commit(rscene2);
        const uint64_t rsim2 = eng_audio_sim_create(rctx2, rscene2, 1);
        CHECK(rsim2 != 0);
        const uint64_t rsrc2 = eng_audio_source_create(rsim2);
        CHECK(rsrc2 != 0);
        eng_audio_sim_set_listener(rsim2, (EngF32Slice){ kListenerRight, 3 },
                                   (EngF32Slice){ kListenerUp, 3 },
                                   (EngF32Slice){ kListenerAhead, 3 },
                                   (EngF32Slice){ kListenerPos, 3 });
        eng_audio_source_set(rsim2, rsrc2,
                             (EngF32Slice){ kSourceBlocked, 3 });
        eng_audio_sim_commit(rsim2);
        eng_audio_sim_run_direct(rsim2);
        eng_audio_sim_run_reflections(rsim2);
        EngAudioReflectionOutputs ro2;
        eng_audio_source_get_reflections(rsim2, rsrc2, &ro2);
        CHECK(ro2.num_channels == 4);  // the default order 1
        CHECK(ro2.ir_size == (int)ceilf(2.0f * 44100.0f));  // the NEW rate
        eng_audio_source_destroy(rsim2, rsrc2);
        eng_audio_scene_destroy(rscene2);
        eng_audio_shutdown(rctx2);
    }
    printf("[phonon] reinit: 8 sequential cycles reproduce the goldens, "
           "rate-change reinit feeds the new rate\n");

    // --- Ambisonic format conversion (R-AUDIO-8, M9-T5 c1) -------------------
    {
        const uint64_t actx = eng_audio_init(SAMPLE_RATE, FRAME_SIZE);
        CHECK(actx != 0);

        // Deterministic order-1 fixture: 4 channels x 256 samples,
        // channel c / sample i = ((c*31 + i*17) % 100) / 100 - 0.5.
        const int64_t n1 = 256;
        const int32_t c1 = 4;   // order 1 -> (1+1)^2 channels
        float amb1[1024], rt1[1024], rt1b[1024];
        for (int32_t c = 0; c < c1; c++) {
            for (int64_t i = 0; i < n1; i++) {
                amb1[c * n1 + i] =
                    (float)((int)(c * 31 + i * 17) % 100) / 100.0f - 0.5f;
            }
        }

        // N3D -> N3D: the identity conversion stays identity.
        CHECK(eng_audio_ambisonic_convert(actx, ENG_AUDIO_AMBISONIC_N3D,
                                          ENG_AUDIO_AMBISONIC_N3D, c1,
                                          (EngF32Slice){ amb1, 1024 },
                                          (EngF32SliceMut){ rt1, 1024 })
              == ENG_AUDIO_STATUS_OK);
        double ident_err = 0.0;
        for (int64_t i = 0; i < 1024; i++) {
            double d = fabs((double)rt1[i] - (double)amb1[i]);
            if (d > ident_err)
                ident_err = d;
        }
        CHECK(ident_err < 1e-5);

        // SN3D -> N3D -> SN3D: the one-way conversion is NOT the identity
        // (the normalization schemes genuinely differ), and the round
        // trip comes back within a tolerance band (the conversion is a
        // fixed linear map; the float32 round-trip error is ulg-level).
        CHECK(eng_audio_ambisonic_convert(actx, ENG_AUDIO_AMBISONIC_SN3D,
                                          ENG_AUDIO_AMBISONIC_N3D, c1,
                                          (EngF32Slice){ amb1, 1024 },
                                          (EngF32SliceMut){ rt1, 1024 })
              == ENG_AUDIO_STATUS_OK);
        double changed = 0.0;
        for (int64_t i = 0; i < 1024; i++) {
            double d = fabs((double)rt1[i] - (double)amb1[i]);
            if (d > changed)
                changed = d;
        }
        CHECK(changed > 1e-3);
        CHECK(eng_audio_ambisonic_convert(actx, ENG_AUDIO_AMBISONIC_N3D,
                                          ENG_AUDIO_AMBISONIC_SN3D, c1,
                                          (EngF32Slice){ rt1, 1024 },
                                          (EngF32SliceMut){ rt1b, 1024 })
              == ENG_AUDIO_STATUS_OK);
        double rt_err = 0.0;
        for (int64_t i = 0; i < 1024; i++) {
            double d = fabs((double)rt1b[i] - (double)amb1[i]);
            if (d > rt_err)
                rt_err = d;
        }
        CHECK(rt_err < 1e-4);

        // FUMA participates too: order-1 round trip through N3D.
        CHECK(eng_audio_ambisonic_convert(actx, ENG_AUDIO_AMBISONIC_FUMA,
                                          ENG_AUDIO_AMBISONIC_N3D, c1,
                                          (EngF32Slice){ amb1, 1024 },
                                          (EngF32SliceMut){ rt1, 1024 })
              == ENG_AUDIO_STATUS_OK);
        CHECK(eng_audio_ambisonic_convert(actx, ENG_AUDIO_AMBISONIC_N3D,
                                          ENG_AUDIO_AMBISONIC_FUMA, c1,
                                          (EngF32Slice){ rt1, 1024 },
                                          (EngF32SliceMut){ rt1b, 1024 })
              == ENG_AUDIO_STATUS_OK);
        double fuma_err = 0.0;
        for (int64_t i = 0; i < 1024; i++) {
            double d = fabs((double)rt1b[i] - (double)amb1[i]);
            if (d > fuma_err)
                fuma_err = d;
        }
        CHECK(fuma_err < 1e-4);

        // Higher orders: order 2 (9 channels) and the order-4 ceiling
        // (25 channels) round-trip the same way.
        float amb9[9 * 64], rt9[9 * 64], rt9b[9 * 64];
        for (int i = 0; i < 9 * 64; i++)
            amb9[i] = (float)((i * 37) % 100) / 100.0f - 0.5f;
        CHECK(eng_audio_ambisonic_convert(actx, ENG_AUDIO_AMBISONIC_SN3D,
                                          ENG_AUDIO_AMBISONIC_N3D, 9,
                                          (EngF32Slice){ amb9, 9 * 64 },
                                          (EngF32SliceMut){ rt9, 9 * 64 })
              == ENG_AUDIO_STATUS_OK);
        CHECK(eng_audio_ambisonic_convert(actx, ENG_AUDIO_AMBISONIC_N3D,
                                          ENG_AUDIO_AMBISONIC_SN3D, 9,
                                          (EngF32Slice){ rt9, 9 * 64 },
                                          (EngF32SliceMut){ rt9b, 9 * 64 })
              == ENG_AUDIO_STATUS_OK);
        double err9 = 0.0;
        for (int i = 0; i < 9 * 64; i++) {
            double d = fabs((double)rt9b[i] - (double)amb9[i]);
            if (d > err9)
                err9 = d;
        }
        CHECK(err9 < 1e-4);

        float amb25[25 * 16], rt25[25 * 16], rt25b[25 * 16];
        for (int i = 0; i < 25 * 16; i++)
            amb25[i] = (float)((i * 53) % 100) / 100.0f - 0.5f;
        CHECK(eng_audio_ambisonic_convert(actx, ENG_AUDIO_AMBISONIC_SN3D,
                                          ENG_AUDIO_AMBISONIC_N3D, 25,
                                          (EngF32Slice){ amb25, 25 * 16 },
                                          (EngF32SliceMut){ rt25, 25 * 16 })
              == ENG_AUDIO_STATUS_OK);
        CHECK(eng_audio_ambisonic_convert(actx, ENG_AUDIO_AMBISONIC_N3D,
                                          ENG_AUDIO_AMBISONIC_SN3D, 25,
                                          (EngF32Slice){ rt25, 25 * 16 },
                                          (EngF32SliceMut){ rt25b, 25 * 16 })
              == ENG_AUDIO_STATUS_OK);
        double err25 = 0.0;
        for (int i = 0; i < 25 * 16; i++) {
            double d = fabs((double)rt25b[i] - (double)amb25[i]);
            if (d > err25)
                err25 = d;
        }
        CHECK(err25 < 1e-4);

        // The validation battery: out-of-range formats, non-square or
        // out-of-range channel counts, and length disagreements are all
        // refused (the refuse-not-clamp shape), bad ctx is INVALID_HANDLE.
        CHECK(eng_audio_ambisonic_convert(actx, 3, ENG_AUDIO_AMBISONIC_N3D,
                                          c1, (EngF32Slice){ amb1, 1024 },
                                          (EngF32SliceMut){ rt1, 1024 })
              == ENG_AUDIO_STATUS_INVALID_ARG);
        CHECK(eng_audio_ambisonic_convert(actx, ENG_AUDIO_AMBISONIC_N3D, -1,
                                          c1, (EngF32Slice){ amb1, 1024 },
                                          (EngF32SliceMut){ rt1, 1024 })
              == ENG_AUDIO_STATUS_INVALID_ARG);
        CHECK(eng_audio_ambisonic_convert(actx, ENG_AUDIO_AMBISONIC_N3D,
                                          ENG_AUDIO_AMBISONIC_N3D, 3,
                                          (EngF32Slice){ amb1, 12 },
                                          (EngF32SliceMut){ rt1, 12 })
              == ENG_AUDIO_STATUS_INVALID_ARG);  // 3 is not a square
        CHECK(eng_audio_ambisonic_convert(actx, ENG_AUDIO_AMBISONIC_N3D,
                                          ENG_AUDIO_AMBISONIC_N3D, 36,
                                          (EngF32Slice){ amb1, 1024 },
                                          (EngF32SliceMut){ rt1, 1024 })
              == ENG_AUDIO_STATUS_INVALID_ARG);  // order 5 > the ceiling
        CHECK(eng_audio_ambisonic_convert(actx, ENG_AUDIO_AMBISONIC_N3D,
                                          ENG_AUDIO_AMBISONIC_N3D, c1,
                                          (EngF32Slice){ amb1, 1024 },
                                          (EngF32SliceMut){ rt1, 1023 })
              == ENG_AUDIO_STATUS_INVALID_ARG);  // in.len != out.len
        CHECK(eng_audio_ambisonic_convert(actx, ENG_AUDIO_AMBISONIC_N3D,
                                          ENG_AUDIO_AMBISONIC_N3D, c1,
                                          (EngF32Slice){ amb1, 0 },
                                          (EngF32SliceMut){ rt1, 0 })
              == ENG_AUDIO_STATUS_INVALID_ARG);  // empty
        CHECK(eng_audio_ambisonic_convert(0, ENG_AUDIO_AMBISONIC_N3D,
                                          ENG_AUDIO_AMBISONIC_N3D, c1,
                                          (EngF32Slice){ amb1, 1024 },
                                          (EngF32SliceMut){ rt1, 1024 })
              == ENG_AUDIO_STATUS_INVALID_HANDLE);
        // Order 0 (1 channel — the W term only) converts.
        CHECK(eng_audio_ambisonic_convert(actx, ENG_AUDIO_AMBISONIC_SN3D,
                                          ENG_AUDIO_AMBISONIC_N3D, 1,
                                          (EngF32Slice){ amb1, 256 },
                                          (EngF32SliceMut){ rt1, 256 })
              == ENG_AUDIO_STATUS_OK);

        printf("[phonon] ambisonics: order 1/2/4 format conversions "
               "round-trip (SN3D/FUMA <-> N3D), identity conversion "
               "stable, validation battery refuses bad shapes\n");
        eng_audio_shutdown(actx);
    }
    printf("[phonon] suite PASS\n");
}

// --- fallback suite (no phonon: the explicit degradation, R-AUDIO-13) -------------------

static void run_fallback_suite(void)
{
    CHECK(eng_audio_backend() == ENG_AUDIO_BACKEND_FALLBACK);
    CHECK(eng_audio_version() == 0);

    // Every create fails explicitly with NO_BACKEND.
    CHECK(eng_audio_init(0, 0) == 0);
    CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_NO_BACKEND);
    CHECK(eng_audio_init(SAMPLE_RATE, FRAME_SIZE) == 0);
    CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_NO_BACKEND);
    CHECK(eng_audio_scene_create(1) == 0);
    CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_NO_BACKEND);
    CHECK(eng_audio_sim_create(1, 1, 1) == 0);
    CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_NO_BACKEND);
    CHECK(eng_audio_source_create(1) == 0);
    CHECK(eng_audio_effects_create(1, SAMPLE_RATE, FRAME_SIZE) == 0);
    CHECK(eng_audio_reverb_create(1, SAMPLE_RATE, FRAME_SIZE, 2.0f, 1) == 0);
    CHECK(eng_audio_probe_batch_create(1) == 0);
    CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_NO_BACKEND);

    // Renders report the same status; readouts zero-fill.
    float impulse[16];
    make_impulse(impulse, 16);
    float out[32];
    static const float kDir[3] = { 1.0f, 0.0f, 0.0f };
    static const float kAir[3] = { 1.0f, 1.0f, 1.0f };
    CHECK(eng_audio_render_direct(1, 1.0f, (EngF32Slice){ kAir, 3 },
                                  1.0f, 1.0f, ENG_AUDIO_DIRECT_APPLY_ALL,
                                  (EngF32Slice){ impulse, 16 },
                                  (EngF32SliceMut){ out, 16 })
          == ENG_AUDIO_STATUS_NO_BACKEND);
    CHECK(eng_audio_render_stereo(1, (EngF32Slice){ kDir, 3 }, 1.0f,
                                  (EngF32Slice){ impulse, 16 },
                                  (EngF32SliceMut){ out, 32 })
          == ENG_AUDIO_STATUS_NO_BACKEND);
    CHECK(eng_audio_render_binaural(1, (EngF32Slice){ kDir, 3 }, 1.0f,
                                    (EngF32Slice){ impulse, 16 },
                                    (EngF32SliceMut){ out, 32 })
          == ENG_AUDIO_STATUS_NO_BACKEND);
    // The oriented decode refuses too (M9-T5 c2).
    static const float kOrient9[9] = { 1.0f, 0.0f, 0.0f,  0.0f, 1.0f, 0.0f,
                                       0.0f, 0.0f, -1.0f };
    float amb16[16], dout16[16];
    CHECK(eng_audio_reverb_decode_ex(1, (EngF32Slice){ amb16, 16 },
                                     (EngF32SliceMut){ dout16, 16 },
                                     (EngF32Slice){ kOrient9, 9 })
          == ENG_AUDIO_STATUS_NO_BACKEND);
    CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_NO_BACKEND);
    EngAudioDirectOutputs dout;
    eng_audio_source_get_direct(1, 1, &dout);
    CHECK(dout.occlusion == 0.0f);
    CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_NO_BACKEND);

    // Bake paths report NO_BACKEND too.
    uint8_t blob[64];
    CHECK(eng_audio_bake_save(1, (EngU8Slice){ blob, (int64_t)sizeof(blob) })
          == 0);
    CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_NO_BACKEND);
    CHECK(eng_audio_bake_load(1, (EngU8ConstSlice){ blob,
                                                    (int64_t)sizeof(blob) })
          == 0);
    CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_NO_BACKEND);

    // Bake orchestration degrades explicitly too (M9-T5 c3).
    static const float kGmin[3] = { -1.0f, 0.0f, -1.0f };
    static const float kGmax[3] = { 1.0f, 4.0f, 1.0f };
    CHECK(eng_audio_probe_batch_generate(1, 1, (EngF32Slice){ kGmin, 3 },
                                         (EngF32Slice){ kGmax, 3 },
                                         4.0f, 1.5f) == 0);
    CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_NO_BACKEND);
    eng_audio_reflections_bake_params bp;
    eng_audio_path_bake_params pp;
    CHECK(eng_audio_bake_reflections(1, 1, &bp)
          == ENG_AUDIO_STATUS_NO_BACKEND);
    CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_NO_BACKEND);
    CHECK(eng_audio_bake_pathing(1, 1, &pp) == ENG_AUDIO_STATUS_NO_BACKEND);
    CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_NO_BACKEND);
    CHECK(eng_audio_bake_progress(1) == 0.0f);
    CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_NO_BACKEND);
    CHECK(eng_audio_bake_cancel(1) == ENG_AUDIO_STATUS_NO_BACKEND);
    CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_NO_BACKEND);
    CHECK(eng_audio_bake_save_ex(1, 1, 2, 3, (EngU8Slice){ blob,
                                                      (int64_t)sizeof(blob) })
          == 0);
    CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_NO_BACKEND);
    uint64_t hs = 99, hm = 99, ht = 99;
    eng_audio_bake_get_hashes(1, &hs, &hm, &ht);
    CHECK(hs == 0 && hm == 0 && ht == 0);
    CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_NO_BACKEND);

    // Ambisonic conversion degrades explicitly too (R-AUDIO-8).
    float amb[16], aout[16];
    CHECK(eng_audio_ambisonic_convert(1, ENG_AUDIO_AMBISONIC_N3D,
                                      ENG_AUDIO_AMBISONIC_SN3D, 4,
                                      (EngF32Slice){ amb, 16 },
                                      (EngF32SliceMut){ aout, 16 })
          == ENG_AUDIO_STATUS_NO_BACKEND);
    CHECK(eng_audio_last_error() == ENG_AUDIO_STATUS_NO_BACKEND);

    // Teardown + no-op paths never crash.
    eng_audio_shutdown(0);
    eng_audio_scene_destroy(0);
    eng_audio_mesh_release(0);  // no-op: meshes never exist without a backend
    eng_audio_sim_commit(0);
    eng_audio_source_destroy(0, 0);
    eng_audio_effects_destroy(0);
    eng_audio_reverb_destroy(0);
    eng_audio_probe_batch_destroy(0);
    eng_audio_sim_add_baked(0, 0);
    printf("[fallback] suite PASS (explicit NO_BACKEND degradation)\n");
}

int main(void)
{
    // Sim-params defaults pin (M9-T4 c2): backend-independent — the
    // defaults ARE the ADR-15 spike constants, and every golden in this
    // file and in tests 224/226/227 rides on them.
    eng_audio_sim_params p;
    eng_audio_sim_params_init(&p);
    CHECK(p.max_duration == 2.0f);
    CHECK(p.irradiance_min_distance == 1.0f);
    CHECK(p.max_order == 1);
    CHECK(p.max_num_sources == 32);
    CHECK(p.max_num_rays == 100);
    CHECK(p.num_diffuse_samples == 8);
    CHECK(p.max_num_occlusion_samples == 16);
    CHECK(p.ray_batch_size == 32);
    CHECK(p.num_bounces == 8);
    printf("[params] defaults pinned (ADR-15 spike constants)\n");

    // Bake-params defaults pin (M9-T5 c3): backend-independent pure
    // data — both build shapes define the inits (the eng_audio_sim_params
    // precedent).
    eng_audio_reflections_bake_params bp;
    eng_audio_reflections_bake_params_init(&bp);
    CHECK(bp.simulated_duration == 2.0f);
    CHECK(bp.saved_duration == 2.0f);
    CHECK(bp.irradiance_min_distance == 1.0f);
    CHECK(bp.endpoint[0] == 0.0f && bp.endpoint[1] == 0.0f
          && bp.endpoint[2] == 0.0f && bp.endpoint[3] == 0.0f);
    CHECK(bp.order == 1);
    CHECK(bp.num_rays == 32);
    CHECK(bp.num_diffuse_samples == 4);
    CHECK(bp.num_bounces == 4);
    CHECK(bp.ray_batch_size == 32);
    CHECK(bp.bake_batch_size == 4);
    CHECK(bp.num_threads == 1);
    CHECK(bp.variation == ENG_AUDIO_BAKE_VARIATION_REVERB);
    CHECK(bp.bake_flags == ENG_AUDIO_BAKE_FLAGS_CONVOLUTION);
    eng_audio_path_bake_params pp;
    eng_audio_path_bake_params_init(&pp);
    CHECK(pp.radius == 0.5f);
    CHECK(pp.threshold == 0.5f);
    CHECK(pp.vis_range == 10.0f);
    CHECK(pp.path_range == 10.0f);
    CHECK(pp.num_samples == 2);
    CHECK(pp.num_threads == 1);
    printf("[params] bake defaults pinned (M9-T5 c3)\n");

    if (eng_audio_backend() == ENG_AUDIO_BACKEND_PHONON)
        run_phonon_suite();
    else
        run_fallback_suite();
    return 0;
}
