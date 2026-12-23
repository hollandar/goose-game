# M6-T13 · Keybinding panel — manual capture checklist

The automated half of M6-T13's test criteria is deterministic and runs in
CI: `test/unit/213_keybinds` covers the panel API (the rebind flow, the
conflict restore + flag, the persisted-file update, the capture arm/
poll/cancel, the context list + filter), and `test/integration/86_keybinds`
covers the panel's dock + draw, the capture UX end-to-end through
`shell_frame`, and the pixel probe. This checklist covers what those
cannot: **the feel of the capture-next-input UX** on a real display —
the armed press swallowing its action, the conflict row's visibility,
and the rebind's persistence across a real restart.

**Reference commit:** the `M6-T13:` commit (`git log -1` must show it or later).

## Prerequisites

| What | Notes |
|---|---|
| Linux/macOS/Windows with a display | the GLFW backend needs one (X11/Wayland/Cocoa/Win32) |
| Vulkan loader + a driver | the editor renders; without one the panels still draw (the checks below need the picture) |
| Goose v2026.6+ | on PATH; `goose run` builds the sidecar (the first build is slow) |
| A keyboard + mouse | the capture takes either |

## Steps

### 1. Get the code

```sh
git checkout <M6-T13 commit>
goose run examples/05_game/game.goose -- --editor
```

The editor opens; the View menu carries the **Keybinds** checkbox.

### 2. The list

- [ ] Tick **View → Keybinds**: the panel shows one row per action —
      `move_forward`, `move_back`, `move_left`, `move_right`, `jump`,
      `flashlight` each tagged `[game]`, and `pause` / `slowmo` tagged
      `(always)` (the context-free actions).
- [ ] Each action's bindings are subrows with a readable label
      (`W`, `Up`, `Space`, `Shift` for slowmo…) and a **Rebind** button.
- [ ] The toolbar's **Context** combo lists `All` + `game`; picking
      `game` keeps the `[game]` actions AND the `(always)` ones (the
      ctx_active rule — an always-active action shows in every view);
      picking `All` shows everything.

### 3. The capture (the criterion's heart)

- [ ] Click **Rebind** on `move_forward`'s `W` row: the row's label
      grows `<- press input...` and the toolbar shows
      `press an input to rebind move_forward` + a **Cancel** button.
- [ ] **The swallow:** with the capture still armed, press **P**
      (pause's key): the game does NOT pause — the armed press is
      swallowed at feed time (it never fires the action it is bound
      to). The rebind is then rejected (P is pause's — the red
      conflict row, `W` restored, step 4's log line). Press **J**:
      the capture takes it, the rebind succeeds, the row reads `J`,
      and `move_forward` is gone from `W` (tapping `W` afterwards
      does nothing; `J` moves — while Play is active or the HUD shows
      it).
- [ ] **Cancel:** click **Rebind** again, then **Cancel** — the
      indicator clears and the next press is NOT captured (tap any
      key: nothing changes in the list).

### 4. The conflict (flagged + restored)

- [ ] Click **Rebind** on `move_forward`, press **F** (fire's key):
      the row tints **red** and carries `(conflict — input in use)`;
      the binding is UNCHANGED (still `J` — the old restores); the log
      console (View → Console) carries the conflict line naming the
      holder (`input: bind conflict: key 70 is bound to 'fire' —
      unbind it first`).
- [ ] Rebind `move_forward` onto a free key (e.g. `K`): the red tint
      clears (a successful rebind clears the flag).

### 5. Reset + save (the persistence round-trip)

- [ ] Click **Reset**: the status line reads `defaults restored` and
      every action is back on its default (`W`, `S`, `A`, `D`, `Up`…,
      `F`, `P`, `Shift`).
- [ ] Rebind `move_forward` to `J` again, then click **Save**: the
      status line reads `saved: ~/.config/05_game/bindings.json` (the
      exact path per `$XDG_CONFIG_HOME`).
- [ ] **Restart the editor** (`Ctrl-C`, re-run step 1): `move_forward`
      is on `J` — the game's startup load picked the file up (the
      bundled bindings lose to the user's file, M5-T5's rule).
- [ ] Clean up: `rm ~/.config/05_game/bindings.json` (the defaults
      stand again) — or leave it; the panel's Reset restores the
      session either way.

### 6. The dock

- [ ] Drag the Keybinds window around / dock it beside another panel;
      close and re-open it (View menu) — its position is remembered
      (the ini round-trip, R-EDIT-13). The window floats by default
      (the Stats panel's placement rule).

## Sign-off

All boxes checked on a real display => M6-T13's manual criteria pass.
Anything red-tinted that shouldn't be, a captured press that fires its
action, or a rebind that dies on restart is a FAIL — file it against
the `M6-T13:` commit.
