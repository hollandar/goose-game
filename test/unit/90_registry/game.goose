// M1-T4 unit: asset registry (R-ASSET-4). path -> refcounted handles:
// load-once, shared slots, unload frees CPU + GPU slots (counters),
// missing-file / bad-extension errors log + return false. The registry
// is inherently path-based (R-ASSET-4 maps logical paths), so fixtures
// load through repo-relative paths (run_tests.py runs cwd = repo root).
// The GPU half (registry_upload -> shared slot -> unload frees it)
// runs only where a device exists, with 70_texture's parity pattern.
import engine from "../../..";
import engine.render;
import engine.assets;
import std;
import os;

const GLB:  const u8[:] = "test/fixtures/gltf/boxy.glb";
const GLTF: const u8[:] = "test/fixtures/gltf/boxy.gltf";
const PNG:  const u8[:] = "test/fixtures/quad.png";
const BIN:  const u8[:] = "test/fixtures/gltf/boxy.bin";
const SINK: const u8[:] = "build/registry-log-test.log";

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

fn eq(a: u8[:], b: u8[:]) -> bool {
    if a.len != b.len { return false; }
    for i in 0..a.len {
        if a[i] != b[i] { return false; }
    }
    return true;
}

// Substring search (the sink log is small).
fn find_sub(hay: const u8[:], needle: const u8[:]) -> i64 {
    if needle.len > hay.len { return -1; }
    for i in 0..(hay.len - needle.len + 1) {
        var ok = true;
        for j in 0..needle.len {
            if hay[i + j] != needle[j] { ok = false; break; }
        }
        if ok { return i; }
    }
    return -1;
}

fn main() {
    // --- error paths: logged + false, nothing loaded -------------------------
    check("sink on", engine::log_add_file_sink(SINK));
    check("missing glb", !assets::registry_load("test/fixtures/gltf/no_such.glb"));
    check("missing png", !assets::registry_load("test/fixtures/quad-nope.png"));
    check("bad extension", !assets::registry_load(BIN));
    var long: u8[>..] = [];
    for i in 0..300 { long.append("a"); }
    check("path too long", !assets::registry_load(long));
    check("nothing loaded", assets::registry_count() == 0);

    // --- load: glTF (both containers) + texture -------------------------------
    check("load glb", assets::registry_load(GLB));
    check("kind gltf", assets::registry_kind(GLB) == assets::KIND_GLTF);
    check("refcount 1", assets::registry_refcount(GLB) == 1);
    check("hash nonzero", assets::registry_hash(GLB) != 0);
    var doc = assets::registry_gltf(GLB);
    check("doc sane", doc.handle != 0 && assets::gltf_mesh_count(doc) == 2);
    check("load gltf", assets::registry_load(GLTF));
    var doc2 = assets::registry_gltf(GLTF);
    check("doc2 sane", doc2.handle != 0 && assets::gltf_mesh_count(doc2) == 2);
    check("gltf live 2", assets::gltf_live_count() == 2);
    check("load png", assets::registry_load(PNG));
    check("kind texture", assets::registry_kind(PNG) == assets::KIND_TEXTURE);
    check("image dims", assets::registry_image(PNG).width == 4
          && assets::registry_image(PNG).height == 4);
    check("image live 1", assets::image_live_count() == 1);
    check("count 3", assets::registry_count() == 3);
    // Cross-kind getters stay empty (a gltf path has no image, etc.).
    check("gltf getter on png", assets::registry_gltf(PNG).handle == 0);
    check("image getter on glb", assets::registry_image(GLB).handle == 0);
    check("tex getter empty", assets::registry_texture(PNG).handle == 0);
    // Pixels survive the registry hop (same decode M1-T2 verified).
    var px = assets::image_pixels(assets::registry_image(PNG));
    check("pixels", px.len == 64 && px[0] == 255 && px[1] == 0
          && px[2] == 0 && px[3] == 255);

    // --- glTF lifecycle: load-once, refcount, unload frees the slot -----------
    check("reload glb", assets::registry_load(GLB));
    check("same handle", assets::registry_gltf(GLB).handle == doc.handle);
    check("refcount 2", assets::registry_refcount(GLB) == 2);
    check("gltf live still 2", assets::gltf_live_count() == 2);
    check("unload glb x1", assets::registry_unload(GLB));
    check("refcount 1 after unload", assets::registry_refcount(GLB) == 1);
    check("still loaded", assets::registry_gltf(GLB).handle != 0);
    check("gltf live still 2", assets::gltf_live_count() == 2);
    check("unload glb x2", assets::registry_unload(GLB));
    check("gltf live 1", assets::gltf_live_count() == 1);
    check("entry gone", assets::registry_kind(GLB) == assets::KIND_NONE
          && assets::registry_gltf(GLB).handle == 0);
    check("unload unknown", !assets::registry_unload(GLB));

    // --- texture CPU lifecycle -------------------------------------------------
    check("unload png", assets::registry_unload(PNG));
    check("image live 0", assets::image_live_count() == 0);
    check("png gone", assets::registry_kind(PNG) == assets::KIND_NONE);
    check("reload png", assets::registry_load(PNG));

    // --- GPU: upload shares one slot; unload frees it (counter) ----------------
    var d = render::init(false, "");
    if d.handle != 0 {
        var base_t = assets::texture_live_count();
        var tex = assets::registry_upload(PNG, d.handle, true, true);
        check("gpu: upload", tex.handle != 0 && tex.mip_levels == 3);
        check("gpu: live +1", assets::texture_live_count() == base_t + 1);
        check("gpu: wait", assets::texture_wait(tex));
        var rb = assets::texture_readback(tex, 0);
        check("gpu: readback == source", eq(rb, px));
        // Second upload: the same slot (load once, share — R-ASSET-4).
        var tex2 = assets::registry_upload(PNG, d.handle, true, true);
        check("gpu: shared slot", tex2.handle == tex.handle);
        check("gpu: registry_texture", assets::registry_texture(PNG).handle == tex.handle);
        // Unload at refcount 0 frees the GPU slot (counter back to base).
        check("gpu: unload png", assets::registry_unload(PNG));
        check("gpu: live back to base", assets::texture_live_count() == base_t);
        check("gpu: upload unloaded fails",
              assets::registry_upload(PNG, d.handle, true, true).handle == 0);
        check("gpu: wrong kind fails",
              assets::registry_upload(GLTF, d.handle, true, true).handle == 0);
        render::shutdown(d);
    }

    // --- the errors above reached the log sink ---------------------------------
    var sink: u8[>..] = [];
    check("sink readable", read_file(SINK, sink));
    check("logged: missing file", find_sub(sink, "no_such.glb") >= 0);
    check("logged: bad extension", find_sub(sink, "unsupported asset type") >= 0);
    check("logged: path too long", find_sub(sink, "longer than 255 bytes") >= 0);
    check("logged: unload unknown", find_sub(sink, "asset not loaded") >= 0);
    engine::log_remove_all();

    // --- cleanup: everything unloaded, tables empty -----------------------------
    check("unload gltf", assets::registry_unload(GLTF));
    check("registry empty", assets::registry_count() == 0);
    check("gltf live 0", assets::gltf_live_count() == 0);
    check("image live 0", assets::image_live_count() == 0);

    print("registry ok");
}
