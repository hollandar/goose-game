// M6-T7 integration: the re-import watch & the dependency view
// (R-ASSET-6, R-EDIT-5) — the plan's headline criterion on real
// files: modify the fixture .glb on disk -> the asset hash updates
// and the scene mesh changes WITHOUT a restart (the registry reload +
// the table refresh, driven by the mtime poll over a temp-dir copy),
// plus the watch's edge cases (a touch without a content change
// reloads nothing; a delete survives a poll; a recreate with changed
// bytes reloads), the dependency list over the fixture graph
// (MeshRenderer mesh/material slots + the environment sky), and the
// drag-to-assign helpers (import + set the slot; a missing file
// fails with ERR_NO_ASSET, not a crash).
//
// Headless by design — the whole path is CPU (file bytes -> registry
// decode -> table); no window, no Vulkan. Deterministic stdout vs
// expected.txt (registry/engine logs ride stderr, which the runner
// does not compare).
import engine from "../../..";
import engine.editor;
import engine.scene;
import engine.assets;
import std;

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

// The loaded glTF's mesh 0 prim 0 vertex count (0 = not loaded / no
// mesh) — the "scene mesh changed" observable: a re-import swaps the
// doc, so the vertex count follows the new bytes.
fn pvr(path: const u8[:]) -> i64 {
    let doc = assets::registry_gltf(path);
    if doc.handle == 0 { return 0; }
    if assets::gltf_mesh_count(doc) < 1 { return 0; }
    return assets::gltf_prim_vert_count(doc, 0, 0);
}

const ROOT: const u8[:] = "build/browser_integration";
const PROP: const u8[:] = "build/browser_integration/prop.glb";
// The two fixture .glbs: boxy.glb's mesh 0 has 3 verts, stress64.glb's
// has 4 — a content change the mesh data visibly follows.
const BOXY:   const u8[:] = embed_file("../../../test/fixtures/gltf/boxy.glb");
const STRESS: const u8[:] = embed_file("../../../test/fixtures/gltf/stress64.glb");

fn main() {
    // --- A. Re-import: modify the .glb on disk -----------------------------
    check("mkdir build", make_dir("build"));
    check("mkdir root", make_dir(ROOT));
    check("write prop (boxy)", write_file(PROP, BOXY));

    scene::clear();
    let idx = editor::browser_import(PROP);
    check("import: idx", idx != 0);
    let h_boxy, ok1 = assets::file_hash(PROP);
    check("import: hash readable", ok1);
    check("import: registry hash", assets::registry_hash(PROP) == h_boxy);
    check("import: table hash", scene::asset_hash(idx) == h_boxy);
    check("import: mesh verts 3", pvr(PROP) == 3);

    // The entity references the asset — the reference must survive the
    // re-import (the table index stays valid).
    let e1 = scene::entity_new();
    scene::transform_set(e1, scene::Transform { .. });
    scene::name_set(e1, "prop_ent");
    var mr = scene::MeshRenderer { .. };
    mr.mesh = idx;
    scene::mesh_renderer_set(e1, mr);

    // Modify the file on disk (the stress64 bytes).
    check("modify prop (stress)", write_file(PROP, STRESS));
    let reloaded = editor::browser_poll();
    check("poll: reloaded 1", reloaded == 1);
    let h_stress, ok2 = assets::file_hash(PROP);
    check("poll: hashes differ", h_stress != h_boxy);
    check("poll: registry hash updated",
          assets::registry_hash(PROP) == h_stress);
    check("poll: table hash updated", scene::asset_hash(idx) == h_stress);
    check("poll: mesh verts 4 (no restart)", pvr(PROP) == 4);
    let mr2, ok3 = scene::mesh_renderer_get(e1);
    check("poll: entity ref survives", ok3 && mr2.mesh == idx);

    // --- B. A touch without a content change --------------------------------
    // Same bytes, fresh mtime: the poll stats, the hash matches, no
    // reload — and the watch stays live (the next real change fires).
    check("touch prop (same bytes)", write_file(PROP, STRESS));
    let re2 = editor::browser_poll();
    check("poll: touch reloads nothing", re2 == 0);
    check("rewrite prop (boxy)", write_file(PROP, BOXY));
    let re3 = editor::browser_poll();
    check("poll: watch still live", re3 == 1 && pvr(PROP) == 3);

    // --- C. Delete, then recreate with changed bytes -------------------------
    check("delete prop", delete_file(PROP));
    let re4 = editor::browser_poll();
    check("poll: deleted survives", re4 == 0);
    check("recreate prop (stress)", write_file(PROP, STRESS));
    let re5 = editor::browser_poll();
    check("poll: recreate reloads", re5 == 1 && pvr(PROP) == 4);

    // --- D. The dependency view over the fixture graph ----------------------
    scene::clear();
    let i_glb = editor::browser_import("test/fixtures/gltf/boxy.glb");
    let i_png = editor::browser_import("test/fixtures/tiny.png");
    check("deps: imports", i_glb != 0 && i_png != 0);
    let e2 = scene::entity_new();
    scene::transform_set(e2, scene::Transform { .. });
    scene::name_set(e2, "room_ent");
    var mr3 = scene::MeshRenderer { .. };
    mr3.mesh = i_glb;
    scene::mesh_renderer_set(e2, mr3);
    let e3 = scene::entity_new();
    scene::transform_set(e3, scene::Transform { .. });
    scene::name_set(e3, "tex_ent");
    var mr4 = scene::MeshRenderer { .. };
    mr4.material = i_png;
    scene::mesh_renderer_set(e3, mr4);
    var env = scene::environment_get();
    env.tex = i_png;
    scene::environment_set(env);

    var deps: u8[>..] = [];
    let dn = editor::browser_deps("test/fixtures/gltf/boxy.glb", deps);
    check("deps: glb count", dn == 1);
    check("deps: glb line", eq(deps, "room_ent (mesh)"));
    deps.clear();
    let dn2 = editor::browser_deps("test/fixtures/tiny.png", deps);
    check("deps: png count", dn2 == 2);
    check("deps: png lines",
          eq(deps, "tex_ent (material)\nenvironment (sky)"));
    deps.clear();
    let dn3 = editor::browser_deps("test/fixtures/gltf/boxy.gltf", deps);
    check("deps: unused path", dn3 == 0 && deps.len == 0);

    // --- E. The drag-to-assign helpers (import + set the slot) --------------
    let e4 = scene::entity_new();
    scene::transform_set(e4, scene::Transform { .. });
    check("assign: mesh rc",
          editor::browser_assign_mesh(e4, "test/fixtures/gltf/boxy.glb") == 0);
    let mr5, ok5 = scene::mesh_renderer_get(e4);
    check("assign: mesh slot", ok5 && mr5.mesh == i_glb);
    check("assign: material rc",
          editor::browser_assign_mat(e4, "test/fixtures/tiny.png") == 0);
    let mr6, ok6 = scene::mesh_renderer_get(e4);
    check("assign: material slot", ok6 && mr6.material == i_png);
    check("assign: env rc",
          editor::browser_assign_env("test/fixtures/tiny.png") == 0);
    let env2 = scene::environment_get();
    check("assign: env slot", env2.tex == i_png);
    // A missing file: the import fails -> ERR_NO_ASSET (the registry's
    // error log rides stderr; stdout stays clean).
    check("assign: missing file",
          editor::browser_assign_mesh(e4, "build/browser_nothere.glb")
              == scene::ERR_NO_ASSET);

    // --- Cleanup -------------------------------------------------------------
    editor::browser_watch_clear();
    assets::registry_unload(PROP);
    assets::registry_unload("test/fixtures/gltf/boxy.glb");
    assets::registry_unload("test/fixtures/tiny.png");
    scene::clear();
    delete_file(PROP);
    delete_dir(ROOT);

    print("browser integration ok");
}
