// M6-T5 unit: the hierarchy panel (R-EDIT-3) — the plan's automated
// criteria ("panel API calls mutate the scene correctly: create ->
// tree contains, reparent -> parent changed") plus the pieces around
// them: the filter match + the unique row labels, the world-
// preserving reparent (M5-T1's keep_world) and its guards, the
// delete-unlinks-from-parent regression (entity_delete used to leave
// the dead handle in its parent's child list — ghost rows), the
// Editor component the visibility/lock toggles wire to (defaults,
// add-on-first-write, serialization), and a frame-driven section
// that submits the real panel over a populated scene (the tree
// walk's open -> tree_pop pairing, the selection/hidden tints, the
// flat filter rows, the toolbar — an unbalanced TreePush/Pop is an
// ImGui assert, so CI must run it).
//
// Pure Goose + CPU-only ImGui (no window, no Vulkan — 50_editor's
// pattern for the frame section). Deterministic stdout vs
// expected.txt.
import engine from "../../..";
import engine.editor;
import engine.scene;
import engine.imgui;
import vec;

fn near(a: f64, b: f64) -> bool {
    let d = a - b;
    if d < 0.0 { return -d < 1e-12; }
    return d < 1e-12;
}

fn near3(a: vec3<f64>, b: vec3<f64>) -> bool {
    return near(a.x, b.x) && near(a.y, b.y) && near(a.z, b.z);
}

// The world matrix's translation column (the mat layout: column 3).
fn xyz(m: vec4<f64>) -> vec3<f64> {
    return vec3<f64> { m.x, m.y, m.z };
}

fn eq_bytes(a: const u8[:], b: const u8[:]) -> bool {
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
    // --- A. The filter match + the row labels ----------------------------
    check("match: empty filter hits all",
          editor::hier_match("anything", ""));
    check("match: case-insensitive substring",
          editor::hier_match("Crate_01", "rat"));
    check("match: case folded both ways",
          editor::hier_match("crate", "RAT"));
    check("match: miss", !editor::hier_match("Crate_01", "orb"));
    check("match: filter longer than name",
          !editor::hier_match("ab", "abc"));
    check("match: interior window", editor::hier_match("abcabc", "cab"));

    scene::clear();
    let e1 = scene::entity_new();
    scene::name_set(e1, "crate");
    check("label: named entity", eq_bytes(editor::hier_label(e1), "crate"));
    let e2 = scene::entity_new(); // unnamed — "Entity" + the slot rank
    check("label: unnamed falls back", eq_bytes(editor::hier_label(e2), "Entity1"));
    let e3 = scene::entity_new();
    check("labels stay unique", eq_bytes(editor::hier_label(e3), "Entity2"));

    // --- B. create/delete/rename + the collect order ---------------------
    scene::clear();
    let root = editor::hier_create();
    check("create: valid handle",
          root != scene::ENTITY_NONE && scene::entity_valid(root));
    let rn, rok = scene::name_get(root);
    check("create: named Entity + Transform",
          rok && eq_bytes(rn, "Entity")
          && scene::has_component(root, scene::COMP_TRANSFORM));
    var rows: u32[>..] = [];
    let n = editor::hier_collect("", rows);
    check("create: tree contains (the plan's criterion)",
          n == 1 && rows[0] == root);

    // A child + a grandchild under it.
    let kid = editor::hier_create();
    editor::hier_rename(kid, "kid");
    var tk = scene::Transform { .. };
    tk.parent = root;
    scene::transform_set(kid, tk);
    let grand = editor::hier_create();
    editor::hier_rename(grand, "grandchild");
    var tg = scene::Transform { .. };
    tg.parent = kid;
    scene::transform_set(grand, tg);
    var rows2: u32[>..] = [];
    let n2 = editor::hier_collect("", rows2);
    check("collect: DFS pre-order (root, kid, grandchild)",
          n2 == 3 && rows2[0] == root && rows2[1] == kid
          && rows2[2] == grand);

    check("rename: rc", editor::hier_rename(root, "renamed_root") == 0);
    let nm, ok = scene::name_get(root);
    check("rename: name_get", ok && eq_bytes(nm, "renamed_root"));

    // The filter: flat matches on the label.
    var rows3: u32[>..] = [];
    let nf = editor::hier_collect("kid", rows3);
    check("filter: flat match", nf == 1 && rows3[0] == kid);
    var rows4: u32[>..] = [];
    let nf2 = editor::hier_collect("ROOT", rows4);
    check("filter: case-insensitive", nf2 == 1 && rows4[0] == root);
    var rows5: u32[>..] = [];
    let nf3 = editor::hier_collect("zzz", rows5);
    check("filter: no match", nf3 == 0);

    // Delete takes the entity (and its subtree links) out of the tree.
    check("delete: rc", editor::hier_delete(grand));
    check("delete: gone", !scene::entity_valid(grand));
    var rows6: u32[>..] = [];
    let n3 = editor::hier_collect("", rows6);
    check("delete: tree excludes", n3 == 2 && rows6[0] == root
          && rows6[1] == kid);

    // --- C. reparent: world-preserving + the guards ----------------------
    scene::clear();
    let a = scene::entity_new();
    var ta = scene::Transform { .. };
    ta.pos = vec3<f64> { 10.0, 0.0, 0.0 };
    scene::transform_set(a, ta);
    let b = scene::entity_new();
    var tb = scene::Transform { .. };
    tb.pos = vec3<f64> { 0.0, 5.0, 0.0 };
    tb.parent = a;
    scene::transform_set(b, tb);
    let c = scene::entity_new();
    var tc = scene::Transform { .. };
    tc.pos = vec3<f64> { 0.0, 0.0, 20.0 };
    scene::transform_set(c, tc);
    // B's world before the drop: a's (10,0,0) + B's local (0,5,0).
    let wb, wok = scene::world_transform_get(b);
    check("drop: pre world", wok
          && near3(xyz(wb.matrix[3]), vec3<f64> { 10.0, 5.0, 0.0 }));
    check("drop: reparent rc (the plan's criterion)",
          editor::hier_drop(b, c) == 0);
    let pb, pok = scene::transform_get(b);
    check("drop: parent changed", pok && pb.parent == c);
    let wb2, wok2 = scene::world_transform_get(b);
    check("drop: world preserved (keep_world)", wok2
          && near3(xyz(wb2.matrix[3]), vec3<f64> { 10.0, 5.0, 0.0 }));
    // The guards.
    check("drop: onto itself rejected",
          editor::hier_drop(b, b) == scene::ERR_BAD_ARG);
    check("drop: missing handle rejected",
          editor::hier_drop(b, scene::ENTITY_NONE) == scene::ERR_NO_ENTITY);
    check("drop: cycle rejected", editor::hier_drop(c, b) != 0);

    // Delete unlinks from the parent's child list (the ghost-row
    // regression: entity_delete used to leave the dead handle behind).
    check("delete: child listed", scene::child_count(c) == 1
          && scene::child_at(c, 0) == b);
    editor::hier_delete(b);
    check("delete: gone after drop", !scene::entity_valid(b));
    check("delete: unlinked from parent", scene::child_count(c) == 0);

    // --- D. The Editor component (the toggles' wiring) -------------------
    scene::clear();
    let e = scene::entity_new();
    check("editor: defaults without the component",
          scene::editor_visible(e) && !scene::editor_locked(e)
          && !scene::has_component(e, scene::COMP_EDITOR));
    check("editor: set_visible adds the component",
          scene::editor_set_visible(e, false) == 0
          && scene::has_component(e, scene::COMP_EDITOR)
          && !scene::editor_visible(e));
    check("editor: set_locked keeps visible",
          scene::editor_set_locked(e, true) == 0
          && !scene::editor_visible(e) && scene::editor_locked(e));
    let ed, edok = scene::editor_get(e);
    check("editor: get round-trip", edok && !ed.visible && ed.locked);
    check("editor: remove reverts to defaults",
          scene::editor_remove(e) == 0 && scene::editor_visible(e)
          && !scene::editor_locked(e)
          && !scene::has_component(e, scene::COMP_EDITOR));
    check("editor: stale handles permissive",
          scene::editor_visible(scene::ENTITY_NONE)
          && !scene::editor_locked(scene::ENTITY_NONE));

    // Serialization: the COMP_EDITOR bit rides the record (two 0/1
    // bytes after the Name payload) and round-trips.
    scene::clear();
    let s1 = scene::entity_new();
    var ts = scene::Transform { .. };
    ts.pos = vec3<f64> { 1.0, 2.0, 3.0 };
    scene::transform_set(s1, ts);
    scene::name_set(s1, "ser");
    scene::editor_set_visible(s1, false);
    scene::editor_set_locked(s1, true);
    let bytes = scene::save();
    check("ser: save produced bytes", bytes.len > 0);
    scene::clear();
    check("ser: load ok", scene::load(bytes) == 0);
    let s2 = scene::find_by_name("ser");
    check("ser: entity restored", s2 != scene::ENTITY_NONE);
    check("ser: mask carries the bit",
          scene::has_component(s2, scene::COMP_EDITOR));
    check("ser: fields restored",
          !scene::editor_visible(s2) && scene::editor_locked(s2));
    let bytes2 = scene::save();
    check("ser: round-trip stable", eq_bytes(bytes, bytes2));

    // --- E. Frame-driven: the panel submits over a populated scene -------
    scene::clear();
    let r = editor::hier_create();
    editor::hier_rename(r, "parent_ent");
    let k2 = editor::hier_create();
    editor::hier_rename(k2, "child_ent");
    var tk2 = scene::Transform { .. };
    tk2.parent = r;
    scene::transform_set(k2, tk2);
    let hid = editor::hier_create();
    editor::hier_rename(hid, "hidden_ent");
    scene::editor_set_visible(hid, false);

    let c2 = imgui::context_create();
    check("imgui context", c2.ctx != 0);
    var aw: i32 = 0;
    var ah: i32 = 0;
    check("font atlas bake", imgui::font_atlas_fetch(c2, aw, ah) == imgui::ERR_OK);
    var s3 = editor::shell_new();
    check("shell init", editor::shell_init(s3, c2, "") == imgui::ERR_OK);
    var sel = editor::selection_new();
    sel.entity = k2; // the selection tint + the rename-field sync
    var noevs: engine::Event[>..] = [];
    // Frame 1: the tree — parents DefaultOpen, so the open ->
    // tree_pop pairing runs; the hidden row dims; the selected row
    // tints; the rename field loads the selection's name.
    check("frame 1 (tree)", editor::shell_frame(s3, sel, c2, 1280, 720,
          1.0 / 60.0, noevs) == imgui::ERR_OK);
    // Frame 2: the filter — the flat search rows (leaf, no id scope).
    editor::hier_buf_load(s3.hier_filter, "child");
    check("frame 2 (filter)", editor::shell_frame(s3, sel, c2, 1280, 720,
          1.0 / 60.0, noevs) == imgui::ERR_OK);
    // Frame 3: the filter cleared — the tree path again.
    editor::hier_buf_load(s3.hier_filter, "");
    check("frame 3 (tree again)", editor::shell_frame(s3, sel, c2, 1280,
          720, 1.0 / 60.0, noevs) == imgui::ERR_OK);
    imgui::context_destroy(c2);

    scene::clear();
    print("hierarchy ok");
}
