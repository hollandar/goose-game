// M6-T4 unit: the editor's picking math (R-EDIT-2 "pick entity by
// click").
//
// screen_ray maps a viewport pixel to a world ray through the active
// camera (the inverse of camera::projection's mapping — pinned by a
// project-then-ray round trip through the REAL projection matrix, for
// both the perspective and the ortho camera); pick_at takes the nearest
// ray-vs-AABB hit; pick_mouse adds the viewport-rect gate; world_to_px
// projects world points back to pixels. Pure Goose (no device): the
// camera is a plain camera::Camera, deterministic stdout vs expected.txt.
import engine from "../../..";
import engine.editor;
import engine.camera;
import engine.scene;
import engine.geometry;
import vec;
import math;

fn near(a: f64, b: f64) -> bool {
    let d = a - b;
    if d < 0.0 { return -d < 1e-9; }
    return d < 1e-9;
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

fn main() {
    // The test camera: a bit back and above the origin, looking slightly
    // down (the viewport's default pose's shape), 60° vertical fov.
    var cam = camera::camera_new();
    cam.pos = vec3<f64> { 0.0, 2.0, 5.0 };
    cam.yaw = 0.0;
    cam.pitch = radians(-20.0);
    cam.fov_deg = 60.0;
    cam.near = 0.1;
    cam.far = 100.0;
    let W = 1280.0;
    let H = 720.0;
    let aspect = W / H;
    let f = camera::forward(cam);
    let r = camera::right(cam);
    let u = cross(r, f);
    let th = tan(radians(cam.fov_deg) * 0.5);

    // --- screen_ray: the center pixel runs through the camera's forward --
    let c_ray = editor::screen_ray(cam, W * 0.5, H * 0.5, W, H);
    check("center ray origin = camera", near3(c_ray.origin, cam.pos));
    check("center ray dir = forward", near3(normalize(c_ray.dir), normalize(f)));

    // --- the edges/bounds land on the frustum's corner directions --------
    let rr = editor::screen_ray(cam, W, H * 0.5, W, H); // right edge, mid height
    check("right edge dir", near3(normalize(rr.dir),
          normalize(f + r * (aspect * th))));
    let tr = editor::screen_ray(cam, W * 0.5, 0.0, W, H); // top edge, mid width
    check("top edge dir", near3(normalize(tr.dir), normalize(f + u * th)));
    let br = editor::screen_ray(cam, W * 0.5, H, W, H); // bottom edge
    check("bottom edge dir", near3(normalize(br.dir), normalize(f - u * th)));

    // --- the project-then-ray round trip through the REAL projection ----
    // A point in front of the camera projects to a pixel (world_to_px);
    // screen_ray through that pixel must run back through the point.
    let vp = camera::view_projection(cam, aspect);
    let p = cam.pos + f * 7.0 + r * 1.5 + u * 0.7;
    let px, py, front = editor::world_to_px(vp, p, W, H);
    check("front point in front", front);
    let back = editor::screen_ray(cam, px, py, W, H);
    // Distance from p to the ray: the perpendicular offset.
    let to_p = p - back.origin;
    let t_proj = dot(to_p, normalize(back.dir));
    let perp = to_p - normalize(back.dir) * t_proj;
    check("round trip through projection", length(perp) < 1e-9);
    check("round trip: point in front along the ray", t_proj > 0.0);

    // --- world_to_px: the camera axis lands on the center pixel; the
    //     half-behind point reports front == false -------------------------
    let axis_p = cam.pos + f * 5.0;
    let ax, ay, ax_front = editor::world_to_px(vp, axis_p, W, H);
    check("axis point front", ax_front);
    check("axis point = center pixel", near(ax, W * 0.5) && near(ay, H * 0.5));
    let behind_p = cam.pos - f * 5.0;
    let _, _, b_front = editor::world_to_px(vp, behind_p, W, H);
    check("behind point not front", !b_front);

    // --- the ortho camera: parallel rays, the origin carries the offset --
    var ocam = camera::camera_new();
    ocam.pos = vec3<f64> { 0.0, 0.0, 5.0 };
    ocam.yaw = 0.0;
    ocam.pitch = 0.0;
    ocam.ortho = true;
    ocam.ortho_size = 3.0;
    let oray = editor::screen_ray(ocam, W * 0.5, H * 0.5, W, H);
    check("ortho center dir = forward", near3(normalize(oray.dir),
          normalize(camera::forward(ocam))));
    check("ortho center origin = camera", near3(oray.origin, ocam.pos));
    let oray_r = editor::screen_ray(ocam, W, H * 0.5, W, H);
    check("ortho parallel", near3(normalize(oray_r.dir), normalize(oray.dir)));
    let expect_o = ocam.pos + r * (aspect * ocam.ortho_size);
    check("ortho right-edge origin offset", near3(oray_r.origin, expect_o));
    // The ortho round trip too.
    let ovp = camera::view_projection(ocam, aspect);
    let op = oray.origin + oray.dir * 4.0 + r * 0.8 + u * (-0.4);
    let opx, opy, op_front = editor::world_to_px(ovp, op, W, H);
    check("ortho round trip front", op_front);
    let ob = editor::screen_ray(ocam, opx, opy, W, H);
    let o_to = op - ob.origin;
    let o_t = dot(o_to, normalize(ob.dir));
    let o_perp = o_to - normalize(ob.dir) * o_t;
    check("ortho round trip", length(o_perp) < 1e-9);

    // --- pick_at: nearest hit, miss, empty, inside ------------------------
    // A flat camera at the origin looking down -z; two boxes on the axis.
    var flat = camera::camera_new();
    flat.pos = vec3<f64> { 0.0, 0.0, 0.0 };
    flat.yaw = 0.0;
    flat.pitch = 0.0;
    let a_near = editor::PickEntry { entity: 11,
        aabb: geometry::aabb_from_center_extents(
            vec3<f64> { 0.0, 0.0, -5.0 }, vec3<f64> { 1.0, 1.0, 1.0 }) };
    let a_far = editor::PickEntry { entity: 22,
        aabb: geometry::aabb_from_center_extents(
            vec3<f64> { 0.0, 0.0, -10.0 }, vec3<f64> { 0.5, 0.5, 0.5 }) };
    let entries: editor::PickEntry[3] = [a_near, a_far, a_near];
    let center_ray = editor::screen_ray(flat, 320.0, 180.0, 640.0, 360.0);
    check("center ray hits the near entity",
          editor::pick_at(entries, center_ray) == 11);
    // The miss: an entry far off to the side.
    let off = editor::PickEntry { entity: 33,
        aabb: geometry::aabb_from_center_extents(
            vec3<f64> { 10.0, 0.0, -5.0 }, vec3<f64> { 1.0, 1.0, 1.0 }) };
    let miss_entries: editor::PickEntry[1] = [off];
    check("miss = ENTITY_NONE",
          editor::pick_at(miss_entries, center_ray) == scene::ENTITY_NONE);
    let none_entries: editor::PickEntry[0] = [];
    check("empty list = ENTITY_NONE",
          editor::pick_at(none_entries, center_ray) == scene::ENTITY_NONE);
    // A ray starting inside an entry hits it (t = 0).
    let inside = geometry::ray_new(vec3<f64> { 0.0, 0.0, -5.0 },
                                   vec3<f64> { 1.0, 0.0, 0.0 });
    check("ray inside hits at t=0", editor::pick_at(entries, inside) == 11);
    // A ray pointing away misses.
    let away = geometry::ray_new(vec3<f64> { 0.0, 0.0, 0.0 },
                                 vec3<f64> { 0.0, 0.0, 1.0 });
    check("ray away = ENTITY_NONE",
          editor::pick_at(entries, away) == scene::ENTITY_NONE);

    // --- pick_mouse: the rect gate + the pixel mapping --------------------
    // The image rect at (100, 50), 640x360: the cursor at its center maps
    // to the pixel (320, 180) — the same pick as screen_ray there.
    let vm = editor::pick_mouse(entries, flat, 100.0, 50.0, 640.0, 360.0,
                                100.0 + 320.0, 50.0 + 180.0);
    check("pick_mouse center = pick_at center", vm == 11);
    let left = editor::pick_mouse(entries, flat, 100.0, 50.0, 640.0, 360.0,
                                  99.0, 230.0);
    check("pick_mouse left of rect = ENTITY_NONE",
          left == scene::ENTITY_NONE);
    let right = editor::pick_mouse(entries, flat, 100.0, 50.0, 640.0, 360.0,
                                   740.0, 230.0);
    check("pick_mouse past right edge = ENTITY_NONE",
          right == scene::ENTITY_NONE);
    let above = editor::pick_mouse(entries, flat, 100.0, 50.0, 640.0, 360.0,
                                   420.0, 49.0);
    check("pick_mouse above rect = ENTITY_NONE",
          above == scene::ENTITY_NONE);
    let noimg = editor::pick_mouse(entries, flat, 0.0, 0.0, 0.0, 0.0,
                                   10.0, 10.0);
    check("pick_mouse no image = ENTITY_NONE",
          noimg == scene::ENTITY_NONE);

    // --- gizmo_handle_pos: the hit-test anchors ---------------------------
    let ctr = vec3<f64> { 1.0, 2.0, 3.0 };
    check("axis X anchor", near3(editor::gizmo_handle_pos(
        editor::GIZMO_HANDLE_X, ctr, 2.0),
          vec3<f64> { 3.0, 2.0, 3.0 }));
    check("axis Y anchor", near3(editor::gizmo_handle_pos(
        editor::GIZMO_HANDLE_Y, ctr, 2.0),
          vec3<f64> { 1.0, 4.0, 3.0 }));
    check("plane XY anchor", near3(editor::gizmo_handle_pos(
        editor::GIZMO_PLANE_XY, ctr, 2.0),
          vec3<f64> { 1.0 + 1.25, 2.0 + 1.25, 3.0 }));
    check("center anchor", near3(editor::gizmo_handle_pos(
        editor::GIZMO_HANDLE_CENTER, ctr, 2.0), ctr));

    print("picking ok");
}
