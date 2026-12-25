# Build your first game

A step-by-step tutorial: from an empty directory to a small game with an
ECS world, a system, player input, and a packaged executable. Each step
has a **companion branch** (`tutorial/step-1` … `tutorial/step-5`)
holding the full code at that step; this guide shows the new code and
explains why it looks the way it does. The full sample game
(`examples/05_game`) is the companion *reference* — every step points at
where the same idea lives there, grown up.

```
step 1  engine import + first window        the lifecycle
step 2  the world is data                   scene ECS: entities + transforms
step 3  systems — behavior is code          a spin system in the frame block
step 4  actions — the player connects       input actions: held/pressed
step 5  packaging                           config file + goose build
```

What you end with: a window, three cubes in an ECS world, cube 0 spins
and responds to WASD/arrows + Space, and a standalone executable built
from it. (The window is black — rendering is a pass you bind yourself;
Appendix A shows where that plugs in and which example to copy from.)

## Step 0 — Setup

You need:

- **Goose** on PATH (v2026.6+; install per the
  [Goose site](https://aardappel.github.io/goose/)),
- **git**, **CMake**, and a **C compiler** (`goose toolchain` shows what
  it picks) — the engine's native part builds with CMake on first use.

You are reading this guide inside the engine repo — clone it (you'll
need access; it is currently private):

```bash
git clone https://github.com/hollandar/goose-game
cd goose-game
git checkout tutorial/step-1     # the companion branch for step 1
```

The tutorial game lives at `examples/tutorial/` inside the clone — the
same place every step's companion code lives, so CI can check it. The
engine is imported **by path**: the root file declares the package with
a relative path to the repo root. For your *own* game directory outside
the clone, the only change is that one import line (step 1 explains).

## Step 1 — Engine import + first window

**Goal:** the lifecycle — version → config → init → run → shutdown —
with the engine owning the frame loop.

The whole file (branch `tutorial/step-1`; ~40 lines with comments):

```goose
import engine from "../..";      // the package root, by path

fn main() {
    var v: u8[>..] = [];
    engine::version(v);
    print("engine ", v, " · my first game — step 1");

    var cfg = engine::default_config();
    cfg.title = "My First Game";

    // Graceful: false + a logged reason on failure — exit cleanly.
    guard engine::init(cfg) else { print("engine init failed"); return; }

    // The engine calls THIS block once per rendered frame, until the
    // window closes. dt: scaled, clamped seconds (pause freezes it).
    engine::run() { dt => {
        if engine::frame_count() % 60 == 0 {
            print("frame ", engine::frame_count(), " · dt ", dt);
        }
    } };

    engine::shutdown();
    print("window closed — bye");
}
```

The pieces that matter:

- **One import declares the package.** Only the root file says *where*
  the engine is (`"../.."` here — the repo root beside `examples/`);
  sibling modules (`engine.scene`, `engine.input`, …) are plain imports
  anywhere. Your own game directory: `import engine from
  "../goose-game";` pointing at your clone.
- **Blocks, not registrations.** The engine never calls *into* your code
  through callbacks you register — `run()` calls your block once per
  frame and owns time, events, and the frame boundary (DESIGN §5.1).
- **`guard … else`** — `init` failure is a value, not a trap.

Run it:

```bash
goose run examples/tutorial/game.goose
```

First build fetches/builds the engine's native part (a few minutes);
later builds are cached. **Checkpoint:** a window titled "My First Game"
opens (content undefined — no render pass yet; Appendix A), the terminal
prints a frame line every 60 frames, and closing the window exits with
`bye`. Ctrl-C also works.

**Companion:** `examples/00_triangle` — the same lifecycle, grown with a
render pass, a golden screenshot, and the config/CLI layering.

## Step 2 — The world is data (scene ECS)

**Goal:** spawn the game world as ECS entities and read it back.

New code (branch `tutorial/step-2` adds `import engine.scene;` plus
these functions; `main` grows two lines):

```goose
fn spawn_cube(x: f64, z: f64, s: f64) -> u32 {
    let e = scene::entity_new();
    if e == scene::ENTITY_NONE {
        print("FATAL: entity_new failed"); exit(1);
    }
    var t = scene::Transform { .. };   // defaults: identity transform
    t.pos = vec3<f64> { x, 0.5 * s, z };
    t.scale = vec3<f64> { s, s, s };
    if scene::transform_set(e, t) != 0 {
        print("FATAL: transform_set failed"); exit(1);
    }
    return e;
}

fn build_world() -> u32[>..] {
    var cubes: u32[>..] = [];
    cubes.push(spawn_cube(0.0, 0.0, 1.0));    // cube 0: the player cube
    cubes.push(spawn_cube(2.5, 0.0, 0.5));
    cubes.push(spawn_cube(-2.5, 1.5, 0.75));
    return cubes;
}
```

The concepts:

- **Entities are `u32` handles** — index + generation, so a stale handle
  can never name a live entity; `ENTITY_NONE` (0) is null.
- **Components are plain structs** on the entity: `Transform` is
  pos/rot/scale (+ parent). Set with `scene::transform_set`, read with
  `scene::transform_get` (returns `Transform, bool`).
- **The world is data.** Nothing renders, nothing moves yet — the ECS is
  the single source of truth the rest of the game reads and writes.

In `main`, after `init`: `let cubes = build_world();` and print it with
the file's `print_world` helper. **Checkpoint:** the terminal dumps
`world: 3 entity(s)` + each cube's pos/scale.

**Companion:** `examples/01_scene` — the same ECS fed from a `.scene`
file (`scene::load`) instead of code; `docs/arch/scene.md` — the
architecture (handles, components, parent chains).

## Step 3 — Systems: behavior is code

**Goal:** the first system — every cube spins around Y — called from the
frame block.

New code (branch `tutorial/step-3`):

```goose
fn spin_system(cubes: const u32[:], angles: f64[>..]&, dt: f64) {
    var i: i64 = 0;
    while i < cubes.len {
        angles[i] = angles[i] + dt * (0.5 + 0.25 * i);  // i widens to f64
        var t, ok = scene::transform_get(cubes[i]);
        if ok {
            // A Y-axis rotation as a quaternion: (0, sin(a/2), 0, cos(a/2)).
            let h = angles[i] * 0.5;
            t.rot = quat<f64> { 0.0, sin(h), 0.0, cos(h) };
            scene::transform_set(cubes[i], t);
        }
        i = i + 1;
    }
    scene::world_update();  // refresh cached world matrices after the edits
}
```

…called from the run block, with the system's scratch state (`angles`,
one per cube) set up beside it:

```goose
    engine::run() { dt => {
        spin_system(cubes, angles, dt);
        spin_t = spin_t + dt;
        if spin_t >= 1.0 {
            spin_t = spin_t - 1.0;
            print("spin: cube 0 at ", angles[0], " rad");
        }
        // …
    } };
```

The concepts:

- **A system is a plain function over world data.** The block calls it;
  there is no registry, no scheduling — composition is just code
  (DESIGN §5.1). Big games split the block into systems exactly like
  this; `05_game`'s director/character code is the grown-up form.
- **Scratch state lives outside the ECS.** The spin angles are the
  system's own bookkeeping; the ECS stays the source of truth for the
  world itself.
- **`angles: f64[>..]&`** — a resizable array passed *by reference* (the
  engine's out-parameter pattern, `scene.goose`'s `store_set` et al.),
  so the updates persist across frames. Scalars use the same `&`
  (`imgui.goose`'s `drag_float`).
- **`scene::world_update()`** after transform edits — children and world
  matrices read through `world_transform_get` stay cached otherwise.

**Checkpoint:** `spin: cube 0 at … rad` once a second, growing.

**Companion:** `examples/04_physics` — systems over a physics world
(fixed-step `physics::tick` the engine advances *before* your block);
`docs/arch/scene.md` for the transform cascade.

## Step 4 — Actions: the player connects

**Goal:** semantic input actions — bindings as data — driving the player
cube (held: move; pressed: hop).

New code (branch `tutorial/step-4` adds `import engine.input;`):

```goose
fn setup_input() {
    input::reset();
    let left = input::action_define("move_left", false);
    // … right, fwd, back, jump …
    if left == 0 || /* … */ { print("FATAL: action_define failed"); exit(1); }
    // bind_default(action, source, code, mods) — WASD + arrows.
    if input::bind_default(left, input::SRC_KEY, input::KEY_A, 0) != 0
            || /* … the other eight binds … */ {
        print("FATAL: bind_default failed"); exit(1);
    }
}
```

…read in the block, once per frame after `input::update()`:

```goose
    engine::run() { dt => {
        // Snapshot this frame's input state (the engine pumped events
        // before the block; update() scatters them into the table).
        input::update();

        var speed = 3.0 * dt;
        var dx = 0.0;
        var dz = 0.0;
        input::when_held("move_left") { dx = dx - speed; };
        input::when_held("move_right") { dx = dx + speed; };
        input::when_held("move_forward") { dz = dz - speed; };
        input::when_held("move_back") { dz = dz + speed; };
        if dx != 0.0 || dz != 0.0 { move_system(cubes[0], dx, dz); }

        input::when_pressed("jump") { hop_t = 0.0; print("jump!"); };
        hop_system(cubes[0], player_y, hop_t, dt);
        // …
    } };
```

The concepts:

- **Actions are semantic names** (`"move_left"`), bindings are data
  (`bind_default`). Remapping — or a gamepad layer — never touches the
  loop. `05_game`'s `setup_input` is the full form: it also puts
  gameplay actions in a `game` **context**, so a menu pushing its own
  context silences them for free.
- **The frame contract:** `input::update()` once per frame, after the
  engine's pump, before any query. Queries never mutate the snapshot —
  any number of systems may read it.
- **`when_held` / `when_pressed`** are block sugar over `action_state`
  (held / pressed-edge / released / value — the full state is there when
  you need it, e.g. axis accumulation).
- **Edges vs. holds:** movement accumulates held state into ONE
  world-space delta per frame (one `transform_set`, not four); the jump
  is a pressed *edge* starting a transient the `hop_system` rides out —
  the shape of any timed effect.

**Checkpoint:** WASD/arrows move cube 0 (it keeps spinning while it
moves); Space hops it in an arc and prints `jump!`.

**Companion:** `examples/05_game` `setup_input` (contexts, mouse
actions, the pause/slow-mo hooks); `docs/arch/input.md`.

## Step 5 — Packaging: config file + build

**Goal:** the config layering and the standalone executable.

`examples/tutorial/config.json` (new in this step):

```json
{
  "window": { "title": "My First Game (step 5)", "width": 1280, "height": 720 }
}
```

…and one line in `main`, over the code defaults:

```goose
    var cfg = engine::default_config();
    cfg.title = "My First Game";
    engine::load_config_file(cfg, "examples/tutorial/config.json");
```

The concepts:

- **Layering is always defaults → file → CLI** (`engine::config_apply_args`,
  see `00_triangle`). The file wins over code defaults; a missing file
  leaves the defaults standing — the game never hard-fails on config.
- **Paths are CWD-relative** — run the tutorial from the repo root
  (every example does; `05_game`'s asset paths work the same way).

Build the executable and run it:

```bash
goose build examples/tutorial/game.goose
./examples/tutorial/game        # from the repo root
```

`goose build` compiles the whole program to C, builds the package's
native part with CMake (cached after the first time), and links an
executable beside the root file — that exe is your game: no Goose
needed to run it. **Checkpoint:** the window title now comes from the
file ("My First Game (step 5)").

**Ship it:** the README's
[Releases](README.md#releases) section covers the engine's version/tag
scheme and the release archives; your game ships the same way — the exe
plus whatever assets it loads. For the engine dependency in *your*
project, the README's "Using the engine from your own game" covers the
git-import form (pinned tag/commit) alongside the path form this
tutorial used.

**Companion:** `examples/05_game` — config + CLI + bindings files, the
whole startup stack; `docs/arch/engine.md` — the config layering.

## Appendix A — Making it visible

The tutorial's window is black on purpose: this engine hands you the
lifecycle, the ECS, and input — **rendering is a render pass you bind
yourself**, and the pass machinery is a story of its own. Where to look,
in order of growing completeness:

| Example | What it adds |
|---|---|
| `examples/00_triangle` | the minimal pass: clear color + one triangle (~25 lines of glue: `render_pass_create` → `triangle_pipeline` → per-frame `begin_pass`/`bind_pipeline`/`bind_uniform`/`draw`/`end_pass`) |
| `examples/02_lit` | the `mesh_pbr` path: mesh upload, materials, a light, shadows |
| `examples/04_physics` | many meshes drawn from ECS/physics state each frame |
| `examples/05_game` | the full game: PBR + IBL + shadows, the editor panels, the profiler |

The plug-in point is inside your run block — `00_triangle`'s block is
the template. Architecture: `docs/arch/render.md`; the pass/binding
tables are generated (`render_bindings.goose`, drift-gated).

## Appendix B — Where next

- **Authored scenes:** `scene::load` from `.scene` files (`01_scene`).
- **Physics:** the fixed-step accumulator the engine runs before your
  block; `physics::tick` + Jolt bodies (`04_physics`,
  `docs/arch/physics.md`).
- **Animation:** skeleton/clip playback (`03_anim`, `docs/arch/anim.md`).
- **Tooling:** the ImGui editor panels, keybinds, animation preview
  (`05_game`, `docs/arch/editor.md`); the CPU profiler (`docs/api`).
- **The API itself:** `docs/api/` — every public function, documented
  with runnable examples (the same doc convention this guide's code
  follows).

## Verifying this tutorial

```bash
python3 tools/verify_tutorial.py
```

checks out each companion branch into a throwaway worktree and runs
`goose check` + `goose build` on the step's game — the PLAN's test
criterion ("each step's branch builds"), scripted. The guide itself is
meant to be executed end-to-end by a fresh reviewer against those
branches; the checklists record (`docs/checklists/`) who did and when.