# 07_sponza — the walkable PBR showcase

Intel's 2022 Sponza ("Sponza 2022 Scene", Frank Meinl + Anton Kaplanyan,
CC BY 4.0 + Intel's preface) through the full v0.2 stack: the glTF bridge
into the scene container, the recorded light rig, IBL from the sky
fixture's prefiltered cube, cascaded sun shadows, ACES tonemap + FXAA,
exponential fog, and a build -> save -> reload round trip (R-DEMO-8).

The asset subset is fetch-on-demand (R-DEMO-2): `python3
tools/fetch_sponza.py` verifies the published Intel pin and authors the
tree under `tools/sponza/subset/` (2K + 1K texture tiers). Provenance
lives in `tools/sponza/subset/SPONZA-PROVENANCE.md`; the demo prints the
attribution line at startup.

## Run

From the repo root, with the subset present:

    goose run examples/07_sponza/game.goose                  # windowed walk
    goose run examples/07_sponza/game.goose -- --tier=lo     # headless-CI tier
    goose run examples/07_sponza/game.goose -- --frames=30   # cap override

Headless runs use `VK_EXT_headless_surface`, cap at the frame cap, and
save `golden.ppm` from the last frame; a windowless render failure is
fatal so the CI golden gate can never pass on a stale golden.

## Quality tiers

| | `--tier=hi` (default) | `--tier=lo` |
|---|---|---|
| glTF / textures | `NewSponza_Main_glTF_003.gltf`, 2048² | `NewSponza_Main_1k.gltf`, 1024² |
| shadow map / cascades | 1024 / 4 (from config.json) | 512 / 2 |
| light budget | 8 (sun + all seven lamps) | 4 (sun + three nearest) |

`--tier=lo` is R-DEMO-6's reduced headless-CI bundle; it drops the four
farthest lamps (slot order is nearest-spawn-first, so the opening shot
keeps its light). Measured golden histograms (luma 0-255), M9-T9-c3
baseline (the walkable spawn's settled view — see below):

| tier | p50 | p90 | p99 | max |
|---|---|---|---|---|
| lo | 31 | 99 | 230 | 254 |
| hi | 74 | 196 | 246 | 255 |

The c2 baseline (the static opening pose, before collision) read lo
50/162/236/248 and hi 95/206/242/255: the c3 spawn moved the camera 1 m
west onto the ray-probed open floor, so the shot now looks down the nave
instead of at the lamp-lit colonnade 4.2 m up — a deeper, cleaner
framing (the view fan: nothing nearer than ~5 m; the far doors + arches
~10.5 m out), and the nave's roofed interior reads darker than the
colonnade close-up did.

## Scale (R-DEMO-3)

1 glTF unit = 1 meter, Y-up. Measured world bounding box of the base
scene: **36.25 x 19.89 x 23.77 m** (X x Y x Z). The first-floor walkable
surface sits at Y ~ 0; the columns run 3.06 m; the first-floor ceiling
(the gallery slab above the arcade) spans Y [3.0, 5.17]. Collision
(M9-T9's walkability half) matches the visual scale 1:1.

## The recorded light rig (R-DEMO-4)

The glTF's 24 `KHR_lights_punctual` lights are zero-intensity
placeholders (the engine does not parse that extension), so the demo
authors the rig:

* **Sun** — directional, warm white (1.0, 0.95, 0.85), intensity 3.0
  (02_lit's proven value), shadows on, toward `normalize(0.25, 0.8,
  0.55)` — the direction 01_scene's goldens pin.
* **Seven first-floor lamps** — the glTF's own lamp-node positions
  verbatim (x = 10.02 / 6.14 / 2.19 at z = -4.8 / +4.7, plus the
  entrance lamp at 15.62), warm (1.0, 0.62, 0.3), intensity 220, range
  16 m. Sun + 7 = 8 = the shader's budget exactly.

The intensity is the arcade's real scale, not 02_lit's close-up accent
values: mesh_pbr's falloff is 1/d² x a range window, the lamps hang
~2.5 m above the eye line, and Sponza's median stone albedo is 0.18 —
at intensity 15 the lamps would sit ~4x under the IBL ambient and the
interior would read unlit. 220 gives ~0.4 radiance at 5 m (a warm pool
over the ambient), a hot disc under each lamp, and sub-ambient falloff
past ~10 m.

The atrium is roofed, so no direct sun reaches the first floor — that
is physically correct, not a lighting bug; the lamps carry the interior
and the IBL ambient fills the rest. The 2nd-floor gallery lamps stay
out of the rig (the budget; the gallery reads off the corridor's
spill).

## The soundscape (R-DEMO-9, §12A)

The §12A integration testbed, on the repo's audio fixtures (run from the
repo root):

* **The bed** — `clip.wav` looped at the entrance (13, 1.8, 0), 40 m
  max distance: the survey shows it clear of occlusion from the spawn
  and mid-walk, distance-fading as the walker goes deeper.
* **The occluded source** — `clip.wav` looped deep in the south arcade
  at (2.0, 1.5, -3.8), BEHIND the colonnade. The recorded series (the
  demo's headless walk, phonon's binary raycast — the ground truth the
  audible path rides): occluded at the spawn x=11 (the
  `decals_1st_floor` panels interpose), clear x=10..-4, occluded again
  x=-5..-12 where the next bay's column interposes. (The design
  survey's Python probes — clamped Möller-Trumbore, 8 endpoint rays,
  0.42 m limit — put the boundaries a meter off: x=10 occluded, x=-5
  clear. Different estimator, same story.) The per-tick PROP drive
  reads `direct_outputs().occlusion` and scales the source's gain
  (R-AUDIO-15's game-side trick — no low-pass on the audible path; the
  gain floors at 0.15 so the occluded source stays faint, never
  silent).
* **The one-shots** — `click.wav` at the arcade (the E key; the
  headless script's frame-14 twin) and at the entrance (the frame-10
  auto-fire). Both ride entity-bound spatial sources (R-DEMO-8: the
  binds happen BEFORE the round trip's save, so the sources survive
  the reload — the scene file carries slot + generation as-is).
* **The reverb zones** — entrance (13, 1.7, 0), nave (0, 1.7, 0), west
  (-10, 1.7, 0). `AudioSourceState` has no reverb send, so the reverb
  surface is CPU-side by design: a "zone" is a drive's sim-listener
  position — the headless script runs one drive per zone (printing the
  decoded stereo's RMS), the windowed R key drives at the camera's
  nearest zone with the camera's decode basis.
* **The acoustic scene** — the `columns_1stfloor_01..05` +
  `decals_1st_floor` nodes' own world-baked triangles: 11 prims,
  112,246 triangles / 67,574 verts (the demo's own output; the same
  f32 degenerate filter as the collider bake — the design survey's f64
  estimate was ~86k, the extra slivers are where f32 rounding noise
  outran the epsilon, harmless to the ray tracer), no band test — full
  column/panel height for reflections), one authored stone material.
  Verified: this set carries the recorded occlusion series (columns
  alone miss the spawn-side decal occlusion; the full geometry is ~33x
  this set's triangles for the same series).

The headless CI runs the whole path on the null device and prints
`AUDIO_SUMMARY` (the device counters + the propagation readouts:
shots, prop, the final occlusion, the three zone RMS). Deterministic
across runs (verified twice): the walk's occlusion series, the golden,
shots/prop/bed. Not pinned (06_audio's convention): `frames=` (the
null backend counts wall-clock frames) and the zone RMS (phonon's
diffuse sampling varies slightly run to run — informational; the
ordering entrance < nave < west is the stable signal).

## The walkability route (R-DEMO-7's probe input)

The recorded checkpoint route: spawn (11, 0) -> down the nave to the
west end (-12, 0) -> back east along the south arcade. The c3 record
put the south leg at z = -3.5, unprobed; the c4 capsule survey (8 rays
at y = 1.0, 0.42 m limit) found the column rows at z ~ ±2.4..3.5 block
it (7 of 13 sample points within 0.38 m) — the route now runs the
z = -2.0 corridor between the rows, with the diagonal (-12, 0) ->
(-6, -2) probed clear too. All eight CPs verified: flat floor at
Y ~ 0, head clearance, capsule-probe clear end to end.

## The CI gates (R-DEMO-7's probes + the goldens)

The headless lo run is CI-gated by two scripts + the workflow's fetch
guard:

* `tools/verify_sponza_run.py` — parses the run log: the eight PROBE
  lines (R-DEMO-7's checkpoint probes: position + collision state per
  CP — teleport-based, the conservative choice: a walk would couple the
  input timing to the physics; teleport + fixed-step settle is
  input-free and deterministic by construction), the PROBE_DONE tally,
  the AUDIO_SUMMARY deterministic fields (backend/state/prop/shots/bed/
  occ), and the recorded occlusion walk series (exact — phonon's
  binary raycast, bit-identical across runs). The probe bands (5 cm
  drift, y in [-0.10, 0.25], ground = ON_GROUND) live in BOTH the demo
  (PROBE_*) and the script — an independent copy, so a demo-side
  regression cannot self-certify. The measured settle: zero drift at
  every CP, y in [2.7e-6, 0.031] (the west floor sits 3 cm high — the
  band covers it).
* `tools/verify_sponza_golden.py` — the structural golden gate (the
  verify_scene_golden / verify_lit_golden pattern: IBL mips + GGX +
  ACES vary across devices, so the gates carry margins — richness,
  percentile shape, the warm/near-black color signatures, the floor
  band, no blowout — calibrated against the reference golden with
  >= 5x headroom).
* The dirt decals (glTF `alphaMode: BLEND`) are drawn after the opaque
  meshes with alpha blending, and cast no shadows.
* The workflow (`.github/workflows/ci.yml`): the subset is fetched
  on-demand (`fetch_sponza.py --from-asset`, cached, keyed on the fetch
  tool — the publish-time edit rotates the key). While the v0.2 release
  asset is unpublished (ASSET_URL = None), the fetch fails by name and
  the demo steps SKIP with a warning — not red: a red CI over an
  unpublished asset would block the very pushes that ship it. The
  maintainer step (author -> upload -> set URL + SHA256) is recorded in
  the script; at publish time the guard's else branch goes away.

## Files

* `game.goose` — the demo (single file, self-contained).
* `config.json` — the window + render settings (the hi tier's shadow
  bundle; the lo tier overrides in code after the config layers).
* `sponza.scene` — derived, gitignored: the build -> save -> reload
  round-trip artifact (rebuilt byte-identically every run).

The CI gates live in `tools/` (verify_sponza_run.py,
verify_sponza_golden.py — see the section above) and the workflow.