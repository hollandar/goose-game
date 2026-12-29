# M7-T4 · Packaging & release — record

M7-T4's work items and the verification this task ran. The task turns
the repo into a package: a version/tag scheme, a release script that
produces engine + sample-game archives, install instructions in two
forms (path and git import), and the test criterion — "fresh-clone
build follows README exactly; `goose build examples/05_game` works from
clean cache" — scripted (`tools/verify_fresh_clone.py`) and wired into
CI (`.github/workflows/ci.yml` job `fresh-clone`).

## Prerequisite commit: committed SPIR-V (`ca66b77`)

The git-import form (`import engine from "github.com/...@v0.1";`) made
Goose fetch the repo at the tag and compile it as-is — but
`render.goose`'s 29 `embed_file` calls read `shaders/spv/*.spv` at
*consumer* compile time, and `spv/` was gitignored (ADR-02 / DESIGN
§8.3). Every git-imported package would have failed to compile, and
consumers have no `build_shaders.py` step (that is this repo's dev
flow; the sidecar only builds the C target).

Fix (own commit, before the release machinery):

| Change | Detail |
|---|---|
| `.gitignore` | `shaders/spv/` no longer ignored — 28 modules / 204 KB, committed |
| `tools/build_shaders.py --check` | byte-verifies every committed `.spv` against the regeneration; fails on stale extras (a renamed-pass leftover would otherwise ship) and on missing/differing files |
| ADR-02 Amendment 2 + DESIGN §8.3 | decision change recorded; `render_bindings.goose` stays the human-diffable surface, the bytes are machine-verified |
| `tools/meta_test.py` | new fast-tier case `shader-spv-drift` (11th): injects a stale `shaders/spv/zz_meta_test.spv`, the gate must reject it; harness grows `extra_files` |

Safety: slangc is sha256-pinned and outputs were verified
byte-identical across full rebuilds (2026-12-25). The strengthened
gate also closes a real gap: before, a `.slang` edit that left the
binding tables unchanged passed the drift gate while the committed
tree silently carried old SPIR-V.

## What the task adds

| Piece | File(s) | Notes |
|---|---|---|
| Release script | `tools/release.py` | version from `eng_core.h`; clean-tree check; gates (shader drift, doc-lint, API docs); `dist/goose-engine-v<maj>.<min>.{tar.gz,zip}` + `dist/goose-sample-game-v...` + `SHA256SUMS`; prints exact tag/push + install lines. Never tags/pushes itself. |
| Fresh-clone verification | `tools/verify_fresh_clone.py` | the test criterion, scripted: clone → shaders → native preset build → demo run → clean-`GOOSE_HOME` `goose build examples/05_game` → path-import game; `--git-import URL@REF` mode for the git form (clean `GOOSE_HOME`); per-step + total wall time (R-NF-6 budget annotated, not gated — FetchContent network variance) |
| CI job | `.github/workflows/ci.yml` (`fresh-clone`) | same apt deps as the linux job; Goose toolchain cached, **build caches deliberately not** (the job IS the clean-machine proof); git-import step gated on `git ls-remote --tags origin v0.1`, hard from the first release push |
| Release preset | `CMakePresets.json` | `release` (Release, GLFW+Vulkan ON, tests OFF) — DESIGN §7 documented it; the preset existed only in prose |
| Sidecar fix | `engine.build` | `cmake_options = ["ENGINE_BUILD_TESTS=OFF"]` — the packaged engine ships without `test/native/`; without this the consumer's wrapper configure fails (found by verification, below) |
| Install instructions | `README.md` | git import (pinned tag) + path import (extract `engine/`) + self-contained sample archive + "Releases" section (tag scheme, release cut, commit-pin for reproducibility) |
| Ignore | `.gitignore` | `dist/` |

## Verification record (2026-12-25)

All runs against committed state (the fresh-clone script clones, so
uncommitted work is correctly invisible to it).

| Check | Result |
|---|---|
| Fresh-clone walkthrough (`verify_fresh_clone.py`, steps 1–6) | **PASS — 396s total** (R-NF-6 budget 600s) |
| — clone → shaders (+`--check`) → `cmake --preset dev` build | 0.2s / 19.2s / 49.3s |
| — `goose run examples/00_triangle` (golden.ppm lands) | 154.4s |
| — **`goose build examples/05_game` from CLEAN `GOOSE_HOME`** (spec criterion) | 159.9s, exe beside the root file |
| — path-import game outside the repo | 0.6s (wrapper content-keyed cache hit) |
| Git-import mechanics (`--git-import file://<bare>@<tag>`, clean `GOOSE_HOME`) | **PASS — 163s**; Goose accepts `file://` git URLs, so the fetch-and-build path is proven before the real tag exists |
| Engine archive payload | 95 files; extracted + path-imported game **builds** (350K exe) — payload self-contained |
| Sample archive | `goose check` OK; full `goose run` from the extracted tree: **`SAMPLE_HASH f5c63c87f8e8f487`** = committed `golden_hash.txt`, 601 frames, WON |
| `SHA256SUMS` | `sha256sum -c` all OK |
| `release` preset | configures clean |
| Repo gates | doc_lint 782/782 · `gen_api --check` up to date · `goose check` 05_game OK · meta-test fast 9/9 PROVEN (with the prerequisite commit) |

### Bugs verification found (all fixed — 1–4 before commit, 5 via amend)

The point of scripting the criterion: each of these would have shipped
broken install instructions.

1. **`engine.build` missing `ENGINE_BUILD_TESTS=OFF`** — the packaged
   engine ships without `test/native/`, but CMakeLists referenced it
   unconditionally when the option was ON → consumer configure failed
   ("No SOURCES given to target: test_jolt_debug"). Fixed in the
   sidecar; repo test builds use the presets and are unaffected.
2. **Sample archive lacked the engine** — `stage_sample` promised a
   self-contained tree but didn't copy `engine/` into it.
3. **`embed_file` fixtures not carried** — 05_game embeds
   `../../test/fixtures/gltf/char.glb` (a repo test fixture); the
   release script now resolves every `embed_file` reference and carries
   the file into the sample tree at the same relative path.
4. **Import line missing `github.com/` prefix** (Goose's host form) and
   a wrong archive filename in the printed install line.
5. **Inline gitignore comment broke `dist/`** — gitignore has no inline
   comments; `dist/  # ...` matched nothing (caught by `git status`
   showing `?? dist/`; fixed to a standalone comment line).

## Cutting the release (documented in README "Releases")

```bash
python3 tools/release.py     # gates + dist/ archives + SHA256SUMS + the exact tag commands
git tag -a v0.1 -m "engine v0.1.0"
git push origin main v0.1
```

Tag scheme: `v<major>.<minor>` tracks the minor line (source of truth:
`ENGINE_VERSION_MAJOR/MINOR/PATCH` in `src/include/eng_core.h`); patch
releases move the tag; reproducible builds pin the commit (Goose's
package model allows moving tags).

## Open items

- ~~**License**~~ — resolved 2026-12-25: **MITNC-1.1** ("MIT + No
  Capture", maintainer's call), `LICENSE` at the repo root — the
  verbatim text from [the-shop/mitnc](https://github.com/the-shop/mitnc)
  with `Copyright (c) 2026 Adrian Holland`. MIT-style terms for
  everyone except *Excluded Parties* (the Section 2(a) behavior trigger
  Anthropic/Claude falls under); all rights reserved against them, incl.
  an EU Art. 4(3) TDM opt-out. Source-available, not OSI open source.
  `release.py` ships it inside the engine archive; README's License
  section notes the vendored deps' own permissive licenses (ImGui/Jolt
  MIT, GLFW zlib, stb public domain) and that the license governs the
  project's own work. (History: plain MIT was drafted first the same
  day; the maintainer chose MITNC instead — the license had already
  evolved 1.0 "No Claude" → 1.1 "No Capture" by then.)
- The CI git-import gate stays a `::notice::` (deferred) until `v0.1`
  is on origin; from the first release push it is a hard gate.