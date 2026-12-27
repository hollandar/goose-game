# Goose engine v0.1.0 — release notes

**Date:** 2026-12-27 · **License:** MITNC-1.1 (MIT + No Capture) ·
**Source of truth for the version:** `src/include/eng_core.h`
(`ENGINE_VERSION_*`), reported by `engine::version()`.

The first release of a 3D game engine written in
[Goose](https://aardappel.github.io/goose/): Vulkan rendering, Jolt
physics, an ECS scene, animation, an ImGui editor, and a tutorial —
with the game logic itself in Goose. One hundred and four requirements
were tracked to closure; the full matrix (R-ID → task → verification →
status) is [`docs/traceability.md`](traceability.md).

## What's in the box

- **Renderer (Vulkan):** PBR/GGX materials with IBL, directional
  shadows + CSM, spot shadows (atlas, budgeted), post/tonemap,
  swapchain lifecycle with resize/focus-loss recreation, headless
  operation for CI.
- **Physics (Jolt v5.7.0):** rigid bodies, constraints, ray/shape
  casts, a CharacterVirtual controller with a first-person camera
  binding, debug draws, and a 600-step determinism gauntlet.
- **Scene/ECS:** generation-checked entities, plain-struct components
  (generic caller-owned stores), transform hierarchies with
  dirty-flag cascades, versioned scene save/load, prefab
  instantiation.
- **Animation:** skinning, playback, blending, state machines, anim
  events, pose memory.
- **Input:** bindable actions with context, rebinding + persistence,
  mouse capture.
- **Camera:** first-person fly/no-clip controller; gravity/jump via
  the physics binding; editor orbit camera.
- **Sky:** skybox + IBL from fixtures, sun-direction-driven lighting.
- **Editor (ImGui, docking v1.93.1):** hierarchy, inspector, material
  editor, asset browser, profiler, console, keybinds, animation
  preview, physics debug view; compiles *out* of shipping games
  (mechanism verified by symbol audit).
- **Packaging:** the engine imports by path or by git tag
  (`github.com/hollandar/goose-game@v0.1`); SPIR-V is committed so a
  git import compiles as-is. `tools/release.py` produces the archives.
- **Tutorial:** "build your first game" — five steps, each a companion
  branch that CI builds (`tutorial/step-1`…`step-5`).
- **Docs:** 794 documented public functions with compiling examples
  (CI-gated), a generated API index, per-subsystem architecture pages.

## Installing

```bash
# path form (clone + import by relative path)
git clone https://github.com/hollandar/goose-game && cd goose-game

# or git form, from your own game directory:
#   import engine from "github.com/hollandar/goose-game@v0.1";
```

See the README's "Using the engine from your own game" and
TUTORIAL.md. Byte-reproducible builds pin the commit the tag points
at (Goose's package model: tags may move).

## Platform support

| Platform | Status |
|---|---|
| Linux (glibc ≥ 2.35, Vulkan 1.2) | **Primary** — full CI (build, ctest 21/21, Goose suite 76/76, golden verifies, ASan/UBSan job) |
| Windows 10+ (MSVC) | Best effort — CI job green (blocking); manual sign-off recorded |
| macOS (Metal via MoltenVK) | Best effort — manual sign-off recorded (Apple M5, MoltenVK 1.4.2) |

## Known limitations in v0.1

Carried or descoped deliberately — owners and triggers in
[`docs/traceability.md`](traceability.md)'s ledger:

- No gamepad support yet (keyboard/mouse/actions complete).
- No camera shake/impulse API surface.
- Shader-source edits recompile via the build-time path + editor
  restart (the requirement's fallback branch); live shader recompile
  is scoped for v1.1.
- No procedural sky / runtime IBL generation (sky is fixture-sourced).
- No IK (two-bone IK is the expected v1.1 first step).
- Cross-host golden-image identity is runner-dependent (libm IFUNC
  variance); same-binary determinism holds. A redesign is on the
  backlog.
- Non-goals per REQUIREMENTS §1: networking, audio, VR/AR, ray
  tracing, global illumination, mobile.

## Verification

ctest 21/21 · Goose suite 76/76 · golden verifies for demos 00–05 ·
fresh-clone build (README walkthrough + git-import gate) · doc_lint
794/794 with `--compile` · `goose check` clean on every example ·
ASan/UBSan window-test job · perf gate measured (p95 4.227 ms vs the
16.667 ms budget; 65.0 MiB peak device memory).
