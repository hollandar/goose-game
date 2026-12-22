// M6-T8 unit: the material editor's CPU surface (R-EDIT-7, R-ASSET-7) —
// the reflection-driven param spec (the mat_param table over the
// reflected std140 offsets), the shell's material state (defaults, the
// path field's seeding + fallback), the Save/Load pair over a real temp
// file (.mat round-trip equality through the editor's state), the
// unknown-param tolerance (a file with extra keys loads its known
// subset — the parser warns on stderr, which the runner does not
// compare — instead of failing; a malformed file fails gracefully), and
// the frame-driven panel (it submits over a live ImGui context, with
// and without a preview texture). Pure Goose + CPU-only ImGui (no
// window, no Vulkan — 209's pattern); the GPU preview readback rides
// with the integration test (test/integration/81_mat_preview), which
// carries the plan's headline criterion. Deterministic stdout vs
// expected.txt.
import engine from "../../..";
import engine.editor;
import engine.assets;
import engine.imgui;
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

fn near(a: f32, b: f32) -> bool {
    let d = a - b;
    let ad = if d < 0.0 { -d } else { d };
    return ad < 0.000001;
}

// Path join (the format pattern — no string concat in the codebase).
fn p2(a: const u8[:], b: const u8[:]) -> u8[>..] {
    var out: u8[>..] = [];
    format(out, a, b);
    return out;
}

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

// Two materials equal: the block + the texture slots + the variant.
fn eqm(a: assets::Material, b: assets::Material) -> bool {
    var i: i64 = 0;
    while i < 16 {
        if !near(a.params[i], b.params[i]) { return false; }
        i += 1;
    }
    return a.tex.base_color == b.tex.base_color
        && a.tex.metal_rough == b.tex.metal_rough
        && a.tex.normal == b.tex.normal
        && a.tex.occlusion == b.tex.occlusion
        && a.tex.emissive == b.tex.emissive
        && a.variant == b.variant;
}

const ROOT: const u8[:] = "build/material_unit";
const T1:   const u8[:] = "build/material_unit/tree1";

fn main() {
    // --- A. The param spec over the reflected block -------------------------
    check("spec: count", editor::MAT_PARAM_COUNT == 6);
    // The rows in layout order: base_color (4), metallic, roughness,
    // emissive (3), tiling (2), offset (2) — the indices ARE the
    // reflection's std140 offsets / 4 (assets::MAT_F_*).
    check("spec: base color",
          editor::mat_param(0).kind == editor::MAT_PK_COLOR
          && editor::mat_param(0).idx == assets::MAT_F_BASE_COLOR
          && editor::mat_param(0).n == 4);
    check("spec: metallic",
          editor::mat_param(1).kind == editor::MAT_PK_SCALAR
          && editor::mat_param(1).idx == assets::MAT_F_METAL_ROUGH
          && editor::mat_param(1).n == 1);
    check("spec: roughness",
          editor::mat_param(2).idx == assets::MAT_F_METAL_ROUGH + 1
          && editor::mat_param(2).n == 1);
    check("spec: emissive",
          editor::mat_param(3).kind == editor::MAT_PK_COLOR
          && editor::mat_param(3).idx == assets::MAT_F_EMISSIVE
          && editor::mat_param(3).n == 3);
    check("spec: tiling",
          editor::mat_param(4).kind == editor::MAT_PK_VEC2
          && editor::mat_param(4).idx == assets::MAT_F_TILING
          && editor::mat_param(4).n == 2);
    check("spec: offset",
          editor::mat_param(5).idx == assets::MAT_F_OFFSET
          && editor::mat_param(5).n == 2);
    // Every row stays inside the 16-float block.
    var i: i64 = 0;
    while i < editor::MAT_PARAM_COUNT {
        let p = editor::mat_param(i);
        check("spec: in block", p.idx >= 0 && p.idx + p.n <= 16);
        i += 1;
    }
    // The labels + the out-of-range fallbacks.
    check("name: base color", eq(editor::mat_param_name(0), "Base Color"));
    check("name: roughness", eq(editor::mat_param_name(2), "Roughness"));
    check("name: offset", eq(editor::mat_param_name(5), "Offset"));
    check("name: oob", eq(editor::mat_param_name(6), ""));
    check("spec: oob", editor::mat_param(6).n == 0);

    // --- B. The shell's material state ---------------------------------------
    var s = editor::shell_new();
    check("shell: materials visible", s.show_materials == 1);
    check("shell: no preview", s.mat_preview_tex == 0);
    check("shell: no status", s.mat_status == 0);
    let d = assets::material_default();
    check("shell: mat default", eqm(s.mat, d));
    check("shell: path empty", editor::hier_buf_len(s.mat_path_buf) == 0);
    // The path fallback (an empty field resolves to the default).
    check("path: fallback",
          eq(editor::mat_editor_path(s), "assets/edited.mat"));
    let c = imgui::context_create();
    check("frame: ctx", c.ctx != 0);
    var aw: i32 = 0;
    var ah: i32 = 0;
    check("frame: font atlas",
          imgui::font_atlas_fetch(c, aw, ah) == imgui::ERR_OK);
    check("shell: init", editor::shell_init(s, c, "") == imgui::ERR_OK);
    // shell_init seeds the path field (the browser root's rule).
    check("shell: path seeded",
          eq(editor::mat_editor_path(s), "assets/edited.mat"));

    // --- C. The Save/Load round trip over a real file -----------------------
    check("mkdir build", make_dir("build"));
    check("mkdir root", make_dir(ROOT));
    check("mkdir tree", make_dir(T1));
    let path = p2(T1, "/edited.mat");
    // A distinctive material: every field family exercised.
    s.mat.params[assets::MAT_F_BASE_COLOR] = 0.9;
    s.mat.params[assets::MAT_F_BASE_COLOR + 1] = 0.2;
    s.mat.params[assets::MAT_F_BASE_COLOR + 2] = 0.1;
    s.mat.params[assets::MAT_F_METAL_ROUGH] = 0.3;
    s.mat.params[assets::MAT_F_METAL_ROUGH + 1] = 0.6;
    s.mat.params[assets::MAT_F_EMISSIVE] = 0.1;
    s.mat.params[assets::MAT_F_TILING] = 2.0;
    s.mat.params[assets::MAT_F_TILING + 1] = 3.0;
    s.mat.params[assets::MAT_F_OFFSET + 1] = -0.25;
    s.mat.tex.base_color = 7;
    s.mat.tex.normal = 2;
    s.mat.tex.emissive = 4;
    editor::hier_buf_load(s.mat_path_buf, path);
    check("save: ok", editor::mat_editor_save(s) == editor::MAT_ST_SAVED);
    check("save: status", s.mat_status == editor::MAT_ST_SAVED);
    check("save: file exists", file_exists(path));
    let saved = s.mat;
    // Wreck the state, then load it back.
    s.mat = assets::material_default();
    check("load: ok", editor::mat_editor_load(s) == editor::MAT_ST_LOADED);
    check("load: status", s.mat_status == editor::MAT_ST_LOADED);
    check("load: round trip", eqm(s.mat, saved));

    // --- D. Unknown params warn (not crash); malformed fails gracefully ------
    // A schema-valid file with extra keys at every level: the parser
    // warns on stderr (LOG_WARN — the runner compares stdout only) and
    // loads the known subset.
    var txt: u8[>..] = [];
    format(txt, "{\n",
           "  \"params\": {\n",
           "    \"base_color\": [0.5, 0.25, 0.75, 1.0],\n",
           "    \"metal_rough\": [0.0, 1.0],\n",
           "    \"emissive\": [0.0, 0.0, 0.0],\n",
           "    \"tiling\": [1.0, 1.0],\n",
           "    \"offset\": [0.0, 0.0],\n",
           "    \"bogus\": [1.0]\n",
           "  },\n",
           "  \"textures\": {\n",
           "    \"base_color\": -1,\n",
           "    \"metal_rough\": -1,\n",
           "    \"normal\": -1,\n",
           "    \"occlusion\": -1,\n",
           "    \"emissive\": -1,\n",
           "    \"unused_slot\": 3\n",
           "  },\n",
           "  \"extra_top\": 1,\n",
           "  \"variant\": 0\n",
           "}\n");
    let upath = p2(T1, "/unknown.mat");
    check("write unknown.mat", write_file(upath, txt));
    editor::hier_buf_load(s.mat_path_buf, upath);
    check("unknown: loads", editor::mat_editor_load(s) == editor::MAT_ST_LOADED);
    check("unknown: known fields",
          near(s.mat.params[assets::MAT_F_BASE_COLOR], 0.5)
          && near(s.mat.params[assets::MAT_F_BASE_COLOR + 1], 0.25)
          && near(s.mat.params[assets::MAT_F_BASE_COLOR + 2], 0.75)
          && near(s.mat.params[assets::MAT_F_METAL_ROUGH + 1], 1.0));
    // A malformed file (no params object) fails gracefully — the state
    // keeps the previously loaded material, the status records the fail.
    let badpath = p2(T1, "/bad.mat");
    check("write bad.mat", write_file(badpath, "{ \"nope\": 1 }\n"));
    editor::hier_buf_load(s.mat_path_buf, badpath);
    check("malformed: fails", editor::mat_editor_load(s) == editor::MAT_ST_FAIL);
    check("malformed: status", s.mat_status == editor::MAT_ST_FAIL);

    // --- E. Frame-driven: the panel submits ----------------------------------
    var sel = editor::selection_new();
    var noevs: engine::Event[>..] = [];
    // Without a preview texture: the panel runs, the image branch skips.
    check("frame: panel",
          editor::shell_frame(s, sel, c, 1280, 720, 1.0 / 60.0,
                              noevs) == imgui::ERR_OK);
    var wr = imgui::WindowRect { x: 0, y: 0, w: 0, h: 0 };
    check("frame: materials window",
          imgui::window_info(c, "Materials", wr) == 1);
    check("frame: right column", wr.x > 1280.0 * 0.6);
    // With a (fake) preview texture: the image branch submits without
    // a crash (the CPU-only context records the command; the root's
    // draw loop binds the real texture in the editor root).
    s.mat_preview_tex = 1;
    check("frame: with preview",
          editor::shell_frame(s, sel, c, 1280, 720, 1.0 / 60.0,
                              noevs) == imgui::ERR_OK);
    // The hidden-panel semantics (absent while hidden, restored when
    // re-shown) ride with 50_editor's fresh-context cycle — ImGui
    // keeps a submitted window's entry in its hash, so the check
    // needs a context that never submitted it.
    imgui::context_destroy(c);

    // --- Cleanup: files first, then the dirs --------------------------------
    delete_file(path);
    delete_file(upath);
    delete_file(badpath);
    delete_dir(T1);
    delete_dir(ROOT);
    print("material editor ok");
}
