// geometry — engine geometry primitives: AABB, sphere, plane, frustum,
// ray queries, screen rect/viewport helpers. Pure Goose, f64, flat data
// (Constraint C-3): no native side, no window or Vulkan dependency, main
// thread irrelevant. DESIGN.md §1.4: the engine adds only what the stdlib
// lacks — vec/mat/quat come from the stdlib, and everything below is the
// engine-side geometry used by culling, picking and the editor gizmos
// (R-REN debug draw, R-EDT click picking, R-CAM-2 fallback collision).
//
// Conventions, pinned by test/unit/60_geometry against hand-computed
// golden values:
// - Right-handed, y up, camera looks down -z (mat::perspective /
//   mat::look_at). Frustum extraction expects those ZO-depth projections
//   (depth 0 at near, 1 at far), not GL's [-1, 1]. camera::projection's
//   Vulkan y flip (flip_y_vulkan) leaves the frustum VOLUME identical —
//   the top/bottom planes trade places — so extraction works on both
//   conventions unchanged.
// - Planes: n·p + d = 0 with unit normals pointing at the positive side;
//   plane_distance >= 0 means in front of / inside the half-space.
// - Frustum planes are normalized at extraction, so plane_distance on a
//   frustum plane is a true distance.
// - Ray hits return forward distances (t >= 0, in units of ray.dir —
//   normalize dir first for metric distances); an origin already inside
//   the shape hits at t = 0.
namespace geometry;

import std;
import math; // sqrt (sphere-ray discriminant), INF (ray slab bounds)
import vec;  // vec2/vec3/vec4 and dot/length/normalize/distance/lerp

/// Module name, for import verification and diagnostics.
/// Example:
///     let n = geometry::name();
fn name() -> u8[:] { "geometry" }

// --- Screen rect & viewport (pixels) -----------------------------------------

/// An axis-aligned rectangle in screen space (top-left origin, y down,
/// as the window and framebuffer are).
struct Rect { x: f64, y: f64, w: f64, h: f64 }

/// A rect at (x, y) with the given size.
/// Example:
///     let r = geometry::rect_new(10.0, 20.0, 100.0, 50.0);
fn rect_new(x: f64, y: f64, w: f64, h: f64) -> Rect { Rect { x: x, y: y, w: w, h: h } }

/// A rect at the origin with the given size — the whole target's rect.
/// Example:
///     let r = geometry::rect_from_wh(1280.0, 720.0);
fn rect_from_wh(w: f64, h: f64) -> Rect { Rect { x: 0.0, y: 0.0, w: w, h: h } }

/// The rect's area, w * h (square screen pixels).
/// Example:
///     let a = geometry::rect_area(geometry::rect_from_wh(1280.0, 720.0));
fn rect_area(r: Rect) -> f64 { r.w * r.h }

/// The rect's center, in the same space as its x/y.
/// Example:
///     let c = geometry::rect_center(geometry::rect_new(0.0, 0.0, 10.0, 20.0));
fn rect_center(r: Rect) -> vec2<f64> { vec2<f64> { r.x + r.w * 0.5, r.y + r.h * 0.5 } }

/// Half-open containment [x, x+w) × [y, y+h): a pixel belongs to the rect
/// it starts in, so tiling rects never overlap and never leave a gap.
/// Example:
///     let inside = geometry::rect_contains(geometry::rect_from_wh(10.0, 10.0), 5.0, 5.0);
fn rect_contains(r: Rect, x: f64, y: f64) -> bool {
    x >= r.x && x < r.x + r.w && y >= r.y && y < r.y + r.h
}

/// A viewport: the target rect plus the depth range rendered into it
/// (Vulkan's [min_depth, max_depth], 0..1 for the whole depth range).
struct Viewport { rect: Rect, min_depth: f64, max_depth: f64 }

/// A viewport rect plus its depth range.
/// Example:
///     let v = geometry::viewport_new(0.0, 0.0, 1280.0, 720.0, 0.0, 1.0);
fn viewport_new(x: f64, y: f64, w: f64, h: f64, min_depth: f64, max_depth: f64) -> Viewport {
    Viewport { rect: rect_new(x, y, w, h), min_depth: min_depth, max_depth: max_depth }
}

/// The whole target at the full depth range — what a single view renders.
/// Example:
///     let v = geometry::viewport_from_wh(1280.0, 720.0);
fn viewport_from_wh(w: f64, h: f64) -> Viewport {
    Viewport { rect: rect_from_wh(w, h), min_depth: 0.0, max_depth: 1.0 }
}

// --- AABB --------------------------------------------------------------------

/// An axis-aligned bounding box, min and max inclusive. A degenerate box
/// (min == max) is a valid point box.
struct AABB { min: vec3<f64>, max: vec3<f64> }

/// A box from `min` to `max` corner (both inclusive).
/// Example:
///     let b = geometry::aabb_new(vec3<f64> { 0.0, 0.0, 0.0 },
///                                vec3<f64> { 1.0, 2.0, 3.0 });
fn aabb_new(min: vec3<f64>, max: vec3<f64>) -> AABB { AABB { min: min, max: max } }

/// A box around `center`, half the extents along each axis.
/// Example:
///     let b = geometry::aabb_from_center_extents(vec3<f64> { 0.0, 1.0, 0.0 },
///                                                 vec3<f64> { 0.5, 0.5, 0.5 });
fn aabb_from_center_extents(center: vec3<f64>, extents: vec3<f64>) -> AABB {
    AABB { min: center - extents, max: center + extents }
}

/// The box's center: (min + max) / 2.
/// Example:
///     let c = geometry::aabb_center(geometry::aabb_new(
///                 vec3<f64> { 0.0, 0.0, 0.0 }, vec3<f64> { 2.0, 2.0, 2.0 }));
fn aabb_center(a: AABB) -> vec3<f64> { (a.min + a.max) * 0.5 }

/// Half-extents: (max - min) / 2.
/// Example:
///     let e = geometry::aabb_extents(geometry::aabb_from_center_extents(
///                 vec3<f64> { 0.0, 0.0, 0.0 }, vec3<f64> { 1.0, 2.0, 3.0 }));
fn aabb_extents(a: AABB) -> vec3<f64> { (a.max - a.min) * 0.5 }

/// Inclusive point containment: a point on a face or edge is inside.
/// Example:
///     let inside = geometry::aabb_contains_point(
///                      geometry::aabb_new(vec3<f64> { 0.0, 0.0, 0.0 },
///                                         vec3<f64> { 1.0, 1.0, 1.0 }),
///                      vec3<f64> { 1.0, 0.5, 0.5 });   // on the face: true
fn aabb_contains_point(a: AABB, p: vec3<f64>) -> bool {
    p.x >= a.min.x && p.x <= a.max.x &&
    p.y >= a.min.y && p.y <= a.max.y &&
    p.z >= a.min.z && p.z <= a.max.z
}

/// Inclusive containment: `b` lies entirely within `a` (touching faces
/// count as contained).
/// Example:
///     let within = geometry::aabb_contains_aabb(
///                      geometry::aabb_new(vec3<f64> { 0.0, 0.0, 0.0 },
///                                         vec3<f64> { 2.0, 2.0, 2.0 }),
///                      geometry::aabb_new(vec3<f64> { 0.5, 0.5, 0.5 },
///                                         vec3<f64> { 1.0, 1.0, 1.0 }));
fn aabb_contains_aabb(a: AABB, b: AABB) -> bool {
    b.min.x >= a.min.x && b.max.x <= a.max.x &&
    b.min.y >= a.min.y && b.max.y <= a.max.y &&
    b.min.z >= a.min.z && b.max.z <= a.max.z
}

/// Inclusive overlap: boxes that merely touch count as overlapping.
/// Example:
///     var a = geometry::aabb_new(vec3<f64> { 0.0, 0.0, 0.0 }, vec3<f64> { 1.0, 1.0, 1.0 });
///     var b = geometry::aabb_new(vec3<f64> { 0.5, 0.5, 0.5 }, vec3<f64> { 2.0, 2.0, 2.0 });
///     let hit = geometry::aabb_overlaps(a, b);   // true
fn aabb_overlaps(a: AABB, b: AABB) -> bool {
    a.min.x <= b.max.x && b.min.x <= a.max.x &&
    a.min.y <= b.max.y && b.min.y <= a.max.y &&
    a.min.z <= b.max.z && b.min.z <= a.max.z
}

/// The smallest box containing both.
/// Example:
///     var a = geometry::aabb_new(vec3<f64> { 0.0, 0.0, 0.0 }, vec3<f64> { 1.0, 1.0, 1.0 });
///     var b = geometry::aabb_new(vec3<f64> { 2.0, 2.0, 2.0 }, vec3<f64> { 3.0, 3.0, 3.0 });
///     let u = geometry::aabb_union(a, b);   // { 0..3 } on every axis
fn aabb_union(a: AABB, b: AABB) -> AABB {
    AABB {
        min: vec3<f64> { min(a.min.x, b.min.x), min(a.min.y, b.min.y), min(a.min.z, b.min.z) },
        max: vec3<f64> { max(a.max.x, b.max.x), max(a.max.y, b.max.y), max(a.max.z, b.max.z) },
    }
}

/// The intersection box, and whether the boxes overlap at all. On a miss
/// the returned box is the origin's (its contents are meaningless).
/// Example:
///     var a = geometry::aabb_new(vec3<f64> { 0.0, 0.0, 0.0 }, vec3<f64> { 1.0, 1.0, 1.0 });
///     var b = geometry::aabb_new(vec3<f64> { 0.5, 0.5, 0.5 }, vec3<f64> { 2.0, 2.0, 2.0 });
///     var ix, ok = geometry::aabb_intersect(a, b);   // ix = { 0.5 .. 1.0 }
fn aabb_intersect(a: AABB, b: AABB) -> AABB, bool {
    let lo = vec3<f64> { max(a.min.x, b.min.x), max(a.min.y, b.min.y), max(a.min.z, b.min.z) };
    let hi = vec3<f64> { min(a.max.x, b.max.x), min(a.max.y, b.max.y), min(a.max.z, b.max.z) };
    if lo.x > hi.x || lo.y > hi.y || lo.z > hi.z {
        return AABB { min: vec3<f64> { 0.0, 0.0, 0.0 }, max: vec3<f64> { 0.0, 0.0, 0.0 } }, false;
    }
    return AABB { min: lo, max: hi }, true;
}

/// The box's 8 corners, bit i selecting (min if bit clear else max) per
/// axis: bit 0 x, bit 1 y, bit 2 z. Gizmos and debug draw iterate these.
/// Example:
///     var b = geometry::aabb_new(vec3<f64> { 0.0, 0.0, 0.0 }, vec3<f64> { 1.0, 1.0, 1.0 });
///     let cs = geometry::aabb_corners(b);   // cs[0] = min corner, cs[7] = max
fn aabb_corners(a: AABB) -> vec3<f64>[8] {
    [
        vec3<f64> { a.min.x, a.min.y, a.min.z },
        vec3<f64> { a.max.x, a.min.y, a.min.z },
        vec3<f64> { a.min.x, a.max.y, a.min.z },
        vec3<f64> { a.max.x, a.max.y, a.min.z },
        vec3<f64> { a.min.x, a.min.y, a.max.z },
        vec3<f64> { a.max.x, a.min.y, a.max.z },
        vec3<f64> { a.min.x, a.max.y, a.max.z },
        vec3<f64> { a.max.x, a.max.y, a.max.z },
    ]
}

/// A point transformed by an affine matrix m (a model matrix: the
/// homogeneous w is ignored, no perspective divide — mat::transform_point
/// divides, which is wrong for re-bounding a transformed box).
/// Example:
///     var id: vec4<f64>[4] = [vec4<f64> { 1.0, 0.0, 0.0, 0.0 },
///                             vec4<f64> { 0.0, 1.0, 0.0, 0.0 },
///                             vec4<f64> { 0.0, 0.0, 1.0, 0.0 },
///                             vec4<f64> { 0.0, 0.0, 0.0, 1.0 }];   // identity
///     let p = geometry::xform_point(id, vec3<f64> { 1.0, 2.0, 3.0 });   // unchanged
fn xform_point(m: vec4<f64>[4], p: vec3<f64>) -> vec3<f64> {
    let r = m[0] * p.x + m[1] * p.y + m[2] * p.z + m[3];
    vec3<f64> { r.x, r.y, r.z }
}

/// The box enclosing the transformed box: every corner is transformed and
/// re-bounded. Correct under rotation and scale, conservative (the result
/// is not the tightest box around the transformed shape).
/// Example:
///     var m: vec4<f64>[4] = [vec4<f64> { 2.0, 0.0, 0.0, 0.0 },
///                            vec4<f64> { 0.0, 1.0, 0.0, 0.0 },
///                            vec4<f64> { 0.0, 0.0, 1.0, 0.0 },
///                            vec4<f64> { 5.0, 0.0, 0.0, 1.0 }];   // 2x scale + x+5
///     var b = geometry::aabb_new(vec3<f64> { 0.0, 0.0, 0.0 }, vec3<f64> { 1.0, 1.0, 1.0 });
///     let t = geometry::aabb_transform(b, m);   // { 5..7 } on x
fn aabb_transform(a: AABB, m: vec4<f64>[4]) -> AABB {
    let c0 = vec3<f64> { a.min.x, a.min.y, a.min.z };
    var r = AABB { min: xform_point(m, c0), max: xform_point(m, c0) };
    for i in 0..8 {
        var c = vec3<f64> { a.min.x, a.min.y, a.min.z };
        if i % 2 == 1 { c.x = a.max.x; }
        if (i / 2) % 2 == 1 { c.y = a.max.y; }
        if (i / 4) % 2 == 1 { c.z = a.max.z; }
        let p = xform_point(m, c);
        r = aabb_union(r, AABB { min: p, max: p });
    }
    return r;
}

// --- Sphere --------------------------------------------------------------------

struct Sphere { center: vec3<f64>, radius: f64 }

/// A sphere at `center` with the given `radius`.
/// Example:
///     let s = geometry::sphere_new(vec3<f64> { 0.0, 1.0, 0.0 }, 0.5);
fn sphere_new(center: vec3<f64>, radius: f64) -> Sphere { Sphere { center: center, radius: radius } }

/// Inclusive containment: a point on the surface is inside.
/// Example:
///     let inside = geometry::sphere_contains_point(
///                      geometry::sphere_new(vec3<f64> { 0.0, 0.0, 0.0 }, 1.0),
///                      vec3<f64> { 1.0, 0.0, 0.0 });   // on the surface: true
fn sphere_contains_point(s: Sphere, p: vec3<f64>) -> bool {
    let d = p - s.center;
    return dot(d, d) <= s.radius * s.radius;
}

/// Inclusive containment: `inner` lies entirely within `s` (touching
/// counts as contained).
/// Example:
///     let within = geometry::sphere_contains_sphere(
///                      geometry::sphere_new(vec3<f64> { 0.0, 0.0, 0.0 }, 2.0),
///                      geometry::sphere_new(vec3<f64> { 1.0, 0.0, 0.0 }, 1.0));
fn sphere_contains_sphere(s: Sphere, inner: Sphere) -> bool {
    return distance(s.center, inner.center) + inner.radius <= s.radius;
}

/// Inclusive: spheres that merely touch count as overlapping.
/// Example:
///     let hit = geometry::sphere_overlaps_sphere(
///                   geometry::sphere_new(vec3<f64> { 0.0, 0.0, 0.0 }, 1.0),
///                   geometry::sphere_new(vec3<f64> { 2.0, 0.0, 0.0 }, 1.0));
fn sphere_overlaps_sphere(a: Sphere, b: Sphere) -> bool {
    return distance(a.center, b.center) <= a.radius + b.radius;
}

/// The smallest sphere enclosing both: one that contains the other wins
/// outright, otherwise the enclosing sphere's center sits on the line
/// between the centers, at (r - a.radius) from a's center.
/// Example:
///     let u = geometry::sphere_union(
///                 geometry::sphere_new(vec3<f64> { 0.0, 0.0, 0.0 }, 1.0),
///                 geometry::sphere_new(vec3<f64> { 4.0, 0.0, 0.0 }, 1.0));
fn sphere_union(a: Sphere, b: Sphere) -> Sphere {
    let d = distance(a.center, b.center);
    if d + b.radius <= a.radius { return a; }
    if d + a.radius <= b.radius { return b; }
    let r = (d + a.radius + b.radius) * 0.5;
    let t = (r - a.radius) / d;
    Sphere { center: a.center + (b.center - a.center) * t, radius: r }
}

// --- Plane ---------------------------------------------------------------------

/// A plane n·p + d = 0. The normal points at the positive side: points
/// with n·p + d >= 0 are "in front of" / inside the half-space.
struct Plane { normal: vec3<f64>, d: f64 }

/// A plane from its (usually unit) normal and the constant `d` of
/// n·p + d = 0.
/// Example:
///     let p = geometry::plane_new(vec3<f64> { 0.0, 1.0, 0.0 }, 0.0);   // the y = 0 plane
fn plane_new(normal: vec3<f64>, d: f64) -> Plane { Plane { normal: normal, d: d } }

/// Scaled to a unit normal. The normal must be nonzero; a zero row in a
/// degenerate matrix would produce a non-finite plane.
/// Example:
///     let n = geometry::plane_normalize(
///                 geometry::plane_new(vec3<f64> { 0.0, 2.0, 0.0 }, -4.0));
fn plane_normalize(p: Plane) -> Plane {
    let l = length(p.normal);
    Plane { normal: p.normal / l, d: p.d / l }
}

/// n·p + d — the signed distance to the plane when the normal is unit
/// (which frustum planes are, by construction), and the unnormalized
/// plane equation's value otherwise.
/// Example:
///     let d = geometry::plane_distance(
///                 geometry::plane_new(vec3<f64> { 0.0, 1.0, 0.0 }, 0.0),
///                 vec3<f64> { 0.0, 3.0, 0.0 });   // 3.0 above the y = 0 plane
fn plane_distance(p: Plane, pt: vec3<f64>) -> f64 { dot(p.normal, pt) + p.d }

// --- Frustum ---------------------------------------------------------------------

// Plane order, part of the layout (debug draw and gizmos key off it):
let PLANE_LEFT: i64 = 0;
let PLANE_RIGHT: i64 = 1;
let PLANE_BOTTOM: i64 = 2;
let PLANE_TOP: i64 = 3;
let PLANE_NEAR: i64 = 4;
let PLANE_FAR: i64 = 5;

/// Distance tolerance for the inclusive queries below: a point, corner or
/// sphere closer to the negative side than this still counts as inside /
/// overlapping, so results exactly on a plane don't flip on rounding
/// (world units; a nanometre is small enough never to show).
let PLANE_EPSILON: f64 = 1e-9;

/// A view frustum as 6 inward-normalized planes: a point or box is inside
/// when every plane_distance is >= 0. Extracted Gribb-Hartmann style from
/// a right-handed view-projection matrix built with mat::perspective or
/// mat::ortho (ZO depth: 0 at near, 1 at far) — the classic GL [-1, 1]
/// variant would take near = row3 + row2 instead of row2.
struct Frustum { planes: Plane[6] }

/// A clip-space row as a normalized plane: the row's xyz is the normal
/// and its w the plane constant, both divided by the normal's length.
/// Example:
///     let pl = geometry::plane_from_row(vec4<f64> { 0.0, 1.0, 0.0, -2.0 });
///     // normal (0,1,0), d -2: the y = 2 plane, positive side above
fn plane_from_row(r: vec4<f64>) -> Plane {
    let n = vec3<f64> { r.x, r.y, r.z };
    let l = length(n);
    Plane { normal: n / l, d: r.w / l }
}

/// The frustum of the view-projection matrix m (column-major, as mat's
/// matrices are; m's rows are taken as (m[0][r], m[1][r], m[2][r],
/// m[3][r])). The clip-space half-spaces x >= -w, -x >= -w, y >= -w,
/// -y >= -w, z >= 0 and w - z >= 0 become the six planes: the side and
/// top/bottom pairs are the classic row3 ± row0/row1; with ZO depth the
/// near plane is row2 alone (z >= 0) and the far plane is row3 - row2
/// (w - z >= 0), for both perspective (w = -z_view) and ortho (w = 1).
/// Example:
///     let p = perspective(radians(60.0), 16.0 / 9.0, 0.1, 100.0);
///     let f = geometry::frustum_from_view_projection(p);
fn frustum_from_view_projection(m: vec4<f64>[4]) -> Frustum {
    let r0 = vec4<f64> { m[0].x, m[1].x, m[2].x, m[3].x };
    let r1 = vec4<f64> { m[0].y, m[1].y, m[2].y, m[3].y };
    let r2 = vec4<f64> { m[0].z, m[1].z, m[2].z, m[3].z };
    let r3 = vec4<f64> { m[0].w, m[1].w, m[2].w, m[3].w };
    Frustum {
        planes: [
            plane_from_row(r3 + r0), // LEFT:   x >= -w
            plane_from_row(r3 - r0), // RIGHT:  -x >= -w
            plane_from_row(r3 + r1), // BOTTOM: y >= -w
            plane_from_row(r3 - r1), // TOP:    -y >= -w
            plane_from_row(r2),      // NEAR:   z >= 0
            plane_from_row(r3 - r2), // FAR:    w - z >= 0
        ],
    }
}

/// True when every plane distance is >= -PLANE_EPSILON: on-plane counts
/// as inside, within rounding.
/// Example:
///     let p = perspective(radians(60.0), 16.0 / 9.0, 0.1, 100.0);
///     let f = geometry::frustum_from_view_projection(p);
///     let inside = geometry::frustum_contains_point(f, vec3<f64> { 0.0, 0.0, -1.0 });
fn frustum_contains_point(f: Frustum, p: vec3<f64>) -> bool {
    for i in 0..6 {
        if plane_distance(f.planes[i], p) < -PLANE_EPSILON { return false; }
    }
    return true;
}

/// True when all 8 corners are inside — the box is fully within the
/// frustum. Conservative in the other direction than frustum_aabb_overlap.
/// Example:
///     let p = perspective(radians(60.0), 16.0 / 9.0, 0.1, 100.0);
///     let f = geometry::frustum_from_view_projection(p);
///     var b = geometry::aabb_new(vec3<f64> { -1.0, -1.0, -2.0 }, vec3<f64> { 1.0, 1.0, -1.0 });
///     let vis = geometry::frustum_contains_aabb(f, b);
fn frustum_contains_aabb(f: Frustum, a: AABB) -> bool {
    let cs = aabb_corners(a);
    for i in 0..6 {
        for c in 0..8 {
            if plane_distance(f.planes[i], cs[c]) < -PLANE_EPSILON { return false; }
        }
    }
    return true;
}

/// True unless some plane has all 8 corners beyond PLANE_EPSILON on its
/// negative side — i.e. the box is not provably outside. Touching counts
/// as overlapping; a box straddling a plane overlaps but is not contained.
/// Example:
///     let p = perspective(radians(60.0), 16.0 / 9.0, 0.1, 100.0);
///     let f = geometry::frustum_from_view_projection(p);
///     var b = geometry::aabb_new(vec3<f64> { -5.0, -5.0, -50.0 }, vec3<f64> { 5.0, 5.0, -40.0 });
///     let vis = geometry::frustum_aabb_overlap(f, b);
fn frustum_aabb_overlap(f: Frustum, a: AABB) -> bool {
    let cs = aabb_corners(a);
    for i in 0..6 {
        var all_out = true;
        for c in 0..8 {
            if plane_distance(f.planes[i], cs[c]) >= -PLANE_EPSILON { all_out = false; }
        }
        if all_out { return false; }
    }
    return true;
}

/// True unless the sphere is entirely beyond PLANE_EPSILON behind some
/// plane: the sphere is outside only when a plane separates it.
/// Example:
///     let p = perspective(radians(60.0), 16.0 / 9.0, 0.1, 100.0);
///     let f = geometry::frustum_from_view_projection(p);
///     let vis = geometry::frustum_sphere_overlap(f,
///                 geometry::sphere_new(vec3<f64> { 0.0, 0.0, -5.0 }, 1.0));
fn frustum_sphere_overlap(f: Frustum, s: Sphere) -> bool {
    for i in 0..6 {
        if plane_distance(f.planes[i], s.center) < -s.radius - PLANE_EPSILON { return false; }
    }
    return true;
}

// --- Ray ------------------------------------------------------------------------

/// A ray: origin plus direction. Hits below are forward (t >= 0) and in
/// units of dir — normalize dir for metric t.
struct Ray { origin: vec3<f64>, dir: vec3<f64> }

/// A ray from `origin` along `dir`.
/// Example:
///     let r = geometry::ray_new(vec3<f64> { 0.0, 1.0, 0.0 }, vec3<f64> { 0.0, 0.0, -1.0 });
fn ray_new(origin: vec3<f64>, dir: vec3<f64>) -> Ray { Ray { origin: origin, dir: dir } }

/// The point at parameter t along the ray.
/// Example:
///     var r = geometry::ray_new(vec3<f64> { 0.0, 0.0, 5.0 }, vec3<f64> { 0.0, 0.0, -1.0 });
///     let p = geometry::ray_at(r, 2.0);   // { 0.0, 0.0, 3.0 }
fn ray_at(r: Ray, t: f64) -> vec3<f64> { r.origin + r.dir * t }

// private: ray_hit_aabb's slab-test building block — callers use ray_hit_aabb.
/// One slab of the Möller–Trumbore-style AABB test: the axis's entry and
/// exit parameters, narrowed into [tmin, tmax]. A zero direction is
/// parallel: the ray hits the slab only if its origin coordinate is
/// within [lo, hi]. Returns whether the slabs can still intersect.
fn slab(o: f64, d: f64, lo: f64, hi: f64, tmin: f64, tmax: f64) -> bool, f64, f64 {
    if d == 0.0 {
        if o < lo || o > hi { return false, tmin, tmax; }
        return true, tmin, tmax;
    }
    var t0 = (lo - o) / d;
    var t1 = (hi - o) / d;
    if t0 > t1 { let s = t0; t0 = t1; t1 = s; }
    var nmin = tmin;
    var nmax = tmax;
    if t0 > nmin { nmin = t0; }
    if t1 < nmax { nmax = t1; }
    if nmin > nmax { return false, nmin, nmax; }
    return true, nmin, nmax;
}

/// The forward entry distance into the box, and whether the ray hits it
/// at all. A ray starting inside hits at t = 0; a box entirely behind
/// the origin misses.
/// Example:
///     var r = geometry::ray_new(vec3<f64> { 0.0, 0.0, 5.0 }, vec3<f64> { 0.0, 0.0, -1.0 });
///     var b = geometry::aabb_new(vec3<f64> { -1.0, -1.0, -1.0 }, vec3<f64> { 1.0, 1.0, 1.0 });
///     var t, ok = geometry::ray_hit_aabb(r, b);   // t = 4.0, ok = true
fn ray_hit_aabb(r: Ray, a: AABB) -> f64, bool {
    let ok1, t1, u1 = slab(r.origin.x, r.dir.x, a.min.x, a.max.x, 0.0, INF);
    if !ok1 { return 0.0, false; }
    let ok2, t2, u2 = slab(r.origin.y, r.dir.y, a.min.y, a.max.y, t1, u1);
    if !ok2 { return 0.0, false; }
    let ok3, t3, u3 = slab(r.origin.z, r.dir.z, a.min.z, a.max.z, t2, u2);
    if !ok3 { return 0.0, false; }
    return t3, true;
}

/// The forward entry distance into the sphere (quadratic in t), and
/// whether the ray hits it at all. t is in units of ray.dir, as ray_at's
/// is — dir need not be unit, a zero dir misses. Inside the sphere hits
/// at t = 0; entirely behind misses; a tangent ray hits once at its
/// touching point.
/// Example:
///     var r = geometry::ray_new(vec3<f64> { 0.0, 0.0, 5.0 }, vec3<f64> { 0.0, 0.0, -1.0 });
///     var t, ok = geometry::ray_hit_sphere(r,
///                   geometry::sphere_new(vec3<f64> { 0.0, 0.0, 0.0 }, 1.0));
///     // t = 4.0, ok = true
fn ray_hit_sphere(r: Ray, s: Sphere) -> f64, bool {
    let dd = dot(r.dir, r.dir);
    if dd == 0.0 { return 0.0, false; }
    let oc = r.origin - s.center;
    let b = dot(oc, r.dir);
    let c = dot(oc, oc) - s.radius * s.radius;
    let disc = b * b - dd * c;
    if disc < 0.0 { return 0.0, false; }
    let sq = sqrt(disc);
    let t0 = (-b - sq) / dd;
    let t1 = (-b + sq) / dd;
    if t1 < 0.0 { return 0.0, false; }
    if t0 < 0.0 { return 0.0, true; }
    return t0, true;
}

/// Where the ray crosses the plane's surface, and whether it crosses
/// forward (a ray parallel to the plane, or crossing behind the origin,
/// misses). An origin on the plane hits at t = 0.
/// Example:
///     var r = geometry::ray_new(vec3<f64> { 0.0, 0.0, 5.0 }, vec3<f64> { 0.0, 0.0, -1.0 });
///     var t, ok = geometry::ray_hit_plane(r,
///                   geometry::plane_new(vec3<f64> { 0.0, 0.0, -1.0 }, 0.0));
///     // the z = 0 plane: t = 5.0, ok = true
fn ray_hit_plane(r: Ray, p: Plane) -> f64, bool {
    let denom = dot(p.normal, r.dir);
    if denom == 0.0 { return 0.0, false; }
    let t = -(dot(p.normal, r.origin) + p.d) / denom;
    if t < 0.0 { return 0.0, false; }
    return t, true;
}
