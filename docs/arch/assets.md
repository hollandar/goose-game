# `assets` — architecture

The asset registry (path → handle, refcount), glTF import, texture
import, `.mat` material assets and the staging upload path.

**Design (authoritative):** [DESIGN.md §11 — asset
pipeline](../../DESIGN.md), [§10.4 — skybox & environment](../../DESIGN.md).
**API:** [docs/api/assets.md](../api/assets.md)

## Key points

- **Registry**: path → `AssetRef` {kind, index, refcount, content hash};
  the same path always yields the same handle (R-ASSET-4); unload at
  refcount 0 (manual + scene-unload). `registry_load/unload` are the
  public lifecycle.
- **glTF import** goes through the cgltf-backed `eng_assets_*` shim into
  flat C descriptors → Goose structs (meshes, primitives, materials,
  skins, animations). Recursive node trees are walked **iteratively**
  with an explicit stack — Goose's recursion limits (REQUIREMENTS
  risk §18.5).
- **Async staging-ring upload** (R-ASSET-3): `mesh_upload`/
  `texture_upload` return immediately; `mesh_wait`/`texture_wait` (or
  the `*_fence_done` polls) gate first use.
- **`.mat` materials** are JSON text (`mat_load_text`/`mat_save_text`;
  file wrappers alongside); unknown keys warn, never fail.
- The skybox is a `render` pass fed by an `assets` texture source
  (§10.4); the sky module owns the pass side.
