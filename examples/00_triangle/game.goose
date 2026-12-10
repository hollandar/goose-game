// M0 demo (M0-T11): the full lifecycle — config -> init -> run -> shutdown —
// rendering the triangle pass every frame, then saving the last frame as a
// golden PPM (CI uploads it; the M0 exit criterion "00_triangle renders").
//
// Rendering is environment-adaptive (engine::init's surface choice):
//   - window + Vulkan surface (real GPU, CI's Xvfb): windowed swapchain;
//   - no window surface (display-less CI run, the headless window stub):
//     init falls back to VK_EXT_headless_surface — same frames, offscreen;
//   - no Vulkan at all: window-only mode — the loop still runs; the demo
//     prints a note and skips the screenshot.
//
// The run() block draws through the engine's frame context
// (engine::swapchain / device / frame_image_index — DESIGN §5.1's "calls
// into render freely"). Examples live inside the engine package but are
// standalone root files: they declare the package by relative path
// (packages.md §4).
import engine from "../..";
import engine.render;
import os;

// Bounded run: the CI/headless variants must not spin forever; the
// windowed variant closes the same way (this is a demo, not a toy).
const FRAMES: u64 = 120;

// Clear color — the same one test/native/test_render.c asserts on, so the
// golden image is comparable across both paths (red triangle, dark blue).
const CLEAR_R: f32 = 0.05;
const CLEAR_G: f32 = 0.05;
const CLEAR_B: f32 = 0.15;
const CLEAR_A: f32 = 1.0;

fn main() {
    var v: u8[>..] = [];
    engine::version(v);
    print("engine ", v, " · M0 demo: triangle");

    // --- config: defaults -> optional file -> CLI (M0-T10's layering) -----
    var cfg = engine::default_config();
    cfg.title = "00_triangle";
    engine::load_config_file(cfg, "examples/00_triangle/config.json");
    // args() hands out mutable slices; config_apply_args wants the
    // read-only-of-read-only shape an array literal infers — copy across.
    var cli: (const u8[:])[>..] = [];
    for a in args() { cli.push(a); }
    engine::config_apply_args(cfg, cli[..]);

    // --- init: window (or headless fallback) + device + swapchain ----------
    guard engine::init(cfg) else { print("engine init failed"); return; }

    // Live references: recreate mutates the swapchain in place, so these
    // stay valid across a resize (re-read width/height each frame).
    var sc = engine::swapchain();
    var d = engine::device();

    // --- render setup (only when a swapchain exists) ------------------------
    var rp = render::RenderPass { handle: 0, error: [] };
    var pipe = render::Pipeline { handle: 0, uniform_size: 0, error: [] };
    // Framebuffer is resizable (error tail) and Goose forbids resizable
    // array elements — the demo keeps handles and rebuilds the value at
    // each use.
    var fbh: u64[>..] = [];
    var rb = render::Readback { handle: 0, error: [] };
    var sw: i32 = 0;
    var sh: i32 = 0;
    var rendered = false;

    if sc.handle != 0 && d.handle != 0 {
        let info = render::info(sc);
        sw = info.width;
        sh = info.height;
        print("swapchain: ", sw, "x", sh, " · ", info.image_count,
              " images · fmt ", info.format);
        rp = render::render_pass_create(d, info.format, 0);
        pipe = render::triangle_pipeline(d, rp);
        var i: i32 = 0;
        while i < info.image_count {
            var fb = render::framebuffer_create(d, rp, sc, i);
            if fb.handle != 0 { fbh.push(fb.handle); }
            i = i + 1;
        }
        rb = render::readback_create(d, sc, sw, sh);
        rendered = rp.handle != 0 && pipe.handle != 0 && rb.handle != 0 &&
                   fbh.len == info.image_count;
        if !rendered { print("render setup failed — loop runs window-only"); }
    } else {
        print("no swapchain (no Vulkan runtime?) — window-only mode");
    }

    // --- run: draw the triangle every frame ---------------------------------
    // The block captures locals (Goose function values are compile-time —
    // §7.6). frame_count() is 1-based; the last frame's request_close()
    // ends the loop after that frame's present.
    var total_dt: f64 = 0.0;
    engine::run() { dt => {
        total_dt = total_dt + dt;
        if engine::frame_count() >= FRAMES {
            engine::request_close();
        }
        if rendered {
            let idx = engine::frame_image_index();
            if idx >= 0 && idx < fbh.len {
                var fb = render::Framebuffer { handle: fbh[idx as i32], error: [] };
                render::begin_pass(sc, rp, fb, 0, 0,
                                   sc.width as u32, sc.height as u32,
                                   CLEAR_R, CLEAR_G, CLEAR_B, CLEAR_A);
                render::bind_pipeline(sc, pipe);
                render::bind_uniform(sc, pipe,
                                     render::triangle_uniforms(1.0, 0.0, 0.0, 1.0));
                render::draw(sc, 3);
                render::end_pass(sc);
                // Golden screenshot: copy this frame's image to the staging
                // buffer (it keeps the most recent — saved after the loop).
                render::readback_record(rb, sc, idx as i32);
            }
        }
    } };
    print("frames: ", engine::frame_count(), " · sim time: ", total_dt);

    // --- golden screenshot: the last recorded frame -> PPM -------------------
    if rendered {
        if render::wait_idle(sc, 1000000000) != 0 {
            print("wait_idle: ", render::last_error());
        }
        if render::readback_save_ppm(rb, "golden.ppm") == 0 {
            print("golden screenshot: golden.ppm (", sw, "x", sh, ")");
        } else {
            print("golden screenshot failed: ", render::last_error());
        }
    }

    // --- shutdown: render objects first (no cascade), then the engine -------
    render::readback_destroy(rb);
    var i: i64 = 0;
    while i < fbh.len {
        var fb = render::Framebuffer { handle: fbh[i], error: [] };
        render::framebuffer_destroy(fb);
        i = i + 1;
    }
    render::pipeline_destroy(pipe);
    render::render_pass_destroy(rp);
    engine::shutdown();
    print("bye");
}
