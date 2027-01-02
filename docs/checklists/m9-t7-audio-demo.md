# M9-T7 · 06_audio demo — manual checklist

The automated half of M9-T7 is deterministic and runs in CI:
`test/integration/91_audio_trace` covers the pipeline end-to-end on
the silent null backend (the device + the shared-context seam, the
propagation goldens over the shared ctx, the bake selection, the bed
rotation, the event ordering + the resource lifetimes — identical
stdout on BOTH build shapes, one expected.txt, no SKIP), and the CI
step runs `examples/06_audio` headless and greps the AUDIO_SUMMARY
line's deterministic fields (the occlusion goldens, the bake, the
stale check, the format round-trip). This checklist covers what those
cannot: **the demo's sound itself** on a real output — the occlusion
through walls by ear (R-AUDIO-15's audible trick), the bed rotation
across the ears (R-AUDIO-8's listener-basis decode), the binaural
field vs the stereo pair (R-AUDIO-4's seam), the reverb drive, and
the gamepad volume — plus the fallback shapes on a real machine.

**Reference commit:** the `M9-T7 (6/6):` closure commit (`git log -1`
must show it or later; the demo itself landed in c1-c3).

## Prerequisites

| What | Notes |
|---|---|
| Linux/macOS/Windows with a display | the GLFW backend needs one (X11/Wayland/Cocoa/Win32) |
| Headphones preferred | the binaural HRTF path is a stereo pair — speakers collapse the left/right cue; headphones keep it honest. On a device-less host the null backend stays silent — the state lines still move, and the checks below that need sound are marked (sound) |
| Goose v2026.6+ | on PATH; `goose run` builds the sidecar (the first build is slow) |
| Steam Audio fetched (phonon shape) | `python3 tools/fetch_audio.py` (the pinned 4.8.1 prebuilt); without it the demo runs the FALLBACK shape — step 8 covers that shape instead |
| A gamepad (optional) | the analog volume path (RT/LT); the keyboard mirror (PageUp/Down) covers the no-gamepad case |

## Steps

### 1. Get the code + run it

```sh
git checkout <M9-T7 (6/6) commit>
goose run examples/06_audio/game.goose
```

The window opens (spawn (2.5, 1.6, 3.5), facing -z — the 12x12 m room
with the partition at x=-1 and its 2 m doorway at z in [0.5, 2.5]).
Click the window to capture the mouse; ESC releases it.

### 2. The room + the debug trace

- [X] The room renders: floor, four 3 m walls at x/z = ±6, the
      partition with its doorway. The source markers (the one-shot +
      the ambience positions) are visible.
- [X] **F3** toggles the debug trace: the per-frame audio trace lines
      (device state, the propagation readouts) appear in the console;
      F3 again silences them.
- [X] On a device-less host the startup log carries the R-AUDIO-13
      degradation line (`no playback device available; running on the
      silent null backend`) and the demo still runs — every check below
      marked (sound) becomes a state-line check.

### 3. Occlusion through walls (the criterion's heart, sound)

- [X] Press **E** at the spawn: the click is FAINT but AUDIBLE
      (occlusion floor 0.1 — the source sits behind the partition;
      R-AUDIO-15's audible trick: walls muffle, they do not mute).
      (sound)
- [X] Walk through the doorway (z in [0.5, 2.5] at x=-1) toward the
      shot at (-3.5, 1.2, -2.5): as the line of sight clears, the
      click's level RISES within a propagation tick (10 Hz) — the
      occlusion readout moves 0.0 -> 1.0 (binary raycast; the audible
      gain follows smoothly). (sound)
- [X] Walk back behind the partition: the level drops to the floor
      value again. The ambience bed (3.5, 1.5, -3.5 — the spawn's
      side, always clear) stays steady throughout. (sound)
- [X] Press **L**: the looping ambience bed plays (2.0 s stereo
      fixture clip, looping); **L** again stops it within a period or
      two. (sound)

### 4. The reverb drive (sound)

- [X] Press **R**: the reverb drive runs — the reflections sim renders
      (order 1), the tone renders + decodes, and the decoded tail is
      audible over the bed (the console's `reverb: frame=... render=ok
      decode=ok rms=...` line confirms the path; the rms is NOT a
      golden — phonon's reflection IR is stochastic, no seed API).
      (sound)
- [X] The bake ran at startup (the console's bake lines): the
      reflections layer is baked (the CI gate's `bake=ok`), so the
      drive rides the baked field — the direct path stays exact
      (ADR-15 §13).

### 5. The ambisonic bed rotation (R-AUDIO-8, sound)

- [X] Press **N**: the order-1 N3D bed starts (the 440 Hz emitter on
      the world +X channel + the small W omni — deterministic). It
      decodes through the listener's basis and plays as it decodes.
      (sound)
- [X] Stand still facing -z (the spawn orientation): the bed's
      dominance sits on the RIGHT (the emitter is at world +x = the
      listener's right; the headless readout pins dom=r, ratio ~1.45).
      (sound — headphones)
- [X] Turn ~270 degrees (right-hand rule about +y): the dominance
      FLIPS to the LEFT (the measured anchor — the trace pins ~1.56;
      the 180-degree basis keeps the weak right dominance, ADR-15
      §15). (sound — headphones)
- [X] **N** again: the bed stops (windowed).

### 6. Binaural vs stereo (R-AUDIO-4's seam, sound)

- [X] Press **B** (with the bed or the ambience playing): the output
      toggles binaural <-> stereo. Binaural: the HRTF path — the bed
      emitters sit at their ears' sides (front/back/side cues). Stereo:
      the decoded pair without the HRTF convolution — the image
      collapses toward the speakers but the L/R dominance survives.
      The console's summary line's `out=` field follows the toggle.
      (sound — headphones for the binaural half)

### 7. The volume controls

- [X] **PageUp/PageDown**: the master volume ramps (full sweep ~2 s,
      the summary's `gain=` field tracks it). With the bed playing,
      the level follows. (sound)
- [X] Gamepad **RT/LT** (analog, deadzoned 0.25): the same ramp,
      analog-smooth; release returns to neutral. (sound; needs the
      gamepad)
- [X] The mixer readback rides the same command ring as every control
      (ADR-15 §14) — no demo-specific path.

### 8. The fallback shapes (no phonon / no hardware)

- [X] **No phonon** (stash `tools/steamaudio/`, reconfigure + rebuild,
      run): the demo starts with `prop=off` in the summary — the
      audible core (one-shots, ambience, volume) runs on the
      engine-pan hook; no propagation readouts, no bed, no bake
      (the `prop=off`/`bake=skip`/`fmt=skip` fields). The trace test's
      fallback branch passes identically (`run_tests.py --filter
      91_audio_trace`). (sound for the core)
- [X] **No hardware** (device-less host or muted output): the null
      backend — the startup degradation line, `backend=null
      state=running`, the timers keep pace (the frames/cmds counters
      move). Everything else behaves the same.
- [X] **No window** (the CI branch): `goose run examples/06_audio/
      game.goose` headless caps at frame 601 and prints the
      AUDIO_SUMMARY line — the CI gate's exact fields (verified
      against the local run log in c5).

## Sign-off

All boxes checked on a real display with sound => M9-T7's manual
criteria pass. A fully-occluded source that goes SILENT (the floor
is 0.1, not 0), a bed whose dominance never migrates with the basis,
a B toggle the summary ignores, a volume ramp that jumps, or a
fallback-shape run that traps instead of degrading is a FAIL — file
it against the `M9-T7 (6/6):` commit.
