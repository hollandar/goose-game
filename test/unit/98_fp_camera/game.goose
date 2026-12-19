// M1-T8 unit: first-person camera — the camera component's view/projection
// build (R-CAM-1) and the FP controller (R-CAM-2 fly mode) checked against
// hand-computed golden values: yaw/pitch -> forward vectors, the identity
// view at the origin, perspective/ortho projection columns, mouse-look
// deltas with sensitivity/invert-Y, the ±89° pitch clamp, capture-gated
// look (R-INP-5), and yaw-relative WASD with sprint/crouch multipliers,
// diagonal clamping, fly-up and dt scaling. Pure Goose, no window (FpState
// runs with window == 0, so update() takes no shim path), deterministic
// stdout compared against expected.txt by tools/run_tests.py.
import engine from "../../..";
import engine.camera;
import std;
import math;
import vec;
import mat; // transform_point (view_projection golden)

fn near(a: f64, b: f64) -> bool {
    let d = a - b;
    if d < 0.0 { return -d < 1e-12; }
    return d < 1e-12;
}

fn near3(a: vec3<f64>, b: vec3<f64>) -> bool { near(a.x, b.x) && near(a.y, b.y) && near(a.z, b.z) }

fn near4(a: vec4<f64>, b: vec4<f64>) -> bool { near(a.x, b.x) && near(a.y, b.y) && near(a.z, b.z) && near(a.w, b.w) }

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

fn main() {
    // --- Camera component: defaults & render tags (R-CAM-1) ----------------
    var cam = camera::camera_new();
    check("camera: defaults", cam.fov_deg == 70.0 && cam.near == 0.1 && cam.far == 500.0
          && !cam.ortho && cam.ortho_size == 5.0
          && cam.flags == (camera::F_CAM_MAIN | camera::F_CAM_SCENE));
    check("camera: render tags are distinct bits",
          camera::F_CAM_MAIN != camera::F_CAM_SCENE && camera::F_CAM_SCENE != camera::F_CAM_EDITOR
          && camera::F_CAM_MAIN != camera::F_CAM_EDITOR);

    // --- Orientation conventions --------------------------------------------
    // Right-handed, y up, yaw 0 looks down -z, +yaw turns left (toward -x),
    // +pitch looks up: forward = (-sin y cos p, sin p, -cos y cos p).
    cam = camera::camera_new();
    check("forward: yaw 0 pitch 0 is -z", near3(camera::forward(cam), vec3<f64> { 0.0, 0.0, -1.0 }));
    cam.yaw = radians(90.0);
    check("forward: +yaw 90 turns to -x", near3(camera::forward(cam), vec3<f64> { -1.0, 0.0, 0.0 }));
    cam = camera::camera_new();
    cam.pitch = radians(30.0);
    check("forward: +pitch looks up", near3(camera::forward(cam), vec3<f64> { 0.0, 0.5, -0.8660254037844386 }));
    cam.yaw = radians(90.0);
    check("forward: yaw+pitch compose", near3(camera::forward(cam), vec3<f64> { -0.8660254037844386, 0.5, 0.0 }));
    check("right: yaw 0 is +x", near3(camera::right(camera::camera_new()), vec3<f64> { 1.0, 0.0, 0.0 }));
    var cam_r = camera::camera_new();
    cam_r.yaw = radians(90.0);
    check("right: yaw 90 is -z", near3(camera::right(cam_r), vec3<f64> { 0.0, 0.0, -1.0 }));
    check("forward_flat ignores pitch", near3(camera::forward_flat(camera::camera_new()),
          vec3<f64> { 0.0, 0.0, -1.0 }));

    // --- View matrix ----------------------------------------------------------
    // At the origin looking down -z with y up, the view is the identity.
    var v = camera::view(camera::camera_new());
    check("view: identity at origin", near4(v[0], vec4<f64> { 1.0, 0.0, 0.0, 0.0 })
          && near4(v[1], vec4<f64> { 0.0, 1.0, 0.0, 0.0 })
          && near4(v[2], vec4<f64> { 0.0, 0.0, 1.0, 0.0 })
          && near4(v[3], vec4<f64> { 0.0, 0.0, 0.0, 1.0 }));
    // Pure translation: look_at's rotation stays identity, col3 = -pos.
    var cam_t = camera::camera_new();
    cam_t.pos = vec3<f64> { 1.0, 2.0, 3.0 };
    v = camera::view(cam_t);
    check("view: translation column", near4(v[3], vec4<f64> { -1.0, -2.0, -3.0, 1.0 })
          && near4(v[0], vec4<f64> { 1.0, 0.0, 0.0, 0.0 }));
    // Yaw 90 (looking -x): look_at's col0 is (s.x, u.x, -f.x, 0) with
    // s = right = (0,0,-1), u = (0,1,0), f = (-1,0,0) -> (0, 0, 1, 0).
    var cam_y = camera::camera_new();
    cam_y.yaw = radians(90.0);
    v = camera::view(cam_y);
    check("view: yaw 90 col0", near4(v[0], vec4<f64> { 0.0, 0.0, 1.0, 0.0 }));
    // Degenerate-pitch guard: a directly edited past-the-pole camera still
    // produces a finite view (no NaN from look_at's parallel up).
    var cam_p = camera::camera_new();
    cam_p.pitch = radians(120.0);
    v = camera::view(cam_p);
    var finite = true;
    for i in 0..4 {
        let c = v[i];
        if is_nan(c.x) || is_nan(c.y) || is_nan(c.z) || is_nan(c.w) { finite = false; }
    }
    check("view: degenerate pitch stays finite", finite);

    // --- Projection matrices ----------------------------------------------------
    // Perspective golden values: 60_geometry's mat::perspective(90 deg,
    // aspect 1, near 1, far 100) columns, except the y column — camera::
    // projection negates it for Vulkan's y-down NDC (see flip_y_vulkan).
    var cam_pj = camera::camera_new();
    cam_pj.fov_deg = 90.0;
    cam_pj.near = 1.0;
    cam_pj.far = 100.0;
    var p = camera::projection(cam_pj, 1.0);
    check("projection: perspective col0", near4(p[0], vec4<f64> { 1.0, 0.0, 0.0, 0.0 }));
    // The Vulkan y flip: f = 1/tan(45 deg) = 1, negated (world-up ->
    // ndc.y -1 -> the top row of Vulkan's y-down framebuffer).
    check("projection: perspective col1 flipped", near4(p[1], vec4<f64> { 0.0, -1.0, 0.0, 0.0 }));
    check("projection: perspective col2", near(p[2].z, 100.0 / (1.0 - 100.0)) && near(p[2].w, -1.0));
    check("projection: perspective col3", near(p[3].z, 1.0 * 100.0 / (1.0 - 100.0)));
    // Ortho: ortho_size 2 (vertical half-extent), aspect 2 -> ortho(-4, 4,
    // -2, 2, 1, 10): col0.x = 2/8, col1.y = -2/4 (the Vulkan y flip),
    // col3.z = 1/(1-10).
    var cam_o = camera::camera_new();
    cam_o.ortho = true;
    cam_o.ortho_size = 2.0;
    cam_o.near = 1.0;
    cam_o.far = 10.0;
    var o = camera::projection(cam_o, 2.0);
    check("projection: ortho col0", near4(o[0], vec4<f64> { 0.25, 0.0, 0.0, 0.0 }));
    check("projection: ortho col1 flipped", near4(o[1], vec4<f64> { 0.0, -0.5, 0.0, 0.0 }));
    check("projection: ortho col3", near4(o[3], vec4<f64> { 0.0, 0.0, 1.0 / (1.0 - 10.0), 1.0 }));
    // view_projection is view . projection: ZO depth puts a point at the
    // near plane on z = 0 and at the far plane on z = 1 (perspective depth
    // is nonlinear between — the endpoints are the golden values); x/y stay
    // 0 on the view axis.
    var vp = camera::view_projection(cam_pj, 1.0);
    var tn = transform_point(vp, vec3<f64> { 0.0, 0.0, -1.0 });
    var tf = transform_point(vp, vec3<f64> { 0.0, 0.0, -100.0 });
    check("view_projection: near plane maps to z 0", near(tn.z, 0.0) && near(tn.x, 0.0) && near(tn.y, 0.0));
    check("view_projection: far plane maps to z 1", near(tf.z, 1.0));

    // --- FP config defaults ------------------------------------------------------
    var cfg = camera::FpConfig { .. };
    check("fp: config defaults", cfg.move_speed == 4.0 && cfg.sprint_mult == 2.0
          && cfg.crouch_mult == 0.4 && cfg.look_sensitivity == 0.0025
          && !cfg.invert_y && cfg.pitch_limit_deg == 89.0 && cfg.fly);
    var st0 = camera::FpState { .. };
    check("fp: state defaults", st0.window == 0 && !st0.captured && st0.cfg.move_speed == 4.0);
    check("fp: headless fp_new keeps state only", camera::fp_new(0, true).captured);

    // --- Mouse-look: sensitivity, invert-Y, clamp (R-CAM-2/R-INP-5) ------------
    var caml = camera::camera_new();
    var stl = camera::FpState { .. };
    stl.captured = true;
    var lin = camera::FrameInput { mouse_dx: 100.0 };
    camera::update(caml, stl, lin, 0.0);
    check("look: dx 100 px turns yaw -0.25 rad", near(caml.yaw, -0.25));
    check("look: movement skipped at dt 0", near3(caml.pos, vec3<f64> { 0.0, 0.0, 0.0 }));
    var lin2 = camera::FrameInput { mouse_dy: 100.0 };
    camera::update(caml, stl, lin2, 0.0);
    check("look: dy 100 px looks down", near(caml.pitch, -0.25));
    // The clamp: any large delta saturates at +/- pitch_limit.
    camera::update(caml, stl, camera::FrameInput { mouse_dy: 1.0e6 }, 0.0);
    check("look: pitch clamps at -89 deg", near(caml.pitch, -radians(89.0)));
    camera::update(caml, stl, camera::FrameInput { mouse_dy: -2.0e6 }, 0.0);
    check("look: pitch clamps at +89 deg", near(caml.pitch, radians(89.0)));
    // invert-Y flips the pitch sign only.
    var cami = camera::camera_new();
    var sti = camera::FpState { .. };
    sti.captured = true;
    sti.cfg.invert_y = true;
    camera::update(cami, sti, camera::FrameInput { mouse_dy: 100.0 }, 0.0);
    check("look: invert-Y looks up on dy+", near(cami.pitch, 0.25) && near(cami.yaw, 0.0));
    // Sensitivity scales both axes linearly.
    var cams = camera::camera_new();
    var sts = camera::FpState { .. };
    sts.captured = true;
    sts.cfg.look_sensitivity = 0.005;
    camera::update(cams, sts, camera::FrameInput { mouse_dx: 40.0, mouse_dy: 40.0 }, 0.0);
    check("look: sensitivity 0.005", near(cams.yaw, -0.2) && near(cams.pitch, -0.2));

    // --- Capture gating (R-INP-5) ---------------------------------------------------
    var camg = camera::camera_new();
    var stg = camera::FpState { .. }; // captured = false
    camera::update(camg, stg, camera::FrameInput { mouse_dx: 100.0 }, 0.0);
    check("capture: free cursor ignores look", near(camg.yaw, 0.0));
    camera::update(camg, stg, camera::FrameInput { capture_pressed: true }, 0.0);
    check("capture: toggle captures", stg.captured);
    camera::update(camg, stg, camera::FrameInput { mouse_dx: 100.0 }, 0.0);
    check("capture: captured feeds look", near(camg.yaw, -0.25));
    camera::update(camg, stg, camera::FrameInput { capture_pressed: true }, 0.0);
    check("capture: toggle releases", !stg.captured);
    camera::update(camg, stg, camera::FrameInput { mouse_dx: 100.0 }, 0.0);
    check("capture: released again ignores look", near(camg.yaw, -0.25));
    // Movement is not capture-gated (contexts decide at the action layer);
    // it stays yaw-relative: yaw is -0.25 from the look above, so W covers
    // 4 m along forward_flat(-0.25) = (sin .25, 0, -cos .25).
    camera::update(camg, stg, camera::FrameInput { forward: 1.0 }, 1.0);
    check("capture: movement runs while free",
          near3(camg.pos, vec3<f64> { 0.9896158370180918, 0.0, -3.875649686842579 }));

    // --- Movement: yaw-relative WASD + modifiers (R-CAM-2) --------------------------
    var camm = camera::camera_new();
    var stm = camera::FpState { .. };
    camera::update(camm, stm, camera::FrameInput { forward: 1.0 }, 1.0);
    check("move: W 1 s at 4 m/s", near3(camm.pos, vec3<f64> { 0.0, 0.0, -4.0 }));
    camera::update(camm, stm, camera::FrameInput { forward: -1.0 }, 0.5);
    check("move: S 0.5 s reverses", near3(camm.pos, vec3<f64> { 0.0, 0.0, -2.0 }));
    camera::update(camm, stm, camera::FrameInput { right: 1.0 }, 1.0);
    check("move: D 1 s strafes +x", near3(camm.pos, vec3<f64> { 4.0, 0.0, -2.0 }));
    // Yaw-relative: at yaw 90 (facing -x) W moves along -x.
    var camr = camera::camera_new();
    camr.yaw = radians(90.0);
    camera::update(camr, stm, camera::FrameInput { forward: 1.0 }, 1.0);
    check("move: yaw-relative W", near3(camr.pos, vec3<f64> { -4.0, 0.0, 0.0 }));
    // Diagonal clamp: W+D covers 4 m total, not 4*sqrt(2); at yaw 0 the
    // wish direction (1, 0, -1)/sqrt(2) puts x at +4/sqrt(2), z at -4/sqrt(2).
    var camd = camera::camera_new();
    camera::update(camd, stm, camera::FrameInput { forward: 1.0, right: 1.0 }, 1.0);
    check("move: diagonal clamped to speed", near(length(camd.pos), 4.0)
          && near(camd.pos.x, 2.8284271247461903) && near(camd.pos.z, -2.8284271247461903));
    // Sprint x2, crouch x0.4, both x0.8.
    var camsp = camera::camera_new();
    camera::update(camsp, stm, camera::FrameInput { forward: 1.0, sprint: true }, 1.0);
    check("move: sprint doubles speed", near(camsp.pos.z, -8.0));
    camera::update(camsp, stm, camera::FrameInput { forward: 1.0, crouch: true }, 1.0);
    check("move: crouch slows to 0.4x", near(camsp.pos.z, -8.0 - 1.6));
    camera::update(camsp, stm, camera::FrameInput { forward: 1.0, sprint: true, crouch: true }, 1.0);
    check("move: sprint+crouch is 0.8x", near(camsp.pos.z, -8.0 - 1.6 - 3.2));
    // Fly up/down along world y.
    var camu = camera::camera_new();
    camera::update(camu, stm, camera::FrameInput { up: 1.0 }, 1.0);
    check("move: fly up +y", near3(camu.pos, vec3<f64> { 0.0, 4.0, 0.0 }));
    camera::update(camu, stm, camera::FrameInput { up: -1.0 }, 1.0);
    check("move: fly down -y", near3(camu.pos, vec3<f64> { 0.0, 0.0, 0.0 }));
    // Non-fly: no vertical authority until M4-T6's physics body.
    var camw = camera::camera_new();
    var stw = camera::FpState { .. };
    stw.cfg.fly = false;
    camera::update(camw, stw, camera::FrameInput { up: 1.0, forward: 1.0 }, 1.0);
    check("move: non-fly ignores up", near3(camw.pos, vec3<f64> { 0.0, 0.0, -4.0 }));
    // dt guards: zero and negative dt move nothing (look still applies).
    var camz = camera::camera_new();
    camera::update(camz, stm, camera::FrameInput { forward: 1.0 }, 0.0);
    camera::update(camz, stm, camera::FrameInput { forward: 1.0 }, -1.0);
    check("move: dt <= 0 does not move", near3(camz.pos, vec3<f64> { 0.0, 0.0, 0.0 }));

    // --- Shim-facing helpers on a zero handle --------------------------------------
    check("cursor_mode: invalid handle errors", camera::cursor_mode(0) < 0);
    var sth = camera::fp_new(0, false);
    camera::set_captured(sth, true);
    check("set_captured: headless is state-only", sth.captured);

    print("fp camera ok");
}
