// 194_physics_debug_draw — M4-T9 (R-EDIT-9): the physics debug overlay.
//
// Coverage (PLAN M4-T9's test criteria — "toggle on -> draw-call/vertex
// counters increase; fixture scene golden with debug draw (CI)"):
//   A. the readouts (CPU-only): contact capture (the manifold, the
//      entity-id bridge, the normal direction, the per-step rebuild,
//      the world_reset clear), the constraint anchor readouts (the
//      anchor == the creation point, the hinge axis, the live-handle
//      enumeration, the anchor riding a moved body) and the
//      enable/disable cvar (the no-op + refusal paths need no device).
//   B. the debug draw (Vulkan): the fixture scene (box/sphere/capsule
//      bodies, the landed ball's contact, the point + hinge
//      constraints) — the debug-off frame is empty and the debug-on
//      frame rasterizes the wireframes (bright pixels; the unit
//      "golden" = the in-process readback + structure check), and the
//      frame stats counters grow by exactly the overlay's draw sets
//      (body wireframes + contact crosses + anchor crosses + the hinge
//      axis line — the exact counts derived from the readouts).
//
// Part A is pure CPU (runs with or without a device); part B follows
// the 145 SKIP-first-line convention. Deterministic stdout vs.
// expected.txt (Jolt is bit-deterministic in-process, the T3 gate).
import engine from "../../..";
import engine.render;
import engine.assets;
import engine.scene;
import engine.physics;
import mat;   // look_at, perspective, mul
import vec;   // vec3<f64>
import std;   // abs
import math;  // sqrt

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

fn near(a: f64, b: f64, tol: f64) -> bool {
    let d = a - b;
    if d < 0.0 { return -d < tol; }
    return d < tol;
}

const FOV: f64 = 1.0471975511965976; // 60 degrees
const NEAR: f64 = 0.1;
const FAR: f64 = 30.0; // the camera sits 9 m out; the fixture spans ~13

// Column-major f32 matrix (145's): the layout every block here uses.
fn mat4_f32(m: vec4<f64>[4]) -> f32[16] {
    return [m[0].x as f32, m[0].y as f32, m[0].z as f32, m[0].w as f32,
            m[1].x as f32, m[1].y as f32, m[1].z as f32, m[1].w as f32,
            m[2].x as f32, m[2].y as f32, m[2].z as f32, m[2].w as f32,
            m[3].x as f32, m[3].y as f32, m[3].z as f32, m[3].w as f32];
}

// 145's pixel helpers: the bright-pixel count (any channel > 64 — the
// emissive-4 wireframes land ~232/245, black stays 0) and the frame
// diff count.
fn count_bright(g: const u8[:], W: i64, H: i64) -> i64 {
    var n: i64 = 0;
    var i: i64 = 0;
    let npx = W * H;
    while i < npx {
        let o = i * 4;
        if g[o] > 64 || g[o + 1] > 64 || g[o + 2] > 64 { n += 1; }
        i += 1;
    }
    return n;
}

fn count_diff(a: const u8[:], b: const u8[:], W: i64, H: i64) -> i64 {
    var n: i64 = 0;
    var i: i64 = 0;
    let npx = W * H;
    while i < npx {
        let o = i * 4;
        if a[o] != b[o] || a[o + 1] != b[o + 1] || a[o + 2] != b[o + 2] {
            n += 1;
        }
        i += 1;
    }
    return n;
}

// --- the fixture ----------------------------------------------------------------

struct Fixture {
    floor:   u32 = 0,
    ball:    u32 = 0,
    capsule: u32 = 0,
    anchor:  u32 = 0,
    hung:    u32 = 0,
    plank:   u32 = 0,
    point_c: u64 = 0,
    hinge_c: u64 = 0,
}

fn fixture_body(world: u64, pos: vec3<f64>, shape: i32, dims: vec3<f64>,
                motion: i32) -> u32 {
    let e = scene::entity_new();
    var t = scene::Transform { .. };
    t.pos = pos;
    scene::transform_set(e, t);
    scene::rigid_body_set(e, scene::RigidBody {
        shape:  shape,
        dims:   dims,
        motion: motion });
    check("fixture body", physics::body_add(world, e) != 0);
    return e;
}

// The fixture scene: six bodies covering every debug wireframe (the
// floor/anchor/plank boxes, the ball/hung spheres, the capsule) + the
// two constraint kinds (the point-pinned hung ball, the plank hinged
// to the anchor box about +Z, swinging in FREE space — its tip reach
// (1.48 m from the hinge) clears the floor (y >= 0.92) and nothing
// else stands near it, so the ONLY contact pair is the ball on the
// floor: the first manifold is the one the bridge checks below).
// Built through the scene + body_add path, so the registry, the
// user-data bridge and the constraints resolve exactly like the game.
fn fixture(world: u64) -> Fixture {
    var f = Fixture { .. };
    f.floor = fixture_body(world, vec3<f64> { 0.0, -0.25, 0.0 },
                           scene::SHAPE_BOX,
                           vec3<f64> { 4.0, 0.25, 4.0 },
                           scene::MOTION_STATIC);
    f.ball = fixture_body(world, vec3<f64> { -1.5, 2.0, 0.0 },
                          scene::SHAPE_SPHERE,
                          vec3<f64> { 0.4, 0.0, 0.0 },
                          scene::MOTION_DYNAMIC);
    f.capsule = fixture_body(world, vec3<f64> { 1.5, 0.9, 0.0 },
                             scene::SHAPE_CAPSULE,
                             vec3<f64> { 0.3, 0.5, 0.0 },
                             scene::MOTION_STATIC);
    f.anchor = fixture_body(world, vec3<f64> { 0.0, 2.5, -2.0 },
                            scene::SHAPE_BOX,
                            vec3<f64> { 0.4, 0.4, 0.4 },
                            scene::MOTION_STATIC);
    f.hung = fixture_body(world, vec3<f64> { 0.0, 1.5, -2.0 },
                          scene::SHAPE_SPHERE,
                          vec3<f64> { 0.35, 0.0, 0.0 },
                          scene::MOTION_DYNAMIC);
    // The plank: a 1.4 m stick hanging from the hinge point, its COM
    // 0.3 m off-axis so gravity swings it (the debug overlay's moving
    // part); the swing stays clear of every other body (free space).
    f.plank = fixture_body(world, vec3<f64> { 2.8, 1.7, 2.0 },
                           scene::SHAPE_BOX,
                           vec3<f64> { 0.1, 0.7, 0.1 },
                           scene::MOTION_DYNAMIC);
    // The hung ball is pinned at its spawn center (body1 = the anchor
    // box — the anchor readout below follows IT); the plank hinges to
    // the same anchor box at (2.5, 2.4, 2) about +Z (the hinge point
    // is 0.7 m above the plank's COM axis — the plank's local anchor
    // point derives from it, wherever the shapes happen to be).
    f.point_c = physics::constraint_add_point(world, f.anchor, f.hung,
                                              vec3<f64> { 0.0, 1.5, -2.0 });
    check("fixture point constraint", f.point_c != 0);
    f.hinge_c = physics::constraint_add_hinge(world, f.anchor, f.plank,
                                              vec3<f64> { 2.5, 2.4, 2.0 },
                                              vec3<f64> { 0.0, 0.0, 1.0 });
    check("fixture hinge constraint", f.hinge_c != 0);
    return f;
}

// --- part A: the readouts + the cvar (CPU-only) ---------------------------------

fn part_a() {
    // The cvar: off by default, the round-trips.
    check("A cvar default off", !physics::debug_draw_enabled());
    physics::debug_draw_set(true);
    check("A cvar on", physics::debug_draw_enabled());
    physics::debug_draw_set(false);
    check("A cvar off", !physics::debug_draw_enabled());

    let world = physics::world_create();
    check("A world", world != 0);
    let f = fixture(world);

    // debug_draw is a no-op while the cvar is off (it returns before
    // touching the swapchain — zeroed descriptors are fine) and
    // refuses a bad world/pipeline while on (ERR_BAD_ARG; neither path
    // needs a device — the mesh upload stays behind the guards).
    var sc = render::Swapchain { surface: 0, handle: 0, width: 0, height: 0,
                                 image_count: 0, format: 0, color_space: 0,
                                 present_mode: 0, error: [] };
    var pipe = render::Pipeline { handle: 0, uniform_size: 0, error: [] };
    var mat16:   f32[16] = [0.0; 16];
    var frame48: f32[48] = [0.0; 48];
    var tex0:    u64[>..] = [0, 0, 0, 0, 0];
    var samp0:   u64[>..] = [0, 0, 0, 0, 0];
    var lights0: f32[8] = [0.0; 8];
    check("A debug_draw off no-op",
          physics::debug_draw(sc, pipe, 0, world, mat16, frame48,
                              tex0, samp0, lights0) == 0);
    physics::debug_draw_set(true);
    check("A debug_draw bad world",
          physics::debug_draw(sc, pipe, 0, 0, mat16, frame48,
                              tex0, samp0, lights0) == -3);
    physics::debug_draw_set(false);

    // Contacts: nothing before the first step; the ball lands on the
    // floor (the fixture's only dynamic-vs-static pair).
    check("A no contact yet", physics::contact_count(world) == 0);
    var n = physics::contact_count(world);
    var step: i32 = 0;
    while n == 0 && step < 600 {
        step += 1;
        check("A step", physics::world_step(world, 1.0 / 60.0) == 0);
        n = physics::contact_count(world);
    }
    check("A contact found", n > 0);

    var c = physics::Contact { .. };
    check("A contact get", physics::contact_get(world, 0, c));
    // Jolt sorts a pair by BodyID (the floor was created first) and the
    // shim bridges the entities through the user data.
    check("A bridge", c.entity1 == f.floor && c.entity2 == f.ball);
    check("A handles sorted", c.body1 < c.body2);
    check("A point count", c.num_points >= 1 && c.num_points <= 8);
    var k: i64 = 0;
    while k < c.num_points {
        // The contact patch: at the floor's top face (y ~ 0) near the
        // fixture's axis (the ball dropped at x = -1.5, z = 0).
        check("A point height", c.points[k * 3 + 1] > -0.15 &&
                                c.points[k * 3 + 1] < 0.15);
        check("A point spread", abs(c.points[k * 3]) < 2.0 &&
                                abs(c.points[k * 3 + 2]) < 2.0);
        k += 1;
    }
    // The normal: unit length, body1 (the floor) -> body2 (the ball):
    // straight up on this fixture.
    let nrm = c.normal;
    check("A normal unit",
          near(sqrt(nrm.x * nrm.x + nrm.y * nrm.y + nrm.z * nrm.z), 1.0,
               0.01));
    check("A normal up", nrm.y > 0.9);

    // The manifold persists across the next step (OnContactPersisted).
    check("A step2", physics::world_step(world, 1.0 / 60.0) == 0);
    check("A contact persists", physics::contact_count(world) >= 1);

    // Refusals: an out-of-range index leaves the readout zeroed.
    var c2 = physics::Contact { .. };
    check("A contact oob", !physics::contact_get(world, 999, c2));
    check("A contact oob zeroed", c2.num_points == 0 && c2.body1 == 0);

    // Constraint readouts: the point anchor == the creation point (the
    // shim derives the body-local point from it); the hinge anchor
    // carries the world axis.
    var a = physics::ConstraintAnchor { .. };
    check("A point anchor", physics::constraint_anchor(world, f.point_c, a));
    check("A point anchor pos",
          near(a.anchor.x, 0.0, 0.01) && near(a.anchor.y, 1.5, 0.01) &&
          near(a.anchor.z, -2.0, 0.01));
    check("A point not hinge", !a.hinge);
    check("A point axis zero",
          a.axis.x == 0.0 && a.axis.y == 0.0 && a.axis.z == 0.0);
    check("A hinge anchor", physics::constraint_anchor(world, f.hinge_c, a));
    check("A hinge flag", a.hinge);
    check("A hinge pos", near(a.anchor.x, 2.5, 0.01) &&
                         near(a.anchor.y, 2.4, 0.01) &&
                         near(a.anchor.z, 2.0, 0.01));
    check("A hinge axis", abs(abs(a.axis.z) - 1.0) < 0.01 &&
                          abs(a.axis.x) < 0.01 && abs(a.axis.y) < 0.01);

    // Enumeration: the live handles in creation order, index beyond
    // the count refuses.
    let h0 = physics::constraint_handle_at(world, 0);
    let h1 = physics::constraint_handle_at(world, 1);
    check("A enum handles", h0 != 0 && h1 != 0 && h0 != h1);
    check("A enum covers", (h0 == f.point_c && h1 == f.hinge_c) ||
                           (h0 == f.hinge_c && h1 == f.point_c));
    check("A enum oob", physics::constraint_handle_at(world, 2) == 0);
    check("A enum neg", physics::constraint_handle_at(world, -1) == 0);

    // The anchor rides the bodies: move the point constraint's body1
    // (the anchor box) +1 in x — the readout follows with NO step (it
    // is the live transform, what the overlay draws).
    var t = scene::Transform { .. };
    t.pos = vec3<f64> { 1.0, 2.5, -2.0 };
    scene::transform_set(f.anchor, t);
    check("A teleport", physics::body_teleport(world, f.anchor) == 0);
    check("A anchor get2", physics::constraint_anchor(world, f.point_c, a));
    check("A anchor follows", near(a.anchor.x, 1.0, 0.01) &&
                              near(a.anchor.y, 1.5, 0.01));

    // world_reset clears the contact readout with everything else.
    physics::world_reset(world);
    check("A reset contacts", physics::contact_count(world) == 0);
    check("A reset constraints", physics::constraint_count(world) == 0);

    physics::world_destroy(world);
}

// --- part B: the debug draw (Vulkan) ----------------------------------------------

// 145's chain frame with the scene pass replaced by the physics debug
// overlay (the cvar gates it inside debug_draw): records scene ->
// barrier -> tonemap -> barrier -> FXAA (off) -> present, submits,
// waits, reads the swapchain image back. Returns the pixels + the
// three frame stats counters.
fn dbg_frame(sc: render::Swapchain&, rp_scene: render::RenderPass&,
             rp_ldr: render::RenderPass&, rp_present: render::RenderPass&,
             pipe_scene: render::Pipeline&, pipe_tonemap: render::Pipeline&,
             pipe_fxaa: render::Pipeline&, fb_scene: render::Framebuffer&,
             fb_ldr: render::Framebuffer&, fbh: const u64[:],
             rb: render::Readback&, hdr: u64, ldr: u64, post_samp: u64,
             world: u64, device: u64, frame48: const f32[:],
             lights: const f32[:], timeout: i64, W: i64, H: i64)
     -> u8[>..], i64, i64, i64 {
    render::stats_reset();
    let fidx = render::begin_frame(sc, timeout);
    check("B begin_frame", fidx >= 0);
    var fb = render::Framebuffer { handle: fbh[fidx as i32], error: [] };

    // The scene pass: the overlay's wireframes, emissive 4.0 (aces(4)
    // ~ 0.91 -> clearly bright; zero lights -> output = emissive
    // exactly, 144's invariant).
    render::begin_pass(sc, rp_scene, fb_scene, 0, 0, W as u32, H as u32,
                       0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(pipe_scene);
    var tex5:  u64[>..] = [0, 0, 0, 0, 0];
    var samp5: u64[>..] = [0, 0, 0, 0, 0];
    var mvals: f32[16] = [1.0, 1.0, 1.0, 1.0,
                          0.0, 1.0,
                          0.0, 0.0,
                          4.0, 4.0, 4.0, 0.0,
                          1.0, 1.0,
                          0.0, 0.0];
    check("B debug_draw", physics::debug_draw(sc, pipe_scene, device, world,
                  mvals, frame48, tex5, samp5, lights) == 0);
    render::end_pass(sc);

    // The HDR target's write -> read dependency before the tonemap.
    check("B hdr barrier", render::barrier_color_read(sc, hdr) == 0);

    // The tonemap pass: fixed exposure 1.0 + ACES.
    var tframe: f32[4] = [1.0, 0.0, 0.0, 0.0];
    var tex1:   u64[>..] = [hdr];
    var samp1:  u64[>..] = [post_samp];
    render::begin_pass(sc, rp_ldr, fb_ldr, 0, 0, W as u32, H as u32,
                       0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(pipe_tonemap);
    check("B tonemap draw", render::draw_post(sc, pipe_tonemap, tframe,
                  tex1, samp1) == 0);
    render::end_pass(sc);

    // The LDR target's write -> read dependency before the FXAA pass.
    check("B ldr barrier", render::barrier_color_read(sc, ldr) == 0);

    // The FXAA pass -> present: exact passthrough (the pixels are
    // checked, not the blend).
    var fframe: f32[8] = [0.0, 0.05, 8.0, 0.0,
                          1.0 / W, 1.0 / H, 0.0, 0.0];
    var tex2: u64[>..] = [ldr];
    var samp2: u64[>..] = [post_samp];
    render::begin_pass(sc, rp_present, fb, 0, 0, W as u32, H as u32,
                       0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(pipe_fxaa);
    check("B fxaa draw", render::draw_post(sc, pipe_fxaa, fframe,
                  tex2, samp2) == 0);
    render::end_pass(sc);

    render::readback_record(rb, sc, fidx as i32);
    check("B end_frame", render::end_frame(sc, fidx) == 0);
    check("B wait_idle", render::wait_idle(sc, timeout) == 0);
    var gpu: u8[>..] = [];
    gpu.resize(W * H * 4, 0);
    let got = render::readback_read(rb, gpu);
    check("B readback size", got == W * H * 4);
    var st = render::RenderStats { draw_calls: 0, triangles: 0, vertices: 0 };
    render::stats_get(st);
    return gpu, st.draw_calls, st.triangles, st.vertices;
}

fn part_b(d: render::VkDevice&) -> bool {
    // scene::clear() FIRST: part A left entities in the scene, and the
    // light list must be empty (144's invariant — zero lights, the
    // emissive wireframes are the output exactly). Clearing after the
    // fixture would wipe the fixture entities themselves.
    scene::clear();

    let world = physics::world_create();
    check("B world", world != 0);
    fixture(world);

    // Step until the ball lands (deterministic; ~35 steps of free
    // fall), then a few more for the plank's swing — the ball stays
    // awake (the sleep window is ~1 s of stillness), so its contact is
    // in the last step's readout. sync() writes the render poses the
    // overlay draws at.
    var n = physics::contact_count(world);
    var step: i32 = 0;
    while n == 0 && step < 600 {
        step += 1;
        check("B step", physics::world_step(world, 1.0 / 60.0) == 0);
        n = physics::contact_count(world);
    }
    check("B contact", n > 0);
    var extra: i32 = 0;
    while extra < 10 {
        extra += 1;
        check("B step2", physics::world_step(world, 1.0 / 60.0) == 0);
    }
    check("B sync", physics::sync(world) == 0);

    let hs = render::headless_surface(d);
    var sc = render::swapchain_create(d, hs, 256, 256);
    if sc.handle == 0 || hs == 0 {
        render::surface_destroy(hs);
        print("SKIP no headless surface");
        return false;
    }
    let info = render::info(sc);
    let W = info.width as i64;
    let H = info.height as i64;
    let fmt = info.format;
    check("B swapchain format", fmt == 37 || fmt == 43 || fmt == 44 ||
                                fmt == 50);

    // The camera + frame block (145's): the fixture spans x [-4, 4],
    // y [-0.5, 2.9], z [-4, 4]; the camera looks at it from 9 m out.
    let view = look_at(vec3<f64> { 0.0, 2.5, 9.0 },
                       vec3<f64> { 0.0, 1.2, 0.0 },
                       vec3<f64> { 0.0, 1.0, 0.0 });
    let proj = perspective(FOV, W / H, NEAR, FAR);
    let lights = scene::light_list_build(mul(proj, view), 8);
    check("B light list empty", lights[0] == 0.0);

    // The frame block (48 floats — the pbr_lights variant's layout).
    let vf = mat4_f32(view);
    let pf = mat4_f32(proj);
    var frame48: f32[48] = [0.0; 48];
    var k:       i64    = 0;
    while k < 16 { frame48[k] = vf[k]; frame48[k + 16] = pf[k]; k += 1; }
    frame48[40] = 0.0; frame48[41] = 2.5; frame48[42] = 9.0; // cam_pos

    // The post chain's resources (145's).
    var rp_scene = render::render_pass_create_offscreen(d, 97, 126);
    check("B scene offscreen pass", rp_scene.handle != 0);
    let hdr = render::texture_create_color(d, info.width, info.height, 97);
    check("B hdr texture (RGBA16F)", hdr != 0);
    let depth = render::texture_create_depth(d, info.width, info.height);
    check("B depth texture", depth != 0);
    var fb_scene = render::framebuffer_create_offscreen(d, rp_scene, hdr,
                                                        depth,
                                                        info.width,
                                                        info.height);
    check("B scene framebuffer", fb_scene.handle != 0);
    var rp_ldr = render::render_pass_create_offscreen(d, 37, 0);
    check("B ldr offscreen pass", rp_ldr.handle != 0);
    let ldr = render::texture_create_color(d, info.width, info.height, 37);
    check("B ldr texture (RGBA8)", ldr != 0);
    var fb_ldr = render::framebuffer_create_offscreen(d, rp_ldr, ldr, 0,
                                                      info.width,
                                                      info.height);
    check("B ldr framebuffer", fb_ldr.handle != 0);
    var rp_present = render::render_pass_create(d, fmt, 0);
    check("B present pass", rp_present.handle != 0);
    var pipe_scene = render::mesh_pipeline_lights(d, rp_scene);
    check("B mesh lights pipeline", pipe_scene.handle != 0);
    var pipe_tonemap = render::post_tonemap_pipeline(d, rp_ldr);
    check("B tonemap pipeline", pipe_tonemap.handle != 0);
    var pipe_fxaa = render::post_fxaa_pipeline(d, rp_present);
    check("B fxaa pipeline", pipe_fxaa.handle != 0);
    let post_samp = assets::sampler_create(d.handle, assets::FILTER_LINEAR,
                    assets::FILTER_LINEAR, assets::WRAP_CLAMP_TO_EDGE,
                    assets::WRAP_CLAMP_TO_EDGE, 1);
    check("B post sampler", post_samp != 0);
    let rb = render::readback_create(d, sc, info.width, info.height);
    check("B readback", rb.handle != 0);
    var fbh: u64[>..] = [];
    var fi:  i32      = 0;
    while fi < info.image_count {
        var fb = render::framebuffer_create(d, rp_present, sc, fi);
        if fb.handle != 0 { fbh.push(fb.handle); }
        fi = fi + 1;
    }
    check("B framebuffers", fbh.len == info.image_count);

    // --- the toggle gate: off -> empty frame, on -> wireframes --------
    let timeout: i64 = 2000000000;

    physics::debug_draw_set(false);
    let g_off, off_d, off_t, off_v =
        dbg_frame(sc, rp_scene, rp_ldr, rp_present, pipe_scene,
                  pipe_tonemap, pipe_fxaa, fb_scene, fb_ldr, fbh, rb,
                  hdr, ldr, post_samp, world, d.handle, frame48, lights,
                  timeout, W, H);
    // The off frame: the post chain only (tonemap + FXAA = 2 draws,
    // 2 triangles, 3 verts each) over the black clear — nothing
    // bright.
    check("B off frame empty", count_bright(g_off, W, H) == 0);
    check("B off stats (2 draws / 2 tris / 6 verts)",
          off_d == 2 && off_t == 2 && off_v == 6);

    physics::debug_draw_set(true);
    let g_on, on_d, on_t, on_v =
        dbg_frame(sc, rp_scene, rp_ldr, rp_present, pipe_scene,
                  pipe_tonemap, pipe_fxaa, fb_scene, fb_ldr, fbh, rb,
                  hdr, ldr, post_samp, world, d.handle, frame48, lights,
                  timeout, W, H);

    // The golden frame: the wireframes rasterize (lavapipe covers one
    // row/col per line — 145's note), the frames differ, and the line
    // modes add vertices but no triangles.
    check("B wireframe rasterizes", count_bright(g_on, W, H) > 50);
    check("B frame differs", count_diff(g_off, g_on, W, H) > 50);
    check("B no triangles from lines", on_t == off_t);

    // The counter gate (PLAN's "toggle on -> the counters increase"):
    // the on frame grows by EXACTLY the overlay's draw sets — one per
    // body wireframe (box 24 / sphere 96 / capsule 72 index counts),
    // one cross (6) per contact point, one cross per constraint anchor
    // + the hinge axis line (2). The contact-point total comes from
    // the readout itself (the manifold count is fixture-deterministic;
    // deriving it keeps the gate honest if Jolt's point count moves).
    var exp_draws: i64 = 6; // the six body wireframes
    var exp_verts: i64 = 24 + 96 + 72 + 24 + 96 + 24; // 336
    var nc = physics::contact_count(world);
    var ci: i32 = 0;
    while ci < nc {
        var c = physics::Contact { .. };
        if physics::contact_get(world, ci, c) {
            exp_draws += c.num_points;
            exp_verts += c.num_points * 6;
        }
        ci += 1;
    }
    exp_draws += 2; // the constraint anchor crosses
    exp_verts += 12;
    exp_draws += 1; // the hinge axis line
    exp_verts += 2;
    check("B draw counter", on_d == off_d + exp_draws);
    check("B vertex counter", on_v == off_v + exp_verts);

    physics::debug_draw_set(false);
    physics::world_destroy(world);
    return true;
}

fn main() {
    // --- part A: pure CPU, it runs with or without a device -----------
    part_a();

    var d = render::init(false, "");
    if d.handle == 0 {
        render::shutdown(d);
        print("SKIP no Vulkan device");
        return;
    }

    // --- part B: the fixture-scene golden (Vulkan) ---------------------
    // (145's teardown convention: the device is shut down ONLY on the
    // failure paths — on success the process exit reclaims everything;
    // an explicit shutdown here would cascade-destroy the live
    // swapchain with a dead device handle.)
    if !part_b(d) {
        render::shutdown(d);
        return;
    }

    print("OK physics debug draw");
}
