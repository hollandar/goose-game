# M0-T11 · Real-GPU sign-off — `examples/00_triangle`

The manual half of M0-T11's test criteria ("manual checklist signed off on
a real GPU"). CI covers the headless/lavapipe path; this covers the two
things CI cannot:

1. The **windowed** render path — real GPU + real display, so the demo
   takes GLFW → Vulkan surface instead of the `VK_EXT_headless_surface`
   fallback (including readback from presentable swapchain images).
2. The **MSVC** build — the native layer had only ever been compiled with
   gcc; commit `bb1a318` added MSVC flag compatibility but has never been
   through `cl.exe`.

**Reference commit:** `bb1a318` or later (`git log -1` must show it).

## Prerequisites

| What | Notes |
|---|---|
| Windows x64 | |
| VS 18, "Desktop development with C++" | provides `cl.exe` + CMake; `goose toolchain` should show MSVC (if not, open a Developer PowerShell for VS 18 first so `cl` is on PATH) |
| Vulkan SDK | provides the loader **and `vulkan-1.lib`** that CMake links. The graphics driver alone installs `vulkan-1.dll` but not the import lib — without it the engine takes the no-loader path and renders nothing |
| Goose v2026.6+ | Windows x64 prebuilt from the releases page, on PATH |
| git, Python ≥ 3.10 | |
| CMake ≥ 3.27 on PATH | VS 18's bundled CMake is fine; the Goose wrapper invokes `cmake` from PATH |

## Steps

### 1. Get the code

```
git clone https://github.com/hollandar/goose-game.git   # or: git pull
git log -1 --oneline    # must show bb1a318 or later
```

### 2. Build the shaders

```
python tools/build_shaders.py
```

Fetches the pinned `slangc` v2026.23.1 (Windows x64 zip, sha256-verified;
needs network) and compiles `shaders/passes/triangle.slang` →
`shaders/spv/`. To use your own compiler instead: `--slang <path>` (bare
names resolve via PATH). Platforms without a pinned release fall back to
a `slangc` on PATH with a warning — the drift gate then flags whatever
that costs; prefer the pinned fetch for sign-off artifacts.

### 3. Build + run the demo (this is also the MSVC build check)

```
goose run examples/00_triangle/game.goose
```

The Goose wrapper configures CMake (VS generator) and builds
`engine_native` with `cl.exe`, then runs the demo. Expected console
output — note there is **no** "headless surface" line (that only appears
on the display-less fallback path):

```
engine v0.1.0 · M0 demo: triangle
swapchain: 1280x720 · <n> images · fmt <f>
frames: 120 · sim time: <t>
golden screenshot: golden.ppm (1280x720)
bye
```

### 4. Visual check (the human part)

While the window is open (~2 s — 120 frames):

- [ ] Window titled **00_triangle** opens
- [ ] **Red upright triangle — apex at top center, base along the bottom
      edge — on a dark-blue background.**
      In Vulkan, NDC y = -1 is the *top* of the framebuffer (the opposite
      of OpenGL), so the apex vertex `(0, -1)` lands top-center. Apex-up
      is the correct orientation, not a flip.
- [ ] The triangle covers half the screen; no corruption, flicker, or
      black frames during the run
- [ ] No console errors; the window closes cleanly and `bye` prints

Note: Windows DPI scaling may make the window/surface a different size
than 1280×720 — `golden.ppm` reflects the actual framebuffer size; that
is fine.

### 5. Golden verification (the same tool CI runs)

```
python tools/verify_golden.py golden.ppm
```

Every line must print `ok`. Do **not** use `--strict` here — that is the
pixel-exact lavapipe reference; real-GPU color pipelines may encode the
clear color differently (the structural checks tolerate that).

### 6. (Recommended) native unit tests under MSVC

```
cmake -S . -B build\msvc -G "<VS 18 generator — see: cmake --list-generators>" -A x64
cmake --build build\msvc --config Release
ctest --test-dir build\msvc -C Release --output-on-failure
```

Expect registered tests to pass or skip gracefully:

- `core`, `vk`, `vk_no_icd` — hard-assert with a physical device present
  (yours is), so they must genuinely pass.
- `window` — not registered without xvfb/DISPLAY detection; skipping is
  expected.
- `swapchain` — the headless variant runs wherever the driver exposes
  `VK_EXT_headless_surface`; the windowed variant should run (real
  display). Report what happens either way.
- `render` — needs `VK_EXT_headless_surface` + the loader; skips
  gracefully if the driver doesn't expose it.

### 7. Sign-off record

Fill in and commit back into this file (or paste into the T11 tracking
issue/PR):

| Field | Value |
|---|---|
| Date | |
| OS build | |
| GPU / driver version | |
| Goose version | |
| MSVC (`cl.exe`) / CMake version | |
| Steps 3–5 result | |
| Step 6 result | |
| Notes | |
| Signed off by | |

**On failure:** attach `golden.ppm` + the full console output. M0-T11
stays open until the failure is resolved and this checklist passes.
