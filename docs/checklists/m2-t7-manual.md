# M2-T7 · Lit testbed — manual shadow-quality & settings sign-off

The automated half of M2-T7's test criteria runs in CI: the demo
(`examples/02_lit`) renders headless and `tools/verify_lit_golden.py` gates
its golden structurally (sunlit floor, the cascade cast-shadow footprint, the
warm point pool, per-material albedo, ACES rolloff), and the same step re-runs
it under `--validation` (exit-FATAL on any validation error the render adds
over the ICD-enumeration baseline). Those gates are device-stable but coarse —
they prove the features are *present*, not that they look *right*.

This checklist covers what they cannot: **shadow quality** (acne,
peter-panning, cascade seams — the M2-T7 "acceptable ranges" criterion) and
the **feel of the settings knobs** on a real GPU + real display, walking the
testbed in the windowed build.

**Reference commit:** the `M2-T7:` commit (`git log -1` must show it or later).

## Prerequisites

| What | Notes |
|---|---|
| Linux/macOS/Windows with a display | the GLFW backend needs one (X11/Wayland/Cocoa/Win32); the windowed walk is uncapped and interactive |
| A real (or capable software) GPU | lavapipe/llvmpipe render correctly but slowly; a real GPU makes the walk comfortable |
| GLFW build of the engine | CMake must find the windowing dev headers (X11: `libx11-dev`); `goose run` builds the sidecar automatically |
| Goose v2026.6+ | on PATH |
| A mouse | click to capture the look (Esc releases) |

## Steps

### 1. Get the code

```sh
git checkout <M2-T7 commit>
```

### 2. Run the demo (windowed)

```sh
goose run examples/02_lit/game.goose
```

With a display present the demo takes the window + Vulkan-surface path
(uncapped — no `FRAME_CAP`); you get a 1280×720 window titled `02_lit`. Click
in the window to capture the mouse (WASD to walk, Shift sprint, Space/C fly,
Esc to release), or just watch the fixed start pose. Close the window to exit.

### 3. The testbed (what you are looking at)

A procedural lighting testbed — known geometry so the shadows are easy to
judge. The camera starts at eye height 1.7 m, 6 m back, looking down −z:

| Entity | Placement | Notes |
|---|---|---|
| Ground | 40×40 plane at y=0, grey | receives; the sun rakes across it |
| Backdrop wall | x[−20,20], y[0,6], at z=−5, facing +Z | faces *away* from the sun, so it reads dark except where the spot reaches it |
| White box | (−1.2, 0.5, −1.0), 1 m cube | shadow caster |
| Red box | (0.8, 0.75, −2.0), 1.5 m cube | shadow caster |
| Blue box | (2.2, 0.4, −0.2), 0.8 m cube | shadow caster |
| Sun | directional, white, intensity 3, toward (−0.35, 0.62, −0.70) | high, far −z side, slightly left; **4 cascaded shadows** (1024 px tiles) |
| Spot | (3.5, 4.5, 2.5), warm-white, intensity 150, range 16, cone 14°/26° | high on the camera side, shines down-and-away over the boxes; **casts** (512 px atlas) |
| Point | (−3, 1.2, 0.5), warm, intensity 20, range 9 | unshadowed fill (ADR-12 defers omni maps) |

Because the sun is on the far −z side, the boxes' shadows sweep toward the
camera and to the right (+z, +x) across the floor. The spot pools warm light
on the floor around (0, 0, −2); the point pools warm light on the floor to the
camera's left near (−3, 0, 0.5).

### 4. Shadow-quality checks (the M2-T7 criterion)

Walk close to the boxes and look along the floor. Every line must hold at the
**default** settings (const bias 0.03 m, slope scale 0.06, 4 cascades, 1024 px
tiles). Record anything that does not.

| # | Check | Expected at defaults |
|---|---|---|
| 1 | **Shadow acne** — sunlit floor between/around the boxes, and the sun-facing box tops | Smooth, even brightness. No dark banding, striping or moiré parallel to the light direction on any sunlit surface |
| 2 | **Peter-panning** — the contact line where each box meets its own shadow | The shadow touches the box base; no visible gap where the shadow "floats" detached. A slight separation at the most grazing sun angle is acceptable |
| 3 | **Cascade seams** — sweep the gaze across the floor from near to far (the 4 cascades hand off along the view) | No visible brightness step or seam line on the floor where one cascade blends into the next (the blend fraction hides the transition) |
| 4 | **Shadow sharpness** — the box shadow edges on the floor | Reasonably crisp near the camera (cascade 0), softly filtered further out (PCF + coarser cascades); no hard aliasing stair-steps dominating |
| 5 | **Spot shadow + cone** — the spot's pool and the shadows it casts | The pool edge shows a soft penumbra (inner 14° → outer 26° smoothstep); the boxes cast visible shadows inside the pool, in contact with their bases |
| 6 | **Point fill** — the warm pool on the left floor | Warm (R>B) falloff pool with **no** shadow disc — point lights never cast in v1 |

If a line fails, record the observed behavior and the settings you were on —
do **not** tune the bias constants in place to make it pass; acne/peter-panning
ranges are a rendering decision (M2-T3/T4), and the defaults are what the
milestone pins.

### 5. Settings knobs (the M2-T6 cvars, exercised live)

Program args go after `--` (goose run otherwise treats them as its own). Each
override must take effect and the scene must keep rendering (no crash, no
black frame). The demo prints its resolved settings on the first line
(`settings: map … cascades … bias … budget … fxaa … mode …`), so you can
confirm the override landed.

| Command (append to `goose run examples/02_lit/game.goose -- …`) | Expected |
|---|---|
| `--shadow-cascades=1` | Shadows still present (near field sharper, far field coarser); the stats line drops to 13 draws (one cascade tile × 3 casters instead of 4 × 3) |
| `--shadow-map-size=512` | Shadow edges softer / more aliased, still present; settings line shows `map 512` |
| `--shadow-const-bias=0.25` | A large constant bias lifts the depth test — expect the shadows to **detach** from the box bases (visible peter-panning). Record whether the knob demonstrably moves the shadow (it is wired into both `cascade_fit` and `spot_shadow_pack`) |
| `--light-budget=1` | Sun only: the spot and point pools disappear (directional lights lead the budget; punctual drop first); stats drop to 19 draws |
| `--fxaa=0` | Box silhouette edges against the floor/wall read slightly more aliased than with FXAA on |
| `--wireframe` | Meshes draw as wireframe (debug mode 1); settings line shows `mode 1` |
| `--bounds` | Each mesh's AABB box draws around it (debug mode 2); settings line shows `mode 2` |

### 6. Post-chain checks

| # | Check | Expected |
|---|---|---|
| 1 | **ACES rolloff** — the brightest spot-pool centre | Rolls off toward white smoothly; no hard-clipped flat-white disc, no banding in the midtones |
| 2 | **FXAA** — box silhouette edges (compare `--fxaa=0` vs default) | Edges are smoothed at defaults; turning FXAA off makes them measurably more jagged |
| 3 | **No blowout** — the whole frame | No fully-saturated (255) highlight regions beyond the small specular hits; the golden verifier's "max channel 221" reflects this |

### 7. Sign off

- [ ] All 6 shadow-quality checks pass at defaults (§4)
- [ ] All 7 settings knobs take effect, scene keeps rendering (§5)
- [ ] All 3 post-chain checks pass (§6)
- [ ] `python3 tools/run_tests.py` still green (the M2 unit tests 141/142/144/145 are untouched by the demo)
- [ ] `python3 tools/verify_lit_golden.py golden.ppm --width 1280 --height 720` passes on a headless run of this commit

Signed: ______________________  Date: ____________  Machine/driver: ______________________

## Sign-off record

_Fill in a section per host and commit it back (the m0-t11 / m1-t8 pattern)._

<!--
### <Host> sign-off (date)

Reference commit `<sha>`. Run on <GPU/driver>.

§4: <pass/fail per line, notes>
§5: <pass/fail per knob, notes>
§6: <pass/fail per line, notes>
Suite gate: tools/run_tests.py <n passed / n skipped / 0 failed>.
-->
