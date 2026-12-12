// camera — the Camera component (perspective/ortho projection, view/projection
// build, render tags — R-CAM-1) and the first-person controller (R-CAM-2):
// WASD movement relative to yaw with sprint/crouch modifiers, mouse-look
// yaw/pitch with clamped pitch, sensitivity/invert-Y/FOV configuration, and
// the capture-mode plumbing R-INP-5 needs (captured = cursor hidden+locked,
// look deltas only flow while captured). Fly/no-clip is the default movement
// mode; gravity/jump and the Jolt character body swap in at M4-T6 (R-CAM-3).
//
// Conventions (pinned by test/unit/98_fp_camera against hand-computed values):
// - Right-handed, y up (same as geometry/render): yaw 0 looks down -z,
//   positive yaw turns left (toward -x), positive pitch looks up.
//   forward = (-sin(yaw)·cos(pitch), sin(pitch), -cos(yaw)·cos(pitch)).
// - Angles are radians at the API; fov/pitch-limit config is degrees.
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

/// Module name, for import verification and diagnostics.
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
///     let f = camera::forward(cam);
fn forward(c: Camera) -> vec3<f64> {
    let cp = cos(c.pitch);
    return vec3<f64> { -sin(c.yaw) * cp, sin(c.pitch), -cos(c.yaw) * cp };
}

/// The horizontal look direction (yaw only, no pitch) — the WASD "forward".
/// Example:
///     let f = camera::forward_flat(cam);
fn forward_flat(c: Camera) -> vec3<f64> {
    return vec3<f64> { -sin(c.yaw), 0.0, -cos(c.yaw) };
}

/// The horizontal right vector (yaw only) — the WASD "right". At yaw 0 this
/// is +x; it is always perpendicular to forward_flat and to world up.
/// Example:
///     let r = camera::right(cam);
fn right(c: Camera) -> vec3<f64> {
    return vec3<f64> { cos(c.yaw), 0.0, -sin(c.yaw) };
}

/// The view matrix (world -> eye), from pos + yaw/pitch via the stdlib
/// look_at (same convention as mat::perspective's ZO depth). Pitch is
/// guarded to ±VIEW_PITCH_LIMIT so the basis never degenerates.
/// Example:
///     let v = camera::view(cam);
fn view(c: Camera) -> vec4<f64>[4] {
    let p = clamp(c.pitch, -VIEW_PITCH_LIMIT, VIEW_PITCH_LIMIT);
    let cp = cos(p);
    let f = vec3<f64> { -sin(c.yaw) * cp, sin(p), -cos(c.yaw) * cp };
    return look_at(c.pos, c.pos + f, vec3<f64> { 0.0, 1.0, 0.0 });
}

/// The projection matrix. Perspective: vertical fov_deg, the given aspect
/// (width/height, must be > 0), near/far. Ortho: ortho_size is the vertical
/// half-extent, horizontal derived from aspect. ZO depth (0 at near, 1 at
/// far), matching the renderer's frustum extraction.
/// Example:
///     let p = camera::projection(cam, 1280.0 / 720.0);
fn projection(c: Camera, aspect: f64) -> vec4<f64>[4] {
    if c.ortho {
        let h = c.ortho_size;
        return ortho(-h * aspect, h * aspect, -h, h, c.near, c.far);
    }
    return perspective(radians(c.fov_deg), aspect, c.near, c.far);
}

/// view · projection — the matrix the shader's uniform block carries.
/// Example:
///     let vp = camera::view_projection(cam, aspect);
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
/// the no-clip default — M4-T6 swaps the movement source to the Jolt
/// character body (R-CAM-3 gravity/jump arrive with it).
struct FpConfig {
    move_speed:       f64  = 4.0,    // m/s base (walk) speed
    sprint_mult:      f64  = 2.0,    // speed multiplier while sprinting
    crouch_mult:      f64  = 0.4,    // speed multiplier while crouching
    look_sensitivity: f64  = 0.0025, // radians per pixel
    invert_y:         bool = false,  // true = mouse down looks up
    pitch_limit_deg:  f64  = 89.0,
    fly:              bool = true,   // no-clip movement (default per PLAN M1-T8)
}

/// One frame of controller input — plain data, the shape M5-T4's action
/// layer will fill from the window event snapshot (R-INP-7: one snapshot
/// per frame). Axes run -1..1; the capture toggle is an edge (the bind
/// action fired this frame), mouse deltas are pixels since the last frame.
struct FrameInput {
    forward:         f64  = 0.0,  // -1..1 (back..forward, S..W)
    right:           f64  = 0.0,  // -1..1 (left..right, A..D)
    up:              f64  = 0.0,  // -1..1 (fly: down..up, C..Space)
    sprint:          bool = false,
    crouch:          bool = false,
    mouse_dx:        f64  = 0.0,
    mouse_dy:        f64  = 0.0,
    capture_pressed: bool = false,
}

/// Controller state: whether the cursor is captured (R-INP-5), the window
/// whose cursor mode is mirrored (0 = headless — no shim side effects, the
/// unit tests' mode), and the tuning.
struct FpState {
    window:   u64      = 0,
    captured: bool     = false,
    cfg:      FpConfig = FpConfig { .. },
}

/// Controller state for `window`, starting `captured` and applying it to
/// the shim right away (window 0: state only). The game's normal entry:
/// capture on first click, release on Escape, both via capture_pressed.
/// Example:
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
///     if camera::cursor_mode(w.handle) == camera::CURSOR_CAPTURED { ... }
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
///    length-clamped so diagonals are not faster; fly mode adds the up
///    axis along world y. Non-fly ignores `up` for now — gravity/jump
///    land with the physics body at M4-T6.
/// Movement is not gated on capture (the action layer's contexts decide
/// what reaches FrameInput; R-INP-4).
/// Example:
///     camera::update(cam, st, frame_input, dt);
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

    // 3. Movement: yaw-relative, dt-scaled.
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
