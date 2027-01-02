# Architecture index

One page per subsystem (the [DESIGN.md §3](../../DESIGN.md) module map's
nine namespaces, plus the M9 `audio` subsystem — designed through
ADR-14/15; DESIGN.md carries no dedicated section for it). Each page
states the subsystem's responsibility, links the authoritative design
(the DESIGN section or the ADRs — the source of truth; these pages
reuse it, they don't restate it), and links the rendered API page.

The cross-cutting record — the public package surface, the subsystem
import graph, what crosses the boundary and how it is enforced, and the
canonical game build — lives on the
[`boundaries`](boundaries.md) page.

| Subsystem | Responsibility | Design | API |
|---|---|---|---|
| [`engine`](engine.md) | Config, init/shutdown, `run()` frame loop, time services, logging facade | [§4](../../DESIGN.md), [§5](../../DESIGN.md), [§16](../../DESIGN.md) | [api/engine.md](../api/engine.md) |
| [`render`](render.md) | Vulkan device/queues, swapchain, frame graph, passes, materials, pipeline cache, GPU stats | [§9](../../DESIGN.md), [§8](../../DESIGN.md), [§6](../../DESIGN.md) | [api/render.md](../api/render.md) |
| [`scene`](scene.md) | Entity arena, built-in components, transform hierarchy, world-transform system, serialize/load, prefabs | [§10](../../DESIGN.md) | [api/scene.md](../api/scene.md) |
| [`assets`](assets.md) | Asset registry, glTF import, texture import, `.mat` materials, staging upload | [§11](../../DESIGN.md), [§10.4](../../DESIGN.md) | [api/assets.md](../api/assets.md) |
| [`anim`](anim.md) | Skeleton/clip data, CPU pose evaluation, GPU skinning payload, playback, blending, state machine | [§12](../../DESIGN.md) | [api/anim.md](../api/anim.md) |
| [`physics`](physics.md) | Jolt world wrapper, body/shape lifecycle, ECS sync, character controller, casts, constraints | [§13](../../DESIGN.md) | [api/physics.md](../api/physics.md) |
| [`input`](input.md) | Event drain, actions, bindings + rebinding + persistence, contexts, mouse capture, gamepad | [§14](../../DESIGN.md) | [api/input.md](../api/input.md) |
| [`camera`](camera.md) | Perspective/ortho cameras, first-person controller, editor fly camera, render tags | [§3](../../DESIGN.md), [§10.2](../../DESIGN.md) | [api/camera.md](../api/camera.md) |
| [`editor`](editor.md) | Editor shell, panels, viewport, gizmos, picking, play modes, console, keybinding UI | [§15](../../DESIGN.md) | [api/editor.md](../api/editor.md) |
| [`audio`](audio.md) | Playback device + mixer, spatializer hook, propagation sim, reverb/ambisonic decode, probe bake | [ADR-14](../decisions/ADR-14-spatial-audio-backend.md), [ADR-15](../decisions/ADR-15-audio-architecture.md) | [api/audio.md](../api/audio.md) |

Support modules fold into the subsystems above:

| Module | Covered by |
|---|---|
| `sky` | `render` (the sky pass) + `assets` (texture source) — [§10.4](../../DESIGN.md) · [api/sky.md](../api/sky.md) |
| `imgui` | `editor` (its ImGui backend surface) — [§15.1](../../DESIGN.md) · [api/imgui.md](../api/imgui.md) |
| `profiler` | `engine` (the frame-stats surface) — [§16](../../DESIGN.md) · [api/profiler.md](../api/profiler.md) |
| `geometry` | shared math for `render`/`scene`/`physics` (rays, AABBs, planes) · [api/geometry.md](../api/geometry.md) |

The rendered API pages ([docs/api/](../api/index.md)) are generated from
the modules' `///` doc comments — `python3 tools/gen_api.py` rewrites
them, `--check` is the CI drift gate; `python3 tools/doc_lint.py` is the
doc/example contract gate (every public function documented + compiled
example).
