// M7-T2 unit: the R-NF-2 churn/memory surface — anim::pose_at_into
// (the allocation-free pose twin) and render::memory_stats (the 2 GB
// budget's reader). Pinned behaviors:
//
//   * pose_at_into is BIT-EXACT with pose_at: the same walk over the
//     same tracks into a caller buffer — t = 0 / 0.5 / duration /
//     clamped-low / clamped-high all match pose_at byte-for-byte
//     (skin.glb's rig: 5 joints, the 2 s Walk clip; 150's goldens).
//   * buffer REUSE is stateless: sampling twice into one buffer gives
//     the same answers as fresh samples (the bind pose is re-applied
//     every call — a reused buffer cannot leak the previous sample).
//   * the contract guards fail cleanly: a wrong-sized buffer, an
//     invalid skeleton or an invalid clip return false with the reason
//     in last_error (pose_at's empty-array failure shape, buffered).
//   * the palette pipeline composes: pose_at_into -> skeleton_palette.
//   * memory_stats is monotonic: the cumulative device-byte counter
//     only grows across allocations (init -> mesh upload -> swapchain +
//     pipeline + framebuffer), and the no-Vulkan pre-init state is
//     zero (215 pins that half).
//
// The GPU half skips with the 99/97 pattern (leading "SKIP <reason>"
// line, exit 0, expected.txt not compared); on a working device the run
// prints exactly the expected.txt line.
import engine from "../../..";
import engine.render;
import engine.assets;
import engine.anim;
import std;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

const TIMEOUT: i64 = 1000000000;

// skin.glb (150's fixture): the 5-joint rig + the 2 s Walk clip.
const SKIN: const u8[:] = embed_file("../../../test/fixtures/gltf/skin.glb");

fn contains(hay: const u8[:], needle: const u8[:]) -> bool {
    if needle.len > hay.len { return false; }
    for i in 0..hay.len - needle.len + 1 {
        var hit = true;
        for k in 0..needle.len {
            if hay[i + k] != needle[k] { hit = false; break; }
        }
        if hit { return true; }
    }
    return false;
}

fn pose_eq(a: f32[:], b: f32[:]) -> bool {
    if a.len != b.len { return false; }
    for i in 0..a.len {
        if a[i] != b[i] { return false; }
    }
    return true;
}

fn main() {
    // --- CPU half: pose_at_into (runs everywhere) ---------------------------
    var doc = assets::gltf_load_mem(SKIN);
    check("load skin.glb", doc.handle != 0);
    var skel = anim::skeleton_load(doc, 0);
    check("skeleton_load", skel != 0 && anim::skeleton_valid(skel));
    check("joint count", anim::skeleton_joint_count(skel) == 5);
    var clip = anim::clip_load(doc, 0, skel);
    check("clip_load", clip != 0 && anim::clip_duration(clip) == 2.0);

    let n = anim::skeleton_joint_count(skel) as i64;
    // The reused buffer (the M7-T2 pattern: one allocation, every
    // frame's sample lands in it).
    var buf: f32[>..] = [];
    buf.resize(n * 10, 0.0);

    // Bit-exactness across the interesting times: 0 (bind), 0.5 (the
    // slerp midpoint), the duration, and both clamps.
    var t0 = anim::pose_at(skel, clip, 0.0);
    check("into t0 == pose_at", anim::pose_at_into(skel, clip, 0.0, buf)
          && pose_eq(buf, t0));
    var t5 = anim::pose_at(skel, clip, 0.5);
    check("into t05 == pose_at", anim::pose_at_into(skel, clip, 0.5, buf)
          && pose_eq(buf, t5));
    var td = anim::pose_at(skel, clip, 2.0);
    check("into dur == pose_at", anim::pose_at_into(skel, clip, 2.0, buf)
          && pose_eq(buf, td));
    check("into clamps low", anim::pose_at_into(skel, clip, -5.0, buf)
          && pose_eq(buf, t0));
    check("into clamps high", anim::pose_at_into(skel, clip, 99.0, buf)
          && pose_eq(buf, td));

    // Reuse is stateless: the second sample into the SAME buffer
    // (overwritten by the clamp above) matches a fresh sample.
    check("reuse stateless", anim::pose_at_into(skel, clip, 0.5, buf)
          && pose_eq(buf, t5));

    // The palette pipeline composes (the crowd's actual use).
    var pal: f32[>..] = [];
    pal.resize(1024, 0.0);
    check("palette from into", anim::pose_at_into(skel, clip, 0.5, buf)
          && anim::skeleton_palette(skel, buf, pal));

    // The guards fail cleanly (false + last_error; pose_at's shape).
    var small: f32[>..] = [];
    small.resize(n * 10 - 1, 0.0);
    check("wrong size rejected", !anim::pose_at_into(skel, clip, 0.0, small)
          && contains(anim::last_error(), "pose buffer"));
    check("invalid skeleton", !anim::pose_at_into(0, clip, 0.0, buf)
          && contains(anim::last_error(), "invalid skeleton"));
    check("invalid clip", !anim::pose_at_into(skel, 0, 0.0, buf)
          && contains(anim::last_error(), "invalid clip"));

    // --- GPU half: memory_stats monotonicity (SKIP contract) ----------------
    var d = render::init(false, "");
    if d.handle == 0 {
        render::shutdown(d);
        print("SKIP no Vulkan device");
        return;
    }
    var ms_a = render::MemoryStats { bytes: 0, allocations: 0 };
    render::memory_stats(ms_a);
    // The counter is monotonic by design: upload a mesh (device-local
    // buffers), then a swapchain + pipeline + framebuffer.
    var verts: f32[>..] = [];
    verts.resize(3 * assets::MESH_VERTEX_FLOATS, 0.0);
    var idx: u32[3] = [0, 1, 2];
    let mesh = assets::mesh_upload(d.handle, verts, 3, idx, 3);
    check("mesh upload", mesh.handle != 0);
    check("mesh waited", assets::mesh_wait(mesh));
    var ms_b = render::MemoryStats { bytes: 0, allocations: 0 };
    render::memory_stats(ms_b);
    check("mesh upload accounted", ms_b.bytes > ms_a.bytes
          && ms_b.allocations > ms_a.allocations);

    var hs = render::headless_surface(d);
    var sc = render::swapchain_create(d, hs, 128, 128);
    if sc.handle == 0 || hs == 0 {
        render::surface_destroy(hs);
        render::shutdown(d);
        print("SKIP no headless surface");
        return;
    }
    let info = render::info(sc);
    var rp = render::render_pass_create(d, info.format, 126);
    check("render pass", rp.handle != 0);
    var pipe = render::mesh_pipeline(d, rp, false, false);
    check("mesh pipeline", pipe.handle != 0);
    var fb = render::framebuffer_create(d, rp, sc, 0);
    check("framebuffer", fb.handle != 0);
    var rb = render::readback_create(d, sc, info.width, info.height);
    check("readback", rb.handle != 0);
    var ms_c = render::MemoryStats { bytes: 0, allocations: 0 };
    render::memory_stats(ms_c);
    check("pipeline + fb accounted", ms_c.bytes > ms_b.bytes
          && ms_c.allocations > ms_b.allocations);
    // The counter never moves DOWN across a frame's worth of steady-
    // state work (R-REN-11: no per-frame device allocation — the
    // uniform pools and readback targets are created up front).
    let fidx = render::begin_frame(sc, TIMEOUT);
    check("begin_frame", fidx >= 0);
    var fbh = render::Framebuffer { handle: fb.handle, error: [] };
    render::begin_pass(sc, rp, fbh, 0, 0, info.width as u32,
                       info.height as u32, 0.0, 0.0, 0.0, 1.0);
    render::pipeline_new_frame(pipe);
    var matblk: f32[16] = [0.5, 0.5, 0.5, 1.0, 0.0, 0.5,
                           0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
                           1.0, 1.0, 0.0, 0.0];
    var frameb: f32[48] = [0.0; 48];
    var world: f32[16] = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1];
    var tex5: u64[>..] = [0, 0, 0, 0, 0];
    var samp5: u64[>..] = [0, 0, 0, 0, 0];
    check("draw_mesh", render::draw_mesh(sc, pipe, mesh.handle, matblk,
          frameb, tex5, samp5, world, []) == 0);
    render::end_pass(sc);
    render::readback_record(rb, sc, fidx as i32);
    check("end_frame", render::end_frame(sc, fidx) == 0);
    check("wait_idle", render::wait_idle(sc, TIMEOUT) == 0);
    var ms_d = render::MemoryStats { bytes: 0, allocations: 0 };
    render::memory_stats(ms_d);
    check("steady frames allocate nothing", ms_d.bytes == ms_c.bytes
          && ms_d.allocations == ms_c.allocations);

    // --- teardown ------------------------------------------------------------
    render::framebuffer_destroy(fb);
    render::pipeline_destroy(pipe);
    render::readback_destroy(rb);
    render::render_pass_destroy(rp);
    assets::mesh_destroy(mesh);
    render::swapchain_destroy(sc);
    render::surface_destroy(hs);
    render::shutdown(d);

    print("pose_mem ok");
}
