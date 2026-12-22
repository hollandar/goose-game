// M6-T10 integration: the physics debug panel (R-EDIT-9/10 partial).
//
// Coverage (PLAN M6-T10's test criteria — "toggle changes draw
// counters; golden with debug on"):
//   A. the per-body list (CPU): phys_body_list returns exactly the
//      scene's RigidBody entities in slot order (the panel's
//      inspector-shortcut surface); the click path's selection
//      (sel_select — what the panel's rows call) follows; the delete
//      shrinks the list.
//   B. the panel (CPU): the Physics window docks in the right column
//      below Materials (50_editor's arrangement rules — the column's
//      split chain hierarchy/inspector/browser/materials/physics);
//      the hidden cycle (absent while hidden, restored when re-shown —
//      its own context, since a submitted window stays in ImGui's
//      hash; the Materials split partner keeps the node).
//   C. the toggle -> the draw counters (Vulkan): the panel's checkbox
//      writes M4-T9's cvar (physics::debug_draw_set — the same call);
//      with the cvar off debug_draw is a no-op (the frame stats do
//      not move), with it on the fixture body's wireframe rasterizes
//      (draw_calls + vertices grow), and toggling back off restores
//      the zero — "toggle changes draw counters" through the panel's
//      own path. (The golden-with-debug-on half is 194's fixture
//      readback — the engine-side pixel proof of the same overlay.)
//
// A + B are headless by design (pure ImGui/scene); C needs a device
// -> the leading "SKIP" line without one (the runner's contract).
import engine from "../../..";
import engine.editor;
import engine.scene;
import engine.physics;
import engine.render;
import engine.imgui;
import vec;
import std;

const W:  i32 = 1280;
const H:  i32 = 720;
const DT: f32 = 1.0 / 60.0;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

// A shim call's result: non-zero fails with the shim's last error.
fn check_rc(name: const u8[:], rc: i32) {
    if rc != 0 {
        print("FAIL ", name, ": ", imgui::last_error());
        exit(1);
    }
}

// Rects agree within `tol` (50_editor's rule).
fn near(a: f32, b: f32, tol: f32) -> bool {
    let d = if a > b { a - b } else { b - a };
    return d <= tol;
}

fn rect_near(a: imgui::WindowRect&, b: imgui::WindowRect&, tol: f32) -> bool {
    return near(a.x, b.x, tol) && near(a.y, b.y, tol)
        && near(a.w, b.w, tol) && near(a.h, b.h, tol);
}

// --- A: the per-body list + the shortcut's selection path --------------
fn part_a() {
    let e0 = scene::entity_new();
    scene::name_set(e0, "crate");
    scene::rigid_body_set(e0, scene::RigidBody {
        shape: scene::SHAPE_BOX,
        dims:  vec3<f64> { 0.5, 0.5, 0.5 },
        motion: scene::MOTION_DYNAMIC });
    let e1 = scene::entity_new(); // no body — the list skips it
    let e2 = scene::entity_new();
    scene::name_set(e2, "ball");
    scene::rigid_body_set(e2, scene::RigidBody {
        shape: scene::SHAPE_SPHERE,
        dims:  vec3<f64> { 0.3, 0.0, 0.0 },
        motion: scene::MOTION_DYNAMIC });
    let bodies = editor::phys_body_list();
    check("A list size", bodies.len == 2);
    check("A slot order", bodies.len == 2 && bodies[0] == e0
            && bodies[1] == e2);
    // The rows' click path: sel_select (the panel calls it on a click).
    var sel = editor::selection_new();
    editor::sel_select(sel, bodies[1]);
    check("A shortcut selects", sel.entity == e2 && editor::sel_count(sel) == 1);
    // The delete shrinks the list (the scene's own validity gate).
    check("A delete", scene::entity_delete(e2));
    let bodies2 = editor::phys_body_list();
    check("A list shrinks", bodies2.len == 1 && bodies2[0] == e0);
    editor::sel_clear(sel);
}

// --- B: the panel's dock arrangement + the hidden cycle -----------------
fn part_b() {
    var c = imgui::context_create();
    check("B imgui context", c.ctx != 0);
    var aw: i32 = 0;
    var ah: i32 = 0;
    check_rc("B font atlas bake", imgui::font_atlas_fetch(c, aw, ah));
    var s = editor::shell_new();
    // No path: the defaults every launch (no ini round trip — B only
    // asserts the arrangement; 50_editor owns the persistence).
    check_rc("B shell init", editor::shell_init(s, c, ""));
    var noevs: engine::Event[>..] = [];
    var sel = editor::selection_new();
    check_rc("B frame 1", editor::shell_frame(s, sel, c, W, H, DT, noevs));
    check("B defaults applied", s.default_pending == false);
    var phys = imgui::WindowRect { x: 0, y: 0, w: 0, h: 0 };
    check("B physics window", imgui::window_info(c, "Physics", phys) == 1);
    check("B physics in the right column", phys.x > W * 0.6);
    check("B physics at the right edge", phys.x + phys.w >= W - 8.0);
    var mats = imgui::WindowRect { x: 0, y: 0, w: 0, h: 0 };
    check("B materials window", imgui::window_info(c, "Materials", mats) == 1);
    check("B physics below materials", phys.y > mats.y + mats.h - 2.0);
    check("B draw commands", imgui::draw_cmd_count(c) > 0);

    // The hidden cycle (50_editor's rule): a fresh context — the
    // previous one submitted Physics, and FindWindowByName would find
    // it even while hidden.
    var s2 = editor::shell_new();
    s2.show_physics = 0;
    var c2 = imgui::context_create();
    check("B imgui context 2", c2.ctx != 0);
    check_rc("B font atlas bake 2", imgui::font_atlas_fetch(c2, aw, ah));
    check_rc("B shell init 2", editor::shell_init(s2, c2, ""));
    check_rc("B frame 2 (physics hidden)",
             editor::shell_frame(s2, sel, c2, W, H, DT, noevs));
    var miss = imgui::WindowRect { x: 0, y: 0, w: 0, h: 0 };
    check("B hidden panel absent",
          imgui::window_info(c2, "Physics", miss) == 0);
    check("B partner present",
          imgui::window_info(c2, "Materials", miss) == 1);
    s2.show_physics = 1;
    check_rc("B frame 3 (physics shown)",
             editor::shell_frame(s2, sel, c2, W, H, DT, noevs));
    var p2 = imgui::WindowRect { x: 0, y: 0, w: 0, h: 0 };
    check("B re-shown panel restored",
          imgui::window_info(c2, "Physics", p2) == 1
          && rect_near(p2, phys, 2.0));
}

// --- C: the toggle -> the draw counters (Vulkan) ------------------------
// The frame block's resources: the overlay's material is emissive
// white (04_physics's / 194's mat_dbg — the flat debug color); the
// frame/textures/lights blocks are zeros (no pixels are read — the
// counters are the criterion; the sizes are the pipeline's layout).

// One frame carrying the overlay call (the root's 12b shape) with the
// cvar set to `on`: the cvar decides whether anything is recorded.
// Negative on a frame-stage failure; the recorded draw_calls on
// success.
fn draw_overlay(sc: render::Swapchain&, rp: render::RenderPass&,
                pipe: render::Pipeline&, fbh: u64[:], w: i32, h: i32,
                dev:  u64, world: u64, mat_dbg: f32[:], frame48: f32[:],
                tex5: u64[:], samp5: u64[:], lights: f32[:],
                on: bool) -> i64 {
    physics::debug_draw_set(on);
    render::stats_reset();
    let fidx = render::begin_frame(sc, 1000000000);
    if fidx < 0 { return -1; }
    var fb = render::Framebuffer { handle: fbh[fidx as i32], error: [] };
    render::begin_pass(sc, rp, fb, 0, 0, w as u32, h as u32,
                       0.02, 0.02, 0.03, 1.0);
    render::pipeline_new_frame(pipe);
    if physics::debug_draw(sc, pipe, dev, world, mat_dbg,
                           frame48, tex5, samp5, lights) != 0 {
        return -2;
    }
    render::end_pass(sc);
    if render::end_frame(sc, fidx) != 0 { return -3; }
    if render::wait_idle(sc, 1000000000) != 0 { return -4; }
    var st = default<render::RenderStats>();
    render::stats_get(st);
    return st.draw_calls;
}

fn part_c(d: render::VkDevice&) -> bool {
    var hs = render::headless_surface(d);
    var sc = render::swapchain_create(d, hs, 128, 128);
    if sc.handle == 0 || hs == 0 {
        render::surface_destroy(hs);
        return false;
    }
    let info = render::info(sc);
    var rp = render::render_pass_create(d, info.format, 126); // D32 depth
    if rp.handle == 0 { return false; }
    var pipe = render::mesh_pipeline_lights(d, rp);
    if pipe.handle == 0 { return false; }
    var fbh: u64[>..] = [];
    var i:   i32      = 0;
    while i < info.image_count {
        var fb = render::framebuffer_create(d, rp, sc, i);
        if fb.handle != 0 { fbh.push(fb.handle); }
        i = i + 1;
    }
    if fbh.len == 0 { return false; }

    // The fixture: one dynamic box (194's fixture_body path — the
    // registry + the scene bridge exactly like the game). No floor:
    // no contacts — the overlay's draw sets are the body wireframes.
    let world = physics::world_create();
    check("C world", world != 0);
    let e = scene::entity_new();
    var t = scene::Transform { .. };
    t.pos = vec3<f64> { 0.0, 1.0, 0.0 };
    scene::transform_set(e, t);
    scene::rigid_body_set(e, scene::RigidBody {
        shape: scene::SHAPE_BOX,
        dims:  vec3<f64> { 0.5, 0.5, 0.5 },
        motion: scene::MOTION_DYNAMIC });
    check("C body", physics::body_add(world, e) != 0);

    var mat_dbg: f32[16] = [1.0, 1.0, 1.0, 1.0,
                            0.0, 1.0,
                            0.0, 0.0,
                            4.0, 4.0, 4.0, 0.0,
                            1.0, 1.0, 0.0, 0.0];
    var frame48: f32[48]  = [0.0; 48];
    var tex5:    u64[>..] = [0, 0, 0, 0, 0];
    var samp5:   u64[>..] = [0, 0, 0, 0, 0];
    // The light block: the pipeline's exact size (the engine validates
    // it — eng_render.c's light_size check); light_list_build's empty
    // list (the scene carries no Light entities; the vp is irrelevant).
    var vp0: vec4<f64>[4] = [vec4<f64> { 0.0, 0.0, 0.0, 0.0 },
                             vec4<f64> { 0.0, 0.0, 0.0, 0.0 },
                             vec4<f64> { 0.0, 0.0, 0.0, 0.0 },
                             vec4<f64> { 0.0, 0.0, 0.0, 0.0 }];
    let lights = scene::light_list_build(vp0, 8);

    // The criterion: off -> the frame stats do not move (the no-op);
    // on -> the wireframe's draw set lands; back off -> zero again.
    let off = draw_overlay(sc, rp, pipe, fbh, info.width, info.height,
                           d.handle, world, mat_dbg, frame48, tex5,
                           samp5, lights, false);
    check("C off: no draws (the no-op)", off == 0);
    let on = draw_overlay(sc, rp, pipe, fbh, info.width, info.height,
                          d.handle, world, mat_dbg, frame48, tex5,
                          samp5, lights, true);
    check("C on: draws recorded", on > 0);
    check("C on: the overlay's set", on == 1); // one body, no contacts
    let off2 = draw_overlay(sc, rp, pipe, fbh, info.width, info.height,
                            d.handle, world, mat_dbg, frame48, tex5,
                            samp5, lights, false);
    check("C off again: zero", off2 == 0);
    check("C cvar state", !physics::debug_draw_enabled());

    physics::world_destroy(world);
    render::surface_destroy(hs);
    return true;
}

fn main() {
    part_a();
    part_b();

    var d = render::init(false, "");
    if d.handle == 0 {
        render::shutdown(d);
        print("SKIP no Vulkan device");
        return;
    }
    if !part_c(d) {
        render::shutdown(d);
        print("SKIP no headless surface");
        return;
    }
    // (194's teardown convention: on success the process exit
    // reclaims everything — an explicit shutdown would cascade-
    // destroy the live swapchain with a dead device handle.)
    print("physics debug ok");
}
