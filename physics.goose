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
// M4-T5 landed the frame-loop integration (R-PHY-2): tick() runs the
// engine accumulator's fixed 60 Hz steps and writes interpolated render
// poses (lerp/slerp between the last two physics states) into the
// Transforms — smooth at any frame rate, physics decoupled from render.
//
// M4-T6 landed the character controller (R-PHY-5): Jolt's CharacterVirtual
// — a query-driven kinematic capsule (slope limit, auto-step,
// stick-to-floor) with the caller-owned velocity policy
// (character_move). The FP camera binds one (camera::fp_bind_physics).
//
// M4-T7 landed ray & shape casts (R-PHY-6): ray_cast / cast_sphere /
// cast_box / cast_capsule and the point-overlap query, each returning a
// CastHit (hit, entity, distance, fraction, normal, position) — the
// interaction / camera-collision / editor surface. Allow-all queries
// (like the character): characters have no body of their own, so casts
// pass through the player's own capsule.
//
// M4-T8 landed constraints & joints (R-PHY-4): point-to-point and
// hinge constraints between two entities' bodies (constraint_add_*),
// the optional break force (constraint_set_break_force) and the hinge
// angle readout (hinge_angle), plus the body momentum inputs the
// constraints are driven with (body_apply_impulse, the velocity
// setters). The lifecycle is tied to entities: a constraint dies with
// either of its bodies (body_remove) or on world_reset — the shim's
// cascade never leaves one holding a dangling Body*.
//
// M4-T9 landed the debug overlay (R-EDIT-9): the contact readout (the
// last step's manifolds — contact_count/contact_get), the constraint
// anchor/enumeration readouts (constraint_anchor/constraint_handle_at)
// and debug_draw — body shape wireframes, contact crosses and
// constraint anchors drawn through render's DRAW_LINES pass, behind the
// debug_draw_set cvar. The shim is the single source of truth for
// constraints (no Goose-side registry); the wireframe meshes are
// persistent unit shapes drawn per item (the Jolt DebugRenderer
// pattern).
//
// The split of responsibilities (DESIGN §13):
//   - scene owns the RigidBody component (the description + the handle
//     field) and the Transform (the pose). Scene never calls physics.
//   - physics owns the Jolt bodies and the registry that maps them to
//     entities. The bridge id: every created body carries the entity
//     handle as its Jolt user_data.
//   - the games drive the loop: body_add on component add, tick() once
//     per frame at the top of the block (fixed steps + interpolation),
//     body_remove on component remove, world_reset on stop. The engine
//     owns the accumulator (engine::run); tick consumes its step count
//     and alpha — engine never imports physics, the wiring is explicit.
//
// Precision note: Jolt integrates in double, the shim boundary is f32
// (the eng_jolt_* slices), so synced poses carry f32 rounding; tick's
// interpolation runs at that same width (documented there).
//
// Parented entities: v0 physics treats the entity's LOCAL Transform as
// the body's world pose — correct for root entities, and the parent
// chain + physics interaction (kinematic platforms carrying riders) is
// later-milestone territory. The sync preserves scale/parent untouched.
namespace physics;

import scene;  // the RigidBody component + Transform (R-PHY-7's storage)
import vec;    // vec3<f64> (gravity)
import quat;   // slerp (render-rotation interpolation, M4-T5) + compose/
               // rotation (the debug overlay's world matrices, M4-T9)
import math;   // PI/cos/sin (the debug wireframe meshes, M4-T9)
import render; // the debug overlay's draw path (M4-T9; render never
               // imports physics — no cycle, the camera::physics precedent)
import engine; // log facade + the frame-loop accumulator (M4-T5)

/// Module name, for import verification and diagnostics.
/// Example:
///     let n = physics::name();   // "physics"
fn name() -> u8[:] { "physics" }

// Error codes — scene's convention (negative i32, 0 = success). body_add
// signals failure with a 0 handle (it returns one), so only the entity /
// argument codes appear here; a missing RigidBody component is a logged
// refusal in body_add and a 0 no-op in body_remove.
const ERR_NO_ENTITY: i32 = -1; // stale or unknown entity handle
const ERR_BAD_ARG:   i32 = -3; // bad argument (the shim refused the rotation)

/// The fixed simulation step rate (R-PHY-2; matches the engine's
/// DEFAULT_FIXED_STEP_HZ — the accumulator in engine::run produces the
/// step count, physics::tick consumes it at this period).
const FIXED_STEP_HZ: f64 = 60.0;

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
extern fn eng_jolt_body_create_trimesh(world: u64, vertices: const f32[:],
                                       num_vertices: u32, indices: const u32[:],
                                       num_indices: u32, position: const f32[:],
                                       motion_type: u32,
                                       params: const JoltBodyParamsRaw&) -> u64
    = "eng_jolt_body_create_trimesh";
extern fn eng_jolt_body_set_linear_velocity(world: u64, body: u64,
                                            velocity: const f32[:])
    = "eng_jolt_body_set_linear_velocity";
extern fn eng_jolt_body_set_angular_velocity(world: u64, body: u64,
                                             velocity: const f32[:])
    = "eng_jolt_body_set_angular_velocity";
extern fn eng_jolt_body_apply_impulse(world: u64, body: u64,
                                      impulse: const f32[:])
    = "eng_jolt_body_apply_impulse";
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

// Mirrors C's eng_jolt_character_params field-for-field, padding-free
// (six f32s, then the u64 bridge at offset 24; total 32) — the layout
// contract test_jolt_character.c pins with static_asserts. All scalars:
// no arrays, so the f32[..k] metadata trap (above) cannot bite here.
// The defaults match eng_jolt_character_params_init's.
struct JoltCharacterParamsRaw {
    radius:        f32 = 0.4,
    half_height:   f32 = 0.6,
    max_slope_deg: f32 = 40.0,
    step_up:       f32 = 0.4,
    stick_down:    f32 = 0.5,
    mass:          f32 = 70.0,
    user_data:     u64 = 0,
}

extern fn eng_jolt_character_create(world: u64, position: const f32[:],
                                    rotation: const f32[:],
                                    params: const JoltCharacterParamsRaw&) -> u64
    = "eng_jolt_character_create";
extern fn eng_jolt_character_destroy(world: u64, character: u64)
    = "eng_jolt_character_destroy";
extern fn eng_jolt_character_is_valid(world: u64, character: u64) -> i32
    = "eng_jolt_character_is_valid";
extern fn eng_jolt_character_count(world: u64) -> u32
    = "eng_jolt_character_count";
extern fn eng_jolt_character_get_velocity(world: u64, character: u64,
                                          out: f32[:])
    = "eng_jolt_character_get_velocity";
extern fn eng_jolt_character_set_velocity(world: u64, character: u64,
                                          velocity: const f32[:])
    = "eng_jolt_character_set_velocity";
extern fn eng_jolt_character_get_position(world: u64, character: u64,
                                          out: f32[:])
    = "eng_jolt_character_get_position";
extern fn eng_jolt_character_set_position(world: u64, character: u64,
                                          position: const f32[:])
    = "eng_jolt_character_set_position";
extern fn eng_jolt_character_get_user_data(world: u64, character: u64) -> u64
    = "eng_jolt_character_get_user_data";
extern fn eng_jolt_character_get_ground_state(world: u64, character: u64) -> i32
    = "eng_jolt_character_get_ground_state";
extern fn eng_jolt_character_get_ground_normal(world: u64, character: u64,
                                               out: f32[:])
    = "eng_jolt_character_get_ground_normal";
extern fn eng_jolt_character_update(world: u64, character: u64, dt: f64,
                                    gravity: const f32[:]) -> i32
    = "eng_jolt_character_update";

// === The registry (private) ======================================================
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

// The interpolation bookkeeping (M4-T5, R-PHY-2): the last two physics
// poses of every registered body, so tick() can lerp/slerp the render
// pose between them. Flat f32 arrays at the shim's boundary width:
// stride 3 for positions, 4 for rotations (x, y, z, w), indexed by the
// registry slot. prev = the pose before the most recent step, cur =
// the pose after it; the render pose is lerp(prev, cur, alpha).
var g_reg_ppos: f32[>..] = [];
var g_reg_prot: f32[>..] = [];
var g_reg_cpos: f32[>..] = [];
var g_reg_crot: f32[>..] = [];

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
        g_reg_ppos[j] = g_reg_ppos[j + 1];
        g_reg_prot[j] = g_reg_prot[j + 1];
        g_reg_cpos[j] = g_reg_cpos[j + 1];
        g_reg_crot[j] = g_reg_crot[j + 1];
        j += 1;
    }
    g_reg_world.pop();
    g_reg_entity.pop();
    g_reg_body.pop();
    g_reg_motion.pop();
    g_reg_ppos.pop();
    g_reg_prot.pop();
    g_reg_cpos.pop();
    g_reg_crot.pop();
}

/// Push a fresh registry entry for (world, e, body, motion) with zeroed
/// poses; the caller snapshots the spawn pose into prev/cur.
fn reg_push(world: u64, e: u32, body: u64, motion: i32) {
    g_reg_world.push(world);
    g_reg_entity.push(e);
    g_reg_body.push(body);
    g_reg_motion.push(motion);
    g_reg_ppos.push(0.0); g_reg_ppos.push(0.0); g_reg_ppos.push(0.0);
    g_reg_prot.push(0.0); g_reg_prot.push(0.0);
    g_reg_prot.push(0.0); g_reg_prot.push(1.0);
    g_reg_cpos.push(0.0); g_reg_cpos.push(0.0); g_reg_cpos.push(0.0);
    g_reg_crot.push(0.0); g_reg_crot.push(0.0);
    g_reg_crot.push(0.0); g_reg_crot.push(1.0);
}

/// Read `world`'s body at registry slot `i` into the entry's cur pose.
fn snap_cur(world: u64, i: i64) {
    var pos: f32[3] = [0.0, 0.0, 0.0];
    var rot: f32[4] = [0.0, 0.0, 0.0, 1.0];
    eng_jolt_body_get_position(world, g_reg_body[i], pos);
    eng_jolt_body_get_rotation(world, g_reg_body[i], rot);
    let b = i * 3;
    g_reg_cpos[b] = pos[0]; g_reg_cpos[b + 1] = pos[1]; g_reg_cpos[b + 2] = pos[2];
    let q = i * 4;
    g_reg_crot[q] = rot[0]; g_reg_crot[q + 1] = rot[1];
    g_reg_crot[q + 2] = rot[2]; g_reg_crot[q + 3] = rot[3];
}

/// M5-T1 (R-ENT-7's physics half): purge this world's registry entries
/// whose entity died (scene::entity_delete) — destroy their Jolt bodies
/// (body_remove + body_destroy, the same teardown order as
/// physics::body_remove) and drop the entries. The scene never calls
/// physics (the layering: physics imports scene), so the proxies die
/// here, lazily, at the next access gate (world_step/sync/tick) — the
/// sweep is a pure function of the registry + entity validity, so the
/// simulation stays deterministic, and nothing dangles past the next
/// access (every registry reader guards entity validity meanwhile).
/// Characters are not registry entries and are untouched. Iterating
/// from the end keeps reg_remove_at's tail-shift safe.
fn reg_sweep(world: u64) {
    var i = g_reg_world.len;
    while i > 0 {
        i -= 1;
        if g_reg_world[i] == world && !scene::entity_valid(g_reg_entity[i]) {
            let body = g_reg_body[i];
            if eng_jolt_body_is_valid(world, body) == 1 {
                eng_jolt_body_remove(world, body);
                eng_jolt_body_destroy(world, body);
            }
            reg_remove_at(i);
        }
    }
}

/// Copy registry slot `i`'s cur pose into its prev pose (a pose edit
/// snaps both brackets: interpolation must not slide from the old pose).
fn snap_prev_one(i: i64) {
    let b = i * 3;
    g_reg_ppos[b] = g_reg_cpos[b];
    g_reg_ppos[b + 1] = g_reg_cpos[b + 1];
    g_reg_ppos[b + 2] = g_reg_cpos[b + 2];
    let q = i * 4;
    g_reg_prot[q] = g_reg_crot[q];
    g_reg_prot[q + 1] = g_reg_crot[q + 1];
    g_reg_prot[q + 2] = g_reg_crot[q + 2];
    g_reg_prot[q + 3] = g_reg_crot[q + 3];
}

/// Copy every registered body of `world`'s cur pose into its prev pose
/// (tick's per-step snapshot: prev brackets the render time with cur).
fn snap_prev_all(world: u64) {
    var i: i64 = 0;
    while i < g_reg_world.len {
        if g_reg_world[i] == world { snap_prev_one(i); }
        i += 1;
    }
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
///     var world: u64 = physics::world_create();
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
///     var world: u64 = physics::world_create();
///     physics::world_set_gravity(world, vec3<f64> { 0.0, -1.62, 0.0 }); // the Moon
fn world_set_gravity(world: u64, g: vec3<f64>) {
    if world == 0 { return; }
    var gv: f32[3] = [g.x as f32, g.y as f32, g.z as f32];
    eng_jolt_world_set_gravity(world, gv);
}

/// Advance the world by dt seconds (Jolt's Update: broadphase, collision
/// detection, solving, integration). Returns 0 on a clean step, a
/// nonzero Jolt warning bit if a cache was full, -1 on an invalid handle.
/// The frame loop goes through tick() instead (fixed 60 Hz steps +
/// interpolation, driven by engine's accumulator); this stays for
/// direct/manual stepping — tests and editor code.
/// M5-T1: the registry sweep runs first — entities deleted since the
/// last access lose their Jolt bodies here (R-ENT-7's physics half).
/// Example:
///     var world: u64 = physics::world_create();
///     physics::world_step(world, 1.0 / 60.0);
fn world_step(world: u64, dt: f64) -> i32 {
    reg_sweep(world); // M5-T1: dead entities' proxies die here (R-ENT-7)
    return eng_jolt_world_step(world, dt);
}

/// Number of bodies alive in the world (the reset/leak gate: after
/// world_reset this is 0). 0 on an invalid handle.
/// Example:
///     var world: u64 = physics::world_create();
///     assert(physics::world_body_count(world) == 3);
fn world_body_count(world: u64) -> u32 {
    return eng_jolt_world_body_count(world);
}

/// Destroy every body in the world (R-PHY-9 — the editor "stop playing"
/// / level-restart reset) and unregister it: the registry loses the
/// world's entries and the affected components' body fields go back to 0
/// (descriptions survive; body_add re-creates). Characters die with the
/// reset too (the shim drops them; their handles go stale — safe no-ops).
/// The world itself survives (gravity, filters, pools). No-op on an
/// invalid handle.
/// Example:
///     var world: u64 = physics::world_create();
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
///     var world: u64 = physics::world_create();
///     var e: u32 = scene::entity_new();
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
    reg_push(world, e, handle, rb.motion);
    // prev = cur = the body's authoritative spawn pose: interpolation
    // starts bracketed at the spawn (the first tick step snapshots it
    // into prev). Reading the body back captures any normalization the
    // shim applied to the rotation.
    let i = g_reg_world.len - 1;
    snap_cur(world, i);
    snap_prev_one(i);
    return handle;
}

/// Destroy `e`'s body (if one exists) and remove the component — the
/// component-removal half of R-PHY-7's lifecycle. The handle invalidates
/// (body_valid says false afterwards). 0 on success; ERR_NO_ENTITY on a
/// stale handle. An entity without the component is fine (0) — nothing
/// to destroy, nothing to remove.
/// Example:
///     var world: u64 = physics::world_create();
///     var e: u32 = 0;   // an entity handle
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
///     var world: u64 = physics::world_create();
///     var body: u64 = 0;   // a body_add() handle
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
///     var world: u64 = physics::world_create();
///     var e: u32 = scene::entity_new();
///     var t = scene::Transform { .. };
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
    // Snap the interpolation brackets to the new pose: without this,
    // tick() would slide the render pose from the old position for one
    // frame (the brackets still held the pre-edit poses).
    snap_cur(world, i);
    snap_prev_one(i);
    return 0;
}

/// Teleport `e`'s body to its Transform pose AND zero both velocities —
/// the teleport semantics (a moved body does not keep its old momentum;
/// a falling body restarted at a new height starts from rest). Wakes
/// sleeping bodies. Returns 0, or ERR_NO_ENTITY / ERR_BAD_ARG like
/// body_apply_transform.
/// Example:
///     var world: u64 = physics::world_create();
///     var e: u32 = scene::entity_new();
///     var t = scene::Transform { .. };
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
/// bodies are skipped (they do not move). M5-T1: the registry sweep
/// runs first — entities deleted since the last access lose their
/// bodies here (R-ENT-7's physics half; scene::entity_delete does not
/// notify physics directly — the layering). Call once per step, after
/// world_step. Returns 0.
/// Example:
///     var world: u64 = physics::world_create();
///     physics::world_step(world, 1.0 / 60.0);
///     physics::sync(world);
fn sync(world: u64) -> i32 {
    if world == 0 { return 0; }
    reg_sweep(world); // M5-T1: dead entities' proxies die here (R-ENT-7)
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
///     var world: u64 = physics::world_create();
///     var body: u64 = 0;   // a body_add() handle
///     let f, ok = physics::body_get_friction(world, body);
fn body_get_friction(world: u64, body: u64) -> f32, bool {
    var f: f32 = 0.0;
    if eng_jolt_body_get_friction(world, body, f) != 1 { return 0.0, false; }
    return f, true;
}

/// Read back the restitution the body actually got. False on an invalid
/// handle. Example:
///     var world: u64 = physics::world_create();
///     var body: u64 = 0;   // a body_add() handle
///     let r, ok = physics::body_get_restitution(world, body);
fn body_get_restitution(world: u64, body: u64) -> f32, bool {
    var r: f32 = 0.0;
    if eng_jolt_body_get_restitution(world, body, r) != 1 { return 0.0, false; }
    return r, true;
}

/// Set a body's linear velocity (m/s) — the momentum input (kicks,
/// launches, the constraint-driven orbit). No-op on an invalid handle.
/// Example:
///     var world: u64 = physics::world_create();
///     var body: u64 = 0;   // a body_add() handle
///     physics::body_set_linear_velocity(world, body, vec3<f64> { 0.0, 8.0, 0.0 });
fn body_set_linear_velocity(world: u64, body: u64, v: vec3<f64>) {
    var vv: f32[3] = [v.x as f32, v.y as f32, v.z as f32];
    eng_jolt_body_set_linear_velocity(world, body, vv);
}

/// Set a body's angular velocity (rad/s) — the spin input. No-op on an
/// invalid handle. Example:
///     var world: u64 = physics::world_create();
///     var body: u64 = 0;   // a body_add() handle
///     physics::body_set_angular_velocity(world, body, vec3<f64> { 0.0, 3.0, 0.0 });
fn body_set_angular_velocity(world: u64, body: u64, w: vec3<f64>) {
    var ww: f32[3] = [w.x as f32, w.y as f32, w.z as f32];
    eng_jolt_body_set_angular_velocity(world, body, ww);
}

/// A triangle-mesh body: the mesh's OWN triangles are the collider
/// (R-PHY-5's level-geometry seam — M9-T9's Sponza demo walks collision
/// off its base meshes, R-DEMO-5). Unlike body_add this is not
/// component-backed: the caller owns the handle and the geometry.
/// `vertices` is the world-space vertex list (3 f32 per vertex — the
/// creators take a translation only, so bake the instance transform
/// into the vertices), `indices` the triangle corners (3 per triangle).
/// The shim validates every index against the vertex count before Jolt
/// reads it and refuses the body (0) otherwise. Params ride the
/// sentinels: the layer derives from the motion type and Jolt's
/// friction/restitution defaults suit a character walking on them.
/// Static and kinematic motion types make sense here; a dynamic mesh
/// would be simulated but never swept (Jolt's mesh shapes are static
/// colliders by design).
/// Example:
///     var world = physics::world_create();
///     var verts: f32[>..] = [0, 0, 0,  1, 0, 0,  0, 0, 1];
///     var tris:  u32[>..] = [0, 1, 2];
///     let ground = physics::body_create_trimesh(world, verts, tris,
///                       [0, 0, 0], scene::MOTION_STATIC as u32);
fn body_create_trimesh(world: u64, vertices: const f32[:],
                       indices: const u32[:], position: const f32[:],
                       motion_type: u32) -> u64 {
    var p = JoltBodyParamsRaw { .. }; // every field at its "unset" sentinel
    // The C side counts VERTICES and TRIANGLES, not floats and corners
    // (it reads three floats per vertex, three corners per triangle —
    // passing the raw element counts fails its slice checks).
    return eng_jolt_body_create_trimesh(world, vertices,
                                        (vertices.len / 3) as u32, indices,
                                        (indices.len / 3) as u32, position,
                                        motion_type, p);
}

/// Apply an impulse (N*s) at the body's center of mass, waking it if
/// asleep (Jolt applies it at the next step: dv = J/m for a dynamic
/// body). Dynamic bodies only — the push, the kick, the jump. No-op on
/// an invalid handle. Example:
///     var world: u64 = physics::world_create();
///     var box: u64 = 0;   // the box body's handle
///     physics::body_apply_impulse(world, box, vec3<f64> { 2000.0, 0.0, 0.0 });
fn body_apply_impulse(world: u64, body: u64, impulse: vec3<f64>) {
    var j: f32[3] = [impulse.x as f32, impulse.y as f32, impulse.z as f32];
    eng_jolt_body_apply_impulse(world, body, j);
}

// === The frame loop: fixed stepping + interpolation (M4-T5, R-PHY-2) =========

/// Advance the world by the fixed steps this frame produced and write
/// interpolated render poses into the entities' Transforms. Runs `steps`
/// world_step calls — snapshotting each step's pose beforehand, so the
/// last two physics states bracket the render time — then lerps/slerps
/// between prev and cur with `alpha`, the engine accumulator's carry
/// fraction (inside run(): engine::last_fixed_steps() and
/// engine::fixed_alpha(); time_scale/pause scale the step count through
/// the accumulator's scaled dt automatically).
///
/// Call once per frame, at the TOP of the game block, before game logic
/// reads Transforms: physics steps precede game logic (the step-order
/// determinism the hash gates check), and the render poses track sim
/// time with the classic one-step interpolation lag — smooth at any
/// frame rate, never jumping further than the sim time that elapsed.
/// Static bodies keep their authored pose; a 0-step frame still writes
/// the (advanced-alpha) render pose, which is what keeps slow frames
/// smooth instead of stuttering.
///
/// sync() stays the exact-pose write (current body poses, no
/// interpolation) for direct/manual stepping — tests and editor code —
/// while tick() is the frame-loop path. Mixing them is fine: tick's
/// snapshots are per-step, so it self-corrects after any manual step.
/// M5-T1: the registry sweep runs first — entities deleted since the
/// last access lose their bodies here (R-ENT-7's physics half).
/// Example (the canonical frame block):
///     var world: u64 = physics::world_create();
///     engine::run() { dt => {
///         physics::tick(world, engine::last_fixed_steps(),
///                       engine::fixed_alpha());
///         // ... game logic ...
///     } };
fn tick(world: u64, steps: i32, alpha: f64) {
    if world == 0 { return; }
    reg_sweep(world); // M5-T1: dead entities' proxies die here (R-ENT-7)
    let a = if alpha < 0.0 { 0.0 } else if alpha > 1.0 { 1.0 } else { alpha };
    let af = a as f32; // the interpolation happens at the boundary width
    var s: i32 = 0;
    while s < steps {
        snap_prev_all(world);
        eng_jolt_world_step(world, 1.0 / FIXED_STEP_HZ);
        var i: i64 = 0;
        while i < g_reg_world.len {
            if g_reg_world[i] == world { snap_cur(world, i); }
            i += 1;
        }
        s += 1;
    }
    var i: i64 = 0;
    while i < g_reg_world.len {
        if g_reg_world[i] == world && g_reg_motion[i] != scene::MOTION_STATIC
           && scene::entity_valid(g_reg_entity[i]) {
            let e = g_reg_entity[i];
            var t, has = scene::transform_get(e);
            if has {
                let b = i * 3;
                t.pos.x = g_reg_ppos[b] + af * (g_reg_cpos[b] - g_reg_ppos[b]);
                t.pos.y = g_reg_ppos[b + 1]
                          + af * (g_reg_cpos[b + 1] - g_reg_ppos[b + 1]);
                t.pos.z = g_reg_ppos[b + 2]
                          + af * (g_reg_cpos[b + 2] - g_reg_ppos[b + 2]);
                let q = i * 4;
                let pq = quat<f32> { g_reg_prot[q], g_reg_prot[q + 1],
                                     g_reg_prot[q + 2], g_reg_prot[q + 3] };
                let cq = quat<f32> { g_reg_crot[q], g_reg_crot[q + 1],
                                     g_reg_crot[q + 2], g_reg_crot[q + 3] };
                let rq = slerp(pq, cq, af);
                t.rot.x = rq.x;
                t.rot.y = rq.y;
                t.rot.z = rq.z;
                t.rot.w = rq.w;
                scene::transform_set(e, t);
            }
        }
        i += 1;
    }
}

// === Character controller (M4-T6, R-PHY-5) =====================================
//
// Jolt's CharacterVirtual: a query-driven kinematic capsule — no rigid
// body, not part of the body simulation. It slides through the world
// with shape casts (slope limit enforced internally), walks stairs up
// to step_up and sticks to floors down to stick_down. The position is
// the FEET: the capsule's bottom sits at it, so a game spawns the
// character at ground level and the camera adds the eye offset.
//
// The velocity policy is the CALLER's (Jolt's documented pattern —
// character_move below implements it): gravity integrates while
// airborne, grounded frames jump or push gently into the ground. The
// world's own gravity (world_set_gravity) drives dynamic bodies only;
// the character's gravity lives in the move params.
//
// Characters are not registered (no entity binding in v0): handles are
// opaque and stale-safe, world_reset drops them all (R-PHY-9), and the
// FP camera (camera::fp_bind_physics) is the intended consumer.

/// Ground states (mirror the shim's ENG_JOLT_GROUND_* values).
const GROUND_ON_GROUND:     i32 = 0; // supported by walkable ground
const GROUND_ON_STEEP:      i32 = 1; // on a slope too steep to walk
const GROUND_NOT_SUPPORTED: i32 = 2; // touching something, not supported
const GROUND_IN_AIR:        i32 = 3; // touching nothing

/// Character creation params: the capsule (radius + cylinder
/// half-height; total height 2*(radius + half_height)), the movement
/// limits (slope degrees, auto-step meters, stick-to-floor meters) and
/// the mass the ground-reaction impulse uses. character_create refuses
/// out-of-range values (the shim's rules: radius/mass > 0, the rest
/// >= 0, slope 0..89) and returns 0. Example:
///     var world: u64 = physics::world_create();
///     let ch = physics::character_create(world, feet,
///                 quat<f64> { 0, 0, 0, 1 },
///                 physics::CharacterParams { .. });
struct CharacterParams {
    radius:        f64 = 0.4,   // m (> 0)
    half_height:   f64 = 0.6,   // m (>= 0; 0 = sphere-ish)
    max_slope_deg: f64 = 40.0,  // deg (0..89)
    step_up:       f64 = 0.4,   // m (>= 0; 0 disables auto-step)
    stick_down:    f64 = 0.5,   // m (>= 0; 0 disables stick-to-floor)
    mass:          f64 = 70.0,  // kg (> 0)
    user_data:     u64 = 0,     // the entity-id bridge (as bodies')
}

/// Create a character in `world`: a capsule with its bottom at `pos`
/// (the FEET), rotated by `rot` (usually identity or yaw-only). Returns
/// the character handle, or 0 on refusal (bad world/params — logged).
/// Example:
///     var world: u64 = physics::world_create();
///     let ch = physics::character_create(world,
///                 vec3<f64> { 0.0, 0.0, 0.0 }, quat<f64> { 0, 0, 0, 1 },
///                 physics::CharacterParams { .. });
fn character_create(world: u64, pos: vec3<f64>, rot: quat<f64>,
                    p: CharacterParams) -> u64 {
    if world == 0 {
        engine::log("physics: character_create on world 0", engine::LOG_ERROR, "physics");
        return 0;
    }
    var raw = JoltCharacterParamsRaw {
        radius:        p.radius        as f32,
        half_height:   p.half_height   as f32,
        max_slope_deg: p.max_slope_deg as f32,
        step_up:       p.step_up       as f32,
        stick_down:    p.stick_down    as f32,
        mass:          p.mass          as f32,
        user_data:     p.user_data,
    };
    var pp: f32[3] = [pos.x as f32, pos.y as f32, pos.z as f32];
    var rr: f32[4] = [rot.x as f32, rot.y as f32, rot.z as f32, rot.w as f32];
    let h = eng_jolt_character_create(world, pp, rr, raw);
    if h == 0 {
        engine::log("physics: character_create refused (bad world or params)",
                    engine::LOG_ERROR, "physics");
    }
    return h;
}

/// Destroy a character; its handle goes stale (safe no-ops everywhere).
/// No-op on an invalid handle. Example:
///     var world: u64 = physics::world_create();
///     var ch: u64 = 0;   // a character_create() handle
///     physics::character_destroy(world, ch);
fn character_destroy(world: u64, character: u64) {
    eng_jolt_character_destroy(world, character);
}

/// True when `character` is a live handle of `world`. False after
/// destroy or world_reset. Example:
///     var world: u64 = physics::world_create();
///     var ch = physics::character_create(world, vec3<f64> { 0.0, 0.0, 0.0 },
///                  quat<f64> { 0, 0, 0, 1 }, physics::CharacterParams { .. });
///     if physics::character_valid(world, ch) { print("alive"); }
fn character_valid(world: u64, character: u64) -> bool {
    return eng_jolt_character_is_valid(world, character) == 1;
}

/// Live character count of `world` (world_reset drops them all).
/// Example:
///     var world: u64 = physics::world_create();
///     assert(physics::character_count(world) == 1);
fn character_count(world: u64) -> u32 {
    return eng_jolt_character_count(world);
}

/// The character's position (the FEET). Zeros on an invalid handle.
/// Example:
///     var world: u64 = physics::world_create();
///     var ch: u64 = 0;   // a character_create() handle
///     let feet = physics::character_get_position(world, ch);
fn character_get_position(world: u64, character: u64) -> vec3<f64> {
    var p: f32[3] = [0.0, 0.0, 0.0];
    eng_jolt_character_get_position(world, character, p);
    return vec3<f64> { p[0], p[1], p[2] };
}

/// Teleport: move to `pos` (the FEET) and zero the velocity (the
/// character_teleport counterpart of body_teleport — a teleport must
/// not carry momentum). The ground state is refreshed too (Jolt's
/// SetPosition leaves the previous update's state): a zero-velocity
/// update recomputes it from fresh contacts, so a teleport into
/// mid-air reads InAir — not a stale OnGround that would allow a
/// mid-air jump — and stick-to-floor settles the character onto any
/// surface it was placed near. The refresh dt (1 ms) must stay above
/// Jolt's mMinTimeRemaining (0.1 ms) or MoveShape early-outs and the
/// stale contacts survive; velocity is zero, so it moves nothing, and
/// the standard gravity only feeds the (static-body no-op) ground
/// impulse over the window. No-op on an invalid handle. Example:
///     var world: u64 = physics::world_create();
///     var ch: u64 = 0;   // a character_create() handle
///     physics::character_teleport(world, ch, vec3<f64> { 0.0, 5.0, 0.0 });
fn character_teleport(world: u64, character: u64, pos: vec3<f64>) {
    if !character_valid(world, character) { return; }
    var pp: f32[3] = [pos.x as f32, pos.y as f32, pos.z as f32];
    eng_jolt_character_set_position(world, character, pp);
    var zero: f32[3] = [0.0, 0.0, 0.0];
    eng_jolt_character_set_velocity(world, character, zero);
    var g: f32[3] = [0.0, -9.81, 0.0];
    eng_jolt_character_update(world, character, 1.0e-3, g);
}

/// The character's linear velocity (m/s). Zeros on an invalid handle.
/// Example:
///     var world: u64 = physics::world_create();
///     var ch: u64 = 0;   // a character_create() handle
///     let v = physics::character_get_velocity(world, ch);
fn character_get_velocity(world: u64, character: u64) -> vec3<f64> {
    var v: f32[3] = [0.0, 0.0, 0.0];
    eng_jolt_character_get_velocity(world, character, v);
    return vec3<f64> { v[0], v[1], v[2] };
}

/// Set the character's linear velocity (m/s) — the policy input
/// character_update consumes. No-op on an invalid handle. Example:
///     var world: u64 = physics::world_create();
///     var ch: u64 = 0;   // a character_create() handle
///     physics::character_set_velocity(world, ch, vec3<f64> { 3.0, 0.0, 0.0 });
fn character_set_velocity(world: u64, character: u64, v: vec3<f64>) {
    var vv: f32[3] = [v.x as f32, v.y as f32, v.z as f32];
    eng_jolt_character_set_velocity(world, character, vv);
}

/// The ground state (a GROUND_* constant) of the character's last
/// update. GROUND_IN_AIR on an invalid handle. Example:
///     var world: u64 = physics::world_create();
///     var ch = physics::character_create(world, vec3<f64> { 0.0, 0.0, 0.0 },
///                  quat<f64> { 0, 0, 0, 1 }, physics::CharacterParams { .. });
///     if physics::character_get_ground_state(world, ch) == physics::GROUND_ON_GROUND {
///         print("grounded");
///     }
fn character_get_ground_state(world: u64, character: u64) -> i32 {
    return eng_jolt_character_get_ground_state(world, character);
}

/// The ground normal under the character (zeroes without contact).
/// Example:
///     var world: u64 = physics::world_create();
///     var ch: u64 = 0;   // a character_create() handle
///     let n = physics::character_get_ground_normal(world, ch);
fn character_get_ground_normal(world: u64, character: u64) -> vec3<f64> {
    var n: f32[3] = [0.0, 0.0, 0.0];
    eng_jolt_character_get_ground_normal(world, character, n);
    return vec3<f64> { n[0], n[1], n[2] };
}

/// One movement update: slide at the current velocity (the slope limit
/// is enforced inside Jolt), walk stairs up to step_up, stick to floors
/// down to stick_down. `gravity` is used for the ground-reaction impulse
/// and steep-slope sliding only — the caller owns the velocity
/// integration (character_move implements the standard policy). dt <= 0
/// is a no-op. Returns 0, or -1 on an invalid handle. Example:
///     var world: u64 = physics::world_create();
///     var ch: u64 = 0;   // a character_create() handle
///     physics::character_update(world, ch, 1.0 / 60.0,
///                              vec3<f64> { 0.0, -9.81, 0.0 });
fn character_update(world: u64, character: u64, dt: f64,
                    gravity: vec3<f64>) -> i32 {
    var g: f32[3] = [gravity.x as f32, gravity.y as f32, gravity.z as f32];
    return eng_jolt_character_update(world, character, dt, g);
}

/// The per-step movement policy knobs (character_move). `gravity` is
/// the character's own gravity (m/s^2 — the world's gravity drives
/// dynamic bodies; the character's lives here); `gravity_on`/`fly` are
/// the R-CAM-3 toggles; `jump` is the input edge (grounded only).
/// Example:
///     let mp = physics::MoveParams { gravity_on: true, jump: pressed, .. };
struct MoveParams {
    gravity:    vec3<f64> = vec3<f64> { 0.0, -9.81, 0.0 },
    gravity_on: bool      = true,
    jump:       bool      = false,
    jump_speed: f64       = 5.0,  // m/s
    fly:        bool      = false, // no gravity; wish is full 3-axis velocity
}

/// The frame's movement step: Jolt's documented velocity pattern —
/// supported frames (OnGround *or* OnSteepGround, Jolt's IsSupported)
/// jump from walkable ground (jump edge) or push gently into the ground
/// (gravity * dt, no accumulation — keeping stick-to-floor contact and
/// keeping steep slopes from racking up downward speed); unsupported
/// frames integrate gravity ballistically; fly mode takes the wish as
/// the full velocity (no gravity). `wish` is the target horizontal
/// velocity (m/s — the camera's yaw-relative WASD * speed; fly uses its
/// y too). On steep slopes the horizontal-toward-slope cancellation is
/// Jolt's (CancelVelocityTowardsSteepSlopes inside character_update);
/// deliberate slide-down-steep is v1.
///
/// This is the function the FP camera calls per frame (camera::update
/// with a bound character) and the one the character tests drive.
/// Returns character_update's code (0 / -1 invalid). Example:
///     var world: u64 = physics::world_create();
///     var ch: u64 = 0;   // a character_create() handle
///     var dt: f64 = 0.016;
///     var wish = vec3<f64> { 1.0, 0.0, 0.0 };
///     physics::character_move(world, ch, dt, wish, physics::MoveParams { .. });
fn character_move(world: u64, character: u64, dt: f64, wish: vec3<f64>,
                  mp: MoveParams) -> i32 {
    if !character_valid(world, character) { return -1; }
    if dt <= 0.0 { return 0; }
    var vel = character_get_velocity(world, character);
    if mp.fly {
        vel = wish; // full 3-axis control, no gravity
    } else {
        vel.x = wish.x;
        vel.z = wish.z;
        let st = character_get_ground_state(world, character);
        if st == GROUND_ON_GROUND || st == GROUND_ON_STEEP {
            // Supported: the push keeps ground contact (a steep slope's
            // accumulated fall speed would slam the capsule into it);
            // the jump edge only fires from walkable ground (Jolt's
            // CharacterTest pattern).
            if st == GROUND_ON_GROUND && mp.jump {
                vel.y = mp.jump_speed;
            } else if mp.gravity_on {
                vel.y = mp.gravity.y * dt;
            } else {
                vel.y = 0.0;
            }
        } else if mp.gravity_on {
            vel.y = vel.y + mp.gravity.y * dt; // airborne: ballistic
        }
    }
    character_set_velocity(world, character, vel);
    return character_update(world, character, dt, mp.gravity);
}

// === Ray & shape casts (M4-T7, R-PHY-6) ========================================
//
// Narrow-phase queries against the world's bodies: rays and swept convex
// shapes, plus a point-overlap test. Every hit carries the body handle,
// the user-data entity bridge, the hit fraction + distance, the
// world-space surface normal and the hit point — everything interaction,
// camera collision and editor gizmos need.
//
// Casts see EVERY body in the world (allow-all queries, like the
// character controller): R-PHY-8's layer scheme governs body-vs-body
// collision, not queries. Characters have no body of their own
// (CharacterVirtual is query-only), so casts pass through them — a
// camera's sphere cast never collides with the player's own character.
//
// JoltCastResultRaw mirrors C's eng_jolt_cast_result field-for-field,
// padding-free (two u64s, two f32s, then two f32[3]s; total 48) — the
// layout contract test_jolt_casts.c pins with static_asserts. The
// arrays are fixed f32[3], never f32[..3] (the length-metadata trap —
// see JoltBodyParamsRaw above).

struct JoltCastResultRaw {
    body:      u64    = 0,                    // the shim body handle; 0 = miss
    user_data: u64    = 0,                    // the hit body's user data
    fraction:  f32    = 0.0,                  // [0, 1] along the cast
    distance:  f32    = 0.0,                  // meters
    normal:    f32[3] = [0.0, 0.0, 0.0],      // world-space surface normal
    position:  f32[3] = [0.0, 0.0, 0.0],      // world-space hit point
}

extern fn eng_jolt_ray_cast(world: u64, origin: const f32[:], direction: const f32[:],
                            max_distance: f32, out: JoltCastResultRaw&) -> i32
    = "eng_jolt_ray_cast";
extern fn eng_jolt_cast_sphere(world: u64, center: const f32[:], radius: f32,
                               direction: const f32[:], max_distance: f32,
                               out: JoltCastResultRaw&) -> i32
    = "eng_jolt_cast_sphere";
extern fn eng_jolt_cast_box(world: u64, center: const f32[:], rotation: const f32[:],
                            half_extents: const f32[:], direction: const f32[:],
                            max_distance: f32, out: JoltCastResultRaw&) -> i32
    = "eng_jolt_cast_box";
extern fn eng_jolt_cast_capsule(world: u64, center: const f32[:], radius: f32,
                                half_height: f32, direction: const f32[:],
                                max_distance: f32, out: JoltCastResultRaw&) -> i32
    = "eng_jolt_cast_capsule";
extern fn eng_jolt_point_overlaps(world: u64, point: const f32[:],
                                  out_user_data: u64&) -> i32
    = "eng_jolt_point_overlaps";

/// One cast hit — or the zeroed miss (hit = false, everything else 0).
/// `entity` is the hit body's user-data bridge (the scene entity id for
/// bodies made by body_add); `body` is the shim handle. For rays,
/// `position` is the surface point; for shape casts it is the cast
/// shape's CENTER at contact — where a camera, for instance, should
/// stop. `normal` is the hit surface's world-space normal (mesh hits:
/// the triangle normal). `distance` = fraction * cast length.
/// Example:
///     var world: u64 = physics::world_create();
///     let h = physics::ray_cast(world, eye, look, 100.0);
///     if h.hit { spawn_decals(h.position, h.normal, h.entity); }
struct CastHit {
    hit:      bool      = false,
    body:     u64       = 0,
    entity:   u32       = 0,
    distance: f64       = 0.0,
    fraction: f64       = 0.0,
    normal:   vec3<f64> = vec3<f64> { 0.0, 0.0, 0.0 },
    position: vec3<f64> = vec3<f64> { 0.0, 0.0, 0.0 },
}

// private: the cast_* family's result converter — ray_cast/cast_box/
// cast_sphere/cast_capsule build their hits through it.
// Build the public hit from the shim result. Only r == 1 fills one;
// 0 (miss) and -1 (refused: bad world/args) both give the zeroed miss —
// a refused cast never blocks, which is what camera collision wants.
fn cast_hit_of(raw: JoltCastResultRaw, r: i32) -> CastHit {
    if r != 1 { return CastHit { .. }; }
    return CastHit {
        hit:      true,
        body:     raw.body,
        entity:   raw.user_data as u32,
        distance: raw.distance,
        fraction: raw.fraction,
        normal:   vec3<f64> { raw.normal[0], raw.normal[1], raw.normal[2] },
        position: vec3<f64> { raw.position[0], raw.position[1], raw.position[2] },
    };
}

/// Ray cast: from `origin` along `dir` (any nonzero length — normalized
/// inside), up to `max_dist` meters. The closest hit wins. Convex shapes
/// are solid: a ray starting inside one hits at distance 0. Mesh hits
/// report the triangle normal. Example:
///     var world: u64 = physics::world_create();
///     let h = physics::ray_cast(world,
///                 vec3<f64> { 0.0, 1.0, 0.0 },
///                 vec3<f64> { 1.0, 0.0, 0.0 }, 10.0);
fn ray_cast(world: u64, origin: vec3<f64>, dir: vec3<f64>, max_dist: f64) -> CastHit {
    if world == 0 { return CastHit { .. }; }
    var o: f32[3] = [origin.x as f32, origin.y as f32, origin.z as f32];
    var d: f32[3] = [dir.x as f32, dir.y as f32, dir.z as f32];
    var raw = JoltCastResultRaw { .. };
    let r = eng_jolt_ray_cast(world, o, d, max_dist as f32, raw);
    return cast_hit_of(raw, r);
}

/// Sphere cast: a sphere of `radius` (> 0) centered at `center`, swept
/// along `dir` up to `max_dist` meters — the camera-collision shape.
/// `hit.position` is the sphere's CENTER at contact (stop the camera
/// there). Example:
///     var world: u64 = physics::world_create();
///     var eye = vec3<f64> { 0.0, 1.0, 0.0 };
///     var look = vec3<f64> { 1.0, 0.0, 0.0 };
///     let h = physics::cast_sphere(world, eye, 0.3, look, 2.0);
fn cast_sphere(world: u64, center: vec3<f64>, radius: f64, dir: vec3<f64>,
               max_dist: f64) -> CastHit {
    if world == 0 { return CastHit { .. }; }
    var c: f32[3] = [center.x as f32, center.y as f32, center.z as f32];
    var d: f32[3] = [dir.x as f32, dir.y as f32, dir.z as f32];
    var raw = JoltCastResultRaw { .. };
    let r = eng_jolt_cast_sphere(world, c, radius as f32, d, max_dist as f32, raw);
    return cast_hit_of(raw, r);
}

/// Box cast: an oriented box (`half_extents` all > 0, `rot` normalized
/// like bodies) centered at `center`, swept along `dir`. Example:
///     var world: u64 = physics::world_create();
///     var center = vec3<f64> { 0.0, 1.0, 0.0 };
///     var dir = vec3<f64> { 1.0, 0.0, 0.0 };
///     let h = physics::cast_box(world, center, quat<f64> { 0, 0, 0, 1 },
///                 vec3<f64> { 0.5, 0.5, 0.5 }, dir, 5.0);
fn cast_box(world: u64, center: vec3<f64>, rot: quat<f64>,
            half_extents: vec3<f64>, dir: vec3<f64>, max_dist: f64) -> CastHit {
    if world == 0 { return CastHit { .. }; }
    var c: f32[3] = [center.x as f32, center.y as f32, center.z as f32];
    var q: f32[4] = [rot.x as f32, rot.y as f32, rot.z as f32, rot.w as f32];
    var h: f32[3] = [half_extents.x as f32, half_extents.y as f32,
                     half_extents.z as f32];
    var d: f32[3] = [dir.x as f32, dir.y as f32, dir.z as f32];
    var raw = JoltCastResultRaw { .. };
    let r = eng_jolt_cast_box(world, c, q, h, d, max_dist as f32, raw);
    return cast_hit_of(raw, r);
}

/// Capsule cast: a capsule (`radius` > 0, `half_height` > 0) centered at
/// `center` (the cylinder's middle — the capsule's center of mass), axis
/// along world +Y, swept along `dir`. Example:
///     var world: u64 = physics::world_create();
///     var center = vec3<f64> { 0.0, 1.0, 0.0 };
///     var dir = vec3<f64> { 1.0, 0.0, 0.0 };
///     let h = physics::cast_capsule(world, center, 0.4, 0.6, dir, 5.0);
fn cast_capsule(world: u64, center: vec3<f64>, radius: f64, half_height: f64,
                dir: vec3<f64>, max_dist: f64) -> CastHit {
    if world == 0 { return CastHit { .. }; }
    var c: f32[3] = [center.x as f32, center.y as f32, center.z as f32];
    var d: f32[3] = [dir.x as f32, dir.y as f32, dir.z as f32];
    var raw = JoltCastResultRaw { .. };
    let r = eng_jolt_cast_capsule(world, c, radius as f32, half_height as f32,
                                  d, max_dist as f32, raw);
    return cast_hit_of(raw, r);
}

/// Point overlap (the close-overlap query): does any body's shape contain
/// `point`? All shapes are treated as solid. Returns the first overlapping
/// body's entity id (its user-data bridge) and true, or (0, false) —
/// nothing there, or a refused query (bad world/args never overlaps).
/// The editor's "what is under the cursor" and trigger-volume checks.
/// Example:
///     var world: u64 = physics::world_create();
///     var cursor = vec3<f64> { 0.0, 0.0, 0.0 };
///     let e, inside = physics::point_overlaps(world, cursor);
fn point_overlaps(world: u64, point: vec3<f64>) -> u32, bool {
    if world == 0 { return 0, false; }
    var p: f32[3] = [point.x as f32, point.y as f32, point.z as f32];
    var ud: u64 = 0;
    if eng_jolt_point_overlaps(world, p, ud) != 1 { return 0, false; }
    return ud as u32, true;
}

// === Constraints & joints (M4-T8; R-PHY-4) =======================================
//
// Two-body constraints over the world's bodies: point-to-point (the
// anchor point locked — 3 DOF removed) and hinge (the anchor point
// locked + one free rotation axis). v1 minimum per R-PHY-4 (slider /
// cone / six-dof are later additions); limits, motors and friction are
// future work — v1 hinges are free-spinning and unlimited.
//
// The lifecycle is tied to entities (R-PHY-4): a constraint is created
// between two entities' bodies (constraint_add_* resolves the registry)
// and dies with them — destroying either body (body_remove) or
// resetting the world (world_reset) auto-destroys every constraint
// attached to it (the shim's cascade: a constraint holds raw Body*
// pointers, so none is ever left dangling). The optional break force
// snaps a constraint when a step's constraint impulse exceeds
// force * dt (Newton-seconds).
//
// Handles are per-world slots (never reused): a stale handle is a safe
// no-op everywhere (constraint_valid says false, the setters do
// nothing). constraint_count is the shim's live count — the reset/leak
// gate (0 after world_reset).

extern fn eng_jolt_constraint_create_point(world: u64, body1: u64,
                                           body2: u64, anchor: const f32[:]) -> u64
    = "eng_jolt_constraint_create_point";
extern fn eng_jolt_constraint_create_hinge(world: u64, body1: u64,
                                           body2: u64, anchor: const f32[:],
                                           axis: const f32[:]) -> u64
    = "eng_jolt_constraint_create_hinge";
extern fn eng_jolt_constraint_destroy(world: u64, constraint: u64)
    = "eng_jolt_constraint_destroy";
extern fn eng_jolt_constraint_is_valid(world: u64, constraint: u64) -> i32
    = "eng_jolt_constraint_is_valid";
extern fn eng_jolt_constraint_count(world: u64) -> u32
    = "eng_jolt_constraint_count";
extern fn eng_jolt_constraint_set_break_force(world: u64, constraint: u64,
                                              force: f32)
    = "eng_jolt_constraint_set_break_force";
extern fn eng_jolt_hinge_get_angle(world: u64, constraint: u64) -> f32
    = "eng_jolt_hinge_get_angle";

// private: the constraint creators' entity->body resolution — the
// joint factories call it (a refused pair never reaches Jolt).
// Resolve (e1, e2) to this world's body handles; (0, 0) when either
// entity has no body here (logged — the creation is refused).
fn constraint_resolve(world: u64, e1: u32, e2: u32) -> u64, u64 {
    if world == 0 { return 0, 0; }
    let i1 = reg_find(world, e1);
    let i2 = reg_find(world, e2);
    if i1 < 0 || i2 < 0 {
        engine::log("physics: constraint with an entity that has no body in this world",
                    engine::LOG_ERROR, "physics");
        return 0, 0;
    }
    return g_reg_body[i1], g_reg_body[i2];
}

/// Point-to-point constraint (R-PHY-4): pin e1's and e2's bodies so
/// their constraint points coincide at `anchor` (world space) — 3 DOF
/// removed, the bodies keep the placement they have. The usual choice
/// is the contact point. Both entities must have bodies in this world.
/// Returns the constraint handle, or 0 on refusal (logged: unregistered
/// entity, same entity twice, dead body).
/// Example:
///     var world: u64 = physics::world_create();
///     var anchor_e: u32 = 0;   // entity handles
///     var ball_e: u32 = 0;
///     let c = physics::constraint_add_point(world, anchor_e, ball_e,
///                                           vec3<f64> { 3.0, 4.0, 0.0 });
fn constraint_add_point(world: u64, e1: u32, e2: u32, anchor: vec3<f64>) -> u64 {
    let b1, b2 = constraint_resolve(world, e1, e2);
    if b1 == 0 || b2 == 0 { return 0; }
    var a: f32[3] = [anchor.x as f32, anchor.y as f32, anchor.z as f32];
    let c = eng_jolt_constraint_create_point(world, b1, b2, a);
    if c == 0 {
        engine::log("physics: point constraint refused (bad world/body pair)",
                    engine::LOG_ERROR, "physics");
    }
    return c;
}

/// Hinge constraint (R-PHY-4): the point lock plus one free rotation
/// axis (`axis`, any nonzero length — normalized inside). The angle
/// zero is the relative orientation at creation, so hinge_angle reads
/// the swing from the spawn pose. v1 hinges are free-spinning and
/// unlimited (limits/motors: future work).
/// Example:
///     var world: u64 = physics::world_create();
///     var plank_e: u32 = 0;   // entity handles
///     var wall_e: u32 = 0;
///     var hinge_pos = vec3<f64> { 0.0, 1.0, 0.0 };
///     let c = physics::constraint_add_hinge(world, plank_e, wall_e,
///                                           hinge_pos, vec3<f64> { 0.0, 1.0, 0.0 });
fn constraint_add_hinge(world: u64, e1: u32, e2: u32, anchor: vec3<f64>,
                        axis: vec3<f64>) -> u64 {
    let b1, b2 = constraint_resolve(world, e1, e2);
    if b1 == 0 || b2 == 0 { return 0; }
    var a: f32[3] = [anchor.x as f32, anchor.y as f32, anchor.z as f32];
    var x: f32[3] = [axis.x as f32, axis.y as f32, axis.z as f32];
    let c = eng_jolt_constraint_create_hinge(world, b1, b2, a, x);
    if c == 0 {
        engine::log("physics: hinge constraint refused (bad world/body/axis)",
                    engine::LOG_ERROR, "physics");
    }
    return c;
}

/// Destroy a constraint (the handle goes stale — safe no-ops
/// everywhere). No-op on an invalid handle. Constraints also die with
/// their bodies (body_remove) and on world_reset — this is the
/// explicit, early removal.
/// Example:
///     var world: u64 = physics::world_create();
///     var c: u64 = 0;   // a constraint handle
///     physics::constraint_remove(world, c);
fn constraint_remove(world: u64, c: u64) {
    eng_jolt_constraint_destroy(world, c);
}

/// True while `c` is a live constraint of this world. False after
/// constraint_remove / world_reset, or when either body died (the
/// cascade), or for any handle that never existed.
/// Example:
///     var world: u64 = physics::world_create();
///     var c: u64 = 0;   // a constraint handle
///     if !physics::constraint_valid(world, c) { /* it broke */ }
fn constraint_valid(world: u64, c: u64) -> bool {
    return eng_jolt_constraint_is_valid(world, c) == 1;
}

/// Live constraint count of `world` (the reset/leak gate: 0 after
/// world_reset). 0 on an invalid handle.
/// Example:
///     var world: u64 = physics::world_create();
///     assert(physics::constraint_count(world) == 2);
fn constraint_count(world: u64) -> u32 {
    return eng_jolt_constraint_count(world);
}

/// The break force (the optional flag; R-PHY-4's breakable joints):
/// the constraint snaps — auto-destroyed after the step that exceeds
/// it — when a step's linear constraint impulse exceeds `force * dt`
/// (Newton-seconds; the solved Lagrange multiplier's length). `force`
/// <= 0 (the default) makes the constraint unbreakable. A broken
/// constraint's handle goes stale (safe no-ops); the bodies fly free
/// from the step it broke.
/// Example:
///     var world: u64 = physics::world_create();
///     var c: u64 = 0;   // a constraint handle
///     physics::constraint_set_break_force(world, c, 5000.0); // 5 kN
fn constraint_set_break_force(world: u64, c: u64, force: f64) {
    eng_jolt_constraint_set_break_force(world, c, force as f32);
}

/// The hinge's rotation angle from the rest position (radians; the
/// angle zero is the creation orientation). 0 for point constraints
/// and invalid handles.
/// Example:
///     var world: u64 = physics::world_create();
///     var c: u64 = 0;   // a constraint handle
///     if physics::hinge_angle(world, c) > 1.0 { /* swung past ~57 deg */ }
fn hinge_angle(world: u64, c: u64) -> f64 {
    return eng_jolt_hinge_get_angle(world, c);
}

// === Contacts (M4-T9; R-EDIT-9) ===================================================
//
// The contact manifolds Jolt reported during the LAST world_step — the
// debug overlay's point source and the game's impact-event feed (the
// shim's per-world ContactListener captures Added + Persisted every
// step; see eng_jolt.h for the listener contract: sleeping pairs stop
// reporting, the list rebuilds each step). Pure readout: the
// simulation is unaffected.

// Mirrors C's eng_jolt_contact field-for-field, padding-free (the u64s
// lead, then 4-byte fields; points is the flat f32[24] = C's
// points[8][3]; total 148) — test_jolt_debug.c pins the layout with
// _Static_asserts. Fixed arrays only (the f32[..k] metadata trap).
struct JoltContactRaw {
    body1: u64 = 0, // shim body handle (BodyID + 1)
    body2: u64 = 0,
    user_data1: u64 = 0, // the entity-id bridge
    user_data2: u64 = 0,
    normal: f32[3] = [0.0, 0.0, 0.0], // world space (1 -> 2)
    penetration_depth: f32 = 0.0,     // < 0 = speculative
    points: f32[24] = [0.0; 24],      // world, on body1; stride 3
    num_points: u32 = 0,              // <= 8 valid
}

extern fn eng_jolt_contact_count(world: u64) -> u32 = "eng_jolt_contact_count";
extern fn eng_jolt_contact_get(world: u64, index: u32, out: JoltContactRaw&)
    -> i32
    = "eng_jolt_contact_get";

/// One contact manifold of the world's last step (the readout below).
/// `body1`/`body2` are the Jolt body handles (Jolt sorts a pair by
/// BodyID); `entity1`/`entity2` the entity-id bridge (the user data
/// physics::body_add wrote — 0 when the body carries none); `normal`
/// the world-space manifold normal (direction body1 -> body2, the
/// direction that moves body 2 out of the collision); `points` the
/// first `num_points` world-space contact points on body 1's surface
/// (stride 3; the remaining slots are zero).
struct Contact {
    body1: u64 = 0,
    body2: u64 = 0,
    entity1: u32 = 0,
    entity2: u32 = 0,
    normal: vec3<f64> = vec3<f64> { 0.0, 0.0, 0.0 },
    penetration_depth: f64 = 0.0,
    num_points: i32 = 0,
    points: f32[24] = [0.0; 24],
}

/// Contact manifolds captured in `world`'s last step: 0 before the
/// first step, after a world_reset, or on an invalid handle. (Sleeping
/// body pairs are not reported — Jolt stops callbacking inactive
/// pairs.)
/// Example:
///     var world: u64 = physics::world_create();
///     var n = physics::contact_count(world);
fn contact_count(world: u64) -> i32 {
    if world == 0 { return 0; }
    return eng_jolt_contact_count(world) as i32;
}

/// Copy contact `index` of the last step into `out`. False on an
/// invalid world/index or a refused read (the shim zeroes the readout
/// on refusal).
/// Example:
///     var world: u64 = physics::world_create();
///     var c = physics::Contact { .. };
///     if physics::contact_get(world, 0, c) { /* c.points, c.normal */ }
fn contact_get(world: u64, index: i32, out: Contact&) -> bool {
    if world == 0 || index < 0 { return false; }
    var raw = JoltContactRaw { .. };
    if eng_jolt_contact_get(world, index as u32, raw) != 1 { return false; }
    out.body1 = raw.body1;
    out.body2 = raw.body2;
    out.entity1 = raw.user_data1 as u32;
    out.entity2 = raw.user_data2 as u32;
    out.normal = vec3<f64> { raw.normal[0], raw.normal[1], raw.normal[2] };
    out.penetration_depth = raw.penetration_depth;
    out.num_points = raw.num_points as i32;
    var k: i64 = 0;
    while k < 24 {
        out.points[k] = raw.points[k];
        k += 1;
    }
    return true;
}

// === Constraint readouts (M4-T9; R-EDIT-9) ========================================
//
// The shim is the single source of truth for constraints (physics keeps
// no constraint registry — T8's decision): these readouts enumerate the
// live handles and read each one's world anchor + hinge axis, for the
// editor's constraint gizmos and the debug overlay. The anchor is
// Jolt's own debug-draw readout — body 1's center-of-mass transform
// applied to the constraint's body-1-local point — so it rides the
// bodies (no step needed to see a moved body's anchor follow).

// Mirrors C's eng_jolt_constraint_anchor field-for-field, padding-free
// (the u64s lead, then 4-byte fields; 44 bytes of data) — pinned by
// test_jolt_debug.c.
struct JoltConstraintAnchorRaw {
    body1: u64 = 0,
    body2: u64 = 0,
    anchor: f32[3] = [0.0, 0.0, 0.0], // world space
    axis: f32[3] = [0.0, 0.0, 0.0],   // world hinge axis (zero = point)
    hinge: u32 = 0,                   // 1 = hinge, 0 = point
}

extern fn eng_jolt_constraint_get_handle(world: u64, index: u32, out: u64&)
    -> i32
    = "eng_jolt_constraint_get_handle";
extern fn eng_jolt_constraint_get_anchor(world: u64, constraint: u64,
                                         out: JoltConstraintAnchorRaw&) -> i32
    = "eng_jolt_constraint_get_anchor";

/// One constraint's world anchor readout: `anchor` the joint's current
/// world position (body 1's COM transform x its body-1-local point —
/// it rides the bodies), `axis` the hinge's world-space rotation axis
/// (zero for point constraints), `hinge` the kind, `body1`/`body2` the
/// constraint's body handles.
struct ConstraintAnchor {
    body1: u64 = 0,
    body2: u64 = 0,
    anchor: vec3<f64> = vec3<f64> { 0.0, 0.0, 0.0 },
    axis: vec3<f64> = vec3<f64> { 0.0, 0.0, 0.0 },
    hinge: bool = false,
}

/// The `index`-th live constraint's handle (creation order, dead slots
/// skipped), or 0 when the index is beyond the live count
/// (constraint_count) or the world is invalid.
/// Example:
///     var world: u64 = physics::world_create();
///     var i: i32 = 0;
///     while i < physics::constraint_count(world) as i32 {
///         let h = physics::constraint_handle_at(world, i);
///         i += 1;
///     }
fn constraint_handle_at(world: u64, index: i32) -> u64 {
    if world == 0 || index < 0 { return 0; }
    var h: u64 = 0;
    if eng_jolt_constraint_get_handle(world, index as u32, h) != 1 { return 0; }
    return h;
}

/// Copy `c`'s anchor readout into `out`. False on an invalid world/
/// handle (the shim zeroes the readout on refusal).
/// Example:
///     var world: u64 = physics::world_create();
///     var c: u64 = 0;   // a constraint handle
///     var a = physics::ConstraintAnchor { .. };
///     if physics::constraint_anchor(world, c, a) { /* a.anchor */ }
fn constraint_anchor(world: u64, c: u64, out: ConstraintAnchor&) -> bool {
    if world == 0 { return false; }
    var raw = JoltConstraintAnchorRaw { .. };
    if eng_jolt_constraint_get_anchor(world, c, raw) != 1 { return false; }
    out.body1 = raw.body1;
    out.body2 = raw.body2;
    out.anchor = vec3<f64> { raw.anchor[0], raw.anchor[1], raw.anchor[2] };
    out.axis = vec3<f64> { raw.axis[0], raw.axis[1], raw.axis[2] };
    out.hinge = raw.hinge == 1;
    return true;
}

// === Debug draw (M4-T9; R-EDIT-9) ===================================================
//
// The physics debug overlay: body shape wireframes, the last step's
// contact points and the constraint anchors — drawn through render's
// debug_lines path (render::DRAW_LINES: the mesh's own index list as
// line pairs). The Jolt DebugRenderer pattern: persistent unit
// wireframe meshes created once per device, one draw per item with a
// world = compose(pos, rot, scale) push constant. No per-frame mesh
// churn: the engine's mesh pool is a fixed budget with no update path,
// so per-frame batched line meshes are a dead end here — per-item
// draws are the sanctioned pattern (the draw-set budget note below).
//
// What is drawn, per live body of the registry:
//   - box      -> unit cube edges, scaled by the half-extents
//   - sphere   -> three orthogonal great circles, scaled by the radius
//   - capsule  -> rim circles + cylinder lines, scaled by (r, hh, r)
// plus a cross marker at every contact point (the manifold's body-1
// points) and at every constraint anchor (+ the hinge axis line).
// Characters get nothing (query-only — no body of their own).
//
// The draw poses come from the scene Transforms — tick()'s
// interpolated render poses — so the wireframes line up with the
// rendered meshes. Entity scale is NOT applied (v0 physics shapes are
// absolute meters; a scaled entity's wireframe traces the physics
// shape, not the visual mesh).
//
// Draw-set budget: one draw set per body, per contact point and per
// constraint (+ the hinge axis lines) against the pipeline's
// ENG_RENDER_MAX_DRAW_SETS (32 per frame per slot). Fixture/test scale
// is fine; a dense demo may need the budget raised (M4-T10's concern).
// A draw that hits the budget is refused by C (last_error set) and
// skipped — the overlay degrades, it never crashes the frame.

// The cvar (PLAN M4-T9's "enable/disable"): module state, set once by
// the game's console/config layer; world_reset does NOT touch it (a
// view setting, not simulation state).
var g_debug_draw: bool = false;

/// Enable/disable the physics debug overlay (the cvar; debug_draw is a
/// no-op while disabled — zero draws, the frame stats do not move).
/// Example:
///     physics::debug_draw_set(true);
fn debug_draw_set(enabled: bool) {
    g_debug_draw = enabled;
}

/// True while the debug overlay is enabled.
/// Example:
///     if physics::debug_draw_enabled() { /* the console toggled it */ }
fn debug_draw_enabled() -> bool {
    return g_debug_draw;
}

// The render externs for the wireframe meshes (the assets.goose
// procedural-upload precedent: create + fence-wait before first use;
// destroy exists but the meshes live for the process — a few KB each).
extern fn eng_render_mesh_create(device: u64, verts: f32[:],
                                 vert_count: i64, indices: u32[:],
                                 index_count: i64) -> u64
    = "eng_render_mesh_create";
extern fn eng_render_mesh_wait(mesh: u64) -> i32 = "eng_render_mesh_wait";
extern fn eng_render_mesh_destroy(mesh: u64) = "eng_render_mesh_destroy";

// private: the debug mesh builders' vertex writer — the dbg_mesh_*
// functions fill their buffers through it.
// One debug-mesh vertex: pos + a +Y normal (the shader normalizes
// i.nrm — a zero normal would NaN) + zero tangent (the degenerate-
// tangent fallback keeps the normal) + zero uv. 12 floats =
// MESH_VERTEX_FLOATS; the resize fill zeroes the rest. The dynamic
// array binds by reference (§4.1: never copied implicitly) — the
// writes land in the caller's buffer.
fn dbg_vert(out: f32[>..]&, i: i64, x: f64, y: f64, z: f64) {
    let o = i * 12;
    out[o]     = x as f32;
    out[o + 1] = y as f32;
    out[o + 2] = z as f32;
    out[o + 4] = 1.0; // the normal's y
}

// private: the debug mesh builders' upload path — the dbg_mesh_*
// functions create through it.
// Upload one debug mesh (create + wait — the async staging ring must
// fence before the first draw; the assets::mesh_wait precedent). 0 on
// refusal (the cache logs once). The arrays bind as slices (views —
// §4.1: a dynamic array is never copied implicitly).
fn dbg_upload(device: u64, verts: f32[:], vert_count: i64,
              idx: u32[:], index_count: i64) -> u64 {
    let h = eng_render_mesh_create(device, verts, vert_count, idx,
                                   index_count);
    if h == 0 { return 0; }
    if eng_render_mesh_wait(h) != 0 { return 0; }
    return h;
}

// private: the debug overlay's unit box mesh — dbg_meshes_ready
// creates it, debug_draw scales and draws it.
// The unit box: 8 corners at +/-1, the 12 edges as index pairs (the
// corner pairs differing in exactly one bit). Scaled by the half-
// extents it traces any box.
fn dbg_mesh_box(device: u64) -> u64 {
    var verts: f32[>..] = [];
    verts.resize(8 * 12, 0.0);
    let px: f64[8] = [-1.0,  1.0, -1.0,  1.0, -1.0,  1.0, -1.0,  1.0];
    let py: f64[8] = [-1.0, -1.0,  1.0,  1.0, -1.0, -1.0,  1.0,  1.0];
    let pz: f64[8] = [-1.0, -1.0, -1.0, -1.0,  1.0,  1.0,  1.0,  1.0];
    var v: i64 = 0;
    while v < 8 {
        dbg_vert(verts, v, px[v], py[v], pz[v]);
        v += 1;
    }
    var idx: u32[>..] = [0, 1,  2, 3,  4, 5,  6, 7,
                         0, 2,  1, 3,  4, 6,  5, 7,
                         0, 4,  1, 5,  2, 6,  3, 7];
    return dbg_upload(device, verts, 8, idx, 24);
}

// private: the debug overlay's unit sphere mesh — dbg_meshes_ready
// creates it, debug_draw scales and draws it.
// The unit sphere: three orthogonal great circles (XY, XZ, YZ), 16
// segments each — the classic debug-sphere read at any size. Every
// segment carries its own vertex pair (LINE_LIST pairs; no sharing to
// get wrong). Scaled by the radius.
fn dbg_mesh_sphere(device: u64) -> u64 {
    var verts: f32[>..] = [];
    verts.resize(96 * 12, 0.0);
    var idx: u32[>..] = [];
    var v: i64 = 0;
    var c: i64 = 0;
    while c < 3 {
        var s: i64 = 0;
        while s < 16 {
            let a = s as f64 * 2.0 * PI / 16.0;
            let b = (s + 1) as f64 * 2.0 * PI / 16.0;
            let ca = cos(a);
            let sa = sin(a);
            let cb = cos(b);
            let sb = sin(b);
            var p0 = vec3<f64> { 0.0, 0.0, 0.0 };
            var p1 = vec3<f64> { 0.0, 0.0, 0.0 };
            if c == 0 {
                p0 = vec3<f64> { ca, sa, 0.0 };
                p1 = vec3<f64> { cb, sb, 0.0 };
            } else if c == 1 {
                p0 = vec3<f64> { ca, 0.0, sa };
                p1 = vec3<f64> { cb, 0.0, sb };
            } else {
                p0 = vec3<f64> { 0.0, ca, sa };
                p1 = vec3<f64> { 0.0, cb, sb };
            }
            dbg_vert(verts, v, p0.x, p0.y, p0.z);
            dbg_vert(verts, v + 1, p1.x, p1.y, p1.z);
            idx.push(v as u32);
            idx.push((v + 1) as u32);
            v += 2;
            s += 1;
        }
        c += 1;
    }
    return dbg_upload(device, verts, 96, idx, 96);
}

// private: the debug overlay's unit capsule mesh — dbg_meshes_ready
// creates it, debug_draw scales and draws it.
// The unit capsule (radius 1, cylinder half-height 1): the two rim
// circles (16 segments each) + 4 cylinder lines at the cardinal
// points. Scaled (r, hh, r) it traces any capsule's rims and silhouette
// lines (the cap hemispheres read from the rims).
fn dbg_mesh_capsule(device: u64) -> u64 {
    var verts: f32[>..] = [];
    verts.resize(72 * 12, 0.0);
    var idx: u32[>..] = [];
    var v: i64 = 0;
    var ring: i64 = 0;
    while ring < 2 {
        let y = if ring == 0 { 1.0 } else { -1.0 };
        var s: i64 = 0;
        while s < 16 {
            let a = s as f64 * 2.0 * PI / 16.0;
            let b = (s + 1) as f64 * 2.0 * PI / 16.0;
            dbg_vert(verts, v, cos(a), y, sin(a));
            dbg_vert(verts, v + 1, cos(b), y, sin(b));
            idx.push(v as u32);
            idx.push((v + 1) as u32);
            v += 2;
            s += 1;
        }
        ring += 1;
    }
    let vx: f64[4] = [1.0, 0.0, -1.0, 0.0];
    let vz: f64[4] = [0.0, 1.0,  0.0, -1.0];
    var k: i64 = 0;
    while k < 4 {
        dbg_vert(verts, v, vx[k], -1.0, vz[k]);
        dbg_vert(verts, v + 1, vx[k], 1.0, vz[k]);
        idx.push(v as u32);
        idx.push((v + 1) as u32);
        v += 2;
        k += 1;
    }
    return dbg_upload(device, verts, 72, idx, 72);
}

// private: the debug overlay's contact-cross mesh — dbg_meshes_ready
// creates it, debug_draw scales and draws it.
// The 3-axis marker (Jolt's DrawMarker): unit segments along each axis
// through the origin; scaled by the marker size. Contact crosses +
// constraint anchors.
fn dbg_mesh_cross(device: u64) -> u64 {
    var verts: f32[>..] = [];
    verts.resize(6 * 12, 0.0);
    dbg_vert(verts, 0, -1.0, 0.0, 0.0);
    dbg_vert(verts, 1,  1.0, 0.0, 0.0);
    dbg_vert(verts, 2, 0.0, -1.0, 0.0);
    dbg_vert(verts, 3, 0.0,  1.0, 0.0);
    dbg_vert(verts, 4, 0.0, 0.0, -1.0);
    dbg_vert(verts, 5, 0.0, 0.0,  1.0);
    var idx: u32[>..] = [0, 1, 2, 3, 4, 5];
    return dbg_upload(device, verts, 6, idx, 6);
}

// private: the debug overlay's hinge-axis mesh — dbg_meshes_ready
// creates it, debug_draw scales/rotates it.
// The unit +X segment (the hinge-axis line): origin to (1, 0, 0);
// drawn scaled (len, 1, 1) and rotated X -> the world axis.
fn dbg_mesh_axis(device: u64) -> u64 {
    var verts: f32[>..] = [];
    verts.resize(2 * 12, 0.0);
    dbg_vert(verts, 0, 0.0, 0.0, 0.0);
    dbg_vert(verts, 1, 1.0, 0.0, 0.0);
    var idx: u32[>..] = [0, 1];
    return dbg_upload(device, verts, 2, idx, 2);
}

// The mesh cache: created lazily on first use, per device. A device
// change recreates them (the old handles are destroyed — the meshes
// live for the process otherwise; a few KB each).
var g_dbg_device:  u64 = 0;
var g_dbg_box:     u64 = 0;
var g_dbg_sphere:  u64 = 0;
var g_dbg_capsule: u64 = 0;
var g_dbg_cross:   u64 = 0;
var g_dbg_axis:    u64 = 0;
var g_dbg_logged:  bool = false;

// private: debug_draw's mesh-cache gate — the overlay checks it before
// drawing (it creates the five unit meshes on first use).
/// True when all five unit wireframe meshes are live for `device`
/// (creating them on first use — the upload fences before the return).
fn dbg_meshes_ready(device: u64) -> bool {
    if g_dbg_device == device && g_dbg_box != 0 && g_dbg_sphere != 0 &&
        g_dbg_capsule != 0 && g_dbg_cross != 0 && g_dbg_axis != 0 {
        return true;
    }
    if g_dbg_device != 0 {
        // A device change: drop the old handles (safe no-ops on an
        // invalid handle; the stub build's destroy is a no-op too).
        eng_render_mesh_destroy(g_dbg_box);
        eng_render_mesh_destroy(g_dbg_sphere);
        eng_render_mesh_destroy(g_dbg_capsule);
        eng_render_mesh_destroy(g_dbg_cross);
        eng_render_mesh_destroy(g_dbg_axis);
    }
    g_dbg_box     = dbg_mesh_box(device);
    g_dbg_sphere  = dbg_mesh_sphere(device);
    g_dbg_capsule = dbg_mesh_capsule(device);
    g_dbg_cross   = dbg_mesh_cross(device);
    g_dbg_axis    = dbg_mesh_axis(device);
    if g_dbg_box == 0 || g_dbg_sphere == 0 || g_dbg_capsule == 0 ||
        g_dbg_cross == 0 || g_dbg_axis == 0 {
        g_dbg_box = 0;
        g_dbg_sphere = 0;
        g_dbg_capsule = 0;
        g_dbg_cross = 0;
        g_dbg_axis = 0;
        if !g_dbg_logged {
            engine::log("physics: debug wireframe mesh upload failed",
                        engine::LOG_ERROR, "physics");
            g_dbg_logged = true;
        }
        return false;
    }
    g_dbg_device = device;
    return true;
}

// private: debug_draw's matrix conversion — the overlay's draw_mesh_ex
// pushes go through it.
// Column-major f32 world matrix (the draw_mesh_ex push constant): the
// 02_lit pattern — compose returns the columns, the push is
// column-major.
fn mat4_f32(m: vec4<f64>[4]) -> f32[16] {
    return [m[0].x as f32, m[0].y as f32, m[0].z as f32, m[0].w as f32,
            m[1].x as f32, m[1].y as f32, m[1].z as f32, m[1].w as f32,
            m[2].x as f32, m[2].y as f32, m[2].z as f32, m[2].w as f32,
            m[3].x as f32, m[3].y as f32, m[3].z as f32, m[3].w as f32];
}

/// Draw the physics debug overlay for `world` (M4-T9, R-EDIT-9): body
/// shape wireframes, the last step's contact points and the constraint
/// anchors, through render's DRAW_LINES pass. No-op (0) while the cvar
/// is off; ERR_BAD_ARG on a bad world/handle or a failed mesh upload
/// (logged once).
///
/// Call once per frame inside the scene pass, AFTER tick() — the draw
/// poses are the Transforms' interpolated render poses, so the
/// wireframes line up with the rendered meshes. `device` is the render
/// device (render::init's return) the wireframe meshes live on. The
/// material/frame/texture/sampler/light blocks are the scene
/// pipeline's (the same ones draw_mesh_ex takes) — pass an emissive
/// material so the overlay reads as a flat debug color (the 145
/// wireframe/bounds pattern); per-category colors = several calls with
/// different materials.
/// Example:
///     var sc = render::Swapchain { .. };
///     var pipe = render::Pipeline { .. };
///     var device: u64 = 0;
///     var world: u64 = physics::world_create();
///     var mat: f32[>..] = [];
///     var frame48: f32[>..] = [];
///     var tex: u64[>..] = [];
///     var samp: u64[>..] = [];
///     var lights: f32[>..] = [];
///     physics::debug_draw_set(true);
///     // ...in the scene pass, after tick():
///     physics::debug_draw(sc, pipe, device, world, mat, frame48,
///                         tex, samp, lights);
fn debug_draw(sc: render::Swapchain&, p: render::Pipeline&, device: u64,
              world: u64, material: const f32[:], frame: const f32[:],
              textures: const u64[:], samplers: const u64[:],
              lights: const f32[:]) -> i32 {
    if !g_debug_draw { return 0; }
    if world == 0 || sc.handle == 0 || p.handle == 0 { return ERR_BAD_ARG; }
    if !dbg_meshes_ready(device) { return ERR_BAD_ARG; }

    // Body shape wireframes: the registry's live bodies of this world,
    // posed by the scene Transform (tick's interpolated render pose).
    var i: i64 = 0;
    while i < g_reg_world.len {
        if g_reg_world[i] == world {
            let e = g_reg_entity[i];
            let rb, has_rb = scene::rigid_body_get(e);
            let t, has_t = scene::transform_get(e);
            if has_rb && has_t {
                var mesh: u64 = 0;
                var s = vec3<f64> { 1.0, 1.0, 1.0 };
                if rb.shape == scene::SHAPE_BOX {
                    mesh = g_dbg_box;
                    s = vec3<f64> { rb.dims.x, rb.dims.y, rb.dims.z };
                } else if rb.shape == scene::SHAPE_SPHERE {
                    mesh = g_dbg_sphere;
                    s = vec3<f64> { rb.dims.x, rb.dims.x, rb.dims.x };
                } else if rb.shape == scene::SHAPE_CAPSULE {
                    mesh = g_dbg_capsule;
                    s = vec3<f64> { rb.dims.x, rb.dims.y, rb.dims.x };
                }
                if mesh != 0 {
                    let w = mat4_f32(compose(t.pos, t.rot, s));
                    render::draw_mesh_ex(sc, p, mesh, render::DRAW_LINES,
                                         material, frame, textures, samplers,
                                         w, lights);
                }
            }
        }
        i += 1;
    }

    // Contacts: a cross marker at every point of every manifold of the
    // last step (Jolt's DrawState pattern).
    let idq = quat<f64> { 0.0, 0.0, 0.0, 1.0 };
    var n = eng_jolt_contact_count(world);
    var ci: i64 = 0;
    while ci < n {
        var raw = JoltContactRaw { .. };
        if eng_jolt_contact_get(world, ci as u32, raw) == 1 {
            var k: i64 = 0;
            while k < raw.num_points {
                let pos = vec3<f64> { raw.points[k * 3],
                                      raw.points[k * 3 + 1],
                                      raw.points[k * 3 + 2] };
                let w = mat4_f32(compose(pos, idq,
                                         vec3<f64> { 0.08, 0.08, 0.08 }));
                render::draw_mesh_ex(sc, p, g_dbg_cross, render::DRAW_LINES,
                                     material, frame, textures, samplers,
                                     w, lights);
                k += 1;
            }
        }
        ci += 1;
    }

    // Constraints: a cross marker at each anchor (+ the hinge axis
    // line — Jolt's DrawConstraint pattern).
    var nc = eng_jolt_constraint_count(world);
    var zi: i64 = 0;
    while zi < nc {
        var h: u64 = 0;
        if eng_jolt_constraint_get_handle(world, zi as u32, h) == 1 {
            var raw = JoltConstraintAnchorRaw { .. };
            if eng_jolt_constraint_get_anchor(world, h, raw) == 1 {
                let pos = vec3<f64> { raw.anchor[0], raw.anchor[1],
                                      raw.anchor[2] };
                let w = mat4_f32(compose(pos, idq,
                                         vec3<f64> { 0.1, 0.1, 0.1 }));
                render::draw_mesh_ex(sc, p, g_dbg_cross, render::DRAW_LINES,
                                     material, frame, textures, samplers,
                                     w, lights);
                if raw.hinge == 1 {
                    let axis = vec3<f64> { raw.axis[0], raw.axis[1],
                                           raw.axis[2] };
                    // The axis is unit by construction (the shim
                    // normalizes); the length gate is belt-and-braces.
                    if axis.x * axis.x + axis.y * axis.y +
                        axis.z * axis.z > 0.25 {
                        let q = rotation(vec3<f64> { 1.0, 0.0, 0.0 }, axis);
                        let w2 = mat4_f32(compose(pos, q,
                                                  vec3<f64> { 0.3, 1.0, 1.0 }));
                        render::draw_mesh_ex(sc, p, g_dbg_axis,
                                             render::DRAW_LINES, material,
                                             frame, textures, samplers,
                                             w2, lights);
                    }
                }
            }
        }
        zi += 1;
    }
    return 0;
}
