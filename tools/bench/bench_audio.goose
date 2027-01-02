// M9-T8 audio benchmark — the R-AUDIO-16 budget + PLAN M9-T8's work
// items ("benchmark source counts, HRTF/propagation quality tiers,
// bake-vs-runtime costs, streaming memory, callback latency, and
// worker queue depth on Linux"), measured.
//
// The harness is STANDALONE audio (the 91_audio_trace pattern: no
// engine::init — no Vulkan, no window, no display): the audio module
// runs on its own, so the bench is pure CPU and CI-able on any host.
// Both backend shapes run: the phonon shape (tools/steamaudio present)
// measures the real spatialization path; the fallback shape skips the
// phonon parts (reported as skipped — the device/ring parts run on
// both). The shape is read from audio::spatial_context() (the demo's
// discriminator — nonzero iff the phonon backend compiled in).
//
// The ONE-CONTEXT contract (ADR-15 §15): the bench NEVER calls
// audio::init() — the phonon context comes from device_spatial_attach
// (the worker creates it, the HRTF with it) and the scene/sim/bake/
// reverb surface rides it via spatial_context() (the demo's pattern).
// The shared ctx is never shut down and the scene is never destroyed
// (they die at process exit); the bench owns the DEVICE (uninit) and
// the clips (free).
//
// The measurement (PLAN M9-T8 + R-AUDIO-16's budget — "spatialization
// + mixing shall fit <= 2 ms CPU per frame for 32 active sources on a
// 2020-class x86-64 desktop at 48 kHz"):
//
//   A. Source-count scaling (N = 1/8/16/32): the per-frame cost of the
//      three spatialization components, timed directly on the bench
//      thread (the same code the audio thread runs):
//        - propagation: sim_run_direct over N sources in the room
//          (the GAME-thread cost per ADR-15 §5 — reported as context,
//          not inside the audio-thread budget);
//        - HRTF render: render_binaural per voice (the audio thread's
//          spatialization — phonon_render_hook calls the same phonon
//          binaural render per voice per callback);
//        - decode: reverb_decode_ex (the ambisonic bed's per-block
//          cost).
//      The budget verdict: the HRTF render summed over 32 voices vs
//      2 ms. The mixer's fixed per-callback cost (eng_mix_render's
//      stereo loop over <= 64 voices) is structural and small; the
//      end-to-end part (G) is the feasibility signal (underruns).
//
//   B. Propagation quality tiers (the sim params ARE the tiers —
//      eng_audio_sim_params' budgets): low (order 0 / 32 rays / 4
//      bounces), default (1 / 100 / 8 — the ADR-15 spike defaults),
//      high (2 / 400 / 16). sim_run_direct + sim_run_reflections wall
//      times per tier at N = 8 sources.
//
//   C. Bake-vs-runtime: probe_generate + bake_reflections (one-shot,
//      the offline cost) vs sim_run_reflections (the per-tick runtime
//      cost, part B's tier rows) — the amortization story (the editor
//      bakes offline; the runtime path trades the bake for a per-tick
//      reflection sim).
//
//   E. Worker queue depth (R-AUDIO-13/16's bounded queues): a command
//      burst posts until the ring refuses (ERR_FULL at post — the ring
//      never grows, the post never blocks); an event burst overflows
//      the event ring (drop-newest + the events_dropped counter); the
//      drain is bounded (poll until None).
//
//   F. Callback latency: post -> VoicePlayed visibility (the command
//      ring's drain hop + the event ring's push). The null backend is
//      timer-paced (the period is frame_size/sample_rate ~ 21.3 ms at
//      the bench's format), so the latency is the drain wait — the
//      audible latency's other half (the clip's own buffer) is not
//      measurable headless. K samples, mean/p50/p95.
//
//   G. Device end-to-end (the feasibility signal): N spatial sources
//      (the registry pool is 32 — the budget point) playing looping
//      clips on a silent device for --e2e-ms wall ms: frames_rendered
//      / wall (the effective rate — ~sample_rate when keeping up),
//      underruns (the audio thread fell behind — the budget's failure
//      signal), events_dropped.
//
// Streaming memory (PLAN M9-T8's "streaming memory") is NOT here: the
// stream surface (eng_stream — R-AUDIO-9's long-form format) is C-only
// (no Goose binding; a deliberate M9-T2 scoping — the module binds what
// games use), so its bounded-residency measurement lives with the
// native bench (tools/bench/bench_audio_native.c — the malloc-window +
// RSS parts, recorded in docs/perf/m9-t8.md).
//
// Modes: headless always (no engine::init — no window path exists).
// The run is deterministic in SHAPE (the positions/params are fixed);
// the TIMES are wall-clock measurements (host-dependent — the results
// doc records the representative run, like docs/perf/m7-t2.md; no
// timing golden).
//
// Flags (unknown flags are ignored):
//   --json=PATH    write the machine-readable results (default
//                  build/bench-m9-t8.json)
//   --e2e-ms=N     part G's wall duration per N (default 2000)
//   --skip-bake    skip part C (the bake is the slowest part)
//   --skip-tiers   skip part B (the high tier is the slowest)
//   --skip-e2e     skip part G (the device end-to-end)
//
// Exit 0 on success; 1 on a setup refusal or a JSON write failure.

import engine from "../..";
import engine.audio;
import engine.scene;
import os;

extern fn eng_now_ns() -> u64 = "eng_now_ns";

// --- constants -------------------------------------------------------------------

const SAMPLE_RATE: i32 = 48000;   // R-AUDIO-16's budget format
const FRAME_SIZE: i32 = 1024;     // the engine's standard frame
const BUDGET_MS:  f64 = 2.0;      // R-AUDIO-16: 32 sources <= 2 ms/frame

// The bench room (the demo's box room, minus the partition): 12x12 m
// floor, 3 m walls at x/z = +-6. The propagation scene (parts A/B/C).
const ROOM_HALF: f32 = 6.0;
const WALL_H:   f32 = 3.0;

// --- helpers (bench.goose's pattern) ------------------------------------------------

fn arg_val(arg: const u8[:], key: const u8[:]) -> i64 {
    if arg.len <= key.len + 1 { return -1; }
    var i: i64 = 0;
    while i < key.len {
        if arg[i] != key[i] { return -1; }
        i += 1;
    }
    if arg[key.len] != 61 { return -1; } // '='
    var n: i64 = 0;
    var k = key.len + 1;
    while k < arg.len {
        let c = arg[k] as i64 - 48;
        if c < 0 || c > 9 { return -1; }
        n = n * 10 + c;
        k += 1;
    }
    return n;
}

fn arg_prefix(arg: const u8[:], key: const u8[:]) -> bool {
    if arg.len < key.len { return false; }
    var i: i64 = 0;
    while i < key.len {
        if arg[i] != key[i] { return false; }
        i += 1;
    }
    return true;
}

// Insertion sort (the sample arrays are small).
fn sort_f64(a: f64[>..]&) {
    var i: i64 = 1;
    while i < a.len {
        let v = a[i];
        var j = i - 1;
        while j >= 0 && a[j] > v {
            a[j + 1] = a[j];
            j -= 1;
        }
        a[j + 1] = v;
        i += 1;
    }
}

// Percentile of a SORTED array (nearest-rank).
fn pct(sorted: f64[:], p: f64) -> f64 {
    if sorted.len == 0 { return 0.0; }
    var i = (p * (sorted.len - 1.0) + 0.5) as i64;
    if i < 0 { i = 0; }
    if i >= sorted.len { i = sorted.len - 1; }
    return sorted[i];
}

// Fixed-3-decimal JSON number (bench.goose's — str() on an f64 is
// precision-dependent; the bench pins the shape).
fn jnum(x: f64) -> u8[>..] {
    var scaled = (x * 1000.0 + 0.0000001) as i64;
    if scaled < 0 { scaled = 0; }
    let ip = scaled / 1000;
    let fp = scaled % 1000;
    var out: u8[>..] = [];
    let head = str(ip);
    for b in 0..head.len { out.push(head[b]); }
    out.push(46); // '.'
    let d2 = str(fp / 100);
    let d1 = str((fp / 10) % 10);
    let d0 = str(fp % 10);
    for b in 0..d2.len { out.push(d2[b]); }
    for b in 0..d1.len { out.push(d1[b]); }
    for b in 0..d0.len { out.push(d0[b]); }
    return out;
}

fn jpush(buf: u8[>..]&, s: const u8[:]) {
    for b in 0..s.len { buf.push(s[b]); }
}

fn jkey(buf: u8[>..]&, k: const u8[:], v: f64) {
    jpush(buf, "\"");
    jpush(buf, k);
    jpush(buf, "\": ");
    jpush(buf, jnum(v));
}

fn jkey_i(buf: u8[>..]&, k: const u8[:], v: i64) {
    jpush(buf, "\"");
    jpush(buf, k);
    jpush(buf, "\": ");
    jpush(buf, str(v));
}

fn jkey_b(buf: u8[>..]&, k: const u8[:], v: bool) {
    jpush(buf, "\"");
    jpush(buf, k);
    jpush(buf, "\": ");
    jpush(buf, if v { "true" } else { "false" });
}

fn now_ms() -> f64 {
    return eng_now_ns() / 1e6;
}

// --- the room (the demo's box geometry, audio meshes only) -----------------------

/// One room box: the demo's add_box (8 corner verts, 6 double-sided
/// quads -> 48 tris, one material index per tri). Returns the mesh
/// handle (0 on refusal).
/// Example:
///     let m = room_box(scene, vec3<f32> { 0.0, -0.25, 0.0 },
///                      vec3<f32> { 6.2, 0.25, 6.2 }, mats);
fn room_box(scene: u64, c: vec3<f32>, h: vec3<f32>,
            mats: const f32[:]) -> u64 {
    var verts: f32[24] = [
        c.x - h.x, c.y - h.y, c.z - h.z,   // 0
        c.x + h.x, c.y - h.y, c.z - h.z,   // 1
        c.x + h.x, c.y + h.y, c.z - h.z,   // 2
        c.x - h.x, c.y + h.y, c.z - h.z,   // 3
        c.x - h.x, c.y - h.y, c.z + h.z,   // 4
        c.x + h.x, c.y - h.y, c.z + h.z,   // 5
        c.x + h.x, c.y + h.y, c.z + h.z,   // 6
        c.x - h.x, c.y + h.y, c.z + h.z,   // 7
    ];
    let quads: i32[24] = [
        0, 1, 2, 3,   // -z
        5, 4, 7, 6,   // +z
        4, 0, 3, 7,   // -x
        1, 5, 6, 2,   // +x
        4, 5, 1, 0,   // -y
        3, 2, 6, 7,   // +y
    ];
    var tris: i32[>..] = [];
    var ids: i32[>..] = [];
    var q: i64 = 0;
    while q < 6 {
        let a = quads[q * 4];
        let b = quads[q * 4 + 1];
        let d = quads[q * 4 + 2];
        let e = quads[q * 4 + 3];
        tris.push(a); tris.push(b); tris.push(d);
        tris.push(a); tris.push(d); tris.push(e);
        tris.push(d); tris.push(b); tris.push(a);   // reversed
        tris.push(e); tris.push(d); tris.push(a);   // reversed
        ids.push(0); ids.push(0); ids.push(0); ids.push(0);
        q += 1;
    }
    return audio::mesh_add(scene, verts, tris, mats, ids);
}

/// The bench room: floor + 4 walls (5 boxes, the demo's dims). The
/// material is the default (the demo's drywall-ish spike values).
/// Returns the scene (0 on refusal). The scene rides the shared ctx's
/// life (the one-context contract — no teardown).
/// Example:
///     let sc = build_room(pctx);
fn build_room(ctx: u64) -> u64 {
    let scene = audio::scene_create(ctx);
    if scene == 0 { return 0; }
    var mats: f32[7] = audio::material_data(audio::Material { .. });
    // Floor: 12x12, 0.5 m thick below y=0.
    if room_box(scene, vec3<f32> { 0.0, -0.25, 0.0 },
                vec3<f32> { 6.2, 0.25, 6.2 }, mats) == 0 {
        return 0;
    }
    // The four 3 m walls at x/z = +-6.
    if room_box(scene, vec3<f32> { 0.0, WALL_H / 2.0, -ROOM_HALF },
                vec3<f32> { 6.2, WALL_H / 2.0, 0.1 }, mats) == 0 ||
       room_box(scene, vec3<f32> { 0.0, WALL_H / 2.0, ROOM_HALF },
                vec3<f32> { 6.2, WALL_H / 2.0, 0.1 }, mats) == 0 ||
       room_box(scene, vec3<f32> { -ROOM_HALF, WALL_H / 2.0, 0.0 },
                vec3<f32> { 0.1, WALL_H / 2.0, 6.2 }, mats) == 0 ||
       room_box(scene, vec3<f32> { ROOM_HALF, WALL_H / 2.0, 0.0 },
                vec3<f32> { 0.1, WALL_H / 2.0, 6.2 }, mats) == 0 {
        return 0;
    }
    audio::scene_commit(scene);
    return scene;
}

/// A deterministic source position for index i (a lattice spread over
/// the room's interior, some near the walls so the ray casts vary).
/// Example:
///     let p = bench_source_pos(7);
fn bench_source_pos(i: i64) -> vec3<f32> {
    let x = (((i * 37) % 9) - 4) as f32;
    let z = (((i * 53) % 9) - 4) as f32;
    let y = 0.8 + ((i * 7) % 3) as f32 * 0.6;
    return vec3<f32> { x, y, z };
}

// --- part A: source-count scaling --------------------------------------------------

/// Part A: the three spatialization components at N sources. The HRTF
/// + decode timings are N-independent (per-voice/per-block constants —
/// the budget sums the HRTF over 32); the propagation is measured per
/// N (the sim's per-source cost). `out` receives the JSON rows.
/// Example:
///     part_scaling(pctx, scene, out);
fn part_scaling(ctx: u64, scene: u64, out: u8[>..]&) {
    let ns: i64[4] = [1, 8, 16, 32];
    let runs: i64 = 20;   // propagation runs per N
    let hrtf_runs: i64 = 50;
    // The listener at the room's center, eye height.
    let lis = audio::Listener {
        pos: vec3<f32> { 0.0, 1.6, 0.0 }, .. };
    // The HRTF + decode handles (the shared ctx — the same one the
    // device's worker renders on).
    let fx = audio::effects_create(ctx, SAMPLE_RATE, FRAME_SIZE);
    let rev = audio::reverb_create(ctx, SAMPLE_RATE, FRAME_SIZE, 1.0, 1);
    var input: f32[1024] = [0.0; 1024];
    var i: i64 = 0;
    while i < 1024 {
        input[i] = ((i * 17) % 100) / 100.0 - 0.5;
        i += 1;
    }
    var out_buf: f32[2048] = [0.0; 2048];
    var orient: f32[9] = [1.0, 0.0, 0.0,
                          0.0, 1.0, 0.0,
                          0.0, 0.0, -1.0];
    var field: f32[4096] = [0.0; 4096];
    i = 0;
    while i < 1024 {
        field[3 * 1024 + i] = input[i];   // the X channel (the bed shape)
        i += 1;
    }
    var n_i: i64 = 0;
    while n_i < 4 {
        let n = ns[n_i];
        // The sim over N sources (the sources budget = N — the budget
        // point's own ceiling).
        var sp = audio::SimParams { .. };
        sp.max_num_sources = n as i32;
        let sim = audio::sim_create_ex(ctx, scene, 1, sp);
        if sim == 0 {
            print("  scaling: sim_create refused at N=", n,
                  " — row skipped");
            n_i += 1;
            continue;
        }
        audio::set_listener(sim, lis);
        var k: i64 = 0;
        while k < n {
            let s = audio::source_create(sim);
            if s == 0 { break; }
            audio::source_set(sim, s, bench_source_pos(k));
            k += 1;
        }
        audio::sim_commit(sim);
        // Warm one run (the first commit's setup), then measure.
        audio::sim_run_direct(sim);
        let t0 = now_ms();
        k = 0;
        while k < runs {
            audio::sim_run_direct(sim);
            k += 1;
        }
        let direct_ms = (now_ms() - t0) / runs;
        // The HRTF render (per voice per frame — the audio thread's
        // spatialization cost; the same phonon call the hook makes).
        let h0 = now_ms();
        k = 0;
        while k < hrtf_runs {
            audio::render_binaural(fx, vec3<f32> { -1.0, 0.0, 0.0 },
                                   1.0, input, out_buf);
            k += 1;
        }
        let hrtf_us = (now_ms() - h0) * 1000.0 / hrtf_runs;
        // The decode (the bed's per-block cost, order 1).
        let d0 = now_ms();
        k = 0;
        while k < hrtf_runs {
            audio::reverb_decode_ex(rev, field, out_buf, orient);
            k += 1;
        }
        let decode_us = (now_ms() - d0) * 1000.0 / hrtf_runs;
        print("  scaling: N=", n, " direct=", direct_ms,
              " ms/run (",
              direct_ms * 1000.0 / (n * runs),
              " us/source) hrtf=", hrtf_us,
              " us/voice decode=", decode_us, " us/block");
        jpush(out, "    { ");
        jkey_i(out, "n", n);
        jpush(out, ", ");
        jkey(out, "direct_ms", direct_ms);
        jpush(out, ", ");
        jkey(out, "per_source_us",
             direct_ms * 1000.0 / (n * runs));
        jpush(out, ", ");
        jkey(out, "hrtf_us_per_voice", hrtf_us);
        jpush(out, ", ");
        jkey(out, "decode_us_per_block", decode_us);
        jpush(out, " }");
        if n_i < 3 { jpush(out, ","); }
        jpush(out, "\n");
        // The sources die with the sim; there is no sim_destroy (the
        // sim rides the shared ctx's life — the one-context contract).
        n_i += 1;
    }
    audio::effects_destroy(fx);
    audio::reverb_destroy(rev);
}

// --- part B: propagation quality tiers ---------------------------------------------

/// Part B: the sim params ARE the quality tiers (eng_audio_sim_params'
/// budgets). Three tiers at N = 8 sources: sim_run_direct +
/// sim_run_reflections wall times. The reflections run is the expensive
/// one (the IR generation); the direct run is the per-tick path.
/// Example:
///     part_tiers(pctx, scene, out);
fn part_tiers(ctx: u64, scene: u64, out: u8[>..]&) {
    let n: i64 = 8;
    let runs: i64 = 10;
    let lis = audio::Listener {
        pos: vec3<f32> { 0.0, 1.6, 0.0 }, .. };
    // The three tiers inline (a dynamic array of slices is not a
    // Goose shape — one block per tier, the same body).
    var t_i: i64 = 0;
    while t_i < 3 {
        var p = audio::SimParams { .. };
        var name: const u8[:] = "low";
        var order: i32 = 0;
        var rays: i32 = 32;
        var bounces: i32 = 4;
        if t_i == 1 {
            name = "default"; order = 1; rays = 100; bounces = 8;
        }
        if t_i == 2 {
            name = "high"; order = 2; rays = 400; bounces = 16;
        }
        p.max_order = order;
        p.max_num_rays = rays;
        p.num_bounces = bounces;
        let sim = audio::sim_create_ex(ctx, scene, 1, p);
        if sim == 0 {
            print("  tiers: sim_create refused at tier ", name);
            t_i += 1;
            continue;
        }
        audio::set_listener(sim, lis);
        var k: i64 = 0;
        while k < n {
            let s = audio::source_create(sim);
            if s == 0 { break; }
            audio::source_set(sim, s, bench_source_pos(k));
            k += 1;
        }
        audio::sim_commit(sim);
        // Warm + measure the direct run.
        audio::sim_run_direct(sim);
        let t0 = now_ms();
        k = 0;
        while k < runs {
            audio::sim_run_direct(sim);
            k += 1;
        }
        let direct_ms = (now_ms() - t0) / runs;
        // Warm + measure the reflections run (the IR generation).
        audio::sim_run_reflections(sim);
        let r0 = now_ms();
        k = 0;
        while k < runs {
            audio::sim_run_reflections(sim);
            k += 1;
        }
        let refl_ms = (now_ms() - r0) / runs;
        print("  tiers: ", name, " (order ", order, " rays ", rays,
              " bounces ", bounces, ") direct=", direct_ms,
              " ms reflections=", refl_ms, " ms");
        jpush(out, "    { ");
        jpush(out, "\"name\": \"");
        jpush(out, name);
        jpush(out, "\"");
        jpush(out, ", ");
        jkey_i(out, "order", order);
        jpush(out, ", ");
        jkey_i(out, "rays", rays);
        jpush(out, ", ");
        jkey_i(out, "bounces", bounces);
        jpush(out, ", ");
        jkey(out, "direct_ms", direct_ms);
        jpush(out, ", ");
        jkey(out, "reflections_ms", refl_ms);
        jpush(out, " }");
        if t_i < 2 { jpush(out, ","); }
        jpush(out, "\n");
        t_i += 1;
    }
}

// --- part C: bake-vs-runtime -------------------------------------------------------

struct BakeResult {
    bake_ms:  f64,
    probes:   u64,
    ok:       bool,
}

/// Part C: the offline bake (probe_generate + bake_reflections, the
/// editor's path) vs the runtime per-tick reflections sim (part B's
/// tier rows) — the amortization. ok=false on refusal.
/// Example:
///     let r = part_bake(pctx, scene);
fn part_bake(ctx: u64, scene: u64) -> BakeResult {
    let batch = audio::probe_batch_create(ctx);
    if batch == 0 { return BakeResult { 0.0, 0, false }; }
    // The grid over the room (the trace test's calibrated shape).
    let np = audio::probe_generate(batch, scene,
                                   vec3<f32> { -5.0, 0.0, -5.0 },
                                   vec3<f32> { 5.0, 3.0, 5.0 },
                                   2.5, 1.5);
    if np == 0 {
        audio::probe_destroy(batch);
        return BakeResult { 0.0, 0, false };
    }
    audio::probe_commit(batch);
    var p = audio::ReflectionsBakeParams { num_rays: 64, .. };
    let t0 = now_ms();
    let st = audio::bake_reflections(batch, scene, p);
    let bake_ms = now_ms() - t0;
    if st != audio::Status.Ok {
        print("  bake: bake_reflections refused (", st, ")");
        audio::probe_destroy(batch);
        return BakeResult { 0.0, 0, false };
    }
    print("  bake: ", np, " probes baked in ", bake_ms, " ms");
    audio::probe_destroy(batch);
    return BakeResult { bake_ms, np, true };
}

// --- part E: worker queue depth ----------------------------------------------------

struct QueueResult {
    accepted: i64,
    dropped:  i64,
    drained:  i64,
}

/// Part E: the bounded queues (R-AUDIO-13/16). The command burst posts
/// play_clip until the ring refuses (ERR_FULL at post — never blocks,
/// never grows); the event burst overflows the event ring (drop-newest
/// + the counter); the drain is bounded.
/// Example:
///     let r = part_queue(dev, clip);
fn part_queue(dev: u64, clip: u64) -> QueueResult {
    // The command burst: post until the ring refuses. The click is
    // short (0.25 s) so the voice pool recycles during the burst.
    var posts: i64 = 0;
    var ok_posts: i64 = 0;
    var i: i64 = 0;
    while i < 300 {
        let tok = audio::play_clip(dev, clip, 0.5, 1.0, false, 0);
        posts += 1;
        if tok != 0 { ok_posts += 1; }
        i += 1;
    }
    print("  queue: cmd burst ", ok_posts, "/", posts,
          " posts accepted (ring cap 64 — ERR_FULL past it)");
    // Let the audio thread apply + push the events (the ring is 64 —
    // the burst overflows it; drop-newest counts).
    sleep(0.15);
    let dropped = audio::device_events_dropped(dev) as i64;
    // The bounded drain: poll until None (the ring holds <= 64).
    var drained: i64 = 0;
    i = 0;
    while i < 256 {
        match audio::poll_event(dev) {
            VoicePlayed vp => { drained += 1; },
            Underrun ur => { drained += 1; },
            Notification nt => { drained += 1; },
            None => { break; },
        }
        i += 1;
    }
    print("  queue: events_dropped=", dropped, " drained=", drained,
          " (bounded — the ring never grows)");
    return QueueResult { ok_posts, dropped, drained };
}

// --- part F: callback latency ------------------------------------------------------

struct LatencyResult {
    mean: f64,
    p50:  f64,
    p95:  f64,
    n:    i64,
}

/// Part F: the post -> VoicePlayed latency (the command ring's drain
/// hop + the event ring's push). K samples; the null backend is
/// timer-paced, so the latency is the drain wait (uniform over the
/// period).
/// Example:
///     let r = part_latency(dev, clip);
fn part_latency(dev: u64, clip: u64) -> LatencyResult {
    // Settle: part E's burst left up to 64 short clicks playing (the
    // voice pool is 64). A full pool makes eng_mix_play refuse (no
    // VoicePlayed echo), so wait the click length out before measuring.
    sleep(0.3);
    let k: i64 = 12;
    var samples: f64[>..] = [];
    var i: i64 = 0;
    while i < k {
        let t0 = now_ms();
        let tok = audio::play_clip(dev, clip, 0.3, 1.0, false, 0);
        if tok == 0 {
            i += 1;
            continue;   // the ring was full — skip the sample
        }
        // Poll until the token echoes (bounded: ~2 s). The sleep is
        // 1 ms (the trace test's proven value): a tighter poll
        // near-busy-loops and starves the null backend's timer thread,
        // delaying the very drain this measures.
        var spins: i64 = 0;
        var hit = false;
        while spins < 2000 {
            match audio::poll_event(dev) {
                VoicePlayed vp => {
                    if vp.request == tok { hit = true; }
                },
                _ => {},
            }
            if hit { break; }
            sleep(0.001);
            spins += 1;
        }
        if hit {
            samples.push(now_ms() - t0);
        }
        i += 1;
    }
    sort_f64(samples);
    var mean = 0.0;
    var s_i: i64 = 0;
    while s_i < samples.len {
        mean += samples[s_i];
        s_i += 1;
    }
    if samples.len > 0 { mean = mean / samples.len; }
    let p50 = pct(samples, 0.5);
    let p95 = pct(samples, 0.95);
    print("  latency: post -> VoicePlayed mean=", mean, " p50=", p50,
          " p95=", p95, " ms (n=", samples.len, ")");
    return LatencyResult { mean, p50, p95, samples.len };
}

// --- part G: device end-to-end -----------------------------------------------------

struct E2ERow {
    bound:     i64,
    frames:    u64,
    seconds:   f64,
    rate:      f64,
    underruns: i64,
    dropped:   i64,
}

/// Part G: the feasibility signal — N spatial sources (the registry
/// pool is 32: the budget point) playing looping clips on a silent
/// device for `wall_ms` wall ms. The audio thread renders N HRTF
/// voices per callback; underruns > 0 (the window's DELTA, not the
/// cumulative counter) means it fell behind real time.
///
/// Single row at the budget point: the looping voices outlive their
/// entities (registry_sweep destroys the spatial source, not the mixer
/// voice), so a second row would carry the first row's voices — one
/// clean N=32 row is the honest feasibility signal (the source-count
/// scaling is part A's job).
/// Example:
///     let r = part_e2e(dev, clip, 32, 2000);
fn part_e2e(dev: u64, clip: u64, n: i64, wall_ms: i64) -> E2ERow {
    // Settle: clear the prior phase's short clicks (the voice pool is
    // 64; part F left up to a dozen playing) so the window measures
    // ONLY this row's N looping voices.
    sleep(0.3);
    // The listener at the room's center (the HRTF direction needs it).
    let lis = audio::listener_create();
    audio::listener_set_active(lis);
    audio::listener_set_transform(lis,
                                  vec3<f32> { 0.0, 1.6, 0.0 },
                                  vec3<f32> { 0.0, 0.0, -1.0 },
                                  vec3<f32> { 0.0, 1.0, 0.0 },
                                  vec3<f32> { 0.0, 0.0, 0.0 });
    // N spatial sources on a deterministic lattice, looping clips.
    var ents: u32[>..] = [];
    var i: i64 = 0;
    while i < n {
        let e = scene::entity_new();
        if e == scene::ENTITY_NONE { break; }
        let s = audio::source_bind(e, clip);
        if s == 0 {
            scene::entity_delete(e);
            break;
        }
        var st = audio::AudioSourceState {
            pos: bench_source_pos(i), max_distance: 40.0, .. };
        audio::source_set(s, st);
        audio::play_clip(dev, clip, 0.5, 1.0, true, s);
        ents.push(e);
        i += 1;
    }
    let bound = ents.len;
    // Run: wall-paced (the device is timer-driven — the bench just
    // waits), then read the counters. The underrun counter is read as
    // a DELTA across the window (the cumulative count carries the
    // startup + part E/F bursts).
    let u0 = audio::mixer_state(dev).underruns;
    let f0 = audio::device_frames_rendered(dev);
    let t0 = now_ms();
    sleep(wall_ms / 1000.0);
    let elapsed = (now_ms() - t0) / 1000.0;
    let f1 = audio::device_frames_rendered(dev);
    let frames = f1 - f0;
    let u1 = audio::mixer_state(dev).underruns;
    let und = if u1 > u0 { u1 - u0 } else { 0 };
    let rate = frames / elapsed;
    print("  e2e: N=", bound, " frames=", frames, " rate=",
          rate / 1000.0, " kHz over ", elapsed, " s underruns=",
          und, " dropped=", audio::device_events_dropped(dev));
    // Teardown: the entities free (the registry binding releases with
    // them — the spatial source dies, though the looping voice rides
    // to device_uninit), the listener last.
    i = 0;
    while i < ents.len {
        scene::entity_delete(ents[i]);
        i += 1;
    }
    audio::listener_clear_active();
    audio::listener_destroy(lis);
    return E2ERow { bound, frames, elapsed, rate, und,
                    audio::device_events_dropped(dev) as i64 };
}

// --- main --------------------------------------------------------------------------

fn main() {
    // The flags (bench.goose's manual argv scan; the engine/settings
    // layers own the rest — this bench has no engine::init).
    var e2e_ms: i64 = 2000;
    var skip_bake = false;
    var skip_tiers = false;
    var skip_e2e = false;
    var json_override: u8[>..] = [];
    var cli: (const u8[:])[>..] = [];
    for a in args() { cli.push(a); }
    var ai: i64 = 1;
    while ai < cli.len {
        let arg = cli[ai];
        let n = arg_val(arg, "--e2e-ms");
        if n > 0 { e2e_ms = n; }
        if arg_prefix(arg, "--skip-bake") { skip_bake = true; }
        if arg_prefix(arg, "--skip-tiers") { skip_tiers = true; }
        if arg_prefix(arg, "--skip-e2e") { skip_e2e = true; }
        // --json=PATH takes any string (the digit parser rejects
        // paths): a byte-wise prefix scan into the override buffer.
        let key = "--json=";
        if arg.len > key.len {
            var pre = true;
            var bi: i64 = 0;
            while bi < key.len {
                if arg[bi] != key[bi] { pre = false; }
                bi += 1;
            }
            if pre {
                json_override.resize(0, 0);
                var k2: i64 = 0;
                while k2 < arg.len - key.len {
                    json_override.push(arg[key.len + k2]);
                    k2 += 1;
                }
            }
        }
        ai += 1;
    }

    print("M9-T8 audio bench — R-AUDIO-16 budget (", BUDGET_MS,
          " ms / 32 sources @ ", SAMPLE_RATE / 1000, " kHz)");

    // The device FIRST (the one-context contract — the attach creates
    // the phonon ctx on the worker; the bench never calls
    // audio::init()). The silent backend: the null path (the CI shape).
    let dev = audio::device_init_silent(SAMPLE_RATE, FRAME_SIZE);
    if dev == 0 {
        print("FATAL: device_init_silent failed");
        exit(1);
    }
    audio::device_start(dev);
    audio::device_spatial_attach(dev);
    // The attach guard (the demo's — the HRTF creates on the worker).
    var spins: i64 = 0;
    while !audio::device_spatial_attached(dev) && spins < 200 {
        sleep(0.01);
        spins += 1;
    }
    let pctx = audio::spatial_context();
    let phonon = pctx != 0;
    print("device: backend=",
          if audio::device_backend(dev) == audio::DEVICE_BACKEND_REAL
          { "real" } else { "null" },
          " attached=", audio::device_spatial_attached(dev),
          " shape=", if phonon { "phonon" } else { "fallback" },
          " phonon=", audio::version());

    // The room (phonon-only — the sim refuses in the fallback).
    var scene: u64 = 0;
    if phonon {
        scene = build_room(pctx);
        if scene == 0 {
            print("FATAL: build_room failed (mesh_add refused)");
            audio::device_uninit(dev);
            exit(1);
        }
    }

    // The fixture clips (the committed deterministic fixtures).
    let clip_click = audio::clip_load("test/fixtures/audio/click.wav",
                                      0, 0);
    let clip_amb = audio::clip_load("test/fixtures/audio/clip.wav",
                                    0, 0);
    if clip_click == 0 || clip_amb == 0 {
        print("FATAL: clip_load failed (fixtures missing?)");
        audio::device_uninit(dev);
        exit(1);
    }

    var out: u8[>..] = [];
    jpush(out, "{\n");
    jpush(out, "  \"bench\": \"m9-t8-audio\",\n");
    jkey_b(out, "phonon", phonon);
    jpush(out, ",\n  \"sample_rate\": ");
    jpush(out, str(SAMPLE_RATE));
    jpush(out, ",\n  \"frame_size\": ");
    jpush(out, str(FRAME_SIZE));
    jpush(out, ",\n  \"budget_ms\": ");
    jpush(out, jnum(BUDGET_MS));
    jpush(out, ",\n");

    // --- A. source-count scaling -------------------------------------------------
    print("[A] source-count scaling");
    jpush(out, "  \"scaling\": [\n");
    if phonon {
        part_scaling(pctx, scene, out);
    } else {
        print("  scaling: skipped (fallback — the sim refuses)");
        jpush(out, "    { \"skipped\": \"fallback\" }\n");
    }
    jpush(out, "  ],\n");

    // The budget verdict: the HRTF render summed over 32 voices (the
    // per-voice constant re-measured here, so the verdict is
    // independent of the scaling rows).
    if phonon {
        let fx = audio::effects_create(pctx, SAMPLE_RATE, FRAME_SIZE);
        var input: f32[1024] = [0.0; 1024];
        var out_buf: f32[2048] = [0.0; 2048];
        let runs: i64 = 50;
        var k: i64 = 0;
        while k < runs {
            audio::render_binaural(fx, vec3<f32> { -1.0, 0.0, 0.0 },
                                   1.0, input, out_buf);
            k += 1;
        }
        let t0 = now_ms();
        k = 0;
        while k < runs {
            audio::render_binaural(fx, vec3<f32> { -1.0, 0.0, 0.0 },
                                   1.0, input, out_buf);
            k += 1;
        }
        let hrtf32_ms = (now_ms() - t0) / runs * 32.0;
        audio::effects_destroy(fx);
        jpush(out, "  \"hrtf_budget\": { \"sources\": 32, ");
        jkey(out, "sum_ms", hrtf32_ms);
        jpush(out, ", ");
        jkey(out, "budget_ms", BUDGET_MS);
        jpush(out, ", ");
        jkey_b(out, "met", hrtf32_ms <= BUDGET_MS);
        jpush(out, " },\n");
        print("[A] budget: 32-voice HRTF sum = ", hrtf32_ms, " ms vs ",
              BUDGET_MS, " ms — ",
              if hrtf32_ms <= BUDGET_MS { "MET" } else { "OVER" });
    } else {
        jpush(out,
              "  \"hrtf_budget\": { \"skipped\": \"fallback\" },\n");
    }

    // --- B. propagation quality tiers --------------------------------------------
    print("[B] propagation quality tiers");
    jpush(out, "  \"tiers\": [\n");
    if phonon && !skip_tiers {
        part_tiers(pctx, scene, out);
    } else {
        print("  tiers: skipped (", if !phonon { "fallback" }
              else { "--skip-tiers" }, ")");
        jpush(out, "    { \"skipped\": true }\n");
    }
    jpush(out, "  ],\n");

    // --- C. bake-vs-runtime -------------------------------------------------------
    print("[C] bake-vs-runtime");
    jpush(out, "  \"bake\": ");
    if phonon && !skip_bake {
        let bake = part_bake(pctx, scene);
        if !bake.ok {
            jpush(out, "{ \"skipped\": \"refused\" }\n");
        } else {
            jpush(out, "{ ");
            jkey_i(out, "probes", bake.probes as i64);
            jpush(out, ", ");
            jkey(out, "bake_ms", bake.bake_ms);
            jpush(out, " }\n");
        }
    } else {
        print("  bake: skipped (", if !phonon { "fallback" }
              else { "--skip-bake" }, ")");
        jpush(out, "{ \"skipped\": true }\n");
    }
    jpush(out, ",\n");

    // --- E. worker queue depth ----------------------------------------------------
    print("[E] worker queue depth");
    jpush(out, "  \"queue\": ");
    let q = part_queue(dev, clip_click);
    jpush(out, "{ ");
    jkey_i(out, "cmd_posts_accepted", q.accepted);
    jpush(out, ", ");
    jkey_i(out, "cmd_ring_cap", 64);
    jpush(out, ", ");
    jkey_i(out, "events_dropped", q.dropped);
    jpush(out, ", ");
    jkey_i(out, "events_drained", q.drained);
    jpush(out, " }\n");
    jpush(out, ",\n");

    // --- F. callback latency ------------------------------------------------------
    print("[F] callback latency");
    jpush(out, "  \"latency\": ");
    let lat = part_latency(dev, clip_click);
    jpush(out, "{ ");
    jkey(out, "mean_ms", lat.mean);
    jpush(out, ", ");
    jkey(out, "p50_ms", lat.p50);
    jpush(out, ", ");
    jkey(out, "p95_ms", lat.p95);
    jpush(out, ", ");
    jkey_i(out, "n", lat.n);
    jpush(out, " }\n");
    jpush(out, ",\n");

    // --- G. device end-to-end -----------------------------------------------------
    // Single row at the budget point (N=32): the looping voices outlive
    // their entities, so a second row would carry the first's — the
    // source-count scaling is part A's job, this is the feasibility
    // signal at the budget.
    print("[G] device end-to-end");
    jpush(out, "  \"endtoend\": [\n");
    if !skip_e2e {
        let row = part_e2e(dev, clip_amb, 32, e2e_ms);
        jpush(out, "    { ");
        jkey_i(out, "n", row.bound);
        jpush(out, ", ");
        jkey_i(out, "frames", row.frames as i64);
        jpush(out, ", ");
        jkey(out, "seconds", row.seconds);
        jpush(out, ", ");
        jkey(out, "rate_hz", row.rate);
        jpush(out, ", ");
        jkey_i(out, "underruns", row.underruns);
        jpush(out, ", ");
        jkey_i(out, "events_dropped", row.dropped);
        jpush(out, " }\n");
    } else {
        print("  e2e: skipped (--skip-e2e)");
        jpush(out, "    { \"skipped\": true }\n");
    }
    jpush(out, "  ]\n");
    jpush(out, "}\n");

    // The teardown (the one-context contract): the bench owns the
    // DEVICE (uninit joins the worker) + the clips (free). The shared
    // phonon ctx + the scene ride the process's life — never shut
    // down here (the demo's discipline, ADR-15 §15).
    audio::device_uninit(dev);
    audio::clip_free(clip_click);
    audio::clip_free(clip_amb);

    // The JSON write (write_file — the owned buffer). The path is
    // either the --json override (a dynamic buffer) or the default
    // (static data); §9.2 forbids rebinding a const slice across those
    // two roots, so the write is branched rather than path-rebound.
    if json_override.len > 0 {
        var ok = write_file(json_override, out);
        print("json: ", json_override, " (",
              if ok { "written" } else { "FAILED" }, ")");
        if !ok { exit(1); }
    } else {
        var ok = write_file("build/bench-m9-t8.json", out);
        print("json: build/bench-m9-t8.json (",
              if ok { "written" } else { "FAILED" }, ")");
        if !ok { exit(1); }
    }
    print("bench done");
}