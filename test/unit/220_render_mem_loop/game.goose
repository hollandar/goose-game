// M8-T5 unit: R-REN-11 — no per-frame device-memory churn. The M8-T5
// criterion: "allocator counters show no frame-loop growth."
//
// render::memory_stats reads the cumulative vkAllocateMemory counters
// (bytes + allocation count since process start — a conservative peak
// bound; frees are not hooked). R-REN-11's claim: every device byte is
// allocated up front (mesh buffers, swapchain, pipelines, the descriptor
// pools, the staging ring, the readback target) and a steady-state frame
// — begin_frame → begin_pass → draw → end_pass → end_frame — allocates
// nothing. 216_pose_mem pins that for ONE steady-state frame; this pins
// it for a real frame loop (60 frames, the shape the criterion names)
// and stands as the regression gate against future per-frame churn (a
// per-draw descriptor set, a staging ring that wraps into a new
// allocation, a lazily created readback — any of these trips the gate).
//
// The GPU half skips with the 99/97 pattern (leading "SKIP <reason>"
// line, exit 0, expected.txt not compared); on a working device the run
// prints exactly the expected.txt line.
import engine from "../../..";
import engine.render;
import engine.assets;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

const TIMEOUT: i64 = 1000000000;
const FRAMES:  i64 = 60; // ~1 s of 60 fps frames — enough to surface churn

fn main() {
    var d = render::init(false, "");
    if d.handle == 0 {
        render::shutdown(d);
        print("SKIP no Vulkan device");
        return;
    }

    // --- setup: everything the frame loop relies on is allocated here ----
    var hs = render::headless_surface(d);
    var sc = render::swapchain_create(d, hs, 128, 128);
    if sc.handle == 0 || hs == 0 {
        render::surface_destroy(hs);
        render::shutdown(d);
        print("SKIP no headless surface");
        return;
    }
    let info = render::info(sc);
    var rp = render::render_pass_create(d, info.format, 126); // 126 = D32_SFLOAT
    check("render pass", rp.handle != 0);
    var pipe = render::mesh_pipeline(d, rp, false, false);
    check("mesh pipeline", pipe.handle != 0);
    // One framebuffer per swappable image; the loop picks by the index
    // begin_frame returns (215's pattern).
    var fbh: u64[>..] = [];
    var i:   i32      = 0;
    while i < info.image_count {
        var fb = render::framebuffer_create(d, rp, sc, i);
        if fb.handle != 0 { fbh.push(fb.handle); }
        i = i + 1;
    }
    check("framebuffers", fbh.len == info.image_count);
    var rb = render::readback_create(d, sc, info.width, info.height);
    check("readback", rb.handle != 0);
    // A degenerate triangle (all-zero verts) — the loop's job is memory,
    // not pixels (216's upload shape).
    var verts: f32[>..] = [];
    verts.resize(3 * assets::MESH_VERTEX_FLOATS, 0.0);
    var idx: u32[3] = [0, 1, 2];
    let mesh = assets::mesh_upload(d.handle, verts, 3, idx, 3);
    check("mesh upload", mesh.handle != 0);
    check("mesh waited", assets::mesh_wait(mesh));

    // The counters after setup: alive — setup did allocate device memory
    // (this is the half that proves the flatness check below is meaningful).
    var ms_setup = render::MemoryStats { bytes: 0, allocations: 0 };
    render::memory_stats(ms_setup);
    check("setup allocated device memory",
          ms_setup.bytes > 0 && ms_setup.allocations > 0);

    // --- the frame loop: 60 steady-state frames, counters must not move ---
    var matblk: f32[16] = [0.5, 0.5, 0.5, 1.0, 0.0, 0.5,
                           0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
                           1.0, 1.0, 0.0, 0.0];
    var frameb: f32[48] = [0.0; 48];
    var world:  f32[16] = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1];
    var tex5:   u64[>..] = [0, 0, 0, 0, 0];
    var samp5:  u64[>..] = [0, 0, 0, 0, 0];
    var f: i64 = 0;
    while f < FRAMES {
        let fidx = render::begin_frame(sc, TIMEOUT);
        if fidx < 0 { print("FAIL begin_frame"); exit(1); }
        var fb = render::Framebuffer { handle: fbh[fidx as i32], error: [] };
        render::begin_pass(sc, rp, fb, 0, 0, info.width as u32,
                           info.height as u32, 0.0, 0.0, 0.0, 1.0);
        render::pipeline_new_frame(pipe);
        if render::draw_mesh(sc, pipe, mesh.handle, matblk, frameb,
                             tex5, samp5, world, []) != 0 {
            print("FAIL draw_mesh"); exit(1);
        }
        render::end_pass(sc);
        render::readback_record(rb, sc, fidx as i32);
        if render::end_frame(sc, fidx) != 0 { print("FAIL end_frame"); exit(1); }
        if render::wait_idle(sc, TIMEOUT) != 0 { print("FAIL wait_idle"); exit(1); }
        f += 1;
    }

    // The claim: 60 frames moved the cumulative counters zero bytes and
    // zero allocations. Any per-frame vkAllocateMemory trips this.
    var ms_loop = render::MemoryStats { bytes: 0, allocations: 0 };
    render::memory_stats(ms_loop);
    check("frame loop allocated nothing",
          ms_loop.bytes == ms_setup.bytes
          && ms_loop.allocations == ms_setup.allocations);

    // --- teardown: render objects first, then the engine ------------------
    var j: i64 = 0;
    while j < fbh.len {
        var fb2 = render::Framebuffer { handle: fbh[j], error: [] };
        render::framebuffer_destroy(fb2);
        j += 1;
    }
    render::pipeline_destroy(pipe);
    render::readback_destroy(rb);
    render::render_pass_destroy(rp);
    assets::mesh_destroy(mesh);
    render::swapchain_destroy(sc);
    render::surface_destroy(hs);
    render::shutdown(d);

    print("render memory loop ok");
}
