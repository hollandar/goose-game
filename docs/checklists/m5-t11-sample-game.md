# M5-T11 · Sample game — manual sign-off (`examples/05_game`)

The automated half of M5-T11's test criteria is deterministic and runs in
CI: the game runs a 600-frame scripted playthrough headless (the director
is a pure function of the frame number over the fixed 1/60 step — settle,
collect both floor orbs, jump-collect the pedestal orb, kick the marble
off the seesaw, settle) and prints one `SAMPLE_HASH` line — the FNV-1a hash of the deterministic
gameplay state (score, flashlight, win state, and director phase).
`tools/verify_sample_golden.py` compares it against the committed
`examples/05_game/golden_hash.txt`, then checks the dynamic physics
state with tolerant bounds and structurally verifies the frame-600 golden;
the CI step also greps the win line and re-runs under `--validation`.
Jolt's determinism contract (its `Docs/Architecture.md`): same binary
+ same API call order — the build is x86-64 baseline, so the hash is
machine-independent on this platform class.

This checklist covers what the hash cannot: **feel and behaviour** —
the collection radius, the jump-collect, the seesaw kick and rock, the
flashlight, pause/slow-mo, the reset-through-saved-bytes reproducibility,
and the bindings file, on a real display through the GLFW backend.

**Reference commit:** the `M5-T11:` commit (`git log -1` must show it or later).

## Prerequisites

| What | Notes |
|---|---|
| Linux/macOS/Windows with a display | the GLFW backend needs one (X11/Wayland/Cocoa/Win32) |
| Vulkan loader + a driver | the game renders; without one it degrades to window-only and the checks below need the picture |
| Goose v2026.6+ | on PATH; `goose run` builds the sidecar (Jolt via FetchContent — the first build is slow, ~2 min) |
| A mouse | with a button to click (capture) |

## Steps

### 1. Get the code

```sh
git checkout <M5-T11 commit>
goose run examples/05_game/game.goose
```

On startup the level is built, saved to `examples/05_game/level.scene`,
cleared and reloaded from those bytes before physics attaches (the log
prints the `level: 13 entities · ... saved -> cleared -> reloaded` line —
the in-process world-reload path, ADR-08/R-EXT-4, exercised for real).
The window then opens on the scripted **attract playthrough**: the
character settles, walks to the two floor orbs, jump-collects the
pedestal orb (the win line prints), walks around to the seesaw's west
side and kicks the marble — it rolls across the hinge and rocks the
plank — then settles facing the seesaw.

**Any movement key or jump press hands control to the player** (a mouse
click only captures the cursor; R and the flashlight never interrupt
the script). The hash frame (600) fires in every run, windowed or
headless: it prints `SAMPLE_HASH` and writes `sample_golden.ppm`
(overwriting the headless copy — re-run headless to restore it; a
windowed hash taken after you have steered the character will not
match the golden by design). A headless run ends right after; a
windowed run keeps going until you close the window.

### 2. Controls

| Input | Action |
|---|---|
| Click / Esc | capture / release the cursor (mouse-look is capture-gated) |
| WASD / arrows | walk (yaw-relative) |
| Space | jump |
| F | flashlight toggle (the point light rides the camera) |
| P | pause (game time freezes — dt exactly 0) |
| LeftAlt | slow-mo while held (quarter speed) — the bundled `bindings.json`'s rebinding of the default LeftShift, which proves the file took effect |
| R | reset the world through the saved level bytes (everything back to the start) |
| Window close | quit |

### 3. Checks

Work through the list; every line must hold.

| # | Check | Expected |
|---|---|---|
| 1 | Watch the attract playthrough finish (hands off) | the character collects both floor orbs on contact, jump-collects the pedestal orb at its apex, the win line prints (`win: all 3 pickups collected at frame N`), then it kicks the marble — the marble rolls ALONG the plank, crosses the hinge, and the plank rocks (west end rises, east end drops) as its weight passes; the marble rolls off the east end to the floor; the character settles facing the seesaw |
| 2 | Press R mid-play | everything snaps back: orbs restored, marble on the plank's west end, plank level, character at spawn; the log prints `reset: world + scene reloaded (frame=N)` — the reset goes through the same saved bytes as startup |
| 3 | Collect the orbs yourself (press a movement key to take control) | each orb vanishes on contact (walk into it — the 1 m radius is generous); the pedestal orb needs a jump (Space at the pedestal's side — the apex carries you over its 1 m top); collecting all three prints the win line |
| 4 | Kick the marble yourself | walking into the marble from its WEST side shoves it east (the game-side kick — CharacterVirtual collides with it but never pushes it); from the north/south/east sides nothing happens (walk around); a proper kick rocks the seesaw as in check 1 |
| 5 | Press F in a dark corner of the level | the flashlight toggles: a warm pool of light appears on the floor/walls ahead, riding with you as you turn; press F again — it goes dark (the sun still lights the scene) |
| 6 | Press P, then move the mouse | the world freezes (the marble mid-roll stops dead, the character hangs in mid-jump); mouse-look still works while paused; press P again — time resumes seamlessly |
| 7 | Hold LeftAlt while walking | quarter-speed movement while held (the sim stretches, nothing clips); release — normal speed resumes; note it is LeftAlt, NOT the default LeftShift — the bundled bindings.json replaced the mapping (delete `$XDG_CONFIG_HOME/05_game/bindings.json` if you previously rebound, or the user file wins) |
| 8 | Walk the whole level | floor everywhere (16×16 slab), no holes; the two walls, the pedestal, the fulcrum post and the stopper are solid; you cannot clip through the plank (its underside is 0.73 m — crouch-height would pass, walk-height does not); you can stand on the pedestal and on the plank |
| 9 | Jump (Space) a few times | a clean hop (≈1.25 m apex), lands without bounce or sink; jumping onto the pedestal works |
| 10 | Click to capture, move the mouse | look follows (±89° pitch clamp); Esc releases; pressing a movement key during the attract playthrough hands control over cleanly (the script stops steering) |
| 11 | Reset twice in a row, kick, reset, kick again | the seesaw behaves identically every time (the build is deterministic; no state leaks between resets — the marble always starts on the plank's west end, the plank always level) |
| 12 | Close the window | clean exit — no hang, no crash in the log |

If any line fails, record the observed behavior — do not tune constants
in place; game feel changes are design decisions, not test fixes.

### 4. Sign off

- [ ] All 12 checks pass
- [ ] CI green: the `M5 sample game` step (headless run + win line + `SAMPLE_HASH` == golden + structural golden + validation-clean re-run)
- [ ] `python3 tools/run_tests.py` still green

Manual session signed off by **Adrian Holland** on **2026-12-27**. Apple M5, macOS 27.2.1, MoltenVK 1.4.2.

## Sign-off record

### Apple Silicon · 2026-12-27

Manual gameplay and stability QA passed. Adrian confirmed movement, mouse
capture and release, jumping, pickups, the seesaw, flashlight, pause,
slow motion, reset, resizing, fullscreen, app switching, minimising,
restoring and clean exit. The resize retest followed a fix for stale
swapchain framebuffers. A scripted resize run also reached the three-pickup
win and saved the frame-600 image at 1600×1200.

This signature covers the exercised Mac checks. The full 12-item protocol
was not individually recorded. The separate CI and suite gates remain
unchecked. See the [macOS results](m7-t6-windows-macos.md#macos-manual-sign-off)
for automated findings and editor coverage.
