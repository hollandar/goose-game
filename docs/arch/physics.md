# `physics` — architecture

The Jolt world wrapper: body/shape lifecycle, ECS sync, the character
controller, ray/shape casts, constraints and debug shapes.

**Design (authoritative):** [DESIGN.md §13 — physics
design](../../DESIGN.md).
**API:** [docs/api/physics.md](../api/physics.md)

## Key points

- **Shim model**: Jolt is C++ — `eng_jolt_*` exposes opaque `u64`
  handles for System/Memory/World/Body/Shape/Controller/Constraint.
  Startup creates Jolt's system + job system (Jolt's own threads; Goose
  threads are not involved).
- **Ownership split**: the shim owns the Jolt objects; Goose owns the
  *mirrors* (transforms, user-data). `user data = entity id` bridges
  contacts/casts back to the ECS (R-PHY-6/7).
- **Fixed-step sync**: the engine's `run()` accumulator ticks
  `physics::step` at 60 Hz (R-PHY-2); after each step body transforms
  flow into the `Transform` component (dynamic/kinematic), and
  scene → body for teleports/edits. Render interpolates via
  `engine::interp_alpha()`.
- Character controller, casts and constraints are thin wrappers with
  the same graceful conventions (ERR_* codes, no traps).
