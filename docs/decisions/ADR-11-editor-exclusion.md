# ADR-11: Editor native exclusion from shipping builds — mechanism verified

Status: **Accepted** — 2026-12-24 (task M6-T16, the verification)

Context: R-EDIT-14 ("The editor shall be compilable *out* of a shipping
game build (feature flag), leaving only the runtime"), DESIGN §15.5
(the mechanism claim: ImGui/shim objects live in separate CMake object
libraries inside `engine_native`; unreferenced `eng_imgui_*`/
`eng_slang_*` symbols drop from games that never import the editor) and
PLAN M6-T16 (this task: verify the shipping-game build drops ImGui +
(if shipped) Slang runtime objects — gc-sections/static-lib behavior,
`nm` audit, size diff vs the editor build; document the second-
package/repo fallback if verification fails). The "feature flag" is
Goose's import mechanism itself: whole-program compilation compiles
`editor.goose` only into programs that import it (there is no
preprocessor gate, and none is needed — ADR-01's module model is the
flag).

The audit ran against goose v2026.6 + gcc 15.2.0 on Linux x86_64,
four `goose build` executables (unstripped, -O2): three shipping games
(no `import engine.editor`) and the editor build (05_game). Reproduction
at the bottom.

## Findings (verified)

- **F1 — The exclusion mechanism is archive-member granularity, and it
  works.** Two layers, in order of strength:
  1. **Goose side**: `editor.goose` + `imgui.goose` compile only into
     importing programs; a shipping game's generated C never references
     `eng_imgui_*`, so the linker never pulls the ImGui archive members
     from `libengine_native.a` (static-archive semantics: members are
     pulled on demand). This is the load-bearing layer.
  2. **Native side**: `eng_imgui` is a separate CMake OBJECT library
     (CMakeLists.txt), so its objects are separate archive members —
     layer 1 has something clean to skip. The shims'
     `-ffunction-sections -fdata-sections` + the propagated
     `-Wl,--gc-sections` are the second line of defense for unreferenced
     functions INSIDE pulled objects (they reach the CMake-built tests;
     see F3 for the goose-built gap).
  The audit discriminates: the editor build carries 74 `eng_imgui_*` +
  58 Dear ImGui C++ symbols; all three shipping binaries carry **zero**
  of both (F2).

- **F2 — The `nm` audit: zero editor-native symbols in every shipping
  build.** `nm <bin> | grep -c` over the four binaries:

  | Binary | `eng_imgui_*` | `eng_slang_*` | ImGui C++¹ | any `imgui`² |
  |---|---|---|---|---|
  | 00_triangle (ship) | 0 | 0 | 0 | 5 |
  | 03_anim (ship) | 0 | 0 | 0 | 5 |
  | 04_physics (ship) | 0 | 0 | 0 | 5 |
  | 05_game (editor) | 74 | 0 | 58 | 1204 |

  ¹ mangled `_ZN6ImGui*` / `ImGuiContext` / `GImGui` / `_ZN4ImVector*`.
  ² case-insensitive — the 5 residues in the shipping builds are F3's.
  The plan's literal criterion (zero `eng_imgui_*`/`eng_slang_*`) passes
  on all three shipping binaries; the editor build's counts prove the
  audit would catch a leak.

- **F3 — Residue: 5 harmless bridge stubs ride along; goose's link
  line does NOT carry `--gc-sections`.** The shipping binaries keep
  `eng_render_imgui_draw` / `_grow` / `_pipeline_create` /
  `_pipeline_destroy` + `g_imgui_pipe` (and 19 diagnostic strings — the
  bridge's own error messages + the `ImguiPush_std430` SPIR-V module
  name). They live in `src/render/eng_render.c` — the engine-side
  imgui BRIDGE (pipeline + draw submission, ImGui-agnostic by design,
  ADR-09) — inside the `eng_render` object, which shipping games pull
  for their own render symbols. Archive members are all-or-nothing, and
  goose's link response file (`link-cc.rsp`, built from the CMake file
  API's link closure) carries the target's link LIBRARIES but **not**
  its INTERFACE link options — verified: `-Wl,--gc-sections` reaches
  the CMake-built tests (`build/ci/.../link.txt`) but not the goose-
  built programs. So the stubs survive unstripped. **Harmless, and
  provably so**: they reference no ImGui symbol — had they, the link
  would have failed, since the `eng_imgui` members are never pulled
  (F1). CMakeLists' gc-sections comment now records this verified
  reality; a goose-toolchain fix (options in the closure) would trim
  the stubs too — a few KB, not worth a workaround here.

- **F4 — Gap found and fixed: `goose build` could not link ANY
  physics-using game** (04_physics, 05_game) — pre-existing since M4,
  unrelated to the editor, and blocking this task's editor-build half.
  The goose link uses the C driver (`link-cc.rsp`) with no C++ runtime;
  Jolt's C++ objects (pulled by any physics game) left 39 unique
  undefined symbols — `__cxa_guard_acquire/release`, `operator
  new/delete`, `std::thread`/`iostream`/`locale`/`chrono` (all libstdc++,
  enumerated from the link log). CMake's own executables never hit it:
  the project enables CXX, so CMake links every test through `/usr/bin/
  c++`, which adds the runtime automatically. **Fix**:
  `target_link_libraries(engine_native PUBLIC stdc++)` (guarded
  `NOT MSVC` — its CRT has it built in) — the runtime rides the LINK
  LIBRARY closure the goose rsp does carry, declared after Jolt so the
  closure orders `-lstdc++` after `libJolt.a` (single-pass ld; verified
  in the regenerated rsp). build/ci rebuilds warning-free, ctest 21/21;
  both physics games now build, and the built editor binary's headless
  run reproduces the golden pin exactly (F5).

- **F5 — Sizes (unstripped, -O2, this machine).**

  | Binary | Bytes | Notes |
  |---|---|---|
  | 00_triangle (ship) | 687,304 | minimal runtime |
  | 03_anim (ship) | 1,041,920 | full runtime: render + assets + anim |
  | 04_physics (ship) | 46,390,552 | Jolt dominates (~44 MB, unstripped) |
  | 05_game (editor) | 48,023,888 | editor + physics + game content |

  Editor delta over 04_physics: **+1,633,336 B (~1.6 MB)** — an upper
  bound confounded by game content (05_game's logic ≫ 04_physics'). The
  clean component number: the ImGui objects are **1,853,800 B of the
  2,640,664 B engine archive (70%)** — `eng_imgui.cpp.o` 77 KB +
  `imgui.cpp.o` 814 KB + `imgui_draw` 353 KB + `imgui_tables` 140 KB +
  `imgui_widgets` 469 KB — and F1/F2 prove none of it reaches a
  shipping binary. A release build would strip both (the delta's
  stripped shape is M7-T4's packaging concern).

- **F6 — The Slang half is a structural no-op for v1.** Zero
  `eng_slang_*` symbols in ALL four binaries — there is no Slang
  runtime to exclude: ADR-10 deferred the editor-only Slang shim
  (build-time-only shaders in v1), so no `eng_slang_*` object library
  exists. The plan's "(if shipped)" clause is vacuous until ADR-10's
  v1.1 path lands; its audit extension ("M6-T16's nm audit extends to
  `eng_slang_*`") is this ADR's F2 table shape, ready to re-run.

- **F7 — The dev path (`goose run`) keeps ImGui alive by design — and
  that's fine.** `goose run` JITs through `goose_jit_engine.so`, whose
  generated symbol table (`goose_symbols.c`) names EVERY extern the
  package declares — 142 `eng_imgui_*` references — so the JIT library
  pulls the whole of ImGui regardless of the program. Dev-only
  (milliseconds of build time, a local cache under `~/.goose`); the
  shipping path is `goose build`, which F1/F2 verify. Worth knowing
  before anyone "optimizes" the JIT path.

## Options

1. **Accept the mechanism as-is** — import-gated Goose compilation +
   archive-member granularity; document the F3 residue + the F4 fix;
   no structural change.
2. **Second package/repo for the editor native** (the plan's documented
   fallback) — a separate `engine_editor` package whose sidecar only
   editor-importing programs pull. Stronger isolation (the ImGui
   objects leave `engine_native` entirely), at the cost of a second
   package's wiring (its own CMake project, its FFI surface split from
   `render`'s bridge, two sidecars to keep in step).
3. **Force section-stripping into the goose link** — smuggle
   `-Wl,--gc-sections` through the library closure (a raw flag string
   in `target_link_libraries`). Trims F3's stubs; misuses the API and
   duplicates what build/ci already does properly.

## Decision

**Option 1.** The verification passes on its own terms: zero
`eng_imgui_*`/`eng_slang_*`/ImGui symbols in every shipping build
(F2), the mechanism is understood and load-bearing at the archive layer
(F1), the residue is provably inert (F3), and the one real defect the
audit surfaced — physics games couldn't `goose build` at all (F4) — is
fixed at the source with one closure line. Option 2's isolation buys
nothing measurable today (the editor native is already 100% excluded
from shipping binaries) and costs a package split; it stays the
documented fallback if the mechanism ever breaks (e.g. a goose
toolchain change to `--whole-archive` linking, or ImGui growth making
the editor-build size a shipping concern via a shared runtime).
Option 3's few-KB win doesn't justify the API misuse.

## Consequences

- **R-EDIT-14 verified**; DESIGN §15.5's gc-sections claim corrected to
  the verified mechanism (archive granularity; the flag reaches
  CMake-built consumers only).
- CMakeLists: the `stdc++` closure line (F4) + the corrected
  gc-sections comment. build/ci rebuilt warning-free, ctest 21/21; the
  built editor binary reproduces `SAMPLE_HASH 738661818bf5e46f`
  headless (the golden pin — the fix changes linking, not behavior).
- No `.goose` changes: the Goose suite/golden path is untouched (the
  wrapper's JIT library gains `-lstdc++` as a NEEDED entry — inert).
- The MSVC half (`/Gy` + `/OPT:REF`/`/OPT:ICF`) is untested here
  (Linux/gcc); M7-T6's Windows pass re-runs this audit's shape there.
- M7-T4 (packaging) inherits F5's numbers as the size baseline; a
  stripped release shape is its concern, not this task's.

## Reproduction

```sh
# the four binaries (shipping = no `import engine.editor`):
goose build examples/00_triangle/game.goose -o /tmp/ship_00
goose build examples/03_anim/game.goose     -o /tmp/ship_03
goose build examples/04_physics/game.goose  -o /tmp/ship_04
goose build examples/05_game/game.goose     -o /tmp/editor_05

# the audit (F2's table; the shipping rows must be all-zero except the
# F3 bridge stubs' 5):
for b in /tmp/ship_00 /tmp/ship_03 /tmp/ship_04 /tmp/editor_05; do
  echo "$b: $(nm $b | grep -c eng_imgui_) $(nm $b | grep -c eng_slang_)"
done

# the editor-native cost (F5): the ImGui members vs the whole archive:
ar tv ~/.goose/build/pkg/local/*/gcc-*/cmake/pkg/libengine_native.a | grep -i imgui

# the built binaries run (F4/F5): the editor build headless must print
# the golden pin; cwd matters for the fixture-path examples:
(cd /tmp && /tmp/editor_05 | grep SAMPLE_HASH)   # 738661818bf5e46f
```
