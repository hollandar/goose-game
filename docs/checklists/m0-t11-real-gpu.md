# M0-T11 · Real-GPU sign-off — `examples/00_triangle`

The manual half of M0-T11's test criteria ("manual checklist signed off on
a real GPU"). CI covers the headless/lavapipe path; this covers the things
CI cannot:

1. The **windowed** render path — real GPU + real display, so the demo
   takes GLFW → Vulkan surface instead of the `VK_EXT_headless_surface`
   fallback (including readback from presentable swapchain images).
2. The **MSVC** build — the native layer had only ever been compiled with
   gcc; commit `bb1a318` added MSVC flag compatibility but has never been
   through `cl.exe`.
3. The **headless path on a real (non-lavapipe) driver** — added after the
   Windows sign-off: the Linux host's AMD GPU runs RADV, which exposes
   `VK_EXT_headless_surface`, confirming the fallback path on real silicon
   rather than CI's lavapipe (see "Linux sign-off" below).

Records accumulate per host: fill in a section, commit it back.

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
| Date | 2026-12-11 |
| OS build | Windows 11 Pro (build 26100) |
| GPU / driver version | Intel UHD Graphics 620 — driver 31.0.101.2135 |
| Goose version | v2026.6 (runtime 7dae532b125a) |
| MSVC (`cl.exe`) / CMake version | cl.exe 19.51.36263 (VS 18 BuildTools, MSVC toolset 14.51.36231) / CMake 4.4.4 |
| Steps 3–5 result | PASS — `goose run` built with `cl.exe` and ran windowed (no headless-surface line): 120 frames, clean `bye`; step 4 visual check confirmed (red upright triangle, apex top-center, dark-blue background, ~50% coverage, no artifacts); `verify_golden.py golden.ppm` printed `ok` on every line — re-run after the validation fixes below with identical results |
| Step 6 result | 5/5 PASS — `core`, `vk`, `vk_no_icd` genuinely pass; `swapchain` passes with **0 validation errors** (lifecycle delta 0; windowed 640x480 x2 fmt=37 FIFO, resize to 800x600 ok; headless variant skipped — the Intel driver does not expose `VK_EXT_headless_surface`); `render` skips gracefully (same reason); `window` not registered (no xvfb/DISPLAY detection on this host) |
| Notes | See "Sign-off notes" below — three real engine bugs found by the Khronos validation layer and fixed (touching M0-T7/T8/T9 code; CI should re-run), plus MSVC build fixes and Windows shader-tooling portability fixes |
| Signed off by | Adrian |

## Sign-off notes (2026-12-11)

The MSVC + real-GPU half of this sign-off found issues CI (gcc + lavapipe,
no validation layer installed) cannot see. All fixed; everything below was
re-verified on this machine afterwards (ctest 5/5, demo + golden re-run).

**MSVC build fixes** (the native layer had never been through `cl.exe`):

- `src/render/eng_render.c`: `strerror` is deprecated on MSVC (C4996) and
  the shims build `/W4 /WX` → added `eng__strerror_local` (`strerror_s` on
  MSVC, `strerror` elsewhere).
- `src/window/eng_window_stub.c`: same class, latent (`strcpy` →
  `snprintf`); the stub is not compiled on Windows (GLFW is always on
  there) but would break an MSVC stub build.
- `tools/verify_golden.py`: died with `UnicodeEncodeError` right before the
  last `ok` lines — the `≈` character cannot be encoded on a default cp1252
  Windows console. stdout is now forced to UTF-8.
- `CMakeLists.txt`: `engine_native` is built from `$<TARGET_OBJECTS:...>`,
  which drops the shims' PUBLIC includes too — `test_render` could not find
  `vulkan/vulkan.h` on Windows (CI's system `libvulkan-dev` masked it).
  `engine_native` now re-propagates `Vulkan::Headers`.
- `test/native/test_swapchain.c`: `nanosleep` is POSIX-only → `Sleep` on
  Win32.

**Validation-layer findings** (SDK-installed `VK_LAYER_KHRONOS_validation`;
CI's lavapipe image has no layer, so its zero-error gate passed trivially
there). Three real engine bugs, each fixed:

1. `VUID-VkSubmitInfo-pWaitDstStageMask-parameter` — both submitting paths
   in `eng_vk.c` (`eng_vk_swapchain_present`'s submit and
   `eng_vk_swapchain_end_frame` windowed) set `waitSemaphoreCount = 1`
   with `pWaitDstStageMask = NULL`. Now `TOP_OF_PIPE` (safe for any frame
   CB content). This also affected the M0-T11 demo path — invisible there
   only because the demo does not enable the validation layer.
2. `VUID-VkPresentInfoKHR-pImageIndices-01296` — presenting an acquired
   but unrendered image leaves it in `UNDEFINED` layout; present requires
   `PRESENT_SRC`. The raw `acquire→present` path has no recording window
   (render work rides `begin_frame`/`end_frame`), so
   `eng_vk_swapchain_present` now rides a fenced one-shot
   `UNDEFINED→PRESENT_SRC` barrier command buffer in its submit;
   `test_swapchain`'s empty-frame paths record their own transition via
   `eng_vk_raw_frame_cb` (the render-pass path gets it from the pass's
   `finalLayout`).
3. `VUID-VkSwapchainCreateInfoKHR-imageSharingMode-01278` — the swapchain
   was created `VK_SHARING_MODE_CONCURRENT` with one family; concurrent
   swapchains require `queueFamilyIndexCount > 1`, which single-family
   GPUs cannot satisfy. Now `VK_SHARING_MODE_EXCLUSIVE` + the one graphics
   family (the standard pattern), with barriers aligned to EXCLUSIVE
   ownership rules (`VUID-VkImageMemoryBarrier-image-04069`: src == dst
   absent a family transfer). The readback barriers' family stamping was
   already correct for EXCLUSIVE.

**Shader-tooling portability** (found during sign-off: the first Windows
`goose run` silently rewrote the committed `render_bindings.goose` into a
corrupted state — cp1252 bytes where UTF-8 em dashes/§ belonged,
backslashed paths in comments, CRLF endings; binding values unchanged):

- `tools/build_shaders.py` put an `os.path.join`-built path into the
  reflection doc's `source` field → backslashes on Windows. Now a
  forward-slash literal.
- Both tools used locale-default encoding/newlines for all file I/O →
  cp1252 + CRLF on Windows. Now explicit `encoding="utf-8"` everywhere and
  `newline="\n"` for the generated module; the generator also normalizes
  backslashes in source paths defensively.
- Verified: regenerating on Windows now produces a byte-identical file
  (sha256 match against HEAD) and `build_shaders.py --check` passes.
- Added `.gitattributes` pinning `render_bindings.goose` to LF in repo
  *and* worktree, so regeneration under `core.autocrlf=true` leaves no
  phantom "modified" entry.

Items 1–3 touch M0-T7/T8/T9 engine code rather than M0-T11 itself — CI
(lavapipe) should re-run to confirm no regression there. Local state after
the fixes: ctest 5/5 (swapchain validation delta 0), demo runs windowed,
`verify_golden.py` all `ok`.

## Linux sign-off — real-GPU headless path (2026-12-13)

The Windows host cannot run the headless path (neither AMD nor Intel driver
exposes `VK_EXT_headless_surface`), so the real-GPU confirmation of that
path came from a Linux host: an AMD Radeon AI PRO R9700 (Navi 48 / gfx1201)
under RADV. Ran in a clean detached worktree of the reference commit (the
main tree carried unrelated M1-T12 WIP); the M0 demo path is unchanged
between the Windows sign-off and this commit.

| Field | Value |
|---|---|
| Date | 2026-12-13 |
| OS build | Ubuntu x86_64, kernel 7.0.0-48-generic |
| GPU / driver version | AMD Radeon AI PRO R9700 (Navi 48, gfx1201) — RADV, Mesa 26.2.4, Vulkan instance 1.4.341; `test_vk` confirms device type DISCRETE (vendor 0x1002, device 7551, 5 queue families) |
| Goose version | v2026.6 (runtime 7dae532b125a) |
| Reference commit | `ac017b0` (clean worktree) |
| Shader drift gate | PASS — `build_shaders.py` regenerated `render_bindings.goose` byte-identical; `--check` OK |
| Native build + ctest | PASS — ci preset (gcc) builds; **11/11** ctest on RADV: `core`, `vk`, `vk_no_icd`, `swapchain`, `render`, `assets`, `gltf`, `mesh`, `pbr_mesh`, `sky`, `cube`. `render` golden-matches ±1 on real silicon. Caveat: this host has no `VK_LAYER_KHRONOS_validation`, so the zero-validation-error gate passes trivially here (the Windows hosts covered that) |
| Goose suite | **19/20** — one failure, `unit/100_ibl`, driver-dependent, **not an M0-T11 blocker** (details below) |
| Demo + golden | PASS — `00_triangle` on the R9700 via headless surface: 120 frames, swapchain 1280x720 · 4 images · fmt 37, clean `bye`, exit 0. `verify_golden.py`: every line `ok`; **`--strict`: all 921 600 pixels exact** (red 460 800 == clear 460 800 == 50%). Golden sha256 `de2dc9c5…414f` identical across three RADV runs, the earlier lavapipe run, and the Windows-era llvmpipe comparison — the M0 pass is byte-exact across drivers |
| CLI + degradation | PASS — `--vulkan-device=R9700` forces the AMD device (selection proof; a non-matching pref logs `no Vulkan device matching …` and falls back to window-only mode with the loop still live, exit 0); `--window-size=640x360` → swapchain + golden at 640x360 |
| Windowed path | N/A on this host — no `libx11-dev` (GLFW fetch skipped) and no display session. Covered by CI's Xvfb job and the Windows sign-off above |
| Signed off by | (pending — Adrian; verification executed by the OpenCode agent) |

### Linux sign-off notes (2026-12-13)

**Environment gotcha — libdrm shadowing breaks RADV on this host.**
`/etc/ld.so.conf.d/20-amdgpu.conf` prepends `/opt/amdgpu/lib/x86_64-linux-gnu`
(an AMD driver-stack bundle) to the linker search path; it ships
`libdrm_amdgpu` **2.4.131**. Mesa ≥ 26.2 queries
`amdgpu_sw_info_address_prt_wa_control_bit` (added in libdrm 2.4.132; an
advisory PRT-workaround value per libdrm's own header) on gfx1201 and turns
the query's failure into a hard `VK_ERROR_INITIALIZATION_FAILED` — RADV then
enumerates no device and only llvmpipe remains. Every run above therefore used
`LD_LIBRARY_PATH=/usr/lib/x86_64-linux-gnu` to force the system libdrm
2.4.134 first. Permanent fixes: update or drop the `/opt/amdgpu` bundle (or
its ld.so.conf entry), or upstream a Mesa change treating the advisory query
as non-fatal. Symptom if it bites you: `amdgpu_query_sw_info(...) failed` on
stderr and `vulkaninfo --summary` showing only llvmpipe.

**`unit/100_ibl` monotonicity — driver-dependent (M1-T10 follow-up, not M0).**
The check `var(0.5) > var(1.0)` (prefiltered-checkerboard variance must
strictly decrease with roughness) fails on RADV but passes on llvmpipe:

| | var(0.1) | var(0.5) | var(1.0) |
|---|---|---|---|
| RADV (R9700) | 5098.6 | **0.0** | 0.0 |
| llvmpipe | 8735.7 | 623.5 | 0.0 |

RADV's prefiltered IBL is already perfectly flat at roughness 0.5 (the
checkerboard contrast is fully gone), so the strict `>` inverts on equality;
lavapipe still retains 623.5 there. The M0 demo path never touches IBL, so
this does not affect the M0-T11 sign-off. Follow-up for M1-T10: relax the
assertion to `>=` (or a tolerance) and/or investigate RADV's LOD/mip
selection in the prefilter path — the 40% variance gap at roughness 0.1
suggests the two drivers pick different filter sharpness, which is worth
understanding before the IBL golden becomes a visual reference.

**On failure:** attach `golden.ppm` + the full console output. M0-T11
stays open until the failure is resolved and this checklist passes.

---

## Sign-off record — AMD RX 7800 XT host (2026-12-13)

Second sign-off run, on the machine PLAN.md tracks as the Windows host
(formerly Intel UHD 620). Reference commit: `bdaf481` (M1-T10) + the
two fixes found by this run (see notes).

| Field | Value |
|---|---|
| Date | 2026-12-13 |
| OS build | Windows build 26200.9278 (registry ProductName: "Windows 10 Pro") |
| GPU / driver version | AMD Radeon RX 7800 XT (discrete) + Radeon Graphics (iGPU) — driver 26.11.2, Vulkan 1.4.359 / 1.4.315; Vulkan SDK 1.3.296 (loader + Khronos validation layer) |
| Goose version | v2026.6 (runtime 7dae532b125a) |
| MSVC (`cl.exe`) / CMake version | cl.exe 19.52.37029 (VS 18 Community, MSVC toolset 14.52.37025, x64) / CMake 4.4.0 |
| Steps 3–5 result | PASS (after two fixes — see notes): shaders rebuilt byte-identical (slangc pin is now v2026.24, not 2026.23.1 as step 2's text says); `goose run` built with `cl.exe` x64 and ran windowed (no headless-surface line): 120 frames, swapchain 1280x720 x2 **fmt 64** (A2B10G10R10 — the preferred 10-bit format; first real GPU here to offer it), clean `bye`. Step 4 visual check: operator confirmed the dark-blue background on the windowed run (no flicker/corruption reported); `verify_golden.py golden.ppm` printed `ok` on every line — red-dominant center (255,0,0), clear (13,13,38) (the same 8-bit values the lavapipe RGBA8 path stores), coverage 50.0%/50.0%, upright 1:3, no stray pixels. |
| Step 6 result | 12/12 PASS — `core`, `vk`, `vk_no_icd` genuinely pass (physical device present); `swapchain` windowed variant ran on the real display (640x480 x2 fmt=64 mode=2 FIFO) with **0 validation errors (lifecycle delta 0)**; headless variant skipped (driver does not expose `VK_EXT_headless_surface`); `render`/`pbr_mesh`/`sky` skip gracefully (same reason); `cube` CPU half + `assets` + `gltf` + `mesh` pass; `readback` (new — the decode fix below) passes. Goose suite (`tools/run_tests.py`): 16 pass / 3 skip (`97`/`99`/`100` — SKIP no headless surface) / 0 fail. |
| Notes | Two real bugs found + fixed by this run (notes below); the checklist's step-2 slangc version text is stale (pin moved to v2026.24 in M1-T7-R) |
| Signed off by | Adrian (operator) + agent run |

### Sign-off notes (2026-12-13, AMD host)

**Bug 1 — MSVC build break on main (C2036, latent since M1-T10):**
`eng_render_make_fallback` (M1-T10's 1×1 fallback texture/cubemap
builder) did `void*` arithmetic (`bmap + f * 4`) — a GNU extension
`cl.exe` rejects, and the shims build `/W4 /WX`. Same class as the
`draw_mesh` fix in M1-T7-R step 1, but this code landed in `bdaf481`
*after* the Intel sign-off, so main's MSVC build had been broken since
M1-T10 (CI is gcc-only and never saw it). Fixed with the repo's
`(uint8_t*)` cast convention.

**Bug 2 — 10-bit swapchain readback (the real-GPU find):** AMD's driver
offers the format preference's first entry, `VK_FORMAT_A2B10G10R10_
UNORM_PACK32` (fmt 64) — lavapipe and the Intel host only ever offered
8-bit formats, so this path had never run. `vkCmdCopyImageToBuffer`
copies RAW texels, and `save_ppm`/`readback_read` interpreted the
staging as RGBA8: the (0.05,0.05,0.15) clear color packs to bytes
`33 CC 90 C9` and was saved as **(51,204,144) green** in `golden.ppm`.
The windowed display was correct (operator saw blue) — the bug was
purely in the readback path. Fix: the readback captures the swapchain
format at create (`eng_vk_swapchain_info`) and decodes per pixel
(`eng_render_decode_pixel`: RGBA8 pass-through / BGRA8 R-B swap /
A2B10G10R10 10-bit unpack round-to-nearest, A2 ×85); create refuses
formats outside the decode set with a clear error instead of yielding
garbage; the Goose-side contract is now "always RGBA8" regardless of
swapchain format (docs updated in `eng_render.h` + `render.goose`).
Pinned by the new CPU-only native test `readback`
(`test/native/test_readback.c`: decode set + goldens for all three
formats, including the exact bug pixel — runs everywhere, no device
needed; it immediately earned its keep by catching a wrong pack in its
own first draft). After the fix: `verify_golden.py` all `ok` with clear
(13,13,38), ctest 12/12, Goose suite green (3 skips = no headless
surface, as documented for this driver).

**Environment note for the next runner:** the Goose native build follows
the dev shell's toolchain — the default `Enter-VsDevShell` is **x86**,
which fails against the x64 `vulkan-1.lib` (LNK4272 + 85 unresolved
externals). Use `Enter-VsDevShell -Arch amd64` (or the x64 Native Tools
prompt). Not an engine bug; cost an iteration here.

**Local state after the fixes:** ctest 12/12 (swapchain validation delta
0 on the fmt-64 windowed path), demo runs windowed with all-`ok`
golden, `goose format`/`check` clean, Goose suite 16/16-runnable green.
CI (lavapipe, gcc) should re-run to confirm the readback decode is a
no-op on the fmt-37 path (it is by construction — pass-through — and
the `readback` test pins it).
