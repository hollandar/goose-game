// M6-T7 unit: the asset browser (R-EDIT-5) — the pure surface the
// panel and the re-import watch are built from: the listing helpers
// (basename/split/line_at/row_of, the plan-line parsers, the root
// field), the CPU thumbnail downscale (exact box averages + the
// degenerate paths), the recursive collect over a real temp tree
// (files-then-dirs DFS order, hidden-name skip, the depth cap, the
// missing root), the dependency scan (MeshRenderer mesh/material
// slots + the environment sky, named and unnamed entities), and the
// frame-driven section (the real panel submits over a live directory
// tree, in tree and filter mode).
//
// The re-import itself (mtime poll -> hash compare -> reload) needs
// real file mutations and rides with the integration test
// (test/integration/80_browser), which carries the plan's headline
// criterion. Pure Goose + CPU-only ImGui (no window, no Vulkan —
// 208's pattern). Deterministic stdout vs expected.txt (engine logs
// ride stderr, which the runner does not compare).
import engine from "../../..";
import engine.editor;
import engine.scene;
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

fn has(hay: const u8[:], needle: const u8[:]) -> bool {
    if needle.len > hay.len { return false; }
    var i: i64 = 0;
    while i <= hay.len - needle.len {
        if eq(hay[i..i + needle.len], needle) { return true; }
        i += 1;
    }
    return false;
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

// The thumbnail texel's channel (row-major RGBA8).
fn tb(px: u8[:], size: i64, tx: i64, ty: i64, ch: i64) -> i64 {
    let o = (ty * size + tx) * 4 + ch;
    return px[o];
}

const ROOT:  const u8[:] = "build/browser_unit";
const T1:    const u8[:] = "build/browser_unit/tree1";
const DEPTH: const u8[:] = "build/browser_unit/depth";

fn main() {
    // --- A. The pure helpers ---------------------------------------------
    check("basename: nested",
          eq(editor::browser_basename("a/b/c.glb"), "c.glb"));
    check("basename: flat", eq(editor::browser_basename("abc"), "abc"));
    check("basename: trailing slash", eq(editor::browser_basename("a/"), ""));

    var src: u8[>..] = [];
    format(src, "a\nbb\nccc");
    var lines: u8[:][>..] = [];
    editor::browser_split(src, lines);
    check("split: count", lines.len == 3);
    check("split: views", eq(lines[0], "a") && eq(lines[1], "bb")
                       && eq(lines[2], "ccc"));
    lines.clear();
    var src0: u8[>..] = [];
    editor::browser_split(src0, lines);
    check("split: empty", lines.len == 0);

    check("line_count: empty", editor::browser_line_count("") == 0);
    check("line_count: one", editor::browser_line_count("a") == 1);
    check("line_count: three",
          editor::browser_line_count("a\nbb\ncc") == 3);
    check("line_at: first", eq(editor::browser_line_at("a\nbb", 0), "a"));
    check("line_at: last", eq(editor::browser_line_at("a\nbb", 1), "bb"));
    check("line_at: oob", eq(editor::browser_line_at("a\nbb", 2), ""));
    check("line_at: negative", eq(editor::browser_line_at("a\nbb", -1), ""));
    check("row_of: middle", editor::browser_row_of("a\nbb\ncc", "bb") == 1);
    check("row_of: absent", editor::browser_row_of("a\nbb", "x") == -1);
    check("row_of: empty text", editor::browser_row_of("", "x") == -1);

    check("plan_flag: d", editor::browser_plan_flag("d0:x") == 100);
    check("plan_flag: f", editor::browser_plan_flag("f12:x") == 102);
    check("plan_flag: empty", editor::browser_plan_flag("") == 0);
    check("plan_depth: zero", editor::browser_plan_depth("d0:a/b") == 0);
    check("plan_depth: two digits",
          editor::browser_plan_depth("f12:x") == 12);
    check("plan_path: nested",
          eq(editor::browser_plan_path("d0:a/b/c"), "a/b/c"));
    check("plan_path: none", eq(editor::browser_plan_path("d"), ""));

    var s0 = editor::shell_new();
    check("root_of: default", eq(editor::browser_root_of(s0), "assets"));
    editor::hier_buf_load(s0.browser_root, "myroot");
    check("root_of: field", eq(editor::browser_root_of(s0), "myroot"));
    editor::hier_buf_load(s0.browser_root, "");
    check("root_of: empty falls back",
          eq(editor::browser_root_of(s0), "assets"));

    // --- B. The thumbnail downscale ---------------------------------------
    // Solid 2x2 red -> 1x1 (the exact box average).
    var px: u8[>..] = [];
    var y:  i64     = 0;
    while y < 2 {
        var x: i64 = 0;
        while x < 2 {
            px.push(255); px.push(0); px.push(0); px.push(255);
            x += 1;
        }
        y += 1;
    }
    let t1 = editor::browser_thumb(px, 2, 2, 1);
    check("thumb: solid 1x1",
          t1.len == 4 && t1[0] == 255 && t1[1] == 0 && t1[2] == 0
                      && t1[3] == 255);

    // Average: (0 + 100 + 200 + 255) / 4 = 138 (integer division).
    var px2: u8[>..] = [];
    px2.push(0);   px2.push(0); px2.push(0); px2.push(255);
    px2.push(100); px2.push(0); px2.push(0); px2.push(255);
    px2.push(200); px2.push(0); px2.push(0); px2.push(255);
    px2.push(255); px2.push(0); px2.push(0); px2.push(255);
    let t2 = editor::browser_thumb(px2, 2, 2, 1);
    check("thumb: average 138", t2.len == 4 && t2[0] == 138);

    // 4x4 left-white/right-black -> 2x2: each texel averages one half.
    var px3: u8[>..] = [];
    y = 0;
    while y < 4 {
        var x2: i64 = 0;
        while x2 < 4 {
            var v: u8 = 0;
            if x2 < 2 { v = 255; }
            px3.push(v); px3.push(v); px3.push(v); px3.push(255);
            x2 += 1;
        }
        y += 1;
    }
    let t3 = editor::browser_thumb(px3, 4, 4, 2);
    check("thumb: quadrant TL white",
          t3.len == 16 && tb(t3, 2, 0, 0, 0) == 255
                      && tb(t3, 2, 0, 0, 1) == 255);
    check("thumb: quadrant TR black",
          tb(t3, 2, 1, 0, 0) == 0 && tb(t3, 2, 1, 0, 3) == 255);
    check("thumb: quadrant BL white", tb(t3, 2, 0, 1, 0) == 255);
    check("thumb: quadrant BR black", tb(t3, 2, 1, 1, 0) == 0);

    // Upscale: a 1x1 source tiles every destination texel.
    var px4: u8[>..] = [];
    px4.push(7); px4.push(8); px4.push(9); px4.push(255);
    let t4 = editor::browser_thumb(px4, 1, 1, 2);
    check("thumb: upscale",
          t4.len == 16 && tb(t4, 2, 1, 1, 0) == 7
                      && tb(t4, 2, 1, 1, 1) == 8 && tb(t4, 2, 1, 1, 2) == 9);

    // Degenerate paths: zero-filled output, never a crash.
    let t5 = editor::browser_thumb(px3, 0, 4, 2); // w = 0
    check("thumb: zero width", t5.len == 16 && t5[0] == 0 && t5[15] == 0);
    let t6 = editor::browser_thumb(px3, 4, 4, 0); // size = 0
    check("thumb: zero size", t6.len == 0);
    var empty: u8[>..] = [];
    let t7 = editor::browser_thumb(empty, 4, 4, 2); // short pixels
    check("thumb: short pixels", t7.len == 16 && t7[0] == 0);

    // --- C. The recursive collect over a real tree -------------------------
    check("mkdir build", make_dir("build"));
    check("mkdir root", make_dir(ROOT));
    check("mkdir tree", make_dir(T1));
    check("mkdir sub", make_dir(p2(T1, "/sub")));
    check("mkdir deep", make_dir(p2(T1, "/sub/deep")));
    check("mkdir empty", make_dir(p2(T1, "/empty")));
    check("mkdir hidden", make_dir(p2(T1, "/.hidden")));
    check("write a.glb", write_file(p2(T1, "/a.glb"), "a"));
    check("write b.png", write_file(p2(T1, "/sub/b.png"), "b"));
    check("write c.mat", write_file(p2(T1, "/sub/deep/c.mat"), "c"));
    check("write hidden", write_file(p2(T1, "/.hidden/x.png"), "h"));

    var files: u8[>..] = [];
    var plan:  u8[>..] = [];
    let n1 = editor::browser_collect(T1, files, plan);
    check("collect: count", n1 == 3);
    var want_f: u8[>..] = [];
    format(want_f, "build/browser_unit/tree1/a.glb\n",
                "build/browser_unit/tree1/sub/b.png\n",
                "build/browser_unit/tree1/sub/deep/c.mat");
    check("collect: files order", eq(files, want_f));
    check("collect: plan line count",
          editor::browser_line_count(plan) == 7);
    var want_p: u8[>..] = [];
    format(want_p, "d0:build/browser_unit/tree1\n",
                "f1:build/browser_unit/tree1/a.glb\n",
                "d1:build/browser_unit/tree1/empty\n",
                "d1:build/browser_unit/tree1/sub\n",
                "f2:build/browser_unit/tree1/sub/b.png\n",
                "d2:build/browser_unit/tree1/sub/deep\n",
                "f3:build/browser_unit/tree1/sub/deep/c.mat");
    check("collect: plan order", eq(plan, want_p));
    check("collect: hidden skipped", !has(plan, ".hidden"));

    // The depth cap: a1..a17 under DEPTH; the file inside a16 (depth
    // 16 — within BROWSER_MAX_DEPTH) is collected, the one inside a17
    // is not (the dir is never visited).
    var cur: u8[>..] = [];
    format(cur, DEPTH);
    check("mkdir depth root", make_dir(cur));
    var k: i64 = 1;
    while k <= 17 {
        format(cur, "/a", str(k));
        check("mkdir chain", make_dir(cur));
        k += 1;
    }
    var cur16: u8[>..] = [];
    format(cur16, DEPTH);
    k = 1;
    while k <= 16 {
        format(cur16, "/a", str(k));
        k += 1;
    }
    check("write f16", write_file(p2(cur16, "/f16.glb"), "1"));
    check("write f17", write_file(p2(cur, "/f17.glb"), "2"));

    files.clear();
    plan.clear();
    let n2 = editor::browser_collect(DEPTH, files, plan);
    check("collect: depth cap count", n2 == 1);
    check("collect: depth cap file",
          has(files, "f16.glb") && !has(files, "f17.glb"));

    // A missing root yields nothing (no crash, empty outputs).
    files.clear();
    plan.clear();
    let n3 = editor::browser_collect("build/browser_unit_nothere",
                                     files, plan);
    check("collect: missing root",
          n3 == 0 && files.len == 0 && plan.len == 0);

    // --- D. The dependency scan --------------------------------------------
    scene::clear();
    let i_glb = scene::asset_add("test/fixtures/gltf/boxy.glb", 11);
    let i_png = scene::asset_add("test/fixtures/tiny.png", 22);
    scene::asset_add("unused/thing.glb", 33);
    let e1 = scene::entity_new();
    scene::transform_set(e1, scene::Transform { .. });
    scene::name_set(e1, "hero");
    var mr = scene::MeshRenderer { .. };
    mr.mesh = i_glb;
    mr.material = i_png;
    scene::mesh_renderer_set(e1, mr);
    let e2 = scene::entity_new();
    scene::transform_set(e2, scene::Transform { .. });
    // Unnamed: the deps line falls back to "entity <id>".
    var mr2 = scene::MeshRenderer { .. };
    mr2.mesh = i_glb;
    scene::mesh_renderer_set(e2, mr2);
    var env = scene::environment_get();
    env.tex = i_png;
    scene::environment_set(env);

    var deps: u8[>..] = [];
    let d1 = editor::browser_deps("test/fixtures/gltf/boxy.glb", deps);
    check("deps: mesh count", d1 == 2);
    var want: u8[>..] = [];
    format(want, "hero (mesh)\nentity ", str(e2), " (mesh)");
    check("deps: mesh lines", eq(deps, want));

    deps.clear();
    let d2 = editor::browser_deps("test/fixtures/tiny.png", deps);
    check("deps: tex count", d2 == 2);
    var want2: u8[>..] = [];
    format(want2, "hero (material)\nenvironment (sky)");
    check("deps: tex lines", eq(deps, want2));

    deps.clear();
    let d3 = editor::browser_deps("unused/thing.glb", deps);
    check("deps: unused", d3 == 0 && deps.len == 0);

    // --- E. Frame-driven: the panel submits over a live tree ---------------
    let c = imgui::context_create();
    check("frame: ctx", c.ctx != 0);
    var aw: i32 = 0;
    var ah: i32 = 0;
    check("frame: font atlas",
          imgui::font_atlas_fetch(c, aw, ah) == imgui::ERR_OK);
    var s = editor::shell_new();
    check("frame: init", editor::shell_init(s, c, "") == imgui::ERR_OK);
    editor::hier_buf_load(s.browser_root, T1);
    var sel = editor::selection_new();
    var noevs: engine::Event[>..] = [];
    // Tree mode: the plan walk submits tree nodes + drag sources.
    check("frame: tree mode",
          editor::shell_frame(s, sel, c, 1280, 720, 1.0 / 60.0,
                              noevs) == imgui::ERR_OK);
    // Filter mode: the flat matching rows.
    editor::hier_buf_load(s.browser_filter, "b");
    check("frame: filter mode",
          editor::shell_frame(s, sel, c, 1280, 720, 1.0 / 60.0,
                              noevs) == imgui::ERR_OK);
    editor::hier_buf_load(s.browser_filter, "");
    check("frame: tree again",
          editor::shell_frame(s, sel, c, 1280, 720, 1.0 / 60.0,
                              noevs) == imgui::ERR_OK);
    imgui::context_destroy(c);

    // --- Cleanup: files first, then the dirs bottom-up ----------------------
    delete_file(p2(T1, "/a.glb"));
    delete_file(p2(T1, "/sub/b.png"));
    delete_file(p2(T1, "/sub/deep/c.mat"));
    delete_file(p2(T1, "/.hidden/x.png"));
    delete_dir(p2(T1, "/sub/deep"));
    delete_dir(p2(T1, "/sub"));
    delete_dir(p2(T1, "/empty"));
    delete_dir(p2(T1, "/.hidden"));
    delete_dir(T1);
    delete_file(p2(cur16, "/f16.glb"));
    delete_file(p2(cur, "/f17.glb"));
    k = 17;
    while k >= 1 {
        var p: u8[>..] = [];
        format(p, DEPTH, "/a", str(k));
        delete_dir(p);
        k -= 1;
    }
    delete_dir(DEPTH);
    delete_dir(ROOT);

    scene::clear();
    print("browser ok");
}
