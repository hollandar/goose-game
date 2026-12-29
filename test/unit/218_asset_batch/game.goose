// M8-T5 unit: stepped batch loads + progress (R-ASSET-8). The editor's
// progress surface, tested against the M8-T5 criterion "async-shaped
// asset calls report monotonic progress + equivalent synchronous
// results":
//
//   * CPU half (runs everywhere): a mem-source batch over the three
//     fixtures with device 0 (decode-only) — begin/step/finish
//     semantics, progress() observed between steps is monotonic
//     (done +1 per step, never decreasing, total fixed), the final
//     snapshot survives batch_finish, and decode-only uploads fail
//     gracefully exactly like texture_upload(0, ...).
//   * GPU half (where a device exists — lavapipe on CI, the 20_render_
//     device parity pattern): the batch's uploads are BYTE-IDENTICAL
//     to the per-item image_load_mem + texture_upload path (level-0
//     and a mip level's readback), the fences signal through the
//     batch's textures, and the path-based entry point (batch_begin_
//     paths, cwd = repo root — the run_tests.py contract) produces
//     the same bytes as the mem entry.
//
// Machines without a device skip the GPU half and print the same
// expected.txt (70_texture's pattern).
import engine from "../../..";
import engine.render;
import engine.assets;
import std;

// (embed_file paths are relative to this file's directory.)
const QUAD: const u8[:] = embed_file("../../../test/fixtures/quad.png");
const GRAD: const u8[:] = embed_file("../../../test/fixtures/gradient.png");
const TINY: const u8[:] = embed_file("../../../test/fixtures/tiny.png");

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

/// The three fixtures as a typed source array (the batch copies the
/// bytes at begin, so nothing here needs to outlive the call).
fn fixtures() -> (const u8[:])[>..] {
    var datas: (const u8[:])[>..] = [];
    datas.push(QUAD);
    datas.push(GRAD);
    datas.push(TINY);
    return copy(datas);
}

fn main() {
    // --- idle progress ------------------------------------------------------
    var p = assets::progress();
    check("idle: inactive", !p.active
          && p.stage == assets::BATCH_STAGE_IDLE
          && p.done == 0 && p.total == 0);

    // --- CPU half: mem batch, device 0 (decode-only) ------------------------
    let datas = fixtures();
    let n = assets::batch_begin_mem(0, datas[..], false, true);
    check("begin: unit count", n == 3);
    p = assets::progress();
    check("begin: active 0/3", p.active
          && p.stage == assets::BATCH_STAGE_UPLOAD
          && p.done == 0 && p.total == 3);

    // Step to exhaustion, polling progress between every step: done must
    // advance by exactly one per unit and never decrease; total stays 3.
    var steps = 0;
    var last_done: i64 = 0;   // progress before the first step
    var mono = true;
    while assets::batch_step() {
        steps = steps + 1;
        p = assets::progress();
        if p.done != last_done + 1 || p.total != 3 || !p.active { mono = false; }
        last_done = p.done;
    }
    check("cpu: three steps of work", steps == 3);
    check("cpu: progress monotonic", mono);
    p = assets::progress();
    check("cpu: exhausted at 3/3", p.done == 3 && p.total == 3 && p.active);
    check("cpu: step past end is a no-op", !assets::batch_step());

    var texs = assets::batch_textures();
    check("cpu: decode-only textures fail gracefully",
          texs.len == 3 && texs[0].handle == 0
          && texs[1].handle == 0 && texs[2].handle == 0);

    assets::batch_finish();
    p = assets::progress();
    check("finish: inactive, final snapshot kept",
          !p.active && p.stage == assets::BATCH_STAGE_IDLE
          && p.done == 3 && p.total == 3);

    // A second batch replaces the first (done restarts at 0).
    let datas2 = fixtures();
    assets::batch_begin_mem(0, datas2[..], false, true);
    p = assets::progress();
    check("re-begin: done restarts", p.active && p.done == 0 && p.total == 3);
    assets::batch_finish();

    // --- GPU half (only where a device exists) ------------------------------
    var d = render::init(false, "");
    if d.handle != 0 {
        // The per-item synchronous-shaped baseline: decode + upload +
        // wait, one call at a time (the equivalence target).
        var q = assets::image_load_mem(QUAD);
        var g = assets::image_load_mem(GRAD);
        var t = assets::image_load_mem(TINY);
        var t1 = assets::texture_upload(d.handle, q, false, true);
        var t2 = assets::texture_upload(d.handle, g, false, true);
        var t3 = assets::texture_upload(d.handle, t, false, true);
        check("gpu: baseline uploads", t1.handle != 0 && t2.handle != 0
              && t3.handle != 0);
        check("gpu: baseline fences", assets::texture_wait(t1)
              && assets::texture_wait(t2) && assets::texture_wait(t3));

        // The batch: same three fixtures, same flags, one device.
        let datas3 = fixtures();
        let n3 = assets::batch_begin_mem(d.handle, datas3[..], false, true);
        check("gpu: begin", n3 == 3);
        var mono3 = true;
        var last3: i64 = 0;   // progress before the first step
        while assets::batch_step() {
            var p3 = assets::progress();
            if p3.done != last3 + 1 || p3.total != 3 { mono3 = false; }
            last3 = p3.done;
        }
        check("gpu: progress monotonic", mono3);
        var bt = assets::batch_textures();
        check("gpu: three batch uploads", bt[0].handle != 0
              && bt[1].handle != 0 && bt[2].handle != 0);
        check("gpu: batch fences signal", assets::texture_wait(bt[0])
              && assets::texture_wait(bt[1]) && assets::texture_wait(bt[2]));

        // Equivalent synchronous results: byte-identical readbacks —
        // level 0 and (for the 5-level gradient) a mip level.
        check("gpu: quad readback == per-item",
              eq(assets::texture_readback(bt[0], 0),
                 assets::texture_readback(t1, 0)));
        check("gpu: gradient readback == per-item",
              eq(assets::texture_readback(bt[1], 0),
                 assets::texture_readback(t2, 0)));
        check("gpu: gradient mip1 == per-item",
              eq(assets::texture_readback(bt[1], 1),
                 assets::texture_readback(t2, 1)));
        check("gpu: tiny readback == per-item",
              eq(assets::texture_readback(bt[2], 0),
                 assets::texture_readback(t3, 0)));
        // And the bytes are the source pixels (70_texture's invariant).
        check("gpu: quad readback == source",
              eq(assets::texture_readback(bt[0], 0),
                 assets::image_pixels(q)));

        // The path-based entry point (cwd = repo root, the harness
        // contract): same decode, same upload, same bytes.
        var paths: (const u8[:])[>..] = [];
        paths.push("test/fixtures/quad.png");
        paths.push("test/fixtures/gradient.png");
        paths.push("test/fixtures/tiny.png");
        let n4 = assets::batch_begin_paths(d.handle, paths[..], false, true);
        check("gpu-paths: begin", n4 == 3);
        while assets::batch_step() { }
        var pt = assets::batch_textures();
        check("gpu-paths: three uploads", pt[0].handle != 0
              && pt[1].handle != 0 && pt[2].handle != 0);
        check("gpu-paths: fences", assets::texture_wait(pt[0])
              && assets::texture_wait(pt[1]) && assets::texture_wait(pt[2]));
        check("gpu-paths: readback == mem batch",
              eq(assets::texture_readback(pt[0], 0),
                 assets::texture_readback(bt[0], 0))
              && eq(assets::texture_readback(pt[2], 0),
                    assets::texture_readback(t3, 0)));
        assets::batch_finish();

        // Cleanup: the batch textures, the baseline, the CPU images.
        assets::texture_destroy(bt[0]);
        assets::texture_destroy(bt[1]);
        assets::texture_destroy(bt[2]);
        assets::texture_destroy(pt[0]);
        assets::texture_destroy(pt[1]);
        assets::texture_destroy(pt[2]);
        assets::texture_destroy(t1);
        assets::texture_destroy(t2);
        assets::texture_destroy(t3);
        assets::image_destroy(q);
        assets::image_destroy(g);
        assets::image_destroy(t);
    }

    print("asset batch ok");
}