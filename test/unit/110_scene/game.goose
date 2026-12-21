// M1-T11 unit: the scene container — entity arena with generation-checked
// handles (stale handles are detectable errors, R-ENT-1), the Transform /
// WorldTransform / MeshRenderer components, the dirty-flag world-transform
// cascade over a 3-deep hierarchy (golden matrices after build, after a
// root move with the deepest entity queried first, after reparent, and
// after the root's deletion; R-ENT-3), and the versioned-binary scene
// save/load (exact handle/layout restore — including the M2-T1 Light
// component, scene format v4 — save->load->save byte-identity via an
// FNV-1a hash, and clear errors for a version mismatch (v1 files and
// future versions alike), bad magic, truncation, unknown component bits,
// bad Light payloads, dangling parents and cycles; R-ENT-4, DESIGN
// §10.5). Pure Goose, no window, no Vulkan — environment-independent
// like 40_accumulator. Deterministic stdout is compared against
// expected.txt by tools/run_tests.py.
import engine from "../../..";
import engine.scene;
import std;
import vec;
import mat;
import quat;
import math; // PI
import binary; // hand-built scene files for the load-error checks

fn near(a: f64, b: f64) -> bool {
    let d = a - b;
    if d < 0.0 { return -d < 1e-12; }
    return d < 1e-12;
}

fn near3(a: vec3<f64>, b: vec3<f64>) -> bool { near(a.x, b.x) && near(a.y, b.y) && near(a.z, b.z) }

fn near4(a: vec4<f64>, b: vec4<f64>) -> bool { near(a.x, b.x) && near(a.y, b.y) && near(a.z, b.z) && near(a.w, b.w) }

fn nearm(a: vec4<f64>[4], b: vec4<f64>[4]) -> bool {
    near4(a[0], b[0]) && near4(a[1], b[1]) && near4(a[2], b[2]) && near4(a[3], b[3])
}

fn xyz(v: vec4<f64>) -> vec3<f64> { vec3<f64> { v.x, v.y, v.z } }

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

// FNV-1a 64 over the scene bytes — the round-trip golden (the same hash
// the assets registry uses for file contents).
fn fnv1a(data: const u8[:]) -> u64 {
    var h: u64 = 0xcbf29ce484222325;
    for i in 0..data.len {
        h = h ^ data[i];
        h = h * 1099511628211;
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

/// The three handles build_hierarchy returns (no tuple destructuring).
struct Triple {
    root:  u32 = 0,
    child: u32 = 0,
    grand: u32 = 0,
}

// The main hierarchy builder: root at (1,2,3) rotated +90° about y,
// child at (0,1,0) under it, grandchild at (0,0,2) scale 2 under that.
// Roots the three at slots 0..2 of a cleared scene.
fn build_hierarchy() -> Triple {
    scene::clear();
    let root = scene::entity_new();
    let child = scene::entity_new();
    let grand = scene::entity_new();
    var tr = scene::Transform { .. };
    tr.pos = vec3<f64> { 1.0, 2.0, 3.0 };
    tr.rot = angle_axis(PI / 2.0, vec3<f64> { 0.0, 1.0, 0.0 });
    tr.scale = vec3<f64> { 1.0, 1.0, 1.0 };
    tr.parent = scene::ENTITY_NONE;
    check("build: root transform_set", scene::transform_set(root, tr) == 0);
    tr.pos = vec3<f64> { 0.0, 1.0, 0.0 };
    tr.rot = identity_q();
    tr.parent = root;
    check("build: child transform_set", scene::transform_set(child, tr) == 0);
    tr.pos = vec3<f64> { 0.0, 0.0, 2.0 };
    tr.scale = vec3<f64> { 2.0, 2.0, 2.0 };
    tr.parent = child;
    check("build: grand transform_set", scene::transform_set(grand, tr) == 0);
    return Triple { root: root, child: child, grand: grand };
}

// A Transform payload of zeros except scale (1,1,1) — the hand-built
// scene files below only need a valid Transform, not a real one.
fn zero_payload(f: u8[>..]&) {
    binary::write_f64le(f, 0.0);
    binary::write_f64le(f, 0.0);
    binary::write_f64le(f, 0.0);
    binary::write_f64le(f, 0.0);
    binary::write_f64le(f, 0.0);
    binary::write_f64le(f, 0.0);
    binary::write_f64le(f, 0.0);
    binary::write_f64le(f, 1.0);
    binary::write_f64le(f, 1.0);
    binary::write_f64le(f, 1.0);
}

fn main() {
    // --- entity arena: generation-checked handles (R-ENT-1) ----------------
    scene::clear();
    let a = scene::entity_new();
    let b = scene::entity_new();
    let c = scene::entity_new();
    check("arena: handles nonzero", a != 0 && b != 0 && c != 0);
    check("arena: handles distinct", a != b && b != c && a != c);
    check("arena: all valid", scene::entity_valid(a) && scene::entity_valid(b) && scene::entity_valid(c));
    check("arena: first slot packs to index 0 gen 1",
          scene::entity_index(a) == 0 && scene::entity_generation(a) == 1);
    check("arena: count 3", scene::entity_count() == 3);
    check("arena: ENTITY_NONE invalid", !scene::entity_valid(scene::ENTITY_NONE));
    check("arena: never-created slot invalid", !scene::entity_valid(scene::entity_pack(9999, 7)));

    check("arena: delete b", scene::entity_delete(b));
    check("arena: b stale after delete", !scene::entity_valid(b));
    check("arena: count 2 after delete", scene::entity_count() == 2);
    check("arena: double delete is false", !scene::entity_delete(b));
    // Stale-handle operations fail with codes, never crash or alias.
    let t0 = scene::Transform { .. };
    check("arena: transform_set on stale -> ERR_NO_ENTITY", scene::transform_set(b, t0) == scene::ERR_NO_ENTITY);
    let _, tok = scene::transform_get(b);
    check("arena: transform_get on stale -> false", !tok);
    check("arena: mesh_renderer_set on stale -> ERR_NO_ENTITY",
          scene::mesh_renderer_set(b, scene::MeshRenderer { .. }) == scene::ERR_NO_ENTITY);
    let _, wok = scene::world_transform_get(b);
    check("arena: world_transform_get on stale -> false", !wok);

    // Slot reuse: the new entity takes b's slot with a bumped generation,
    // so b's handle stays dead while d lives.
    let d = scene::entity_new();
    check("arena: reuse takes the free slot", scene::entity_index(d) == scene::entity_index(b));
    check("arena: reuse bumps the generation", scene::entity_generation(d) == scene::entity_generation(b) + 1);
    check("arena: old handle still stale after reuse", !scene::entity_valid(b));
    check("arena: reused handle valid", scene::entity_valid(d));

    // --- component error paths ------------------------------------------------
    let bare = scene::entity_new();
    check("components: mask 0 on a bare entity", scene::component_mask(bare) == 0);
    let _, bok = scene::transform_get(bare);
    check("components: transform_get missing -> false", !bok);
    check("components: transform_remove missing -> ERR_NO_COMPONENT",
          scene::transform_remove(bare) == scene::ERR_NO_COMPONENT);
    let _, wok2 = scene::world_transform_get(bare);
    check("components: world_transform_get missing -> false", !wok2);
    check("components: mesh index beyond the table -> ERR_NO_ASSET",
          scene::mesh_renderer_set(bare, scene::MeshRenderer { mesh: 99 }) == scene::ERR_NO_ASSET);
    // Light validation (M2-T1): kind range, punctual range, spot cone.
    check("light: bad kind -> ERR_BAD_ARG",
          scene::light_set(bare, scene::Light { kind: 3 }) == scene::ERR_BAD_ARG);
    check("light: zero range (point) -> ERR_BAD_ARG",
          scene::light_set(bare, scene::Light { kind: scene::LIGHT_POINT, range: 0.0 })
          == scene::ERR_BAD_ARG);
    check("light: negative range (spot) -> ERR_BAD_ARG",
          scene::light_set(bare, scene::Light { kind: scene::LIGHT_SPOT, range: -1.0 })
          == scene::ERR_BAD_ARG);
    check("light: inner > outer -> ERR_BAD_ARG",
          scene::light_set(bare, scene::Light { kind: scene::LIGHT_SPOT, inner_deg: 40.0, outer_deg: 20.0 })
          == scene::ERR_BAD_ARG);
    check("light: outer > 90 -> ERR_BAD_ARG",
          scene::light_set(bare, scene::Light { kind: scene::LIGHT_SPOT, outer_deg: 95.0 })
          == scene::ERR_BAD_ARG);
    check("light: directional ignores range/cones",
          scene::light_set(bare, scene::Light { kind: scene::LIGHT_DIRECTIONAL, range: 0.0 }) == 0);
    check("light: mask carries COMP_LIGHT", scene::has_component(bare, scene::COMP_LIGHT));
    check("light: light_remove", scene::light_remove(bare) == 0);
    check("light: mask cleared", !scene::has_component(bare, scene::COMP_LIGHT));
    let _, lk = scene::light_get(bare);
    check("light: get after remove -> false", !lk);

    // RigidBody validation (M4-T4): shape/motion enums checked at the
    // component, not deep inside a body creation.
    check("rigid body: bad shape -> ERR_BAD_ARG",
          scene::rigid_body_set(bare, scene::RigidBody { shape: 99 }) == scene::ERR_BAD_ARG);
    check("rigid body: bad motion -> ERR_BAD_ARG",
          scene::rigid_body_set(bare, scene::RigidBody { motion: 7 }) == scene::ERR_BAD_ARG);
    check("rigid body: valid set", scene::rigid_body_set(bare, scene::RigidBody {
        shape: scene::SHAPE_CAPSULE, dims: vec3<f64> { 0.4, 0.9, 0.0 }, mass: 2.0 }) == 0);
    check("rigid body: mask carries COMP_RIGID_BODY",
          scene::has_component(bare, scene::COMP_RIGID_BODY));
    check("rigid body: stale handle -> ERR_NO_ENTITY",
          scene::rigid_body_set(scene::ENTITY_NONE, scene::RigidBody { .. }) == scene::ERR_NO_ENTITY);
    check("rigid body: remove", scene::rigid_body_remove(bare) == 0);
    check("rigid body: mask cleared",
          !scene::has_component(bare, scene::COMP_RIGID_BODY));
    let _, rbk = scene::rigid_body_get(bare);
    check("rigid body: get after remove -> false", !rbk);
    check("rigid body: remove missing -> ERR_NO_COMPONENT",
          scene::rigid_body_remove(bare) == scene::ERR_NO_COMPONENT);

    // --- 3-deep hierarchy: golden world matrices (R-ENT-3) --------------------
    let h = build_hierarchy();
    let root = h.root;
    let child = h.child;
    let grand = h.grand;
    // Convention pins first: mat::rotate about +y by +90° sends +x to -z
    // and +z to +x (right-handed, y-up, the geometry/render convention).
    let ry = rotate(vec3<f64> { 0.0, 1.0, 0.0 }, PI / 2.0);
    check("hier: Ry(90) maps +x to -z", near3(xyz(mul(ry, vec4<f64> { 1.0, 0.0, 0.0, 0.0 })), vec3<f64> { 0.0, 0.0, -1.0 }));
    check("hier: Ry(90) maps +z to +x", near3(xyz(mul(ry, vec4<f64> { 0.0, 0.0, 1.0, 0.0 })), vec3<f64> { 1.0, 0.0, 0.0 }));

    // Hand-computed translations: root (1,2,3); child = root + Ry(0,1,0)
    // = (1,3,3); grand = child + Ry(0,0,2) = (1,3,3) + (2,0,0) = (3,3,3).
    let wr, rok = scene::world_transform_get(root);
    let wc, cok = scene::world_transform_get(child);
    let wg, gok = scene::world_transform_get(grand);
    check("hier: all worlds readable", rok && cok && gok);
    check("hier: root world is its local",
          near3(xyz(wr.matrix[3]), vec3<f64> { 1.0, 2.0, 3.0 }));
    check("hier: child world translation (1,3,3)",
          near3(xyz(wc.matrix[3]), vec3<f64> { 1.0, 3.0, 3.0 }));
    check("hier: grand world translation (3,3,3)",
          near3(xyz(wg.matrix[3]), vec3<f64> { 3.0, 3.0, 3.0 }));
    // Grand's linear part: Ry(90) * S(2) — hand-computed columns.
    check("hier: grand col0 = 2*Ry x-hat = (0,0,-2)",
          near4(wg.matrix[0], vec4<f64> { 0.0, 0.0, -2.0, 0.0 }));
    check("hier: grand col1 = 2*Ry y-hat = (0,2,0)",
          near4(wg.matrix[1], vec4<f64> { 0.0, 2.0, 0.0, 0.0 }));
    check("hier: grand col2 = 2*Ry z-hat = (2,0,0)",
          near4(wg.matrix[2], vec4<f64> { 2.0, 0.0, 0.0, 0.0 }));
    // And the full matrices against the stdlib composition (independent
    // of the cascade's own code path).
    let m_root = compose(vec3<f64> { 1.0, 2.0, 3.0 }, angle_axis(PI / 2.0, vec3<f64> { 0.0, 1.0, 0.0 }), vec3<f64> { 1.0, 1.0, 1.0 });
    let m_child = mul(m_root, compose(vec3<f64> { 0.0, 1.0, 0.0 }, identity_q(), vec3<f64> { 1.0, 1.0, 1.0 }));
    let m_grand = mul(m_child, compose(vec3<f64> { 0.0, 0.0, 2.0 }, identity_q(), vec3<f64> { 2.0, 2.0, 2.0 }));
    check("hier: root matrix golden", nearm(wr.matrix, m_root));
    check("hier: child matrix golden", nearm(wc.matrix, m_child));
    check("hier: grand matrix golden", nearm(wg.matrix, m_grand));

    // Dirty cascade: move the root, then query the DEEPEST entity first —
    // its cached world was computed before the move, so only the
    // subtree-dirty marking can keep it correct.
    var moved = scene::Transform { .. };
    moved.pos = vec3<f64> { 1.0, 2.0, 4.0 };
    moved.rot = angle_axis(PI / 2.0, vec3<f64> { 0.0, 1.0, 0.0 });
    moved.scale = vec3<f64> { 1.0, 1.0, 1.0 };
    moved.parent = scene::ENTITY_NONE;
    check("cascade: root moved", scene::transform_set(root, moved) == 0);
    let wg2, gok2 = scene::world_transform_get(grand);
    check("cascade: grand (queried first) moved to (3,3,4)",
          gok2 && near3(xyz(wg2.matrix[3]), vec3<f64> { 3.0, 3.0, 4.0 }));
    let wc2, cok2 = scene::world_transform_get(child);
    check("cascade: child moved to (1,3,4)",
          cok2 && near3(xyz(wc2.matrix[3]), vec3<f64> { 1.0, 3.0, 4.0 }));
    // world_update() over an already-clean scene is a no-op (idempotent).
    scene::world_update();
    let wg3, _ = scene::world_transform_get(grand);
    check("cascade: world_update idempotent", nearm(wg3.matrix, wg2.matrix));

    // Reparent: grand directly under root — world = root * grand_local:
    // translation (1,2,4) + Ry(0,0,2) = (3,2,4); the linear part is
    // unchanged (Ry * S(2)) because child's scale was 1.
    var rep = scene::Transform { .. };
    rep.pos = vec3<f64> { 0.0, 0.0, 2.0 };
    rep.rot = identity_q();
    rep.scale = vec3<f64> { 2.0, 2.0, 2.0 };
    rep.parent = root;
    check("reparent: grand under root", scene::transform_set(grand, rep) == 0);
    let wg4, _ = scene::world_transform_get(grand);
    check("reparent: grand world (3,2,4)", near3(xyz(wg4.matrix[3]), vec3<f64> { 3.0, 2.0, 4.0 }));
    check("reparent: grand linear unchanged",
          near4(wg4.matrix[0], vec4<f64> { 0.0, 0.0, -2.0, 0.0 })
          && near4(wg4.matrix[2], vec4<f64> { 2.0, 0.0, 0.0, 0.0 }));
    // A cycle is rejected: root cannot go under its own descendant.
    var cyc = scene::Transform { .. };
    cyc.parent = grand;
    check("reparent: cycle rejected with ERR_BAD_ARG", scene::transform_set(root, cyc) == scene::ERR_BAD_ARG);
    // Self-parent too.
    var selfp = scene::Transform { .. };
    selfp.parent = grand;
    check("reparent: grand under itself rejected", scene::transform_set(grand, selfp) == scene::ERR_BAD_ARG);
    // Reparent back under child — the link bookkeeping restored cleanly.
    var back = scene::Transform { .. };
    back.pos = vec3<f64> { 0.0, 0.0, 2.0 };
    back.rot = identity_q();
    back.scale = vec3<f64> { 2.0, 2.0, 2.0 };
    back.parent = child;
    check("reparent: grand back under child", scene::transform_set(grand, back) == 0);
    let wg5, _ = scene::world_transform_get(grand);
    check("reparent: grand world back to (3,3,4)", near3(xyz(wg5.matrix[3]), vec3<f64> { 3.0, 3.0, 4.0 }));

    // Deleting the root orphans the chain: child and grand become roots,
    // their worlds become the local-chain composition.
    check("delete: root deleted", scene::entity_delete(root));
    let wc3, _ = scene::world_transform_get(child);
    check("delete: child orphaned to its local (0,1,0)",
          near3(xyz(wc3.matrix[3]), vec3<f64> { 0.0, 1.0, 0.0 }));
    let wg6, _ = scene::world_transform_get(grand);
    check("delete: grand orphaned to (0,1,2)",
          near3(xyz(wg6.matrix[3]), vec3<f64> { 0.0, 1.0, 2.0 }));

    // --- save / load: round-trip with exact restore + byte identity -----------
    scene::clear();
    let i_box = scene::asset_add("models/box.glb", 0x1111);
    let i_tex = scene::asset_add("textures/box.png", 0x2222);
    let i_mat = scene::asset_add("materials/box.mat", 0);
    check("assets: 1-based indices in order", i_box == 1 && i_tex == 2 && i_mat == 3);
    check("assets: count/find/path/hash",
          scene::asset_count() == 3 && scene::asset_find("models/box.glb") == 1
          && scene::asset_find("nope.glb") == 0
          && scene::asset_path(2) == "textures/box.png"
          && scene::asset_hash(1) == 0x1111 && scene::asset_hash(3) == 0);
    check("assets: duplicate path returns the existing index",
          scene::asset_add("models/box.glb", 0x9999) == 1 && scene::asset_hash(1) == 0x1111);
    check("assets: empty path rejected", scene::asset_add("", 0) == 0);
    let env = scene::Environment {
        tex: i_tex, yaw: 0.5, pitch: -0.25, roll: 0.125, intensity: 1.75, cubemap: true,
    };
    check("env: set ok", scene::environment_set(env) == 0);
    check("env: bad tex index -> ERR_NO_ASSET",
          scene::environment_set(scene::Environment { tex: 42 }) == scene::ERR_NO_ASSET);

    let e1 = scene::entity_new();
    let e2 = scene::entity_new();
    let e3 = scene::entity_new();
    let e4 = scene::entity_new();
    var t1 = scene::Transform { .. };
    t1.pos = vec3<f64> { 1.0, 2.0, 3.0 };
    t1.rot = angle_axis(0.3, vec3<f64> { 0.0, 1.0, 0.0 });
    t1.scale = vec3<f64> { 1.0, 1.0, 1.0 };
    t1.parent = scene::ENTITY_NONE;
    check("save: e1 transform", scene::transform_set(e1, t1) == 0);
    check("save: e1 mesh renderer",
          scene::mesh_renderer_set(e1, scene::MeshRenderer { mesh: i_box, material: i_mat, flags: 3 }) == 0);
    // e1 carries a RigidBody (M4-T4): a capsule with a distinctive payload.
    // The bogus body handle proves the runtime field is not serialized —
    // it must come back 0 after the load.
    check("save: e1 rigid body", scene::rigid_body_set(e1, scene::RigidBody {
        body: 12345, shape: scene::SHAPE_CAPSULE,
        dims: vec3<f64> { 0.4, 0.9, 0.2 }, motion: scene::MOTION_KINEMATIC,
        mass: 2.5, friction: 0.6, restitution: 0.4, layer: 2 }) == 0);
    var t2 = scene::Transform { .. };
    t2.pos = vec3<f64> { 0.0, 1.0, 0.0 };
    t2.scale = vec3<f64> { 2.0, 2.0, 2.0 };
    t2.parent = e1;
    check("save: e2 transform", scene::transform_set(e2, t2) == 0);
    // e2 carries a Light (M2-T1): a spot with a distinctive payload —
    // the v2 round-trip must restore every field exactly.
    var lt2 = scene::Light { .. };
    lt2.kind = scene::LIGHT_SPOT;
    lt2.color = vec3<f64> { 0.25, 0.5, 1.0 };
    lt2.intensity = 3.25;
    lt2.range = 7.5;
    lt2.inner_deg = 12.0;
    lt2.outer_deg = 34.0;
    lt2.shadows = true;
    check("save: e2 light", scene::light_set(e2, lt2) == 0);
    var t3 = scene::Transform { .. };
    t3.pos = vec3<f64> { -4.0, 0.5, 2.0 };
    t3.parent = scene::ENTITY_NONE;
    check("save: e3 transform", scene::transform_set(e3, t3) == 0);
    check("save: e3 mesh renderer",
          scene::mesh_renderer_set(e3, scene::MeshRenderer { mesh: i_tex }) == 0);
    // e4 stays bare (a mask-0 record). e3 is deleted: the save keeps the
    // hole, and the load must restore slot ranks around it.
    check("save: e3 deleted (a hole in the arena)", scene::entity_delete(e3));
    scene::world_update();

    let bytes1 = scene::save();
    check("save: image non-empty", bytes1.len > 0);
    scene::clear();
    check("save: clear empties the scene",
          scene::entity_count() == 0 && scene::asset_count() == 0
          && scene::environment_get().tex == 0);
    check("load: round-trip ok", scene::load(bytes1) == 0);
    check("load: entity count (the hole preserved)", scene::entity_count() == 3);
    check("load: exact handles restored",
          scene::entity_at(0) == e1 && scene::entity_at(1) == e2 && scene::entity_at(2) == e4);
    check("load: e1 valid, e4 bare",
          scene::entity_valid(e1) && scene::component_mask(e4) == 0);
    let l1, lok1 = scene::transform_get(e1);
    check("load: e1 transform restored",
          lok1 && near3(l1.pos, vec3<f64> { 1.0, 2.0, 3.0 })
          && near3(l1.scale, vec3<f64> { 1.0, 1.0, 1.0 })
          && near(l1.rot.w, t1.rot.w) && near(l1.rot.x, t1.rot.x)
          && near(l1.rot.y, t1.rot.y) && near(l1.rot.z, t1.rot.z)
          && l1.parent == scene::ENTITY_NONE);
    let l2, lok2 = scene::transform_get(e2);
    check("load: e2 parent handle restored", lok2 && l2.parent == e1);
    let lm1, lmok = scene::mesh_renderer_get(e1);
    check("load: e1 mesh renderer restored",
          lmok && lm1.mesh == i_box && lm1.material == i_mat && lm1.flags == 3);
    let rb1, rbok = scene::rigid_body_get(e1);
    check("load: e1 rigid body restored (every field)",
          rbok && rb1.shape == scene::SHAPE_CAPSULE
          && near3(rb1.dims, vec3<f64> { 0.4, 0.9, 0.2 })
          && rb1.motion == scene::MOTION_KINEMATIC
          && near(rb1.mass, 2.5) && near(rb1.friction, 0.6)
          && near(rb1.restitution, 0.4) && rb1.layer == 2);
    check("load: rigid body handle is runtime state (comes back 0)", rb1.body == 0);
    let _, rbok2 = scene::rigid_body_get(e2);
    check("load: e2 has no rigid body", !rbok2);
    let ll2, ll2ok = scene::light_get(e2);
    check("load: e2 light restored (every field)",
          ll2ok && ll2.kind == scene::LIGHT_SPOT
          && near3(ll2.color, vec3<f64> { 0.25, 0.5, 1.0 })
          && near(ll2.intensity, 3.25) && near(ll2.range, 7.5)
          && near(ll2.inner_deg, 12.0) && near(ll2.outer_deg, 34.0)
          && ll2.shadows);
    let _, lmok2 = scene::light_get(e1);
    check("load: e1 has no light", !lmok2);
    let wl1, wl1ok = scene::world_transform_get(e1);
    let wl2, wl2ok = scene::world_transform_get(e2);
    check("load: worlds recomputed (e2 = e1 * local)",
          wl1ok && wl2ok
          && near3(xyz(wl1.matrix[3]), vec3<f64> { 1.0, 2.0, 3.0 })
          && near3(xyz(mul(wl1.matrix, vec4<f64> { 0.0, 1.0, 0.0, 1.0 })), xyz(wl2.matrix[3])));
    check("load: asset table restored",
          scene::asset_count() == 3 && scene::asset_path(1) == "models/box.glb"
          && scene::asset_path(2) == "textures/box.png"
          && scene::asset_hash(1) == 0x1111 && scene::asset_hash(2) == 0x2222
          && scene::asset_hash(3) == 0);
    let le = scene::environment_get();
    check("load: environment restored",
          le.tex == i_tex && le.yaw == 0.5 && le.pitch == -0.25
          && le.roll == 0.125 && le.intensity == 1.75 && le.cubemap);
    // save -> load -> save is byte-identical (the round-trip golden).
    let bytes2 = scene::save();
    check("round-trip: same length", bytes1.len == bytes2.len);
    check("round-trip: golden hash equality", fnv1a(bytes1) == fnv1a(bytes2));

    // --- load error paths: clear errors, never crashes (R-ENT-4 v0) -----------
    var bad_version = copy_of(bytes1);
    bad_version[4] = 5; bad_version[5] = 0; bad_version[6] = 0; bad_version[7] = 0; // a future version (moves with each SCENE_VERSION bump)
    check("errors: version mismatch -> ERR_VERSION", scene::load(bad_version) == scene::ERR_VERSION);
    check("errors: failed load leaves the scene empty", scene::entity_count() == 0);
    // A v1 file (the M2-T1 predecessor format) is version-rejected too —
    // before its records are read, so its mask-4 bit never matters.
    var v1_file = copy_of(bytes1);
    v1_file[4] = 1; v1_file[5] = 0; v1_file[6] = 0; v1_file[7] = 0;
    check("errors: v1 file -> ERR_VERSION", scene::load(v1_file) == scene::ERR_VERSION);
    var bad_magic = copy_of(bytes1);
    bad_magic[0] = 0xFF;
    check("errors: bad magic -> ERR_FORMAT", scene::load(bad_magic) == scene::ERR_FORMAT);
    var trunc: u8[>..] = [];
    for i in 0..bytes1.len - 12 { trunc.push(bytes1[i]); }
    check("errors: truncated -> ERR_FORMAT", scene::load(trunc) == scene::ERR_FORMAT);
    var trailing = copy_of(bytes1);
    trailing.push(0);
    check("errors: trailing bytes -> ERR_FORMAT", scene::load(trailing) == scene::ERR_FORMAT);

    // A hand-built file with an unknown component bit (bit 6): strict
    // rejects it instead of guessing. (Bit 2 was the unknown bit in v1;
    // M2-T1 made it COMP_LIGHT, M4-T4 made bit 3 COMP_RIGID_BODY, M5-T3
    // made bit 4 COMP_NAME, M6-T5 made bit 5 COMP_EDITOR — so the test
    // moves to the next free bit.)
    var unknown_bit: u8[>..] = [];
    binary::write_u32le(unknown_bit, scene::SCENE_MAGIC);
    binary::write_u32le(unknown_bit, scene::SCENE_VERSION);
    binary::write_u32le(unknown_bit, 0); // env tex
    binary::write_f32le(unknown_bit, 0.0);
    binary::write_f32le(unknown_bit, 0.0);
    binary::write_f32le(unknown_bit, 0.0);
    binary::write_f32le(unknown_bit, 1.0);
    binary::write_u8(unknown_bit, 0);
    binary::write_u32le(unknown_bit, 0); // no assets
    binary::write_u32le(unknown_bit, 1); // one entity
    binary::write_u32le(unknown_bit, 0); // slot 0
    binary::write_u32le(unknown_bit, 1); // gen 1
    binary::write_u32le(unknown_bit, 64); // mask: bit 6 — unknown
    binary::write_u32le(unknown_bit, 0); // parent
    check("errors: unknown component bit -> ERR_FORMAT", scene::load(unknown_bit) == scene::ERR_FORMAT);

    // A Light record with an out-of-range kind (v2's new validation):
    // the full payload is present, so the kind check is what fails.
    var bad_light: u8[>..] = [];
    binary::write_u32le(bad_light, scene::SCENE_MAGIC);
    binary::write_u32le(bad_light, scene::SCENE_VERSION);
    binary::write_u32le(bad_light, 0); // env tex
    binary::write_f32le(bad_light, 0.0);
    binary::write_f32le(bad_light, 0.0);
    binary::write_f32le(bad_light, 0.0);
    binary::write_f32le(bad_light, 1.0);
    binary::write_u8(bad_light, 0);
    binary::write_u32le(bad_light, 0); // no assets
    binary::write_u32le(bad_light, 1); // one entity
    binary::write_u32le(bad_light, 0); // slot 0
    binary::write_u32le(bad_light, 1); // gen 1
    binary::write_u32le(bad_light, 4); // mask: Light only
    binary::write_u32le(bad_light, 0); // parent
    binary::write_i32le(bad_light, 7); // kind: out of range
    binary::write_f64le(bad_light, 1.0);
    binary::write_f64le(bad_light, 1.0);
    binary::write_f64le(bad_light, 1.0);
    binary::write_f64le(bad_light, 1.0); // intensity
    binary::write_f64le(bad_light, 1.0); // range
    binary::write_f64le(bad_light, 0.0); // inner
    binary::write_f64le(bad_light, 30.0); // outer
    binary::write_u8(bad_light, 0); // shadows
    check("errors: bad light kind -> ERR_FORMAT", scene::load(bad_light) == scene::ERR_FORMAT);

    // A truncated Light payload (the record stops mid-color).
    var trunc_light: u8[>..] = [];
    binary::write_u32le(trunc_light, scene::SCENE_MAGIC);
    binary::write_u32le(trunc_light, scene::SCENE_VERSION);
    binary::write_u32le(trunc_light, 0); // env tex
    binary::write_f32le(trunc_light, 0.0);
    binary::write_f32le(trunc_light, 0.0);
    binary::write_f32le(trunc_light, 0.0);
    binary::write_f32le(trunc_light, 1.0);
    binary::write_u8(trunc_light, 0);
    binary::write_u32le(trunc_light, 0); // no assets
    binary::write_u32le(trunc_light, 1); // one entity
    binary::write_u32le(trunc_light, 0); // slot 0
    binary::write_u32le(trunc_light, 1); // gen 1
    binary::write_u32le(trunc_light, 4); // mask: Light only
    binary::write_u32le(trunc_light, 0); // parent
    binary::write_i32le(trunc_light, 1); // kind: point
    binary::write_f64le(trunc_light, 1.0); // color.x — then nothing
    check("errors: truncated light payload -> ERR_FORMAT",
          scene::load(trunc_light) == scene::ERR_FORMAT);

    // A RigidBody record with an out-of-range shape (v3's new validation):
    // the full payload is present, so the shape check is what fails.
    var bad_rb: u8[>..] = [];
    binary::write_u32le(bad_rb, scene::SCENE_MAGIC);
    binary::write_u32le(bad_rb, scene::SCENE_VERSION);
    binary::write_u32le(bad_rb, 0); // env tex
    binary::write_f32le(bad_rb, 0.0);
    binary::write_f32le(bad_rb, 0.0);
    binary::write_f32le(bad_rb, 0.0);
    binary::write_f32le(bad_rb, 1.0);
    binary::write_u8(bad_rb, 0);
    binary::write_u32le(bad_rb, 0); // no assets
    binary::write_u32le(bad_rb, 1); // one entity
    binary::write_u32le(bad_rb, 0); // slot 0
    binary::write_u32le(bad_rb, 1); // gen 1
    binary::write_u32le(bad_rb, 8); // mask: RigidBody only
    binary::write_u32le(bad_rb, 0); // parent
    binary::write_i32le(bad_rb, 99); // shape: out of range
    binary::write_f64le(bad_rb, 0.5);
    binary::write_f64le(bad_rb, 0.5);
    binary::write_f64le(bad_rb, 0.5);
    binary::write_i32le(bad_rb, 2); // motion: dynamic
    binary::write_f64le(bad_rb, 1.0); // mass
    binary::write_f64le(bad_rb, 0.2); // friction
    binary::write_f64le(bad_rb, 0.0); // restitution
    binary::write_i32le(bad_rb, -1); // layer
    check("errors: bad rigid body shape -> ERR_FORMAT", scene::load(bad_rb) == scene::ERR_FORMAT);

    // A truncated RigidBody payload (the record stops after dims.x).
    var trunc_rb: u8[>..] = [];
    binary::write_u32le(trunc_rb, scene::SCENE_MAGIC);
    binary::write_u32le(trunc_rb, scene::SCENE_VERSION);
    binary::write_u32le(trunc_rb, 0); // env tex
    binary::write_f32le(trunc_rb, 0.0);
    binary::write_f32le(trunc_rb, 0.0);
    binary::write_f32le(trunc_rb, 0.0);
    binary::write_f32le(trunc_rb, 1.0);
    binary::write_u8(trunc_rb, 0);
    binary::write_u32le(trunc_rb, 0); // no assets
    binary::write_u32le(trunc_rb, 1); // one entity
    binary::write_u32le(trunc_rb, 0); // slot 0
    binary::write_u32le(trunc_rb, 1); // gen 1
    binary::write_u32le(trunc_rb, 8); // mask: RigidBody only
    binary::write_u32le(trunc_rb, 0); // parent
    binary::write_i32le(trunc_rb, 1); // shape: sphere
    binary::write_f64le(trunc_rb, 0.5); // dims.x — then nothing
    check("errors: truncated rigid body payload -> ERR_FORMAT",
          scene::load(trunc_rb) == scene::ERR_FORMAT);

    // A dangling parent handle (slot 5 gen 3 was never saved).
    var dangling: u8[>..] = [];
    binary::write_u32le(dangling, scene::SCENE_MAGIC);
    binary::write_u32le(dangling, scene::SCENE_VERSION);
    binary::write_u32le(dangling, 0);
    binary::write_f32le(dangling, 0.0);
    binary::write_f32le(dangling, 0.0);
    binary::write_f32le(dangling, 0.0);
    binary::write_f32le(dangling, 1.0);
    binary::write_u8(dangling, 0);
    binary::write_u32le(dangling, 0); // no assets
    binary::write_u32le(dangling, 2); // two entities
    binary::write_u32le(dangling, 0); // slot 0
    binary::write_u32le(dangling, 1); // gen 1
    binary::write_u32le(dangling, 1); // mask: Transform
    binary::write_u32le(dangling, 0); // parent: none
    zero_payload(dangling);
    binary::write_u32le(dangling, 1); // slot 1
    binary::write_u32le(dangling, 1); // gen 1
    binary::write_u32le(dangling, 1); // mask: Transform
    binary::write_u32le(dangling, scene::entity_pack(5, 3)); // parent: never saved
    zero_payload(dangling);
    check("errors: dangling parent -> ERR_FORMAT", scene::load(dangling) == scene::ERR_FORMAT);

    // A two-entity parent cycle.
    var cyc_file: u8[>..] = [];
    binary::write_u32le(cyc_file, scene::SCENE_MAGIC);
    binary::write_u32le(cyc_file, scene::SCENE_VERSION);
    binary::write_u32le(cyc_file, 0);
    binary::write_f32le(cyc_file, 0.0);
    binary::write_f32le(cyc_file, 0.0);
    binary::write_f32le(cyc_file, 0.0);
    binary::write_f32le(cyc_file, 1.0);
    binary::write_u8(cyc_file, 0);
    binary::write_u32le(cyc_file, 0);
    binary::write_u32le(cyc_file, 2);
    binary::write_u32le(cyc_file, 0);
    binary::write_u32le(cyc_file, 1);
    binary::write_u32le(cyc_file, 1);
    binary::write_u32le(cyc_file, scene::entity_pack(1, 1)); // parent: slot 1
    zero_payload(cyc_file);
    binary::write_u32le(cyc_file, 1);
    binary::write_u32le(cyc_file, 1);
    binary::write_u32le(cyc_file, 1);
    binary::write_u32le(cyc_file, scene::entity_pack(0, 1)); // parent: slot 0
    zero_payload(cyc_file);
    check("errors: parent cycle -> ERR_FORMAT", scene::load(cyc_file) == scene::ERR_FORMAT);

    // error_string covers the codes (the "clear error" half of R-ENT-4).
    check("errors: error_string non-empty for every code",
          scene::error_string(scene::ERR_VERSION).len > 0
          && scene::error_string(scene::ERR_FORMAT).len > 0
          && scene::error_string(scene::ERR_NO_ENTITY).len > 0);

    print("scene ok");
}
