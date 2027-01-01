# M9-T6 c4 · Audio preview — manual checklist

The automated half of M9-T6's preview criteria is deterministic and runs
in CI: `test/integration/89_audio_preview` covers the machine end-to-end
on the silent null backend (select -> load, POSTED -> PLAYING pairing
via VoicePlayed, natural-end and stop retirement, the loop voice, the
stop-while-posted queue, the busy refusals, and the leak-free pairing
proven by clip-pool exhaustion) and the pixel probe. This checklist
covers what those cannot: **the preview sound itself** on a real
output — the clip actually audible through the mixer's levels (the
criterion's heart: R-AUDIO-12's "preview path without requiring a game
rebuild"), the transport feel at real frame rates, and the picker
against a real project tree.

**Reference commit:** the `M9-T6 (4/6):` commit (`git log -1` must show
it or later).

## Prerequisites

| What | Notes |
|---|---|
| Linux/macOS/Windows with a display | the GLFW backend needs one (X11/Wayland/Cocoa/Win32) |
| Speakers/headphones (or a null-backend tolerance) | the real backend's output is the point; on a device-less host the null backend stays silent — the state line still moves, and the checks below that need sound are marked (sound) |
| Goose v2026.6+ | on PATH; `goose run` builds the sidecar (the first build is slow) |
| A `.wav` under the project's asset root | e.g. `test/fixtures/audio/click.wav` (mono 0.25 s @ 48 kHz); the picker lists `.wav` files under the Browser panel's root |
| A mouse | the combo + the transport buttons |

## Steps

### 1. Get the code

```sh
git checkout <M9-T6 (4/6) commit>
goose run examples/05_game/game.goose -- --editor
```

The editor opens; **View → Audio** ticks the panel on (it starts
hidden — the floating-window precedent).

### 2. The panel's shape

- [ ] The Audio panel shows three sections: **Device** (backend/state/
      rate/period/counters), **Mixer** (master + buses 1..7), and
      **Preview** (the new section between Mixer and Settings).
- [ ] On a device-less host the Device section reads `backend: null
      (silent — see log)` and the startup log carries the R-AUDIO-13
      degradation line; with hardware, `backend: real`. Either way the
      Preview section behaves the same (the null backend is
      timer-paced — the machine's state line is the observable).

### 3. The picker + the transport (sound)

- [ ] The **Clip** combo lists the `.wav` files under the Browser
      panel's root (default `assets`); the preview label shows the
      selection. Set the Browser root to the directory holding your
      `.wav` (e.g. `test/fixtures/audio`) and re-open the combo — the
      list follows the root. No `.wav` under the root: the row reads
      `(no .wav files under the browser root)`.
- [ ] Select `click.wav` and click **Play** (sound): the click is
      audible once — the state line moves `posted` -> `playing` ->
      (after the clip runs out, ~0.25 s) `idle`. (sound)
- [ ] Tick **Loop**, **Play** (sound): the click repeats every 0.25 s
      until **Stop**; the state stays `playing`. **Stop**: the loop
      ends within a period or two, state `idle`. (sound)
- [ ] Click **Play** then **Stop** in the same instant: at most a
      short blip (the stop queues behind the pairing — the state
      reaches `idle` without a second press).
- [ ] With a voice `playing`, click the combo's other entry: nothing
      swaps (the console carries `WARN editor: audio preview: stop the
      current voice before switching clips`); **Play** likewise
      refuses (`busy — stop the current voice first`). Stop, then the
      swap lands.

### 4. The mixer is the control surface (the criterion's heart, sound)

- [ ] **Play** a looping clip, then drag **Master Gain** to 0: the
      sound goes silent within a period or two (the write rides the
      command ring like every mixer control). Drag it back up: the
      sound returns.
- [ ] **Master Mute** / a bus row's **Mute**/**Solo**: same audible
      effect — the preview rides the panel device's mixer, so every
      edit in the Mixer section is what you hear. (sound)
- [ ] **Save Audio Settings** (with a profile set — the root seeds the
      game's name), reload the editor, **Load Audio Settings**: the
      levels restore and the preview plays at the restored levels
      (sound).

### 5. The dock

- [ ] Drag the Audio window around / dock it beside another panel;
      close and re-open it (View menu) — its position is remembered
      (the ini round-trip, R-EDIT-13). The window floats by default.
- [ ] Hide the panel mid-loop (untick **View → Audio**): the voice
      keeps playing (the device rides the process's life) but the
      machine stops draining — re-tick: the state line re-syncs within
      a frame or two (the event-ring backlog is bounded, R-AUDIO-13).

## Sign-off

All boxes checked on a real display with sound => M9-T6 c4's manual
criteria pass. A preview that posts but never sounds (with `backend:
real`), a mixer edit the preview ignores, a swap that lands mid-play,
or a state line stuck off `idle` after the voice is gone is a FAIL —
file it against the `M9-T6 (4/6):` commit.
