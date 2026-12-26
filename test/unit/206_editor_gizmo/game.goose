// M6-T4 unit: the transform gizmo's drag math (R-EDIT-2 "transform
// gizmo (translate/rotate/scale, snap increments, axis planes)").
//
// The drags are pure functions of (start transform, pixel delta since
// grab): the values below pin the mouse-delta math exactly (an axis
// handle keeps only its component; a plane handle removes the normal;
// rotate's angle = dx * sensitivity; scale's factor = 1 + dx *
// sensitivity, clamped), the snap quantization, and the drag lifecycle
// (begin snapshots, apply is drift-free, end clears). Pure Goose,
// deterministic stdout vs expected.txt.
import engine from "../../..";
import engine.editor;
import engine.camera;
import engine.scene;
import vec;
import quat;
import math;

fn near(a: f64, b: f64) -> bool {
    let d = a - b;
    if d < 0.0 { return -d < 1e-12; }
    return d < 1e-12;
}

fn near3(a: vec3<f64>, b: vec3<f64>) -> bool {
    return near(a.x, b.x) && near(a.y, b.y) && near(a.z, b.z);
}

fn near4(a: quat<f64>, b: quat<f64>) -> bool {
    return near(a.x, b.x) && near(a.y, b.y) && near(a.z, b.z)
        && near(a.w, b.w);
}

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

fn main() {
    // The test camera at the origin, unrotated: right = +x, forward = -z,
    // up = +y — the raw screen motion maps to world axes exactly.
    var cam = camera::camera_new();
    cam.pos = vec3<f64> { 0.0, 0.0, 0.0 };
    cam.yaw = 0.0;
    cam.pitch = 0.0;
    let s = editor::GIZMO_PX_SCALE;

    // Orbit guides follow object size and local axes, centered at the pivot.
    var shell = editor::shell_new();
    shell.vp_w = 1200.0;
    shell.vp_h = 900.0;
    let vp = camera::view_projection(cam, 4.0 / 3.0);
    let half = vec3<f64> { 0.5, 0.5, 0.5 };
    let unit = vec3<f64> { 1.0, 1.0, 1.0 };
    let q = editor::insp_rotation(0.0, 0.0, 90.0);
    let far = compose(vec3<f64> { 0.0, 0.0, -8.0 }, q, unit);
    let close = compose(vec3<f64> { 0.0, 0.0, -4.0 }, q, unit);
    check("far orbit", editor::orbit_project(shell, vp, far, half, 1.0));
    let radius = 0.5 - shell.orbit_points[193];
    check("local X rotated up", radius > 0.0 && shell.orbit_points[192] == 0.5);
    check("near orbit", editor::orbit_project(shell, vp, close, half, 1.0));
    check("half distance doubles radius", abs(0.5 - shell.orbit_points[193] - 2.0 * radius) < 0.00001);
    let off = compose(vec3<f64> { 0.4, 0.2, -1.0 }, q, unit);
    check("close orbit", editor::orbit_project(shell, vp, off, half, 1.0));
    let cx, cy, front = editor::world_to_px(vp, vec3<f64> { 0.4, 0.2, -1.0 }, 1.0, 1.0);
    for i in 0..3 {
        let k = i * 96;
        check("opposite points share projected pivot", front &&
              abs(shell.orbit_points[k] + shell.orbit_points[k+48] - 2.0*cx) < 0.00001 &&
              abs(shell.orbit_points[k+1] + shell.orbit_points[k+49] - 2.0*cy) < 0.00001);
    }
    let local_turn = editor::orbit_rotate(q, PI / 2.0, 0, 0.0);
    check("local X stays fixed", near3(rotate(local_turn, vec3<f64> { 1.0, 0.0, 0.0 }),
                                       vec3<f64> { 0.0, 1.0, 0.0 }));

    // --- snap_value: the quantizer ----------------------------------------
    check("snap 1.23/0.5", near(editor::snap_value(1.23, 0.5), 1.0));
    check("snap 1.3/0.5", near(editor::snap_value(1.3, 0.5), 1.5));
    check("snap -1.23/0.5", near(editor::snap_value(-1.23, 0.5), -1.0));
    check("snap 2.0/0.5 exact", near(editor::snap_value(2.0, 0.5), 2.0));
    check("snap off", near(editor::snap_value(1.23, 0.0), 1.23));
    check("snap negative incr", near(editor::snap_value(1.23, -0.5), 1.23));

    // --- translate: axis handles keep their component ----------------------
    let zero = vec3<f64> { 0.0, 0.0, 0.0 };
    let dx100 = vec2<f64> { 100.0, 0.0 };
    let dy100 = vec2<f64> { 0.0, 100.0 };
    var p = editor::gizmo_translate(zero, dx100, cam,
                                    editor::GIZMO_HANDLE_X, 0.0, s);
    check("axis X: +100px right -> +1 world x", near3(p,
          vec3<f64> { 1.0, 0.0, 0.0 }));
    p = editor::gizmo_translate(zero, dy100, cam,
                                editor::GIZMO_HANDLE_X, 0.0, s);
    check("axis X: vertical drag ignored", near3(p, zero));
    p = editor::gizmo_translate(zero, dy100, cam,
                                editor::GIZMO_HANDLE_Y, 0.0, s);
    check("axis Y: +100px down -> -1 world y", near3(p,
          vec3<f64> { 0.0, -1.0, 0.0 }));
    p = editor::gizmo_translate(zero, dx100, cam,
                                editor::GIZMO_HANDLE_Z, 0.0, s);
    check("axis Z: horizontal drag ignored", near3(p, zero));
    // The start transform offsets the result (the drag is absolute).
    let start = vec3<f64> { 5.0, -2.0, 3.0 };
    p = editor::gizmo_translate(start, dx100, cam,
                                editor::GIZMO_HANDLE_X, 0.0, s);
    check("axis X from start", near3(p, vec3<f64> { 6.0, -2.0, 3.0 }));

    // --- translate: snap quantizes the moved axis --------------------------
    p = editor::gizmo_translate(zero, vec2<f64> { 130.0, 0.0 }, cam,
                                editor::GIZMO_HANDLE_X, 0.5, s);
    check("axis X snap 0.5", near3(p, vec3<f64> { 1.5, 0.0, 0.0 }));
    p = editor::gizmo_translate(zero, vec2<f64> { 120.0, 0.0 }, cam,
                                editor::GIZMO_HANDLE_X, 0.5, s);
    check("axis X snap 1.2 -> 1.0", near3(p, vec3<f64> { 1.0, 0.0, 0.0 }));

    // --- translate: plane handles remove the normal ------------------------
    // XZ plane (normal y): the vertical component drops, y stays.
    p = editor::gizmo_translate(vec3<f64> { 0.0, 5.0, 0.0 },
          vec2<f64> { 100.0, 100.0 }, cam, editor::GIZMO_PLANE_XZ, 0.0, s);
    check("plane XZ: normal component removed", near3(p,
          vec3<f64> { 1.0, 5.0, 0.0 }));
    // XY plane (normal z): the raw motion is already in-plane.
    p = editor::gizmo_translate(vec3<f64> { 0.0, 0.0, 2.0 }, dx100, cam,
                                editor::GIZMO_HANDLE_X, 0.0, s);
    check("axis X unaffected by plane logic", near3(p,
          vec3<f64> { 1.0, 0.0, 2.0 }));
    p = editor::gizmo_translate(vec3<f64> { 0.0, 0.0, 2.0 },
          vec2<f64> { 100.0, 100.0 }, cam, editor::GIZMO_PLANE_XY, 0.0, s);
    check("plane XY: in-plane motion", near3(p,
          vec3<f64> { 1.0, -1.0, 2.0 }));
    // Plane snap: both free coordinates quantize (x, z here).
    p = editor::gizmo_translate(zero, vec2<f64> { 130.0, 120.0 }, cam,
                                editor::GIZMO_PLANE_XZ, 0.5, s);
    check("plane XZ snap", near3(p, vec3<f64> { 1.5, 0.0, 0.0 }));

    // --- rotate: the angle = dx * sensitivity, world-space pre-multiplied --
    let idq = quat<f64> { 0.0, 0.0, 0.0, 1.0 };
    var q = editor::gizmo_rotate(idq, dx100, editor::GIZMO_HANDLE_Y, 0.0);
    check("rotate Y: 100px -> 1 rad", near4(q,
          angle_axis(100.0 * editor::GIZMO_ROTATE_SENS,
                     vec3<f64> { 0.0, 1.0, 0.0 })));
    // Snap in degrees: 0.1 rad = 5.73° -> 0 (round(5.73/15) = 0);
    // 0.4 rad = 22.9° -> 30.
    q = editor::gizmo_rotate(idq, vec2<f64> { 10.0, 0.0 },
                             editor::GIZMO_HANDLE_Y, 15.0);
    check("rotate snap 15deg: 5.7 -> 0", near4(q, idq));
    q = editor::gizmo_rotate(idq, vec2<f64> { 40.0, 0.0 },
                             editor::GIZMO_HANDLE_Y, 15.0);
    check("rotate snap 15deg: 22.9 -> 30", near4(q,
          angle_axis(radians(30.0), vec3<f64> { 0.0, 1.0, 0.0 })));
    // Pre-multiplied: the delta lands in the world frame, on top of start.
    let start_q = angle_axis(radians(90.0), vec3<f64> { 0.0, 0.0, 1.0 });
    q = editor::gizmo_rotate(start_q, dx100, editor::GIZMO_HANDLE_X, 0.0);
    check("rotate pre-multiplied", near4(q,
          mul(angle_axis(100.0 * editor::GIZMO_ROTATE_SENS,
                         vec3<f64> { 1.0, 0.0, 0.0 }), start_q)));

    // --- scale: the factor = 1 + dx * sensitivity, clamped -----------------
    let one = vec3<f64> { 1.0, 1.0, 1.0 };
    var sc = editor::gizmo_scale(one, dx100, editor::GIZMO_HANDLE_Y, 0.0);
    check("scale Y: 100px -> 1.5", near3(sc, vec3<f64> { 1.0, 1.5, 1.0 }));
    sc = editor::gizmo_scale(one, dx100, editor::GIZMO_HANDLE_CENTER, 0.0);
    check("scale center: uniform 1.5", near3(sc,
          vec3<f64> { 1.5, 1.5, 1.5 }));
    sc = editor::gizmo_scale(one, dy100, editor::GIZMO_HANDLE_X, 0.0);
    check("scale: vertical ignored", near3(sc, one));
    sc = editor::gizmo_scale(one, vec2<f64> { 105.0, 0.0 },
                             editor::GIZMO_HANDLE_X, 0.1);
    check("scale factor snap 0.1", near(sc.x, 1.5) && near(sc.y, 1.0)
          && near(sc.z, 1.0));
    sc = editor::gizmo_scale(one, vec2<f64> { -1000.0, 0.0 },
                             editor::GIZMO_HANDLE_X, 0.0);
    check("scale clamped at 0.01", near(sc.x, 0.01) && near(sc.y, 1.0));

    // --- the drag lifecycle: begin snapshots, apply is drift-free ----------
    var t = scene::Transform { .. };
    t.pos = vec3<f64> { 1.0, 2.0, 3.0 };
    var sel = editor::selection_new();
    check("selection starts clean",
          sel.entity == scene::ENTITY_NONE && sel.hover == scene::ENTITY_NONE
          && sel.mode == editor::GIZMO_TRANSLATE && sel.snap == 0.0
          && sel.drag.active == false);
    editor::gizmo_drag_begin(sel.drag, t, editor::GIZMO_HANDLE_X, 10.0, 20.0);
    check("drag active after begin", sel.drag.active);
    check("drag handle stored", sel.drag.handle == editor::GIZMO_HANDLE_X);
    // Apply at (110, 20): dpx = (100, 0) -> +1 world x from the snapshot.
    let nt = editor::gizmo_drag_apply(sel.drag, sel.mode, cam, 110.0, 20.0,
                                      0.0, s);
    check("drag apply: pos from snapshot + delta", near3(nt.pos,
          vec3<f64> { 2.0, 2.0, 3.0 }));
    check("drag apply: rot untouched", near4(nt.rot, t.rot));
    check("drag apply: scale untouched", near3(nt.scale, t.scale));
    // A second apply from the SAME grab point (no accumulation): moving
    // further only extends from the snapshot.
    let nt2 = editor::gizmo_drag_apply(sel.drag, sel.mode, cam, 210.0, 20.0,
                                       0.0, s);
    check("drag apply: no drift (snapshot-based)", near3(nt2.pos,
          vec3<f64> { 3.0, 2.0, 3.0 }));
    // A rotate drag rides the same lifecycle.
    editor::gizmo_drag_begin(sel.drag, t, editor::GIZMO_HANDLE_Y, 0.0, 0.0);
    let nt3 = editor::gizmo_drag_apply(sel.drag, editor::GIZMO_ROTATE, cam,
                                       100.0, 0.0, 0.0, s);
    check("rotate drag applies", near4(nt3.rot,
          angle_axis(100.0 * editor::GIZMO_ROTATE_SENS,
                     vec3<f64> { 0.0, 1.0, 0.0 })));
    check("rotate drag: pos untouched", near3(nt3.pos, t.pos));
    editor::gizmo_drag_end(sel.drag);
    check("drag end clears", !sel.drag.active);
    let nt4 = editor::gizmo_drag_apply(sel.drag, editor::GIZMO_TRANSLATE,
                                       cam, 999.0, 999.0, 0.0, s);
    check("inactive drag = start transform", near3(nt4.pos, t.pos));

    print("gizmo ok");
}
