# ADR-04: glTF node → draw strategy (bake vs per-node)

Status: **Accepted** — 2026-12-12 (task M1-T5)
Context: R-ASSET-5 ("model import shall produce engine-native mesh
buffers ... and a material instance referencing textures; the original
glTF stays the source of truth (re-import on change)"), DESIGN §11
(glTF import → flat descriptors, vertex format interleaved
{pos:3f, nrm:3f, tan:3f, uv:2f} = 44 B, u32 indices) and §10.2 (the
`Transform` + `MeshRenderer` component pair drives render cull+draw),
risk §18.5 (recursive Goose walks are a trap — the node tree must be
walked iteratively). M1-T5 had to choose how an imported glTF node
tree becomes draw items before the mesh import could be written.

## Options

1. **Bake world transforms into the vertices at import time.** Walk
   the node tree, multiply each mesh's vertices by its node's world
   matrix, write one buffer per (node, mesh). Draws need no transform
   at all.
2. **Per-node draws; transforms stay CPU-side.** Mesh buffers are
   transform-agnostic and shared; the conversion produces one draw
   item per (node, primitive) carrying the accumulated world matrix,
   the material index and the skin index. The renderer binds the
   matrix per draw (uniform or push constant).
3. **Hybrid**: bake only statically-known scenes (no animation, no
   skin, no runtime transform changes), per-node otherwise.

## Findings

1. **Baking breaks every consumer that moves.** M3 animates nodes
   (translation/rotation/scale channels, GPU skinning) and M5 moves
   entities through the ECS `Transform` component; baked vertices are
   frozen at import time, so an animated or transformed model would
   need re-baking per change — i.e. re-upload every frame. Options 2
   and 3's animated fallback are both "per-node", so baking only ever
   helps the static subset.
2. **Baking destroys mesh sharing.** glTF meshes are referenced by
   many nodes (instancing is the norm, not the exception); baked
   buffers are per-node, multiplying VRAM by the reference count and
   defeating the registry's load-once semantics (R-ASSET-4) — the same
   file would decode+upload once per node instead of once.
3. **R-ASSET-5 names glTF the source of truth.** Baked geometry is a
   second, derived copy of the vertex data that silently goes stale on
   re-import (R-ASSET-6 watch/re-import) unless the bake is replayed;
   per-node draws keep the imported buffers pure and the derivation
   (world matrices) separate and cheap to recompute.
4. **The ECS already models this.** M5's `Transform` (local pos/rot/
   scale + parent) + `MeshRenderer` (mesh handle + material) is
   exactly the per-node-draw shape: a glTF node maps to one entity,
   its primitives to draw items, its world matrix is the component
   cascade's output. Baking would force the scene loader to unwrap
   baked buffers back into entities.
5. **Bounds stay meaningful.** Mesh-local bounds (computed at import,
   stored per GPU mesh) + the per-draw world matrix give world-space
   bounds for culling; baked bounds would have to be recomputed per
   node anyway.
6. **Cost of option 2 is one mat4 per draw item** — 64 B against a
   draw call it configures, and the M1-T7 PBR pass needs a model
   matrix uniform regardless. Option 3's "static" detection has no
   reliable signal at import time (the doc says nothing about future
   runtime animation) and would fork the import path in two.

## Decision

**Option 2 — per-node draws; transforms stay CPU-side.** The import
produces transform-agnostic GPU meshes (one per glTF *primitive*,
shared by every node referencing it) and a scene conversion that walks
the node tree **iteratively** (explicit stack, DESIGN §11 / risk
§18.5) emitting one draw item per (node, primitive):

```
SceneDraw { mesh (GPU handle), material (gltf index, -1 none),
            node, skin (-1 none), transform (world mat4, column-major) }
```

World matrices come from stdlib `mat` (ADR-01) — `mat::mul(parent,
local)` over `float4x4`, the same column-major layout the shim's
`eng_gltf_node_transform` hands back. Bounding boxes are computed in
mesh-local space (`geometry::AABB`); the culler transforms them by the
draw's world matrix when it needs world space.

Baking is recorded as a **v1.1 static-merge optimization** (option 3's
static subset, decided at scene-load time from the actual component
set, not at import): merge static nodes' transformed vertices into
fewer, larger buffers to cut draw calls. It never changes the import
format — merged buffers are a renderer-side cache of the same
transform-agnostic meshes.

Two format notes decided alongside (DESIGN §11 pins the layout):

- **Interleaved {pos3, nrm3, tan3, uv2} = 44 B, u32 indices.** Missing
  attributes convert as zeros (glTF allows a primitive without NORMAL
  or TEXCOORD_0); TANGENT's 4th component (handedness) is dropped —
  the engine format is 44 B by design. M1-T7's tangent-space normal
  mapping is the moment to revisit if handedness proves needed
  (tan4 = 60 B stride, or a handedness side channel).
- **The draw path lands with M1-T7.** Binding these buffers needs a
  pipeline with vertex input state, which the PBR pass introduces
  (triangle.slang already documents itself as replaced by that pass).
  M1-T5 ships the buffers, the upload path and the import conversion;
  every line of it is tested (native round-trip + Goose import unit).

## Consequences

- Mesh VRAM scales with distinct primitives, not node count; re-import
  (R-ASSET-6) swaps buffers under stable draw items.
- The renderer must bind a model matrix per draw from M1-T7 on — the
  PBR pass's uniform layout carries it (std140, generated tables).
- Skin-bearing nodes carry their skin index on the draw item; M3's
  GPU skinning consumes it without import changes (the mesh is
  already transform-agnostic).
- Static-merge (v1.1) must keep the merge keyed to the source
  primitive so re-import can invalidate it — noted here so the
  optimization doesn't fork the import format later.
