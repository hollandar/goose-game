// M1-T3 unit: glTF import (R-ASSET-1). Pure CPU — boxy.glb embedded
// (embed_file, no cwd dependency) through load_mem: full ground-truth
// walk of the flattened descriptors (tools/gen_gltf_fixtures.py
// documents every value), plus graceful failures. The .gltf
// external-buffer path needs a real directory — ctest's test_gltf
// covers it (both containers + the 10-file corrupt fuzz gate).
import engine from "../../..";
import engine.assets;
import std;

// (embed_file paths are relative to this file's directory.)
const BOXY: const u8[:] = embed_file("../../../test/fixtures/gltf/boxy.glb");

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

fn eq(a: u8[:], b: const u8[:]) -> bool {
    if a.len != b.len { return false; }
    for i in 0..a.len {
        if a[i] != b[i] { return false; }
    }
    return true;
}

// f32 compare with slack (the fixture's quaternion uses a rounded
// sin(60deg); everything else is exact in binary).
fn near(a: f32, b: f32) -> bool {
    let d = a - b;
    if d < 0.0 { return -d < 1e-6; }
    return d < 1e-6;
}

fn main() {
    var doc = assets::gltf_load_mem(BOXY);
    check("load", doc.handle != 0);

    // --- counts ---------------------------------------------------------------
    check("counts", assets::gltf_mesh_count(doc) == 2
        && assets::gltf_prim_count(doc, 0) == 1
        && assets::gltf_prim_count(doc, 1) == 1
        && assets::gltf_material_count(doc) == 2
        && assets::gltf_node_count(doc) == 3
        && assets::gltf_scene_count(doc) == 1
        && assets::gltf_skin_count(doc) == 1
        && assets::gltf_anim_count(doc) == 1
        && assets::gltf_image_count(doc) == 1);

    // --- names ------------------------------------------------------------------
    check("mesh names", eq(assets::gltf_mesh_name(doc, 0), "TriMesh")
        && eq(assets::gltf_mesh_name(doc, 1), "QuadMesh"));
    check("node names", eq(assets::gltf_node_name(doc, 0), "Root")
        && eq(assets::gltf_node_name(doc, 1), "TriNode")
        && eq(assets::gltf_node_name(doc, 2), "QuadNode"));
    check("material names", eq(assets::gltf_material_name(doc, 0), "Red")
        && eq(assets::gltf_material_name(doc, 1), "BlueTex"));
    check("skin/anim names", eq(assets::gltf_skin_name(doc, 0), "Skin")
        && eq(assets::gltf_anim_name(doc, 0), "Anim"));
    // Embedded image (bufferView, no URI): empty, not an error.
    check("embedded image has no uri", assets::gltf_image_uri(doc, 0).len == 0);

    // --- node tree ----------------------------------------------------------------
    check("node tree", assets::gltf_node_parent(doc, 0) == -1
        && assets::gltf_node_parent(doc, 1) == 0
        && assets::gltf_node_parent(doc, 2) == 0
        && assets::gltf_node_child_count(doc, 0) == 2
        && assets::gltf_node_child(doc, 0, 0) == 1
        && assets::gltf_node_child(doc, 0, 1) == 2
        && assets::gltf_node_child_count(doc, 1) == 0
        && assets::gltf_node_mesh(doc, 0) == -1
        && assets::gltf_node_mesh(doc, 1) == 0
        && assets::gltf_node_mesh(doc, 2) == 1
        && assets::gltf_node_skin(doc, 2) == 0
        && assets::gltf_node_skin(doc, 1) == -1
        && assets::gltf_scene_root_count(doc, 0) == 1
        && assets::gltf_scene_root(doc, 0, 0) == 0);

    // Transforms: Root T(1,2,3), QuadNode S(2,2,2) — column-major.
    var rt = assets::gltf_node_transform(doc, 0);
    check("root transform", rt.len == 16
        && rt[0] == 1.0 && rt[5] == 1.0 && rt[10] == 1.0 && rt[15] == 1.0
        && rt[12] == 1.0 && rt[13] == 2.0 && rt[14] == 3.0
        && rt[1] == 0.0 && rt[4] == 0.0);
    var qt = assets::gltf_node_transform(doc, 2);
    check("quad transform", qt.len == 16
        && qt[0] == 2.0 && qt[5] == 2.0 && qt[10] == 2.0 && qt[15] == 1.0
        && qt[12] == 0.0 && qt[13] == 0.0 && qt[14] == 0.0);

    // --- TriMesh primitive -----------------------------------------------------------
    check("tri shape", assets::gltf_prim_vert_count(doc, 0, 0) == 3
        && assets::gltf_prim_index_count(doc, 0, 0) == 3
        && assets::gltf_prim_material(doc, 0, 0) == 0
        && assets::gltf_prim_attr_count(doc, 0, 0) == 3
        && assets::gltf_prim_attr_semantic(doc, 0, 0, 0) == assets::ATTR_POSITION
        && assets::gltf_prim_attr_semantic(doc, 0, 0, 1) == assets::ATTR_NORMAL
        && assets::gltf_prim_attr_semantic(doc, 0, 0, 2) == 3   // TEXCOORD_0
        && assets::gltf_prim_attr_components(doc, 0, 0, 0) == 3
        && assets::gltf_prim_attr_components(doc, 0, 0, 2) == 2);
    var tpos = assets::gltf_prim_attr_data(doc, 0, 0, 0);
    check("tri positions", tpos.len == 9
        && tpos[0] == 0.0 && tpos[1] == 0.0 && tpos[2] == 0.0
        && tpos[3] == 1.0 && tpos[4] == 0.0 && tpos[5] == 0.0
        && tpos[6] == 0.0 && tpos[7] == 1.0 && tpos[8] == 0.0);
    var tnrm = assets::gltf_prim_attr_data(doc, 0, 0, 1);
    check("tri normals", tnrm.len == 9
        && tnrm[2] == 1.0 && tnrm[5] == 1.0 && tnrm[8] == 1.0
        && tnrm[0] == 0.0 && tnrm[1] == 0.0);
    var tuv = assets::gltf_prim_attr_data(doc, 0, 0, 2);
    check("tri uvs", tuv.len == 6
        && tuv[0] == 0.0 && tuv[1] == 0.0
        && tuv[2] == 1.0 && tuv[3] == 0.0
        && tuv[4] == 0.0 && tuv[5] == 1.0);
    var tidx = assets::gltf_prim_indices(doc, 0, 0);
    check("tri indices", tidx.len == 3
        && tidx[0] == 0 && tidx[1] == 1 && tidx[2] == 2);

    // --- QuadMesh primitive -------------------------------------------------------------
    check("quad shape", assets::gltf_prim_vert_count(doc, 1, 0) == 4
        && assets::gltf_prim_index_count(doc, 1, 0) == 6
        && assets::gltf_prim_material(doc, 1, 0) == 1
        && assets::gltf_prim_attr_count(doc, 1, 0) == 2
        && assets::gltf_prim_attr_semantic(doc, 1, 0, 0) == assets::ATTR_POSITION
        && assets::gltf_prim_attr_semantic(doc, 1, 0, 1) == 3);
    var qpos = assets::gltf_prim_attr_data(doc, 1, 0, 0);
    check("quad positions", qpos.len == 12
        && qpos[9] == 0.0 && qpos[10] == 1.0 && qpos[11] == 0.0);
    var qidx = assets::gltf_prim_indices(doc, 1, 0);
    check("quad indices (two tris)", qidx.len == 6
        && qidx[0] == 0 && qidx[1] == 1 && qidx[2] == 2
        && qidx[3] == 2 && qidx[4] == 3 && qidx[5] == 0);

    // --- materials ------------------------------------------------------------------------
    var red = assets::gltf_material_pbr(doc, 0);
    check("red pbr", red.len == 9
        && red[0] == 1.0 && red[1] == 0.0 && red[2] == 0.0 && red[3] == 1.0
        && red[4] == 0.0 && near(red[5], 0.5)
        && red[6] == 0.0 && red[7] == 0.0 && red[8] == 0.0);
    var blue = assets::gltf_material_pbr(doc, 1);
    check("bluetex pbr", blue.len == 9
        && blue[0] == 1.0 && blue[1] == 1.0 && blue[2] == 1.0 && blue[3] == 1.0
        && blue[4] == 0.0 && near(blue[5], 1.0));
    check("tex slots", assets::gltf_material_tex_count(doc, 0) == 0
        && assets::gltf_material_tex_count(doc, 1) == 1);
    // BlueTex: baseColor slot -> image 0 packs to (0 << 32) | 0 = 0.
    check("tex slot pack", assets::gltf_material_tex(doc, 1, 0) == 0);

    // --- skin --------------------------------------------------------------------------------
    check("skin joints", assets::gltf_skin_joint_count(doc, 0) == 2
        && assets::gltf_skin_joint(doc, 0, 0) == 1
        && assets::gltf_skin_joint(doc, 0, 1) == 2
        && assets::gltf_skin_joint(doc, 0, 9) == -1);
    var ibm = assets::gltf_skin_ibm(doc, 0, 0);
    check("skin ibm identity", ibm.len == 16
        && ibm[0] == 1.0 && ibm[5] == 1.0 && ibm[10] == 1.0 && ibm[15] == 1.0
        && ibm[1] == 0.0 && ibm[4] == 0.0 && ibm[12] == 0.0);
    check("skin ibm out of range empty", assets::gltf_skin_ibm(doc, 0, 9).len == 0);

    // --- animation -------------------------------------------------------------------------------
    check("anim channels", assets::gltf_anim_chan_count(doc, 0) == 2
        && assets::gltf_anim_chan_node(doc, 0, 0) == 1
        && assets::gltf_anim_chan_path(doc, 0, 0) == assets::PATH_TRANSLATION
        && assets::gltf_anim_chan_interp(doc, 0, 0) == assets::INTERP_LINEAR
        && assets::gltf_anim_keys(doc, 0, 0) == 3
        && assets::gltf_anim_chan_node(doc, 0, 1) == 2
        && assets::gltf_anim_chan_path(doc, 0, 1) == assets::PATH_ROTATION
        && assets::gltf_anim_chan_interp(doc, 0, 1) == assets::INTERP_LINEAR
        && assets::gltf_anim_keys(doc, 0, 1) == 2);
    var times = assets::gltf_anim_times(doc, 0, 0);
    check("anim times", times.len == 3
        && times[0] == 0.0 && times[1] == 1.0 && times[2] == 2.0);
    var vals = assets::gltf_anim_values(doc, 0, 0);
    check("anim translation values", vals.len == 9
        && vals[0] == 0.0 && vals[1] == 0.0 && vals[2] == 0.0
        && vals[3] == 1.0 && vals[4] == 0.0 && vals[5] == 0.0
        && vals[6] == 2.0 && vals[7] == 0.0 && vals[8] == 0.0);
    var rvals = assets::gltf_anim_values(doc, 0, 1);
    check("anim rotation values", rvals.len == 8
        && rvals[0] == 0.0 && rvals[1] == 0.0 && rvals[2] == 0.0
        && near(rvals[3], 1.0)
        && near(rvals[5], 0.8660254)   // sin(60deg), rounded in the fixture
        && rvals[6] == 0.0 && near(rvals[7], 0.5));

    // --- graceful failures --------------------------------------------------------------------
    var bad = assets::gltf_load_mem("not a glb");
    check("bad mem fails", bad.handle == 0 && assets::last_error().len > 0);
    var missing = assets::gltf_load("no/such/file.glb");
    check("missing file fails", missing.handle == 0
        && assets::last_error().len > 0);
    var null_doc = assets::GltfDoc { 0 };
    check("failed doc reads zero", assets::gltf_mesh_count(null_doc) == 0
        && assets::gltf_node_count(null_doc) == 0
        && assets::gltf_mesh_name(null_doc, 0).len == 0
        && assets::gltf_prim_indices(null_doc, 0, 0).len == 0
        && assets::gltf_node_transform(null_doc, 0).len == 0
        && assets::gltf_anim_values(null_doc, 0, 0).len == 0);

    assets::gltf_destroy(doc);
    assets::gltf_destroy(doc); // double-destroy: safe no-op

    print("gltf ok");
}
