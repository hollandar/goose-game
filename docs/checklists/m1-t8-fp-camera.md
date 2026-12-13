# M1-T8 · First-person camera — manual feel check

The automated half of M1-T8's test criteria is deterministic and runs in
CI: `test/unit/98_fp_camera` (key sequence + mouse deltas → exact
position/orientation deltas, ±89° pitch clamp, sensitivity/invert-Y,
diagonal clamp, sprint/crouch multipliers) and `test/integration/30_fp_capture`
(capture toggle verified through the window shim's cursor-mode flag).

This checklist covers what those cannot: **feel** — sensitivity, clamp and
capture UX with a real mouse on a real display, through the GLFW backend.

**Reference commit:** the `M1-T8:` commit (`git log -1` must show it or later).

## Prerequisites

| What | Notes |
|---|---|
| Linux/macOS/Windows with a display | the GLFW backend needs one (X11/Wayland/Cocoa/Win32); CI's stub backend has no cursor |
| GLFW build of the engine | CMake must find the windowing dev headers (X11: `libx11-dev`); `goose run` builds the sidecar automatically |
| Goose v2026.6+ | on PATH |
| A mouse | with a button to click |

## Steps

### 1. Get the code

```sh
git checkout <M1-T8 commit>
```

### 2. Save the feel-check harness

Save this as `fp_feel.goose` **in the repo root** (bare imports resolve
beside the root file), run it, and delete it afterwards — it is a scratch
harness, not a shipped example:

```goose
// fp_feel — M1-T8 manual feel-check harness (docs/checklists/m1-t8-fp-camera.md).
// WASD move, Shift sprint, Ctrl crouch, Space/C fly up/down, click capture,
// Esc release. Prints camera state once a second.
//
// Package-path imports, not bare `import engine;`: from a root-level
// program a bare import resolves as a local file beside the program and
// goose does NOT build the engine C sidecar package — tcc then links with
// no engine library and fails with eight unresolved eng_window_*
// references. The `from "."` form resolves the package (sidecar build
// runs) and links; same style as examples/01_scene.
import engine from ".";
import engine.camera;
import std;
import math;
import os;

// GLFW key codes (the shim passes them through; stable across GLFW 3).
let KEY_W = 87; let KEY_A = 65; let KEY_S = 83; let KEY_D = 68;
let KEY_SPACE = 32; let KEY_C = 67; let KEY_ESC = 256;
let KEY_LSHIFT = 344; let KEY_LCTRL = 341;
let MOUSE_LEFT = 0;

fn main() {
    var w = engine::open(engine::default_config());
    if w.handle == 0 { print("no window — need a display + GLFW build"); return; }

    var cam = camera::camera_new();
    cam.pos = vec3<f64> { 0.0, 1.7, 5.0 };   // eye height, 5 m back from origin
    var st = camera::fp_new(w.handle, false); // start free; click to capture

    var held_w = false; var held_a = false; var held_s = false; var held_d = false;
    var held_up = false; var held_down = false;
    var held_sprint = false; var held_crouch = false;
    var last_x = 0.0; var last_y = 0.0; var have_last = false;
    var frame: i64 = 0;

    while !w.closed {
        engine::pump(w);
        var inp = camera::FrameInput { .. };
        var dx = 0.0; var dy = 0.0;
        for ev in w.events {
            match ev {
                Key k => {
                    let down = k.action != 0; // 1 press, 2 repeat; 0 release
                    if k.key == KEY_W { held_w = down; }
                    if k.key == KEY_A { held_a = down; }
                    if k.key == KEY_S { held_s = down; }
                    if k.key == KEY_D { held_d = down; }
                    if k.key == KEY_SPACE { held_up = down; }
                    if k.key == KEY_C { held_down = down; }
                    if k.key == KEY_LSHIFT { held_sprint = down; }
                    if k.key == KEY_LCTRL { held_crouch = down; }
                    if k.key == KEY_ESC && down { camera::set_captured(st, false); }
                },
                MouseButton b => {
                    if b.button == MOUSE_LEFT && b.action == 1 { inp.capture_pressed = true; }
                },
                Cursor c => {
                    if have_last { dx = c.x - last_x; dy = c.y - last_y; }
                    last_x = c.x; last_y = c.y; have_last = true;
                },
                _ => {},
            }
        }
        inp.forward = if held_w { 1.0 } else { if held_s { -1.0 } else { 0.0 } };
        inp.right = if held_d { 1.0 } else { if held_a { -1.0 } else { 0.0 } };
        inp.up = if held_up { 1.0 } else { if held_down { -1.0 } else { 0.0 } };
        inp.sprint = held_sprint;
        inp.crouch = held_crouch;
        inp.mouse_dx = dx;
        inp.mouse_dy = dy;

        camera::update(cam, st, inp, 1.0 / 60.0);

        frame = frame + 1;
        if frame % 60 == 0 {
            var line: u8[>..] = [];
            format(line, "pos (", cam.pos.x, ", ", cam.pos.y, ", ", cam.pos.z,
                   ")  yaw ", degrees(cam.yaw), "  pitch ", degrees(cam.pitch),
                   "  captured ", st.captured, "  mode ", camera::cursor_mode(w.handle), "\n");
            write_stdout(line);
        }
        sleep_ms(16);
    }
    engine::close(w);
    engine::window_term();
}
```

### 3. Run it

```sh
goose run fp_feel.goose
```

You get a window titled "engine" (nothing is rendered — M1-T12's `01_scene`
is the first rendered demo) and a state line once per second.

### 4. Feel checks

Work through the list; every line must hold. `yaw`/`pitch` print in
degrees; positive yaw = left, positive pitch = up.

| # | Check | Expected |
|---|---|---|
| 1 | Click in the window | cursor disappears and is locked to the window; state line shows `captured true  mode 2` |
| 2 | Press Esc | cursor reappears; `captured false  mode 0`; click re-captures |
| 3 | Move the mouse while **free** | yaw/pitch do **not** change (look is capture-gated, R-INP-5) |
| 4 | Capture, then move the mouse right | yaw decreases smoothly (look right); no acceleration, no drift after stopping |
| 5 | Move the mouse up/down | pitch follows (up = positive); at the extremes it **stops at ±89°** — the view never flips over |
| 6 | Hold W for ~1 s from the start | z drops by ≈4 m (5 → ≈1); strafe A/D and back S behave the same magnitude |
| 7 | Hold Shift+W | ≈2× the speed (≈8 m/s) |
| 8 | Hold Ctrl+W | ≈0.4× (≈1.6 m/s) |
| 9 | Hold W+D together | total speed equals W alone (diagonal is clamped, not additive) |
| 10 | Turn ~90° left (yaw ≈ +90), hold W | you move toward **-x** (movement is yaw-relative) |
| 11 | Space / C | rise / sink at ≈4 m/s (fly/no-clip default) |
| 12 | Sensitivity feel | comfortable at the 0.0025 rad/px default (~0.14°/px); a 360° turn takes a little over two full mouse sweeps |

If any line fails, record the observed behavior — do not tune constants in
place; sensitivity/speed changes are config decisions, not test fixes.

### 5. Clean up & sign off

```sh
rm fp_feel.goose
git status   # must be clean
```

- [x] All 12 checks pass
- [x] `python3 tools/run_tests.py` still green (98_fp_camera, 30_fp_capture included)

Signed: Adrian (operator)  Date: 2026-12-13  Machine/driver: Windows, AMD RX 7800 XT, driver 26.11.2

## Sign-off record — Windows host (2026-12-13)

Reference commit `e42b1cf` (the `M1-T8:` commit `ec15524` or later, as
required). Run through the GLFW/Win32 backend on the RX 7800 XT display
machine with `Enter-VsDevShell -Arch amd64` (a plain shell has no
`cl.exe`; the default x86 dev shell fails to link the x64 sidecar — the
same environment note as the M0-T11 record).

**All 12 feel checks pass** (operator attestation). Corroborating state
lines from the final session: capture/release transitions
(`captured true mode 2` ↔ `captured false mode 0`, four times),
consecutive identical lines while idle (no look drift after stopping),
`pos` moving only while keys are held with yaw-relative direction, and
`y` rising under Space. The speed/clamp checks (5, 7, 8, 9) and the
free-mouse gate (3) were verified in a focused follow-up pass after the
first session's taps left per-second deltas unreadable.

Suite gate: `tools/run_tests.py` on this host the same day — 17 passed /
3 skipped (no headless surface) / 0 failed, 98_fp_camera and
30_fp_capture included.

### Harness finding (goose v2026.6): bare imports skip the C sidecar

The harness as originally written here used bare `import engine;` /
`import camera;`. From a root-level program those resolve as local files
beside the program, and goose does **not** build the engine C sidecar
package for them: `goose run` goes straight to tcc, which links with no
engine library and fails with eight unresolved `eng_window_*`
references (`eng_window_create`, `_set_vsync`, `_set_cursor_mode`,
`_poll_events`, `_should_close`, `_get_cursor_mode`, `_destroy`,
`_term`). The snippet above now uses package-path imports
(`import engine from ".";` + `import engine.camera;`, the style
`examples/01_scene` uses); that resolves the package, triggers the
sidecar build, and links.

Two red herrings worth not repeating: wiping `~/.goose/build/pkg` does
**not** help (the cache was healthy; this is import resolution, not
staleness — a wiped cache simply rebuilds and fails identically), and
the failure is program-specific, not host-specific: `examples/01_scene`
linked and ran fine throughout (it imports `engine from "../.."`), which
is what proved the toolchain healthy.
