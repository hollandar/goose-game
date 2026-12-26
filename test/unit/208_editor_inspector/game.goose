// M6-T6 unit: the inspector panel (R-EDIT-4) — the plan's automated
// criteria ("widget value change -> component field equals; clamp
// behavior at bounds; asset picker selection updates handle;
// multi-select renders shared values") plus the pieces around them:
// the pure helpers (clamp, the extension classification, the asset
// list, the combo labels, the buffer slice), the multi-select state
// (sel_select/sel_toggle/sel_contains/sel_clear, insp_primary's stale
// fall-through), the write-backs (the widget change path — the clamp
// lives there, the tested one; the sentinel pass-through), and the
// frame-driven section (the real panel submits over a full selection,
// a multi-selection, and the empty state — the open->widget walk runs
// every frame, so a broken widget call is a CI failure).
//
// Pure Goose + CPU-only ImGui (no window, no Vulkan — 207's pattern
// for the frame section). Deterministic stdout vs expected.txt.
import engine from "../../..";
import engine.editor;
import engine.scene;
import engine.imgui;
import vec;
import quat;

fn near(a: f64, b: f64) -> bool {
    let d = a - b;
    if d < 0.0 { return -d < 1e-12; }
    return d < 1e-12;
}

fn near3(a: vec3<f64>, b: vec3<f64>) -> bool {
    return near(a.x, b.x) && near(a.y, b.y) && near(a.z, b.z);
}

fn eq(a: const u8[:], b: const u8[:]) -> bool {
    if a.len != b.len { return false; }
    var i: i64 = 0;
    while i < a.len {
        if a[i] != b[i] { return false; }
        i += 1;
    }
    return true;
}

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

fn main() {
    // --- A. The pure helpers ---------------------------------------------
    check("clamp: below lo", editor::insp_clamp(-5.0, 0.0, 10.0) == 0.0);
    check("clamp: above hi", editor::insp_clamp(15.0, 0.0, 10.0) == 10.0);
    check("clamp: in range", editor::insp_clamp(5.0, 0.0, 10.0) == 5.0);
    check("clamp: inverted bounds pass through",
          editor::insp_clamp(7.0, 10.0, 0.0) == 7.0);

    check("ext: glb", editor::insp_ext_is("models/a.glb", "glb"));
    check("ext: case-insensitive",
          editor::insp_ext_is("models/a.GLB", "glb"));
    check("ext: dot required", !editor::insp_ext_is("noglob", "glb"));
    check("ext: wrong ext", !editor::insp_ext_is("a.png", "glb"));
    check("ext: empty ext", !editor::insp_ext_is("a.glb", ""));
    check("ext: ext longer than path",
          !editor::insp_ext_is("ab", "abcd"));

    check("kind: glb -> mesh",
          editor::insp_asset_kind("m.glb") == editor::INSP_ASSET_MESH);
    check("kind: gltf -> mesh",
          editor::insp_asset_kind("m.gltf") == editor::INSP_ASSET_MESH);
    check("kind: mat", editor::insp_asset_kind("m.mat") == editor::INSP_ASSET_MAT);
    check("kind: png -> tex",
          editor::insp_asset_kind("t.png") == editor::INSP_ASSET_TEX);
    check("kind: jpg -> tex",
          editor::insp_asset_kind("t.jpg") == editor::INSP_ASSET_TEX);
    check("kind: jpeg -> tex",
          editor::insp_asset_kind("t.jpeg") == editor::INSP_ASSET_TEX);
    check("kind: tga -> tex",
          editor::insp_asset_kind("t.tga") == editor::INSP_ASSET_TEX);
    check("kind: bmp -> tex",
          editor::insp_asset_kind("t.bmp") == editor::INSP_ASSET_TEX);
    check("kind: other",
          editor::insp_asset_kind("readme.txt") == editor::INSP_ASSET_OTHER);
    check("kind: no ext",
          editor::insp_asset_kind("noext") == editor::INSP_ASSET_OTHER);

    check("matches: anim = the gltf sources",
          editor::insp_asset_matches("a.glb", editor::INSP_ASSET_ANIM)
          && !editor::insp_asset_matches("a.mat", editor::INSP_ASSET_ANIM));
    check("matches: mesh",
          editor::insp_asset_matches("a.glb", editor::INSP_ASSET_MESH));
    check("matches: tex",
          editor::insp_asset_matches("a.png", editor::INSP_ASSET_TEX));

    // The asset list: a mixed table, per-kind filters (slot order).
    scene::clear();
    let i_glb = scene::asset_add("models/room.glb", 111);
    let i_mat = scene::asset_add("mats/brick.mat", 222);
    let i_png = scene::asset_add("tex/brick.png", 333);
    let i_gltf = scene::asset_add("models/prop.gltf", 444);
    let i_txt = scene::asset_add("notes.txt", 555);
    var m_list: u32[>..] = [];
    let nm = editor::insp_asset_list(editor::INSP_ASSET_MESH, m_list);
    check("list: mesh kind",
          nm == 2 && m_list[0] == i_glb && m_list[1] == i_gltf);
    var t_list: u32[>..] = [];
    let nt = editor::insp_asset_list(editor::INSP_ASSET_TEX, t_list);
    check("list: tex kind", nt == 1 && t_list[0] == i_png);
    var a_list: u32[>..] = [];
    let na = editor::insp_asset_list(editor::INSP_ASSET_ANIM, a_list);
    check("list: anim kind = the gltf sources", na == 2);
    var o_list: u32[>..] = [];
    editor::insp_asset_list(editor::INSP_ASSET_OTHER, o_list);
    check("list: other kind", o_list.len == 1 && o_list[0] == i_txt);

    // The combo labels (the previews/options).
    check("names: light kind",
          eq(editor::insp_light_kind_name(scene::LIGHT_DIRECTIONAL), "Directional")
          && eq(editor::insp_light_kind_name(scene::LIGHT_POINT), "Point")
          && eq(editor::insp_light_kind_name(scene::LIGHT_SPOT), "Spot"));
    check("names: shape",
          eq(editor::insp_shape_name(scene::SHAPE_BOX), "Box")
          && eq(editor::insp_shape_name(scene::SHAPE_SPHERE), "Sphere")
          && eq(editor::insp_shape_name(scene::SHAPE_CAPSULE), "Capsule"));
    check("names: motion",
          eq(editor::insp_motion_name(scene::MOTION_STATIC), "Static")
          && eq(editor::insp_motion_name(scene::MOTION_KINEMATIC), "Kinematic")
          && eq(editor::insp_motion_name(scene::MOTION_DYNAMIC), "Dynamic"));

    // The buffer slice (the InputText -> scene name handoff).
    var buf: u8[16] = [0; 16];
    editor::hier_buf_load(buf, "brick");
    check("buf_slice: NUL-terminated copy",
          eq(editor::insp_buf_slice(buf), "brick"));
    var empty_buf: u8[8] = [0; 8];
    check("buf_slice: empty", editor::insp_buf_slice(empty_buf).len == 0);

    // --- B. The multi-select state ----------------------------------------
    scene::clear();
    let e1 = scene::entity_new();
    let e2 = scene::entity_new();
    let e3 = scene::entity_new();
    var sel = editor::selection_new();
    editor::sel_select(sel, e1);
    check("sel_select: primary",
          sel.entity == e1 && editor::sel_count(sel) == 1);
    editor::sel_toggle(sel, e2);
    check("sel_toggle: add extra",
          editor::sel_contains(sel, e2) && editor::sel_count(sel) == 2);
    editor::sel_toggle(sel, e3);
    check("sel_toggle: add second", editor::sel_count(sel) == 3);
    editor::sel_toggle(sel, e2);
    check("sel_toggle: remove extra",
          !editor::sel_contains(sel, e2) && editor::sel_count(sel) == 2);
    editor::sel_toggle(sel, e1); // the primary off -> promotes e3
    check("sel_toggle: primary off promotes",
          sel.entity == e3 && editor::sel_count(sel) == 1
          && !editor::sel_contains(sel, e1));
    editor::sel_toggle(sel, e3); // the last one off -> none
    check("sel_toggle: last off",
          sel.entity == scene::ENTITY_NONE && editor::sel_count(sel) == 0);
    editor::sel_select(sel, e1);
    editor::sel_toggle(sel, e2);
    editor::sel_select(sel, e3); // a plain select clears the extras
    check("sel_select: clears extras",
          sel.entity == e3 && editor::sel_count(sel) == 1);
    editor::sel_clear(sel);
    check("sel_clear",
          sel.entity == scene::ENTITY_NONE && editor::sel_count(sel) == 0);

    // insp_primary: a stale primary falls through to the first valid
    // extra (the panel never blanks on a deleted-behind-its-back
    // selection).
    editor::sel_select(sel, e1);
    editor::sel_toggle(sel, e2);
    scene::entity_delete(e1);
    check("insp_primary: stale falls through",
          editor::insp_primary(sel) == e2);
    scene::entity_delete(e2);
    check("insp_primary: all stale = none",
          editor::insp_primary(sel) == scene::ENTITY_NONE);

    // insp_shared_mask: the intersection over the selection.
    scene::clear();
    let a = scene::entity_new();
    scene::transform_set(a, scene::Transform { .. });
    scene::name_set(a, "a");
    scene::light_set(a, scene::Light { .. });
    let b = scene::entity_new();
    scene::transform_set(b, scene::Transform { .. });
    scene::name_set(b, "b");
    var sel2 = editor::selection_new();
    editor::sel_select(sel2, a);
    check("mask: single = all",
          editor::insp_shared_mask(sel2)
          == (scene::COMP_TRANSFORM | scene::COMP_NAME | scene::COMP_LIGHT));
    editor::sel_toggle(sel2, b);
    check("mask: shared narrows (the plan's criterion)",
          editor::insp_shared_mask(sel2)
          == (scene::COMP_TRANSFORM | scene::COMP_NAME));
    scene::entity_delete(b); // a stale extra: skipped, not intersected
    check("mask: stale extra skipped",
          editor::insp_shared_mask(sel2)
          == (scene::COMP_TRANSFORM | scene::COMP_NAME | scene::COMP_LIGHT));
    editor::sel_clear(sel2);
    check("mask: none = 0", editor::insp_shared_mask(sel2) == 0);

    // --- C. The write-backs (the widget change path) ----------------------
    scene::clear();
    let te = scene::entity_new();
    scene::transform_set(te, scene::Transform { .. });
    var t = scene::Transform { .. };
    t.pos = vec3<f64> { 1.0, 2.0, 3.0 };
    t.scale = vec3<f64> { 2.0, 2.0, 2.0 };
    check("transform: write rc", editor::insp_apply_transform(te, t) == 0);
    let gt, gok = scene::transform_get(te);
    check("transform: round-trip (the plan's criterion)",
          gok && near3(gt.pos, vec3<f64> { 1.0, 2.0, 3.0 })
          && near3(gt.scale, vec3<f64> { 2.0, 2.0, 2.0 }));
    // The clamp at bounds: degenerate scale.
    t.scale = vec3<f64> { -5.0, 0.0, 1.0 };
    editor::insp_apply_transform(te, t);
    let gt2, _ = scene::transform_get(te);
    check("transform: scale clamped at the floor (the plan's criterion)",
          near3(gt2.scale, vec3<f64> { editor::INSP_SCALE_MIN,
                                       editor::INSP_SCALE_MIN, 1.0 }));

    // A raw Z=-1, W=1 used to stretch the mesh despite unchanged scale.
    t.scale = vec3<f64> { 2.0, 3.0, 4.0 };
    t.rot = quat<f64> { 0.0, 0.0, -1.0, 1.0 };
    editor::insp_apply_transform(te, t);
    let fixed, fixed_ok = scene::transform_get(te);
    check("rotation: recover unit rotation", fixed_ok &&
          near3(editor::insp_rotation_degrees(fixed.rot), vec3<f64> { 0.0, 0.0, -90.0 }));
    check("rotation: preserve basis length and scale",
          near3(mat3_cast(fixed.rot)[0], vec3<f64> { 0.0, -1.0, 0.0 }) &&
          near3(fixed.scale, t.scale));
    let fine = editor::insp_rotation(0.0, 0.0, 0.1);
    check("rotation: fractional degrees",
          near3(editor::insp_rotation_degrees(fine), vec3<f64> { 0.0, 0.0, 0.1 }));

    // Light: the clamps + the valid fields pass through.
    let le = scene::entity_new();
    var lt = scene::Light { .. };
    lt.kind = scene::LIGHT_SPOT;
    lt.color = vec3<f64> { 1.0, 0.5, 0.25 };
    lt.intensity = -3.0;
    lt.range = -1.0;
    lt.inner_deg = 100.0;
    lt.outer_deg = -20.0;
    check("light: write rc", editor::insp_apply_light(le, lt) == 0);
    let glt, lok = scene::light_get(le);
    check("light: clamped at bounds (the plan's criterion)",
          lok && near(glt.intensity, 0.0)
          && near(glt.range, editor::INSP_SCALE_MIN)
          && near(glt.inner_deg, 90.0) && near(glt.outer_deg, 90.0));
    check("light: valid fields pass",
          glt.kind == scene::LIGHT_SPOT
          && near(glt.color.x, 1.0) && near(glt.color.y, 0.5)
          && near(glt.color.z, 0.25));
    // The spot cone orders: an outer below the inner is lifted to it
    // (light_set's inner <= outer).
    lt.inner_deg = 30.0;
    lt.outer_deg = 10.0;
    editor::insp_apply_light(le, lt);
    let glt2, _ = scene::light_get(le);
    check("light: cone orders (outer >= inner)",
          near(glt2.inner_deg, 30.0) && near(glt2.outer_deg, 30.0));

    // RigidBody: the round-trip + the sentinel pass-through (the < 0
    // sentinels survive a sibling field's edit).
    let re = scene::entity_new();
    var rb = scene::RigidBody { .. };
    rb.shape = scene::SHAPE_SPHERE;
    rb.dims = vec3<f64> { 0.5, 0.0, 0.0 };
    rb.mass = -1.0; // the shape-derived sentinel
    check("rbody: write rc", editor::insp_apply_rigid_body(re, rb) == 0);
    let grb, rok = scene::rigid_body_get(re);
    check("rbody: sentinel mass passes through",
          rok && grb.shape == scene::SHAPE_SPHERE
          && near(grb.dims.x, 0.5) && near(grb.mass, -1.0));

    // MeshRenderer: the picker flow — the plan's criterion ("asset
    // picker selection updates handle"): the picker's list -> the
    // user's choice -> the section's write-back (the combo click sets
    // the result to the picked index; this is the same path).
    scene::clear();
    let i_m1 = scene::asset_add("models/a.glb", 1);
    let i_m2 = scene::asset_add("models/b.glb", 2);
    let i_mat = scene::asset_add("mats/x.mat", 3);
    scene::asset_add("tex/y.png", 4);
    let me = scene::entity_new();
    var mr = scene::MeshRenderer { .. };
    check("mesh: write rc", editor::insp_apply_mesh_renderer(me, mr) == 0);
    var picks: u32[>..] = [];
    editor::insp_asset_list(editor::INSP_ASSET_MESH, picks);
    check("picker: mesh list", picks.len == 2);
    mr.mesh = picks[1]; // the user picked the second mesh
    mr.material = i_mat;
    check("picker: selection updates handle (the plan's criterion)",
          editor::insp_apply_mesh_renderer(me, mr) == 0);
    let gmr, mok = scene::mesh_renderer_get(me);
    check("mesh: handle stored",
          mok && gmr.mesh == i_m2 && gmr.material == i_mat
          && i_m2 != i_m1);
    // Out-of-range index: the setter's guard (the picker only offers
    // live indices — belt-and-suspenders).
    mr.mesh = 99;
    check("mesh: bad index rejected",
          editor::insp_apply_mesh_renderer(me, mr) == scene::ERR_NO_ASSET);

    // --- D. The mods feed (the panels' Ctrl+Click) -------------------------
    let c2 = imgui::context_create();
    check("mods ctx", c2.ctx != 0);
    var aw2: i32 = 0;
    var ah2: i32 = 0;
    check("mods font atlas",
          imgui::font_atlas_fetch(c2, aw2, ah2) == imgui::ERR_OK);
    check("mods frame start",
          imgui::frame_start(c2, 1280, 720, 1.0 / 60.0) == imgui::ERR_OK);
    check("mods: ctrl off initially", imgui::key_ctrl(c2) == 0);
    imgui::feed_event(c2,
        engine::Event.MouseButton { button: 0, action: 1, mods: 2 });
    check("feed: ctrl from the mods snapshot", imgui::key_ctrl(c2) == 1);
    imgui::feed_event(c2,
        engine::Event.MouseButton { button: 0, action: 0, mods: 0 });
    check("feed: mods cleared", imgui::key_ctrl(c2) == 0);
    check("mods frame render", imgui::frame_render(c2) == imgui::ERR_OK);
    imgui::context_destroy(c2);

    // --- E. Frame-driven: the panel submits over real selections -----------
    scene::clear();
    let i_glb = scene::asset_add("models/room.glb", 1);
    let i_mat = scene::asset_add("mats/brick.mat", 2);
    scene::asset_add("tex/sky.png", 3);
    let fe = scene::entity_new();
    var tf = scene::Transform { .. };
    tf.pos = vec3<f64> { 1.0, 2.0, 3.0 };
    scene::transform_set(fe, tf);
    scene::name_set(fe, "full_ent");
    var mr2 = scene::MeshRenderer { .. };
    mr2.mesh = i_glb;
    mr2.material = i_mat;
    mr2.flags = 3;
    scene::mesh_renderer_set(fe, mr2);
    var lt2 = scene::Light { .. };
    lt2.kind = scene::LIGHT_POINT;
    lt2.intensity = 5.0;
    scene::light_set(fe, lt2);
    var rb2 = scene::RigidBody { .. };
    rb2.shape = scene::SHAPE_BOX;
    scene::rigid_body_set(fe, rb2);

    let c = imgui::context_create();
    check("imgui context", c.ctx != 0);
    var aw: i32 = 0;
    var ah: i32 = 0;
    check("font atlas bake",
          imgui::font_atlas_fetch(c, aw, ah) == imgui::ERR_OK);
    var s = editor::shell_new();
    check("shell init", editor::shell_init(s, c, "") == imgui::ERR_OK);
    var sel3 = editor::selection_new();
    editor::sel_select(sel3, fe);
    var noevs: engine::Event[>..] = [];
    // Frame 1: every section open (DEFAULT_OPEN) — the widgets submit.
    check("frame 1 (full selection)",
          editor::shell_frame(s, sel3, c, 1280, 720,
                1.0 / 60.0, noevs) == imgui::ERR_OK);
    // Idle widgets never write: the scene is untouched.
    let gt3, _ = scene::transform_get(fe);
    check("frame 1: scene untouched",
          near3(gt3.pos, vec3<f64> { 1.0, 2.0, 3.0 }));
    // Frame 2: multi-select — the second entity shares Transform+Name
    // only; the shared sections narrow (no assert = the walk is sound).
    let fe2 = scene::entity_new();
    scene::transform_set(fe2, scene::Transform { .. });
    scene::name_set(fe2, "second");
    editor::sel_toggle(sel3, fe2);
    check("frame 2 (multi-select)",
          editor::shell_frame(s, sel3, c, 1280, 720,
                1.0 / 60.0, noevs) == imgui::ERR_OK);
    // Frame 3: empty selection — the no-selection path + Environment.
    editor::sel_clear(sel3);
    check("frame 3 (no selection)",
          editor::shell_frame(s, sel3, c, 1280, 720,
                1.0 / 60.0, noevs) == imgui::ERR_OK);
    imgui::context_destroy(c);

    scene::clear();
    print("inspector ok");
}
