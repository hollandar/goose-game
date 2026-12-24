// scene — the entity arena, the built-in components, the transform
// hierarchy and scene serialization (M1-T11; R-ENT-1/3 and R-ENT-4's v0
// subset, DESIGN §10).
//
// Pure Goose (DESIGN §3's module table: scene has no native side). The
// shape follows DESIGN §10 exactly:
// - Entities are generation-checked u32 ids over a slot arena (§10.1):
//   (index:22 | generation:10), generation 1..1023, so the packed value
//   0 (ENTITY_NONE) can never name a live entity and a stale handle is a
//   detectable error, never aliasing (R-ENT-1).
// - Components are plain fixed-size structs in slot-indexed parallel
//   arrays — contiguous per component type (§10.2). v0 ships Transform,
//   WorldTransform, MeshRenderer and Light (M2-T1: kind/color/
//   intensity/range/spot cones/shadow flags — the light-list builder
//   consumes them); Camera stays in the camera module until the render
//   views read it, and game-owned components are the M5-T2 story
//   (DESIGN §10.3). M5-T1: deleted slots join a free list (LIFO) that
//   entity_new pops before the linear scan — O(1) reuse; the generation
//   bump still kills every stale handle (a reused slot never aliases).
// - The hierarchy is Transform.parent plus child/sibling links, with a
//   dirty-flag world-transform cascade (§10.2's "world-transform
//   cascade"): any write that changes a world marks the whole subtree
//   dirty, and the recompute half walks each dirty entity up to the
//   first clean ancestor, then down. R-ENT-3.
// - Scenes save as a versioned little-endian binary (§10.5, std binary
//   module): header, environment record, asset path table (path +
//   content hash — never handles, R-ENT-4), entity records with a
//   component bitmask and hierarchy. Runtime state (dirty/valid flags,
//   cached worlds, child links) is never stored — it is recomputed on
//   load, which is what makes save -> load -> save byte-identical
//   (pinned by test/unit/110_scene's round-trip hash check).
// - The per-view light list (M2-T1, R-REN-5): light_list_build culls
//   the scene's Light components (frustum overlap of each punctual
//   light's range sphere; directional lights are never culled) and
//   packs the survivors — directional first, then punctual in slot
//   order — into the shader's storage-buffer block, dropping (and
//   warning about) anything past the budget. The block layout mirrors
//   mesh_pbr.slang's LightBlock; render.goose's draw_mesh carries it.
//   The culling/ordering walk lives in light_picks alone, shared with
//   spot_shadow_pack (M2-T4, R-REN-6, ADR-12): the block's records and
//   the SHADOWS frame block's spot slots come from ONE walk, so a
//   light's slot index (the record's spot_dir.w) always matches the
//   tile spot_shadow_pack fitted for it.
//
// - The event bus (M3-T7, DESIGN §5.3, R-LOOP-3): typed flat events
//   in one FIFO queue (kind-tagged; per-kind FIFO is the subsequence
//   property), polled once per frame — no callbacks (§5.1). The
//   animation family opens it (clip markers routed from the game's
//   playback queues; anim stays pure); M5-T7 completes the typed kind
//   set + pooling. Transient: never serialized, cleared with the
//   world.
//
// - M5-T1 (entity & hierarchy polish, R-ENT-1/3/7): set_parent
//   reparents with an optional world-preserving bake (the local becomes
//   inverse(parent_world) * world, TRS-decomposed); the Name component
//   (DESIGN §10.2's Name row — inline u8[..64], serialized by scene v4);
//   delete safety completes R-ENT-7 —
//   entity_delete emits EV_ENTITY_DESTROYED (the entity family opens)
//   and the deleted RigidBody's Jolt body dies in physics' registry
//   sweep (the next world_step/sync/tick — scene never calls physics,
//   the layering); entity_delete_many is the bulk delete path.
//
// - M5-T3 (scene serialization v1, R-ENT-4/6): scene v4 serializes the
//   Name component; parse_scene is the one strict reader (shared by
//   load and prefabs — a fragment can never validate one way and apply
//   another); prefab_instantiate copies a saved fragment into the live
//   scene with root placement + name overrides and 1-based asset-table
//   remapping (asset_add dedups by path — R-ASSET-4); loader diagnostics
//   stay typed (ERR_VERSION / ERR_FORMAT / ERR_BAD_ARG) — corruption
//   never crashes and never half-loads (test/unit/198_serialization
//   fuzzes every truncation prefix).
//
// Conventions (pinned by test/unit/110_scene against hand-computed values):
// - Transform local = compose(pos, rot, scale) (quat::compose: scale,
//   then rotate, then translate); world = parent_world * local, roots
//   having identity as the parent. Column-major mat4, right-handed y-up
//   (the geometry/render convention).
// - Asset references are 1-based scene asset-table indices (asset_add);
//   0 means none everywhere (the repo's invalid-handle convention).
// - Errors are negative codes (ERR_*); load() also logs the detailed
//   reason to stderr via engine::log. On any failure load leaves the
//   scene empty.
// - Floats keep their bits exactly in the file (binary's f64 reads/
//   writes go through the bit casts), so a round-trip is exact, not
//   merely tolerant.
namespace scene;

import std;
import vec;    // vec3/vec4 (bare, like geometry/camera)
import mat;    // mul (bare)
import quat;   // compose, angle_axis (bare)
import math;   // cos/radians (spot cone cosines, M2-T1), pow (cascade
// splits, M2-T3b)
import binary; // scene file reads/writes — namespaced: binary::reader etc.
import engine; // log facade for load diagnostics (assets' pattern)
import geometry; // Frustum + sphere overlap (the light-list cull, M2-T1)
import render_bindings; // reflected light-list block layout (M2-T1)

/// Module name, for import verification and diagnostics.
/// Example:
///     let n = scene::name();   // "scene"
fn name() -> u8[:] { "scene" }

// === Error codes ==============================================================

/// Success is 0; failures are negative (the repo convention — see
/// project.md). Every failing entry point names its code; load() logs
/// the detailed reason too.
const ERR_NO_ENTITY:    i32 = -1; // stale or unknown entity handle
const ERR_NO_COMPONENT: i32 = -2; // entity exists; the component does not
const ERR_BAD_ARG:      i32 = -3; // bad argument (cycle, bad index, bad path)
const ERR_VERSION:      i32 = -4; // scene file version not understood
const ERR_FORMAT:       i32 = -5; // scene file corrupt/truncated/unknown bits
const ERR_CAPACITY:     i32 = -6; // arena full (ENTITY_MAX_SLOTS reached)
const ERR_NO_ASSET:     i32 = -7; // asset index out of range

/// A short static description of a code, for logs and UIs (load() logs
/// the detailed reason itself).
/// Example:
///     print(scene::error_string(scene::ERR_VERSION));
fn error_string(code: i32) -> u8[:] {
    if code == 0 { return "ok"; }
    if code == ERR_NO_ENTITY { return "no such entity (stale handle?)"; }
    if code == ERR_NO_COMPONENT { return "entity has no such component"; }
    if code == ERR_BAD_ARG { return "bad argument"; }
    if code == ERR_VERSION { return "scene file version not supported"; }
    if code == ERR_FORMAT { return "scene file is corrupt or truncated"; }
    if code == ERR_CAPACITY { return "entity arena full"; }
    if code == ERR_NO_ASSET { return "asset index out of range"; }
    return "unknown error";
}

// === Entity arena (R-ENT-1, DESIGN §10.1) ======================================

/// Entity handle layout: (index:22 | generation:10). Live generations run
/// 1..1023 (generation 0 never names a live entity), so ENTITY_NONE — the
/// packed 0 — is the universal invalid handle, and entity 0's first use
/// packs to 1 << 22, never 0.
const ENTITY_NONE:           u32 = 0;
const ENTITY_GEN_SHIFT:      u32 = 22;
const ENTITY_INDEX_MASK:     u32 = 0x003FFFFF;  // (1 << 22) - 1
const ENTITY_MAX_GENERATION: u32 = 1023;        // (1 << 10) - 1
const ENTITY_MAX_SLOTS:      u32 = 4194304;     // 1 << 22

/// Pack a slot index + generation into a handle.
/// Example:
///     let e = scene::entity_pack(3, 1);
fn entity_pack(index: u32, generation: u32) -> u32 {
    return index | (generation << ENTITY_GEN_SHIFT);
}

/// The slot index a handle names (meaningless unless entity_valid).
/// Example:
///     var e = scene::entity_new();
///     let i = scene::entity_index(e);
fn entity_index(e: u32) -> u32 { return e & ENTITY_INDEX_MASK; }

/// The generation a handle carries (meaningless unless entity_valid).
/// Example:
///     var e = scene::entity_new();
///     let g = scene::entity_generation(e);
fn entity_generation(e: u32) -> u32 { return e >> ENTITY_GEN_SHIFT; }

/// True when `e` names a live entity: the slot is used and the handle's
/// generation matches the slot's current one. Every stale handle — a
/// deleted entity, a never-created one, ENTITY_NONE — fails here (R-ENT-1).
/// Example:
///     var e = scene::entity_new();
///     if scene::entity_valid(e) { }
fn entity_valid(e: u32) -> bool {
    if e == ENTITY_NONE { return false; }
    let i = entity_index(e) as i64;
    if i >= g_slot_used.len { return false; }
    return g_slot_used[i] && g_slot_gen[i] == entity_generation(e);
}

// Arena state: the slot-indexed parallel arrays (DESIGN §10.2's dense
// per-component-type storage). Declared after the component structs below.

// === Components (R-ENT-2, DESIGN §10.2) =========================================

/// Component-bitmask bits — an entity record's `mask` field and
/// component_mask()'s bits.
const COMP_TRANSFORM:     u32 = 1;
const COMP_MESH_RENDERER: u32 = 2;
// M2-T1 (R-ENT-2's Light row): the light component. Bit 3 (value 4) —
// scene v1 files that carried mask 4 for an unknown bit are version-
// rejected before the mask check ever sees them.
const COMP_LIGHT: u32 = 4;
// M4-T4 (DESIGN §10.2's RigidBody row): the physics body component.
// Bit 4 (value 8) — scene v2 files predate it and are version-rejected
// before the mask check ever sees them.
const COMP_RIGID_BODY: u32 = 8;
// M5-T1 (DESIGN §10.2's Name row): the entity name (editor/hierarchy).
// Bit 5 (value 16) — serialized by scene v4 (M5-T3): the record's name
// bytes ride after the RigidBody payload (before the Editor payload
// M6-T5 added), and load / prefab_instantiate restore them into the
// inline small string.
const COMP_NAME: u32 = 16;
// M6-T5 (R-EDIT-3's visibility/lock toggles): the editor-state
// component (DESIGN §10.2's Editor row). Bit 6 (value 32) — additive
// within v4 (an optional bit: files without it load with defaults,
// editor_visible/editor_locked read true/false), serialized after the
// Name payload. 110_scene's unknown-bit test moved to bit 7 when this
// bit landed (its comment tracks the next free bit).
const COMP_EDITOR: u32 = 32;
/// Every bit the current format knows how to store and load. A scene
/// file with other bits set is ERR_FORMAT (strict; the diagnostic names
/// the offending bits). As of v4 this is every known component — there
/// are no runtime-only bits left to mask out of save().
const COMP_ALL: u32 = COMP_TRANSFORM | COMP_MESH_RENDERER | COMP_LIGHT |
                      COMP_RIGID_BODY | COMP_NAME | COMP_EDITOR;

/// Local transform + hierarchy link + dirty flag (DESIGN §10.2's
/// Transform row). `parent` is an entity handle (ENTITY_NONE = root);
/// transform_set is the only way to change it — the child/sibling link
/// bookkeeping and the cycle guard live there. `dirty` is cascade state:
/// true means the cached WorldTransform is stale (or never computed);
/// never set it by hand.
struct Transform {
    pos:    vec3<f64> = vec3<f64> { 0.0, 0.0, 0.0 },
    rot:    quat<f64> = quat<f64> { 0.0, 0.0, 0.0, 1.0 },
    scale:  vec3<f64> = vec3<f64> { 1.0, 1.0, 1.0 },
    parent: u32       = ENTITY_NONE,
    dirty:  bool      = true,
}

/// The cached world matrix (column-major, the mat layout) + validity.
/// Owned by the cascade: read it through world_transform_get, never
/// write it.
struct WorldTransform {
    matrix: vec4<f64>[4] = [
        vec4<f64> { 1.0, 0.0, 0.0, 0.0 },
        vec4<f64> { 0.0, 1.0, 0.0, 0.0 },
        vec4<f64> { 0.0, 0.0, 1.0, 0.0 },
        vec4<f64> { 0.0, 0.0, 0.0, 1.0 },
    ],
    valid: bool = false,
}

/// Mesh draw reference. mesh/material are scene asset-table indices
/// (asset_add; 0 = none) — never GPU handles, never raw pointers
/// (R-ENT-4: assets by path + hash). flags: bit0 cast-shadows /
/// bit1 receive-shadows are read by the renderer from M2-T3a on (the
/// shadow pass draws bit0 entities; the SHADOWS shader variants
/// receive); v0 stores them only. Bounds are not stored — the mesh's
/// own bounds (assets) transformed by the world matrix answer that.
struct MeshRenderer {
    mesh:     u32 = 0,
    material: u32 = 0,
    flags:    i32 = 0,
}

/// Light kinds (Light.kind — DESIGN §10.2's Light row). Directional
/// lights shine along the entity's world -Z (the camera's forward
/// convention); point/spot lights emit from the entity's world
/// translation.
const LIGHT_DIRECTIONAL: i32 = 0;
const LIGHT_POINT:       i32 = 1;
const LIGHT_SPOT:        i32 = 2;

/// A light source (M2-T1, R-REN-5): kind, linear color, intensity
/// multiplier, range (punctual), spot cone half-angles (degrees; spot
/// only), and the cast-shadow flag (read by M2-T3a's shadow pass —
/// stored from here on). Placement comes from the entity's Transform:
/// directional uses the world +Z axis as the direction TOWARD the
/// light (it shines along -Z), punctual lights use the world
/// translation. light_list_build consumes these into the shader's
/// storage-buffer block (frustum + range culling, budget drops).
struct Light {
    kind:      i32       = LIGHT_DIRECTIONAL,
    color:     vec3<f64> = vec3<f64> { 1.0, 1.0, 1.0 }, // linear
    intensity: f64       = 1.0,
    range:     f64       = 10.0,    // point/spot (m); directional ignores
    inner_deg: f64       = 0.0,     // spot inner cone half-angle (deg)
    outer_deg: f64       = 30.0,    // spot outer cone half-angle (deg)
    shadows:   bool      = false,   // M2-T3a reads it; stored from here
}

// RigidBody shape kinds — fixed-size dispatch for physics::body_add
// (M4-T4). The dims field carries the per-kind geometry (see the struct).
const SHAPE_BOX:     i32 = 0; // dims = half-extents (Jolt's BoxShape convention)
const SHAPE_SPHERE:  i32 = 1; // dims.x = radius
const SHAPE_CAPSULE: i32 = 2; // dims.x = radius, dims.y = cylinder half-height

// RigidBody motion types (R-PHY-3) — mirror the shim's ENG_JOLT_MOTION_*
// constants; physics.goose maps them 1:1 onto the Jolt body creation.
const MOTION_STATIC:    i32 = 0; // immovable (level geometry); never simulated
const MOTION_KINEMATIC: i32 = 1; // velocity/teleport driven; pushes dynamics
const MOTION_DYNAMIC:   i32 = 2; // fully simulated (forces, impulses, contacts)

/// The physics body description (DESIGN §10.2's RigidBody row: body
/// handle, mass, shape kind, friction/restitution, layer). Pure data —
/// scene never calls physics; physics.goose is the system that reads
/// this + the entity's Transform to create/destroy the Jolt body and
/// writes the handle back into `body`. Sentinels: mass < 0 = derive from
/// shape density x volume; friction/restitution < 0 = the shim's Jolt
/// defaults (0.2 / 0.0); layer < 0 = derive from the motion type
/// (R-PHY-8's per-body layer). The `body` field is runtime state (a Jolt
/// handle, 0 = none yet): save/load serializes the description only, so
/// a loaded scene has body == 0 until physics::body_add runs.
/// Example:
///     scene::rigid_body_set(e, scene::RigidBody {
///         shape: scene::SHAPE_SPHERE,
///         dims:  vec3<f64> { 0.5, 0.0, 0.0 },   // radius 0.5
///         mass:  2.0,
///     });
struct RigidBody {
    body:        u64       = 0,         // Jolt body handle (physics-owned; 0 = none)
    shape:       i32       = SHAPE_BOX, // SHAPE_* above
    dims:        vec3<f64> = vec3<f64> { 0.5, 0.5, 0.5 },
    motion:      i32       = MOTION_DYNAMIC, // MOTION_* above
    mass:        f64       = -1.0,  // kg; < 0 = shape-derived
    friction:    f64       = -1.0,  // < 0 = Jolt default (0.2)
    restitution: f64       = -1.0,  // < 0 = Jolt default (0.0)
    layer:       i32       = -1,    // object layer; < 0 = derive from motion
}

/// The editor-state component (M6-T5, R-EDIT-3): the hierarchy
/// panel's per-entity toggles. `visible` — the editor's viewport skips
/// the entity's draws when false (the non-editor render path never
/// reads it: the golden gate stays untouched). `locked` — the gizmo
/// drags refuse to write a locked entity's transform. Both default to
/// the permissive value, so entities WITHOUT the component behave
/// exactly as before (editor_visible = true, editor_locked = false);
/// the toggles add the component on first write. Serialized as two
/// 0/1 bytes (save/load + prefab_instantiate restore them).
/// Example:
///     scene::editor_set_visible(e, false);
///     let vis = scene::editor_visible(e);
struct Editor {
    visible: bool = true,
    locked:  bool = false,
}

/// The scene's environment record (DESIGN §10.4/§10.5): the sky
/// parameters plus the environment texture as an asset-table index.
/// The runtime sky singleton is sky::Environment (GPU handles); the
/// game bridges the two — resolve `tex` through the assets registry and
/// copy the rest into sky::set_environment.
struct Environment {
    tex:       u32  = 0,   // asset index (0 = none)
    yaw:       f32  = 0.0, // Euler rotation, radians
    pitch:     f32  = 0.0,
    roll:      f32  = 0.0,
    intensity: f32  = 1.0, // radiance multiplier / exposure
    cubemap:   bool = false,
}

/// One asset-table entry: path + content hash (the FNV-1a over the file
/// bytes the assets registry records — R-ENT-4's "path + stable id").
/// Indices are 1-based: asset_add returns 1..count; 0 is none/invalid.
struct AssetEntry {
    path: u8[..256] = "",
    hash: u64       = 0,
}

// The arena + component state (slot-indexed; see the header). Globals
// initialize in declaration order, so every struct they name is above.
var g_slot_used:    bool[>..]           = [];
var g_slot_gen:     u32[>..]            = [];
var g_comp_mask:    u32[>..]            = [];
var g_transforms:   Transform[>..]      = [];
var g_worlds:       WorldTransform[>..] = [];
var g_meshes:       MeshRenderer[>..]   = [];
var g_lights:       Light[>..]          = [];
var g_rigid_bodies: RigidBody[>..]      = [];
var g_child_head:   u32[>..]            = []; // first child's handle (NONE = none)
var g_next_sibling: u32[>..]            = []; // next sibling's handle (NONE = last)
var g_names:        u8[..64][>..]       = []; // M5-T1: per-slot name (DESIGN §10.2's Name row)
var g_editors:      Editor[>..]         = []; // M6-T5: per-slot editor state (visible/locked)
var g_assets:       AssetEntry[>..]     = [];
// M5-T1: the free-slot stack (LIFO) — entity_delete pushes the dead
// slot, entity_new pops it before the linear scan (O(1) reuse; the
// generation bump keeps every stale handle dead). Empty after clear()
// and load() — the linear scan is the ground truth, the list only
// accelerates.
var g_free: u32[>..]    = [];
var g_env:  Environment = Environment { .. };

// === Arena internals ============================================================

// private: the slot pool's grow-or-fail primitive.
/// Grow every slot-indexed array so slot `i` exists.
fn slot_ensure(i: i64) {
    while g_slot_used.len <= i {
        g_slot_used.push(false);
        g_slot_gen.push(0);
        g_comp_mask.push(0);
        g_transforms.push(Transform { .. });
        g_worlds.push(WorldTransform { .. });
        g_meshes.push(MeshRenderer { .. });
        g_lights.push(Light { .. });
        g_rigid_bodies.push(RigidBody { .. });
        g_child_head.push(ENTITY_NONE);
        g_next_sibling.push(ENTITY_NONE);
        g_names.push("");
        g_editors.push(Editor { .. });
    }
}

// private: the slot pool's assign primitive.
/// Take slot `i` with generation `gen`, clearing every component and
/// link (the loader's assignment path and entity_new's tail).
fn slot_assign(i: i64, gen: u32) {
    slot_ensure(i);
    g_slot_used[i] = true;
    g_slot_gen[i] = gen;
    g_comp_mask[i] = 0;
    g_transforms[i] = Transform { .. };
    g_worlds[i] = WorldTransform { .. };
    g_meshes[i] = MeshRenderer { .. };
    g_lights[i] = Light { .. };
    g_rigid_bodies[i] = RigidBody { .. };
    g_child_head[i] = ENTITY_NONE;
    g_next_sibling[i] = ENTITY_NONE;
    g_names[i] = "";
    g_editors[i] = Editor { .. };
}

/// Create an entity: the free list's newest slot (M5-T1 — LIFO reuse,
/// O(1)) or, when none is free, the lowest free slot (the linear scan —
/// v0 simplicity; generation 1 on first use, the bumped generation on
/// reuse, so a stale handle can never alias the new occupant).
/// ENTITY_NONE when the arena is full (logged). Emits
/// EV_ENTITY_SPAWNED with the new handle — exactly once per spawn
/// (a scene load announces every entity it creates).
/// Example:
///     let e = scene::entity_new();
fn entity_new() -> u32 {
    var i: i64 = 0;
    if g_free.len > 0 {
        i = g_free.pop(); // u32 -> i64 implicit (the zero-warning gate)
    } else {
        while i < g_slot_used.len && g_slot_used[i] { i += 1; }
        if i >= g_slot_used.len {
            if i >= ENTITY_MAX_SLOTS {
                engine::log("entity arena full", engine::LOG_ERROR, "scene");
                return ENTITY_NONE;
            }
            slot_ensure(i);
        }
    }
    let gen = if g_slot_gen[i] == 0 { 1 } else { g_slot_gen[i] };
    slot_assign(i, gen);
    let h = entity_pack(i as u32, gen);
    event_emit(EV_ENTITY_SPAWNED, h, 0, 0.0); // M5-T7: exactly once per spawn
    return h;
}

/// Delete an entity (R-ENT-7): the handle dies — the slot's generation
/// bumps, so every stale handle fails entity_valid and can never alias
/// a new entity — all components are cleared (the Name with them), any
/// children become roots (their worlds change, so they are marked
/// dirty), the slot joins the free list for O(1) reuse, and an
/// EV_ENTITY_DESTROYED event goes on the bus (the dead handle rides
/// along as data — the bus is dumb; the game reacts on its own drain).
/// The deleted RigidBody's Jolt body is NOT destroyed here (scene never
/// calls physics — the layering): physics' registry sweep destroys it
/// on the next world_step/sync/tick (R-ENT-7's physics half), and an
/// explicit physics::body_remove before the delete remains the
/// immediate path. False for an invalid handle.
/// Example:
///     var e = scene::entity_new();
///     scene::entity_delete(e);
fn entity_delete(e: u32) -> bool {
    if !entity_valid(e) { return false; }
    let i = entity_index(e) as i64;
    // Unlink from the parent's child list first (M6-T5: entity_delete
    // used to leave `e` dangling in its parent's list — the hierarchy
    // panel's tree walk and mark_subtree_dirty's downward walk both
    // read those links; transform_remove already did this).
    let parent = g_transforms[i].parent;
    if parent != ENTITY_NONE { unlink_child(parent, e); }
    detach_children(e);
    g_comp_mask[i] = 0;
    g_transforms[i] = Transform { .. };
    g_worlds[i] = WorldTransform { .. };
    g_meshes[i] = MeshRenderer { .. };
    g_lights[i] = Light { .. };
    g_rigid_bodies[i] = RigidBody { .. };
    g_child_head[i] = ENTITY_NONE;
    g_next_sibling[i] = ENTITY_NONE;
    g_names[i] = "";
    g_editors[i] = Editor { .. };
    g_slot_used[i] = false;
    let gen = g_slot_gen[i];
    g_slot_gen[i] = if gen >= ENTITY_MAX_GENERATION { 1 } else { gen + 1 };
    g_free.push(i as u32); // M5-T1: O(1) reuse (the generation above kills the old handles)
    event_emit(EV_ENTITY_DESTROYED, e, 0, 0.0); // M5-T1: the entity family opens
    return true;
}

/// Bulk delete (M5-T1): delete every listed entity; stale/invalid
/// handles are skipped, not fatal. Returns the number actually deleted
/// (the delete-many path for level teardown and editor multi-select).
/// Example:
///     var selected: u32[>..] = [];
///     let n = scene::entity_delete_many(selected);
fn entity_delete_many(list: const u32[:]) -> i32 {
    var n: i32 = 0;
    var i: i64 = 0;
    while i < list.len {
        if entity_delete(list[i]) { n += 1; }
        i += 1;
    }
    return n;
}

// === Child links (the cascade's bookkeeping) =====================================

// private: hierarchy internals — link_hierarchy's
// private: front-insertion primitive.
/// Push `child` onto `parent`'s child list (front insertion; the order
/// only walks the dirty cascade, never semantics).
fn link_child_front(parent: u32, child: u32) {
    let pi = entity_index(parent) as i64;
    let ci = entity_index(child) as i64;
    g_next_sibling[ci] = g_child_head[pi];
    g_child_head[pi] = child;
}

// private: hierarchy internals — the link/unlink
// private: primitives.
/// Remove `child` from `parent`'s child list (a no-op when absent).
fn unlink_child(parent: u32, child: u32) {
    let pi = entity_index(parent) as i64;
    var prev = ENTITY_NONE;
    var cur = g_child_head[pi];
    while cur != ENTITY_NONE {
        let curi = entity_index(cur) as i64;
        if cur == child {
            let next = g_next_sibling[curi];
            if prev == ENTITY_NONE { g_child_head[pi] = next; }
            else { g_next_sibling[entity_index(prev) as i64] = next; }
            g_next_sibling[curi] = ENTITY_NONE;
            return;
        }
        prev = cur;
        cur = g_next_sibling[curi];
    }
}

// private: hierarchy internals — the deletion paths
// private: detach subtrees through it.
/// Every child of `e` becomes a root (parent NONE, sibling list cleared)
/// and is marked dirty — its world just changed. `e`'s own child list is
/// dropped. Used by entity_delete and transform_remove.
fn detach_children(e: u32) {
    let i = entity_index(e) as i64;
    var c = g_child_head[i];
    while c != ENTITY_NONE {
        let ci = entity_index(c) as i64;
        let next = g_next_sibling[ci];
        g_transforms[ci].parent = ENTITY_NONE;
        g_next_sibling[ci] = ENTITY_NONE;
        mark_subtree_dirty(c);
        c = next;
    }
    g_child_head[i] = ENTITY_NONE;
}

// === Child-list access (M6-T5, R-EDIT-3) =========================================

/// The number of children of `e` (the cascade's child list; the order
/// is head-insertion — link order, never semantics). 0 for a root or a
/// stale handle. The hierarchy panel's tree walk reads the list through
/// this + child_at (the links stay private to the cascade).
/// Example:
///     var parent = scene::entity_new();
///     let n = scene::child_count(parent);
fn child_count(e: u32) -> i64 {
    if !entity_valid(e) { return 0; }
    var n: i64 = 0;
    var c = g_child_head[entity_index(e) as i64];
    while c != ENTITY_NONE {
        n += 1;
        c = g_next_sibling[entity_index(c) as i64];
    }
    return n;
}

/// The `i`-th child of `e` (head-insertion order; ENTITY_NONE when out
/// of range or the handle is stale).
/// Example:
///     var parent = scene::entity_new();
///     let c0 = scene::child_at(parent, 0);
fn child_at(e: u32, i: i64) -> u32 {
    if !entity_valid(e) || i < 0 { return ENTITY_NONE; }
    var c = g_child_head[entity_index(e) as i64];
    var n: i64 = 0;
    while c != ENTITY_NONE {
        if n == i { return c; }
        n += 1;
        c = g_next_sibling[entity_index(c) as i64];
    }
    return ENTITY_NONE;
}

// private: the dirty-cascade walker — write paths
// private: mark subtrees through it.
/// The cascade's mark half: Transform.dirty on `e` and its whole subtree.
/// Any write that changes a world must dirty the subtree — that is what
/// keeps "clean means consistent with all ancestors" true, the invariant
/// world_ensure's up-walk relies on. Explicit stack (DESIGN §11: no deep
/// recursion on data-driven trees).
fn mark_subtree_dirty(e: u32) {
    var stack: u32[>..] = [e];
    while stack.len > 0 {
        let x = stack.pop();
        let xi = entity_index(x) as i64;
        g_transforms[xi].dirty = true;
        var c = g_child_head[xi];
        while c != ENTITY_NONE {
            stack.push(c);
            c = g_next_sibling[entity_index(c) as i64];
        }
    }
}

// private: the world-matrix dirty-chain updater — the
// private: Transform reads/writes route through it.
/// The cascade's recompute half: bring `e`'s cached world up to date.
/// Walk up to the first clean+valid entity (the anchor — its world is
/// current) or the root, collecting the dirty chain; then recompute the
/// chain top-down, world = parent_world * local. False for an invalid
/// handle or a missing Transform. A parent that no longer resolves
/// (deleted entity, no Transform) is treated as root — the write paths
/// never leave one behind, this is the defensive branch. The up-walk is
/// step-capped at ENTITY_MAX_SLOTS as a belt-and-braces cycle guard
/// (cycles are rejected at every write and by load).
fn world_ensure(e: u32) -> bool {
    if !entity_valid(e) { return false; }
    let i = entity_index(e) as i64;
    if (g_comp_mask[i] & COMP_TRANSFORM) == 0 { return false; }
    var chain: u32[>..] = [];
    var anchor = ENTITY_NONE;
    var cur = e;
    var steps: i64 = 0;
    while true {
        let ci = entity_index(cur) as i64;
        let t = g_transforms[ci];
        if g_worlds[ci].valid && !t.dirty { anchor = cur; break; }
        chain.push(cur);
        steps += 1;
        if steps > ENTITY_MAX_SLOTS { break; } // defensive cycle guard
        if t.parent == ENTITY_NONE { break; }
        if !entity_valid(t.parent) { break; } // stale parent -> root
        if (g_comp_mask[entity_index(t.parent) as i64] & COMP_TRANSFORM) == 0 { break; }
        cur = t.parent;
    }
    var k = chain.len;
    while k > 0 {
        k -= 1;
        let x = chain[k];
        let xi = entity_index(x) as i64;
        let t = g_transforms[xi];
        let local = compose(t.pos, t.rot, t.scale);
        var m: vec4<f64>[4];
        if k == chain.len - 1 {
            if anchor != ENTITY_NONE {
                m = mul(g_worlds[entity_index(anchor) as i64].matrix, local);
            } else {
                m = local;
            }
        } else {
            m = mul(g_worlds[entity_index(chain[k + 1]) as i64].matrix, local);
        }
        g_worlds[xi].matrix = m;
        g_worlds[xi].valid = true;
        g_transforms[xi].dirty = false;
    }
    return true;
}

// === Entity & component queries ==================================================

/// The number of live entities.
/// Example:
///     let n = scene::entity_count();
fn entity_count() -> u32 {
    var n: i64 = 0;
    for i in 0..g_slot_used.len {
        if g_slot_used[i] { n += 1; }
    }
    return n as u32;
}

/// The handle at occupied-slot rank `i` (ascending slot order), or
/// ENTITY_NONE past the end — the iteration order save() uses, so a
/// game can walk the scene deterministically.
/// Example:
///     for i in 0..scene::entity_count() { let e = scene::entity_at(i); }
fn entity_at(i: u32) -> u32 {
    var seen: i64 = 0;
    for s in 0..g_slot_used.len {
        if g_slot_used[s] {
            if seen == i { return entity_pack(s as u32, g_slot_gen[s]); }
            seen += 1;
        }
    }
    return ENTITY_NONE;
}

/// The entity's component bitmask (0 for a stale handle).
/// Example:
///     var e = scene::entity_new();
///     let m = scene::component_mask(e);
fn component_mask(e: u32) -> u32 {
    if !entity_valid(e) { return 0; }
    return g_comp_mask[entity_index(e) as i64];
}

/// Whether `e` carries the component `bit` (a COMP_* constant).
/// Example:
///     var e = scene::entity_new();
///     let has = scene::has_component(e, scene::COMP_TRANSFORM);
fn has_component(e: u32, bit: u32) -> bool {
    return (component_mask(e) & bit) != 0;
}

// === Transform component =========================================================

/// The entity's Transform (a copy). False = no entity or no such
/// component (the error codes distinguish them on the write paths).
/// Example:
///     var e = scene::entity_new();
///     let t, ok = scene::transform_get(e);
fn transform_get(e: u32) -> Transform, bool {
    if !entity_valid(e) { return Transform { .. }, false; }
    let i = entity_index(e) as i64;
    if (g_comp_mask[i] & COMP_TRANSFORM) == 0 { return Transform { .. }, false; }
    return g_transforms[i], true;
}

/// Add or replace `e`'s Transform. The `parent` field is authoritative:
/// changing it unlinks/relinks the child/sibling lists (ENTITY_NONE
/// detaches to a root). Rejected: an invalid entity (ERR_NO_ENTITY), a
/// parent that is not a live entity (ERR_NO_ENTITY) or has no Transform
/// (ERR_BAD_ARG), and any cycle the new parent would close — walking up
/// from the new parent must not reach `e` (ERR_BAD_ARG). A successful
/// set marks `e`'s subtree dirty; the world cascade recomputes it on the
/// next world_transform_get/world_update.
/// Example:
///     var e = scene::entity_new();
///     var root = scene::entity_new();
///     var t = scene::Transform { .. };
///     t.pos = vec3<f64> { 1.0, 2.0, 3.0 };
///     t.parent = root;
///     scene::transform_set(e, t);
fn transform_set(e: u32, t: Transform) -> i32 {
    if !entity_valid(e) { return ERR_NO_ENTITY; }
    if t.parent != ENTITY_NONE {
        if !entity_valid(t.parent) { return ERR_NO_ENTITY; }
        if t.parent == e { return ERR_BAD_ARG; }
        if (g_comp_mask[entity_index(t.parent) as i64] & COMP_TRANSFORM) == 0 {
            return ERR_BAD_ARG;
        }
        var cur = t.parent;
        var steps: i64 = 0;
        while cur != ENTITY_NONE {
            if cur == e { return ERR_BAD_ARG; } // the new parent would close a cycle
            steps += 1;
            if steps > ENTITY_MAX_SLOTS { return ERR_BAD_ARG; }
            cur = g_transforms[entity_index(cur) as i64].parent;
        }
    }
    let i = entity_index(e) as i64;
    let had = (g_comp_mask[i] & COMP_TRANSFORM) != 0;
    if had {
        let old_parent = g_transforms[i].parent;
        if old_parent != t.parent {
            if old_parent != ENTITY_NONE { unlink_child(old_parent, e); }
            if t.parent != ENTITY_NONE { link_child_front(t.parent, e); }
        }
    } else if t.parent != ENTITY_NONE {
        link_child_front(t.parent, e);
    }
    t.dirty = true;
    g_transforms[i] = t;
    g_comp_mask[i] |= COMP_TRANSFORM;
    if !had { g_worlds[i] = WorldTransform { .. }; }
    mark_subtree_dirty(e);
    return 0;
}

/// Remove the Transform: the entity detaches from its parent, its
/// children become roots (dirty), and the cached world goes with it.
/// ERR_NO_ENTITY / ERR_NO_COMPONENT on a stale handle / missing
/// component.
/// Example:
///     var e = scene::entity_new();
///     scene::transform_remove(e);
fn transform_remove(e: u32) -> i32 {
    if !entity_valid(e) { return ERR_NO_ENTITY; }
    let i = entity_index(e) as i64;
    if (g_comp_mask[i] & COMP_TRANSFORM) == 0 { return ERR_NO_COMPONENT; }
    let parent = g_transforms[i].parent;
    if parent != ENTITY_NONE { unlink_child(parent, e); }
    detach_children(e);
    if (g_comp_mask[i] & COMP_TRANSFORM) != 0 { g_comp_mask[i] -= COMP_TRANSFORM; }
    g_transforms[i] = Transform { .. };
    g_worlds[i] = WorldTransform { .. };
    return 0;
}

// === Reparenting (M5-T1, R-ENT-3) ================================================

// private: world_ensure's matrix->TRS helper (the
// private: relative-delta path).
/// Decompose a matrix into local TRS (the keep_world reparent's other
/// half: new_local = inverse(parent_world) * old_world, decomposed).
/// glm's convention (01_scene's decompose_trs, f64 here): the column
/// norms are the scales, the normalised columns the rotation
/// (quat_cast); a negative determinant (a mirrored parent) folds the
/// sign into scale.x. Shear does not round-trip — the decomposition
/// drops it — so keep_world is exact for TRS-only chains and tolerant
/// for sheared ones (test/unit/195 pins the tolerance).
fn decompose_trs(m: vec4<f64>[4]) -> Transform {
    let c0 = vec3<f64> { m[0].x, m[0].y, m[0].z };
    let c1 = vec3<f64> { m[1].x, m[1].y, m[1].z };
    let c2 = vec3<f64> { m[2].x, m[2].y, m[2].z };
    let sx = length(c0);
    let sy = length(c1);
    let sz = length(c2);
    var r0 = c0;
    var r1 = c1;
    var r2 = c2;
    if sx > 0.0 { r0 = r0 / sx; }
    if sy > 0.0 { r1 = r1 / sy; }
    if sz > 0.0 { r2 = r2 / sz; }
    let det = dot(cross(r0, r1), r2);
    let flip = if det < 0.0 { -1.0 } else { 1.0 };
    var t = Transform { .. };
    t.pos = vec3<f64> { m[3].x, m[3].y, m[3].z };
    t.rot = quat_cast([vec4<f64> { r0.x, r0.y, r0.z, 0.0 },
                       vec4<f64> { r1.x, r1.y, r1.z, 0.0 },
                       vec4<f64> { r2.x, r2.y, r2.z, 0.0 },
                       vec4<f64> { 0.0, 0.0, 0.0, 1.0 }]);
    t.scale = vec3<f64> { sx * flip, sy, sz };
    return t;
}

/// Reparent `e` under `parent` (ENTITY_NONE detaches to a root) — the
/// hierarchy operation, distinct from transform_set's parent field
/// (which replaces the whole local at once). keep_world: preserve the
/// world transform across the move — the local is recomputed as
/// inverse(parent_world) * old_world (decomposed to TRS; exact for
/// TRS-only parent chains, tolerant for sheared ones). The subtree
/// re-dirties like any world-changing write (even under keep_world:
/// the decompose round-trip shifts the world by rounding, and the
/// cascade recomputes it). keep_world false: the local stays, the
/// world follows the new parent.
///
/// Validation matches transform_set: the entity needs a Transform
/// (ERR_NO_COMPONENT), the parent must be a live entity with a
/// Transform (ERR_NO_ENTITY / ERR_BAD_ARG), and no cycle may close —
/// walking up from the parent must not reach `e` (ERR_BAD_ARG). A
/// singular parent world (a zero-scale column — its inverse does not
/// exist) is ERR_BAD_ARG.
/// Example:
///     var child = scene::entity_new();
///     var other_root = scene::entity_new();
///     scene::set_parent(child, other_root, true); // world preserved
fn set_parent(e: u32, parent: u32, keep_world: bool) -> i32 {
    if !entity_valid(e) { return ERR_NO_ENTITY; }
    let i = entity_index(e) as i64;
    if (g_comp_mask[i] & COMP_TRANSFORM) == 0 { return ERR_NO_COMPONENT; }
    if parent != ENTITY_NONE {
        if !entity_valid(parent) { return ERR_NO_ENTITY; }
        if parent == e { return ERR_BAD_ARG; }
        if (g_comp_mask[entity_index(parent) as i64] & COMP_TRANSFORM) == 0 {
            return ERR_BAD_ARG;
        }
        var cur = parent;
        var steps: i64 = 0;
        while cur != ENTITY_NONE {
            if cur == e { return ERR_BAD_ARG; } // the new parent would close a cycle
            steps += 1;
            if steps > ENTITY_MAX_SLOTS { return ERR_BAD_ARG; }
            cur = g_transforms[entity_index(cur) as i64].parent;
        }
    }
    // The old world (the cascade brings it current — it is the value
    // keep_world preserves).
    if !world_ensure(e) { return ERR_BAD_ARG; }
    let old_world = g_worlds[i].matrix;
    var nl = g_transforms[i]; // the local: kept as-is unless keep_world bakes
    if keep_world {
        var pm = [vec4<f64> { 1.0, 0.0, 0.0, 0.0 },
                  vec4<f64> { 0.0, 1.0, 0.0, 0.0 },
                  vec4<f64> { 0.0, 0.0, 1.0, 0.0 },
                  vec4<f64> { 0.0, 0.0, 0.0, 1.0 }]; // identity = a detach
        if parent != ENTITY_NONE {
            if !world_ensure(parent) { return ERR_BAD_ARG; }
            let pi = entity_index(parent) as i64;
            pm = g_worlds[pi].matrix;
            // The singularity guard: a zero-scale column makes the
            // inverse (and the bake) meaningless — reject, do not
            // divide by it.
            let n0 = length(vec3<f64> { pm[0].x, pm[0].y, pm[0].z });
            let n1 = length(vec3<f64> { pm[1].x, pm[1].y, pm[1].z });
            let n2 = length(vec3<f64> { pm[2].x, pm[2].y, pm[2].z });
            if n0 < 1.0e-12 || n1 < 1.0e-12 || n2 < 1.0e-12 {
                return ERR_BAD_ARG;
            }
        }
        let d = decompose_trs(mul(inverse(pm), old_world));
        nl.pos = d.pos;
        nl.rot = d.rot;
        nl.scale = d.scale;
    }
    // The links (same bookkeeping as transform_set's parent change).
    let old_parent = g_transforms[i].parent;
    if old_parent != parent {
        if old_parent != ENTITY_NONE { unlink_child(old_parent, e); }
        if parent != ENTITY_NONE { link_child_front(parent, e); }
    }
    nl.parent = parent;
    nl.dirty = true;
    g_transforms[i] = nl;
    mark_subtree_dirty(e);
    return 0;
}

// === WorldTransform (the cascade's read side) ====================================

/// The cached world matrix, brought up to date first (the lazy cascade:
/// this is the only way to read a world, so the cache is never observed
/// stale). False for a stale handle or a missing Transform.
/// Example:
///     var e = scene::entity_new();
///     let w, ok = scene::world_transform_get(e);
///     if ok { let m = w.matrix; }
fn world_transform_get(e: u32) -> WorldTransform, bool {
    if !world_ensure(e) { return WorldTransform { .. }, false; }
    let i = entity_index(e) as i64;
    return g_worlds[i], true;
}

/// Bring every entity's world up to date — the frame-loop entry: games
/// call this once per frame before rendering (world_transform_get also
/// works lazily per entity, so this is an optimization, not a
/// requirement).
/// Example:
///     scene::world_update();
fn world_update() {
    for i in 0..g_slot_used.len {
        if g_slot_used[i] && (g_comp_mask[i] & COMP_TRANSFORM) != 0 {
            world_ensure(entity_pack(i as u32, g_slot_gen[i]));
        }
    }
}

// === MeshRenderer component =======================================================

/// The entity's MeshRenderer (a copy). False = no entity or no such
/// component.
/// Example:
///     var e = scene::entity_new();
///     let mr, ok = scene::mesh_renderer_get(e);
fn mesh_renderer_get(e: u32) -> MeshRenderer, bool {
    if !entity_valid(e) { return MeshRenderer { .. }, false; }
    let i = entity_index(e) as i64;
    if (g_comp_mask[i] & COMP_MESH_RENDERER) == 0 { return MeshRenderer { .. }, false; }
    return g_meshes[i], true;
}

/// Add or replace `e`'s MeshRenderer. mesh/material must be 0 (none) or
/// a live asset-table index — add the assets before wiring components
/// (ERR_NO_ASSET otherwise; ERR_NO_ENTITY on a stale handle).
/// Example:
///     var e = scene::entity_new();
///     scene::mesh_renderer_set(e, scene::MeshRenderer { mesh: 1, material: 2 });
fn mesh_renderer_set(e: u32, mr: MeshRenderer) -> i32 {
    if !entity_valid(e) { return ERR_NO_ENTITY; }
    let count = g_assets.len as u32;
    if (mr.mesh != 0 && mr.mesh > count) || (mr.material != 0 && mr.material > count) {
        return ERR_NO_ASSET;
    }
    let i = entity_index(e) as i64;
    g_meshes[i] = mr;
    g_comp_mask[i] |= COMP_MESH_RENDERER;
    return 0;
}

/// Remove the MeshRenderer. ERR_NO_ENTITY / ERR_NO_COMPONENT on a stale
/// handle / missing component.
/// Example:
///     var e = scene::entity_new();
///     scene::mesh_renderer_remove(e);
fn mesh_renderer_remove(e: u32) -> i32 {
    if !entity_valid(e) { return ERR_NO_ENTITY; }
    let i = entity_index(e) as i64;
    if (g_comp_mask[i] & COMP_MESH_RENDERER) == 0 { return ERR_NO_COMPONENT; }
    if (g_comp_mask[i] & COMP_MESH_RENDERER) != 0 { g_comp_mask[i] -= COMP_MESH_RENDERER; }
    g_meshes[i] = MeshRenderer { .. };
    return 0;
}

// === Light component (M2-T1, R-REN-5) =============================================

/// The entity's Light (a copy). False = no entity or no such component.
/// Example:
///     var e = scene::entity_new();
///     let lt, ok = scene::light_get(e);
fn light_get(e: u32) -> Light, bool {
    if !entity_valid(e) { return Light { .. }, false; }
    let i = entity_index(e) as i64;
    if (g_comp_mask[i] & COMP_LIGHT) == 0 { return Light { .. }, false; }
    return g_lights[i], true;
}

/// Add or replace `e`'s Light. Rejected (ERR_BAD_ARG): an unknown kind,
/// a non-positive range on a punctual light, or a spot cone that is not
/// 0 <= inner_deg <= outer_deg <= 90. ERR_NO_ENTITY on a stale handle.
/// The component is placement-independent — the entity's Transform
/// (when it has one) positions the light; light_list_build skips Light
/// entities without a Transform.
/// Example:
///     var e = scene::entity_new();
///     var lt = scene::Light { .. };
///     lt.kind = scene::LIGHT_POINT;
///     lt.range = 8.0;
///     scene::light_set(e, lt);
fn light_set(e: u32, lt: Light) -> i32 {
    if !entity_valid(e) { return ERR_NO_ENTITY; }
    if lt.kind < LIGHT_DIRECTIONAL || lt.kind > LIGHT_SPOT { return ERR_BAD_ARG; }
    if lt.kind != LIGHT_DIRECTIONAL && !(lt.range > 0.0) { return ERR_BAD_ARG; }
    if lt.kind == LIGHT_SPOT {
        if !(lt.inner_deg >= 0.0 && lt.outer_deg <= 90.0
             && lt.inner_deg <= lt.outer_deg) {
            return ERR_BAD_ARG;
        }
    }
    let i = entity_index(e) as i64;
    g_lights[i] = lt;
    g_comp_mask[i] |= COMP_LIGHT;
    return 0;
}

/// Remove the Light. ERR_NO_ENTITY / ERR_NO_COMPONENT on a stale handle
/// / missing component.
/// Example:
///     var e = scene::entity_new();
///     scene::light_remove(e);
fn light_remove(e: u32) -> i32 {
    if !entity_valid(e) { return ERR_NO_ENTITY; }
    let i = entity_index(e) as i64;
    if (g_comp_mask[i] & COMP_LIGHT) == 0 { return ERR_NO_COMPONENT; }
    if (g_comp_mask[i] & COMP_LIGHT) != 0 { g_comp_mask[i] -= COMP_LIGHT; }
    g_lights[i] = Light { .. };
    return 0;
}

// === RigidBody component (M4-T4, R-PHY-7) ========================================
//
// The physics body description (DESIGN §10.2's RigidBody row). Scene is
// the storage; physics.goose is the system — it reads these components
// (with the entity's Transform) to create/destroy Jolt bodies and writes
// the body handle back. Removing the component here does NOT destroy a
// Jolt body: call physics::body_remove, which does both.

/// The entity's RigidBody (a copy). False = no entity or no such
/// component.
/// Example:
///     var e = scene::entity_new();
///     let rb, ok = scene::rigid_body_get(e);
fn rigid_body_get(e: u32) -> RigidBody, bool {
    if !entity_valid(e) { return RigidBody { .. }, false; }
    let i = entity_index(e) as i64;
    if (g_comp_mask[i] & COMP_RIGID_BODY) == 0 { return RigidBody { .. }, false; }
    return g_rigid_bodies[i], true;
}

/// Add or replace `e`'s RigidBody. shape/motion must be valid SHAPE_*/
/// MOTION_* constants (ERR_BAD_ARG otherwise; ERR_NO_ENTITY on a stale
/// handle) — the enums are checked here so bad descriptions fail at the
/// component, not deep inside a body creation. `body` is copied as-is:
/// the get -> modify -> set round-trip preserves the handle physics
/// wrote; a fresh literal (body = 0) marks the body as needing
/// (re)creation. Changing shape/mass/motion on an entity that already
/// has a body: physics::body_remove first, then set + body_add again.
/// Example:
///     var e = scene::entity_new();
///     scene::rigid_body_set(e, scene::RigidBody {
///         shape: scene::SHAPE_CAPSULE,
///         dims:  vec3<f64> { 0.4, 0.9, 0.0 },  // radius, half-height
///     });
fn rigid_body_set(e: u32, rb: RigidBody) -> i32 {
    if !entity_valid(e) { return ERR_NO_ENTITY; }
    if rb.shape < SHAPE_BOX || rb.shape > SHAPE_CAPSULE { return ERR_BAD_ARG; }
    if rb.motion < MOTION_STATIC || rb.motion > MOTION_DYNAMIC { return ERR_BAD_ARG; }
    let i = entity_index(e) as i64;
    g_rigid_bodies[i] = rb;
    g_comp_mask[i] |= COMP_RIGID_BODY;
    return 0;
}

/// Remove the RigidBody component (the description + the handle field).
/// The Jolt body itself — if one was created — is NOT destroyed here:
/// physics::body_remove destroys the body and removes the component in
/// one step. ERR_NO_ENTITY / ERR_NO_COMPONENT on a stale handle /
/// missing component.
/// Example:
///     var e = scene::entity_new();
///     scene::rigid_body_remove(e);
fn rigid_body_remove(e: u32) -> i32 {
    if !entity_valid(e) { return ERR_NO_ENTITY; }
    let i = entity_index(e) as i64;
    if (g_comp_mask[i] & COMP_RIGID_BODY) == 0 { return ERR_NO_COMPONENT; }
    if (g_comp_mask[i] & COMP_RIGID_BODY) != 0 { g_comp_mask[i] -= COMP_RIGID_BODY; }
    g_rigid_bodies[i] = RigidBody { .. };
    return 0;
}

// === Name component (M5-T1, DESIGN §10.2's Name row) =============================
//
// The editor/hierarchy name: an inline u8[..64] small string per slot
// (the capacity is the storage — longer inputs truncate, the
// small-string contract). Serialized by scene v4 (M5-T3): the record's
// name bytes ride after the RigidBody payload, so a named entity
// round-trips its name. Names are data, not identity: the handle is
// the identity (R-ENT-1); find_by_name is the editor's linear-scan
// lookup.

/// The name's byte capacity (the inline storage — DESIGN §10.2).
const NAME_MAX: i64 = 64;

/// Set the entity's name (truncated to NAME_MAX bytes — the overflow
/// is dropped, not rejected). ERR_NO_ENTITY on a stale handle.
/// Example:
///     var e = scene::entity_new();
///     scene::name_set(e, "crate_stack");
fn name_set(e: u32, name: u8[:]) -> i32 {
    if !entity_valid(e) { return ERR_NO_ENTITY; }
    let i = entity_index(e) as i64;
    var n = name.len;
    if n > NAME_MAX { n = NAME_MAX; }
    var buf: u8[>..] = [];
    buf.resize(n, 0);
    var k: i64 = 0;
    while k < n { buf[k] = name[k]; k += 1; }
    g_names[i] = buf;
    g_comp_mask[i] |= COMP_NAME;
    return 0;
}

/// The entity's name — false for a stale handle or an unnamed entity.
/// The bytes are a copy (the arena may grow under the caller).
/// Example:
///     var e = scene::entity_new();
///     let n, ok = scene::name_get(e);
fn name_get(e: u32) -> u8[>..], bool {
    var out: u8[>..] = []; // one result variable on every path (§7.3)
    if !entity_valid(e) { return out, false; }
    let i = entity_index(e) as i64;
    if (g_comp_mask[i] & COMP_NAME) == 0 { return out, false; }
    let s = g_names[i];
    out.resize(s.len, 0);
    var k: i64 = 0;
    while k < s.len { out[k] = s[k]; k += 1; }
    return out, true;
}

/// Remove the Name component (the bytes go with it). ERR_NO_ENTITY /
/// ERR_NO_COMPONENT on a stale handle / unnamed entity.
/// Example:
///     var e = scene::entity_new();
///     scene::name_remove(e);
fn name_remove(e: u32) -> i32 {
    if !entity_valid(e) { return ERR_NO_ENTITY; }
    let i = entity_index(e) as i64;
    if (g_comp_mask[i] & COMP_NAME) == 0 { return ERR_NO_COMPONENT; }
    if (g_comp_mask[i] & COMP_NAME) != 0 { g_comp_mask[i] -= COMP_NAME; }
    g_names[i] = "";
    return 0;
}

// === Editor component (M6-T5, R-EDIT-3) ================================================

/// The entity's editor state — false for a stale handle or an entity
/// without the component (the caller applies the defaults: visible,
/// unlocked — or reads editor_visible / editor_locked, which do).
/// Example:
///     var e = scene::entity_new();
///     let ed, ok = scene::editor_get(e);
fn editor_get(e: u32) -> Editor, bool {
    var out = Editor { .. }; // one result variable on every path (§7.3)
    if !entity_valid(e) { return out, false; }
    let i = entity_index(e) as i64;
    if (g_comp_mask[i] & COMP_EDITOR) == 0 { return out, false; }
    out = g_editors[i];
    return out, true;
}

/// Write the entity's editor state (adds the component). ERR_NO_ENTITY
/// on a stale handle. The hierarchy's toggles go through
/// editor_set_visible / editor_set_locked.
/// Example:
///     var e = scene::entity_new();
///     scene::editor_set(e, scene::Editor { visible: false, locked: true });
fn editor_set(e: u32, ed: Editor) -> i32 {
    if !entity_valid(e) { return ERR_NO_ENTITY; }
    let i = entity_index(e) as i64;
    g_editors[i] = ed;
    g_comp_mask[i] |= COMP_EDITOR;
    return 0;
}

/// Remove the Editor component (the state reverts to the defaults:
/// visible, unlocked). ERR_NO_ENTITY / ERR_NO_COMPONENT on a stale
/// handle / componentless entity.
/// Example:
///     var e = scene::entity_new();
///     scene::editor_remove(e);
fn editor_remove(e: u32) -> i32 {
    if !entity_valid(e) { return ERR_NO_ENTITY; }
    let i = entity_index(e) as i64;
    if (g_comp_mask[i] & COMP_EDITOR) == 0 { return ERR_NO_COMPONENT; }
    if (g_comp_mask[i] & COMP_EDITOR) != 0 { g_comp_mask[i] -= COMP_EDITOR; }
    g_editors[i] = Editor { .. };
    return 0;
}

/// The entity's visibility (the permissive default: TRUE for a stale
/// handle or a componentless entity — the editor's viewport draw loop
/// skips an entity only when this is false, so anything the toggles
/// never touched renders exactly as before).
/// Example:
///     for i in 0..scene::entity_count() {
///         let e = scene::entity_at(i);
///         if !scene::editor_visible(e) { continue; }
///     }
fn editor_visible(e: u32) -> bool {
    if !entity_valid(e) { return true; }
    let i = entity_index(e) as i64;
    if (g_comp_mask[i] & COMP_EDITOR) == 0 { return true; }
    return g_editors[i].visible;
}

/// The entity's lock (the permissive default: FALSE for a stale handle
/// or a componentless entity — the gizmo drags refuse to write a
/// locked entity's transform, and nothing else changes).
/// Example:
///     var e = scene::entity_new();
///     if scene::editor_locked(e) { return; }
fn editor_locked(e: u32) -> bool {
    if !entity_valid(e) { return false; }
    let i = entity_index(e) as i64;
    if (g_comp_mask[i] & COMP_EDITOR) == 0 { return false; }
    return g_editors[i].locked;
}

/// Set the visibility (adds the component on first write — the other
/// field rides its current value, or the default without the
/// component). ERR_NO_ENTITY on a stale handle.
/// Example:
///     var e = scene::entity_new();
///     scene::editor_set_visible(e, false);
fn editor_set_visible(e: u32, v: bool) -> i32 {
    if !entity_valid(e) { return ERR_NO_ENTITY; }
    let i = entity_index(e) as i64;
    if (g_comp_mask[i] & COMP_EDITOR) == 0 {
        g_comp_mask[i] |= COMP_EDITOR;
        g_editors[i] = Editor { .. };
    }
    g_editors[i].visible = v;
    return 0;
}

/// Set the lock (same add-on-first-write rule as editor_set_visible).
/// ERR_NO_ENTITY on a stale handle.
/// Example:
///     var e = scene::entity_new();
///     scene::editor_set_locked(e, true);
fn editor_set_locked(e: u32, l: bool) -> i32 {
    if !entity_valid(e) { return ERR_NO_ENTITY; }
    let i = entity_index(e) as i64;
    if (g_comp_mask[i] & COMP_EDITOR) == 0 {
        g_comp_mask[i] |= COMP_EDITOR;
        g_editors[i] = Editor { .. };
    }
    g_editors[i].locked = l;
    return 0;
}

/// Find an entity by name (the editor's lookup — a linear scan at
/// editor scale; a future editor milestone may index it). The input truncates like
/// name_set, so the comparison is on stored bytes. ENTITY_NONE when no
/// live entity carries the name (a deleted entity's name is gone with
/// it — the slot clears on delete).
/// Example:
///     let e = scene::find_by_name("crate_stack");
fn find_by_name(name: u8[:]) -> u32 {
    var n = name.len;
    if n > NAME_MAX { n = NAME_MAX; }
    var i: i64 = 0;
    while i < g_slot_used.len {
        if g_slot_used[i] && (g_comp_mask[i] & COMP_NAME) != 0 {
            let s = g_names[i];
            if s.len == n {
                var same = true;
                var k: i64 = 0;
                while k < n {
                    if s[k] != name[k] { same = false; }
                    k += 1;
                }
                if same { return entity_pack(i as u32, g_slot_gen[i]); }
            }
        }
        i += 1;
    }
    return ENTITY_NONE;
}

// === Per-view light list (M2-T1, R-REN-5) =========================================
//
// light_list_build culls the scene's Light components and packs the
// survivors into the shader's storage-buffer block (mesh_pbr.slang's
// LightBlock; the block-level layout — count at byte 0, records at the
// reflected offset with the reflected stride — comes from the generated
// render_bindings tables, the record's four float4s from the shader
// source, pinned by test/unit/120_lights' golden).
//
// Culling is exact: a punctual light survives when its range sphere
// (center = world translation, radius = range) overlaps the view
// frustum — a sphere disjoint from the frustum cannot light a single
// visible fragment, and a sphere that overlaps one can. Directional
// lights are never culled (no position; the sun lights the whole view).
//
// Ordering makes drops deterministic: directional lights first (the
// sun outranks everything), then point/spot lights — each group in
// ascending slot order. The list truncates at `budget` (the shader
// permutation's PBR_LIGHT_BUDGET — the pbr_lights variant compiles
// with 8); the overflow is dropped and warned about (stderr via
// engine::log — stdout stays deterministic for expected.txt).

// private: the light record's sun-direction helper
// private: (the world matrix's third column).
/// The entity's world +Z axis (the world matrix's third column),
/// normalized — the direction TOWARD a directional light (it shines
/// along -Z, the camera's forward convention). A degenerate linear part
/// (zero scale) falls back to +Z so the record stays finite.
fn world_axis_z(m: vec4<f64>[4]) -> vec3<f64> {
    let v = vec3<f64> { m[2].x, m[2].y, m[2].z };
    let l = length(v);
    if l < 1e-12 { return vec3<f64> { 0.0, 0.0, 1.0 }; }
    return v / l;
}

// private: light-record packing — light_update's
// private: write path builds records through it.
/// Push one LightData record — the four float4s the shader declares
/// (pos_dir, color, params, spot_dir) — onto the block. The scene
/// stores f64; the block is the shader's f32 storage, so the casts
/// happen here (120_lights' CPU reference packs identically). `shadows`
/// packs into pos_dir.w — the shadow flag (M2-T3a's directional path,
/// M2-T4's spot path; point lights ignore it, ADR-12). `shadow_slot`
/// packs into spot_dir.w (M2-T4, the record's formerly-unused word):
/// the spot's compact slot index in the SHADOWS frame block's spot
/// arrays (spot_shadow_pack fits them), -1 = none (hard-cap overrun);
/// every light without the flag passes 0, so records are byte-identical
/// to M2-T3a's for shadow-free scenes (120/130's pinned bytes).
fn light_pack_rec(out: f32[>..]&, pos_dir: vec3<f64>, shadows: bool,
                  color:     vec3<f64>,
                  intensity: f64, range: f64, kind: f64,
                  cos_outer: f64, cos_inner: f64, spot_dir: vec3<f64>,
                  shadow_slot: f64) {
    out.push(pos_dir.x as f32);
    out.push(pos_dir.y as f32);
    out.push(pos_dir.z as f32);
    out.push(if shadows { 1.0 } else { 0.0 }); // pos_dir.w = shadow flag
    out.push(color.x as f32);
    out.push(color.y as f32);
    out.push(color.z as f32);
    out.push(intensity as f32); // color.w = intensity
    out.push(range as f32);     // params.x
    out.push(kind as f32);      // params.y: 0 directional, 1 point, 2 spot
    out.push(cos_outer as f32); // params.z (spot only)
    out.push(cos_inner as f32); // params.w (spot only)
    out.push(spot_dir.x as f32);
    out.push(spot_dir.y as f32);
    out.push(spot_dir.z as f32);
    out.push(shadow_slot as f32); // spot_dir.w: the spot-shadow slot (M2-T4)
}

/// One surviving light from light_picks' walk, in block order:
/// everything light_list_build packs into a record and
/// spot_shadow_pack needs to fit a shadow slot. Both consumers walk
/// THIS list, so the block's record order and the frame block's spot
/// slot order can never drift (test 120 pins the block bytes).
struct LightPick {
    kind:      i32       = LIGHT_DIRECTIONAL,
    shadows:   bool      = false,
    pos:       vec3<f64> = vec3<f64> { 0.0, 0.0, 0.0 }, // point/spot: the world translation
    toward:    vec3<f64> = vec3<f64> { 0.0, 0.0, 0.0 }, // directional: toward the light
    spot_dir:  vec3<f64> = vec3<f64> { 0.0, 0.0, 0.0 }, // spot: the direction it points
    color:     vec3<f64> = vec3<f64> { 1.0, 1.0, 1.0 },
    intensity: f64       = 1.0,
    range:     f64       = 0.0,     // punctual (clamped > 0 by the walk)
    inner_deg: f64       = 0.0,     // spot cone half-angles (deg)
    outer_deg: f64       = 0.0,
}

// private: the light-pick walk — light_update shares it.
/// The scene's Light components -> the lights light_list_build keeps,
/// in block order (directional first, then point/spot, each group in
/// ascending slot order), with everything the block packer and the
/// spot-shadow slot fitter need. The frustum + budget culling rules
/// live HERE and only here. Returns (picks, dropped): `dropped` counts
/// the lights the budget truncated (the warning light_list_build
/// logs); frustum-culled punctual lights are not dropped — they never
/// had a slot to lose. Entities with a Light but no Transform are
/// skipped (unplaceable).
fn light_picks(vp: vec4<f64>[4], budget: i64) -> LightPick[>..], i64 {
    var picks: LightPick[>..] = [];
    var bud = budget;
    if bud < 0 { bud = 0; }
    let f = geometry::frustum_from_view_projection(vp);
    var dropped: i64 = 0;
    // Pass 1 — directional lights: never culled, slot order, ahead of
    // every punctual light (a budget overrun drops punctual first).
    for s in 0..g_slot_used.len {
        if !g_slot_used[s] || (g_comp_mask[s] & COMP_LIGHT) == 0 { continue; }
        if (g_comp_mask[s] & COMP_TRANSFORM) == 0 { continue; }
        let lt = g_lights[s];
        if lt.kind != LIGHT_DIRECTIONAL { continue; }
        if picks.len >= bud { dropped += 1; continue; }
        let w, wok = world_transform_get(entity_pack(s as u32, g_slot_gen[s]));
        if !wok { continue; }
        var p = LightPick { .. };
        p.kind = lt.kind;
        p.shadows = lt.shadows;
        p.toward = world_axis_z(w.matrix);
        p.color = lt.color;
        p.intensity = lt.intensity;
        picks.push(p);
    }
    // Pass 2 — point/spot lights: culled when the range sphere misses
    // the frustum, slot order.
    for s in 0..g_slot_used.len {
        if !g_slot_used[s] || (g_comp_mask[s] & COMP_LIGHT) == 0 { continue; }
        if (g_comp_mask[s] & COMP_TRANSFORM) == 0 { continue; }
        let lt = g_lights[s];
        if lt.kind == LIGHT_DIRECTIONAL { continue; }
        let w, wok = world_transform_get(entity_pack(s as u32, g_slot_gen[s]));
        if !wok { continue; }
        let pos = vec3<f64> { w.matrix[3].x, w.matrix[3].y, w.matrix[3].z };
        // light_set validated the range; the clamp is belt-and-braces
        // for a hand-loaded file (a zero/negative range lights nothing).
        let rng = if lt.range > 0.0 { lt.range } else { 1e-6 };
        if !geometry::frustum_sphere_overlap(f, geometry::sphere_new(pos, rng)) {
            continue;
        }
        if picks.len >= bud { dropped += 1; continue; }
        var p = LightPick { .. };
        p.kind = lt.kind;
        p.shadows = lt.shadows;
        p.pos = pos;
        p.color = lt.color;
        p.intensity = lt.intensity;
        p.range = rng;
        if lt.kind == LIGHT_SPOT {
            p.inner_deg = lt.inner_deg;
            p.outer_deg = lt.outer_deg;
            // The spot points along the entity's world -Z (the forward
            // convention): the negated +Z axis.
            let zaxis = world_axis_z(w.matrix);
            p.spot_dir = vec3<f64> { -zaxis.x, -zaxis.y, -zaxis.z };
        }
        picks.push(p);
    }
    return picks, dropped;
}

/// Build the per-view light-list block (the shader's storage-buffer
/// payload — see the section comment for the culling rule, ordering and
/// budget). `vp` is the view-projection matrix (camera::view_projection
/// 's ZO-depth output); `budget` must match the shader permutation's
/// PBR_LIGHT_BUDGET. Returns exactly (32 + 64 * budget) / 4 floats —
/// the reflected block layout — zero-filled past the last record, so
/// draw_mesh's size check passes for a matching pipeline. Entities with
/// a Light but no Transform are skipped (unplaceable).
///
/// M2-T4 (ADR-12): a shadow-casting SPOT claims the next compact slot
/// index, packed into the record's spot_dir.w (the shader's guard;
/// spot_shadow_pack fits the same slots' tiles); past the shader's
/// hard cap (SPOT_SHADOW_SLOTS) the slot is -1 and the light renders
/// lit. Point lights never claim a slot in v1. Every other record is
/// byte-identical to M2-T3a's output (120/130's pinned bytes).
/// Example:
///     var cam = camera::Camera { .. };
///     var aspect: f64 = 16.0 / 9.0;
///     var sc = render::Swapchain { .. };
///     var pipe = render::Pipeline { .. };
///     var mesh: u64 = 0;
///     var mat: f32[>..] = [];
///     var frame: f32[>..] = [];
///     var tex: u64[>..] = [];
///     var samp: u64[>..] = [];
///     var world: f32[>..] = [];
///     let vp = camera::view_projection(cam, aspect);
///     var lights = scene::light_list_build(vp, 8);
///     render::draw_mesh(sc, pipe, mesh, mat, frame, tex, samp, world, lights);
fn light_list_build(vp: vec4<f64>[4], budget: i64) -> f32[>..] {
    var out: f32[>..] = [];
    // Block header: count at float 0 (filled below), then the std430
    // pad up to the records' reflected offset — zeroed (the shader
    // never reads it; zero keeps the block byte-deterministic).
    out.push(0.0);
    let rec_off =
        render_bindings::MESH_PBR_PBR_LIGHTS_LIGHT_LIST_LIGHTS_OFFSET / 4;
    while out.len < rec_off { out.push(0.0); }
    var bud = budget;
    if bud < 0 { bud = 0; }
    let picks, dropped = light_picks(vp, budget);
    var kept:    i64 = 0;
    var nshadow: i64 = 0;
    for i in 0..picks.len {
        let p = picks[i];
        if p.kind == LIGHT_DIRECTIONAL {
            light_pack_rec(out, p.toward, p.shadows, p.color, p.intensity,
                           0.0, 0.0, 0.0, 0.0, vec3<f64> { 0.0, 0.0, 0.0 },
                           0.0);
        } else {
            var slot = 0.0;
            if p.shadows && p.kind == LIGHT_SPOT {
                if nshadow < SPOT_SHADOW_SLOTS {
                    slot = nshadow;
                } else {
                    slot = -1.0; // past the shader's hard cap — lit
                }
                nshadow += 1;
            }
            var cos_o = 0.0;
            var cos_i = 0.0;
            if p.kind == LIGHT_SPOT {
                cos_o = cos(radians(p.outer_deg));
                cos_i = cos(radians(p.inner_deg));
            }
            light_pack_rec(out, p.pos, p.shadows, p.color, p.intensity,
                           p.range, p.kind, cos_o, cos_i, p.spot_dir, slot);
        }
        kept += 1;
    }
    // The block is always the full permutation size — zero-filled past
    // the last record (the shader's loop bound is count, so the tail is
    // never read; the fill keeps draw_mesh's size check exact).
    let total = rec_off + 16 * bud;
    while out.len < total { out.push(0.0); }
    out[0] = kept;
    if dropped > 0 {
        var msg: u8[>..] = [];
        format(msg, "light list over budget (", bud,
               "): dropped ", dropped, " light(s)");
        engine::log(msg, engine::LOG_WARN, "scene");
    }
    return out;
}

// === Directional shadow fit (M2-T3a, R-REN-6; cascaded in M2-T3b) =================
//
// shadow_fit builds the sun's ortho projection from the camera's view
// frustum (the single-cascade fit) and the sampling params the shader's
// SHADOWS variants consume; cascade_fit (below) splits the frustum into
// 2-4 cascades and fits one ortho per slab. The frame blocks
// (shadow_depth's ShadowFrame and mesh_pbr's SHADOWS FrameUniforms)
// carry the SAME vp/params bytes from one fit, so the pass that writes
// the map and the pass that samples it can never disagree.

/// The sun's shadow projection + sampling params: `vp` is the ortho
/// view-projection (world -> shadow-map clip, ZO depth like every other
/// projection here); `params` is the shader's shadow_params quad —
/// (texel size = 1/map_size, slope scale, constant bias in world
/// meters, depth per world unit = 1/(far - near)). Degenerate fits
/// (zero toward, map_size < 1) return the zero-value struct.
struct ShadowView {
    vp: vec4<f64>[4] = [
        vec4<f64> { 1.0, 0.0, 0.0, 0.0 },
        vec4<f64> { 0.0, 1.0, 0.0, 0.0 },
        vec4<f64> { 0.0, 0.0, 1.0, 0.0 },
        vec4<f64> { 0.0, 0.0, 0.0, 1.0 },
    ],
    params: f32[4] = [0.0, 0.0, 0.0, 0.0],
}

// private: shadow internals — the cascade path fits the sun
// private: ortho through it.
// The sun's ortho fit shared by shadow_fit (one cascade over the whole
// frustum) and cascade_fit (one per slab): bound `pts` in the sun's
// basis (look_at along -`tw`, up world +Z unless the sun looks straight
// down it — the same guard camera::view has), square the x/y box for
// square texels (the PCF kernel offsets texels isotropically) with a
// 5%-of-side + 0.05 m margin on every axis, and shift the eye back
// along the look line so the z range lands on the view's negative-z
// convention. Returns (vp, near, far): the ortho's depth range is
// [near, far] along the sun direction, so 1/(far - near) converts
// world-unit biases to map-depth units in the shader.
fn sun_ortho_fit(pts: const vec3<f64>[:], tw: vec3<f64>)
        -> vec4<f64>[4], f64, f64 {
    let f = vec3<f64> { -tw.x, -tw.y, -tw.z };   // the sun's look dir
    let up0 = if f.z > -0.99 && f.z < 0.99 {
        vec3<f64> { 0.0, 0.0, 1.0 }
    } else {
        vec3<f64> { 0.0, 1.0, 0.0 }
    };
    // The point set's center: the average of the corners.
    var cx = 0.0;
    var cy = 0.0;
    var cz = 0.0;
    for i in 0..pts.len {
        cx += pts[i].x;
        cy += pts[i].y;
        cz += pts[i].z;
    }
    let n = pts.len as f64;
    let center = vec3<f64> { cx / n, cy / n, cz / n };
    // Pass 1 — the sun-basis extents. The x/y extents are independent
    // of where along the look line the eye sits (the basis vectors are
    // perpendicular to f), so a unit-distance eye suffices; z comes
    // back relative to that eye and is shifted below.
    let eye0 = center + tw;
    let lv0 = look_at(eye0, eye0 + f, up0);
    var x_min = 1e30;
    var x_max = -1e30;
    var y_min = 1e30;
    var y_max = -1e30;
    var z_min = 1e30;
    var z_max = -1e30;
    for i in 0..pts.len {
        let p = transform_point(lv0, pts[i]);
        if p.x < x_min { x_min = p.x; }
        if p.x > x_max { x_max = p.x; }
        if p.y < y_min { y_min = p.y; }
        if p.y > y_max { y_max = p.y; }
        if p.z < z_min { z_min = p.z; }
        if p.z > z_max { z_max = p.z; }
    }
    // Square the x/y box (square texels), margin on every axis.
    var side = if x_max - x_min > y_max - y_min { x_max - x_min }
               else { y_max - y_min };
    if side < 1e-9 { side = 1.0; }
    let margin = 0.05 * side + 0.05;
    let ox = (x_min + x_max) / 2.0 - side / 2.0;
    let oy = (y_min + y_max) / 2.0 - side / 2.0;
    // Pass 2 — shift the eye back along the look line so the z range
    // [z_min, z_max] lands on [-far, -near] (the view's negative-z
    // convention): moving the eye toward the sun by s0 shifts every z
    // by -s0, so s0 = z_max + margin gives near = margin,
    // far = span + margin.
    let s0 = z_max + margin;
    let eye1 = eye0 + tw * s0;
    let near = margin;
    let far = (z_max - z_min) + margin;
    let light_view = look_at(eye1, eye1 + f, up0);
    return mul(ortho(ox, ox + side, oy, oy + side, near, far), light_view),
           near, far;
}

/// Fit the sun's ortho frustum to the camera's view frustum: the eight
/// NDC corners (ZO: z 0 near, 1 far) inverse-project through `vp` to
/// world and bound sun_ortho_fit. Degenerate fits (zero toward,
/// map_size < 1) return the zero-value struct.
///
/// `toward` is the direction TOWARD the sun (the light record's pos_dir;
/// normalized here — a zero vector is rejected); `map_size` is the
/// shadow map's square edge; const_bias/slope_scale are the shader's
/// bias terms (world meters / tan-slope multiplier).
/// Example:
///     var cam = camera::Camera { .. };
///     var vp = camera::view_projection(cam, 16.0 / 9.0);
///     var toward = vec3<f64> { 0.0, 0.0, -1.0 };
///     let sv = scene::shadow_fit(vp, toward, 2048, 0.02, 2.0);
fn shadow_fit(vp: vec4<f64>[4], toward: vec3<f64>, map_size: i64,
              const_bias: f64, slope_scale: f64) -> ShadowView {
    var out = ShadowView { .. };
    let tl = length(toward);
    if tl < 1e-12 || map_size < 1 { return out; }
    let tw = toward / tl;                        // toward the sun
    let inv = inverse(vp);
    var pts: vec3<f64>[>..] = [];
    for zi in 0..2 {
        for yi in 0..2 {
            for xi in 0..2 {
                let ndc = vec3<f64> { xi * 2.0 - 1.0,
                                      yi * 2.0 - 1.0,
                                      zi };
                pts.push(transform_point(inv, ndc));
            }
        }
    }
    let svp, near, far = sun_ortho_fit(pts, tw);
    out.vp = svp;
    out.params = [(1.0 / map_size) as f32, slope_scale as f32,
                  const_bias as f32, (1.0 / (far - near)) as f32];
    return out;
}

// === Cascaded shadow fit (M2-T3b, R-REN-6) ========================================
//
// cascade_fit splits the camera frustum into 2-4 slabs along the view
// axis (geometric splits between near and far) and fits one sun ortho
// per slab — the cascades of the shadow atlas. The shader selects a
// cascade per fragment by its view-space depth and lerps across a blend
// band at each split (never multiplies — no double-darkening), so each
// slab's fit is grown by the band half-width on both sides: every
// fragment a blend can reach is inside at least one cascade's box.

/// The cascade fit: `vps` is 4 cascades' ortho view-projections
/// (vec4[4] columns each, the mat4_f32/std140 flat order — cascade k's
/// columns at [k*4 .. k*4+3]); `params` is 4 shadow_params quads (the
/// same layout shadow_fit's: texel, slope scale, const bias m, depth
/// per world unit — per cascade, because each ortho's near/far differ);
/// `splits` is (z1, z2, z3, blend fraction): the interior split
/// distances in view-space depth (positive, along the camera's forward
/// axis) — unused slots (n < 4 cascades) are +inf, so the shader never
/// selects them — and the blend band half-width as a FRACTION of the
/// split distance (band = [z - f*z, z + f*z]); `count` is the number of
/// valid cascades (0 = degenerate input, nothing fitted).
struct CascadeView {
    vps: vec4<f64>[16] = [
        vec4<f64> { 1.0, 0.0, 0.0, 0.0 }, vec4<f64> { 0.0, 1.0, 0.0, 0.0 },
        vec4<f64> { 0.0, 0.0, 1.0, 0.0 }, vec4<f64> { 0.0, 0.0, 0.0, 1.0 },
        vec4<f64> { 1.0, 0.0, 0.0, 0.0 }, vec4<f64> { 0.0, 1.0, 0.0, 0.0 },
        vec4<f64> { 0.0, 0.0, 1.0, 0.0 }, vec4<f64> { 0.0, 0.0, 0.0, 1.0 },
        vec4<f64> { 1.0, 0.0, 0.0, 0.0 }, vec4<f64> { 0.0, 1.0, 0.0, 0.0 },
        vec4<f64> { 0.0, 0.0, 1.0, 0.0 }, vec4<f64> { 0.0, 0.0, 0.0, 1.0 },
        vec4<f64> { 1.0, 0.0, 0.0, 0.0 }, vec4<f64> { 0.0, 1.0, 0.0, 0.0 },
        vec4<f64> { 0.0, 0.0, 1.0, 0.0 }, vec4<f64> { 0.0, 0.0, 0.0, 1.0 },
    ],
    params: f32[16] = [0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
                       0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0],
    splits: f32[4] = [1e30, 1e30, 1e30, 0.15],
    count:  i64    = 0,
}

// The blend band half-width as a fraction of the split distance
// (documented here, pinned by test 141): wide enough to smooth the
// cascade switch across the PCF penumbra, narrow enough that bands of
// neighboring splits never collide for sane near/far ratios.
const CASCADE_BLEND_FRAC: f64 = 0.15;

/// Fit 2-4 sun cascades to the camera frustum: `view`/`proj` are the
/// camera's matrices (mul(proj, view) is the view-projection — the same
/// pair the frame block carries), `toward` the direction TOWARD the sun,
/// `n` the cascade count (1-4; 1 degenerates to shadow_fit's single
/// fit), `map_size` each atlas tile's square edge, const_bias/slope_scale
/// the shader's bias terms. Splits are geometric between the camera's
/// near and far planes (z_i = near * (far/near)^(i/n)); each slab grows
/// by the blend band half-width on both sides before the fit. Invalid
/// input (n out of range, zero toward, map_size < 1, degenerate
/// projection) returns the zero-value struct (count 0).
/// Example:
///     var cam = camera::Camera { .. };
///     var view = camera::view(cam);
///     var proj = camera::projection(cam, 16.0 / 9.0);
///     var toward = vec3<f64> { 0.0, 0.0, -1.0 };
///     let cv = scene::cascade_fit(view, proj, toward, 4, 1024, 0.03, 0.06);
fn cascade_fit(view: vec4<f64>[4], proj: vec4<f64>[4], toward: vec3<f64>,
               n: i64, map_size: i64, const_bias: f64,
               slope_scale: f64) -> CascadeView {
    var out = CascadeView { .. };
    if n < 1 || n > 4 { return out; }
    let tl = length(toward);
    if tl < 1e-12 || map_size < 1 { return out; }
    out.count = n;
    let tw = toward / tl;                        // toward the sun
    let vp = mul(proj, view);
    let inv = inverse(vp);
    // The camera's near/far: the view-space depths of the NDC z = 0/1
    // planes (the view looks down -Z, so depth = -view.z).
    let p_near = transform_point(inv, vec3<f64> { 0.0, 0.0, 0.0 });
    let p_far = transform_point(inv, vec3<f64> { 0.0, 0.0, 1.0 });
    let cam_near = -mul(view, vec4<f64> { p_near.x, p_near.y, p_near.z,
                                           1.0 }).z;
    let cam_far = -mul(view, vec4<f64> { p_far.x, p_far.y, p_far.z,
                                         1.0 }).z;
    if cam_near <= 0.0 || cam_far <= cam_near { return out; }
    // Geometric splits; unused slots stay +inf (the shader never
    // selects a cascade past `count`).
    let ratio = pow(cam_far / cam_near, 1.0 / n);
    for i in 0..3 { out.splits[i] = 1e30; }
    for i in 1..n {
        out.splits[i - 1] = (cam_near * pow(ratio, i)) as f32;
    }
    out.splits[3] = CASCADE_BLEND_FRAC as f32;
    // One fit per slab. The slab grows by the blend band half-width on
    // both sides (a fragment in a band samples both neighboring
    // cascades, so both boxes must cover it); the end cascades clamp to
    // the camera planes.
    for c in 0..n {
        let z_lo = if c == 0 { cam_near }
                   else { out.splits[c - 1] * (1.0 - CASCADE_BLEND_FRAC) };
        let z_hi = if c == n - 1 { cam_far }
                   else { out.splits[c] * (1.0 + CASCADE_BLEND_FRAC) };
        var pts: vec3<f64>[>..] = [];
        for zi in 0..2 {
            let z_slab = if zi == 0 { z_lo } else { z_hi };
            // Depth is affine along a world line, and the NDC z = 0/1
            // inverse-projections sit on the near/far planes, so the
            // point at view depth z on the frustum edge ray is the
            // lerp at t = (z - near) / (far - near).
            let t = (z_slab - cam_near) / (cam_far - cam_near);
            for yi in 0..2 {
                for xi in 0..2 {
                    let sx = xi * 2.0 - 1.0;
                    let sy = yi * 2.0 - 1.0;
                    let o = transform_point(inv, vec3<f64> { sx, sy, 0.0 });
                    let d = transform_point(inv, vec3<f64> { sx, sy, 1.0 });
                    pts.push(o + (d - o) * t);
                }
            }
        }
        let svp, near, far = sun_ortho_fit(pts, tw);
        for r in 0..4 {
            out.vps[c * 4 + r] = svp[r];
        }
        out.params[c * 4 + 0] = (1.0 / map_size) as f32;
        out.params[c * 4 + 1] = slope_scale as f32;
        out.params[c * 4 + 2] = const_bias as f32;
        out.params[c * 4 + 3] = (1.0 / (far - near)) as f32;
    }
    return out;
}

// === Spot shadow fit (M2-T4, R-REN-6, ADR-12) =====================================
//
// spot_shadow_pack fits one perspective cone frustum per shadow-casting
// spot light and packs the SHADOWS frame block's spot region: the vp +
// params the depth pass renders each light's atlas tile with, and the
// uv origin/edge the shader samples the tile with. ONE fit feeds BOTH
// passes (cascade_fit's section's rule) — the pass that writes a tile
// and the pass that samples it can never disagree. Point lights never
// cast in v1 (ADR-12 defers the omni maps): they are not candidates.

/// The spot-shadow slot count — mesh_pbr.slang's SPOT_SHADOW_SLOTS
/// (the frame block's spot arrays' bound; the pack call's budget is
/// clamped to it, and light_list_build caps the record's slot index at
/// it). Keep the two in sync (test 143 pins the shader's value via the
/// reflected block size).
const SPOT_SHADOW_SLOTS: i64 = 4;

/// The cone fit's near plane (world meters): casters closer than this
/// to a spot light do not cast (v1: fixed — a fit-to-caster near plane
/// would need the caster list, which the scene layer does not expose).
const SPOT_NEAR: f64 = 0.05;

// The fovy clamp (radians): 1 deg .. 178 deg. light_set admits outer_deg
// up to 90 (a 180-deg projection degenerates); a zero-width cone would
// collapse to a ray. Both ends stay finite and valid.
const SPOT_FOVY_MIN: f64 = 0.0174532925;
const SPOT_FOVY_MAX: f64 = 3.10669454;

/// Fit the shadow-casting spots' cone frustums and pack the SHADOWS
/// frame block's spot region. `vp`/`budget` MUST be the same pair the
/// caller's light_list_build used (the slot order IS the light list's);
/// `spot_budget` is the configurable casting-light budget (clamped to
/// SPOT_SHADOW_SLOTS; overrun -> the lowest-priority candidates — later
/// in light-list order — keep their light but render lit, and the count
/// is returned + warned, the light-list over-budget warning's pattern);
/// `map_size` the spot atlas's square edge, `tiles` the square tile
/// grid (2 -> four tiles of (map_size/tiles)^2; map_size must divide by
/// tiles); const_bias/slope_scale the shader's bias terms (world
/// meters / tan-slope multiplier, cascade_fit's conventions).
///
/// Returns (slots, dropped): `slots` is exactly the frame block's
/// 96-float spot region — spot_vp[4] (16 floats per slot, the
/// mat4_f32 column order), spot_params[4] (the cascade quad's layout:
/// [1/tile_edge, slope scale, const bias m, 1/(far - near)]),
/// spot_tile[4] ([u0, v0, the tile's atlas-uv edge, 0]; edge 0 =
/// inactive = lit) — splice it at float 132 of the 228-float SHADOWS
/// frame block (the depth pass's per-slot ShadowFrame is the slot's
/// vp + params pair). `dropped` counts the candidates that got no tile
/// (budget overrun, degenerate range, invalid tile grid). A candidate
/// whose slot is consumed but whose fit degenerated keeps its slot
/// index with an inactive tile — light_list_build's slot assignment and
/// this pack's never shift apart.
/// Example:
///     var cam = camera::Camera { .. };
///     var vp = camera::view_projection(cam, 16.0 / 9.0);
///     let slots, dropped = scene::spot_shadow_pack(vp, 8, 4, 1024, 2,
///                                                   0.02, 0.05);
fn spot_shadow_pack(vp: vec4<f64>[4], budget: i64, spot_budget: i64,
                    map_size: i64, tiles: i64, const_bias: f64,
                    slope_scale: f64) -> f32[>..], i64 {
    var out: f32[>..] = [];
    var i:   i64      = 0;
    while i < 96 { out.push(0.0); i += 1; }
    var sbud = spot_budget;
    if sbud > SPOT_SHADOW_SLOTS { sbud = SPOT_SHADOW_SLOTS; }
    if sbud < 0 { sbud = 0; }
    let layout_ok = tiles >= 1 && map_size >= tiles && map_size % tiles == 0;
    let picks, _ = light_picks(vp, budget);
    let tile_edge = map_size / tiles;
    let frac = (tile_edge as f64) / map_size;
    var assigned: i64 = 0;
    var dropped:  i64 = 0;
    for pi in 0..picks.len {
        let p = picks[pi];
        if p.kind != LIGHT_SPOT || !p.shadows { continue; }
        if assigned >= sbud { dropped += 1; continue; }
        // The slot index IS the compact assignment order — the same
        // order light_list_build packed the record's spot_dir.w with.
        let k = assigned;
        assigned += 1;
        if !layout_ok || p.range <= SPOT_NEAR {
            // No valid tile grid (or a range inside the near plane):
            // the slot stays zeroed — inactive, the light renders lit.
            dropped += 1;
            continue;
        }
        // The cone frustum: eye at the light, looking along spot_dir;
        // fovy = the FULL outer cone angle (mat::perspective is ZO —
        // the sampler's convention); near SPOT_NEAR, far the range.
        let dir = normalize(p.spot_dir);
        let up = if abs(dir.y) < 0.99 { vec3<f64> { 0.0, 1.0, 0.0 } }
                 else { vec3<f64> { 0.0, 0.0, 1.0 } };
        let lv = look_at(p.pos, p.pos + dir, up);
        let fovy = clamp(radians(2.0 * p.outer_deg),
                         SPOT_FOVY_MIN, SPOT_FOVY_MAX);
        let fvp = mul(perspective(fovy, 1.0, SPOT_NEAR, p.range), lv);
        // Tile grid: slot k at column k % tiles, row k / tiles.
        let col = k % tiles;
        let row = k / tiles;
        // vp: the region's spot_vp block (floats 0..64).
        for r in 0..4 {
            let c4 = fvp[r];
            out[k * 16 + r * 4 + 0] = c4.x as f32;
            out[k * 16 + r * 4 + 1] = c4.y as f32;
            out[k * 16 + r * 4 + 2] = c4.z as f32;
            out[k * 16 + r * 4 + 3] = c4.w as f32;
        }
        // params: the region's spot_params block (floats 64..80).
        out[64 + k * 4 + 0] = (1.0 / tile_edge) as f32;
        out[64 + k * 4 + 1] = slope_scale as f32;
        out[64 + k * 4 + 2] = const_bias as f32;
        out[64 + k * 4 + 3] = (1.0 / (p.range - SPOT_NEAR)) as f32;
        // tile: the region's spot_tile block (floats 80..96).
        out[80 + k * 4 + 0] = (col * frac) as f32;
        out[80 + k * 4 + 1] = (row * frac) as f32;
        out[80 + k * 4 + 2] = frac as f32;
        out[80 + k * 4 + 3] = 0.0;
    }
    if dropped > 0 {
        var msg: u8[>..] = [];
        format(msg, "spot shadow budget (", sbud,
               "): dropped ", dropped, " spot light(s)");
        engine::log(msg, engine::LOG_WARN, "scene");
    }
    return out, dropped;
}

// === Asset table (R-ENT-4: assets by path + hash) =================================

/// Longest stored path (bytes) — the registry's rule: u8[..256] holds
/// 255 bytes + NUL headroom.
const ASSET_PATH_MAX: i64 = 255;

/// Add (or find) an asset: `path` (1..255 bytes) + `hash` (the FNV-1a
/// over the file bytes — assets::registry_hash when the asset is loaded,
/// 0 when unknown). Returns the 1-based index; a path already present
/// returns its existing index (its hash is not overwritten); 0 on an
/// invalid path (logged).
/// Example:
///     let idx = scene::asset_add("models/prop.glb", assets::registry_hash("models/prop.glb"));
fn asset_add(path: const u8[:], hash: u64) -> u32 {
    if path.len == 0 || path.len > ASSET_PATH_MAX {
        engine::log("scene asset path empty or longer than 255 bytes",
                    engine::LOG_ERROR, "scene");
        return 0;
    }
    for i in 0..g_assets.len {
        if g_assets[i].path == path { return (i + 1) as u32; }
    }
    g_assets.push(AssetEntry { path: path, hash: hash });
    return g_assets.len as u32;
}

/// The number of assets in the table.
/// Example:
///     let n = scene::asset_count();
fn asset_count() -> u32 { return g_assets.len as u32; }

/// The index of `path`, or 0 when absent (asset_add's find half).
/// Example:
///     let i = scene::asset_find("assets/cube.mesh");
fn asset_find(path: const u8[:]) -> u32 {
    for i in 0..g_assets.len {
        if g_assets[i].path == path { return (i + 1) as u32; }
    }
    return 0;
}

/// The path at `idx` (1-based; "" out of range).
/// Example:
///     let p = scene::asset_path(1);
fn asset_path(idx: u32) -> u8[..256] {
    if idx == 0 || idx > g_assets.len as u32 { return ""; }
    return g_assets[(idx - 1) as i64].path;
}

/// The content hash at `idx` (1-based; 0 out of range or unknown).
/// Example:
///     let h = scene::asset_hash(1);
fn asset_hash(idx: u32) -> u64 {
    if idx == 0 || idx > g_assets.len as u32 { return 0; }
    return g_assets[(idx - 1) as i64].hash;
}

/// Update the content hash at `idx` (1-based) — the re-import's table
/// refresh (M6-T7, R-ASSET-6): after the registry reloads changed file
/// bytes, the table's hash follows. 0 = out of range; the index itself
/// (and every MeshRenderer/environment reference) stays valid.
/// Example:
///     var idx: u32 = 1;
///     var path: u8[>..] = [];
///     scene::asset_hash_set(idx, assets::file_hash(path));
fn asset_hash_set(idx: u32, hash: u64) -> i32 {
    if idx == 0 || idx > g_assets.len as u32 { return ERR_BAD_ARG; }
    g_assets[(idx - 1) as i64].hash = hash;
    return 0;
}

// === Environment record ===========================================================

/// The scene's environment record (a copy — mutate via environment_set).
/// Example:
///     let env = scene::environment_get();
fn environment_get() -> Environment { return g_env; }

/// Replace the environment record. The tex index must be 0 (none) or a
/// live asset-table index (ERR_NO_ASSET otherwise).
/// Example:
///     var env = scene::environment_get();
///     env.yaw = 1.57;
///     scene::environment_set(env);
fn environment_set(env: Environment) -> i32 {
    if env.tex != 0 && env.tex > g_assets.len as u32 { return ERR_NO_ASSET; }
    g_env = env;
    return 0;
}

// === Event bus (M3-T7 core, M5-T7 completion — DESIGN §5.3, R-LOOP-3) ===========
//
// Typed, flat events, polled once per frame — no callbacks, no
// observer registries (§5.1). One FIFO queue of flat Event structs;
// events carry a kind id, so per-kind FIFO is the subsequence
// property (emit order is the ground truth; draining one kind never
// touches the others — kinds stay independent).
//
// M5-T7 completes the typed kind set and bounds + pools the queue
// (EVENT_MAX slots, capacity chosen at construction; the drains
// consume in place, so the steady state never reallocates —
// `event_capacity` is the observable proof). A full queue rejects
// emits with ERR_CAPACITY (the bus is dumb: it drops, never blocks
// or crashes — a game that overflows drains less often or raises
// the bound at its own risk).
//
// Emitters per family (the layering — a subsystem emits directly
// only when it already depends on scene):
//   - entity: scene emits SPAWNED (entity_new) and DESTROYED
//     (entity_delete) itself — exactly once per transition; a scene
//     load announces every entity it creates.
//   - animation: the game code routes clip markers from the playback
//     queues it owns (playback_drain_events) into the bus with its
//     entity id — anim stays pure (no scene import).
//   - physics: the kind exists with a pinned payload (below); the
//     pull path is contact_count/contact_get (the debug overlay's).
//     A game that wants push routing reads the manifolds after the
//     step and emits — per-step reporting, not begin/end (v1:
//     resting contacts re-report; consumers throttle).
//   - action: the kind exists; when_pressed/when_held are the pull
//     path. Push routing: emit from the block (input stays a leaf —
//     no scene import).
//   - asset: the kind exists; loads report through handles +
//     last_error (the pull path). Push routing: emit on the failure
//     paths a game observes (assets stays below scene).
//
// Events are transient: never serialized (save()/load() don't touch
// them) and scene::clear() drops them with the world.

/// Event kind ids (flat u32). 0 is invalid — the full typed set
/// (R-LOOP-3): animation, entity, physics, action and asset
/// families. The payload slots are kind-specific (see each).
const EV_ANIM_MARKER: u32 = 1; // a clip marker fired: tag = marker index, value = clip time
// M5-T1 opens the entity family: entity_delete emits it (the dead
// handle rides in `entity` as data — the bus is dumb). The game's
// drain is the immediate hook; physics' registry sweep destroys the
// deleted RigidBody's Jolt body on the next step/sync/tick regardless
// (R-ENT-7's physics half — scene never calls physics).
const EV_ENTITY_DESTROYED: u32 = 2;
// M5-T7: entity_new emits this (exactly once per spawn; a scene load
// announces every entity). entity = the new handle.
const EV_ENTITY_SPAWNED: u32 = 3;
// M5-T7: a contact manifold of the last physics step. Payload (the
// push convention — the pull path is contact_count/contact_get):
// entity = Contact.entity1, tag = Contact.entity2 as i32 (handles
// fit up to generation 511), value = penetration_depth as f32.
const EV_PHYSICS_CONTACT: u32 = 4;
// M5-T7: an input action's pressed edge (push routing from
// when_pressed — input never imports scene). entity = ENTITY_NONE,
// tag = the action handle (resolve the name with input::action_name),
// value = the action's value this frame.
const EV_ACTION_FIRED: u32 = 5;
// M5-T7: an asset finished loading / failed (push routing from the
// load paths a game observes). entity = ENTITY_NONE, tag = the asset
// handle (0 on failure), value = 0.0 (failures carry last_error).
const EV_ASSET_LOADED: u32 = 6;
const EV_ASSET_FAILED: u32 = 7;

/// One bus event — flat, copyable, no pointers (§5.3). The payload
/// slots are kind-specific (the conventions are pinned per kind
/// above): EV_ANIM_MARKER carries the clip's marker index in `tag`
/// (resolve the name with anim::clip_marker_name) and the marker's
/// authored clip time in `value`.
/// Example:
///     for ev in scene::event_drain() {
///         if ev.kind == scene::EV_ANIM_MARKER { footstep_hook(ev.entity); }
///     }
struct Event {
    kind:   u32 = 0,
    entity: u32 = 0,   // source entity (ENTITY_NONE = unattributed)
    tag:    i32 = 0,
    value:  f32 = 0.0,
}

/// The queue's bound (M5-T7): capacity chosen at construction, never
/// reallocated in the steady state; a full queue rejects emits
/// (ERR_CAPACITY) — the bus drops, it never blocks or crashes.
const EVENT_MAX: i64 = 4096;

var g_events: Event[..] = [..EVENT_MAX];

// private: the event queue's kind validation — emit and
// private: drain share it.
/// Is `kind` in the typed set? (The single validation point for
/// emit/drain — unknown kinds are rejected, never queued.)
fn ev_kind_ok(kind: u32) -> bool {
    return kind == EV_ANIM_MARKER || kind == EV_ENTITY_DESTROYED
        || kind == EV_ENTITY_SPAWNED || kind == EV_PHYSICS_CONTACT
        || kind == EV_ACTION_FIRED || kind == EV_ASSET_LOADED
        || kind == EV_ASSET_FAILED;
}

/// Emit one event (0 = ok; ERR_BAD_ARG on a kind outside the typed
/// set; ERR_CAPACITY when the queue is full — the event is dropped).
/// `entity` is taken as-is (ENTITY_NONE = unattributed; stale ids are
/// the caller's problem — the bus is dumb; EV_ENTITY_DESTROYED carries
/// the dead handle by design). The animation wiring (the game code
/// owns the playbacks, so anim never imports scene):
///     for ev in anim::playback_drain_events(pb) {
///         scene::event_emit(scene::EV_ANIM_MARKER, entity,
///                           ev.marker, ev.time);
///     }
/// Example:
///     var e = scene::entity_new();
///     scene::event_emit(scene::EV_ANIM_MARKER, e, 0, 0.25);
fn event_emit(kind: u32, entity: u32, tag: i32, value: f32) -> i32 {
    if !ev_kind_ok(kind) { return ERR_BAD_ARG; }
    if g_events.len >= EVENT_MAX { return ERR_CAPACITY; }
    g_events.push(Event {
        kind: kind, entity: entity, tag: tag, value: value,
    });
    return 0;
}

/// Pending events (all kinds) — diagnostic (the live-count pattern).
/// Example:
///     let n = scene::event_count();
fn event_count() -> i32 { return g_events.len as i32; }

/// The queue's capacity (M5-T7's pooling proof: it is chosen at
/// construction and the drains consume in place, so this never moves
/// in the steady state — the observable "allocation counter").
/// Example:
///     let c = scene::event_capacity();
fn event_capacity() -> i64 { return g_events.cap; }

/// Drain ALL pending events (emit order) and clear the queue — the
/// once-per-frame poll (§5.3). Empty when nothing is pending. This
/// form COPIES (the convenience path); the steady-state drain is the
/// zero-allocation block form, `event_each`.
/// Example:
///     var evs = scene::event_drain();
fn event_drain() -> Event[>..] {
    var out: Event[>..] = copy(g_events);
    g_events.clear();
    return out;
}

/// Drain one kind's events (FIFO — the subsequence of the emit order)
/// and leave the other kinds' events in place (kinds are independent).
/// Every kind of the typed set drains; an unknown kind takes nothing.
/// This form COPIES (the convenience path); `event_each_kind` is the
/// zero-allocation block form.
/// Example:
///     var steps = scene::event_drain_kind(scene::EV_ANIM_MARKER);
fn event_drain_kind(kind: u32) -> Event[>..] {
    var out: Event[>..] = [];
    if !ev_kind_ok(kind) { return out; }
    // In-place compaction: the drained kind leaves, the rest shift
    // down (no scratch, the capacity stays).
    var w: i64 = 0;
    var r: i64 = 0;
    while r < g_events.len {
        if g_events[r].kind == kind {
            out.push(g_events[r]);
        } else {
            g_events[w] = g_events[r];
            w += 1;
        }
        r += 1;
    }
    g_events.resize(w);
    return out;
}

/// The steady-state drain (M5-T7's pooling): run the block per pending
/// event IN PLACE (no copy — zero allocation), then consume them.
/// Events emitted DURING the block are re-attached and ride the NEXT
/// drain (re-entrant emit is safe; re-entering a drain from inside a
/// drain block is not — the outer loop's indices would go stale).
/// Example:
///     fn shoot(tag: u32) { }
///     scene::event_each() { ev =>
///         if ev.kind == scene::EV_ACTION_FIRED { shoot(ev.tag as u32); }
///     };
fn event_each<F>() {
    let n: i64 = g_events.len; // the block sees exactly this frame's
    var r: i64 = 0;
    while r < n {
        F(g_events[r]);
        r += 1;
    }
    // Re-attach anything emitted during the block (indices n..len).
    var w: i64 = 0;
    var k: i64 = n;
    let tail = g_events.len;
    while k < tail {
        g_events[w] = g_events[k];
        w += 1;
        k += 1;
    }
    g_events.resize(w);
}

/// The zero-allocation single-kind drain: run the block per event of
/// `kind` (FIFO), consume those, leave the other kinds in place.
/// Emit-during-block rides the next drain (as `event_each`). An
/// unknown kind runs the block zero times.
/// Example:
///     fn spawn_fx(entity: u32) { }
///     scene::event_each_kind(scene::EV_ENTITY_SPAWNED) { ev =>
///         spawn_fx(ev.entity);
///     };
fn event_each_kind<F>(kind: u32) {
    if !ev_kind_ok(kind) { return; }
    let n: i64 = g_events.len;
    var w: i64 = 0;
    var r: i64 = 0;
    while r < n {
        if g_events[r].kind == kind {
            F(g_events[r]);
        } else {
            g_events[w] = g_events[r]; // shift the rest down in place
            w += 1;
        }
        r += 1;
    }
    var tail = g_events.len;
    var k: i64 = n;
    while k < tail {
        g_events[w] = g_events[k];
        w += 1;
        k += 1;
    }
    g_events.resize(w);
}

/// Drop all pending events (with the world — clear() calls this; the
/// capacity stays, so the next frame's emits do not reallocate).
/// Example:
///     scene::event_clear();
fn event_clear() { g_events.clear(); }

// === Scene file format v4 (DESIGN §10.5) ==========================================
//
// Versioned little-endian binary (the std binary module; floats keep
// their bits exactly):
//
//   header    magic "BSCN" (u32), version (u32, = 4)
//   env       tex (u32 asset idx), yaw/pitch/roll/intensity (f32), cubemap (u8)
//   assets    count (u32); per entry: path len (u32), path bytes, hash (u64)
//   entities  count (u32); per record, ascending slot order:
//             slot (u32), generation (u32), component mask (u32),
//             parent handle (u32, NONE = root), then each present
//             component's payload in COMP_* bit order:
//               Transform:    pos 3xf64, rot quat 4xf64 (x,y,z,w), scale 3xf64
//               MeshRenderer: mesh (u32), material (u32), flags (i32)
//               Light:        kind (i32), color 3xf64, intensity (f64),
//                             range (f64), inner_deg (f64), outer_deg (f64),
//                             shadows (u8)          (M2-T1; v2)
//               RigidBody:    shape (i32), dims 3xf64, motion (i32), mass (f64),
//                             friction (f64), restitution (f64), layer (i32)
//                                                        (M4-T4; v3)
//               Name:         len (u32), len bytes (<= 64)   (M5-T3; v4)
//
// v2 (M2-T1) adds the Light component (COMP_LIGHT = 4) — v1 files are
// version-rejected (ERR_VERSION) before their records are read. v1's
// payload order and every v1 field are unchanged, so a v2 scene without
// Light components differs from its v1 form only in the version word.
// v3 (M4-T4) adds RigidBody and v4 (M5-T3) adds Name the same way: each
// bump version-rejects the previous version, and a scene without the new
// component differs from its previous form only in the version word.
//
// Runtime state (dirty/valid flags, cached worlds, child links) is never
// stored — it is recomputed on load, which is what makes save -> load ->
// save byte-identical. Unknown component bits, dangling or cyclic
// parents, out-of-range slots/generations/asset indices/Name lengths and
// trailing bytes are typed loader diagnostics — ERR_FORMAT with a
// message naming the section, never a crash and never a half-loaded
// scene (test/unit/198_serialization fuzzes every truncation prefix).

const SCENE_MAGIC: u32 = 0x4E435342; // "BSCN"
// v3 (M4-T4): adds the RigidBody component (COMP_RIGID_BODY, bit 8) and
// its payload — the description only; the Jolt body handle is runtime
// state and comes back as 0 after a load. v2 files are version-rejected.
// v4 (M5-T3): adds the Name component (COMP_NAME, bit 16) — the inline
// u8[..64] small string, serialized after the RigidBody payload. v3
// files are version-rejected.
// M6-T5 (within v4, no bump): adds the Editor component (COMP_EDITOR,
// bit 32) — an additive optional bit (visible/locked, two 0/1 bytes
// after the Name payload). v4 files without it load with the defaults
// (visible, unlocked); v4 files WITH it are rejected by pre-M6-T5
// readers (the unknown-bit check) — the same one-way door every new
// bit walks through.
const SCENE_VERSION: u32 = 4;

// === Scene parse (M5-T3 — the one strict reader, shared) ==========================
//
// parse_scene turns a file image into a SceneRec list WITHOUT touching
// the arena: every validation the loader ever did (truncation,
// slot/generation ranges, mask bits, asset indices, Light/RigidBody
// value ranges, Name length, duplicate slots, parent resolution,
// cycles, trailing bytes) lives here, so load() and prefab_instantiate()
// share one reader — a fragment can never validate one way and apply
// another. The parsed asset table and environment ride in staging
// globals (a struct cannot carry two resizable fields — ADR-07 S3 —
// and the image only needs to outlive the parse until the consumer
// applies it). One parse at a time: nothing nests a parse inside
// another (load and prefab are leaf calls), and a failed parse clears
// the staging (parse_fail), so a consumer never reads stale staging.

/// One parsed entity record: the file's slot/generation/mask/parent,
/// the component payloads (zeroed while their bit is absent), the
/// Name's location in the file image (offset + length — no copy; the
/// consumer copies it into the arena), and the parent's parsed-record
/// index (parent_rec, -1 = root — filled by the resolution pass; an
/// internal, consumers ignore it). All fields are fixed-size: the
/// array of records is the resizable part.
struct SceneRec {
    slot:       u32 = 0,
    gen:        u32 = 0,
    mask:       u32 = 0,
    parent:     u32 = ENTITY_NONE,
    name_at:    i64 = -1,
    name_len:   i64 = 0,
    parent_rec: i64 = -1,
    t:          Transform,
    mr:         MeshRenderer,
    lt:         Light,
    rb:         RigidBody,
    ed:         Editor,
}

// Staging: filled by parse_scene, consumed immediately by load() or
// prefab_instantiate() (see the section note).
var g_parse_assets: AssetEntry[>..] = [];
var g_parse_env:    Environment     = Environment { .. };

// private: parse's failure funnel — ERROR log, staging
// private: clear, code.
/// Log `msg` at ERROR, clear the staging, return `code` — parse's
/// failure funnel. The arena is the CALLER's to clean: load() cleared
/// before parsing; prefab_instantiate() never touched it.
fn parse_fail(code: i32, msg: const u8[:]) -> i32 {
    engine::log(msg, engine::LOG_ERROR, "scene");
    g_parse_assets = [];
    g_parse_env = Environment { .. };
    return code;
}

/// Parse a scene-file image into records — no arena writes (see the
/// section note). Returns (records, 0) on success; on failure the
/// records are empty and the code is typed: ERR_VERSION (version is
/// not SCENE_VERSION) or ERR_FORMAT (bad magic, truncation, unknown
/// component bits — the message names them — duplicate slots, dangling
/// or cyclic parents, out-of-range asset indices / Name lengths /
/// slots / generations, trailing bytes).
/// Example:
///     var bytes: u8[>..] = [];
///     let recs, code = scene::parse_scene(bytes);
///     if code == 0 { /* inspect recs */ }
fn parse_scene(data: const u8[:]) -> SceneRec[>..], i32 {
    g_parse_assets = [];
    g_parse_env = Environment { .. };
    var recs: SceneRec[>..] = [];
    var r = binary::reader(data);
    let magic, ok1 = binary::read_u32le(r);
    if !ok1 || magic != SCENE_MAGIC {
        return recs, parse_fail(ERR_FORMAT, "scene file: bad magic or truncated header");
    }
    let version, ok2 = binary::read_u32le(r);
    if !ok2 { return recs, parse_fail(ERR_FORMAT, "scene file: truncated header"); }
    if version != SCENE_VERSION {
        var msg: u8[>..] = [];
        format(msg, "scene file version ", version, " not supported (this engine reads ",
               SCENE_VERSION, ")");
        return recs, parse_fail(ERR_VERSION, msg);
    }
    // Environment (staged; the tex index is validated after the table).
    let tex, e1 = binary::read_u32le(r);
    let yaw, e2 = binary::read_f32le(r);
    let pitch, e3 = binary::read_f32le(r);
    let roll, e4 = binary::read_f32le(r);
    let intensity, e5 = binary::read_f32le(r);
    let cub, e6 = binary::read_u8(r);
    if !(e1 && e2 && e3 && e4 && e5 && e6) {
        return recs, parse_fail(ERR_FORMAT, "scene file: truncated environment record");
    }
    if cub > 1 { return recs, parse_fail(ERR_FORMAT, "scene file: environment cubemap flag not 0/1"); }
    g_parse_env = Environment {
        tex:     tex, yaw: yaw, pitch: pitch, roll: roll, intensity: intensity,
        cubemap: cub == 1,
    };
    // Asset table.
    let asset_count_f, a1 = binary::read_u32le(r);
    if !a1 { return recs, parse_fail(ERR_FORMAT, "scene file: truncated asset count"); }
    for k in 0..asset_count_f as i64 {
        let plen, p1 = binary::read_u32le(r);
        if !p1 || plen == 0 || plen > ASSET_PATH_MAX {
            return recs, parse_fail(ERR_FORMAT, "scene file: bad asset path length");
        }
        let pbytes, p2 = binary::read_bytes(r, plen);
        let hash, p3 = binary::read_u64le(r);
        if !(p2 && p3) { return recs, parse_fail(ERR_FORMAT, "scene file: truncated asset entry"); }
        g_parse_assets.push(AssetEntry { path: pbytes, hash: hash });
    }
    if tex != 0 && tex > g_parse_assets.len as u32 {
        return recs, parse_fail(ERR_FORMAT, "scene file: environment texture index out of range");
    }
    // Entity records.
    let n, n1 = binary::read_u32le(r);
    if !n1 { return recs, parse_fail(ERR_FORMAT, "scene file: truncated entity count"); }
    if n > ENTITY_MAX_SLOTS {
        return recs, parse_fail(ERR_FORMAT, "scene file: entity count overflows the arena");
    }
    for k in 0..n as i64 {
        let slot, s1 = binary::read_u32le(r);
        let gen, s2 = binary::read_u32le(r);
        let mask, s3 = binary::read_u32le(r);
        let parent, s4 = binary::read_u32le(r);
        if !(s1 && s2 && s3 && s4) {
            return recs, parse_fail(ERR_FORMAT, "scene file: truncated entity record");
        }
        if slot >= ENTITY_MAX_SLOTS {
            return recs, parse_fail(ERR_FORMAT, "scene file: entity slot overflows 22 bits");
        }
        if gen == 0 || gen > ENTITY_MAX_GENERATION {
            return recs, parse_fail(ERR_FORMAT, "scene file: entity generation out of range");
        }
        if mask != 0 && (mask & COMP_ALL) != mask {
            var msg: u8[>..] = [];
            format(msg, "scene file: unknown component bits (", mask & ~COMP_ALL,
                   ") in entity record");
            return recs, parse_fail(ERR_FORMAT, msg);
        }
        // Duplicate slots (v4 moves the check into parse — the reader is
        // arena-free now; the old load caught it against the half-filled
        // arena). Linear scan at v1 scale, like entity_new's free walk.
        var dup = false;
        for j in 0..recs.len {
            if recs[j].slot == slot { dup = true; }
        }
        if dup {
            return recs, parse_fail(ERR_FORMAT, "scene file: duplicate entity slot");
        }
        var rec = SceneRec { .. };
        rec.slot = slot;
        rec.gen = gen;
        rec.mask = mask;
        rec.parent = parent;
        var t = Transform { .. };
        if (mask & COMP_TRANSFORM) != 0 {
            let px, f1 = binary::read_f64le(r);
            let py, f2 = binary::read_f64le(r);
            let pz, f3 = binary::read_f64le(r);
            let rx, f4 = binary::read_f64le(r);
            let ry, f5 = binary::read_f64le(r);
            let rz, f6 = binary::read_f64le(r);
            let rw, f7 = binary::read_f64le(r);
            let sx, f8 = binary::read_f64le(r);
            let sy, f9 = binary::read_f64le(r);
            let sz, f10 = binary::read_f64le(r);
            if !(f1 && f2 && f3 && f4 && f5 && f6 && f7 && f8 && f9 && f10) {
                return recs, parse_fail(ERR_FORMAT, "scene file: truncated Transform payload");
            }
            t.pos = vec3<f64> { px, py, pz };
            t.rot = quat<f64> { rx, ry, rz, rw };
            t.scale = vec3<f64> { sx, sy, sz };
            t.parent = parent;
            t.dirty = true; // the cascade recomputes every world on first read
        }
        var mr = MeshRenderer { .. };
        if (mask & COMP_MESH_RENDERER) != 0 {
            let mesh, m1 = binary::read_u32le(r);
            let material, m2 = binary::read_u32le(r);
            let flags, m3 = binary::read_i32le(r);
            if !(m1 && m2 && m3) {
                return recs, parse_fail(ERR_FORMAT, "scene file: truncated MeshRenderer payload");
            }
            if (mesh != 0 && mesh > g_parse_assets.len as u32) ||
               (material != 0 && material > g_parse_assets.len as u32) {
                return recs, parse_fail(ERR_FORMAT, "scene file: MeshRenderer asset index out of range");
            }
            mr.mesh = mesh;
            mr.material = material;
            mr.flags = flags;
        }
        var lt = Light { .. };
        if (mask & COMP_LIGHT) != 0 {
            let kind, l1 = binary::read_i32le(r);
            let cx, l2 = binary::read_f64le(r);
            let cy, l3 = binary::read_f64le(r);
            let cz, l4 = binary::read_f64le(r);
            let inten, l5 = binary::read_f64le(r);
            let rng, l6 = binary::read_f64le(r);
            let inner, l7 = binary::read_f64le(r);
            let outer, l8 = binary::read_f64le(r);
            let shad, l9 = binary::read_u8(r);
            if !(l1 && l2 && l3 && l4 && l5 && l6 && l7 && l8 && l9) {
                return recs, parse_fail(ERR_FORMAT, "scene file: truncated Light payload");
            }
            if kind < LIGHT_DIRECTIONAL || kind > LIGHT_SPOT {
                return recs, parse_fail(ERR_FORMAT, "scene file: Light kind out of range");
            }
            if shad > 1 {
                return recs, parse_fail(ERR_FORMAT, "scene file: Light shadow flag not 0/1");
            }
            lt.kind = kind;
            lt.color = vec3<f64> { cx, cy, cz };
            lt.intensity = inten;
            lt.range = rng;
            lt.inner_deg = inner;
            lt.outer_deg = outer;
            lt.shadows = shad == 1;
        }
        var rb = RigidBody { .. };
        if (mask & COMP_RIGID_BODY) != 0 {
            let shape, b1 = binary::read_i32le(r);
            let dx, b2 = binary::read_f64le(r);
            let dy, b3 = binary::read_f64le(r);
            let dz, b4 = binary::read_f64le(r);
            let motion, b5 = binary::read_i32le(r);
            let mass, b6 = binary::read_f64le(r);
            let friction, b7 = binary::read_f64le(r);
            let restitution, b8 = binary::read_f64le(r);
            let layer, b9 = binary::read_i32le(r);
            if !(b1 && b2 && b3 && b4 && b5 && b6 && b7 && b8 && b9) {
                return recs, parse_fail(ERR_FORMAT, "scene file: truncated RigidBody payload");
            }
            if shape < SHAPE_BOX || shape > SHAPE_CAPSULE {
                return recs, parse_fail(ERR_FORMAT, "scene file: RigidBody shape out of range");
            }
            if motion < MOTION_STATIC || motion > MOTION_DYNAMIC {
                return recs, parse_fail(ERR_FORMAT, "scene file: RigidBody motion out of range");
            }
            rb.shape = shape;
            rb.dims = vec3<f64> { dx, dy, dz };
            rb.motion = motion;
            rb.mass = mass;
            rb.friction = friction;
            rb.restitution = restitution;
            rb.layer = layer;
            // `body` stays 0: the Jolt handle is runtime state (see the
            // RigidBody doc); physics::body_add (re)creates it.
        }
        if (mask & COMP_NAME) != 0 {
            // v4: the Name rides after the RigidBody payload — length +
            // bytes, at most NAME_MAX. The bytes stay in the image
            // (name_at/name_len); the consumer copies them into the
            // arena.
            let nlen_u, nl1 = binary::read_u32le(r);
            if !nl1 {
                return recs, parse_fail(ERR_FORMAT, "scene file: truncated Name length");
            }
            let nlen = nlen_u as i64;
            if nlen > NAME_MAX {
                return recs, parse_fail(ERR_FORMAT, "scene file: Name longer than 64 bytes");
            }
            rec.name_at = r.pos;
            let _, nb1 = binary::read_bytes(r, nlen);
            if !nb1 {
                return recs, parse_fail(ERR_FORMAT, "scene file: truncated Name payload");
            }
            rec.name_len = nlen;
        }
        if (mask & COMP_EDITOR) != 0 {
            // M6-T5: the editor state rides after the Name payload —
            // two 0/1 bytes (visible, locked).
            let ev, e1 = binary::read_u8(r);
            let el, e2 = binary::read_u8(r);
            if !e1 || !e2 {
                return recs, parse_fail(ERR_FORMAT, "scene file: truncated Editor payload");
            }
            if ev > 1 || el > 1 {
                return recs, parse_fail(ERR_FORMAT, "scene file: Editor flag not 0/1");
            }
            rec.ed.visible = ev == 1;
            rec.ed.locked = el == 1;
        }
        rec.t = t;
        rec.mr = mr;
        rec.lt = lt;
        rec.rb = rb;
        recs.push(rec);
    }
    // Parents must resolve to a parsed record with a Transform — the
    // generation must match too (the handle IS (slot, generation)) — and
    // the hierarchy must be acyclic. Pass 1 resolves (and caches the
    // record index in parent_rec); pass 2 walks the chains. Linear scans
    // at v1 scale (the arena scans linearly too — entity_new's free
    // walk); fragments are editor-sized, full scenes are thousands.
    for k in 0..recs.len {
        let parent = recs[k].parent;
        if parent == ENTITY_NONE { continue; }
        var found: i64 = -1;
        for j in 0..recs.len {
            if recs[j].slot == entity_index(parent) &&
               recs[j].gen == entity_generation(parent) {
                found = j;
            }
        }
        if found < 0 || (recs[found].mask & COMP_TRANSFORM) == 0 {
            return recs, parse_fail(ERR_FORMAT,
                             "scene file: entity parent does not resolve to a Transform");
        }
        recs[k].parent_rec = found;
    }
    for k in 0..recs.len {
        if recs[k].parent_rec < 0 { continue; }
        var cur = recs[k].parent_rec;
        var steps: i64 = 0;
        while true {
            if cur == k {
                return recs, parse_fail(ERR_FORMAT, "scene file: parent cycle");
            }
            steps += 1;
            if steps > recs.len {
                return recs, parse_fail(ERR_FORMAT,
                                 "scene file: parent chain longer than the entity count");
            }
            if recs[cur].parent_rec < 0 { break; } // reached a root — clean
            cur = recs[cur].parent_rec;
        }
    }
    if r.pos != data.len {
        return recs, parse_fail(ERR_FORMAT, "scene file: trailing bytes after the last record");
    }
    return recs, 0;
}

// private: the loader's arena validation — load() and
// private: prefab_instantiate() call it.
/// Validate the APPLIED arena hierarchy (every parent resolves to a live
/// entity with a Transform; no cycles) and rebuild the child links (slot
/// order, front insertion — the order only walks the dirty cascade, never
/// semantics). load() and prefab_instantiate() share it: parse_scene
/// already validated the FILE, this validates the arena — the
/// defense-in-depth pair, so a bug in either apply path cannot ship a
/// broken hierarchy. Returns 0, or a logged ERR_FORMAT (the arena is the
/// caller's to clean on failure).
fn link_hierarchy() -> i32 {
    var n: i64 = 0;
    for i in 0..g_slot_used.len {
        if g_slot_used[i] { n += 1; }
    }
    for i in 0..g_slot_used.len {
        if !g_slot_used[i] || (g_comp_mask[i] & COMP_TRANSFORM) == 0 { continue; }
        let e = entity_pack(i as u32, g_slot_gen[i]);
        let parent = g_transforms[i].parent;
        if parent == ENTITY_NONE { continue; }
        if !entity_valid(parent) ||
           (g_comp_mask[entity_index(parent) as i64] & COMP_TRANSFORM) == 0 {
            engine::log("scene file: entity parent does not resolve to a Transform",
                        engine::LOG_ERROR, "scene");
            return ERR_FORMAT;
        }
        var cur = parent;
        var steps: i64 = 0;
        while cur != ENTITY_NONE {
            if cur == e {
                engine::log("scene file: parent cycle", engine::LOG_ERROR, "scene");
                return ERR_FORMAT;
            }
            steps += 1;
            if steps > n {
                engine::log("scene file: parent chain longer than the entity count",
                            engine::LOG_ERROR, "scene");
                return ERR_FORMAT;
            }
            cur = g_transforms[entity_index(cur) as i64].parent;
        }
    }
    for i in 0..g_slot_used.len {
        if !g_slot_used[i] || (g_comp_mask[i] & COMP_TRANSFORM) == 0 { continue; }
        let e = entity_pack(i as u32, g_slot_gen[i]);
        let parent = g_transforms[i].parent;
        if parent != ENTITY_NONE { link_child_front(parent, e); }
    }
    return 0;
}

/// Serialize the scene to a scene-file image. Cannot fail: every field
/// has a bounded representation (paths <= 255 bytes, slots < 2^22).
/// The file is written by the caller — the demo/editor pattern is
/// os::write_file(path, scene::save()).
/// Example:
///     var bytes = scene::save();
fn save() -> u8[>..] {
    var out: u8[>..] = [];
    binary::write_u32le(out, SCENE_MAGIC);
    binary::write_u32le(out, SCENE_VERSION);
    // Environment.
    binary::write_u32le(out, g_env.tex);
    binary::write_f32le(out, g_env.yaw);
    binary::write_f32le(out, g_env.pitch);
    binary::write_f32le(out, g_env.roll);
    binary::write_f32le(out, g_env.intensity);
    binary::write_u8(out, if g_env.cubemap { 1 } else { 0 });
    // Asset table, insertion order.
    binary::write_u32le(out, g_assets.len as u32);
    for a in 0..g_assets.len {
        let p = g_assets[a].path;
        binary::write_u32le(out, p.len as u32);
        for b in 0..p.len { out.push(p[b]); }
        binary::write_u64le(out, g_assets[a].hash);
    }
    // Entity records, ascending slot order.
    var n: i64 = 0;
    for i in 0..g_slot_used.len {
        if g_slot_used[i] { n += 1; }
    }
    binary::write_u32le(out, n as u32);
    for i in 0..g_slot_used.len {
        if !g_slot_used[i] { continue; }
        // Masked with COMP_ALL: as of v4 every known bit is serializable,
        // so the mask is belt-and-braces — save stays self-consistent
        // (every file it writes, load accepts) even if a runtime-only
        // bit is ever added.
        let mask = g_comp_mask[i] & COMP_ALL;
        let has_t = (mask & COMP_TRANSFORM) != 0;
        binary::write_u32le(out, i as u32);
        binary::write_u32le(out, g_slot_gen[i]);
        binary::write_u32le(out, mask);
        binary::write_u32le(out, if has_t { g_transforms[i].parent } else { ENTITY_NONE });
        if has_t {
            let t = g_transforms[i];
            binary::write_f64le(out, t.pos.x);
            binary::write_f64le(out, t.pos.y);
            binary::write_f64le(out, t.pos.z);
            binary::write_f64le(out, t.rot.x);
            binary::write_f64le(out, t.rot.y);
            binary::write_f64le(out, t.rot.z);
            binary::write_f64le(out, t.rot.w);
            binary::write_f64le(out, t.scale.x);
            binary::write_f64le(out, t.scale.y);
            binary::write_f64le(out, t.scale.z);
        }
        if (mask & COMP_MESH_RENDERER) != 0 {
            binary::write_u32le(out, g_meshes[i].mesh);
            binary::write_u32le(out, g_meshes[i].material);
            binary::write_i32le(out, g_meshes[i].flags);
        }
        if (mask & COMP_LIGHT) != 0 {
            let lt = g_lights[i];
            binary::write_i32le(out, lt.kind);
            binary::write_f64le(out, lt.color.x);
            binary::write_f64le(out, lt.color.y);
            binary::write_f64le(out, lt.color.z);
            binary::write_f64le(out, lt.intensity);
            binary::write_f64le(out, lt.range);
            binary::write_f64le(out, lt.inner_deg);
            binary::write_f64le(out, lt.outer_deg);
            binary::write_u8(out, if lt.shadows { 1 } else { 0 });
        }
        if (mask & COMP_RIGID_BODY) != 0 {
            // The description only — `body` is a runtime Jolt handle,
            // never serialized (a loaded scene re-creates bodies with
            // physics::body_add; see the RigidBody doc).
            let rb = g_rigid_bodies[i];
            binary::write_i32le(out, rb.shape);
            binary::write_f64le(out, rb.dims.x);
            binary::write_f64le(out, rb.dims.y);
            binary::write_f64le(out, rb.dims.z);
            binary::write_i32le(out, rb.motion);
            binary::write_f64le(out, rb.mass);
            binary::write_f64le(out, rb.friction);
            binary::write_f64le(out, rb.restitution);
            binary::write_i32le(out, rb.layer);
        }
        if (mask & COMP_NAME) != 0 {
            // v4: the inline small string rides before the Editor
            // payload — length + bytes, at most NAME_MAX.
            let s = g_names[i];
            binary::write_u32le(out, s.len as u32);
            for b in 0..s.len { out.push(s[b]); }
        }
        if (mask & COMP_EDITOR) != 0 {
            // M6-T5: the editor state rides last — two 0/1 bytes
            // (visible, locked).
            binary::write_u8(out, if g_editors[i].visible { 1 } else { 0 });
            binary::write_u8(out, if g_editors[i].locked { 1 } else { 0 });
        }
    }
    return out;
}

// private: the loader's failure funnel — ERROR log,
// private: wipe, code (load's failure paths).
/// Log `msg` at ERROR, wipe the scene, return `code` — every load
/// failure funnels through here, so a failed load never leaves a half
/// -loaded scene behind.
fn load_fail(code: i32, msg: const u8[:]) -> i32 {
    engine::log(msg, engine::LOG_ERROR, "scene");
    clear();
    return code;
}

/// Load a scene-file image, replacing the current scene (the scene is
/// cleared first; on any failure it is left empty and the reason is
/// logged — parse_scene's typed diagnostics, see there). Codes: 0 = ok,
/// ERR_VERSION (version is not SCENE_VERSION), ERR_FORMAT (bad magic,
/// truncation, unknown component bits, duplicate slots, dangling or
/// cyclic parents, out-of-range slots/generations/asset indices/Name
/// lengths, trailing bytes). The file is read by the caller —
/// os::read_file into a u8[>..], then scene::load(buf).
/// Example:
///     var buf: u8[>..] = [];
///     if read_file("level.scene", buf) { scene::load(buf); }
fn load(data: const u8[:]) -> i32 {
    clear();
    let recs, code = parse_scene(data);
    if code != 0 { return code; }
    // The parsed asset table rides into the live one — the records'
    // MeshRenderer references are its 1-based indices (R-ENT-4's
    // path + hash table).
    for a in 0..g_parse_assets.len {
        g_assets.push(g_parse_assets[a]);
    }
    // Apply: the file's slots and generations ride as-is (the arena is
    // empty — clear() above — so every record takes exactly what it
    // names). Names copy out of the image into the inline small string.
    for k in 0..recs.len {
        let slot = recs[k].slot;
        let gen = recs[k].gen;
        let mask = recs[k].mask;
        slot_assign(slot, gen);
        g_comp_mask[slot as i64] = mask;
        if (mask & COMP_TRANSFORM) != 0 { g_transforms[slot as i64] = recs[k].t; }
        if (mask & COMP_MESH_RENDERER) != 0 { g_meshes[slot as i64] = recs[k].mr; }
        if (mask & COMP_LIGHT) != 0 { g_lights[slot as i64] = recs[k].lt; }
        if (mask & COMP_RIGID_BODY) != 0 { g_rigid_bodies[slot as i64] = recs[k].rb; }
        if (mask & COMP_NAME) != 0 {
            var nb: u8[>..] = [];
            nb.resize(recs[k].name_len, 0);
            var z: i64 = 0;
            while z < recs[k].name_len { nb[z] = data[recs[k].name_at + z]; z += 1; }
            g_names[slot as i64] = nb;
        }
        if (mask & COMP_EDITOR) != 0 { g_editors[slot as i64] = recs[k].ed; }
    }
    let vcode = link_hierarchy();
    if vcode != 0 { clear(); return vcode; }
    g_env = g_parse_env;
    g_parse_assets = [];
    g_parse_env = Environment { .. };
    return 0;
}

/// Instantiate a prefab — a saved scene fragment (a scene::save() image
/// of the fragment, R-ENT-6) — INTO the current scene: the live scene
/// keeps everything it has, and the fragment's entities are appended
/// with fresh handles (the free-list path — new generations, nothing
/// aliases). The fragment's hierarchy rides as-is (parents remap to the
/// new handles); its asset references remap through asset_add (dedup by
/// path — R-ASSET-4 — so a shared asset stays one entry); its RigidBody
/// descriptions copy as parsed (the Jolt bodies come back as 0 —
/// physics::body_add re-creates them, same as a load).
///
/// The override: the fragment's first root (the first parent-NONE record
/// in file order) takes `pos`/`rot`/`scale` as its local Transform and
/// `name` as its name — placement is the common override; anything
/// deeper is instantiate-then-edit through the normal API. The root
/// must carry a Transform (a bare fragment is rejected, typed); the
/// fragment's Environment is ignored (the scene keeps its own).
///
/// Returns (root handle, 0) on success; (ENTITY_NONE, code) on failure —
/// the code is parse's typed diagnostics (ERR_VERSION / ERR_FORMAT) or
/// ERR_BAD_ARG (empty fragment / root without Transform) or
/// ERR_CAPACITY (the arena filled mid-instantiate — the entities made
/// so far are deleted again, so a failed prefab leaves no trace).
/// Example:
///     var bytes: u8[>..] = [];
///     let inst, code = scene::prefab_instantiate(bytes,
///                             vec3<f64> { 1.0, 0.0, 2.0 },
///                             quat<f64> { 0.0, 0.0, 0.0, 1.0 },
///                             vec3<f64> { 1.0, 1.0, 1.0 }, "crate_1");
fn prefab_instantiate(data: const u8[:], pos: vec3<f64>, rot: quat<f64>,
                      scale: vec3<f64>, name: u8[:]) -> u32, i32 {
    let recs, code = parse_scene(data);
    if code != 0 { return ENTITY_NONE, code; }
    if recs.len == 0 {
        engine::log("prefab: fragment has no entities", engine::LOG_ERROR, "scene");
        g_parse_assets = [];
        g_parse_env = Environment { .. };
        return ENTITY_NONE, ERR_BAD_ARG;
    }
    // The root record: the first root in file order. It must carry a
    // Transform — the placement override has nowhere else to live.
    var root_k: i64 = -1;
    for k in 0..recs.len {
        if recs[k].parent == ENTITY_NONE { root_k = k; break; }
    }
    if root_k < 0 || (recs[root_k].mask & COMP_TRANSFORM) == 0 {
        engine::log("prefab: root entity has no Transform (cannot place)",
                    engine::LOG_ERROR, "scene");
        g_parse_assets = [];
        g_parse_env = Environment { .. };
        return ENTITY_NONE, ERR_BAD_ARG;
    }
    // Asset remap: the fragment's 1-based indices -> the live table
    // (asset_add dedups by path; 0 cannot appear — parse rejected empty
    // or over-long paths, so every remap lands on a live entry).
    var amap: i64[>..] = [];
    for a in 0..g_parse_assets.len {
        amap.push(asset_add(g_parse_assets[a].path, g_parse_assets[a].hash));
    }
    g_parse_assets = [];
    g_parse_env = Environment { .. };
    // Fresh entities for every record. Arena-full mid-way: delete the
    // ones made (they die like any delete — events and all) and report
    // typed; a failed prefab leaves no trace.
    var new_h: u32[>..] = [];
    var old_s: i64[>..] = [];
    for k in 0..recs.len {
        let h = entity_new();
        if h == ENTITY_NONE {
            var z = new_h.len - 1;
            while z >= 0 { entity_delete(new_h[z]); z -= 1; }
            return ENTITY_NONE, ERR_CAPACITY;
        }
        new_h.push(h);
        old_s.push(recs[k].slot);
    }
    // Apply: components ride as parsed; parents remap fragment slot ->
    // new handle (parse resolved every parent, so the scan always
    // lands); the root record takes the placement override; names copy
    // out of the image (the root's takes the override name).
    for k in 0..recs.len {
        let i = entity_index(new_h[k]) as i64;
        let mask = recs[k].mask;
        g_comp_mask[i] = mask;
        if (mask & COMP_TRANSFORM) != 0 {
            var t = recs[k].t;
            t.dirty = true;
            if recs[k].parent != ENTITY_NONE {
                let ps = entity_index(recs[k].parent) as i64;
                var j: i64 = 0;
                while j < old_s.len && old_s[j] != ps { j += 1; }
                if j < old_s.len { t.parent = new_h[j]; }
            }
            if k == root_k {
                t.pos = pos;
                t.rot = rot;
                t.scale = scale;
            }
            g_transforms[i] = t;
        }
        if (mask & COMP_MESH_RENDERER) != 0 {
            var mr = recs[k].mr;
            if mr.mesh != 0 { mr.mesh = amap[(mr.mesh as i64) - 1] as u32; }
            if mr.material != 0 { mr.material = amap[(mr.material as i64) - 1] as u32; }
            g_meshes[i] = mr;
        }
        if (mask & COMP_LIGHT) != 0 { g_lights[i] = recs[k].lt; }
        if (mask & COMP_RIGID_BODY) != 0 { g_rigid_bodies[i] = recs[k].rb; }
        if (mask & COMP_NAME) != 0 {
            var nb: u8[>..] = [];
            nb.resize(recs[k].name_len, 0);
            var z: i64 = 0;
            while z < recs[k].name_len { nb[z] = data[recs[k].name_at + z]; z += 1; }
            g_names[i] = nb;
        }
        if (mask & COMP_EDITOR) != 0 { g_editors[i] = recs[k].ed; }
        if k == root_k { name_set(new_h[k], name); }
    }
    let vcode = link_hierarchy();
    if vcode != 0 {
        var z = new_h.len - 1;
        while z >= 0 { entity_delete(new_h[z]); z -= 1; }
        return ENTITY_NONE, vcode;
    }
    return new_h[root_k], 0;
}
/// Wipe all scene state — entities, components, links, assets,
/// environment — back to a fresh module. Games call it at shutdown;
/// load() starts from it.
/// Example:
///     scene::clear();
fn clear() {
    g_slot_used = [];
    g_slot_gen = [];
    g_comp_mask = [];
    g_transforms = [];
    g_worlds = [];
    g_meshes = [];
    g_lights = [];
    g_rigid_bodies = [];
    g_child_head = [];
    g_next_sibling = [];
    g_names = [];
    g_editors = [];
    g_assets = [];
    g_free = [];
    g_env = Environment { .. };
    event_clear(); // transient: the bus resets with the world
}

// --- Generic component stores (M5-T2 — DESIGN §10.3, ADR-07) ----------------
//
// Game-owned components (DESIGN §10.3's Pickup / Health) live in
// caller-owned generic stores keyed by entity handle. The M5-T2 spike
// confirmed monomorphized per-type state is sound in Goose: a generic
// Store<T> gives each instantiation its own storage, and the engine's
// generic functions instantiate over game-defined types across module
// boundaries. One constraint shapes the whole design — module globals
// are SHARED across generic instantiations (the C++ template rule), so
// a hidden per-type registry is impossible: the store must be a value
// the game creates and owns (ADR-07).
//
// Validation reuses the arena's generation scheme (the same one
// entity_valid applies): each entry records the entity generation at
// write time (the stamp), so a deleted entity's entry goes unreachable
// and a reused slot never aliases the previous occupant's data. Stale
// entries are reclaimed lazily — overwritten when the slot is reused or
// dropped wholesale by store_clear — so the game never sweeps (each_with
// skips them). scene::clear() invalidates every handle, which retires
// all store entries the same way.

/// One slot of a Store<T>: the entity generation at write time (the
/// stamp; 0 = empty / never written) and the value. The stamp is what
/// makes a stale entry unreachable and a reused slot alias-free.
struct StoreEntry<T> {
    stamp: u32 = 0,
    val:   T,
}

/// A generation-validated store for ONE game component type. Slot-indexed
/// (parallel to the arena) and keyed by entity handle. The game creates
/// one per component type and owns it as a plain value:
///
///     var pickups = scene::store_new<Pickup>();
///
/// See the section header for the design; ADR-07 records the decision.
struct Store<T> {
    ents: StoreEntry<T>[>..] = [],
}

/// Create an empty store for type T.
/// Example:
///     var pickups = scene::store_new<scene::Transform>();
fn store_new<T>() -> Store<T> {
    return Store<T> { ents: [] };
}

/// Attach (or overwrite) a component value on a LIVE entity. Returns
/// false for a stale or never-existing handle — M5-T1's delete safety
/// extends to game components: a dead entity cannot be written.
/// Example:
///     var pickups = scene::store_new<scene::Transform>();
///     var e = scene::entity_new();
///     scene::store_set(pickups, e, scene::Transform { .. });
fn store_set<T>(s: Store<T>&, e: u32, v: T) -> bool {
    if !entity_valid(e) { return false; }
    let i = entity_index(e) as i64;
    while s.ents.len <= i {
        s.ents.push(StoreEntry<T> { stamp: 0, val: default<T>() });
    }
    s.ents[i].stamp = entity_generation(e);
    s.ents[i].val = v;
    return true;
}

/// Read a component value. Returns (default<T>(), false) when the handle
/// is stale, the slot was never written, or the slot was reused by another
/// entity (the stamp no longer matches the handle's generation).
/// Example:
///     var pickups = scene::store_new<scene::Transform>();
///     var e = scene::entity_new();
///     fn collect(p: scene::Transform) { }
///     let p, ok = scene::store_get(pickups, e);
///     if ok { collect(p); }
fn store_get<T>(s: Store<T>&, e: u32) -> T, bool {
    if !entity_valid(e) { return default<T>(), false; }
    let i = entity_index(e) as i64;
    if i >= s.ents.len { return default<T>(), false; }
    if s.ents[i].stamp != entity_generation(e) { return default<T>(), false; }
    return s.ents[i].val, true;
}

/// Detach a component from a LIVE entity (clears the stamp; the slot
/// reads empty until the next store_set). False for a stale handle or a
/// slot that does not hold this entity's entry.
/// Example:
///     var pickups = scene::store_new<scene::Transform>();
///     var e = scene::entity_new();
///     scene::store_remove(pickups, e);
fn store_remove<T>(s: Store<T>&, e: u32) -> bool {
    if !entity_valid(e) { return false; }
    let i = entity_index(e) as i64;
    if i >= s.ents.len { return false; }
    if s.ents[i].stamp != entity_generation(e) { return false; }
    s.ents[i].stamp = 0;
    return true;
}

// private: the Store's liveness test — the count and
// private: each_with walks share it.
/// True when slot `i` holds a live entry: its stamp names an entity that
/// is still valid. The liveness test the walks (count, each_with) share.
fn store_live<T>(s: Store<T>&, i: i64) -> bool {
    if s.ents[i].stamp == 0 { return false; }
    return entity_valid(entity_pack(i as u32, s.ents[i].stamp));
}

/// The number of live entries (stale and reused slots do not count).
/// Example:
///     var pickups = scene::store_new<scene::Transform>();
///     fn spawn_more() { }
///     if scene::store_count(pickups) == 0 { spawn_more(); }
fn store_count<T>(s: Store<T>&) -> i64 {
    var n: i64 = 0;
    var i: i64 = 0;
    while i < s.ents.len {
        if store_live(s, i) { n += 1; }
        i += 1;
    }
    return n;
}

/// Empty the store (every slot reads empty). The arena is untouched —
/// this drops only the game's component data.
/// Example:
///     var pickups = scene::store_new<scene::Transform>();
///     scene::store_clear(pickups);
fn store_clear<T>(s: Store<T>&) {
    s.ents = [];
}

/// Visit every live entry as F(handle, val&) — the val is a REFERENCE, so
/// the block mutates the component in place (the stdlib each<K,V,F>
/// convention; DESIGN §5.1). Stale / reused slots are skipped, so the walk
/// never sees a dead entity's data and needs no manual sweeping. F is a
/// TYPE parameter bound from the trailing block; it must NOT also be
/// declared as a value parameter, or the call's argument binding breaks
/// (ADR-07 records the trap).
/// Example:
///     var pickups = scene::store_new<scene::Transform>();
///     var player: u32 = 0;
///     fn near(a: u32, b: u32) -> bool { return a != b; }
///     scene::each_with(pickups) { e, p => {
///         if near(player, e) { p.pos.y += 1.0; }
///     } };
fn each_with<T, F>(s: Store<T>&) {
    var i: i64 = 0;
    while i < s.ents.len {
        if store_live(s, i) {
            F(entity_pack(i as u32, s.ents[i].stamp), &s.ents[i].val);
        }
        i += 1;
    }
}
