// M8-T4 unit: the R-CAM-5 camera shake hooks — the ShakeState envelope
// (kick/update/offset/angles) against the documented contract:
//   A. the envelope: shake_new zeros; kick clamps negatives; amplitudes
//      stack as a max (a weak kick never shrinks, a strong one raises
//      and restarts the clock); freq/decay always take the latest kick;
//   B. the shape: t=0 offsets/angles are the documented phase values
//      (the test mirrors the module's exact expressions through the
//      same pinned kernels — exact equality); every axis stays within
//      its amplitude bound over a frame run; freq 0 is a static offset;
//   C. the decay: 0 sustains exactly; > 0 shrinks monotonically and
//      floors at 0 (decay·dt >= 1 kills the envelope in one step);
//      dt <= 0 is a no-op;
//   D. determinism (ADR-13): two states fed the same kick + 120-frame
//      update sequence are bit-identical at every frame (the envelope
//      runs on detmath::sin — the pinned kernels — and plain
//      arithmetic);
//   E. the application pattern: offsets go on a RENDER COPY — the base
//      camera is untouched and the shaken copy still builds a finite
//      view.
//
// Pure Goose, no window, no Vulkan. Deterministic stdout vs. expected.txt.
import engine from "../../..";
import engine.camera;
import engine.detmath;
import std;
import vec;

// The envelope's phase constant (camera.goose's SHAKE_TAU — mirrored
// here so the test pins the formula, not the module's name; the same
// literal gives the same double everywhere).
const TEST_TAU: f64 = 6.283185307179586;

fn near(a: f64, b: f64) -> bool {
    let d = a - b;
    if d < 0.0 { return -d < 1e-12; }
    return d < 1e-12;
}

fn near3(a: vec3<f64>, b: vec3<f64>) -> bool {
    return near(a.x, b.x) && near(a.y, b.y) && near(a.z, b.z);
}

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

// A kicked, sustained envelope at t = 0 (the shape probe's baseline).
fn kicked_fresh() -> camera::ShakeState {
    var sh = camera::shake_new();
    camera::shake_kick(sh, 1.0, 0.5, 3.0, 0.0);
    return sh;
}

// --- suite A: the envelope -----------------------------------------------------

fn suite_a() {
    var sh = camera::shake_new();
    check("A new: zeroed", sh.time == 0.0 && sh.amp == 0.0 && sh.rot == 0.0
          && sh.freq == 0.0 && sh.decay == 0.0);
    check("A new: zero offset", near3(camera::shake_offset(sh), vec3<f64> { 0.0, 0.0, 0.0 }));
    check("A new: zero angles", near3(camera::shake_angles(sh), vec3<f64> { 0.0, 0.0, 0.0 }));

    // Negative inputs clamp to 0.
    camera::shake_kick(sh, -1.0, -0.5, -3.0, -2.0);
    check("A kick clamps negatives", sh.amp == 0.0 && sh.rot == 0.0
          && sh.freq == 0.0 && sh.decay == 0.0);

    // A strong kick sets the envelope and starts the clock.
    camera::shake_kick(sh, 1.0, 0.25, 4.0, 2.0);
    check("A kick sets", sh.amp == 1.0 && sh.rot == 0.25 && sh.freq == 4.0
          && sh.decay == 2.0 && sh.time == 0.0);

    // A weak kick rides the active envelope: amplitudes don't shrink,
    // the clock doesn't restart, but freq/decay take the kick's values.
    // (decay 2.0 at dt 0.25: f = 1 − 0.5 = 0.5 — the decayed amps stay
    // exactly representable, so the holds below are exact.)
    camera::shake_update(sh, 0.25);
    camera::shake_kick(sh, 0.4, 0.1, 9.0, 0.0);
    check("A weak kick: amps hold", sh.amp == 0.5 && sh.rot == 0.125);
    check("A weak kick: clock holds", sh.time == 0.25);
    check("A weak kick: shape replaced", sh.freq == 9.0 && sh.decay == 0.0);

    // A stronger kick raises the bound and restarts the clock.
    camera::shake_kick(sh, 2.0, 0.0, 9.0, 0.0);
    check("A strong kick: amp rises", sh.amp == 2.0);
    check("A strong kick: rot holds (weaker)", sh.rot == 0.125);
    check("A strong kick: clock restarts", sh.time == 0.0);

    // A zero kick against an active envelope changes nothing but shape.
    camera::shake_update(sh, 0.5); // decay is 0 now: the clock moves on
    camera::shake_kick(sh, 0.0, 0.0, 5.0, 1.0);
    check("A zero kick: amps hold", sh.amp == 2.0 && sh.rot == 0.125);
    check("A zero kick: no restart", sh.time == 0.5);

    // Replace semantics: reset the state first, then kick.
    sh = camera::shake_new();
    camera::shake_kick(sh, 1.0, 0.0, 1.0, 0.0);
    sh = camera::shake_new();
    camera::shake_kick(sh, 0.1, 0.0, 1.0, 0.0);
    check("A replace via reset", sh.amp == 0.1);
}

// --- suite B: the shape ----------------------------------------------------------

fn suite_b() {
    var sh = kicked_fresh();

    // t = 0: the documented phases — offset (sin 0, sin TEST_TAU/3,
    // sin 2TAU/3)·amp, angles (sin TEST_TAU/6, sin TEST_TAU/6+TEST_TAU/3,
    // sin TEST_TAU/6+2TAU/3)·rot. The test mirrors the module's exact
    // expressions through the same pinned kernels: exact equality.
    let off0 = camera::shake_offset(sh);
    check("B t=0 offset phases", off0.x == 1.0 * detmath::sin(0.0)
          && off0.y == 1.0 * detmath::sin(TEST_TAU / 3.0)
          && off0.z == 1.0 * detmath::sin(2.0 * TEST_TAU / 3.0));
    let ang0 = camera::shake_angles(sh);
    check("B t=0 angle phases", ang0.x == 0.5 * detmath::sin(TEST_TAU / 6.0)
          && ang0.y == 0.5 * detmath::sin(TEST_TAU / 6.0 + TEST_TAU / 3.0)
          && ang0.z == 0.5 * detmath::sin(TEST_TAU / 6.0 + 2.0 * TEST_TAU / 3.0));

    // The oscillation moves (a quarter-period-plus step at 3 Hz).
    camera::shake_update(sh, 1.0 / 8.0);
    let moved = camera::shake_offset(sh);
    check("B oscillates", !near3(moved, off0));

    // Bounds over a frame run: every axis of offset within ±amp, angles
    // within ±rot (sustained here — decay 0).
    var bounded = true;
    var i = 0;
    while i < 240 {
        camera::shake_update(sh, 1.0 / 60.0);
        let o = camera::shake_offset(sh);
        let a = camera::shake_angles(sh);
        if o.x < -1.0 - 1e-12 || o.x > 1.0 + 1e-12
                || o.y < -1.0 - 1e-12 || o.y > 1.0 + 1e-12
                || o.z < -1.0 - 1e-12 || o.z > 1.0 + 1e-12
                || a.x < -0.5 - 1e-12 || a.x > 0.5 + 1e-12
                || a.y < -0.5 - 1e-12 || a.y > 0.5 + 1e-12
                || a.z < -0.5 - 1e-12 || a.z > 0.5 + 1e-12 {
            bounded = false;
        }
        i += 1;
    }
    check("B bounds hold over 240 frames", bounded);

    // freq 0: the w·t terms vanish — a static offset (documented).
    var st0 = camera::shake_new();
    camera::shake_kick(st0, 1.0, 0.0, 0.0, 0.0);
    camera::shake_update(st0, 100.0);
    check("B freq 0 is static", near3(camera::shake_offset(st0), vec3<f64> {
        detmath::sin(0.0), detmath::sin(TEST_TAU / 3.0), detmath::sin(2.0 * TEST_TAU / 3.0) }));
}

// --- suite C: the decay -----------------------------------------------------------

fn suite_c() {
    // decay 0 sustains exactly.
    var sh = camera::shake_new();
    camera::shake_kick(sh, 1.0, 0.5, 2.0, 0.0);
    var i = 0;
    while i < 10 {
        camera::shake_update(sh, 1.0 / 60.0);
        i += 1;
    }
    check("C decay 0 sustains", sh.amp == 1.0 && sh.rot == 0.5);

    // decay > 0 shrinks monotonically.
    camera::shake_kick(sh, 1.0, 0.5, 2.0, 5.0);
    var prev = sh.amp;
    var monotone = true;
    i = 0;
    while i < 60 {
        camera::shake_update(sh, 1.0 / 60.0);
        if sh.amp > prev { monotone = false; }
        prev = sh.amp;
        i += 1;
    }
    check("C decay shrinks monotonically", monotone);
    check("C decay shrinks hard", sh.amp < 0.01 && sh.rot < 0.01);

    // decay·dt >= 1 floors the envelope in one step.
    camera::shake_kick(sh, 1.0, 1.0, 2.0, 100.0);
    camera::shake_update(sh, 0.1); // f = 1 - 10 = -9
    check("C floor at 0", sh.amp == 0.0 && sh.rot == 0.0);
    check("C floored offset is zero",
          near3(camera::shake_offset(sh), vec3<f64> { 0.0, 0.0, 0.0 }));

    // dt <= 0 is a no-op (clock and amplitudes).
    var st2 = camera::shake_new();
    camera::shake_kick(st2, 1.0, 0.0, 4.0, 3.0);
    camera::shake_update(st2, 0.25);
    let t_at = st2.time;
    let a_at = st2.amp;
    camera::shake_update(st2, 0.0);
    camera::shake_update(st2, -1.0);
    check("C dt <= 0 no-op", st2.time == t_at && st2.amp == a_at);
}

// --- suite D: determinism (ADR-13) -------------------------------------------------

fn suite_d() {
    // Two fresh states, the same kick + 120-frame sequence: bit-identical
    // at every frame (detmath::sin + plain arithmetic — no host entropy).
    var s1 = camera::shake_new();
    var s2 = camera::shake_new();
    camera::shake_kick(s1, 0.75, 0.2, 7.3, 2.5);
    camera::shake_kick(s2, 0.75, 0.2, 7.3, 2.5);
    var identical = true;
    var i = 0;
    while i < 120 {
        let dt = 1.0 / 60.0;
        camera::shake_update(s1, dt);
        camera::shake_update(s2, dt);
        let o1 = camera::shake_offset(s1);
        let o2 = camera::shake_offset(s2);
        let a1 = camera::shake_angles(s1);
        let a2 = camera::shake_angles(s2);
        if o1.x != o2.x || o1.y != o2.y || o1.z != o2.z
                || a1.x != a2.x || a1.y != a2.y || a1.z != a2.z {
            identical = false;
        }
        // A mid-run kick keeps the two in lockstep too.
        if i == 60 {
            camera::shake_kick(s1, 1.5, 0.0, 7.3, 2.5);
            camera::shake_kick(s2, 1.5, 0.0, 7.3, 2.5);
        }
        i += 1;
    }
    check("D 120 frames bit-identical", identical);
    // The frame-60 kick restarts both clocks (1.5 > the decayed amp), so
    // ~60 frames of accumulation remain — and both clocks agree exactly.
    check("D envelopes advanced", s1.time > 0.9 && s1.time == s2.time);
}

// --- suite E: the application pattern -----------------------------------------------

fn suite_e() {
    // Offsets ride a render copy; the base camera never moves.
    var base = camera::camera_new();
    base.pos = vec3<f64> { 1.0, 2.0, 3.0 };
    base.yaw = 0.5;
    base.pitch = -0.25;

    var sh = camera::shake_new();
    camera::shake_kick(sh, 0.1, 0.02, 6.0, 4.0);

    var rcam = base; // the render copy (the documented pattern)
    rcam.pos = rcam.pos + camera::shake_offset(sh);
    let a = camera::shake_angles(sh);
    rcam.yaw = rcam.yaw + a.x;
    rcam.pitch = rcam.pitch + a.y;

    check("E base untouched", base.pos.x == 1.0 && base.pos.y == 2.0
          && base.pos.z == 3.0 && base.yaw == 0.5 && base.pitch == -0.25);
    check("E copy shaken", rcam.pos.y != 2.0 || rcam.pos.z != 3.0
          || rcam.yaw != 0.5 || rcam.pitch != -0.25);

    // The shaken copy still builds a finite view-projection (no NaN
    // from the offsets).
    let vp = camera::view_projection(rcam, 16.0 / 9.0);
    var finite = true;
    var r = 0;
    while r < 4 {
        let m = vp[r];
        if m.x != m.x || m.y != m.y || m.z != m.z || m.w != m.w { finite = false; }
        r += 1;
    }
    check("E view still finite", finite);
}

fn main() {
    suite_a();
    suite_b();
    suite_c();
    suite_d();
    suite_e();
    print("camera shake ok");
}
