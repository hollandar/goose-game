// M0-T6 unit: render::init's graceful-failure branch, environment-
// independent. A bogus device preference fails on ANY backend (dev machine
// without a loader: instance creation fails; CI with lavapipe: device
// selection fails with a message naming the preference). The success
// branch is only asserted when a device actually exists, so expected.txt
// is identical everywhere — no skip mechanism needed (same parity idea as
// the headless window stub).
import engine from "../../..";
import engine.render;

fn main() {
    // Bogus preference: must fail gracefully — handle 0, reason set.
    var d = render::init(false, "no-such-device-9f3k");
    print("graceful: ", d.handle == 0 && d.error.len > 0);
    render::shutdown(d); // safe on a failed device

    // Default selection: succeeds where a device exists (lavapipe on CI),
    // fails gracefully without one. Same invariants either way.
    var ok = render::init(false, "");
    print("consistent: ", ok.handle != 0 || ok.error.len > 0);
    print("info: ", ok.handle == 0 || (ok.name_len > 0 && ok.graphics_family >= 0));
    render::shutdown(ok);
    print("device ok");
}
