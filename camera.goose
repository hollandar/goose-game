// camera — the Camera component (perspective/ortho projection, view/projection
// build, render tags — R-CAM-1) and the first-person controller (R-CAM-2):
// WASD movement relative to yaw with sprint/crouch modifiers, mouse-look
// yaw/pitch with clamped pitch, sensitivity/invert-Y/FOV configuration, and
// the capture-mode plumbing R-INP-5 needs (captured = cursor hidden+locked,
// look deltas only flow while captured). Fly/no-clip is the default movement
// mode; M4-T6 added the physics mode (R-CAM-2/3): bind a Jolt character
// (fp_bind_physics) and update() drives it — gravity/jump/fly toggles, the
// camera riding the controller's feet plus the eye offset. With no character
// bound the controller falls back to direct movement (the M1-T8 no-clip
// path — runs without physics behave exactly as before). M8-T4 added the
// R-CAM-5 shake/impulse hooks: the ShakeState envelope (kick/update/
// offset/angles, detmath-pinned per ADR-13) — API-level only, effects
// authored game-side.
//
// Conventions (pinned by test/unit/98_fp_camera against hand-computed values):
// - Right-handed, y up (same as geometry/render): yaw 0 looks down -z,
//   positive yaw turns left (toward -x), positive pitch looks up.
//   forward = (-sin(yaw)·cos(pitch), sin(pitch), -cos(yaw)·cos(pitch)).
// - projection() emits VULKAN NDC (y down: ndc.y = -1 is the top row):
//   mat.goose's projections are GL-convention (y up), so its y
//   components are negated (flip_y_vulkan) — rendering them raw in
//   Vulkan's y-down framebuffer flips every scene upside down. The
//   stdlib's mat::perspective/ortho stay GL-convention (they are gfx/
//   SDL_GPU's contract); engine render paths go through camera::
//   projection. Tests that use bare mat::perspective pin the
//   un-flipped (GL-convention) output — their references mirror the
//   GPU for the matrix they pass, so they stay valid either way.
// - Angles are radians at the API; fov/pitch-limit config is degrees.
// - Direction vectors and view() use detmath::sin/cos (ADR-13, M8-T1):
//   the camera's trig is pinned for identical inputs; physics poses
//   and gameplay trajectories are not guaranteed bit-identical.
//   Host libm's IFUNC dispatch was the original 04_physics hash
//   divergence's root cause; 04 now uses tolerant pose checks.
// - The controller clamps pitch to ±pitch_limit (default 89°); view() guards
//   the look_at degenerate (forward ∥ up) case independently, so a directly
//   edited Camera can never produce a NaN view.
// - update() is a pure function of (Camera, FpState, FrameInput, dt) except
//   for the cursor-mode shim call when FpState.window != 0 — the deterministic
//   unit tests run with window == 0, the capture integration test uses a real
//   (stub or GLFW) window and reads the shim flag back.
//
// Input plumbing: FrameInput is plain per-frame data — exactly what M5-T4's
// action layer (R-INP-2) will produce from the window event snapshot. Until
// then games/tests fill it directly, which keeps the controller deterministic
// and free of the (still stubbed) input module.
namespace camera;

import std;   // clamp
import math;  // radians
import vec;   // vec3, length
import mat;   // look_at, perspective, ortho, mul
import physics; // the character controller (M4-T6 physics mode; optional)
import detmath; // pinned sin/cos (ADR-13, M8-T1)

/// Module name, for import verification and diagnostics.
/// Example:
///     let n = camera::name();
fn name() -> u8[:] { "camera" }

// === Camera component (R-CAM-1) =================================================

// Render tags (R-CAM-1 main/scene/editor-viewport flags; R-CAM-4 multi-camera
// picks views by these — the editor viewport and scene cameras coexist at M6).
const F_CAM_MAIN:   i32 = 1; // the primary gameplay camera
const F_CAM_SCENE:  i32 = 2; // renders into the scene target
const F_CAM_EDITOR: i32 = 4; // editor viewport camera (M6)

/// Guard for view(): keep `forward` away from parallel-to-up so look_at stays
/// defined even when pitch was set directly past the controller's clamp.
let VIEW_PITCH_LIMIT: f64 = radians(89.9);

/// A camera: view transform (pos + yaw/pitch) and projection (perspective
/// fov/near/far, or ortho with `ortho_size` = vertical half-extent in world
/// units), plus render tags. Defaults are a sensible gameplay camera:
/// 70° vertical FOV, 0.1..500 clip range, main+scene tagged.
struct Camera {
    pos:        vec3<f64> = vec3<f64> { 0.0, 0.0, 0.0 },
    yaw:        f64       = 0.0,   // radians, 0 = looking down -z, + = left
    pitch:      f64       = 0.0,   // radians, + = up; controller clamps to ±limit
    fov_deg:    f64       = 70.0,  // vertical FOV in degrees (perspective)
    near:       f64       = 0.1,
    far:        f64       = 500.0,
    ortho:      bool      = false, // false = perspective, true = orthographic
    ortho_size: f64       = 5.0,   // vertical half-extent (ortho only)
    flags:      i32       = F_CAM_MAIN | F_CAM_SCENE,
}

/// A default camera at the origin looking down -z.
/// Example:
///     var cam = camera::camera_new();
fn camera_new() -> Camera { Camera { .. } }

/// The unit look direction (pitch applied). yaw 0 / pitch 0 is (0, 0, -1).
/// Example:
///     var cam = camera::camera_new();
///     let f = camera::forward(cam);   // { 0.0, 0.0, -1.0 }
fn forward(c: Camera) -> vec3<f64> {
    let cp = detmath::cos(c.pitch);
    return vec3<f64> { -detmath::sin(c.yaw) * cp, detmath::sin(c.pitch), -detmath::cos(c.yaw) * cp };
}

/// The horizontal look direction (yaw only, no pitch) — the WASD "forward".
/// Example:
///     var cam = camera::camera_new();
///     let f = camera::forward_flat(cam);   // { 0.0, 0.0, -1.0 }
fn forward_flat(c: Camera) -> vec3<f64> {
    return vec3<f64> { -detmath::sin(c.yaw), 0.0, -detmath::cos(c.yaw) };
}

/// The horizontal right vector (yaw only) — the WASD "right". At yaw 0 this
/// is +x; it is always perpendicular to forward_flat and to world up.
/// Example:
///     var cam = camera::camera_new();
///     let r = camera::right(cam);   // { 1.0, 0.0, 0.0 }
fn right(c: Camera) -> vec3<f64> {
    return vec3<f64> { detmath::cos(c.yaw), 0.0, -detmath::sin(c.yaw) };
}

/// The view matrix (world -> eye), from pos + yaw/pitch via the stdlib
/// look_at (same convention as mat::perspective's ZO depth). Pitch is
/// guarded to ±VIEW_PITCH_LIMIT so the basis never degenerates.
/// Example:
///     var cam = camera::camera_new();
///     let v = camera::view(cam);
fn view(c: Camera) -> vec4<f64>[4] {
    let p = clamp(c.pitch, -VIEW_PITCH_LIMIT, VIEW_PITCH_LIMIT);
    let cp = detmath::cos(p);
    let f = vec3<f64> { -detmath::sin(c.yaw) * cp, detmath::sin(p), -detmath::cos(c.yaw) * cp };
    return look_at(c.pos, c.pos + f, vec3<f64> { 0.0, 1.0, 0.0 });
}

/// Vulkan NDC y-flip (the framebuffer-orientation fix): mat.goose's
/// projections are GL-convention (y up: world-up -> ndc.y +1), but
/// Vulkan's framebuffer y points DOWN — ndc.y = -1 is row 0, the top
/// (the trap triangle.slang pins; the viewport transform is not ours
/// to change). Negating every column's y component (F·P with
/// F = diag(1,-1,1,1), mat's columns are vec4[i]) maps world-up to
/// ndc.y -1 -> the top of the screen. Depth (z) and w are untouched;
/// there is no winding hazard — the engine never back-face culls.
/// Example:
///     let p = camera::flip_y_vulkan(perspective(60.0, 16.0 / 9.0, 0.1, 100.0));
fn flip_y_vulkan(m: vec4<f64>[4]) -> vec4<f64>[4] {
    return [vec4<f64> { m[0].x, -m[0].y, m[0].z, m[0].w },
            vec4<f64> { m[1].x, -m[1].y, m[1].z, m[1].w },
            vec4<f64> { m[2].x, -m[2].y, m[2].z, m[2].w },
            vec4<f64> { m[3].x, -m[3].y, m[3].z, m[3].w }];
}

/// The projection matrix — VULKAN NDC (y down: ndc.y = -1 is the top
/// row). mat.goose's projections are GL-convention (y up), so the y
/// components are negated through flip_y_vulkan — without it every
/// scene renders upside down (world-up lands on the bottom row).
/// Perspective: vertical fov_deg, the given aspect (width/height, must
/// be > 0), near/far. Ortho: ortho_size is the vertical half-extent,
/// horizontal derived from aspect. ZO depth (0 at near, 1 at far),
/// matching the renderer's frustum extraction (the y flip leaves the
/// frustum volume identical — the top/bottom planes trade places).
/// Example:
///     var cam = camera::camera_new();
///     let p = camera::projection(cam, 1280.0 / 720.0);
fn projection(c: Camera, aspect: f64) -> vec4<f64>[4] {
    if c.ortho {
        let h = c.ortho_size;
        return flip_y_vulkan(ortho(-h * aspect, h * aspect, -h, h,
                                   c.near, c.far));
    }
    return flip_y_vulkan(perspective(radians(c.fov_deg), aspect,
                                     c.near, c.far));
}

/// view · projection — the matrix the shader's uniform block carries.
/// Example:
///     var cam = camera::camera_new();
///     let vp = camera::view_projection(cam, 1280.0 / 720.0);
fn view_projection(c: Camera, aspect: f64) -> vec4<f64>[4] {
    return mul(projection(c, aspect), view(c));
}

// === First-person controller (R-CAM-2, fly mode) ================================

// Cursor modes from the window shim (eng_window.h): normal, hidden,
// hidden+locked. FPS capture = hidden+locked (R-INP-5); free = normal.
const CURSOR_FREE:     i32 = 0;
const CURSOR_HIDDEN:   i32 = 1;
const CURSOR_CAPTURED: i32 = 2;

extern fn eng_window_set_cursor_mode(handle: u64, mode: i32) -> i32 = "eng_window_set_cursor_mode";
extern fn eng_window_get_cursor_mode(handle: u64) -> i32 = "eng_window_get_cursor_mode";

/// Controller tuning. `look_sensitivity` is radians per pixel of mouse
/// motion; `pitch_limit_deg` is the look clamp (keep in (0, 90)); fly is
/// the no-clip default — with a bound character (M4-T6 physics mode)
/// fly means gravity-off flight that still collides, and the
/// gravity/jump/eye-offset knobs below apply (R-CAM-3).
struct FpConfig {
    move_speed:       f64  = 4.0,    // m/s base (walk) speed
    sprint_mult:      f64  = 2.0,    // speed multiplier while sprinting
    crouch_mult:      f64  = 0.4,    // speed multiplier while crouching
    look_sensitivity: f64  = 0.0025, // radians per pixel
    invert_y:         bool = false,  // true = mouse down looks up
    pitch_limit_deg:  f64  = 89.0,
    fly:              bool = true,   // no-clip movement (default per PLAN M1-T8)
    gravity:          bool = true,   // R-CAM-3: gravity on (physics mode; fly
                                     // takes precedence when both are set)
    jump_speed:       f64  = 5.0,    // m/s jump velocity (physics mode)
    eye_offset:       f64  = 0.0,    // camera height above the character's
                                     // feet (physics mode; the character is
                                     // the feet — set ~1.6 for a human eye)
}

/// One frame of controller input — plain data, the shape M5-T4's action
/// layer will fill from the window event snapshot (R-INP-7: one snapshot
/// per frame). Axes run -1..1; the capture toggle and the jump are edges
/// (the bind actions fired this frame), mouse deltas are pixels since the
/// last frame.
struct FrameInput {
    forward:         f64  = 0.0,  // -1..1 (back..forward, S..W)
    right:           f64  = 0.0,  // -1..1 (left..right, A..D)
    up:              f64  = 0.0,  // -1..1 (fly: down..up, C..Space)
    sprint:          bool = false,
    crouch:          bool = false,
    jump:            bool = false, // edge (physics mode: grounded jump)
    mouse_dx:        f64  = 0.0,
    mouse_dy:        f64  = 0.0,
    capture_pressed: bool = false,
}

/// Controller state: whether the cursor is captured (R-INP-5), the window
/// whose cursor mode is mirrored (0 = headless — no shim side effects, the
/// unit tests' mode), the tuning, and the M4-T6 physics binding (the
/// world + character handles; character 0 = the direct-movement fallback).
struct FpState {
    window:   u64      = 0,
    captured: bool     = false,
    cfg:      FpConfig = FpConfig { .. },
    world:     u64     = 0,
    character: u64     = 0,
}

/// Bind the controller to a physics character (M4-T6 physics mode): from
/// the next update() on, movement drives the Jolt character (gravity/jump/
/// fly per cfg) and the camera rides its feet plus cfg.eye_offset. Pass
/// character 0 to fall back to direct movement (the M1-T8 no-clip path).
/// The binding is not validated here — update() checks character_valid
/// per frame and falls back when the character died (e.g. world_reset).
/// Example:
///     var st = camera::fp_new(0, false);
///     var world = physics::world_create();
///     var ch = physics::character_create(world, vec3<f64> { 0.0, 0.0, 0.0 },
///                 quat<f64> { 0, 0, 0, 1 }, physics::CharacterParams { .. });
///     camera::fp_bind_physics(st, world, ch);
fn fp_bind_physics(st: FpState&, world: u64, character: u64) {
    st.world = world;
    st.character = character;
}

/// Controller state for `window`, starting `captured` and applying it to
/// the shim right away (window 0: state only). The game's normal entry:
/// capture on first click, release on Escape, both via capture_pressed.
/// Example:
///     var w = engine::window();
///     var st = camera::fp_new(w.handle, false);
fn fp_new(window: u64, captured: bool) -> FpState {
    var st = FpState { window: window, captured: captured };
    if window != 0 {
        eng_window_set_cursor_mode(window, if captured { CURSOR_CAPTURED } else { CURSOR_FREE });
    }
    return st;
}

/// Set the capture state and mirror it to the shim (idempotent; no-op on
/// window 0). update() calls this internally on capture_pressed; games
/// that toggle capture outside the frame input call it directly.
/// Example:
///     var st = camera::fp_new(0, false);
///     camera::set_captured(st, true);   // hide+lock the cursor
fn set_captured(st: FpState&, captured: bool) {
    st.captured = captured;
    if st.window != 0 {
        eng_window_set_cursor_mode(st.window, if captured { CURSOR_CAPTURED } else { CURSOR_FREE });
    }
}

/// The shim's current cursor mode for `handle` (0/1/2; ENG_ERR_BAD_ARG
/// negative on an invalid handle). The capture integration test reads this
/// back to verify the toggle reached the window.
/// Example:
///     var w = engine::window();
///     let captured = camera::cursor_mode(w.handle) == camera::CURSOR_CAPTURED;
fn cursor_mode(handle: u64) -> i32 {
    return eng_window_get_cursor_mode(handle);
}

/// Advance the controller one frame, in place:
/// 1. `capture_pressed` flips `st.captured` and mirrors it to the shim
///    (R-INP-5) when a window is known.
/// 2. Mouse-look — **only while captured** (R-INP-5: captured mode feeds
///    look deltas): yaw -= dx·sensitivity, pitch clamped to ±pitch_limit
///    (invert_y flips the pitch sign). Look is event-driven: it applies
///    even when dt is 0.
/// 3. Movement (dt-scaled, skipped for dt <= 0): yaw-relative WASD
///    (R-CAM-2) with sprint/crouch multipliers; the wish direction is
///    length-clamped so diagonals are not faster.
///    - **Physics mode** (a live bound character, M4-T6): the wish becomes
///      the character's target velocity (fly adds the up axis) and
///      physics::character_move steps it — gravity/jump per cfg (R-CAM-3);
///      then the camera rides the character's feet + cfg.eye_offset (this
///      runs even at dt 0, so a paused view still tracks). Fly here is
///      gravity-off flight that still collides; true no-clip is the
///      fallback path.
///    - **Fallback** (no character): direct position integration — the
///      M1-T8 no-clip movement, unchanged (fly adds the up axis).
/// Movement is not gated on capture (the action layer's contexts decide
/// what reaches FrameInput; R-INP-4).
/// Example:
///     var cam = camera::camera_new();
///     var st = camera::fp_new(0, false);
///     camera::update(cam, st, camera::FrameInput { capture_pressed: true }, 0.016);
fn update(cam: Camera&, st: FpState&, inp: FrameInput, dt: f64) {
    // 1. Capture toggle (edge): flip + mirror to the window shim.
    if inp.capture_pressed {
        set_captured(st, !st.captured);
    }

    // 2. Mouse-look: captured mode only (R-INP-5).
    if st.captured && (inp.mouse_dx != 0.0 || inp.mouse_dy != 0.0) {
        let s = st.cfg.look_sensitivity;
        cam.yaw = cam.yaw - inp.mouse_dx * s;
        let ydir = if st.cfg.invert_y { 1.0 } else { -1.0 };
        let lim = radians(st.cfg.pitch_limit_deg);
        cam.pitch = clamp(cam.pitch + ydir * inp.mouse_dy * s, -lim, lim);
    }

    // 3a. Physics mode: drive the character, ride its feet (M4-T6).
    if st.character != 0 && physics::character_valid(st.world, st.character) {
        if dt > 0.0 {
            var speed = st.cfg.move_speed;
            if inp.sprint { speed = speed * st.cfg.sprint_mult; }
            if inp.crouch { speed = speed * st.cfg.crouch_mult; }
            var wish = right(cam) * inp.right + forward_flat(cam) * inp.forward;
            let l = length(wish);
            if l > 1.0 { wish = wish / l; } // clamp the diagonal, not per-axis
            wish = wish * speed;
            if st.cfg.fly {
                wish = wish + vec3<f64> { 0.0, inp.up * speed, 0.0 };
            }
            let mp = physics::MoveParams {
                gravity_on: st.cfg.gravity,
                jump:       inp.jump,
                jump_speed: st.cfg.jump_speed,
                fly:        st.cfg.fly,
            };
            physics::character_move(st.world, st.character, dt, wish, mp);
        }
        // The camera rides the character even on dt-0 frames (the view
        // tracks while paused); feet + the configured eye offset.
        let feet = physics::character_get_position(st.world, st.character);
        cam.pos = feet + vec3<f64> { 0.0, st.cfg.eye_offset, 0.0 };
        return;
    }

    // 3b. Fallback: direct movement (the M1-T8 no-clip path).
    if dt > 0.0 {
        var speed = st.cfg.move_speed;
        if inp.sprint { speed = speed * st.cfg.sprint_mult; }
        if inp.crouch { speed = speed * st.cfg.crouch_mult; }
        var wish = right(cam) * inp.right + forward_flat(cam) * inp.forward;
        let l = length(wish);
        if l > 1.0 { wish = wish / l; } // clamp the diagonal, not per-axis
        cam.pos = cam.pos + wish * (speed * dt);
        if st.cfg.fly {
            cam.pos = cam.pos + vec3<f64> { 0.0, inp.up * speed * dt, 0.0 };
        }
    }
}

// === Camera shake (R-CAM-5 — v1 API surface) ==================================

// The requirement asks for shake/impulse HOOKS — "API-level; effects
// authored in game code" — so the engine ships the envelope mechanism
// and nothing more: no built-in effects, no camera mutation. A game
// keeps one ShakeState per shake source, kicks it on events (impact,
// explosion, footsteps), advances it with the frame dt, and applies the
// offsets to a RENDER COPY of its camera (never the base camera — the
// offsets are per-frame deltas, accumulating them into the base would
// drift):
//
//     var rcam = base;                              // the render copy
//     rcam.pos   = rcam.pos   + camera::shake_offset(shake);
//     rcam.yaw   = rcam.yaw   + a.x;               // shake_angles:
//     rcam.pitch = rcam.pitch + a.y;               // (yaw, pitch, roll)
//
// Determinism (ADR-13): the oscillation runs on detmath::sin/cos — the
// pinned kernels, host-identical bits — and the decay is plain
// arithmetic (a geometric shrink, no exp), so a kick/update sequence is
// bit-reproducible everywhere. test/unit/217_camera_shake pins it.

/// The double literal for 2π (the shake phases are its fractions; a
/// local literal keeps the envelope self-contained and bit-pinned).
const SHAKE_TAU: f64 = 6.283185307179586;

/// Shake envelope state (R-CAM-5): one oscillation source — a positional
/// amplitude (m), a rotational amplitude (rad), a frequency (Hz) and a
/// per-second decay rate. Plain data: games keep one per shake source
/// and layer sources game-side (sum the offsets). Build with shake_new()
/// or the `ShakeState { .. }` literal; drive it with shake_kick /
/// shake_update; read it with shake_offset / shake_angles.
struct ShakeState {
    time:  f64 = 0.0,  // seconds since the last (strongest) kick
    amp:   f64 = 0.0,  // positional amplitude (m) — per-axis bound
    rot:   f64 = 0.0,  // rotational amplitude (rad) — per-axis bound
    freq:  f64 = 0.0,  // oscillation frequency (Hz); 0 = static offset
    decay: f64 = 0.0,  // per-second decay rate; 0 = sustained
}

/// A zero envelope (no shake).
/// Example:
///     var sh = camera::shake_new();   // amp 0 — offsets stay zero
fn shake_new() -> ShakeState {
    return ShakeState { .. };
}

/// The impulse hook: kick the envelope. Amplitudes stack as a max — a
/// weaker kick never shrinks an active shake, a stronger one raises the
/// bound and restarts the clock — while freq/decay always take the
/// kick's values (the envelope shape is the latest kick's). Negative
/// inputs clamp to 0. To REPLACE rather than stack, reset the state
/// first (`st = camera::shake_new();`).
/// Example:
///     var sh = camera::shake_new();
///     camera::shake_kick(sh, 0.10, 0.02, 6.0, 4.0);  // 10 cm, 6 Hz, 4/s decay
fn shake_kick(st: ShakeState&, amp: f64, rot: f64, freq: f64, decay: f64) {
    let a = if amp < 0.0 { 0.0 } else { amp };
    let r = if rot < 0.0 { 0.0 } else { rot };
    let f = if freq < 0.0 { 0.0 } else { freq };
    let d = if decay < 0.0 { 0.0 } else { decay };
    if a > st.amp || r > st.rot { st.time = 0.0; } // a stronger kick restarts
    st.amp = if a > st.amp { a } else { st.amp };
    st.rot = if r > st.rot { r } else { st.rot };
    st.freq = f;
    st.decay = d;
}

/// Advance the envelope one frame: the clock moves by dt (dt <= 0 is a
/// no-op) and both amplitudes shrink by (1 − decay·dt), floored at 0 —
/// a geometric decay ≈ exponential, plain arithmetic only so the bits
/// stay pinned (ADR-13; detmath has no exp). decay 0 sustains.
/// Example:
///     var sh = camera::shake_new();
///     camera::shake_kick(sh, 0.1, 0.0, 8.0, 5.0);
///     camera::shake_update(sh, 1.0 / 60.0);
fn shake_update(st: ShakeState&, dt: f64) {
    if dt <= 0.0 { return; }
    st.time = st.time + dt;
    let f = 1.0 - st.decay * dt;
    if f < 0.0 {
        st.amp = 0.0;
        st.rot = 0.0;
    } else {
        st.amp = st.amp * f;
        st.rot = st.rot * f;
    }
}

/// The positional shake offset (m) — a three-phase rotating circle:
/// each axis oscillates within ±amp, 120° apart (no axis-aligned
/// stutter). freq 0 collapses the w·t terms to a static offset. The
/// oscillation is detmath::sin (pinned, ADR-13).
/// Example:
///     var sh = camera::shake_new();
///     camera::shake_kick(sh, 0.1, 0.0, 6.0, 0.0);
///     let off = camera::shake_offset(sh);   // within ±0.1 m per axis
fn shake_offset(st: ShakeState) -> vec3<f64> {
    let w = SHAKE_TAU * st.freq;
    let t = w * st.time;
    return vec3<f64> {
        st.amp * detmath::sin(t),
        st.amp * detmath::sin(t + SHAKE_TAU / 3.0),
        st.amp * detmath::sin(t + 2.0 * SHAKE_TAU / 3.0),
    };
}

/// The rotational shake wobble (rad) as (yaw, pitch, roll) — the same
/// three-phase circle at the rot bound, phase-shifted a sixth of a turn
/// from the position (the two never peak in lockstep). Camera carries
/// yaw/pitch only; roll is for games with a roll-capable camera.
/// Example:
///     var sh = camera::shake_new();
///     camera::shake_kick(sh, 0.0, 0.03, 5.0, 0.0);
///     let a = camera::shake_angles(sh);   // within ±0.03 rad per axis
fn shake_angles(st: ShakeState) -> vec3<f64> {
    let w = SHAKE_TAU * st.freq;
    let t = w * st.time + SHAKE_TAU / 6.0;
    return vec3<f64> {
        st.rot * detmath::sin(t),
        st.rot * detmath::sin(t + SHAKE_TAU / 3.0),
        st.rot * detmath::sin(t + 2.0 * SHAKE_TAU / 3.0),
    };
}
