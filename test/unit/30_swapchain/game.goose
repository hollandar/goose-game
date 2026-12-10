// M0-T7 unit: the swapchain layer's graceful paths, environment-
// independent. Zero-handle operations are pure wrapper guards; a bogus
// device fails identically on ANY backend (dev machine without a loader:
// the no-loader path; CI with lavapipe: surface/device validation). The
// headless-surface success branch is only asserted where the runtime
// exposes VK_EXT_headless_surface, so expected.txt is identical
// everywhere — the parity pattern of 20_render_device. The windowed
// swapchain lifecycle (resize -> recreate, 30 presented frames) is
// covered natively by test/native/test_swapchain.c under Xvfb.
import engine from "../../..";
import engine.render;

fn main() {
    // Zero-handle operations: wrapper guards, identical on every backend.
    var sc = render::Swapchain {
        surface: 0, handle: 0, width: 0, height: 0, image_count: 0,
        format: 0, color_space: 0, present_mode: 0, error: [],
    };
    // acquire returns i64: -2 is ENG_ERR_BAD_ARG (eng_window.h's class).
    print("acquire guard: ", render::acquire(sc, -1) == -2);
    print("present guard: ", render::present(sc, 0) == render::ERR_BAD_ARG);
    print("recreate guard: ", render::recreate(sc, 640, 480) == false);
    var info = render::info(sc);
    print("info guard: ", info.width == 0 && info.image_count == 0);

    // Bogus device (instance 0, handle 0): creation must fail gracefully —
    // handle 0 with a reason — wherever it runs.
    var d = render::VkDevice {
        instance: 0, handle: 0, api_version: 0, vendor_id: 0, device_id: 0,
        device_type: 0, graphics_family: -1, present_family: -1,
        compute_family: -1, queue_family_count: 0, name_len: -1,
        name: [0; 256], error: [],
    };
    var bad = render::swapchain_create(d, 0, 640, 480);
    print("bogus device: ", bad.handle == 0 && bad.error.len > 0);

    // Headless-surface invariant: where the runtime exposes
    // VK_EXT_headless_surface AND a device exists, a swapchain on it must
    // come up with sane info; where either is missing the handle is 0 and
    // nothing is asserted (identical output everywhere).
    var ok = render::init(false, "");
    var hs = render::headless_surface(ok);
    var hsc = render::swapchain_create(ok, hs, 320, 240);
    print("headless: ", hs == 0 || ok.handle == 0 ||
          (hsc.handle != 0 && hsc.width > 0 && hsc.image_count >= 1));
    render::swapchain_destroy(hsc);
    render::surface_destroy(hs);
    render::shutdown(ok);
    print("swapchain ok");
}
