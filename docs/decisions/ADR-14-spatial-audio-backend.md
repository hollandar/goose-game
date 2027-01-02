# ADR-14: Spatial audio backend — Steam Audio 4.8.1 verified; miniaudio device layer

Status: **Accepted** — 2026-12-29 (task M8-T2, PLAN.md)

## Context

M8-T2 defines the v0.2 spatial-audio surface: evaluate
ValveSoftware/steam-audio as the backend candidate — the maintainer's
pick, chosen for its cross-platform support and simple API — and take
the backend decision. REQUIREMENTS §12A already drafts R-AUDIO-1..14
assuming Steam Audio; §18.10 lists the backend/licensing as an open
risk ("M9-T1 must pin the supported Steam Audio version, verify the
Apache-2.0 core distribution and platform binaries, and define the
fallback behavior if the backend is unavailable"). This ADR is that
verification and that decision. Middleware (FMOD/Wwise) is out of
scope per the task text.

## Verified claims (2026-12-29, against upstream)

| Claim (§18.10 / M8 record) | Verdict | Evidence |
|---|---|---|
| Apache-2.0 license | **verified** | LICENSE.md: "licensed under the Apache License 2.0" |
| Cross-platform support | **verified, with gaps** | README: Windows (32/64), Linux (32/64), macOS, Android (armv7/arm64/x86/x64), iOS; macOS arm64 since v4.1.4. **Linux ARM64 not listed** — moot for R-NF-5 (primary is x86-64 Linux; CI is Linux-first + Windows best-effort, no macOS job) |
| Simple API | **verified for spatialization** | phonon C API (iplContext/iplSource/iplListener/effects/baker); the bake surface exists in the core C API (`iplPathBakerBake`, probe batches — Programmer's Guide), no Unity/Unreal plugin dependence. **Device output, asset decoding, and threading are not included** (§18.10 was right) — engine responsibilities |
| Maintenance status | **verified, uneven** | v4.8.1 published 2026-02-11 (latest release). #426 (macOS build failure) closed next-day by a Valve dev; but #581 (ARM64 HRTF phase, one-line fix offered by the reporter) open since 2026-10-07, ~3 months, unfixed in the official zip and on master |
| Integration into the shim model | **verified** | Prebuilt per-platform zip (181,171,027 bytes, sha256 `4a0aa5ec…d5449` — pinnable like the slangc fetch); `extern "C"` shim (the Jolt pattern); library name `phonon` (observed paths: `lib/osx/libphonon`, `lib/windows-x64/phonon.lib`+`.dll`). Source builds pull flatbuffers/zlib/libmysofa/pffft (+ optional x86-only IPP) and Embree v2.17.2 (#380 reports Apple Silicon trouble) — the prebuilt avoids all of it |

## Caveats found (with teeth)

1. **#581 — ARM64 bilinear HRTF phase wrap broken** (open; official
   4.8.1 zip and master): the NEON `float4::round` does not round, so
   `wrapPhase` pins every interpolated HRTF bin to ±π — interaural
   time delays collapse to zero and sounds centre/hollow on Apple
   Silicon. x86-64 is unaffected (the SSE path rounds correctly). The
   reporter's one-instruction fix (`vrndnq_f32`) sits unmerged ~3
   months. Workaround (reporter-verified): `IPL_HRTFINTERPOLATION_NEAREST`
   with `spatialBlend = 1` keeps correct ITD. Impact: macOS is
   best-effort (R-NF-5) and has no CI job; the workaround is required
   at macOS sign-off and recorded per R-AUDIO-14.
2. **Uneven upstream attention**: build/tooling issues get next-day
   attention (#426); core-math correctness bugs sit (#581). We are a
   downstream consumer with fork rights (Apache-2.0) — hence the
   re-evaluation triggers below.
3. **181 MB prebuilt fetch**: CI-cacheable (ci.yml already caches the
   FetchContent deps and slangc); R-NF-6 compatible — fetched, not
   compiled (phonon is never built from source in our flow); repo
   weight unaffected (not vendored).
4. **Linux ARM64 not listed upstream**: moot for R-NF-5's matrix;
   recorded so nobody assumes otherwise.

## Alternatives considered

1. **OpenAL Soft 1.25.x + hand-rolled occlusion** — the comparison the
   task requires. Healthier dependency: actively maintained (1.25.0
   2025-12-22, 1.25.1 2026-01-20, 1.25.2 in 2026), small, CMake-first,
   builds everywhere (including Linux ARM64 and wasm), with "Null"
   output and wave-writer backends for headless CI (excluded from
   default device enumeration — explicit opt-in). Licensing: code is
   LGPL 2.0+ (shared-link keeps the obligation clean); the default
   HRTF dataset (SADIE II subject D1, University of York) is Apache-2.0;
   custom sets use upstream's MinPHR03 format. Covers: device output
   (WASAPI/DirectSound/CoreAudio/ALSA/JACK/PulseAudio/OSS/… ), HRTF
   binaural spatialization (since 1.14), EFX reverb + occlusion/
   obstruction filtering, and mono/stereo/4/5.1/7.1/HRTF/UHJ/B-Format
   output → R-AUDIO-2/3/4/9/10/11/12/13 are satisfiable. **Does not
   cover**: ray-traced occlusion/obstruction with material
   transmission (a Jolt-raycast + filter approximation — engine code,
   deterministic, but an approximation), early reflections, baked
   propagation (R-AUDIO-7 would defer), ambisonic decode/routing
   (R-AUDIO-8 would shrink to B-Format output), propagation materials.
   Cost of switching: 5 of the 14 drafted requirements rewritten, and
   the M8-T3 Sponza pairing loses its headline (walk-behind-a-wall
   muffling + atrium reflections).
2. **miniaudio as the spatialization backend** — not a candidate: no
   HRTF or propagation (distance attenuation + panning only). Its real
   role here is the device/decode layer (Decision 2).
3. **Raw platform APIs (WASAPI/CoreAudio/ALSA-PipeWire)** — rejected:
   thousands of lines plus a per-platform test matrix for what
   miniaudio already solves.
4. **Middleware (FMOD/Wwise)** — out of scope per the task (proprietary;
   contradicts the engine's open-stack identity).
5. **No verification (ship §12A as drafted)** — rejected: the task
   requires verification, and §18.10 explicitly demands it.

## Decision

1. **Steam Audio 4.8.1 (version-pinned; the release zip's sha256 is
   the fetch pin) is the v0.2 spatialization backend.** The verified
   claims hold for this engine's platform matrix, and it is the only
   candidate that satisfies R-AUDIO-1..14 as drafted — including the
   core-API bake surface and ambisonics — and it is what makes the
   M8-T3 Sponza demo a showcase rather than table stakes.
2. **miniaudio (public domain / MIT-0) is the engine-owned device +
   decode layer.** phonon explicitly does not do device output or
   decoding; miniaudio is the permissive, single-file, no-dependency
   fit (the stb_image/cgltf vendoring precedent), with built-in
   WAV/FLAC/MP3 decoders and a custom-decoder hook (Vorbis via
   stb_vorbis if R-AUDIO-9's stream format demands it). The exact
   decode matrix and the headless test path (miniaudio's null backend
   or OpenAL-Soft-style explicit null device) pin in the M9-T1 spike.
3. **Requirements amended** (REQUIREMENTS.md): §2 stack row (backend
   vs device-layer split); §12A intro (device/decode ownership +
   ADR-14 pointer); R-AUDIO-7 scope clause (bake orchestration is
   engine-built against the C API — M9's riskiest task, slip path
   recorded); R-AUDIO-14 (the documented record lives here); new
   **R-AUDIO-15** (determinism boundary — audio stays off the
   hash path per ADR-13's lesson; gameplay-visible propagation
   queries are same-binary deterministic) and new **R-AUDIO-16**
   (performance budget: ≤ 2 ms CPU/frame for 32 sources, bounded
   queues + explicit overrun policy, headless null-device
   testability). §1 needs no amendment — the task's "audio leaves the
   v1 non-goals" premise is stale: §1's vision already lists spatial
   audio as a covered feature and its non-goals list has no audio
   entry. §18.10 is left as the historical record per the §18.9/
   ADR-10 precedent; the resolution is this ADR.
4. **OpenAL Soft is the recorded fallback stack**, with re-evaluation
   triggers: a #581-class correctness bug on a primary platform;
   upstream dormancy (no release in 12+ months with open core bugs);
   a license change; the M9-T1 spike finding the bake/reflection API
   surface insufficient; or the #581 workaround degrading macOS below
   the best-effort bar. R-AUDIO-1's backend-neutral module + stereo
   fallback is the seam that makes the switch a backend swap, not a
   rewrite — the "API must leave room for it" clause, fulfilled.

## Consequences

- One spatialization dependency (Apache-2.0, prebuilt, 181 MB
  CI-cached fetch) + one vendored single-header device layer
  (PD/MIT-0). No LGPL in the v0.2 stack.
- phonon is unsanitized (prebuilt binary): R-NF-3's ASan/UBSan jobs
  cover the engine shim around it, not phonon internals — recorded as
  a known limitation.
- The ARM64 macOS path requires the #581 workaround (nearest +
  spatialBlend 1) until upstream merges the fix; checked at sign-off
  and re-checked per upstream release (R-AUDIO-14 record).
- Bake orchestration (versioned, relocatable bake data; R-AUDIO-7) is
  engine code — the largest single M9 task after the mixer. Slip
  path: v0.2 ships direct + occluded + reverb, bake lands v0.2.1
  (recorded in the M9 plan; the requirement stands — milestone
  ordering absorbs the risk, the ADR does not waver).
- Audio never touches the determinism contract (R-AUDIO-15): the
  golden-hash gates are unaffected, and gameplay logic that branches
  on occlusion/path state is reproducible (same-binary raycasts are
  deterministic).
- Upstream health is a standing item: checked per milestone (releases
  + issue tracker), triggers in Decision 4.

## Verification plan

- **M9-T1 spike**: pin the exact phonon API surface (context/source/
  listener/effects/baker signatures), the miniaudio decode matrix, and
  the headless test path; validate the 181 MB fetch + sha256 in the
  CI cache pattern (the slangc precedent).
- **Shim tests**: the eng_audio shim builds `-Wall -Werror` (R-NF-3);
  mixer/component unit tests run against a null device.
- **macOS sign-off**: the #581 workaround verified (ITD preserved
  under nearest + spatialBlend 1 on arm64), recorded per R-AUDIO-14.
- **Per-release upstream check**: version-bump decision + caveat
  re-verification against the triggers above.

## Addendum — M9 verification (2027-01-01, tasks M9-T1..M9-T6)

R-AUDIO-14's documented record is completed here with what the M9
implementation verified against the pinned backend. The full technical
record lives in ADR-15 (§2's pinned surface, §8's versioned container,
§13's pipeline contract, §14's editor surface); this addendum is the
R-AUDIO-14 record — backend limitations, correctness caveats with
workarounds, dependency shape, and trigger status.

### Verified in-engine (M9-T1..T6)

- **phonon 4.8.1 (the pinned fetch) behaves as pinned**: the API
  surface matches §2's pin (the spike's layout pins + the orchestration
  battery); the bake pipeline (generate → bake → save v2 → load →
  attach) round-trips with relocation byte-identity (test 224,
  ASan+LSan clean).
- **miniaudio device layer + decode**: the device/decode surface
  (M9-T2) works as designed, and the fallback is real, not theoretical
  (R-AUDIO-13): a device-less host degrades every surface explicitly to
  the silent null backend, and the full audio suite passes identically
  on both shapes (the fallback shape verified with the fetch stashed +
  a clean GOOSE_HOME — the nm-confirmed phonon-free sidecar).
- **No editor-plugin or middleware dependency** (R-AUDIO-14's second
  clause): the engine consumes phonon's C API only (the `ipl*` surface
  through the `eng_audio` shim) — no Steam Audio editor plugins
  (Houdini/Unity/Unreal), no proprietary middleware integrations. The
  bake orchestration is engine code (the Decision's consequence held).
- **Shipping-exclusion audit** (M9-T6's test criterion — the ADR-11
  mechanism applied to audio): four `goose build` executables (the
  ADR-11 reproduction shape, gcc 15.2.0 / Linux x86_64). The three
  shipping games (`00_triangle`, `03_anim`, `04_physics` — no `import
  engine.editor`): **zero** `eng_audio_*` symbols, **zero** editor audio
  panel symbols (`editor_aud_*`/`editor_draw_audio`), **zero**
  `eng_imgui_*` symbols. The editor build (`05_game`): 94 `eng_audio_*`
  + 7 editor audio panel symbols + 76 `eng_imgui_*`. The editor's audio
  diagnostics are Goose-side (editor.goose — whole-program compilation,
  ADR-01/ADR-11's mechanism), and the audio module itself is opt-in: no
  shipping example imports `engine.audio` yet (M9-T7's `06_audio` is the
  first shipping-root audio importer — the engine's audio surface ships
  with it; the editor-only panel symbols stay editor-only by the same
  mechanism).

### Known correctness caveats found in M9 (with workarounds)

All characterized against upstream and guarded in the `eng_audio` shim
(refuse-not-crash) — the shim is the guard layer, and ASan/UBSan covers
it around the prebuilt phonon (the Consequences' limitation held, and
the first ASan run earned its keep: it caught a real shim bug — the
shutdown sweep's context leak — fixed; ADR-15's Verification records
it):

1. **AmbisonicsDecodeEffect stack-overflows at order 4** (orders 1/2/3
   clean): the shim refuses order-4 decode buffers
   (`ENG_AUDIO_DECODE_MAX_ORDER` 3 / 16 planes); the IR/render path
   handles order 4 fine (`reverb_create` keeps 0..4 — the surface
   stays full-range; M9-T8's bench rides the order-1 reverb path of
   the same surface).
2. **reverb_create SEGVs below frame_size 1024** (the convolution
   reflection effect over-reads): the shim refuses — the engine's
   standard frame is ≥ 1024.
3. **reverb_render/decode over-read or SEGV when num_samples <
   frame_size** (the decode effect SEGVs when created with frame ≤
   512): the shim refuses.
4. **The bakers BLOCK the caller's thread and return void** — a
   phonon-side rejection surfaces only through the log sink: the shim
   verifies the layer's data size after the call (INIT_FAILED when no
   data came out). Corollary for the editor surface: with no thread
   primitives in Goose, a cancel from the editor's thread always lands
   on an idle context — the idle-Ok is the recorded surface (ADR-15
   §14).
5. **A batch from iplProbeBatchLoad SEGFAULTS inside
   iplSimulatorRunReflections unless committed first** (fresh batches
   never crash — the caller's probe_add/commit finalizes them):
   bake_load commits the loaded batch before handing it out.
6. **iplProbeBatchSave into a fixed-buffer-wrapped serialized object
   crashes**: the engine never does it — bake_save_ex saves into an
   EMPTY object (phonon allocates, then the shim copies out).
7. **Wrapping a serialized object's buffer after releasing the object
   is a heap-use-after-free inside phonon**: bake_save copies the
   payload into the caller's buffer before releasing.
8. **No per-source "requires baked data" opt-in** (phonon 4.8.1 exposes
   none — baked consumption is internal): at fixture scale the baked
   layer has no measurable energy effect; R-AUDIO-7's "may combine"
   lands as mechanism + coexistence + exact-dynamics goldens (ADR-15
   §13).

### Trigger status (Decision 4)

No trigger has fired. The closest is item 1 — a #581-class correctness
bug (a crash) on a primary platform — but it is characterized, guarded
(refuse-not-crash), and the shipped surface never reaches it: the
engine's decode ceiling is order 3 by design (16 planes cover the
engine's ambisonics), and the order-4 IR/render path is proven clean.
The macOS arm64 #581 workaround record (nearest + spatialBlend 1)
stands as of M8 — re-checked per upstream release (the standing item).
phonon 4.8.1 remains the pinned backend.