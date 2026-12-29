# ADR-13: Deterministic sim math — pin the sim-path transcendentals

Status: **Accepted** — 2026-12-28 (task M8-T1, PLAN.md)

**Scope amendment (2026-12-29):** ADR-13 remains the deterministic math
contract for the math used by `05_game`'s discrete gameplay hash.
`04_physics` hashes coarse box/plank movement outcomes and checks poses
with tolerances; `05_game` also checks poses with tolerances. Neither
gate requires bit-identical Jolt poses across hosts. The build presets
and `engine.build` no longer set Jolt's `CROSS_PLATFORM_DETERMINISTIC`;
the detmath pin alone does not guarantee identical physics trajectories.
The original exact-pose hash design, predictions and verification plan
below are historical, not the current gate contract.

## Historical context

The golden gates hash simulation state — `PHYS_HASH` (04_physics: the
five dynamic bodies' synced Transforms + the character's feet, FNV-1a
over little-endian f64 bytes) and `SAMPLE_HASH` (05_game, the same
shape plus score/flash) — and compare bit-exactly against committed
`golden_hash.txt` files. The gates flipped green→red→green on
functionally identical code (CI runs 51254673957 / 51943760756 /
52025276863: `c16efdaf` → `5204eb` → `c16efdaf`), and on 2026-12-27
the same `5204eb` draw turned two gates red at once: the weekly
meta-test's `determinism-04` baseline (run 52062677289 — the
injection's teeth intact, the baseline dirty) and the M4 gate on the
tag-move run 52093296926 (docs-only diff). Four hosts produced four
deterministic-per-host hashes (M7-T6 record): Linux `c16efdaf` /
`5204eb`, Windows `5e04f6dd`, macOS `e6985e79`.

**Root cause, proven.** `camera.goose`'s direction vectors
(`forward`/`forward_flat`/`right`/`view`, camera.goose:90-120) use
host libm `sin`/`cos` (Goose stdlib → libm, IFUNC-dispatched per CPU
by glibc). The 04_physics director sets `yaw = PI` at frame 230;
`sin(PI)` is not bit-identically zero across libm implementations, so
`forward_flat`'s wish-velocity input to `physics::character_move`
differs by ~1e-16 — and contact/friction dynamics amplify that over
the remaining 370 frames into a divergent trajectory. The image gates
are structural (wide color-band predicates, verify_physics_golden.py)
and absorb ULP variance; only the bit-exact hash gates flip.

**Full hash-path audit (M8-T1).** Every transcendental call site in
the engine modules and examples was enumerated; the only host-varying
arithmetic feeding either hash is:

- `camera.goose` `sin`/`cos` (:90-91, :99, :108, :119-120) — the
  movement directions and the view matrix;
- `examples/05_game/game.goose` `atan2` — the director's yaw
  steering (:495, :541, :593) and the two initial camera-pitch
  constants (:1322, :1422); all five sites switch, so no host-varying
  `atan2` remains in the file.

Everything else on the path is host-independent: Jolt implements its
own SIMD `Sin`/`Cos`/`ATan2` (`Jolt/Math/Trigonometry.h` exists
precisely because "std::sin etc. are not platform independent and will
lead to non-deterministic simulation" — intrinsic-based, no libm, no
IFUNC); the engine C shims contain zero libm calls; `sqrt`/div/mul/add
are IEEE-754 correctly rounded; the director's `PI` is a constant.
`physics.goose`/`scene.goose`/`sky.goose`/`editor.goose` trig is
debug-draw/render/editor-only — not on the hash path.

## Original decision

**Pin the sim-path transcendentals in a native shim.**

1. New shim `eng_detmath` (`src/core/eng_detmath.c` +
   `src/include/eng_detmath.h`): `eng_detmath_sin` / `eng_detmath_cos`
   / `eng_detmath_atan2`, all f64. Fixed scalar algorithms — Cody-Waite
   3-split range reduction to [-π/4, π/4] with odd/even polynomial
   kernels in Horner form; atan2 via the standard range-reduction +
   atan-polynomial + quadrant assembly with the full C99 special-case
   table. Compiled `-ffp-contract=off` (MSVC's default `/fp:precise`
   does not contract), no fast-math, x86-64 baseline: scalar IEEE-754
   correctly-rounded operations are bit-identical across hosts without
   contraction or fast-math.
2. New Goose module `detmath` (`detmath.goose`, namespace `detmath`):
   the raw `extern fn` bindings are private by convention (doc_lint's
   rule); the typed wrappers `detmath::sin`/`cos`/`atan2` are public
   API — documented + exemplified per R-NF-7.
3. `camera.goose` switches every `sin`/`cos` call site (direction
   vectors + `view`) to `detmath::` — the rendered view and the
   simulated motion then share one bit-identical basis.
4. `examples/05_game/game.goose` switches all five `atan2` call sites
   (three director steering + two initial-pitch constants) to
   `detmath::atan2`.
5. Hash re-pin: **not needed** — and the prediction that the hashes
   would change was wrong in the interesting direction. The pin lands
   on the correctly-rounded bits (glibc's sin/cos are within ~0.55
   ULP of correctly rounded, and the two agree bit-for-bit on every
   angle these scenes actually produce), so both demos reproduce the
   committed goldens bit-for-bit on the reference host — verified
   locally after the switch (`c16efdaf`, `7386618`). The consequence
   is the goal: a variant-B runner now hashes `c16efdaf` like everyone
   else instead of `5204eb`. Should a future host disagree, the golden
   is re-pinned to detmath's bits — the pin, not any libm, is the
   reference. Image goldens need no re-pin (structural).

**Why a C shim and not pure Goose.** Goose's codegen target and FMA-
contraction behaviour are not under the engine's control, and they can
differ per host architecture (ARM's baseline carries FMA; x86-64
baseline does not) — a pure-Goose polynomial would re-open exactly the
window this ADR closes. The shim's FP semantics are pinned by compile
flags, and the shim is the engine's established pattern for
platform-sensitive native code. (05_game needs `atan2` regardless, so
the public API surface exists either way.)

## Alternatives considered

1. **Pure-Goose pinned math in `camera.goose`** — rejected: codegen/FMA
   determinism not controllable from the engine (above).
2. **Quantize the hash input** (truncate positions to ~1e-9 before
   hashing) — rejected: chaotic amplification. A 1-ULP trajectory
   difference grows past 1e-9 over 370 frames of contact/friction
   dynamics; quantization does not survive the chaos, it only hides the
   first few frames.
3. **Split the contract** — same-host determinism gate (run the demo
   twice per job, compare) + a known-variant hash set for the golden
   ("hash ∈ {c16efdaf, 5204eb, …}") — rejected as the primary fix: it
   weakens the gate to set-membership, requires maintenance per new
   libm variant (the set grows with the runner pool), and degrades the
   meta-test baseline the same way. The pin is strictly stronger and
   not materially more expensive. (The same-host double-run check is
   still worth having as a belt-and-braces CI step — noted as
   optional follow-up, not part of this decision's scope.)
4. **Status quo** (documented per-host hashes, gate red on unlucky
   draws) — rejected: two CI gates now broken by the lottery; a
   golden-identity gate whose signal depends on the scheduler is not a
   gate.

## Original consequences (superseded where they promise exact pose hashes)

- One `PHYS_HASH` + one `SAMPLE_HASH` on every host. On x86-64 this is
  guaranteed by construction and proven across runner draws by CI; the
  meta-test `determinism-04` baseline becomes runner-independent (its
  failure mode is eliminated at the root).
- **Cross-arch honesty:** macOS/Windows hashes are *expected* to match
  too (Jolt's trig-free paths for these scenes + IEEE ops), but Goose
  codegen FMA formation on ARM is not pinned by this ADR — cross-arch
  identity is verified at the next manual sign-off, not guaranteed by
  the gate. Documented, not assumed.
- Stdlib `sin`/`cos` remain for non-hash paths (sky, editor, other
  render code) — structural image goldens absorb their ULP variance,
  per R-NF-4 ("render output may vary with GPU").
- Accuracy envelope (measured vs glibc 2.43; ctest-verified in
  test_core): sin/cos ≤ 2 ULP vs the host libm for |x| ≤ 1e5 rad,
  ≤ 3 ULP to 1e7; atan2 ≤ 3 ULP. The engine's angle domain is
  |x| < 1e4 — three orders of magnitude inside. Beyond the envelope
  the output stays deterministic (fixed algorithm, no host input) but
  is no longer contractually accurate; past |x| ≥ ~1.4e19 the int64
  quotient guard returns NaN. Unreachable in practice.
- New public API surface (`detmath::sin`/`cos`/`atan2`) — covered by
  the doc_lint + gen_api gates.
- The M4/M5 gate comments and the verify-tool docstrings that described
  the lottery (or wrongly claimed machine-independence) are corrected
  to describe the pin.

## Original verification plan

The algorithm + constants were validated first in a Python prototype
(IEEE-754 doubles, no FMA — the same op order the shim computes under
`-ffp-contract=off`): ~155k sin/cos points, ~120k atan2 pairs, 17/17
C99 special cases exact. The envelope numbers below are the
prototype's measurements; the C shim is a line-for-line port.

- **ctest** (test_core): `eng_detmath_*` vs the host libm — grid
  sweeps over [-2π, 2π] (5e-4 grid) and ±1e6 (1e3/1e5 grids) plus
  edge values (0, ±π/2, ±π, ±2π, 2^23, 2^24, 1e7, denormals) at
  ≤ 3 ULP; 25k + 5k deterministic-LCG atan2 pairs (±10 and ±1e6
  bands) plus extreme-ratio pairs at ≤ 4 ULP (measured ≤ 3; +1 for
  host-libm variance); the C99 special-case table bit-exact (21 cases
  incl. signed zeros); pinned-value regression net —
  `sin(PI_double) == 1.2246467991473532e-16` (the root-cause bits of
  the lottery; note PI_double ≠ π, so the correctly-rounded value is
  ~1.22e-16, not zero) and `cos(PI_double) == -1`; NaN/±inf contract
  (incl. the int64-quotient guard past |x| ~ 1.4e19); determinism
  self-check (same input twice → identical bits).
- **Local:** full Goose suite + ctest + golden verification (no re-pin
  needed, per Decision item 5) + all demo gates + `meta_test.py` fast
  tier.
- **CI:** the next linux run (any runner draw) must be green on the
  new hashes; a fresh meta-test dispatch must be 9/9.
- **Sign-off:** the next Windows/macOS manual runs record the
  (expected-identical) hashes.
