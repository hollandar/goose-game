// physics — the Jolt world wrapper: rigid bodies & shapes, ECS sync,
// fixed stepping & interpolation, character controller, ray/shape casts,
// constraints, debug shapes.
// REQUIREMENTS R-PHY-*; DESIGN.md §3/§13.
//
// M4-T4 landed the first substance: the world handle, the RigidBody
// component <-> Jolt body lifecycle (create on body_add, destroy on
// body_remove/world_reset), the per-step sync in both directions
// (body -> Transform for dynamic/kinematic bodies, Transform -> body for
// teleports/edits) and world_reset (R-PHY-9, the editor "stop playing"
// reset). R-PHY-7's contract: one Jolt body per RigidBody component,
// 1:1, with the body handle stored in the component and the pose written
// back to the entity's Transform every sync.
//
// The split of responsibilities (DESIGN §13):
//   - scene owns the RigidBody component (the description + the handle
//     field) and the Transform (the pose). Scene never calls physics.
//   - physics owns the Jolt bodies and the registry that maps them to
//     entities. The bridge id: every created body carries the entity
//     handle as its Jolt user_data.
//   - the games drive the loop: body_add on component add, sync after
//     each world_step, body_remove on component remove, world_reset on
//     stop. M4-T5 wires the fixed-step accumulator into engine::run.
//
// Precision note: Jolt integrates in double, the shim boundary is f32
// (the eng_jolt_* slices), so synced poses carry f32 rounding. M4-T5's
// interpolation may revisit the width.
//
// Parented entities: v0 physics treats the entity's LOCAL Transform as
// the body's world pose — correct for root entities, and the parent
// chain + physics interaction (kinematic platforms carrying riders) is
// later-milestone territory. The sync preserves scale/parent untouched.
namespace physics;

import scene;  // the RigidBody component + Transform (R-PHY-7's storage)
import vec;    // vec3<f64> (gravity)
import engine; // log facade for failure diagnostics (scene's pattern)

/// Module name, for import verification and diagnostics.
fn name() -> u8[:] { "physics" }

// Error codes — scene's convention (negative i32, 0 = success). body_add
// signals failure with a 0 handle (it returns one), so only the entity /
// argument codes appear here; a missing RigidBody component is a logged
// refusal in body_add and a 0 no-op in body_remove.
const ERR_NO_ENTITY: i32 = -1; // stale or unknown entity handle
const ERR_BAD_ARG:   i32 = -3; // bad argument (the shim refused the rotation)

/// Default Jolt pool sizes for physics::world_create — Jolt's own
/// "real project" sample scale (SamplesApp: 65536 pairs / 20480
/// contacts). The pools are capacity limits, not upfront allocations;
/// the shim sizes its per-step scratch from max_contacts, so these
/// values also pin the world's steady memory footprint (~32 MB of
/// scratch + the body/pair pools).
const WORLD_MAX_BODIES:     u32 = 65536;
const WORLD_MAX_BODY_PAIRS: u32 = 65536;
const WORLD_MAX_CONTACTS:   u32 = 20480;

// === Raw shim layer (private) ==================================================
//
// The eng_jolt_* C ABI (src/include/eng_jolt.h): opaque u64 handles, 0 =
// invalid, stale handles are safe no-ops. Float arrays cross as the
// eng_types.h { data, len } slices — Goose `const f32[:]` / `f32[:]`.
// The public API below is the only sanctioned way in.

// Mirrors C's eng_jolt_body_params field-for-field, padding-free (the
// u64 leads at offset 0, every field after is 4 bytes, total 48) — the
// layout contract test_jolt_world.c pins with static_asserts. The
// sentinel values are the shim's "unset" spellings (-1 = derive), which
// is exactly how the scene RigidBody component spells them, so the
// component's fields pass through untouched.
//
// The arrays here MUST be fixed `f32[3]`, never static-capacity
// `f32[..3]`: the latter carries a 1-byte length metadata ahead of the
// elements (reference ch. 5), which would shift every field behind it
// by a byte and corrupt the mirror (verified the hard way — friction
// arrived as 0x333333BF). Goose structs are packed with no padding, so
// a padding-free C layout mirrors exactly.
struct JoltBodyParamsRaw {
    user_data:       u64    = 0,         // the entity-id bridge
    layer:           i32    = -1,        // < 0: derive from motion type
    mass:            f32    = -1.0,      // kg; < 0: density x volume
    density:         f32    = -1.0,      // kg/m^3; < 0: Jolt's 1000
    inertia:         f32[3] = [-1.0, -1.0, -1.0], // < 0: from density
    linear_damping:  f32    = -1.0,      // < 0: Jolt's 0.05
    angular_damping: f32    = -1.0,      // < 0: Jolt's 0.05
    friction:        f32    = -1.0,      // < 0: Jolt's 0.2
    restitution:     f32    = -1.0,      // < 0: Jolt's 0.0
}

extern fn eng_jolt_init() -> u64 = "eng_jolt_init";
extern fn eng_jolt_shutdown() = "eng_jolt_shutdown";
extern fn eng_jolt_world_create(system: u64, max_bodies: u32, max_body_pairs: u32,
                                max_contacts: u32) -> u64 = "eng_jolt_world_create";
extern fn eng_jolt_world_destroy(world: u64) = "eng_jolt_world_destroy";
extern fn eng_jolt_world_set_gravity(world: u64, gravity: const f32[:])
    = "eng_jolt_world_set_gravity";
extern fn eng_jolt_world_step(world: u64, dt: f64) -> i32 = "eng_jolt_world_step";
extern fn eng_jolt_world_body_count(world: u64) -> u32 = "eng_jolt_world_body_count";
extern fn eng_jolt_world_reset(world: u64) = "eng_jolt_world_reset";
extern fn eng_jolt_body_create_box(world: u64, half_extents: const f32[:],
                                   position: const f32[:], motion_type: u32,
                                   params: const JoltBodyParamsRaw&) -> u64
    = "eng_jolt_body_create_box";
extern fn eng_jolt_body_create_sphere(world: u64, radius: f32,
                                      position: const f32[:], motion_type: u32,
                                      params: const JoltBodyParamsRaw&) -> u64
    = "eng_jolt_body_create_sphere";
extern fn eng_jolt_body_create_capsule(world: u64, half_height_of_cylinder: f32,
                                       radius:      f32, position: const f32[:],
                                       motion_type: u32,
                                       params: const JoltBodyParamsRaw&) -> u64
    = "eng_jolt_body_create_capsule";
extern fn eng_jolt_body_set_linear_velocity(world: u64, body: u64,
                                            velocity: const f32[:])
    = "eng_jolt_body_set_linear_velocity";
extern fn eng_jolt_body_set_angular_velocity(world: u64, body: u64,
                                             velocity: const f32[:])
    = "eng_jolt_body_set_angular_velocity";
extern fn eng_jolt_body_set_transform(world: u64, body: u64, position: const f32[:],
                                      rotation: const f32[:]) -> i32
    = "eng_jolt_body_set_transform";
extern fn eng_jolt_body_is_valid(world: u64, body: u64) -> i32
    = "eng_jolt_body_is_valid";
extern fn eng_jolt_body_get_position(world: u64, body: u64, out: f32[:])
    = "eng_jolt_body_get_position";
extern fn eng_jolt_body_get_rotation(world: u64, body: u64, out: f32[:])
    = "eng_jolt_body_get_rotation";
extern fn eng_jolt_body_get_friction(world: u64, body: u64, out: f32&) -> i32
    = "eng_jolt_body_get_friction";
extern fn eng_jolt_body_get_restitution(world: u64, body: u64, out: f32&) -> i32
    = "eng_jolt_body_get_restitution";
extern fn eng_jolt_body_remove(world: u64, body: u64) = "eng_jolt_body_remove";
extern fn eng_jolt_body_destroy(world: u64, body: u64) = "eng_jolt_body_destroy";

// === The registry ================================================================
//
// Every live (world, entity, body, motion) tuple, in creation order.
// The registry is physics' own bookkeeping — the scene components hold
// the description + handle, Jolt holds the simulation; this maps bodies
// back to entities for sync and cleanup. Linear scans are fine at
// editor scale (the shim's live_bodies does the same).

var g_reg_world:  u64[>..] = [];
var g_reg_entity: u32[>..] = [];
var g_reg_body:   u64[>..] = [];
var g_reg_motion: i32[>..] = [];

/// The registry index of (world, entity), or -1 when unregistered.
fn reg_find(world: u64, e: u32) -> i64 {
    var i: i64 = 0;
    while i < g_reg_world.len {
        if g_reg_world[i] == world && g_reg_entity[i] == e { return i; }
        i += 1;
    }
    return -1;
}

/// Drop registry slot `i` (shift the tail down; order beyond creation
/// order does not matter).
fn reg_remove_at(i: i64) {
    var j = i;
    while j + 1 < g_reg_world.len {
        g_reg_world[j] = g_reg_world[j + 1];
        g_reg_entity[j] = g_reg_entity[j + 1];
        g_reg_body[j] = g_reg_body[j + 1];
        g_reg_motion[j] = g_reg_motion[j + 1];
        j += 1;
    }
    g_reg_world.pop();
    g_reg_entity.pop();
    g_reg_body.pop();
    g_reg_motion.pop();
}

/// Zero the component's body field (the handle died with the world /
/// reset; the description survives for a re-add). No-op on a missing
/// entity/component.
fn component_body_clear(e: u32) {
    if !scene::entity_valid(e) { return; }
    if !scene::has_component(e, scene::COMP_RIGID_BODY) { return; }
    var rb, ok = scene::rigid_body_get(e);
    if !ok { return; }
    rb.body = 0;
    scene::rigid_body_set(e, rb);
}

// === Worlds ======================================================================

/// Create a physics world (default filter config, the WORLD_MAX_*
/// pools); initializes the Jolt runtime on first call (idempotent).
/// Returns the world handle, or 0 on failure.
/// Example:
///     let world = physics::world_create();
///     physics::world_set_gravity(world, vec3<f64> { 0.0, -9.81, 0.0 });
fn world_create() -> u64 {
    let sys = eng_jolt_init();
    if sys == 0 {
        engine::log("physics: Jolt init failed", engine::LOG_ERROR, "physics");
        return 0;
    }
    let world = eng_jolt_world_create(sys, WORLD_MAX_BODIES, WORLD_MAX_BODY_PAIRS,
                                      WORLD_MAX_CONTACTS);
    if world == 0 {
        engine::log("physics: world create failed", engine::LOG_ERROR, "physics");
    }
    return world;
}

/// Destroy the world and all its bodies; unregisters its registry
/// entries and zeroes the affected components' body fields. No-op on an
/// invalid handle.
/// Example:
///     physics::world_destroy(world);
fn world_destroy(world: u64) {
    if world == 0 { return; }
    eng_jolt_world_destroy(world);
    var i: i64 = g_reg_world.len - 1;
    while i >= 0 {
        if g_reg_world[i] == world {
            component_body_clear(g_reg_entity[i]);
            reg_remove_at(i);
        }
        i -= 1;
    }
}

/// Tear down the whole physics module: every world, the registry, and
/// the Jolt runtime (engine shutdown; a later world_create re-inits).
/// Safe to call without an active world (tests cycle init/shutdown).
/// Example:
///     physics::shutdown();
fn shutdown() {
    g_reg_world.clear();
    g_reg_entity.clear();
    g_reg_body.clear();
    g_reg_motion.clear();
    eng_jolt_shutdown();
}

/// Set the world's gravity (m/s^2). Jolt's default is (0, -9.81, 0).
/// Example:
///     physics::world_set_gravity(world, vec3<f64> { 0.0, -1.62, 0.0 }); // the Moon
fn world_set_gravity(world: u64, g: vec3<f64>) {
    if world == 0 { return; }
    var gv: f32[3] = [g.x as f32, g.y as f32, g.z as f32];
    eng_jolt_world_set_gravity(world, gv);
}

/// Advance the world by dt seconds (Jolt's Update: broadphase, collision
/// detection, solving, integration). Returns 0 on a clean step, a
/// nonzero Jolt warning bit if a cache was full, -1 on an invalid handle.
/// M4-T5 feeds this from engine's fixed-step accumulator; until then
/// games step it directly (tests do).
/// Example:
///     physics::world_step(world, 1.0 / 60.0);
fn world_step(world: u64, dt: f64) -> i32 {
    return eng_jolt_world_step(world, dt);
}

/// Number of bodies alive in the world (the reset/leak gate: after
/// world_reset this is 0). 0 on an invalid handle.
/// Example:
///     assert(physics::world_body_count(world) == 3);
fn world_body_count(world: u64) -> u32 {
    return eng_jolt_world_body_count(world);
}

/// Destroy every body in the world (R-PHY-9 — the editor "stop playing"
/// / level-restart reset) and unregister it: the registry loses the
/// world's entries and the affected components' body fields go back to 0
/// (descriptions survive; body_add re-creates). The world itself
/// survives (gravity, filters, pools). No-op on an invalid handle.
/// Example:
///     physics::world_reset(world);
fn world_reset(world: u64) {
    if world == 0 { return; }
    eng_jolt_world_reset(world);
    var i: i64 = g_reg_world.len - 1;
    while i >= 0 {
        if g_reg_world[i] == world {
            component_body_clear(g_reg_entity[i]);
            reg_remove_at(i);
        }
        i -= 1;
    }
}

// === Bodies =========================================================================

/// Create (or re-claim) the Jolt body for `e`'s RigidBody component:
/// shape/mass/friction/restitution/layer from the component, pose from
/// the entity's Transform (required — a body without one is refused),
/// the entity handle as the Jolt user_data. The handle is written back
/// into the component and registered for sync; a second call on an
/// entity whose body is still valid returns it unchanged (idempotent).
/// Changing shape/mass/motion later: body_remove, re-set the component,
/// body_add again. Returns the body handle, or 0 on failure (logged:
/// missing component/Transform, bad geometry, pool full).
/// Example:
///     scene::rigid_body_set(e, scene::RigidBody {
///         shape: scene::SHAPE_SPHERE, dims: vec3<f64> { 0.5, 0.0, 0.0 } });
///     let body = physics::body_add(world, e);
fn body_add(world: u64, e: u32) -> u64 {
    if world == 0 || !scene::entity_valid(e) {
        engine::log("physics: body_add on an invalid entity/world",
                    engine::LOG_ERROR, "physics");
        return 0;
    }
    let rb, has = scene::rigid_body_get(e);
    if !has {
        engine::log("physics: body_add without a RigidBody component",
                    engine::LOG_ERROR, "physics");
        return 0;
    }
    // Idempotent: a live body already backs this component.
    if rb.body != 0 && eng_jolt_body_is_valid(world, rb.body) == 1 {
        return rb.body;
    }
    let t, has_t = scene::transform_get(e);
    if !has_t {
        engine::log("physics: body_add without a Transform", engine::LOG_ERROR,
                    "physics");
        return 0;
    }

    var p = JoltBodyParamsRaw { .. }; // every field at its "unset" sentinel
    p.user_data = e;                  // the entity-id bridge (R-PHY-7)
    p.mass = rb.mass as f32;          // the component's sentinels are the
    p.friction = rb.friction as f32;  // shim's sentinels: pass through
    p.restitution = rb.restitution as f32;
    p.layer = rb.layer;

    var pos:  f32[3] = [t.pos.x as f32, t.pos.y as f32, t.pos.z as f32];
    var dims: f32[3] = [rb.dims.x as f32, rb.dims.y as f32, rb.dims.z as f32];
    let motion = rb.motion as u32; // scene's MOTION_* == the shim's constants

    var handle: u64 = 0;
    if rb.shape == scene::SHAPE_BOX {
        handle = eng_jolt_body_create_box(world, dims, pos, motion, p);
    } else if rb.shape == scene::SHAPE_SPHERE {
        handle = eng_jolt_body_create_sphere(world, rb.dims.x as f32, pos, motion, p);
    } else if rb.shape == scene::SHAPE_CAPSULE {
        // dims: x = radius, y = the cylinder's half-height.
        handle = eng_jolt_body_create_capsule(world, rb.dims.y as f32,
                                              rb.dims.x as f32, pos, motion, p);
    } else {
        engine::log("physics: body_add with an unknown shape", engine::LOG_ERROR,
                    "physics");
        return 0;
    }
    if handle == 0 {
        engine::log("physics: body create failed (bad geometry, layer or pool)",
                    engine::LOG_ERROR, "physics");
        return 0;
    }

    // The creators take a position only; a rotated spawn goes through
    // set_transform (identity skips it — no needless f32 position round).
    let r = t.rot;
    if r.x * r.x + r.y * r.y + r.z * r.z >= 1e-12 {
        var rot: f32[4] = [r.x as f32, r.y as f32, r.z as f32, r.w as f32];
        if eng_jolt_body_set_transform(world, handle, pos, rot) != 1 {
            // A non-normalized scene quaternion — refuse rather than
            // spawn a misoriented body (the shim gates |‖q‖ - 1| <= 1e-3).
            eng_jolt_body_remove(world, handle);
            eng_jolt_body_destroy(world, handle);
            engine::log("physics: body_add rejected the Transform rotation",
                        engine::LOG_ERROR, "physics");
            return 0;
        }
    }

    rb.body = handle;
    scene::rigid_body_set(e, rb); // re-validates; the write cannot fail here
    g_reg_world.push(world);
    g_reg_entity.push(e);
    g_reg_body.push(handle);
    g_reg_motion.push(rb.motion);
    return handle;
}

/// Destroy `e`'s body (if one exists) and remove the component — the
/// component-removal half of R-PHY-7's lifecycle. The handle invalidates
/// (body_valid says false afterwards). 0 on success; ERR_NO_ENTITY on a
/// stale handle. An entity without the component is fine (0) — nothing
/// to destroy, nothing to remove.
/// Example:
///     physics::body_remove(world, e);
fn body_remove(world: u64, e: u32) -> i32 {
    if !scene::entity_valid(e) { return ERR_NO_ENTITY; }
    let i = reg_find(world, e);
    if i >= 0 {
        let body = g_reg_body[i];
        if eng_jolt_body_is_valid(world, body) == 1 {
            eng_jolt_body_remove(world, body); // Jolt's teardown order
            eng_jolt_body_destroy(world, body);
        }
        reg_remove_at(i);
    }
    if scene::has_component(e, scene::COMP_RIGID_BODY) {
        return scene::rigid_body_remove(e);
    }
    return 0;
}

/// Does the body handle still name a live body of this world? The
/// R-PHY-7 invalidation gate: false after body_remove / world_reset /
/// world_destroy, or for any handle that never existed.
/// Example:
///     if !physics::body_valid(world, body) { /* re-create */ }
fn body_valid(world: u64, body: u64) -> bool {
    return eng_jolt_body_is_valid(world, body) == 1;
}

/// Push `e`'s Transform pose onto its body (the Transform -> body
/// direction: edits, script moves, kinematic repositioning) WITHOUT
/// touching velocities — the momentum-keeping variant; body_teleport
/// layers the velocity zeroing on top. Returns 0, or ERR_NO_ENTITY
/// (unregistered/stale entity) / ERR_BAD_ARG (the shim refused the
/// rotation).
/// Example:
///     scene::transform_set(e, t);          // an edit
///     physics::body_apply_transform(world, e);
fn body_apply_transform(world: u64, e: u32) -> i32 {
    if world == 0 || !scene::entity_valid(e) { return ERR_NO_ENTITY; }
    let i = reg_find(world, e);
    if i < 0 { return ERR_NO_ENTITY; }
    let t, has_t = scene::transform_get(e);
    if !has_t { return ERR_NO_ENTITY; }
    var pos: f32[3] = [t.pos.x as f32, t.pos.y as f32, t.pos.z as f32];
    let r = t.rot;
    var rot: f32[4] = [r.x as f32, r.y as f32, r.z as f32, r.w as f32];
    if eng_jolt_body_set_transform(world, g_reg_body[i], pos, rot) != 1 {
        return ERR_BAD_ARG;
    }
    return 0;
}

/// Teleport `e`'s body to its Transform pose AND zero both velocities —
/// the teleport semantics (a moved body does not keep its old momentum;
/// a falling body restarted at a new height starts from rest). Wakes
/// sleeping bodies. Returns 0, or ERR_NO_ENTITY / ERR_BAD_ARG like
/// body_apply_transform.
/// Example:
///     scene::transform_set(e, t);          // t 10 m up, from rest
///     physics::body_teleport(world, e);
fn body_teleport(world: u64, e: u32) -> i32 {
    let err = body_apply_transform(world, e);
    if err != 0 { return err; }
    let i = reg_find(world, e);
    var zero: f32[3] = [0.0, 0.0, 0.0];
    eng_jolt_body_set_linear_velocity(world, g_reg_body[i], zero);
    eng_jolt_body_set_angular_velocity(world, g_reg_body[i], zero);
    return 0;
}

/// Write every dynamic/kinematic body's pose back into its entity's
/// Transform (the body -> Transform direction, R-PHY-7's writeback;
/// scale/parent/dirty are preserved — only pos/rot change). Static
/// bodies are skipped (they do not move), as are entries whose entity or
/// Transform died (the body lingers until body_remove/world_reset —
/// scene::entity_delete does not notify physics). Call once per step,
/// after world_step. Returns 0.
/// Example:
///     physics::world_step(world, 1.0 / 60.0);
///     physics::sync(world);
fn sync(world: u64) -> i32 {
    if world == 0 { return 0; }
    var i: i64 = 0;
    while i < g_reg_world.len {
        if g_reg_world[i] == world && g_reg_motion[i] != scene::MOTION_STATIC &&
           eng_jolt_body_is_valid(world, g_reg_body[i]) == 1 {
            let e = g_reg_entity[i];
            if scene::entity_valid(e) {
                var t, has_t = scene::transform_get(e);
                if has_t {
                    var pos: f32[3] = [0.0, 0.0, 0.0];
                    var rot: f32[4] = [0.0, 0.0, 0.0, 1.0];
                    eng_jolt_body_get_position(world, g_reg_body[i], pos);
                    eng_jolt_body_get_rotation(world, g_reg_body[i], rot);
                    t.pos.x = pos[0];
                    t.pos.y = pos[1];
                    t.pos.z = pos[2];
                    t.rot.x = rot[0];
                    t.rot.y = rot[1];
                    t.rot.z = rot[2];
                    t.rot.w = rot[3];
                    scene::transform_set(e, t);
                }
            }
        }
        i += 1;
    }
    return 0;
}

/// Read back the friction the body actually got (the params round-trip
/// gate: the component's value through the marshaled struct into Jolt).
/// False on an invalid handle. Example:
///     let f, ok = physics::body_get_friction(world, body);
fn body_get_friction(world: u64, body: u64) -> f32, bool {
    var f: f32 = 0.0;
    if eng_jolt_body_get_friction(world, body, f) != 1 { return 0.0, false; }
    return f, true;
}

/// Read back the restitution the body actually got. False on an invalid
/// handle. Example:
///     let r, ok = physics::body_get_restitution(world, body);
fn body_get_restitution(world: u64, body: u64) -> f32, bool {
    var r: f32 = 0.0;
    if eng_jolt_body_get_restitution(world, body, r) != 1 { return 0.0, false; }
    return r, true;
}
