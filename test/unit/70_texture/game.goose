// M1-T2 unit: texture import & upload (R-ASSET-2/3). CPU decode runs
// everywhere (embed_file fixtures — no cwd dependency): dimensions,
// hand-computed texels, mip-chain goldens, graceful failures. The GPU
// half (upload 3 textures, fence signals, readback == source) runs only
// where a device exists (lavapipe on CI, llvmpipe locally, real GPUs on
// sign-off machines) with 20_render_device's parity pattern: failures
// exit(1) with a FAIL line (stdout mismatch => caught), machines without
// a device skip the branch and print the same expected.txt.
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

fn main() {
    // --- CPU decode: quad.png (4x4, four 2x2 quadrants) ------------------
    var quad = assets::image_load_mem(QUAD);
    check("cpu: quad dims", quad.width == 4 && quad.height == 4);
    var qpx = assets::image_pixels(quad);
    var qok = qpx.len == 64
        && qpx[0] == 255 && qpx[1] == 0 && qpx[2] == 0 && qpx[3] == 255
        && qpx[4] == 255 && qpx[5] == 0                          // (1,0) red
        && qpx[(0 * 4 + 3) * 4] == 0 && qpx[(0 * 4 + 3) * 4 + 1] == 255   // (3,0) green
        && qpx[(3 * 4 + 0) * 4 + 2] == 255                       // (0,3) blue
        && qpx[(3 * 4 + 3) * 4] == 255 && qpx[(3 * 4 + 3) * 4 + 1] == 255; // (3,3) yellow
    check("cpu: quad texels", qok);

    // --- CPU decode: gradient.png (16x16, r=16x g=16y b=128 a=255) -------
    var grad = assets::image_load_mem(GRAD);
    check("cpu: gradient dims", grad.width == 16 && grad.height == 16);
    var gpx = assets::image_pixels(grad);
    var gok = gpx.len == 1024;
    for y in 0..16 {
        for x in 0..16 {
            let o = (y * 16 + x) * 4;
            gok = gok && gpx[o] == (x * 16) as u8
                && gpx[o + 1] == (y * 16) as u8
                && gpx[o + 2] == 128 && gpx[o + 3] == 255;
        }
    }
    check("cpu: gradient texels", gok);

    // --- CPU decode: tiny.png (1x1 edge case) ------------------------------
    var tiny = assets::image_load_mem(TINY);
    var tpx = assets::image_pixels(tiny);
    check("cpu: tiny", tiny.width == 1 && tiny.height == 1
        && tpx.len == 4 && tpx[0] == 200 && tpx[1] == 100
        && tpx[2] == 50 && tpx[3] == 255);

    // --- CPU mip chains (hand-computed; tools/gen_fixtures.py) -------------
    var qm = assets::image_mips(quad);
    check("cpu: quad mip shape", qm.count == 3 && qm.total == 84);
    var q1 = assets::mip_copy(qm, 1);
    check("cpu: quad mip1 = quadrant colors", q1.len == 16
        && q1[0] == 255 && q1[1] == 0
        && q1[4] == 0 && q1[5] == 255
        && q1[8 + 2] == 255
        && q1[12] == 255 && q1[13] == 255);
    var q2 = assets::mip_copy(qm, 2);
    check("cpu: quad mip2 = truncated average", q2.len == 4
        && q2[0] == 127 && q2[1] == 127 && q2[2] == 63 && q2[3] == 255);
    assets::mips_destroy(qm);

    var gm = assets::image_mips(grad);
    check("cpu: gradient mip shape", gm.count == 5 && gm.total == 1364);
    var mok = true;
    for lv in 0..5 {
        let step = 1 << lv;         // 2^L
        let off = 8 * (step - 1);   // 8*(2^L - 1)
        let src = assets::mip_copy(gm, lv as i32);
        var lw = 16 >> lv; if lw < 1 { lw = 1; }
        var lh = 16 >> lv; if lh < 1 { lh = 1; }
        mok = mok && src.len == lw * lh * 4;
        for y in 0..lh {
            for x in 0..lw {
                let o = (y * lw + x) * 4;
                mok = mok && src[o] == (16 * step * x + off) as u8
                    && src[o + 1] == (16 * step * y + off) as u8
                    && src[o + 2] == 128 && src[o + 3] == 255;
            }
        }
    }
    check("cpu: gradient mip texels (box filter)", mok);
    assets::mips_destroy(gm);

    // --- graceful failures (everywhere) -------------------------------------
    var bad = assets::image_load_mem("not a png");
    check("cpu: bad image fails", bad.handle == 0);
    check("gpu-free: bad upload fails",
          assets::texture_upload(0, bad, true, true).handle == 0);
    check("gpu-free: invalid readback empty",
          assets::texture_readback(assets::Texture { 0, 4, 4, 1, 0 }, 0).len == 0);
    check("gpu-free: invalid wait false", !assets::texture_wait(assets::Texture { 0, 4, 4, 1, 0 }));

    // --- GPU upload (only where a device exists) ----------------------------
    var d = render::init(false, "");
    if d.handle != 0 {
        // Three textures: srgb+mips, linear+mips, srgb single level.
        var t1 = assets::texture_upload(d.handle, quad, true, true);
        var t2 = assets::texture_upload(d.handle, grad, false, true);
        var t3 = assets::texture_upload(d.handle, tiny, true, false);
        check("gpu: three uploads", t1.handle != 0 && t2.handle != 0
              && t3.handle != 0);
        check("gpu: geometry", t1.width == 4 && t1.mip_levels == 3
              && t2.mip_levels == 5 && t3.mip_levels == 1);
        // Fences signal: wait each upload, then fence_done reports done.
        check("gpu: fences signal", assets::texture_wait(t1)
              && assets::texture_wait(t2) && assets::texture_wait(t3));
        check("gpu: fence done after wait", assets::texture_fence_done(t1)
              && assets::texture_fence_done(t2)
              && assets::texture_fence_done(t3));
        // Readback of level 0 == the source pixels (the whole point of
        // R-ASSET-3's staging upload: bytes survive the GPU round trip).
        check("gpu: quad readback == source",
              eq(assets::texture_readback(t1, 0), qpx));
        check("gpu: gradient readback == source",
              eq(assets::texture_readback(t2, 0), gpx));
        var r3 = assets::texture_readback(t3, 0);
        check("gpu: tiny readback", r3.len == 4 && r3[0] == 200
              && r3[1] == 100 && r3[2] == 50 && r3[3] == 255);
        // A mip level reads back as the CPU-generated chain level.
        var q1b = assets::texture_readback(t1, 1);
        check("gpu: mip readback == cpu chain", q1b.len == 16
              && q1b[0] == 255 && q1b[1] == 0
              && q1b[4] == 0 && q1b[5] == 255);
        // Samplers: nearest/clamp + linear/repeat/mirrored; anisotropic
        // where the device supports it.
        var s1 = assets::sampler_create(d.handle, assets::FILTER_NEAREST,
                                        assets::FILTER_NEAREST,
                                        assets::WRAP_CLAMP_TO_EDGE,
                                        assets::WRAP_CLAMP_TO_EDGE, 1);
        var s2 = assets::sampler_create(d.handle, assets::FILTER_LINEAR,
                                        assets::FILTER_LINEAR,
                                        assets::WRAP_REPEAT,
                                        assets::WRAP_MIRRORED_REPEAT, 1);
        check("gpu: samplers", s1 != 0 && s2 != 0);
        var amax = assets::sampler_aniso_max(d.handle);
        if amax > 0 {
            var s3 = assets::sampler_create(d.handle, assets::FILTER_LINEAR,
                                            assets::FILTER_LINEAR,
                                            assets::WRAP_REPEAT,
                                            assets::WRAP_REPEAT, 4);
            check("gpu: aniso sampler", s3 != 0);
            assets::sampler_destroy(s3);
        }
        assets::sampler_destroy(s1);
        assets::sampler_destroy(s2);
        assets::texture_destroy(t1);
        assets::texture_destroy(t2);
        assets::texture_destroy(t3);
        render::shutdown(d);
    }

    assets::image_destroy(quad);
    assets::image_destroy(grad);
    assets::image_destroy(tiny);
    print("texture ok");
}
