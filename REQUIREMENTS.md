# REQUIREMENTS — A 3D Game Engine in Goose

Status: Draft v0.2 — 2026-12-10 (adopted Slang for shader compilation)
Language: Goose (v2026.6 target) · API: Vulkan · Windowing: GLFW · Shaders: Slang

---

## 1. Vision & Goals

Build a 3D game engine where:

- The engine core is written in **Goose** and renders through **Vulkan**.
- **Goose is the extension/gameplay language**: games and tools are Goose
  programs that import the engine as a package, exactly like `goose_gfx` or
  `goose_physics` do today.
- It ships with a built-in **editor mode** (Dear ImGui) for building scenes,
  authoring materials, and testing bindings without leaving the engine.
- It covers the features needed to build a first/third-person 3D game:
  PBR rendering, lighting with shadows, skeletal animation, model loading,
  rigid-body physics (Jolt), an entity framework, a skybox, a first-person
  camera, user-rebindable actions, and spatial audio.

### Non-goals (for v1)

- Networking / multiplayer.
- VR/AR, ray tracing, Nanite-style geometry, global illumination.
- A visual scripting language — Goose *is* the script layer.
- Cross-platform mobile (Linux is the primary target; Windows/macOS are
  best-effort, see §9).

---

## 2. Technology Stack & Hard Constraints

| Component        | Choice                              | Notes |
|------------------|-------------------------------------|-------|
| Engine language  | Goose v2026.6+                      | Whole-program compiler; emits one C file per program |
| Graphics API     | Vulkan 1.2+                         | Validation layers in debug; device selection UI |
| Shaders          | Slang → SPIR-V (`slangc`)           | HLSL 2020 dialect; build-time compile; editor-only runtime lib for hot-reload (risk §18.9) |
| Windowing/input  | GLFW 3.4+                           | Window, monitor, input callbacks |
| Physics          | Jolt Physics 5.x                    | C++ only → accessed through a C shim (§6.2) |
| Editor UI        | Dear ImGui (docking branch)         | Vulkan backend + GLFW backend; C access via cimgui or a thin shim |
| Spatial audio    | Steam Audio core C API (spatialization) + miniaudio (device/decode) | HRTF, occlusion, reflections, reverb, ambisonics, and baked propagation behind an engine audio layer; device output and asset decode are engine-owned (ADR-14, M8-T2) |
| Model format     | glTF 2.0 (`.gltf` / `.glb`)         | Plus textures (`.png/.jpg/.ktx2`), materials embedded in glTF |
| Math             | Engine math module in Goose         | Vec/Mat/Quat/AABB/Ray, SIMD-friendly flat layouts |
| Build (native)   | CMake ≥ 3.27                        | Builds GLFW, Vulkan loader, Jolt shim, ImGui shim, engine static libs |
| Build (Goose)    | `goose build` / Goose packages      | Engine API consumed as a Goose package |

**Constraint C-1 (C interop):** Goose binds C symbols via `extern fn`.
All C++ libraries (Jolt, ImGui, and the editor-only Slang runtime) must
be wrapped in an `extern "C"` shim compiled by the engine's CMake build.
No C++ types may cross into Goose.

**Constraint C-2 (whole-program compilation):** Goose compiles a whole
program to one C file; there is no dynamic library loading or runtime
plugin system in v1. "Extension" therefore means: *a game is a Goose
program/package that imports the engine package and is compiled against
it*. The engine API must be designed accordingly (see §7).

**Constraint C-3 (Goose memory model):** Engine data passed across the
boundary must be flat/POD-like (no references at any depth) where Goose
threads or C callbacks are involved. The ECS and asset formats are chosen
to match this (see §5, §8).

---

## 3. Architecture Overview

```
┌────────────────────────────────────────────────────────────┐
│  Game / Tool code (Goose package importing the engine)     │
│  Editor mode (Goose + ImGui shim)                          │
├────────────────────────────────────────────────────────────┤
│  Engine API surface (Goose package: engine/)               │
│  ┌──────────┬───────────┬───────────┬──────────────────┐   │
│  │ Entity   │ Scene     │ Input/    │ Asset pipeline   │   │
│  │ framework│ streaming │ Actions   │ (glTF, textures) │   │
│  ├──────────┼───────────┼───────────┼──────────────────┤   │
│  │ Render   │ Animation │ Physics   │ Camera & sky     │   │
│  │ (Vulkan) │ (skin/    │ (Jolt C   │ (FP camera,      │   │
│  │          │  blend)   │  shim)    │  skybox, IBL)    │   │
│  └──────────┴───────────┴───────────┴──────────────────┘   │
├────────────────────────────────────────────────────────────┤
│  Native layer (C/C++, CMake): GLFW · Vulkan loader ·       │
│  Jolt shim · ImGui/cimgui shim · stb/ktx · gltf parser    │
└────────────────────────────────────────────────────────────┘
```

Module responsibilities:

- **R-ARCH-1** The engine shall be structured as a Goose package
  (`engine/`) with a stable public API, plus a `native/` C/C++ tree built
  by CMake and linked through Goose's package/sidecar mechanism.
- **R-ARCH-2** Each subsystem (renderer, physics, animation, input,
  assets, scene) shall be a separate module with a narrow API; no module
  may reach into another module's internals.
- **R-ARCH-3** The engine shall expose a frame callback API so that game
  code (Goose) drives `update(dt)` per frame while the engine owns the
  window, swapchain, and timing.

---

## 4. Platform & Window Layer

- **R-PLAT-1** Create and manage the GLFW window: size, resize, min/max
  size, fullscreen/windowed toggle, title, close request.
- **R-PLAT-2** Forward all GLFW input events (keyboard, mouse, cursor
  position, scroll, game controller hot-plug/state) into the engine input
  system (§10).
- **R-PLAT-3** Support multiple windows/swapchains in the future; v1 ships
  one game window plus the editor's viewports rendered into it.
- **R-PLAT-4** Handle Vulkan surface creation from the GLFW window,
  swapchain recreation on resize/focus loss, and vsync toggle.
- **R-PLAT-5** Engine shall start with a sane default: 1280×720, resizable,
  vsync on, debug validation layers on in debug builds.

---

## 5. Entity Framework & Scene

The engine uses a **flat-data ECS** (entity = integer id, components =
plain structs, systems = functions over sparse sets). This matches Goose's
inline, pointer-free data model and keeps everything serializable.

- **R-ENT-1** Entities shall be lightweight ids (generation-checked, so a
  stale handle is a detectable error, not UB).
- **R-ENT-2** Components shall be plain data structs registered with the
  ECS at compile time; the engine ships at minimum: `Transform` (local),
  `WorldTransform` (cached), `MeshRenderer`, `SkinnedMesh`, `Animation`,
  `Light`, `Camera`, `RigidBody`, `CharacterController`, `Script`/tag
  components for game code.
- **R-ENT-3** A scene shall support parent/child transform hierarchies
  (entity or scene-node based); world transforms shall be recomputed
  correctly on hierarchy change, dirty-flag driven.
- **R-ENT-4** Scenes shall be saveable/loadable to a text or binary scene
  format (v1: a flat, versioned binary or JSON-like format) including
  entity ids, components, hierarchy, and asset references (by path +
  stable id, not raw pointers).
- **R-ENT-5** The ECS API shall be usable from game Goose code: query,
  add/remove components, iterate systems, and attach game logic via a
  registered system callback (see §7 for the scripting model).
- **R-ENT-6** Prefabs/instantiation: a saved scene fragment shall be
  instantiable as a template with overrides.
- **R-ENT-7** Deleting an entity shall invalidate its handles safely and
  remove all its components and physics proxies.

---

## 6. Physics (Jolt)

- **R-PHY-1** Integrate Jolt Physics 5.x behind a **C shim** (`extern "C"`
  wrappers over the JoltC-style API, or a purpose-built shim if JoltC's
  coverage is insufficient). Goose code must never see C++ types.
- **R-PHY-2** Physics shall run on a **fixed timestep** (default 60 Hz)
  decoupled from render framerate, with accumulator + interpolation of
  render transforms to avoid jitter.
- **R-PHY-3** Support rigid bodies: static, kinematic, and dynamic;
  box/capsule/sphere/convex-mesh/trimesh shapes; mass and inertia from
  shape or explicit; damping; friction/restitution per material.
- **R-PHY-4** Support constraints/joints: hinged, slider, cone,
  point-to-point, and vehicle-friendly six-dof (v1 minimum: point-to-point
  and hinge).
- **R-PHY-5** Character movement shall use Jolt's character controller
  (kinematic, with slope limit, step offset, auto-step) for the
  first-person camera body (§11).
- **R-PHY-6** Ray casts and shape casts shall be exposed (for interaction,
  camera collision, editor gizmos) returning hit distance, normal, and
  entity id.
- **R-PHY-7** Physics bodies shall sync to/from the ECS: a `RigidBody`
  component maps 1:1 to a Jolt body; transforms are written back to the
  `Transform` component each physics step.
- **R-PHY-8** Broadphase settings, body filters/collision layers, and
  object-vs-object collision enable masks shall be configurable per body.
- **R-PHY-9** The physics world shall be resettable (clear all bodies) for
  editor "stop playing" and level restart.
- **R-PHY-10** Physics stepping shall be deterministic given the same
  inputs and step order (no dependence on wall-clock time inside Jolt).

---

## 7. Extension Language: Goose as the Game Scripting Layer

Because Goose is a whole-program compiler (Constraint C-2), the engine's
extension model is **compile-time composition**, not runtime plugins:

- **R-EXT-1** The engine shall be consumable as a Goose package
  (`import engine from "..."`) exposing: scene/ECS API, asset loading,
  input/actions, camera control, physics queries, rendering settings, and
  the frame callback.
- **R-EXT-2** A game shall be a Goose program that imports the engine,
  registers its systems/components, and is built with `goose build`
  against the engine package. The engine's native libs link through the
  package mechanism.
- **R-EXT-3** Game code shall attach behavior to entities via registered
  system callbacks (ECS systems) and/or per-entity component data; no
  inheritance/vtables are required (matches Goose's ADT-only polymorphism).
- **R-EXT-4** The engine shall provide a **reload workflow** for iteration:
  the editor's "Play" mode shall rebuild the game package (or a designated
  game entry point) and hot-swap the world without restarting the engine
  process, where Goose tooling allows. Document the limits honestly.
- **R-EXT-5** All engine↔game boundaries shall use flat Goose values
  (arrays, structs, slices) — no references crossing into native code or
  across `thread_fn` queues (Constraint C-3).
- **R-EXT-6** The engine API shall be documented like the Goose stdlib:
  every public function with an example, following the style of
  `docs/stdlib.md`.
- **R-EXT-7** Optional (v1.1): a small interpreted "game logic" layer is
  explicitly *not* planned; if hot-reload limits prove painful, revisit
  with a data-driven behavior tree/component-graph instead.

---

## 8. Assets & Model Loading

- **R-ASSET-1** Import **glTF 2.0** (`.gltf` + external buffers/textures,
  and binary `.glb`): meshes (positions, normals, tangents, UVs,
  morph targets if feasible), materials (PBR metallic-roughness),
  skeletons, skins, and animations.
- **R-ASSET-2** Texture loading: PNG/JPEG at minimum (via stb), sRGB
  decode for albedo, linear for data maps; mipmaps generated; optional
  KTX2/Basis precompressed textures (v1.1).
- **R-ASSET-3** GPU upload shall use staging buffers + fence synchronization;
  no per-draw `memcpy` of vertex data.
- **R-ASSET-4** An **asset registry** shall map logical paths → loaded
  assets with reference counting, so a mesh/texture/animation is loaded
  once and shared; assets shall be unloadable when unreferenced (v1:
  manual unload API + automatic on scene unload).
- **R-ASSET-5** Model import shall produce engine-native mesh buffers
  (interleaved or planar vertex formats chosen per use) and a material
  instance referencing textures; the original glTF stays the source of
  truth (re-import on change).
- **R-ASSET-6** Asset pipeline shall support **watch/re-import**: editing a
  `.glb` on disk and saving shall update the loaded asset in the editor
  without restart (poll or inotify).
- **R-ASSET-7** A **material asset** shall be authorable in the editor and
  saved as a sidecar file (e.g., `.mat`): PBR parameters, texture slots,
  tiling/offset, and shader variant selection. The `.mat` schema and the
  renderer's binding layout for a material shall be derived from the
  Slang reflection of its shader entry point (R-REN-10), so parameters
  and textures stay in sync automatically.
- **R-ASSET-8** Loading shall be async-capable in the API design (v1 may
  implement synchronous loading behind the same interface) with progress
  reporting for editor use.

---

## 9. Renderer (Vulkan)

Forward renderer with a light-list; deferred is a possible v2. HDR pipeline
end-to-end.

- **R-REN-1** Vulkan setup: instance + physical device selection (with
  fallback and a `--vulkan-device` override), logical device, queues
  (graphics/compute/transfer where available), swapchain with HDR
  (`RGBA16G16B16A16_SRGB`-class format when supported, else RGBA8 +
  tonemap to LDR), depth attachment, render passes/descriptors per
  Vulkan 1.2 (or dynamic rendering if cleaner).
- **R-REN-2** Frame graph: the engine shall own a simple render-graph
  abstraction (passes with declared inputs/outputs, automatic barrier
  inference or explicit barriers) ordering: depth prepass (optional) →
  shadow passes → opaque PBR → skybox → transparent → post → UI/editor.
- **R-REN-3** **PBR shading**: metallic-roughness workflow,
  Cook-Torrance GGX specular + Lambert/energy-conserving diffuse, albedo /
  metallic-roughness / normal (with tangent-space or octahedral
  fallback) / emissive / occlusion textures, sRGB-correct blending,
  per-material constants.
- **R-REN-4** **Image-based lighting** (v1 minimum): diffuse + specular IBL
  from a prefiltered environment (either shipped prefiltered cubemaps or a
  runtime prefilter pass); roughness-based LOD selection; optional
  BRDF LUT. This doubles as the skybox lighting source.
- **R-REN-5** **Lights**: directional (sun) with configurable color/intensity;
  point and spot lights with range/attenuation, color, intensity, and
  cast-shadow flags; lights culled per-view via a light list (tiled or
  clustered forward; v1 may use a simple per-object light list +
  forward+ style for the sun).
- **R-REN-6** **Shadows**: directional shadow map(s) — cascaded shadow maps
  preferred, minimum one 2048² map fitting the view; PCF or PCSS filtering;
  bias/slope-scale controls; point/spot shadows via cube/omni maps for a
  configurable light budget (v1: point shadows optional, spot shadows
  expected).
- **R-REN-7** **Post-processing**: HDR → tonemapping (ACES or equivalent,
  selectable), exposure adaptation (optional v1.1), FXAA or TAA (v1: FXAA
  minimum), optional vignette/color-grading hooks.
- **R-REN-8** **Skybox**: see §12.
- **R-REN-9** Debug/inspector rendering: wireframe overlay, bounds
  (AABB/sphere) draw, light/frustum gizmos, depth prepass visualization,
  statistics overlay (draw calls, triangles, ms/frame, GPU timing via
  timestamps where available).
- **R-REN-10** Shader pipeline: shaders authored in **Slang** (HLSL 2020
  dialect), compiled to SPIR-V at build time with `slangc` and bundled
  into the package; pipeline cache persisted. Material features (normals
  on/off, shadows, skinning, IBL) use Slang generics and specialization
  arguments instead of `#ifdef` permutation chains. The engine shall
  consume Slang **reflection** to derive descriptor-set layouts and
  material parameter metadata rather than hand-maintained binding
  tables.
- **R-REN-11** Memory: allocators via Vulkan memory allocation with
  device-local/host-visible selection per usage; no per-frame allocation
  churn in steady state (frame-scope arenas/pools).
- **R-REN-12** The renderer shall run identically under the editor and in
  a packaged game (editor adds gizmo/overlay passes only).

---

## 10. Input & Bindable Actions

- **R-INP-1** Raw input shall arrive from GLFW (keys, mouse buttons,
  cursor delta/position, scroll, gamepad via GLFW joystick API) and be
  normalized into engine events.
- **R-INP-2** **Actions**: game code and the editor bind *actions*
  (semantic names, e.g. `move_forward`, `jump`, `fire`, `flashlight`) to
  raw inputs. Actions report state (pressed/released/held) and per-frame
  value (axis-like, e.g. mouse look delta, analog trigger).
- **R-INP-3** **Rebinding**: users shall rebind any action at runtime from
  the editor or an in-game menu; bindings persist to a config file
  (versioned, human-readable) per profile; "reset to defaults" supported.
- **R-INP-4** **Action contexts/mapping sets**: input shall be grouped
  (e.g. `game`, `editor`, `vehicle`) so the same physical key can mean
  different things per context, with context stack semantics.
- **R-INP-5** Mouse capture modes: captured (FPS look, cursor hidden,
  relative motion) vs. free (editor UI), switched by an action.
- **R-INP-6** Gamepad support: standard mapping (Xbox-style), deadzones,
  vibration hooks (pass-through to GLFW/Jolt-agnostic), hot-plug events.
- **R-INP-7** Input shall be queryable by systems deterministically
  (same-frame consistency: one input snapshot per frame).

---

## 11. Camera & First-Person Controller

- **R-CAM-1** A `Camera` component shall define projection (perspective
  with fov/near/far, ortho option), view transform, and render flags
  (main/scene/editor-viewport tags).
- **R-CAM-2** **First-person camera**: WASD (+modifier sprint/crouch)
  movement relative to yaw, mouse-look yaw/pitch with clamped pitch,
  configurable sensitivity, invert-Y, FOV; movement driven either by a
  kinematic rigid body via the Jolt character controller (R-PHY-5) or a
  built-in fallback controller with simple AABB collision against the
  scene.
- **R-CAM-3** Camera shall support: gravity/jump toggle, fly/no-clip mode
  (editor default), and smooth follow modes (for third-person later).
- **R-CAM-4** Multiple cameras shall be renderable simultaneously
  (editor viewport + scene view + picture-in-picture), each with its own
  view/projection and render-target setup.
- **R-CAM-5** Camera shake/impulse hooks (API-level; effects authored in
  game code) — v1 API surface only.

---

## 12. Skybox & Atmosphere

- **R-SKY-1** Skybox from an equirectangular or cubemap texture (HDR
  preferred, e.g. `.hdr`/`.ktx2`), rendered as a background pass with
  depth-write off, sampled with the same IBL chain as lighting (R-REN-4)
  so reflections match the sky.
- **R-SKY-2** Sky parameters exposed: rotation, intensity/exposure,
  blur-for-reflections amount.
- **R-SKY-3** (Stretch) Procedural sky (Preetham/Hosek-style or a
  physically-based atmosphere) generating both the visible sky and the
  IBL source at runtime; day/night cycle hook (sun direction drives
  directional light + sky).
- **R-SKY-4** Fog options: exponential height fog with color tied to sky,
  applied in the PBR shader (v1 minimum: distance fog).

---

## 12A. Spatial Audio

The engine owns audio playback, source/listener lifetime, scene integration,
device output, asset decoding, and the public Goose API. Steam Audio (pinned
4.8.1, Apache-2.0) is the spatialization backend, accessed through an
`extern "C"` shim; miniaudio (public domain / MIT-0) is the engine-owned
device/decode layer (ADR-14, M8-T2). The engine must retain a backend-neutral
path for simple stereo fallback and future providers — OpenAL Soft is the
recorded fallback stack (ADR-14's re-evaluation triggers).

- **R-AUDIO-1** The engine shall provide an audio device, mixer, and
  backend-neutral `audio` Goose module. Native audio and Steam Audio handles
  remain opaque and never cross into Goose as C++ types.
- **R-AUDIO-2** Audio sources shall be ECS-compatible components with a
  position, orientation, velocity, gain, pitch, inner/outer cone, minimum/
  maximum distance, spatialization mode, and looping/ playback state.
- **R-AUDIO-3** The listener shall be driven by an active camera or explicit
  game transform, including position, orientation, velocity, and selectable
  output mode (binaural, stereo, or multichannel where supported).
- **R-AUDIO-4** The default spatializer shall support HRTF-based binaural
  localization, with a graceful stereo/pan fallback when the backend,
  device, or user configuration cannot provide HRTF.
- **R-AUDIO-5** Static and dynamic scene geometry shall be usable for
  propagation queries. Audio materials shall expose absorption/transmission
  parameters that control occlusion and frequency-dependent transmission.
- **R-AUDIO-6** The engine shall support direct sound plus configurable
  early reflections and late reverberation, with controls for quality,
  maximum paths, reverb mix, and update rate.
- **R-AUDIO-7** Static scene propagation shall support an offline bake
  workflow that produces versioned, relocatable data; runtime may combine
  baked results with dynamic occlusion and moving sources/listeners. v0.2
  scope: bake orchestration is engine-built against the Steam Audio C API
  (probe batches / `iplPathBaker*`), with no dependence on the Unity/Unreal
  plugin tools (ADR-14).
- **R-AUDIO-8** The audio API shall support first- and higher-order
  ambisonic assets and routing, including rotation with the listener and
  HRTF decoding to the final output where supported.
- **R-AUDIO-9** Audio assets shall support at least one short-clip format
  and one streamable music/long-form format, with decode, preload, unload,
  looping, progress/error reporting, and bounded memory behavior.
- **R-AUDIO-10** The mixer shall provide master, bus, and per-source gain
  control, pause/mute/solo, effect-send routing, user volume categories,
  and configuration persistence through the engine config system.
- **R-AUDIO-11** Audio events shall integrate with the engine event bus and
  animation markers so gameplay can trigger one-shots without retaining
  native references or relying on callback execution on the audio thread.
- **R-AUDIO-12** The editor shall expose source/listener placement, audio
  material properties, bus levels, propagation debug visualization, bake
  settings/status, and a preview path without requiring a game rebuild.
- **R-AUDIO-13** Audio processing shall run off the main thread where the
  backend permits, use bounded queues and flat snapshots at thread
  boundaries, and degrade to direct/stereo output with an explicit error
  when device, backend, bake, or resource initialization fails.
- **R-AUDIO-14** The spatial audio implementation shall document Steam Audio
  version, license, platform support, backend limitations, and data
  compatibility; engine code must not depend on Steam Audio editor plugins
  or proprietary middleware integrations. The documented record for the
  pinned backend — version, license, platform matrix, known correctness
  caveats with workarounds, and the upstream-health re-evaluation
  triggers — lives in ADR-14.
- **R-AUDIO-15** Audio shall sit outside the determinism contract (R-NF-4,
  ADR-13): no audio state feeds the golden-hash path, and propagation
  queries read by gameplay (occlusion coefficients, path state) shall be
  deterministic for the same binary + scene + query order, so gameplay
  logic branching on them is reproducible.
- **R-AUDIO-16** Performance budget: spatialization + mixing shall fit
  ≤ 2 ms CPU per frame for 32 active sources on a 2020-class x86-64
  desktop at 48 kHz; the audio thread shall use bounded queues and flat
  snapshots (R-AUDIO-13) with an explicit overrun policy (drop or
  tail-cut, never block the render thread); the engine shall be testable
  headless via a null playback device.

---

## 12B. Walkable Sponza Demo (v0.2 showcase)

A walkable first-person PBR showcase (`examples/07_sponza`) built on
Intel's 2022 Sponza — the v0.2 integration testbed for the renderer,
camera, physics, and spatial-audio stacks (pairs with §12A; recorded by
M8-T3, implemented by M9-T9). Asset provenance and licensing were
verified against primary sources on 2026-12-29 and are part of this
record: "Sponza" is three different models with different licensing
situations, and only Intel's 2022 variant has a clear license from its
owner.

- **R-DEMO-1** The demo shall ship only assets whose redistributable
  license is verified and recorded in the provenance table below.
  Every distributed copy (repo, release archives, fetched subset)
  shall carry the attribution (Frank Meinl / Intel, "Sponza Base
  Scene", 2022), the CC BY 4.0 license text, and a note of
  modifications (subset reduction, texture rescale) per CC BY 4.0 §3.
  The provenance table and rejected-variant record shall be maintained
  in this section. Demo assets are licensed for engine demo/educational
  use only; the engine's license does not extend them to downstream
  commercial games.
- **R-DEMO-2** Sourcing shall be a build-time fetch, not a repo commit:
  a reduced subset (base geometry only — no candles/ivy/trees/curtains
  add-ons in v0.2; textures rescaled ≤ 2048², PNG/JPEG per R-ASSET-2,
  no KTX2/AVIF before v1.1) shall be authored once by a recorded script
  from Intel's package, sha256-pinned, and re-hosted as a release asset
  of this repository; CI fetches it with caching. The fetch is on-demand
  (separate preset/target), so the fresh-clone budget (R-NF-6) is
  unaffected and the 3.71 GB Intel package is never committed nor
  CI-fetched.
- **R-DEMO-3** Scale and units: 1 glTF unit = 1 meter, Y-up (glTF
  convention); the demo docs shall record the measured scene bounding
  box checked against the real Sponza Palace atrium (Dubrovnik);
  collision geometry shall match the visual scale 1:1.
- **R-DEMO-4** The scene shall demonstrate the full lighting stack: IBL
  / environment lighting, directional sun with shadows, tonemapping,
  and distance fog (R-REN-3..9, §12), with a recorded light rig and at
  least two quality tiers (texture resolution / geometry reduction) so
  low-spec and headless-CI configurations stay runnable.
- **R-DEMO-5** Walkability: a first-person walking route using the
  R-CAM-2 controller with Jolt character-controller collision (R-PHY-5)
  against static compound colliders built from the base meshes, spawn
  points, and a recorded checkpoint route for probes (R-DEMO-7);
  editor fly/no-clip (R-CAM-3) for authoring.
- **R-DEMO-6** Performance target: R-NF-1 methodology (60 FPS at 1080p,
  RTX 3060-class) with a demo-specific recorded budget — triangle count
  (Intel's base is 3.75M, above R-NF-1's 2M reference-scene budget; the
  demo is not the reference scene, so the budget is recorded at import
  with a reduction option), GPU memory within R-NF-2's 2 GB with margin,
  and measured texture memory. Headless CI runs the reduced tier.
- **R-DEMO-7** Determinism and goldens per R-NF-4 and ADR-13's lesson:
  the demo's physics/hash paths shall not depend on demo assets or
  GPU-varying render output; fixed-route checkpoint probes (position,
  collision state, deterministic sim state) shall be CI-verifiable;
  pixel goldens only where the CI driver is pinned (the existing
  golden.ppm pattern); structural probes (shadow presence, fog
  behavior, occlusion transitions) for GPU-varying output.
- **R-DEMO-8** The demo scene shall round-trip through the R-ENT-4 scene
  format and the editor (open, edit, re-save) with all fields preserved
  (the M8-T4 contract); audio sources placed in the demo survive the
  round trip.
- **R-DEMO-9** The demo shall serve as the §12A integration testbed: at
  least one ambient bed, localized architectural one-shots, reverberation
  zones, occlusion transitions behind walls/columns, and listener motion
  tied to the camera (M9-T9); the audio CI (null device, R-AUDIO-16)
  exercises these paths headless.

### Asset provenance & licensing (verified 2026-12-29)

| Variant | Lineage | License status (verified) | Disposition |
|---|---|---|---|
| 2002 original (Marko Dabrovic) | OBJ/3ds, non-PBR | Never licensed; McGuire's archive labels it CC BY-NC "as its own reading" | Rejected — no clear license, no PBR |
| 2010 rebuild (Frank Meinl / Crytek) | OBJ/3ds + PNG, non-PBR | 2010 release text: "donated to the public for radiosity … for use with various commercial 3D applications and renderers"; Crytek's current listing puts it under the CRYENGINE Limited License Agreement; third-party labels conflict (RadeonRays SDK: "CC BY 3.0 © 2010 Frank Meinl, Crytek") | Rejected — unclear current terms, not PBR |
| 2016 Crytek marketplace "Sponza Sample Scene" + Pestana PBR textures → the Khronos glTF-Sample-Assets copy | glTF + JPG/KTX, PBR | Labeled CRYENGINE Limited License Agreement; redistribution contested — Khronos issue #172 (open since 2025-03): EULA §2.1.4 grants publishing "Games in object code form only", not redistributing the asset data itself; derivatives (Arntzen's PNG-texture glTF, the ludicon/sponza-gltf cleanup) inherit the same lineage, and the ludicon copy ships no license file | Rejected for bundling — contested redistribution; our repo/dist would re-distribute asset data |
| **2022 Intel Sponza (commissioned from Frank Meinl)** | **glTF (plus USD/FBX/MAX sources), PBR, 4k textures** | Intel Samples Library: "Downloads are available under the Creative Commons Attribution license"; the package ships the full CC BY 4.0 text plus an extra line "For personal use and educational use. Limited commercial use for marketing and print purposes." (reading of `credits_license.txt`, pmndrs 2026-12); base = 3.75M tris, full package 3.71 GB, direct download | **Selected** — the only variant with a clear owner license, and it ships glTF from the licensor |

Selected-variant caveats (recorded, with teeth):

1. The extra line is an unconfirmed reading (pmndrs' open question #1 —
   Intel has not confirmed; they proceed with credit meanwhile). The
   engine's use — a personal/educational demo inside a source-available
   engine — sits inside "personal use and educational use"; bundling the
   demo asset into a downstream commercial game is **not** licensed
   (R-DEMO-1 records this).
2. Intel's download URLs (cdrdv2.intel.com) can rot; the reduced subset
   is re-hosted as a release asset of this repository and fetched with a
   sha256 pin (R-DEMO-2), provenance traced back to Intel's package.
3. Measured asset faults to handle during subset authoring: on the 29
   nodes carrying rotation, stored tangents already have the rotation
   applied (double-transform → wrongly lit normal maps there; fix or
   record); all 24 punctual lights in the file have intensity 0
   (positions/colors kept, brightness authored engine-side — the engine
   ignores glTF light extensions regardless).

---

## 13. Animation

- **R-ANIM-1** Import glTF skeletal animation: joints, inverse bind
  matrices, keyframe tracks (translation/rotation/scale, quaternion
  slerp), and morph target animation tracks.
- **R-ANIM-2** **GPU skinning**: skinning computed in the vertex shader
  from a bone palette uniform/storage buffer; support ≥ 64 bones per
  mesh (palette sized per draw or per material group).
- **R-ANIM-3** Animation playback: play/pause/stop, speed, loop modes,
  start/end times, additive playback (v1.1), and event/notification
  callbacks at keyframe boundaries or named markers (for footsteps,
  attacks) surfaced to game code.
- **R-ANIM-4** **Blending**: crossfade between any two clips over a
  configurable duration; layered upper/lower body masks (v1.1);
  animation-driven bone offsets applied on top of the skeleton.
- **R-ANIM-5** **State machine**: clips organized into states with
  transitions (conditions on normalized speed/time/event, blend in/out,
  immediate vs. blended); editable in the editor; runnable from game
  code.
- **R-ANIM-6** Skeleton sharing: multiple meshes may share one skeleton;
  instances of the same animated mesh shall not duplicate GPU buffers.
- **R-ANIM-7** CPU evaluation option for physics-driven or editor-preview
  use (e.g., evaluating a pose without GPU) — API-level, v1 may limit to
  editor preview.
- **R-ANIM-8** IK: v1 out of scope; the API (bone target constraints) may
  be stubbed for v1.1 (two-bone IK for feet/arms is the expected first
  step).

---

## 14. Editor (ImGui)

The editor is a **mode of the engine**, built on Dear ImGui (docking
branch) with its Vulkan + GLFW backends, accessed through a C shim
(cimgui or equivalent). It shares the runtime renderer (R-REN-12).

- **R-EDIT-1** **Multi-viewport layout**: docking windows with a 3D scene
  viewport (the game camera or a free camera), hierarchy panel, inspector
  panel, content browser, stats/profiler overlay, and console/log panel;
  layout saved/restored per user.
- **R-EDIT-2** **Scene viewport**: render the scene with the active camera
  or a free-fly editor camera; overlay gizmos: transform gizmo
  (translate/rotate/scale with snap), selection outline, light/frustum
  and collider shapes, grid with configurable size/spacing; orbit/pan/zoom
  navigation; pick entity by click (ray cast against bounds/meshes).
- **R-EDIT-3** **Hierarchy panel**: tree view of the scene (entities with
  names, parent/child), create/delete/rename entities, drag to reparent,
  search/filter, visibility and lock toggles.
- **R-EDIT-4** **Inspector panel**: edit any component of the selected
  entity with typed widgets (numbers with drag+clamp, vectors, colors,
  asset pickers for meshes/textures/animations/materials, enums,
  checkboxes); changes apply live to the running scene; multi-select
  shows shared components.
- **R-EDIT-5** **Asset browser**: browse the project's asset directory,
  preview meshes (turntable render) and textures, drag assets into the
  scene/inspector, re-import on change (R-ASSET-6), show dependencies
  (which scenes/materials use an asset).
- **R-EDIT-6** **Play modes**: Play (run game logic + physics in the
  current scene), Pause, Stop (restore pre-play state); play-mode edits
  are discarded or committed per user choice.
- **R-EDIT-7** **Material editor**: edit PBR material parameters and
  texture assignments with live preview on a sphere/plane; save to
  `.mat` (R-ASSET-7). Parameter UI is generated from Slang reflection
  (R-REN-10). Shader source edits shall recompile live in the editor via
  the editor-only Slang runtime (C shim); fallback: restart the editor
  (risk §18.9).
- **R-EDIT-8** **Animation preview**: select an animated mesh, preview
  clips in a viewport with scrubbing, speed, and loop controls; edit
  state-machine graphs (v1.1 may ship a simplified linear list first).
- **R-EDIT-9** **Physics debug draw**: render Jolt body shapes, contacts,
  and constraints in the viewport (toggle).
- **R-EDIT-10** **Profiler/stats**: CPU frame time breakdown per engine
  system, GPU timestamp query results, draw call/triangle counts, memory
  estimates; history graph over time.
- **R-EDIT-11** **Console/log**: engine and game log messages with levels,
  filter, source location (file:line from Goose where available), and
  assertion/crash capture with stack if the platform allows.
- **R-EDIT-12** **Keybindings panel**: rebind actions (R-INP-3) with
  capture-next-input UX and conflict detection.
- **R-EDIT-13** Editor state (open scenes, selection, camera, layout,
  bindings) persists across sessions in a user config directory.
- **R-EDIT-14** The editor shall be compilable *out* of a shipping game
  build (feature flag), leaving only the runtime.

### M10 editor workflow acceptance

M10 completes the scene-authoring and play workflow using the existing
editor and runtime; it does not replace the other requirements in this
section. The runnable acceptance target is `examples/05_game`, with the
editor integration usable by another game importing the engine. Existing
editor capabilities and shipping-game exclusion must not regress.

- **Scene files:** The editor shall provide New, Open, Save and Save As
  for the active scene, show its path and unsaved state, and prompt to
  save, discard or cancel before replacing a dirty scene or closing the
  editor. Cancelling or a failed save shall leave the current scene and
  dirty state intact; a failed open shall not replace the current scene.
  Saving successfully before a failed open may clear the dirty state.
  Errors shall be visible, and a failed save shall not leave a partial
  destination or destroy an existing file. The versioned scene format
  shall round-trip supported components, names, hierarchy, editor
  visibility/lock state and path-based asset references across a restart.
  Missing or invalid assets shall be reported without silently deleting
  their references.
- **Model library and placement:** Browse and search the project's model
  assets, import supported glTF/GLB models and place them in the viewport
  by drag/drop or an explicit placement action. Placement shall create
  selectable scene entities with transform and model references, render
  the model with its applicable materials, and allow multiple independent
  instances. Placement at a viewport point shall use a documented hit or
  fallback position; failed imports shall not leave partial entities.
  Saved instances shall resolve and render after reopening the scene.
- **ECS hierarchy and inspector:** Create, select, rename, delete and
  reparent entities, including unparenting; reject cycles and stale
  handles, and preserve world transforms when reparenting. Support
  visibility and lock controls, transform editing, and adding, editing and
  removing the engine components supported by scene serialization. The UI
  shall clearly identify unsupported game-defined components rather than
  imply they were saved. Changes must be reflected in the viewport and
  mark the scene dirty; deletion must also clean selection and runtime
  proxies. Existing inspection and gizmo behavior remains available.
- **Window play:** Play shall start the game's actual logic and physics
  against the authored scene in the same window, hiding the editor UI and
  overlays and routing input to the game. A documented, configurable
  stop-play action (Escape by default) shall end play without closing the
  application, restore the pre-play scene and dirty state, reset runtime
  physics/game state, and reopen the editor with usable input and camera.
  This action discards play changes; existing in-editor play/pause/stop
  and its discard/commit choice remain supported where exposed. A failed
  transition or restore shall report an error rather than claim success.
  Play uses the compiled game entry point; runtime recompilation is not
  required by M10.

The exit demonstration shall create and edit a hierarchy, place at least
two model instances, save and reopen the scene in a fresh process, play
it in the window, and return via the stop-play action with the authored
scene unchanged. Automated round-trip, error and transition tests shall
accompany the demo; an interactive checklist shall cover visible rendering,
placement and input routing.

---

## 15. Game Loop & Engine Services

- **R-LOOP-1** Fixed-timestep engine loop: physics at fixed 60 Hz
  (configurable), rendering at display rate with interpolation; game
  logic callback once per rendered frame with `dt`, plus a fixed-step
  callback for deterministic gameplay if desired.
- **R-LOOP-2** Time services: game time (scaled by time-scale slider /
  slow-motion hook), unscaled time, frame counter; pause stops game time
  but keeps editor/render time running.
- **R-LOOP-3** A **signal/event bus** (typed, flat events) for decoupled
  communication: entity spawned/destroyed, animation event, physics
  contact, input action fired, asset loaded/failed.
- **R-LOOP-4** Logging with levels, categories, and file sink; crash-safe
  flush.
- **R-LOOP-5** Configuration system: typed key/value config with layered
  sources (defaults → file → command line), used for bindings, graphics
  settings, and physics settings; hot-reload of config where safe.
- **R-LOOP-6** Command-line parsing for the engine/game binary
  (`--window-size`, `--vsync`, `--vulkan-device`, `--scene`, `--exec`
  script hooks for headless/CI runs where feasible).

---

## 16. Non-Functional Requirements

- **R-NF-1 Performance**: 60 FPS at 1080p on a mid-range discrete GPU
  (~RTX 3060-class) for a reference scene: ≤ 200 skinned characters,
  ≤ 2M triangles, 8 shadow-casting lights, full PBR + IBL + shadows.
- **R-NF-2 Memory**: reference scene fits in ≤ 2 GB GPU memory; engine
  steady-state allocations avoid per-frame churn (R-REN-11).
- **R-NF-3 Safety**: memory safety per Goose (no `unsafe` in engine code);
  native shim code shall build with `-Wall -Werror` in CI and pass
  ASan/UBSan jobs; Vulkan validation layers clean in debug.
- **R-NF-4 Determinism**: same inputs + same fixed steps → same physics
  state (R-PHY-10); render output may vary with GPU.
- **R-NF-5 Portability**: Linux (primary, glibc ≥ 2.35 / Vulkan 1.2
  driver), Windows 10+ (best effort), macOS (best effort, Metal via
  MoltenVK acceptable). CI on Linux at minimum.
- **R-NF-6 Build**: one `cmake --preset` + `goose build` workflow; fresh
  clone builds in ≤ 10 minutes on a 4-core machine; no manual dependency
  hunting (deps vendored or fetched by CMake/Goose packages).
- **R-NF-7 Documentation**: every public API documented with examples
  (Goose stdlib style); an architecture doc per subsystem; a tutorial
  "build your first game" guide.
- **R-NF-8 Testing**: unit tests for ECS, math, scene serialization,
  asset registry, action system; integration test that boots the engine
  headless-ish (offscreen or dummy surface) and renders a frame; smoke
  test loading the reference scene and stepping physics 600 steps.

---

## 17. Milestones

| # | Milestone | Deliverable | Key requirements |
|---|-----------|-------------|------------------|
| M0 | Skeleton | GLFW window + Vulkan swapchain + triangle + frame loop | R-PLAT-1..5, R-REN-1, R-LOOP-1 |
| M1 | Look at something | glTF loader, Slang shader build step, PBR material, first-person camera, skybox, IBL | R-ASSET-1..5, R-REN-3/4/8/10, R-CAM-1/2 |
| M2 | Light it | Directional + point/spot lights, shadow maps, tonemap/FXAA | R-REN-5/6/7 |
| M3 | Bring it to life | Skeletal animation, GPU skinning, blending, state machine | R-ANIM-1..6 |
| M4 | Make it solid | Jolt C shim, rigid bodies, character controller, sync | R-PHY-1..9 |
| M5 | Make it a game | ECS polish, scenes save/load, actions + rebinding, event bus | R-ENT-1..7, R-INP-1..7, R-LOOP-2..6 |
| M6 | Make it editable | ImGui editor: viewports, hierarchy, inspector, gizmos, play modes | R-EDIT-1..6, R-EDIT-9..13 |
| M7 | Make it yours | Engine-as-package API freeze, sample game, docs, CI | R-EXT-1..6, R-NF-* |
| M8 | Close the requirements gaps & verify v1 | Explicit implementation/proof for previously implicit requirements; v1.1 and stretch scope recorded | R-ARCH-1,2,3; R-ENT-5,6,7; R-EXT-2,3,5,7; R-ASSET-5,8; R-REN-2,8,11,12; R-INP-2,6,7; R-CAM-3,5; R-SKY-2,3,4; R-ANIM-8; R-EDIT-13; R-LOOP-5,6; R-PHY-9,10; R-PLAT-3; R-NF-2,4 |
| M9 | Hear the world | Engine audio device/mixer, 3D sources/listener, Steam Audio propagation, baking, editor tools, and the walkable Sponza spatial-audio demo | R-AUDIO-1..16; R-DEMO-1..9 |
| M10 | Complete the editor workflow | Scene file operations, model placement, ECS authoring and window play/return | R-ENT-3/4/7, R-ASSET-1/4/5, R-EDIT-2..6 |

Each milestone ends with a runnable demo scene and its tests green.

### v1 status (M8-T6, 2026-12-29)

v1 closes at M8. The per-requirement disposition — task, verification,
status, and the carried/deferred/descoped ledger with owners — lives in
[docs/traceability.md](docs/traceability.md), the requirements-to-proof
matrix; the M8-T6 gate (tools/check_traceability.py, a CI step) fails
the build on an uncovered R-ID, a missing proof link, or a stale
generated census. Snapshot at the M8-T6 commit: 96 met, 5 met\* (scoped
sub-items carried with owners), 2 deferred to v1.1 (§18 items 15–16),
1 descoped (§18 item 14) — the 104 v0.1-scope ids; the 25 M9-scope ids
(R-AUDIO-1..16, R-DEMO-1..9) ride as planned rows with PLAN task
pointers. The R-NF-2 GPU budget is gated by tools/verify_gpu_budget.py
(the reference-scene bench run); the R-NF-4 fixed-input capture is the standing demo-04 CI hash gate
(examples/04_physics/golden_hash.txt).

---

## 18. Risks & Open Questions

1. **JoltC coverage is "work in progress"** (Jolt 5.6.0 snapshot). If its
   API surface is insufficient (constraints, character controller,
   filters), we write our own `extern "C"` shim over Jolt directly.
   Decision point: spike in M4 week 1. *Mitigation:* physics behind a
   thin engine-side interface so the shim can change.
2. **Goose whole-program compilation vs. "extension language"
   expectations.** No runtime loading of game code; iteration = rebuild.
   R-EXT-4's hot-swap workflow needs a spike early (M5); if Goose
   tooling can't support it, fall back to fast full rebuilds + editor
   restart, and document.
3. **ImGui in Goose**: cimgui exists but is a large generated surface; a
   hand-rolled shim covering only the widgets the editor needs may be
   leaner and safer. Decide in M6 by prototyping both.
4. **Goose threading model**: `thread_fn` workers are separate programs
   with queue communication — a Bevy-style parallel job system inside the
   engine is not directly expressible. Renderer stays single-threaded
   command recording in v1; revisit if profiling demands it (native-side
   threads behind the shim are allowed but add complexity).
5. **Recursion limits**: recursive systems (scene hierarchy walks,
   glTF node trees) must be written iteratively or with pools per Goose
   rules; asset parsers should be designed for this up front.
6. **Variable-size arrays can't be indexed** in Goose — ECS component
   storage and asset buffers must use fixed-size elements or keep
   reference-index arrays (R-ENT-2, §5 design note).
7. **glTF parsing**: no Goose glTF library exists yet; plan a C shim
   (cgltf or tinygltf) or port a minimal parser to Goose in M1.
8. **KTX2/mip/streaming** are deferred; v1 loads whole assets into VRAM.
9. **Slang editor runtime**: build-time `slangc` compilation is
   low-risk, but live shader hot-reload requires linking the (heavy,
   C++) Slang runtime library behind a C shim, editor builds only. If
   the shim proves painful, fall back to build-time-only shaders with
   editor restart on shader changes. Decision point: spike in M6
   alongside the ImGui shim.
10. **Spatial audio backend and licensing**: Steam Audio provides a C API
    and the required HRTF/propagation features, but device output, asset
    decoding, threading, and editor workflows remain engine
    responsibilities. M9-T1 must pin the supported Steam Audio version,
    verify the Apache-2.0 core distribution and platform binaries, and
    define the fallback behavior if the backend is unavailable.
11. **Sponza asset licensing**: Intel's 2022 Sponza package ships the CC
    BY 4.0 text plus an extra line ("For personal use and educational
    use. Limited commercial use for marketing and print purposes.")
    whose reading is unconfirmed — Intel has not responded; pmndrs
    proceeds with credit meanwhile. The engine demo's use is
    personal/educational and defensible; downstream commercial bundling
    is not licensed (R-DEMO-1). Every Crytek-lineage variant is rejected
    for contested redistribution (Khronos issue #172, open). If Intel's
    download URL rots, the sha256-pinned subset re-hosted as a release
    asset of this repository (R-DEMO-2) is unaffected. Full record: §12B.
12. **Editor session-state persistence scope (R-EDIT-13, recorded
    M8-T4)**: the requirement lists open scenes, selection, camera,
    layout and bindings. v1 persists what the editor shell itself owns —
    the panel layout (`editor.ini`) and the key bindings (the bindings
    file) — in the per-user config directory. Open scenes, selection and
    the viewport camera are app-owned runtime state (the game app owns
    the scene world and the camera; selection is session-scoped entity
    handles), so they are not persisted — an intentional v1 limitation,
    not a gap. A future session-restore feature belongs to the app
    consuming the editor shell, not to the shell.
13. **Sky reflection-blur consumption (R-SKY-2, recorded M8-T5)**:
    `sky::Environment` exposes the parameter (rotation, intensity and
    blur — the requirement's three controls). The per-surface blur
    mechanism ships via the IBL chain: material roughness selects a mip
    on the prefiltered environment cube (R-REN-5). The global
    environment-level blur would consume as a render-side IBL mip-bias
    uniform; exposing the parameter is the M8-T5 deliverable, the bias
    consumption is the v1.1 follow-up (owner: render).
14. **Interpreted logic layer (R-EXT-7, recorded M8-T5)**: explicitly
    not planned — Goose whole-program compilation (ADR-01) rules out
    runtime game-code loading; the v1 extension model is the C-shim +
    Goose module boundary, not a scripting layer. Recorded as a
    standing non-goal, not a deferral with a v1.1 date (owner: engine;
    no follow-up task unless the language story changes).
15. **Procedural sky (R-SKY-3, recorded M8-T5)**: stretch scope,
    deferred to v1.1 (owner: render). The extension point is the
    environment path itself — `sky::set_environment` is the single
    consumer of sky parameters (the skybox pass draws it, the IBL
    chain samples it), so a runtime-generated sky (Preetham/Hosek-style
    or physically-based atmosphere) only needs to produce an
    `Environment` (texture + rotation + intensity) and optionally drive
    the directional light's sun direction. The day/night-cycle hook is
    the same seam. No v1 code claims this.
16. **IK (R-ANIM-8, recorded M8-T5)**: v1 out of scope; deferred to
    v1.1 (owner: engine). The requirement allows a stub — the
    documented stub is anim.goose's header note + this entry: the
    extension point is the existing pose/bone API (`pose_at` output,
    `skeleton_palette` joint matrices), applied after clip evaluation
    and before skinning. Two-bone IK for feet/arms is the expected
    first step; no constraint solver or dedicated API ships in v1.

---

## 19. References (researched 2026-12-10; Sponza licensing 2026-12-29)

- Goose language: <https://aardappel.github.io/goose/> — tutorial (C
  interop via `extern fn`, packages, threads, limitations), README
  (build-from-source, prebuilt releases v2026.6), packages docs.
- Jolt Physics: <https://github.com/jrouwe/JoltPhysics> — C++ only;
  Godot Jolt / Horizon-style usage patterns.
- JoltC (C wrapper for Jolt 5.6.0):
  <https://github.com/SecondHalfGames/JoltC> — Apache-2.0/MIT, WIP
  coverage, opaque-handle design, RefTarget AddRef/Release discipline.
- Dear ImGui: <https://github.com/ocornut/imgui> — Vulkan + GLFW
  backends, docking branch; bindings wiki for non-C++ languages.
- Steam Audio: <https://github.com/ValveSoftware/steam-audio> and
  <https://valvesoftware.github.io/steam-audio/> — C API, HRTF,
  occlusion/reflection/reverb, ambisonics, runtime and baked propagation;
  Steam Audio 4.8.1 documentation and Apache-2.0 core distribution.
- Slang shading language: <https://shader-slang.org/> ·
  <https://github.com/shader-slang/slang> — NVIDIA-developed, HLSL 2020
  dialect, first-class SPIR-V/Vulkan target, reflection API, ships with
  the Vulkan SDK; see the Vulkan guide page
  <https://docs.vulkan.org/guide/latest/slang.html>.
- Engine architecture survey: Godot 4 asset pipeline docs, Bevy ECS +
  render graph, Nau Engine internals (ECS, render graph, scripting,
  animation, physics module breakdown), kateusz/GameEngine scene
  render pipeline (pass ordering: lights → directional shadow → opaque →
  post).
- Sponza asset licensing (M8-T3, researched 2026-12-29): Intel GPU
  Research Samples Library
  <https://www.intel.com/content/www/us/en/developer/topic-technology/graphics-research/samples.html>
  — "Downloads are available under the Creative Commons Attribution
  license"; Sponza Base Scene ships 3ds Max/USD/GLTF/FBX (3.71 GB).
  pmndrs/rendering issue #1
  <https://github.com/pmndrs/rendering/issues/1> — the three-variant
  license table; reading of Intel's `credits_license.txt` (CC BY 4.0 +
  the personal/educational extra line); measured package contents and
  the tangent/lights faults. KhronosGroup/glTF-Sample-Assets issue #172
  <https://github.com/KhronosGroup/glTF-Sample-Assets/issues/172> —
  the CRYENGINE EULA dispute over the Khronos Sponza copy (open since
  2025-03; EULA §2.1.4 "Games in object code form only"). Castaño, "An
  Updated Sponza glTF"
  <https://www.ludicon.com/castano/blog/2026/02/an-updated-sponza-gltf/>
  — ludicon/sponza-gltf = Khronos geometry + Arntzen PNG textures (no
  license file shipped); texture-size table (PNG 103 MB / AVIF-hi
  17.6 MB on disk).
