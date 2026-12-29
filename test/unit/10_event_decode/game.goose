// M0-T5 unit: event decoding from a fake shim buffer. decode_event is
// pure, so this needs no window, no display and no native backend — it
// runs anywhere. The windowed queue -> drain round trip is covered by
// test/integration/10_window.
import engine from "../../..";

fn main() {
    // A fake shim buffer: one raw event per kind, exactly as the backend
    // would deliver it (field meanings per eng_window.h).
    var raw: engine::EngEventRaw[>..] = [];
    raw.push(engine::EngEventRaw { kind: engine::EV_CLOSE, code: 0, action: 0, mods: 0, x: 0.0, y: 0.0 });
    raw.push(engine::EngEventRaw { kind: engine::EV_RESIZE, code: 0, action: 0, mods: 0, x: 640.0, y: 480.0 });
    raw.push(engine::EngEventRaw { kind: engine::EV_KEY, code: 65, action: 1, mods: 1, x: 0.0, y: 0.0 });
    raw.push(engine::EngEventRaw { kind: engine::EV_CHAR, code: 233, action: 0, mods: 0, x: 0.0, y: 0.0 });
    raw.push(engine::EngEventRaw { kind: engine::EV_MOUSE_BUTTON, code: 0, action: 2, mods: 0, x: 0.0, y: 0.0 });
    raw.push(engine::EngEventRaw { kind: engine::EV_CURSOR, code: 0, action: 0, mods: 0, x: 12.5, y: 37.25 });
    raw.push(engine::EngEventRaw { kind: engine::EV_SCROLL, code: 0, action: 0, mods: 0, x: 0.0, y: -1.5 });
    raw.push(engine::EngEventRaw { kind: engine::EV_GAMEPAD_CONNECT, code: 2, action: 0, mods: 0, x: 0.0, y: 0.0 });
    raw.push(engine::EngEventRaw { kind: engine::EV_GAMEPAD_DISCONNECT, code: 3, action: 0, mods: 0, x: 0.0, y: 0.0 });
    raw.push(engine::EngEventRaw { kind: 99, code: 7, action: 0, mods: 0, x: 0.0, y: 0.0 }); // future kind
    raw.push(engine::EngEventRaw { kind: engine::EV_NONE, code: 0, action: 0, mods: 0, x: 0.0, y: 0.0 });

    // Decode the fake buffer; one deterministic line per event.
    for r in raw {
        let ev = engine::decode_event(r);
        match ev {
            Closed => print("close -> Closed"),
            Resized v => print("resize -> Resized ", v.width, "x", v.height),
            Key v => print("key -> Key ", v.key, " ", v.action, " ", v.mods),
            Char v => print("char -> Char ", v.codepoint),
            MouseButton v => print("mouse -> Button ", v.button, " ", v.action, " ", v.mods),
            Cursor v => print("cursor -> Cursor ", v.x, " ", v.y),
            Scroll v => print("scroll -> Scroll ", v.x, " ", v.y),
            GamepadConnected v => print("gamepad -> Connected ", v.slot),
            GamepadDisconnected v => print("gamepad -> Disconnected ", v.slot),
            Unknown v => print("unknown -> Unknown ", v.kind),
        }
    }

    // Invariant spot-checks: a wrong variant or truncated payload must
    // fail loudly (exit 1), not just drift the stdout diff.
    let rz = engine::decode_event(engine::EngEventRaw {
        kind: engine::EV_RESIZE, code: 0, action: 0, mods: 0, x: 800.0, y: 600.0,
    });
    match rz {
        Resized v => {
            if v.width != 800 || v.height != 600 {
                print("FAIL: resize payload ", v.width, "x", v.height);
                exit(1);
            }
        },
        _ => { print("FAIL: resize did not decode as Resized"); exit(1); }
    }

    let ky = engine::decode_event(engine::EngEventRaw {
        kind: engine::EV_KEY, code: 65, action: 2, mods: 3, x: 0.0, y: 0.0,
    });
    match ky {
        Key v => {
            if v.key != 65 || v.action != 2 || v.mods != 3 {
                print("FAIL: key payload");
                exit(1);
            }
        },
        _ => { print("FAIL: key did not decode as Key"); exit(1); }
    }

    let uk = engine::decode_event(engine::EngEventRaw {
        kind: 99, code: 0, action: 0, mods: 0, x: 0.0, y: 0.0,
    });
    match uk {
        Unknown v => { if v.kind != 99 { print("FAIL: unknown kind"); exit(1); } },
        _ => { print("FAIL: unknown kind did not decode as Unknown"); exit(1); }
    }

    print("decode ok");
}
