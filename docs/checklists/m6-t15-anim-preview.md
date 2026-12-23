# M6-T15 · Animation preview panel — manual checklist

The automated half of M6-T15's test criteria is deterministic and runs in
CI: `test/unit/214_anim_preview` covers the evaluation contract (scrub
to t -> `playback_pose` == the `anim::pose_at` reference bit-exactly) and
the enumeration/control backend, and `test/integration/87_anim_panel`
covers the panel's dock + draw, the control plumbing end-to-end, and the
pixel probe. This checklist covers what those cannot: **the preview
picture itself** on a real display — the skinned character actually
moving in the mini-viewport, the scrub/playback feel at real frame
rates, and the state-machine list's readability.

**Reference commit:** the `M6-T15:` commit (`git log -1` must show it or later).

## Prerequisites

| What | Notes |
|---|---|
| Linux/macOS/Windows with a display | the GLFW backend needs one (X11/Wayland/Cocoa/Win32) |
| Vulkan loader + a driver | the preview renders through the skin pipeline; without one the panels still draw (the checks below need the picture) |
| Goose v2026.6+ | on PATH; `goose run` builds the sidecar (the first build is slow) |
| A mouse | the timeline/speed drags + the combos |

## Steps

### 1. Get the code

```sh
git checkout <M6-T15 commit>
goose run examples/05_game/game.goose -- --editor
```

The editor opens; the View menu carries the **Animation** checkbox
(below Keybinds). The panel starts hidden.

### 2. The rig + the preview image (the criterion's heart)

- [ ] Tick **View → Animation**: the panel shows the **Skeleton** combo
      (`Rig` — char.glb's skin name) and the **Clip** combo (`Walk`,
      selected — the first clip seeds the panel), the transport row
      (**Play** + **Stop**), the **Timeline** drag at 0, `t = 0.00 /
      2.00 s`, the **Speed** drag at 1.00, the **Loop** combo (`Once`),
      and `state: stopped`.
- [ ] The preview image appears below the selects: the skinned quad
      (white, lit from +Z) in the 256x256 mini-viewport, framed from a
      slightly-elevated front view. (No image = the rig/chain build
      failed — the startup log carries a `WARN: anim preview mesh
      upload failed` line; file it.)
- [ ] Click **Play**: the quad's Spine/Head bones animate — the Walk
      clip's 2-second cycle loops per the **Loop** combo (default
      `Once`: the pose holds at the end, `state: stopped` once the
      playhead reaches 2.00). The Timeline drag follows the playhead
      while playing.
- [ ] Set **Loop** to `Wrap`: **Play** again — the cycle restarts
      seamlessly at 0 and keeps going. `PingPong`: the heading flips
      at each end (the state line grows `(reverse)` when the speed is
      negative or the heading is backward).
- [ ] Click **Stop**: the playhead jumps back to 0, `state: stopped`,
      the preview shows the bind-ish start pose.

### 3. The scrub (the unit contract, by hand)

- [ ] **Pause** (or stop), then drag the **Timeline**: the quad's pose
      tracks the drag — at `t = 0.50` the Spine is lifted (the Walk
      clip's mid key), at `t = 1.00` it's home, at `t = 1.618` the
      Head is mid-rotation. Drag past either end: the playhead clamps
      (the drag never leaves 0..2.00).
- [ ] Drag **Speed** to 2.50 and **Play**: the cycle runs ~2.5x
      (the timeline crosses 2.00 in ~0.8 s of wall time). Speed 0.25:
      a slow-mo walk. Negative speed (drag left of 0): the cycle
      plays backward and the state line reads `(reverse)`.

### 4. The state-machine list (R-EDIT-8's linear view)

- [ ] The panel's bottom section lists the machine's states:
      `> Walk  (Walk)  t=0.00` — the `>` marks the current state (the
      entry, state 0), the clip name in parens, the state clock after
      it. (`no state machine` = the root didn't hand one over — in
      05_game that means the rig build failed; see step 2.)
- [ ] The graph editor is v1.1 per R-EDIT-8 — the list IS the v1
      deliverable; anything richer is out of scope here.

### 5. The dock

- [ ] Drag the Animation window around / dock it beside another panel;
      close and re-open it (View menu) — its position is remembered
      (the ini round-trip, R-EDIT-13). The window floats by default.
- [ ] Hide the panel (untick **View → Animation**): the preview chain
      stops drawing (the texture zeroes — no cost while hidden); re-
      tick: the image returns within a frame or two (the one-frame-
      stale precedent — the same as the Materials preview).

## Sign-off

All boxes checked on a real display => M6-T15's manual criteria pass.
A preview that stays black while the controls run, a scrub that drifts
from the pose the unit test pins, or a transport button that desyncs
from `state:` is a FAIL — file it against the `M6-T15:` commit.
