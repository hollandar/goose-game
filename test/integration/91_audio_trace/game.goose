// 91_audio_trace — M9-T7 c4 (R-AUDIO-1..15): the deterministic
// headless audio trace — the 06_audio demo's pipeline as an assertion
// harness. PLAN M9-T7's test criteria: "headless trace verifies event
// ordering, resource lifetime, fallback, and bake selection".
//
// Both backend shapes print IDENTICAL stdout (one expected.txt — 224's
// contract); the shape-dependent assertions live in check(). NO SKIP:
// the whole trace is CPU-only (a silent device + main-thread sim — no
// Vulkan, no window, no audio hardware), so every host compares
// expected.txt (the 90's SKIP contract is for the device-dependent
// render halves; this test has none).
//
// Coverage:
//   A. the device + the shared-context seam (R-AUDIO-4/13): the silent
//      device forces the null backend; the spatial attach lands in BOTH
//      shapes (the phonon HRTF hook, the engine-pan hook otherwise);
//      spatial_context() is the discriminator — nonzero iff
//      backend() == BACKEND_PHONON (the demo's discriminator, not the
//      attach flag: the attach lands either way).
//   B. propagation over the SHARED ctx (phonon): the 224 fixture's
//      binary occlusion (blocked 0.0 / clear 1.0, exact — ADR-15 §3)
//      + the reflections shape (order 1 -> 4 channels, 1.0 s -> 48000).
//      Fallback: init/scene/sim/reverb/decode refuse explicitly
//      (NoBackend), the readouts zero-fill (224's battery, compact —
//      the full one is 224's job).
//   C. bake selection (R-AUDIO-7): bake -> save_hashes -> load -> the
//      hash round-trip exact -> bake_is_stale false / tamper true ->
//      sim_add_baked -> the direct goldens unchanged (the direct path
//      is pure raycasting) + the reflections shape unchanged + the
//      occlusion still exact (224's runtime-combination recipe).
//   D. the ambisonic bed rotation (R-AUDIO-8/15): FRESH decode handles
//      (the decode effect carries state — 231's single-Apply
//      semantics), the demo's own bed field (W omni + the X-channel
//      emitter, 440 Hz sine), decoded against the identity basis vs a
//      rotated one — the L/R energy ordering FLIPS (ordering only,
//      ADR-15 §3). The measured anchors (this checkout's phonon 4.8.1,
//      deterministic — no RNG in the decode): the demo field at the
//      identity basis reads dom=r (energy ratio ~1.45 — the demo's
//      headless bed_r/bed_l, exactly), the camera's 270-degree yaw
//      basis flips it to dom=l (~1.56), and an omni-only field stays
//      even (~1.006 — the HRTF pair's symmetry anchor). Note: the
//      180-degree basis keeps the weak r dominance — the flip's basis
//      is the commit's record, not the old "180 degrees" shorthand.
//   E. event ordering + resource lifetimes (backend-independent —
//      VoicePlayed is pushed by the command apply, not the output
//      backend): post -> VoicePlayed in post order (the request token
//      echoes the post), the looping voice active by construction,
//      stop -> voice_active <= 0, no drops, clip_free after the last
//      voice + the double-free safe, device_uninit idempotent + the
//      post-uninit refusals. (Spatial-source binding is 225's
//      contract and the demo's integration story; this trace keeps
//      the clip/voice/device/batch lifetimes.)
//
// Teardown discipline (the demo's, ASan-clean): the reverb handles and
// the baked batches die here (the attached batch rides the sim's
// commit, not a strong reference); the scene/sim ride the shared ctx
// (no sim_destroy exists); the shared ctx itself is NEVER shut down —
// it belongs to the device's worker and dies at process exit.
import engine from "../../..";
import engine.audio;
import math;   // sin/PI — the bed field's 440 Hz carrier
import os;    // sleep — the attach/event guards' wall-clock wait
import vec;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

// Mean-square energy of `num` samples starting at `off` (224's
// plane_energy, f64 accumulation).
fn energy_at(buf: const f32[:], off: i64, num: i64) -> f64 {
    var sum: f64 = 0.0;
    var i: i64 = 0;
    while i < num {
        let s = buf[off + i] as f64;
        sum += s * s;
        i += 1;
    }
    return sum / num;
}

// The spike's fixture, verbatim (224): floor quad (y = 0, [-10, 10]^2)
// + a two-sided wall at z = -2.5 between the listener (origin, the
// Listener defaults' identity basis) and the source at (0, 1.5, -5).
// Raycast occlusion is binary in phonon, so the occlusion asserts are
// exact, not tolerance-based.
fn add_fixture(scene: u64) -> u64 {
    var verts: f32[24] = [
        -10.0, 0.0, -10.0,  10.0, 0.0, -10.0,  10.0, 0.0, 10.0,  -10.0, 0.0, 10.0,
        -3.0, 0.0, -2.5,  3.0, 0.0, -2.5,  3.0, 3.0, -2.5,  -3.0, 3.0, -2.5,
    ];
    var tris: i32[18] = [
        0, 1, 2,  0, 2, 3,     // floor (CCW seen from above, +y)
        4, 5, 6,  4, 6, 7,     // wall front (+z, toward the listener)
        6, 5, 4,  7, 6, 4,     // wall back (-z)
    ];
    var ids: i32[6] = [0, 0, 0, 0, 0, 0];
    return audio::mesh_add(scene, verts, tris,
                           audio::material_data(audio::Material { .. }), ids);
}

// Max absolute difference between two same-length buffers (231's).
fn max_abs_diff(a: const f32[:], b: const f32[:]) -> f64 {
    var m: f64 = 0.0;
    for i in 0..a.len {
        let d = a[i] - b[i];
        let ad = if d < 0.0 { -d } else { d };
        if ad > m { m = ad; }
    }
    return m;
}

// The demo's bed field (bed_block's shape): W carries a little omni
// energy (BED_OMNI), the emitter rides the X channel (ACN 0=W 1=Y 2=Z
// 3=X, BED_DIR), 440 Hz sine — deterministic (no RNG). `omni_only`
// zeroes the emitter channel (the invariance check's field). Each
// fresh decode handle starts from zero state, so one block from phase
// 0 is the cleanest measurement of the per-block energies the demo's
// cumulative readout converges to.
fn fill_bed_fixture(buf: f32[:], omni_only: bool) {
    var i: i64 = 0;
    while i < 1024 {
        let t = i / 48000.0;
        let s = (sin(2.0 * PI * 440.0 * t)) as f32;
        buf[0 * 1024 + i] = 0.1 * s;          // W (omni)
        if !omni_only {
            buf[3 * 1024 + i] = 1.0 * s;      // X (emitter)
        }
        i += 1;
    }
}

// --- A. the device + the shared-ctx seam --------------------------------------
// The clips load, the silent device starts, the attach lands (both
// shapes), and the phonon ctx is published iff the phonon backend
// compiled in. Returns the device handle.
fn part_device() -> u64 {
    let dev = audio::device_init_silent(0, 0);
    check("device_init_silent", dev != 0);
    check("backend null",
          audio::device_backend(dev) == audio::DEVICE_BACKEND_NULL);
    check("device_start", audio::device_start(dev));

    // The attach posts; the worker applies it on the next callback (the
    // atomic flag — poll, never assume; the demo's guard shape).
    check("spatial_attach post", audio::device_spatial_attach(dev));
    var guard_ms: i32 = 0;
    while !audio::device_spatial_attached(dev) && guard_ms < 2000 {
        sleep(0.01);
        guard_ms = guard_ms + 10;
    }
    check("attach applied", audio::device_spatial_attached(dev));
    print("trace device backend=null attached=yes");

    // The discriminator (the demo's): the ctx exists iff the phonon
    // backend compiled in — NOT the attach flag (the attach lands in
    // both shapes: the phonon HRTF hook, the engine-pan hook otherwise).
    let pctx = audio::spatial_context();
    if audio::backend() == audio::BACKEND_PHONON {
        check("phonon ctx published", pctx != 0);
        check("version", audio::version() == 0x00040801);
    } else {
        check("fallback: backend id",
              audio::backend() == audio::BACKEND_FALLBACK);
        check("fallback: version 0", audio::version() == 0);
        check("fallback: no ctx", pctx == 0);
    }
    return dev;
}

// --- B+C. propagation + bake selection over the shared ctx --------------------
// Phonon: the 224 fixture through the attach's ctx — the binary
// occlusion goldens, the reflections shape, the bake round-trip, and
// the attach's goldens unchanged. Fallback: the explicit refusals
// (224's battery, compact — the full one is 224's job).
fn part_spatial() {
    let pctx = audio::spatial_context();
    if pctx == 0 {
        // The fallback branch (R-AUDIO-13's explicit degradation):
        // every create refused, every render NoBackend, the readouts
        // zero-filled; nothing crashes.
        check("fb: init refused", audio::init(0, 0) == 0);
        check("fb: init NoBackend",
              audio::last_status() == audio::Status.NoBackend);
        check("fb: scene refused", audio::scene_create(0) == 0);
        check("fb: sim refused", audio::sim_create(0, 0, 1) == 0);
        check("fb: reverb refused",
              audio::reverb_create(0, 48000, 1024, 1.0, 1) == 0);
        check("fb: batch refused", audio::probe_batch_create(0) == 0);
        var field: f32[4096] = [0.0; 4096];
        fill_bed_fixture(field, false);
        var out: f32[2048] = [0.0; 2048];
        var orient: f32[9] = [1.0, 0.0, 0.0,
                              0.0, 1.0, 0.0,
                              0.0, 0.0, -1.0];
        check("fb: decode NoBackend",
              audio::reverb_decode_ex(0, field, out, orient)
              == audio::Status.NoBackend);
        check("fb: direct readout zero-filled",
              audio::direct_outputs(1, 1).occlusion == 0.0);
        check("fb: readout NoBackend",
              audio::last_status() == audio::Status.NoBackend);
        check("fb: reflections readout zero-filled",
              !audio::reflections_outputs(1, 1).valid);
        return;
    }

    // --- the phonon branch ------------------------------------------------
    let scene = audio::scene_create(pctx);
    check("scene_create (shared ctx)", scene != 0);
    let mesh = add_fixture(scene);
    check("mesh_add", mesh != 0);
    audio::scene_commit(scene);

    // The sim's params match the reverb handles' (duration 1.0 / order
    // 1 — the phonon contract; ADR-15's spike constants scaled down).
    let sim = audio::sim_create_ex(pctx, scene, 1, audio::SimParams {
        max_duration: 1.0, max_order: 1, .. });
    check("sim_create_ex (shared ctx)", sim != 0);
    let src = audio::source_create(sim);
    check("source_create", src != 0);
    audio::set_listener(sim, audio::Listener {
        pos: vec3<f32> { 0.0, 1.5, 0.0 }, .. });

    // The binary occlusion (exact — phonon's raycast is binary, 224's
    // goldens): the wall in the path -> 0.0, the clear path -> 1.0.
    audio::source_set(sim, src, vec3<f32> { 0.0, 1.5, -5.0 });
    audio::sim_commit(sim);
    audio::sim_run_direct(sim);
    let blocked = audio::direct_outputs(sim, src);
    check("occlusion blocked == 0.0", blocked.occlusion == 0.0);
    check("attenuation in (0, 1]",
          blocked.distance_attenuation > 0.0
              && blocked.distance_attenuation <= 1.0);
    audio::source_set(sim, src, vec3<f32> { 0.0, 1.5, 5.0 });
    audio::sim_commit(sim);
    audio::sim_run_direct(sim);
    let clear = audio::direct_outputs(sim, src);
    check("occlusion clear == 1.0", clear.occlusion == 1.0);

    // The reflections shape (order 1 -> 4 channels; 1.0 s -> 48000).
    audio::source_set(sim, src, vec3<f32> { 0.0, 1.5, -5.0 });
    audio::sim_commit(sim);
    audio::sim_run_reflections(sim);
    let refl = audio::reflections_outputs(sim, src);
    check("reflections valid", refl.valid);
    check("reflections 4 channels", refl.num_channels == 4);
    check("reflections ir_size", refl.ir_size == 48000);

    // --- the bake round-trip (R-AUDIO-7) -----------------------------------
    let gbatch = audio::probe_batch_create(pctx);
    check("probe_batch_create", gbatch != 0);
    let gen = audio::probe_generate(gbatch, scene,
                    vec3<f32> { -4.0, 0.0, -4.0 },
                    vec3<f32> { 4.0, 3.0, 4.0 }, 4.0, 1.5);
    check("probe_generate", gen > 0);
    check("generate count", audio::probe_count(gbatch) == gen);
    audio::probe_commit(gbatch);
    // The 224's calibrated small budgets (the spike's calibration —
    // fast under every preset).
    let refl_p = audio::ReflectionsBakeParams {
        simulated_duration: 0.5, saved_duration: 0.25,
        num_rays: 16, num_diffuse_samples: 0, num_bounces: 1,
        bake_batch_size: 2, .. };
    check("bake_reflections",
          audio::bake_reflections(gbatch, scene, refl_p)
          == audio::Status.Ok);
    check("bake progress pinned", audio::bake_progress(gbatch) == 1.0);
    let path_p = audio::PathBakeParams { .. };
    let hmat: f32[7] = audio::material_data(audio::Material { .. });
    let hs = audio::BakeHashes {
        scene: audio::bake_hash_scene(),
        material: audio::bake_hash_materials(hmat),
        settings: audio::bake_hash_settings(refl_p, path_p),
    };
    // The growable blob (the demo's idiom — bake_save reports 0 on a
    // BufferTooSmall; there is no size-query API).
    var blob: u8[>..] = [];
    blob.resize(256 * 1024, 0);
    var n = audio::bake_save_hashes(gbatch, hs, blob[..]);
    var tries: i64 = 0;
    while n == 0 && tries < 8 {
        blob.resize(blob.len * 2, 0);
        n = audio::bake_save_hashes(gbatch, hs, blob[..]);
        tries = tries + 1;
    }
    check("bake_save_hashes", n > 48);
    let lbatch = audio::bake_load(pctx, blob[0..n as i64]);
    check("bake_load", lbatch != 0);
    let hr = audio::bake_hashes(lbatch);
    check("hash round-trip exact",
          hr.scene == hs.scene && hr.material == hs.material
              && hr.settings == hs.settings);
    check("fresh not stale", !audio::bake_is_stale(lbatch, hs));
    var stale = hs;
    stale.scene = hs.scene + 1;
    check("scene change flags stale", audio::bake_is_stale(lbatch, stale));
    check("zeros never stale",
          !audio::bake_is_stale(lbatch, audio::BakeHashes { .. }));

    // --- the runtime combination (the bake selection) ----------------------
    // The attach is committed immediately (sim_add_baked); the direct
    // path is pure raycasting — its goldens hold EXACTLY with the
    // baked field attached, and the reflections dimensions ride the
    // sim's params, never the baked layer (ADR-15 §13).
    audio::sim_add_baked(sim, lbatch);
    audio::source_set(sim, src, vec3<f32> { 0.0, 1.5, -5.0 });
    audio::sim_commit(sim);
    audio::sim_run_direct(sim);
    let blocked2 = audio::direct_outputs(sim, src);
    check("occlusion blocked unchanged (baked attached)",
          blocked2.occlusion == 0.0);
    check("direct goldens exact-equal (baked attached)",
          blocked2.distance_attenuation == blocked.distance_attenuation
              && blocked2.air_absorption.x == blocked.air_absorption.x
              && blocked2.air_absorption.y == blocked.air_absorption.y
              && blocked2.air_absorption.z == blocked.air_absorption.z
              && blocked2.directivity == blocked.directivity);
    audio::source_set(sim, src, vec3<f32> { 0.0, 1.5, 5.0 });
    audio::sim_commit(sim);
    audio::sim_run_direct(sim);
    let clear2 = audio::direct_outputs(sim, src);
    check("occlusion clear unchanged (baked attached)",
          clear2.occlusion == 1.0
              && clear2.distance_attenuation == clear.distance_attenuation
              && clear2.air_absorption.x == clear.air_absorption.x
              && clear2.directivity == clear.directivity);
    audio::source_set(sim, src, vec3<f32> { 0.0, 1.5, -5.0 });
    audio::sim_commit(sim);
    audio::sim_run_reflections(sim);
    let refl2 = audio::reflections_outputs(sim, src);
    check("reflections shape unchanged (baked attached)",
          refl2.valid && refl2.num_channels == 4 && refl2.ir_size == 48000);

    // The teardown (the demo's order): the batches die here — the
    // attached batch rides the sim's commit, not a strong reference
    // (the demo destroys it ASan-clean). The scene/sim ride the shared
    // ctx (no sim_destroy exists; the ctx dies at process exit).
    audio::probe_destroy(gbatch);
    audio::probe_destroy(lbatch);
}

// --- D. the ambisonic bed rotation --------------------------------------------
// FRESH decode handles (the decode effect carries convolution state —
// 231's single-Apply semantics), the demo's own bed field, decoded
// against the identity basis vs the camera's 270-degree yaw — the L/R
// energy ordering flips (the demo's dom=r -> dom=l story; ORDERING
// only, ADR-15 §3 — the phonon render path's golden convention). The
// margins are conservative against the measured ratios (header D).
fn part_bed() {
    let pctx = audio::spatial_context();
    if pctx == 0 {
        // The fallback: the oriented decode refuses explicitly
        // (231's contract).
        var field: f32[4096] = [0.0; 4096];
        fill_bed_fixture(field, false);
        var out: f32[2048] = [0.0; 2048];
        var orient: f32[9] = [1.0, 0.0, 0.0,
                              0.0, 1.0, 0.0,
                              0.0, 0.0, -1.0];
        check("fb: bed decode NoBackend",
              audio::reverb_decode_ex(0, field, out, orient)
              == audio::Status.NoBackend);
        return;
    }
    // Three fresh handles (each decode is one Apply from zero state,
    // so the measurements are directly comparable).
    let rev_id = audio::reverb_create(pctx, 48000, 1024, 1.0, 1);
    let rev_rot = audio::reverb_create(pctx, 48000, 1024, 1.0, 1);
    let rev_omni = audio::reverb_create(pctx, 48000, 1024, 1.0, 1);
    check("bed: decode handles",
          rev_id != 0 && rev_rot != 0 && rev_omni != 0);
    var field: f32[4096] = [0.0; 4096];
    fill_bed_fixture(field, false);
    var omni: f32[4096] = [0.0; 4096];
    fill_bed_fixture(omni, true);
    // The identity basis: right=(1,0,0), up=(0,1,0), ahead=(0,0,-1)
    // (right x up = -ahead — 231's convention; the demo's spawn basis,
    // its headless readout measuring dom=r at this exact field).
    var ident: f32[9] = [1.0, 0.0, 0.0,
                         0.0, 1.0, 0.0,
                         0.0, 0.0, -1.0];
    // The camera's 270-degree yaw (right-hand rule about +y from the
    // spawn forward): right=(0,0,1), ahead=(1,0,0) — the measured
    // dominance flip (the 180-degree basis keeps the weak r; the
    // commit records the measurement).
    var yaw270: f32[9] = [0.0, 0.0, 1.0,
                          0.0, 1.0, 0.0,
                          1.0, 0.0, 0.0];
    var out_id: f32[2048] = [0.0; 2048];
    var out_rot: f32[2048] = [0.0; 2048];
    var out_omni: f32[2048] = [0.0; 2048];
    check("bed: identity decode",
          audio::reverb_decode_ex(rev_id, field, out_id, ident)
          == audio::Status.Ok);
    check("bed: rotated decode",
          audio::reverb_decode_ex(rev_rot, field, out_rot, yaw270)
          == audio::Status.Ok);
    check("bed: omni decode",
          audio::reverb_decode_ex(rev_omni, omni, out_omni, ident)
          == audio::Status.Ok);
    // The L/R energies (planar: 0=L, 1=R — the demo's readout shape).
    let e_li = energy_at(out_id, 0, 1024);
    let e_ri = energy_at(out_id, 1024, 1024);
    let e_lr = energy_at(out_rot, 0, 1024);
    let e_rr = energy_at(out_rot, 1024, 1024);
    let e_lo = energy_at(out_omni, 0, 1024);
    let e_ro = energy_at(out_omni, 1024, 1024);
    // The spawn dominance: measured ~1.45 (the demo's headless
    // bed_r/bed_l energy ratio, exactly) — the 1.2 margin is
    // conservative against it.
    check("bed: identity -> right dominates", e_ri > e_li * 1.2);
    // The rotation flips the dominance: measured ~1.56 the other way.
    check("bed: rotated -> left dominates", e_lr > e_rr * 1.2);
    // The omni field stays even (measured ~1.006 — the HRTF pair's
    // symmetry anchor; the 5% band is generous).
    check("bed: omni field even",
          e_lo > e_ro * 0.95 && e_ro > e_lo * 0.95);
    // The basis rotation moves the image (231's orientation-applied
    // pattern — the decode is not orientation-blind).
    check("bed: rotation applied", max_abs_diff(out_id, out_rot) > 0.0001);
    audio::reverb_destroy(rev_id);
    audio::reverb_destroy(rev_rot);
    audio::reverb_destroy(rev_omni);
}

// --- E. the event ordering + the resource lifetimes ----------------------------
// Backend-independent (VoicePlayed is pushed by the command apply,
// never the output backend — 225's silent-backend contract). Ends
// with the device uninit: the last user of the shared ctx.
fn part_events(dev: u64) {
    // The clips (the committed fixtures — the decode layer is pure +
    // backend-independent, both shapes load them).
    let shot = audio::clip_load("test/fixtures/audio/click.wav", 0, 0);
    let bed = audio::clip_load("test/fixtures/audio/clip.wav", 0, 0);
    check("clip_load fixtures", shot != 0 && bed != 0);
    print("trace clips=2");

    // --- the event ordering ------------------------------------------------
    // Two posts, shot first: the ring is FIFO with a single consumer,
    // so the VoicePlayed events arrive in post order, the request
    // token echoing the post.
    let tok_shot = audio::play_clip(dev, shot, 1.0, 1.0, false, 0);
    let tok_bed = audio::play_clip(dev, bed, 0.8, 1.0, true, 0);
    check("play posts", tok_shot != 0 && tok_bed != 0);
    var n_events: i32 = 0;
    var first_req: u64 = 0;
    var second_req: u64 = 0;
    var v_shot: u64 = 0;
    var v_bed: u64 = 0;
    var spins: i32 = 0;
    while n_events < 2 && spins < 5000 {
        let ev = audio::poll_event(dev);
        match ev {
            VoicePlayed pe => {
                if n_events == 0 {
                    first_req = pe.request;
                    v_shot = pe.voice;
                } else {
                    second_req = pe.request;
                    v_bed = pe.voice;
                }
                n_events = n_events + 1;
            },
            _ => {},   // None / Underrun / Notification: not asserted
        }
        if n_events < 2 { sleep(0.001); }
        spins = spins + 1;
    }
    check("2 voice_played events", n_events == 2);
    check("event order == post order",
          first_req == tok_shot && second_req == tok_bed);
    check("voices live + distinct",
          v_shot != 0 && v_bed != 0 && v_shot != v_bed);
    print("trace events=2");

    // The looping bed voice is active by construction (it never ends
    // naturally); the one-shot's state is timing — not asserted.
    check("looping voice active", audio::voice_active(dev, v_bed) == 1);

    // --- the lifetimes -----------------------------------------------------
    check("stop both",
          audio::stop_voice(dev, v_shot) && audio::stop_voice(dev, v_bed));
    var g2: i32 = 0;
    while (audio::voice_active(dev, v_shot) > 0
           || audio::voice_active(dev, v_bed) > 0) && g2 < 5000 {
        sleep(0.001);
        g2 = g2 + 1;
    }
    check("voices stopped",
          audio::voice_active(dev, v_shot) <= 0
              && audio::voice_active(dev, v_bed) <= 0);
    print("trace stop-applied");

    // No drops on the trace's bounded posts (the ring never swallowed).
    check("no events dropped", audio::device_events_dropped(dev) == 0);

    // The clip outlived every voice (the contract's clause (i): every
    // queued play applied AND every voice finished or its stop applied)
    // — free it, then free it again (the double-free is safe: the
    // second call reads false).
    check("clip_free shot", audio::clip_free(shot));
    check("clip_free bed", audio::clip_free(bed));
    check("clip_free double-safe", !audio::clip_free(shot));

    // The device dies last (every pctx user finished — the shared ctx
    // belongs to the device's worker; it is NEVER shut down here, the
    // demo's rule). The post-uninit refusals: dead handles on the
    // posting side + the idempotent second uninit (no crash).
    audio::device_uninit(dev);
    check("play refused after uninit",
          audio::play_clip(dev, 0, 1.0, 1.0, false, 0) == 0);
    check("poll None after uninit",
          audio::poll_event(dev) == audio::DeviceEvent.None);
    check("stop refused after uninit", !audio::stop_voice(dev, 1));
    audio::device_uninit(dev);
    print("trace lifetimes-clean");
}

fn main() {
    let dev = part_device();
    part_spatial();
    part_bed();
    part_events(dev);
    print("trace ok");
}