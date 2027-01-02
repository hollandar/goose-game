# ADR-15: Audio architecture — pinned phonon surface, shim contract, conventions, fallback matrix

Status: **Accepted** — 2026-12-29 (task M9-T1, PLAN.md)

## Context

ADR-14 (M8-T2) decided the backend: Steam Audio 4.8.1 (Apache-2.0,
version-pinned, fetched prebuilt) for spatialization; miniaudio
(PD/MIT-0, vendored) for the device/decode layer in M9-T2. M9-T1 turns
that decision into an architecture: the `audio` Goose module surface,
the native shim's contract, and every convention the module + shim
must agree on (PLAN.md M9-T1: "define callback/thread ownership,
sample format, channel layouts, coordinate conversion, error/fallback
states, and versioned baked-data format"; the M9 task list: pin the
exact phonon API surface, the miniaudio decode matrix, the coordinate
convention, and the fallback matrix). This ADR is that record. The
executable record is `src/include/eng_audio.h` (the shim contract) +
`src/audio/eng_audio.c` (the implementation) +
`test/native/test_audio_spike.c` (the spike).

## Decisions

### 1. Dependency shape: optional fetched backend, explicit fallback

- **Fetch**: `tools/fetch_audio.py` (committed, M9-T1 c1) extracts the
  pinned 4.8.1 release zip — sha256
  `4a0aa5ec1176f38f0b0993a37c2259d9e86f27e22d5e24f83ec4c3cb9a1d5449`,
  181,171,027 bytes — into `tools/steamaudio/` (gitignored). The
  `VERSION` marker is written last and doubles as the commit marker
  and the CI cache key input (the slangc precedent). Never built from
  source, never vendored (ADR-14's platform-binaries decision).
- **Compile shape**: one shim TU, two compile shapes, selected by
  `ENGINE_HAS_PHONON` (CMake detects
  `tools/steamaudio/include/phonon.h` + a platform library; the
  GLFW/eng_vk optional-backend pattern). With the fetch present, every
  `eng_audio_*` entry maps to an `ipl*` call. Without it, the shim
  compiles an **explicit fallback**: every symbol exists, every create
  fails with `ENG_AUDIO_STATUS_NO_BACKEND`, renders report the same
  status, readouts zero-fill. Programs linking `engine_native` build
  and run everywhere; the CI fresh-clone job (deliberately phonon-
  free) and the Windows job (fallback by decision — M9-T8's DLL-
  placement pass landed the opt-in phonon path for developers, but a
  181 MB fetch on every Windows run is the cost the plan defers)
  exercise it continuously. This is R-AUDIO-13's "degrade …
  with an explicit error" at the backend layer; the device-layer
  degradation (null backend) lands in M9-T2 on top of it.
- **Library propagation**: `eng_audio.o` joins `ENGINE_SHIM_OBJECTS`;
  when phonon is found, `engine_native` links the full-path library
  **plus an explicit `-Wl,-rpath,<dir>` entry as a link LIBRARY**. The
  Goose sidecar's response file is built from the target's link
  LIBRARIES only (M6-T16: link options never travel), so rpath is the
  only mechanism that reaches goose-built programs too — the first
  non-system shared library in the engine's link graph makes this the
  load-bearing detail. CMake-built tests get the same directory via
  build-rpath automatically.
- **Version gate**: the test binary hardcodes `EXPECTED_PHONON_VERSION
  = 4.8.1` — bumping the fetch without bumping the pin fails the spike.
  `eng_audio_version()` returns the live `STEAMAUDIO_VERSION`, so a
  misconfigured build announces itself instead of misbehaving.

### 2. Pinned phonon API surface (4.8.1, `phonon.h`)

The complete surface the shim consumes — nothing else is called:

| Area | Calls | Notes |
|---|---|---|
| Context | `iplContextCreate/Release` | `IPLContextSettings{version=STEAMAUDIO_VERSION, logCallback, allocateCallback, freeCallback, simdLevel, flags}`. The version field is the handshake. |
| Scene | `iplSceneCreate`, `iplSceneCommit`, `iplSceneRelease` | `IPL_SCENETYPE_DEFAULT` = built-in ray tracer. |
| Geometry | `iplStaticMeshCreate/Add/Release` | `IPLStaticMeshSettings{numVertices, numTriangles, numMaterials, vertices, triangles, materialIndices, materials}`. phonon.h does not document whether the arrays are copied — the conservative contract wins: they must stay valid until the mesh is destroyed (the shim copies into slot-owned storage — M9-T4, addendum below). Triangles are `IPLTriangle{indices[3]}`, CCW. |
| Materials | `IPLMaterial` | 7 floats: `absorption[3]` + `scattering` + `transmission[3]`. `IPL_NUM_BANDS == 3` in the standard build (11 only under the opt-in `IPL_ENABLE_OCTAVE_BANDS`) — the shim `_Static_assert`s 3. |
| Simulation | `iplSimulatorCreate/SetScene/Commit/RunDirect/RunReflections/Release`, `iplSimulatorAddProbeBatch` | `IPLSimulationSettings{sceneType, reflectionType, maxNumOcclusionSamples, maxNumRays, numDiffuseSamples, maxDuration, maxOrder, maxNumSources, numThreads, rayBatchSize, samplingRate, frameSize, flags}`. **`flags` is required** (0 simulates nothing). |
| Sources | `iplSourceCreate/Add/Remove/Release`, `iplSourceSetInputs`, `iplSourceGetOutputs` | Per-source `IPLSimulationInputs{flags, directFlags, source, distanceAttenuationModel, airAbsorptionModel, directivity, occlusionType, numOcclusionSamples, reverbScale[3]}`; shared `IPLSimulationSharedInputs{listener, numRays, numBounces, duration, order, irradianceMinDistance}` via `iplSimulatorSetSharedInputs`. `directFlags` must be set explicitly (0 = no direct effects). |
| Direct effects | `iplDirectEffectCreate/Apply/Release` | `IPLDirectEffectParams{flags, transmissionType, distanceAttenuation, airAbsorption[3], directivity, occlusion, transmission[3]}`; `IPL_DIRECTEFFECTFLAGS_APPLY*` gate each term. **Stateful**: the internal `GainEffect` scales exactly on the first apply, then interpolates gain changes over 4 frames (click smoothing, `kNumInterpolationFrames = 4`) — module/golden-render consumers must not assume instantaneous gain. |
| Panning | `iplPanningEffectCreate/Apply/Release` | Stereo layout; in 1 plane → out 2 planes. |
| Binaural | `iplBinauralEffectCreate/Apply/Release` | `IPLBinauralEffectParams{direction, interpolation, spatialBlend, hrtf, peakDelays}`. |
| HRTF | `iplHRTFCreate/Release` | `IPL_HRTFTYPE_DEFAULT` (built-in dataset — no SOFA file); **expensive, not thread-safe** → created once on the audio worker at init. |
| Reflections | `iplReflectionEffectCreate/Apply/Release` | Convolution type; `irSize = ceil(duration × samplingRate)`, `numChannels = (order+1)²` (order 1 → 4ch Ambisonics). The simulation's IR is an **opaque handle with no public accessors** — consumable only via effect apply. |
| Ambisonics | `iplAmbisonicsDecodeEffectCreate/Apply/Release` | Ambisonics → stereo, binaural through the HRTF (`IPLAmbisonicsDecodeEffectParams{order, hrtf, orientation, binaural}`). |
| Baking | `iplProbeBatchCreate/AddProbe/Commit/GetNumProbes/GetDataSize/Save/Load/Release`, `iplSerializedObjectCreate/GetSize/GetData/Release` | `IPLSerializedObjectSettings{data, size}` — NULL data = empty (phonon allocates on save; the canonical target); non-NULL = wrap for deserialize. |

Error model: every call returns `IPLerror` (0 = success); the shim
converts to its own status enum and never lets an `IPL*` type past the
TU boundary (R-AUDIO-1's opaque-handles rule). Effect **apply** cannot
fail (`IPLAudioEffectState` has only `TAILREMAINING`/`TAILCOMPLETE` —
both success); render functions return OK after apply.

Spike constants (M9-T4 c2 landed them as `eng_audio_sim_params` —
`sim_create_ex`'s parameters, defaults byte-identical to the list
below; `sim_create` is the defaults' path, and the shim refuses
out-of-range values rather than clamping):
`maxDuration = 2.0 s`, `maxOrder = 1`, `maxNumSources = 32`
(R-AUDIO-16's budget), `maxNumRays = 100`, `numBounces = 8`,
`maxNumOcclusionSamples = 16`, `numDiffuseSamples = 8`,
`rayBatchSize = 32`, `irradianceMinDistance = 1.0`, reflection type
`CONVOLUTION`, occlusion type `RAYCAST` (binary + deterministic —
R-AUDIO-15), directivity zeroed (omni), `numThreads = 1` default.
`simdLevel`: phonon has **no AUTO enumerator** — `memset(0)` would mean
SSE2, and the maximum value (`IPL_SIMDLEVEL_AVX512`) means "phonon
picks the best the CPU has" (the guide's default behavior).

**Addendum (M9-T4 — landed 2026-12-31): the mesh-array copy decision.**
The Geometry row above deferred the copy to M9-T4 ("the Goose module
copies into its own storage"); it landed one layer DOWN — the shim
itself. `eng_audio_mesh_add` now mallocs and copies the four arrays
into slot-owned storage (the mesh slot frees them when the mesh is
released — `eng_audio_mesh_release`, `scene_destroy`'s sweep, or the
shutdown sweep; the per-mesh release API landed with c4, below), so
the conservative contract is the SHIM's own guarantee and callers may
free their arrays as soon as mesh_add returns. The empirical note that
motivated the conservatism is now recorded too: phonon 4.8.1's
`iplStaticMeshCreate` was observed to copy its inputs internally —
test_audio_spike's freed-before-commit lifetime section passes under
ASan+LSan both before and after the shim copy — but the engine's
guarantee must not depend on undocumented backend behavior (R-AUDIO-1),
and the lifetime section is the standing pin: a future phonon that
stops copying fails the ASan gate at the exact spot. The Goose-side
conversion primitives landed with it (`mesh_verts_of` / `mesh_tris_of`
/ `mesh_add_prim` — the interleaved `{pos:3, nrm:3, tan:4, uv:2}` +
u32 index layout assets.goose produces, deinterleaved + converted +
assembled into mesh_add's layout), gated on both shapes by
test/unit/226_audio_mesh.

**Addendum (M9-T4 c4 — landed 2026-12-31): per-mesh release + the
dynamic-update pattern.** `eng_audio_mesh_release(mesh)` frees one
mesh: it detaches the mesh from its scene (phonon's documented
Remove-before-Release order — a Release alone would leave the scene's
own reference propagating), releases the phonon mesh, frees the
slot-owned copies, and clears the slot (the handle dies; a second
release is a silent no-op — the destroy-family convention). The mesh
slot stores its creating scene's SLOT handle (not the raw IPLScene),
and `scene_destroy` now sweeps every mesh slot that references the
scene BEFORE releasing it — so a mesh slot can never outlive its
scene's slot under a reused handle (the detach would otherwise target
the wrong scene). Phonon's static meshes are immutable ("a triangle
mesh that does not change after it is created"), so the engine's
answer to MOVING geometry is release + `mesh_add` at the new position
+ `scene_commit`: only the released mesh's data is invalidated — the
scene's other meshes keep their handles, their copies, and their
propagation contribution. Test 229 pins the claim on the
deterministic surface: an untouched mesh's occlusion/attenuation/air/
directivity readouts are BIT-IDENTICAL across another mesh's move
(the moved mesh's old ray path clears; the freed slot is reusable;
the reverb energies are stochastic — 228's methodology — so the
invalidation claim is measured on the direct readouts only).

**Addendum (M9-T4 c5 — landed 2026-12-31): budgets, the runtime reinit
path, and the one-context constraint.** The T4 spec's "quality/path/
update budgets, and runtime backend reinitialization" + "update budgets
and backend failure remain bounded and log actionable errors" land as:
*Budgets* — c2's sim params ARE the quality/path/update budgets, and
the MINIMUM budget (every count at its validation floor: 0.5 s window,
order 0, 1 ray, 0 diffuse samples, 1 occlusion sample, 1 source, batch
1, 0 bounces) still occludes (the binary raycast is budget-independent)
and reports the floor dimensions — bounded work, valid output (pinned
in test_audio_spike + test 230). *Reinit* — the lifecycle IS the
runtime reinit path: `shutdown` + `init` recreates the backend with NO
state surviving (every scene/mesh/sim/source died with the old
context); a sample-rate change is a reinit (the new rate feeds the
sim — the readout's `ir_size` follows it). It is SEQUENTIAL, and this
is a phonon CONSTRAINT, not a style choice: phonon keeps
process-global state that LEAKS when a second context is created while
one is alive (verified under LSan — concurrent init leaks 72 B,
sequential is clean), so the engine runs ONE context at a time. Test
230 + the spike's stress section pin the sequential reinit (8 cycles
reproduce the goldens; LSan is the no-carry-over pin). *Actionable
errors* — R-AUDIO-13's "explicit error" has two halves: the status
channel (`last_status()`, programmatic, since M9-T1) and now a log
sink (human): `eng_audio_init` wires phonon's `logCallback` to a
filtered stderr sink (WARNING/ERROR forwarded with a `[steam-audio]`
prefix; INFO/DEBUG dropped — noise). Normal operations stay silent
(the spike's stderr is empty), so the sink is purely for failures.
The c1 deferral ("M9-T2 wires the engine log here") is closed: the
device layer owns the engine-log plumbing, the backend's actionable
messages land here.

### 3. Occlusion semantics (phonon's convention, verified against source)

phonon's header says "factor between 0 and 1" without direction; the
guide's example sentence contradicts its own code sample. The
authoritative consumption is in phonon's direct-effect source:
`overallGain *= directPath.occlusion` and the raycast path returns
`0.0f` occluded / `1.0f` clear. **Recorded convention: 1 = NOT
occluded, 0 = fully occluded.** Raycast occlusion is binary, so the
spike asserts exact values (wall → 0.0, clear → 1.0), not
tolerance bands; the exact gain mapping for volumetric occlusion is
M9-T3's golden-render concern. Same robust-property rule for renders:
L/R energy **ordering** (left source → left-ear dominance), never
exact sample hashes across processes — phonon picks its SIMD level per
CPU, and R-AUDIO-15 keeps audio off the golden-hash path anyway.

### 4. Coordinate convention

Engine and phonon share one convention: **right-handed, +x right,
+y up, forward −z** (camera.goose's yaw-0 axes). Conversion is then
purely mechanical, owned by the Goose module (the shim takes plain
f32 triples — no matrix types cross the boundary):

- f64 (engine, ADR-04) → f32 (phonon): width narrowing at the
  module's marshaling step.
- Column-major (engine matrices) ↔ row-major (`IPLCoordinateSpace3`,
  `IPLMatrix4x4`): a transpose, applied where a matrix crosses.
- `direction` in effect params is the **unit vector listener → source,
  in the listener's coordinate system** (phonon's convention; the
  module converts world → listener space before calling).

### 5. Threading & ownership

- The shim API is **synchronous and single-caller**: flat 256-slot
  object table, no locks, handles are `(type << 32) | (slot + 1)`
  (0 invalid; the eng_jolt rule — callers never decode). The contract
  is recorded here because it is load-bearing: the **engine's audio
  module owns the single audio worker thread** (M9-T2) and is the only
  caller; `engine.build`'s `main_thread_only = true` keeps Goose-side
  calls on the main thread, and the module's flat queues carry
  commands to the worker (R-AUDIO-13's bounded-queue boundary).
- Expensive, non-thread-safe phonon resources (`iplContextCreate`,
  `iplHRTFCreate`) happen **once, on the worker, at init** — never
  per-frame, never racing.
- Callbacks: `logCallback` is NULL for the spike (phonon stays
  silent; the shim reports through status codes). M9-T2 wires the
  engine log there once the device layer owns log plumbing.
  Allocate/free callbacks stay default (OS aligned allocators).

### 6. Sample format & channel layouts

- **Planar float32** end to end (phonon's `IPLAudioBuffer{numChannels,
  numSamples, data}` is deinterleaved planes; the shim wraps caller
  buffers directly — no copy, no conversion in the hot path).
- Layouts: direct = 1 plane; stereo/panning/binaural = 2 planes;
  reverb render = `(order+1)²` Ambisonics planes (order 1 → 4);
  decode = N Ambisonics planes → 2 planes.
- Sampling rate + frame size are context parameters (spike: 48 kHz /
  1024); effects and the reverb renderer share them.
- Impulse determinism is proven **across fresh effect instances**
  (bit-identical output for identical input — convolution state is
  per-instance), which is the reproducibility R-AUDIO-15 asks of
  gameplay readouts without claiming cross-process hash stability.

### 7. Error & fallback matrix

| Failure | Status | Behavior |
|---|---|---|
| No phonon at build time | `ENG_AUDIO_STATUS_NO_BACKEND` | Every create returns 0 with this status; renders return it; readouts zero-fill; teardowns are no-ops. The program runs with silent audio (R-AUDIO-13's explicit error). |
| Context/effect/HRTF creation fails | `ENG_AUDIO_STATUS_INIT_FAILED` | Slot released, handle 0; caller degrades (module falls back to the stereo path per R-AUDIO-4). |
| Bad handle / NULL arg / bad size | `ENG_AUDIO_STATUS_INVALID_HANDLE` / `INVALID_ARG` | No-op or zero-fill; `eng_audio_last_error()` reports (thread-local — safe under the single-caller contract, diagnostic under any). |
| Bake container mismatch | `ENG_AUDIO_STATUS_VERSION_MISMATCH` | Magic, container format version, **and** the baking phonon version must all match; anything else is rejected, never misread (R-AUDIO-7's versioned-data gate). |
| Output buffer too small | `ENG_AUDIO_STATUS_BUFFER_TOO_SMALL` | Bake save reports the required size instead of truncating. |

The module-level fallback (M9-T2/T3) stacks on this: backend absent →
stereo-only path with a logged error; device absent → null backend
(miniaudio); HRTF creation fails → panning fallback (R-AUDIO-4).

### 8. Versioned baked-data container

24-byte header + phonon serialized-object payload:

```c
typedef struct {          // src/include/eng_audio.h
    uint32_t magic;          // 'EAMB' = 0x45414D42
    uint32_t format_version; // container revision (1)
    uint32_t phonon_version; // STEAMAUDIO_VERSION at bake time
    uint32_t reserved;
    uint64_t payload_size;   // bytes following the header
} EngAudioBakeHeader;
```

The payload is phonon's own serialization (probe-batch round-trip
proven by the spike; full `iplPathBaker*` orchestration is M9-T5,
which owns probe placement, path baking, and the relocatable-data
policy). The container is self-describing: a blob from another
container revision, another phonon version, or a foreign format is
rejected with `VERSION_MISMATCH`/`INVALID_ARG` at load — the
relocatability R-AUDIO-7 demands across engine upgrades is enforced
by the gate, not by convention.

**Addendum (M9-T5 — landed 2027-01-01): container v2, the hash block,
and the load lifecycle.** The container moved to revision 2: the
header's reserved slot is now `has_hash_block`, and `payload_size`
counts a 24-byte hash block [scene, material, settings — FNV-1a 64,
the assets `file_hash` parity] + the phonon payload. v1 blobs fall to
the format gate — `VERSION_MISMATCH` forces the re-bake by design (the
version gate is the point: never misread). The hash triple is the
stale-detection surface: any PROVIDED-hash disagreement flags stale
(0 = not provided, never participates); probe placement is deliberately
NOT hashed — positions serialize into the payload, so a placement
change is a re-bake, not a staleness flag. Relocation equivalence is
byte-identity: the same state re-saved produces identical bytes (the
container carries no paths or timestamps). The load lifecycle carries
a phonon 4.8.1 requirement the c5 design probe characterized: a batch
from `iplProbeBatchLoad` carries an unfinalized internal state —
attached to a simulator WITHOUT a commit,
`iplSimulatorRunReflections` segfaults — so `bake_load` commits the
loaded batch before handing it out (freshly built batches are
finalized by the caller's own probe_add/commit sequence). Also
characterized: `iplProbeBatchSave` into a fixed-buffer-WRAPPED
serialized object crashes; `bake_save_ex` saves into an EMPTY object
(phonon allocates) and copies the payload out — the shape that stays
avoided.

### 9. miniaudio decode matrix (pins M9-T2's vendor step)

miniaudio vendors as a single header; decoding of compressed formats
comes from dr_libs/stb single-file backends included **before**
`miniaudio.h` (verified against upstream's README):

| Format | Decoder | Role (R-AUDIO-9) |
|---|---|---|
| WAV | built-in (miniaudio) | short clips — always available |
| FLAC | `dr_flac.h` | long-form/streaming candidate |
| MP3 | `dr_mp3.h` | long-form/streaming candidate |
| Vorbis | `stb_vorbis.c` (custom-decoder hook) | optional — only if a fixture demands it |

Vendoring itself (which decoders, exact pins) lands in M9-T2; this
matrix is the decision it implements. Headless test path: miniaudio's
null backend (the mixer unit tests never need a real device —
R-AUDIO-16's headless testability).

**Addendum (M9-T2 — landed 2026-12-30): the vendoring decision.**

miniaudio **0.11.26** (sha256 `6b376c7f…c3e0e`, public domain / MIT-0)
is vendored verbatim as `third_party/miniaudio/miniaudio.h` — the
stb/cgltf single-header pattern: bare header, provenance + pin in the
CMakeLists comment, one `MINIAUDIO_IMPLEMENTATION` TU compiled
warnings-off (`src/audio/miniaudio_impl.c`); declarations-only includes
are warning-clean under `-Wall -Wextra -Werror` / MSVC `/W4 /WX`
(verified — the Windows job builds every shim this way).

Two deviations from the matrix's original framing, both recorded:

1. **One header, no separate dr_libs.** The matrix above assumed the
   dr_libs backends are included *before* `miniaudio.h`. Upstream
   v0.11.x instead **embeds** dr_wav/dr_flac/dr_mp3 (the `MA_HAS_*`
   switches default on), so this ONE vendored header is the whole
   decode matrix — WAV short clips + FLAC/MP3 long-form — with nothing
   to include alongside it. The table's decoder column stays accurate
   (miniaudio/dr_flac/dr_mp3 do the decoding); only the mechanism
   changed. Spike-verified before vendoring: the c1 decode goldens
   (`test_audio_decode`, FNV-1a over decoded f32) pin both a stereo WAV
   and its lossless FLAC twin to the same hash through the single
   header.

2. **Vendored, not fetched.** phonon is a fetched prebuilt with an
   explicit fallback (ADR-14) because it is optional spatialization;
   the device/mixer is core — every game needs output — so miniaudio is
   committed: always present, fresh-clone and Windows included, no
   fetch step, no fallback shape. The cost is zero link-time weight:
   miniaudio dlopens every platform backend at runtime (WASAPI via
   mmdevapi.dll, ALSA via libasound, CoreAudio via its framework path),
   so the impl TU's undefined-symbol set is libc + libm only (nm-
   verified), and `--gc-sections` drops it from games that never call
   an `ma_*` symbol.

Vorbis stays skipped per the matrix's own rule ("only if a fixture
demands it") — no fixture does; the stb_vorbis custom-decoder hook
remains the documented path if one ever arrives.

The null backend is confirmed as the headless path, twice over: the
mixer/decode/stream gates never create a device at all, and the device
gate (`test_audio_device`) runs on the FORCED null backend
(`eng_audio_device_init_null`, the R-AUDIO-16 hook) so it behaves
identically with and without sound hardware — while the default init's
automatic fall-through to the null backend (silent, explicit logged
error, R-AUDIO-13) is verified on the machine it happens on.

### 10. Module surface (Goose side — landed in c3)

`audio.goose` (namespace `audio`) is a thin, typed shell over the
shim — no phonon type, no C++ type, no native handle past it
(R-AUDIO-1): lifecycle (`init`/`shutdown` — scalars, 0 = default),
`version()`/`backend()`/`last_status()` + a `Status` enum mirroring
`ENG_AUDIO_STATUS_*`; the `Listener` (basis + position, camera-axis
defaults) and `Material` (phonon's 7-float layout; `material_data()`
flattens) descriptors, `DirectOutputs`/`ReflectionOutputs` readouts;
the `to_sim` coordinate helper (f64 scene → f32 sim — the only
conversion that crosses in c3; no matrix crosses the boundary, so no
transpose helper exists yet); scene/sim/source lifecycle +
`mesh_add`; the three render entry points (`render_direct` with
`DIRECT_APPLY_*` flags, `render_stereo`, `render_binaural`) +
`reverb_render`/`reverb_decode`; the versioned bake (probe batches,
`bake_save`/`bake_load`, `sim_add_baked`). Source orientation/gain
and a render-mode enum are M9-T3's source-component surface — the
module stays point-source until then.

Building the module forced the shim's ABI alignment (c3): the
package's marshaling convention is `{ data, len }` slice structs
(eng_types.h) — `(ptr, count)` pairs have no precedent in any shim
and Goose cannot call them — so `mesh_add`/`set_listener`/
`source_set`/`render_*`/`probe_add`/`bake_*` take slices (counts
derive from the lengths: they can never disagree with the pointers),
and `init` takes scalars. No shim takes an input struct; struct usage
stays out-only (the two readout structs are Goose Raw mirrors, their
layout `_Static_assert`-pinned in the spike — the test_jolt_debug
pattern). The extern bindings are the `eng_audio_*` C symbols
directly — scalars/slices/mirror-struct& signatures only
(check_boundary B3) — matching every other engine module's pattern.

### 11. Spatialization pipeline (M9-T3 — landed 2026-12-31)

The pipeline M9-T3 landed, recorded so T4-T9 build on decided ground.

**Two-phase render + the block hook.** With a hook registered,
`eng_mix_render` splits: phase 1 is the exact frame pass for
non-spatial voices — the pre-T3 loop extracted statement for statement,
so the hook==NULL path is bit-identical and every existing golden
exercises exactly it; phase 2 is the spatial block pass, staging each
spatial voice's dry frames into bounded static buffers
(`ENG_MIX_SPATIAL_MAX_BLOCK` 2048 >= the default frame size 1024 — the
device's attach validates the frame size against the ceiling at post
time, so the ceiling is enforced where it matters, not in the hot
path). The hook runs once per spatial voice per block: dry interleaved
in, the hook writes `wet_ch` channels and returns the count (2 =
stereo, 1 = mono, 0 or anything else = silence); the last block of a
non-multiple render is partial. Gates (source/master/bus mute, solo)
still RUN the hook — a muted voice's HRTF/resampler state keeps
advancing ("mute is silence, not a freeze"); the send tap carries the
wet signal pre-master, the routing the frame pass gives dry.

**Ownership and threading.** Spatial state blocks are main-thread-
written under a per-slot seqlock (integer `_Atomic` version only — the
device rings' proven VS2022 shape; no `_Atomic float` anywhere), and
the worker snapshots under an 8-retry bound. Bindings are worker-owned
by construction (the command path and the update pass run on the
worker; a main-thread bind is only safe while the worker is not
running). The worker pass runs in the data callback between command
drain and render — a PLAY may have bound a voice this very callback,
and the block renders against the freshest state. Destroy concurrent
with a pass is benign: the slot re-validates next pass (<=1 frame
stale). For bound voices the SOURCE STATE owns gain and pitch — the
worker pass syncs them every block (the spec's gain/pitch are
overwritten; the voice carries the Doppler shift as pitch), so the
control surface for T6-T9 is the source registry, not the PLAY spec.

**Shared HRTF, per-voice effects.** One `iplHRTFCreate` (built-in
dataset, ~6-20 ms, not thread-safe — built once on the audio worker per
rate/frame, idempotent) is shared by every voice; each voice slot
carries one binaural convolution effect (~11 us), created lazily and
reset when the slot changes voice. Detach runs in refcount order
(effects -> HRTF -> context), after the worker joined.
`eng_spatial_phonon` is the only file in the spatial stack that may
touch a phonon handle — it compiles in both builds (runtime backend
check, the `eng_audio` C ABI only), and `EngSpatialRenderView` is the
phonon-free read window the hook consumes.

**The partial-block mechanism.** phonon's overlap-add hard-requires
`numSamples == frameSize` (a partial block is a caller error), so the
HRTF hook zero-pads the dry chunk to a block and drops the frames past
`frame_count` — the voice is ending anyway; the engine-pan path has no
tail at all.

**Golden convention (paired with §3).** The engine-pan path is
exact-golden territory (bit-identical with hook==NULL); the phonon path
asserts L/R energy ORDERING only — convolution is not bit-reproducible
across runs, so ordering is the contract and exactness belongs to the
arithmetic around it.

**The degradation ladder (R-AUDIO-4).** No phonon backend -> the
engine-pan hook stays registered (the exact-golden path); a spatial
voice on a mixer with no spatializer -> renders dry, centered; an
unbound spatial voice -> graceful centered passthrough (the content is
valid, only the spatial info is missing); a dead spatial_id -> dry, no
crash; disabled or beyond `max_distance` -> silence. Every rung is
tested.

**c4's Goose surface, recorded for T6-T9.** `source_bind(entity,
clip)` is 2-arg; the registry's `g_src_clip[32]` parallel array keeps
the clip binding, and a re-bind refreshes the clip only when a non-zero
one is given (0 = unspecified — a generic re-bind path can't silently
forget it). `play_clip`/`stop_voice` resolve the clip POSTING-side (the
worker never touches eng_stream; the spec rides the ring by value, so
the samples pointer never crosses into Goose — the clip's buffer must
outlive its voices, documented at `eng_clip_free`). Event polling is
main-thread (the ring is SPSC: single-producer posts, single-consumer
poll); `spatial_attached` reflects APPLIED state, so tests never assert
it against a post. `trigger_marker` plays the registry entry's clip as
a one-shot spatialized to that entry's source; the marker DRAIN stays
in game code (the 03_anim pattern — anim stays pure). One language fact
future mirror structs inherit: `type` is a Goose reserved word — the C
event struct's field is renamed `kind` in the mirror (FFI marshals by
ABI/position, not name; the engine.goose `EngEventRaw` precedent).

### 12. Geometry, materials & runtime propagation (M9-T4 — landed 2026-12-31)

The propagation surface M9-T4 landed, recorded so T5-T9 build on
decided ground. The per-commit mechanics live in §2's c1/c4/c5
addenda; this is the module-level contract.

**Meshes are shim-owned and immutable.** `mesh_add` copies the four
input arrays into slot-owned storage on the way in (the caller may free
its arrays the moment it returns — phonon's undocumented copy behavior
is irrelevant), and phonon's static meshes never change after creation.
The engine's answer to MOVING geometry is therefore release +
`mesh_add` at the new position + `scene_commit`: `mesh_release` detaches
(phonon's documented Remove-before-Release order), releases, frees the
copies, and clears the slot; `scene_destroy` sweeps every mesh slot
referencing the scene BEFORE releasing it (a mesh slot can never outlive
its scene's slot under a reused handle). The invalidation claim — "moving
geometry invalidates ONLY the affected audio data" — is pinned on the
deterministic surface (test 229: an untouched mesh's direct readouts are
bit-identical across another mesh's move).

**Sim budgets are parameters, refuse-not-clamp.** c2's `sim_params`
(nine plain values, padding-free 36 B) ARE the quality/path/update
budgets; the defaults are the ADR-15 spike constants (every pre-T4
golden rides on that equality), and the budgets are re-applied every
`sim_commit` (a sim's settings cannot drift from its handle's record).
Out-of-range params are refused, never clamped (the
eng_jolt_character_create shape). The MINIMUM budget — every count at
its validation floor — still occludes (the binary raycast is
budget-independent) and reports the floor dimensions: bounded work,
valid output, at any setting (c5).

**The golden methodology (228's header, binding for T5-T9).** Direct
readouts and IR dimensions are DETERMINISTIC (bit-identical across
runs) → exact asserts (occlusion is binary per §3) or rel 1e-4.
Reverb energies are STOCHASTIC (phonon Monte Carlo; the library exposes
no seed) → default-budget variance is ±90%, the HIGH budget (2000 rays
/ 16 diffuse) converges to ±2–9% → ±50% band goldens with ORDERING
assertions as the backstop. Never band-golden a deterministic surface;
never exact-golden a stochastic one.

**The lifecycle IS the runtime reinit path.** `shutdown` + `init`
recreates the backend with no state surviving; a sample-rate change is
a reinit (the new rate feeds the sim — the readout's `ir_size` follows
it). It is SEQUENTIAL, and that is phonon's constraint, not style:
phonon keeps process-global state that leaks when a second context is
created while one is alive (verified under LSan — concurrent init leaks
72 B, sequential is clean), so the engine runs ONE context at a time.
Backend failures are actionable on both channels (R-AUDIO-13): the
status (`last_status()`, programmatic) and a filtered stderr log sink
(WARNING/ERROR forwarded with a `[steam-audio]` prefix; INFO/DEBUG
dropped as noise — normal operation stays silent).

Tests: 226 (mesh lifetime + conversion), 227 (params + refusals), 228
(propagation fixtures + goldens), 229 (dynamic moves), 230 (reinit +
minimum budget) — each both-shape (the fallback refuses explicitly).

### 13. Ambisonics & baked propagation pipeline (M9-T5 — landed 2027-01-01)

The T5 surface, recorded so T6-T9 build on decided ground. The
per-commit mechanics live in §2's pinned surface and §8's addendum;
this is the module-level contract.

**Ambisonic formats: N3D in-engine, SN3D for interchange.**
`eng_audio_ambisonic_convert` converts planar buffers between N3D /
SN3D / FUMA at the SAME channel count (all three schemes are
(order+1)² at a given order); `num_channels` must be a perfect square
in [1, 25] (MAX_ORDER 4), and the call is refuse-not-clamp. The engine
keeps its data N3D (phonon's native format); SN3D/AmbiX is the
baked-asset interchange; FUMA is B-format.

**Decode: the listener basis rotates a world-fixed field, order ≤ 3.**
`reverb_decode_ex` takes the listener's basis [right(3), up(3),
ahead(3)] — the `set_listener` contract — and the sound field is
WORLD-fixed. The decode ceiling is `ENG_AUDIO_DECODE_MAX_ORDER` 3 /
16 planes: phonon 4.8.1's AmbisonicsDecodeEffect stack-overflows at
order 4 (verified — orders 1/2/3 clean, order 4 crashes regardless of
orientation), so the shim REFUSES order-4 decode buffers, while the
IR/render path handles order 4 fine (`reverb_create` keeps 0..4 —
M9-T8's ambisonic output needs it).

**The bake workflow is engine-built** (ADR-14's no-plugin constraint):
`probe_batch_generate` places a uniform-floor grid over an AABB
(deterministic for a fixed scene + params; the probe RADIUS is
phonon's internal rule — the grid spacing); both bakers
(reflections/pathing) run SYNCHRONOUSLY behind padding-free params
structs with refuse-not-clamp ranges. The phonon 4.8.1 bakers BLOCK
the caller's thread and return VOID — a phonon-side rejection surfaces
only through the log sink — so the shim verifies the layer's data size
after the call and reports INIT_FAILED when no data came out. Progress
sinks into the batch slot (finish pinned 1.0); cancel is per-context,
idle = benign Ok; num_threads 0 = 1 (the deterministic default).

**Stale detection is the hash triple, not paths or timestamps.** The
container carries [scene, material, settings] FNV-1a 64 hashes (the
assets `file_hash` parity); relocation equivalence is byte-identity
(the same state re-saved produces identical bytes — no paths, no
timestamps); a different state is caught by the hash block; any
provided-hash disagreement flags stale.

**Runtime combination: mechanism + coexistence + exact dynamics.**
`sim_add_baked` attaches a (loaded) batch to a simulator — the attach
is committed immediately. The characterized semantics (the c5 probe):
attaching never changes `reflections_outputs` (the sim's own params
govern the IR dimensions); the dynamic direct path is pure raycasting —
the occlusion goldens hold EXACTLY (0.0 blocked / 1.0 clear) with the
batch attached; each `run_reflections` produces ONE consumable IR
generation (render once per run — a render without a fresh run
delivers silence); at fixture scale the baked layer has no measurable
energy effect (phonon 4.8.1 exposes no per-source "requires baked
data" opt-in — consumption is internal; repeat runs drift smoothly
through the attach). R-AUDIO-7 says the runtime "MAY combine" baked
with dynamic occlusion — the engine's duty is the mechanism and the
coexistence goldens, which is what the spike + test 224 pin.

Tests: 231 (ambisonic format + decode rotation, both shapes), 224
(bake commands + the runtime combination, both shapes), the spike
(layout pins, the orchestration battery, the v2 container gates, the
runtime combination — ASan+LSan clean).

### 14. Editor authoring & diagnostics surface (M9-T6 — landed 2027-01-01)

§13 recorded the pipeline contract "so T6-T9 build on decided ground".
T6 is the editor's surface on that ground (editor.goose — Goose-side
only: whole-program compilation excludes it from shipping roots, the
ADR-11 mechanism; the M9-T6 nm audit pins the exclusion — shipping
games carry zero audio/panel symbols, ADR-14's addendum). The
module-level contracts, recorded for T7-T9:

**The mixer writes ride the command ring; the reads batch.** Five flat
scalar write wrappers (set_master_gain/mute, set_bus_gain/mute/solo)
post through the device's ring (post-time bus validation, audio-thread
apply — the rule lives in post_command, one place). The panel's
readback is ONE batched mixer_state(dev) call (master + buses 1..7 +
active_sources + underruns — the panel redraws every frame; a field
straddling an apply reads as a snapshot; dead handles read all-zero).
The underrun reset is deliberately unbound (no ring path; the
read-modify-write races the audio thread's plain-u32 increment — the
monotonic count covers the display). Per-source mixer writes stay out:
a bound voice's gain/pitch are OWNED by the source state (M9-T3's
control-surface sync — the inspector's source path writes them).

**The preview machine is ring-driven with a retirement gate.**
IDLE → POSTED (the PLAY posted) → PLAYING (VoicePlayed pairs the
token) → STOPPING (the STOP posted) → IDLE (voice_active's retirement
gate; the stop-while-posted intent queues). Clip handles carry NO
generation (eng_stream's make_handle), so the leak-freeness proof is
clip-pool exhaustion instead: the bounded 64 slots survive 70
alternating load swaps with every clip loading (test 89). The panel
owns a lazy SILENT device (device_init_silent — the editor never
steals the game's device; a device-less host degrades to the null
backend exactly like the game, R-AUDIO-13). No shell teardown: handles
ride the process's life; tests own device_uninit.

**The debug overlay is a per-visible-frame counter cache.**
aud_dbg_refresh mirrors the backend counters into the Shell every
visible frame: frames_rendered is a snapshot (the worker keeps
counting — the cache is always ≤ the live read); commands_applied /
events_dropped / active_sources / underruns are event-driven (exact
between posts). The test asserts the cache against the same backend
reads — the cache IS the section's display (the "debug overlays match
backend counters" criterion).

**The sim diagnostics run an EMPTY scene by design.** The editor holds
no bakeable geometry (the scene's meshes are asset-table indices —
resolving them into audio meshes is the game's build-time job, M9-T4's
immutable-mesh contract), so the overlay reads the sim's own outputs
(occlusion/distance attenuation/air absorption/directivity;
reflections valid/channels/IR size) at an editable debug source.
Phonon accepts an empty-scene sim (verified before writing the test:
occlusion 1.0 clear, order-1 reflections valid). Lazy ctx + scene +
sim + source on the checkbox; a fallback build degrades to a status
line (R-AUDIO-13). Runs are synchronous on the editor's main thread
(§5's ownership note).

**The bake section manages the container; it does not RUN bakes.**
phonon's bakers block the caller + return void (§13) and Goose has no
thread primitives — a cancel from the editor's thread lands on an idle
context (the benign Ok is the recorded surface; 224 pins the same). The
editor's job is the container's STATE: load/save through the versioned
container (§8 — the swap frees the previously loaded batch; the
version/format gate rejects whole), the save buffer sized from the
loaded container's size + 4096 (the re-serialization is byte-identical
— §13's relocation equivalence; a doubling ladder covers growth, a
final refusal reports rather than truncating), the staleness refresh
gated on a loaded batch (the triple costs a scene serialization), and
the settings form — the form IS the settings, and the settings hash
records it. The staleness triple: scene::save()'s serialization + the
inspector's acoustic material (c2's authoring surface through
material_data) + the form. All three are always provided (a zero never
participates).

Tests: 88 (the panel + persisted settings), 89 (the preview machine +
the pool-exhaustion proof), 90 (the counter cache against the backend
reads, the sim readouts, the container lifecycle + the staleness arc —
fresh → scene edit → stale → restore → fresh, the idle cancel, the
refusals — and the pixel probe with the STALE row drawn), 232 (the
inspector sections). Both shapes wherever the backend splits.

### 15. Demo & integration hardening (M9-T7 — landed 2027-01-02)

T7 is the first program to run the whole pipeline at once — the
`examples/06_audio` demo (moving listener, positional one-shots,
looping ambience, occlusion through walls, material-driven
reflections/reverb, the ambisonic bed, a baked room propagation,
gamepad volume) plus `test/integration/91_audio_trace` (the
deterministic headless trace) and the arch docs + CI gate. The
contracts it settled, recorded for T8-T9:

**The shared-context seam: `device_spatial_attach` publishes the
phonon context; games read it with `spatial_context()`.** The attach
creates the phonon context on the audio worker (the HRTF — the one
expensive, non-thread-safe call, §5) and installs the spatial hook; a
game that called `audio::init()` a second time would violate the
one-context contract (§1). The shim's `eng_spatial_phonon_ctx()` (C)
and the Goose `spatial_context()` expose the attached context instead:
nonzero iff the backend compiled in AND the attach landed. The
discriminator for "may I run propagation" is `spatial_context() != 0`,
NOT `device_spatial_attached` — the attach flag is true in BOTH build
shapes (the phonon HRTF hook, or the engine-pan hook when phonon did
not compile in); only the context distinguishes them.

**Programs riding the shared context own a teardown discipline.** The
shared context belongs to the device's worker and dies at process
exit: a demo/test NEVER calls `audio::shutdown()` on it, and never
destroys the scene/sim hanging off it (no `sim_destroy` exists — they
ride the context's life). What the program DOES destroy, in order:
its reverb/decode handles and its probe batches first (phonon-owned
effects), then `device_uninit` last (joins the worker — no callback
runs after it returns, §5). The trace test pins exactly this order,
ASan-clean.

**The demo's audibility choices (R-AUDIO-15's audible trick).** The
occlusion-scaled gain is `eff = OCCL_FLOOR + (1 - OCCL_FLOOR) * occ`
(OCCL_FLOOR = 0.1): a fully occluded source stays faintly audible
instead of vanishing — the demo's walls muffle, they do not mute.
`source_set` REPLACES the whole state struct (the demo re-sends the
full state every change — the documented contract, not a patch path).
No low-pass on the audible path (phonon's occlusion is a gain scale,
not a filter — a filter would need the reflection path's IRs). The
phonon distance attenuation is NOT applied to the demo's sources
(`sim_run_direct`'s output scales the source; applying phonon's own
distance curve on top would double-attenuate — the demo's room is
small; the choice is recorded, not a limitation).

**The bed-rotation measurement (the c4 correction — pinned, not
assumed).** The order-1 decode's L/R dominance for the demo's field
(W omni + X emitter, 440 Hz sine) was measured against four yaw
bases before the trace asserted anything: identity reads dom=r (energy
ratio ~1.45 — the demo's headless `bed_r`/`bed_l`, exactly); the
camera's 270-degree yaw basis flips it to dom=l (~1.56); the 180-degree
basis keeps the weak r (~1.13) — the earlier "dom=l after 180"
shorthand was WRONG and the trace pins the measured basis. Two further
facts: a broadband pattern INVERTS the 440 Hz sine's ordering
(frequency-dependent HRTF gain — the trace pins the demo's sine
carrier), and a W-only field stays even (~1.006 — the HRTF pair's
symmetry anchor). The decode is deterministic (fixed HRTF database,
no RNG, one Apply from zero state on a fresh handle), so the bands are
byte-stable. No decode-reset API was added: `iplAmbisonicsDecodeEffectReset`
exists in phonon 4.8.1 but the shim does not expose it — fresh handles
are the conservative contract (231's single-Apply semantics), recorded
here so T8-T9 do not re-litigate it.

**Bake selection has no flag; the coexistence goldens ARE the
contract.** phonon 4.8.1 exposes no "using baked data" readout, so the
trace asserts bake selection behaviorally: attach accepted + the
direct-path goldens hold EXACTLY with the baked field attached (the
direct path is pure raycasting — distance attenuation, air absorption,
directivity field-for-field equal; ADR-15 §13), occlusion stays exact,
the reflections shape is unchanged (the sim's params govern, never the
baked layer), and `bake_is_stale == false` with matching hashes. 224
pins the same shape; the trace adds the load/reload round-trip.

**The trace test is shape-independent by construction.** The whole
trace is CPU-only (a silent device + main-thread sim: no Vulkan, no
window, no audio hardware), so there is NO SKIP: both backend shapes
print IDENTICAL stdout against one `expected.txt` (224's contract) and
every host compares it. The shape-dependent assertions (the phonon
context/version pin vs the fallback's zero ids + explicit refusals)
live in `check()`. VoicePlayed events are backend-independent (pushed
by the command apply, never the output backend — the null backend
still fires the data callback after `device_start`, timer-driven
silence), which is why the event-ordering + lifetime part of the trace
runs on both shapes.

**The CI gate greps deterministic fields only.** The demo's
`AUDIO_SUMMARY` line carries `rev_rms` (phonon's reflection IR is
stochastic — no seed API) and `frames=` (the worker's frame counter);
neither is pinned. The gate (`.github/workflows/ci.yml`'s 06_audio
step) greps the deterministic fields: the null-backend degradation
(`backend=null state=running` — the runner has no audio hardware, the
R-AUDIO-13 path), `prop=on`, the binary occlusion goldens
(`occ_shot=0.0` / `occ_amb=1.0` — exact raycasts), `bake=ok`,
`stale=no`, `fmt=ok`.

Tests: 91_audio_trace (the five-part trace; both shapes, identical
stdout). The demo itself is the CI smoke (the step above) + the manual
checklist for the audible half (`docs/checklists/m9-t7-audio-demo.md`
— the real-backend sound, the gamepad volume, the bed rotation by ear,
which no headless run can judge).

## Consequences

- Programs link everywhere: the fallback keeps the fresh-clone job,
  the Windows job (fallback by decision — M9-T8's DLL placement made
  the phonon path opt-in, the CI fetch stays Linux-side), and
  phonon-less machines building and
  running with explicit `NO_BACKEND` degradation instead of link
  failures.
- The rpath-as-library trick is now load-bearing for any future
  non-system shared dependency; recorded here so the next person does
  not "clean it up".
- phonon internals stay unsanitized (prebuilt binary — ADR-14's
  recorded limitation); the ASan job exercises the shim around it.
- Occlusion convention (1 = clear) is now executable documentation:
  the spike's direct-effect test is the record, and M9-T3's golden
  renders assert against it.
- Bake format v1 shipped with a hard version gate; M9-T5's full baker
  landed on container v2 (§8's addendum — the hash block + the load
  lifecycle), and the gate did its job: v1 blobs are VERSION_MISMATCH,
  never misread.
- M9-T2 inherits: worker-thread ownership, log callback wiring,
  miniaudio vendoring per §9, and the null-device test path.

## Verification (M9-T1 spike — `test_audio_spike`, ctest `audio_spike`)

The spike binary branches on `eng_audio_backend()`: the phonon suite
below runs when the fetch is present; the fallback suite (every create
→ `NO_BACKEND`, renders report it, teardowns no-op, no crashes) runs
otherwise — both suites are permanent CI coverage.

Phonon suite (Linux x86-64, gcc, dev preset; re-run under ASan):

- Backend create/destroy: version reported as 4.8.1 (pin gate),
  context + fixture scene (floor + two-sided wall, one material)
  created and released cleanly.
- Occlusion (relational + exact): source behind the wall → occlusion
  **exactly 0.0**; clear line → **exactly 1.0** (raycast is binary).
- Distance attenuation monotonic: 2 m gain > 8 m gain.
- Reflections: IR valid, 4 channels (order 1 → (1+1)²), 96,000 samples
  (2.0 s × 48 kHz); reverb render energy > 0; Ambisonics → binaural
  stereo decode finite.
- Deterministic impulse renders: left-source impulse through **HRTF**
  and **stereo panning** — left-ear energy > right-ear in both, and
  double renders through fresh effect instances are **bit-identical**.
- Direct-effect gain mapping end to end: occlusion 0 → silence;
  occlusion 1 → unity pass-through on the first (exact-gain) frame —
  the executable record of §3, and of the `GainEffect` smoothing note
  in §2.
- Versioned bake: 3-probe batch saved (header magic/format/phonon
  version verified), loaded back with probe count preserved, attached
  to the simulator; foreign container version, foreign phonon version,
  bad magic, and truncated containers all rejected
  (`VERSION_MISMATCH` / `INVALID_ARG`).

Goose module gate (c3 — `test/unit/224_audio`, deterministic stdout):
the module surface on whichever backend compiled in — the pure
surface (material flattening, `to_sim`, apply flags) asserted
everywhere; the phonon branch re-runs the spike's fixture through the
module (exact occlusion 0.0/1.0, monotonic attenuation, IR shape,
reverb energy, fresh-instance gain exactness, L > R with bit-
identical double renders, bake round-trip + version gate); the
fallback branch asserts the degradation (creates refused, `NoBackend`
renders, zero-filled readouts). Both shapes verified: phonon via the
dev tree; fallback via a clean `GOOSE_HOME` with the fetch stashed
(nm-confirmed phonon-free sidecar) — identical stdout on both.

Sanitizer runs (CI's ASan step shape: `-fsanitize=address,undefined`,
`detect_leaks=1`, UBSan `halt_on_error=1`, repo LSan suppressions):

- The first ASan run **caught a real shim bug**: `eng_audio_shutdown`'s
  object sweep clears every live slot — the CTX slot included — and the
  context handle was read *after* the sweep, so `iplContextRelease`
  received NULL and the context (48 + 24 bytes inside phonon) leaked at
  exit. Fixed by capturing the handle before the sweep; the rerun is
  clean (exit 0, no leaks, no UB). This is ADR-14's promise cashed:
  the ASan job covers the engine shim around the prebuilt phonon.
- A staged raw-phonon bisect (scene / sim+run / effects / reverb /
  bake-save+load+`iplSimulatorAddProbeBatch` / mesh-after-scene
  teardown) confirmed phonon itself leaks nothing under these usage
  patterns — and surfaced one phonon API hazard now encoded in the
  shim: wrapping a serialized object's buffer **after** releasing the
  object is a heap-use-after-free inside phonon; `bake_save` therefore
  copies the payload into the caller's buffer before releasing.

### 16. Performance, portability & the release gate (M9-T8 — landed 2027-01-02)

T8 is the release gate: the budgets measured, the platform story told,
the CI fixtures laid, the release notes written. The contracts it
settled, recorded for T9 (the final task — 07_sponza) and the release:

**The budget verdict is a documented measurement, not a CI gate.**
R-AUDIO-16's CPU budget is MET with ~9x headroom (32-voice HRTF render
sum 0.216 ms vs the 2.0 ms budget, 48 kHz, phonon shape); the device
end-to-end runs underruns=0 at N=32. The representative run is recorded
in `docs/perf/m9-t8.md` — the numbers are host-dependent, so there is
NO timing golden (the m7-t2 pattern) and the CI bench step gates
harness health only (compiles + runs + valid JSON with every part
present). Streaming memory is recorded as a COMPUTABLE BOUND (the
pool sizing arithmetic), not an RSS claim — `eng_stream` is C-only,
out of the Goose harness's reach. The audio-thread allocation audit
holds at three layers: the structural grep (no malloc family on the
worker path), `test_bounded_pool`'s runtime proof (the pools serve
every voice without allocating), and the ASan+LSan gate over the six
audio tests. A `--wrap=malloc` runtime test was considered and
REJECTED: machinery over a property already held at three layers.

**The bench harness (`tools/bench/bench_audio.goose`) is standalone
audio** — the 91_audio_trace pattern (no `engine::init`, no Vulkan/
window), so it runs on any host; both backend shapes are reached via
`audio::spatial_context()` (the §15 seam — the phonon parts report
skipped on the fallback shape). Parts: A source-count scaling + the
HRTF budget verdict, B propagation tiers, C bake-vs-runtime, E worker
queue depth, F callback latency, G device end-to-end. Flags go AFTER
`--` (`goose run file.goose -- --json=PATH`).

**Windows DLL placement is a POST_BUILD copy, and the Goose sidecar is
a documented story.** MSVC has no rpath: in the phonon shape every
executable linking `engine_native` bundles `eng_audio.o` and carries
the `phonon.dll` dependency, so the WIN32-guarded block copies
phonon.dll + the GPUUtilities/TrueAudioNext companions (EXISTS-guarded
— absent companions are skipped) beside every test executable
(`$<TARGET_FILE_DIR>` resolves per-config, single- and multi-config).
Two gotchas recorded: `if(TARGET X)` does NOT dereference a bare
variable name (it looks for a target literally named `X` — use
`if(TARGET ${var})`; proven against a minimal project, and the smoke
test caught exactly this in the first draft), and the genex carries the
concrete name the same way. The mechanism was smoke-tested end-to-end
on a scratch dir (the block cannot fire on a Linux host). Goose-built
programs are out of CMake's reach (the sidecar builds in Goose's
package dir): `tools/steamaudio/lib/windows-x64` on PATH or the DLLs
beside the sidecar — the fetch tool prints the hint. The windows CI job
STAYS on the fallback (a 181 MB fetch on every Windows run is the cost
the plan defers — R-NF-6 budgets the core workflow; phonon is the
opt-in fetch). macOS needs no change: the existing rpath branch covers
APPLE, the dylib+bundle pairing is the fetch's job, and the #581
Apple Silicon caveat + workaround stay ADR-14's record.

**The CI fixture gap that mattered was the Linux fallback shape.** The
audit found most of the test criterion already gated (underruns: the
device/mix event paths; leaks: the ASan job; stale bake: the demo
gate's `stale=no` + the bake round-trip; ABI/version mismatch: the
spike's `EXPECTED_PHONON_VERSION` pin + the bake header; docs:
doc_lint). The genuine gap: the fresh-clone job BUILT the fallback
without testing it — step 3c (`ctest -R audio` in the clone's dev
tree) now gates all six audio tests on a clean Linux machine (the
clone carries no `tools/steamaudio` — gitignored, so the build IS the
fallback shape; ~1 s after the native build). The coverage record is
`docs/arch/audio.md`'s "CI coverage" table; "where available" is read
against reality — the runners have no audio hardware, so the
real-device branch of `test_default_init` is the one path CI cannot
take (manual sign-off where a device exists).

**The fallback-shape verification recipe** (re-verified at c4, and the
T7 recipe's correction stands): `mv tools/steamaudio` + reconfigure —
goose only BUILDS, never configures, so a clean-GOOSE_HOME reconfigure
must delete BOTH the cmake cache/pkg dir AND the `goose-configured.txt`
marker — then the audio suite runs 6/6 with the spike on its
`[fallback]` branch; restore + reconfigure returns the `[phonon]`
shape (4.8.1). Both shapes' test binaries pass; the fresh-clone job is
now the continuous Linux-side proof of the fallback shape.

**Release notes are prepared at the gate, completed at closure.**
`docs/release-notes-v0.2.md` carries the backend/license/platform
requirements + the fallback matrix (the test criterion); its Sponza
section, the version bump, and the tag land at T9's closure (the
maintainer's release act — v0.1's tag sits on its release commit).

**Traceability: the R-AUDIO rows stay `planned` through T8.** R-AUDIO-
9/13/14/16 all list M9-T9 in the task column (as do the rest of the
family) — the flip is T9's closure job, not this one's (the M9-T4
precedent).

### 17. The walkable Sponza closure (M9-T9 — landed 2027-01-02)

T9 is the final task of the plan: the §12A integration testbed, built
as six commits (asset pipeline / demo + light rig / walkability /
soundscape / test increment / closure). The contracts it settled:

**The asset path is author-script + fetch, never committed.** The
subset (629 MB: 72 textures × 2 tiers + the geometry bin + provenance)
is authored by `tools/fetch_sponza.py` against Intel's published
package (sha256-pinned; the glTF entry verified verbatim against the
published pin), and CI fetches it on-demand with a cache keyed on the
fetch tool itself — the publish-time edit (`ASSET_URL` + `ASSET_SHA256`
landing in the script) rotates the key, so a stale cache can never
serve the wrong asset. While the v0.2 release asset is unpublished the
demo steps SKIP with a warning, not red: a red CI over an unpublished
asset would block the very pushes that ship it. The re-host itself
(author → upload `sponza-subset.zip` → set URL + SHA256) is the
maintainer's release act, recorded in the script + the guard; the
guard's else branch goes away at publish.

**The demo is a two-tier scene, and the lo tier's WARN is by design.**
The hi tier rides `render::mesh_pipeline_lights_ibl_shadows` with the
recorded light rig — the directional sun + seven warm point lamps at
the glTF's own `KHR_lights_punctual` positions, verbatim. The lo tier
(what headless CI runs, R-DEMO-6) drops to the 1k texture set and
`s.light_budget = 4` — the "dropped 4 light(s)" WARN in lo runs is the
budget working, not a defect. Engine caps were raised for the scene's
shape (meshes 512, textures 128, images 256, draw sets 2048) — the
budgets are recorded at import, not silently absorbed.

**Walkability: band colliders, a conservative filter, the character's
own policy.** The collider set is the human band Y[-0.5, 2.4] baked
from the base meshes (89 prims), with a degenerate-triangle filter
(cross² < 1e-8 — 100× Jolt's own 1e-12, the conservative choice: a
sliver that large is noise, not geometry). The R-DEMO-7 probes drive
`character_move` — the camera's OWN per-frame movement policy — so
what the probes walk is exactly what the player walks.

**The soundscape found a real contract bug: `mat_indices` is
PER-TRIANGLE.** The demo resized the acoustic scene's material ids to
`tris.len / 3` because phonon's `IPLStaticMeshSettings.materialIndices`
is one index per triangle (and the native gate enforces
`mat_indices.len == num_tris`) — the demo had been feeding six ids
per two triangles. `audio.goose`'s mesh_add/mesh_release docstring
examples carried the same wrong shape; both fixed, docs regenerated.
The lesson recorded where the contract lives: the shim's gate is the
source of truth, and docstring examples are contract text too.

**Occlusion is the binary raycast, not a guess.** The recorded occlusion
walk series (occluded at the spawn, clear mid-nave, occluded past the
next bay's column; the bed clear throughout) is phonon's ground truth
via the binary raycast, and the CI verifier pins the EXACT 24-point
series — the structural probe for the GPU-varying path. The design
survey's endpoint-ray estimator put two boundaries a meter off; the
samples-along-the-path estimator agreed. The demo's per-tick
occlusion-scaled gain (floor 0.15 — faint, never silent) is the
integration contract §12A asked for.

**Determinism: the audio half has ZERO render impact.** The golden is
byte-identical across runs with the audio block in (verified twice —
c4/c5 determinism runs), the probes are input-free by construction
(teleport + fixed-step settle: a walk would couple input timing to the
physics, while the teleport's 0.05 m drop is the spawn's own settle
path), and the bands live in BOTH the demo (`PROBE_*` constants) and
the verifier — an independent copy, so a demo-side regression cannot
self-certify. Not pinned (06_audio's convention): `frames=` (the null
backend counts wall-clock) and the zone RMS (phonon's diffuse sampling
varies; the entrance < nave < west ordering is the stable signal).

**Closure: the flip is this commit's job.** All 25 planned rows
(R-AUDIO-1..16 + R-DEMO-1..9) flip to met/met* here (three met*
carries — R-DEMO-2's re-host, R-DEMO-6's GPU-memory numbers,
R-DEMO-8's editor-UI pass — are release-act / host-sign-off items,
each recorded in its row + `docs/checklists/m9-t9-real-gpu.md`). The
release notes' Sponza section + the version bump + the tag land with
the maintainer's release act (v0.1's precedent: the tag sits on the
release commit). With this task the plan is complete: M0..M9, all
milestones exited.