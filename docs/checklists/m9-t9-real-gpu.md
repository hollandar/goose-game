# M9-T9 · Real-GPU sign-off — `examples/07_sponza`

The manual half of M9-T9's test criteria ("a real-GPU checklist records
frame time, audio callback latency, memory, and asset license
evidence"). CI covers the headless/lavapipe path (the lo tier: run-log
gate + structural golden — `.github/workflows/ci.yml`); this covers the
things CI cannot:

1. **The windowed hi tier on a real GPU + real display** — the full
   2048² texture set, the full shadow bundle, the walkable route on
   real silicon (the FP camera riding the Jolt character through the
   colonnade, the soundscape on a real audio device).
2. **The R-DEMO-6 memory numbers** — GPU memory within R-NF-2's 2 GB
   with margin + the measured texture memory (the lavapipe host cannot
   measure real GPU memory; the budget is recorded at import, the
   numbers land here).
3. **The audio callback latency on a real device** — the R-AUDIO-16
   budget was measured on the null/silent path (docs/perf/m9-t8.md's
   caveat §1, target-class); a real device closes it.
4. **The R-DEMO-8 editor round trip** — open the demo scene in the
   editor, edit, re-save, verify all fields preserved + the audio
   sources survive (the format path + source survival are CI-gated;
   the editor-UI half is this sign-off).
5. **The asset license evidence** — R-DEMO-1's provenance files + the
   release-asset step (the maintainer's release act).

Records accumulate per host: fill in a section, commit it back.

**Reference commit:** the M9-T9 closure commit or later (`git log -1`
must show it; the demo + the gates landed in c1..c6).

## Prerequisites

| What | Notes |
|---|---|
| Linux x64 (or macOS) | the CI-parity path; Windows is the fallback-shape job's domain (ADR-15 §11) |
| A real GPU + Vulkan driver | RADV/NVIDIA/AMD — anything but lavapipe for the memory + frame-time numbers |
| A real audio device | for the callback-latency step (the null backend's latency is meaningless) |
| Goose v2026.6+ | on PATH |
| git, Python ≥ 3.10, CMake ≥ 3.27 | |
| The Sponza subset | `python3 tools/fetch_sponza.py --from-asset` once the release asset is published; until then `--author --zip <path-to-main_sponza.zip>` (Intel's 3.71 GB package — the sha256 pin verifies either way) |

## Steps

### 1. Get the code + the subset

```
git clone https://github.com/hollandar/goose-game.git   # or: git pull
git log -1 --oneline    # the M9-T9 closure commit or later
python3 tools/fetch_sponza.py --from-asset    # or --author --zip PATH
python3 tools/fetch_sponza.py --check         # the tree + manifest hashes
```

### 2. Build

```
cmake --preset dev && cmake --build --preset dev    # or your usual build
goose run examples/07_sponza/game.goose -- --tier=hi --frames=5   # smoke
```

The hi tier is the default (no `--tier` flag needed for the walk —
`--tier=hi` is explicit here for the record).

### 3. The windowed walk (R-DEMO-5's manual half)

```
goose run examples/07_sponza/game.goose -- --tier=hi
```

Walk the recorded route (spawn -> down the nave to the west end ->
back east along the south arcade; WASD + mouse, F toggles
fly/no-clip). Verify by eye + ear:

- [ ] the capsule walks the floor without clipping (the step riser at
      x ~ 11.76 steps cleanly — step_up 0.4);
- [ ] the entrance bed is audible at the spawn and fades down the nave
      (the 40 m window);
- [ ] the arcade one-shot fires on **E** (and the entrance auto-fire
      fired at the start);
- [ ] walking behind the south colonnade, the occluded source drops
      (the gain floors at 0.15 — faint, never silent) and recomes back
      in the clear mid-nave;
- [ ] the listener rides the camera (turning the head turns the sound
      field — binaural on a real device);
- [ ] no FATAL, no validation spam (the windowed run's error path).

### 4. Frame time (R-DEMO-6 / R-NF-1 methodology)

Record the hi tier's frame time at 1080p on the host's GPU (the demo
is NOT R-NF-1's reference scene — the recorded budget is the import
number below; 60 FPS is the target class, the measurement is the
record):

- [ ] hi tier, 1920×1080, standing mid-nave: ____ ms/frame (____ FPS)
- [ ] lo tier, 1280×720: ____ ms/frame (____ FPS)
- [ ] the recorded import budget (README's Scale section): the 3.75M-tri
      base, the lo tier's reduction (1k textures + light_budget 4).

### 5. Memory (R-DEMO-6's carry)

- [ ] GPU memory at steady state (the device's own counter — the
      engine's cumulative device-byte counter is the R-NF-2-honest
      number): ____ MB — within 2 GB with margin: yes/no
- [ ] texture memory (the 72-texture set at the tier's resolution —
      the subset's manifest lists the per-file sizes; the measured
      upload is the record): ____ MB (hi) / ____ MB (lo)

### 6. Audio callback latency (R-AUDIO-16's real-device close)

With a real audio device + the phonon shape fetched
(`tools/steamaudio/` present):

```
goose run tools/bench/bench_audio.goose -- --json=build/bench-real.json
```

The bench's latency part (F) measures the callback latency on whatever
device the host has. Record:

- [ ] callback latency: ____ ms (the budget's target-class caveat —
      docs/perf/m9-t8.md §1 — closes here)
- [ ] the e2e underrun count at the bench's 32-voice part: ____

### 7. The editor round trip (R-DEMO-8's carry)

```
goose run examples/05_game/game.goose   # or the editor path per TUTORIAL.md
```

- [ ] open `examples/07_sponza/sponza.scene` in the editor (the scene
      file exists after any demo run — it is the round-trip artifact);
- [ ] edit (move an entity, tweak a field), re-save;
- [ ] all fields preserved on reload (transforms, components, asset
      refs — the M8-T4 contract);
- [ ] the demo's audio sources survive a demo re-run after the editor
      touched the scene (the binds happen before the save — the slot +
      generation ride the file; a re-run rebinds only on the
      unwritable-scene fallback).

### 8. Asset license evidence (R-DEMO-1)

- [ ] `tools/sponza/subset/SPONZA-PROVENANCE.md` present (attribution:
      Frank Meinl / Intel, "Sponza 2022 Scene", CC BY 4.0 + the
      modifications note);
- [ ] `tools/sponza/subset/credits_license.txt` present (Intel's
      package's own license text — unmodified);
- [ ] `python3 tools/fetch_sponza.py --check` passes (the manifest's
      per-file sha256s);
- [ ] the release-asset step (maintainer, at release): upload
      `tools/sponza/sponza-subset.zip` as a release asset of this repo,
      set `ASSET_URL` + `ASSET_SHA256` in `tools/fetch_sponza.py`, and
      drop the CI guard's else branch (`.github/workflows/ci.yml` —
      the warning step becomes unreachable); the cache key rotates
      automatically (it keys on the fetch tool).

### 9. The headless path on a real driver (the m0-t11 pattern)

```
goose run examples/07_sponza/game.goose -- --tier=lo > run.log
python3 tools/verify_sponza_run.py run.log
python3 tools/verify_sponza_golden.py golden.ppm --width 1280 --height 720
```

- [ ] both gates pass on the host's real driver (the RADV-on-AMD
      confirmation m0-t11 set the pattern with — the headless fallback
      path on real silicon, not CI's lavapipe).

## Records

### Host 1 — (fill in: GPU, driver, CPU, audio device, date)

| Item | Value |
|---|---|
| Frame time hi / lo | ____ / ____ ms |
| GPU memory (steady) | ____ MB |
| Texture memory hi / lo | ____ / ____ MB |
| Audio callback latency | ____ ms |
| Editor round trip | pass / fail |
| License evidence | pass / fail |
| Headless on real driver | pass / fail |
| Signed off | ____ (date, initials) |

Findings accumulate below (the m0-t11 convention — bugs found here get
fixed + recorded in this file).