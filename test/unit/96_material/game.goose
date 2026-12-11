// M1-T6 unit: material mapping & uniform layout (R-ASSET-7, ADR-05).
// boxy.glb embedded (no cwd dependency for the glTF half): the Red /
// BlueTex material factors map 1:1 into the reflected std140 block
// (golden values from tools/gen_gltf_fixtures.py), texture slots carry
// glTF image indices, the default material holds the glTF defaults,
// .mat save/load round-trips byte-stably, and malformed sidecars fail
// strictly (default + false). The compile-time layout gate
// (mat_check_layout's const asserts) fires when main specializes: a
// regenerated material.slang with a changed block fails the build here.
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

fn eqtex(a: assets::MaterialTex, b: assets::MaterialTex) -> bool {
    return a.base_color == b.base_color && a.metal_rough == b.metal_rough
        && a.normal == b.normal && a.occlusion == b.occlusion
        && a.emissive == b.emissive;
}

// Exact equality: every value in this test is an exact binary fraction
// (and the .mat round trip goes through Goose's round-trip float text).
fn eqm(a: assets::Material, b: assets::Material) -> bool {
    if a.variant != b.variant { return false; }
    if !eqtex(a.tex, b.tex) { return false; }
    for i in 0..16 {
        if a.params[i] != b.params[i] { return false; }
    }
    return true;
}

fn eqb(a: u8[:], b: u8[:]) -> bool {
    if a.len != b.len { return false; }
    for i in 0..a.len {
        if a[i] != b[i] { return false; }
    }
    return true;
}

fn main() {
    // Compile-time layout gate (PLAN M1-T6's "compile-time assert").
    assets::mat_check_layout();

    var doc = assets::gltf_load_mem(BOXY);
    check("load", doc.handle != 0);
    check("material count", assets::gltf_material_count(doc) == 2);

    // --- glTF mapping goldens ------------------------------------------------
    // Red: baseColorFactor [1,0,0,1], metallicFactor 0, roughnessFactor
    // 0.5, no emissive (-> 0), no textures.
    let red, rok = assets::gltf_material(doc, 0);
    check("red: maps", rok);
    check("red: base color", red.params[0] == 1.0 && red.params[1] == 0.0
          && red.params[2] == 0.0 && red.params[3] == 1.0);
    check("red: metal/rough", red.params[4] == 0.0 && red.params[5] == 0.5);
    check("red: emissive zero", red.params[8] == 0.0 && red.params[9] == 0.0
          && red.params[10] == 0.0);
    check("red: tiling/offset identity", red.params[12] == 1.0
          && red.params[13] == 1.0 && red.params[14] == 0.0
          && red.params[15] == 0.0);
    check("red: no textures", red.tex.base_color == -1
          && red.tex.metal_rough == -1 && red.tex.normal == -1
          && red.tex.occlusion == -1 && red.tex.emissive == -1);
    check("red: variant 0", red.variant == 0);

    // BlueTex: base white, metallic 0, roughness 1, baseColorTexture
    // -> image index 0 (the fixture's only image).
    let blue, bok = assets::gltf_material(doc, 1);
    check("blue: maps", bok);
    check("blue: base white", blue.params[0] == 1.0 && blue.params[1] == 1.0
          && blue.params[2] == 1.0 && blue.params[3] == 1.0);
    check("blue: metal/rough", blue.params[4] == 0.0 && blue.params[5] == 1.0);
    check("blue: base_color tex = image 0", blue.tex.base_color == 0);
    check("blue: other texs none", blue.tex.metal_rough == -1
          && blue.tex.normal == -1 && blue.tex.occlusion == -1
          && blue.tex.emissive == -1);

    // Invalid indices: the default material + false.
    let def = assets::material_default();
    let bad, badok = assets::gltf_material(doc, 5);
    check("bad index fails", !badok && eqm(bad, def));
    let bad2, bad2ok = assets::gltf_material(doc, -1);
    check("negative index fails", !bad2ok);
    let bad3, bad3ok = assets::gltf_material(assets::GltfDoc { 0 }, 0);
    check("dead doc fails", !bad3ok);

    // --- default material (glTF defaults for missing pbrMetallicRoughness) ---
    check("default: base white", def.params[0] == 1.0 && def.params[1] == 1.0
          && def.params[2] == 1.0 && def.params[3] == 1.0);
    check("default: metal/rough 1", def.params[4] == 1.0
          && def.params[5] == 1.0);
    check("default: emissive zero", def.params[8] == 0.0
          && def.params[9] == 0.0 && def.params[10] == 0.0);
    check("default: tiling identity", def.params[12] == 1.0
          && def.params[13] == 1.0 && def.params[14] == 0.0
          && def.params[15] == 0.0);
    check("default: texs -1", def.tex.base_color == -1
          && def.tex.metal_rough == -1 && def.tex.normal == -1
          && def.tex.occlusion == -1 && def.tex.emissive == -1);
    check("default: variant 0", def.variant == 0);

    // --- .mat round trip ------------------------------------------------------
    var m = assets::material_default();
    m.params[0] = 0.25; m.params[1] = 0.5;  m.params[2] = 0.125;
    m.params[5] = 0.75;
    m.params[8] = -0.5; m.params[9] = 0.25; m.params[10] = 0.0625;
    m.params[12] = 2.0; m.params[13] = 3.0;
    m.params[14] = 0.5; m.params[15] = -0.25;
    m.tex.base_color = 3; m.tex.normal = 7; m.tex.emissive = 11;
    m.variant = 9;
    let text = assets::mat_save_text(m);
    let m2, lok = assets::mat_load_text(text);
    check("mat: round trip", lok && eqm(m, m2));
    // Saving the loaded material reproduces the text byte for byte.
    let text2 = assets::mat_save_text(m2);
    check("mat: save deterministic", eqb(text, text2));

    // --- strict load failures (each: default + false + logged) ---------------
    let f1, ok1 = assets::mat_load_text("{ not json");
    check("mat: malformed fails", !ok1 && eqm(f1, def));
    let f2, ok2 = assets::mat_load_text("{\"params\": {}}");
    check("mat: missing sections fail", !ok2 && eqm(f2, def));
    let f3, ok3 = assets::mat_load_text(str(
        "{\"params\": {\"base_color\": [1, 0, 0]}, ",
        "\"textures\": {}, \"variant\": 0}"));
    check("mat: short array fails", !ok3);
    let f4, ok4 = assets::mat_load_text(str(
        "{\"params\": {\"base_color\": [1, 0, 0, \"red\"], ",
        "\"metal_rough\": [0, 0.5], \"emissive\": [0, 0, 0], ",
        "\"tiling\": [1, 1], \"offset\": [0, 0]}, ",
        "\"textures\": {}, \"variant\": 0}"));
    check("mat: non-number fails", !ok4);
    let f5, ok5 = assets::mat_load_text(str(
        "{\"params\": {\"base_color\": [1, 1, 1, 1], ",
        "\"metal_rough\": [0, 1], \"emissive\": [0, 0, 0], ",
        "\"tiling\": [1, 1], \"offset\": [0, 0]}, ",
        "\"textures\": {\"base_color\": -1}, \"variant\": 0}"));
    check("mat: missing tex slot fails", !ok5);
    let f6, ok6 = assets::mat_load_text(str(
        "{\"params\": {\"base_color\": [1, 1, 1, 1], ",
        "\"metal_rough\": [0, 1], \"emissive\": [0, 0, 0], ",
        "\"tiling\": [1, 1], \"offset\": [0, 0]}, ",
        "\"textures\": {\"base_color\": -1, \"metal_rough\": -1, ",
        "\"normal\": -1, \"occlusion\": -1, \"emissive\": -1}, ",
        "\"variant\": 1.5}"));
    check("mat: fractional variant fails", !ok6);

    // --- file round trip (cwd = repo root under run_tests.py) -----------------
    let dir_ok = make_dir("build/test-results");
    check("mat: artifact dir", dir_ok);
    let saved = assets::mat_save_file("build/test-results/mat-roundtrip.mat", m);
    check("mat: file save", saved);
    let m3, flok = assets::mat_load_file("build/test-results/mat-roundtrip.mat");
    check("mat: file round trip", flok && eqm(m, m3));
    let missing, mOK = assets::mat_load_file("build/test-results/nope.mat");
    check("mat: missing file fails", !mOK && eqm(missing, def));

    assets::gltf_destroy(doc);
    print("material ok");
}
