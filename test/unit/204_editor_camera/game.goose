// M6-T3 unit: the editor viewport camera (R-EDIT-2 nav / R-CAM-4).
//
// The free-fly editor camera's navigation changes its view matrix (WASD
// moves, mouse-look turns — routed only while the viewport has focus), and
// the "view via scene camera" toggle switches the viewport's
// view/projection source between the editor camera and a scene camera
// entity. Pure Goose: the FP controller runs with window == 0 (no shim
// path) and no physics character is bound, so viewport_update is pure
// math; deterministic stdout compared against expected.txt.
import engine from "../../..";
import engine.editor;
import engine.camera;
import vec;

fn near(a: f64, b: f64) -> bool {
    let d = a - b;
    if d < 0.0 { return -d < 1e-12; }
    return d < 1e-12;
}

fn near3(a: vec3<f64>, b: vec3<f64>) -> bool {
    return near(a.x, b.x) && near(a.y, b.y) && near(a.z, b.z);
}

fn near4(a: vec4<f64>, b: vec4<f64>) -> bool {
    return near(a.x, b.x) && near(a.y, b.y) && near(a.z, b.z) && near(a.w, b.w);
}

fn near_mat(a: vec4<f64>[4], b: vec4<f64>[4]) -> bool {
    return near4(a[0], b[0]) && near4(a[1], b[1])
        && near4(a[2], b[2]) && near4(a[3], b[3]);
}

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

fn main() {
    let dt = 1.0 / 60.0;
    let aspect = 16.0 / 9.0;
    let fwd = camera::FrameInput { forward: 1.0, .. };

    // --- navigation changes the view matrix (focused, editor camera) -------
    var vp = editor::viewport_new();
    check("viewport starts unfocused", vp.focused == false);
    check("viewport starts on the editor camera", vp.use_scene_cam == false);
    let start_pos = vp.cam.pos;
    vp.focused = true;
    let view_before = camera::view(vp.cam);
    editor::viewport_update(vp, camera::camera_new(), fwd, dt);
    check("forward moves the camera", !near3(vp.cam.pos, start_pos));
    let view_after = camera::view(vp.cam);
    check("navigation changes the view matrix",
          !near_mat(view_before, view_after));

    // --- navigation is gated on focus + not-viewing-the-scene-camera -------
    var vp2 = editor::viewport_new();
    let vp2_start = vp2.cam.pos;
    // Unfocused: no movement.
    editor::viewport_update(vp2, camera::camera_new(), fwd, dt);
    check("unfocused: no movement", near3(vp2.cam.pos, vp2_start));
    // Focused but viewing via the scene camera: the editor camera is idle.
    vp2.focused = true;
    vp2.use_scene_cam = true;
    editor::viewport_update(vp2, camera::camera_new(), fwd, dt);
    check("scene-camera view: editor camera idle", near3(vp2.cam.pos, vp2_start));

    // --- the toggle switches the projection source (R-CAM-4) ---------------
    var vp3 = editor::viewport_new();
    let scene = camera::camera_new();
    scene.pos = vec3<f64> { 10.0, 0.0, 0.0 };
    scene.yaw = 1.5;
    scene.fov_deg = 50.0;
    // Toggle off: the viewport renders through the editor camera.
    let m_editor = editor::viewport_view_proj(vp3, scene, aspect);
    check("toggle off = editor camera",
          near_mat(m_editor, camera::view_projection(vp3.cam, aspect)));
    // Toggle on: the viewport renders through the scene camera.
    vp3.use_scene_cam = true;
    let m_scene = editor::viewport_view_proj(vp3, scene, aspect);
    check("toggle on = scene camera",
          near_mat(m_scene, camera::view_projection(scene, aspect)));
    check("toggle switches the projection source",
          !near_mat(m_editor, m_scene));

    print("editor camera ok");
}
