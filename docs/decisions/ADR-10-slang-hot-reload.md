# ADR-10: Slang editor hot-reload — ship it, or build-time-only?

Status: **Accepted** — 2026-12-23 (task M6-T14, the spike)

Context: R-EDIT-7 ("Shader source edits shall recompile live in the
editor via the editor-only Slang runtime (C shim); fallback: restart
the editor (risk §18.9)"), risk §18.9 ("if the shim proves painful,
fall back to build-time-only shaders with editor restart on shader
changes. Decision point: spike in M6"), DESIGN §8.4 (the `eng_slang_*`
shim sketch) and PLAN M6-T14 (this spike: the shim evaluation, the
mtime-watch → recompile → pipeline-swap path, and this ADR). The
spike's questions: **can a running editor recompile `.slang` sources
in-process and swap the pipeline, what does it cost, and is it worth
shipping in v1?**

The probe behind the findings: a ~100-line C++ program against the
pinned Slang 2026.24 Linux x86_64 distribution (the one
`tools/build_shaders.py` fetches; the stale local `tools/slang/` tree —
2026.23.1 — was NOT used), compiling the repo's own passes unmodified
(`shaders/passes/mesh_pbr.slang`, entries `vertMain`/`fragMain`) and
byte-comparing the result against the `slangc` CLI output. The
reproduction sketch is at the bottom.

## Findings (verified)

- **F1 — In-process compilation works, and is byte-exact with three
  CLI behaviors replicated.** Measured (mesh_pbr, warm session):
  global-session creation 166 ms (one-time; the standard module is
  found next to `libslang-compiler.so` in the distribution's
  `lib/slang-standard-module-<ver>/`), session creation ~0 ms,
  `loadModule` ~34 ms, `findAndCheckEntryPoint` ~0.2 ms,
  composite → link → `getEntryPointCode` ~8 ms — **~40 ms per
  recompile** with the session kept alive (the editor's shape). The
  emitted SPIR-V is **byte-identical** to `slangc -target spirv
  -stage <s> -entry <e> -fvk-use-entrypoint-name` for BOTH stages of
  mesh_pbr — but only when the shim replicates three things the CLI
  does by default and the API does not:
    1. `CompilerOptionName::VulkanUseEntryPointName` (= the CLI's
       `-fvk-use-entrypoint-name`). Without it `OpEntryPoint` carries
       the default name "main" instead of the source entry's name —
       a 1-word byte divergence.
    2. `SessionDesc::defaultMatrixLayoutMode =
       SLANG_MATRIX_LAYOUT_COLUMN_MAJOR`. The API's default is
       ROW-major; the CLI's default is column-major. Without the
       override the matrix `OpDecorate` flips ColMajor→RowMajor —
       the same silent layout corruption a build-time/compiler
       mismatch would cause. (Found by the byte-compare, not by
       reading: after aligning F1.1's entry name, the next divergence
       was exactly this decoration.)
    3. Stage-aware entry lookup via `findAndCheckEntryPoint(name,
       stage, ...)`. `findEntryPointByName` only sees
       `[shader("...")]`-attributed entries — only `triangle.slang`
       has those; the other seven passes declare bare functions and
       lean on the CLI's `-stage` flag. The shim would carry the
       pass/stage table `build_shaders.py`'s PASSES already encodes.
  `-D` variants match byte-exactly too (`preprocessorMacros` ≡ the
  CLI's `-D`; verified: fragMain + PBR_IBL ≡ `slangc -DPBR_IBL`), and
  an edit is detectable (the PBR_IBL fragment bytes differ from the
  default's) — the "edit a shader constant" surface R-EDIT-7's test
  criterion names works through the API.
- **F2 — The subprocess alternative is viable but not cheaper overall.**
  `slangc` measures ~250 ms per invocation (mesh_pbr vertex, 3-run
  mean). No headers, no link wiring, no ABI coupling — the CLI is a
  stable interface. But it needs a process-spawn shim (Goose's `os`
  stdlib has neither spawn nor mtime — verified against its surface:
  read/write/list/exists, clocks, args, env, sleep, random — no stat,
  no exec) on top of the watcher plumbing, and the distribution it
  shells out to carries the same ~190 MB runtime payload as F5
  (slangc links the same compiler + LLVM libraries). Cross-platform
  spawn (POSIX `posix_spawn` + Windows `CreateProcess`) is the
  untested half either way.
- **F3 — The build-time loop is already seconds, not minutes.** The
  full pass set is 27 `slangc` invocations (8 passes; counted from
  build_shaders.py's PASSES: mesh_pbr 14, triangle/shadow_depth/
  skybox/post_tonemap/post_fxaa/imgui 2 each, material 1
  reflect-only) × ~250 ms ≈ 7 s. ADR-08's F1 measured the Goose
  rebuild at 1.69 s with no changes. Hot-reload's UX win over
  `build_shaders.py` + rebuild + restart is therefore single-digit
  seconds per iteration — real, but not the minutes-scale pain the
  spike was guarding against.
- **F4 — Reflection drift has no clean v1 guard.**
  `render_bindings.goose` is a BUILD-TIME generated Goose module
  (`tools/gen_reflection.py` from `slangc -reflection-json`; DESIGN
  §8.3) and Goose has no runtime code loading (ADR-08 F2) — a runtime
  recompile cannot regenerate the binding table. A layout-changing
  edit (a new uniform, a grown block — the SHADOWS variant's frame
  block 192 B → 912 B is the repo's own precedent) would silently
  mis-bind descriptors until restart. Constant/body-only edits are
  safe (F1's detectability covers those), but a shipped hot-reload
  without a drift guard is a trap, and the guard (runtime layout
  compare against the startup SPIR-V's decorations, or a committed
  reflection copy) is new data-path design — not a spike artifact.
- **F5 — Packaging: ~190 MB of editor-only runtime payload, plus
  header vendoring and version coupling.** The in-process path needs
  `libslang-compiler.so` 32 MB + `libslang-llvm.so` 146 MB +
  `libslang-glslang` 9.3 MB + rt/module/gfx libs ≈ 190 MB at editor
  runtime (the gitignored per-platform fetch), plus `include/` (16
  files, 932 KB) vendored or fetched for the shim build, plus hard
  version coupling to the pinned slangc (ADR-02's bump discipline).
  The coupling is not hypothetical: this machine's `tools/slang/`
  tree is stale (2026.23.1 vs the 2026.24 pin — the resolver accepts
  any present `bin/slangc`; the `--check` drift gate is what catches
  it). Shipping-game builds stay clean regardless — `engine_native`
  is a static archive, so unreferenced `eng_slang_*` members are
  never pulled (the `eng_imgui` gating precedent, CMakeLists'
  gc-sections note; M6-T16's `nm` audit verifies) — but editor-
  importing binaries (05_game, which imports `editor` unconditionally
  for its `--editor` flag) would need `dlopen`-style lazy loading or
  rpath wiring so a plain run never hard-requires the libraries.
- **F6 — The swap mechanism already exists.** `render::pipeline_create`
  takes SPIR-V slices, `render::pipeline_destroy` exists, and
  `viewport_gpu` owns `pipe_scene`/`pipe_tonemap` as mutable fields —
  the recompile → new-pipeline → swap path needs no renderer change.
  The watcher needs one small shim (`stat`/mtime — `list_dir` exists
  for enumeration) and the browser_poll-style frame-poll pattern.

## Options

1. **Ship in-process hot-reload in v1** — the `eng_slang_*` C++ shim
   over `libslang-compiler` (dlopen'd), the mtime watcher, the
   pipeline swap, and a drift guard. Fastest recompiles (~40 ms, F1),
   byte-exactness proven. Cost: F4's guard design must land FIRST (a
   hot-reload without it is unsafe), plus F5's vendoring/coupling/
   dlopen wiring, plus the Windows re-probe (F1's probe is POSIX).
2. **Ship subprocess hot-reload in v1** — a spawn shim over the
   already-fetched `slangc` (~250 ms, F2) + the same watcher/swap/
   guard plumbing. No headers/ABI coupling; same ~190 MB distribution
   at editor runtime; cross-platform spawn is untested work.
3. **Build-time-only + editor restart in v1** — R-EDIT-7's sanctioned
   fallback ("fallback: restart the editor (risk §18.9)"): shader
   edits go through `tools/build_shaders.py` + rebuild/restart; the
   build-time path (embed_file SPIR-V, generated bindings) is
   unaffected and stays the single source of truth.

## Decision

**Option 3 for v1.** The requirement's fallback clause is in effect:
shader source edits recompile through the build-time path and the
editor restarts. R-EDIT-7's live-preview promise is about MATERIAL
parameters (M6-T8's uniform-driven preview — unaffected); the
shader-source clause carries the fallback explicitly, and risk §18.9
named this exact decision point for this spike.

The reasoning, in the findings' order: the loop is already seconds
(F3), so the UX win is small; the drift problem (F4) has no clean v1
answer and shipping a guard that covers only constant edits — while
layout edits silently corrupt — is the trap the fallback exists to
avoid; the packaging/coupling cost (F5) is real for an editor-only
convenience; and both ship options (1, 2) share the watcher/swap/
guard plumbing, so deferring ships nothing twice.

The spike's value is the de-risking: option 1's hard part (does the
API reproduce the build-time bytes, and at what cost) is now answered
with measurements, and the v1.1 path below is scoped from them.

## v1.1 path (scoped by this spike; NOT v1)

If shader iteration pain proves real post-v1, ship option 1:

- `eng_slang_*` shim (C++ over `libslang-compiler`, dlopen'd so a
  plain run never hard-requires the libraries): replicate F1's three
  CLI behaviors + `-D` passthrough; the fetch keeps `include/` + the
  link libs (or a second fetch); the version pin follows ADR-02's
  bump discipline (the shim links the SAME version the pin names).
- **The drift guard lands with it, first**: either a constants-only
  restriction with a loud console warning on any layout-affecting
  diff, or a runtime layout compare (recompiled reflection vs the
  startup SPIR-V's decorations). Without the guard, hot-reload does
  not ship — F4 is the reason v1 defers.
- Editor: the mtime shim + a browser_poll-style watcher over
  `shaders/passes/*.slang` + the pipeline swap through the existing
  `pipeline_create`/`pipeline_destroy` (F6) + a console status line
  (the M6-T12 panel's surface).
- M6-T16's `nm` audit extends to `eng_slang_*` symbols (its
  "if shipped" clause).
- Windows re-probe before shipping (DLL layout + the standard-module
  discovery next to the compiler library; F1's probe is POSIX-only).

## Consequences

- **No code changes this task** — the spike's deliverable is this ADR
  ("ADR either way"; the "if shipped" test criteria — the constant-edit
  integration test, the editor size-budget check — don't apply).
- The probe lives in `/tmp` (spike ephemera); the reproduction sketch
  below is the v1.1 starting point.
- M6-T16's Slang-exclusion audit becomes a no-op for v1 (no
  `eng_slang_*` symbols exist to exclude); the ImGui half stands.
- Housekeeping noted, not fixed here: build_shaders.py's resolver
  accepts a stale `tools/slang/` tree (no version check — this
  machine's is 2026.23.1 vs the 2026.24 pin); the `--check` drift gate
  is what catches the divergence. A pin-check in the resolver is a
  v1.1 nicety alongside the shim's own version coupling.

## Reproduction sketch (the probe's core; ~100 lines total)

```cpp
// g++ -std=c++17 -I<dist>/include probe.cpp -L<dist>/lib -lslang-compiler
slang::IGlobalSession* gs;  slang::createGlobalSession(&gs);   // 166 ms, once
slang::CompilerOptionEntry opts[1] = {};
opts[0].name = slang::CompilerOptionName::VulkanUseEntryPointName; // F1.1
opts[0].value.intValue0 = 1;
slang::TargetDesc t = {};  t.format = SLANG_SPIRV;
slang::SessionDesc s = {};  s.targets = &t;  s.targetCount = 1;
s.compilerOptionEntries = opts;  s.compilerOptionEntryCount = 1;
s.defaultMatrixLayoutMode = SLANG_MATRIX_LAYOUT_COLUMN_MAJOR;    // F1.2
// s.preprocessorMacros = ...  for the -D variants (F1)
slang::ISession* session;  gs->createSession(s, &session);       // ~0 ms
slang::IModule* m = session->loadModuleFromSource("pass", path, nullptr, &diag); // 34 ms
slang::IEntryPoint* ep;
m->findAndCheckEntryPoint(entry, stage, &ep, &diag);             // F1.3, 0.2 ms
slang::IComponentType* comps[1] = { ep };
slang::IComponentType* composite;  session->createCompositeComponentType(comps, 1, &composite, &diag);
slang::IComponentType* linked;    composite->linkWithOptions(&linked, 0, nullptr, &diag);
slang::IBlob* code;               linked->getEntryPointCode(0, 0, &code, &diag); // ~8 ms
// code->getBufferPointer()/getBufferSize() == the slangc CLI's .spv, byte-for-byte.
```

Gotchas the probe hit (all resolved above, all would bite the shim):
`SLANG_SPIRV` (not `SLANG_TARGET_SPIRV` — that name doesn't exist);
`createSession` takes the desc by const ref; a bare `IEntryPoint`
isn't linkable (`getEntryPointCode` on it asserts inside
slang-ir-link — the composite → link → code flow is required);
`findEntryPointByName` misses stage-less entries (F1.3); and the two
default divergences (F1.1/F1.2) are silent — only the byte-compare
catches them.
