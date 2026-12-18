# M4-T10 · Physics playground — manual sign-off (`examples/04_physics`)

The automated half of M4-T10's test criteria is deterministic and runs in
CI: the demo runs a 600-step scripted gauntlet headless (a pure
function of the frame number over the fixed 1/60 step) and prints one
`PHYS_HASH` line — the FNV-1a hash of the five dynamic bodies' synced
Transforms + the character's feet. `tools/verify_physics_golden.py`
compares it against the committed `examples/04_physics/golden_hash.txt`
(the determinism gate) and structurally verifies the frame-600 golden.
Jolt's determinism contract (its `Docs/Architecture.md`): same binary
+ same API call order — the build is x86-64 baseline, so the hash is
machine-independent on this platform class.

This checklist covers what the hash cannot: **feel and behaviour** —
the crate stack staying put, the character never clipping geometry, the
push policy, the hinge, reset, and the debug overlay, on a real display
through the GLFW backend.

**Reference commit:** the `M4-T10:` commit (`git log -1` must show it or later).

## Prerequisites

| What | Notes |
|---|---|
| Linux/macOS/Windows with a display | the GLFW backend needs one (X11/Wayland/Cocoa/Win32) |
| Vulkan loader + a driver | the demo renders; without one it degrades to window-only and the physics still run, but the checks below need the picture |
| Goose v2026.6+ | on PATH; `goose run` builds the sidecar (Jolt via FetchContent — the first build is slow, ~2-3 min) |
| A mouse | with a button to click (capture) |

## Steps

### 1. Get the code

```sh
git checkout <M4-T10 commit>
goose run examples/04_physics/game.goose
```

The window opens on the scripted **attract run**: the character settles,
walks into the blue push box and shoves it across the floor, turns
around, walks back, jumps, strafes, and settles facing the scene. The
crate stack (right, x = 3) and the hinged plank (left, hanging from the
red post at y ≈ 2.35) are untouched by the script.

**Any movement key or mouse click hands control to the player** (R and
F3 never interrupt the script). The hash frame (600) only fires in a
headless run — in a windowed run the demo runs until you close it.

### 2. Controls

| Input | Action |
|---|---|
| Click / Esc | capture / release the cursor (mouse-look is capture-gated) |
| WASD | walk (yaw-relative); Shift sprint (≈1.6×); C crouch (≈0.4×) |
| Space | jump |
| R | reset the scene (bodies, hinge, character — everything back to the start) |
| F3 | toggle the debug overlay (body wireframes, contact points, constraint anchors/axes) |
| Window close | quit |

### 3. Checks

Work through the list; every line must hold.

| # | Check | Expected |
|---|---|---|
| 1 | Watch the crate stack for 30 s untouched | the three crates sit perfectly still — no creep, wobble, or topple (they settle in the first frames and sleep) |
| 2 | Walk into the crate stack (turn right, hold W) | the capsule **stops against the crates** — you cannot clip through or push them over by walking; jumping on top lands and stays |
| 3 | Walk into the blue push box | the box **slides ahead of you** at your pace (the game-side shove policy — CharacterVirtual collides with it but never pushes it), then coasts to a stop; no jitter, no tunneling at speed |
| 4 | Sprint into the box at full speed | the box still tracks you (capped ≈2.5 m/s) — it never lags behind enough for the capsule to overlap it |
| 5 | Watch the plank | it hangs from the hinge and **swings freely** (undamped pendulum, period ≈1.1 s) — it never detaches, never falls, and its tip clears the floor at the bottom of the swing |
| 6 | Walk the whole scene | floor everywhere (16×16 slab), no holes; the post and bracket are solid; you can stand on the push box and on the crates |
| 7 | Press R mid-run | everything snaps back: crates re-stacked, box at its start, plank hanging at rest... mid-swing from the same pose, character at spawn; the log prints `trace: reset` |
| 8 | Press F3 | the overlay toggles: white wireframes on every body, contact crosses where bodies touch, the hinge's anchor + axis lines; the log prints the toggle. Contacts appear while the box slides (bodies awake) and vanish once everything sleeps |
| 9 | Jump (Space) | a clean hop (≈1 m), lands without bounce or sink; landing on the push box works |
| 10 | Click to capture, move the mouse | look follows (±89° pitch clamp); Esc releases; movement keys while free do not fight the script |
| 11 | Let the attract script finish its 600 frames... in a windowed run it does not cap — instead: walk into the box, push it far, press R, repeat | the scene is identical after every reset (the build is deterministic; no state leaks between resets) |
| 12 | Close the window | clean exit — no hang, no crash in the log |

If any line fails, record the observed behavior — do not tune constants
in place; physics feel changes are design decisions, not test fixes.

### 4. Sign off

- [ ] All 12 checks pass
- [ ] CI green: the `M4 demo` step (headless run + `PHYS_HASH` == golden + structural golden + validation-clean re-run)
- [ ] `python3 tools/run_tests.py` still green (the physics suite included)

Signed: ______________________  Date: ____________  Machine/driver: ______________________

## Sign-off record

_(fill in per host — commit it back)_