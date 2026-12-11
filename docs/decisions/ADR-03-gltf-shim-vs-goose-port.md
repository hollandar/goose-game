# ADR-03: cgltf shim vs Goose glTF port

Status: **Accepted** — 2026-12-11 (task M1-T3)
Context: R-ASSET-1 ("load glTF 2.0 meshes, materials, skins, animations
from .glb/.gltf"), DESIGN §5's shim table (`eng_gltf_load(path) ->
eng_gltf_meshes[], eng_gltf_anims[], ...`) and §11's asset pipeline
(flat descriptors, iterative node walk), risk §18.7 ("no Goose glTF
library exists yet; plan a C shim (cgltf or tinygltf) or port a minimal
parser") and §18.5 (Goose recursion limits make recursive scene/JSON
walks in Goose a trap). The parser had to be chosen before the M1-T3
shim could be written.

## Options

1. **Vendor cgltf** (single-header C, MIT) behind a thin engine shim
   (`eng_gltf.c`): parse → validate → flatten to engine-owned arrays →
   free cgltf's memory inside the load call.
2. **Port glTF parsing to Goose** (hand-rolled JSON + GLB container +
   accessor unpacking in the language).
3. **Vendor a C++ library** (tinygltf et al.) behind the same shim.

## Findings (verified against the vendored source + upstream)

1. **cgltf fits the shim contract exactly.** `cgltf_parse` handles both
   containers from memory; `cgltf_load_buffers` resolves external
   buffer URIs (data:-URIs base64-decoded internally) against the .gltf
   path we pass; `cgltf_node_transform_local`,
   `cgltf_accessor_unpack_floats`, `cgltf_accessor_read_index` cover
   every flattening need; glTF defaults (baseColorFactor (1,1,1,1),
   metallic/roughness 1) are applied at parse time. One header, MIT,
   no build system of its own — the same vendoring pattern as stb
   (implementation TU compiled with warnings off, never under
   ENGINE_WERROR).
2. **A Goose port fights risk §18.5.** glTF parsing is inherently
   recursive (JSON tree, node hierarchy); DESIGN §11 already mandates an
   *iterative* walk for exactly this reason. A port would also re-solve
   base64, PNG-agnostic buffer loading, and accessor stride/sparse
   handling — all already done — in the slowest layer we have, for zero
   runtime benefit (import is load-time, not per-frame).
3. **cgltf does NOT bounds-check bufferViews against their buffer.**
   Verified in source: `cgltf_buffer_view_data` returns
   `buffer->data + view->offset` with no range check, and
   `cgltf_validate`'s accessor check compares against the *declared*
   view size, not the buffer's. A hostile `byteOffset` yields an OOB
   pointer that every later read trusts. The shim's pre-validation
   (eng_gltf.c, before `cgltf_validate`) rejects any bufferView whose
   `offset + size` (overflow-safe arithmetic) exceeds its buffer — the
   `corrupt_bvoob.glb` fuzz fixture is the regression test.
4. **Sparse accessors are a known CVE class with no tagged fix.**
   CVE-2026-32845 (integer overflow in sparse-accessor validation
   arithmetic, affects ≤ v1.15) and CVE-2026-75148 (accessor bounds in
   `cgltf_validate`, Aug 2026) have no fixed release; upstream master's
   validate path is unchanged from v1.15. The shim therefore **rejects
   all sparse accessors at load** (pre-validation, before any cgltf
   arithmetic runs): the overflow class disappears entirely, and index
   reads (`cgltf_accessor_read_index` does not apply sparse data) would
   have been a correctness trap anyway. `corrupt_sparse.glb` (count
   2^62) is the regression test. Revisit with a real sparse reader in
   v1.1.
5. **Compressed geometry has no decoder here.** KHR_draco_mesh_compression
   and KHR_meshopt_compression primitives are rejected at load (no
   decoders vendored; ADR notes v1.1 revisit). cgltf parses either
   extension's metadata; the shim refuses the file before flattening.
6. **Vendored pin.** cgltf master @ commit `85cd62382dfe` (2026-02-02),
   `third_party/cgltf/cgltf.h`, sha256
   `efb169dee911696b5d35fc8e3f7ea0c56d679debc529eba9ca6aa6443ba9d5e9`
   (7240 lines; the header still reports "Version: 1.15" — master adds
   sparse-accessor *read* support and KHR_meshopt parsing over the v1.15
   tag, ~135 lines). Pinned by commit + sha256 like every other
   vendored/fetched dependency. **Re-pin when upstream tags a fix for
   findings 3–4** and re-run the fuzz gate.
7. **Threat model.** Assets are developer/repo-provided files (the
   fixture set, imported art), not untrusted runtime input. The
   pre-validation + `cgltf_validate` + the 10-mutation ASan fuzz gate
   (test/fixtures/gltf/corrupt/, run in CI under ASan+UBSan+LSan) are
   sized to that: clean error returns (handle 0 + `eng_last_error`),
   never a crash, never a silent OOB read.
8. **tinygltf (option 3) rejected**: C++ dependency for the same MIT
   C library's job, heavier build integration (the shim's C-only
   object-library pattern would grow a C++ TU + libstdc++ link), and no
   advantage on any finding above.

## Decision

**Vendor cgltf @ `85cd62382dfe` (sha256-pinned) behind `eng_gltf.c`.**
Load flattens everything into engine-owned arrays (node tree as
parent/child index tables — DESIGN §11's iterative walk; primitive
attributes as dense f32; materials/skins/animations per eng_gltf.h) and
frees cgltf's memory before the call returns, so a doc handle owns
plain engine allocations. Defense in depth: `cgltf_parse` → engine
pre-validation (bufferView bounds, sparse rejection, Draco/meshopt
rejection) → `cgltf_validate` → flatten. Malformed input is a clean
handle-0 error; the 10-file corrupt fuzz gate under ASan is the
regression test (it caught two real free-ordering bugs during
development — the gate earns its keep).

## Consequences

- +7240 lines of vendored C (header + implementation TU), warnings off,
  outside ENGINE_WERROR — same posture as stb.
- Images are NOT decoded by the shim (uri exposure only; M1-T5 pairs
  `image_uri` with the M1-T2 texture pipeline). External .gltf buffers
  resolve relative to the .gltf's directory via `cgltf_load_buffers`;
  `load_mem` is self-contained-files-only (documented, tested).
- Sparse accessors + Draco/meshopt files are hard errors until v1.1 —
  exporters producing them fail loudly with a reason in
  `eng_last_error`, which is the intended behavior for a game pipeline.
- Re-pin triggers: upstream tag fixing CVE-2026-32845 / CVE-2026-75148
  or the bufferView bounds gap; then re-run `ctest` (dev + ASan) before
  merging.
