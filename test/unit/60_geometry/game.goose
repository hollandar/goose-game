// M1-T1 unit: geometry & math completion — the stdlib math/mat/quat are
// pinned to reference values (so a stdlib upgrade can't silently move a
// convention the engine builds on), and the engine's geometry module
// (AABB, Sphere, Plane, Frustum, Ray, Rect/Viewport) is checked against
// hand-computed golden values: frustum-plane extraction for perspective,
// ortho and a view-projection pair, the ray-AABB slab test, quat<->mat4
// round-trips across all four Shepperd branches. Pure Goose (no window,
// no Vulkan), environment-independent like 40_accumulator. Deterministic
// stdout is compared against expected.txt by tools/run_tests.py.
import engine from "../../..";
import engine.geometry;
import std;
import math;
import vec;
import mat;
import quat;

fn near(a: f64, b: f64) -> bool {
    let d = a - b;
    if d < 0.0 { return -d < 1e-12; }
    return d < 1e-12;
}

fn near3(a: vec3<f64>, b: vec3<f64>) -> bool { near(a.x, b.x) && near(a.y, b.y) && near(a.z, b.z) }

fn near4(a: vec4<f64>, b: vec4<f64>) -> bool { near(a.x, b.x) && near(a.y, b.y) && near(a.z, b.z) && near(a.w, b.w) }

fn nearq(a: quat<f64>, b: quat<f64>) -> bool {
    near(a.x, b.x) && near(a.y, b.y) && near(a.z, b.z) && near(a.w, b.w)
}

fn nearm(a: vec4<f64>[4], b: vec4<f64>[4]) -> bool {
    near4(a[0], b[0]) && near4(a[1], b[1]) && near4(a[2], b[2]) && near4(a[3], b[3])
}

fn negq(q: quat<f64>) -> quat<f64> { quat<f64> { -q.x, -q.y, -q.z, -q.w } }

// q and -q are the same rotation (the double cover): accept either sign.
fn same_up(a: quat<f64>, b: quat<f64>) -> bool { nearq(a, b) || nearq(a, negq(b)) }

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

fn main() {
    // --- stdlib math: reference values -----------------------------------
    check("math: radians/degrees", near(radians(180.0), PI) && near(degrees(PI / 2.0), 90.0));
    check("math: sqrt", near(sqrt(2.0) * sqrt(2.0), 2.0) && near(sqrt(16.0), 4.0));
    check("math: fract is GLSL-style", near(fract(-1.25), 0.75) && near(fract(2.5), 0.5));
    check("math: smoothstep clamps and interpolates",
          smoothstep(0.0, 1.0, -1.0) == 0.0 && smoothstep(0.0, 1.0, 2.0) == 1.0 && near(smoothstep(0.0, 1.0, 0.5), 0.5));
    check("math: inverse_lerp", near(inverse_lerp(2.0, 4.0, 3.0), 0.5));
    check("math: wrap_angle lands in [-PI, PI)",
          near(wrap_angle(3.0 * PI / 2.0), -PI / 2.0) && near(wrap_angle(PI), -PI) && near(wrap_angle(-PI), -PI));
    let huge = wrap_angle(1.0e6);
    check("math: wrap_angle huge stays in range", huge >= -PI && huge < PI);
    check("math: is_nan/is_inf/is_finite",
          is_nan(NAN) && !is_nan(1.0) && is_inf(INF) && !is_inf(1.0) && is_finite(1.0) && !is_finite(INF) && !is_finite(NAN));
    check("math: mul_add/copysign", near(mul_add(2.0, 3.0, 4.0), 10.0) && copysign(3.0, -1.0) == -3.0);
    check("math: floor/ceil/round/trunc",
          floor(-1.5) == -2.0 && ceil(-1.5) == -1.0 && round(2.5) == 3.0 && round(-2.5) == -3.0 && trunc(-2.7) == -2.0);
    check("math: atan2/pow/hypot", near(atan2(1.0, 1.0), PI / 4.0) && near(pow(2.0, 10.0), 1024.0) && near(hypot(3.0, 4.0), 5.0));

    // --- stdlib vec: reference values -------------------------------------
    check("vec: dot/cross", near(dot(vec3<f64> { 1.0, 2.0, 3.0 }, vec3<f64> { 4.0, 5.0, 6.0 }), 32.0)
          && near3(cross(vec3<f64> { 1.0, 0.0, 0.0 }, vec3<f64> { 0.0, 1.0, 0.0 }), vec3<f64> { 0.0, 0.0, 1.0 }));
    check("vec: length/length_sq", near(length(vec3<f64> { 3.0, 4.0, 0.0 }), 5.0) && near(length_sq(vec3<f64> { 3.0, 4.0, 0.0 }), 25.0));
    check("vec: normalize/distance/lerp",
          near(length(normalize(vec3<f64> { 0.0, 3.0, 4.0 })), 1.0) && near(distance(vec3<f64> { 0.0, 0.0, 0.0 }, vec3<f64> { 3.0, 4.0, 0.0 }), 5.0)
          && near3(lerp(vec3<f64> { 0.0, 0.0, 0.0 }, vec3<f64> { 2.0, 4.0, 6.0 }, 0.5), vec3<f64> { 1.0, 2.0, 3.0 }));

    // --- stdlib mat: reference values -------------------------------------
    // perspective(90 deg, aspect 1, near 1, far 100): f = 1, so col0 = (1,0,0,0).
    var p = perspective(PI / 2.0, 1.0, 1.0, 100.0);
    check("mat: perspective col0", near4(p[0], vec4<f64> { 1.0, 0.0, 0.0, 0.0 }));
    check("mat: perspective col2", near(p[2].z, 100.0 / (1.0 - 100.0)) && near(p[2].w, -1.0));
    check("mat: perspective col3", near(p[3].z, 1.0 * 100.0 / (1.0 - 100.0)));
    // Rows are what frustum extraction reads: row3 = (0,0,-1,0) (w_clip = -z),
    // row2 = (0,0,far/(near-far), near*far/(near-far)).
    check("mat: row extraction", near4(row(p, 3), vec4<f64> { 0.0, 0.0, -1.0, 0.0 })
          && near4(row(p, 2), vec4<f64> { 0.0, 0.0, 100.0 / (1.0 - 100.0), 100.0 / (1.0 - 100.0) }));
    // ZO depth: near maps to 0, far to 1 (transform_point divides by w).
    var eye = vec3<f64> { 0.0, 0.0, 5.0 };
    var v = look_at(eye, vec3<f64> { 0.0, 0.0, 0.0 }, vec3<f64> { 0.0, 1.0, 0.0 });
    check("mat: look_at straight down -z is a translate", near4(v[3], vec4<f64> { 0.0, 0.0, -5.0, 1.0 })
          && near4(v[2], vec4<f64> { 0.0, 0.0, 1.0, 0.0 }) && near4(v[0], vec4<f64> { 1.0, 0.0, 0.0, 0.0 }));
    var vp = mul(p, v);
    check("mat: VP maps near plane to depth 0", near(transform_point(vp, vec3<f64> { 0.0, 0.0, 4.0 }).z, 0.0));
    check("mat: VP maps far plane to depth 1", near(transform_point(vp, vec3<f64> { 0.0, 0.0, -95.0 }).z, 1.0));
    check("mat: VP maps near-plane edge to x=1", near(transform_point(vp, vec3<f64> { 1.0, 0.0, 4.0 }).x, 1.0));
    var o = ortho(-2.0, 3.0, -1.0, 4.0, 1.0, 100.0);
    check("mat: ortho col0", near4(o[0], vec4<f64> { 0.4, 0.0, 0.0, 0.0 }));
    check("mat: ortho col3", near4(o[3], vec4<f64> { -0.2, -0.6, 1.0 / (1.0 - 100.0), 1.0 }));
    check("mat: ortho maps box corners to NDC", near3(transform_point(o, vec3<f64> { -2.0, 4.0, -1.0 }), vec3<f64> { -1.0, 1.0, 0.0 }));
    var tr = translate(vec3<f64> { 1.0, 2.0, 3.0 });
    check("mat: transform_vector ignores translation", near3(transform_vector(tr, vec3<f64> { 1.0, 2.0, 3.0 }), vec3<f64> { 1.0, 2.0, 3.0 }));
    check("mat: determinant/inverse of translate", near(determinant(tr), 1.0)
          && near4(inverse(tr)[3], vec4<f64> { -1.0, -2.0, -3.0, 1.0 })
          && near4(mul(tr, inverse(tr))[3], vec4<f64> { 0.0, 0.0, 0.0, 1.0 }));
    check("mat: scale/rotate_z", near3(transform_point(scale(vec3<f64> { 2.0, 3.0, 4.0 }), vec3<f64> { 1.0, 1.0, 1.0 }), vec3<f64> { 2.0, 3.0, 4.0 })
          && near3(transform_point(rotate_z(PI / 2.0), vec3<f64> { 1.0, 0.0, 0.0 }), vec3<f64> { 0.0, 1.0, 0.0 }));

    // --- stdlib quat: reference values ------------------------------------
    var qz = angle_axis(PI / 2.0, vec3<f64> { 0.0, 0.0, 1.0 });
    check("quat: angle_axis 90z rotates x to y", near3(rotate(qz, vec3<f64> { 1.0, 0.0, 0.0 }), vec3<f64> { 0.0, 1.0, 0.0 }));
    check("quat: axis need not be unit", same_up(angle_axis(PI / 2.0, vec3<f64> { 0.0, 0.0, 2.0 }), qz));
    check("quat: unit length", near(length(qz), 1.0) && near(dot(qz, qz), 1.0));
    check("quat: inverse is conjugate for unit q", nearq(inverse(qz), conjugate(qz)));
    check("quat: inverse round-trip", near3(rotate(inverse(qz), rotate(qz, vec3<f64> { 1.0, 2.0, 3.0 })), vec3<f64> { 1.0, 2.0, 3.0 }));
    var qa = angle_axis(PI / 3.0, vec3<f64> { 0.0, 0.0, 1.0 });
    var qb = angle_axis(PI / 4.0, vec3<f64> { 1.0, 0.0, 0.0 });
    var v0 = vec3<f64> { 1.0, 2.0, 3.0 };
    check("quat: mul composes rotations", near3(rotate(mul(qa, qb), v0), rotate(qa, rotate(qb, v0))));
    check("quat: slerp endpoints", nearq(slerp(qa, qb, 0.0), qa) && nearq(slerp(qa, qb, 1.0), qb));
    check("quat: slerp of the same quat is stable", nearq(slerp(qa, qa, 0.3), qa));
    check("quat: slerp midpoint is unit", near(length(slerp(qa, qb, 0.5)), 1.0));
    check("quat: slerp takes the shorter way (flip branch)", nearq(slerp(qa, negq(qa), 0.5), qa));
    check("quat: nlerp flip branch", nearq(nlerp(qa, negq(qa), 0.25), qa));
    var ang, axis = to_angle_axis(qz);
    check("quat: to_angle_axis round-trip", near(ang, PI / 2.0) && near3(axis, vec3<f64> { 0.0, 0.0, 1.0 }));
    var ang0, axis0 = to_angle_axis(doubleq_identity);
    check("quat: to_angle_axis of identity", ang0 == 0.0 && near3(axis0, vec3<f64> { 1.0, 0.0, 0.0 }));
    var eul = vec3<f64> { 0.3, 0.5, 0.7 };
    check("quat: euler round-trip (away from gimbal)", near3(euler_angles(from_euler(eul)), eul));
    check("quat: rotation(from, to)", near3(rotate(rotation(vec3<f64> { 1.0, 0.0, 0.0 }, vec3<f64> { 0.0, 1.0, 0.0 }), vec3<f64> { 1.0, 0.0, 0.0 }), vec3<f64> { 0.0, 1.0, 0.0 }));
    // quat<->mat4 round-trips: mat4_cast agrees with rotate, and quat_cast
    // recovers q (up to sign) from the matrix — across all four Shepperd
    // branches: identity (trace > 0), 180x, 180y, 180z.
    var m4 = mat4_cast(qz);
    check("quat: mat4_cast rotates x to y", near4(mul(m4, vec4<f64> { 1.0, 0.0, 0.0, 0.0 }), vec4<f64> { 0.0, 1.0, 0.0, 0.0 }));
    check("quat: mat4_cast ignores sign (double cover)", nearm(mat4_cast(qz), mat4_cast(negq(qz))));
    check("quat: quat_cast branch trace>0", same_up(quat_cast(mat4_cast(doubleq_identity)), doubleq_identity));
    check("quat: quat_cast branch m00", same_up(quat_cast(mat4_cast(angle_axis(PI, vec3<f64> { 1.0, 0.0, 0.0 }))), angle_axis(PI, vec3<f64> { 1.0, 0.0, 0.0 })));
    check("quat: quat_cast branch m11", same_up(quat_cast(mat4_cast(angle_axis(PI, vec3<f64> { 0.0, 1.0, 0.0 }))), angle_axis(PI, vec3<f64> { 0.0, 1.0, 0.0 })));
    check("quat: quat_cast branch m22", same_up(quat_cast(mat4_cast(angle_axis(PI, vec3<f64> { 0.0, 0.0, 1.0 }))), angle_axis(PI, vec3<f64> { 0.0, 0.0, 1.0 })));
    var comp = compose(vec3<f64> { 1.0, 2.0, 3.0 }, doubleq_identity, vec3<f64> { 1.0, 1.0, 1.0 });
    check("quat: compose identity-rotation is translate", near4(comp[3], vec4<f64> { 1.0, 2.0, 3.0, 1.0 }));
    var comp2 = compose(vec3<f64> { 0.0, 0.0, 0.0 }, angle_axis(PI / 2.0, vec3<f64> { 0.0, 0.0, 1.0 }), vec3<f64> { 2.0, 2.0, 2.0 });
    check("quat: compose scales then rotates", near3(transform_point(comp2, vec3<f64> { 1.0, 0.0, 0.0 }), vec3<f64> { 0.0, 2.0, 0.0 }));

    // --- geometry: AABB ----------------------------------------------------
    var box = geometry::aabb_new(vec3<f64> { -1.0, -2.0, -3.0 }, vec3<f64> { 1.0, 2.0, 3.0 });
    check("aabb: center/extents", near3(geometry::aabb_center(box), vec3<f64> { 0.0, 0.0, 0.0 })
          && near3(geometry::aabb_extents(box), vec3<f64> { 1.0, 2.0, 3.0 }));
    check("aabb: from center+extents", geometry::aabb_contains_point(
          geometry::aabb_from_center_extents(vec3<f64> { 1.0, 1.0, 1.0 }, vec3<f64> { 0.5, 0.5, 0.5 }), vec3<f64> { 1.4, 1.0, 1.0 })
          && !geometry::aabb_contains_point(
          geometry::aabb_from_center_extents(vec3<f64> { 1.0, 1.0, 1.0 }, vec3<f64> { 0.5, 0.5, 0.5 }), vec3<f64> { 1.6, 1.0, 1.0 }));
    check("aabb: contains point inclusive", geometry::aabb_contains_point(box, vec3<f64> { 1.0, -2.0, 0.0 })
          && !geometry::aabb_contains_point(box, vec3<f64> { 1.01, 0.0, 0.0 }));
    var small = geometry::aabb_new(vec3<f64> { -0.5, -0.5, -0.5 }, vec3<f64> { 0.5, 0.5, 0.5 });
    check("aabb: contains aabb", geometry::aabb_contains_aabb(box, small) && !geometry::aabb_contains_aabb(small, box));
    var touch = geometry::aabb_new(vec3<f64> { 1.0, -2.0, -3.0 }, vec3<f64> { 2.0, 0.0, 0.0 });
    check("aabb: overlaps counts touching", geometry::aabb_overlaps(box, touch) && geometry::aabb_overlaps(touch, box));
    var disjoint = geometry::aabb_new(vec3<f64> { 2.01, 0.0, 0.0 }, vec3<f64> { 3.0, 1.0, 1.0 });
    check("aabb: disjoint does not overlap", !geometry::aabb_overlaps(box, disjoint));
    var u = geometry::aabb_union(box, disjoint);
    check("aabb: union", near3(u.min, vec3<f64> { -1.0, -2.0, -3.0 }) && near3(u.max, vec3<f64> { 3.0, 2.0, 3.0 }));
    var ix, ihit = geometry::aabb_intersect(box, touch);
    check("aabb: intersect hit", ihit && near3(ix.min, vec3<f64> { 1.0, -2.0, -3.0 }) && near3(ix.max, vec3<f64> { 1.0, 0.0, 0.0 }));
    var _, imiss = geometry::aabb_intersect(box, disjoint);
    check("aabb: intersect miss", !imiss);
    var ptbox = geometry::aabb_new(vec3<f64> { 0.5, 0.5, 0.5 }, vec3<f64> { 0.5, 0.5, 0.5 });
    check("aabb: degenerate point box", geometry::aabb_contains_point(ptbox, vec3<f64> { 0.5, 0.5, 0.5 })
          && !geometry::aabb_contains_point(ptbox, vec3<f64> { 0.51, 0.5, 0.5 }));
    var cs = geometry::aabb_corners(box);
    check("aabb: corners", near3(cs[0], vec3<f64> { -1.0, -2.0, -3.0 }) && near3(cs[7], vec3<f64> { 1.0, 2.0, 3.0 })
          && near3(cs[3], vec3<f64> { 1.0, 2.0, -3.0 }) && near3(cs[5], vec3<f64> { 1.0, -2.0, 3.0 }));
    check("aabb: xform_point", near3(geometry::xform_point(tr, vec3<f64> { 0.0, 0.0, 0.0 }), vec3<f64> { 1.0, 2.0, 3.0 }));
    var tb = geometry::aabb_transform(box, tr);
    check("aabb: transform translates", near3(geometry::aabb_center(tb), vec3<f64> { 1.0, 2.0, 3.0 }));
    var tb2 = geometry::aabb_transform(box, rotate(vec3<f64> { 0.0, 0.0, 1.0 }, PI / 2.0));
    check("aabb: transform re-bounds under rotation", near3(tb2.min, vec3<f64> { -2.0, -1.0, -3.0 }) && near3(tb2.max, vec3<f64> { 2.0, 1.0, 3.0 }));

    // --- geometry: Sphere ----------------------------------------------------
    var sph = geometry::sphere_new(vec3<f64> { 0.0, 0.0, 0.0 }, 2.0);
    check("sphere: contains point inclusive", geometry::sphere_contains_point(sph, vec3<f64> { 1.0, 1.0, 1.0 })
          && geometry::sphere_contains_point(sph, vec3<f64> { 2.0, 0.0, 0.0 })
          && !geometry::sphere_contains_point(sph, vec3<f64> { 1.2, 1.2, 1.2 }));
    var sph_far = geometry::sphere_new(vec3<f64> { 3.5, 0.0, 0.0 }, 1.0);
    check("sphere: contains sphere", geometry::sphere_contains_sphere(sph, geometry::sphere_new(vec3<f64> { 1.0, 0.0, 0.0 }, 0.5))
          && !geometry::sphere_contains_sphere(sph_far, sph));
    check("sphere: overlaps counts touching", geometry::sphere_overlaps_sphere(sph, geometry::sphere_new(vec3<f64> { 4.0, 0.0, 0.0 }, 2.0))
          && !geometry::sphere_overlaps_sphere(sph, sph_far));
    var su = geometry::sphere_union(sph, geometry::sphere_new(vec3<f64> { 4.0, 0.0, 0.0 }, 2.0));
    check("sphere: union enclosing", near3(su.center, vec3<f64> { 2.0, 0.0, 0.0 }) && near(su.radius, 4.0));
    var sc = geometry::sphere_union(sph, geometry::sphere_new(vec3<f64> { 0.0, 0.0, 0.0 }, 1.0));
    check("sphere: union concentric keeps the larger", near(sc.radius, 2.0) && near3(sc.center, vec3<f64> { 0.0, 0.0, 0.0 }));
    var sn = geometry::sphere_union(sph, geometry::sphere_new(vec3<f64> { 1.0, 0.0, 0.0 }, 0.5));
    check("sphere: union nested keeps the container", near(sn.radius, 2.0) && near3(sn.center, vec3<f64> { 0.0, 0.0, 0.0 }));
    var sn2 = geometry::sphere_union(geometry::sphere_new(vec3<f64> { 1.0, 0.0, 0.0 }, 0.5), sph);
    check("sphere: union nested (container second)", near(sn2.radius, 2.0) && near3(sn2.center, vec3<f64> { 0.0, 0.0, 0.0 }));

    // --- geometry: Plane -------------------------------------------------------
    var pl = geometry::plane_new(vec3<f64> { 0.0, 0.0, -2.0 }, 2.0); // -2z + 2 = 0, i.e. z = 1
    var pln = geometry::plane_normalize(pl);
    check("plane: normalize", near3(pln.normal, vec3<f64> { 0.0, 0.0, -1.0 }) && near(pln.d, 1.0));
    check("plane: distance signed", near(geometry::plane_distance(pln, vec3<f64> { 0.0, 0.0, 1.0 }), 0.0)
          && near(geometry::plane_distance(pln, vec3<f64> { 0.0, 0.0, 2.0 }), -1.0)
          && near(geometry::plane_distance(pln, vec3<f64> { 0.0, 0.0, 0.0 }), 1.0));

    // --- geometry: Frustum extraction (golden planes) ---------------------------
    // perspective(90 deg, 1, 1, 100), view = identity: the side planes are
    // the slanted planes through the eye (x >= z etc., normalized (±s,0,-s)),
    // near is z = -1 facing -z, far is z = -100 facing +z. s = sqrt(2)/2.
    var s2 = sqrt(0.5);
    var fp = geometry::frustum_from_view_projection(p);
    check("frustum: perspective side planes",
          near3(fp.planes[geometry::PLANE_LEFT].normal, vec3<f64> { s2, 0.0, -s2 }) && near(fp.planes[geometry::PLANE_LEFT].d, 0.0)
          && near3(fp.planes[geometry::PLANE_RIGHT].normal, vec3<f64> { -s2, 0.0, -s2 }) && near(fp.planes[geometry::PLANE_RIGHT].d, 0.0)
          && near3(fp.planes[geometry::PLANE_BOTTOM].normal, vec3<f64> { 0.0, s2, -s2 }) && near(fp.planes[geometry::PLANE_BOTTOM].d, 0.0)
          && near3(fp.planes[geometry::PLANE_TOP].normal, vec3<f64> { 0.0, -s2, -s2 }) && near(fp.planes[geometry::PLANE_TOP].d, 0.0));
    check("frustum: perspective near/far planes",
          near3(fp.planes[geometry::PLANE_NEAR].normal, vec3<f64> { 0.0, 0.0, -1.0 }) && near(fp.planes[geometry::PLANE_NEAR].d, -1.0)
          && near3(fp.planes[geometry::PLANE_FAR].normal, vec3<f64> { 0.0, 0.0, 1.0 }) && near(fp.planes[geometry::PLANE_FAR].d, 100.0));
    check("frustum: perspective center inside", geometry::frustum_contains_point(fp, vec3<f64> { 0.0, 0.0, -50.0 }));
    var all_unit = true;
    for i in 0..6 {
        if !near(length(fp.planes[i].normal), 1.0) { all_unit = false; }
    }
    check("frustum: every normal has length 1", all_unit);
    check("frustum: rejects behind the eye", !geometry::frustum_contains_point(fp, vec3<f64> { 0.0, 0.0, 1.0 }));
    check("frustum: rejects beyond far", !geometry::frustum_contains_point(fp, vec3<f64> { 0.0, 0.0, -101.0 }));
    check("frustum: rejects wide of the near edge", !geometry::frustum_contains_point(fp, vec3<f64> { 2.0, 0.0, -1.0 }));
    check("frustum: near-right edge corner (on two planes) is inside", geometry::frustum_contains_point(fp, vec3<f64> { 1.0, 0.0, -1.0 }));
    check("frustum: just short of near is outside", !geometry::frustum_contains_point(fp, vec3<f64> { 0.0, 0.0, -0.999 }));
    check("frustum: just past near is inside", geometry::frustum_contains_point(fp, vec3<f64> { 0.0, 0.0, -1.001 }));
    // ortho(-2, 3, -1, 4, 1, 100): axis-aligned planes x=-2, x=3, y=-1, y=4, z=-1, z=-100.
    var fo = geometry::frustum_from_view_projection(o);
    check("frustum: ortho side planes",
          near3(fo.planes[geometry::PLANE_LEFT].normal, vec3<f64> { 1.0, 0.0, 0.0 }) && near(fo.planes[geometry::PLANE_LEFT].d, 2.0)
          && near3(fo.planes[geometry::PLANE_RIGHT].normal, vec3<f64> { -1.0, 0.0, 0.0 }) && near(fo.planes[geometry::PLANE_RIGHT].d, 3.0)
          && near3(fo.planes[geometry::PLANE_BOTTOM].normal, vec3<f64> { 0.0, 1.0, 0.0 }) && near(fo.planes[geometry::PLANE_BOTTOM].d, 1.0)
          && near3(fo.planes[geometry::PLANE_TOP].normal, vec3<f64> { 0.0, -1.0, 0.0 }) && near(fo.planes[geometry::PLANE_TOP].d, 4.0));
    check("frustum: ortho near/far planes",
          near3(fo.planes[geometry::PLANE_NEAR].normal, vec3<f64> { 0.0, 0.0, -1.0 }) && near(fo.planes[geometry::PLANE_NEAR].d, -1.0)
          && near3(fo.planes[geometry::PLANE_FAR].normal, vec3<f64> { 0.0, 0.0, 1.0 }) && near(fo.planes[geometry::PLANE_FAR].d, 100.0));
    check("frustum: ortho membership", geometry::frustum_contains_point(fo, vec3<f64> { -2.0, 0.0, -50.0 })
          && !geometry::frustum_contains_point(fo, vec3<f64> { -2.1, 0.0, -50.0 })
          && geometry::frustum_contains_point(fo, vec3<f64> { 0.0, 4.0, -50.0 })
          && !geometry::frustum_contains_point(fo, vec3<f64> { 3.5, 0.0, -50.0 })
          && !geometry::frustum_contains_point(fo, vec3<f64> { 0.0, 0.0, -0.5 })
          && !geometry::frustum_contains_point(fo, vec3<f64> { 0.0, 0.0, -100.5 }));
    // The combined view-projection from eye (0,0,5) looking at the origin.
    var fv = geometry::frustum_from_view_projection(vp);
    check("frustum: VP contains the origin", geometry::frustum_contains_point(fv, vec3<f64> { 0.0, 0.0, 0.0 }));
    check("frustum: VP rejects the eye", !geometry::frustum_contains_point(fv, vec3<f64> { 0.0, 0.0, 5.0 }));
    check("frustum: VP rejects beyond far", !geometry::frustum_contains_point(fv, vec3<f64> { 0.0, 0.0, -200.0 }));
    check("frustum: VP rejects wide of the view", !geometry::frustum_contains_point(fv, vec3<f64> { 11.0, 0.0, -5.0 }));
    check("frustum: VP accepts centered", geometry::frustum_contains_point(fv, vec3<f64> { 5.0, 0.0, -5.0 }));

    // --- geometry: Frustum queries -------------------------------------------------
    var box_in = geometry::aabb_new(vec3<f64> { -1.0, -1.0, -11.0 }, vec3<f64> { 1.0, 1.0, -9.0 });
    check("frustum: contains a fully inside box", geometry::frustum_contains_aabb(fv, box_in));
    // At view-z -14..-16 the 90deg frustum is 14..16 wide per side, so a
    // box from x=13 to x=17 pokes through the right plane: it overlaps but
    // is not contained.
    var box_straddle = geometry::aabb_new(vec3<f64> { 13.0, -1.0, -11.0 }, vec3<f64> { 17.0, 1.0, -9.0 });
    check("frustum: straddling box overlaps but is not contained",
          geometry::frustum_aabb_overlap(fv, box_straddle) && !geometry::frustum_contains_aabb(fv, box_straddle));
    var box_out = geometry::aabb_new(vec3<f64> { 20.0, -1.0, -11.0 }, vec3<f64> { 22.0, 1.0, -9.0 });
    check("frustum: fully outside box", !geometry::frustum_aabb_overlap(fv, box_out) && !geometry::frustum_contains_aabb(fv, box_out));
    check("frustum: sphere overlap", geometry::frustum_sphere_overlap(fv, geometry::sphere_new(vec3<f64> { 0.0, 0.0, -5.0 }, 1.0)));
    check("frustum: sphere disjoint", !geometry::frustum_sphere_overlap(fv, geometry::sphere_new(vec3<f64> { 30.0, 0.0, -5.0 }, 1.0)));

    // --- geometry: Ray --------------------------------------------------------------
    var ray = geometry::ray_new(vec3<f64> { 0.0, 0.0, 1.0 }, vec3<f64> { 0.0, 0.0, -1.0 });
    check("ray: at", near3(geometry::ray_at(ray, 0.0), vec3<f64> { 0.0, 0.0, 1.0 }) && near3(geometry::ray_at(ray, 2.0), vec3<f64> { 0.0, 0.0, -1.0 }));
    // Forward entry into box (-1,-2,-3)..(1,2,3) from z=5 heading -z: t=2.
    var t_fwd, ok_fwd = geometry::ray_hit_aabb(geometry::ray_new(vec3<f64> { 0.0, 0.0, 5.0 }, vec3<f64> { 0.0, 0.0, -1.0 }), box);
    check("ray-aabb: forward entry", ok_fwd && near(t_fwd, 2.0));
    var t_in, ok_in = geometry::ray_hit_aabb(ray, box); // origin (0,0,1) is inside the box
    check("ray-aabb: origin inside hits at 0", ok_in && t_in == 0.0);
    var _, ok_par_out = geometry::ray_hit_aabb(geometry::ray_new(vec3<f64> { 5.0, 0.0, 5.0 }, vec3<f64> { 0.0, 0.0, -1.0 }), box);
    check("ray-aabb: parallel outside the slab misses", !ok_par_out);
    var _, ok_y_out = geometry::ray_hit_aabb(geometry::ray_new(vec3<f64> { 0.0, 10.0, 5.0 }, vec3<f64> { 0.0, 0.0, -1.0 }), box);
    check("ray-aabb: parallel above the y slab misses", !ok_y_out);
    var t_par, ok_par = geometry::ray_hit_aabb(geometry::ray_new(vec3<f64> { 0.5, 0.5, 5.0 }, vec3<f64> { 0.0, 0.0, -1.0 }), box);
    check("ray-aabb: parallel inside the slab hits", ok_par && near(t_par, 2.0));
    var far_box = geometry::aabb_new(vec3<f64> { -1.0, -2.0, -10.0 }, vec3<f64> { 1.0, 2.0, -8.0 });
    var _, ok_behind = geometry::ray_hit_aabb(geometry::ray_new(vec3<f64> { 0.0, 0.0, 1.0 }, vec3<f64> { 0.0, 0.0, 1.0 }), far_box);
    check("ray-aabb: box behind misses", !ok_behind);
    var pt_far = geometry::aabb_new(vec3<f64> { 0.0, 0.0, -5.0 }, vec3<f64> { 0.0, 0.0, -5.0 });
    var t_pt, ok_pt = geometry::ray_hit_aabb(geometry::ray_new(vec3<f64> { 0.0, 0.0, 5.0 }, vec3<f64> { 0.0, 0.0, -1.0 }), pt_far);
    check("ray-aabb: point box hit", ok_pt && near(t_pt, 10.0));
    var _, ok_pt_miss = geometry::ray_hit_aabb(geometry::ray_new(vec3<f64> { 1.0, 0.0, 5.0 }, vec3<f64> { 0.0, 0.0, -1.0 }), pt_far);
    check("ray-aabb: point box miss (parallel)", !ok_pt_miss);
    // Sphere r=1 at the origin.
    var rs = geometry::sphere_new(vec3<f64> { 0.0, 0.0, 0.0 }, 1.0);
    var t_s, ok_s = geometry::ray_hit_sphere(geometry::ray_new(vec3<f64> { 0.0, 0.0, -5.0 }, vec3<f64> { 0.0, 0.0, 1.0 }), rs);
    check("ray-sphere: entry", ok_s && near(t_s, 4.0));
    var t_s2, ok_s2 = geometry::ray_hit_sphere(geometry::ray_new(vec3<f64> { 0.0, 0.0, -10.0 }, vec3<f64> { 0.0, 0.0, 2.0 }), rs);
    check("ray-sphere: t scales with dir", ok_s2 && near(t_s2, 4.5));
    var t_s3, ok_s3 = geometry::ray_hit_sphere(geometry::ray_new(vec3<f64> { 0.0, 0.0, 0.0 }, vec3<f64> { 0.0, 0.0, 1.0 }), rs);
    check("ray-sphere: origin inside hits at 0", ok_s3 && t_s3 == 0.0);
    var _, ok_s4 = geometry::ray_hit_sphere(geometry::ray_new(vec3<f64> { 5.0, 0.0, -5.0 }, vec3<f64> { 0.0, 0.0, 1.0 }), rs);
    check("ray-sphere: miss", !ok_s4);
    var t_s5, ok_s5 = geometry::ray_hit_sphere(geometry::ray_new(vec3<f64> { 1.0, 0.0, -5.0 }, vec3<f64> { 0.0, 0.0, 1.0 }), rs);
    check("ray-sphere: tangent", ok_s5 && near(t_s5, 5.0));
    var _, ok_s6 = geometry::ray_hit_sphere(geometry::ray_new(vec3<f64> { 0.0, 0.0, 5.0 }, vec3<f64> { 0.0, 0.0, 1.0 }), rs);
    check("ray-sphere: behind misses", !ok_s6);
    var _, ok_s7 = geometry::ray_hit_sphere(geometry::ray_new(vec3<f64> { 0.0, 0.0, 0.0 }, vec3<f64> { 0.0, 0.0, 0.0 }), rs);
    check("ray-sphere: zero dir misses", !ok_s7);
    // Plane z = -1 (normal (0,0,1), d = 1).
    var plz = geometry::plane_new(vec3<f64> { 0.0, 0.0, 1.0 }, 1.0);
    var t_p, ok_p = geometry::ray_hit_plane(geometry::ray_new(vec3<f64> { 0.0, 0.0, 5.0 }, vec3<f64> { 0.0, 0.0, -1.0 }), plz);
    check("ray-plane: head-on", ok_p && near(t_p, 6.0));
    var t_p2, ok_p2 = geometry::ray_hit_plane(geometry::ray_new(vec3<f64> { 0.0, 0.0, 5.0 }, vec3<f64> { 0.0, 0.0, -0.5 }), plz);
    check("ray-plane: t scales with dir", ok_p2 && near(t_p2, 12.0));
    var _, ok_p3 = geometry::ray_hit_plane(geometry::ray_new(vec3<f64> { 0.0, 0.0, 5.0 }, vec3<f64> { 1.0, 0.0, 0.0 }), plz);
    check("ray-plane: parallel misses", !ok_p3);
    var _, ok_p4 = geometry::ray_hit_plane(geometry::ray_new(vec3<f64> { 0.0, 0.0, 5.0 }, vec3<f64> { 0.0, 0.0, 1.0 }), plz);
    check("ray-plane: crossing behind misses", !ok_p4);
    var t_p5, ok_p5 = geometry::ray_hit_plane(geometry::ray_new(vec3<f64> { 0.0, 0.0, -1.0 }, vec3<f64> { 0.0, 0.0, -1.0 }), plz);
    check("ray-plane: origin on plane hits at 0", ok_p5 && t_p5 == 0.0);

    // --- geometry: Rect & Viewport ---------------------------------------------------
    var r = geometry::rect_new(10.0, 20.0, 100.0, 50.0);
    check("rect: area", near(geometry::rect_area(r), 5000.0));
    check("rect: center", near(geometry::rect_center(r).x, 60.0) && near(geometry::rect_center(r).y, 45.0));
    check("rect: contains is half-open", geometry::rect_contains(r, 10.0, 20.0) && geometry::rect_contains(r, 109.999, 69.999)
          && !geometry::rect_contains(r, 110.0, 20.0) && !geometry::rect_contains(r, 10.0, 70.0) && !geometry::rect_contains(r, 9.999, 20.0));
    var vpw = geometry::viewport_from_wh(1280.0, 720.0);
    check("viewport: from wh", near(vpw.rect.w, 1280.0) && near(vpw.rect.h, 720.0) && near(vpw.min_depth, 0.0) && near(vpw.max_depth, 1.0));
    var vpn = geometry::viewport_new(0.0, 0.0, 640.0, 360.0, 0.0, 1.0);
    check("viewport: new", near(vpn.rect.x, 0.0) && near(vpn.rect.y, 0.0) && near(vpn.rect.w, 640.0) && near(vpn.rect.h, 360.0));

    print("geometry ok");
}
