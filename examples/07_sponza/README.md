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

## Files

* `game.goose` — the demo (single file, self-contained).
* `config.json` — the window + render settings (the hi tier's shadow
  bundle; the lo tier overrides in code after the config layers).
* `sponza.scene` — derived, gitignored: the build -> save -> reload
  round-trip artifact (rebuilt byte-identically every run).