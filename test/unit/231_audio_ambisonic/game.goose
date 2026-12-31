// M9-T5 c1 unit: the Ambisonic format layer (R-AUDIO-8's "channel order
// and normalization conversion") — test 231. IDENTICAL stdout on both
// backend shapes (one expected.txt — the 224/226/227/228/229/230 pattern):
// the phonon branch runs the conversion round trip + the validation
// battery, the fallback branch the explicit NoBackend refusal.
//
// What is pinned here, through the Goose surface:
//   1. ambisonic_channels: (order+1)^2 for orders 0..4, 0 outside the
//      supported range (the shim's ceiling — the same range
//      reverb_create / sim_create_ex validate),
//   2. the SN3D -> N3D -> SN3D round trip on a deterministic order-1
//      fixture comes back within tolerance, and the one-way conversion
//      is NOT the identity (the normalization schemes genuinely differ),
//   3. the N3D -> N3D identity conversion stays identity,
//   4. the validation battery: non-square / out-of-range channel counts,
//      length disagreements, and bad context handles all refuse
//      (InvalidArg / InvalidHandle — the refuse-not-clamp shape),
//   5. the fallback shape: convert refuses with NoBackend explicitly.
//
// The format-RANGE check (an out-of-enum format code) is not expressible
// in Goose (the enum has exactly the three valid values) — the native
// spike test covers it at the C boundary.
//
// Pure CPU + headless: no device, no display. Deterministic stdout vs.
// expected.txt (tools/run_tests.py).
import engine from "../../..";
import engine.audio;

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

// Max absolute difference between two same-length buffers.
fn max_abs_diff(a: const f32[:], b: const f32[:]) -> f64 {
    var m: f64 = 0.0;
    for i in 0..a.len {
        let d = a[i] - b[i];
        let ad = if d < 0.0 { -d } else { d };
        if ad > m { m = ad; }
    }
    return m;
}

// The deterministic order-1 fixture (the spike test's exact pattern):
// 4 channels x 256 samples, channel c / sample i =
// ((c*31 + i*17) % 100) / 100 - 0.5.
fn fill_fixture(buf: f32[:]) {
    for c in 0..4 {
        for i in 0..256 {
            buf[c * 256 + i] = ((c * 31 + i * 17) % 100) / 100.0 - 0.5;
        }
    }
}

// --- the phonon branch ----------------------------------------------------------------

fn phonon_checks() {
    // 1. The channel-count math.
    check("channels o0", audio::ambisonic_channels(0) == 1);
    check("channels o1", audio::ambisonic_channels(1) == 4);
    check("channels o2", audio::ambisonic_channels(2) == 9);
    check("channels o3", audio::ambisonic_channels(3) == 16);
    check("channels o4", audio::ambisonic_channels(4) == 25);
    check("channels neg", audio::ambisonic_channels(-1) == 0);
    check("channels o5", audio::ambisonic_channels(5) == 0);

    var ctx = audio::init(48000, 1024);
    check("init", ctx != 0);

    var amb: f32[1024] = [0.0; 1024];
    fill_fixture(amb);
    var rt: f32[1024] = [0.0; 1024];
    var rt2: f32[1024] = [0.0; 1024];

    // 2. The round trip + the one-way change.
    check("sn3d->n3d",
          audio::ambisonic_convert(ctx, audio::AmbisonicFormat.SN3D,
                                   audio::AmbisonicFormat.N3D, 4, amb, rt)
          == audio::Status.Ok);
    check("one-way changes data", max_abs_diff(amb, rt) > 0.001);
    check("n3d->sn3d",
          audio::ambisonic_convert(ctx, audio::AmbisonicFormat.N3D,
                                   audio::AmbisonicFormat.SN3D, 4, rt, rt2)
          == audio::Status.Ok);
    check("round trip", max_abs_diff(amb, rt2) < 0.0001);

    // 3. The identity conversion stays identity.
    check("identity",
          audio::ambisonic_convert(ctx, audio::AmbisonicFormat.N3D,
                                   audio::AmbisonicFormat.N3D, 4, amb, rt)
          == audio::Status.Ok);
    check("identity stable", max_abs_diff(amb, rt) < 0.00001);

    // 4. The validation battery (refuse, never clamp).
    check("non-square channels",
          audio::ambisonic_convert(ctx, audio::AmbisonicFormat.N3D,
                                   audio::AmbisonicFormat.N3D, 3, amb, rt)
          == audio::Status.InvalidArg);
    check("over-ceiling channels",
          audio::ambisonic_convert(ctx, audio::AmbisonicFormat.N3D,
                                   audio::AmbisonicFormat.N3D, 36, amb, rt)
          == audio::Status.InvalidArg);
    var short_buf: f32[1023] = [0.0; 1023];
    check("length mismatch",
          audio::ambisonic_convert(ctx, audio::AmbisonicFormat.N3D,
                                   audio::AmbisonicFormat.N3D, 4,
                                   short_buf, rt)
          == audio::Status.InvalidArg);
    check("bad ctx",
          audio::ambisonic_convert(0, audio::AmbisonicFormat.N3D,
                                   audio::AmbisonicFormat.N3D, 4, amb, rt)
          == audio::Status.InvalidHandle);

    audio::shutdown(ctx);
}

// The fallback branch: no phonon — convert refuses explicitly
// (R-AUDIO-13's degradation). The channel math is pure and works on
// both shapes.
fn fallback_checks() {
    check("backend id", audio::backend() == audio::BACKEND_FALLBACK);
    check("channels o1", audio::ambisonic_channels(1) == 4);
    var amb: f32[1024] = [0.0; 1024];
    fill_fixture(amb);
    var out: f32[1024] = [0.0; 1024];
    fill_fixture(out);
    check("convert refused",
          audio::ambisonic_convert(0, audio::AmbisonicFormat.N3D,
                                   audio::AmbisonicFormat.SN3D, 4, amb, out)
          == audio::Status.NoBackend);
    check("final status", audio::last_status() == audio::Status.NoBackend);
}

fn main() {
    if audio::backend() == audio::BACKEND_PHONON {
        phonon_checks();
    } else {
        fallback_checks();
    }
    print("ambisonic ok");
}
