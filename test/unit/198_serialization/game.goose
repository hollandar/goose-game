// M5-T3 unit: scene serialization v1 — the PLAN criteria plus R-ENT-4/6:
//   A. v4 round-trip + golden hash: a scene with every component
//      (Transform hierarchy, MeshRenderer + assets, Light, RigidBody,
//      Name) + Environment saves; the image hashes to a pinned golden
//      (the format pin — an accidental byte change moves it); clear +
//      load restores field-for-field (names included); the second save
//      is byte-identical (round-trip stability — runtime state is
//      recomputed, never stored).
//   B. prefab instantiate (R-ENT-6): a saved fragment goes INTO a live
//      scene (the decoy + its assets survive); fresh handles, the
//      hierarchy remaps, asset references remap through asset_add
//      (dedup by path — a shared path stays one entry); the root takes
//      the placement + name overrides; a second instantiation differs
//      ONLY in the overridden fields.
//   C. fuzz + typed diagnostics: every truncation prefix of a valid
//      image -> typed error, scene left empty; bad magic / wrong
//      version / trailing byte -> the typed codes; the same corrupt
//      images through prefab_instantiate -> typed codes with the live
//      scene untouched.
//   D. prefab error paths: empty fragment / root without Transform ->
//      ERR_BAD_ARG; the live scene intact.
//
// Pure Goose, no window, no Vulkan — environment-independent like
// 110_scene / 195_scene_polish. Deterministic stdout vs. expected.txt.
import engine from "../../..";
import engine.scene;
import std;
import vec;
import quat;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

// FNV-1a 32-bit over the image (i64 arithmetic masked to 32 bits — the
// engine's own asset hashes are FNV-1a too; the golden pins the format:
// any accidental byte change moves it).
fn fnv1a32(data: u8[:]) -> i64 {
    var h: i64 = 2166136261; // the FNV offset basis
    var i: i64 = 0;
    while i < data.len {
        h = h ^ data[i];
        h = h * 16777619;
        h = h & 4294967295;
        i += 1;
    }
    return h;
}

// A mutable copy of a saved image (the error-path checks patch bytes).
fn copy_of(data: const u8[:]) -> u8[>..] {
    var out: u8[>..] = [];
    for i in 0..data.len { out.push(data[i]); }
    return out;
}

fn identity_q() -> quat<f64> { quat<f64> { 0.0, 0.0, 0.0, 1.0 } }

// The pinned golden for suite A's fixture scene. Recompute DELIBERATELY
// if the format changes on purpose (bump SCENE_VERSION, add a payload);
// an accidental change must fail here.
const GOLDEN_A: i64 = 113679347;

// --- suite A: v4 round-trip + golden hash ------------------------------------------

fn suite_a() {
    scene::clear();
    let i_mesh = scene::asset_add("models/fixture.glb", 0xA11CE);
    let i_mat  = scene::asset_add("materials/fixture.mat", 0xB0B);
    let i_tex  = scene::asset_add("textures/fixture.png", 0xC001);
    check("A assets 1-based", i_mesh == 1 && i_mat == 2 && i_tex == 3);

    // root: Transform + MeshRenderer + RigidBody + Name
    let root = scene::entity_new();
    scene::name_set(root, "fixture_root");
    var tr = scene::Transform { .. };
    tr.pos = vec3<f64> { 1.5, -2.25, 3.75 };
    tr.scale = vec3<f64> { 2.0, 1.0, 0.5 };
    scene::transform_set(root, tr);
    var mr = scene::MeshRenderer { .. };
    mr.mesh = i_mesh;
    mr.material = i_mat;
    mr.flags = 1;
    scene::mesh_renderer_set(root, mr);
    var rb = scene::RigidBody { .. };
    rb.shape = scene::SHAPE_BOX;
    rb.dims = vec3<f64> { 0.5, 1.0, 0.25 };
    rb.motion = scene::MOTION_DYNAMIC;
    rb.mass = 2.5;
    rb.friction = 0.5;
    rb.restitution = 0.25;
    rb.layer = 1;
    scene::rigid_body_set(root, rb);

    // child: Transform (parented) + Light + Name
    let child = scene::entity_new();
    scene::name_set(child, "fixture_light");
    var ct = scene::Transform { .. };
    ct.pos = vec3<f64> { 0.25, 1.5, -0.5 };
    ct.parent = root;
    scene::transform_set(child, ct);
    var lt = scene::Light { .. };
    lt.kind = scene::LIGHT_POINT;
    lt.color = vec3<f64> { 1.0, 0.5, 0.25 };
    lt.intensity = 10.0;
    lt.range = 5.0;
    lt.inner_deg = 30.0;
    lt.outer_deg = 45.0;
    lt.shadows = true;
    scene::light_set(child, lt);

    // bare entity (no components — the hole case)
    let bare = scene::entity_new();

    // Environment.
    var env = scene::Environment { .. };
    env.tex = i_tex;
    env.yaw = 0.5;
    env.pitch = -0.25;
    env.roll = 0.125;
    env.intensity = 1.5;
    env.cubemap = true;
    check("A env set", scene::environment_set(env) == 0);

    let bytes = scene::save();
    check("A golden hash pins the format", fnv1a32(bytes) == GOLDEN_A);
    scene::clear();
    check("A load ok", scene::load(bytes) == 0);
    check("A entity count", scene::entity_count() == 3);
    check("A handles restored (slots ride as-is)",
          scene::entity_at(0) == root && scene::entity_at(1) == child
          && scene::entity_at(2) == bare);
    // root: transform + mesh + rigid body + name
    let tr2, ok1 = scene::transform_get(root);
    check("A root transform", ok1
          && tr2.pos.x == 1.5 && tr2.pos.y == -2.25 && tr2.pos.z == 3.75
          && tr2.scale.x == 2.0 && tr2.scale.y == 1.0 && tr2.scale.z == 0.5
          && tr2.rot.x == 0.0 && tr2.rot.y == 0.0 && tr2.rot.z == 0.0 && tr2.rot.w == 1.0
          && tr2.parent == scene::ENTITY_NONE);
    let mr2, ok2 = scene::mesh_renderer_get(root);
    check("A root mesh renderer", ok2 && mr2.mesh == 1 && mr2.material == 2 && mr2.flags == 1);
    let rb2, ok3 = scene::rigid_body_get(root);
    check("A root rigid body (body = 0 — runtime state)", ok3
          && rb2.shape == scene::SHAPE_BOX && rb2.motion == scene::MOTION_DYNAMIC
          && rb2.dims.x == 0.5 && rb2.dims.y == 1.0 && rb2.dims.z == 0.25
          && rb2.mass == 2.5 && rb2.friction == 0.5 && rb2.restitution == 0.25
          && rb2.layer == 1 && rb2.body == 0);
    let n1, ok4 = scene::name_get(root);
    check("A root name (v4 serializes it)", ok4 && n1.len == 12
          && n1[0] == 'f' && n1[11] == 't');
    // child: transform + parent + light + name
    let ct2, ok5 = scene::transform_get(child);
    check("A child transform + parent", ok5
          && ct2.pos.x == 0.25 && ct2.pos.y == 1.5 && ct2.pos.z == -0.5
          && ct2.parent == root);
    let lt2, ok6 = scene::light_get(child);
    check("A child light", ok6
          && lt2.kind == scene::LIGHT_POINT && lt2.intensity == 10.0
          && lt2.range == 5.0 && lt2.inner_deg == 30.0 && lt2.outer_deg == 45.0
          && lt2.shadows && lt2.color.x == 1.0 && lt2.color.y == 0.5 && lt2.color.z == 0.25);
    let n2, ok7 = scene::name_get(child);
    check("A child name", ok7 && n2.len == 13 && n2[0] == 'f' && n2[12] == 't');
    check("A bare stays bare", scene::component_mask(bare) == 0);
    check("A find_by_name after load", scene::find_by_name("fixture_root") == root);
    // assets + environment
    check("A asset table (path + hash)", scene::asset_count() == 3
          && scene::asset_find("models/fixture.glb") == 1
          && scene::asset_hash(1) == 0xA11CE
          && scene::asset_find("textures/fixture.png") == 3);
    let env2 = scene::environment_get();
    check("A environment", env2.tex == 3 && env2.yaw == 0.5 && env2.pitch == -0.25
          && env2.roll == 0.125 && env2.intensity == 1.5 && env2.cubemap);
    // round-trip stability: the second save is byte-identical
    let bytes2 = scene::save();
    check("A round-trip byte-identical", bytes2.len == bytes.len
          && fnv1a32(bytes2) == fnv1a32(bytes));
    scene::clear();
}

// --- suite B: prefab instantiate with overrides (R-ENT-6) ---------------------------

fn suite_b() {
    // The fragment: root (Transform + MeshRenderer + RigidBody + Name)
    // + child (Transform + MeshRenderer + Name), saved as its own image.
    scene::clear();
    let fm = scene::asset_add("models/frag.glb", 0xF1);
    let fc = scene::asset_add("materials/frag.mat", 0xF2);
    check("B fragment assets", fm == 1 && fc == 2);
    let proot = scene::entity_new();
    scene::name_set(proot, "frag_crate");
    var pt = scene::Transform { .. };
    pt.pos = vec3<f64> { 10.0, 20.0, 30.0 };
    scene::transform_set(proot, pt);
    var pmr = scene::MeshRenderer { .. };
    pmr.mesh = 1;
    pmr.material = 2;
    scene::mesh_renderer_set(proot, pmr);
    var prb = scene::RigidBody { .. };
    prb.shape = scene::SHAPE_SPHERE;
    prb.dims = vec3<f64> { 0.75, 0.0, 0.0 };
    prb.motion = scene::MOTION_KINEMATIC;
    prb.mass = 1.25;
    prb.friction = 0.75;
    prb.restitution = 0.5;
    prb.layer = 2;
    scene::rigid_body_set(proot, prb);
    let pchild = scene::entity_new();
    scene::name_set(pchild, "frag_lid");
    var pt2 = scene::Transform { .. };
    pt2.pos = vec3<f64> { 0.0, 1.0, 0.0 };
    pt2.parent = proot;
    scene::transform_set(pchild, pt2);
    var pmr2 = scene::MeshRenderer { .. };
    pmr2.mesh = 1;
    scene::mesh_renderer_set(pchild, pmr2);
    let frag = scene::save();

    // The live scene: a decoy entity + assets — one path SHARED with the
    // fragment (dedup), one of its own.
    scene::clear();
    let decoy = scene::entity_new();
    scene::name_set(decoy, "decoy");
    var dt = scene::Transform { .. };
    dt.pos = vec3<f64> { -5.0, 0.0, 5.0 };
    scene::transform_set(decoy, dt);
    let live_shared = scene::asset_add("models/frag.glb", 0xDEAD);
    let live_own = scene::asset_add("models/live.glb", 0x123);
    check("B live assets", live_shared == 1 && live_own == 2);

    // Instantiate with the root override: placement + name.
    let inst, code = scene::prefab_instantiate(frag,
        vec3<f64> { 1.0, 2.0, 3.0 }, identity_q(),
        vec3<f64> { 2.0, 2.0, 2.0 }, "placed_crate");
    check("B instantiate ok", code == 0 && inst != scene::ENTITY_NONE);
    check("B live scene kept (decoy + 2 fragment entities)",
          scene::entity_count() == 3);
    check("B decoy untouched", scene::find_by_name("decoy") == decoy);
    let dt2, okd = scene::transform_get(decoy);
    check("B decoy transform", okd && dt2.pos.x == -5.0 && dt2.pos.z == 5.0);
    // The root: overrides ride; everything else is the fragment's.
    let it, ok1 = scene::transform_get(inst);
    check("B root placement override", ok1
          && it.pos.x == 1.0 && it.pos.y == 2.0 && it.pos.z == 3.0
          && it.scale.x == 2.0 && it.scale.y == 2.0 && it.scale.z == 2.0
          && it.rot.w == 1.0);
    let iname, ok2 = scene::name_get(inst);
    check("B root name override", ok2 && iname.len == 12
          && iname[0] == 'p' && iname[11] == 'e');
    check("B asset remap (dedup by path — the live hash stays)",
          scene::asset_count() == 3
          && scene::asset_hash(1) == 0xDEAD
          && scene::asset_find("materials/frag.mat") == 3);
    let imr, ok3 = scene::mesh_renderer_get(inst);
    check("B root mesh remapped", ok3 && imr.mesh == 1 && imr.material == 3 && imr.flags == 0);
    let irb, ok4 = scene::rigid_body_get(inst);
    check("B root rigid body rides (body = 0)", ok4
          && irb.shape == scene::SHAPE_SPHERE && irb.motion == scene::MOTION_KINEMATIC
          && irb.dims.x == 0.75 && irb.mass == 1.25 && irb.friction == 0.75
          && irb.restitution == 0.5 && irb.layer == 2 && irb.body == 0);
    // The child: hierarchy remapped; local transform + name ride (only
    // the ROOT takes overrides).
    let lid = scene::find_by_name("frag_lid");
    check("B child found by fragment name", lid != scene::ENTITY_NONE);
    let lt2, ok5 = scene::transform_get(lid);
    check("B child local transform rides + parent remapped", ok5
          && lt2.pos.x == 0.0 && lt2.pos.y == 1.0 && lt2.pos.z == 0.0
          && lt2.parent == inst);
    let cmr, ok6 = scene::mesh_renderer_get(lid);
    check("B child mesh remapped", ok6 && cmr.mesh == 1 && cmr.material == 0);
    // The cascade: the child's world follows the override (root world *
    // local — the translation column picks up the scaled local offset).
    scene::world_update();
    let cw, cwok = scene::world_transform_get(lid);
    check("B child world follows the override", cwok && cw.valid
          && cw.matrix[3].x == 1.0 && cw.matrix[3].y == 4.0 && cw.matrix[3].z == 3.0);

    // A second instantiation with different overrides: it differs ONLY
    // in the overridden fields (root pos/rot/scale/name); the children's
    // local transforms, names and masks match field-for-field (their
    // parents differ by design — each rides its own root).
    let inst2, code2 = scene::prefab_instantiate(frag,
        vec3<f64> { 7.0, 8.0, 9.0 }, identity_q(),
        vec3<f64> { 1.0, 1.0, 1.0 }, "placed_crate_2");
    check("B second instantiate ok", code2 == 0 && inst2 != scene::ENTITY_NONE
          && inst2 != inst);
    check("B entity count after second", scene::entity_count() == 5);
    check("B assets unchanged (dedup)", scene::asset_count() == 3);
    let t2, ok7 = scene::transform_get(inst2);
    check("B override differs (pos + scale)", ok7
          && t2.pos.x == 7.0 && t2.pos.y == 8.0 && t2.pos.z == 9.0
          && t2.scale.x == 1.0 && it.scale.x == 2.0);
    let n2b, ok8 = scene::name_get(inst2);
    check("B override differs (name)", ok8 && n2b.len == 14 && n2b[13] == '2');
    let c1 = scene::entity_at(2); // the first instance's child
    let c2 = scene::entity_at(4); // the second instance's child
    let lta, oa = scene::transform_get(c1);
    let ltb, ob = scene::transform_get(c2);
    let nla, nla_ok = scene::name_get(c1);
    let nlb, nlb_ok = scene::name_get(c2);
    check("B children identical but for their roots", oa && ob && nla_ok && nlb_ok
          && lta.pos.x == ltb.pos.x && lta.pos.y == ltb.pos.y && lta.pos.z == ltb.pos.z
          && lta.rot.w == ltb.rot.w && lta.parent == inst && ltb.parent == inst2
          && nla.len == 8 && nlb.len == 8
          && scene::component_mask(c1) == scene::component_mask(c2));
    scene::clear();
}

// --- suite C: fuzz + typed diagnostics ----------------------------------------------

fn suite_c() {
    // A valid image with entities (the fuzz target).
    scene::clear();
    let e1 = scene::entity_new();
    scene::name_set(e1, "fuzz_root");
    var t = scene::Transform { .. };
    t.pos = vec3<f64> { 1.0, 2.0, 3.0 };
    scene::transform_set(e1, t);
    let e2 = scene::entity_new();
    var t2 = scene::Transform { .. };
    t2.pos = vec3<f64> { 0.0, 1.0, 0.0 };
    t2.parent = e1;
    scene::transform_set(e2, t2);
    let good = scene::save();
    check("C fixture non-empty", good.len > 16);

    // Every truncation prefix: typed error, scene left empty (no prefix
    // may load, crash, or half-load — the fuzz).
    var i: i64 = 0;
    var bad = false;
    while i < good.len {
        var trunc: u8[>..] = [];
        var z: i64 = 0;
        while z < i { trunc.push(good[z]); z += 1; }
        let c = scene::load(trunc);
        if c != scene::ERR_FORMAT || scene::entity_count() != 0 { bad = true; }
        i += 1;
    }
    check("C truncation sweep: every prefix -> ERR_FORMAT, scene empty", !bad);

    // Targeted corruption -> the typed codes.
    var bad_magic = copy_of(good);
    bad_magic[0] = 0; // "BSCN" -> "\0SCN"
    check("C bad magic -> ERR_FORMAT", scene::load(bad_magic) == scene::ERR_FORMAT);
    var wrong_ver = copy_of(good);
    wrong_ver[4] = 233; wrong_ver[5] = 1; wrong_ver[6] = 0; wrong_ver[7] = 0; // 297
    check("C wrong version -> ERR_VERSION", scene::load(wrong_ver) == scene::ERR_VERSION);
    var trailing = copy_of(good);
    trailing.push(0);
    check("C trailing byte -> ERR_FORMAT", scene::load(trailing) == scene::ERR_FORMAT);

    // The same corrupt images through prefab: typed codes, live scene
    // untouched (the decoy survives a failed instantiate).
    scene::clear();
    let decoy = scene::entity_new();
    scene::name_set(decoy, "survivor");
    var _, pc1 = scene::prefab_instantiate(bad_magic, vec3<f64> { 0.0, 0.0, 0.0 },
                                           identity_q(),
                                           vec3<f64> { 1.0, 1.0, 1.0 }, "x");
    check("C prefab bad magic -> ERR_FORMAT, scene kept",
          pc1 == scene::ERR_FORMAT && scene::entity_count() == 1
          && scene::find_by_name("survivor") == decoy);
    var _, pc2 = scene::prefab_instantiate(wrong_ver, vec3<f64> { 0.0, 0.0, 0.0 },
                                           identity_q(),
                                           vec3<f64> { 1.0, 1.0, 1.0 }, "x");
    check("C prefab wrong version -> ERR_VERSION, scene kept",
          pc2 == scene::ERR_VERSION && scene::entity_count() == 1
          && scene::find_by_name("survivor") == decoy);
    var _, pc3 = scene::prefab_instantiate(trailing, vec3<f64> { 0.0, 0.0, 0.0 },
                                           identity_q(),
                                           vec3<f64> { 1.0, 1.0, 1.0 }, "x");
    check("C prefab trailing -> ERR_FORMAT, scene kept",
          pc3 == scene::ERR_FORMAT && scene::entity_count() == 1
          && scene::find_by_name("survivor") == decoy);
    scene::clear();
}

// --- suite D: prefab error paths -----------------------------------------------------

fn suite_d() {
    // Empty fragment: a cleared scene saves as a valid zero-entity image.
    scene::clear();
    let empty = scene::save();

    // Bare-root fragment: one entity with a Name but no Transform — the
    // placement override has nowhere to live.
    let bare = scene::entity_new();
    scene::name_set(bare, "bare_root");
    let bare_img = scene::save();

    // The live scene: a decoy that must survive every failed instantiate.
    scene::clear();
    let decoy = scene::entity_new();
    scene::name_set(decoy, "decoy_d");
    var t = scene::Transform { .. };
    t.pos = vec3<f64> { 1.0, 1.0, 1.0 };
    scene::transform_set(decoy, t);

    let i1, c1 = scene::prefab_instantiate(empty, vec3<f64> { 0.0, 0.0, 0.0 },
        identity_q(), vec3<f64> { 1.0, 1.0, 1.0 }, "x");
    check("D empty fragment -> ERR_BAD_ARG",
          c1 == scene::ERR_BAD_ARG && i1 == scene::ENTITY_NONE);
    let i2, c2 = scene::prefab_instantiate(bare_img, vec3<f64> { 0.0, 0.0, 0.0 },
        identity_q(), vec3<f64> { 1.0, 1.0, 1.0 }, "y");
    check("D bare root -> ERR_BAD_ARG",
          c2 == scene::ERR_BAD_ARG && i2 == scene::ENTITY_NONE);
    check("D live scene intact", scene::entity_count() == 1
          && scene::find_by_name("decoy_d") == decoy);
    scene::clear();
}

fn main() {
    suite_a();
    suite_b();
    suite_c();
    suite_d();
    print("serialization ok");
}
